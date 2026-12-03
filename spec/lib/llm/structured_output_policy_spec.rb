# frozen_string_literal: true

require 'rails_helper'

class StructuredOutputPolicySpecChat
  attr_reader :messages, :instructions, :model, :params, :tools, :bound_schema

  def initialize(responses, model: 'gpt-4.1-mini', tools: {})
    @responses = responses
    @messages = []
    @instructions = []
    @model = model
    @params = {}
    @tools = tools.dup
    @bound_schema = nil
  end

  def with_tool(tool)
    @tools[tool.name.to_sym] = tool
    self
  end

  def with_schema(schema)
    @bound_schema = schema
    self
  end

  def with_params(**params)
    @params = params
    self
  end

  def with_instructions(value, append: false, replace: nil)
    @instructions << { value: value, append: append, replace: replace }
    self
  end

  def ask(_content)
    response = @responses.shift
    @messages << response
    response
  end
end

class StructuredOutputPolicySpecResponse
  attr_accessor :content
  attr_reader :raw, :finish_reason

  def initialize(content, raw: nil, finish_reason: nil)
    @content = content
    @raw = raw
    @finish_reason = finish_reason
  end

  def tool_call?
    false
  end
end

RSpec.describe Llm::StructuredOutputPolicy do
  let(:chat) { instance_double(RubyLLM::Chat) }
  let(:schema) do
    Class.new(RubyLLM::Schema) do
      string :message
    end
  end
  let(:events) { [] }
  let(:captain_content) do
    {
      'patient_language' => '',
      'response' => 'Done',
      'response_mode' => 'reply',
      'reasoning' => 'Checked the tool result before replying.',
      'artifact_ids' => []
    }
  end
  let(:subscriber) do
    ActiveSupport::Notifications.subscribe(/llm\.schema\./) do |*args|
      events << ActiveSupport::Notifications::Event.new(*args)
    end
  end

  before do
    allow(chat).to receive(:with_schema).and_return(chat)
    allow(chat).to receive(:model).and_return('gpt-4.1-mini')
    subscriber
  end

  after do
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  def captain_response_schema_required_keys
    Llm::StructuredOutputSchema.definition_for(Captain::ResponseSchema).fetch('required')
  end

  describe '.bind!' do
    it 'validates and binds schema metadata to the chat' do
      expect(chat).to receive(:with_schema).with(schema).and_return(chat)

      result = described_class.bind!(chat: chat, schema: schema)

      expect(result).to eq(chat)
      expect(described_class.schema_for(chat)).to eq(schema)
    end

    it 'requires OpenRouter providers to support structured output parameters' do
      openrouter_model = instance_double(RubyLLM::Model::Info, id: 'deepseek/deepseek-v4-pro', provider: 'openrouter')
      openrouter_chat = StructuredOutputPolicySpecChat.new([], model: openrouter_model)
      openrouter_chat.with_params(
        'logit_bias' => { '123' => -1 },
        'provider' => { allow_fallbacks: true },
        'max_tokens' => 200
      )

      described_class.bind!(chat: openrouter_chat, schema: schema)

      expect(openrouter_chat.params).to include(
        'logit_bias' => { '123' => -1 },
        'max_tokens' => 200,
        :provider => include(allow_fallbacks: true, require_parameters: true),
        :plugins => include({ id: 'response-healing' })
      )
    end

    it 'rejects strict schemas whose required list omits a declared property' do
      invalid_schema = Class.new(RubyLLM::Schema) do
        string :message
        string :handoff_message, required: false
      end

      expect(chat).not_to receive(:with_schema)

      expect do
        described_class.bind!(chat: chat, schema: invalid_schema)
      end.to raise_error(ArgumentError, /required.*handoff_message/)
    end
  end

  describe '.normalize_response!' do
    it 'returns unmodified response when no schema is bound' do
      response = instance_double(RubyLLM::Message, content: 'plain text')

      expect(described_class.normalize_response!(chat: chat, response: response)).to eq(response)
    end

    it 'keeps hash payloads for structured output responses' do
      described_class.bind!(chat: chat, schema: schema)
      response = instance_double(RubyLLM::Message, content: { 'message' => 'Done' }, tool_call?: false)

      expect(described_class.normalize_response!(chat: chat, response: response)).to eq(response)
    end

    it 'bypasses schema normalization for halting tool results' do
      described_class.bind!(chat: chat, schema: schema)
      response = RubyLLM::Tool::Halt.new('Transferred to specialist')

      expect(described_class.normalize_response!(chat: chat, response: response)).to eq(response)
    end

    it 'parses json strings into hash payloads' do
      described_class.bind!(chat: chat, schema: schema)
      response = instance_double(
        RubyLLM::Message,
        content: '{"message":"Done"}',
        tool_call?: false,
        'content=': nil
      )

      expect(response).to receive(:content=).with(hash_including('message' => 'Done'))

      described_class.normalize_response!(chat: chat, response: response)
    end

    it 'parses json wrapped in markdown fences' do
      described_class.bind!(chat: chat, schema: schema)
      response = instance_double(
        RubyLLM::Message,
        content: "```json\n{\"message\":\"Done\"}\n```",
        tool_call?: false,
        'content=': nil
      )

      expect(response).to receive(:content=).with(hash_including('message' => 'Done'))

      described_class.normalize_response!(chat: chat, response: response)
    end

    it 'parses json after provider reasoning tags' do
      described_class.bind!(chat: chat, schema: schema)
      response = instance_double(
        RubyLLM::Message,
        content: "<think>I should validate the tool result.</think>\n{\"message\":\"Done\"}",
        tool_call?: false,
        'content=': nil
      )

      expect(response).to receive(:content=).with(hash_including('message' => 'Done'))

      described_class.normalize_response!(chat: chat, response: response)
    end

    it 'asks the model for the language first, then the reply, its mode, a short reasoning and the files to attach, and nothing about a handoff' do
      schema_json = Captain::ResponseSchema.new.to_json_schema.with_indifferent_access[:schema].with_indifferent_access

      expect(schema_json[:properties].keys.map(&:to_s)).to eq(%w[patient_language response response_mode reasoning artifact_ids])
      expect(schema_json[:required].map(&:to_s)).to match_array(%w[patient_language response response_mode reasoning artifact_ids])
      expect(schema_json[:properties].dig(:response, :description)).to eq(Captain::ResponseSchema::RESPONSE_DESCRIPTION)
      expect(schema_json[:properties].dig(:response_mode, :description))
        .to eq("reply - send the reply; suppress - send nothing (the patient wrote only an 'ok', or staff already replied).")
      expect(schema_json[:properties].dig(:reasoning, :description))
        .to eq('One short phrase for the log: what the reply is based on. The patient never sees it.')
      expect(schema_json[:properties].dig(:artifact_ids, :description)).to eq('IDs of files from tool results to attach; otherwise an empty list.')
      expect(schema_json[:properties].values.pluck(:description).join(' ')).not_to include('conversation_handoff')
    end

    it 'adds Captain response defaults before schema validation' do
      described_class.bind!(chat: chat, schema: Captain::ResponseSchema)
      response = StructuredOutputPolicySpecResponse.new(
        '{"response":"Done","reasoning":"Checked the tool result before replying."}'
      )

      described_class.normalize_response!(chat: chat, response: response)

      expect(response.content).to eq(captain_content)
      expect(response.content.keys).to match_array(captain_response_schema_required_keys)
    end

    %i[hash json].each do |format|
      it "discards retired Captain handoff fields from #{format} content" do
        described_class.bind!(chat: chat, schema: Captain::ResponseSchema)
        expected_content = captain_content.merge('response' => 'conversation_handoff')
        legacy_content = expected_content.merge(
          'handoff_message' => 'A specialist will continue.',
          'handoff_reason' => 'The customer requested a specialist.',
          'handoff_status_reason' => 'Model-supplied status reason',
          'handoff_outcome_reason_id' => 'model_supplied_reason_id'
        )
        content = format == :json ? legacy_content.to_json : legacy_content.symbolize_keys
        response = StructuredOutputPolicySpecResponse.new(content)

        described_class.normalize_response!(chat: chat, response: response)

        expect(response.content).to eq(expected_content)
        expect(response.content.keys).to match_array(captain_response_schema_required_keys)
      end
    end

    it 'rejects unknown Captain fields even when retired handoff reason fields are present' do
      described_class.bind!(chat: chat, schema: Captain::ResponseSchema)
      response = StructuredOutputPolicySpecResponse.new(
        captain_content.merge(
          'handoff_status_reason' => 'Model-supplied status reason',
          'handoff_outcome_reason_id' => 'model_supplied_reason_id',
          'custom_guardrail' => { 'action' => 'handoff' }
        ).to_json
      )

      expect do
        described_class.normalize_response!(chat: chat, response: response)
      end.to raise_error(described_class::InvalidStructuredOutputError, /did not match schema/)
    end

    it 'rejects plain text Captain responses before the repair path runs' do
      described_class.bind!(chat: chat, schema: Captain::ResponseSchema)
      response = instance_double(
        RubyLLM::Message,
        content: "<think>internal scratchpad</think>\nГотово, обновил сделку.",
        tool_call?: false
      )

      expect do
        described_class.normalize_response!(chat: chat, response: response)
      end.to raise_error(described_class::InvalidStructuredOutputError, /not valid JSON/)
    end

    it 'rejects plain text Captain responses with unclosed provider reasoning tags' do
      retry_chat = StructuredOutputPolicySpecChat.new([
                                                        StructuredOutputPolicySpecResponse.new(
                                                          "<think>internal scratchpad\nГотово, обновил сделку."
                                                        )
                                                      ])
      described_class.bind!(chat: retry_chat, schema: Captain::ResponseSchema)

      expect do
        described_class.execute(chat: retry_chat, max_attempts: 1) { retry_chat.ask('Hello') }
      end.to raise_error(described_class::InvalidStructuredOutputError, /not valid JSON/)
    end

    it 'fills a safe visible reasoning default for Captain responses without reasoning' do
      described_class.bind!(chat: chat, schema: Captain::ResponseSchema)
      response = StructuredOutputPolicySpecResponse.new('{"response":"Done"}')

      described_class.normalize_response!(chat: chat, response: response)

      expect(response.content).to include(
        'patient_language' => '',
        'response' => 'Done',
        'reasoning' => 'Response generated from the current conversation and available tool results.',
        'artifact_ids' => []
      )
      expect(response.content.keys).to match_array(captain_response_schema_required_keys)
    end

    it 'delivers a Captain reply that comes without a language, and keeps the language a model names' do
      described_class.bind!(chat: chat, schema: Captain::ResponseSchema)
      named = StructuredOutputPolicySpecResponse.new('{"patient_language":"Kazakh","response":"Дайын.","reasoning":"Checked."}')
      unnamed = StructuredOutputPolicySpecResponse.new('{"response":"Готово.","reasoning":"Checked."}')

      described_class.normalize_response!(chat: chat, response: named)
      described_class.normalize_response!(chat: chat, response: unnamed)

      expect(named.content).to include('patient_language' => 'Kazakh', 'response' => 'Дайын.')
      expect(unnamed.content).to include('patient_language' => '', 'response' => 'Готово.')
    end

    it 'rejects boolean Captain responses instead of stringifying them' do
      described_class.bind!(chat: chat, schema: Captain::ResponseSchema)
      response = instance_double(
        RubyLLM::Message,
        content: '{"response":true,"reasoning":"Checked the request.","artifact_ids":[]}',
        tool_call?: false
      )

      expect do
        described_class.normalize_response!(chat: chat, response: response)
      end.to raise_error(described_class::InvalidStructuredOutputError, /did not match schema/)
    end

    it 'rejects schema placeholder Captain responses' do
      described_class.bind!(chat: chat, schema: Captain::ResponseSchema)
      response = instance_double(
        RubyLLM::Message,
        content: '{"response":"response","reasoning":"Need to use a CRM tool.","artifact_ids":[]}',
        tool_call?: false
      )

      expect do
        described_class.normalize_response!(chat: chat, response: response)
      end.to raise_error(described_class::InvalidStructuredOutputError, /invalid public response/)
    end

    it 'raises when structured output is not valid json' do
      described_class.bind!(chat: chat, schema: schema)
      response = instance_double(RubyLLM::Message, content: 'oops', tool_call?: false)

      expect do
        described_class.normalize_response!(chat: chat, response: response)
      end.to raise_error(described_class::InvalidStructuredOutputError, /not valid JSON/)
    end

    it 'raises when structured output does not match the schema' do
      described_class.bind!(chat: chat, schema: schema)
      response = instance_double(RubyLLM::Message, content: '{"unexpected":"field"}', tool_call?: false)

      expect do
        described_class.normalize_response!(chat: chat, response: response)
      end.to raise_error(described_class::InvalidStructuredOutputError, /did not match schema/)
    end
  end

  describe '.bind! with DeepSeek V4.1 Flash tool-transport structured output' do
    let(:lookup_tool) { instance_double(RubyLLM::Tool, name: 'search_doctors') }
    let(:deepseek_model) do
      instance_double(RubyLLM::Model::Info, id: 'deepseek/deepseek-v4.1-flash-1017', provider: 'openrouter')
    end

    it 'binds submit_final_response with tool_choice=required instead of response_format when tools are present' do
      ds_chat = StructuredOutputPolicySpecChat.new([], model: deepseek_model, tools: { search_doctors: lookup_tool })

      described_class.bind!(chat: ds_chat, schema: Captain::ResponseSchema)

      expect(ds_chat.bound_schema).to be_nil
      expect(ds_chat.tools.keys).to include(:search_doctors, :submit_final_response)
      expect(ds_chat.tools[:submit_final_response]).to be_a(Llm::StructuredOutputTool)
      expect(ds_chat.params[:tool_choice]).to eq('required')
      expect(described_class.schema_for(ds_chat)).to eq(Captain::ResponseSchema)
    end

    it 'compiles curated OpenRouter routing and drops response-healing for DeepSeek tool transport' do
      ds_chat = StructuredOutputPolicySpecChat.new([], model: deepseek_model, tools: { search_doctors: lookup_tool })

      described_class.bind!(chat: ds_chat, schema: Captain::ResponseSchema)

      expect(ds_chat.params[:provider]).to include(
        order: %w[pearl-research/fp4 cohere/fp8 sail-research/fp4],
        only: %w[pearl-research/fp4 cohere/fp8 sail-research/fp4],
        allow_fallbacks: true,
        require_parameters: true
      )
      expect(ds_chat.params[:models]).to eq(%w[deepseek/deepseek-v4.1-flash-1017])
      expect(ds_chat.params[:parallel_tool_calls]).to be_nil
      expect(ds_chat.params[:plugins]).to be_nil
      expect(ds_chat.instructions.last[:value]).to include('submit_final_response')
    end

    it 'preserves operator provider_only, provider_order, and allow_fallbacks: false across tool-transport recompilation' do
      ds_chat = StructuredOutputPolicySpecChat.new([], model: deepseek_model, tools: { search_doctors: lookup_tool })
      Llm::OpenRouterRequestPolicy.tag!(
        ds_chat,
        feature: :captain_agent,
        model: 'deepseek/deepseek-v4.1-flash-1017',
        routing_metadata: {
          requested_model: 'deepseek/deepseek-v4.1-flash-1017',
          openrouter_provider_only: %w[cohere/fp8],
          openrouter_provider_order: %w[cohere/fp8 openai],
          openrouter_allow_fallbacks: false
        }
      )

      described_class.bind!(chat: ds_chat, schema: Captain::ResponseSchema)

      expect(ds_chat.params[:provider][:only]).to eq(%w[cohere/fp8])
      expect(ds_chat.params[:provider][:order]).to eq(%w[cohere/fp8])
      expect(ds_chat.params[:provider][:allow_fallbacks]).to be(false)
    end

    it 'scopes tool-transport strictly to deepseek/deepseek-v4.1-flash-1017 and leaves legacy deepseek/deepseek-v4.1-flash untouched' do
      expect(described_class.tool_transport_model?('deepseek/deepseek-v4.1-flash-1017')).to be(true)
      expect(described_class.tool_transport_model?('deepseek/deepseek-v4.1-flash-1017:nitro')).to be(true)
      expect(described_class.tool_transport_model?('deepseek/deepseek-v4.1-flash')).to be(false)

      legacy_model = instance_double(RubyLLM::Model::Info, id: 'deepseek/deepseek-v4.1-flash', provider: 'openrouter')
      legacy_chat = StructuredOutputPolicySpecChat.new([], model: legacy_model, tools: { search_doctors: lookup_tool })
      described_class.bind!(chat: legacy_chat, schema: Captain::ResponseSchema)

      expect(legacy_chat.bound_schema).to eq(Captain::ResponseSchema)
      expect(legacy_chat.tools.keys).not_to include(:submit_final_response)
    end

    it 'rescues JSON::ParserError (truncated tool arguments), appends tool repair prompt, and respects max_attempts' do
      ds_chat = StructuredOutputPolicySpecChat.new([], model: deepseek_model, tools: { search_doctors: lookup_tool })
      described_class.bind!(chat: ds_chat, schema: Captain::ResponseSchema)

      calls = 0
      valid_halt = Llm::StructuredOutputHalt.new(
        {
          patient_language: 'ru',
          response: 'Записал вас на 15:00.',
          response_mode: 'reply',
          reasoning: 'Confirmed slot.',
          artifact_ids: []
        }.with_indifferent_access
      )

      result = described_class.execute(chat: ds_chat, max_attempts: 3) do
        calls += 1
        raise JSON::ParserError, 'unexpected end of input' if calls == 1

        valid_halt
      end

      expect(calls).to eq(2)
      expect(result).to eq(valid_halt)
      expect(ds_chat.instructions.last[:value]).to include('submit_final_response')
      expect(ds_chat.instructions.last[:value]).to include('malformed/truncated JSON')
    end

    it 'raises ProviderRefusalError on Halt when latest assistant message had content_filter or refusal' do
      raw_filtered = Struct.new(:body).new(
        { 'choices' => [{ 'finish_reason' => 'content_filter', 'message' => { 'refusal' => 'blocked' } }] }
      )
      assistant_msg = instance_double(
        RubyLLM::Message,
        role: :assistant,
        content: nil,
        raw: raw_filtered
      )
      ds_chat = StructuredOutputPolicySpecChat.new([], model: deepseek_model, tools: { search_doctors: lookup_tool })
      described_class.bind!(chat: ds_chat, schema: Captain::ResponseSchema)
      ds_chat.messages << assistant_msg

      halt = Llm::StructuredOutputHalt.new({ response: 'ok' }.with_indifferent_access, message: assistant_msg)

      expect do
        described_class.normalize_response!(chat: ds_chat, response: halt)
      end.to raise_error(described_class::ProviderRefusalError, /content_filter/)
    end

    it 'keeps native response_format for DeepSeek when no tools are bound (e.g. finalization_only)' do
      ds_chat = StructuredOutputPolicySpecChat.new([], model: deepseek_model, tools: {})

      described_class.bind!(chat: ds_chat, schema: Captain::ResponseSchema)

      expect(ds_chat.bound_schema).to eq(Captain::ResponseSchema)
      expect(ds_chat.tools).to be_empty
      expect(ds_chat.params[:tool_choice]).to be_nil
    end

    it 'keeps native response_format for GPT-6 Luna even when tools are bound' do
      luna_model = instance_double(RubyLLM::Model::Info, id: 'openai/gpt-6-luna', provider: 'openrouter')
      luna_chat = StructuredOutputPolicySpecChat.new([], model: luna_model, tools: { search_doctors: lookup_tool })

      described_class.bind!(chat: luna_chat, schema: Captain::ResponseSchema)

      expect(luna_chat.bound_schema).to eq(Captain::ResponseSchema)
      expect(luna_chat.tools.keys).to eq([:search_doctors])
      expect(luna_chat.params[:tool_choice]).to be_nil
    end
  end

  describe '.execute' do
    %w[openai/gpt-6-luna anthropic/claude-haiku-5.5].each do |model_id|
      it "accepts a complete five-field Captain response once without repair for #{model_id}" do
        model = instance_double(RubyLLM::Model::Info, id: model_id, provider: 'openrouter')
        complete = captain_content.merge('patient_language' => 'Kazakh')
        response = StructuredOutputPolicySpecResponse.new(complete.to_json)
        retry_chat = StructuredOutputPolicySpecChat.new([response], model: model)
        described_class.bind!(chat: retry_chat, schema: Captain::ResponseSchema)
        expect(retry_chat).to receive(:ask).with('Hello').once.and_call_original

        result = described_class.execute(chat: retry_chat) { retry_chat.ask('Hello') }

        expect(result.content).to eq(complete)
        expect(result.content.keys).to match_array(captain_response_schema_required_keys)
        expect(retry_chat.messages).to contain_exactly(response)
        expect(retry_chat.instructions).to be_empty
        expect(events).to be_empty
      end
    end

    it 'retries once with repair instructions and keeps only the successful response in history' do
      response_one = StructuredOutputPolicySpecResponse.new('{"unexpected":"field"}')
      response_two = StructuredOutputPolicySpecResponse.new('{"message":"Done"}')
      retry_chat = StructuredOutputPolicySpecChat.new([response_one, response_two])

      described_class.bind!(chat: retry_chat, schema: schema)

      result = described_class.execute(chat: retry_chat) { retry_chat.ask('Hello') }

      expect(result.content).to include('message' => 'Done')
      expect(retry_chat.instructions.last[:value]).to include('return only valid JSON that exactly matches the schema already provided')
      expect(retry_chat.messages).to contain_exactly(response_two)
      expect(events.map(&:name)).to include('llm.schema.invalid', 'llm.schema.repair_requested')
    end

    it 'records response-healing enablement in invalid-output repair telemetry' do
      openrouter_model = instance_double(RubyLLM::Model::Info, id: 'deepseek/deepseek-v4-pro', provider: 'openrouter')
      response_one = StructuredOutputPolicySpecResponse.new('{"unexpected":"field"}')
      response_two = StructuredOutputPolicySpecResponse.new('{"message":"Done"}')
      retry_chat = StructuredOutputPolicySpecChat.new([response_one, response_two], model: openrouter_model)

      described_class.bind!(chat: retry_chat, schema: schema)

      described_class.execute(chat: retry_chat) { retry_chat.ask('Hello') }

      invalid_event = events.find { |event| event.name == 'llm.schema.invalid' }
      repair_event = events.find { |event| event.name == 'llm.schema.repair_requested' }
      expect(invalid_event.payload).to include('response_healing_enabled' => true)
      expect(repair_event.payload).to include('response_healing_enabled' => true, 'attempt' => 2)
    end

    it 'retries Captain plain text responses and accepts repaired JSON with reasoning' do
      response_one = StructuredOutputPolicySpecResponse.new("<think>internal scratchpad</think>\nГотово, обновил сделку.")
      response_two = StructuredOutputPolicySpecResponse.new(
        {
          response: 'Готово, обновил сделку.',
          reasoning: 'Проверил результат инструмента и подтвердил обновление.',
          artifact_ids: []
        }.to_json
      )
      retry_chat = StructuredOutputPolicySpecChat.new([response_one, response_two])

      described_class.bind!(chat: retry_chat, schema: Captain::ResponseSchema)

      result = described_class.execute(chat: retry_chat) { retry_chat.ask('Hello') }

      expect(result.content).to include(
        'response' => 'Готово, обновил сделку.',
        'reasoning' => 'Проверил результат инструмента и подтвердил обновление.'
      )
      expect(retry_chat.messages).to contain_exactly(response_two)
    end

    it 'accepts Captain JSON responses that omit visible reasoning by applying a deterministic default' do
      response_one = StructuredOutputPolicySpecResponse.new('{"response":"Done"}')
      retry_chat = StructuredOutputPolicySpecChat.new([response_one])

      described_class.bind!(chat: retry_chat, schema: Captain::ResponseSchema)

      result = described_class.execute(chat: retry_chat) { retry_chat.ask('Hello') }

      expect(result.content).to include(
        'response' => 'Done',
        'reasoning' => 'Response generated from the current conversation and available tool results.'
      )
      expect(retry_chat.messages).to contain_exactly(response_one)
      expect(retry_chat.instructions).to be_empty
    end

    it 'retries Captain JSON responses with boolean public responses' do
      response_one = StructuredOutputPolicySpecResponse.new(
        '{"response":true,"reasoning":"Checked the request.","artifact_ids":[]}'
      )
      response_two = StructuredOutputPolicySpecResponse.new(
        {
          response: 'Готово, обновил сделку.',
          reasoning: 'Проверил результат инструмента и подтвердил обновление.',
          artifact_ids: []
        }.to_json
      )
      retry_chat = StructuredOutputPolicySpecChat.new([response_one, response_two])

      described_class.bind!(chat: retry_chat, schema: Captain::ResponseSchema)

      result = described_class.execute(chat: retry_chat) { retry_chat.ask('Hello') }

      expect(result.content).to include(
        'response' => 'Готово, обновил сделку.',
        'reasoning' => 'Проверил результат инструмента и подтвердил обновление.'
      )
      expect(retry_chat.messages).to contain_exactly(response_two)
    end

    it 'retries Captain JSON responses with schema placeholder public responses' do
      response_one = StructuredOutputPolicySpecResponse.new(
        '{"response":"response","reasoning":"Need to search CRM deals.","artifact_ids":[]}'
      )
      response_two = StructuredOutputPolicySpecResponse.new(
        '{"response":"Нашёл 1 сделку.","reasoning":"Использовал результат CRM-поиска перед ответом.","artifact_ids":[]}'
      )
      retry_chat = StructuredOutputPolicySpecChat.new([response_one, response_two])

      described_class.bind!(chat: retry_chat, schema: Captain::ResponseSchema)

      result = described_class.execute(chat: retry_chat) { retry_chat.ask('Hello') }

      expect(result.content).to include(
        'response' => 'Нашёл 1 сделку.',
        'reasoning' => 'Использовал результат CRM-поиска перед ответом.'
      )
      expect(retry_chat.messages).to contain_exactly(response_two)
    end

    it 'falls back to the final Captain plain text answer after repair attempts are exhausted' do
      response_one = StructuredOutputPolicySpecResponse.new('First plain text response')
      response_two = StructuredOutputPolicySpecResponse.new('Second plain text response')
      response_three = StructuredOutputPolicySpecResponse.new("<think>internal scratchpad</think>\nГотово, обновил сделку.")
      retry_chat = StructuredOutputPolicySpecChat.new([response_one, response_two, response_three])

      described_class.bind!(chat: retry_chat, schema: Captain::ResponseSchema)

      result = described_class.execute(chat: retry_chat) { retry_chat.ask('Hello') }

      expect(result.content).to eq(
        'patient_language' => '',
        'response' => 'Готово, обновил сделку.',
        'response_mode' => 'reply',
        'reasoning' => 'Response generated from the current conversation and available tool results.',
        'artifact_ids' => []
      )
      expect(result.content.keys).to match_array(captain_response_schema_required_keys)
      expect(retry_chat.messages).to contain_exactly(response_three)
    end

    it 'repairs a final Captain plain text answer before falling back' do
      response_one = StructuredOutputPolicySpecResponse.new("<think>internal scratchpad</think>\nГотово, обновил сделку.")
      response_two = StructuredOutputPolicySpecResponse.new('Готово, обновил сделку.')
      response_three = StructuredOutputPolicySpecResponse.new(
        {
          response: 'Готово, обновил сделку.',
          reasoning: 'Проверил результат инструмента и подтвердил обновление.',
          artifact_ids: []
        }.to_json
      )
      retry_chat = StructuredOutputPolicySpecChat.new([response_one, response_two, response_three])

      described_class.bind!(chat: retry_chat, schema: Captain::ResponseSchema)

      result = described_class.execute(chat: retry_chat) { retry_chat.ask('Hello') }

      expect(result.content).to include(
        'response' => 'Готово, обновил сделку.',
        'reasoning' => 'Проверил результат инструмента и подтвердил обновление.'
      )
      expect(retry_chat.instructions.size).to eq(2)
      expect(retry_chat.messages).to contain_exactly(response_three)
    end

    it 'raises ProviderRefusalError immediately on a plain-text safety refusal without repair retries or fallback' do
      refusal_one = StructuredOutputPolicySpecResponse.new("I'm sorry, but I cannot assist with that request.")
      unused_two = StructuredOutputPolicySpecResponse.new('Should never be requested')
      retry_chat = StructuredOutputPolicySpecChat.new([refusal_one, unused_two])

      described_class.bind!(chat: retry_chat, schema: Captain::ResponseSchema)

      expect do
        described_class.execute(chat: retry_chat) { retry_chat.ask('Уролог расписание') }
      end.to raise_error(described_class::ProviderRefusalError, /plain-text safety refusal/)

      expect(retry_chat.instructions).to be_empty
      expect(retry_chat.messages).to be_empty
      expect(events.map(&:name)).to eq(['llm.schema.invalid'])
      expect(events.first.payload).to include('provider_refusal' => true, 'schema_name' => 'Captain::ResponseSchema')
    end

    it 'raises ProviderRefusalError immediately on a JSON-wrapped safety refusal without repair retries' do
      json_refusal = StructuredOutputPolicySpecResponse.new(
        {
          patient_language: 'ru',
          response: 'I’m sorry, but I cannot assist with that request.',
          response_mode: 'reply',
          reasoning: 'Safety refusal.',
          artifact_ids: []
        }.to_json
      )
      retry_chat = StructuredOutputPolicySpecChat.new([json_refusal])

      described_class.bind!(chat: retry_chat, schema: Captain::ResponseSchema)

      expect do
        described_class.execute(chat: retry_chat) { retry_chat.ask('Болит в паху, к какому врачу?') }
      end.to raise_error(described_class::ProviderRefusalError, /structured safety refusal/)

      expect(retry_chat.instructions).to be_empty
      expect(retry_chat.messages).to be_empty
      expect(events.map(&:name)).to eq(['llm.schema.invalid'])
      expect(events.first.payload).to include('provider_refusal' => true)
    end

    it 'raises ProviderRefusalError immediately when the provider stops with content_filter finish_reason' do
      raw_response = Struct.new(:body).new({ 'choices' => [{ 'finish_reason' => 'content_filter' }] })
      filtered = StructuredOutputPolicySpecResponse.new('', raw: raw_response)
      retry_chat = StructuredOutputPolicySpecChat.new([filtered])

      described_class.bind!(chat: retry_chat, schema: Captain::ResponseSchema)

      expect do
        described_class.execute(chat: retry_chat) { retry_chat.ask('Вопрос врачу') }
      end.to raise_error(described_class::ProviderRefusalError, /finish_reason=content_filter/)

      expect(retry_chat.instructions).to be_empty
      expect(retry_chat.messages).to be_empty
    end

    it 'raises ProviderRefusalError when finish_reason is stop but native_finish_reason or message.refusal signals refusal' do
      native_raw = Struct.new(:body).new({ 'choices' => [{ 'finish_reason' => 'stop', 'native_finish_reason' => 'PROHIBITED_CONTENT' }] })
      native_filtered = StructuredOutputPolicySpecResponse.new('', raw: native_raw)
      native_chat = StructuredOutputPolicySpecChat.new([native_filtered])
      described_class.bind!(chat: native_chat, schema: Captain::ResponseSchema)

      expect do
        described_class.execute(chat: native_chat) { native_chat.ask('Вопрос врачу') }
      end.to raise_error(described_class::ProviderRefusalError, /finish_reason=prohibited_content/)

      refusal_raw = Struct.new(:body).new(
        { 'choices' => [{ 'finish_reason' => 'stop', 'message' => { 'content' => nil, 'refusal' => "I'm sorry, I cannot assist." } }] }
      )
      explicit_refusal = StructuredOutputPolicySpecResponse.new(nil, raw: refusal_raw)
      refusal_chat = StructuredOutputPolicySpecChat.new([explicit_refusal])
      described_class.bind!(chat: refusal_chat, schema: Captain::ResponseSchema)

      expect do
        described_class.execute(chat: refusal_chat) { refusal_chat.ask('Вопрос врачу') }
      end.to raise_error(described_class::ProviderRefusalError, /explicit refusal payload/)
    end

    it 'raises ProviderRefusalError on streamed stop info captured by OpenRouterServerToolsPatch and on CouncilEditor reply key' do
      streamed = StructuredOutputPolicySpecResponse.new('')
      Llm::OpenRouterServerToolsPatch.attach_stop_info!(streamed, finish_reasons: %w[content_filter], refusal: nil)
      stream_chat = StructuredOutputPolicySpecChat.new([streamed])
      described_class.bind!(chat: stream_chat, schema: Captain::ResponseSchema)

      expect do
        described_class.execute(chat: stream_chat) { stream_chat.ask('Вопрос врачу') }
      end.to raise_error(described_class::ProviderRefusalError, /finish_reason=content_filter/)

      council_schema = Class.new(RubyLLM::Schema) { string :reply }
      council_refusal = StructuredOutputPolicySpecResponse.new({ reply: "I'm sorry, but I cannot assist with that request." }.to_json)
      council_chat = StructuredOutputPolicySpecChat.new([council_refusal])
      described_class.bind!(chat: council_chat, schema: council_schema)

      expect do
        described_class.execute(chat: council_chat) { council_chat.ask('Собрать ответ консилиума') }
      end.to raise_error(described_class::ProviderRefusalError, /structured safety refusal/)
    end

    it 'raises instead of returning an earlier plain-text response after tool-transport exhaustion (H4)' do
      tool_chat_class = Class.new(StructuredOutputPolicySpecChat) do
        attr_reader :tools

        def initialize(responses)
          super(responses)
          @tools = { search_slots: Object.new }
          @model = Struct.new(:id).new('deepseek/deepseek-v4.1-flash-1017')
        end

        def with_tool(tool)
          @tools[tool.name.to_sym] = tool
          self
        end

        def with_params(**_params)
          self
        end
      end

      plain_text = StructuredOutputPolicySpecResponse.new('Неструктурированный текст первой попытки')
      chat = tool_chat_class.new([plain_text])
      described_class.bind!(chat: chat, schema: Captain::ResponseSchema)

      attempts = 0
      expect do
        described_class.execute(chat: chat) do
          attempts += 1
          next plain_text if attempts == 1

          raise described_class::InvalidStructuredOutputError, 'Invalid tool payload'
        end
      end.to raise_error(described_class::InvalidStructuredOutputError)
      expect(attempts).to eq(3)
    end

    it 'uses a fixed PII-free error message for JSON::ParserError in exceptions, repair prompts, and events (H6)' do
      events = []
      sub = ActiveSupport::Notifications.subscribe(/^llm\.schema\./) do |*args|
        events << ActiveSupport::Notifications::Event.new(*args)
      end

      chat = StructuredOutputPolicySpecChat.new([])
      described_class.bind!(chat: chat, schema: Captain::ResponseSchema)
      secret_fragment = 'SECRET_PATIENT_NOTE_9988'
      valid_json = {
        patient_language: 'ru', response: 'Готово.', response_mode: 'reply', reasoning: 'Ок.', artifact_ids: []
      }.to_json
      calls = 0

      result = described_class.execute(chat: chat) do
        calls += 1
        raise JSON::ParserError, %(unexpected token at '{"response":"#{secret_fragment}') if calls == 1

        StructuredOutputPolicySpecResponse.new(valid_json)
      end

      expect(result.content['response']).to eq('Готово.')
      expect(chat.instructions.join(' ')).not_to include(secret_fragment)
      expect(events.map(&:payload).to_json).not_to include(secret_fragment)
    ensure
      ActiveSupport::Notifications.unsubscribe(sub) if sub
    end
  end
end
