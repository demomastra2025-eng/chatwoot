# frozen_string_literal: true

require 'rails_helper'
require 'timeout'

RSpec.describe CommunicationThreads::PersonLock do
  self.use_transactional_tests = false

  let(:account) { create(:account).tap { |record| record.enable_features!('communication_threads') } }
  let(:contact) { create(:contact, account: account, phone_number: '+77010000001') }
  let(:agent) { create(:user, account: account, role: :administrator) }
  let(:api_inbox) { create(:channel_api, account: account).inbox }
  let(:projection_lock_id) { Digest::SHA256.digest("communication-thread:#{account.id}:#{contact.id}").unpack1('q>') }

  def sender_service(echo_id, **destination)
    CommunicationThreads::MessageCreateService.new(
      contact: contact,
      current_user: agent,
      params: ActionController::Parameters.new(channel_key: "inbox:#{api_inbox.id}", content: 'Hello', echo_id: echo_id, **destination),
      accessible_inboxes: account.inboxes,
      accessible_conversations: account.conversations
    )
  end

  def send_message(echo_id, **destination)
    sender_service(echo_id, **destination).perform
  end

  def send_with_legacy_lock(conversation, echo_id)
    # 20ccc50b6e checks for a replay under the legacy key before calling the builder.
    Conversation.transaction do
      Conversation.connection.execute("SELECT pg_advisory_xact_lock(#{projection_lock_id})")
      replay = sender_service(echo_id).send(:message_for_echo_id)
      yield replay if block_given?
      replay || Messages::MessageBuilder.new(agent, conversation, { content: 'Legacy message', echo_id: echo_id }).perform
    end
  end

  def capture_sql(&)
    statements = []
    subscriber = ->(_event, _start, _finish, _id, payload) { statements << payload[:sql] }
    ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record', &)
    statements
  end

  def conversation_lock_index(statements)
    statements.index { |sql| sql.match?(/FROM "conversations".*FOR UPDATE\b/) }
  end

  def projection_lock_index(statements)
    statements.index("SELECT pg_advisory_xact_lock(#{projection_lock_id})")
  end

  def thread_lock_index(statements)
    statements.index { |sql| sql.match?(/FROM "communication_threads".*FOR UPDATE\b/) }
  end

  def update_thread(thread)
    CommunicationThreads::UpdateService.new(
      communication_thread: thread,
      params: { status: 'pending', priority: 'high' },
      accessible_links: thread.communication_thread_conversations,
      actor: agent
    ).perform
  end

  def start_sender(echo_id, **destination)
    start_request { send_message(echo_id, **destination) }
  end

  def start_request
    ready = Queue.new
    sender = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        ready << connection.raw_connection.backend_pid
        yield
      ensure
        connection.execute('SELECT pg_stat_force_next_flush()')
      end
    end
    [sender, ready.pop(timeout: 5)]
  end

  def pg_deadlocks
    connection = Conversation.connection
    connection.execute('SELECT pg_stat_clear_snapshot()')
    connection.select_value('SELECT deadlocks FROM pg_stat_database WHERE datname = current_database()').to_i
  end

  def wait_until_blocked(connection, sender_pid)
    blocker_pid = connection.raw_connection.backend_pid
    Timeout.timeout(5) do
      sleep(0.01) until connection.select_value("SELECT #{blocker_pid} = ANY(pg_blocking_pids(#{sender_pid}))")
    end
  end

  it 'allows a row holder to project while a first send waits to reuse the same row' do
    api_inbox.update!(lock_to_single_conversation: true)
    contact_inbox = create(:contact_inbox, inbox: api_inbox, contact: contact)
    conversation = create(:conversation, account: account, inbox: api_inbox, contact: contact, contact_inbox: contact_inbox)
    conversation.communication_thread_conversation.destroy!
    agent
    sender = nil

    conversation.with_lock do
      connection = Conversation.connection
      sender, sender_pid = start_sender('same-conversation', target_contact_inbox_id: contact_inbox.id)
      wait_until_blocked(connection, sender_pid)

      expect(connection.select_value("SELECT pg_try_advisory_xact_lock(#{projection_lock_id})")).to be(true)
      Conversations::CommunicationThreadResolver.new(conversation: conversation).perform
    end

    expect(sender.value.conversation_id).to eq(conversation.id)
    expect(CommunicationThreadConversation.where(conversation: conversation).count).to eq(1)
  ensure
    sender&.join(8)
  end

  it 'raises the original lock timeout when the destination stays busy for ten retries', :aggregate_failures do
    conversation = create(:conversation, account: account, contact: contact, inbox: api_inbox)
    service = sender_service('locked-destination')
    timeout = ActiveRecord::LockWaitTimeout.new('destination busy')
    allow(service).to receive(:selected_conversation).and_return(conversation)
    allow(conversation).to receive(:lock!).with('FOR UPDATE NOWAIT').and_raise(timeout)
    allow(Rails.logger).to receive(:warn).and_call_original

    expect { service.perform }.to raise_error(ActiveRecord::LockWaitTimeout) { |error| expect(error).to equal(timeout) }
    expect(conversation).to have_received(:lock!).with('FOR UPDATE NOWAIT').exactly(11).times
    expect(Rails.logger).to have_received(:warn).with(/message destination still locked after 10 retries/).once
    expect(conversation.messages.outgoing).to be_empty
  end

  it 'serializes destination selection and echo deduplication for simultaneous first sends', :aggregate_failures do
    api_inbox.update!(lock_to_single_conversation: false)
    second = nil
    first = Conversation.transaction do
      message = send_message('same-echo')
      second, sender_pid = start_sender('same-echo')
      wait_until_blocked(Conversation.connection, sender_pid)
      message
    end

    expect(first.id).to eq(second.value.id)
    expect(contact.conversations.count).to eq(1)
    expect(CommunicationThread.where(contact: contact).count).to eq(1)
  ensure
    second&.join(8)
  end

  context 'with the previous release still serving requests' do
    let!(:conversation) { create(:conversation, account: account, contact: contact, inbox: api_inbox) }
    let(:echo_id) { 'mixed-release-echo' }

    it 'replays the legacy message when the legacy request checks first', :aggregate_failures do
      agent
      deadlocks_before = pg_deadlocks
      current_sender = nil
      legacy_message = send_with_legacy_lock(conversation, echo_id) do |replay|
        expect(replay).to be_nil
        current_sender, pid = start_sender(echo_id)
        wait_until_blocked(Conversation.connection, pid)
      end

      expect(Timeout.timeout(8) { current_sender.value }.id).to eq(legacy_message.id)
      expect(conversation.messages.outgoing.pluck(:id)).to eq([legacy_message.id])
      expect(pg_deadlocks - deadlocks_before).to eq(0)
    ensure
      current_sender&.join(8)
    end

    it 'makes the legacy request wait to check until the current message commits', :aggregate_failures do
      agent
      deadlocks_before = pg_deadlocks
      legacy_sender = nil
      service = sender_service(echo_id)
      allow(service).to receive(:message_for_echo_id).and_wrap_original do |lookup|
        expect(lookup.call).to be_nil
        legacy_sender, pid = start_request { send_with_legacy_lock(conversation, echo_id) }
        wait_until_blocked(Conversation.connection, pid)
        nil
      end

      current_message = service.perform

      expect(Timeout.timeout(8) { legacy_sender.value }.id).to eq(current_message.id)
      expect(conversation.messages.outgoing.pluck(:id)).to eq([current_message.id])
      expect(pg_deadlocks - deadlocks_before).to eq(0)
    ensure
      legacy_sender&.join(8)
    end
  end

  it 'locks accessible conversations by id before the projection and Captain thread locks', :aggregate_failures do
    older = create(:conversation, account: account, contact: contact, status: :resolved)
    active = create(:conversation, account: account, contact: contact, status: :open)
    thread = active.communication_thread
    agent

    statements = capture_sql { update_thread(thread) }

    first_lock = statements.fetch(conversation_lock_index(statements))
    expect(first_lock).to match(/ORDER BY "conversations"\."id" ASC FOR UPDATE/)
    expect(conversation_lock_index(statements)).to be < projection_lock_index(statements)
    expect(projection_lock_index(statements)).to be < thread_lock_index(statements)
    expect(active.reload).to be_pending
    expect(older.reload).to be_resolved
    expect(thread.reload.priority).to eq('high')
  end

  it 'uses the same caller identity lock before inserting the outbound call session', :aggregate_failures do
    inbox = create(:channel_voice, :sipuni, account: account).inbox
    contact_inbox = create(:contact_inbox, inbox: inbox, contact: contact, source_id: contact.phone_number)
    conversation = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox, status: :resolved)
    agent

    statements = capture_sql { Voice::OutboundCallBuilder.perform!(account: account, inbox: inbox, user: agent, contact: contact) }

    phone_lock_id = Telephony::CallIntakeLock.lock_id(account.id, contact.phone_number)
    session_insert = statements.index { |sql| sql.start_with?('INSERT INTO "telephony_call_sessions"') }
    expect(statements.index("SELECT pg_advisory_xact_lock(#{phone_lock_id})")).to be < session_insert
    expect(session_insert).to be < projection_lock_index(statements)
    expect(conversation.reload).to be_open
  end

  it 'takes the caller lock before creating the first inbound session', :aggregate_failures do
    inbox = create(:channel_voice, :sipuni, account: account).inbox
    payload = {
      account_id: account.id, inbox_id: inbox.id, provider: 'sipuni', call_ref: 'sipuni:janus:new-leg',
      from_number: contact.phone_number, event: 'ringing', direction: 'inbound'
    }

    statements = capture_sql { Telephony::EventsIngestionService.new(payload: payload).perform }

    intake = statements.index('SELECT pg_advisory_xact_lock($1)')
    session_insert = statements.index { |sql| sql.start_with?('INSERT INTO "telephony_call_sessions"') }
    expect(intake).to be < session_insert
    expect(account.telephony_call_sessions.find_by!(external_call_ref: payload[:call_ref]).status).to eq('ringing')
  end

  it 'takes intake and voice-group locks before locking a terminal session for repair', :aggregate_failures do
    inbox = create(:channel_voice, :sipuni, account: account).inbox
    conversation = create(:conversation, account: account, inbox: inbox, contact: contact)
    session = create(
      :telephony_call_session,
      account: account, provider: 'sipuni', inbox: inbox, contact: contact, conversation: conversation,
      number_binding: inbox.telephony_number_binding,
      direction: 'inbound', status: 'no_answer', ended_at: Time.current, external_call_ref: 'sipuni:janus:stale-leg'
    )
    payload = {
      account_id: account.id, call_ref: session.external_call_ref, provider: session.provider,
      event: 'operator_no_answer', status: 'no_answer', direction: 'inbound'
    }

    statements = capture_sql { Telephony::EventsIngestionService.new(payload: payload).perform }

    group_key = [account.id, inbox.id, session.provider, session.external_call_ref].join(':')
    group_lock = "SELECT pg_advisory_xact_lock(#{Digest::SHA256.digest(group_key).unpack1('q>')})"
    session_locks = statements.each_index.select { |index| statements[index].match?(/FROM "telephony_call_sessions".*FOR UPDATE\b/) }
    expect(session_locks.size).to be >= 2
    expect(statements.rindex('SELECT pg_advisory_xact_lock($1)')).to be < statements.index(group_lock)
    expect(statements.index(group_lock)).to be < session_locks.last
    expect(account.telephony_events.last).to be_processed
    expect(conversation.messages.voice_calls.count).to eq(1)
  end

  it 'renders realtime updates without acquiring conversation or advisory locks' do
    conversation = create(:conversation, account: account, contact: contact)
    job = CommunicationThreads::RealtimeUpdateJob.new

    statements = capture_sql do
      job.perform(
        communication_thread_id: conversation.communication_thread.id,
        source_conversation_id: conversation.id,
        source_event: Events::Types::CONVERSATION_UPDATED
      )
    end

    expect(statements.grep(/pg_advisory_xact_lock|FOR (?:NO KEY )?UPDATE/)).to be_empty
  end
end
