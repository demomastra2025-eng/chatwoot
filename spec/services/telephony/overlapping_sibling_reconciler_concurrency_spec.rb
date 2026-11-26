# frozen_string_literal: true

require 'rails_helper'
require 'timeout'

# Verifies QA R1 P1 #2 under real PostgreSQL connections and CallIntakeLock:
# when a separate-group sibling leg's no_answer event and the winning leg's
# delayed operator_answered event race concurrently (including across the TX1 ->
# run_side_effects! boundary), no fake no_answer card or last_missed_call_ref
# survives, both legs share one logical group, and zero PostgreSQL deadlocks occur.
RSpec.describe Telephony::OverlappingSiblingReconciler do
  self.use_transactional_tests = false

  after { CommittedRowsCleanup.truncate! }

  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:contact) { create(:contact, account: account, phone_number: '+77015556677') }
  let(:contact_inbox) { create(:contact_inbox, contact: contact, inbox: inbox) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox) }
  let(:number_binding) { create(:telephony_number_binding, account: account, inbox: inbox, provider: 'beeline', phone_number: '+77085012233') }
  let(:t0) { Time.zone.parse('2026-11-26 06:34:19 UTC') }
  let(:answered_at) { Time.zone.parse('2026-11-26 06:35:03.066 UTC') }

  let!(:winner_leg) do
    create(
      :telephony_call_session,
      account: account, inbox: inbox, number_binding: number_binding,
      conversation: conversation, contact: contact,
      provider: 'beeline', direction: 'inbound', status: 'connecting',
      external_call_ref: 'beeline:janus:109:conc-winner',
      from_number: '+77015556677', to_number: '+77085012233',
      created_at: t0, started_at: t0,
      metadata: {
        'metadata' => {
          'logical_call_key' => 'janus-inbound:conc-group-a',
          'logical_call_group_ref' => 'beeline:janus:109:conc-winner',
          'route_action' => 'operator'
        }
      }
    )
  end

  let!(:late_leg) do
    create(
      :telephony_call_session,
      account: account, inbox: inbox, number_binding: number_binding,
      conversation: conversation, contact: contact,
      provider: 'beeline', direction: 'inbound', status: 'ringing',
      external_call_ref: 'beeline:janus:111:conc-late',
      from_number: '+77015556677', to_number: '+77085012233',
      created_at: answered_at - 0.5.seconds, started_at: answered_at - 0.5.seconds,
      metadata: {
        'metadata' => {
          'logical_call_key' => 'janus-inbound:conc-group-b',
          'logical_call_group_ref' => 'beeline:janus:111:conc-late',
          'route_action' => 'operator'
        }
      }
    )
  end

  let(:no_answer_payload) do
    {
      event_key: 'conc-no-answer-1', account_id: account.id, call_ref: late_leg.external_call_ref,
      provider: 'beeline', event: 'operator_no_answer', event_type: 'operator_no_answer',
      status: 'no_answer', direction: 'inbound', end_reason: 'remote_hangup',
      occurred_at: (answered_at + 0.2.seconds).iso8601(3),
      ended_at: (answered_at + 0.2.seconds).iso8601(3)
    }
  end

  let(:answer_payload) do
    {
      event_key: 'conc-answer-1', account_id: account.id, call_ref: winner_leg.external_call_ref,
      provider: 'beeline', event: 'operator_answered', event_type: 'operator_answered',
      status: 'in_progress', direction: 'inbound',
      occurred_at: answered_at.iso8601(3), answered_at: answered_at.iso8601(3)
    }
  end

  def pg_deadlocks
    ActiveRecord::Base.connection.select_value('SELECT deadlocks FROM pg_stat_database WHERE datname = current_database()').to_i
  end

  def run_ingestion_thread(name, payload, results)
    Thread.new do
      Thread.current[:race_name] = name
      ActiveRecord::Base.connection_pool.with_connection do
        Telephony::EventsIngestionService.new(payload: payload).perform
        results[name] = :ok
      rescue StandardError => e
        results[name] = "#{e.class}: #{e.message.lines.first&.strip}"
      end
    end
  end

  it 'converges cleanly with zero fake no_answer card, no last_missed_call_ref, and zero deadlocks under concurrent PostgreSQL locking' do
    deadlocks_before = pg_deadlocks
    tx1_committed = Queue.new
    answer_finished = Queue.new

    # Force the hardest race interleaving:
    # 1. no_answer commits TX1 first and enters run_side_effects!
    # 2. Before no_answer acquires CallIntakeLock in run_side_effects!, operator_answered runs under CallIntakeLock
    # 3. no_answer then resumes and acquires CallIntakeLock in run_side_effects!
    allow_any_instance_of(Telephony::EventsIngestionService).to receive(:with_call_intake_lock).and_wrap_original do |original, *args, &block| # rubocop:disable RSpec/AnyInstance
      if Thread.current[:race_name] == :no_answer
        tx1_committed << true
        Timeout.timeout(10) { answer_finished.pop }
      end
      original.call(*args, &block)
    end

    results = {}
    t_no_answer = run_ingestion_thread(:no_answer, no_answer_payload, results)
    Timeout.timeout(10) { tx1_committed.pop }

    t_answer = run_ingestion_thread(:answer, answer_payload, results)
    Timeout.timeout(10) { t_answer.join }
    answer_finished << true
    Timeout.timeout(10) { t_no_answer.join }

    expect(results).to eq(no_answer: :ok, answer: :ok)
    expect(pg_deadlocks).to eq(deadlocks_before)
    expect(late_leg.reload).to have_attributes(
      status: 'no_answer', end_reason: 'answered_by_other_operator', logical_call_key: winner_leg.reload.logical_call_key
    )

    conversation.reload
    expect(Telephony::MissedCallCallbackTracker.waiting_for_callback?(conversation)).to be(false)
    expect(conversation.additional_attributes).not_to include('last_missed_call_ref', 'last_missed_call_at')

    voice_cards = conversation.messages.voice_calls.map { |m| m.content_attributes.dig('data', 'status') }
    expect(voice_cards).to eq(['in_progress'])
  end
end
