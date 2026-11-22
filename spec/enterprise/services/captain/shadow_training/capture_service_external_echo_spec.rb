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
end
