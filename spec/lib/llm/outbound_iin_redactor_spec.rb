# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Llm::OutboundIinRedactor do
  describe '.redact_payload' do
    let(:sample_payload) do
      {
        model: 'openai/gpt-5.4-mini',
        id: '940720300129',
        messages: [
          { role: 'system', content: 'Карточка пациента: 940720300129' },
          {
            role: 'user',
            content: [
              { type: 'text', text: 'Мой ИИН 900101300123 и телефон +7 701 123 45 67' },
              { type: 'image_url', image_url: { url: 'data:image/jpeg;base64,940720300129AAAA' } }
            ]
          },
          {
            role: 'tool',
            tool_call_id: 'call_940720300129',
            content: '{"contact":{"name":"Асет","iin":"900101300123","note":"940720-300129"}}'
          }
        ],
        extra: { 'iin' => '900101300123', 'thought_signature' => '940720300129' }
      }
    end

    it 'deep-redacts personal and labeled IINs without mutating the input hash' do
      snapshot = Marshal.load(Marshal.dump(sample_payload))
      redacted = described_class.redact_payload(sample_payload)

      expect(sample_payload).to eq(snapshot)
      expect(redacted[:messages][0][:content]).to eq('Карточка пациента: [ИИН СКРЫТ]')
      expect(redacted[:messages][1][:content][0][:text]).to eq('Мой ИИН [ИИН СКРЫТ] и телефон [ТЕЛЕФОН СКРЫТ]')
      expect(redacted[:messages][2][:content]).to eq('{"contact":{"name":"Асет","iin":"[ИИН СКРЫТ]","note":"[ИИН СКРЫТ]"}}')
      expect(redacted[:extra]['iin']).to eq('[ИИН СКРЫТ]')
    end

    it 'preserves skipped metadata keys and data URIs untouched' do
      redacted = described_class.redact_payload(sample_payload)

      expect(redacted[:id]).to eq('940720300129')
      expect(redacted[:messages][1][:content][1][:image_url][:url]).to eq('data:image/jpeg;base64,940720300129AAAA')
      expect(redacted[:messages][2][:tool_call_id]).to eq('call_940720300129')
      expect(redacted[:extra]['thought_signature']).to eq('940720300129')
    end

    it 'redacts nested data/provider/file hashes and client_identifier keys while preserving base64 media data' do
      payload = {
        'data' => { 'patient' => { 'iin' => '900101300123', 'client_identifier' => '900101300123', 'note' => '940720300129' } },
        'provider' => { 'prompt' => 'Пациент 940720300129' },
        'file' => { 'filename' => 'card_940720300129.pdf' },
        'inline_media' => { 'type' => 'base64', 'media_type' => 'image/jpeg', 'data' => '940720300129AAAA' }
      }

      redacted = described_class.redact_payload(payload)

      expect(redacted['data']['patient']).to eq('iin' => '[ИИН СКРЫТ]', 'client_identifier' => '[ИИН СКРЫТ]', 'note' => '[ИИН СКРЫТ]')
      expect(redacted['provider']['prompt']).to eq('Пациент [ИИН СКРЫТ]')
      expect(redacted['file']['filename']).to eq('card_[ИИН СКРЫТ].pdf')
      expect(redacted['inline_media']['data']).to eq('940720300129AAAA')
    end
  end

  describe 'outbound LLM HTTP gateways' do
    it 'redacts IINs in RubyLLM::Connection#post before the payload leaves OneLink' do
      stub = stub_request(:post, 'https://openrouter.ai/api/v1/chat/completions').with do |request|
        body = JSON.parse(request.body)
        expect(request.body).not_to include('940720300129', '900101300123')
        expect(body.dig('messages', 0, 'content')).to eq('Пациент [ИИН СКРЫТ], ИИН: [ИИН СКРЫТ]')
        true
      end.to_return(
        status: 200,
        headers: { 'Content-Type' => 'application/json' },
        body: {
          id: 'gen-1',
          model: 'openai/gpt-5.4-mini',
          choices: [{ index: 0, message: { role: 'assistant', content: 'Готово' }, finish_reason: 'stop' }],
          usage: { prompt_tokens: 10, completion_tokens: 2, total_tokens: 12 }
        }.to_json
      )

      context = RubyLLM.context do |config|
        config.openrouter_api_key = 'synthetic-key'
        config.openrouter_api_base = 'https://openrouter.ai/api/v1'
      end
      provider = RubyLLM::Providers::OpenRouter.new(context.config)
      connection = RubyLLM::Connection.new(provider, context.config)

      response = connection.post('chat/completions', {
                                   model: 'openai/gpt-5.4-mini',
                                   messages: [{ role: 'user', content: 'Пациент 940720300129, ИИН: 900101300123' }]
                                 })

      expect(response.status).to eq(200)
      expect(stub).to have_been_requested.once
    end

    it 'redacts IINs in Llm::OpenRouterDecisionClient outbound state and questions' do
      criteria = { 'ok' => 'Valid', 'other' => 'Other' }
      stub = stub_request(:post, 'https://openrouter.ai/api/alpha/decisions').with do |request|
        expect(request.body).not_to include('940720300129', '900101300123')
        parsed = JSON.parse(request.body)
        expect(parsed.dig('state', 'messages', 0)).to eq('Мой ИИН [ИИН СКРЫТ]')
        expect(parsed.dig('questions', 'reason', 'instructions')).to eq('Проверь [ИИН СКРЫТ]')
        expect(parsed.dig('questions', 'reason', 'criteria')).to eq(criteria)
        true
      end.to_return(
        status: 200,
        body: {
          id: 'gen-dec',
          model: 'microsoft/microsoft-decision-1',
          answers: { reason: { choice: 'ok', confidence: 0.99 } },
          usage: { input_tokens: 10, output_tokens: 1, cost: 0.0 }
        }.to_json
      )

      result = Llm::OpenRouterDecisionClient.choose(
        state: { messages: ['Мой ИИН 900101300123'] },
        criteria: criteria,
        instructions: 'Проверь 940720300129',
        model: 'microsoft/microsoft-decision-1',
        api_key: 'synthetic-key'
      )

      expect(result.choice).to eq('ok')
      expect(stub).to have_been_requested.once
    end

    it 'redacts IINs in Llm::OpenRouterEmbeddingClient outbound input' do
      stub = stub_request(:post, 'https://openrouter.ai/api/v1/embeddings').with do |request|
        expect(request.body).not_to include('940720300129')
        expect(JSON.parse(request.body)['input']).to eq(['Запись пациента [ИИН СКРЫТ] на УЗИ'])
        true
      end.to_return(
        status: 200,
        body: { data: [{ index: 0, embedding: [0.1, 0.2] }], usage: { prompt_tokens: 5 } }.to_json
      )

      result = Llm::OpenRouterEmbeddingClient.embed(
        ['Запись пациента 940720300129 на УЗИ'],
        model: 'qwen/qwen3-embedding-8b',
        api_key: 'synthetic-key'
      )

      expect(result.vectors).to eq([[0.1, 0.2]])
      expect(stub).to have_been_requested.once
    end

    it 'redacts IINs in Llm::OpenRouterRerankClient outbound query and documents' do
      stub = stub_request(:post, 'https://openrouter.ai/api/v1/rerank').with do |request|
        expect(request.body).not_to include('940720300129', '900101300123')
        parsed = JSON.parse(request.body)
        expect(parsed['query']).to eq('Пациент [ИИН СКРЫТ]')
        expect(parsed['documents']).to eq(['ИИН: [ИИН СКРЫТ]'])
        true
      end.to_return(
        status: 200,
        body: { results: [{ index: 0, relevance_score: 0.91 }], usage: {} }.to_json
      )

      result = Llm::OpenRouterRerankClient.rerank(
        query: 'Пациент 940720300129',
        documents: ['ИИН: 900101300123'],
        model: 'cohere/rerank-v3.5',
        api_key: 'synthetic-key'
      )

      expect(result.results.first.index).to eq(0)
      expect(stub).to have_been_requested.once
    end

    it 'redacts IINs in Llm::OpenRouterTranscriptionClient provider prompt while leaving base64 audio data intact' do
      Tempfile.create(['sample', '.wav']) do |audio|
        audio.binmode
        audio.write('RIFF0000WAVE')
        audio.flush

        expected_b64 = Base64.strict_encode64('RIFF0000WAVE')
        stub = stub_request(:post, 'https://openrouter.ai/api/v1/audio/transcriptions').with do |request|
          expect(request.body).not_to include('940720300129')
          parsed = JSON.parse(request.body)
          expect(parsed.dig('input_audio', 'data')).to eq(expected_b64)
          expect(parsed.dig('provider', 'options', 'openai', 'prompt')).to eq('Контекст: [ИИН СКРЫТ]')
          true
        end.to_return(status: 200, body: { text: 'Здравствуйте', usage: { seconds: 2 } }.to_json)

        transcription = Llm::OpenRouterTranscriptionClient.transcribe(
          audio.path,
          model: 'openai/gpt-4o-transcribe',
          api_key: 'synthetic-key',
          prompt: 'Контекст: 940720300129'
        )

        expect(transcription.text).to eq('Здравствуйте')
        expect(stub).to have_been_requested.once
      end
    end
  end

  describe 'LLM formatters and Captain::ContextFields' do
    it 'strips iin/medelement_iin attributes and redacts embedded IINs across LLM formatters' do
      account = create(:account)
      account.enable_features!('scheduling')
      create(:custom_attribute_definition, account: account, attribute_key: 'iin', attribute_display_name: 'ИИН', attribute_model: :contact_attribute)
      create(
        :custom_attribute_definition,
        account: account,
        attribute_key: 'clinic_branch',
        attribute_display_name: 'Филиал',
        attribute_model: :contact_attribute
      )

      contact = create(
        :contact,
        account: account,
        name: 'Айгуль',
        identifier: '940720300129',
        custom_attributes: { 'iin' => '940720300129', 'medelement_iin' => '940720300129', 'clinic_branch' => 'Алматы' }
      )
      create(:note, account: account, contact: contact, content: 'ИИН пациента 940720300129')

      contact_text = LlmFormatter::ContactLlmFormatter.new(contact).format
      expect(contact_text).not_to include('940720300129')
      expect(contact_text).to include('Филиал: Алматы', '[ИИН СКРЫТ]')

      conversation = create(:conversation, account: account, contact: contact)
      create(:message, account: account, inbox: conversation.inbox, conversation: conversation, sender: contact,
                       message_type: :incoming, content: 'Здравствуйте, мой ИИН 900101300123')

      conv_text = LlmFormatter::ConversationLlmFormatter.new(conversation).format(include_contact_details: true)
      expect(conv_text).not_to include('940720300129', '900101300123')
      expect(conv_text).to include('[ИИН СКРЫТ]')

      doctor = create(:scheduling_resource, account: account, name: 'Доктор А', timezone: 'Asia/Almaty')
      appointment = create(
        :scheduling_appointment,
        account: account,
        contact: contact,
        resource: doctor,
        starts_at: 1.day.from_now,
        ends_at: 1.day.from_now + 30.minutes,
        client_identifier: '940720300129',
        custom_attributes: { 'iin' => '940720300129', 'comment' => 'Карта 940720300129' }
      )

      appt_text = LlmFormatter::Scheduling::AppointmentLlmFormatter.new(appointment).format
      expect(appt_text).not_to include('940720300129')
      expect(appt_text).to include('[ИИН СКРЫТ]')
    end

    it 'hides IINs in both Captain::ContextFields prompt mode and outgoing customer runtime text while preserving non-IIN fields' do
      account = create(:account)
      account.enable_features!('scheduling')
      create(:custom_attribute_definition, account: account, attribute_key: 'iin', attribute_display_name: 'ИИН', attribute_model: :contact_attribute)
      assistant = create(
        :captain_assistant,
        account: account,
        description: 'ID: [$ID](field://contact.identifier), IIN: [$IIN](field://contact.custom_attributes.iin)'
      )
      contact = create(:contact, account: account, name: 'Айгуль', identifier: '940720300129', custom_attributes: { 'iin' => '900101300123' })
      conversation = create(:conversation, account: account, contact: contact)

      runtime_state = Captain::ContextFields.runtime_state_for(account: account, conversation: conversation, assistant: assistant)
      prompt_rendered = assistant.agent_instructions(Captain::Runtime::RunContext.new({ state: runtime_state }))
      customer_rendered = assistant.render_runtime_text(
        'ID: [$ID](field://contact.identifier), IIN: [$IIN](field://contact.custom_attributes.iin)',
        conversation: conversation
      )

      expect(prompt_rendered).to include('ID: not specified, IIN: not specified')
      expect(prompt_rendered).not_to include('940720300129')
      expect(customer_rendered).to eq('ID: [ИИН СКРЫТ], IIN: [ИИН СКРЫТ]')

      crm_contact = create(:contact, account: account, name: 'Айгуль', identifier: 'CRM-004219')
      crm_conversation = create(:conversation, account: account, contact: crm_contact)
      non_iin_rendered = assistant.render_runtime_text(
        'ID: [$ID](field://contact.identifier), Имя: [$Name](field://contact.name)',
        conversation: crm_conversation
      )
      expect(non_iin_rendered).to eq('ID: CRM-004219, Имя: Айгуль')
    end

    it 'exposes tokenized [IIN_TOKEN_...] parameter descriptions in Telephony::AiVoice::ToolDispatchService catalog' do
      account = create(:account)
      account.enable_features!('scheduling')
      assistant = create(:captain_assistant, account: account)
      allow(assistant).to receive(:voice_runtime_agent_tools).and_return(
        [{ id: 'search_appointments' }, { id: 'update_my_contact' }, { id: 'update_contact' }]
      )

      catalog = Telephony::AiVoice::ToolDispatchService.captain_tool_catalog(assistant)
      by_name = catalog.index_by { |entry| entry['name'] }

      expect(by_name.dig('search_appointments', 'description')).to include('[IIN_TOKEN_...]')
      %w[client_identifier iin identifier].zip(%w[search_appointments update_my_contact update_contact]).each do |param, tname|
        desc = by_name.dig(tname, 'parameters', 'properties', param, 'description')
        expect(desc).to include('[IIN_TOKEN_...]', 'never ask the caller to dictate a 12-digit IIN on a voice call')
      end

      override = Telephony::AiVoice::ToolDispatchService.agent_tool_text_override(id: 'update_my_contact')
      expect(override.hidden_params).not_to include('iin')
    end
  end

  describe 'QA R14 structured entity and SIP protocol boundaries' do
    let(:account) { create(:account) }

    it 'masks nested profile.name on contact_id/kind=contact, keeps serialized service open, and gates operator_agent_aor to protocol sip:' do
      create(:scheduling_resource, account: account, name: 'Сарсенов Ерлан', custom_attributes: { 'public_display_name' => 'Сарсенов' })
      Llm::PiiSessionPseudonymizer.clear_whitelist_cache!
      patient = create(:contact, account: account, name: 'Алмас', last_name: 'Сарсенов')

      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: "r14-redactor:#{patient.id}", contact: patient) do
        contact_profile = described_class.redact_payload(
          { 'contact_id' => 51, 'profile' => { 'name' => 'Мадина Рахимова' }, 'service' => JSON.generate({ 'name' => 'УЗИ сердца' }) }
        )
        expect(contact_profile.dig('profile', 'name')).to match(/\A\[PII_NAME_[0-9A-F]{8}\] \[PII_NAME_[0-9A-F]{8}\]\z/)
        expect(JSON.parse(contact_profile['service'])['name']).to eq('УЗИ сердца')

        catalog = described_class.redact_payload({ 'resources' => { 'items' => [{ 'name' => 'Сарсенов' }] } })
        expect(catalog.dig('resources', 'items', 0, 'name')).to eq('Сарсенов')

        email_in_sip = described_class.redact_payload(
          { 'messages' => [{ 'role' => 'user', 'content' => '{"operator_agent_aor":"patient.r14@example.test"}' }],
            'operator_agent_aor' => 'sips:101@clinic.kz' }
        )
        expect(email_in_sip['operator_agent_aor']).to eq('sips:101@clinic.kz')
        expect(email_in_sip.dig('messages', 0, 'content')).to match(/"operator_agent_aor":"\[PII_EMAIL_[0-9A-F]{8}\]"/)
      end
    end
  end

  describe 'QA R15 remediation: role contacts, mixed name tokens, truncated JSON, and strict SIP scope' do
    let(:account) { create(:account) }

    it 'masks role-based patient contacts, mixed token name fields, truncated patient JSON, and invalid or nested SIP AORs' do
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: "r15-redactor:#{account.id}") do
        Llm::PiiSessionPseudonymizer.register_clinic_emails!('info@dostarmed.kz')

        role_contact = described_class.redact_payload({ 'role' => 'contact', 'resource_id' => 7, 'name' => 'Нурлан Садыков' })
        expect(role_contact['name']).to match(/\A\[PII_NAME_[0-9A-F]{8}\] \[PII_NAME_[0-9A-F]{8}\]\z/)

        mixed = described_class.redact_payload({ 'client_name' => '[NAME_1] Садыков' })
        expect(mixed['client_name']).to match(/\A\[NAME_1\] \[PII_NAME_[0-9A-F]{8}\]\z/)

        trunc = described_class.redact_payload(
          { 'content' => '{"resources":[{"resource_id":1,"name":"Алия Нуртаева"}],"patient":{"contact_id":42,"name":"Нурлан Садыков"' }
        )
        expect(trunc['content']).to include('Алия Нуртаева')
        expect(trunc['content']).not_to include('Нурлан')
        expect(trunc['content']).not_to include('Садыков')

        user_msg = described_class.redact_payload(
          { 'role' => 'user', 'content' => [{ 'type' => 'text', 'operator_agent_aor' => 'sip:agent@pbx.example.com' }] }
        )
        expect(user_msg.dig('content', 0, 'operator_agent_aor')).to include('[PII_EMAIL_')

        public_email_aor = described_class.redact_payload({ 'operator_agent_aor' => 'info@dostarmed.kz' })
        expect(public_email_aor['operator_agent_aor']).to match(/\A\[PII_EMAIL_[0-9A-F]{8}\]\z/)
      end
    end
  end

  describe 'QA R16 remediation: lone UTF-16 surrogates, O(N) truncated JSON perf, bare local phones, and AOR email parity' do
    let(:account) { create(:account) }

    it 'emits valid UTF-8 and masks patient names without crashing on lone surrogates in truncated JSON' do
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: "r16-surrogates:#{account.id}") do
        patient_repros = [
          '{"patient":{"contact_id":9,"name":"Нурлан \uD83D',
          '{"patient":{"note":"\uD83D","name":"Нурлан Садыков"',
          '{"patient":{"\uD83D":"x","contact_id":9,"name":"Нурлан Садыков"',
          '{"patient":{"contact_id":9,"name":"Нурлан \uDC00',
          '{"patient":{"note":"\uDC00","name":"Нурлан Садыков"}}'
        ]

        patient_repros.each do |raw|
          out = described_class.redact_payload({ 'content' => raw })['content']
          expect(out.encoding).to eq(Encoding::UTF_8)
          expect(out.valid_encoding?).to be(true)
          expect(out).not_to include('Нурлан')
          expect(out).not_to include('Садыков')
          expect(out).to include('[PII_NAME_')
        end
      end
    end

    it 'handles lone surrogates in role values and decodes valid UTF-16 surrogate pairs cleanly' do
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: "r16-surrogates-2:#{account.id}") do
        role_repro = described_class.redact_payload(
          { 'content' => '{"resources":[{"name":"Нурлан Садыков","role":"\uD83D' }
        )['content']
        expect(role_repro.encoding).to eq(Encoding::UTF_8)
        expect(role_repro.valid_encoding?).to be(true)

        valid_pair = described_class.redact_payload(
          { 'content' => '{"patient":{"contact_id":9,"name":"Нурлан \uD83D\uDE00' }
        )['content']
        expect(valid_pair.valid_encoding?).to be(true)
        expect(valid_pair).not_to include('Нурлан')
        expect(valid_pair).to include('[PII_NAME_')
      end
    end

    it 'redacts 40KB unclosed and closed truncated JSON arrays in linear time well under 500ms' do
      items = (1..300).map { |i| %({"resource_id":#{i},"name":"Алия Нуртаева","bio":"#{'x' * 80}"}) }.join(',')
      unclosed = %({"resources":[#{items},"patient":{"contact_id":9,"name":"Нурлан Садыков")
      closed = %({"resources":[#{items}],"patient":{"contact_id":9,"name":"Нурлан Садыков")

      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: "r16-perf:#{account.id}") do
        allow(Llm::PiiSessionPseudonymizer).to receive(:fetch_clinic_doctor_names).and_return(['Алия Нуртаева'])

        [unclosed, closed].each do |raw|
          t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          out = described_class.redact_payload({ 'content' => raw })['content']
          elapsed_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0

          expect(elapsed_ms).to be < 500.0
          expect(out).to include('Алия Нуртаева')
          expect(out).not_to include('Нурлан')
          expect(out).not_to include('Садыков')
          expect(out).to include('[PII_NAME_')
        end
      end
    end

    it 'masks bare 10-digit Kazakh/Russian geo phones in structured phone keys while preserving clinic phones and order_id' do
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: "r16-phones:#{account.id}") do
        Llm::PiiSessionPseudonymizer.register_clinic_phones!('+77270009999')

        nested = described_class.redact_payload({ 'contact' => { 'profile' => { 'name' => 'Нурлан Садыков', 'phone' => '7270000137' } } })
        expect(nested.dig('contact', 'profile', 'phone')).to match(/\A\[PII_PHONE_[0-9A-F]{8}\]\z/)

        flat = described_class.redact_payload({ 'client_phone' => '7270000137', 'contact_phone' => '7172550199', 'mobile' => '9161234567' })
        expect(flat.values).to all(match(/\A\[PII_PHONE_[0-9A-F]{8}\]\z/))

        json_phone = described_class.redact_payload({ 'text' => '{"contact":{"phone":"7270000137"}}' })
        expect(json_phone['text']).not_to include('7270000137')
        expect(json_phone['text']).to include('[PII_PHONE_')

        clinic_and_order = described_class.redact_payload({ 'clinic' => { 'phone' => '7270009999' }, 'order_id' => '7270000137' })
        expect(clinic_and_order.dig('clinic', 'phone')).to eq('7270009999')
        expect(clinic_and_order['order_id']).to eq('7270000137')
      end
    end

    it 'masks public clinic emails inside JSON-string operator_agent_aor without poisoning clinic FAQ' do
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: "r16-aor:#{account.id}") do
        Llm::PiiSessionPseudonymizer.register_clinic_emails!('info@clinic.kz')

        [
          '{"email":"info@clinic.kz"}',
          '{"note":"Contact info@clinic.kz"}',
          '{"email":"info@clinic.kz"'
        ].each do |raw_aor|
          res = described_class.redact_payload({ 'operator_agent_aor' => raw_aor })
          expect(res['operator_agent_aor']).not_to include('info@clinic.kz')
          expect(res['operator_agent_aor']).to include('[PII_EMAIL_')
        end

        faq = described_class.redact_payload({ 'faq' => 'Пишите на info@clinic.kz' })
        expect(faq['faq']).to include('info@clinic.kz')
      end
    end
  end

  describe 'QA R17 remediation: UTF-8 token-bracket safety, ellipsis truncated JSON, phone punctuation parity, and dict AOR email' do
    let(:account) { create(:account) }

    it 'does not raise ArgumentError on [P/[I followed by multi-byte Cyrillic, Kazakh, or emoji UTF-8' do
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: "r17-brackets:#{account.id}") do
        plain_repros = [
          'Пациент [Pимя] звонит',
          'Документ [Iинн] готов',
          'Статус [P🏥] проверен',
          '{"a":1,"b":2,"c":3} [Pаа]'
        ]

        plain_repros.each do |raw|
          out = described_class.redact_payload({ 'content' => raw })['content']
          expect(out).to eq(raw)
          expect(out.encoding).to eq(Encoding::UTF_8)
          expect(out.valid_encoding?).to be(true)
        end

        json_repro = '{"note":"ok","tag":[Pациент],"patient":{"contact_id":9,"name":"Нурлан Садыков"'
        masked = described_class.redact_payload({ 'content' => json_repro })['content']
        expect(masked.valid_encoding?).to be(true)
        expect(masked).not_to include('Нурлан', 'Садыков')
        expect(masked).to include('[PII_NAME_')
      end
    end

    it 'masks patient names on truncated JSON containing Unicode ellipsis U+2026 in closed strings' do
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: "r17-ellipsis-closed:#{account.id}") do
        closed_ellipsis_repros = [
          '{"patient":{"note":"Пациент жалуется…","contact_id":9,"name":"Нурлан Садыков"',
          '{"summary":"Короткий текст…","client_name":"Нурлан Садыков","contact_id":9',
          '{"note":"Начало… конец","patient":{"contact_id":9,"name":"Нурлан Садыков"',
          '{"resources":[{"name":"Нурлан Садыков…","role":"contact","extra":"x"',
          '{"ok":1} {"patient":{"bio":"текст…","name":"Нурлан Садыков"'
        ]

        closed_ellipsis_repros.each do |raw|
          out = described_class.redact_payload({ 'content' => raw })['content']
          expect(out.valid_encoding?).to be(true)
          expect(out).not_to include('Нурлан', 'Садыков')
          expect(out).to include('[PII_NAME_')
        end
      end
    end

    it 'masks patient names on truly truncated JSON values ending with Unicode ellipsis at EOF or newline' do
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: "r17-ellipsis-eof:#{account.id}") do
        eof_trunc = described_class.redact_payload(
          { 'content' => '{"patient":{"contact_id":9,"name":"Нурлан Садыков…' }
        )['content']
        expect(eof_trunc).not_to include('Нурлан', 'Садыков')
        expect(eof_trunc).to end_with('…')
        expect(eof_trunc).to include('[PII_NAME_')

        nl_trunc = described_class.redact_payload(
          { 'content' => %({"patient":{"contact_id":9,"name":"Нурлан Садыков…\nnext line) }
        )['content']
        expect(nl_trunc).not_to include('Нурлан', 'Садыков')
        expect(nl_trunc).to include("…\nnext line")

        mid_unclosed = described_class.redact_payload(
          { 'content' => '{"patient":{"contact_id":9,"name":"Нурлан… Садыков' }
        )['content']
        expect(mid_unclosed).not_to include('Нурлан', 'Садыков')
      end
    end

    it 'matches Pipecat parity on structured phone trailing punctuation and negative controls' do
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: "r17-phones:#{account.id}") do
        Llm::PiiSessionPseudonymizer.register_clinic_phones!('+77270009999')

        ['7270000137;', '7270000137,', '7270000137/'].each do |raw_phone|
          res = described_class.redact_payload({ 'phone' => raw_phone })
          expect(res['phone']).to match(/\A\[PII_PHONE_[0-9A-F]{8}\]\z/)
        end

        expect(described_class.redact_payload({ 'phone' => '7270000137!!!' })['phone']).to eq('7270000137!!!')
        expect(described_class.redact_payload({ 'phone' => 'order 7270000137' })['phone']).to match(/\A\[PII_PHONE_[0-9A-F]{8}\]\z/)
        expect(described_class.redact_payload({ 'phone' => '[PII_PHONE_ABCD1234]' })['phone']).to eq('[PII_PHONE_ABCD1234]')
        expect(described_class.redact_payload({ 'clinic' => { 'phone' => '7270009999;' } }).dig('clinic', 'phone')).to eq('7270009999;')
        expect(described_class.redact_payload({ 'order_id' => '7270000137' })['order_id']).to eq('7270000137')
        expect(described_class.redact_payload({ 'client_phone' => '7270009999;' })['client_phone']).to match(/\A\[PII_PHONE_[0-9A-F]{8}\]\z/)
      end
    end

    it 'masks clinic emails inside dict operator_agent_aor containers without poisoning FAQ turns' do
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: "r17-aor-dict:#{account.id}") do
        Llm::PiiSessionPseudonymizer.register_clinic_emails!('info@clinic.kz')

        dict_aor = described_class.redact_payload({ 'operator_agent_aor' => { 'email' => 'info@clinic.kz' } })
        expect(dict_aor.dig('operator_agent_aor', 'email')).to match(/\A\[PII_EMAIL_[0-9A-F]{8}\]\z/)
        expect(described_class.redact_payload({ 'faq' => 'Пишите на info@clinic.kz' })['faq']).to include('info@clinic.kz')
      end
    end
  end
end
