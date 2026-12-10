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
        'You are booked for tomorrow at 10:00.',
        'Вы записаны на 27.11.2026 в 10:00 к врачу Ивановой А.С., каб. 204. Ждём вас!',
        'Your appointment with Dr. Smith is confirmed for Monday at 10:00, Room 204. See you then!',
        'Жазбаңыз расталды, 27 қараша сағат 10:00, 204 кабинет. Күтеміз!'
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
        'Если вы записаны на анализы, приходите натощак.',
        'Ваша запись подтверждена?',
        'If you are booked, please bring the referral.',
        'Записала вас на завтра или подобрать другое время?',
        'Записала вас на завтра или подобрать другое время',
        'Егер сіз жазылған болсаңыз, жолдама алып келіңіз.',
        'Вы записаны на 10:00. Не ешьте за 8 часов до анализа.',
        'Жазбаңыз расталды. Талдау алдында 8 сағат тамақ ішпеңіз.',
        'Your appointment is confirmed. Please fast for 8 hours before the test.',
        'Вы записаны на 10:00. Стоимость приёма 15 000 тг.',
        'Your appointment is confirmed. Consultation costs 15,000 KZT.',
        'Вы записаны на 10:00. Возьмите с собой удостоверение личности.'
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
        'Спасибо за сообщение. Мы ответим вам, как только освободимся.',
        "Thank you for your message! We're currently unavailable and will respond as soon as possible.",
        "Thank you for your message. We're unavailable right now, but will respond as soon as possible."
      ]

      auto_greetings.each do |text|
        expect(described_class.auto_greeting_reply?(text)).to be(true), "Expected auto-greeting skip for: #{text.inspect}"
        expect(described_class.human_reply_skip_reason(nil, text)).to eq('auto_greeting_reply')
      end

      substantive_with_greeting = [
        'Спасибо за обращение! Консультация стоит 12 000 тг, анализы сдаются натощак.',
        'Спасибо за сообщение! Можно подойти в 14:30.',
        'Спасибо за сообщение! По субботам УЗИ не проводим.',
        'Сіздің хабарламаңыз үшін рақмет! Қабылдау 09:00–11:00.',
        'Thanks for your message. Tests require 8 hours of fasting.'
      ]

      substantive_with_greeting.each do |text|
        expect(described_class.auto_greeting_reply?(text)).to be(false), "Expected NO auto-greeting skip for: #{text.inspect}"
        expect(described_class.skip_human_reply?(nil, text)).to be(false), "Expected NO human skip for: #{text.inspect}"
      end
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

    it 'captures substantive admin replies even when they start with a greeting opener' do
      t0 = Time.current
      create(:message, conversation: conversation, sender: conversation.contact, content: 'Когда можно подойти?', created_at: t0)
      substantive_reply = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                           content: 'Спасибо за сообщение! Можно подойти в 14:30.', created_at: t0 + 10.seconds)

      run = described_class.call(substantive_reply)
      expect(run).to be_present
      expect(run.human_message_id).to eq(substantive_reply.id)
    end

    it 'skips English WA Business auto-greeting external echo without sender and captures the real reply as first_reply' do
      t0 = Time.current
      create(:message, conversation: conversation, sender: conversation.contact, content: 'How should I prepare for the blood test?', created_at: t0)
      auto_greeting = Message.create!(
        account: account, inbox: conversation.inbox, conversation: conversation, message_type: :outgoing,
        content: "Thank you for your message. We're unavailable right now, but will respond as soon as possible.",
        content_attributes: { 'external_echo' => true }, created_at: t0 + 1.second
      )
      real_reply = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                    content: 'Thanks for your message. Tests require 8 hours of fasting.', created_at: t0 + 25.seconds)

      expect { described_class.call(auto_greeting) }.not_to change(Captain::ShadowTraining::Run, :count)

      run = described_class.call(real_reply)
      expect(run).to be_present
      expect(run.human_message_id).to eq(real_reply.id)
    end

    it 'captures booking confirmation replies that also contain preparation instructions' do
      create(:message, conversation: conversation, sender: conversation.contact, content: 'Запишите на анализ в 10:00')
      reply = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                               content: 'Вы записаны на 10:00. Не ешьте за 8 часов до анализа.')

      run = described_class.call(reply)
      expect(run).to be_present
      expect(run.human_message_id).to eq(reply.id)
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

    it 'skips an auto-greeting run immediately before waiting on a pending Redis prefetch' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Цена УЗИ?')
      inbound.update!(shadow_training_prefetch_request_id: 'pending-prefetch-id')
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                               content: 'Спасибо за сообщение! В данный момент мы не можем ответить.')
      run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        status: 'queued',
        snapshot: { 'mode' => 'test', 'history' => [{ 'role' => 'user', 'content' => inbound.content }], 'limitations' => [] },
        comparison: { 'source' => 'shadow_capture' }
      )

      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('pending-prefetch-id').and_return('status' => 'queued')
      expect(Captain::ShadowTraining::Decider).not_to receive(:compare)
      expect(Llm::Runtime).not_to receive(:chat)

      described_class.perform_now(run.id)
      expect(run.reload).to have_attributes(status: 'skipped', error_code: 'auto_greeting_reply')
      expect(described_class).not_to have_been_enqueued
    end
  end

  describe Captain::ShadowTraining::SlotRaceGuard do
    let(:resource) do
      Scheduling::Resource.create!(account: account, name: 'Dr. Aliya', specialty: 'Терапевт', active: true,
                                   inherit_working_hours_from_account: false, timezone: 'UTC')
    end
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

    def create_appointment(created_at:, status: 'scheduled', starts_at: t0 + 1.day)
      Scheduling::Appointment.create!(
        account: account, resource: resource, conversation: conversation, contact: conversation.contact,
        starts_at: starts_at, ends_at: starts_at + 30.minutes, duration_min: 30,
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

    it 'preserves genuine cabinet schedule discrepancy (09:00-11:00 vs from 14:00) even when an appointment exists in the window' do
      create_appointment(created_at: t0 + 30.seconds)
      schedule_inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                          content: 'Во сколько работает кабинет УЗИ?', created_at: t0)
      schedule_human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                        content: 'Кабинет принимает с 09:00–11:00.', created_at: t0 + 1.minute)
      schedule_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: schedule_inbound, human_message: schedule_human, human_reply: schedule_human.content,
        shadow_reply: 'Кабинет работает с 14:00.',
        snapshot: { 'mode' => 'test', 'history' => [{ 'role' => 'user', 'content' => schedule_inbound.content }],
                    'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'shadow_capture' }
      )

      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'availability'))

      result = Captain::ShadowTraining::Decider.compare(schedule_run)
      expect(result).to include('verdict' => 'discrepancy', 'category' => 'availability', 'post_booking_slot_race' => true)
      expect(result['slot_race_mitigated']).to be_nil
    end

    it 'does not flag slot race when adopt_prefetch reused a draft generated before the appointment was created' do
      prefetched_inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                            content: 'Запишите на завтра в 10:00', created_at: t0)
      prefetched_inbound.update!(shadow_training_prefetch_request_id: 'prefetch-before-booking')
      create_appointment(created_at: t0 + 40.seconds)
      late_human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                    content: 'Хорошо, оформила на завтра 10:00.', created_at: t0 + 60.seconds)
      prefetched_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user,
        inbound_message: prefetched_inbound, human_message: late_human, human_reply: late_human.content,
        status: 'queued',
        snapshot: { 'mode' => 'test', 'history' => [{ 'role' => 'user', 'content' => prefetched_inbound.content }],
                    'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'shadow_capture' }
      )

      draft_record = {
        'id' => 'prefetch-before-booking',
        'status' => 'draft',
        'account_id' => account.id,
        'conversation_id' => conversation.id,
        'based_on_message_id' => prefetched_inbound.id,
        'last_message_id' => prefetched_inbound.id,
        'history_cutoff' => true,
        'finished_at' => (t0 + 5.seconds).utc.iso8601(3),
        'result' => {
          'message' => 'К сожалению, на 10:00 уже нет свободного времени.',
          'agent' => { 'id' => assistant.id }
        }
      }
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('prefetch-before-booking').and_return(draft_record)
      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'availability'))

      Captain::ShadowTraining::RunJob.perform_now(prefetched_run.id)

      prefetched_run.reload
      expect(prefetched_run.status).to eq('completed')
      expect(prefetched_run.comparison).to include(
        'source' => 'background_draft',
        'verdict' => 'discrepancy',
        'category' => 'availability',
        'draft_generated_at' => (t0 + 5.seconds).utc.iso8601(3)
      )
      expect(prefetched_run.comparison['post_booking_slot_race']).to be_nil
      expect(prefetched_run.comparison['slot_race_mitigated']).to be_nil
    end

    it 'preserves genuine schedule discrepancy in LocalJudge even when an appointment exists in the window' do
      create_appointment(created_at: t0 + 30.seconds)
      sched_inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                       content: 'Когда работает кабинет?', created_at: t0)
      sched_human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                     content: 'Кабинет открыт 09:00–11:00.', created_at: t0 + 1.minute)
      local_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: sched_inbound, human_message: sched_human, human_reply: sched_human.content,
        shadow_reply: 'Кабинет принимает с 14:00.',
        snapshot: {
          'mode' => 'canonical_prompt_without_tools', 'limitations' => ['after_reply_facts'],
          'history' => [{ 'role' => 'user', 'content' => sched_inbound.content }],
          'facts' => [],
          'agent_contexts' => { assistant.id.to_s => { 'system_prompt' => 'Prompt', 'faq' => [] } }
        }
      )
      judge_response = {
        'verdict' => 'discrepancy', 'category' => 'availability', 'severity' => 'normal',
        'explanation' => 'Разный график работы кабинета: 09:00–11:00 и с 14:00.',
        'discrepancies' => [{ 'description' => 'Расхождение режима работы кабинета', 'source_refs' => [] }],
        'faq_candidates' => []
      }
      with_modified_env(CAPTAIN_SHADOW_JUDGE_ORIGIN: 'http://127.0.0.1:18080', CAPTAIN_SHADOW_JUDGE_REGION: nil) do
        stub_request(:post, 'http://127.0.0.1:18080/completion')
          .to_return(status: 200, body: JSON.generate(content: JSON.generate(judge_response)))

        result = Captain::ShadowTraining::LocalJudge.new.compare(local_run)
        expect(result).to include(
          'verdict' => 'discrepancy', 'category' => 'availability', 'post_booking_slot_race' => true
        )
        expect(result['slot_race_mitigated']).to be_nil
      end
    end

    it 'does not mitigate when active appointment is for an unrelated slot (16:00 vs 10:00) or working-hours contradict in Decider and LocalJudge' do
      create_appointment(created_at: t0 + 20.seconds, starts_at: Time.utc(2026, 11, 27, 16, 0, 0))
      mixed_inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                       content: 'Можно на 10:00 и во сколько работает кабинет?', created_at: t0)
      mixed_human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                     content: '10:00 занят, кабинет работает с 14:00', created_at: t0 + 1.minute)
      mixed_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: mixed_inbound, human_message: mixed_human, human_reply: mixed_human.content,
        shadow_reply: 'Слот на 10:00 занят. Кабинет открыт 09:00–11:00',
        snapshot: {
          'mode' => 'canonical_prompt_without_tools', 'limitations' => ['after_reply_facts'],
          'history' => [{ 'role' => 'user', 'content' => mixed_inbound.content }],
          'facts' => [],
          'agent_contexts' => { assistant.id.to_s => { 'system_prompt' => 'Prompt', 'faq' => [] } }
        },
        comparison: { 'source' => 'shadow_capture' }
      )

      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'availability'))
      decider_result = Captain::ShadowTraining::Decider.compare(mixed_run)
      expect(decider_result).to include('verdict' => 'discrepancy', 'category' => 'availability')
      expect(decider_result['slot_race_mitigated']).to be_nil

      judge_response = {
        'verdict' => 'discrepancy', 'category' => 'availability', 'severity' => 'normal',
        'explanation' => 'Слот 10:00 занят, но график работы кабинета расходится: 09:00–11:00 против с 14:00.',
        'discrepancies' => [{ 'description' => 'Расхождение графика кабинета', 'source_refs' => [] }],
        'faq_candidates' => []
      }
      with_modified_env(CAPTAIN_SHADOW_JUDGE_ORIGIN: 'http://127.0.0.1:18080', CAPTAIN_SHADOW_JUDGE_REGION: nil) do
        stub_request(:post, 'http://127.0.0.1:18080/completion')
          .to_return(status: 200, body: JSON.generate(content: JSON.generate(judge_response)))

        local_result = Captain::ShadowTraining::LocalJudge.new.compare(mixed_run)
        expect(local_result).to include('verdict' => 'discrepancy', 'category' => 'availability')
        expect(local_result['slot_race_mitigated']).to be_nil
      end
    end

    it 'does not mitigate a pure slot unavailability discrepancy about 10:00 when the active appointment is at 16:00' do
      create_appointment(created_at: t0 + 20.seconds, starts_at: Time.utc(2026, 11, 27, 16, 0, 0))
      slot_inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                      content: 'Можно записаться на 10:00?', created_at: t0)
      slot_human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                    content: 'Да, на 10:00 свободно, можете подойти.', created_at: t0 + 1.minute)
      slot_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: slot_inbound, human_message: slot_human, human_reply: slot_human.content,
        shadow_reply: 'К сожалению, на 10:00 уже нет свободного времени.',
        snapshot: { 'mode' => 'test', 'history' => [{ 'role' => 'user', 'content' => slot_inbound.content }],
                    'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'shadow_capture' }
      )

      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'availability'))
      result = Captain::ShadowTraining::Decider.compare(slot_run)
      expect(result).to include('verdict' => 'discrepancy', 'category' => 'availability')
      expect(result['slot_race_mitigated']).to be_nil
    end

    it 'backfills draft_generated_at from Redis for pre-populated background_draft rows and does not mitigate later appointments' do
      legacy_inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                        content: 'Запишите на завтра в 10:00', created_at: t0)
      legacy_inbound.update!(shadow_training_prefetch_request_id: 'legacy-prefetch-5s')
      create_appointment(created_at: t0 + 40.seconds, starts_at: Time.utc(2026, 11, 27, 10, 0, 0))
      late_human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                    content: 'Хорошо, оформила на завтра 10:00.', created_at: t0 + 60.seconds)
      legacy_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: legacy_inbound, human_message: late_human, human_reply: late_human.content,
        shadow_reply: 'К сожалению, на 10:00 уже нет свободного времени.',
        status: 'queued',
        snapshot: { 'mode' => 'test', 'history' => [{ 'role' => 'user', 'content' => legacy_inbound.content }],
                    'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )

      draft_record = {
        'id' => 'legacy-prefetch-5s',
        'status' => 'draft',
        'account_id' => account.id,
        'conversation_id' => conversation.id,
        'based_on_message_id' => legacy_inbound.id,
        'finished_at' => (t0 + 5.seconds).utc.iso8601(3),
        'result' => { 'message' => legacy_run.shadow_reply, 'agent' => { 'id' => assistant.id } }
      }
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('legacy-prefetch-5s').and_return(draft_record)
      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'availability'))

      Captain::ShadowTraining::RunJob.perform_now(legacy_run.id)

      legacy_run.reload
      expect(legacy_run.status).to eq('completed')
      expect(legacy_run.comparison).to include(
        'source' => 'background_draft',
        'verdict' => 'discrepancy',
        'category' => 'availability',
        'draft_generated_at' => (t0 + 5.seconds).utc.iso8601(3)
      )
      expect(legacy_run.comparison['post_booking_slot_race']).to be_nil
      expect(legacy_run.comparison['slot_race_mitigated']).to be_nil
    end

    it 'does not fall back to human reply timestamp for legacy background_draft rows when Redis draft TTL has expired' do
      expired_inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                         content: 'Запишите на завтра в 10:00', created_at: t0)
      expired_inbound.update!(shadow_training_prefetch_request_id: 'expired-prefetch-id')
      create_appointment(created_at: t0 + 40.seconds, starts_at: Time.utc(2026, 11, 27, 10, 0, 0))
      late_human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                    content: 'Хорошо, оформила на завтра 10:00.', created_at: t0 + 60.seconds)
      expired_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: expired_inbound, human_message: late_human, human_reply: late_human.content,
        shadow_reply: 'К сожалению, на 10:00 уже нет свободного времени.',
        status: 'queued',
        snapshot: { 'mode' => 'test', 'history' => [{ 'role' => 'user', 'content' => expired_inbound.content }],
                    'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )

      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).and_return(nil)
      allow(Captain::ReplySuggestion::RequestStore).to receive(:latest_id).and_return(nil)
      allow(Captain::ReplySuggestion::BackgroundDraft).to receive(:read).and_return(nil)
      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'availability'))

      expect(described_class.post_booking_slot_race?(expired_run)).to be(false)

      Captain::ShadowTraining::RunJob.perform_now(expired_run.id)

      expired_run.reload
      expect(expired_run.status).to eq('completed')
      expect(expired_run.comparison).to include('source' => 'background_draft', 'verdict' => 'discrepancy', 'category' => 'availability')
      expect(expired_run.comparison['post_booking_slot_race']).to be_nil
      expect(expired_run.comparison['slot_race_mitigated']).to be_nil
    end
  end
end
