# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::Runtime::VolatilePromptInjector do
  let(:account) { create(:account) }
  let(:assistant) do
    create(
      :captain_assistant,
      account: account,
      description: 'Клиника на проспекте Алии Молдагуловой, 12. Телефон регистратуры: +7 701 758 55 21.'
    )
  end
  let(:conversation_a) { create(:conversation, account: account) }
  let(:conversation_b) { create(:conversation, account: account) }
  let(:fake_chat_class) do
    Class.new do
      attr_reader :messages, :instructions

      def initialize
        @messages = []
        @instructions = nil
      end

      def with_instructions(value)
        @instructions = value
        self
      end

      def with_tools(*, **) = self
      def with_schema(*) = self
      def with_params(**) = self
      def with_headers(**) = self
      def with_temperature(*) = self
      def after_message(&) = self
      def model = 'openai/gpt-6-luna'

      def add_message(attrs)
        msg = attrs.is_a?(RubyLLM::Message) ? attrs : RubyLLM::Message.new(attrs)
        @messages << msg
        msg
      end

      def ask(content, with: nil)
        stored = with.present? ? RubyLLM::Content.new(content, with) : content
        add_message(role: :user, content: stored)
        add_message(role: :assistant, content: 'Draft answer')
      end

      def complete
        add_message(role: :assistant, content: 'Completed answer')
      end
    end
  end

  def build_run_context(conversation:, clock:, contact:, extras: {})
    runtime = Captain::AgentRunContext.new(scope: Captain::ChannelScope.for_conversation(conversation), conversation: conversation)
    ctx = {
      state: {
        account_id: account.id,
        assistant_id: assistant.id,
        source: 'reply_suggestion',
        runtime_clock: clock,
        conversation: { id: conversation.id, display_id: conversation.display_id },
        contact: contact
      },
      staff_reply_signature: extras.fetch(:staff_signature, ''),
      suggestion_preload: { faq: extras.fetch(:faq_matches, []) },
      conversation_history: extras.fetch(:history, []),
      patient_language: 'ru'
    }
    runtime.prepare(ctx)
    ctx
  end

  before do
    allow(Llm::Models).to receive(:model_config).and_return('supported_parameters' => %w[temperature max_tokens])
    allow(Llm::CapabilityPolicy).to receive(:ensure_chat_features_supported!)
    allow(Llm::CapabilityPolicy).to receive(:ensure_input_supported!)
    allow(Llm::OpenRouterRequestPolicy).to receive(:require_parameters!)
    allow(Llm::StructuredOutputPolicy).to receive(:bind!)
    allow(Llm::StructuredOutputPolicy).to receive(:execute).and_yield
  end

  context 'when running two patients across different minutes, signatures and FAQs' do
    let(:chat_a) { fake_chat_class.new }
    let(:chat_b) { fake_chat_class.new }
    let(:observed_asks) { [] }
    let(:ctx_a) do
      build_run_context(
        conversation: conversation_a,
        clock: { now_utc: '2026-11-27T05:10:00Z', timezone: 'Asia/Almaty' },
        contact: { id: 101, name: 'Ирина Павлова', phone_number: '+77010000101' },
        extras: {
          staff_signature: 'С уважением, Алина',
          faq_matches: [{ question: 'Цена МРТ?', answer: '15 000 тг', score: 0.91 }]
        }
      )
    end
    let(:ctx_b) do
      build_run_context(
        conversation: conversation_b,
        clock: { now_utc: '2026-11-27T05:17:00Z', timezone: 'Asia/Almaty' },
        contact: { id: 202, name: 'Марат Сериков', phone_number: '+77070000202' },
        extras: {
          staff_signature: 'С уважением, Данияр',
          faq_matches: [{ question: 'График работы?', answer: '08:00-20:00', score: 0.88 }]
        }
      )
    end
    let(:runner) { Captain::Runtime::Runner.new }

    before do
      chats = [chat_a, chat_b]
      allow(Llm::Runtime).to receive(:build_chat) { chats.shift }
      allow(Llm::Runtime).to receive(:ask).and_wrap_original do |_orig, chat, content, **_opts|
        observed_asks << { content: content, static_prefix: Llm::OutboundIinRedactor.static_system_prefix? }
        chat.ask(content)
      end
    end

    it 'keeps messages[0] byte-identical across different patients, minutes, staff signatures and FAQs' do
      runner.run(assistant.agent(suggestion_tools: true), 'Сколько стоит МРТ?', context: ctx_a, account: account)
      runner.run(assistant.agent(suggestion_tools: true), 'Вы работаете в субботу?', context: ctx_b, account: account)

      expect(chat_a.instructions).to eq(chat_b.instructions)
      expect(chat_a.instructions).to include('проспекте Алии Молдагуловой', '+7 701 758 55 21')
      expect(chat_a.instructions).not_to include(
        '# Now', '# Patient', '# Staff signature', '# Possibly relevant FAQ', 'Ирина Павлова', 'Алина'
      )
      expect(observed_asks.map { |entry| entry[:static_prefix] }).to eq([true, true])
    end

    it 'delivers volatile context in the outbound user turn without leaking it into history or MessageExtractor' do
      result_a = runner.run(assistant.agent(suggestion_tools: true), 'Сколько стоит МРТ?', context: ctx_a, account: account)
      result_b = runner.run(assistant.agent(suggestion_tools: true), 'Вы работаете в субботу?', context: ctx_b, account: account)

      expect(observed_asks[0][:content]).to include(
        '# Staff signature', 'Алина', '# Now', '# Patient', 'Ирина Павлова', '# Possibly relevant FAQ', 'Сколько стоит МРТ?'
      )
      expect(observed_asks[1][:content]).to include(
        '# Staff signature', 'Данияр', '# Now', '# Patient', 'Марат Сериков', '# Possibly relevant FAQ', 'Вы работаете в субботу?'
      )
      expect(result_a.context[:conversation_history].find { |m| m[:role] == :user }[:content]).to eq('Сколько стоит МРТ?')
      expect(result_b.context[:conversation_history].find { |m| m[:role] == :user }[:content]).to eq('Вы работаете в субботу?')
      extracted_json = Captain::Runtime::MessageExtractor.extract_messages(chat_a, assistant.agent).to_json
      expect(extracted_json).not_to include('# Now', '# Patient', '# Staff signature')
    end
  end

  it 'injects volatile transiently on complete (input_already_in_history) and restores original user message even on error' do
    chat = fake_chat_class.new
    observed_user_during_complete = nil

    allow(Llm::Runtime).to receive(:build_chat).and_return(chat)
    allow(Llm::Runtime).to receive(:complete) do |target_chat, **_opts|
      observed_user_during_complete = target_chat.messages.reverse.find { |m| m.role == :user }&.content
      raise StandardError, 'synthetic provider boom'
    end

    ctx = build_run_context(
      conversation: conversation_a,
      clock: { now_utc: '2026-11-27T05:10:00Z', timezone: 'Asia/Almaty' },
      contact: { id: 101, name: 'Ирина Павлова', phone_number: '+77010000101' },
      extras: {
        staff_signature: 'С уважением, Алина',
        history: [{ role: :user, content: 'Запишите на завтра' }]
      }
    )

    result = Captain::Runtime::Runner.new.run(assistant.agent(suggestion_tools: true), 'Запишите на завтра', context: ctx, account: account)

    expect(result.error).to be_a(StandardError)
    expect(observed_user_during_complete).to include('# Now', '# Patient', 'Ирина Павлова', 'Запишите на завтра')
    expect(chat.messages.find { |m| m.role == :user }.content).to eq('Запишите на завтра')
  end

  it 'preserves attachments on multimodal RubyLLM::Content inputs and restores clean content after ask' do
    chat = fake_chat_class.new
    observed_ask = nil
    allow(Llm::Runtime).to receive(:build_chat).and_return(chat)
    allow(Llm::Runtime).to receive(:ask) do |target_chat, content, **_opts|
      observed_ask = content
      target_chat.ask(content.text, with: content.attachments.map(&:source))
    end

    ctx = build_run_context(
      conversation: conversation_a,
      clock: { now_utc: '2026-11-27T05:10:00Z', timezone: 'Asia/Almaty' },
      contact: { id: 101, name: 'Ирина Павлова', phone_number: '+77010000101' }
    )
    input = RubyLLM::Content.new('Посмотрите направление', ['https://example.com/referral.png'])

    result = Captain::Runtime::Runner.new.run(assistant.agent(suggestion_tools: true), input, context: ctx, account: account)

    expect(observed_ask).to be_a(RubyLLM::Content)
    expect(observed_ask.text).to include('# Now', '# Patient', 'Посмотрите направление')
    expect(observed_ask.attachments.map { |a| a.source.to_s }).to eq(['https://example.com/referral.png'])
    user_entry = result.context[:conversation_history].find { |m| m[:role] == :user }
    expected_parts = [
      { type: 'text', text: 'Посмотрите направление' },
      { type: 'image_url', image_url: { url: 'https://example.com/referral.png' } }
    ]
    expect(user_entry[:content]).to eq(expected_parts)
  end

  it 'sets assistant_id on Agentable#agent and falls back to acting_assistant_id in ChatFactory#request_assistant' do
    expect(assistant.agent.assistant_id).to eq(assistant.id)

    scenario = create(:captain_scenario, account: account, assistant: assistant, title: 'Triage', description: 'Desc', instruction: 'Rules')
    expect(scenario.agent.assistant_id).to eq(assistant.id)

    plain_agent = Captain::Runtime::Agent.new(name: 'specialist', model: 'openai/gpt-6-luna')
    wrapper = Captain::Runtime::RunContext.new(
      { acting_assistant_id: assistant.id, state: { account_id: account.id } }
    )
    resolved = Captain::Runtime::ChatFactory.send(:request_assistant, plain_agent, wrapper, account)
    expect(resolved).to eq(id: assistant.id, account_id: account.id)
  end

  it 'disables static_system_prefix_safe when clinic instructions reference patient fields via field://' do
    patient_field_assistant = create(
      :captain_assistant,
      account: account,
      description: 'Обращайтесь к пациенту по имени: [$Name](field://contact.name)'
    )
    chat = fake_chat_class.new
    wrapper = Captain::Runtime::RunContext.new(
      {
        state: {
          account_id: account.id,
          assistant_id: patient_field_assistant.id,
          contact: { id: 1, name: 'Ирина Павлова' }
        }
      }
    )

    Captain::Runtime::ChatFactory.send(:configure, chat, patient_field_assistant.agent, wrapper, account: account)

    expect(wrapper.static_system_prefix_safe?).to be(false)
  end

  it 'resets static_system_prefix to false inside ToolWrapper#call so nested tool LLM calls keep full redaction' do
    observed_inside_tool = nil
    tool = Class.new(Captain::Runtime::Tool) do
      params(type: 'object', properties: {}, required: [])
      define_method(:name) { 'nested_probe' }
      define_method(:description) { 'Probe tool' }
      define_method(:metadata) { { read_only: true, risk_level: 'low' } }
      define_method(:perform) do |_ctx, **_args|
        observed_inside_tool = Llm::OutboundIinRedactor.static_system_prefix?
        'ok'
      end
    end.new

    wrapper = Captain::Runtime::RunContext.new(
      {
        current_agent: 'probe',
        captain_v2_bound_tool_ids: ['nested_probe'],
        captain_v2_bound_tool_gate: true
      }
    )
    tool_wrapper = Captain::Runtime::ToolWrapper.new(tool, wrapper)

    Llm::OutboundIinRedactor.with_static_system_prefix do
      expect(Llm::OutboundIinRedactor.static_system_prefix?).to be(true)
      tool_wrapper.call({})
      expect(Llm::OutboundIinRedactor.static_system_prefix?).to be(true)
    end

    expect(observed_inside_tool).to be(false)
  end

  it 'restores the exact asked user message even after repair appends a system instruction and shifts indices (H7)' do
    chat = Struct.new(:messages).new([RubyLLM::Message.new(role: :system, content: 'Static system')])
    volatile = "# Now\n2026-12-04T12:00:00+05:00\n# Patient\nSecretPatientMarker"

    allow(Llm::Runtime).to receive(:ask) do |target_chat, ask_input, **|
      target_chat.messages << RubyLLM::Message.new(role: :user, content: ask_input)
      # Simulate StructuredOutputPolicy calling with_instructions(..., append: true), shifting indices by +1
      target_chat.messages.unshift(RubyLLM::Message.new(role: :system, content: 'Repair instruction'))
      RubyLLM::Message.new(role: :assistant, content: 'ok')
    end

    described_class.ask(chat, 'Сколько стоит приём?', volatile: volatile)

    user_messages = chat.messages.select { |msg| msg.role == :user }
    expect(user_messages.size).to eq(1)
    expect(user_messages.first.content).to eq('Сколько стоит приём?')
    expect(user_messages.first.content).not_to include('SecretPatientMarker')
  end
end
