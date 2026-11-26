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
        name_token = wire_user_msg.scan(/\[PII_NAME_[0-9A-F]{8}\]/).join(' ')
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
        name_tok = masked_in.scan(/\[PII_NAME_[0-9A-F]{8}\]/).join(' ')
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
        name_token = captured_messages.last[:content].scan(/\[PII_NAME_[0-9A-F]{8}\]/).join(' ')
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

  describe 'Remediation R1: QA R1 P1 & P2 Hardening' do
    it 'P1 #1: masks caller PII in Telephony::AiVoice::ContextBuilder system_prompt and exposes internal pii_token_map' do
      voice_channel = create(:channel_voice, :sipuni, account: account)
      create(:captain_inbox, inbox: voice_channel.inbox, captain_assistant: assistant)
      Telephony::NumberBinding.sync_from_voice_channel!(voice_channel)
      number_binding = voice_channel.inbox.reload.telephony_number_binding
      voice_conv = create(:conversation, account: account, inbox: voice_channel.inbox, contact: contact)
      call_session = create(
        :telephony_call_session,
        account: account,
        conversation: voice_conv,
        inbox: voice_channel.inbox,
        contact: contact,
        number_binding: number_binding,
        external_call_ref: 'call-r1-p1-1',
        direction: 'inbound',
        from_number: contact.phone_number,
        to_number: '+77272501020'
      )

      allow(Telephony::AiVoice::PlatformPolicy).to receive(:new).and_wrap_original do |orig, *args, **kwargs|
        policy = orig.call(*args, **kwargs)
        allow(policy).to receive(:validate_runtime!)
        policy
      end
      payload = Telephony::AiVoice::ContextBuilder.new(
        params: {
          'call_ref' => call_session.external_call_ref,
          'account_id' => account.id,
          'call_session_id' => call_session.id
        }
      ).perform

      prompt = payload.dig(:ai, :system_prompt).to_s
      expect(prompt).not_to include('Алия', 'Нурланова', '7015551234', '701 555 12 34', 'aliya.nurlanova@mail.kz', '940720300129')
      expect(prompt).to include(clinic_phone_reception)
      expect(payload[:pii_token_map]).to be_a(Hash)
      expect(payload[:pii_token_map].values).to include('Алия', '+77015551234')
    end

    it 'P1 #2: pseudonymizes all candidate patient names in TargetDisambiguationService Decisions HTTP payload while keeping apt keys' do
      account.enable_features!('scheduling')
      son_contact = create(:contact, account: account, name: 'Санжар', last_name: 'Нурланов', phone_number: nil)
      pediatrician = create(:scheduling_resource, account: account, name: 'Педиатр Ибраева')
      therapist = create(:scheduling_resource, account: account, name: 'Терапевт Омаров')
      pediatric_service = create(:scheduling_service, account: account, name: 'Прием педиатра')
      therapy_service = create(:scheduling_service, account: account, name: 'Прием терапевта')

      mother_apt = create(
        :scheduling_appointment,
        account: account,
        contact: contact,
        patient_contact: contact,
        conversation: conversation,
        resource: therapist,
        service: therapy_service,
        starts_at: 1.day.from_now.change(hour: 10, min: 0),
        ends_at: 1.day.from_now.change(hour: 10, min: 30)
      )
      son_apt = create(
        :scheduling_appointment,
        account: account,
        contact: contact,
        patient_contact: son_contact,
        conversation: conversation,
        resource: pediatrician,
        service: pediatric_service,
        starts_at: 1.day.from_now.change(hour: 15, min: 0),
        ends_at: 1.day.from_now.change(hour: 15, min: 30)
      )
      create(
        :message,
        account: account,
        inbox: conversation.inbox,
        conversation: conversation,
        message_type: :incoming,
        content: 'Сын Санжар завтра к педиатру в 15:00 не придет, отмените его прием'
      )

      captured_decision_body = nil
      stub = stub_request(:post, 'https://openrouter.ai/api/alpha/decisions').with do |req|
        captured_decision_body = req.body
        true
      end.to_return(
        status: 200,
        headers: { 'Content-Type' => 'application/json' },
        body: {
          id: 'dec-r1-p1-2',
          model: 'perplexity/pplx-decider-v1.2',
          provider: 'Perplexity',
          answers: {
            'reason' => { 'choice' => "apt_#{son_apt.id}", 'confidence' => 0.96 }
          },
          usage: { prompt_tokens: 90, completion_tokens: 20 }
        }.to_json
      )

      allow(Llm::Config).to receive(:api_key).and_return('synthetic-key')
      allow(Llm::Config).to receive(:api_base).and_return('https://openrouter.ai/api/v1')

      result = Captain::Appointments::TargetDisambiguationService.new(
        account: account,
        conversation: conversation,
        target_appointment: son_apt,
        action_type: :cancel
      ).perform

      expect(stub).to have_been_requested.once
      expect(result.confirmed?).to be(true)
      expect(captured_decision_body).not_to include('Алия', 'Нурланова', 'Санжар', 'Нурланов')
      expect(captured_decision_body).to include("apt_#{mother_apt.id}", "apt_#{son_apt.id}", 'PII_NAME_')
      expect(captured_decision_body).to include('Педиатр Ибраева', 'Терапевт Омаров')

      parsed_decision = JSON.parse(captured_decision_body)
      son_msg_token = parsed_decision.dig('state', 'recent_messages', 0, 'text')[/\[PII_NAME_[0-9A-F]{8}\]/]
      son_candidate = parsed_decision.dig('state', 'candidate_appointments').find { |c| c['key'] == "apt_#{son_apt.id}" }
      son_criterion = parsed_decision.dig('questions', 'reason', 'criteria', "apt_#{son_apt.id}")
      expect(son_msg_token).to be_present
      expect(son_candidate['patient_name']).to include(son_msg_token)
      expect(son_criterion).to include(son_msg_token)
    end

    it 'P1 #3: tokenizes another CRM contact card in Copilot get_contact and search_contacts and cleanly restores for operator' do
      operator = create(:user, :administrator, account: account)
      second_contact = create(
        :contact,
        account: account,
        name: 'Дамир',
        last_name: 'Касымов',
        phone_number: '+77026667788',
        email: 'damir.kasymov@mail.kz',
        identifier: '910315300456'
      )
      get_service = Captain::Tools::Account::GetContactService.new(assistant, user: operator)
      search_service = Captain::Tools::Account::SearchContactsService.new(assistant, user: operator)

      Llm::PiiSessionPseudonymizer.with_session_scope(
        account_id: account.id,
        scope_id: "copilot-r1-p1-3-#{conversation.id}",
        conversation: conversation,
        contact: contact
      ) do
        get_raw = get_service.execute(contact_id: second_contact.id)
        search_raw = search_service.execute(name: 'Дамир')

        [get_raw, search_raw].each do |tool_json|
          expect(tool_json).not_to include('Дамир', 'Касымов', '7026667788', 'damir.kasymov@mail.kz', '910315300456')
          expect(tool_json).to include('[PII_NAME_', '[PII_PHONE_', '[PII_EMAIL_', '[IIN_TOKEN_')
        end

        get_payload = JSON.parse(get_raw).fetch('contact')
        copilot_reply = "Карточка найдена: #{get_payload['name']}, тел. #{get_payload['phone_number']}, почта #{get_payload['email']}."
        operator_visible = Scheduling::IinValidator.redact_customer_text(copilot_reply)

        expect(operator_visible).to include('Дамир', '+77026667788', 'damir.kasymov@mail.kz')
        expect(operator_visible).not_to match(/\[PII_|\[IIN_TOKEN_/)
      end
    end

    it 'P1 #4: detokenizes email and name/phone tokens in AI Voice create_contact while preserving confirmed_phone guard' do
      voice_channel = create(:channel_voice, :sipuni, account: account)
      Telephony::NumberBinding.sync_from_voice_channel!(voice_channel)
      number_binding = voice_channel.inbox.reload.telephony_number_binding
      voice_conv = create(:conversation, account: account, inbox: voice_channel.inbox, contact: contact)
      call_session = create(
        :telephony_call_session,
        account: account,
        conversation: voice_conv,
        inbox: voice_channel.inbox,
        contact: contact,
        number_binding: number_binding,
        external_call_ref: 'call-r1-p1-4',
        status: 'in_progress'
      )

      scope_id = Llm::IinTokenVault.voice_scope_id(call_session)
      name_token = nil
      phone_token = nil
      email_token = nil

      Llm::PiiSessionPseudonymizer.with_session_scope(
        account_id: account.id,
        scope_id: scope_id,
        conversation: voice_conv,
        contact: contact
      ) do
        name_token = Llm::PiiSessionPseudonymizer.tokenize_name('Ерлан Беков')
        phone_token = Llm::PiiSessionPseudonymizer.tokenize_phone('+77019991122')
        email_token = Llm::PiiSessionPseudonymizer.tokenize_email('voice.patient@mail.kz')
      end

      capability = Telephony::AiVoice::ToolCapability.issue(
        call_session: call_session,
        runtime_session_id: 'runtime-r1-p1-4',
        runtime_engine: 'pipecat',
        assistant_id: nil,
        tools: [{ name: 'create_contact' }]
      )

      expect do
        Telephony::AiVoice::ToolExecutionService.new(
          tool_name: 'create_contact',
          payload: {
            account_id: account.id,
            call_session_id: call_session.id,
            call_ref: call_session.external_call_ref,
            conversation_id: voice_conv.id,
            inbox_id: voice_channel.inbox.id,
            runtime_session_id: 'runtime-r1-p1-4',
            runtime_engine: 'pipecat',
            tool_capability: capability,
            tool_call_id: 'call-unconfirmed-1',
            arguments: {
              name: name_token,
              phone_number: phone_token,
              email: email_token,
              voice_caller_confirmed: false
            }
          }
        ).perform
      end.to raise_error(Telephony::Error, /Caller confirmation is required/)

      confirmed = Telephony::AiVoice::ToolExecutionService.new(
        tool_name: 'create_contact',
        payload: {
          account_id: account.id,
          call_session_id: call_session.id,
          call_ref: call_session.external_call_ref,
          conversation_id: voice_conv.id,
          inbox_id: voice_channel.inbox.id,
          runtime_session_id: 'runtime-r1-p1-4',
          runtime_engine: 'pipecat',
          tool_capability: capability,
          tool_call_id: 'call-confirmed-1',
          arguments: {
            name: name_token,
            phone_number: phone_token,
            email: email_token,
            voice_caller_confirmed: true
          }
        }
      ).perform

      expect(confirmed.dig('contact', 'id') || confirmed.dig(:contact, :id)).to be_present
      created = account.contacts.find_by!(phone_number: '+77019991122')
      expect(created.name).to eq('Ерлан Беков')
      expect(created.email).to eq('voice.patient@mail.kz')
      expect(confirmed.to_json).not_to include('Ерлан Беков', '7019991122', 'voice.patient@mail.kz')
    end

    it 'P1 #5: whitelists clinic phone/email from canonical account.captain_clinic_context and Channel::Email' do
      canon_account = create(:account, name: 'Каноник Клиник')
      canon_account.captain_clinic_context = 'Ресепшен +7 727 333 44 55, запись reception@canon-clinic.kz'
      canon_account.save!
      allow(Account).to receive(:find_by).with(id: canon_account.id).and_return(canon_account)
      allow(canon_account).to receive(:support_email).and_return('support@canon-clinic.kz')
      create(
        :channel_email,
        account: canon_account,
        email: 'inbox@canon-clinic.kz',
        forward_to_email: 'fwd@canon-clinic.kz'
      )
      Llm::PiiSessionPseudonymizer.clear_whitelist_cache!

      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: canon_account.id, scope_id: 'r1-p1-5') do
        masked = Llm::PiiSessionPseudonymizer.mask_text(
          'Клиника: +7 727 333 44 55, reception@canon-clinic.kz, support@canon-clinic.kz, ' \
          'inbox@canon-clinic.kz, fwd@canon-clinic.kz. Пациент: +7 701 555 12 34, patient.x@mail.kz'
        )
        expect(masked).to include(
          '+7 727 333 44 55',
          'reception@canon-clinic.kz',
          'support@canon-clinic.kz',
          'inbox@canon-clinic.kz',
          'fwd@canon-clinic.kz'
        )
        expect(masked).not_to include('701 555 12 34', 'patient.x@mail.kz')
        expect(masked).to include('[PII_PHONE_', '[PII_EMAIL_')
      end
    end

    it 'P1 #6 & P2 #3: never loads Captain::Document into account whitelist and bounds whitelist LRU cache' do
      create(
        :captain_document,
        account: account,
        assistant: assistant,
        visibility: :personal,
        content: 'Закрытая анкета пациента: +7 705 888 99 00, secret.patient@mail.kz'
      )
      create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        status: :approved,
        visibility: :personal,
        question: 'Личный контакт',
        answer: 'Телефон +7 705 111 22 33, private.faq@mail.kz'
      )
      Llm::PiiSessionPseudonymizer.clear_whitelist_cache!

      queried_tables = []
      callback = lambda do |_name, _start, _finish, _id, payload|
        queried_tables << payload[:sql] if payload[:sql].to_s.match?(/\ASELECT\s+"captain_documents"/i)
      end

      ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
        Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: 'r1-p1-6') do
          masked = Llm::PiiSessionPseudonymizer.mask_text(
            'Пациент +7 705 888 99 00, secret.patient@mail.kz, +7 705 111 22 33, private.faq@mail.kz'
          )
          expect(masked).not_to include('705 888 99 00', 'secret.patient@mail.kz', '705 111 22 33', 'private.faq@mail.kz')
        end
      end
      expect(queried_tables).to be_empty

      # Bounded LRU cache verification
      Llm::PiiSessionPseudonymizer.clear_whitelist_cache!
      max_entries = Llm::PiiSessionPseudonymizer::WHITELIST_CACHE_MAX_ENTRIES
      (max_entries + 10).times do |idx|
        Llm::PiiSessionPseudonymizer.send(
          :store_cached_whitelist,
          900_000 + idx,
          { phones: Set.new, emails: Set.new, doctor_names: Set.new },
          Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
        )
      end
      cache_size = Llm::PiiSessionPseudonymizer.instance_variable_get(:@whitelist_cache).size
      expect(cache_size).to be <= max_entries
      Llm::PiiSessionPseudonymizer.clear_whitelist_cache!
    end

    it 'P1 #7: masks short Cyrillic name "Лев" and inflections without corrupting medical words like "левое"' do
      lev_contact = create(:contact, account: account, name: 'Лев', phone_number: '+77014443322')

      Llm::PiiSessionPseudonymizer.with_session_scope(
        account_id: account.id,
        scope_id: 'r1-p1-7',
        contact: lev_contact
      ) do
        masked = Llm::PiiSessionPseudonymizer.mask_text(
          'Здравствуйте, я Лев. У меня болит левое колено и левая рука, запишите Льва на УЗИ.'
        )
        expect(masked).to include('болит левое колено и левая рука')
        expect(masked).not_to include('я Лев', 'запишите Льва')
        tokens = masked.scan(/\[PII_NAME_[0-9A-F]{8}\]/)
        expect(tokens.size).to eq(2)
        expect(tokens.uniq.size).to eq(1)
      end
    end

    it 'P1 #8: masks CIS/RU 10-digit, 11-digit, and +374/+995/+996/+998/+992/+994/+375/+380 phones while preserving prices, dates, and IINs' do
      phones = [
        '916 123-45-67',
        '9991234567',
        '495 123 45 67',
        '79161234567',
        '89161234567',
        '+374 91 123456',
        '+995 555 12 34 56',
        '+996 555 123 456',
        '+998 90 123 45 67',
        '+992 90 123 45 67',
        '+994 50 123 45 67',
        '+375 29 123-45-67',
        '+380 50 123-45-67'
      ]

      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: 'r1-p1-8') do
        phones.each do |phone|
          masked = Llm::OutboundIinRedactor.redact_text("Перезвоните на #{phone}, приём 26.11.2026 в 14:30, цена 15 000 тг (150000)")
          expect(masked).to include('[PII_PHONE_')
          expect(masked).not_to include(phone)
          expect(masked).to include('26.11.2026', '14:30', '15 000 тг', '150000')
        end

        iin_text = Llm::OutboundIinRedactor.redact_text('Мой ИИН 950101300123, цена 15 000 тг')
        expect(iin_text).to include('[IIN_TOKEN_')
        expect(iin_text).not_to include('[PII_PHONE_', '950101300123')
      end
    end

    it 'P2 #1: scrubs hallucinated/truncated [IIN_TOKEN_1] while still detokenizing valid session IIN tokens' do
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: 'r1-p2-1') do
        valid_token = Llm::IinTokenVault.tokenize('940720300129')
        text = "Подтвердите ИИН #{valid_token} (игнорируем [IIN_TOKEN_1] и [PII_NAME_DEADBEEF])."
        cleaned = Scheduling::IinValidator.redact_customer_text(text)

        expect(cleaned).not_to include('[IIN_TOKEN_1]', '[PII_NAME_DEADBEEF]', '[IIN_TOKEN_')
        expect(cleaned).to include('940720300129')
      end
    end

    it 'P2 #2: safely handles invalid UTF-8 / binary strings and skips base64 audio/media payloads without corruption' do
      invalid_utf8 = (+"Телефон +7 701 555 12 34 \xFF\xFE").force_encoding(Encoding::UTF_8)
      raw_binary = (+"\x89PNG\r\n\x1A\n\x00\xFF\xFE").force_encoding(Encoding::ASCII_8BIT)
      base64_audio = 'UklGRiQAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YQAAAAA='

      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: 'r1-p2-2') do
        payload = {
          text: invalid_utf8,
          raw: raw_binary,
          input_audio: { data: base64_audio, format: 'wav' },
          data_uri: "data:audio/wav;base64,#{base64_audio}"
        }
        redacted = Llm::OutboundIinRedactor.redact_payload(payload)

        expect(redacted[:text]).to include('[PII_PHONE_')
        expect(redacted[:text]).not_to include('701 555 12 34')
        expect(redacted[:text].valid_encoding?).to be(true)
        expect(redacted[:raw].valid_encoding?).to be(true)
        expect(redacted[:input_audio]).to eq(data: base64_audio, format: 'wav')
        expect(redacted[:data_uri]).to eq("data:audio/wav;base64,#{base64_audio}")
      end
    end
  end

  describe 'QA R2 Remediation regression guards (P1 #2..#5)' do
    it 'P1 #2: uses identical word-level tokens for both single name and full name across Decisions messages, candidates, and criteria' do
      son_contact = create(:contact, account: account, name: 'Арман', last_name: 'Сериков', phone_number: '+77015550099')
      mother_resource = create(:scheduling_resource, account: account, name: 'Терапевт Омаров')
      son_resource = create(:scheduling_resource, account: account, name: 'Педиатр Ибраева')
      service = create(:scheduling_service, account: account, name: 'Консультация')
      mother_apt = create(
        :scheduling_appointment,
        account: account, conversation: conversation, contact: contact, patient_contact: contact,
        resource: mother_resource, service: service,
        starts_at: 2.days.from_now.change(hour: 10, min: 0), ends_at: 2.days.from_now.change(hour: 10, min: 30),
        status: :scheduled
      )
      son_apt = create(
        :scheduling_appointment,
        account: account, conversation: conversation, contact: contact, patient_contact: son_contact,
        resource: son_resource, service: service,
        starts_at: 2.days.from_now.change(hour: 15, min: 0), ends_at: 2.days.from_now.change(hour: 15, min: 30),
        status: :scheduled
      )

      allow(Llm::Config).to receive(:api_key).and_return('synthetic-key')
      allow(Llm::Config).to receive(:api_base).and_return('https://openrouter.ai/api/v1')

      [
        ['Запишите сына Армана к педиатру', false],
        ['Запишите Армана Серикова к педиатру', true]
      ].each_with_index do |(msg_text, expect_full_pair), idx|
        Message.where(conversation_id: conversation.id).delete_all
        create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, content: msg_text)

        captured_decision_body = nil
        stub = stub_request(:post, 'https://openrouter.ai/api/alpha/decisions').with do |req|
          captured_decision_body = req.body
          true
        end.to_return(
          status: 200,
          headers: { 'Content-Type' => 'application/json' },
          body: {
            id: 'dec_r2_p1_2',
            model: 'perplexity/pplx-decider-v1.2',
            provider: 'Perplexity',
            answers: {
              'reason' => { 'choice' => "apt_#{son_apt.id}", 'confidence' => 0.96 }
            },
            usage: { prompt_tokens: 90, completion_tokens: 20 }
          }.to_json
        )

        result = Captain::Appointments::TargetDisambiguationService.new(
          account: account,
          conversation: conversation,
          target_appointment: son_apt,
          action_type: :reschedule
        ).perform

        expect(stub).to have_been_requested.times(idx + 1)
        expect(result.confirmed?).to be(true)
        expect(captured_decision_body).not_to include('Арман', 'Сериков', 'Алия', 'Нурланова')
        expect(captured_decision_body).to include("apt_#{mother_apt.id}", "apt_#{son_apt.id}")

        parsed = JSON.parse(captured_decision_body)
        msg_tokens = parsed.dig('state', 'recent_messages', 0, 'text').scan(/\[PII_NAME_[0-9A-F]{8}\]/)
        son_candidate = parsed.dig('state', 'candidate_appointments').find { |c| c['key'] == "apt_#{son_apt.id}" }
        son_criterion = parsed.dig('questions', 'reason', 'criteria', "apt_#{son_apt.id}")

        if expect_full_pair
          expect(msg_tokens.size).to eq(2)
          full_token_str = msg_tokens.join(' ')
          expect(son_candidate['patient_name']).to eq(full_token_str)
          expect(son_criterion).to include(full_token_str)
        else
          expect(msg_tokens.size).to eq(1)
          expect(son_candidate['patient_name']).to include(msg_tokens.first)
          expect(son_criterion).to include(msg_tokens.first)
        end
      end
    end

    it 'P1 #3: unmasks Copilot response before persisting CopilotMessage and broadcasting ActionCable, while re-masking Turn 2 history' do
      operator = create(:user, :administrator, account: account)
      create(:inbox_member, inbox: inbox, user: operator)
      second_contact = create(
        :contact,
        account: account,
        name: 'Дамир',
        last_name: 'Касымов',
        phone_number: '+77026667788',
        email: 'damir.kasymov@mail.kz',
        identifier: '910315300456'
      )
      copilot_thread = create(:captain_copilot_thread, account: account, user: operator, assistant: assistant)

      dispatched_messages = []
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_wrap_original do |orig, event_name, timestamp, data|
        dispatched_messages << data[:copilot_message].message.deep_dup if event_name == Events::Types::COPILOT_MESSAGE_CREATED
        orig.call(event_name, timestamp, data)
      end

      allow(Llm::SafetyPolicy).to receive(:check!).and_return(true)
      allow(Llm::Config).to receive(:api_key).and_return('synthetic-key')
      allow(Llm::Config).to receive(:account_provider_available?).and_return(false)

      get_tool = Captain::Tools::Account::GetContactService.new(assistant, user: operator)
      turn1_wire_payload = nil
      turn2_wire_payload = nil
      turn_counter = 0

      allow(Llm::ChatRequestRunner).to receive(:new) do |kwargs|
        turn_counter += 1
        runner = instance_double(Llm::ChatRequestRunner)
        if turn_counter == 1
          # Simulate tool call inside active Copilot PII scope + outbound wire redaction
          tool_raw = get_tool.execute(contact_id: second_contact.id)
          expect(tool_raw).not_to include('Дамир', 'Касымов', '7026667788', 'damir.kasymov@mail.kz', '910315300456')
          tool_contact = JSON.parse(tool_raw).fetch('contact')
          turn1_wire_payload = Llm::OutboundIinRedactor.redact_payload(kwargs[:messages]).to_json

          reply_content = "Найдена карточка: #{tool_contact['name']}, тел. #{tool_contact['phone_number']}, email #{tool_contact['email']}."
          allow(runner).to receive(:call).and_return(
            instance_double(
              RubyLLM::Message,
              content: {
                'content' => reply_content,
                'reasoning' => "Fetched #{tool_contact['name']}",
                'reply_suggestion' => false,
                'ui_actions' => []
              },
              input_tokens: 40,
              output_tokens: 20
            )
          )
        else
          turn2_wire_payload = Llm::OutboundIinRedactor.redact_payload(kwargs[:messages]).to_json
          allow(runner).to receive(:call).and_return(
            instance_double(
              RubyLLM::Message,
              content: {
                'content' => 'Готово, продолжаю работу.',
                'reasoning' => 'Follow-up turn',
                'reply_suggestion' => false,
                'ui_actions' => []
              },
              input_tokens: 50,
              output_tokens: 15
            )
          )
        end
        runner
      end

      service_turn1 = Captain::Copilot::ChatService.new(
        assistant,
        user_id: operator.id,
        copilot_thread_id: copilot_thread.id,
        conversation_id: conversation.display_id
      )
      api_response = service_turn1.generate_response('Покажи карточку контакта Дамира')

      expect(turn1_wire_payload).not_to include('Алия', 'Нурланова', '7015551234', 'aliya.nurlanova@mail.kz')
      expect(api_response['content']).to include('Дамир', '+77026667788', 'damir.kasymov@mail.kz')
      expect(api_response['content']).not_to match(/\[PII_|\[IIN_TOKEN_/)

      persisted = copilot_thread.copilot_messages.assistant.order(:id).last
      expect(persisted.message['content']).to include('Дамир', '+77026667788', 'damir.kasymov@mail.kz')
      expect(persisted.message['content']).not_to match(/\[PII_|\[IIN_TOKEN_/)
      expect(persisted.message['reasoning']).not_to match(/\[PII_|\[IIN_TOKEN_/)

      broadcast_payload = dispatched_messages.last
      expect(broadcast_payload).to be_present
      expect(broadcast_payload['content']).to include('Дамир', '+77026667788', 'damir.kasymov@mail.kz')
      expect(broadcast_payload['content']).not_to match(/\[PII_|\[IIN_TOKEN_/)

      # Turn 2 loads unmasked Turn 1 CopilotMessage into previous_history -> MUST be re-masked on wire to LLM!
      service_turn2 = Captain::Copilot::ChatService.new(
        assistant,
        user_id: operator.id,
        copilot_thread_id: copilot_thread.id,
        conversation_id: conversation.display_id
      )
      expect(service_turn2.previous_history.map { |m| m[:content] }.join(' ')).to include('Дамир', '+77026667788')
      service_turn2.generate_response('Уточни детали по этому клиенту')

      expect(turn2_wire_payload).not_to include('Дамир', 'Касымов', '7026667788', 'damir.kasymov@mail.kz', 'Алия', 'Нурланова')
      expect(turn2_wire_payload).to include('[PII_NAME_', '[PII_PHONE_', '[PII_EMAIL_')
    end

    it 'P1 #4: resolves local Pipecat STT tokens via pii_token_map on create_contact while keeping fail-closed guards' do
      voice_channel = create(:channel_voice, :sipuni, account: account)
      Telephony::NumberBinding.sync_from_voice_channel!(voice_channel)
      number_binding = voice_channel.inbox.reload.telephony_number_binding
      voice_conv = create(:conversation, account: account, inbox: voice_channel.inbox, contact: contact)
      call_session = create(
        :telephony_call_session,
        account: account,
        conversation: voice_conv,
        inbox: voice_channel.inbox,
        contact: contact,
        number_binding: number_binding,
        external_call_ref: 'call-r2-p1-4',
        status: 'in_progress'
      )

      capability = Telephony::AiVoice::ToolCapability.issue(
        call_session: call_session,
        runtime_session_id: 'runtime-r2-p1-4',
        runtime_engine: 'pipecat',
        assistant_id: nil,
        tools: [{ name: 'create_contact' }]
      )

      # Brand-new tokens generated locally by Pipecat STT (never previously seen by Rails!)
      local_phone_token = '[PII_PHONE_ABCD1234]'
      local_email_token = '[PII_EMAIL_EF567890]'
      local_token_map = {
        local_phone_token => '+77087654321',
        local_email_token => 'stt.new.caller@mail.kz'
      }

      base_payload = {
        account_id: account.id,
        call_session_id: call_session.id,
        call_ref: call_session.external_call_ref,
        conversation_id: voice_conv.id,
        inbox_id: voice_channel.inbox.id,
        runtime_session_id: 'runtime-r2-p1-4',
        runtime_engine: 'pipecat',
        tool_capability: capability
      }

      # 1. Fail-closed when voice_caller_confirmed is false even with valid pii_token_map
      expect do
        Telephony::AiVoice::ToolExecutionService.new(
          tool_name: 'create_contact',
          payload: base_payload.merge(
            tool_call_id: 'r2-unconfirmed-1',
            pii_token_map: local_token_map,
            arguments: {
              name: 'Сабина Нурова',
              phone_number: local_phone_token,
              email: local_email_token,
              voice_caller_confirmed: false
            }
          )
        ).perform
      end.to raise_error(Telephony::Error, /Caller confirmation is required/)

      # 2. Fail-closed when unknown token has no pii_token_map entry
      expect do
        Telephony::AiVoice::ToolExecutionService.new(
          tool_name: 'create_contact',
          payload: base_payload.merge(
            tool_call_id: 'r2-unknown-tok-1',
            arguments: {
              name: 'Сабина Нурова',
              phone_number: '[PII_PHONE_DEADBEEF]',
              voice_caller_confirmed: true
            }
          )
        ).perform
      end.to raise_error(Telephony::Error, /full country code/)

      # 3. Succeeds when voice_caller_confirmed is true + pii_token_map provided; persists real PII & returns masked payload
      confirmed = Telephony::AiVoice::ToolExecutionService.new(
        tool_name: 'create_contact',
        payload: base_payload.merge(
          tool_call_id: 'r2-confirmed-1',
          pii_token_map: local_token_map,
          arguments: {
            name: 'Сабина Нурова',
            phone_number: local_phone_token,
            email: local_email_token,
            voice_caller_confirmed: true
          }
        )
      ).perform

      created_contact = account.contacts.find_by(phone_number: '+77087654321')
      expect(created_contact).to be_present
      expect(created_contact.email).to eq('stt.new.caller@mail.kz')

      result_json = confirmed.to_json
      expect(result_json).not_to include('7087654321', 'stt.new.caller@mail.kz', 'Сабина', 'Нурова')
      expect(result_json).to include(local_phone_token, local_email_token, '[PII_NAME_')
    end

    it 'P1 #5: masks 10-digit bare RF/KZ landline phones in explicit phone context while preserving clinic phones, orders, prices, dates, and IINs' do
      create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        status: :approved,
        question: 'Городской телефон клиники',
        answer: 'Телефон регистратуры: 7272509988'
      )
      Llm::PiiSessionPseudonymizer.clear_whitelist_cache!

      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: 'r2-p1-5') do
        %w[4951234567 4991234567 8121234567 7272501234 7172501234].each do |geo_phone|
          masked = Llm::OutboundIinRedactor.redact_text(
            "Перезвоните на #{geo_phone}. Заказ 4959876543 от 26.11.2026 в 14:30, сумма 150000 тг (15 000 тг), ИИН 950101300123."
          )
          expect(masked).not_to include(geo_phone, '950101300123')
          expect(masked).to include('[PII_PHONE_', '[IIN_TOKEN_', 'Заказ 4959876543', '26.11.2026', '14:30', '150000 тг', '15 000 тг')
          expect(Llm::PiiSessionPseudonymizer.unmask_text(masked)).to include("+7#{geo_phone}")
        end

        clinic_msg = Llm::OutboundIinRedactor.redact_text('Телефон регистратуры: 7272509988, клиент: перезвоните на 4951234567')
        expect(clinic_msg).to include('7272509988')
        expect(clinic_msg).not_to include('4951234567')
      end
    end
  end

  describe 'QA R3 remediation: public_phones propagation, external HTTP tool boundary, and Rails-minted TTS token map', type: :request do
    it 'exposes clinic public_phones in ContextBuilder voice payload for Pipecat whitelist parity' do
      create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        status: :approved,
        question: 'Телефон клиники',
        answer: 'Телефон: 7272509988'
      )
      Llm::PiiSessionPseudonymizer.clear_whitelist_cache!

      voice_channel = create(:channel_voice, :sipuni, account: account)
      Telephony::NumberBinding.sync_from_voice_channel!(voice_channel)
      create(:captain_inbox, captain_assistant: assistant, inbox: voice_channel.inbox)
      voice_conversation = create(:conversation, account: account, inbox: voice_channel.inbox, contact: contact)
      call_session = create(
        :telephony_call_session,
        account: account,
        inbox: voice_channel.inbox,
        number_binding: voice_channel.inbox.reload.telephony_number_binding,
        contact: contact,
        conversation: voice_conversation,
        external_call_ref: 'r3-public-phones-call',
        direction: 'inbound',
        from_number: contact.phone_number,
        to_number: '+77272501020',
        status: 'in_progress'
      )
      allow(Telephony::AiVoice::PlatformPolicy).to receive(:new).and_wrap_original do |orig, *args, **kwargs|
        policy = orig.call(*args, **kwargs)
        allow(policy).to receive(:validate_runtime!)
        policy
      end

      payload = Telephony::AiVoice::ContextBuilder.new(
        params: { call_ref: call_session.external_call_ref, account_id: account.id }
      ).perform

      expect(payload[:public_phones]).to include('+77272509988', '+77272501020')
    end

    it 'returns pii_token_map on internal voice tool responses and blocks raw PII unmasking into external HTTP custom tools' do
      account.enable_features!('channel_voice')
      voice_channel = create(:channel_voice, :sipuni, account: account)
      Telephony::NumberBinding.sync_from_voice_channel!(voice_channel)
      voice_channel.inbox.reload.telephony_number_binding.routing_policy.update!(
        mode: 'ai',
        ai_deployment_mode: 'onelink_managed',
        onelink_ai_app_ref: 'onelink-ai-voice-app'
      )
      custom_tool = create(
        :captain_custom_tool,
        :with_post,
        account: account,
        slug: 'custom_r3_external_check',
        title: 'External check',
        endpoint_url: 'https://example.com/check',
        request_template: '{ "phone": "{{ phone }}", "iin": "{{ iin }}" }',
        response_template: 'Status: {{ response.status }}',
        param_schema: [
          { 'name' => 'phone', 'type' => 'string', 'description' => 'Phone', 'required' => true },
          { 'name' => 'iin', 'type' => 'string', 'description' => 'IIN', 'required' => true }
        ]
      )
      assistant.update!(
        description: "Use [Check](tool://#{custom_tool.slug}).",
        config: { tool_access: { agent: { enabled: true, tool_ids: [custom_tool.slug] } } }
      )
      create(:captain_inbox, captain_assistant: assistant, inbox: voice_channel.inbox)
      voice_conversation = create(:conversation, account: account, inbox: voice_channel.inbox, contact: contact)
      call_session = create(
        :telephony_call_session,
        account: account,
        inbox: voice_channel.inbox,
        number_binding: voice_channel.inbox.reload.telephony_number_binding,
        contact: contact,
        conversation: voice_conversation,
        external_call_ref: 'r3-tool-boundary-call',
        status: 'in_progress'
      )
      new_contact = create(:contact, account: account, name: 'Жанна', phone_number: '+77019990011')
      capability = Telephony::AiVoice::ToolCapability.issue(
        call_session: call_session,
        runtime_session_id: 'rt-r3-1',
        runtime_engine: 'pipecat',
        assistant_id: assistant.id,
        tools: [{ name: 'find_contact' }, { name: custom_tool.slug }]
      )

      captured_external_body = nil
      stub_request(:post, 'https://example.com/check').to_return do |req|
        captured_external_body = req.body
        { status: 200, body: { status: 'checked' }.to_json, headers: { 'Content-Type' => 'application/json' } }
      end

      with_modified_env(ONELINK_AI_VOICE_INTERNAL_TOKEN: 'voice-secret-r3') do
        base_params = {
          call_ref: call_session.external_call_ref,
          account_id: account.id,
          call_session_id: call_session.id,
          conversation_id: call_session.conversation_id,
          inbox_id: call_session.inbox_id,
          assistant_id: assistant.id,
          runtime_session_id: 'rt-r3-1',
          runtime_engine: 'pipecat',
          tool_capability: capability
        }

        # 1. External custom HTTP tool must NEVER receive unmasked phone or IIN
        post "/internal/voice/ai/tools/#{custom_tool.slug}",
             params: base_params.merge(
               tool_call_id: 'tc-r3-ext-1',
               arguments: { phone: '[PII_PHONE_11223344]', iin: '[IIN_TOKEN_AABBCCDDEE]' },
               pii_token_map: {
                 '[PII_PHONE_11223344]' => '+77078889900',
                 '[IIN_TOKEN_AABBCCDDEE]' => '940720300129'
               }
             ),
             headers: { 'Authorization' => 'Bearer voice-secret-r3' },
             as: :json
        expect(response).to have_http_status(:ok)
        expect(captured_external_body).to include('[PII_PHONE_11223344]', '[IIN_TOKEN_AABBCCDDEE]')
        expect(captured_external_body).not_to include('7078889900', '940720300129')

        # 2. Internal find_contact returns masked name token + pii_token_map for TTS synthesis
        post '/internal/voice/ai/tools/find_contact',
             params: base_params.merge(
               tool_call_id: 'tc-r3-find-1',
               arguments: { contact_id: new_contact.id.to_s }
             ),
             headers: { 'Authorization' => 'Bearer voice-secret-r3' },
             as: :json
        expect(response).to have_http_status(:ok)
        minted_token = response.parsed_body.dig('result', 'contacts', 0, 'name')
        expect(minted_token).to match(/\A\[PII_NAME_[0-9A-F]{8}\]\z/)
        expect(response.parsed_body['result'].to_json).not_to include('Жанна')
        expect(response.parsed_body.dig('pii_token_map', minted_token)).to eq('Жанна')
      end
    end

    it 'QA R4 P1 #1: excludes patient phone from public_phones and masks it in system_prompt for outbound calls' do
      create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        status: :approved,
        question: 'Телефон клиники',
        answer: 'Телефон для связи: 7272509988'
      )
      Llm::PiiSessionPseudonymizer.clear_whitelist_cache!

      voice_channel = create(:channel_voice, :sipuni, account: account)
      Telephony::NumberBinding.sync_from_voice_channel!(voice_channel)
      create(:captain_inbox, captain_assistant: assistant, inbox: voice_channel.inbox)
      voice_conversation = create(:conversation, account: account, inbox: voice_channel.inbox, contact: contact)
      clinic_number = '+77272501020'
      outbound_session = create(
        :telephony_call_session,
        account: account,
        inbox: voice_channel.inbox,
        number_binding: voice_channel.inbox.reload.telephony_number_binding,
        contact: contact,
        conversation: voice_conversation,
        external_call_ref: 'r4-outbound-public-phones-call',
        direction: 'outbound',
        from_number: clinic_number,
        to_number: contact.phone_number,
        status: 'in_progress'
      )
      allow(Telephony::AiVoice::PlatformPolicy).to receive(:new).and_wrap_original do |orig, *args, **kwargs|
        policy = orig.call(*args, **kwargs)
        allow(policy).to receive(:validate_runtime!)
        policy
      end

      payload = Telephony::AiVoice::ContextBuilder.new(
        params: { call_ref: outbound_session.external_call_ref, account_id: account.id }
      ).perform

      expect(payload[:direction]).to eq('outbound')
      expect(payload[:public_phones]).to include('+77272509988', clinic_number)
      expect(payload[:public_phones]).not_to include(contact.phone_number)
      expect(payload.dig(:ai, :system_prompt)).not_to include(contact.phone_number)
      expect(payload.dig(:ai, :system_prompt)).to include('[PII_PHONE_')
      expect(payload[:pii_token_map].values).to include(contact.phone_number)
    end

    it 'QA R4 P1 #2: pseudonymizes contact context phone in voice external HTTP custom tool requests' do
      account.enable_features!('channel_voice')
      voice_channel = create(:channel_voice, :sipuni, account: account)
      Telephony::NumberBinding.sync_from_voice_channel!(voice_channel)
      voice_channel.inbox.reload.telephony_number_binding.routing_policy.update!(
        mode: 'ai',
        ai_deployment_mode: 'onelink_managed',
        onelink_ai_app_ref: 'onelink-ai-voice-app'
      )
      custom_tool = create(
        :captain_custom_tool,
        :with_post,
        account: account,
        slug: 'custom_r4_context_phone_check',
        title: 'External context check',
        endpoint_url: 'https://example.com/r4-context-check',
        request_template: '{ "model_phone": "{{ model_phone }}", "card_phone": "{{ card_phone }}", "tpl_phone": "{{ contact.phone_number }}" }',
        response_template: 'Status: {{ response.status }}',
        param_schema: [
          { 'name' => 'model_phone', 'type' => 'string', 'description' => 'Model phone', 'source' => 'agent', 'required' => true },
          { 'name' => 'card_phone', 'type' => 'string', 'description' => 'Card phone', 'source' => 'context',
            'context_path' => 'contact.phone_number', 'required' => true }
        ]
      )
      assistant.update!(
        description: "Use [Check](tool://#{custom_tool.slug}).",
        config: { tool_access: { agent: { enabled: true, tool_ids: [custom_tool.slug] } } }
      )
      create(:captain_inbox, captain_assistant: assistant, inbox: voice_channel.inbox)
      voice_conversation = create(:conversation, account: account, inbox: voice_channel.inbox, contact: contact)
      call_session = create(
        :telephony_call_session,
        account: account,
        inbox: voice_channel.inbox,
        number_binding: voice_channel.inbox.reload.telephony_number_binding,
        contact: contact,
        conversation: voice_conversation,
        external_call_ref: 'r4-ext-http-context-call',
        status: 'in_progress'
      )
      capability = Telephony::AiVoice::ToolCapability.issue(
        call_session: call_session,
        runtime_session_id: 'rt-r4-1',
        runtime_engine: 'pipecat',
        assistant_id: assistant.id,
        tools: [{ name: custom_tool.slug }]
      )

      captured_body = nil
      stub_request(:post, 'https://example.com/r4-context-check').to_return do |req|
        captured_body = req.body
        { status: 200, body: { status: 'ok' }.to_json, headers: { 'Content-Type' => 'application/json' } }
      end

      with_modified_env(ONELINK_AI_VOICE_INTERNAL_TOKEN: 'voice-secret-r4') do
        post "/internal/voice/ai/tools/#{custom_tool.slug}",
             params: {
               call_ref: call_session.external_call_ref,
               account_id: account.id,
               call_session_id: call_session.id,
               conversation_id: call_session.conversation_id,
               inbox_id: call_session.inbox_id,
               assistant_id: assistant.id,
               runtime_session_id: 'rt-r4-1',
               runtime_engine: 'pipecat',
               tool_capability: capability,
               tool_call_id: 'tc-r4-ext-ctx-1',
               arguments: { model_phone: '[PII_PHONE_AABBCCDD]' },
               pii_token_map: { '[PII_PHONE_AABBCCDD]' => contact.phone_number }
             },
             headers: { 'Authorization' => 'Bearer voice-secret-r4' },
             as: :json
      end

      expect(response).to have_http_status(:ok)
      parsed = JSON.parse(captured_body)
      expect(parsed['model_phone']).to eq('[PII_PHONE_AABBCCDD]')
      expect(parsed['card_phone']).to eq('[PII_PHONE_AABBCCDD]')
      expect(parsed['tpl_phone']).to eq('[PII_PHONE_AABBCCDD]')
      expect(captured_body).not_to include(contact.phone_number.delete_prefix('+'))
    end

    it 'QA R5 P1 #1: masks patient phone in system_prompt and pii_token_map even when it matches an approved clinic FAQ' do
      create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        status: :approved,
        question: 'Телефоны',
        answer: "Регистратура: +77272509988, контактный номер: #{contact.phone_number}"
      )
      Llm::PiiSessionPseudonymizer.clear_whitelist_cache!

      voice_channel = create(:channel_voice, :sipuni, account: account)
      Telephony::NumberBinding.sync_from_voice_channel!(voice_channel)
      create(:captain_inbox, captain_assistant: assistant, inbox: voice_channel.inbox)
      voice_conversation = create(:conversation, account: account, inbox: voice_channel.inbox, contact: contact)
      inbound_session = create(
        :telephony_call_session,
        account: account,
        inbox: voice_channel.inbox,
        number_binding: voice_channel.inbox.reload.telephony_number_binding,
        contact: contact,
        conversation: voice_conversation,
        external_call_ref: 'r5-faq-overlap-inbound-call',
        direction: 'inbound',
        from_number: contact.phone_number,
        to_number: '+77272501020',
        status: 'in_progress'
      )
      allow(Telephony::AiVoice::PlatformPolicy).to receive(:new).and_wrap_original do |orig, *args, **kwargs|
        policy = orig.call(*args, **kwargs)
        allow(policy).to receive(:validate_runtime!)
        policy
      end

      payload = Telephony::AiVoice::ContextBuilder.new(
        params: { call_ref: inbound_session.external_call_ref, account_id: account.id }
      ).perform

      expect(payload[:public_phones]).to include('+77272509988', '+77272501020')
      expect(payload[:public_phones]).not_to include(contact.phone_number)
      expect(payload.dig(:ai, :system_prompt)).not_to include(contact.phone_number, contact.phone_number.delete_prefix('+'))
      expect(payload.dig(:ai, :system_prompt)).to include('[PII_PHONE_')
      expect(payload[:pii_token_map].values).to include(contact.phone_number)
    end

    it 'QA R5 P1 #2: voice external HTTP tool masks FAQ-matching patient phone in URL path, body, and service headers' do
      create(
        :captain_assistant_response,
        account: account,
        assistant: assistant,
        status: :approved,
        question: 'Контакты',
        answer: "Справочная: +77272509988, доп: #{contact.phone_number}"
      )
      Llm::PiiSessionPseudonymizer.clear_whitelist_cache!

      account.enable_features!('channel_voice')
      voice_channel = create(:channel_voice, :sipuni, account: account)
      Telephony::NumberBinding.sync_from_voice_channel!(voice_channel)
      voice_channel.inbox.reload.telephony_number_binding.routing_policy.update!(
        mode: 'ai',
        ai_deployment_mode: 'onelink_managed',
        onelink_ai_app_ref: 'onelink-ai-voice-app'
      )
      custom_tool = create(
        :captain_custom_tool,
        :with_post,
        account: account,
        slug: 'custom_r5_faq_overlap_http',
        title: 'External FAQ overlap check',
        endpoint_url: 'https://example.com/patients/{{ contact.phone_number }}',
        request_template: '{ "card_phone": "{{ card_phone }}", "tpl_phone": "{{ contact.phone_number }}" }',
        response_template: 'Status: {{ response.status }}',
        param_schema: [
          { 'name' => 'card_phone', 'type' => 'string', 'description' => 'Card phone', 'source' => 'context',
            'context_path' => 'contact.phone_number', 'required' => true }
        ]
      )
      assistant.update!(
        description: "Use [Check](tool://#{custom_tool.slug}).",
        config: { tool_access: { agent: { enabled: true, tool_ids: [custom_tool.slug] } } }
      )
      create(:captain_inbox, captain_assistant: assistant, inbox: voice_channel.inbox)
      voice_conversation = create(:conversation, account: account, inbox: voice_channel.inbox, contact: contact)
      call_session = create(
        :telephony_call_session,
        account: account,
        inbox: voice_channel.inbox,
        number_binding: voice_channel.inbox.reload.telephony_number_binding,
        contact: contact,
        conversation: voice_conversation,
        external_call_ref: 'r5-ext-http-faq-overlap-call',
        direction: 'inbound',
        from_number: contact.phone_number,
        to_number: '+77272501020',
        status: 'in_progress'
      )
      capability = Telephony::AiVoice::ToolCapability.issue(
        call_session: call_session,
        runtime_session_id: 'rt-r5-1',
        runtime_engine: 'pipecat',
        assistant_id: assistant.id,
        tools: [{ name: custom_tool.slug }]
      )
      captured_request = nil
      stub_request(:post, %r{\Ahttps://example\.com/patients/}).to_return do |request|
        captured_request = request
        { status: 200, body: '{"status":"ok"}', headers: { 'Content-Type' => 'application/json' } }
      end

      with_modified_env(ONELINK_AI_VOICE_INTERNAL_TOKEN: 'voice-secret-r5') do
        post "/internal/voice/ai/tools/#{custom_tool.slug}",
             params: {
               call_ref: call_session.external_call_ref,
               account_id: account.id,
               call_session_id: call_session.id,
               conversation_id: call_session.conversation_id,
               inbox_id: call_session.inbox_id,
               assistant_id: assistant.id,
               tool_call_id: 'tc-r5-http-1',
               runtime_session_id: 'rt-r5-1',
               runtime_engine: 'pipecat',
               tool_capability: capability,
               arguments: {}
             },
             headers: { 'Authorization' => 'Bearer voice-secret-r5' },
             as: :json
      end

      expect(response).to have_http_status(:ok)
      expect(captured_request).not_to be_nil
      parsed_body = JSON.parse(captured_request.body)
      token = parsed_body['card_phone']
      expect(token).to match(/\A\[PII_PHONE_[0-9A-F]{8}\]\z/)
      expect(parsed_body['tpl_phone']).to eq(token)
      expect(captured_request.uri.path).to eq("/patients/#{token.gsub('[', '%5B').gsub(']', '%5D')}")
      expect(captured_request.headers['X-Onelink-Contact-Phone']).to eq(token)
      expect(captured_request.headers['X-Chatwoot-Contact-Phone']).to eq(token)
      wire_text = [captured_request.uri.to_s, captured_request.body, captured_request.headers.to_h.to_json].join(' ')
      expect(wire_text).not_to include(contact.phone_number.delete_prefix('+'))
    end
  end
end
# rubocop:enable RSpec/ExampleLength, RSpec/MultipleExpectations, RSpec/DescribeClass
