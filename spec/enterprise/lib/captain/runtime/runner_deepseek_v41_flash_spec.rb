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

  def tool_call_body(id:, name:, arguments:, **)
    args_json = arguments.is_a?(String) ? arguments : arguments.to_json
    tool_call = { id: id, type: 'function', function: { name: name, arguments: args_json } }
    multi_tool_call_body([tool_call], id: id, **)
  end

  def multi_tool_call_body(tool_calls, id: 'batch_1', finish_reason: 'tool_calls', refusal: nil, content: nil)
    message = { role: 'assistant', content: content, refusal: refusal, tool_calls: tool_calls }.compact
    {
      id: "gen-#{id}",
      model: deepseek_model,
      choices: [{ index: 0, finish_reason: finish_reason, message: message }],
      usage: { prompt_tokens: 1500, completion_tokens: 60, total_tokens: 1560 }
    }
  end

  def plain_text_body(text, model: deepseek_model, finish_reason: 'stop')
    {
      id: 'gen-plain-1',
      model: model,
      choices: [{ index: 0, finish_reason: finish_reason, message: { role: 'assistant', content: text } }],
      usage: { prompt_tokens: 1200, completion_tokens: 20, total_tokens: 1220 }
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

  def sse_stream(*events)
    (events.map { |event| "data: #{event.to_json}\n\n" } + ["data: [DONE]\n\n"]).join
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

  def expect_paired_tool_history(luna_req, expected_ids, forbidden: nil)
    assistant_ids = luna_req['messages'].filter_map { |msg| msg['tool_calls'] if msg['role'] == 'assistant' }
                                        .flatten.map { |call| call['id'] }
    tool_ids = luna_req['messages'].select { |msg| msg['role'] == 'tool' }.map { |msg| msg['tool_call_id'] }
    expect(assistant_ids).to eq(expected_ids)
    expect(tool_ids).to eq(expected_ids)
    expect(luna_req['messages'].to_json).not_to include(forbidden) if forbidden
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
            refusal: 'Policy filter triggered',
            content: 'Filtered refusal prose that must not reach Luna'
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
      expect_paired_tool_history(sent_bodies[2], ['call_search_1'], forbidden: 'Filtered refusal prose')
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

  describe 'DeepSeek V4.1 Flash 1017 R2 remediation e2e' do
    it 'routes :nitro variant as single model with curated DeepSeek providers and falls back to Luna (H1)' do
      allow(Llm::Models).to receive(:supports?).and_return(true)
      sent_bodies = []
      nitro_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent',
        instructions: 'You are a clinic receptionist.',
        model: "#{deepseek_model}:nitro",
        temperature: 0.2,
        tools: [lookup_tool],
        response_schema: Captain::ResponseSchema
      )
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        body = JSON.parse(req.body)
        sent_bodies << body
        if body['model'].start_with?('deepseek/')
          openrouter_response({ error: { message: 'Provider unavailable' } }, status: 503)
        else
          openrouter_response(text_json_body(valid_reply_hash))
        end
      end

      result = described_class.new.run(nitro_agent, 'Время завтра?', llm_context: llm_context, account: account, max_turns: 1)

      expect(result.error).to be_nil
      expect(sent_bodies.first['models']).to eq(["#{deepseek_model}:nitro"])
      expect(sent_bodies.first.dig('provider', 'only')).to eq(%w[pearl-research/fp4 cohere/fp8 sail-research/fp4])
      expect_recompiled_luna_params(sent_bodies.last)
    end

    it 'blocks business tool execution on content_filter mixed batches and falls back to Luna (H2)' do
      sent_bodies = []
      mixed_calls = [
        { id: 'call_biz_1', type: 'function', function: { name: 'search_slots', arguments: '{}' } },
        { id: 'call_fin_2', type: 'function', function: { name: 'submit_final_response', arguments: valid_reply_hash.to_json } }
      ]
      responses = [
        openrouter_response(multi_tool_call_body(mixed_calls, finish_reason: 'content_filter', content: 'Filtered text')),
        openrouter_response(text_json_body(valid_reply_hash))
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent_bodies << JSON.parse(req.body)
        responses.shift
      end

      result = described_class.new.run(agent, 'Запишите завтра', llm_context: llm_context, account: account, max_turns: 1)

      expect(result.error).to be_nil
      expect(lookup_tool.executions).to be_empty
      expect(sent_bodies.size).to eq(2)
      expect_recompiled_luna_params(sent_bodies[1])
    end

    it 'sanitizes pre-existing unpaired tool calls and old submit_final_response pairs on fallback before any new tool (H3)' do
      sent_bodies = []
      dirty_history = [
        { role: 'user', content: 'Старый вопрос' },
        { role: 'assistant', content: nil, tool_calls: [{ id: 'old_unpaired', name: 'search_slots', arguments: {} }] },
        { role: 'assistant', content: nil, tool_calls: [{ id: 'old_final', name: 'submit_final_response', arguments: valid_reply_hash }] },
        { role: 'tool', tool_call_id: 'old_final', content: 'ok' }
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        body = JSON.parse(req.body)
        sent_bodies << body
        if body['model'].start_with?('deepseek/')
          openrouter_response({ error: { message: 'Temporary 503' } }, status: 503)
        else
          openrouter_response(text_json_body(valid_reply_hash))
        end
      end

      result = described_class.new.run(
        agent, 'Новый вопрос', context: { conversation_history: dirty_history }, llm_context: llm_context, account: account, max_turns: 1
      )

      luna_req = sent_bodies.last
      expect(result.error).to be_nil
      expect_recompiled_luna_params(luna_req)
      expect_paired_tool_history(luna_req, [])
      expect(luna_req['messages'].to_json).not_to include('old_unpaired')
      expect(luna_req['messages'].to_json).not_to include('old_final')
    end

    it 'falls back to Luna instead of returning attempt-1 plain text when attempts 2-3 fail tool validation (H4)' do
      sent_bodies = []
      invalid_args = valid_reply_hash.except('response')
      responses = [
        openrouter_response(plain_text_body('Отклонённый сырой текст попытки 1')),
        openrouter_response(tool_call_body(id: 'call_bad_2', name: 'submit_final_response', arguments: invalid_args)),
        openrouter_response(tool_call_body(id: 'call_bad_3', name: 'submit_final_response', arguments: invalid_args)),
        openrouter_response(text_json_body(valid_reply_hash))
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent_bodies << JSON.parse(req.body)
        responses.shift
      end

      result = described_class.new.run(agent, 'Подскажите цену', llm_context: llm_context, account: account, max_turns: 1)

      expect(result.error).to be_nil
      expect(result.output['response']).to eq('Свободное время завтра: 10:00 и 15:00.')
      expect(sent_bodies.size).to eq(4)
      expect_recompiled_luna_params(sent_bodies[3])
    end

    it 'blocks Luna fallback after HTTP 503 when openrouter_allow_model_fallbacks is false (H5)' do
      sent_bodies = []
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent_bodies << JSON.parse(req.body)
        openrouter_response({ error: { message: 'Upstream 503' } }, status: 503)
      end

      result = described_class.new.run(
        agent,
        'Подскажите цену',
        context: { state: { captain_runtime: { openrouter_allow_model_fallbacks: false } } },
        llm_context: llm_context,
        account: account,
        max_turns: 1
      )

      expect(result.error).to be_present
      expect(sent_bodies.map { |body| body['model'] }.uniq).to eq([deepseek_model])
    end

    it 'prevents JSON error fragment leaks and restores volatile user prompt after repair shifts indices (H6, H7)' do
      sent_bodies = []
      events = []
      sub = ActiveSupport::Notifications.subscribe(/^llm\.schema\./) { |*args| events << ActiveSupport::Notifications::Event.new(*args) }
      secret = 'SECRET_DIAGNOSIS_TOKEN_42'
      volatile_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent',
        instructions: 'You are a clinic receptionist.',
        model: deepseek_model,
        temperature: 0.2,
        tools: [lookup_tool],
        response_schema: Captain::ResponseSchema
      )
      responses = [
        openrouter_response(tool_call_body(id: 'call_trunc', name: 'submit_final_response', arguments: %({"response":"#{secret}))),
        openrouter_response(tool_call_body(id: 'call_ok', name: 'submit_final_response', arguments: valid_reply_hash))
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent_bodies << JSON.parse(req.body)
        responses.shift
      end

      result = described_class.new.run(
        volatile_agent,
        'Подскажите слоты',
        context: { patient_context_memory: '# Patient\nVOLATILE_MARKER_99' },
        llm_context: llm_context,
        account: account,
        max_turns: 1
      )

      expect(result.error).to be_nil
      expect(sent_bodies[1].to_json).not_to include(secret)
      expect(events.map(&:payload).to_json).not_to include(secret)
      expect(result.messages.to_json).not_to include('VOLATILE_MARKER_99')
    ensure
      ActiveSupport::Notifications.unsubscribe(sub) if sub
    end

    it 'strips explicit tool_choice=required and resets thinking effort to low on Luna fallback even when global effort is high (M9)' do
      InstallationConfig.create!(name: 'CAPTAIN_AI_AGENT_THINKING_EFFORT', value: 'high', locked: false)
      GlobalConfig.clear_cache
      sent_bodies = []
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        body = JSON.parse(req.body)
        sent_bodies << body
        if body['model'].start_with?('deepseek/')
          openrouter_response({ error: { message: 'Temporary 503' } }, status: 503)
        else
          openrouter_response(text_json_body(valid_reply_hash))
        end
      end

      result = described_class.new.run(
        agent,
        'Подскажите слоты',
        params: { tool_choice: 'required' },
        llm_context: llm_context,
        account: account,
        max_turns: 1
      )

      expect(result.error).to be_nil
      expect_recompiled_luna_params(sent_bodies.last)
    end

    it 'populates finish_reason on Halt and ObservabilityPayload and rejects duplicate-id submit_final_response calls (M11, L12)' do
      chat_events = []
      sub = ActiveSupport::Notifications.subscribe(/^llm\.chat\./) { |*args| chat_events << ActiveSupport::Notifications::Event.new(*args) }
      dup_calls = [
        { id: 'same_id', type: 'function', function: { name: 'submit_final_response', arguments: valid_reply_hash.to_json } },
        { id: 'same_id', type: 'function', function: { name: 'submit_final_response', arguments: valid_reply_hash.to_json } }
      ]
      responses = [
        openrouter_response(multi_tool_call_body(dup_calls, id: 'dup_step', finish_reason: 'tool_calls')),
        openrouter_response(tool_call_body(id: 'call_ok_2', name: 'submit_final_response', arguments: valid_reply_hash))
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }

      result = described_class.new.run(agent, 'Свободные окна?', llm_context: llm_context, account: account, max_turns: 1)

      expect(result.error).to be_nil
      expect(result.output['response']).to eq('Свободное время завтра: 10:00 и 15:00.')
      expect(chat_events.filter_map { |ev| ev.payload['finish_reason'] }).to include('tool_calls')
    ensure
      ActiveSupport::Notifications.unsubscribe(sub) if sub
    end

    it 'keeps DeepSeek model consistent when caller params include another model (H1)' do
      sent_bodies = []
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent_bodies << JSON.parse(req.body)
        openrouter_response(tool_call_body(id: 'call_h1', name: 'submit_final_response', arguments: valid_reply_hash))
      end

      result = described_class.new.run(
        agent, 'Свободные окна?', params: { model: 'openai/gpt-5.4-mini' }, llm_context: llm_context, account: account, max_turns: 1
      )

      expect(result.error).to be_nil
      expect(sent_bodies.first['model']).to eq(deepseek_model)
      expect(sent_bodies.first['models']).to eq([deepseek_model])
    end

    it 'falls back immediately to Luna on content_filter with truncated JSON tool arguments in sync JSON and SSE (H2)' do
      sent_sync = []
      sync_responses = [
        openrouter_response(tool_call_body(id: 'call_cut', name: 'search_slots', arguments: '{"query":"cut', finish_reason: 'content_filter')),
        openrouter_response(text_json_body(valid_reply_hash))
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent_sync << JSON.parse(req.body)
        sync_responses.shift
      end

      sync_result = described_class.new.run(agent, 'Подскажите слоты', llm_context: llm_context, account: account, max_turns: 1)

      expect(sync_result.error).to be_nil
      expect(lookup_tool.executions).to be_empty
      expect(sent_sync.map { |b| b['model'] }).to eq([deepseek_model, luna_model])

      sent_sse = []
      sse_body = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'call_sse_cut', type: 'function',
                                                      function: { name: 'search_slots', arguments: '{"query":"cut' } }] }),
        sse_chunk({}, finish_reason: 'content_filter')
      )
      sse_responses = [
        openrouter_response(sse_body, type: 'text/event-stream'),
        openrouter_response(sse_stream(sse_chunk({ content: valid_reply_hash.to_json }, finish_reason: 'stop')), type: 'text/event-stream')
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent_sse << JSON.parse(req.body)
        sse_responses.shift
      end

      sse_result = described_class.new.run(
        agent, 'Подскажите слоты', context: { state: { source: 'reply_suggestion' } },
                                   callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                   llm_context: llm_context, account: account, max_turns: 1
      )

      expect(sse_result.error).to be_nil
      expect(lookup_tool.executions).to be_empty
      expect(sent_sse.map { |b| b['model'] }).to eq([deepseek_model, luna_model])
    end

    it 'drops out-of-order and duplicate tool results from history before Luna fallback (H3)' do
      sent_bodies = []
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        body = JSON.parse(req.body)
        sent_bodies << body
        if body['model'].start_with?('deepseek/')
          openrouter_response({ error: { message: 'Temporary 503' } }, status: 503)
        else
          openrouter_response(text_json_body(valid_reply_hash))
        end
      end

      corrupted_history = [
        { role: 'user', content: 'Первый вопрос' },
        { role: 'assistant', content: nil, tool_calls: [{ id: 'dup_1', name: 'search_slots', arguments: { query: 'a' } }] },
        { role: 'tool', tool_call_id: 'dup_1', content: '{"slots":["10:00"]}' },
        { role: 'tool', tool_call_id: 'dup_1', content: '{"slots":["duplicate"]}' },
        { role: 'assistant', content: nil, tool_calls: [{ id: 'oo_1', name: 'search_slots', arguments: { query: 'b' } }] },
        { role: 'user', content: 'Второй вопрос' },
        { role: 'tool', tool_call_id: 'oo_1', content: '{"slots":["late"]}' }
      ]

      result = described_class.new.run(
        agent, 'Уточните время', context: { conversation_history: corrupted_history }, llm_context: llm_context, account: account, max_turns: 1
      )

      expect(result.error).to be_nil
      luna_tools = sent_bodies.last['messages'].select { |m| m['role'] == 'tool' }
      expect(luna_tools.map { |m| m['tool_call_id'] }).to eq(['dup_1'])
      expect(luna_tools.first['content']).to eq('{"slots":["10:00"]}')
    end

    it 'blocks incompatible Luna fallback for provider_only and preserves allow_fallbacks=false on compatible fallback (H5)' do
      blocked_calls = []
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        blocked_calls << JSON.parse(req.body)
        openrouter_response({ error: { message: 'Temporary 503' } }, status: 503)
      end

      blocked = described_class.new.run(
        agent, 'Свободные окна?',
        context: { state: { captain_runtime: { openrouter_provider_only: ['cohere/fp8'] } } },
        llm_context: llm_context, account: account, max_turns: 1
      )

      expect(blocked.error).to be_present
      expect(blocked_calls.map { |b| b['model'] }.uniq).to eq([deepseek_model])
      expect(blocked_calls.all? { |b| b.dig('provider', 'only') == ['cohere/fp8'] }).to be(true)

      fallback_calls = []
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        body = JSON.parse(req.body)
        fallback_calls << body
        if body['model'].start_with?('deepseek/')
          openrouter_response({ error: { message: 'Temporary 503' } }, status: 503)
        else
          openrouter_response(text_json_body(valid_reply_hash))
        end
      end

      allowed = described_class.new.run(
        agent, 'Свободные окна?',
        context: { state: { captain_runtime: { openrouter_allow_fallbacks: false } } },
        llm_context: llm_context, account: account, max_turns: 1
      )

      expect(allowed.error).to be_nil
      expect(fallback_calls.last['model']).to eq(luna_model)
      expect(fallback_calls.last.dig('provider', 'allow_fallbacks')).to be(false)
    end

    it 'allows repeated SSE function name on same index while still rejecting two SSE indices with duplicate ID (L12)' do
      json = valid_reply_hash.to_json
      repeated_name_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'call_rep', type: 'function',
                                                      function: { name: 'submit_final_response', arguments: json[0, 20] } }] }),
        sse_chunk({ tool_calls: [{ index: 0, function: { name: 'submit_final_response', arguments: json[20..] } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      calls_ok = 0
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do
        calls_ok += 1
        openrouter_response(repeated_name_sse, type: 'text/event-stream')
      end

      ok_result = described_class.new.run(
        agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                  callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                  llm_context: llm_context, account: account, max_turns: 1
      )

      expect(ok_result.error).to be_nil
      expect(calls_ok).to eq(1)

      dup_id_two_indices_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'dup_sse', type: 'function',
                                                      function: { name: 'submit_final_response', arguments: json } }] }),
        sse_chunk({ tool_calls: [{ index: 1, id: 'dup_sse', type: 'function',
                                   function: { name: 'submit_final_response', arguments: json } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      sse_responses = [
        openrouter_response(dup_id_two_indices_sse, type: 'text/event-stream'),
        openrouter_response(repeated_name_sse, type: 'text/event-stream')
      ]
      calls_dup = 0
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do
        calls_dup += 1
        sse_responses.shift
      end

      dup_result = described_class.new.run(
        agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                  callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                  llm_context: llm_context, account: account, max_turns: 1
      )

      expect(dup_result.error).to be_nil
      expect(calls_dup).to eq(2)
    end

    it 'drops ambiguous tool_call_id shared by submit_final_response and search_slots before Luna fallback (R4 H3)' do
      sent_bodies = []
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        body = JSON.parse(req.body)
        sent_bodies << body
        if body['model'].start_with?('deepseek/')
          openrouter_response({ error: { message: 'Temporary 503' } }, status: 503)
        else
          openrouter_response(text_json_body(valid_reply_hash))
        end
      end

      ambiguous_history = [
        { role: 'user', content: 'Первый вопрос' },
        {
          role: 'assistant',
          content: nil,
          tool_calls: [
            { id: 'shared_1', name: 'submit_final_response', arguments: { response: 'старый финал' } },
            { id: 'shared_1', name: 'search_slots', arguments: { query: 'a' } },
            { id: 'clean_1', name: 'search_slots', arguments: { query: 'b' } }
          ]
        },
        { role: 'tool', tool_call_id: 'shared_1', content: 'СТАРЫЙ_ФИНАЛЬНЫЙ_ТЕКСТ' },
        { role: 'tool', tool_call_id: 'shared_1', content: '{"slots":["10:00"]}' },
        { role: 'tool', tool_call_id: 'clean_1', content: '{"slots":["15:00"]}' }
      ]

      result = described_class.new.run(
        agent, 'Уточните', context: { conversation_history: ambiguous_history }, llm_context: llm_context, account: account, max_turns: 1
      )

      expect(result.error).to be_nil
      expect_paired_tool_history(sent_bodies.last, ['clean_1'], forbidden: 'СТАРЫЙ_ФИНАЛЬНЫЙ_ТЕКСТ')
    end

    it 'preserves in-memory IO attachments (image, audio, PDF) after tool execution on Luna fallback (R4 H3)' do
      sent_bodies = []
      responses = [
        openrouter_response(tool_call_body(id: 'call_io_1', name: 'search_slots', arguments: { query: 'tomorrow' })),
        openrouter_response(
          multi_tool_call_body(
            [{ id: 'call_io_ref', type: 'function', function: { name: 'submit_final_response', arguments: valid_reply_hash.to_json } }],
            id: 'io_ref', finish_reason: 'content_filter'
          )
        ),
        openrouter_response(text_json_body(valid_reply_hash))
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent_bodies << JSON.parse(req.body)
        responses.shift
      end

      png_bytes = "\x89PNG\r\n\x1A\n\x00\x00\x00\rIHDR".b
      wav_bytes = "RIFF\x24\x00\x00\x00WAVEfmt ".b
      pdf_bytes = "%PDF-1.4\n1 0 obj\n<<>>\nendobj\n%%EOF".b
      io_content = RubyLLM::Content.new(
        'Проверьте все три файла',
        [
          RubyLLM::Attachment.new(StringIO.new(png_bytes), filename: 'photo.png'),
          RubyLLM::Attachment.new(StringIO.new(wav_bytes), filename: 'voice.wav'),
          RubyLLM::Attachment.new(StringIO.new(pdf_bytes), filename: 'lab.pdf')
        ]
      )

      result = described_class.new.run(agent, io_content, llm_context: llm_context, account: account, max_turns: 1)

      expect(result.error).to be_nil
      expect(lookup_tool.executions.size).to eq(1)
      expect(sent_bodies.map { |b| b['model'] }).to eq([deepseek_model, deepseek_model, luna_model])

      luna_user = sent_bodies.last['messages'].find { |m| m['role'] == 'user' }
      part_types = Array(luna_user['content']).map { |part| part['type'] }
      expect(part_types).to include('text', 'image_url', 'input_audio', 'file')
      expect_paired_tool_history(sent_bodies.last, ['call_io_1'])
    end

    it 'catches delta.finish_reason=content_filter on truncated JSON and valid tool args without tool execution (R4 H2)' do
      [
        sse_stream(
          sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'call_delta_cut', type: 'function',
                                                        function: { name: 'search_slots', arguments: '{"query":"cut' } }] }),
          sse_chunk({ finish_reason: 'content_filter' })
        ),
        sse_stream(
          sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'call_delta_ok', type: 'function',
                                                        function: { name: 'search_slots', arguments: '{"query":"ok"}' } }] }),
          sse_chunk({ finish_reason: 'content_filter' })
        )
      ].each do |filtered_sse|
        lookup_tool.executions.clear
        sent = []
        responses = [
          openrouter_response(filtered_sse, type: 'text/event-stream'),
          openrouter_response(sse_stream(sse_chunk({ content: valid_reply_hash.to_json }, finish_reason: 'stop')), type: 'text/event-stream')
        ]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
          sent << JSON.parse(req.body)
          responses.shift
        end

        result = described_class.new.run(
          agent, 'Подскажите слоты', context: { state: { source: 'reply_suggestion' } },
                                     callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                     llm_context: llm_context, account: account, max_turns: 1
        )

        expect(result.error).to be_nil
        expect(lookup_tool.executions).to be_empty
        expect(sent.map { |b| b['model'] }).to eq([deepseek_model, luna_model])
      end
    end

    it 'blocks mixed and duplicate-ID SSE tool batches before executing any tool (R4 L12 #3)' do
      json = valid_reply_hash.to_json
      clean_sse = sse_tool_submit_stream(valid_reply_hash)
      bad_streams = [
        sse_stream(
          sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'same_id', type: 'function',
                                                        function: { name: 'submit_final_response', arguments: json } }] }),
          sse_chunk({ tool_calls: [{ index: 1, id: 'same_id', type: 'function',
                                     function: { name: 'search_slots', arguments: '{"query":"x"}' } }] }),
          sse_chunk({}, finish_reason: 'tool_calls')
        ),
        sse_stream(
          sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'sw_id', type: 'function',
                                                        function: { name: 'submit_final_response', arguments: json } }] }),
          sse_chunk({ tool_calls: [{ index: 0, id: 'sw_id', type: 'function',
                                     function: { name: 'search_slots', arguments: '{"query":"x"}' } }] }),
          sse_chunk({}, finish_reason: 'tool_calls')
        ),
        sse_stream(
          sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'c_search', type: 'function',
                                                        function: { name: 'search_slots', arguments: '{"query":"x"}' } }] }),
          sse_chunk({ tool_calls: [{ index: 1, id: 'c_final', type: 'function',
                                     function: { name: 'submit_final_response', arguments: json } }] }),
          sse_chunk({}, finish_reason: 'tool_calls')
        ),
        sse_stream(
          sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'dup_s', type: 'function',
                                                        function: { name: 'search_slots', arguments: '{"query":"a"}' } }] }),
          sse_chunk({ tool_calls: [{ index: 1, id: 'dup_s', type: 'function',
                                     function: { name: 'search_slots', arguments: '{"query":"b"}' } }] }),
          sse_chunk({}, finish_reason: 'tool_calls')
        )
      ]

      bad_streams.each do |bad_sse|
        lookup_tool.executions.clear
        repair_events = []
        responses = [openrouter_response(bad_sse, type: 'text/event-stream'), openrouter_response(clean_sse, type: 'text/event-stream')]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }

        result = nil
        ActiveSupport::Notifications.subscribed(->(*, payload) { repair_events << payload }, 'llm.schema.repair_requested') do
          result = described_class.new.run(
            agent, 'Проверьте слоты', context: { state: { source: 'reply_suggestion' } },
                                      callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                      llm_context: llm_context, account: account, max_turns: 1
          )
        end

        expect(result.error).to be_nil
        expect(lookup_tool.executions).to be_empty
        expect(repair_events.size).to eq(1)
      end
    end

    it 'does not leak rejected submit_final_response preview fragments before content_filter and assembles repeated id+name (R4 #5, #7)' do
      rejected_payload = valid_reply_hash.merge('response' => 'СЕКРЕТНАЯ_ОТВЕРГНУТАЯ_ФРАЗА')
      filtered_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'c_rej', type: 'function',
                                                      function: { name: 'submit_final_response', arguments: rejected_payload.to_json } }] }),
        sse_chunk({}, finish_reason: 'content_filter')
      )
      luna_sse = sse_stream(sse_chunk({ content: valid_reply_hash.to_json }, finish_reason: 'stop'))
      sent = []
      responses = [openrouter_response(filtered_sse, type: 'text/event-stream'), openrouter_response(luna_sse, type: 'text/event-stream')]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent << JSON.parse(req.body)
        responses.shift
      end

      preview_pieces = []
      result = described_class.new.run(
        agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                  callbacks: { answer_delta: [->(_a, text, _c) { preview_pieces << text }] },
                                  llm_context: llm_context, account: account, max_turns: 1
      )

      expect(result.error).to be_nil
      expect(sent.map { |b| b['model'] }).to eq([deepseek_model, luna_model])
      expect(preview_pieces.join).not_to include('СЕКРЕТНАЯ_ОТВЕРГНУТАЯ_ФРАЗА')

      json = valid_reply_hash.to_json
      repeated_id_name_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'call_same', type: 'function',
                                                      function: { name: 'submit_final_response', arguments: json[0, 24] } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: 'call_same', type: 'function',
                                   function: { name: 'submit_final_response', arguments: json[24..] } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      posts = 0
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do
        posts += 1
        openrouter_response(repeated_id_name_sse, type: 'text/event-stream')
      end

      ok = described_class.new.run(
        agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                  callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                  llm_context: llm_context, account: account, max_turns: 1
      )

      expect(ok.error).to be_nil
      expect(posts).to eq(1)
      expect(ok.output['response']).to eq(valid_reply_hash['response'])
    end

    it 'blocks incompatible Gemini fallback when openrouter_provider_only and provider_only both exist (R4 H5)' do
      sent_models = []
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent_models << JSON.parse(req.body)['model']
        openrouter_response(
          multi_tool_call_body(
            [{ id: 'c_h5', type: 'function', function: { name: 'submit_final_response', arguments: valid_reply_hash.to_json } }],
            id: 'h5_ref', finish_reason: 'content_filter'
          )
        )
      end

      conflicting = described_class.new.run(
        agent, 'Свободные окна?',
        context: { state: { captain_runtime: { openrouter_provider_only: ['cohere/fp8'], provider_only: ['openai'] } } },
        llm_context: llm_context, account: account, max_turns: 1
      )

      expect(conflicting.error).to be_present
      expect(sent_models).to eq([deepseek_model])
    end

    it 'drops ambiguous prior history IDs even after a new search executes before Luna fallback (R5 #1)' do
      [
        [
          { role: 'user', content: 'Первый вопрос' },
          {
            role: 'assistant',
            content: nil,
            tool_calls: [
              { id: 'shared_old', name: 'submit_final_response', arguments: { response: 'старый финал' } },
              { id: 'shared_old', name: 'search_slots', arguments: { query: 'old' } }
            ]
          },
          { role: 'tool', tool_call_id: 'shared_old', content: 'СПОРНЫЙ_СТАРЫЙ_ТЕКСТ' }
        ],
        [
          { role: 'user', content: 'Первый вопрос' },
          {
            role: 'assistant',
            content: nil,
            tool_calls: [
              { id: 'shared_old', name: 'search_slots', arguments: { query: 'a' } },
              { id: 'shared_old', name: 'search_slots', arguments: { query: 'b' } }
            ]
          },
          { role: 'tool', tool_call_id: 'shared_old', content: 'СПОРНЫЙ_СТАРЫЙ_ТЕКСТ' }
        ]
      ].each do |prior_history|
        lookup_tool.executions.clear
        sent = []
        responses = [
          openrouter_response(tool_call_body(id: 'new_search_1', name: 'search_slots', arguments: { query: 'fresh' })),
          openrouter_response(
            multi_tool_call_body(
              [{ id: 'c_ref', type: 'function', function: { name: 'submit_final_response', arguments: valid_reply_hash.to_json } }],
              id: 'ref_after_new', finish_reason: 'content_filter'
            )
          ),
          openrouter_response(text_json_body(valid_reply_hash))
        ]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
          sent << JSON.parse(req.body)
          responses.shift
        end

        result = described_class.new.run(
          agent, 'Уточните время', context: { conversation_history: prior_history }, llm_context: llm_context, account: account, max_turns: 1
        )

        expect(result.error).to be_nil
        expect(lookup_tool.executions).to eq([{ query: 'fresh' }])
        expect_paired_tool_history(sent.last, ['new_search_1'], forbidden: 'СПОРНЫЙ_СТАРЫЙ_ТЕКСТ')
      end
    end

    it 'rejects two duplicate search_slots entries inside the same SSE event before execution (R5 #2)' do
      same_event_dup_sse = sse_stream(
        sse_chunk(
          {
            role: 'assistant',
            tool_calls: [
              { index: 0, id: 'dup_same_evt', type: 'function', function: { name: 'search_slots', arguments: '{"query":"morning"}' } },
              { index: 0, id: 'dup_same_evt', type: 'function', function: { name: 'search_slots', arguments: '{"query":"afternoon"}' } }
            ]
          }
        ),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      responses = [
        openrouter_response(same_event_dup_sse, type: 'text/event-stream'),
        openrouter_response(sse_tool_submit_stream(valid_reply_hash), type: 'text/event-stream')
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }

      invalid_events = []
      repair_events = []
      result = nil
      ActiveSupport::Notifications.subscribed(->(*, payload) { invalid_events << payload }, 'llm.schema.invalid') do
        ActiveSupport::Notifications.subscribed(->(*, payload) { repair_events << payload }, 'llm.schema.repair_requested') do
          result = described_class.new.run(
            agent, 'Проверьте слоты', context: { state: { source: 'reply_suggestion' } },
                                      callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                      llm_context: llm_context, account: account, max_turns: 1
          )
        end
      end

      expect(result.error).to be_nil
      expect(lookup_tool.executions).to be_empty
      expect(invalid_events.size).to eq(1)
      expect(repair_events.size).to eq(1)
    end

    it 'routes interleaved SSE tool-call fragments by index without swapping or resetting arguments (R5 #3)' do
      interleaved_no_id_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'call_a', type: 'function',
                                                      function: { name: 'search_slots', arguments: '' } }] }),
        sse_chunk({ tool_calls: [{ index: 1, id: 'call_b', type: 'function', function: { name: 'search_slots', arguments: '' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, function: { arguments: '{"query":"morning"}' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      repeated_id_interleaved_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'call_x', type: 'function',
                                                      function: { name: 'search_slots', arguments: '{"query":' } }] }),
        sse_chunk({ tool_calls: [{ index: 1, id: 'call_y', type: 'function',
                                   function: { name: 'search_slots', arguments: '{"query":"second"}' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: 'call_x', type: 'function',
                                   function: { name: 'search_slots', arguments: '"first"}' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )

      [
        [interleaved_no_id_sse, [{ query: 'morning' }, {}]],
        [repeated_id_interleaved_sse, [{ query: 'first' }, { query: 'second' }]]
      ].each do |tool_sse, expected_execs|
        lookup_tool.executions.clear
        responses = [
          openrouter_response(tool_sse, type: 'text/event-stream'),
          openrouter_response(sse_tool_submit_stream(valid_reply_hash), type: 'text/event-stream')
        ]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }

        result = described_class.new.run(
          agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                    callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                    llm_context: llm_context, account: account, max_turns: 1
        )

        expect(result.error).to be_nil
        expect(lookup_tool.executions).to eq(expected_execs)
      end
    end

    it 'routes interleaved SSE tool-call fragments by index on Luna too (R5 #3)' do
      luna_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )
      interleaved_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'luna_a', type: 'function',
                                                      function: { name: 'search_slots', arguments: '' } }] }),
        sse_chunk({ tool_calls: [{ index: 1, id: 'luna_b', type: 'function', function: { name: 'search_slots', arguments: '' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, function: { arguments: '{"query":"morning"}' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      final_luna_sse = sse_stream(
        sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
        sse_chunk({}, finish_reason: 'stop')
      )
      responses = [
        openrouter_response(interleaved_sse, type: 'text/event-stream'),
        openrouter_response(final_luna_sse, type: 'text/event-stream')
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }

      result = described_class.new.run(
        luna_agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                       callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                       llm_context: llm_context, account: account, max_turns: 1
      )

      expect(result.error).to be_nil
      expect(lookup_tool.executions).to eq([{ query: 'morning' }, {}])
    end

    it 'does not leak preview text on mixed tool+content delta or length-truncated submit_final_response (R5 #4)' do
      suggestion_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )
      clean_suggestion = valid_reply_hash.merge('operator_note' => '')
      leaked_payload = clean_suggestion.merge('response' => 'ОТКЛОНЁННАЯ_ФРАЗА_ПРЕВЬЮ')

      mixed_with_content_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'c_fin', type: 'function',
                                                      function: { name: 'submit_final_response', arguments: leaked_payload.to_json } }] }),
        sse_chunk({ content: 'проверяю', tool_calls: [{ index: 1, id: 'c_biz', type: 'function',
                                                        function: { name: 'search_slots', arguments: '{"query":"x"}' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      length_truncated_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'c_len', type: 'function',
                                                      function: { name: 'submit_final_response',
                                                                  arguments: '{"response_mode":"reply","response":"ОТКЛОНЁННАЯ_ФРАЗА_ПРЕВЬЮ' } }] }),
        sse_chunk({}, finish_reason: 'length')
      )

      [mixed_with_content_sse, length_truncated_sse].each do |bad_sse|
        lookup_tool.executions.clear
        preview_pieces = []
        responses = [
          openrouter_response(bad_sse, type: 'text/event-stream'),
          openrouter_response(sse_tool_submit_stream(clean_suggestion), type: 'text/event-stream')
        ]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }

        result = described_class.new.run(
          suggestion_agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                               callbacks: { answer_delta: [->(_a, text, _c) { preview_pieces << text }] },
                                               llm_context: llm_context, account: account, max_turns: 1
        )

        expect(result.error).to be_nil
        expect(lookup_tool.executions).to be_empty
        expect(preview_pieces.join).not_to include('ОТКЛОНЁННАЯ_ФРАЗА_ПРЕВЬЮ')
        expect(preview_pieces.join).to include(clean_suggestion['response'])
      end
    end

    it 'drops cross-message duplicate tool_call IDs in prior history after a new search (R6 #1a)' do
      prior_history = [
        { role: :user, content: 'Проверьте время' },
        { role: :assistant, content: '', tool_calls: [{ id: 'dup_cross', name: 'search_slots', arguments: { query: 'old1' } }] },
        { role: :assistant, content: '', tool_calls: [{ id: 'dup_cross', name: 'search_slots', arguments: { query: 'old2' } }] },
        { role: :tool, tool_call_id: 'dup_cross', content: 'СПОРНЫЙ_СТАРЫЙ_ТЕКСТ' }
      ]
      sent = []
      responses = [
        openrouter_response(tool_call_body(id: 'fresh_1', name: 'search_slots', arguments: { query: 'fresh' })),
        openrouter_response(
          multi_tool_call_body(
            [{ id: 'c_ref', type: 'function', function: { name: 'submit_final_response', arguments: valid_reply_hash.to_json } }],
            id: 'ref_cross', finish_reason: 'content_filter'
          )
        ),
        openrouter_response(text_json_body(valid_reply_hash))
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent << JSON.parse(req.body)
        responses.shift
      end

      result = described_class.new.run(
        agent, 'Уточните время', context: { conversation_history: prior_history }, llm_context: llm_context, account: account, max_turns: 1
      )

      expect(result.error).to be_nil
      expect(lookup_tool.executions).to eq([{ query: 'fresh' }])
      expect_paired_tool_history(sent.last, ['fresh_1'], forbidden: 'СПОРНЫЙ_СТАРЫЙ_ТЕКСТ')
    end

    it 'preserves current-run search when it reuses an old disputed tool_call ID (R6 #1b)' do
      [
        [
          { role: :user, content: 'Проверьте время' },
          {
            role: :assistant,
            content: '',
            tool_calls: [
              { id: 'dup_reuse', name: 'submit_final_response', arguments: valid_reply_hash },
              { id: 'dup_reuse', name: 'search_slots', arguments: { query: 'old' } }
            ]
          },
          { role: :tool, tool_call_id: 'dup_reuse', content: 'СПОРНЫЙ_СТАРЫЙ_ТЕКСТ' }
        ],
        [
          { role: :user, content: 'Проверьте время' },
          { role: :assistant, content: '', tool_calls: [{ id: 'dup_reuse', name: 'search_slots', arguments: { query: 'old1' } }] },
          { role: :assistant, content: '', tool_calls: [{ id: 'dup_reuse', name: 'search_slots', arguments: { query: 'old2' } }] },
          { role: :tool, tool_call_id: 'dup_reuse', content: 'СПОРНЫЙ_СТАРЫЙ_ТЕКСТ' }
        ]
      ].each do |prior_history|
        lookup_tool.executions.clear
        sent = []
        responses = [
          openrouter_response(tool_call_body(id: 'dup_reuse', name: 'search_slots', arguments: { query: 'fresh' })),
          openrouter_response(
            multi_tool_call_body(
              [{ id: 'c_ref', type: 'function', function: { name: 'submit_final_response', arguments: valid_reply_hash.to_json } }],
              id: 'ref_reuse', finish_reason: 'content_filter'
            )
          ),
          openrouter_response(text_json_body(valid_reply_hash))
        ]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
          sent << JSON.parse(req.body)
          responses.shift
        end

        result = described_class.new.run(
          agent, 'Уточните время', context: { conversation_history: prior_history }, llm_context: llm_context, account: account, max_turns: 1
        )

        expect(result.error).to be_nil
        expect(lookup_tool.executions).to eq([{ query: 'fresh' }])
        expect_paired_tool_history(sent.last, ['dup_reuse'], forbidden: 'СПОРНЫЙ_СТАРЫЙ_ТЕКСТ')
        expect(sent.last['messages'].select { |m| m['role'] == 'tool' }.map { |m| m['content'] }).to eq(['{"slots":["10:00","15:00"]}'])
      end
    end

    it 'executes tool once when SSE sends name before late provider id on DeepSeek and Luna (R6 #2)' do
      late_id_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, type: 'function', function: { name: 'search_slots', arguments: '' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: 'call_late_1', type: 'function',
                                   function: { name: 'search_slots', arguments: '{"query":"morning"}' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      luna_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )
      luna_final_sse = sse_stream(
        sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
        sse_chunk({}, finish_reason: 'stop')
      )

      [
        [agent, sse_tool_submit_stream(valid_reply_hash)],
        [luna_agent, luna_final_sse]
      ].each do |target_agent, final_sse|
        lookup_tool.executions.clear
        responses = [
          openrouter_response(late_id_sse, type: 'text/event-stream'),
          openrouter_response(final_sse, type: 'text/event-stream')
        ]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }

        result = described_class.new.run(
          target_agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                           callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                           llm_context: llm_context, account: account, max_turns: 1
        )

        expect(result.error).to be_nil
        expect(lookup_tool.executions).to eq([{ query: 'morning' }])
      end
    end

    it 'holds early JSON content on DeepSeek tool-transport while keeping live JSON streaming on Luna (R6 #3)' do
      clean_suggestion = valid_reply_hash.merge('operator_note' => '')
      leaked_payload = clean_suggestion.merge('response' => 'РАННИЙ_ТЕКСТ_ЧЕРНОВИКА_НЕ_ДОЛЖЕН_ПОПАСТЬ_В_ПРЕВЬЮ')
      early_content_then_mixed_sse = sse_stream(
        sse_chunk({ role: 'assistant', content: leaked_payload.to_json }),
        sse_chunk({ tool_calls: [
                    { index: 0, id: 'c_f', type: 'function', function: { name: 'submit_final_response', arguments: leaked_payload.to_json } },
                    { index: 1, id: 'c_b', type: 'function', function: { name: 'search_slots', arguments: '{"query":"x"}' } }
                  ] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      suggestion_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )
      ds_pieces = []
      ds_responses = [
        openrouter_response(early_content_then_mixed_sse, type: 'text/event-stream'),
        openrouter_response(sse_tool_submit_stream(clean_suggestion), type: 'text/event-stream')
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { ds_responses.shift }

      ds_result = described_class.new.run(
        suggestion_agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                             callbacks: { answer_delta: [->(_a, text, _c) { ds_pieces << text }] },
                                             llm_context: llm_context, account: account, max_turns: 1
      )

      expect(ds_result.error).to be_nil
      expect(lookup_tool.executions).to be_empty
      expect(ds_pieces.join).not_to include('РАННИЙ_ТЕКСТ_ЧЕРНОВИКА_НЕ_ДОЛЖЕН_ПОПАСТЬ_В_ПРЕВЬЮ')
      expect(ds_pieces.join).to include(clean_suggestion['response'])

      luna_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )
      luna_pieces = []
      luna_sse = sse_stream(
        sse_chunk({ role: 'assistant', content: '{"response_mode":"reply","response":"Потоковый ' }),
        sse_chunk({ content: 'ответ Luna","operator_note":"","reasoning":"ok"}' }),
        sse_chunk({}, finish_reason: 'stop')
      )
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return(
        openrouter_response(luna_sse, type: 'text/event-stream')
      )

      luna_result = described_class.new.run(
        luna_agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                       callbacks: { answer_delta: [->(_a, text, _c) { luna_pieces << text }] },
                                       llm_context: llm_context, account: account, max_turns: 1
      )

      expect(luna_result.error).to be_nil
      expect(luna_pieces.size).to eq(2)
      expect(luna_pieces.join).to include('Потоковый ответ Luna')
    end

    it 'preserves fresh search on Luna when it reuses a prior submit_final_response ID (R7 #1a)' do
      prior_history = [
        { role: :user, content: 'Первый вопрос' },
        { role: :assistant, content: '', tool_calls: [{ id: 'reused', name: 'submit_final_response', arguments: valid_reply_hash }] },
        { role: :tool, tool_call_id: 'reused', content: valid_reply_hash.to_json }
      ]
      sent = []
      responses = [
        openrouter_response(tool_call_body(id: 'reused', name: 'search_slots', arguments: { query: 'fresh' })),
        openrouter_response(
          multi_tool_call_body(
            [{ id: 'c_ref', type: 'function', function: { name: 'submit_final_response', arguments: valid_reply_hash.to_json } }],
            id: 'ref_1a', finish_reason: 'content_filter'
          )
        ),
        openrouter_response(text_json_body(valid_reply_hash))
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent << JSON.parse(req.body)
        responses.shift
      end

      result = described_class.new.run(
        agent, 'Уточните время', context: { conversation_history: prior_history }, llm_context: llm_context, account: account, max_turns: 1
      )

      expect(result.error).to be_nil
      expect(lookup_tool.executions).to eq([{ query: 'fresh' }])
      expect_paired_tool_history(sent.last, ['reused'], forbidden: 'submit_final_response')
    end

    it 'preserves both sequential current-run searches with unique IDs when provider reuses step_id (R7 #1b)' do
      sent = []
      responses = [
        openrouter_response(tool_call_body(id: 'step_id', name: 'search_slots', arguments: { query: 'first' })),
        openrouter_response(tool_call_body(id: 'step_id', name: 'search_slots', arguments: { query: 'second' })),
        openrouter_response(
          multi_tool_call_body(
            [{ id: 'c_ref', type: 'function', function: { name: 'submit_final_response', arguments: valid_reply_hash.to_json } }],
            id: 'ref_1b', finish_reason: 'content_filter'
          )
        ),
        openrouter_response(text_json_body(valid_reply_hash))
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
        sent << JSON.parse(req.body)
        responses.shift
      end

      result = described_class.new.run(agent, 'Проверьте оба окна', llm_context: llm_context, account: account, max_turns: 1)

      expect(result.error).to be_nil
      expect(lookup_tool.executions).to eq([{ query: 'first' }, { query: 'second' }])
      expect_paired_tool_history(sent.last, %w[step_id step_id__2])
    end

    it 'preserves original tool index order when late SSE IDs arrive out of order on DeepSeek and Luna (R7 #2)' do
      out_of_order_sse = sse_stream(
        sse_chunk(
          {
            role: 'assistant',
            tool_calls: [
              { index: 0, type: 'function', function: { name: 'search_slots', arguments: '{"query":' } },
              { index: 1, type: 'function', function: { name: 'search_slots', arguments: '{"query":' } }
            ]
          }
        ),
        sse_chunk({ tool_calls: [{ index: 1, id: 'late_1', type: 'function', function: { arguments: '"one"}' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: 'late_0', type: 'function', function: { arguments: '"zero"}' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      luna_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )
      luna_final_sse = sse_stream(
        sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
        sse_chunk({}, finish_reason: 'stop')
      )

      [
        [agent, sse_tool_submit_stream(valid_reply_hash)],
        [luna_agent, luna_final_sse]
      ].each do |target_agent, final_sse|
        lookup_tool.executions.clear
        responses = [
          openrouter_response(out_of_order_sse, type: 'text/event-stream'),
          openrouter_response(final_sse, type: 'text/event-stream')
        ]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }

        result = described_class.new.run(
          target_agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                           callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                           llm_context: llm_context, account: account, max_turns: 1
        )

        expect(result.error).to be_nil
        expect(lookup_tool.executions).to eq([{ query: 'zero' }, { query: 'one' }])
      end
    end

    it 'streams native JSON preview on DeepSeek when schema has no tools or finalization_only is true (R7 #4)' do
      clean_suggestion = valid_reply_hash.merge('operator_note' => '')
      native_json = clean_suggestion.to_json
      split_at = native_json.length / 2
      native_sse = sse_stream(
        sse_chunk({ role: 'assistant', content: native_json[0...split_at] }),
        sse_chunk({ content: native_json[split_at..] }),
        sse_chunk({}, finish_reason: 'stop')
      )
      toolless_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
        tools: [], response_schema: Captain::SuggestionResponseSchema
      )
      tooled_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )

      [
        [toolless_agent, false],
        [tooled_agent, true]
      ].each do |target_agent, finalization_only|
        pieces = []
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return(
          openrouter_response(native_sse, type: 'text/event-stream')
        )

        result = described_class.new.run(
          target_agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                           callbacks: { answer_delta: [->(_a, text, _c) { pieces << text }] },
                                           llm_context: llm_context, account: account, max_turns: 1,
                                           finalization_only: finalization_only
        )

        expect(result.error).to be_nil
        expect(pieces.size).to eq(2)
        expect(pieces.join).to include(clean_suggestion['response'])
      end
    end

    it 'preserves DraftStream preview when submit_final_response receives a late provider ID (R7 #5)' do
      clean_suggestion = valid_reply_hash.merge('operator_note' => '')
      payload_json = clean_suggestion.to_json
      split_at = payload_json.length / 2
      suggestion_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )

      [nil, 'submit_final_response'].each do |second_name|
        second_fn = { arguments: payload_json[split_at..] }
        second_fn[:name] = second_name if second_name
        late_final_sse = sse_stream(
          sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: '', type: 'function',
                                                        function: { name: 'submit_final_response', arguments: payload_json[0...split_at] } }] }),
          sse_chunk({ tool_calls: [{ index: 0, id: 'call_late_final', type: 'function', function: second_fn }] }),
          sse_chunk({}, finish_reason: 'tool_calls')
        )
        pieces = []
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return(
          openrouter_response(late_final_sse, type: 'text/event-stream')
        )

        result = described_class.new.run(
          suggestion_agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                               callbacks: { answer_delta: [->(_a, text, _c) { pieces << text }] },
                                               llm_context: llm_context, account: account, max_turns: 1
        )

        expect(result.error).to be_nil
        expect(pieces.join).to include(clean_suggestion['response'])
      end
    end

    it 'orders reverse-opened SSE tool slots [1, 0] by numeric index on DeepSeek and Luna (R8 #1)' do
      luna_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )
      luna_final_sse = sse_stream(
        sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
        sse_chunk({}, finish_reason: 'stop')
      )
      open_calls = [
        { index: 1, id: '', type: 'function', function: { name: 'search_slots', arguments: '{"query":' } },
        { index: 0, id: '', type: 'function', function: { name: 'search_slots', arguments: '{"query":' } }
      ]
      late_one = { index: 1, id: 'late_1', type: 'function', function: { arguments: '"one"}' } }
      late_zero = { index: 0, id: 'late_0', type: 'function', function: { arguments: '"zero"}' } }
      targets = [[agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]]

      [[late_one, late_zero], [late_zero, late_one]].each do |late_chunks|
        reverse_open_sse = sse_stream(
          sse_chunk({ role: 'assistant', tool_calls: open_calls }),
          sse_chunk({ tool_calls: [late_chunks[0]] }),
          sse_chunk({ tool_calls: [late_chunks[1]] }),
          sse_chunk({}, finish_reason: 'tool_calls')
        )

        targets.each do |target_agent, final_sse|
          lookup_tool.executions.clear
          sent = []
          responses = [openrouter_response(reverse_open_sse, type: 'text/event-stream'),
                       openrouter_response(final_sse, type: 'text/event-stream')]
          stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
            sent << JSON.parse(req.body)
            responses.shift
          end

          result = described_class.new.run(
            target_agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                             callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                             llm_context: llm_context, account: account, max_turns: 1
          )

          expect(result.error).to be_nil
          expect(lookup_tool.executions).to eq([{ query: 'zero' }, { query: 'one' }])
          assistant_calls = sent.last['messages'].find { |m| m['role'] == 'assistant' && m['tool_calls'].present? }['tool_calls']
          expect(assistant_calls.pluck('id')).to eq(%w[late_0 late_1])
        end
      end
    end

    it 'preserves DraftStream preview in 1 request when late ID arrives without index (R8 #2)' do
      clean_suggestion = valid_reply_hash.merge('operator_note' => '')
      payload_json = clean_suggestion.to_json
      split_at = payload_json.length / 2
      suggestion_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )
      second_names = [nil, 'submit_final_response']

      [0, nil].each do |first_index|
        second_names.each do |second_name|
          first_call = { id: '', type: 'function', function: { name: 'submit_final_response', arguments: payload_json[0...split_at] } }
          first_call[:index] = first_index unless first_index.nil?
          second_fn = { arguments: payload_json[split_at..] }
          second_fn[:name] = second_name if second_name
          late_no_index_sse = sse_stream(
            sse_chunk({ role: 'assistant', tool_calls: [first_call] }),
            sse_chunk({ tool_calls: [{ id: 'call_late_final', type: 'function', function: second_fn }] }),
            sse_chunk({}, finish_reason: 'tool_calls')
          )
          pieces = []
          request_count = 0
          stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do
            request_count += 1
            openrouter_response(late_no_index_sse, type: 'text/event-stream')
          end

          result = described_class.new.run(
            suggestion_agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                                 callbacks: { answer_delta: [->(_a, text, _c) { pieces << text }] },
                                                 llm_context: llm_context, account: account, max_turns: 1
          )

          expect(result.error).to be_nil
          expect(request_count).to eq(1)
          expect(pieces.join).to eq(payload_json)
        end
      end
    end

    it 'still rejects genuine second final call and mixed batch without index (R8 #2 guard)' do
      clean_suggestion = valid_reply_hash.merge('operator_note' => '')
      payload_json = clean_suggestion.to_json
      bad_payload = { response: 'BAD', confidence: 0.9, operator_note: '' }.to_json
      suggestion_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )

      dup_final_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ id: 'call_1', type: 'function',
                                                      function: { name: 'submit_final_response', arguments: bad_payload } }] }),
        sse_chunk({ tool_calls: [{ id: 'call_2', type: 'function',
                                   function: { name: 'submit_final_response', arguments: bad_payload } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      mixed_batch_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ id: '', type: 'function',
                                                      function: { name: 'submit_final_response', arguments: bad_payload } }] }),
        sse_chunk({ tool_calls: [{ id: 'call_2', type: 'function',
                                   function: { name: 'search_slots', arguments: '{"query":"tomorrow"}' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )

      [dup_final_sse, mixed_batch_sse].each do |bad_sse|
        pieces = []
        responses = [
          openrouter_response(bad_sse, type: 'text/event-stream'),
          openrouter_response(sse_tool_submit_stream(clean_suggestion), type: 'text/event-stream')
        ]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }

        result = described_class.new.run(
          suggestion_agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                               callbacks: { answer_delta: [->(_a, text, _c) { pieces << text }] },
                                               llm_context: llm_context, account: account, max_turns: 1
        )

        expect(result.error).to be_nil
        expect(responses).to be_empty
        expect(pieces.join).to eq(payload_json)
        expect(pieces.join).not_to include('BAD')
      end
    end

    it 'reserves explicitly indexed slots before matching unindexed calls in the same SSE event on DeepSeek and Luna (R9 HIGH 1)' do
      luna_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )
      luna_final_sse = sse_stream(
        sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }), sse_chunk({}, finish_reason: 'stop')
      )
      open0 = { index: 0, id: '', type: 'function', function: { name: 'search_slots', arguments: '' } }
      open1 = { index: 1, id: 'one', type: 'function', function: { name: 'search_slots', arguments: '{"query":"action-one"}' } }
      cont0 = { index: 0, id: 'zero', type: 'function', function: { arguments: '{"query":"action-zero"}' } }
      scenarios = [
        [[open0], [{ id: 'one', type: 'function', function: { name: 'search_slots', arguments: '{"query":"action-one"}' } }, cont0],
         [{ query: 'action-zero' }, { query: 'action-one' }], %w[zero one]],
        [[open0, open1], [{ id: 'unidx', type: 'function', function: { name: 'search_slots', arguments: '{"query":"action-unindexed"}' } }, cont0],
         [{ query: 'action-zero' }, { query: 'action-one' }, { query: 'action-unindexed' }], %w[zero one unidx]]
      ]
      targets = [[agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]]

      scenarios.each do |open_calls, second_calls, expected_queries, expected_ids|
        mixed_sse = sse_stream(sse_chunk({ role: 'assistant', tool_calls: open_calls }),
                               sse_chunk({ tool_calls: second_calls }), sse_chunk({}, finish_reason: 'tool_calls'))
        targets.each do |target_agent, final_sse|
          lookup_tool.executions.clear
          sent = []
          responses = [openrouter_response(mixed_sse, type: 'text/event-stream'), openrouter_response(final_sse, type: 'text/event-stream')]
          stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
            sent << JSON.parse(req.body)
            responses.shift
          end

          result = described_class.new.run(
            target_agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                             callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                             llm_context: llm_context, account: account, max_turns: 1
          )
          expect(result.error).to be_nil
          expect(lookup_tool.executions).to eq(expected_queries)
          assistant_calls = sent.last['messages'].find { |m| m['role'] == 'assistant' && m['tool_calls'].present? }['tool_calls']
          expect(assistant_calls.pluck('id')).to eq(expected_ids)
        end
      end
    end

    it 'excludes reserved and seen slots across 2-index, 3-index permutations, blank-ID continuations, and new indexes (R11 HIGH 1)' do
      luna_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )
      luna_final_sse = sse_stream(
        sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }), sse_chunk({}, finish_reason: 'stop')
      )
      open_fn = ->(idx) { { index: idx, id: '', type: 'function', function: { name: 'search_slots', arguments: '{"query":' } } }
      targets = [[agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]]

      two_cases = [
        { id: 'one', type: 'function', function: { arguments: '"action-one"}' } },
        { index: 0, id: 'zero', type: 'function', function: { arguments: '"action-zero"}' } }
      ].permutation.map { |ord| [[open_fn.call(0), open_fn.call(1)], [ord], [{ query: 'action-zero' }, { query: 'action-one' }], %w[zero one]] }
      three_cases = [
        { index: 0, id: 'zero', type: 'function', function: { arguments: '"a0"}' } },
        { index: 2, id: 'two', type: 'function', function: { arguments: '"a2"}' } },
        { id: 'ten', type: 'function', function: { arguments: '"a10"}' } }
      ].permutation.map do |ord|
        [[open_fn.call(0), open_fn.call(2), open_fn.call(10)], [ord], [{ query: 'a0' }, { query: 'a2' }, { query: 'a10' }], %w[zero two ten]]
      end
      new_idx_cases = [
        { index: 0, id: 'zero', type: 'function', function: { arguments: '"a0"}' } },
        { index: 2, id: 'two', type: 'function', function: { name: 'search_slots', arguments: '{"query":"a2"}' } },
        { id: '', type: 'function', function: { arguments: '"a1"}' } }
      ].permutation.map do |ord|
        [[open_fn.call(0), open_fn.call(1)], [ord, [{ index: 1, id: 'one', type: 'function', function: { arguments: '' } }]],
         [{ query: 'a0' }, { query: 'a1' }, { query: 'a2' }], %w[zero one two]]
      end

      run_opts = { context: { state: { source: 'reply_suggestion' } }, callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                   llm_context: llm_context, account: account, max_turns: 1 }
      (two_cases + three_cases + new_idx_cases).each do |open_calls, follow_batches, expected_queries, expected_ids|
        mixed_sse = sse_stream(sse_chunk({ role: 'assistant', tool_calls: open_calls }), *follow_batches.map { |b| sse_chunk({ tool_calls: b }) },
                               sse_chunk({}, finish_reason: 'tool_calls'))
        targets.each do |target_agent, final_sse|
          lookup_tool.executions.clear
          sent = []
          responses = [openrouter_response(mixed_sse, type: 'text/event-stream'), openrouter_response(final_sse, type: 'text/event-stream')]
          stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
            sent << JSON.parse(req.body)
            responses.shift
          end
          result = described_class.new.run(target_agent, 'Свободные окна?', **run_opts)
          expect(result.error).to be_nil
          expect(responses).to be_empty
          expect(lookup_tool.executions).to eq(expected_queries)
          assistant_calls = sent.last['messages'].find { |m| m['role'] == 'assistant' && m['tool_calls'].present? }['tool_calls']
          expect(assistant_calls.pluck('id')).to eq(expected_ids)
        end
      end
    end

    it 'binds late explicit index to an open unindexed call with the same ID on DeepSeek and Luna (R11 HIGH 2)' do
      luna_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )
      luna_final_sse = sse_stream(
        sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }), sse_chunk({}, finish_reason: 'stop')
      )
      late_idx_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ id: 'zero', type: 'function', function: { name: 'search_slots', arguments: '{"query":' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: 'zero', type: 'function', function: { arguments: '"action-zero"}' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      [[agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]].each do |target_agent, final_sse|
        lookup_tool.executions.clear
        sent = []
        responses = [openrouter_response(late_idx_sse, type: 'text/event-stream'), openrouter_response(final_sse, type: 'text/event-stream')]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
          sent << JSON.parse(req.body)
          responses.shift
        end
        result = described_class.new.run(
          target_agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                           callbacks: { answer_delta: [->(_a, _t, _c) {}] }, llm_context: llm_context, account: account, max_turns: 1
        )
        expect(result.error).to be_nil
        expect(responses).to be_empty
        expect(lookup_tool.executions).to eq([{ query: 'action-zero' }])
        assistant_calls = sent.last['messages'].find { |m| m['role'] == 'assistant' && m['tool_calls'].present? }['tool_calls']
        expect(assistant_calls.pluck('id')).to eq(['zero'])
      end
    end

    it 'retains conflict rejection when a second bound explicit index reuses the same ID (R11 HIGH 2 guard)' do
      conflict_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ id: 'zero', type: 'function', function: { name: 'search_slots', arguments: '{"query":' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: 'zero', type: 'function', function: { arguments: '"first"}' } }] }),
        sse_chunk({ tool_calls: [{ index: 1, id: 'zero', type: 'function', function: { name: 'search_slots', arguments: '{"query":"dup"}' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      lookup_tool.executions.clear
      responses = [
        openrouter_response(conflict_sse, type: 'text/event-stream'),
        openrouter_response(sse_tool_submit_stream(valid_reply_hash), type: 'text/event-stream')
      ]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }

      result = described_class.new.run(
        agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                  callbacks: { answer_delta: [->(_a, _t, _c) {}] }, llm_context: llm_context, account: account, max_turns: 1
      )
      expect(result.error).to be_nil
      expect(responses).to be_empty
      expect(lookup_tool.executions).to be_empty
    end

    it 'reserves known unindexed IDs and distinguishes provisional blank-ID slots by tool name on DeepSeek and Luna (R12 HIGH 1)' do
      task_tool = Class.new(Captain::Runtime::Tool) do
        params(type: 'object', properties: { title: { type: 'string' } }, required: [], additionalProperties: true)
        def executions = (@executions ||= [])
        def name = 'create_task'
        def description = 'Create follow-up task'
        def metadata = { read_only: true, risk_level: 'low' }
        def perform(_tool_context, **arguments) = executions.push(arguments).then { { ok: true }.to_json }
      end.new
      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [task_tool, lookup_tool], response_schema: Captain::ResponseSchema)
      luna_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
                                               tools: [task_tool, lookup_tool], response_schema: Captain::SuggestionResponseSchema)
      luna_final_sse = sse_stream(sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
                                  sse_chunk({}, finish_reason: 'stop'))
      cases = [
        [[{ id: 'call_task', type: 'function', function: { name: 'create_task', arguments: '{"title":' } },
          { id: 'call_search', type: 'function', function: { name: 'search_slots', arguments: '{"query":' } }],
         [{ type: 'function', function: { arguments: '"Fix"}' } },
          { id: 'call_search', type: 'function', function: { arguments: '"10:00"}' } }]],
        [[{ id: '', type: 'function', function: { name: 'create_task', arguments: '{"title":' } },
          { id: '', type: 'function', function: { name: 'search_slots', arguments: '{"query":' } }],
         [{ id: 'call_task', type: 'function', function: { name: 'create_task', arguments: '"Fix"}' } },
          { id: 'call_search', type: 'function', function: { name: 'search_slots', arguments: '"10:00"}' } }]]
      ]
      run_opts = { context: { state: { source: 'reply_suggestion' } }, callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                   llm_context: llm_context, account: account, max_turns: 1 }
      cases.each do |open_calls, follow_calls|
        follow_calls.permutation.each do |order|
          sse = sse_stream(sse_chunk({ role: 'assistant', tool_calls: open_calls }),
                           sse_chunk({ tool_calls: order }), sse_chunk({}, finish_reason: 'tool_calls'))
          [[ds_agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]].each do |target_agent, final_sse|
            task_tool.executions.clear
            lookup_tool.executions.clear
            responses = [openrouter_response(sse, type: 'text/event-stream'), openrouter_response(final_sse, type: 'text/event-stream')]
            stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
            result = described_class.new.run(target_agent, 'Проверь слоты', **run_opts)
            expect(result.error).to be_nil
            expect(responses).to be_empty
            expect(task_tool.executions).to eq([{ title: 'Fix' }])
            expect(lookup_tool.executions).to eq([{ query: '10:00' }])
          end
        end
      end
    end

    it 'binds a new index one event before repeated ID on DeepSeek and Luna and keeps preview for padded final tool name (R12 HIGH 2 & MEDIUM 1)' do
      luna_agent = Captain::Runtime::Agent.new(
        name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
        tools: [lookup_tool], response_schema: Captain::SuggestionResponseSchema
      )
      luna_final_sse = sse_stream(
        sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }), sse_chunk({}, finish_reason: 'stop')
      )
      three_step_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ id: 'zero', type: 'function', function: { name: 'search_slots', arguments: '{"query":' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, type: 'function', function: { arguments: '"action-' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: 'zero', type: 'function', function: { arguments: 'zero"}' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      padded_final_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'call_fin', type: 'function',
                                                      function: { name: 'submit_final_response ', arguments: valid_reply_hash.to_json } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      [[agent, padded_final_sse, true], [luna_agent, luna_final_sse, false]].each do |target_agent, final_sse, expect_preview|
        lookup_tool.executions.clear
        deltas = []
        responses = [openrouter_response(three_step_sse, type: 'text/event-stream'), openrouter_response(final_sse, type: 'text/event-stream')]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
        result = described_class.new.run(
          target_agent, 'Свободные окна?', context: { state: { source: 'reply_suggestion' } },
                                           callbacks: { answer_delta: [->(_a, text, _c) { deltas << text }] },
                                           llm_context: llm_context, account: account, max_turns: 1
        )
        expect(result.error).to be_nil
        expect(responses).to be_empty
        expect(lookup_tool.executions).to eq([{ query: 'action-zero' }])
        expect(deltas.join).to include(valid_reply_hash['response']) if expect_preview
      end
    end

    it 'reserves unique-named tails before anonymous fragments on DeepSeek and Luna (R13 HIGH 1)' do
      task_tool = Class.new(Captain::Runtime::Tool) do
        params(type: 'object', properties: { title: { type: 'string' } }, required: [], additionalProperties: true)
        def executions = (@executions ||= [])
        def name = 'create_task'
        def description = 'Create follow-up task'
        def metadata = { read_only: true, risk_level: 'low' }
        def perform(_tool_context, **arguments) = executions.push(arguments).then { { ok: true }.to_json }
      end.new
      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [task_tool, lookup_tool], response_schema: Captain::ResponseSchema)
      luna_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
                                               tools: [task_tool, lookup_tool], response_schema: Captain::SuggestionResponseSchema)
      luna_final_sse = sse_stream(sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
                                  sse_chunk({}, finish_reason: 'stop'))
      run_opts = { context: { state: { source: 'reply_suggestion' } }, callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                   llm_context: llm_context, account: account, max_turns: 1 }
      h1_cases = [
        [[{ id: 'call_task', type: 'function', function: { name: 'create_task', arguments: '{"title":' } },
          { id: 'call_search', type: 'function', function: { name: 'search_slots', arguments: '{"query":' } }],
         [{ type: 'function', function: { arguments: '"Fix"}' } },
          { index: 0, type: 'function', function: { name: 'search_slots', arguments: '"10:00"}' } }]],
        [[{ id: '', type: 'function', function: { name: 'create_task', arguments: '{"title":' } },
          { id: '', type: 'function', function: { name: 'search_slots', arguments: '{"query":' } }],
         [{ id: 'call_task', type: 'function', function: { arguments: '"Fix"}' } },
          { id: 'call_search', type: 'function', function: { name: 'search_slots', arguments: '"10:00"}' } }]]
      ]
      h1_cases.each do |open_calls, follow_calls|
        follow_calls.permutation.each do |order|
          sse = sse_stream(sse_chunk({ role: 'assistant', tool_calls: open_calls }),
                           sse_chunk({ tool_calls: order }), sse_chunk({}, finish_reason: 'tool_calls'))
          [[ds_agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]].each do |target_agent, final_sse|
            task_tool.executions.clear
            lookup_tool.executions.clear
            responses = [openrouter_response(sse, type: 'text/event-stream'), openrouter_response(final_sse, type: 'text/event-stream')]
            stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
            result = described_class.new.run(target_agent, 'Проверь слоты', **run_opts)
            expect(result.error).to be_nil
            expect(responses).to be_empty
            expect(task_tool.executions).to eq([{ title: 'Fix' }])
            expect(lookup_tool.executions).to eq([{ query: '10:00' }])
          end
        end
      end
    end

    it 'keeps separate calls when a new index starts after a completed unindexed JSON call on DeepSeek and Luna (R13 HIGH 2)' do
      task_tool = Class.new(Captain::Runtime::Tool) do
        params(type: 'object', properties: { title: { type: 'string' } }, required: [], additionalProperties: true)
        def executions = (@executions ||= [])
        def name = 'create_task'
        def description = 'Create follow-up task'
        def metadata = { read_only: true, risk_level: 'low' }
        def perform(_tool_context, **arguments) = executions.push(arguments).then { { ok: true }.to_json }
      end.new
      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [task_tool], response_schema: Captain::ResponseSchema)
      luna_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
                                               tools: [task_tool], response_schema: Captain::SuggestionResponseSchema)
      luna_final_sse = sse_stream(sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
                                  sse_chunk({}, finish_reason: 'stop'))
      h2_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ id: 'task_a', type: 'function',
                                                      function: { name: 'create_task', arguments: '{"title":"action-zero"}' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: '', type: 'function', function: { name: 'create_task', arguments: '{"title":' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: 'task_b', type: 'function', function: { arguments: '"action-one"}' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      run_opts = { context: { state: { source: 'reply_suggestion' } }, callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                   llm_context: llm_context, account: account, max_turns: 1 }
      [[ds_agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]].each do |target_agent, final_sse|
        task_tool.executions.clear
        responses = [openrouter_response(h2_sse, type: 'text/event-stream'), openrouter_response(final_sse, type: 'text/event-stream')]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
        result = described_class.new.run(target_agent, 'Создай две задачи', **run_opts)
        expect(result.error).to be_nil
        expect(responses).to be_empty
        expect(task_tool.executions).to contain_exactly({ title: 'action-zero' }, { title: 'action-one' })
      end
    end

    it 'reconciles empty late index onto completed tool calls (known and late ID) and final tool preview on DeepSeek and Luna (R14 HIGH 1)' do
      task_tool = Class.new(Captain::Runtime::Tool) do
        params(type: 'object', properties: { title: { type: 'string' } }, required: [], additionalProperties: true)
        def executions = (@executions ||= [])
        def name = 'create_task'
        def description = 'Create follow-up task'
        def metadata = { read_only: true, risk_level: 'low' }
        def perform(_tool_context, **arguments) = executions.push(arguments).then { { ok: true }.to_json }
      end.new
      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [task_tool], response_schema: Captain::ResponseSchema)
      luna_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
                                               tools: [task_tool], response_schema: Captain::SuggestionResponseSchema)
      luna_final_sse = sse_stream(sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
                                  sse_chunk({}, finish_reason: 'stop'))
      ds_final_reconcile_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ id: 'final_1', type: 'function',
                                                      function: { name: 'submit_final_response', arguments: valid_reply_hash.to_json } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: '', type: 'function', function: { name: 'submit_final_response', arguments: '' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: 'final_1', type: 'function', function: { name: 'submit_final_response', arguments: '' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      ['task_a', ''].each do |initial_id|
        tool_sse = sse_stream(
          sse_chunk({ role: 'assistant', tool_calls: [{ id: initial_id, type: 'function',
                                                        function: { name: 'create_task', arguments: '{"title":"action-zero"}' } }] }),
          sse_chunk({ tool_calls: [{ index: 0, id: '', type: 'function', function: { name: '', arguments: '' } }] }),
          sse_chunk({ tool_calls: [{ index: 0, id: 'task_a', type: 'function', function: { name: 'create_task', arguments: '' } }] }),
          sse_chunk({}, finish_reason: 'tool_calls')
        )
        [[ds_agent, ds_final_reconcile_sse, true], [luna_agent, luna_final_sse, false]].each do |target_agent, final_sse, expect_preview|
          task_tool.executions.clear
          deltas = []
          responses = [openrouter_response(tool_sse, type: 'text/event-stream'), openrouter_response(final_sse, type: 'text/event-stream')]
          stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
          result = described_class.new.run(target_agent, 'Создай задачу', context: { state: { source: 'reply_suggestion' } },
                                                                          callbacks: { answer_delta: [->(_a, text, _c) { deltas << text }] },
                                                                          llm_context: llm_context, account: account, max_turns: 1)
          expect(result.error).to be_nil
          expect(responses).to be_empty
          expect(task_tool.executions).to eq([{ title: 'action-zero' }])
          expect(deltas.join).to include(valid_reply_hash['response']) if expect_preview
        end
      end
    end

    it 'keeps separate calls for another ID after empty index and blocks duplicate-index ID conflict before tool execution (R14 guards)' do
      task_tool = Class.new(Captain::Runtime::Tool) do
        params(type: 'object', properties: { title: { type: 'string' } }, required: [], additionalProperties: true)
        def executions = (@executions ||= [])
        def name = 'create_task'
        def description = 'Create follow-up task'
        def metadata = { read_only: true, risk_level: 'low' }
        def perform(_tool_context, **arguments) = executions.push(arguments).then { { ok: true }.to_json }
      end.new
      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [task_tool], response_schema: Captain::ResponseSchema)
      luna_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
                                               tools: [task_tool], response_schema: Captain::SuggestionResponseSchema)
      luna_final_sse = sse_stream(sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
                                  sse_chunk({}, finish_reason: 'stop'))
      other_id_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ id: 'task_a', type: 'function',
                                                      function: { name: 'create_task', arguments: '{"title":"action-zero"}' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: '', type: 'function', function: { name: 'create_task', arguments: '' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: 'task_b', type: 'function', function: { arguments: '{"title":"action-one"}' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      conflict_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'task_a', type: 'function',
                                                      function: { name: 'create_task', arguments: '{"title":"action-zero"}' } }] }),
        sse_chunk({ tool_calls: [{ index: 1, id: '', type: 'function', function: { name: 'create_task', arguments: '' } }] }),
        sse_chunk({ tool_calls: [{ index: 1, id: 'task_a', type: 'function', function: { name: 'create_task', arguments: '' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      )
      run_opts = { context: { state: { source: 'reply_suggestion' } }, callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                   llm_context: llm_context, account: account, max_turns: 1 }
      [[ds_agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]].each do |target_agent, final_sse|
        task_tool.executions.clear
        responses = [openrouter_response(other_id_sse, type: 'text/event-stream'), openrouter_response(final_sse, type: 'text/event-stream')]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
        result = described_class.new.run(target_agent, 'Две задачи', **run_opts)
        expect(result.error).to be_nil
        expect(task_tool.executions).to contain_exactly({ title: 'action-zero' }, { title: 'action-one' })

        task_tool.executions.clear
        conflict_responses = [openrouter_response(conflict_sse, type: 'text/event-stream'), openrouter_response(final_sse, type: 'text/event-stream')]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { conflict_responses.shift }
        described_class.new.run(target_agent, 'Конфликт ID', **run_opts)
        expect(task_tool.executions).to be_empty
      end
    end

    it 'preserves sibling unindexed call args when another ID binds an empty index on DeepSeek and Luna (R14 HIGH 1)' do
      task_tool = Class.new(Captain::Runtime::Tool) do
        params(type: 'object', properties: { title: { type: 'string' } }, required: [], additionalProperties: true)
        def executions = (@executions ||= [])
        def name = 'create_task'
        def description = 'Create follow-up task'
        def metadata = { read_only: true, risk_level: 'low' }
        def perform(_tool_context, **arguments) = executions.push(arguments).then { { ok: true }.to_json }
      end.new
      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [task_tool], response_schema: Captain::ResponseSchema)
      luna_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
                                               tools: [task_tool], response_schema: Captain::SuggestionResponseSchema)
      luna_final_sse = sse_stream(sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
                                  sse_chunk({}, finish_reason: 'stop'))
      ev3_items = [
        { id: 'task_a', type: 'function', function: { name: 'create_task', arguments: '' } },
        { index: 0, id: 'task_b', type: 'function', function: { name: 'create_task', arguments: '' } }
      ]
      run_opts = { context: { state: { source: 'reply_suggestion' } }, callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                   llm_context: llm_context, account: account, max_turns: 1 }
      ev3_items.permutation.each do |order|
        tool_sse = sse_stream(
          sse_chunk({ role: 'assistant', tool_calls: [{ id: '', type: 'function',
                                                        function: { name: 'create_task', arguments: '{"title":"action-zero"}' } }] }),
          sse_chunk({ tool_calls: [{ index: 0, id: '', type: 'function', function: { name: 'create_task', arguments: '' } }] }),
          sse_chunk({ tool_calls: order }),
          sse_chunk({ tool_calls: [{ index: 0, type: 'function', function: { name: 'create_task', arguments: '{"title":"action-one"}' } }] }),
          sse_chunk({}, finish_reason: 'tool_calls')
        )
        [[ds_agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]].each do |target_agent, final_sse|
          task_tool.executions.clear
          responses = [openrouter_response(tool_sse, type: 'text/event-stream'), openrouter_response(final_sse, type: 'text/event-stream')]
          stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
          result = described_class.new.run(target_agent, 'Создай две задачи', **run_opts)
          expect(result.error).to be_nil
          expect(responses).to be_empty
          expect(task_tool.executions).to contain_exactly({ title: 'action-zero' }, { title: 'action-one' })
        end
      end
    end

    it 'reconciles two empty provisional indexes in both orderings on DeepSeek and Luna (R14 HIGH 2)' do
      build_tool = lambda do |tname, prop, resp|
        Class.new(Captain::Runtime::Tool) do
          params(type: 'object', properties: { prop => { type: 'string' } }, required: [], additionalProperties: true)
          define_method(:executions) { @executions ||= [] }
          define_method(:name) { tname }
          define_method(:description) { tname }
          define_method(:metadata) { { read_only: true, risk_level: 'low' } }
          define_method(:perform) { |_ctx, **args| executions.push(args).then { resp.to_json } }
        end.new
      end
      task_tool = build_tool.call('create_task', :title, { ok: true })
      search_tool = build_tool.call('search_slots', :query, { slots: ['10:00'] })
      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [task_tool, search_tool], response_schema: Captain::ResponseSchema)
      luna_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
                                               tools: [task_tool, search_tool], response_schema: Captain::SuggestionResponseSchema)
      luna_final_sse = sse_stream(sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
                                  sse_chunk({}, finish_reason: 'stop'))
      ev3_items = [
        { index: 0, id: 'task_a', type: 'function', function: { arguments: '' } },
        { index: 1, id: 'search_b', type: 'function', function: { name: 'search_slots', arguments: '' } }
      ]
      run_opts = { context: { state: { source: 'reply_suggestion' } }, callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                   llm_context: llm_context, account: account, max_turns: 1 }
      ev3_items.permutation.each do |order|
        tool_sse = sse_stream(
          sse_chunk({ role: 'assistant', tool_calls: [
                      { type: 'function', function: { name: 'create_task', arguments: '{"title":"action-zero"}' } },
                      { type: 'function', function: { name: 'search_slots', arguments: '{"query":"10:00"}' } }
                    ] }),
          sse_chunk({ tool_calls: [
                      { index: 0, type: 'function', function: { arguments: '' } },
                      { index: 1, type: 'function', function: { name: 'search_slots', arguments: '' } }
                    ] }),
          sse_chunk({ tool_calls: order }),
          sse_chunk({}, finish_reason: 'tool_calls')
        )
        [[ds_agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]].each do |target_agent, final_sse|
          task_tool.executions.clear
          search_tool.executions.clear
          responses = [openrouter_response(tool_sse, type: 'text/event-stream'), openrouter_response(final_sse, type: 'text/event-stream')]
          stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
          result = described_class.new.run(target_agent, 'Создай задачу и найди слот', **run_opts)
          expect(result.error).to be_nil
          expect(responses).to be_empty
          expect(task_tool.executions).to eq([{ title: 'action-zero' }])
          expect(search_tool.executions).to eq([{ query: '10:00' }])
        end
      end
    end

    it 'streams DeepSeek preview when submit_final_response name arrives late and suppresses leaks on mixed batch (R14 MEDIUM 1)' do
      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [lookup_tool], response_schema: Captain::ResponseSchema)
      ['final_1', ''].each do |initial_id|
        deltas = []
        late_name_sse = sse_stream(
          sse_chunk({ role: 'assistant', tool_calls: [{ id: initial_id, type: 'function', function: { arguments: valid_reply_hash.to_json } }] }),
          sse_chunk({ tool_calls: [{ index: 0, id: '', type: 'function', function: { name: 'submit_final_response', arguments: '' } }] }),
          sse_chunk({ tool_calls: [{ index: 0, id: 'final_1', type: 'function', function: { arguments: '' } }] }),
          sse_chunk({}, finish_reason: 'tool_calls')
        )
        responses = [openrouter_response(late_name_sse, type: 'text/event-stream')]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
        result = described_class.new.run(ds_agent, 'Ответь клиенту', context: { state: { source: 'reply_suggestion' } },
                                                                     callbacks: { answer_delta: [->(_a, text, _c) { deltas << text }] },
                                                                     llm_context: llm_context, account: account, max_turns: 1)
        expect(result.error).to be_nil
        expect(responses).to be_empty
        expect(deltas.join).to include(valid_reply_hash['response'])
      end

      deltas = []
      refused_payload = valid_reply_hash.merge('response' => 'FORBIDDEN_LEAK_TEXT')
      refused_sse = sse_stream(
        sse_chunk({ role: 'assistant', tool_calls: [{ id: 'final_1', type: 'function', function: { arguments: refused_payload.to_json } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: '', type: 'function', function: { name: 'submit_final_response', arguments: '' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: 'final_1', type: 'function', function: { arguments: '' } }] }),
        sse_chunk({ refusal: 'blocked' }, finish_reason: 'content_filter')
      )
      responses = [openrouter_response(refused_sse, type: 'text/event-stream'),
                   openrouter_response(sse_tool_submit_stream(valid_reply_hash), type: 'text/event-stream')]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
      described_class.new.run(ds_agent, 'Ответь клиенту', context: { state: { source: 'reply_suggestion' } },
                                                          callbacks: { answer_delta: [->(_a, text, _c) { deltas << text }] },
                                                          llm_context: llm_context, account: account, max_turns: 1)
      expect(deltas.join).not_to include('FORBIDDEN_LEAK_TEXT')
    end

    it 'disambiguates contended anonymous JSON via late args on DeepSeek and Luna and rejects unresolved contention (R15 HIGH 1)' do
      task_tool = Class.new(Captain::Runtime::Tool) do
        params(type: 'object', properties: { title: { type: 'string' } }, required: [], additionalProperties: true)
        def executions = (@executions ||= [])
        def name = 'create_task'
        def description = 'create_task'
        def metadata = { read_only: true, risk_level: 'low' }
        def perform(_ctx, **args) = executions.push(args).then { { ok: true }.to_json }
      end.new

      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [task_tool], response_schema: Captain::ResponseSchema)
      luna_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
                                               tools: [task_tool], response_schema: Captain::SuggestionResponseSchema)
      luna_final_sse = sse_stream(sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
                                  sse_chunk({}, finish_reason: 'stop'))
      run_opts = { context: { state: { source: 'reply_suggestion' } }, callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                   llm_context: llm_context, account: account, max_turns: 1 }

      ev1 = sse_chunk({ role: 'assistant',
                        tool_calls: [{ type: 'function', function: { name: 'create_task', arguments: '{"title":"action-zero"}' } }] })
      ev2 = sse_chunk({ tool_calls: [{ index: 0, type: 'function', function: { name: 'create_task', arguments: '' } }] })
      ev3_pair = [{ index: 0, id: 'task_a', type: 'function', function: { arguments: '' } },
                  { id: 'task_b', type: 'function', function: { arguments: '' } }]
      ev4 = sse_chunk({ tool_calls: [{ id: 'task_b', type: 'function', function: { name: 'create_task', arguments: '{"title":"action-one"}' } }] },
                      finish_reason: 'tool_calls')

      [ev3_pair, ev3_pair.reverse].each do |ev3_order|
        tool_sse = sse_stream(ev1, ev2, sse_chunk({ tool_calls: ev3_order }), ev4)
        [[ds_agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]].each do |target_agent, final_sse|
          task_tool.executions.clear
          responses = [openrouter_response(tool_sse, type: 'text/event-stream'), openrouter_response(final_sse, type: 'text/event-stream')]
          stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
          result = described_class.new.run(target_agent, 'Создай две задачи', **run_opts)
          expect(result.error).to be_nil
          expect(task_tool.executions).to eq([{ title: 'action-zero' }, { title: 'action-one' }])
        end
      end

      task_tool.executions.clear
      unresolved_sse = sse_stream(ev1, ev2, sse_chunk({ tool_calls: ev3_pair }, finish_reason: 'tool_calls'))
      responses = [openrouter_response(unresolved_sse, type: 'text/event-stream'),
                   openrouter_response(sse_tool_submit_stream(valid_reply_hash), type: 'text/event-stream')]
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
      result = described_class.new.run(ds_agent, 'Создай задачу', **run_opts)
      expect(result.error).to be_nil
      expect(task_tool.executions).to be_empty
    end

    it 'blocks deferred preview when refusal or SSE error arrives after finish_reason=tool_calls (R15 MEDIUM 1)' do
      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [lookup_tool], response_schema: Captain::ResponseSchema)
      leaked_payload = valid_reply_hash.merge('response' => 'FORBIDDEN_TRAILING_LEAK')
      late_base = [
        sse_chunk({ role: 'assistant', tool_calls: [{ id: 'final_1', type: 'function', function: { arguments: leaked_payload.to_json } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: '', type: 'function', function: { name: 'submit_final_response', arguments: '' } }] }),
        sse_chunk({ tool_calls: [{ index: 0, id: 'final_1', type: 'function', function: { arguments: '' } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      ]
      early_base = [
        sse_chunk({ role: 'assistant',
                    tool_calls: [{ index: 0, id: 'final_1', type: 'function',
                                   function: { name: 'submit_final_response', arguments: leaked_payload.to_json } }] }),
        sse_chunk({}, finish_reason: 'tool_calls')
      ]
      trailing_error = "event: error\ndata: #{{ error: { message: 'stream failed' } }.to_json}\n\n"
      bad_streams = [
        sse_stream(*late_base, sse_chunk({ refusal: 'blocked' }, finish_reason: 'content_filter')),
        sse_stream(*early_base, sse_chunk({ refusal: 'blocked' }, finish_reason: 'content_filter')),
        "#{late_base.map { |c| "data: #{c.to_json}\n\n" }.join}#{trailing_error}",
        "#{early_base.map { |c| "data: #{c.to_json}\n\n" }.join}#{trailing_error}"
      ]

      bad_streams.each do |bad_sse|
        deltas = []
        responses = [openrouter_response(bad_sse, type: 'text/event-stream'),
                     openrouter_response(sse_tool_submit_stream(valid_reply_hash), type: 'text/event-stream')]
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
        described_class.new.run(ds_agent, 'Ответь клиенту', context: { state: { source: 'reply_suggestion' } },
                                                            callbacks: { answer_delta: [->(_a, text, _c) { deltas << text }] },
                                                            llm_context: llm_context, account: account, max_turns: 1)
        expect(deltas.join).not_to include('FORBIDDEN_TRAILING_LEAK')
      end
    end

    it 'preserves same-event indexed and anonymous tool calls without retry on DeepSeek and Luna (R16 HIGH 1)' do
      task_tool = Class.new(Captain::Runtime::Tool) do
        params(type: 'object', properties: { title: { type: 'string' } }, required: [], additionalProperties: true)
        def executions = (@executions ||= [])
        def name = 'create_task'
        def description = 'create_task'
        def metadata = { read_only: true, risk_level: 'low' }
        def perform(_ctx, **args) = executions.push(args).then { { ok: true }.to_json }
      end.new

      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [task_tool], response_schema: Captain::ResponseSchema)
      luna_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
                                               tools: [task_tool], response_schema: Captain::SuggestionResponseSchema)
      luna_final_sse = sse_stream(sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
                                  sse_chunk({}, finish_reason: 'stop'))
      run_opts = { context: { state: { source: 'reply_suggestion' } }, callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                   llm_context: llm_context, account: account, max_turns: 1 }

      ev1_a = { index: 0, id: 'task_a', type: 'function', function: { name: 'create_task', arguments: '' } }
      ev1_b = { type: 'function', function: { name: 'create_task', arguments: '{"title":"action-one"}' } }
      ev_gap = sse_chunk({ content: '' })
      ev2 = sse_chunk({ tool_calls: [{ index: 0, id: 'task_a', type: 'function', function: { arguments: '{"title":"action-zero"}' } }] })
      ev3 = sse_chunk({ tool_calls: [{ index: 1, id: 'task_b', type: 'function', function: { name: 'create_task', arguments: '' } }] },
                      finish_reason: 'tool_calls')

      [[ev1_a, ev1_b], [ev1_b, ev1_a]].each do |ev1_order|
        tool_sse = sse_stream(sse_chunk({ role: 'assistant', tool_calls: ev1_order }), ev_gap, ev2, ev3)
        [[ds_agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]].each do |target_agent, final_sse|
          task_tool.executions.clear
          responses = [openrouter_response(tool_sse, type: 'text/event-stream'), openrouter_response(final_sse, type: 'text/event-stream')]
          stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
          result = described_class.new.run(target_agent, 'Создай две задачи', **run_opts)
          expect(result.error).to be_nil
          expect(task_tool.executions).to eq([{ title: 'action-zero' }, { title: 'action-one' }])
        end
      end
    end

    def reply_suggestion_task_context(conversation, fixtures)
      assistant = fixtures[:assistant]
      contact = fixtures[:contact]
      {
        state: { account_id: account.id, assistant_id: assistant.id, source: 'reply_suggestion',
                 conversation: { id: conversation.id, display_id: conversation.display_id },
                 contact: { id: contact.id, name: contact.name, phone_number: contact.phone_number } },
        current_agent: assistant.agent_name, acting_assistant_id: assistant.id
      }
    end

    def stub_openrouter_sse_pair(tool_sse, final_sse)
      responses = [tool_sse, final_sse].map { |sse| openrouter_response(sse, type: 'text/event-stream') }
      stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return { responses.shift }
      responses
    end

    def run_real_task_split_check(target_agent, final_sse, tool_sse, fixtures)
      conversation = create(:conversation, account: account, inbox: fixtures[:inbox], contact: fixtures[:contact])
      responses = stub_openrouter_sse_pair(tool_sse, final_sse)
      result = described_class.new.run(target_agent, 'Создай задачи', context: reply_suggestion_task_context(conversation, fixtures),
                                                                      callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                                                      llm_context: llm_context, account: account, max_turns: 1)
      expect([result.error, responses]).to eq([nil, []])
      Captain::ReplySuggestion::ActionApprovalService.pending_for(account_id: account.id, conversation_id: conversation.id)
    end

    it 'persists exact pending cards in Redis for brace, late-name, and whitespace-only continuations in both orders (R17 HIGH 1)' do
      account.enable_features!('crm', 'crm_tasks')
      assistant = create(:captain_assistant, account: account, name: 'Координатор', active: true,
                                             config: { 'tool_access' => { 'agent' => { 'enabled' => true, 'tool_ids' => ['create_task'] } } })
      fixtures = { inbox: create(:inbox, account: account),
                   contact: create(:contact, account: account, name: 'Иван Петров', phone_number: '+77011234567'),
                   assistant: assistant }
      real_tool = Captain::Tools::CreateTaskTool.new(assistant)
      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [real_tool], response_schema: Captain::ResponseSchema)
      luna_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
                                               tools: [real_tool], response_schema: Captain::SuggestionResponseSchema)
      luna_final_sse = sse_stream(sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
                                  sse_chunk({}, finish_reason: 'stop'))

      ev1_a = { index: 1, id: 'task_a', type: 'function', function: { name: 'create_task', arguments: '' } }
      ev_a_args = sse_chunk({ tool_calls: [{ index: 1, id: 'task_a', type: 'function', function: { arguments: '{"title":"action-zero"}' } }] })
      ev_bind_b = sse_chunk({ tool_calls: [{ index: 0, id: 'task_b', type: 'function', function: { name: 'create_task', arguments: '' } }] },
                            finish_reason: 'tool_calls')

      scenarios = [
        [{ type: 'function', function: { name: 'create_task', arguments: '{"title":"foo' } },
         [sse_chunk({ tool_calls: [{ type: 'function', function: { arguments: '{bar"}' } }] })], 'foo{bar'],
        [{ type: 'function', function: { arguments: '{"title":' } },
         [sse_chunk({ tool_calls: [{ type: 'function', function: { name: 'create_task', arguments: '"action-one"}' } }] })], 'action-one'],
        [{ type: 'function', function: { name: 'create_task', arguments: '{"title":"alpha' } },
         [sse_chunk({ tool_calls: [{ type: 'function', function: { arguments: ' ' } }] }),
          sse_chunk({ tool_calls: [{ type: 'function', function: { arguments: 'beta"}' } }] })], 'alpha beta']
      ]

      scenarios.each do |ev1_b, cont_chunks, expected_title|
        [[ev1_a, ev1_b], [ev1_b, ev1_a]].each do |ev1_order|
          tool_sse = sse_stream(sse_chunk({ role: 'assistant', tool_calls: ev1_order }), *cont_chunks, ev_a_args, ev_bind_b)
          [[ds_agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]].each do |target_agent, final_sse|
            cards = run_real_task_split_check(target_agent, final_sse, tool_sse, fixtures)
            expect(cards.map { it['status'] }).to eq(['pending'])
            expect(cards.map { it['description'] }).to eq(["Задача: #{expected_title}"])
            stored = Captain::ReplySuggestion::ActionApprovalService.fetch_record(cards.first['action_id'])
            expect(stored['arguments']).to eq('title' => expected_title)
            expect(Crm::Task.count).to eq(0)
          end
        end
      end
    end

    it 'preserves pending Redis cards when an exact-name complete JSON arrives alongside an open unnamed call in both orders (R18 HIGH 1)' do
      account.enable_features!('crm', 'crm_tasks')
      assistant = create(:captain_assistant, account: account, name: 'Координатор', active: true,
                                             config: { 'tool_access' => { 'agent' => { 'enabled' => true, 'tool_ids' => ['create_task'] } } })
      fixtures = { inbox: create(:inbox, account: account),
                   contact: create(:contact, account: account, name: 'Иван Петров', phone_number: '+77011234567'),
                   assistant: assistant }
      real_tool = Captain::Tools::CreateTaskTool.new(assistant)
      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [real_tool], response_schema: Captain::ResponseSchema)
      luna_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
                                               tools: [real_tool], response_schema: Captain::SuggestionResponseSchema)
      luna_final_sse = sse_stream(sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
                                  sse_chunk({}, finish_reason: 'stop'))

      ev2 = sse_chunk({ tool_calls: [{ type: 'function', function: { name: 'create_task', arguments: '{"title":"second"}' } }] })

      [[0, 1, 'alpha beta'], [1, 0, 'second']].each do |idx_a, idx_b, expected_title|
        ev1_a = { index: idx_a, id: 'task_a', type: 'function', function: { arguments: '{"title":"alpha' } }
        ev1_b = { index: idx_b, id: 'task_b', type: 'function', function: { name: 'create_task', arguments: '' } }
        ev3 = sse_chunk({ tool_calls: [{ index: idx_a, id: 'task_a', type: 'function',
                                         function: { name: 'create_task', arguments: ' beta"}' } }] }, finish_reason: 'tool_calls')

        [[ev1_a, ev1_b], [ev1_b, ev1_a]].each do |ev1_order|
          tool_sse = sse_stream(sse_chunk({ role: 'assistant', tool_calls: ev1_order }), ev2, ev3)
          [[ds_agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]].each do |target_agent, final_sse|
            cards = run_real_task_split_check(target_agent, final_sse, tool_sse, fixtures)
            expect(cards.map { it['status'] }).to eq(['pending'])
            expect(cards.map { it['description'] }).to eq(["Задача: #{expected_title}"])
            stored = Captain::ReplySuggestion::ActionApprovalService.fetch_record(cards.first['action_id'])
            expect(stored['arguments']).to eq('title' => expected_title)
            expect(Crm::Task.count).to eq(0)
          end
        end
      end
    end

    it 'preserves exact Redis pending cards when {} continues an open string alongside an empty slot in both orders (R19 HIGH 1)' do
      account.enable_features!('crm', 'crm_tasks')
      assistant = create(:captain_assistant, account: account, name: 'Координатор', active: true,
                                             config: { 'tool_access' => { 'agent' => { 'enabled' => true, 'tool_ids' => ['create_task'] } } })
      fixtures = { inbox: create(:inbox, account: account),
                   contact: create(:contact, account: account, name: 'Иван Петров', phone_number: '+77011234567'),
                   assistant: assistant }
      real_tool = Captain::Tools::CreateTaskTool.new(assistant)
      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [real_tool], response_schema: Captain::ResponseSchema)
      luna_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
                                               tools: [real_tool], response_schema: Captain::SuggestionResponseSchema)
      luna_final_sse = sse_stream(sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
                                  sse_chunk({}, finish_reason: 'stop'))

      variants = [
        ['create_task', sse_chunk({ tool_calls: [{ type: 'function', function: { arguments: '{}' } }] })],
        [nil, sse_chunk({ tool_calls: [{ type: 'function', function: { name: 'create_task', arguments: '{}' } }] })]
      ]

      index_orders = [[0, 1, 'alpha {} beta'], [1, 0, 'second']]

      variants.each do |b_name, ev2|
        index_orders.each do |idx_a, idx_b, expected_title|
          ev1_a = { index: idx_a, id: 'task_a', type: 'function', function: { name: 'create_task', arguments: '{"title":"alpha ' } }
          ev1_b = { index: idx_b, id: 'task_b', type: 'function', function: { name: b_name, arguments: '' }.compact }
          ev3 = sse_chunk({ tool_calls: [
                            { index: idx_a, id: 'task_a', type: 'function', function: { arguments: ' beta"}' } },
                            { index: idx_b, id: 'task_b', type: 'function', function: { name: 'create_task', arguments: '{"title":"second"}' } }
                          ] }, finish_reason: 'tool_calls')

          [[ev1_a, ev1_b], [ev1_b, ev1_a]].each do |ev1_order|
            tool_sse = sse_stream(sse_chunk({ role: 'assistant', tool_calls: ev1_order }), ev2, ev3)
            [[ds_agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]].each do |target_agent, final_sse|
              cards = run_real_task_split_check(target_agent, final_sse, tool_sse, fixtures)
              expect(cards.map { it['status'] }).to eq(['pending'])
              expect(cards.map { it['description'] }).to eq(["Задача: #{expected_title}"])
              stored = Captain::ReplySuggestion::ActionApprovalService.fetch_record(cards.first['action_id'])
              expect(stored['arguments']).to eq('title' => expected_title)
              expect(Crm::Task.count).to eq(0)
            end
          end
        end
      end
    end

    it 'keeps incompatible late-ID calls separate with both results and pending Redis card on DeepSeek and Luna (R21 HIGH 2)' do
      account.enable_features!('crm', 'crm_tasks')
      assistant = create(:captain_assistant, account: account, name: 'Координатор', active: true,
                                             config: { 'tool_access' => { 'agent' => { 'enabled' => true, 'tool_ids' => ['create_task'] } } })
      fixtures = { inbox: create(:inbox, account: account),
                   contact: create(:contact, account: account, name: 'Иван Петров', phone_number: '+77011234567'),
                   assistant: assistant }
      real_tool = Captain::Tools::CreateTaskTool.new(assistant)
      ds_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: deepseek_model, temperature: 0.2,
                                             tools: [real_tool], response_schema: Captain::ResponseSchema)
      luna_agent = Captain::Runtime::Agent.new(name: 'clinic_agent', instructions: 'Clinic', model: luna_model, temperature: 0.2,
                                               tools: [real_tool], response_schema: Captain::SuggestionResponseSchema)
      luna_final_sse = sse_stream(sse_chunk({ role: 'assistant', content: valid_reply_hash.merge('operator_note' => '').to_json }),
                                  sse_chunk({}, finish_reason: 'stop'))

      tool_sse = sse_stream(
        sse_chunk({ role: 'assistant',
                    tool_calls: [{ index: 0, type: 'function', function: { name: 'create_task', arguments: '{"title":"alpha"' } }] }),
        sse_chunk({ tool_calls: [{ id: 'b', type: 'function', function: { arguments: '{"title":"second"}' } }] }),
        sse_chunk({ tool_calls: [
                    { index: 0, id: 'a', type: 'function', function: { name: 'create_task', arguments: '}' } },
                    { index: 1, id: 'b', type: 'function', function: { name: 'create_task', arguments: '' } }
                  ] }, finish_reason: 'tool_calls')
      )

      [[ds_agent, sse_tool_submit_stream(valid_reply_hash)], [luna_agent, luna_final_sse]].each do |target_agent, final_sse|
        conversation = create(:conversation, account: account, inbox: fixtures[:inbox], contact: fixtures[:contact])
        responses = [tool_sse, final_sse].map { |sse| openrouter_response(sse, type: 'text/event-stream') }
        request_bodies = []
        stub_request(:post, 'https://openrouter.example/api/v1/chat/completions').to_return do |req|
          request_bodies << JSON.parse(req.body)
          responses.shift
        end

        result = described_class.new.run(target_agent, 'Создай задачи', context: reply_suggestion_task_context(conversation, fixtures),
                                                                        callbacks: { answer_delta: [->(_a, _t, _c) {}] },
                                                                        llm_context: llm_context, account: account, max_turns: 1)
        expect([result.error, responses]).to eq([nil, []])

        follow_up_msgs = request_bodies.last['messages']
        assistant_calls = follow_up_msgs.find { |m| m['role'] == 'assistant' && m['tool_calls'].present? }['tool_calls']
        parsed_calls = assistant_calls.map { |tc| [tc['id'], JSON.parse(tc.dig('function', 'arguments'))] }
        expect(parsed_calls).to eq([['a', { 'title' => 'alpha' }], ['b', { 'title' => 'second' }]])
        expect(follow_up_msgs.select { |m| m['role'] == 'tool' }.map { |m| m['tool_call_id'] }).to eq(%w[a b])

        cards = Captain::ReplySuggestion::ActionApprovalService.pending_for(account_id: account.id, conversation_id: conversation.id)
        expect(cards.map { it['status'] }).to eq(['pending'])
        expect(cards.map { it['description'] }).to eq(['Задача: alpha'])
        expect(Captain::ReplySuggestion::ActionApprovalService.fetch_record(cards.first['action_id'])['arguments']).to eq('title' => 'alpha')
        expect(Crm::Task.count).to eq(0)
      end
    end
  end
end
