# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::ShadowTraining do # rubocop:disable RSpec/SpecFilePathFormat
  let(:account) do
    create(:account, shadow_training_settings: { mode: 'custom', percentage: 100 })
  end
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:user) { create(:user, account: account) }
  let(:conversation) { create(:conversation, account: account, assignee: user) }

  before do
    allow(Captain::ShadowTraining::Eligibility).to receive(:allowed?).and_return(true)
  end

  describe 'FIX A: Prefilter welcome templates and bare greeting advance' do
    it 'skips clinic WhatsApp/2GIS welcome templates and pure greeting+help openers without false-skipping factual answers' do
      prefilter = Captain::ShadowTraining::Prefilter

      [
        "🩺 Здравствуйте! Спасибо, что обратились в ЛОР-центр «Сезiм»\n📍 Адрес: ул. Абая 10\n🕒 График работы: 09:00-18:00",
        'Сәлеметсіз бе! Сіз «Интермедикал» медициналық орталығына хабарластыңыз. Біз сізге жақын арада жауап береміз.',
        'Сәлеметсіз бе! Сіз «Интермедикал» медициналық орталығына хабарластыңыз. Операторымыз жақын арада жауап береді.',
        'Сәлеметсіз бе! Сіз «Интермедикал» медициналық орталығына хабарластыңыз. Сұрағыңызды жазыңыз.',
        'Здравствуйте! Как я могу вам помочь?',
        'Сәлеметсіз бе! Сізге қалай көмектесе аламын?'
      ].each do |template|
        expect(prefilter.auto_greeting_reply?(template)).to be(true), "Expected auto_greeting_reply? for: #{template.inspect}"
      end

      [
        'Здравствуйте! Спасибо, что обратились в ЛОР-центр «Сезiм». Приём ЛОРа стоит 12 000 тг.',
        'Здравствуйте! Чем могу вам помочь? Консультация терапевта 10 000 тг, приходите натощак.',
        'Сәлеметсіз бе! Сіз «Интермедикал» орталығына хабарластыңыз. Бүгін 15:00-де бос уақыт бар.'
      ].each do |factual|
        expect(prefilter.auto_greeting_reply?(factual)).to be(false), "Expected NOT auto_greeting_reply? for: #{factual.inspect}"
      end
    end

    it 'classifies bare greetings and short acks while preserving factual short replies' do
      prefilter = Captain::ShadowTraining::Prefilter

      ['Здравствуйте', 'Салеметсизбе', 'хорошо', 'билемн', 'Доброе! хорошо', "Доброе!\nхорошо"].each do |text|
        expect(prefilter.short_non_substantive_human_reply?(text)).to be(true), "Expected short ack for: #{text.inspect}"
      end

      ['Нет', 'Жоқ', 'Да', '12 000 тг', 'Завтра в 14:00', 'Какой врач нужен?'].each do |text|
        expect(prefilter.short_non_substantive_human_reply?(text)).to be(false), "Expected factual reply for: #{text.inspect}"
      end
    end

    it 'skips lone bare greeting after aggregation and lets a subsequent real operator reply replace it preserving draft' do
      t0 = 10.minutes.ago
      inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                 content: 'Сколько стоит приём ЛОРа?', created_at: t0)
      draft_record = {
        'id' => 'draft-greeting-advance',
        'status' => 'draft',
        'account_id' => account.id,
        'conversation_id' => conversation.id,
        'based_on_message_id' => inbound.id,
        'last_message_id' => inbound.id,
        'history_cutoff' => true,
        'result' => { 'message' => 'Приём ЛОРа стоит 12 000 тг.', 'agent' => { 'id' => assistant.id } }
      }
      allow(Captain::ReplySuggestion::RequestStore).to receive(:latest_id).and_return(draft_record['id'])
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with(draft_record['id']).and_return(draft_record)

      greeting = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                  content: 'Здравствуйте', created_at: t0 + 10.seconds)
      first_run = Captain::ShadowTraining::CaptureService.call(greeting)
      expect(first_run).to be_persisted
      expect(first_run.shadow_reply).to eq('Приём ЛОРа стоит 12 000 тг.')

      Captain::ShadowTraining::RunJob.perform_now(first_run.id)
      expect(first_run.reload).to have_attributes(status: 'skipped', error_code: 'short_non_substantive_human_reply')

      # Draft expired from Redis before the operator sends the actual answer 5 minutes later
      allow(Captain::ReplySuggestion::RequestStore).to receive(:latest_id).and_return(nil)
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).and_return(nil)
      allow(Captain::ReplySuggestion::BackgroundDraft).to receive(:read).and_return(nil)

      real_reply = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                    content: 'Приём ЛОРа 12 000 тг.', created_at: t0 + 5.minutes)
      replaced_run = Captain::ShadowTraining::CaptureService.call(real_reply)
      expect(replaced_run).to be_persisted.and have_attributes(
        status: 'queued', human_reply: 'Приём ЛОРа 12 000 тг.', shadow_reply: 'Приём ЛОРа стоит 12 000 тг.'
      )
      expect(replaced_run.id).not_to eq(first_run.id)
      expect(replaced_run.comparison['source']).to eq('background_draft')
    end
  end

  describe 'FIX B: Decider.compare context, redacted facts, and 1-line Russian explanation' do
    let(:inbound) do
      create(:message, conversation: conversation, sender: conversation.contact,
                       content: 'А сколько стоит повторный приём у Иванова? Мой ИИН 900101300123')
    end
    let(:human) do
      create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                       content: 'Повторный приём ЛОРа Иванова стоит 9 000 тг.')
    end

    def build_compare_run(facts:, faq: [])
      turns = [
        { 'role' => 'user', 'content' => 'Здравствуйте, хочу к ЛОРу' },
        { 'role' => 'assistant', 'content' => 'У нас принимает ЛОР Иванов.' },
        { 'role' => 'user', 'content' => inbound.content }
      ]
      snapshot = {
        'mode' => 'canonical_prompt_without_tools', 'limitations' => ['after_reply_facts'],
        'history' => turns, 'facts' => facts,
        'agent_contexts' => { assistant.id.to_s => { 'system_prompt' => 'Prompt', 'faq' => faq } }
      }
      Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: 'Повторный приём ЛОРа стоит 12 000 тг.',
        comparison: { 'source' => 'background_draft' }, snapshot: snapshot
      )
    end

    it 'passes bounded redacted facts and multi-turn history and returns a redacted 1-line Russian explanation', :aggregate_failures do
      many_facts = [
        { 'ref' => 'service:1', 'data' => { 'name' => 'Повторный приём ЛОРа', 'base_price' => 9000 } },
        { 'ref' => 'resource:2', 'data' => { 'name' => 'Иванов И.И.', 'specialty' => 'ЛОР' } },
        { 'ref' => 'price:3', 'data' => { 'service_id' => 1, 'resource_id' => 2, 'price' => 9000 } }
      ] + (10..80).map do |idx|
        { 'ref' => "service:#{idx}", 'data' => { 'name' => "Сторонняя услуга #{idx} " + ('описание ' * 15), 'base_price' => 5000 } }
      end
      faq = [{ 'ref' => 'faq:5', 'data' => { 'question' => 'Сколько стоит повторный приём?', 'answer' => 'Повторный приём ЛОРа — 9 000 тг.' } }]
      run = build_compare_run(facts: many_facts, faq: faq)

      captured_state = nil
      allow(Llm::DecisionChain).to receive(:decide) do |**kwargs|
        captured_state = kwargs.dig(:question, :state)
        Llm::DecisionChain::Result.new(choice: 'price')
      end
      allow(Llm::TaskModelTier).to receive(:fast_zdr_chat_model).and_return('google/gemini-2.5-flash-lite')
      allow(Llm::TaskModelTier).to receive(:routine_thinking_options).and_return({ effort: 'none' })
      allow(Llm::Runtime).to receive(:chat).and_return(
        instance_double(
          RubyLLM::Message,
          content: { 'explanation' => 'ИИ назвал 12 000 тг вместо 9 000 тг за повторный приём, клиент 900101300123.' }
        )
      )

      result = Captain::ShadowTraining::Decider.compare(run)

      expect(captured_state[:history].size).to eq(3)
      expect(JSON.generate(captured_state[:facts]).length).to be_between(1, Captain::ShadowTraining::CompareContext::MAX_FACTS_CHARS)
      expect(captured_state[:facts].map { |f| f['ref'] }).to include('service:1', 'price:3', 'faq:5')
      expect(captured_state.to_json).not_to include('900101300123')
      expect(result).to include('verdict' => 'discrepancy', 'category' => 'price')
      expect(result['explanation']).to include('12 000 тг', '9 000 тг')
      expect(result['explanation']).not_to include('900101300123')
      expect(result['discrepancies'].first['description']).to eq(result['explanation'])
    end

    it 'falls back cleanly to category-appropriate default explanation when explanation chat call fails' do
      run = build_compare_run(facts: [])
      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'equivalent'))
      allow(Llm::TaskModelTier).to receive(:fast_zdr_chat_model).and_return('google/gemini-2.5-flash-lite')
      allow(Llm::Runtime).to receive(:chat).and_raise(StandardError, 'timeout')

      result = Captain::ShadowTraining::Decider.compare(run)

      expect(result['verdict']).to eq('equivalent')
      expect(result['explanation']).to eq(Captain::ShadowTraining::SlotRaceGuard::EQUIVALENT_EXPLANATION)
    end
  end

  describe 'FIX C: Tool-less shadow_capture availability skip on clinics with live schedule integration' do
    it 'distinguishes live slot availability requests from price, static hours, address, rules, and specialist queries' do
      guard = Captain::ShadowTraining::SlotRaceGuard

      [
        'Есть свободные окна сегодня к ЛОРу?',
        'Запишите меня на завтра на 15:00',
        'Можно сегодня попасть к врачу?',
        'Бүгінге бос уақыт бар ма?'
      ].each do |slot_query|
        expect(guard.live_slot_availability_request?(slot_query)).to be(true), "Expected live slot request for: #{slot_query.inspect}"
      end

      [
        'Сколько стоит приём ЛОРа?',
        'До скольки вы сегодня работаете?',
        'Подскажите ваш адрес',
        'Нужно ли сдавать анализ натощак?',
        'У вас принимает детский ЛОР?',
        'Как к вам записаться?'
      ].each do |non_slot_query|
        expect(guard.live_slot_availability_request?(non_slot_query)).to be(false), "Expected non-slot query for: #{non_slot_query.inspect}"
      end
    end

    it 'skips tool-less shadow_capture availability runs on live-schedule clinics before burning Generator or Judge calls' do
      inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                 content: 'Есть свободное время сегодня к ЛОРу?')
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                               content: 'Сегодня есть окно в 16:30.')
      run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: nil, status: 'queued',
        comparison: { 'source' => 'shadow_capture' },
        snapshot: {
          'mode' => Captain::ShadowTraining::Snapshot::MODE,
          'limitations' => ['no_availability_snapshot'],
          'has_live_schedule_integration' => true,
          'history' => [{ 'role' => 'user', 'content' => inbound.content }],
          'facts' => [],
          'agent_contexts' => { assistant.id.to_s => { 'system_prompt' => 'Prompt', 'faq' => [] } }
        }
      )

      expect(Captain::ShadowTraining::Decider).not_to receive(:substantive?)
      expect(Captain::ShadowTraining::Routing).not_to receive(:select)
      expect(Captain::ShadowTraining::Generator).not_to receive(:new)
      expect(Captain::ShadowTraining::Decider).not_to receive(:compare)

      Captain::ShadowTraining::RunJob.perform_now(run.id)

      expect(run.reload).to have_attributes(status: 'skipped', error_code: 'live_schedule_requires_background_draft')
    end

    it 'still evaluates price questions on tool-less shadow_capture and live slot questions on background_draft' do
      price_inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                       content: 'Сколько стоит приём ЛОРа?')
      price_human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                     content: 'Приём ЛОРа стоит 12 000 тг.')
      price_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: price_inbound, human_message: price_human, human_reply: price_human.content,
        shadow_reply: nil, status: 'queued',
        comparison: { 'source' => 'shadow_capture' },
        snapshot: {
          'mode' => Captain::ShadowTraining::Snapshot::MODE,
          'limitations' => ['no_availability_snapshot'],
          'has_live_schedule_integration' => true,
          'history' => [{ 'role' => 'user', 'content' => price_inbound.content }],
          'facts' => [],
          'agent_contexts' => { assistant.id.to_s => { 'system_prompt' => 'Prompt', 'faq' => [] } }
        }
      )

      expect(Captain::ShadowTraining::SlotRaceGuard.tool_less_live_schedule_skip?(price_run)).to be(false)

      slot_inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                      content: 'Есть свободное время сегодня к ЛОРу?')
      slot_human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                    content: 'Сегодня есть окно в 16:30.')
      draft_run = Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: slot_inbound, human_message: slot_human, human_reply: slot_human.content,
        shadow_reply: 'Сегодня доступно окно в 16:30.', status: 'queued',
        comparison: { 'source' => 'background_draft' },
        snapshot: {
          'mode' => Captain::ShadowTraining::Snapshot::MODE,
          'limitations' => ['no_availability_snapshot'],
          'has_live_schedule_integration' => true,
          'history' => [{ 'role' => 'user', 'content' => slot_inbound.content }],
          'facts' => [],
          'agent_contexts' => { assistant.id.to_s => { 'system_prompt' => 'Prompt', 'faq' => [] } }
        }
      )

      expect(Captain::ShadowTraining::SlotRaceGuard.tool_less_live_schedule_skip?(draft_run)).to be(false)
    end

    it 'uses 18-hour shadow storage TTLs and adopts assignee RequestStore draft when another operator replies' do
      expect(Captain::ReplySuggestion::BackgroundDraft::SHADOW_STORAGE_TTL).to eq(18.hours)
      expect(Captain::ReplySuggestion::RequestStore::SHADOW_PREFETCH_TTL).to eq(18.hours.to_i)

      other_operator = create(:user, account: account)
      inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                 content: 'Есть свободные окна сегодня?')
      reply = create(:message, conversation: conversation, sender: other_operator, message_type: :outgoing,
                               content: 'Есть окно в 16:30.')
      assignee_draft = {
        'id' => 'assignee-req-1',
        'status' => 'draft',
        'account_id' => account.id,
        'conversation_id' => conversation.id,
        'based_on_message_id' => inbound.id,
        'last_message_id' => inbound.id,
        'history_cutoff' => true,
        'result' => { 'message' => 'Сегодня доступно 16:30.', 'agent' => { 'id' => assistant.id } }
      }

      allow(Captain::ReplySuggestion::RequestStore).to receive(:latest_id).with(account.id, other_operator.id, conversation.id).and_return(nil)
      allow(Captain::ReplySuggestion::BackgroundDraft).to receive(:read).with(conversation, other_operator.id).and_return(nil)
      allow(Captain::ReplySuggestion::RequestStore).to receive(:latest_id).with(account.id, user.id, conversation.id).and_return('assignee-req-1')
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).and_return(nil)
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('assignee-req-1').and_return(assignee_draft)

      run = Captain::ShadowTraining::CaptureService.call(reply)
      expect(run).to be_persisted
      expect(run.shadow_reply).to eq('Сегодня доступно 16:30.')
      expect(run.comparison['source']).to eq('background_draft')
    end
  end
end
