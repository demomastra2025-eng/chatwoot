require 'rails_helper'

RSpec.describe Telephony::AiVoice::ContextBuilder do
  describe 'voice response policy' do
    subject(:builder) { described_class.allocate }

    before do
      builder.instance_variable_set(
        :@ai_settings,
        'max_sentences' => 4,
        'language' => 'ru-KZ',
        'input_language_priorities' => %w[ru-KZ kk-KZ en-US]
      )
    end

    it 'allows a longer complete answer when the caller explicitly asks for detail' do
      expect(builder.send(:response_length_prompt)).to include('не длиннее 4 предложений', 'не обрывай')
    end

    it 'makes ordered input languages explicit for short ambiguous speech' do
      expect(builder.send(:language_priority_prompt)).to include('ru-KZ → kk-KZ → en-US', 'короткой')
    end

    it 'requires a concrete next step instead of generic repeated prompts' do
      expect(described_class::DEFAULT_SYSTEM_PROMPT).to include('следующий полезный шаг', 'Не повторяй общие фразы')
    end
  end

  describe '#captain_runtime_state_for_prompt' do
    let(:account) { create(:account, captain_runtime: { 'assistant_thinking_effort' => 'low' }) }
    let(:whatsapp_channel) do
      create(
        :channel_whatsapp,
        account: account,
        provider: 'whatsapp_cloud',
        provider_config: { 'ai_voice_enabled' => true },
        sync_templates: false,
        validate_provider_config: false
      )
    end
    let(:inbox) { whatsapp_channel.inbox }
    let(:conversation) { create(:conversation, account: account, inbox: inbox) }
    let(:assistant) { create(:captain_assistant, account: account) }
    let(:call_session) do
      create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        inbox: inbox,
        number_binding: nil,
        external_call_ref: 'whatsapp:wacid-test-call'
      )
    end

    before do
      create(:captain_inbox, inbox: inbox, captain_assistant: assistant)
    end

    it 'uses the lightweight runtime preferences instead of full captain preferences' do
      builder = described_class.new(
        params: {
          'call_ref' => call_session.external_call_ref,
          'account_id' => account.id
        }
      )
      resolved_account = builder.send(:account)

      expect(resolved_account).not_to receive(:captain_preferences)
      expect(resolved_account).to receive(:captain_runtime_preferences).and_call_original

      state = builder.send(:captain_runtime_state_for_prompt)

      expect(state[:captain_runtime]['assistant_thinking_effort']).to eq('low')
    end

    it 'keeps another clinical patient out of the voice prompt state' do
      account.enable_features!('scheduling')
      assistant.update!(usage_mode: 'external_agent')
      own = create(:scheduling_appointment, account: account, contact: conversation.contact,
                                            starts_at: 2.hours.from_now, ends_at: 150.minutes.from_now)
      child = create(:contact, account: account)
      create(:scheduling_appointment, account: account, contact: conversation.contact, patient_contact: child,
                                      conversation: conversation, starts_at: 10.minutes.from_now, ends_at: 40.minutes.from_now,
                                      client_comment: 'Private child clinical comment')
      builder = described_class.new(params: { 'call_ref' => call_session.external_call_ref, 'account_id' => account.id })

      state = builder.send(:captain_runtime_state_for_prompt)

      expect(state.dig(:appointment, :id)).to eq(own.id)
      expect(state.fetch(:appointment).keys).to contain_exactly(:id, :resource_name, :start_date, :start_time, :status, :summary)
      summary = state.dig(:appointment, :summary)
      expect(summary).to include(shown: 1, total: 1, scope: { kind: 'current_contact', contact_id: conversation.contact_id })
      expect(summary[:groups].flat_map { |group| group[:items].pluck(:id) }).to eq([own.id])
      expect(state.to_json).not_to include('Private child clinical comment')
    end
  end

  describe '#fast_captain_voice_prompt' do
    let(:account) { create(:account) }
    let(:whatsapp_channel) do
      create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false,
                                provider_config: { 'ai_voice_enabled' => true })
    end
    let(:inbox) { whatsapp_channel.inbox }
    let(:conversation) { create(:conversation, account: account, inbox: inbox) }
    let(:assistant) { create(:captain_assistant, account: account, description: 'Запись к гинекологу.') }
    let(:call_session) do
      create(:telephony_call_session, account: account, conversation: conversation, inbox: inbox, number_binding: nil,
                                      external_call_ref: 'whatsapp:wacid-clinic-context')
    end
    let(:builder) { described_class.new(params: { 'call_ref' => call_session.external_call_ref, 'account_id' => account.id }) }

    before { create(:captain_inbox, inbox: inbox, captain_assistant: assistant) }

    it 'has the clinic context of the account right after the description of the agent' do
      account.update!(captain_clinic_context: "Клиника:\n- МО «Әлия», г. Актобе.")

      prompt = builder.send(:fast_captain_voice_prompt)

      expect(prompt).to include("Запись к гинекологу.\n\nClinic:\nКлиника:\n- МО «Әлия», г. Актобе.")
    end

    it 'has no clinic block when the account has no clinic context' do
      expect(builder.send(:fast_captain_voice_prompt)).not_to include('Clinic:')
    end

    it 'exposes clinic doctor display names in public_names when building voice context payload' do
      create(:scheduling_resource, account: account, name: 'Сарсенов Ерлан',
                                   custom_attributes: { 'public_display_name' => 'Мирзоев Бахтияр' })
      Llm::PiiSessionPseudonymizer.clear_whitelist_cache!

      payload = Llm::PiiSessionPseudonymizer.with_session_scope(
        account_id: account.id, scope_id: "voice-public-names:#{conversation.id}", conversation: conversation
      ) do
        builder.send(:build_voice_context_payload, call_session)
      end

      expect(payload[:public_names]).to include('Сарсенов Ерлан', 'Мирзоев Бахтияр')
    end

    it 'QA R11 P1 #4: seeds third-party patients from conversation-linked appointments into pii_token_map' do
      resource = create(:scheduling_resource, account: account, name: 'Каримова Дана')
      service = create(:scheduling_service, account: account, name: 'Консультация')
      third_party = create(:contact, account: account, name: 'Тимур', last_name: 'Жунусов', phone_number: '+77019993344')
      create(
        :scheduling_appointment,
        account: account, contact: conversation.contact, patient_contact: third_party, conversation: conversation,
        resource: resource, service: service, client_name: 'Тимур Жунусов',
        client_first_name: 'Тимур', client_last_name: 'Жунусов',
        starts_at: 1.day.from_now.change(hour: 10), ends_at: 1.day.from_now.change(hour: 10, min: 30)
      )

      payload = Llm::PiiSessionPseudonymizer.with_session_scope(
        account_id: account.id, scope_id: "voice-conv-apts:#{conversation.id}"
      ) do
        builder.send(:build_voice_context_payload, call_session)
      end

      expect(payload[:pii_token_map].values).to include('Тимур', 'Жунусов', '+77019993344')
    end

    it 'QA R12 P1 #5: includes the oldest (21st) linked appointment patient in voice pii_token_map while excluding foreign accounts' do
      resource = create(:scheduling_resource, account: account, name: 'Каримова Дана')
      service = create(:scheduling_service, account: account, name: 'Консультация')
      oldest_patient = create(:contact, account: account, name: 'Данияр', last_name: 'Тулегенов', phone_number: '+77018880001')
      create(
        :scheduling_appointment,
        account: account, contact: conversation.contact, patient_contact: oldest_patient, conversation: conversation,
        resource: resource, service: service, client_name: 'Данияр Тулегенов',
        client_first_name: 'Данияр', client_last_name: 'Тулегенов',
        starts_at: 30.days.ago, ends_at: 30.days.ago + 30.minutes
      )
      20.times do |idx|
        p = create(:contact, account: account, name: "Пациент#{idx}", last_name: "Фамилия#{idx}",
                             phone_number: format('+77018882%03d', idx))
        create(
          :scheduling_appointment,
          account: account, contact: conversation.contact, patient_contact: p, conversation: conversation,
          resource: resource, service: service, client_name: "Пациент#{idx} Фамилия#{idx}",
          client_first_name: "Пациент#{idx}", client_last_name: "Фамилия#{idx}",
          starts_at: (20 - idx).days.ago, ends_at: (20 - idx).days.ago + 30.minutes
        )
      end
      foreign_account = create(:account)
      foreign_conv = create(:conversation, account: foreign_account)
      create(
        :scheduling_appointment,
        account: foreign_account, conversation: foreign_conv,
        resource: create(:scheduling_resource, account: foreign_account, name: 'Врач Чужой'),
        client_name: 'Чужак Скрытый', starts_at: 1.day.from_now, ends_at: 1.day.from_now + 30.minutes
      )

      payload = Llm::PiiSessionPseudonymizer.with_session_scope(
        account_id: account.id, scope_id: "voice-r12-21-apts:#{conversation.id}"
      ) do
        builder.send(:build_voice_context_payload, call_session)
      end

      expect(payload[:pii_token_map].values).to include('Данияр', 'Тулегенов', '+77018880001')
      expect(payload[:pii_token_map].values).not_to include('Чужак', 'Скрытый')
    end

    it 'QA R13 P1 #5: includes appointment surname when calling contact is patient_contact booked by another contact' do
      resource = create(:scheduling_resource, account: account, name: 'Каримова Дана')
      booker = create(:contact, account: account, name: 'Бахыт', last_name: 'Калиев')
      other_conversation = create(:conversation, account: account, contact: booker)
      conversation.contact.update!(name: 'Раиса', last_name: 'Лайтова')
      create(
        :scheduling_appointment,
        account: account, contact: booker, patient_contact: conversation.contact, conversation: other_conversation,
        resource: resource, client_name: 'Раиса Озернова', client_first_name: 'Раиса', client_last_name: 'Озернова',
        starts_at: 2.days.from_now, ends_at: 2.days.from_now + 30.minutes
      )

      payload = Llm::PiiSessionPseudonymizer.with_session_scope(
        account_id: account.id, scope_id: "voice-r13-patient-contact:#{conversation.id}"
      ) do
        builder.send(:build_voice_context_payload, call_session)
      end

      expect(payload[:pii_token_map].values).to include('Раиса', 'Лайтова', 'Озернова')
    end
  end
end
