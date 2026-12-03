# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Llm::ChatClient do
  let(:chat) { instance_double(RubyLLM::Chat) }
  let(:context) { instance_double(RubyLLM::Context, chat: chat) }
  let(:chat_model) { instance_double('RubyLLM::Model::Info', id: 'gpt-4.1-mini') }

  before do
    allow(chat).to receive(:model).and_return(chat_model)
    allow(chat).to receive(:params).and_return({})
  end

  describe '.build' do
    before do
      allow(chat).to receive(:with_temperature).and_return(chat)
      allow(chat).to receive(:with_params).and_return(chat)
      allow(chat).to receive(:with_headers).and_return(chat)
      allow(chat).to receive(:with_thinking).and_return(chat)
      allow(RubyLLM).to receive(:chat).and_return(chat)
    end

    ['openai/gpt-oss-20b', 'openai.gpt-oss-20b-1:0', 'openai.gpt-oss-safeguard-20b', ' openai/gpt-oss-20b '].each do |retired|
      it "rejects retired explicit model #{retired} before creating a provider chat" do
        expect(RubyLLM).not_to receive(:chat)
        expect(context).not_to receive(:chat)

        expect { described_class.build(context: context, model: retired) }.to raise_error(RubyLLM::ConfigurationError, /retired/)
      end
    end

    it 'rejects a retired model on a supplied chat even when the explicit model is supported' do
      allow(chat_model).to receive(:id).and_return('openai/gpt-oss-20b')
      expect(chat).not_to receive(:with_params)

      expect { described_class.build(chat: chat, model: 'openai/gpt-6-luna') }.to raise_error(RubyLLM::ConfigurationError, /retired/)
    end

    it 'rejects a retired fallback stored on a supplied chat' do
      allow(chat).to receive(:params).and_return(models: ['openai/gpt-6-luna', 'openai/gpt-oss-safeguard-20b'])
      expect(chat).not_to receive(:with_params)

      expect { described_class.build(chat: chat, model: 'openai/gpt-6-luna') }.to raise_error(RubyLLM::ConfigurationError, /retired/)
    end

    it 'builds a global chat and applies temperature' do
      expect(RubyLLM).to receive(:chat).with(model: 'gpt-4').and_return(chat)
      expect(chat).to receive(:with_temperature).with(0.3).and_return(chat)

      result = described_class.build(model: 'gpt-4', temperature: 0.3)

      expect(result).to eq(chat)
    end

    it 'builds a context chat and applies params' do
      expect(context).to receive(:chat).with(model: 'gpt-4').and_return(chat)
      expect(chat).to receive(:with_params).with(response_format: { type: 'json_object' }).and_return(chat)

      result = described_class.build(
        context: context,
        model: 'gpt-4',
        params: { response_format: { type: 'json_object' } }
      )

      expect(result).to eq(chat)
    end

    it 'applies custom headers when provided' do
      expect(RubyLLM).to receive(:chat).with(model: 'gpt-4').and_return(chat)
      expect(chat).to receive(:with_headers).with('X-Test' => 'value').and_return(chat)

      result = described_class.build(
        model: 'gpt-4',
        headers: { 'X-Test' => 'value' }
      )

      expect(result).to eq(chat)
    end

    it 'adds OpenRouter attribution headers for OpenRouter models' do
      allow(Llm::Models).to receive(:runtime_supported?).with('openai/gpt-4o').and_return(true)
      allow(Llm::Config).to receive(:provider_for_model).with('openai/gpt-4o').and_return('openrouter')

      expect(RubyLLM).to receive(:chat).with(
        model: 'openai/gpt-4o',
        provider: 'openrouter',
        assume_model_exists: true
      ).and_return(chat)
      expect(chat).to receive(:with_headers).with(
        hash_including(
          'HTTP-Referer' => Llm::OpenRouterHeaders.attribution_headers['HTTP-Referer'],
          'X-OpenRouter-Title' => 'OneLink'
        )
      ).and_return(chat)

      expect(described_class.build(model: 'openai/gpt-4o')).to eq(chat)
    end

    it 'does not let caller headers override official OpenRouter attribution headers' do
      allow(Llm::Models).to receive(:runtime_supported?).with('openai/gpt-4o').and_return(true)
      allow(Llm::Config).to receive(:provider_for_model).with('openai/gpt-4o').and_return('openrouter')

      expect(RubyLLM).to receive(:chat).with(
        model: 'openai/gpt-4o',
        provider: 'openrouter',
        assume_model_exists: true
      ).and_return(chat)
      expect(chat).to receive(:with_headers).with(
        hash_including(
          'HTTP-Referer' => Llm::OpenRouterHeaders.attribution_headers['HTTP-Referer'],
          'X-OpenRouter-Title' => 'OneLink',
          'X-Test' => 'value'
        )
      ).and_return(chat)

      described_class.build(
        model: 'openai/gpt-4o',
        headers: {
          'HTTP-Referer' => 'https://spoofed.example',
          'X-OpenRouter-Title' => 'Spoofed',
          'X-Test' => 'value'
        }
      )
    end

    it 'applies thinking options when provided' do
      expect(RubyLLM).to receive(:chat).with(model: 'gpt-5.1').and_return(chat)
      expect(chat).to receive(:with_thinking).with(effort: 'high').and_return(chat)

      result = described_class.build(
        model: 'gpt-5.1',
        thinking: { effort: 'high' }
      )

      expect(result).to eq(chat)
    end

    it 'requires OpenRouter providers to support reasoning parameters when thinking is enabled' do
      openrouter_model = instance_double('RubyLLM::Model::Info', id: 'deepseek/deepseek-v4-pro', provider: 'openrouter')

      allow(Llm::Models).to receive(:supports?).and_call_original
      allow(Llm::Models).to receive(:supports?).with('deepseek/deepseek-v4-pro', :reasoning, account: nil).and_return(true)
      allow(Llm::Models).to receive(:runtime_supported?).with('deepseek/deepseek-v4-pro').and_return(false)
      allow(chat).to receive(:model).and_return(openrouter_model)
      allow(chat).to receive(:params).and_return(provider: { allow_fallbacks: true })

      expect(RubyLLM).to receive(:chat).with(model: 'deepseek/deepseek-v4-pro').and_return(chat)
      expect(chat).to receive(:with_params) do |**params|
        expect(params).to include(
          models: start_with('deepseek/deepseek-v4-pro'),
          provider: include(
            allow_fallbacks: true,
            data_collection: 'deny',
            require_parameters: true
          )
        )
        chat
      end
      expect(chat).to receive(:with_thinking).with(effort: 'medium').and_return(chat)

      result = described_class.build(
        model: 'deepseek/deepseek-v4-pro',
        thinking: { effort: 'medium' }
      )

      expect(result).to eq(chat)
    end

    it 'applies OpenRouter reasoning params to existing chats using the explicit model option' do
      allow(Llm::Models).to receive(:supports?).and_call_original
      allow(Llm::Models).to receive(:supports?).with('openai/gpt-5.4', :reasoning, account: nil).and_return(true)
      allow(Llm::Models).to receive(:provider_for).with('openai/gpt-5.4', account: nil).and_return('openrouter')
      allow(chat).to receive(:model).and_return(nil)
      allow(chat).to receive(:params).and_return({})

      expect(RubyLLM).not_to receive(:chat)
      expect(chat).to receive(:with_params).with(
        models: start_with('openai/gpt-5.4'),
        provider: include(require_parameters: true)
      ).and_return(chat)
      expect(chat).to receive(:with_thinking).with(effort: 'medium').and_return(chat)

      described_class.build(
        chat: chat,
        model: 'openai/gpt-5.4',
        thinking: { effort: 'medium' }
      )
    end

    it 'builds Anthropic chats with explicit provider fallback when the registry lacks the model id' do
      allow(Llm::Models).to receive(:registry_known?).with('claude-sonnet-4-6').and_return(false)

      expect(RubyLLM).to receive(:chat).with(
        model: 'claude-sonnet-4-6',
        provider: 'anthropic',
        assume_model_exists: true
      ).and_return(chat)

      result = described_class.build(model: 'claude-sonnet-4-6')

      expect(result).to eq(chat)
    end

    it 'builds OpenRouter chats with explicit provider even for dynamically discovered models' do
      allow(Llm::Models).to receive(:runtime_supported?).with('openai/gpt-4o').and_return(true)
      allow(Llm::Config).to receive(:provider_for_model).with('openai/gpt-4o').and_return('openrouter')

      expect(RubyLLM).to receive(:chat).with(
        model: 'openai/gpt-4o',
        provider: 'openrouter',
        assume_model_exists: true
      ).and_return(chat)

      result = described_class.build(model: 'openai/gpt-4o')

      expect(result).to eq(chat)
    end

    it 'builds OpenRouter context chats with explicit provider for Captain runtime models' do
      allow(Llm::Models).to receive(:runtime_supported?).with('deepseek/deepseek-v3.2').and_return(true)
      allow(Llm::Config).to receive(:provider_for_model).with('deepseek/deepseek-v3.2').and_return('openrouter')

      expect(context).to receive(:chat).with(
        model: 'deepseek/deepseek-v3.2',
        provider: 'openrouter',
        assume_model_exists: true
      ).and_return(chat)

      result = described_class.build(context: context, model: 'deepseek/deepseek-v3.2')

      expect(result).to eq(chat)
    end

    it 'reuses an existing chat instance when provided' do
      expect(RubyLLM).not_to receive(:chat)
      expect(context).not_to receive(:chat)

      result = described_class.build(chat: chat, model: 'ignored')

      expect(result).to eq(chat)
    end

    it 'raises when thinking is requested for a model without reasoning support' do
      expect do
        described_class.build(
          model: 'gpt-4.1-mini',
          thinking: { effort: 'high' }
        )
      end.to raise_error(Llm::CapabilityPolicy::UnsupportedCapabilityError, /thinking/)
    end
  end

  %i[ask complete].each do |method|
    it "rejects a retired supplied chat before #{method}, even when an explicit model masks it" do
      allow(chat_model).to receive(:id).and_return('openai.gpt-oss-20b-1:0')
      expect(chat).not_to receive(method)
      arguments = method == :ask ? [chat, 'Synthetic text'] : [chat]

      expect { described_class.public_send(method, *arguments, model: 'openai/gpt-6-luna') }
        .to raise_error(RubyLLM::ConfigurationError, /retired/)
    end

    it "rejects a retired fallback stored on a supplied chat before #{method}" do
      allow(chat).to receive(:params).and_return('models' => ['openai/gpt-oss-safeguard-20b'])
      expect(chat).not_to receive(method)
      arguments = method == :ask ? [chat, 'Synthetic text'] : [chat]

      expect { described_class.public_send(method, *arguments, model: 'openai/gpt-6-luna') }
        .to raise_error(RubyLLM::ConfigurationError, /retired/)
    end
  end

  describe '.complete' do
    it 'gives its block to the chat, so that the continuation streams' do
      pieces = []
      expect(chat).to receive(:complete).and_yield(:piece)

      described_class.complete(chat) { |piece| pieces << piece }

      expect(pieces).to eq([:piece])
    end

    it 'continues existing history through structured output policy without adding a user turn' do
      history = [RubyLLM::Message.new(role: :user, content: 'Already present')]
      response = RubyLLM::Message.new(role: :assistant, content: 'Done')
      allow(chat).to receive(:messages).and_return(history)
      expect(chat).not_to receive(:ask)
      expect(chat).not_to receive(:add_message)
      expect(chat).to receive(:complete).once.and_return(response)
      expect(Llm::StructuredOutputPolicy).to receive(:execute).with(chat: chat).and_call_original

      expect(described_class.complete(chat)).to eq(response)
      expect(history.map(&:content)).to eq(['Already present'])
    end

    it 'publishes one outer completion event with response usage and generation metadata' do
      events = []
      subscriber = ActiveSupport::Notifications.subscribe('llm.chat.complete') do |*args|
        events << ActiveSupport::Notifications::Event.new(*args)
      end
      response = double('message', content: 'Synthetic public answer', input_tokens: 5, output_tokens: 7,
                                   thinking_tokens: 3, tool_call?: false, id: 'gen-synthetic-continuation')
      expect(chat).not_to receive(:ask)
      expect(chat).to receive(:complete).once.and_return(response)

      result = described_class.complete(
        chat,
        model: 'openai/gpt-5.4-mini',
        observability: { feature: 'captain_agent', account_id: 1, assistant_id: 17, conversation_record_id: 25 }
      )

      expect(result).to eq(response)
      expect(events.size).to eq(1)
      expect(events.first.payload).to include(
        'assistant_id' => 17,
        'conversation_id' => 25,
        'model' => 'openai/gpt-5.4-mini',
        'status' => 'success',
        'prompt_tokens' => 5,
        'completion_tokens' => 7,
        'thinking_tokens' => 3,
        'total_tokens' => 12,
        'openrouter_generation_id' => 'gen-synthetic-continuation'
      )
      expect(events.first.payload.to_json).not_to include('Synthetic public answer')
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    it 'records a failed continuation and propagates the provider error without asking again' do
      events = []
      subscriber = ActiveSupport::Notifications.subscribe('llm.chat.complete') do |*args|
        events << ActiveSupport::Notifications::Event.new(*args)
      end
      expect(chat).not_to receive(:ask)
      expect(chat).to receive(:complete).once.and_raise(StandardError, 'Synthetic provider failure')

      expect do
        described_class.complete(chat, model: 'openai/gpt-5.4-mini', observability: { feature: 'captain_agent' })
      end.to raise_error(StandardError, 'Synthetic provider failure')
      expect(events.size).to eq(1)
      expect(events.first.payload).to include('status' => 'error', 'error' => true, 'error_class' => 'StandardError')
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    it 'keeps a successful continuation when response observability fails' do
      response = double('message', content: 'Done', input_tokens: 5, output_tokens: 7, tool_call?: false)
      expect(chat).to receive(:complete).once.and_return(response)
      allow(Llm::ObservabilityPayload).to receive(:attach_chat_response!).and_raise(SystemStackError, 'Synthetic stack failure')

      expect(described_class.complete(chat, model: 'openai/gpt-5.4-mini', observability: { feature: 'captain_agent' })).to eq(response)
    end

    it 'persists completion usage through the real event subscriber without a provider call' do
      account = create(:account)
      assistant = create(:captain_assistant, account: account)
      conversation = create(:conversation, account: account)
      response = double('message', content: 'Synthetic public answer', input_tokens: 9, output_tokens: 4,
                                   tool_call?: false, id: 'gen-synthetic-ledger-continuation')
      expect(chat).not_to receive(:ask)
      expect(chat).to receive(:complete).once.and_return(response)
      expect(Llm::OpenRouterGenerationClient).not_to receive(:fetch)
      allow(Llm::Monitoring::OtelEventExporter).to receive(:export_notification)
      Llm::EventSubscriber.install!

      expect do
        described_class.complete(
          chat,
          model: 'openai/gpt-5.4-mini',
          observability: {
            feature: 'captain_agent', account_id: account.id, assistant_id: assistant.id,
            conversation_record_id: conversation.id, conversation_display_id: conversation.display_id
          }
        )
      end.to change { LlmUsageEvent.where(account_id: account.id, event_name: 'llm.chat.complete').count }.by(1)

      usage = LlmUsageEvent.where(account_id: account.id, event_name: 'llm.chat.complete').last
      expect(usage).to have_attributes(prompt_tokens: 9, completion_tokens: 4, total_tokens: 13,
                                      generation_id: 'gen-synthetic-ledger-continuation', requested_model: 'openai/gpt-5.4-mini')
      expect(usage.metadata).to include('assistant_id' => assistant.id, 'conversation_id' => conversation.id)
      expect(usage.metadata.to_json).not_to include('Synthetic public answer')
    ensure
      Llm::EventSubscriber.uninstall!
    end
  end

  describe '.ask' do
    it 'asks with plain content directly' do
      expect(chat).to receive(:ask).with('Hello')

      described_class.ask(chat, 'Hello')
    end

    it 'gives its block to the chat, so that the answer streams, for plain text and for content with attachments' do
      allow(chat).to receive(:model).and_return(chat_model)
      pieces = []
      expect(chat).to receive(:ask).with('Hello').and_yield(:plain)
      expect(chat).to receive(:ask).with('Describe this', with: [instance_of(URI::HTTPS)]).and_yield(:attached)

      described_class.ask(chat, 'Hello') { |piece| pieces << piece }
      described_class.ask(chat, RubyLLM::Content.new('Describe this', ['https://example.com/image.png'])) { |piece| pieces << piece }

      expect(pieces).to eq(%i[plain attached])
    end

    it 'asks with multimodal content attachments when present' do
      allow(chat).to receive(:model).and_return(chat_model)
      content = RubyLLM::Content.new('Describe this', ['https://example.com/image.png'])

      expect(chat).to receive(:ask).with(
        'Describe this',
        with: [instance_of(URI::HTTPS)]
      )

      described_class.ask(chat, content)
    end

    it 'preserves non-string attachment sources for RubyLLM multimodal uploads' do
      allow(chat).to receive(:model).and_return(chat_model)
      io = StringIO.new('file-bytes')
      content = RubyLLM::Content.new('Process this file', [io])

      expect(chat).to receive(:ask).with('Process this file', with: [io])

      described_class.ask(chat, content)
    end

    it 'asks with text only when RubyLLM::Content has no attachments' do
      content = RubyLLM::Content.new('Just text')

      expect(chat).to receive(:ask).with('Just text')

      described_class.ask(chat, content)
    end

    it 'publishes a chat completion event when observability payload is provided' do
      events = []
      subscriber = ActiveSupport::Notifications.subscribe('llm.chat.complete') do |*args|
        events << ActiveSupport::Notifications::Event.new(*args)
      end
      response = double(
        'message',
        content: 'Hello back',
        input_tokens: 5,
        output_tokens: 7,
        thinking_tokens: 3,
        tool_call?: false
      )
      allow(chat).to receive(:model).and_return(chat_model)
      allow(chat).to receive(:ask).with('Hello').and_return(response)

      result = described_class.ask(
        chat,
        'Hello',
        observability: { feature: 'copilot', account_id: 1 }
      )

      expect(result).to eq(response)
      expect(events.last.payload).to include(
        'feature' => 'copilot',
        'account_id' => 1,
        'model' => 'gpt-4.1-mini',
        'status' => 'success',
        'prompt_tokens' => 5,
        'completion_tokens' => 7,
        'thinking_tokens' => 3,
        'total_tokens' => 12
      )
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    it 'does not fail a successful chat response when success observability overflows the stack' do
      events = []
      subscriber = ActiveSupport::Notifications.subscribe('llm.chat.complete') do |*args|
        events << ActiveSupport::Notifications::Event.new(*args)
      end
      response = double('message', content: 'Hello back', input_tokens: 5, output_tokens: 7, tool_call?: false)
      allow(chat).to receive(:model).and_return(chat_model)
      allow(chat).to receive(:ask).with('Hello').and_return(response)
      allow(Llm::ObservabilityPayload).to receive(:attach_chat_response!).and_raise(SystemStackError.new('stack level too deep'))

      result = described_class.ask(
        chat,
        'Hello',
        observability: { feature: 'captain_agent', account_id: 1 }
      )

      expect(result).to eq(response)
      expect(events.last.payload).to include(
        'status' => 'success',
        'error' => false,
        'observability_error_class' => 'SystemStackError',
        'observability_error_phase' => 'chat_response'
      )
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    it 'publishes OpenRouter routing metadata stored on stateful chats' do
      events = []
      subscriber = ActiveSupport::Notifications.subscribe('llm.chat.complete') do |*args|
        events << ActiveSupport::Notifications::Event.new(*args)
      end
      response = double('message', content: 'Hello back', input_tokens: 5, output_tokens: 7, tool_call?: false)
      allow(chat).to receive(:model).and_return(instance_double('RubyLLM::Model::Info', id: 'openai/gpt-5.4-mini'))
      allow(chat).to receive(:ask).with('Hello').and_return(response)
      Llm::OpenRouterRequestPolicy.tag!(
        chat,
        feature: :captain_agent,
        model: 'openai/gpt-5.4-mini',
        routing_metadata: {
          requested_model: 'openai/gpt-5.4-mini',
          routing_profile: 'exacto',
          openrouter_provider_order: ['OpenAI'],
          openrouter_require_parameters: true
        }
      )

      described_class.ask(chat, 'Hello')

      expect(events.last.payload).to include(
        'provider' => 'openrouter',
        'feature' => 'captain_agent',
        'requested_model' => 'openai/gpt-5.4-mini',
        'routing_profile' => 'exacto',
        'openrouter_provider_order' => ['OpenAI'],
        'openrouter_require_parameters' => true,
        'status' => 'success'
      )
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    it 'raises when image content is sent to a model without image input support' do
      allow(chat).to receive(:model).and_return(instance_double('RubyLLM::Model::Info', id: 'whisper-1'))
      content = RubyLLM::Content.new('Describe this', ['https://example.com/image.png'])

      expect do
        described_class.ask(chat, content)
      end.to raise_error(Llm::CapabilityPolicy::UnsupportedCapabilityError, /image inputs/)
    end

    it 'strips missing history attachments and retries when Faraday::ResourceNotFound is raised during ask' do
      stale_content = RubyLLM::Content.new('', ['https://example.com/expired_sticker.png'])
      history_msg = Struct.new(:content).new(stale_content)
      messages = [history_msg]
      allow(chat).to receive(:messages).and_return(messages)
      calls = 0
      allow(chat).to receive(:ask) do |arg|
        calls += 1
        raise Faraday::ResourceNotFound, 'the server responded with status 404' if calls == 1

        "Recovered: #{arg}"
      end

      result = described_class.ask(chat, 'Hello after sticker')

      expect(result).to eq('Recovered: Hello after sticker')
      expect(stale_content.attachments).to be_empty
      expect(stale_content.text).to eq('Message without content')
    end

    it 'strips both expired history attachments and current attachments on 404 retry (H8)' do
      stale_pdf = RubyLLM::Content.new('Old PDF', ['https://example.com/expired.pdf'])
      history_msg = Struct.new(:content).new(stale_pdf)
      messages = [history_msg]
      allow(chat).to receive(:messages).and_return(messages)
      fresh_image = RubyLLM::Content.new('New image', ['https://example.com/fresh.png'])
      calls = 0
      allow(chat).to receive(:ask) do |arg|
        calls += 1
        raise Faraday::ResourceNotFound, 'the server responded with status 404' if calls == 1

        "Recovered: #{arg.is_a?(RubyLLM::Content) ? arg.text : arg}"
      end

      result = described_class.ask(chat, fresh_image)

      expect(result).to eq('Recovered: New image')
      expect(calls).to eq(2)
      expect(stale_pdf.attachments).to be_empty
    end
  end
end
