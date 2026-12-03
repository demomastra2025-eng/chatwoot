# frozen_string_literal: true

require 'rails_helper'
require 'webmock/rspec'

DeepseekFlashLookupSpecTool = Class.new(Captain::Runtime::Tool) do
  params(type: 'object', properties: { query: { type: 'string' } }, required: [], additionalProperties: true)

  attr_reader :executions

  def initialize
    super
    @executions = []
  end

  def name = 'search_slots'
  def description = 'Search doctor slots'
  def metadata = { read_only: true, risk_level: 'low' }

  def perform(_tool_context, **arguments)
    @executions << arguments
    { slots: ['10:00', '15:00'] }.to_json
  end
end

RSpec.describe Captain::Runtime::Runner do
  let(:account) { create(:account) }
  let(:deepseek_model) { 'deepseek/deepseek-v4.1-flash-1017' }
  let(:luna_model) { 'openai/gpt-6-luna' }
  let(:llm_context) do
    RubyLLM.context do |config|
      config.openrouter_api_key = 'sk-or-v1-test-key'
      config.openrouter_api_base = 'https://openrouter.example/api/v1'
    end
  end
  let(:lookup_tool) { DeepseekFlashLookupSpecTool.new }
  let(:agent) do
    Captain::Runtime::Agent.new(
      name: 'clinic_agent',
      instructions: 'You are a clinic receptionist.',
      model: deepseek_model,
      temperature: 0.2,
      tools: [lookup_tool],
      response_schema: Captain::ResponseSchema
    )
  end
  let(:valid_reply_hash) do
    {
      'patient_language' => 'ru',
      'response' => 'Свободное время завтра: 10:00 и 15:00.',
      'response_mode' => 'reply',
      'reasoning' => 'Checked search_slots tool results.',
      'artifact_ids' => []
    }
  end

  def openrouter_response(body, status: 200, type: 'application/json')
    {
      status: status,
      headers: { 'Content-Type' => type },
      body: body.is_a?(String) ? body : body.to_json
    }
  end

  def tool_call_body(id:, name:, arguments:, finish_reason: 'tool_calls', refusal: nil)
    args_json = arguments.is_a?(String) ? arguments : arguments.to_json
    tool_call = { id: id, type: 'function', function: { name: name, arguments: args_json } }
    message = { role: 'assistant', content: nil, refusal: refusal, tool_calls: [tool_call] }.compact
    {
      id: "gen-#{id}",
      model: deepseek_model,
      choices: [{ index: 0, finish_reason: finish_reason, message: message }],
      usage: { prompt_tokens: 1500, completion_tokens: 60, total_tokens: 1560 }
    }
  end

  def text_json_body(payload, model: luna_model)
    {
      id: 'gen-luna-final',
      model: model,
      choices: [{ index: 0, finish_reason: 'stop', message: { role: 'assistant', content: payload.to_json } }],
      usage: { prompt_tokens: 1400, completion_tokens: 55, total_tokens: 1455 }
    }
  end

  def sse_chunk(delta, finish_reason: nil)
    { id: 'gen-sse-1', model: deepseek_model, choices: [{ index: 0, delta: delta, finish_reason: finish_reason }] }
  end

  def sse_tool_submit_stream(payload)
    start_call = { tool_calls: [{ index: 0, id: 'call_sse_1', type: 'function', function: { name: 'submit_final_response', arguments: '' } }] }
    chunks = payload.to_json.scan(/.{1,12}/m).map { |part| sse_chunk({ tool_calls: [{ index: 0, function: { arguments: part } }] }) }
    usage = { id: 'gen-sse-1', model: deepseek_model, choices: [], usage: { prompt_tokens: 1200, completion_tokens: 45, total_tokens: 1245 } }
    events = [sse_chunk({ role: 'assistant', content: nil }), sse_chunk(start_call), *chunks, sse_chunk({}, finish_reason: 'tool_calls'), usage]
    (events.map { |event| "data: #{event.to_json}\n\n" } + ["data: [DONE]\n\n"]).join
  end

  def expect_recompiled_luna_params(luna_req)
    tool_names = Array(luna_req['tools']).map { |tool| tool.dig('function', 'name') }
    expect(luna_req['model']).to eq(luna_model)
    expect(luna_req['tool_choice']).to be_nil
    expect(luna_req['response_format']).to be_present
    expect(luna_req.dig('reasoning', 'effort')).to eq('low')
    expect(tool_names).not_to include('submit_final_response')
  end

  def expect_paired_tool_history(luna_req, expected_ids)
    assistant_ids = luna_req['messages'].filter_map { |msg| msg['tool_calls'] if msg['role'] == 'assistant' }
                                        .flatten.map { |call| call['id'] }
    tool_ids = luna_req['messages'].select { |msg| msg['role'] == 'tool' }.map { |msg| msg['tool_call_id'] }
    expect(assistant_ids).to eq(expected_ids)
    expect(tool_ids).to eq(expected_ids)
  end

  before do
    InstallationConfig.where(name: %w[CAPTAIN_AI_AGENT_THINKING_EFFORT CAPTAIN_OPENROUTER_API_KEY]).delete_all
    InstallationConfig.create!(name: 'CAPTAIN_OPENROUTER_API_KEY', value: 'sk-or-v1-test-key', locked: false)
    GlobalConfig.clear_cache
    allow(Llm::OpenRouterModelCatalog).to receive(:model_configs).and_return({})
    allow(Llm::Config).to receive(:provider_available?) { |provider, **| provider == 'openrouter' }
  end

  describe 'DeepSeek V4.1 Flash 1017 runtime contract' do
    it 'falls back at application level from DeepSeek to recompiled Luna after tool + refusal with strictly paired history' do
      sent_bodies = []
      responses = [
        openrouter_response(tool_call_body(id: 'call_search_1', name: 'search_slots', arguments: {})),
        openrouter_response(
          tool_call_body(
            id: 'call_submit_2',
            name: 'submit_final_response',
            arguments: valid_reply_hash.merge('response' => "I'm sorry, I cannot assist with that request."),
            finish_reason: 'content_filter',
            refusal: 'Policy filter triggered'
          )
        ),
        openrouter_response(text_json_body(valid_reply_hash))
      ]

      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent_bodies << JSON.parse(req.body)
        responses.shift
      end

      result = described_class.new.run(
        agent, 'Есть свободные окна на завтра?', llm_context: llm_context, account: account, max_turns: 1
      )

      expect(result.error).to be_nil
      expect(result.output['response']).to eq('Свободное время завтра: 10:00 и 15:00.')
      expect(lookup_tool.executions.size).to eq(1)
      expect(sent_bodies.size).to eq(3)
      expect(sent_bodies[0]).to include('models' => [deepseek_model], 'tool_choice' => 'required')
      expect(sent_bodies[0]).not_to have_key('response_format')
      expect(sent_bodies[0].dig('reasoning', 'effort')).to eq('none')
      expect_recompiled_luna_params(sent_bodies[2])
      expect_paired_tool_history(sent_bodies[2], ['call_search_1'])
    end

    it 'enforces the 3-attempt cap on repeated invalid submit_final_response objects at max_turns: 1 and falls back to Luna' do
      sent_bodies = []
      invalid_args = valid_reply_hash.except('response')
      responses = [
        openrouter_response(tool_call_body(id: 'call_bad_1', name: 'submit_final_response', arguments: invalid_args)),
        openrouter_response(tool_call_body(id: 'call_bad_2', name: 'submit_final_response', arguments: invalid_args)),
        openrouter_response(tool_call_body(id: 'call_bad_3', name: 'submit_final_response', arguments: invalid_args)),
        openrouter_response(text_json_body(valid_reply_hash))
      ]

      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent_bodies << JSON.parse(req.body)
        responses.shift
      end

      result = described_class.new.run(
        agent, 'Сколько стоит приём?', llm_context: llm_context, account: account, max_turns: 1
      )

      expect(result.error).to be_nil
      expect(result.output['response']).to eq('Свободное время завтра: 10:00 и 15:00.')
      expect(sent_bodies.size).to eq(4)
      expect(sent_bodies[0..2].map { |body| body['model'] }).to all(eq(deepseek_model))
      expect(sent_bodies[3]['model']).to eq(luna_model)
    end

    it 'repairs truncated JSON tool arguments without duplicating the user message and tracks Halt token usage' do
      sent_bodies = []
      truncated = '{"patient_language":"ru","response":"Обрезан'
      responses = [
        openrouter_response(tool_call_body(id: 'call_trunc_1', name: 'submit_final_response', arguments: truncated)),
        openrouter_response(tool_call_body(id: 'call_ok_2', name: 'submit_final_response', arguments: valid_reply_hash))
      ]

      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent_bodies << JSON.parse(req.body)
        responses.shift
      end

      result = described_class.new.run(
        agent, 'Подскажите свободные окна', llm_context: llm_context, account: account, max_turns: 1
      )

      expect(result.error).to be_nil
      expect(result.output['response']).to eq('Свободное время завтра: 10:00 и 15:00.')
      expect(sent_bodies.size).to eq(2)
      expect(sent_bodies[1]['messages'].count { |msg| msg['role'] == 'user' }).to eq(1)
      expect(result.usage.input_tokens).to eq(1500)
      expect(result.usage.output_tokens).to eq(60)
    end

    it 'streams submit_final_response tool argument deltas for reply suggestions and records Halt usage' do
      pieces = []
      listener = ->(_agent_name, text, _context) { pieces << text }
      suggestion_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent',
        instructions: 'You are a clinic receptionist.',
        model: deepseek_model,
        temperature: 0.2,
        tools: [lookup_tool],
        response_schema: Captain::SuggestionResponseSchema
      )
      suggestion_payload = valid_reply_hash.merge('operator_note' => '')

      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions')
        .to_return(openrouter_response(sse_tool_submit_stream(suggestion_payload), type: 'text/event-stream'))

      session = Captain::Conversation::AgentSession.new(ephemeral: true)
      result = described_class.new.run(
        suggestion_agent,
        'Подскажите время завтра',
        context: { state: { source: 'reply_suggestion' }, agent_session: session },
        registry: { suggestion_agent.name => suggestion_agent },
        llm_context: llm_context,
        account: account,
        callbacks: { answer_delta: [listener] },
        max_turns: 1
      )

      expect(result.error).to be_nil
      expect(result.output['response']).to eq('Свободное время завтра: 10:00 и 15:00.')
      expect(pieces.size).to be > 3
      expect(pieces.join).to eq(suggestion_payload.to_json)
      expect(result.usage.input_tokens).to eq(1200)
      expect(result.usage.output_tokens).to eq(45)
    end
  end
end
