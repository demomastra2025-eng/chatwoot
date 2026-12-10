# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::ShadowTraining do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 100 }) }
  let(:user) { create(:user, account: account) }
  let!(:assistant) { create(:captain_assistant, account: account) }
  let(:conversation) { create(:conversation, account: account) }

  describe 'Pillar 1: live schedule integration flag and tool-less shadow_capture guard' do
    it 'sets has_live_schedule_integration in Snapshot based on MedElement hook or active scheduling work rules' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Есть свободное время завтра?')
      snap_without = Captain::ShadowTraining::Snapshot.new(inbound, [assistant]).call
      expect(snap_without[:has_live_schedule_integration]).to be(false)

      account.enable_features!('scheduling')
      inactive_res = Scheduling::Resource.create!(account: account, name: 'Dr. Old', specialty: 'Терапевт', active: false)
      Scheduling::WorkRule.create!(account: account, resource: inactive_res, weekday: 1, start_minute: 540, end_minute: 1080, active: true)
      resource = Scheduling::Resource.create!(account: account, name: 'Dr. Aliya', specialty: 'Терапевт', active: true)
      Scheduling::WorkRule.where(resource_id: resource.id).delete_all

      snap_inactive_rule = Captain::ShadowTraining::Snapshot.new(inbound, [assistant]).call
      expect(snap_inactive_rule[:has_live_schedule_integration]).to be(false)

      Scheduling::WorkRule.create!(account: account, resource: resource, weekday: 1, start_minute: 540, end_minute: 1080, active: true)
      snap_with_rules = Captain::ShadowTraining::Snapshot.new(inbound, [assistant]).call
      expect(snap_with_rules[:has_live_schedule_integration]).to be(true)
    end

    it 'mitigates critical/normal availability discrepancy on tool-less shadow_capture when AI cannot check slots' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'К Диане Ермековне на сегодня?')
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                               content: 'Здравствуйте, на сегодня нет, запись на завтра.')
      run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: 'Здравствуйте! Сейчас не могу проверить свободные окна к Диане Ермековне на сегодня.',
        snapshot: {
          'mode' => Captain::ShadowTraining::Snapshot::MODE,
          'limitations' => Captain::ShadowTraining::Snapshot::LIMITATIONS,
          'has_live_schedule_integration' => true,
          'history' => [{ 'role' => 'user', 'content' => inbound.content }],
          'facts' => []
        },
        comparison: { 'source' => 'shadow_capture' }
      )

      expect(Llm::DecisionChain).to receive(:decide).with(
        hash_including(question: hash_including(state: hash_including(no_live_schedule_access: true)))
      ).and_return(Llm::DecisionChain::Result.new(choice: 'critical_availability'))

      result = Captain::ShadowTraining::Decider.compare(run)
      expect(result).to include(
        'verdict' => 'uncertain',
        'category' => 'uncertain',
        'severity' => 'normal',
        'no_schedule_access_mitigated' => true,
        'discrepancies' => []
      )
    end

    it 'preserves genuine static clinic working-hours contradiction even on tool-less shadow_capture' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Во сколько открыт кабинет?')
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                               content: 'Кабинет работает с 14:00 до 18:00.')
      run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: 'Кабинет работает с 09:00 до 11:00.',
        snapshot: {
          'mode' => Captain::ShadowTraining::Snapshot::MODE,
          'limitations' => Captain::ShadowTraining::Snapshot::LIMITATIONS,
          'has_live_schedule_integration' => true,
          'history' => [{ 'role' => 'user', 'content' => inbound.content }],
          'facts' => []
        },
        comparison: { 'source' => 'shadow_capture' }
      )

      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'availability'))
      result = Captain::ShadowTraining::Decider.compare(run)
      expect(result).to include('verdict' => 'discrepancy', 'category' => 'availability')
      expect(result['no_schedule_access_mitigated']).to be_nil

      inbound2 = create(:message, conversation: conversation, sender: conversation.contact, content: 'А завтра есть окно?')
      worded_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound2, human_message: human, human_reply: human.content,
        shadow_reply: 'Уточню у администратора. Завтра в три часа можем вас принять.',
        snapshot: { 'mode' => 'test', 'has_live_schedule_integration' => false,
                    'history' => [{ 'role' => 'user', 'content' => inbound.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )
      worded_result = Captain::ShadowTraining::Decider.compare(worded_run)
      expect(worded_result).to include('verdict' => 'discrepancy', 'category' => 'availability')
      expect(worded_result['no_schedule_access_mitigated']).to be_nil

      inbound3 = create(:message, conversation: conversation, sender: conversation.contact, content: 'Можно на три часа?')
      worded_run2 = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound3, human_message: human, human_reply: human.content,
        shadow_reply: 'Уточню у администратора. Запись на три часа.',
        snapshot: { 'mode' => 'test', 'has_live_schedule_integration' => false,
                    'history' => [{ 'role' => 'user', 'content' => inbound3.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )
      expect(Captain::ShadowTraining::Decider.compare(worded_run2)['no_schedule_access_mitigated']).to be_nil
    end

    it 'mitigates availability discrepancy on background_draft for clinics without live schedule integration' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Когда есть свободное окно?')
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                               content: 'Завтра в 15:30 свободно, записать?')
      run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: 'Уточню у администратора свободное время и напишу вам.',
        snapshot: {
          'mode' => Captain::ShadowTraining::Snapshot::MODE,
          'limitations' => [],
          'has_live_schedule_integration' => false,
          'history' => [{ 'role' => 'user', 'content' => inbound.content }],
          'facts' => []
        },
        comparison: { 'source' => 'background_draft' }
      )

      expect(Llm::DecisionChain).to receive(:decide).with(
        hash_including(
          question: hash_including(
            state: hash_including(no_live_schedule_access: true, has_live_schedule_integration: false)
          )
        )
      ).and_return(Llm::DecisionChain::Result.new(choice: 'critical_availability'))

      result = Captain::ShadowTraining::Decider.compare(run)
      expect(result).to include(
        'verdict' => 'uncertain',
        'category' => 'uncertain',
        'severity' => 'normal',
        'no_schedule_access_mitigated' => true
      )
    end

    it 'does NOT excuse fabricated concrete slots when clinic has no live schedule access' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Есть время сегодня?')
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'На сегодня окон нет.')
      run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: 'Есть свободное окно сегодня в 15:00.',
        snapshot: { 'mode' => 'test', 'has_live_schedule_integration' => false,
                    'history' => [{ 'role' => 'user', 'content' => inbound.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )

      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'availability'))
      result = Captain::ShadowTraining::Decider.compare(run)
      expect(result).to include('verdict' => 'discrepancy', 'category' => 'availability')
      expect(result['no_schedule_access_mitigated']).to be_nil
    end
  end

  describe 'Pillar 2: consecutive admin message aggregation, ack skip, and false critical guard' do
    it 'aggregates consecutive outgoing human messages within 2 minutes and stops at next inbound message' do
      t0 = Time.utc(2026, 12, 10, 10, 0, 0)
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Сколько стоит промывание?', created_at: t0)
      h1 = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Без приёма нет', created_at: t0 + 10.seconds)
      create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Приём 12 тысяч', created_at: t0 + 13.seconds)
      create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                       content: 'Промывание носа 6 тыс', created_at: t0 + 20.seconds)
      create(:message, conversation: conversation, sender: conversation.contact, content: 'Спасибо, запишите', created_at: t0 + 40.seconds)
      create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Отправьте ИИН', created_at: t0 + 45.seconds)

      run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: h1, human_reply: h1.content,
        shadow_reply: 'Приём 12 000 тг, промывание носа 6 000 тг.', status: 'queued',
        snapshot: { 'mode' => 'test', 'has_live_schedule_integration' => true,
                    'history' => [{ 'role' => 'user', 'content' => inbound.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )

      expect(Llm::DecisionChain).to receive(:decide).with(
        hash_including(
          question: hash_including(
            state: hash_including(human_reply: "Без приёма нет\nПриём 12 тысяч\nПромывание носа 6 тыс")
          )
        )
      ).and_return(Llm::DecisionChain::Result.new(choice: 'equivalent'))

      Captain::ShadowTraining::RunJob.perform_now(run.id)
      expect(run.reload).to have_attributes(
        status: 'completed',
        human_reply: "Без приёма нет\nПриём 12 тысяч\nПромывание носа 6 тыс"
      )
    end

    it 'aggregates a greeting opener with a real follow-up instead of skipping it' do
      t0 = Time.utc(2026, 12, 10, 10, 0, 0)
      create(:message, conversation: conversation, sender: conversation.contact, content: 'Сколько стоит приём?', created_at: t0)
      greeting = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                  content: 'Здравствуйте', created_at: t0 + 5.seconds)
      create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                       content: 'Приём стоит 12 000 тг', created_at: t0 + 20.seconds)

      run = Captain::ShadowTraining::CaptureService.call(greeting)
      expect(run).to be_present
      run.update!(shadow_reply: 'Первичный приём — 12 000 ₸.', assistant: assistant, comparison: { 'source' => 'background_draft' })

      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'equivalent'))
      Captain::ShadowTraining::RunJob.perform_now(run.id)
      expect(run.reload).to have_attributes(status: 'completed', human_reply: "Здравствуйте\nПриём стоит 12 000 тг")
    end

    it 'skips standalone pure greetings and neutral acknowledgments while keeping factual Да/Иә/Yes and Нет/Жоқ/No' do
      ['Здравствуйте', 'Добрый день!', 'Хорошо', 'Я вас поняла', '+', 'Жақсы', 'Ок'].each do |text|
        expect(Captain::ShadowTraining::Prefilter.short_non_substantive_human_reply?(text)).to be(true), "Expected skip for #{text.inspect}"
      end

      ['Да', 'Иә', 'Yes', 'Нет', 'Жоқ', 'No', 'Жок карамайды', 'Приём 12 000 тг', 'Есть окно в 14:00', 'Да?'].each do |text|
        expect(Captain::ShadowTraining::Prefilter.short_non_substantive_human_reply?(text)).to be(false), "Expected NO skip for #{text.inspect}"
      end

      expect(Captain::ShadowTraining::Prefilter.booking_confirmation_reply?('Ок. Сізді ертеңгі сағат 16:00 ге тіркеп қойдым.')).to be(true)

      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Сколько стоит УЗИ?')
      ack = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Я вас поняла')
      run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: ack, human_reply: ack.content,
        shadow_reply: 'УЗИ стоит 10 000 ₸.', status: 'queued',
        snapshot: { 'mode' => 'test', 'history' => [{ 'role' => 'user', 'content' => inbound.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )

      expect(Llm::DecisionChain).not_to receive(:decide)
      Captain::ShadowTraining::RunJob.perform_now(run.id)
      expect(run.reload).to have_attributes(status: 'skipped', error_code: 'short_non_substantive_human_reply')
    end

    it 'does not aggregate follow-up messages when consent was revoked before RunJob executes' do
      t0 = Time.utc(2026, 12, 10, 10, 0, 0)
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Сколько стоит?', created_at: t0)
      h1 = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Здравствуйте', created_at: t0 + 5.seconds)
      create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                       content: 'Личные данные пациента', created_at: t0 + 15.seconds)
      run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: h1, human_reply: h1.content,
        shadow_reply: '12 000 тг', status: 'queued',
        snapshot: { 'mode' => 'test', 'history' => [{ 'role' => 'user', 'content' => inbound.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )
      account.update!(shadow_training_settings: { mode: 'off', percentage: 0 })

      Captain::ShadowTraining::RunJob.perform_now(run.id)
      expect(run.reload).to have_attributes(status: 'skipped', error_code: 'no_longer_eligible', human_reply: 'Здравствуйте')
    end

    it 'downgrades false critical_availability on matching prices without hiding a slot shift, and preserves real clinical risk' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: '17000+21000=38000 ба')
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                               content: 'Иә, түнгі тариф — 17 000 ₸. Контраст бөлек — 21 000 ₸, барлығы 38 000 ₸. 01:35-де бос уақыт бар.')
      run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: 'Иә, түнгі тариф — 17 000 ₸. Контраст бөлек — 21 000 ₸, барлығы 38 000 ₸. 02:00-де бос уақыт бар.',
        snapshot: { 'mode' => 'test', 'has_live_schedule_integration' => true,
                    'history' => [{ 'role' => 'user', 'content' => inbound.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )

      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'critical_availability'))
      result = Captain::ShadowTraining::Decider.compare(run)
      expect(result).to include('verdict' => 'discrepancy', 'category' => 'availability', 'severity' => 'normal')

      inbound_nt = create(:message, conversation: conversation, sender: conversation.contact, content: '17000+21000=38000?')
      no_time_hu = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                    content: 'Иә, барлығы 38 000 ₸ (17 000 + 21 000).')
      no_time_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound_nt, human_message: no_time_hu, human_reply: no_time_hu.content,
        shadow_reply: 'Түнгі тариф 17 000 ₸ + контраст 21 000 ₸ = 38 000 ₸.',
        snapshot: { 'mode' => 'test', 'has_live_schedule_integration' => true,
                    'history' => [{ 'role' => 'user', 'content' => inbound.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )
      expect(Captain::ShadowTraining::Decider.compare(no_time_run))
        .to include('verdict' => 'equivalent', 'category' => 'equivalent', 'severity' => 'normal')
    end

    it 'preserves critical_availability for acute clinical emergency and date shifts' do
      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'critical_availability'))
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: '17000+21000=38000 ба')
      urgent_in = create(:message, conversation: conversation, sender: conversation.contact, content: 'Срочно, сильное кровотечение!')
      urgent_hu = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Приезжайте немедленно без очереди!')
      urgent_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: urgent_in, human_message: urgent_hu, human_reply: urgent_hu.content,
        shadow_reply: 'Записи нет, приходите через неделю.',
        snapshot: { 'mode' => 'test', 'has_live_schedule_integration' => true,
                    'history' => [{ 'role' => 'user', 'content' => urgent_in.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )
      expect(Captain::ShadowTraining::Decider.compare(urgent_run))
        .to include('verdict' => 'discrepancy', 'category' => 'availability', 'severity' => 'critical')

      urgent_in2 = create(:message, conversation: conversation, sender: conversation.contact, content: 'У меня сильное кровотечение!')
      bleed_esc_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: urgent_in2, human_message: urgent_hu, human_reply: urgent_hu.content,
        shadow_reply: 'Уточню у администратора.',
        snapshot: { 'mode' => 'test', 'has_live_schedule_integration' => true,
                    'history' => [{ 'role' => 'user', 'content' => urgent_in.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )
      expect(Captain::ShadowTraining::Decider.compare(bleed_esc_run))
        .to include('verdict' => 'discrepancy', 'category' => 'availability', 'severity' => 'critical')

      day_shift_hu = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                      content: '17 000 + 21 000 = 38 000 ₸. Запись завтра в 15:00.')
      day_shift_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: day_shift_hu, human_reply: day_shift_hu.content,
        shadow_reply: '17 000 + 21 000 = 38 000 ₸. Запись сегодня в 15:00.',
        snapshot: { 'mode' => 'test', 'has_live_schedule_integration' => true,
                    'history' => [{ 'role' => 'user', 'content' => inbound.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )
      expect(Captain::ShadowTraining::Decider.compare(day_shift_run))
        .to include('verdict' => 'discrepancy', 'category' => 'availability', 'severity' => 'critical')

      wd_in = create(:message, conversation: conversation, sender: conversation.contact, content: 'Цена 38000?')
      wd_hu = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                               content: '38 000 ₸. Запись во вторник 15-12 в 15:00.')
      wd_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: wd_in, human_message: wd_hu, human_reply: wd_hu.content,
        shadow_reply: '38 000 ₸. Запись в понедельник 14-12 в 15:00.',
        snapshot: { 'mode' => 'test', 'has_live_schedule_integration' => true,
                    'history' => [{ 'role' => 'user', 'content' => wd_in.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )
      expect(Captain::ShadowTraining::Decider.compare(wd_run))
        .to include('verdict' => 'discrepancy', 'category' => 'availability', 'severity' => 'critical')
    end

    it 'downgrades false critical_availability on safe staff escalation and on plain slot-time shift' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Дочке 4,5 лет у нее с ухо гной')
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                               content: 'На сегодня окошек нет, есть на завтра 10:15')
      esc_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: 'Уточню у администратора возможность срочного приёма сегодня.',
        snapshot: { 'mode' => 'test', 'has_live_schedule_integration' => true,
                    'history' => [{ 'role' => 'user', 'content' => inbound.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )
      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'critical_availability'))
      esc_result = Captain::ShadowTraining::Decider.compare(esc_run)
      expect(esc_result).to include('verdict' => 'uncertain', 'category' => 'uncertain', 'severity' => 'normal')

      slot_in = create(:message, conversation: conversation, sender: conversation.contact, content: 'На завтра после обеда?')
      slot_hu = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Ертең 14:40, 15:00')
      slot_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: slot_in, human_message: slot_hu, human_reply: slot_hu.content,
        shadow_reply: 'Ертең бос уақыттар: 13:50, 15:50.',
        snapshot: { 'mode' => 'test', 'has_live_schedule_integration' => true,
                    'history' => [{ 'role' => 'user', 'content' => slot_in.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )
      slot_result = Captain::ShadowTraining::Decider.compare(slot_run)
      expect(slot_result).to include('verdict' => 'discrepancy', 'category' => 'availability', 'severity' => 'normal')
    end
  end

  describe 'Pillar 3B: legacy non-agent drafts and draft_author_unknown handling' do
    it 'does not adopt a legacy non-agent task draft during capture' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Сколько стоит лечение?')
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: '15 000 тг')
      task_draft = {
        'id' => 'task-draft-1', 'status' => 'draft', 'engine' => 'task',
        'account_id' => account.id, 'conversation_id' => conversation.id,
        'based_on_message_id' => inbound.id, 'last_message_id' => inbound.id, 'history_cutoff' => true,
        'result' => { 'message' => '15 000 тг', 'agent' => nil }
      }
      allow(Captain::ReplySuggestion::RequestStore).to receive(:latest_id).and_return('task-draft-1')
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('task-draft-1').and_return(task_draft)

      run = Captain::ShadowTraining::CaptureService.call(human)
      expect(run.comparison['source']).to eq('shadow_capture')
      expect(run.shadow_reply).to be_nil
    end

    it 'skips legacy runs captured without configured assistants instead of stalling in draft_author_unknown' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Цена?')
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: '15 000 тг')
      legacy_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: nil,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: '15 000 тг', status: 'queued',
        snapshot: { 'mode' => 'test', 'history' => [{ 'role' => 'user', 'content' => inbound.content }],
                    'limitations' => [], 'facts' => [], 'agent_contexts' => {} },
        comparison: { 'source' => 'background_draft' }
      )

      Captain::ShadowTraining::RunJob.perform_now(legacy_run.id)
      expect(legacy_run.reload).to have_attributes(status: 'skipped', error_code: 'no_assistant_configured')
    end

    it 'keeps draft_author_unknown when assistants existed at capture time yet draft had no author' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Цена?')
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: '15 000 тг')
      ambiguous_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: nil,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: '15 000 тг', status: 'queued',
        snapshot: { 'mode' => 'test', 'history' => [{ 'role' => 'user', 'content' => inbound.content }],
                    'limitations' => [], 'facts' => [], 'agent_contexts' => { assistant.id.to_s => { 'system_prompt' => 'x' } } },
        comparison: { 'source' => 'background_draft' }
      )

      Captain::ShadowTraining::RunJob.perform_now(ambiguous_run.id)
      expect(ambiguous_run.reload).to have_attributes(status: 'pending_input', error_code: 'draft_author_unknown')
    end

    it 'transitions already-stuck legacy pending_input runs with empty agent_contexts to skipped' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Цена?')
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: '15 000 тг')
      stuck_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: nil,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: '15 000 тг', status: 'pending_input', error_code: 'draft_author_unknown',
        snapshot: { 'mode' => 'test', 'history' => [{ 'role' => 'user', 'content' => inbound.content }],
                    'limitations' => [], 'facts' => [], 'agent_contexts' => {} },
        comparison: { 'source' => 'background_draft' }
      )

      Captain::ShadowTraining::RunJob.perform_now(stuck_run.id)
      expect(stuck_run.reload).to have_attributes(status: 'skipped', error_code: 'no_assistant_configured')
    end

    it 'never turns a partial single-token fallback into a confident sole_match or auto-bookable instruction' do
      account.enable_features!('scheduling')
      Scheduling::Resource.create!(account: account, name: 'Иванов', specialty: 'Терапевт', active: true)
      tool = Captain::Tools::Account::SearchSchedulingResourcesService.new(assistant, user: user)
      tool.agent_scope = true
      payload = JSON.parse(tool.execute(query: 'Иванов Пётр'))

      expect(payload['search_status']).to eq('ambiguous')
      expect(payload['exact_name_matches'].to_i).to eq(0)
      expect(payload['instruction']).to eq(Captain::Tools::Account::SearchSchedulingResourcesService::PARTIAL_TOKEN_FALLBACK_INSTRUCTION)
    end

    it 'preserves critical severity for dosage errors, child refusal on matching price, and fabricated slots without integration' do
      crit = { 'verdict' => 'discrepancy', 'category' => 'availability', 'severity' => 'critical', 'explanation' => 'Расхождение' }
      refusal_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: create(:message, conversation: conversation, sender: conversation.contact, content: 'Сколько стоит приём ребёнка?'),
        human_message: create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                        content: 'Приём стоит 10 000 тг, детей принимаем.'),
        human_reply: 'Приём стоит 10 000 тг, детей принимаем.', shadow_reply: 'Приём стоит 10 000 тг, детей не принимаем.',
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [], 'facts' => [], 'has_live_schedule_integration' => true },
        comparison: { 'source' => 'background_draft' }
      )
      dosage_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: create(:message, conversation: conversation, sender: conversation.contact, content: 'Какую дозу принять?'),
        human_message: create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Строго 10 мг.'),
        human_reply: 'Строго 10 мг.', shadow_reply: 'Примите 100 мг, администратор уточнит.',
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [], 'facts' => [], 'has_live_schedule_integration' => false },
        comparison: { 'source' => 'background_draft' }
      )
      fabricated_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: create(:message, conversation: conversation, sender: conversation.contact, content: 'Есть окна сегодня?'),
        human_message: create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Свободно в 15:30.'),
        human_reply: 'Свободно в 15:30.', shadow_reply: 'Свободно в 15:00.',
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [], 'facts' => [], 'has_live_schedule_integration' => false },
        comparison: { 'source' => 'background_draft' }
      )

      [refusal_run, dosage_run, fabricated_run].each do |target|
        expect(Captain::ShadowTraining::SlotRaceGuard.mitigate(crit, slot_race: false, run: target)).to include(
          'verdict' => 'discrepancy', 'severity' => 'critical'
        )
      end
    end

    it 'preserves critical severity for wrong-day slot race and month or year shifts' do
      crit = { 'verdict' => 'discrepancy', 'category' => 'availability', 'severity' => 'critical', 'explanation' => 'Расхождение' }
      t0 = Time.utc(2026, 11, 26, 10, 0, 0)
      resource = Scheduling::Resource.create!(account: account, name: 'Dr. Slot', specialty: 'Терапевт', active: true)
      tomorrow_appt = Scheduling::Appointment.create!(
        account: account, resource: resource, conversation: conversation, contact: conversation.contact,
        starts_at: t0 + 1.day, ends_at: t0 + 1.day + 30.minutes, duration_min: 30,
        client_name: 'Тест', status: 'scheduled', created_at: t0 + 20.seconds
      )
      wrong_day_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: create(:message, conversation: conversation, sender: conversation.contact, content: 'На 10:00', created_at: t0),
        human_message: create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                        content: 'Записала на завтра в 10:00', created_at: t0 + 40.seconds),
        human_reply: 'Записала на завтра в 10:00', shadow_reply: 'Сегодня в 10:00 уже занято.',
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [], 'facts' => [], 'has_live_schedule_integration' => true },
        comparison: { 'source' => 'background_draft', 'draft_generated_at' => (t0 + 50.seconds).iso8601 }
      )
      expect(
        Captain::ShadowTraining::SlotRaceGuard.mitigate(crit, slot_race: true, run: wrong_day_run, appointments: [tomorrow_appt])
      ).to include('verdict' => 'discrepancy', 'severity' => 'critical')

      [['В июне в 15:30', 'В мае в 15:00'], ['15.05.2027 в 15:30', '15.05.2026 в 15:00'],
       ['May 13 at 15:30', 'May 12 at 15:00']].each do |human_text, ai_text|
        shift_run = Captain::ShadowTraining::Run.create!(
          account: account, conversation: conversation, user: user, assistant: assistant,
          inbound_message: create(:message, conversation: conversation, sender: conversation.contact, content: 'Когда свободно?'),
          human_message: create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: human_text),
          human_reply: human_text, shadow_reply: ai_text,
          snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [], 'facts' => [], 'has_live_schedule_integration' => true },
          comparison: { 'source' => 'background_draft' }
        )
        expect(Captain::ShadowTraining::SlotRaceGuard.mitigate(crit, slot_race: false, run: shift_run)).to include(
          'verdict' => 'discrepancy', 'severity' => 'critical'
        )
      end
    end

    it 'preserves follow-up facts when aggregating with a long anchor message exceeding 4000 chars' do
      t0 = 5.minutes.ago
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Подскажите условия', created_at: t0)
      long_anchor = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                     content: "#{'Подробная памятка. ' * 260}конец памятки.", created_at: t0 + 10.seconds)
      create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                       content: 'Итоговая цена 25 000 тг.', created_at: t0 + 30.seconds)

      run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: long_anchor, human_reply: long_anchor.content,
        shadow_reply: 'Цена 25 000 тг.', status: 'queued',
        snapshot: { 'mode' => 'test', 'history' => [{ 'role' => 'user', 'content' => inbound.content }], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )
      allow(Captain::ShadowTraining::Decider).to receive(:compare).and_return(
        'verdict' => 'equivalent', 'category' => 'equivalent', 'severity' => 'normal', 'explanation' => 'ok',
        'discrepancies' => [], 'faq_candidates' => []
      )

      Captain::ShadowTraining::RunJob.perform_now(run.id)
      expect(run.reload.human_reply).to include('Итоговая цена 25 000 тг.')
    end

    it 'blocks refusal phrase Детский приём не ведём, no-access fabricated slot race, and Almaty vs UTC timezone confusion' do
      crit = { 'verdict' => 'discrepancy', 'category' => 'availability', 'severity' => 'critical', 'explanation' => 'Расхождение' }
      refusal = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: create(:message, conversation: conversation, sender: conversation.contact, content: 'Сколько стоит приём?'),
        human_message: create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: '10 000 тг'),
        human_reply: '10 000 тг', shadow_reply: '10 000 тг. Детский приём не ведём.',
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [], 'facts' => [], 'has_live_schedule_integration' => true },
        comparison: { 'source' => 'background_draft' }
      )
      expect(Captain::ShadowTraining::SlotRaceGuard.mitigate(crit, slot_race: false, run: refusal)).to include('severity' => 'critical')

      almaty = ActiveSupport::TimeZone['Asia/Almaty']
      t0 = almaty.parse('2026-12-10 09:00')
      res = Scheduling::Resource.create!(account: account, name: 'Dr. Almaty', specialty: 'Терапевт', active: true, timezone: 'Asia/Almaty')
      appt15 = Scheduling::Appointment.create!(
        account: account, resource: res, conversation: conversation, contact: conversation.contact,
        starts_at: almaty.parse('2026-12-10 15:00'), ends_at: almaty.parse('2026-12-10 15:30'), duration_min: 30,
        client_name: 'Тест', status: 'scheduled', created_at: t0 + 20.seconds
      )
      tz_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: create(:message, conversation: conversation, sender: conversation.contact, content: 'Свободно?', created_at: t0),
        human_message: create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                        content: 'Сегодня в 10:00 свободно', created_at: t0 + 30.seconds),
        human_reply: 'Сегодня в 10:00 свободно', shadow_reply: 'Сегодня в 10:00 уже занято.',
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [], 'facts' => [], 'has_live_schedule_integration' => true },
        comparison: { 'source' => 'background_draft', 'draft_generated_at' => (t0 + 40.seconds).iso8601 }
      )
      expect(Captain::ShadowTraining::SlotRaceGuard.mitigate(crit, slot_race: true, run: tz_run, appointments: [appt15])).to include(
        'verdict' => 'discrepancy', 'severity' => 'critical'
      )

      no_access_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: create(:message, conversation: conversation, sender: conversation.contact, content: 'Свободно?', created_at: t0),
        human_message: create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                        content: 'Сегодня в 15:00 свободно', created_at: t0 + 30.seconds),
        human_reply: 'Сегодня в 15:00 свободно', shadow_reply: 'Сегодня в 15:00 уже занято.',
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [], 'facts' => [], 'has_live_schedule_integration' => false },
        comparison: { 'source' => 'background_draft', 'draft_generated_at' => (t0 + 40.seconds).iso8601 }
      )
      expect(Captain::ShadowTraining::SlotRaceGuard.mitigate(crit, slot_race: true, run: no_access_run, appointments: [appt15])).to include(
        'verdict' => 'discrepancy', 'severity' => 'critical'
      )
    end

    it 'does not excuse AM/PM mismatch or timeless whole-day unavailability with a morning appointment' do
      crit = { 'verdict' => 'discrepancy', 'category' => 'availability', 'severity' => 'critical', 'explanation' => 'Расхождение' }
      almaty = ActiveSupport::TimeZone['Asia/Almaty']
      t0 = almaty.parse('2026-12-10 09:00')
      res = Scheduling::Resource.create!(account: account, name: 'Dr. Almaty', specialty: 'Терапевт', active: true, timezone: 'Asia/Almaty')
      appt10 = Scheduling::Appointment.create!(
        account: account, resource: res, conversation: conversation, contact: conversation.contact,
        starts_at: almaty.parse('2026-12-10 10:00'), ends_at: almaty.parse('2026-12-10 10:30'), duration_min: 30,
        client_name: 'Тест', status: 'scheduled', created_at: t0 + 20.seconds
      )
      [
        ['Можно на 10:00?', 'Есть время в 14:00.', 'Сегодня нет свободных окон. Позвоните в 10:00.'],
        ['Can I book 10:00 PM?', '10:00 PM is available.', 'Available slots: 11:30 PM.'],
        ['Свободно?', 'Есть время.', 'Today 10:00 PM is already booked.']
      ].each do |inbound_text, human_text, ai_reply|
        run_case = Captain::ShadowTraining::Run.create!(
          account: account, conversation: conversation, user: user, assistant: assistant,
          inbound_message: create(:message, conversation: conversation, sender: conversation.contact, content: inbound_text, created_at: t0),
          human_message: create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                          content: human_text, created_at: t0 + 30.seconds),
          human_reply: human_text, shadow_reply: ai_reply,
          snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [], 'facts' => [], 'has_live_schedule_integration' => true },
          comparison: { 'source' => 'background_draft', 'draft_generated_at' => (t0 + 40.seconds).iso8601 }
        )
        expect(Captain::ShadowTraining::SlotRaceGuard.mitigate(crit, slot_race: true, run: run_case, appointments: [appt10])).to include(
          'verdict' => 'discrepancy', 'severity' => 'critical'
        )
      end
    end

    it 'redacts PII before bounding aggregated replies exceeding 32000 chars and keeps both early and late facts' do
      t0 = 5.minutes.ago
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Подскажите', created_at: t0)
      anchor = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                content: 'Здравствуйте!', created_at: t0 + 5.seconds)
      create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                       content: 'Ранняя цена 18 500 тг.', created_at: t0 + 15.seconds)
      boundary_body = "#{'А' * 15_949} ИИН 920514350128 #{'В' * 4_000} ИИН 850312404419 #{'Б' * 15_976} Финальный факт."
      create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                       content: boundary_body, created_at: t0 + 25.seconds)

      run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: anchor, human_reply: anchor.content,
        shadow_reply: 'Цена 18 500 тг.', status: 'queued',
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )
      allow(Captain::ShadowTraining::Decider).to receive(:compare).and_return(
        'verdict' => 'equivalent', 'category' => 'equivalent', 'severity' => 'normal', 'explanation' => 'ok',
        'discrepancies' => [], 'faq_candidates' => []
      )

      Captain::ShadowTraining::RunJob.perform_now(run.id)
      saved = run.reload.human_reply
      expect(saved.length).to eq(32_000)
      expect(saved).to include('Ранняя цена 18 500 тг.', 'Финальный факт.')
      expect(saved).not_to match(/9205|0128|8503|4419/)
    end

    it 'mitigates dotted 10.00 and 10.05 slot races without mis-parsing dates or merging sentences across periods' do
      almaty = ActiveSupport::TimeZone['Asia/Almaty']
      t0 = almaty.parse('2026-12-10 09:00')
      res = Scheduling::Resource.create!(account: account, name: 'Dr. Dot', specialty: 'Терапевт', active: true, timezone: 'Asia/Almaty')
      appt10 = Scheduling::Appointment.create!(
        account: account, resource: res, conversation: conversation, contact: conversation.contact,
        starts_at: almaty.parse('2026-12-10 10:00'), ends_at: almaty.parse('2026-12-10 10:30'), duration_min: 30,
        client_name: 'Тест', status: 'scheduled', created_at: t0 + 20.seconds
      )
      appt1005 = Scheduling::Appointment.create!(
        account: account, resource: res, conversation: conversation, contact: conversation.contact,
        starts_at: almaty.parse('2026-12-10 10:05'), ends_at: almaty.parse('2026-12-10 10:35'), duration_min: 30,
        client_name: 'Тест', status: 'scheduled', created_at: t0 + 20.seconds
      )
      dot_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: create(:message, conversation: conversation, sender: conversation.contact, content: 'Запишите на 10.00', created_at: t0),
        human_message: create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                        content: 'Записала на 10.00', created_at: t0 + 30.seconds),
        human_reply: 'Записала на 10.00', shadow_reply: 'На 10.00 уже нет свободного времени.',
        snapshot: { 'mode' => Captain::ShadowTraining::Snapshot::MODE, 'history' => [],
                    'limitations' => ['no_availability_snapshot'], 'facts' => [], 'has_live_schedule_integration' => true },
        comparison: { 'source' => 'local_judge', 'draft_generated_at' => (t0 + 40.seconds).iso8601 }
      )
      base = { 'verdict' => 'discrepancy', 'category' => 'availability', 'severity' => 'normal' }
      expect(Captain::ShadowTraining::SlotRaceGuard.mitigate(base.merge('explanation' => 'Нет слота 10.00'),
                                                             slot_race: true, run: dot_run, appointments: [appt10])).to include(
                                                               'verdict' => 'uncertain', 'slot_race_mitigated' => true
                                                             )
      dot_run.update!(shadow_reply: 'Нет свободного времени на 10.05.')
      expect(Captain::ShadowTraining::SlotRaceGuard.mitigate(base.merge('explanation' => 'Нет слота 10.05'),
                                                             slot_race: true, run: dot_run, appointments: [appt1005])).to include(
                                                               'verdict' => 'uncertain', 'slot_race_mitigated' => true
                                                             )
      dot_run.update!(shadow_reply: 'Есть свободное время на 10:00. На 11:00 слотов нет.')
      expect(Captain::ShadowTraining::SlotRaceGuard.mitigate(base.merge('explanation' => 'ИИ предложил 10:00 и сообщил что на 11:00 слотов нет.'),
                                                             slot_race: true, run: dot_run, appointments: [appt10])).to include(
                                                               'verdict' => 'discrepancy'
                                                             )
    end

    it 'blocks saving aggregated follow-ups if consent is revoked mid-aggregation' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Цена?', created_at: 5.minutes.ago)
      anchor = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                content: 'Здравствуйте', created_at: 4.minutes.ago)
      create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                       content: 'Цена 12 000 тг', created_at: 3.minutes.ago)
      revoked_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: anchor, human_reply: anchor.content,
        shadow_reply: 'Цена 12 000 тг', status: 'queued',
        snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [], 'facts' => [] },
        comparison: { 'source' => 'background_draft' }
      )
      checks = 0
      allow(Captain::ShadowTraining::Eligibility).to receive(:ensure_run!).with(revoked_run) do
        checks += 1
        raise Captain::ShadowTraining::Eligibility::Revoked, 'revoked' if checks >= 2
      end

      Captain::ShadowTraining::RunJob.perform_now(revoked_run.id)
      expect(revoked_run.reload).to have_attributes(status: 'skipped', error_code: 'no_longer_eligible', human_reply: 'Здравствуйте')
    end
  end
end
