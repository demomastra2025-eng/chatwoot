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

  def draft_payload(inbound:, id:, text:, finished_at: nil)
    {
      'id' => id, 'status' => 'draft', 'account_id' => account.id,
      'conversation_id' => conversation.id, 'based_on_message_id' => inbound.id,
      'last_message_id' => inbound.id, 'history_cutoff' => true,
      'finished_at' => finished_at,
      'result' => { 'message' => text, 'agent' => { 'id' => assistant.id } }
    }.compact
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
        'Сәлеметсіз бе! Сіз «Интермедикал» орталығына хабарластыңыз. Бүгін 15:00-де бос уақыт бар.',
        'Благодарим за обращение в клинику Sezim! К сожалению, детский ЛОР в отпуске до понедельника. Чем мы можем вам помочь?',
        'Спасибо, что обратились в ЛОР-центр «Сезiм». Направление не требуется, возьмите с собой удостоверение личности. Чем могу помочь?',
        'На сегодня записи нет, все слоты заняты.',
        'Благодарим за обращение в клинику Sezim! На сегодня записи нет, все слоты заняты. Чем мы можем вам помочь?',
        'Қош келдіңіз! Бізде балалар неврологы жоқ.',
        'Қош келдіңіз! 15:00-ге келе аласыз.'
      ].each do |factual|
        expect(prefilter.auto_greeting_reply?(factual)).to be(false), "Expected NOT auto_greeting_reply? for: #{factual.inspect}"
      end
    end

    it 'never swallows comma/dash clauses or follow-up factual sentences after welcome/boilerplate clauses' do
      prefilter = Captain::ShadowTraining::Prefilter

      [
        'Благодарим за обращение в клинику Sezim, сегодня педиатр не ведёт приём! Подскажите, чем я могу вам помочь?',
        'Спасибо за обращение в клинику Sezim, анализы готовятся 3 дня. Подскажите, чем я могу вам помочь?',
        'Благодарим за обращение в клинику Sezim, филиал на Достык закрыт. Чем могу помочь?',
        'Добро пожаловать в клинику Sezim, врач будет только завтра. Напишите ваш вопрос.',
        'Благодарим за обращение в клинику Sezim! Адрес: ул. Абая 10. Приём только по предварительной записи в регистратуре.',
        'Спасибо, что обратились в клинику Sezim! График работы: Пн-Пт 09:00-18:00. По выходным детский врач не работает.',
        'Здравствуйте! Добро пожаловать в клинику Sezim! Наш сайт: sezim.kz. Педиатр принимает только по средам.',
        "Благодарим за обращение в клинику Sezim!\n📍 Адрес: ул. Абая 10. Приём только по предварительной записи в регистратуре.",
        "Спасибо, что обратились в клинику Sezim!\n🕒 График работы: Пн-Пт 09:00-18:00. По выходным детский врач не работает.",
        "Здравствуйте! Добро пожаловать в клинику Sezim!\n🌐 Наш сайт: sezim.kz. Педиатр принимает только по средам."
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
      draft_record = draft_payload(inbound: inbound, id: 'draft-greeting-advance', text: 'Приём ЛОРа стоит 12 000 тг.')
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

    it 'replaces a queued bare-greeting run after the aggregation window and preserves draft_generated_at when Redis draft expired' do
      t0 = 10.minutes.ago
      finished_at = (t0 + 5.seconds).utc.iso8601(3)
      inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                 content: 'Сколько стоит приём ЛОРа?', created_at: t0)
      draft_record = draft_payload(
        inbound: inbound, id: 'draft-queued-advance', text: 'Приём ЛОРа стоит 12 000 тг.', finished_at: finished_at
      )
      allow(Captain::ReplySuggestion::RequestStore).to receive(:latest_id).and_return(draft_record['id'])
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with(draft_record['id']).and_return(draft_record)

      greeting = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                  content: 'Здравствуйте', created_at: t0 + 10.seconds)
      queued_run = Captain::ShadowTraining::CaptureService.call(greeting)
      expect(queued_run.status).to eq('queued')
      expect(queued_run.comparison['draft_generated_at']).to eq(finished_at)

      allow(Captain::ReplySuggestion::RequestStore).to receive(:latest_id).and_return(nil)
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).and_return(nil)
      allow(Captain::ReplySuggestion::BackgroundDraft).to receive(:read).and_return(nil)

      real_reply = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                    content: 'Приём ЛОРа стоит 12 000 тг.', created_at: t0 + 5.minutes)
      replaced_run = Captain::ShadowTraining::CaptureService.call(real_reply)
      expect(replaced_run).to be_persisted.and have_attributes(
        status: 'queued', human_reply: 'Приём ЛОРа стоит 12 000 тг.', shadow_reply: 'Приём ЛОРа стоит 12 000 тг.'
      )
      expect(replaced_run.comparison).to include('source' => 'background_draft', 'draft_generated_at' => finished_at)
      expect(Captain::ShadowTraining::Run.exists?(queued_run.id)).to be(false)
    end

    it 'advances ForcedCapture past a bare greeting to the substantive human reply' do
      t0 = 10.minutes.ago
      inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                 content: 'Сколько стоит приём ЛОРа?', created_at: t0)
      create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                       content: 'Здравствуйте', created_at: t0 + 15.seconds)
      substantive = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                     content: 'Приём ЛОРа стоит 12 000 тг.', created_at: t0 + 4.minutes)

      forced = Captain::ShadowTraining::ForcedCapture.new(conversation, 'thumbs_down', nil)
      expect(forced.send(:first_human_after, inbound)).to eq(substantive)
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

    def build_compare_run(facts:, faq: [], limitations: ['after_reply_facts'], **overrides)
      turns = [
        { 'role' => 'user', 'content' => 'Здравствуйте, хочу к ЛОРу' },
        { 'role' => 'assistant', 'content' => 'У нас принимает ЛОР Иванов.' },
        { 'role' => 'user', 'content' => inbound.content }
      ]
      snapshot = {
        'mode' => 'canonical_prompt_without_tools', 'limitations' => limitations,
        'history' => turns, 'facts' => facts,
        'agent_contexts' => { assistant.id.to_s => { 'system_prompt' => 'Prompt', 'faq' => faq } }
      }
      Captain::ShadowTraining::Run.create!({
        account: account, conversation: conversation, user: user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: 'Повторный приём ЛОРа стоит 12 000 тг.',
        comparison: { 'source' => 'background_draft' }, snapshot: snapshot
      }.merge(overrides))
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
      allow(Llm::TaskModelTier).to receive(:fast_zdr_chat_model)
        .with(feature: :council_edit, account: account, respect_explicit_slot: false)
        .and_return('google/gemini-2.5-flash-lite')
      allow(Llm::TaskModelTier).to receive(:routine_thinking_options).and_return({ effort: 'none' })
      captured_chat_kwargs = nil
      allow(Llm::Runtime).to receive(:chat) do |**kwargs|
        captured_chat_kwargs = kwargs
        instance_double(
          RubyLLM::Message,
          content: { 'explanation' => 'ИИ назвал 12 000 тг вместо 9 000 тг за повторный приём, клиент 900101300123.' }
        )
      end

      result = Captain::ShadowTraining::Decider.compare(run)

      expect(captured_state[:history].size).to eq(3)
      expect(JSON.generate(captured_state[:facts]).length).to be_between(1, Captain::ShadowTraining::CompareContext::MAX_FACTS_CHARS)
      expect(captured_state[:facts].map { |f| f['ref'] }).to include('service:1', 'price:3', 'faq:5')
      expect(captured_state.to_json).not_to include('900101300123')
      expect(captured_chat_kwargs).to include(feature: :council_edit, model: 'google/gemini-2.5-flash-lite', max_tokens: 300)
      expect(result).to include('verdict' => 'discrepancy', 'category' => 'price')
      expect(result['explanation']).to include('12 000 тг', '9 000 тг')
      expect(result['explanation']).not_to include('900101300123')
      expect(result['discrepancies'].first['description']).to eq(result['explanation'])
    end

    it 'strips zero unpriced amounts from service and price facts in CompareContext.build_state' do
      facts = [
        { 'ref' => 'service:1', 'data' => { 'name' => 'Осмотр ЛОРа', 'base_price' => 0 } },
        { 'ref' => 'price:2', 'data' => { 'service_id' => 1, 'price' => 0 } },
        { 'ref' => 'service:3', 'data' => { 'name' => 'Промывание', 'base_price' => 7000 } }
      ]
      run = build_compare_run(facts: facts)

      state = Captain::ShadowTraining::DataScope.with(run) do
        Captain::ShadowTraining::CompareContext.build_state(run, slot_race: false)
      end

      by_ref = state[:facts].index_by { |f| f['ref'] }
      expect(by_ref['service:1']).not_to have_key('base_price')
      expect(by_ref['price:2']).not_to have_key('price')
      expect(by_ref['service:3']['base_price']).to eq(7000)
    end

    it 'sanitizes live IIN/PII tokens via DataScope.reply_text, preserves public doctor name, and trims dangling brackets', :aggregate_failures do
      Scheduling::Resource.create!(account: account, name: 'Иванов Иван', specialty: 'ЛОР', active: true)
      run = build_compare_run(facts: [])
      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'price'))
      allow(Llm::TaskModelTier).to receive(:fast_zdr_chat_model).and_return('google/gemini-2.5-flash-lite')
      allow(Llm::TaskModelTier).to receive(:routine_thinking_options).and_return({ effort: 'none' })
      filler = "#{'деталь ' * 24}[REDACTED_IIN]"
      raw_explanation = "Врач Иванов Иван назвал 9 000 тг для [PII_NAME_DEADBEEF], ИИН [IIN_TOKEN_ABCD123456]. #{filler}"
      allow(Llm::Runtime).to receive(:chat).and_return(
        instance_double(RubyLLM::Message, content: { 'explanation' => raw_explanation })
      )

      result = Captain::ShadowTraining::Decider.compare(run)

      expect(result['explanation']).to include('Иванов Иван', '[СКРЫТО]', Scheduling::IinValidator::REDACTED_PLACEHOLDER)
      expect(result['explanation']).not_to include('[IIN_TOKEN_', '[PII_')
      expect(result['explanation']).not_to match(/\[[^\]]*\z/)
      expect(result['explanation'].length).to be <= Captain::ShadowTraining::CompareContext::MAX_EXPLANATION_CHARS
    end

    it 'skips CompareContext.explain on equivalent verdicts and on SlotRaceGuard-mitigated runs', :aggregate_failures do
      equivalent_run = build_compare_run(facts: [])
      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'equivalent'))
      expect(Captain::ShadowTraining::CompareContext).not_to receive(:explain)

      equivalent_result = Captain::ShadowTraining::Decider.compare(equivalent_run)
      expect(equivalent_result).to include(
        'verdict' => 'equivalent',
        'explanation' => Captain::ShadowTraining::SlotRaceGuard::EQUIVALENT_EXPLANATION
      )

      slot_inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                      content: 'Есть свободное время сегодня к ЛОРу?')
      mitigated_run = build_compare_run(
        facts: [], limitations: ['no_availability_snapshot'],
        inbound_message: slot_inbound,
        human_reply: 'Сегодня есть окно в 16:30.',
        shadow_reply: 'Уточню свободное время у администратора и вернусь к вам.'
      )
      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'availability'))

      mitigated_result = Captain::ShadowTraining::Decider.compare(mitigated_run)
      expect(mitigated_result).to include(
        'verdict' => 'uncertain',
        'no_schedule_access_mitigated' => true,
        'explanation' => Captain::ShadowTraining::SlotRaceGuard::NO_SCHEDULE_ACCESS_EXPLANATION
      )
    end

    it 'falls back cleanly to DEFAULT_EXPLANATION when explanation chat call fails on a non-equivalent verdict' do
      run = build_compare_run(facts: [])
      allow(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'price'))
      allow(Llm::TaskModelTier).to receive(:fast_zdr_chat_model).and_return('google/gemini-2.5-flash-lite')
      allow(Llm::Runtime).to receive(:chat).and_raise(StandardError, 'timeout')

      result = Captain::ShadowTraining::Decider.compare(run)

      expect(result['verdict']).to eq('discrepancy')
      expect(result['explanation']).to eq(Captain::ShadowTraining::SlotRaceGuard::DEFAULT_EXPLANATION)
    end
  end

  describe 'FIX C: Tool-less shadow_capture availability skip on clinics with live schedule integration' do
    def build_live_schedule_run(inbound:, human:, source: 'shadow_capture', shadow_reply: nil, run_user: user)
      Captain::ShadowTraining::Run.create!(
        account: account, conversation: conversation, user: run_user, assistant: assistant,
        inbound_message: inbound, human_message: human, human_reply: human.content,
        shadow_reply: shadow_reply, status: 'queued',
        comparison: { 'source' => source },
        snapshot: {
          'mode' => Captain::ShadowTraining::Snapshot::MODE,
          'limitations' => ['no_availability_snapshot'],
          'has_live_schedule_integration' => true,
          'history' => [{ 'role' => 'user', 'content' => inbound.content }],
          'facts' => [],
          'agent_contexts' => { assistant.id.to_s => { 'system_prompt' => 'Prompt', 'faq' => [] } }
        }
      )
    end

    it 'distinguishes live slot availability requests from price, static hours, past visits, address, rules, and specialist queries' do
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
        'Завтра с 09:00 работаете?',
        'Вчера в 15:00 был на приёме у врача, забыл спросить про диету',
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
      run = build_live_schedule_run(inbound: inbound, human: human)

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
      price_run = build_live_schedule_run(inbound: price_inbound, human: price_human)

      expect(Captain::ShadowTraining::SlotRaceGuard.tool_less_live_schedule_skip?(price_run)).to be(false)

      slot_inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                      content: 'Есть свободное время сегодня к ЛОРу?')
      slot_human = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                    content: 'Сегодня есть окно в 16:30.')
      draft_run = build_live_schedule_run(
        inbound: slot_inbound, human: slot_human, source: 'background_draft', shadow_reply: 'Сегодня доступно окно в 16:30.'
      )

      expect(Captain::ShadowTraining::SlotRaceGuard.tool_less_live_schedule_skip?(draft_run)).to be(false)
    end

    it 'adopts assignee RequestStore draft in RunJob before live-schedule skip check' do
      other_operator = create(:user, account: account)
      inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                 content: 'Есть свободные окна сегодня к ЛОРу?',
                                 shadow_training_prefetch_request_id: 'expired-prefetch-1')
      human = create(:message, conversation: conversation, sender: other_operator, message_type: :outgoing,
                               content: 'Сегодня есть окно в 16:30.')
      run = build_live_schedule_run(inbound: inbound, human: human, run_user: other_operator)
      assignee_draft = draft_payload(inbound: inbound, id: 'assignee-job-draft-1', text: 'Сегодня доступно окно в 16:30.')

      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('expired-prefetch-1').and_return(nil)
      allow(Captain::ReplySuggestion::RequestStore).to receive(:latest_id).with(account.id, other_operator.id, conversation.id).and_return(nil)
      allow(Captain::ReplySuggestion::BackgroundDraft).to receive(:read).with(conversation, other_operator.id).and_return(nil)
      allow(Captain::ReplySuggestion::RequestStore).to receive(:latest_id)
        .with(account.id, user.id, conversation.id).and_return('assignee-job-draft-1')
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('assignee-job-draft-1').and_return(assignee_draft)
      allow(Captain::ShadowTraining::Decider).to receive(:substantive?).and_return(true)
      allow(Captain::ShadowTraining::Decider).to receive(:compare).and_return(
        { 'verdict' => 'equivalent', 'category' => 'equivalent', 'severity' => 'normal',
          'explanation' => Captain::ShadowTraining::SlotRaceGuard::EQUIVALENT_EXPLANATION,
          'discrepancies' => [], 'faq_candidates' => [] }
      )

      Captain::ShadowTraining::RunJob.perform_now(run.id)

      expect(run.reload).to have_attributes(status: 'completed', shadow_reply: 'Сегодня доступно окно в 16:30.')
      expect(run.comparison['source']).to eq('background_draft')
    end

    it 'uses 18-hour shadow storage TTLs and adopts assignee RequestStore draft when another operator replies' do
      expect(Captain::ReplySuggestion::BackgroundDraft::SHADOW_STORAGE_TTL).to eq(18.hours)
      expect(Captain::ReplySuggestion::RequestStore::SHADOW_PREFETCH_TTL).to eq(18.hours.to_i)

      other_operator = create(:user, account: account)
      inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                 content: 'Есть свободные окна сегодня?')
      reply = create(:message, conversation: conversation, sender: other_operator, message_type: :outgoing,
                               content: 'Есть окно в 16:30.')
      assignee_draft = draft_payload(inbound: inbound, id: 'assignee-req-1', text: 'Сегодня доступно 16:30.')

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
