# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::ShadowTraining::CaptureService do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 100 }) }
  let(:user) { create(:user, account: account) }
  let(:conversation) { create(:conversation, account: account) }
  let!(:assistant) { create(:captain_assistant, account: account) }
  let!(:inbound) { create(:message, conversation: conversation, sender: conversation.contact, content: 'Сколько стоит консультация?') }

  def build_echo(content: 'Консультация стоит 5000 тенге', content_attributes: { external_echo: true }, **attrs)
    conversation.messages.create!(
      {
        account: account,
        inbox: conversation.inbox,
        message_type: :outgoing,
        status: :delivered,
        sender: nil,
        content: content,
        content_attributes: content_attributes
      }.merge(attrs)
    )
  end

  describe 'end-to-end external_echo capture and RunJob execution' do
    it 'captures an external_echo: true reply with user_id nil and completes RunJob end-to-end' do
      echo = build_echo

      run = described_class.call(echo)
      expect(run).to be_persisted
      expect(run).to have_attributes(user_id: nil, user: nil, human_message_id: echo.id, human_reply: echo.content)
      expect(run.comparison).to include('source' => 'shadow_capture')

      allow(Llm::SafetyPolicy).to receive(:check!)
      expect(Llm::Runtime).to receive(:chat).once.with(hash_including(user_id: nil))
                                            .and_return(Struct.new(:content).new({ 'response' => 'Консультация стоит 5000 тенге' }))
      expect(Llm::DecisionChain).to receive(:decide).twice.and_return(
        Llm::DecisionChain::Result.new(choice: 'prepare'),
        Llm::DecisionChain::Result.new(choice: 'equivalent')
      )

      Captain::ShadowTraining::RunJob.perform_now(run.id)
      expect(run.reload).to have_attributes(status: 'completed', user_id: nil)
      expect(run.comparison['verdict']).to eq('equivalent')
    end

    it 'accepts string external_echo: "true" and creates candidates on discrepancy without a user' do
      echo = build_echo(content_attributes: { 'external_echo' => 'true' })

      run = described_class.call(echo)
      expect(run).to be_persisted
      expect(run.user_id).to be_nil

      allow(Llm::SafetyPolicy).to receive(:check!)
      allow(Llm::Runtime).to receive(:chat).and_return(Struct.new(:content).new({ 'response' => 'Консультация стоит 8000 тенге' }))
      allow(Llm::DecisionChain).to receive(:decide).and_return(
        Llm::DecisionChain::Result.new(choice: 'prepare'),
        Llm::DecisionChain::Result.new(choice: 'price')
      )

      Captain::ShadowTraining::RunJob.perform_now(run.id)
      expect(run.reload.status).to eq('completed')
      expect(run.comparison['verdict']).to eq('discrepancy')
      expect(run.candidates.pluck(:kind)).to include('regression')
    end
  end

  describe 'prefetch draft reuse for external_echo replies' do
    it 'guards nil sender_id and reuses a matching inbound prefetch request' do
      inbound.update!(shadow_training_prefetch_request_id: 'prefetch-echo-1')
      echo = build_echo
      record = {
        'id' => 'prefetch-echo-1', 'status' => 'draft',
        'account_id' => account.id, 'conversation_id' => conversation.id,
        'based_on_message_id' => inbound.id, 'last_message_id' => inbound.id,
        'history_cutoff' => true,
        'result' => { 'message' => '5000 тенге', 'agent' => { 'id' => assistant.id } }
      }

      expect(Captain::ReplySuggestion::RequestStore).not_to receive(:latest_id)
      expect(Captain::ReplySuggestion::BackgroundDraft).not_to receive(:read)
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('prefetch-echo-1').and_return(record)

      run = described_class.call(echo)
      expect(run).to be_persisted
      expect(run.user_id).to be_nil
      expect(run.assistant_id).to eq(assistant.id)
      expect(run.shadow_reply).to eq('5000 тенге')
      expect(run.comparison).to include('source' => 'background_draft')
    end

    it 'rejects a prefetch record belonging to a different account or conversation' do
      other_account = create(:account)
      inbound.update!(shadow_training_prefetch_request_id: 'prefetch-foreign')
      echo = build_echo
      foreign_record = {
        'id' => 'prefetch-foreign', 'status' => 'draft',
        'account_id' => other_account.id, 'conversation_id' => conversation.id,
        'based_on_message_id' => inbound.id, 'last_message_id' => inbound.id,
        'history_cutoff' => true,
        'result' => { 'message' => 'Leak', 'agent' => { 'id' => assistant.id } }
      }
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('prefetch-foreign').and_return(foreign_record)

      run = described_class.call(echo)
      expect(run).to be_persisted
      expect(run.shadow_reply).to be_nil
      expect(run.comparison).to include('source' => 'shadow_capture')
    end
  end

  describe 'ForcedCapture with external_echo replies' do
    it 'captures a late thumbs_down forced capture when the operator replied via external_echo' do
      account.update!(shadow_training_settings: { mode: 'custom', percentage: 1 })
      inbound.update!(shadow_training_sampled: false)
      echo = build_echo

      expect(described_class.call(echo)).to be_nil

      Captain::ShadowTraining::ForcedCapture.call(conversation, reason: 'thumbs_down', inbound_message_id: inbound.id)
      run = Captain::ShadowTraining::Run.find_by(inbound_message_id: inbound.id)
      expect(run).to be_present
      expect(run.user_id).to be_nil
      expect(run.human_message_id).to eq(echo.id)
      expect(run.comparison).to include('source' => 'forced_capture', 'capture_reason' => 'thumbs_down')
    end
  end

  describe 'Snapshot multi-turn history with external_echo turns' do
    it 'includes live external_echo turns as assistant history and excludes imported or automated echoes' do
      prior_echo = build_echo(content: 'Добрый день, чем помочь?', created_at: 4.minutes.ago)
      imported_echo = build_echo(content: 'Импортированное сообщение',
                                 content_attributes: { external_echo: true, imported_history: true },
                                 created_at: 3.minutes.ago)
      automated_echo = build_echo(content: 'Автонапоминание',
                                  content_attributes: { external_echo: true, touch_id: 42 },
                                  created_at: 2.minutes.ago)
      follow_up_inbound = create(:message, conversation: conversation, sender: conversation.contact,
                                           content: 'На завтра есть окна?', created_at: 1.minute.ago)

      snapshot = Captain::ShadowTraining::Snapshot.new(follow_up_inbound, [assistant]).call
      history_ids = snapshot.fetch(:history).pluck(:message_id)

      expect(history_ids).to include(prior_echo.id, follow_up_inbound.id)
      expect(history_ids).not_to include(imported_echo.id, automated_echo.id)
      echo_entry = snapshot.fetch(:history).find { |row| row[:message_id] == prior_echo.id }
      expect(echo_entry[:role]).to eq('assistant')
      expect(echo_entry[:content]).to eq('Добрый день, чем помочь?')
    end
  end

  describe 'strict rejection of ineligible messages and spoofed runs' do
    it 'rejects imported history, automated outbound, private, failed, bot, and non-echo senderless replies' do
      cases = [
        build_echo(content_attributes: { external_echo: true, imported_history: true }),
        build_echo(content_attributes: { external_echo: true, touch_id: 7 }),
        build_echo(content_attributes: { external_echo: true, automation_rule_id: 8 }),
        build_echo(content_attributes: { external_echo: true, confirmation_request_id: 9 }),
        build_echo(additional_attributes: { campaign_id: 10 }),
        build_echo(private: true),
        build_echo(status: :failed),
        build_echo(sender: assistant),
        build_echo(content_attributes: {}),
        build_echo(content_attributes: { external_echo: false })
      ]

      cases.each do |message|
        expect(described_class.call(message)).to be_nil
      end

      malformed = build_echo
      malformed.update_column(:sender_id, user.id) # rubocop:disable Rails/SkipsModelValidations
      expect(described_class.call(malformed.reload)).to be_nil
    end

    it 'enforces Run operator_owned? invariants for external_echo and User messages' do
      echo = build_echo
      user_reply = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Ответ агента')
      plain_senderless = build_echo(content_attributes: {})

      invalid_echo_with_user = Captain::ShadowTraining::Run.new(
        account: account, conversation: conversation, user: user,
        inbound_message: inbound, human_message: echo, human_reply: echo.content, snapshot: { 'mode' => 'test' }
      )
      expect(invalid_echo_with_user).not_to be_valid

      invalid_user_without_user_id = Captain::ShadowTraining::Run.new(
        account: account, conversation: conversation, user: nil,
        inbound_message: inbound, human_message: user_reply, human_reply: user_reply.content, snapshot: { 'mode' => 'test' }
      )
      expect(invalid_user_without_user_id).not_to be_valid

      invalid_senderless_without_echo = Captain::ShadowTraining::Run.new(
        account: account, conversation: conversation, user: nil,
        inbound_message: inbound, human_message: plain_senderless, human_reply: plain_senderless.content, snapshot: { 'mode' => 'test' }
      )
      expect(invalid_senderless_without_echo).not_to be_valid
    end
  end

  describe 'ordering and first_reply? semantics across external_echo and User replies' do
    it 'captures only external_echo when it precedes a User reply even if User is processed first' do
      echo = build_echo(content: 'Первый ответ с телефона', created_at: inbound.created_at + 10.seconds)
      user_reply = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                    content: 'Второй ответ из веба', created_at: inbound.created_at + 20.seconds)

      expect(described_class.call(user_reply)).to be_nil

      run = described_class.call(echo)
      expect(run).to be_persisted
      expect(run.human_message_id).to eq(echo.id)
      expect(run.user_id).to be_nil
    end

    it 'captures only User when it precedes an external_echo reply' do
      user_reply = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                    content: 'Первый ответ из веба', created_at: inbound.created_at + 10.seconds)
      echo = build_echo(content: 'Второй ответ с телефона', created_at: inbound.created_at + 20.seconds)

      expect(described_class.call(echo)).to be_nil

      run = described_class.call(user_reply)
      expect(run).to be_persisted
      expect(run.human_message_id).to eq(user_reply.id)
      expect(run.user_id).to eq(user.id)
    end

    it 'ignores intervening automated and bot messages when selecting external_echo as first human reply' do
      create(:message, conversation: conversation, sender: assistant, message_type: :outgoing,
                       source_id: 'delivered-bot-1',
                       content: 'Бот переводит на оператора', created_at: inbound.created_at + 5.seconds)
      build_echo(content: 'Автоуведомление', content_attributes: { external_echo: true, touch_id: 99 },
                 created_at: inbound.created_at + 8.seconds)
      echo = build_echo(content: 'Живой ответ оператора', created_at: inbound.created_at + 15.seconds)

      run = described_class.call(echo)
      expect(run).to be_persisted
      expect(run.human_message_id).to eq(echo.id)
      expect(run.user_id).to be_nil
    end
  end

  describe 'draft_matches? blank-message guard' do
    it 'ignores a background draft whose result message is blank' do
      inbound.update!(shadow_training_prefetch_request_id: 'prefetch-blank-msg')
      echo = build_echo
      blank_record = {
        'id' => 'prefetch-blank-msg', 'status' => 'draft',
        'account_id' => account.id, 'conversation_id' => conversation.id,
        'based_on_message_id' => inbound.id, 'last_message_id' => inbound.id,
        'history_cutoff' => true,
        'result' => { 'message' => '   ', 'agent' => { 'id' => assistant.id } }
      }
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('prefetch-blank-msg').and_return(blank_record)

      run = described_class.call(echo)
      expect(run).to be_persisted
      expect(run.shadow_reply).to be_nil
      expect(run.comparison).to include('source' => 'shadow_capture')
    end
  end

  describe 'SQL and Ruby predicate alignment (P2-1)' do
    it 'rejects uppercase external_echo "TRUE" consistently in Ruby, SQL, Run, and CaptureService' do
      upper_echo = build_echo(content_attributes: { 'external_echo' => 'TRUE' })

      expect(Captain::ShadowTraining::Eligibility.external_echo?(upper_echo)).to be(false)
      expect(Captain::ShadowTraining::Eligibility.human_reply?(upper_echo)).to be(false)
      expect(Captain::ShadowTraining::Eligibility.human_replies_scope(conversation.messages)).not_to include(upper_echo)
      expect(described_class.call(upper_echo)).to be_nil

      invalid_run = Captain::ShadowTraining::Run.new(
        account: account, conversation: conversation, user: nil,
        inbound_message: inbound, human_message: upper_echo, human_reply: upper_echo.content, snapshot: { 'mode' => 'test' }
      )
      expect(invalid_run).not_to be_valid
    end

    it 'excludes imported_history echoes directly inside Eligibility.human_replies_scope' do
      imported_echo = build_echo(content_attributes: { external_echo: true, imported_history: true })
      live_echo = build_echo(content: 'Живой ответ')

      scoped = Captain::ShadowTraining::Eligibility.human_replies_scope(conversation.messages)
      expect(scoped).to include(live_echo)
      expect(scoped).not_to include(imported_echo)
    end
  end

  describe 'OneLink-originated self-echo rejection (P1-1)' do
    it 'rejects in-flight Captain::Assistant, automation, touch, and campaign self-echoes across CaptureService, ForcedCapture, and Snapshot' do
      account.update!(shadow_training_settings: { mode: 'custom', percentage: 100 })
      base_time = inbound.created_at + 10.seconds

      in_flight_cases = [
        create(:message, conversation: conversation, sender: assistant, message_type: :outgoing, source_id: nil,
                         content: 'Имплант стоит от 150 000 тенге.', created_at: base_time),
        create(:message, conversation: conversation, sender: nil, message_type: :outgoing, source_id: nil,
                         content: 'Автоответ по правилу автоматизации', content_attributes: { automation_rule_id: 11 },
                         created_at: base_time + 2.minutes),
        create(:message, conversation: conversation, sender: nil, message_type: :outgoing, source_id: nil,
                         content: 'Напоминание о записи', content_attributes: { touch_id: 22 },
                         created_at: base_time + 4.minutes),
        create(:message, conversation: conversation, sender: nil, message_type: :outgoing, source_id: nil,
                         content: 'Акция месяца', additional_attributes: { campaign_id: 33 },
                         created_at: base_time + 6.minutes)
      ]

      echoes = in_flight_cases.map do |origin|
        build_echo(content: origin.content, created_at: origin.created_at + 1.second)
      end

      echoes.each do |echo|
        expect(Captain::ShadowTraining::Eligibility.onelink_originated_echo?(echo)).to be(true)
        expect(described_class.call(echo)).to be_nil
      end

      Captain::ShadowTraining::ForcedCapture.call(conversation, reason: 'thumbs_down', inbound_message_id: inbound.id)
      expect(Captain::ShadowTraining::Run.find_by(inbound_message_id: inbound.id)).to be_nil

      follow_up = create(:message, conversation: conversation, sender: conversation.contact,
                                   content: 'Уточните пожалуйста', created_at: base_time + 8.minutes)
      history_ids = Captain::ShadowTraining::Snapshot.new(follow_up, [assistant]).call.fetch(:history).pluck(:message_id)
      expect(history_ids).not_to include(*echoes.map(&:id))
    end

    it 'rejects identical-content echoes even after source_id is overwritten (Facebook text+attachment bug)' do
      origin = create(:message, conversation: conversation, sender: assistant, message_type: :outgoing,
                                source_id: 'mid.attachment_overwrote_text',
                                content: 'Вот прайс и фото клиники',
                                created_at: inbound.created_at + 5.seconds)
      echo = build_echo(content: '  Вот прайс и фото клиники  ', created_at: origin.created_at + 2.seconds)

      expect(Captain::ShadowTraining::Eligibility.onelink_originated_echo?(echo)).to be(true)
      expect(described_class.call(echo)).to be_nil

      Captain::ShadowTraining::ForcedCapture.call(conversation, reason: 'handoff', inbound_message_id: inbound.id)
      expect(Captain::ShadowTraining::Run.find_by(inbound_message_id: inbound.id)).to be_nil

      follow_up = create(:message, conversation: conversation, sender: conversation.contact,
                                   content: 'Спасибо', created_at: origin.created_at + 30.seconds)
      history_ids = Captain::ShadowTraining::Snapshot.new(follow_up, [assistant]).call.fetch(:history).pluck(:message_id)
      expect(history_ids).to include(origin.id)
      expect(history_ids).not_to include(echo.id)
    end

    it 'skips a raced echo_of_ai at t+1s and captures the subsequent real human external_echo reply at t+30s' do
      ai_message = create(:message, conversation: conversation, sender: assistant, message_type: :outgoing,
                                    source_id: nil, content: 'Подключаю администратора',
                                    created_at: inbound.created_at + 1.second)
      echo_of_ai = build_echo(content: 'Подключаю администратора', created_at: inbound.created_at + 2.seconds)
      expect(described_class.call(echo_of_ai)).to be_nil

      # Provider HTTP finishes and commits source_id on the original AI message.
      ai_message.update!(source_id: 'ig_mid_ai_1')

      real_human = build_echo(content: 'Здравствуйте, запись на завтра на 14:00 свободна',
                              created_at: inbound.created_at + 30.seconds)
      run = described_class.call(real_human)
      expect(run).to be_persisted
      expect(run.human_message_id).to eq(real_human.id)
      expect(run.user_id).to be_nil

      run.destroy!
      Captain::ShadowTraining::ForcedCapture.call(conversation, reason: 'thumbs_down', inbound_message_id: inbound.id)
      forced_run = Captain::ShadowTraining::Run.find_by(inbound_message_id: inbound.id)
      expect(forced_run).to be_present
      expect(forced_run.human_message_id).to eq(real_human.id)
      expect(forced_run.user_id).to be_nil
    end

    it 'skips a raced echo_of_ai at t+1s and captures a subsequent User reply at t+30s in CaptureService and ForcedCapture' do
      create(:message, conversation: conversation, sender: assistant, message_type: :outgoing,
                       source_id: 'ig_mid_ai_2', content: 'Секунду, уточняю',
                       created_at: inbound.created_at + 1.second)
      echo_of_ai = build_echo(content: 'Секунду, уточняю', created_at: inbound.created_at + 2.seconds)
      expect(described_class.call(echo_of_ai)).to be_nil

      user_reply = create(:message, conversation: conversation, sender: user, message_type: :outgoing,
                                    content: 'Приём завтра в 10:00', created_at: inbound.created_at + 30.seconds)
      run = described_class.call(user_reply)
      expect(run).to be_persisted
      expect(run.human_message_id).to eq(user_reply.id)
      expect(run.user_id).to eq(user.id)

      run.destroy!
      Captain::ShadowTraining::ForcedCapture.call(conversation, reason: 'handoff', inbound_message_id: inbound.id)
      forced_run = Captain::ShadowTraining::Run.find_by(inbound_message_id: inbound.id)
      expect(forced_run).to be_present
      expect(forced_run.human_message_id).to eq(user_reply.id)
      expect(forced_run.user_id).to eq(user.id)
    end

    it 'ignores a non-echo senderless outgoing greeting preceding a real external_echo reply' do
      greeting = build_echo(content: 'Добро пожаловать в клинику!', content_attributes: {},
                            source_id: 'greeting-delivered-1', created_at: inbound.created_at + 3.seconds)
      real_echo = build_echo(content: 'Консультация стоит 5000 тенге', created_at: inbound.created_at + 20.seconds)

      expect(described_class.call(greeting)).to be_nil

      run = described_class.call(real_echo)
      expect(run).to be_persisted
      expect(run.human_message_id).to eq(real_echo.id)
      expect(run.user_id).to be_nil

      run.destroy!
      Captain::ShadowTraining::ForcedCapture.call(conversation, reason: 'thumbs_down', inbound_message_id: inbound.id)
      forced_run = Captain::ShadowTraining::Run.find_by(inbound_message_id: inbound.id)
      expect(forced_run).to be_present
      expect(forced_run.human_message_id).to eq(real_echo.id)
    end
  end

  describe 'Telegram Personal live suppressed echo capture (P2-2)' do
    let(:telegram_channel) { create(:channel_telegram_personal, account: account) }
    let(:telegram_inbox) { telegram_channel.inbox }

    def receive_telegram(params)
      TelegramPersonal::IncomingMessageService.new(
        inbox: telegram_inbox,
        params: {
          chat_id: '777',
          peer_user_id: '777',
          sender_id: '777',
          chat_type: 'private',
          first_name: 'Patient',
          username: 'patient777'
        }.merge(params)
      ).perform
    end

    it 'captures a live native Telegram operator echo automatically while rejecting imported Telegram history' do
      receive_telegram(message_id: '9001', text: 'Сколько стоит чистка?')
      tg_inbound = telegram_inbox.messages.find_by!(source_id: '9001')

      # Imported Telegram history echo must NOT be captured
      receive_telegram(
        message_id: '9002',
        text: 'Старый импортированный ответ',
        outgoing_echo: true,
        imported_history: true,
        message_created_at: (tg_inbound.created_at + 5.seconds).utc.iso8601
      )
      expect(Captain::ShadowTraining::Run.find_by(inbound_message_id: tg_inbound.id)).to be_nil

      # Live native Telegram app operator echo (skip_runtime_events = true) MUST be captured automatically
      receive_telegram(
        message_id: '9003',
        text: 'Чистка стоит 15 000 тенге',
        outgoing_echo: true
      )

      tg_echo = telegram_inbox.messages.find_by!(source_id: '9003')
      run = Captain::ShadowTraining::Run.find_by(inbound_message_id: tg_inbound.id)
      expect(run).to be_present
      expect(run.human_message_id).to eq(tg_echo.id)
      expect(run.user_id).to be_nil
      expect(run.human_reply).to eq('Чистка стоит 15 000 тенге')
    end

    it 'does not double-capture when Telegram Personal reconciles an OneLink-originated send' do
      receive_telegram(message_id: '9101', text: 'Можно записаться на завтра?')
      tg_inbound = telegram_inbox.messages.find_by!(source_id: '9101')
      tg_conversation = tg_inbound.conversation

      onelink_reply = create(:message, conversation: tg_conversation, account: account, inbox: telegram_inbox,
                                       sender: user, message_type: :outgoing, source_id: nil,
                                       content: 'Да, завтра в 15:00 свободно')
      initial_run = described_class.call(onelink_reply)
      expect(initial_run).to be_persisted
      expect(initial_run.user_id).to eq(user.id)

      expect do
        receive_telegram(
          message_id: '9102',
          text: 'Да, завтра в 15:00 свободно',
          outgoing_echo: true
        )
      end.not_to change(Captain::ShadowTraining::Run, :count)

      expect(onelink_reply.reload.source_id).to eq('9102')
      expect(Captain::ShadowTraining::Run.where(inbound_message_id: tg_inbound.id).count).to eq(1)
    end
  end
end
