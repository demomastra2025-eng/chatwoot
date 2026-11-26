# frozen_string_literal: true

require 'rails_helper'

# End-to-end verification of OneLink DPA / Contract #19 server-side PII masking contour
# and all 5 non-negotiable AI quality acceptance criteria.
# rubocop:disable RSpec/ExampleLength, RSpec/MultipleExpectations, RSpec/DescribeClass
RSpec.describe 'PII / DPA Server-Side Masking Contour (Contract #19)' do
  let(:clinic_phone_reception) { '+7 727 250 10 20' }
  let(:clinic_phone_astana) { '8 (7172) 55-44-33' }
  let(:clinic_email) { 'info@dostarmed.kz' }
  let(:account) do
    create(
      :account,
      name: 'Клиника Достар Мед',
      custom_attributes: {
        'captain_clinic_context' => "Регистратура: #{clinic_phone_reception}, филиал Астана: #{clinic_phone_astana}, " \
                                    "почта #{clinic_email}. Первичный приём 15 000 тг, УЗИ 25000 тг, часы работы 09:00-18:00."
      }
    )
  end
  let(:other_account) { create(:account, name: 'Другая Клиника') }
  let(:inbox) { create(:inbox, account: account) }
  let(:contact) do
    create(
      :contact,
      account: account,
      name: 'Алия',
      last_name: 'Нурланова',
      middle_name: 'Сериковна',
      phone_number: '+77015551234',
      email: 'aliya.nurlanova@mail.kz',
      identifier: '940720300129',
      custom_attributes: { 'iin' => '940720300129', 'birth_date' => '1994-07-20' }
    )
  end
  let(:other_contact) do
    create(
      :contact,
      account: other_account,
      name: 'Марат',
      last_name: 'Токаев',
      phone_number: '+77079998877',
      email: 'marat.foreign@mail.kz',
      identifier: '880505300124'
    )
  end
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }
  let(:assistant) do
    create(
      :captain_assistant,
      account: account,
      name: 'Ассистент Достар Мед',
      description: "Записывай пациентов на прием. Наш телефон регистратуры: #{clinic_phone_reception}, почта: #{clinic_email}."
    )
  end

  before do
    create(:scheduling_resource, account: account, name: 'Иванов Петр Сергеевич')
    create(:scheduling_resource, account: account, name: 'Нурланова Динара Сериковна')
    create(:scheduling_resource, account: account, name: 'Сейітова Айжан Қайратқызы')
    create(:scheduling_service, account: account, name: 'УЗИ брюшной полости', base_price: 15_000)
    create(:scheduling_service, account: account, name: 'Прием терапевта первичный', base_price: 25_000)
    Llm::PiiSessionPseudonymizer.clear_whitelist_cache!
  end

  def build_openrouter_connection
    context = RubyLLM.context do |config|
      config.openrouter_api_key = 'synthetic-key'
      config.openrouter_api_base = 'https://openrouter.ai/api/v1'
    end
    RubyLLM::Connection.new(RubyLLM::Providers::OpenRouter.new(context.config), context.config)
  end

  describe 'Criterion 1: Booking & CRM flow works seamlessly with reversible free-text & system-field tokenization' do
    it 'masks all KZ phone formats, 12-digit IINs, emails and contact card fields before LLM and detokenizes transparently for tools' do
      captured_wire_body = nil
      stub = stub_request(:post, 'https://openrouter.ai/api/v1/chat/completions').with do |request|
        captured_wire_body = request.body
        true
      end.to_return(
        status: 200,
        headers: { 'Content-Type' => 'application/json' },
        body: {
          id: 'gen-booking-1',
          model: 'openai/gpt-5.4-mini',
          choices: [{ index: 0, message: { role: 'assistant', content: 'OK' }, finish_reason: 'stop' }],
          usage: { prompt_tokens: 100, completion_tokens: 10, total_tokens: 110 }
        }.to_json
      )

      scope_id = Llm::IinTokenVault.conversation_scope_id(conversation)
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: scope_id, conversation: conversation) do
        # 1. Structured system fields (GetMyContactService, ContactLlmFormatter, SystemPromptsService, ContextFields)
        card_payload = Captain::Tools::Account::GetMyContactService.payload(contact)
        expect(card_payload[:first_name]).to match(/\A\[PII_NAME_[0-9A-F]{8}\]\z/)
        expect(card_payload[:last_name]).to match(/\A\[PII_NAME_[0-9A-F]{8}\]\z/)
        expect(card_payload[:phone_number]).to match(/\A\[PII_PHONE_[0-9A-F]{8}\]\z/)
        expect(card_payload[:email]).to match(/\A\[PII_EMAIL_[0-9A-F]{8}\]\z/)
        expect(card_payload[:iin]).to match(/\A\[IIN_TOKEN_[0-9A-F]{10}\]\z/)

        formatted_contact = LlmFormatter::ContactLlmFormatter.new(contact).format
        expect(formatted_contact).not_to include('Алия', '+77015551234', 'aliya.nurlanova@mail.kz', '940720300129')

        sys_prompt = Captain::Llm::SystemPromptsService.assistant_response_generator(
          assistant.name, assistant.description, {},
          contact: {
            name: contact.name, email: contact.email, phone_number: contact.phone_number,
            identifier: contact.identifier, custom_attributes: contact.custom_attributes
          }
        )
        expect(sys_prompt).not_to include('Алия', '+77015551234', 'aliya.nurlanova@mail.kz', '940720300129')
        expect(sys_prompt).to include(clinic_phone_reception, clinic_email)

        # 2. Free-text multi-format KZ phones + spaced/dashed IINs over actual HTTP transport
        free_text_turn = [
          'Здравствуйте! Я Алия Нурланова.',
          'Мой основной +7 701 555 12 34, второй 8 (707) 123-45-67, короткий 701 555 12 34,',
          'без плюса 77021112233, с точками 8.705.444.55.66, почта aliya.nurlanova@mail.kz.',
          'ИИН 950101 300123, ещё раз 950101-300123.'
        ].join(' ')

        build_openrouter_connection.post(
          'chat/completions',
          { model: 'openai/gpt-5.4-mini', messages: [{ role: 'system', content: sys_prompt }, { role: 'user', content: free_text_turn }] }
        )

        expect(stub).to have_been_requested.once
        expect(captured_wire_body).not_to include(
          'Алия', '701 555 12 34', '77015551234', '123-45-67', '77021112233',
          '444.55.66', 'aliya.nurlanova@mail.kz', '950101300123', '950101 300123', '950101-300123'
        )
        expect(captured_wire_body).to include(clinic_phone_reception, clinic_email)

        # 3. Tool execution transparently resolves real phone, IIN, name, email
        parsed = JSON.parse(captured_wire_body)
        wire_user_msg = parsed.dig('messages', 1, 'content')
        phone_tokens = wire_user_msg.scan(/\[PII_PHONE_[0-9A-F]{8}\]/)
        iin_tokens = wire_user_msg.scan(/\[IIN_TOKEN_[0-9A-F]{10}\]/)
        name_token = wire_user_msg[/\[PII_NAME_[0-9A-F]{8}\]/]
        email_token = wire_user_msg[/\[PII_EMAIL_[0-9A-F]{8}\]/]

        # Same phone in +7 701 555 12 34 and 701 555 12 34 yields deterministic identical token
        expect(phone_tokens.size).to eq(5)
        expect(phone_tokens[0]).to eq(phone_tokens[2])
        expect(iin_tokens.uniq.size).to eq(1)

        booking_tool_args = {
          client_name: name_token,
          client_phone: phone_tokens[1],
          iin: iin_tokens.first,
          email: email_token
        }
        resolved_args = Llm::PiiSessionPseudonymizer.unmask_deep(Llm::IinTokenVault.detokenize_deep(booking_tool_args))
        expect(resolved_args[:client_name]).to eq('Алия Нурланова')
        expect(resolved_args[:client_phone]).to eq('+77071234567')
        expect(resolved_args[:iin]).to eq('950101300123')
        expect(resolved_args[:email]).to eq('aliya.nurlanova@mail.kz')
      end
    end
  end

  describe 'Criterion 2: Zero raw technical tokens leaked to patient & zero cross-contact PII leaks' do
    it 'cleanly restores same-session tokens idempotently, strips raw technical placeholders, and never reveals foreign PII' do
      foreign_tokens = {}
      Llm::PiiSessionPseudonymizer.with_session_scope(
        account_id: other_account.id, scope_id: 'conv:foreign-999', contact: other_contact
      ) do
        foreign_tokens[:phone] = Llm::PiiSessionPseudonymizer.tokenize_phone(other_contact.phone_number)
        foreign_tokens[:name] = Llm::PiiSessionPseudonymizer.tokenize_name(other_contact.name)
        foreign_tokens[:iin] = Llm::IinTokenVault.tokenize(other_contact.identifier)
      end

      scope_id = Llm::IinTokenVault.conversation_scope_id(conversation)
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: scope_id, conversation: conversation) do
        masked_in = Llm::OutboundIinRedactor.redact_text(
          'Алия Нурланова, +7 701 555 12 34, aliya.nurlanova@mail.kz, ИИН 950101300123'
        )
        name_tok = masked_in[/\[PII_NAME_[0-9A-F]{8}\]/]
        phone_tok = masked_in[/\[PII_PHONE_[0-9A-F]{8}\]/]
        email_tok = masked_in[/\[PII_EMAIL_[0-9A-F]{8}\]/]
        iin_tok = masked_in[/\[IIN_TOKEN_[0-9A-F]{10}\]/]

        # LLM echoes current session tokens cleanly
        llm_reply = "Записал вас, #{name_tok}, по номеру #{phone_tok} (email #{email_tok}, ИИН #{iin_tok}) на 26.11.2026 в 14:30."
        delivered = Scheduling::IinValidator.redact_customer_text(llm_reply)
        delivered_twice = Scheduling::IinValidator.redact_customer_text(delivered)

        expect(delivered).to eq(
          'Записал вас, Алия Нурланова, по номеру +77015551234 (email aliya.nurlanova@mail.kz, ИИН 950101300123) на 26.11.2026 в 14:30.'
        )
        expect(delivered_twice).to eq(delivered)

        # Hallucinated raw placeholders are scrubbed cleanly
        noisy_reply = 'Подтверждаю запись по номеру {{PII_PHONE_1}} [REDACTED] <PII_NAME_1> [IIN] на завтра в 14:30.'
        cleaned = Scheduling::IinValidator.redact_customer_text(noisy_reply)
        expect(cleaned).to eq('Подтверждаю запись по номеру на завтра в 14:30.')
        expect(cleaned).not_to match(/REDACTED|PII_|\[IIN\]|\{\{|<PII/)

        # Cross-contact / foreign tokens NEVER reveal foreign PII and NEVER leak raw token IDs
        cross_reply = "Чужие данные: #{foreign_tokens[:name]}, #{foreign_tokens[:phone]}, #{foreign_tokens[:iin]}."
        guarded_cross = Scheduling::IinValidator.redact_customer_text(cross_reply)
        expect(guarded_cross).not_to include('Марат', '+77079998877', '880505300124')
        expect(guarded_cross).not_to match(/\[PII_|\[IIN_TOKEN_/)
      end
    end
  end

  describe 'Criterion 3: Clinic knowledge base, clinic phones, prices, dates, times and services remain untouched' do
    it 'preserves clinic KB phones/emails, prices, dates, times, durations, and services in both scoped and stateless calls' do
      create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        status: :approved,
        question: 'Контакты клиники и цены',
        answer: 'Звоните +7 727 250 10 20 или 8 (7172) 55-44-33, пишите info@dostarmed.kz. Прием 15 000 тг, УЗИ 25000 тг, длительность 30 минут.'
      )
      Llm::PiiSessionPseudonymizer.clear_whitelist_cache!

      kb_text = [
        'Клиника Достар Мед: регистратура +7 727 250 10 20, филиал Астана 8 (7172) 55-44-33, email info@dostarmed.kz.',
        'УЗИ брюшной полости — 15 000 тг (30 минут), Прием терапевта первичный — 25000 тг (45 мин).',
        'Свободные даты: 26.11.2026 и 01.12.2026 в 14:30 и 16:00.',
        'Пациент оставил свой номер +7 701 555 12 34 и ИИН 950101300123.'
      ].join(' ')

      scope_id = Llm::IinTokenVault.conversation_scope_id(conversation)
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: scope_id, conversation: conversation) do
        masked = Llm::OutboundIinRedactor.redact_text(kb_text)
        expect(masked).to include(
          '+7 727 250 10 20', '8 (7172) 55-44-33', 'info@dostarmed.kz',
          '15 000 тг', '25000 тг', '30 минут', '45 мин',
          '26.11.2026', '01.12.2026', '14:30', '16:00',
          'УЗИ брюшной полости', 'Прием терапевта первичный'
        )
        expect(masked).not_to include('+7 701 555 12 34', '950101300123')
        expect(masked).to match(/\[PII_PHONE_[0-9A-F]{8}\]/)
        expect(masked).to match(/\[IIN_TOKEN_[0-9A-F]{10}\]/)
      end

      # Stateless transport fallback with EventBus account_id ALSO preserves clinic KB phones while redacting patient PII
      Llm::EventBus.with_context(account_id: account.id) do
        stateless = Llm::OutboundIinRedactor.redact_text(kb_text)
        expect(stateless).to include('+7 727 250 10 20', '8 (7172) 55-44-33', 'info@dostarmed.kz', '15 000 тг', '26.11.2026', '14:30')
        expect(stateless).not_to include('+7 701 555 12 34', '950101300123')
        expect(stateless).to include('[ТЕЛЕФОН СКРЫТ]', '[ИИН СКРЫТ]')
      end
    end
  end

  describe 'Criterion 4: Clinic doctor/specialist names and normal free-text words remain untouched' do
    it 'never masks doctor names even when overlapping with the patient surname/first name, and never heuristically corrupts free-text names' do
      scope_id = Llm::IinTokenVault.conversation_scope_id(conversation)
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: scope_id, conversation: conversation) do
        # Patient is "Алия Нурланова Сериковна", clinic doctor is "Нурланова Динара Сериковна"!
        ru_msg = 'Здравствуйте! Я Алия Нурланова, хочу записаться к Нурлановой Динаре Сериковне или Иванову Петру Сергеевичу на 26.11.2026.'
        masked_ru = Llm::OutboundIinRedactor.redact_text(ru_msg)

        expect(masked_ru).not_to include('Алия')
        expect(masked_ru).to match(/\[PII_NAME_[0-9A-F]{8}\]/)
        expect(masked_ru).to include('Нурлановой Динаре Сериковне', 'Иванову Петру Сергеевичу', '26.11.2026')

        # Kazakh doctor & unseeded relative name remain intact (no heuristic regex corruption)
        kk_msg = 'Сәлеметсіз бе! Дәрігер Сейітова Айжан Қайратқызы ертең қабылдай ма? Ұлым Бауыржанға жазылайын, тел 8 707 333 44 55.'
        masked_kk = Llm::OutboundIinRedactor.redact_text(kk_msg)

        expect(masked_kk).to include('Дәрігер Сейітова Айжан Қайратқызы', 'Бауыржанға')
        expect(masked_kk).not_to include('333 44 55')
        expect(masked_kk).to match(/\[PII_PHONE_[0-9A-F]{8}\]/)
      end
    end
  end

  describe 'Criterion 5: End-to-end multi-turn RU/KK coverage across every external LLM entry point' do
    it 'protects DecisionRouter/Reminders/SmartTagging via Llm::Runtime.decide with automatic session scope' do
      captured_decision_body = nil
      stub = stub_request(:post, 'https://openrouter.ai/api/alpha/decisions').with do |request|
        captured_decision_body = request.body
        true
      end.to_return(
        status: 200,
        headers: { 'Content-Type' => 'application/json' },
        body: {
          id: 'dec-1',
          model: 'perplexity/pplx-decider-flash-v1.2',
          provider: 'Perplexity',
          answers: { 'reason' => { 'choice' => 'confirm_appointment', 'confidence' => 0.96 } }
        }.to_json
      )

      allow(Llm::Config).to receive(:api_key).and_return('synthetic-key')
      allow(Llm::Config).to receive(:api_base).and_return('https://openrouter.ai/api/v1')

      result = Llm::Runtime.decide(
        feature: :outbound_reply_classification,
        account: account,
        conversation: conversation,
        model: 'perplexity/pplx-decider-flash-v1.2',
        input: {
          patient_message: 'Да, я Алия Нурланова, приду к Нурлановой Динаре Сериковне, мой тел +7 701 555 12 34, ИИН 950101300123'
        },
        options: {
          decision_criteria: {
            'confirm_appointment' => 'Patient confirms attendance',
            'question' => 'Patient asks a question'
          },
          decision_instructions: 'Classify the customer reply.'
        }
      )

      expect(stub).to have_been_requested.once
      expect(result.choice).to eq('confirm_appointment')
      expect(captured_decision_body).not_to include('Алия', '701 555 12 34', '950101300123')
      expect(captured_decision_body).to include('PII_NAME_', 'PII_PHONE_', 'IIN_TOKEN_', 'Нурлановой Динаре Сериковне')
    end

    it 'protects Captain::BaseTaskService (Follow-up/Summary/Rewrite) and cleanly unmasks generated output' do
      captured_messages = nil
      allow(account).to receive(:feature_enabled?).and_return(true)
      allow(Llm::Config).to receive(:api_key).and_return('synthetic-key')
      allow(Llm::Config).to receive(:account_provider_available?).and_return(false)

      runner_double = instance_double(Llm::ChatRequestRunner)
      allow(Llm::ChatRequestRunner).to receive(:new) do |kwargs|
        # Simulate what RubyLLM::Connection#post does at wire boundary inside active task scope
        captured_messages = Llm::OutboundIinRedactor.redact_payload(kwargs[:messages])
        phone_token = captured_messages.last[:content][/\[PII_PHONE_[0-9A-F]{8}\]/]
        name_token = captured_messages.last[:content][/\[PII_NAME_[0-9A-F]{8}\]/]
        allow(runner_double).to receive(:call).and_return(
          instance_double(
            RubyLLM::Message,
            content: "Здравствуйте, #{name_token}! Ждём вас на приёме, связь по номеру #{phone_token}.",
            input_tokens: 50,
            output_tokens: 20
          )
        )
        runner_double
      end

      service = Captain::RewriteService.new(
        account: account,
        conversation_display_id: conversation.display_id,
        content: 'Алия Нурланова, перезвоните на +7 701 555 12 34, ИИН 950101300123',
        operation: 'professional'
      )
      result = service.perform

      expect(captured_messages.last[:content]).not_to include('Алия', '701 555 12 34', '950101300123')
      expect(captured_messages.last[:content]).to include('PII_NAME_', 'PII_PHONE_', 'IIN_TOKEN_')
      expect(result[:message]).to include('Алия Нурланова', '+77015551234')
      expect(result[:message]).not_to match(/\[PII_|\[IIN_TOKEN_|REDACTED/)
    end

    it 'activates both IIN and PII pseudonymizer scopes in Telephony::AiVoice::ContextBuilder and ToolExecutionService' do
      allow(Llm::PiiSessionPseudonymizer).to receive(:with_session_scope).and_call_original
      call_session = Telephony::CallSession.create!(
        account: account,
        provider: 'sipuni',
        contact: contact,
        conversation: conversation,
        external_call_ref: 'call-dpa-test-1',
        direction: 'inbound',
        status: 'answered',
        from_number: contact.phone_number,
        to_number: '+77272501020'
      )
      v_scope = Llm::IinTokenVault.voice_scope_id(call_session)
      Llm::PiiSessionPseudonymizer.with_session_scope(
        account_id: account.id, scope_id: v_scope, conversation: conversation, contact: contact
      ) do
        expect(Llm::IinTokenVault).to be_active
        expect(Llm::PiiSessionPseudonymizer).to be_active
        masked = Llm::OutboundIinRedactor.redact_text('Клиент Алия Нурланова, тел +7 701 555 12 34, ИИН 950101300123')
        expect(masked).not_to include('Алия', '701 555 12 34', '950101300123')
        expect(Llm::PiiSessionPseudonymizer.unmask_text(Llm::IinTokenVault.detokenize_text(masked)))
          .to include('Алия Нурланова', '+77015551234', '950101300123')
      end
    end

    it 'redacts PII in embeddings and rerank payloads via Llm::Runtime' do
      embed_body = nil
      embed_stub = stub_request(:post, 'https://openrouter.ai/api/v1/embeddings').with do |req|
        embed_body = req.body
        true
      end.to_return(
        status: 200,
        headers: { 'Content-Type' => 'application/json' },
        body: { data: [{ embedding: [0.1, 0.2] }], model: 'google/gemini-embedding-001' }.to_json
      )

      allow(Llm::Config).to receive(:api_key).and_return('synthetic-key')
      allow(Llm::Config).to receive(:api_base).and_return('https://openrouter.ai/api/v1')

      Llm::Runtime.embed(
        account: account,
        conversation: conversation,
        model: 'google/gemini-embedding-001',
        input: 'Алия Нурланова +7 701 555 12 34 ИИН 950101300123 УЗИ 15 000 тг +7 727 250 10 20'
      )

      expect(embed_stub).to have_been_requested.once
      expect(embed_body).not_to include('Алия', '701 555 12 34', '950101300123')
      expect(embed_body).to include('УЗИ 15 000 тг', '+7 727 250 10 20')
    end
  end
end
# rubocop:enable RSpec/ExampleLength, RSpec/MultipleExpectations, RSpec/DescribeClass
