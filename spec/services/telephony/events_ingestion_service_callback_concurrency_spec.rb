# frozen_string_literal: true

require 'rails_helper'
require 'timeout'

RSpec.describe Telephony::EventsIngestionService do
  self.use_transactional_tests = false

  let(:account) { create(:account).tap { |record| record.enable_features!('communication_threads') } }
  let(:contact) { create(:contact, account: account, phone_number: '+77010000121') }
  let(:inbox) { create(:channel_voice, :sipuni, account: account).inbox }
  let(:neighbor) { create(:conversation, account: account, contact: contact, status: :resolved) }
  let(:call_ref) { 'sipuni:janus:callback-concurrency' }
  let(:projection_lock_id) { Digest::SHA256.digest("communication-thread:#{account.id}:#{contact.id}").unpack1('q>') }
  let(:payload) do
    { event_key: 'sip-answer', account_id: account.id, inbox_id: inbox.id, provider: 'sipuni', call_ref: call_ref,
      from_number: contact.phone_number, event: 'operator_answered', direction: 'inbound' }
  end

  before do
    neighbor.update!(custom_attributes: { waiting_for_callback: true },
                     additional_attributes: { waiting_for_callback: true, last_missed_call_at: 5.minutes.ago.iso8601 })
    neighbor.messages.create!(account: account, inbox: neighbor.inbox, content: 'Voice Call', content_type: :voice_call,
                              message_type: :incoming, content_attributes: { data: { waiting_for_callback: true } })
  end

  def prepare_unlinked_call
    voice = create(:conversation, account: account, contact: contact, inbox: inbox, status: :resolved)
    voice.communication_thread_conversation.destroy!
    create(:telephony_call_session, account: account, contact: contact, inbox: inbox, number_binding: inbox.telephony_number_binding,
                                    conversation: voice, provider: 'sipuni', external_call_ref: call_ref, direction: 'inbound',
                                    from_number: contact.phone_number, started_at: 5.seconds.ago)
  end

  def pg_deadlocks
    connection = Conversation.connection
    connection.execute('SELECT pg_stat_clear_snapshot()')
    connection.select_value('SELECT deadlocks FROM pg_stat_database WHERE datname = current_database()').to_i
  end

  def start_answer(service)
    ready = Queue.new
    worker = Thread.new do
      Conversation.connection_pool.with_connection do |connection|
        ready << connection.raw_connection.backend_pid
        service.perform
      ensure
        connection.execute('SELECT pg_stat_force_next_flush()')
      end
    end
    [worker, ready.pop(timeout: 5)]
  end

  def wait_for_neighbor_lock(connection, answer_pid)
    patch_pid = connection.raw_connection.backend_pid
    Timeout.timeout(8) do
      sleep(0.01) until connection.select_value("SELECT #{patch_pid} = ANY(pg_blocking_pids(#{answer_pid}))")
    end
  end

  def patch_neighbor(thread)
    CommunicationThreads::UpdateService.new(
      communication_thread: thread, params: { priority: 'high', custom_attributes: { concurrent_patch: 'kept' } },
      accessible_links: thread.communication_thread_conversations.where(conversation: neighbor)
    ).perform
  end

  [true, false].each do |existing_call|
    it "clears the neighbor after commit with #{existing_call ? 'a missing link' : 'a new voice conversation'}", :aggregate_failures do
      prepare_unlinked_call if existing_call
      service = described_class.new(payload: payload)
      deadlocks_before = pg_deadlocks
      thread = neighbor.communication_thread
      answer = nil

      neighbor.with_lock do
        answer, answer_pid = start_answer(service)
        connection = Conversation.connection
        wait_for_neighbor_lock(connection, answer_pid)

        # A separate transaction can see the answered card while intake is waiting to clear the neighbor.
        expect(Message.find_by(source_id: "voice_call:#{call_ref}")&.content_attributes&.dig('data', 'status')).to eq('in_progress')
        expect(connection.select_value("SELECT pg_try_advisory_xact_lock(#{projection_lock_id})")).to be(true)
        patch_neighbor(thread)
      end

      call_session = Timeout.timeout(8) { answer.value }.reload
      linked_thread = call_session.conversation.communication_thread
      expect(linked_thread).to eq(thread)
      expect(call_session.exact_voice_message.content_attributes['data'])
        .to include('communication_thread_id' => thread.display_id, 'communicationThreadId' => thread.display_id)
      expect(neighbor.reload.custom_attributes).to include('concurrent_patch' => 'kept', 'waiting_for_callback' => false)
      expect(neighbor.messages.voice_calls.first.content_attributes.dig('data', 'waiting_for_callback')).to be(false)
      expect(account.telephony_events.find_by!(event_key: payload[:event_key])).to be_processed
      expect(pg_deadlocks - deadlocks_before).to eq(0)
    ensure
      answer&.join(15)
    end
  end
end
