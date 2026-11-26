# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::ShadowTraining::SlotRaceGuard do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 100 }) }
  let(:user) { create(:user, account: account) }
  let!(:assistant) { create(:captain_assistant, account: account) }
  let(:conversation) { create(:conversation, account: account) }

  describe Captain::ShadowTraining::Prefilter do
    it 'skips RU/KK/EN admin post-booking confirmation replies' do
      confirmations = [
        '27.11.2026 10:00 Терапевт Иванова жазылдыныз✅',
        'Сіз 27.11.2026 10:00 жазылдыңыз',
        'Жазбаңыз сәтті расталды!',
        'Сізді 27.11 сағат 10:00-ге жаздық',
        'Вы записаны на 27.11 в 10:00 ✅',
        'записаны✅',
        'Записала вас на завтра в 14:00 к кардиологу',
        'Ваша запись подтверждена.',
        'You are booked for tomorrow at 10:00.'
      ]

      confirmations.each do |text|
        expect(described_class.booking_confirmation_reply?(text)).to be(true), "Expected confirmation skip for: #{text.inspect}"
        expect(described_class.human_reply_skip_reason(nil, text)).to eq('booking_confirmation_reply')
      end
    end

    it 'does not over-skip questions, negations, or genuine clinical admin replies' do
      clinical_replies = [
        'УЗИ брюшной полости стоит 15 000 тг, приходите натощак с 09:00 до 11:00',
        'Вы записаны? Подскажите ваш ИИН, пожалуйста.',
        'Сіз жазылдыңыз ба?',
        'Вы не записаны на сегодня, можем подобрать время на завтра.',
        'Могу записать вас к терапевту на завтра в 10:00.',
        'Если вы записаны на анализы, приходите натощак.'
      ]

      clinical_replies.each do |text|
        expect(described_class.booking_confirmation_reply?(text)).to be(false), "Expected NO confirmation skip for: #{text.inspect}"
        expect(described_class.skip_human_reply?(nil, text)).to be(false), "Expected NO human skip for: #{text.inspect}"
      end
    end

    it 'skips RU/KK/EN WhatsApp auto-greetings and away templates while preserving clinical answers' do
      auto_greetings = [
        'Спасибо за сообщение! В данный момент мы не можем ответить.',
        'Сіздің хабарламаңыз үшін рақмет! Қазір біз жауап бере алмаймыз.',
        'Здравствуйте! Спасибо за обращение, мы ответим вам в ближайшее время.',
        "Thank you for your message! We're currently unavailable and will respond as soon as possible."
      ]

      auto_greetings.each do |text|
        expect(described_class.auto_greeting_reply?(text)).to be(true), "Expected auto-greeting skip for: #{text.inspect}"
        expect(described_class.human_reply_skip_reason(nil, text)).to eq('auto_greeting_reply')
      end

      clinical_with_thanks = 'Спасибо за обращение! Консультация стоит 12 000 тг, анализы сдаются натощак.'
      expect(described_class.auto_greeting_reply?(clinical_with_thanks)).to be(false)
      expect(described_class.skip_human_reply?(nil, clinical_with_thanks)).to be(false)
    end
  end

  describe Captain::ShadowTraining::CaptureService do
    before { allow(Captain::ShadowTraining::RunJob).to receive(:perform_later) }

    it 'skips capturing admin booking confirmations without creating a shadow run' do
      create(:message, conversation: conversation, sender: conversation.contact, content: 'Запишите на 10:00')
      confirmation = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                      content: '27.11.2026 10:00 Терапевт жазылдыныз✅')

      expect { described_class.call(confirmation) }.not_to change(Captain::ShadowTraining::Run, :count)
      expect(Captain::ShadowTraining::RunJob).not_to have_received(:perform_later)
    end

    it 'skips WhatsApp auto-greetings and still captures the subsequent real admin reply as first_reply' do
      t0 = Time.current
      create(:message, conversation: conversation, sender: conversation.contact, content: 'Сколько стоит УЗИ?', created_at: t0)
      auto_greeting = Message.create!(
        account: account, inbox: conversation.inbox, conversation: conversation, message_type: :outgoing,
        content: 'Спасибо за сообщение! Мы ответим вам в ближайшее время.',
        content_attributes: { 'external_echo' => true }, created_at: t0 + 1.second
      )
      real_reply = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                    content: 'УЗИ стоит 15 000 тг, приходите натощак.', created_at: t0 + 30.seconds)

      expect { described_class.call(auto_greeting) }.not_to change(Captain::ShadowTraining::Run, :count)

      run = described_class.call(real_reply)
      expect(run).to be_present
      expect(run.human_message_id).to eq(real_reply.id)
    end
  end

  describe Captain::ShadowTraining::RunJob do
    it 'skips an already-queued booking confirmation run with zero LLM calls' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Запишите на 10:00')
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                               content: 'Вы записаны на 27.11 в 10:00 ✅')
      run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: 'Свободного времени на 10:00 нет.', status: 'queued',
        snapshot: { 'mode' => 'test', 'history' => [{ 'role' => 'user', 'content' => inbound.content }], 'limitations' => [] },
        comparison: { 'source' => 'shadow_capture' }
      )

      expect(Captain::ShadowTraining::Decider).not_to receive(:compare)
      expect(Llm::Runtime).not_to receive(:chat)

      described_class.perform_now(run.id)
      expect(run.reload).to have_attributes(status: 'skipped', error_code: 'booking_confirmation_reply')
    end
  end

  describe Captain::ShadowTraining::SlotRaceGuard do
    let(:resource) { Scheduling::Resource.create!(account: account, name: 'Dr. Aliya', specialty: 'Терапевт', active: true) }
    let(:t0) { Time.utc(2026, 11, 26, 10, 0, 0) }
    let(:inbound) do
      create(:message, conversation: conversation, sender: conversation.contact, content: 'Запишите на завтра в 10:00', created_at: t0)
    end
    let(:human) do
      create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                       content: 'Хорошо, оформила на завтра 10:00.', created_at: t0 + 1.minute)
    end
    let(:run) do
      Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: 'К сожалению, на 10:00 уже нет свободного времени.',
        snapshot: { 'mode' => 'test', 'history' => [{ 'role' => 'user', 'content' => inbound.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'shadow_capture' }
      )
    end

    def create_appointment(created_at:, status: 'scheduled')
      Scheduling::Appointment.create!(
        account: account, resource: resource, conversation: conversation, contact: conversation.contact,
        starts_at: t0 + 1.day, ends_at: t0 + 1.day + 30.minutes, duration_min: 30,
        client_name: 'Пациент Тест', status: status, created_at: created_at
      )
    end

    it 'detects a post-booking appointment created during the turn window and downgrades availability discrepancy to uncertain' do
      create_appointment(created_at: t0 + 30.seconds)

      expect(described_class.post_booking_slot_race?(run)).to be(true)

      expect(Llm::DecisionChain).to receive(:decide).with(
        hash_including(
          question: hash_including(
            state: hash_including(post_booking_slot_race: true),
            instructions: include('post-booking slot race', 'IIN/name/clarification', '09:00-11:00')
          )
        )
      ).and_return(Llm::DecisionChain::Result.new(choice: 'availability'))

      result = Captain::ShadowTraining::Decider.compare(run)
      expect(result).to include(
        'verdict' => 'uncertain',
        'category' => 'uncertain',
        'post_booking_slot_race' => true,
        'slot_race_mitigated' => true,
        'discrepancies' => []
      )
    end

    it 'preserves genuine price/specialist/rules discrepancies even when an appointment was booked' do
      create_appointment(created_at: t0 + 30.seconds)
      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'price'))

      result = Captain::ShadowTraining::Decider.compare(run)
      expect(result).to include('verdict' => 'discrepancy', 'category' => 'price', 'post_booking_slot_race' => true)
      expect(result['slot_race_mitigated']).to be_nil
    end

    it 'ignores cancelled appointments and appointments created before the inbound message' do
      create_appointment(created_at: t0 - 5.minutes)
      create_appointment(created_at: t0 + 20.seconds, status: 'cancelled')

      expect(described_class.post_booking_slot_race?(run)).to be(false)
    end

    it 'mitigates availability discrepancy in LocalJudge when a post-booking slot race occurred' do
      create_appointment(created_at: t0 + 30.seconds)
      local_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: create(:message, conversation: conversation, sender: conversation.contact, content: 'Запишите на 10:00', created_at: t0),
        human_message: human, human_reply: human.content, shadow_reply: 'Слотов на 10:00 нет.',
        snapshot: {
          'mode' => 'canonical_prompt_without_tools', 'limitations' => ['after_reply_facts'],
          'history' => [{ 'role' => 'user', 'content' => inbound.content }],
          'facts' => [],
          'agent_contexts' => { assistant.id.to_s => { 'system_prompt' => 'Prompt', 'faq' => [] } }
        }
      )
      judge_response = {
        'verdict' => 'discrepancy', 'category' => 'availability', 'severity' => 'normal',
        'explanation' => 'ИИ сообщил, что на 10:00 нет слота.',
        'discrepancies' => [{ 'description' => 'Нет слота 10:00', 'source_refs' => [] }],
        'faq_candidates' => []
      }
      with_modified_env(CAPTAIN_SHADOW_JUDGE_ORIGIN: 'http://127.0.0.1:18080', CAPTAIN_SHADOW_JUDGE_REGION: nil) do
        stub_request(:post, 'http://127.0.0.1:18080/completion').with do |http|
          prompt = JSON.parse(http.body).fetch('prompt')
          expect(prompt).to include('post_booking_slot_race', '09:00-11:00', 'IIN/name/clarification')
          true
        end.to_return(status: 200, body: JSON.generate(content: JSON.generate(judge_response)))

        result = Captain::ShadowTraining::LocalJudge.new.compare(local_run)
        expect(result).to include(
          'verdict' => 'uncertain', 'category' => 'uncertain',
          'post_booking_slot_race' => true, 'slot_race_mitigated' => true,
          'discrepancies' => [], 'faq_candidates' => []
        )
      end
    end
  end
end
