require 'rails_helper'

RSpec.describe Conversations::AwaitingReplyScope do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:user) { create(:user, account: account, role: :administrator) }

  before do
    Current.account = account
    create(:inbox_member, user: user, inbox: inbox)
  end

  after do
    Current.reset
  end

  def create_conversation_with_messages(status: :open, captain_handoff_applied_at: nil)
    conversation = create(
      :conversation,
      account: account,
      inbox: inbox,
      status: status,
      captain_handoff_applied_at: captain_handoff_applied_at
    )
    yield(conversation) if block_given?
    conversation
  end

  def create_thread_with_conversation(status: :open, captain_handoff_applied_at: nil)
    contact = create(:contact, account: account)
    conversation = create(
      :conversation,
      account: account,
      inbox: inbox,
      contact: contact,
      status: status,
      captain_handoff_applied_at: captain_handoff_applied_at
    )
    thread = ensure_thread_for(conversation, status: status, captain_handoff_applied_at: captain_handoff_applied_at)
    yield(conversation, thread) if block_given?
    [thread, conversation]
  end

  def ensure_thread_for(conversation, status:, captain_handoff_applied_at:)
    thread = CommunicationThread.find_by(account: account, contact: conversation.contact) ||
             create(:communication_thread, account: account, contact: conversation.contact)
    thread.update!(status: status, captain_handoff_applied_at: captain_handoff_applied_at)
    CommunicationThreadConversation.find_or_create_by!(
      account: account,
      communication_thread: thread,
      conversation: conversation
    ) do |link|
      link.inbox = inbox
      link.contact_inbox = conversation.contact_inbox
    end
    thread
  end

  describe 'ConversationFinder awaiting_reply & calls stream metadata' do
    let!(:awaiting_incoming) do
      create_conversation_with_messages do |conv|
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing, created_at: 10.minutes.ago)
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :incoming, created_at: 5.minutes.ago)
      end
    end

    let!(:awaiting_with_private_and_activity) do
      create_conversation_with_messages do |conv|
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :incoming, created_at: 6.minutes.ago)
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing, private: true, created_at: 4.minutes.ago)
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :activity, created_at: 2.minutes.ago)
      end
    end

    let!(:replied_by_human) do
      create_conversation_with_messages do |conv|
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :incoming, created_at: 6.minutes.ago)
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing, sender: user, created_at: 2.minutes.ago)
      end
    end

    let!(:replied_by_ai) do
      agent_bot = create(:captain_assistant, account: account)
      create_conversation_with_messages do |conv|
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :incoming, created_at: 6.minutes.ago)
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing, sender: agent_bot, created_at: 2.minutes.ago)
      end
    end

    let!(:resolved_incoming) do
      create_conversation_with_messages(status: :open) do |conv|
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :incoming, created_at: 3.minutes.ago)
        conv.update!(status: :resolved)
      end
    end

    let!(:open_handoff_awaiting_human) do
      agent_bot = create(:captain_assistant, account: account)
      create_conversation_with_messages(captain_handoff_applied_at: 5.minutes.ago) do |conv|
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :incoming, created_at: 6.minutes.ago)
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing, sender: agent_bot, created_at: 4.minutes.ago)
      end
    end

    let!(:handoff_answered_by_human) do
      create_conversation_with_messages(captain_handoff_applied_at: 5.minutes.ago) do |conv|
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :incoming, created_at: 6.minutes.ago)
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing, sender: user, created_at: 2.minutes.ago)
      end
    end

    it 'returns only open awaiting-reply conversations and accurate awaiting_reply_count in meta' do
      result = ConversationFinder.new(user, { status: 'open', assignee_type: 'all', awaiting_reply: 'true' }).perform

      expect(result[:conversations]).to contain_exactly(
        awaiting_incoming,
        awaiting_with_private_and_activity,
        open_handoff_awaiting_human
      )
      expect(result[:conversations]).not_to include(
        replied_by_human,
        replied_by_ai,
        resolved_incoming,
        handoff_answered_by_human
      )
      expect(result[:count][:awaiting_reply_count]).to eq(3)
      expect(result[:count][:all_count]).to eq(6)
      expect(result[:count][:has_calls_stream]).to be(false)
      expect(result[:count][:missed_calls_count]).to eq(0)
    end

    it 'works safely with SELECT DISTINCT (labels filter) and last_activity_at_desc sorting without PG ORDER BY errors' do
      awaiting_incoming.update_labels(['vip'])
      replied_by_human.update_labels(['vip'])

      result = ConversationFinder.new(
        user,
        {
          status: 'open',
          assignee_type: 'all',
          labels: ['vip'],
          awaiting_reply: 'true',
          sort_by: 'last_activity_at_desc'
        }
      ).perform

      expect(result[:conversations]).to contain_exactly(awaiting_incoming)
      expect(result[:count][:awaiting_reply_count]).to eq(1)
    end

    it 'reports has_calls_stream=true and missed_calls_count when missed call attributes exist' do
      awaiting_incoming.update!(additional_attributes: { 'waiting_for_callback' => true })

      meta = ConversationFinder.new(user, { status: 'open', assignee_type: 'all' }).perform_meta_only

      expect(meta[:count][:has_calls_stream]).to be(true)
      expect(meta[:count][:missed_calls_count]).to eq(1)
    end

    it 'reports has_calls_stream=true with missed_calls_count=0 when a Voice inbox exists' do
      webhook_setup = instance_double(Twilio::VoiceWebhookSetupService, perform: true)
      allow(Twilio::VoiceWebhookSetupService).to receive(:new).and_return(webhook_setup)
      voice_channel = create(:channel_voice, account: account)
      create(:inbox, account: account, channel: voice_channel)

      meta = ConversationFinder.new(user, { status: 'open', assignee_type: 'all' }).perform_meta_only

      expect(meta[:count][:has_calls_stream]).to be(true)
      expect(meta[:count][:missed_calls_count]).to eq(0)
    end

    it 'supports awaiting_reply filtering while preserving full all_count/mine_count in Conversations::FilterService' do
      replied_by_human.update!(assignee: user)
      payload = { payload: [{ attribute_key: 'status', filter_operator: 'equal_to', values: ['open'], query_operator: nil }] }
      params = ActionController::Parameters.new(payload.merge(awaiting_reply: 'true'))
      result = Conversations::FilterService.new(params, user, account).perform
      selection = Conversations::FilterService.new(params, user, account).selection_scope

      expect(result[:conversations]).to contain_exactly(
        awaiting_incoming,
        awaiting_with_private_and_activity,
        open_handoff_awaiting_human
      )
      expect(result[:count][:awaiting_reply_count]).to eq(3)
      expect(result[:count][:all_count]).to eq(6)
      expect(result[:count][:mine_count]).to eq(1)
      expect(result[:count][:has_calls_stream]).to be(false)
      expect(result[:count][:missed_calls_count]).to eq(0)
      expect(selection).to contain_exactly(
        awaiting_incoming,
        awaiting_with_private_and_activity,
        open_handoff_awaiting_human
      )
    end

    it 'excludes JSON string-encoded imported_history messages on PostgreSQL' do
      imported_only = create_conversation_with_messages do |conv|
        msg = create(:message, account: account, inbox: inbox, conversation: conv, message_type: :incoming, created_at: 3.minutes.ago)
        ActiveRecord::Base.connection.execute(
          ActiveRecord::Base.sanitize_sql_array(
            ['UPDATE messages SET content_attributes = ?::json WHERE id = ?', '"{\"imported_history\":true}"', msg.id]
          )
        )
      end

      result = ConversationFinder.new(user, { status: 'open', assignee_type: 'all', awaiting_reply: 'true' }).perform

      expect(result[:conversations]).not_to include(imported_only)
    end

    it 'short-circuits missed_calls_count=0 on non-telephony accounts without scanning waiting_for_callback' do
      expect(Conversations::CallsStreamMeta).not_to receive(:missed_calls_count_for_conversations)

      meta = Conversations::CallsStreamMeta.for_conversations(
        account: account,
        scope: account.conversations
      )

      expect(meta).to eq({ has_calls_stream: false, missed_calls_count: 0 })
    end

    it 'batch-preloads awaiting_reply on ListPreloader including Web Widget template after incoming message with zero N+1' do
      web_widget_awaiting = create_conversation_with_messages do |conv|
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :incoming, created_at: 5.minutes.ago)
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :template, created_at: 4.minutes.ago)
      end

      preloader = Conversations::ListPreloader.new(
        account: account,
        conversations: [web_widget_awaiting, replied_by_human, open_handoff_awaiting_human, resolved_incoming]
      ).perform

      expect(preloader.awaiting_reply?(web_widget_awaiting)).to be(true)
      expect(preloader.awaiting_reply?(replied_by_human)).to be(false)
      expect(preloader.awaiting_reply?(open_handoff_awaiting_human)).to be(true)
      expect(preloader.awaiting_reply?(resolved_incoming)).to be(false)
    end

    it 'respects linked CommunicationThread captain_handoff_applied_at in ConversationFinder, ListPreloader, and EventDataPresenter' do
      agent_bot = create(:captain_assistant, account: account)
      handoff_time = 5.minutes.ago.change(usec: 0)
      thread, conv = create_thread_with_conversation(captain_handoff_applied_at: handoff_time) do |c, _t|
        create(:message, account: account, inbox: inbox, conversation: c, message_type: :incoming, created_at: 6.minutes.ago)
        create(:message, account: account, inbox: inbox, conversation: c, message_type: :outgoing, sender: agent_bot, created_at: 4.minutes.ago)
      end
      conv.update!(captain_handoff_applied_at: nil)
      expect(conv.reload.captain_handoff_applied_at).to be_nil
      expect(thread.captain_handoff_applied_at).to eq(handoff_time)

      result = ConversationFinder.new(user, { status: 'open', assignee_type: 'all', awaiting_reply: 'true' }).perform
      expect(result[:conversations]).to include(conv)

      preloader = Conversations::ListPreloader.new(account: account, conversations: [conv]).perform
      expect(preloader.awaiting_reply?(conv)).to be(true)
      expect(preloader.captain_handoff_applied_at(conv)).to eq(handoff_time)

      event_payload = Conversations::EventDataPresenter.new(conv.reload).push_data
      expect(event_payload[:captain_handoff_applied_at]).to eq(handoff_time.to_i)
    end
  end

  describe 'CommunicationThreadFinder awaiting_reply & calls stream metadata' do
    let!(:awaiting_thread) do
      thread, _conv = create_thread_with_conversation do |conv, _t|
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :incoming, created_at: 5.minutes.ago)
      end
      thread
    end

    let!(:replied_thread) do
      thread, _conv = create_thread_with_conversation do |conv, _t|
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :incoming, created_at: 6.minutes.ago)
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing, sender: user, created_at: 2.minutes.ago)
      end
      thread
    end

    let!(:handoff_thread) do
      agent_bot = create(:captain_assistant, account: account)
      thread, _conv = create_thread_with_conversation(captain_handoff_applied_at: 5.minutes.ago) do |conv, _t|
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :incoming, created_at: 6.minutes.ago)
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :outgoing, sender: agent_bot, created_at: 4.minutes.ago)
      end
      thread
    end

    it 'filters awaiting_reply threads and returns accurate counts and calls metadata' do
      result = CommunicationThreadFinder.new(
        user,
        { status: 'open', assignee_type: 'all', awaiting_reply: 'true' }
      ).perform

      expect(result[:communication_threads]).to contain_exactly(awaiting_thread, handoff_thread)
      expect(result[:communication_threads]).not_to include(replied_thread)
      expect(result[:count][:awaiting_reply_count]).to eq(2)
      expect(result[:count][:all_count]).to eq(3)
      expect(result[:count][:has_calls_stream]).to be(false)
      expect(result[:count][:missed_calls_count]).to eq(0)
    end

    it 'preserves full all_count and mine_count in CommunicationThreads::FilterService when awaiting_reply=true' do
      replied_thread.update!(assignee: user)
      payload = { payload: [{ attribute_key: 'status', filter_operator: 'equal_to', values: ['open'], query_operator: nil }] }
      params = ActionController::Parameters.new(payload.merge(awaiting_reply: 'true'))
      result = CommunicationThreads::FilterService.new(params, user, account).perform
      selection = CommunicationThreads::FilterService.new(params, user, account).selection_scope

      expect(result[:communication_threads]).to contain_exactly(awaiting_thread, handoff_thread)
      expect(result[:count][:awaiting_reply_count]).to eq(2)
      expect(result[:count][:all_count]).to eq(3)
      expect(result[:count][:mine_count]).to eq(1)
      expect(selection).to contain_exactly(awaiting_thread, handoff_thread)
    end

    it 'respects communication_threads.session_started_at and batch-preloads awaiting_reply_thread_ids' do
      reset_thread, _conv = create_thread_with_conversation do |conv, t|
        create(:message, account: account, inbox: inbox, conversation: conv, message_type: :incoming, created_at: 10.minutes.ago)
        t.update!(session_started_at: 2.minutes.ago)
      end

      result = CommunicationThreadFinder.new(
        user,
        { status: 'open', assignee_type: 'all', awaiting_reply: 'true' }
      ).perform

      expect(result[:communication_threads]).not_to include(reset_thread)

      preloaded_ids = described_class.awaiting_reply_thread_ids(
        account_id: account.id,
        threads: [awaiting_thread, replied_thread, handoff_thread, reset_thread]
      )
      expect(preloaded_ids).to contain_exactly(awaiting_thread.id, handoff_thread.id)
    end

    it 'propagates captain_handoff_applied_at in CommunicationThreads::RealtimeUpdateService payload' do
      handoff_conv = handoff_thread.conversations.first
      service = CommunicationThreads::RealtimeUpdateService.new(
        communication_thread_id: handoff_thread.id,
        source_event: 'conversation.updated',
        source_conversation_id: handoff_conv.id
      )
      links = handoff_thread.communication_thread_conversations.includes(:conversation).to_a
      timing = service.send(:thread_timing_payload, handoff_thread, links)

      expect(timing[:captain_handoff_applied_at]).to eq(handoff_thread.captain_handoff_applied_at.to_i)
    end

    it 'short-circuits missed_calls_count_for_threads on non-telephony accounts' do
      expect(Conversations::CallsStreamMeta).not_to receive(:missed_calls_count_for_threads)

      meta = Conversations::CallsStreamMeta.for_threads(
        account: account,
        scope: account.conversations
      )

      expect(meta).to eq({ has_calls_stream: false, missed_calls_count: 0 })
    end
  end
end
