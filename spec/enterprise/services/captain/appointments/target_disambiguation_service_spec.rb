# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::Appointments::TargetDisambiguationService do
  let(:account) { create(:account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:mother_contact) { create(:contact, account: account, name: 'Алия', last_name: 'Нурланова', phone_number: '+77015551122') }
  let(:son_contact) { create(:contact, account: account, name: 'Санжар', last_name: 'Нурланов', phone_number: nil) }
  let(:conversation) { create(:conversation, account: account, contact: mother_contact) }
  let(:pediatrician) { create(:scheduling_resource, account: account, name: 'Педиатр Ибраева') }
  let(:therapist) { create(:scheduling_resource, account: account, name: 'Терапевт Омаров') }
  let(:pediatric_service) { create(:scheduling_service, account: account, name: 'Прием педиатра') }
  let(:therapy_service) { create(:scheduling_service, account: account, name: 'Прием терапевта') }

  before do
    account.enable_features!('scheduling')
  end

  describe 'fast path with 0 or 1 active upcoming appointment' do
    it 'confirms immediately with zero LLM calls when only 1 appointment exists' do
      appointment = create(
        :scheduling_appointment,
        account: account,
        contact: mother_contact,
        conversation: conversation,
        resource: therapist,
        service: therapy_service,
        starts_at: 1.day.from_now,
        ends_at: 1.day.from_now + 30.minutes
      )

      expect(Llm::Runtime).not_to receive(:decide)

      result = described_class.new(
        account: account,
        conversation: conversation,
        target_appointment: appointment,
        action_type: :cancel
      ).perform

      expect(result.confirmed?).to be(true)
    end
  end

  describe 'Mother and Son scenario (>= 2 active appointments on the same phone number)' do
    let!(:mother_appointment) do
      create(
        :scheduling_appointment,
        account: account,
        contact: mother_contact,
        patient_contact: mother_contact,
        conversation: conversation,
        resource: therapist,
        service: therapy_service,
        starts_at: 1.day.from_now.change(hour: 10, min: 0),
        ends_at: 1.day.from_now.change(hour: 10, min: 30)
      )
    end

    let!(:son_appointment) do
      create(
        :scheduling_appointment,
        account: account,
        contact: mother_contact,
        patient_contact: son_contact,
        conversation: conversation,
        resource: pediatrician,
        service: pediatric_service,
        starts_at: 1.day.from_now.change(hour: 15, min: 0),
        ends_at: 1.day.from_now.change(hour: 15, min: 30)
      )
    end

    it 'blocks cancellation and returns clarification list when customer says ambiguous "Я не приду"' do
      create(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                       message_type: :incoming, content: 'Здравствуйте, я завтра не приду, отмените запись')

      expect(Llm::Runtime).to receive(:decide).with(
        hash_including(feature: :appointment_disambiguation, account: account)
      ).and_return(
        Llm::OpenRouterDecisionClient::Result.new(
          choice: 'ambiguous_need_clarification',
          confidence: 0.91,
          model: 'perplexity/pplx-decider-v1.2'
        )
      )

      tool = Captain::Tools::CancelAppointmentTool.new(assistant)
      tool_context = Struct.new(:state).new({ conversation: { id: conversation.id } })

      raw_result = tool.perform(tool_context, appointment_id: mother_appointment.id, patient_confirmed: true)
      payload = JSON.parse(raw_result)

      expect(payload).to include('success' => false, 'reason' => 'validation_error', 'error_class' => 'business')
      expect(mother_appointment.reload.status).to eq('scheduled')
      expect(son_appointment.reload.status).to eq('scheduled')
    end

    it 'allows cancellation of the exact target appointment when Decision model confirms with high confidence' do
      create(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                       message_type: :incoming, content: 'Сын Санжар завтра к педиатру в 15:00 не придет, отмените его прием')

      expect(Llm::Runtime).to receive(:decide).with(
        hash_including(feature: :appointment_disambiguation, account: account)
      ) do |args|
        candidates = args[:input]['candidate_appointments']
        expect(candidates.size).to eq(2)
        patient_tokens = candidates.map { |c| c['patient_name'] }
        expect(patient_tokens).to all(match(/\A\[PII_NAME_[0-9A-F]{8}\](?:\s+\[PII_NAME_[0-9A-F]{8}\])*\z/))
        expect(patient_tokens.map { |token| Llm::PiiSessionPseudonymizer.unmask_text(token) })
          .to include('Алия Нурланова', 'Санжар Нурланов')

        Llm::OpenRouterDecisionClient::Result.new(
          choice: "apt_#{son_appointment.id}",
          confidence: 0.96,
          model: 'perplexity/pplx-decider-v1.2'
        )
      end

      tool = Captain::Tools::CancelAppointmentTool.new(assistant)
      tool_context = Struct.new(:state).new({ conversation: { id: conversation.id } })

      raw_result = tool.perform(tool_context, appointment_id: son_appointment.id, patient_confirmed: true)
      payload = JSON.parse(raw_result)

      expect(payload).to include('success' => true, 'appointment_id' => son_appointment.id, 'status' => 'cancelled')
      expect(son_appointment.reload.status).to eq('cancelled')
      expect(mother_appointment.reload.status).to eq('scheduled')
    end

    it 'blocks cancellation if the bot selected mother_appointment when the customer meant son_appointment' do
      create(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                       message_type: :incoming, content: 'Отмените запись сына к педиатру')

      expect(Llm::Runtime).to receive(:decide).and_return(
        Llm::OpenRouterDecisionClient::Result.new(
          choice: "apt_#{son_appointment.id}",
          confidence: 0.95,
          model: 'perplexity/pplx-decider-v1.2'
        )
      )

      result = described_class.new(
        account: account,
        conversation: conversation,
        target_appointment: mother_appointment,
        action_type: :cancel
      ).perform

      expect(result.confirmed?).to be(false)
      expect(result.choice).to eq("apt_#{son_appointment.id}")
      expect(result.clarification_error_message).to include('AMBIGUOUS_APPOINTMENT_TARGET')
    end

    it 'uses consistent word-level name tokens across recent_messages, candidate_appointments, and decision_criteria for full names' do
      create(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                       message_type: :incoming, content: 'Отмените запись Санжара Нурланова к педиатру')

      expect(Llm::Runtime).to receive(:decide).with(
        hash_including(feature: :appointment_disambiguation, account: account)
      ) do |args|
        redacted_input = Llm::OutboundIinRedactor.redact_payload(args[:input])
        redacted_criteria = Llm::OutboundIinRedactor.redact_payload(args[:options][:decision_criteria])
        customer_msg = redacted_input['recent_messages'].reverse.find { |m| m['role'] == 'customer' }
        msg_tokens = customer_msg['text'].scan(/\[PII_NAME_[0-9A-F]{8}\]/)
        son_candidate = redacted_input['candidate_appointments'].find { |c| c['key'] == "apt_#{son_appointment.id}" }
        son_criterion = redacted_criteria["apt_#{son_appointment.id}"]

        expect(msg_tokens.size).to eq(2)
        expect(son_candidate['patient_name']).to eq(msg_tokens.join(' '))
        expect(son_criterion).to include(msg_tokens.join(' '))
        expect(redacted_input.to_json).not_to include('Санжар', 'Нурланов', 'Алия', 'Нурланова')

        Llm::OpenRouterDecisionClient::Result.new(
          choice: "apt_#{son_appointment.id}",
          confidence: 0.96,
          model: 'perplexity/pplx-decider-v1.2'
        )
      end

      result = described_class.new(
        account: account,
        conversation: conversation,
        target_appointment: son_appointment,
        action_type: :cancel
      ).perform

      expect(result.confirmed?).to be(true)
    end
  end

  describe 'Patronymic (отчество) preservation and inflected name matching' do
    let(:patient_sergeevich) do
      create(:contact, account: account, name: 'Дмитрий', middle_name: 'Сергеевич', last_name: 'Петров')
    end
    let(:patient_alexandrovich) do
      create(:contact, account: account, name: 'Дмитрий', middle_name: 'Александрович', last_name: 'Петров')
    end
    let!(:apt_sergeevich) do
      create(
        :scheduling_appointment,
        account: account,
        contact: mother_contact,
        patient_contact: patient_sergeevich,
        conversation: conversation,
        resource: therapist,
        service: therapy_service,
        starts_at: 1.day.from_now.change(hour: 11, min: 0),
        ends_at: 1.day.from_now.change(hour: 11, min: 30)
      )
    end
    let!(:apt_alexandrovich) do
      create(
        :scheduling_appointment,
        account: account,
        contact: mother_contact,
        patient_contact: patient_alexandrovich,
        conversation: conversation,
        resource: pediatrician,
        service: pediatric_service,
        starts_at: 1.day.from_now.change(hour: 14, min: 0),
        ends_at: 1.day.from_now.change(hour: 14, min: 30)
      )
    end

    it 'preserves all 3 ФИО tokens (including patronymic) distinctly and matches inflected Дмитрия in recent_messages' do
      create(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                       message_type: :incoming, content: 'Отмените запись Дмитрия Сергеевича Петрова на 11:00')

      captured = {}
      allow(Llm::Runtime).to receive(:decide) do |args|
        captured[:input] = Llm::OutboundIinRedactor.redact_payload(args[:input])
        captured[:criteria] = Llm::OutboundIinRedactor.redact_payload(args[:options][:decision_criteria])
        Llm::OpenRouterDecisionClient::Result.new(
          choice: "apt_#{apt_sergeevich.id}",
          confidence: 0.95,
          model: 'perplexity/pplx-decider-v1.2'
        )
      end

      scope_id = Llm::IinTokenVault.conversation_scope_id(conversation)
      Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: scope_id, conversation: conversation) do
        described_class.new(
          account: account,
          conversation: conversation,
          target_appointment: apt_sergeevich,
          action_type: :cancel
        ).perform
      end

      c1 = captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{apt_sergeevich.id}" }
      c2 = captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{apt_alexandrovich.id}" }
      expect(c1['patient_name'].scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(3)
      expect(c2['patient_name'].scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(3)
      expect(c1['patient_name']).not_to eq(c2['patient_name'])
      expect(captured[:criteria]["apt_#{apt_sergeevich.id}"]).to include(c1['patient_name'])
      expect(captured[:criteria]["apt_#{apt_alexandrovich.id}"]).to include(c2['patient_name'])
      customer_msg = captured[:input]['recent_messages'].reverse.find { |m| m['role'] == 'customer' }
      expect(customer_msg['text']).to include(c1['patient_name'])
      expect(captured[:input].to_json).not_to include('Дмитрий', 'Дмитрия', 'Сергеевич', 'Сергеевича', 'Александрович', 'Петров', 'Петрова')
    end

    it 'preserves all 3 masked ФИО tokens per candidate in clarification_message' do
      create(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                       message_type: :incoming, content: 'Отмените запись пожалуйста')
      allow(Llm::Runtime).to receive(:decide).and_return(
        Llm::OpenRouterDecisionClient::Result.new(
          choice: 'ambiguous_need_clarification',
          confidence: 0.90,
          model: 'perplexity/pplx-decider-v1.2'
        )
      )

      scope_id = Llm::IinTokenVault.conversation_scope_id(conversation)
      result = Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: scope_id, conversation: conversation) do
        described_class.new(
          account: account,
          conversation: conversation,
          target_appointment: apt_sergeevich,
          action_type: :cancel
        ).perform
      end

      expect(result.confirmed?).to be(false)
      expect(result.clarification_message).not_to include('Дмитрий', 'Сергеевич', 'Александрович', 'Петров')
      expect(result.clarification_message.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(6)
    end
  end

  describe 'Legacy single-field full FIO patronymic preservation (QA R4 P1 #3)' do
    let(:two_part_patient_a) { create(:contact, account: account, name: 'Дмитрий', last_name: 'Петров', middle_name: nil) }
    let(:two_part_patient_b) { create(:contact, account: account, name: 'Дмитрий', last_name: 'Петров', middle_name: nil) }
    let!(:legacy_apt_a) do
      create(
        :scheduling_appointment,
        account: account,
        contact: mother_contact,
        patient_contact: two_part_patient_a,
        conversation: conversation,
        resource: therapist,
        service: therapy_service,
        client_name: 'Дмитрий Сергеевич Петров',
        client_first_name: nil,
        client_middle_name: nil,
        client_last_name: nil,
        starts_at: 1.day.from_now.change(hour: 11, min: 0),
        ends_at: 1.day.from_now.change(hour: 11, min: 30)
      )
    end
    let!(:legacy_apt_b) do
      create(
        :scheduling_appointment,
        account: account,
        contact: mother_contact,
        patient_contact: two_part_patient_b,
        conversation: conversation,
        resource: pediatrician,
        service: pediatric_service,
        client_name: 'Дмитрий Александрович Петров',
        client_first_name: nil,
        client_middle_name: nil,
        client_last_name: nil,
        starts_at: 1.day.from_now.change(hour: 14, min: 0),
        ends_at: 1.day.from_now.change(hour: 14, min: 30)
      )
    end

    it 'preserves all 3 FIO tokens from legacy single-field client_name across candidates, criteria, and clarification' do
      create(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                       message_type: :incoming, content: 'Отмените запись Дмитрия Сергеевича Петрова на 11:00')

      captured = {}
      allow(Llm::Runtime).to receive(:decide) do |args|
        captured[:input] = Llm::OutboundIinRedactor.redact_payload(args[:input])
        captured[:criteria] = Llm::OutboundIinRedactor.redact_payload(args[:options][:decision_criteria])
        Llm::OpenRouterDecisionClient::Result.new(
          choice: 'ambiguous_need_clarification',
          confidence: 0.90,
          model: 'perplexity/pplx-decider-v1.2'
        )
      end

      scope_id = Llm::IinTokenVault.conversation_scope_id(conversation)
      result = Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: scope_id, conversation: conversation) do
        described_class.new(
          account: account,
          conversation: conversation,
          target_appointment: legacy_apt_a,
          action_type: :cancel
        ).perform
      end

      c1 = captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{legacy_apt_a.id}" }
      c2 = captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{legacy_apt_b.id}" }
      expect([c1, c2].map { |c| c['patient_name'].scan(/\[PII_NAME_[0-9A-F]{8}\]/).size }).to eq([3, 3])
      expect(c1['patient_name']).not_to eq(c2['patient_name'])
      expect(captured[:criteria]["apt_#{legacy_apt_a.id}"]).to include(c1['patient_name'])
      expect(captured[:criteria]["apt_#{legacy_apt_b.id}"]).to include(c2['patient_name'])
      customer_msg = captured[:input]['recent_messages'].reverse.find { |m| m['role'] == 'customer' }
      expect(customer_msg['text']).to include(c1['patient_name'])
      expect(result.clarification_message.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(6)
      expect(captured[:input].to_json).not_to include('Дмитрий', 'Сергеевич', 'Александрович', 'Петров')
    end
  end

  describe 'Distinct patient_contact with same-surname booker (QA R5 P1 #3)' do
    let(:booker_contact) { create(:contact, account: account, name: 'Ольга', last_name: 'Иванова', middle_name: 'Петровна') }
    let(:patient_ivan) { create(:contact, account: account, name: 'Иван', last_name: 'Иванов', middle_name: nil) }
    let(:patient_maria) { create(:contact, account: account, name: 'Мария', last_name: 'Иванова', middle_name: nil) }
    let!(:apt_ivan) do
      create(
        :scheduling_appointment,
        account: account,
        contact: booker_contact,
        patient_contact: patient_ivan,
        conversation: conversation,
        resource: therapist,
        service: therapy_service,
        client_name: 'Ольга Иванова',
        client_first_name: 'Ольга',
        client_middle_name: 'Петровна',
        client_last_name: 'Иванова',
        starts_at: 1.day.from_now.change(hour: 10, min: 0),
        ends_at: 1.day.from_now.change(hour: 10, min: 30)
      )
    end
    let!(:apt_maria) do
      create(
        :scheduling_appointment,
        account: account,
        contact: booker_contact,
        patient_contact: patient_maria,
        conversation: conversation,
        resource: pediatrician,
        service: pediatric_service,
        client_name: 'Ольга Иванова',
        client_first_name: 'Ольга',
        client_middle_name: 'Петровна',
        client_last_name: 'Иванова',
        starts_at: 1.day.from_now.change(hour: 13, min: 0),
        ends_at: 1.day.from_now.change(hour: 13, min: 30)
      )
    end

    it 'preserves distinct patient_contact 2-token name without mixing booker tokens when sharing surname' do
      create(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                       message_type: :incoming, content: 'Отмените запись пожалуйста')

      captured = {}
      allow(Llm::Runtime).to receive(:decide) do |args|
        captured[:input] = Llm::OutboundIinRedactor.redact_payload(args[:input])
        captured[:criteria] = Llm::OutboundIinRedactor.redact_payload(args[:options][:decision_criteria])
        Llm::OpenRouterDecisionClient::Result.new(
          choice: 'ambiguous_need_clarification',
          confidence: 0.90,
          model: 'perplexity/pplx-decider-v1.2'
        )
      end

      scope_id = Llm::IinTokenVault.conversation_scope_id(conversation)
      result = Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: scope_id, conversation: conversation) do
        described_class.new(
          account: account,
          conversation: conversation,
          target_appointment: apt_maria,
          action_type: :cancel
        ).perform
      end

      c_ivan = captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{apt_ivan.id}" }
      c_maria = captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{apt_maria.id}" }
      expect(c_ivan['patient_name'].scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(2)
      expect(c_maria['patient_name'].scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(2)
      expect(c_ivan['patient_name']).not_to eq(c_maria['patient_name'])
      expect(captured[:criteria]["apt_#{apt_maria.id}"]).to include(c_maria['patient_name'])
      expect(result.clarification_message.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(4)
      expect(captured[:input].to_json).not_to include('Ольга', 'Петровна', 'Мария', 'Иван', 'Иванов', 'Иванова')
    end
  end

  describe 'Distinct patient_contact sharing first and last name with patronymic booker (QA R6 P1 #2)' do
    let(:father_contact) { create(:contact, account: account, name: 'Иван', middle_name: 'Петрович', last_name: 'Иванов') }
    let(:son_same_name) { create(:contact, account: account, name: 'Иван', middle_name: nil, last_name: 'Иванов') }
    let(:father_conversation) { create(:conversation, account: account, contact: father_contact) }
    let!(:apt_father) do
      create(
        :scheduling_appointment,
        account: account,
        contact: father_contact,
        patient_contact: father_contact,
        conversation: father_conversation,
        resource: therapist,
        service: therapy_service,
        client_name: 'Иван Петрович Иванов',
        client_first_name: 'Иван',
        client_middle_name: 'Петрович',
        client_last_name: 'Иванов',
        starts_at: 1.day.from_now.change(hour: 10, min: 0),
        ends_at: 1.day.from_now.change(hour: 10, min: 30)
      )
    end
    let!(:apt_son_same_name) do
      create(
        :scheduling_appointment,
        account: account,
        contact: father_contact,
        patient_contact: son_same_name,
        conversation: father_conversation,
        resource: pediatrician,
        service: pediatric_service,
        client_name: 'Иван Петрович Иванов',
        client_first_name: 'Иван',
        client_middle_name: 'Петрович',
        client_last_name: 'Иванов',
        starts_at: 1.day.from_now.change(hour: 14, min: 0),
        ends_at: 1.day.from_now.change(hour: 14, min: 30)
      )
    end

    it 'keeps 2 tokens for distinct son without patronymic and 3 tokens for booker father across candidates, criteria, and clarification' do
      create(:message, account: account, inbox: father_conversation.inbox, conversation: father_conversation,
                       message_type: :incoming, content: 'Отмените запись пожалуйста')

      captured = {}
      allow(Llm::Runtime).to receive(:decide) do |args|
        captured[:input] = Llm::OutboundIinRedactor.redact_payload(args[:input])
        captured[:criteria] = Llm::OutboundIinRedactor.redact_payload(args[:options][:decision_criteria])
        Llm::OpenRouterDecisionClient::Result.new(
          choice: 'ambiguous_need_clarification',
          confidence: 0.90,
          model: 'perplexity/pplx-decider-v1.2'
        )
      end

      scope_id = Llm::IinTokenVault.conversation_scope_id(father_conversation)
      result = Llm::PiiSessionPseudonymizer.with_session_scope(
        account_id: account.id, scope_id: scope_id, conversation: father_conversation
      ) do
        described_class.new(
          account: account,
          conversation: father_conversation,
          target_appointment: apt_son_same_name,
          action_type: :cancel
        ).perform
      end

      c_father = captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{apt_father.id}" }
      c_son = captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{apt_son_same_name.id}" }
      expect([c_father, c_son].map { |c| c['patient_name'].scan(/\[PII_NAME_[0-9A-F]{8}\]/).size }).to eq([3, 2])
      expect(c_father['patient_name']).not_to eq(c_son['patient_name'])
      expect(captured[:criteria]["apt_#{apt_father.id}"]).to include(c_father['patient_name'])
      expect(captured[:criteria]["apt_#{apt_son_same_name.id}"]).to include(c_son['patient_name'])
      expect(captured[:criteria]["apt_#{apt_son_same_name.id}"]).not_to include(c_father['patient_name'])
      expect(result.clarification_message.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(5)
      expect(captured[:input].to_json).not_to include('Иван', 'Петрович', 'Иванов')
    end
  end

  describe 'Legacy single-field patronymics for separate patients sharing booker first and last name (QA R7 P1 #1)' do
    let(:booker_father) { create(:contact, account: account, name: 'Иван', middle_name: 'Петрович', last_name: 'Иванов') }
    let(:shared_name_conversation) { create(:conversation, account: account, contact: booker_father) }

    def create_legacy_shared_name_appointment(patient:, full_name:, hour:, resource:, service:)
      create(
        :scheduling_appointment,
        account: account,
        contact: booker_father,
        patient_contact: patient,
        conversation: shared_name_conversation,
        resource: resource,
        service: service,
        client_name: full_name,
        client_first_name: nil,
        client_middle_name: nil,
        client_last_name: nil,
        starts_at: 1.day.from_now.change(hour: hour, min: 0),
        ends_at: 1.day.from_now.change(hour: hour, min: 30)
      )
    end

    it 'preserves 3 distinct 3-token FIO signatures across candidates, criteria, recent_messages, and clarification' do
      patient_a = create(:contact, account: account, name: 'Иван', middle_name: nil, last_name: 'Иванов')
      patient_b = create(:contact, account: account, name: 'Иван', middle_name: nil, last_name: 'Иванов')
      apt_booker = create_legacy_shared_name_appointment(
        patient: booker_father, full_name: 'Иван Петрович Иванов', hour: 9, resource: therapist, service: therapy_service
      )
      apt_serg = create_legacy_shared_name_appointment(
        patient: patient_a, full_name: 'Иван Сергеевич Иванов', hour: 11, resource: pediatrician, service: pediatric_service
      )
      apt_alex = create_legacy_shared_name_appointment(
        patient: patient_b, full_name: 'Иван Александрович Иванов', hour: 15, resource: therapist, service: therapy_service
      )
      create(:message, account: account, inbox: shared_name_conversation.inbox, conversation: shared_name_conversation,
                       message_type: :incoming, content: 'Отмените запись Ивана Сергеевича Иванова')

      captured = {}
      allow(Llm::Runtime).to receive(:decide) do |args|
        captured[:input] = Llm::OutboundIinRedactor.redact_payload(args[:input])
        captured[:criteria] = Llm::OutboundIinRedactor.redact_payload(args[:options][:decision_criteria])
        Llm::OpenRouterDecisionClient::Result.new(
          choice: 'ambiguous_need_clarification',
          confidence: 0.90,
          model: 'perplexity/pplx-decider-v1.2'
        )
      end

      scope_id = Llm::IinTokenVault.conversation_scope_id(shared_name_conversation)
      result = Llm::PiiSessionPseudonymizer.with_session_scope(
        account_id: account.id, scope_id: scope_id, conversation: shared_name_conversation
      ) do
        described_class.new(
          account: account,
          conversation: shared_name_conversation,
          target_appointment: apt_serg,
          action_type: :cancel
        ).perform
      end

      appointments = [apt_booker, apt_serg, apt_alex]
      candidates = appointments.map { |apt| captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{apt.id}" } }
      signatures = candidates.map { |c| c['patient_name'] }
      customer_msg = captured[:input]['recent_messages'].reverse.find { |m| m['role'] == 'customer' }

      expect(signatures.map { |sig| sig.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size }).to eq([3, 3, 3])
      expect(signatures.uniq.size).to eq(3)
      expect(appointments.zip(signatures).all? { |apt, sig| captured[:criteria]["apt_#{apt.id}"].include?(sig) }).to be(true)
      expect(customer_msg['text']).to include(signatures[1])
      expect(result.clarification_message.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(9)
      expect(signatures.all? { |sig| result.clarification_message.include?(sig) }).to be(true)
      expect(captured[:input].to_json).not_to include('Иван', 'Ивана', 'Петрович', 'Сергеевич', 'Сергеевича', 'Александрович', 'Иванов', 'Иванова')
    end
  end

  describe 'Booker legacy patronymic copied to separate same-name patient when both cards lack patronymic (QA R8 P1 #1)' do
    let(:booker_no_middle) { create(:contact, account: account, name: 'Иван', middle_name: nil, last_name: 'Иванов') }
    let(:r8_conversation) { create(:conversation, account: account, contact: booker_no_middle) }

    def create_r8_appointment(patient:, full_name:, hour:, resource:, service:)
      create(
        :scheduling_appointment,
        account: account,
        contact: booker_no_middle,
        patient_contact: patient,
        conversation: r8_conversation,
        resource: resource,
        service: service,
        client_name: full_name,
        client_first_name: nil,
        client_middle_name: nil,
        client_last_name: nil,
        starts_at: 1.day.from_now.change(hour: hour, min: 0),
        ends_at: 1.day.from_now.change(hour: hour, min: 30)
      )
    end

    it 'does not leak booker legacy patronymic onto separate same-name patient (3/2 distinct signatures)' do
      separate_patient = create(:contact, account: account, name: 'Иван', middle_name: nil, last_name: 'Иванов')
      apt_booker = create_r8_appointment(
        patient: nil, full_name: 'Иван Петрович Иванов', hour: 9, resource: therapist, service: therapy_service
      )
      apt_separate = create_r8_appointment(
        patient: separate_patient, full_name: 'Иван Петрович Иванов', hour: 11, resource: pediatrician, service: pediatric_service
      )
      create(:message, account: account, inbox: r8_conversation.inbox, conversation: r8_conversation,
                       message_type: :incoming, content: 'Отмените запись пожалуйста')

      captured = {}
      allow(Llm::Runtime).to receive(:decide) do |args|
        captured[:input] = Llm::OutboundIinRedactor.redact_payload(args[:input])
        captured[:criteria] = Llm::OutboundIinRedactor.redact_payload(args[:options][:decision_criteria])
        Llm::OpenRouterDecisionClient::Result.new(
          choice: 'ambiguous_need_clarification',
          confidence: 0.90,
          model: 'perplexity/pplx-decider-v1.2'
        )
      end

      scope_id = Llm::IinTokenVault.conversation_scope_id(r8_conversation)
      result = Llm::PiiSessionPseudonymizer.with_session_scope(
        account_id: account.id, scope_id: scope_id, conversation: r8_conversation
      ) do
        described_class.new(
          account: account,
          conversation: r8_conversation,
          target_appointment: apt_separate,
          action_type: :cancel
        ).perform
      end

      c_booker = captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{apt_booker.id}" }
      c_separate = captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{apt_separate.id}" }
      expect([c_booker, c_separate].map { |c| c['patient_name'].scan(/\[PII_NAME_[0-9A-F]{8}\]/).size }).to eq([3, 2])
      expect(c_booker['patient_name']).not_to eq(c_separate['patient_name'])
      expect(captured[:criteria]["apt_#{apt_booker.id}"]).to include(c_booker['patient_name'])
      expect(captured[:criteria]["apt_#{apt_separate.id}"]).to include(c_separate['patient_name'])
      expect(captured[:criteria]["apt_#{apt_separate.id}"]).not_to include(c_booker['patient_name'])
      expect(result.clarification_message.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(5)
      expect(captured[:input].to_json).not_to include('Иван', 'Петрович', 'Иванов')
    end

    it 'yields 4 distinct signatures (3/3/3/2) when booker legacy patronymic coexists with distinct separate patronymics' do
      patient_copied = create(:contact, account: account, name: 'Иван', middle_name: nil, last_name: 'Иванов')
      patient_serg = create(:contact, account: account, name: 'Иван', middle_name: nil, last_name: 'Иванов')
      patient_alex = create(:contact, account: account, name: 'Иван', middle_name: nil, last_name: 'Иванов')
      apt_booker = create_r8_appointment(
        patient: booker_no_middle, full_name: 'Иван Петрович Иванов', hour: 9, resource: therapist, service: therapy_service
      )
      apt_serg = create_r8_appointment(
        patient: patient_serg, full_name: 'Иван Сергеевич Иванов', hour: 11, resource: pediatrician, service: pediatric_service
      )
      apt_alex = create_r8_appointment(
        patient: patient_alex, full_name: 'Иван Александрович Иванов', hour: 13, resource: therapist, service: therapy_service
      )
      apt_copied = create_r8_appointment(
        patient: patient_copied, full_name: 'Иван Петрович Иванов', hour: 15, resource: pediatrician, service: pediatric_service
      )
      create(:message, account: account, inbox: r8_conversation.inbox, conversation: r8_conversation,
                       message_type: :incoming, content: 'Отмените запись Ивана Сергеевича Иванова')

      captured = {}
      allow(Llm::Runtime).to receive(:decide) do |args|
        captured[:input] = Llm::OutboundIinRedactor.redact_payload(args[:input])
        captured[:criteria] = Llm::OutboundIinRedactor.redact_payload(args[:options][:decision_criteria])
        Llm::OpenRouterDecisionClient::Result.new(
          choice: 'ambiguous_need_clarification',
          confidence: 0.90,
          model: 'perplexity/pplx-decider-v1.2'
        )
      end

      scope_id = Llm::IinTokenVault.conversation_scope_id(r8_conversation)
      result = Llm::PiiSessionPseudonymizer.with_session_scope(
        account_id: account.id, scope_id: scope_id, conversation: r8_conversation
      ) do
        described_class.new(
          account: account,
          conversation: r8_conversation,
          target_appointment: apt_serg,
          action_type: :cancel
        ).perform
      end

      appointments = [apt_booker, apt_serg, apt_alex, apt_copied]
      signatures = appointments.map do |apt|
        captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{apt.id}" }['patient_name']
      end
      customer_msg = captured[:input]['recent_messages'].reverse.find { |m| m['role'] == 'customer' }

      expect(signatures.map { |sig| sig.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size }).to eq([3, 3, 3, 2])
      expect(signatures.uniq.size).to eq(4)
      expect(appointments.zip(signatures).all? { |apt, sig| captured[:criteria]["apt_#{apt.id}"].include?(sig) }).to be(true)
      expect(customer_msg['text']).to include(signatures[1])
      expect(result.clarification_message.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(11)
      expect(signatures.all? { |sig| result.clarification_message.include?(sig) }).to be(true)
      expect(captured[:input].to_json).not_to include('Иван', 'Ивана', 'Петрович', 'Сергеевич', 'Сергеевича', 'Александрович', 'Иванов', 'Иванова')
    end
  end

  describe 'Booker card duplicates and completed historical appointment patronymic confirmation (QA R9 P1 #1)' do
    let(:r9_booker) do
      create(
        :contact,
        account: account,
        name: 'Иван',
        middle_name: nil,
        last_name: 'Иванов',
        custom_attributes: {
          'medelement_first_name' => 'Иван',
          'medelement_last_name' => 'Иванов'
        }
      )
    end
    let(:r9_conversation) { create(:conversation, account: account, contact: r9_booker) }

    def create_r9_appointment(patient:, full_name:, starts_at:, **opts)
      create(
        :scheduling_appointment,
        account: account,
        contact: r9_booker,
        patient_contact: patient,
        conversation: opts.key?(:conversation) ? opts[:conversation] : r9_conversation,
        resource: opts.fetch(:resource, therapist),
        service: opts.fetch(:service, therapy_service),
        status: opts.fetch(:status, 'scheduled'),
        client_name: full_name,
        client_first_name: nil,
        client_middle_name: nil,
        client_last_name: nil,
        starts_at: starts_at,
        ends_at: starts_at + 30.minutes
      )
    end

    def perform_r9_disambiguation(target_appointment)
      captured = {}
      allow(Llm::Runtime).to receive(:decide) do |args|
        captured[:input] = Llm::OutboundIinRedactor.redact_payload(args[:input])
        captured[:criteria] = Llm::OutboundIinRedactor.redact_payload(args[:options][:decision_criteria])
        Llm::OpenRouterDecisionClient::Result.new(choice: 'ambiguous_need_clarification', confidence: 0.90, model: 'perplexity/pplx-decider-v1.2')
      end
      scope_id = Llm::IinTokenVault.conversation_scope_id(r9_conversation)
      result = Llm::PiiSessionPseudonymizer.with_session_scope(account_id: account.id, scope_id: scope_id, conversation: r9_conversation) do
        described_class.new(account: account, conversation: r9_conversation, target_appointment: target_appointment, action_type: :cancel).perform
      end
      [result, captured]
    end

    def r9_candidate_signature(captured, apt)
      captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{apt.id}" }['patient_name']
    end

    def expect_r9_booker_vs_separate(result, captured, apt_booker, apt_separate)
      booker_sig = r9_candidate_signature(captured, apt_booker)
      separate_sig = r9_candidate_signature(captured, apt_separate)
      expect_r9_signatures(captured, booker_sig, separate_sig)
      expect_r9_criteria_and_clarification(result, captured, [apt_booker, apt_separate], [booker_sig, separate_sig])
    end

    def expect_r9_signatures(captured, booker_sig, separate_sig)
      customer_text = captured[:input]['recent_messages'].reverse.find { |m| m['role'] == 'customer' }['text']
      expect([booker_sig, separate_sig].map { |sig| sig.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size }).to eq([3, 2])
      expect(booker_sig).not_to eq(separate_sig)
      expect([customer_text.include?(booker_sig), customer_text.include?(separate_sig)]).to eq([true, false])
    end

    def expect_r9_criteria_and_clarification(result, captured, appointments, signatures)
      booker_crit, separate_crit = captured[:criteria].values_at(*appointments.map { |apt| "apt_#{apt.id}" })
      expect(booker_crit).to include(signatures[0])
      expect(separate_crit).to include(signatures[1])
      expect(separate_crit).not_to include(signatures[0])
      expect(result.clarification_message).to include(*signatures)
    end

    it 'deduplicates repeated MedElement sync words in booker card so separate patient does not inherit booker patronymic (3/2)' do
      separate_patient = create(:contact, account: account, name: 'Иван', middle_name: nil, last_name: 'Иванов')
      apt_booker = create_r9_appointment(patient: nil, full_name: 'Иван Петрович Иванов', starts_at: 1.day.from_now.change(hour: 9))
      apt_separate = create_r9_appointment(
        patient: separate_patient, full_name: 'Иван Петрович Иванов',
        starts_at: 1.day.from_now.change(hour: 11), resource: pediatrician, service: pediatric_service
      )
      create(:message, account: account, inbox: r9_conversation.inbox, conversation: r9_conversation,
                       message_type: :incoming, content: 'Отмените запись Ивана Петровича Иванова')

      result, captured = perform_r9_disambiguation(apt_separate)

      expect_r9_booker_vs_separate(result, captured, apt_booker, apt_separate)
      expect(result.clarification_message.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(5)
      expect(captured[:input].to_json).not_to include('Иван', 'Ивана', 'Петрович', 'Петровича', 'Иванов', 'Иванова')
    end

    it 'uses booker confirmed completed appointment patronymic for booker upcoming visit and blocks leak onto separate patient (3/2)' do
      separate_patient = create(:contact, account: account, name: 'Иван', middle_name: nil, last_name: 'Иванов')
      create_r9_appointment(
        patient: r9_booker, full_name: 'Иван Петрович Иванов', starts_at: 10.days.ago.change(hour: 10), status: 'completed', conversation: nil
      )
      create_r9_appointment(
        patient: separate_patient, full_name: 'Иван Сергеевич Иванов',
        starts_at: 8.days.ago.change(hour: 10), resource: pediatrician, service: pediatric_service, status: 'completed', conversation: nil
      )
      create_r9_appointment(
        patient: r9_booker, full_name: 'Иван Дмитриевич Иванов', starts_at: 3.days.ago.change(hour: 10), status: 'cancelled', conversation: nil
      )
      apt_booker = create_r9_appointment(patient: r9_booker, full_name: 'Иван Иванов', starts_at: 1.day.from_now.change(hour: 9))
      apt_separate = create_r9_appointment(
        patient: separate_patient, full_name: 'Иван Петрович Иванов',
        starts_at: 1.day.from_now.change(hour: 11), resource: pediatrician, service: pediatric_service
      )
      create(:message, account: account, inbox: r9_conversation.inbox, conversation: r9_conversation,
                       message_type: :incoming, content: 'Отмените запись Ивана Петровича Иванова')

      result, captured = perform_r9_disambiguation(apt_separate)

      expect_r9_booker_vs_separate(result, captured, apt_booker, apt_separate)
      expect(result.clarification_message.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(5)
      expect(captured[:input].to_json).not_to include('Иван', 'Ивана', 'Петрович', 'Петровича', 'Сергеевич', 'Дмитриевич', 'Иванов', 'Иванова')
    end

    def expect_r10_separate_vs_booker(result, captured, apt_booker, apt_separate)
      booker_sig = r9_candidate_signature(captured, apt_booker)
      separate_sig = r9_candidate_signature(captured, apt_separate)
      customer_text = captured[:input]['recent_messages'].reverse.find { |m| m['role'] == 'customer' }['text']
      expect([booker_sig, separate_sig].map { |sig| sig.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size }).to eq([2, 3])
      expect(booker_sig).not_to eq(separate_sig)
      expect([customer_text.include?(booker_sig), customer_text.include?(separate_sig)]).to eq([false, true])
      expect_r9_criteria_and_clarification(result, captured, [apt_separate, apt_booker], [separate_sig, booker_sig])
    end

    it 'QA R10 P1 #2: does not transfer patronymic from legacy unlinked completed appointment with separate patient birth_date (2/3)' do
      r9_booker.update!(custom_attributes: r9_booker.custom_attributes.merge('birth_date' => '1988-05-10'))
      separate_patient = create(
        :contact, account: account, name: 'Иван', middle_name: nil, last_name: 'Иванов',
                  custom_attributes: { 'birth_date' => '2016-09-01' }
      )
      create_r9_appointment(
        patient: nil, full_name: 'Иван Петрович Иванов', starts_at: 10.days.ago.change(hour: 10),
        status: 'completed', conversation: nil
      ).update!(client_birth_date: Date.new(2016, 9, 1))
      apt_booker = create_r9_appointment(patient: r9_booker, full_name: 'Иван Иванов', starts_at: 1.day.from_now.change(hour: 9))
      apt_separate = create_r9_appointment(
        patient: separate_patient, full_name: 'Иван Петрович Иванов',
        starts_at: 1.day.from_now.change(hour: 11), resource: pediatrician, service: pediatric_service
      )
      create(:message, account: account, inbox: r9_conversation.inbox, conversation: r9_conversation,
                       message_type: :incoming, content: 'Отмените запись Ивана Петровича Иванова')

      result, captured = perform_r9_disambiguation(apt_separate)

      expect_r10_separate_vs_booker(result, captured, apt_booker, apt_separate)
      expect(result.clarification_message.scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(5)
      expect(captured[:input].to_json).not_to include('Иван', 'Ивана', 'Петрович', 'Петровича', 'Иванов', 'Иванова')
    end

    it 'QA R10 P1 #2: excludes legacy unlinked completed appointment matching separate patient birth_date when booker card has no birth_date (2/3)' do
      separate_patient = create(
        :contact, account: account, name: 'Иван', middle_name: nil, last_name: 'Иванов',
                  custom_attributes: { 'medelement_birth_date' => '01.09.2016' }
      )
      create_r9_appointment(
        patient: nil, full_name: 'Иван Петрович Иванов', starts_at: 10.days.ago.change(hour: 10),
        status: 'completed', conversation: nil
      ).update!(client_birth_date: Date.new(2016, 9, 1))
      apt_booker = create_r9_appointment(patient: r9_booker, full_name: 'Иван Иванов', starts_at: 1.day.from_now.change(hour: 9))
      apt_separate = create_r9_appointment(
        patient: separate_patient, full_name: 'Иван Петрович Иванов',
        starts_at: 1.day.from_now.change(hour: 11), resource: pediatrician, service: pediatric_service
      )
      create(:message, account: account, inbox: r9_conversation.inbox, conversation: r9_conversation,
                       message_type: :incoming, content: 'Отмените запись Ивана Петровича Иванова')

      result, captured = perform_r9_disambiguation(apt_separate)

      expect_r10_separate_vs_booker(result, captured, apt_booker, apt_separate)
    end

    it 'QA R11 P1 #2: excludes legacy unlinked appointment when conflicting birth_date exists only in booker completed linked appointment (2/3)' do
      separate_patient = create(:contact, account: account, name: 'Иван', middle_name: nil, last_name: 'Иванов')
      create_r9_appointment(
        patient: r9_booker, full_name: 'Иван Иванов', starts_at: 20.days.ago.change(hour: 10),
        status: 'completed', conversation: nil
      ).update!(client_birth_date: Date.new(1988, 5, 10))
      create_r9_appointment(
        patient: nil, full_name: 'Иван Петрович Иванов', starts_at: 10.days.ago.change(hour: 10),
        status: 'completed', conversation: nil
      ).update!(client_birth_date: Date.new(2016, 9, 1))
      apt_booker = create_r9_appointment(patient: r9_booker, full_name: 'Иван Иванов', starts_at: 1.day.from_now.change(hour: 9))
      apt_separate = create_r9_appointment(
        patient: separate_patient, full_name: 'Иван Петрович Иванов',
        starts_at: 1.day.from_now.change(hour: 11), resource: pediatrician, service: pediatric_service
      )
      create(:message, account: account, inbox: r9_conversation.inbox, conversation: r9_conversation,
                       message_type: :incoming, content: 'Отмените запись Ивана Петровича Иванова')

      result, captured = perform_r9_disambiguation(apt_separate)

      expect_r10_separate_vs_booker(result, captured, apt_booker, apt_separate)
    end

    it 'QA R11 P1 #2: excludes legacy unlinked appointment when conflicting IIN exists only in booker completed linked appointment (2/3)' do
      separate_patient = create(:contact, account: account, name: 'Иван', middle_name: nil, last_name: 'Иванов')
      create_r9_appointment(
        patient: r9_booker, full_name: 'Иван Иванов', starts_at: 20.days.ago.change(hour: 10),
        status: 'completed', conversation: nil
      ).update!(client_identifier: '880510300111')
      create_r9_appointment(
        patient: nil, full_name: 'Иван Петрович Иванов', starts_at: 10.days.ago.change(hour: 10),
        status: 'completed', conversation: nil
      ).update!(client_identifier: '160901500222')
      apt_booker = create_r9_appointment(patient: r9_booker, full_name: 'Иван Иванов', starts_at: 1.day.from_now.change(hour: 9))
      apt_separate = create_r9_appointment(
        patient: separate_patient, full_name: 'Иван Петрович Иванов',
        starts_at: 1.day.from_now.change(hour: 11), resource: pediatrician, service: pediatric_service
      )
      create(:message, account: account, inbox: r9_conversation.inbox, conversation: r9_conversation,
                       message_type: :incoming, content: 'Отмените запись Ивана Петровича Иванова')

      result, captured = perform_r9_disambiguation(apt_separate)

      expect_r10_separate_vs_booker(result, captured, apt_booker, apt_separate)
    end

    it 'QA R11 P1 #3: preserves confirmed single-word doctor display_name in Decisions while masking colliding patient surname' do
      colliding_doc = create(
        :scheduling_resource, account: account, name: 'Сарсенов Ерлан',
                              custom_attributes: { 'public_display_name' => 'Сарсенов' }
      )
      Llm::PiiSessionPseudonymizer.clear_whitelist_cache!
      doc_booker = create(:contact, account: account, name: 'Алмас', last_name: 'Сарсенов')
      doc_child = create(:contact, account: account, name: 'Дамир', last_name: 'Сарсенов')
      doc_conv = create(:conversation, account: account, contact: doc_booker)
      apt1 = create(
        :scheduling_appointment,
        account: account, contact: doc_booker, patient_contact: doc_booker, conversation: doc_conv,
        resource: colliding_doc, service: therapy_service, client_name: 'Алмас Сарсенов',
        starts_at: 1.day.from_now.change(hour: 10), ends_at: 1.day.from_now.change(hour: 10, min: 30)
      )
      apt2 = create(
        :scheduling_appointment,
        account: account, contact: doc_booker, patient_contact: doc_child, conversation: doc_conv,
        resource: colliding_doc, service: pediatric_service, client_name: 'Дамир Сарсенов',
        starts_at: 1.day.from_now.change(hour: 12), ends_at: 1.day.from_now.change(hour: 12, min: 30)
      )
      create(:message, account: account, inbox: doc_conv.inbox, conversation: doc_conv,
                       message_type: :incoming, content: 'У Сарсенова температура, отмените запись')

      captured = {}
      allow(Llm::Runtime).to receive(:decide) do |args|
        captured[:input] = Llm::OutboundIinRedactor.redact_payload(args[:input])
        captured[:criteria] = Llm::OutboundIinRedactor.redact_payload(args[:options][:decision_criteria])
        Llm::OpenRouterDecisionClient::Result.new(
          choice: 'ambiguous_need_clarification', confidence: 0.90, model: 'perplexity/pplx-decider-v1.2'
        )
      end

      result = described_class.new(account: account, conversation: doc_conv, target_appointment: apt1, action_type: :cancel).perform
      c1 = captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{apt1.id}" }
      c2 = captured[:input]['candidate_appointments'].find { |c| c['key'] == "apt_#{apt2.id}" }
      customer_msg = captured[:input]['recent_messages'].last['text']

      expect([c1['specialist'], c2['specialist']]).to eq(%w[Сарсенов Сарсенов])
      expect(captured[:criteria]["apt_#{apt1.id}"]).to include('doctor Сарсенов')
      expect(result.clarification_message).to include('врач Сарсенов')
      expect(c1['patient_name'].scan(/\[PII_NAME_[0-9A-F]{8}\]/).size).to eq(2)
      expect(customer_msg).not_to include('Сарсенова')
      expect(customer_msg).to include('[PII_NAME_')
    end
  end
end
