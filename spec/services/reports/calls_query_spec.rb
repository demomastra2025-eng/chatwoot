# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Reports::CallsQuery do
  let(:account) { create(:account, reporting_timezone: 'Europe/Berlin') }

  def create_call(account:, started_at:, direction: 'inbound', status: 'completed', metadata: {}, **attributes)
    inbox = attributes[:inbox] || attributes[:conversation]&.inbox
    if inbox.present?
      attributes[:number_binding] ||= Telephony::NumberBinding.find_by(inbox_id: inbox.id)
      attributes[:number_binding] ||= create(
        :telephony_number_binding,
        account: account,
        inbox: inbox,
        provider: attributes[:provider] || 'sipuni'
      )
    end

    create(
      :telephony_call_session,
      account: account,
      direction: direction,
      status: status,
      metadata: metadata,
      started_at: started_at,
      created_at: started_at,
      updated_at: started_at,
      **attributes
    )
  end

  def native_handoff_metadata(logical_key)
    {
      'metadata' => {
        'telephony_sip_profile_id' => '70',
        'registration_instance_id' => 'registration-instance-1',
        'janus_session_id' => 'janus-session-1',
        'janus_handle_id' => 'janus-handle-1',
        'logical_call_key' => logical_key
      }
    }
  end

  def create_native_handoff_leg(context:, call_ref:, logical_key:, started_at:, ended_at:)
    create_call(
      **context,
      provider: 'binotel',
      external_call_ref: call_ref,
      direction: 'inbound',
      status: 'no_answer',
      started_at: started_at,
      ended_at: ended_at,
      end_reason: 'remote_hangup',
      from_number: '+77012345678',
      to_number: '+77098765432',
      metadata: native_handoff_metadata(logical_key)
    )
  end

  def create_native_handoff_pair(context:, first_started_at:, next_leg_started_at:)
    first_leg = create_native_handoff_leg(
      context: context,
      call_ref: 'native-history-first-leg',
      logical_key: 'native-live-key-first-leg',
      started_at: first_started_at,
      ended_at: next_leg_started_at - 1.second
    )
    next_leg = create_native_handoff_leg(
      context: context,
      call_ref: 'native-history-next-leg',
      logical_key: 'native-live-key-next-leg',
      started_at: next_leg_started_at,
      ended_at: next_leg_started_at + 10.seconds
    )

    [first_leg, next_leg]
  end

  def call_report_for(account:, date:)
    described_class.new(account: account, params: { from_date: date, to_date: date }).perform
  end

  def expect_native_handoff_linked(first_leg:, next_leg:)
    expect(first_leg.reload.logical_history_group_ref).to eq(first_leg.external_call_ref)
    expect(next_leg.reload.logical_history_group_ref).to eq(first_leg.external_call_ref)
    expect(next_leg.logical_history_key).to eq(first_leg.logical_history_key)
  end

  def create_history_group_scope_collisions(account:, inbox:, conversation:, group_ref:, started_at:)
    other_inbox = create(:inbox, account: account)
    other_conversation = create(:conversation, account: account, inbox: other_inbox)
    history_metadata = { 'history_handoff' => { 'group_ref' => group_ref } }
    [
      [other_inbox, other_conversation, 'binotel', started_at + 1.minute],
      [inbox, conversation, 'sipuni', started_at + 2.minutes]
    ].each do |collision_inbox, collision_conversation, provider, collision_started_at|
      create_call(
        account: account,
        inbox: collision_inbox,
        conversation: collision_conversation,
        provider: provider,
        started_at: collision_started_at,
        status: 'no_answer',
        metadata: history_metadata,
        answered_at: nil
      )
    end
  end

  it 'keeps an inbound handoff as one call and assigns it to the first-leg date' do
    inbox = create(:inbox, account: account)
    conversation = create(:conversation, account: account, inbox: inbox)
    group_metadata = { 'metadata' => { 'logical_call_key' => 'handoff:boundary-call' } }
    child_metadata = {
      'metadata' => {
        'logical_call_key' => 'handoff:boundary-call',
        'logical_call_group_ref' => 'handoff-root-call'
      }
    }
    parent_started_at = Time.iso8601('2026-03-28T22:59:55Z')
    answered_child_started_at = Time.iso8601('2026-03-28T23:00:20Z')
    create_call(
      account: account,
      inbox: inbox,
      conversation: conversation,
      started_at: parent_started_at,
      status: 'no_answer',
      metadata: group_metadata,
      external_call_ref: 'handoff-root-call',
      answered_at: nil,
      ended_at: parent_started_at + 20.seconds,
      duration_seconds: 0
    )
    create_call(
      account: account,
      inbox: inbox,
      conversation: conversation,
      started_at: answered_child_started_at,
      status: 'completed',
      metadata: child_metadata,
      external_call_ref: 'handoff-child-call',
      answered_at: answered_child_started_at + 5.seconds,
      answered_by: 'provider',
      ended_at: answered_child_started_at + 50.seconds,
      duration_seconds: 45
    )

    previous_day = described_class.new(
      account: account,
      params: { from_date: '2026-03-28', to_date: '2026-03-28' }
    ).perform
    next_day = described_class.new(
      account: account,
      params: { from_date: '2026-03-29', to_date: '2026-03-29' }
    ).perform

    expect(previous_day.dig(:summary, :logical_call_count)).to eq(1)
    expect(previous_day.dig(:summary, :answered_count)).to eq(1)
    expect(previous_day.dig(:summary, :inbound_count)).to eq(1)
    expect(previous_day.dig(:summary, :outbound_count)).to eq(0)
    expect(previous_day.dig(:summary, :answer_rate_percent)).to eq(100.0)
    expect(previous_day.dig(:summary, :average_answered_duration_seconds)).to eq(45.0)
    expect(previous_day.dig(:rows, 0, :started_at)).to eq(parent_started_at.iso8601)
    expect(previous_day.dig(:rows, 0, :conversation_id)).to eq(conversation.id)
    expect(previous_day.dig(:rows, 0, :contact_id)).to eq(conversation.contact_id)
    expect(next_day.dig(:summary, :logical_call_count)).to eq(0)
  end

  it 'joins SQL-like explicit keys across midnight beyond the nearby-leg window without mixing inboxes or providers' do
    inbox = create(:inbox, account: account)
    conversation = create(:conversation, account: account, inbox: inbox)
    other_inbox = create(:inbox, account: account)
    other_conversation = create(:conversation, account: account, inbox: other_inbox)
    logical_key = "binotel:reused-call-reference' OR 1=1 --"
    metadata = { 'metadata' => { 'logical_call_key' => logical_key } }
    first_leg_started_at = Time.iso8601('2026-03-28T22:57:00Z')
    answered_leg_started_at = Time.iso8601('2026-03-28T23:01:00Z')

    create_call(
      account: account,
      inbox: inbox,
      conversation: conversation,
      provider: 'binotel',
      started_at: first_leg_started_at,
      status: 'no_answer',
      metadata: metadata,
      answered_at: nil,
      ended_at: first_leg_started_at + 30.seconds,
      duration_seconds: 0
    )
    create_call(
      account: account,
      inbox: inbox,
      conversation: conversation,
      provider: 'binotel',
      started_at: answered_leg_started_at,
      status: 'completed',
      metadata: metadata,
      answered_at: answered_leg_started_at + 15.seconds,
      answered_by: 'provider',
      ended_at: answered_leg_started_at + 60.seconds,
      duration_seconds: 45
    )
    create_call(
      account: account,
      inbox: other_inbox,
      conversation: other_conversation,
      provider: 'binotel',
      started_at: answered_leg_started_at + 1.minute,
      status: 'no_answer',
      metadata: metadata,
      answered_at: nil
    )
    create_call(
      account: account,
      inbox: inbox,
      conversation: conversation,
      provider: 'sipuni',
      started_at: answered_leg_started_at + 2.minutes,
      status: 'no_answer',
      metadata: metadata,
      answered_at: nil
    )

    first_day = described_class.new(
      account: account,
      params: { from_date: '2026-03-28', to_date: '2026-03-28' }
    ).perform
    next_day = described_class.new(
      account: account,
      params: { from_date: '2026-03-29', to_date: '2026-03-29' }
    ).perform

    expect(first_day.dig(:summary, :logical_call_count)).to eq(1)
    expect(first_day.dig(:summary, :answered_count)).to eq(1)
    expect(first_day.dig(:summary, :average_answered_duration_seconds)).to eq(45.0)
    expect(first_day.dig(:rows, 0, :started_at)).to eq(first_leg_started_at.iso8601)
    expect(next_day.dig(:summary, :logical_call_count)).to eq(2)
    expect(next_day.dig(:summary, :unanswered_count)).to eq(2)
  end

  it 'matches canonical siblings with a null inbox across report dates' do
    logical_key = 'binotel:call-without-inbox'
    metadata = { 'metadata' => { 'logical_call_key' => logical_key } }
    first_leg_started_at = Time.iso8601('2026-03-28T22:57:00Z')
    answered_leg_started_at = Time.iso8601('2026-03-28T23:01:00Z')

    first_leg = create_call(
      account: account,
      inbox: nil,
      conversation: nil,
      contact: nil,
      number_binding: nil,
      provider: 'binotel',
      started_at: first_leg_started_at,
      status: 'no_answer',
      metadata: metadata,
      answered_at: nil,
      from_number: '+77012345678',
      to_number: '+77098765432',
      ended_at: first_leg_started_at + 30.seconds,
      duration_seconds: 0
    )
    answered_leg = create_call(
      account: account,
      inbox: nil,
      conversation: nil,
      contact: nil,
      number_binding: nil,
      provider: 'binotel',
      started_at: answered_leg_started_at,
      status: 'completed',
      metadata: metadata,
      answered_at: answered_leg_started_at + 15.seconds,
      answered_by: 'provider',
      from_number: '+77012345678',
      to_number: '+77098765432',
      ended_at: answered_leg_started_at + 60.seconds,
      duration_seconds: 45
    )

    expect([first_leg.inbox_id, answered_leg.inbox_id]).to eq([nil, nil])

    first_day = call_report_for(account: account, date: '2026-03-28')
    next_day = call_report_for(account: account, date: '2026-03-29')

    expect(first_day.dig(:summary, :logical_call_count)).to eq(1)
    expect(first_day.dig(:summary, :answered_count)).to eq(1)
    expect(first_day.dig(:rows, 0, :started_at)).to eq(first_leg_started_at.iso8601)
    expect(next_day.dig(:summary, :logical_call_count)).to eq(0)
  end

  it 'uses the native SIP history group across midnight when the handoff legs are created minutes apart' do
    inbox = create(:inbox, account: account)
    conversation = create(:conversation, account: account, inbox: inbox)
    number_binding = create(:telephony_number_binding, account: account, inbox: inbox, provider: 'binotel')
    first_leg_started_at = Time.iso8601('2026-03-28T22:57:00Z')
    next_leg_started_at = Time.iso8601('2026-03-28T23:01:00Z')
    context = { account: account, inbox: inbox, conversation: conversation, number_binding: number_binding }
    first_leg, next_leg = create_native_handoff_pair(
      context: context,
      first_started_at: first_leg_started_at,
      next_leg_started_at: next_leg_started_at
    )

    Telephony::TerminalNativeSipHandoffService.new(call_session: next_leg).perform

    expect_native_handoff_linked(first_leg: first_leg, next_leg: next_leg)

    create_history_group_scope_collisions(
      account: account,
      inbox: inbox,
      conversation: conversation,
      group_ref: first_leg.external_call_ref,
      started_at: next_leg_started_at
    )

    first_day = call_report_for(account: account, date: '2026-03-28')
    next_day = call_report_for(account: account, date: '2026-03-29')

    expect(first_day.dig(:summary, :logical_call_count)).to eq(1)
    expect(first_day.dig(:summary, :unanswered_count)).to eq(1)
    expect(first_day.dig(:rows, 0, :started_at)).to eq(first_leg_started_at.iso8601)
    expect(next_day.dig(:summary, :logical_call_count)).to eq(2)
    expect(next_day.dig(:summary, :unanswered_count)).to eq(2)
  end

  it 'does not merge different history groups that reuse one raw logical key' do
    inbox = create(:inbox, account: account)
    conversation = create(:conversation, account: account, inbox: inbox)
    logical_key = 'provider-reused-live-key'
    first_started_at = Time.iso8601('2026-03-29T12:00:00Z')
    second_started_at = first_started_at + 1.minute

    [
      ['history-group-first', first_started_at],
      ['history-group-second', second_started_at]
    ].each do |group_ref, started_at|
      create_call(
        account: account,
        inbox: inbox,
        conversation: conversation,
        provider: 'binotel',
        started_at: started_at,
        status: 'no_answer',
        metadata: {
          'metadata' => { 'logical_call_key' => logical_key },
          'history_handoff' => { 'group_ref' => group_ref }
        },
        answered_at: nil
      )
    end

    report = described_class.new(
      account: account,
      params: { from_date: '2026-03-29', to_date: '2026-03-29' }
    ).perform

    expect(report.dig(:summary, :logical_call_count)).to eq(2)
    expect(report.dig(:summary, :unanswered_count)).to eq(2)
  end

  it 'does not infer an answer from completed status or count another account call' do
    started_at = Time.iso8601('2026-03-29T12:00:00Z')
    create_call(
      account: account,
      started_at: started_at,
      direction: 'outbound',
      status: 'completed',
      answered_at: nil,
      duration_seconds: 90
    )
    create_call(
      account: create(:account, reporting_timezone: 'Europe/Berlin'),
      started_at: started_at,
      direction: 'outbound',
      status: 'completed',
      answered_at: started_at + 1.minute,
      duration_seconds: 90
    )

    report = described_class.new(
      account: account,
      params: { from_date: '2026-03-29', to_date: '2026-03-29' }
    ).perform

    expect(report.dig(:summary, :logical_call_count)).to eq(1)
    expect(report.dig(:summary, :answered_count)).to eq(0)
    expect(report.dig(:summary, :unanswered_count)).to eq(1)
    expect(report.dig(:summary, :average_answered_duration_seconds)).to be_nil
  end

  it 'marks a capped sample incomplete instead of presenting it as an exact total' do
    3.times do |index|
      create_call(
        account: account,
        started_at: Time.iso8601('2026-03-29T12:00:00Z') + index.minutes,
        direction: 'outbound',
        status: 'completed',
        answered_at: nil
      )
    end
    stub_const('Reports::CallsQuery::MAX_LOGICAL_CALLS', 1)

    report = described_class.new(
      account: account,
      params: { from_date: '2026-03-29', to_date: '2026-03-29' }
    ).perform

    expect(report.dig(:coverage, :complete)).to be(false)
    expect(report.dig(:coverage, :sampled_calls)).to eq(1)
  end

  it 'isolates summary, daily, rows, coverage, and diagnostics by inbox_id and exposes conversation_display_id' do
    inbox_a = create(:inbox, account: account, name: 'SIP Clinic A')
    inbox_b = create(:inbox, account: account, name: 'SIP Clinic B')
    conv_a = create(:conversation, account: account, inbox: inbox_a)
    conv_b = create(:conversation, account: account, inbox: inbox_b)
    started_at = Time.iso8601('2026-03-29T10:00:00Z')

    create_call(account: account, inbox: inbox_a, conversation: conv_a, started_at: started_at,
                direction: 'inbound', status: 'completed', answered_at: started_at + 5.seconds,
                ended_at: started_at + 45.seconds, duration_seconds: 40)
    create_call(account: account, inbox: inbox_b, conversation: conv_b, started_at: started_at + 10.minutes,
                direction: 'inbound', status: 'no_answer', answered_at: nil)

    params_base = { from_date: '2026-03-29', to_date: '2026-03-29' }
    report_a = described_class.new(account: account, params: params_base.merge(inbox_id: inbox_a.id)).perform
    report_b = described_class.new(account: account, params: params_base.merge(inbox_id: inbox_b.id)).perform
    foreign_inbox = create(:inbox, account: create(:account))
    report_foreign = described_class.new(account: account, params: params_base.merge(inbox_id: foreign_inbox.id)).perform

    expect(report_a[:summary]).to include(logical_call_count: 1, answered_count: 1, unanswered_count: 0)
    expect(report_a[:rows].first).to include(inbox_id: inbox_a.id, conversation_id: conv_a.id, conversation_display_id: conv_a.display_id)
    expect(report_a.dig(:diagnostics, :summary)).to include(logical_call_count: 1, missed_calls_count: 0)
    expect(report_b.dig(:diagnostics, :summary)).to include(logical_call_count: 1, missed_calls_count: 1)
    expect(report_foreign[:summary]).to include(logical_call_count: 0)
    expect(report_foreign.dig(:diagnostics, :summary, :logical_call_count)).to eq(0)
  end

  it 'computes calls_over_threshold_count across the full period even when call_log is capped and ignores unanswered calls' do
    base_time = Time.iso8601('2026-03-29T10:00:00Z')
    4.times do |i|
      create_call(
        account: account,
        started_at: base_time + (i * 5).minutes,
        direction: 'inbound',
        status: 'completed',
        answered_at: base_time + (i * 5).minutes + 2.seconds,
        ended_at: base_time + (i * 5).minutes + 47.seconds,
        duration_seconds: 45
      )
    end
    # Unanswered call with long ring duration must NOT be counted as target call
    create_call(
      account: account,
      started_at: base_time + 30.minutes,
      direction: 'inbound',
      status: 'no_answer',
      answered_at: nil,
      ended_at: base_time + 31.minutes,
      duration_seconds: 60
    )
    stub_const('Reports::EndToEnd::CallsDiagnosticsQuery::MAX_CALL_ROWS', 2)

    report = described_class.new(
      account: account,
      params: { from_date: '2026-03-29', to_date: '2026-03-29' }
    ).perform

    expect(report.dig(:summary, :logical_call_count)).to eq(5)
    expect(report.dig(:summary, :answered_count)).to eq(4)
    expect(report.dig(:summary, :calls_over_threshold_count)).to eq(4)
    expect(report.dig(:diagnostics, :summary, :calls_over_threshold_count)).to eq(4)
    expect(report.dig(:diagnostics, :call_log).size).to eq(2)
  end

  it 'QA R3 #11: loads period calls before 24h callback lookahead so next-day calls never evict period totals' do
    base_time = Time.find_zone('Asia/Almaty').local(2026, 3, 29, 10, 0, 0)
    next_day = Time.find_zone('Asia/Almaty').local(2026, 3, 30, 9, 0, 0)

    create_call(
      account: account, started_at: base_time, direction: 'inbound',
      status: 'completed', answered_at: base_time + 2.seconds,
      ended_at: base_time + 50.seconds, duration_seconds: 48
    )
    create_call(
      account: account, started_at: base_time + 10.minutes, direction: 'inbound',
      status: 'no_answer', answered_at: nil, ended_at: base_time + 10.minutes + 20.seconds,
      duration_seconds: 20, from_number: '+77015550101'
    )
    5.times do |i|
      create_call(
        account: account, started_at: next_day + (i * 5).minutes, direction: 'outbound',
        status: 'completed', answered_at: next_day + (i * 5).minutes + 2.seconds,
        ended_at: next_day + (i * 5).minutes + 40.seconds, duration_seconds: 38,
        to_number: '+77015550101'
      )
    end

    stub_const('Reports::EndToEnd::CallsDiagnosticsQuery::MAX_LOGICAL_CALLS', 3)

    report = described_class.new(
      account: account,
      params: { from_date: '2026-03-29', to_date: '2026-03-29' }
    ).perform

    expect(report.dig(:summary, :logical_call_count)).to eq(2)
    expect(report.dig(:summary, :calls_over_threshold_count)).to eq(1)
    expect(report.dig(:diagnostics, :summary, :logical_call_count)).to eq(2)
    expect(report.dig(:diagnostics, :summary, :calls_over_threshold_count)).to eq(1)
    expect(report.dig(:diagnostics, :summary, :callback_within_24h_count)).to eq(1)
    expect(report.dig(:diagnostics, :truncated)).to be(false)
  end

  it 'QA R5 #5: includes late-ingested calls by started_at and falls back to created_at only when started_at is nil' do
    utc_account = create(:account, reporting_timezone: 'UTC')
    call_start = Time.iso8601('2026-03-29T10:00:00Z')
    ingested_at = Time.iso8601('2026-03-31T10:00:00Z')

    create_call(
      account: utc_account, started_at: call_start, created_at: ingested_at, updated_at: ingested_at,
      direction: 'inbound', status: 'completed', answered_at: call_start + 2.seconds,
      ended_at: call_start + 32.seconds, duration_seconds: 30
    )
    create_call(
      account: utc_account, started_at: nil, created_at: Time.iso8601('2026-03-29T11:00:00Z'),
      updated_at: Time.iso8601('2026-03-29T11:00:00Z'),
      direction: 'inbound', status: 'completed', answered_at: Time.iso8601('2026-03-29T11:00:02Z'),
      ended_at: Time.iso8601('2026-03-29T11:00:32Z'), duration_seconds: 30
    )

    report = described_class.new(
      account: utc_account,
      params: { from_date: '2026-03-29', to_date: '2026-03-29' }
    ).perform

    expect(report.dig(:summary, :logical_call_count)).to eq(2)
    expect(report.dig(:summary, :calls_over_threshold_count)).to eq(2)
    expect(report.dig(:diagnostics, :summary, :logical_call_count)).to eq(2)
    expect(report.dig(:diagnostics, :summary, :calls_over_threshold_count)).to eq(2)
  end

  it 'QA R6 #3: links late-ingested first leg across midnight so call lands on 29.03 and not 30.03' do
    utc_account = create(:account, reporting_timezone: 'UTC')
    utc_inbox = create(:inbox, account: utc_account, name: 'SIP Midnight')
    first_leg_start = Time.iso8601('2026-03-29T23:55:00Z')
    late_ingest = Time.iso8601('2026-04-03T10:00:00Z')
    answered_start = Time.iso8601('2026-03-30T00:05:00Z')

    create_call(
      account: utc_account, inbox: utc_inbox, provider: 'asterisk', external_call_ref: 'midnight-leg-1',
      direction: 'inbound', status: 'missed', started_at: first_leg_start,
      answered_at: nil, ended_at: first_leg_start + 15.seconds, duration_seconds: 0,
      created_at: late_ingest, updated_at: late_ingest,
      metadata: { 'metadata' => { 'logical_call_key' => 'provider-midnight-key-1' } }
    )
    create_call(
      account: utc_account, inbox: utc_inbox, provider: 'asterisk', external_call_ref: 'midnight-leg-2',
      direction: 'inbound', status: 'completed', started_at: answered_start,
      answered_at: answered_start + 2.seconds, ended_at: answered_start + 32.seconds, duration_seconds: 30,
      created_at: answered_start, updated_at: answered_start + 32.seconds,
      metadata: { 'metadata' => { 'logical_call_key' => 'provider-midnight-key-1' } }
    )

    day29 = described_class.new(account: utc_account, params: { from_date: '2026-03-29', to_date: '2026-03-29' }).perform
    day30 = described_class.new(account: utc_account, params: { from_date: '2026-03-30', to_date: '2026-03-30' }).perform

    expect(day29.dig(:summary, :logical_call_count)).to eq(1)
    expect(day29.dig(:summary, :calls_over_threshold_count)).to eq(1)
    expect(day29.dig(:diagnostics, :summary, :calls_over_threshold_count)).to eq(1)
    expect(day30.dig(:summary, :logical_call_count)).to eq(0)
    expect(day30.dig(:summary, :calls_over_threshold_count)).to eq(0)
    expect(day30.dig(:diagnostics, :summary, :calls_over_threshold_count)).to eq(0)
  end

  it 'keeps parent-child call without shared provider key on 29.03 across single-day and multi-day totals' do
    utc_account = create(:account, reporting_timezone: 'UTC')
    utc_inbox = create(:inbox, account: utc_account, name: 'SIP UTC Parent Child')
    parent_start = Time.iso8601('2026-03-29T23:55:00Z')
    late_ingest = Time.iso8601('2026-04-03T10:00:00Z')
    child_start = Time.iso8601('2026-03-30T00:05:00Z')

    create_call(
      account: utc_account, inbox: utc_inbox, provider: 'asterisk', external_call_ref: 'pc-parent-leg',
      direction: 'inbound', status: 'missed', started_at: parent_start,
      answered_at: nil, ended_at: parent_start + 15.seconds, duration_seconds: 0,
      created_at: late_ingest, updated_at: late_ingest, metadata: {}
    )
    create_call(
      account: utc_account, inbox: utc_inbox, provider: 'asterisk', external_call_ref: 'pc-child-leg',
      direction: 'inbound', status: 'completed', started_at: child_start,
      answered_at: child_start + 2.seconds, ended_at: child_start + 32.seconds, duration_seconds: 30,
      created_at: child_start, updated_at: child_start + 32.seconds,
      metadata: { 'metadata' => { 'logical_call_group_ref' => 'pc-parent-leg' } }
    )

    day29 = described_class.new(account: utc_account, params: { from_date: '2026-03-29', to_date: '2026-03-29' }).perform
    day30 = described_class.new(account: utc_account, params: { from_date: '2026-03-30', to_date: '2026-03-30' }).perform
    both = described_class.new(account: utc_account, params: { from_date: '2026-03-29', to_date: '2026-03-30' }).perform

    expect([
             day29.dig(:summary, :calls_over_threshold_count),
             day29.dig(:diagnostics, :summary, :calls_over_threshold_count),
             day29.dig(:diagnostics, :call_log, 0, :answered)
           ]).to eq([1, 1, true])
    expect([
             day30.dig(:summary, :logical_call_count),
             day30.dig(:summary, :calls_over_threshold_count),
             day30.dig(:diagnostics, :summary, :calls_over_threshold_count)
           ]).to eq([0, 0, 0])
    expect([
             both.dig(:summary, :calls_over_threshold_count),
             both.dig(:diagnostics, :summary, :calls_over_threshold_count)
           ]).to eq([1, 1])
  end

  it 'reuses the period groups in diagnostics when the report has more than 200 call keys' do
    utc_account = create(:account, reporting_timezone: 'UTC')
    utc_inbox = create(:inbox, account: utc_account, name: 'SIP M5 Perf')
    old_base = Time.iso8601('2026-01-15T10:00:00Z')
    day_base = Time.iso8601('2026-03-29T10:00:00Z')
    older_rows = (1..500).map do |i|
      ts = old_base + i.seconds
      { account_id: utc_account.id, inbox_id: utc_inbox.id, provider: 'asterisk', direction: 'inbound',
        external_call_ref: "m5-old-#{i}", status: 'completed', started_at: ts, answered_at: ts + 1.second,
        ended_at: ts + 31.seconds, duration_seconds: 30, metadata: { 'metadata' => { 'logical_call_key' => "m5-old-k-#{i}" } },
        created_at: ts, updated_at: ts }
    end
    day_rows = (1..450).map do |i|
      ts = day_base + i.seconds
      missed = (i % 10).zero?
      { account_id: utc_account.id, inbox_id: utc_inbox.id, provider: 'asterisk', direction: 'inbound',
        external_call_ref: "m5-day-#{i}", status: missed ? 'missed' : 'completed', started_at: ts,
        answered_at: missed ? nil : ts + 1.second, ended_at: ts + 31.seconds, duration_seconds: missed ? 0 : 30,
        metadata: { 'metadata' => { 'logical_call_key' => "m5-day-k-#{i}" } }, created_at: ts, updated_at: ts }
    end
    Telephony::CallSession.insert_all!(older_rows + day_rows) # rubocop:disable Rails/SkipsModelValidations

    allow(Telephony::LogicalCallHistoryQuery).to receive(:new).and_call_original
    report = described_class.new(
      account: utc_account, params: { from_date: '2026-03-29', to_date: '2026-03-29', inbox_id: utc_inbox.id }
    ).perform

    expect(report.dig(:summary, :logical_call_count)).to eq(450)
    expect(report.dig(:diagnostics, :summary, :logical_call_count)).to eq(450)
    expect(Telephony::LogicalCallHistoryQuery).to have_received(:new).twice
  end

  it 'groups numeric logical_call_key and numeric logical_call_group_ref into 3 calls in Calls Report (QA R12 repro)' do
    utc_account = create(:account, reporting_timezone: 'UTC')
    utc_inbox = create(:inbox, account: utc_account, name: 'SIP R13 Numeric')
    base = Time.iso8601('2026-03-29T10:00:00Z')
    events = [
      ['r13-num-k-1', { 'metadata' => { 'logical_call_key' => 31_057 }, 'last_payload' => { 'logical_call_key' => 31_057 } }],
      ['r13-num-k-2', { 'metadata' => { 'logical_call_key' => 31_057 }, 'last_payload' => { 'logical_call_key' => 31_057 } }],
      ['31059', { 'metadata' => {}, 'last_payload' => {} }],
      ['r13-num-g-2', { 'metadata' => { 'logical_call_group_ref' => 31_059 }, 'last_payload' => { 'logical_call_group_ref' => 31_059 } }],
      ['r13-str-k-1', { 'metadata' => { 'logical_call_key' => '31058' }, 'last_payload' => { 'logical_call_key' => '31058' } }],
      ['r13-str-k-2', { 'metadata' => { 'logical_call_key' => '31058' }, 'last_payload' => { 'logical_call_key' => '31058' } }]
    ]
    events.each_with_index do |(ref, meta), idx|
      ts = base + idx.minutes
      create_call(account: utc_account, inbox: utc_inbox, provider: 'asterisk', external_call_ref: ref,
                  direction: 'inbound', status: 'completed', started_at: ts, answered_at: ts + 2.seconds,
                  ended_at: ts + 32.seconds, duration_seconds: 30, created_at: ts, updated_at: ts, metadata: meta)
    end

    report = described_class.new(
      account: utc_account,
      params: { from_date: '2026-03-29', to_date: '2026-03-29', inbox_id: utc_inbox.id.to_s }
    ).perform

    expect(report.dig(:summary, :logical_call_count)).to eq(3)
    expect(report.dig(:diagnostics, :summary, :logical_call_count)).to eq(3)
    expect(report[:rows].size).to eq(3)
    expect(report.dig(:diagnostics, :call_log).size).to eq(3)
  end

  describe 'Case #977 late ring-group leg grouping in LogicalCallHistoryQuery and CallsQuery' do
    let(:inbox) { create(:inbox, account: account) }
    let(:conversation) { create(:conversation, account: account, inbox: inbox) }
    let(:t0) { Time.iso8601('2026-11-26T06:34:19Z') }
    let(:answered_at) { Time.iso8601('2026-11-26T06:35:03.066Z') }
    let(:completed_at) { Time.iso8601('2026-11-26T06:38:38.545Z') }
    let(:group_meta) do
      { 'metadata' => { 'logical_call_key' => 'janus-inbound:case977-a', 'logical_call_group_ref' => 'beeline:janus:108:51097' } }
    end

    def create_case977_ring_group!
      [51_097, 51_098, 51_100, 51_101].each_with_index do |leg_id, idx|
        create_call(
          account: account, inbox: inbox, conversation: conversation, provider: 'beeline',
          external_call_ref: "beeline:janus:#{108 + idx}:#{leg_id}",
          started_at: t0 + idx.seconds, created_at: t0 + idx.seconds,
          status: 'no_answer', end_reason: 'answered_by_other_operator',
          answered_at: nil, ended_at: answered_at, duration_seconds: 0,
          from_number: '+77015556677', to_number: '+77085012233', metadata: group_meta
        )
      end

      create_call(
        account: account, inbox: inbox, conversation: conversation, provider: 'beeline',
        external_call_ref: 'beeline:janus:109:51099',
        started_at: t0, created_at: t0,
        status: 'completed', answered_at: answered_at, ended_at: completed_at, duration_seconds: 215,
        from_number: '+77015556677', to_number: '+77085012233', metadata: group_meta
      )
    end

    it 'counts one answered call (zero missed) for newly fixed late leg with answered_by_other_operator' do
      winner = create_case977_ring_group!
      create_call(
        account: account, inbox: inbox, conversation: conversation, provider: 'beeline',
        external_call_ref: 'beeline:janus:111:51102',
        started_at: answered_at + 0.807.seconds, created_at: answered_at + 0.807.seconds,
        status: 'no_answer', end_reason: 'answered_by_other_operator',
        answered_at: nil, ended_at: answered_at + 0.923.seconds, duration_seconds: 0,
        from_number: '+77015556677', to_number: '+77085012233', metadata: group_meta
      )

      report = call_report_for(account: account, date: '2026-11-26')
      expect(report[:summary]).to include(logical_call_count: 1, answered_count: 1, unanswered_count: 0)
      expect(report[:rows].map { |row| row[:id] }).to eq([winner.id])
    end

    it 'merges legacy ungrouped DB row 51102 (no_answer/remote_hangup/0s) into 51099 in both CallsQuery and LogicalCallHistoryQuery' do
      winner = create_case977_ring_group!
      create_call(
        account: account, inbox: inbox, conversation: conversation, provider: 'beeline',
        external_call_ref: 'beeline:janus:111:51102-legacy',
        started_at: answered_at + 0.807.seconds, created_at: answered_at + 0.807.seconds,
        status: 'no_answer', end_reason: 'remote_hangup',
        answered_at: nil, ended_at: answered_at + 0.923.seconds, duration_seconds: 0,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: {
          'metadata' => {
            'logical_call_key' => 'janus-inbound:case977-separate',
            'logical_call_group_ref' => 'beeline:janus:111:51102-legacy'
          }
        }
      )

      report = call_report_for(account: account, date: '2026-11-26')
      expect(report[:summary]).to include(logical_call_count: 1, answered_count: 1, unanswered_count: 0)
      expect(report[:rows].map { |row| row[:id] }).to eq([winner.id])

      missed_history = Telephony::LogicalCallHistoryQuery.new(
        relation: account.telephony_call_sessions, limit: 20, status: 'no_answer'
      ).call
      expect(missed_history).to be_empty
    end

    it 'preserves genuine separate missed calls (before answered call, after hangup, all-legs-missed, and different caller)' do
      create_case977_ring_group!
      # 1. Genuine 0s missed call BEFORE the answered call started (Case #977 control msg 1988658)
      create_call(
        account: account, inbox: inbox, conversation: conversation, provider: 'beeline',
        external_call_ref: 'beeline:janus:111:before-missed',
        started_at: t0 - 10.seconds, created_at: t0 - 10.seconds,
        status: 'no_answer', end_reason: 'remote_hangup',
        answered_at: nil, ended_at: t0 - 9.9.seconds, duration_seconds: 0,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:before-missed' } }
      )
      # 2. Genuine missed call 2 minutes AFTER hangup
      create_call(
        account: account, inbox: inbox, conversation: conversation, provider: 'beeline',
        external_call_ref: 'beeline:janus:111:after-missed',
        started_at: completed_at + 2.minutes, created_at: completed_at + 2.minutes,
        status: 'no_answer', end_reason: 'remote_hangup',
        answered_at: nil, ended_at: completed_at + 2.minutes + 15.seconds, duration_seconds: 0,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:after-missed' } }
      )
      # 3. Simultaneous missed call from a DIFFERENT caller
      create_call(
        account: account, inbox: inbox, conversation: conversation, provider: 'beeline',
        external_call_ref: 'beeline:janus:111:other-caller',
        started_at: answered_at + 0.5.seconds, created_at: answered_at + 0.5.seconds,
        status: 'no_answer', end_reason: 'remote_hangup',
        answered_at: nil, ended_at: answered_at + 0.7.seconds, duration_seconds: 0,
        from_number: '+77019998877', to_number: '+77085012233',
        metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:other-caller' } }
      )

      report = call_report_for(account: account, date: '2026-11-26')
      expect(report[:summary]).to include(logical_call_count: 4, answered_count: 1, unanswered_count: 3)
    end

    it 'keeps LogicalCallHistoryQuery no_answer filter aligned with CallsQuery when a late leg is saved +3m late (QA R1 P2 #1)' do
      winner = create_case977_ring_group!
      create_call(
        account: account, inbox: inbox, conversation: conversation, provider: 'beeline',
        external_call_ref: 'beeline:janus:111:51102-delayed-insert',
        started_at: answered_at + 0.807.seconds,
        created_at: answered_at + 3.minutes,
        status: 'no_answer', end_reason: 'remote_hangup',
        answered_at: nil, ended_at: answered_at + 0.923.seconds, duration_seconds: 0,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: {
          'metadata' => {
            'logical_call_key' => 'janus-inbound:case977-delayed-insert',
            'logical_call_group_ref' => 'beeline:janus:111:51102-delayed-insert'
          }
        }
      )

      report = call_report_for(account: account, date: '2026-11-26')
      expect(report[:summary]).to include(logical_call_count: 1, answered_count: 1, unanswered_count: 0)
      expect(report[:rows].map { |row| row[:id] }).to eq([winner.id])

      missed_history = Telephony::LogicalCallHistoryQuery.new(
        relation: account.telephony_call_sessions, limit: 20, status: 'no_answer'
      ).call
      expect(missed_history).to be_empty
    end

    it 'keeps a Wazo missed call starting at the exact completion second of a Wazo CDR separate in reports and history (QA R1 P1 #3)' do
      wazo_inbox = create(:inbox, account: account)
      wazo_conv = create(:conversation, account: account, inbox: wazo_inbox)
      cdr_start = Time.zone.parse('2026-11-26 07:00:00 UTC')
      cdr_answer = Time.zone.parse('2026-11-26 07:00:04 UTC')
      cdr_end = Time.zone.parse('2026-11-26 07:00:20 UTC')

      create_call(
        account: account, inbox: wazo_inbox, conversation: wazo_conv, provider: 'wazo',
        external_call_ref: 'wazo:cdr:boundary-answered-1',
        started_at: cdr_start, created_at: cdr_start,
        status: 'completed', answered_at: cdr_answer, ended_at: cdr_end, duration_seconds: 16,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: { 'metadata' => { 'logical_call_key' => 'wazo-cdr:boundary-1' } }
      )
      missed = create_call(
        account: account, inbox: wazo_inbox, conversation: wazo_conv, provider: 'wazo',
        external_call_ref: 'wazo:janus:109:boundary-missed-2',
        started_at: cdr_end, created_at: cdr_end,
        status: 'no_answer', end_reason: 'remote_hangup',
        answered_at: nil, ended_at: cdr_end + 4.seconds, duration_seconds: 0,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: { 'metadata' => { 'logical_call_key' => 'wazo-janus:boundary-2' } }
      )

      report = call_report_for(account: account, date: '2026-11-26')
      expect(report[:summary]).to include(logical_call_count: 2, answered_count: 1, unanswered_count: 1)

      missed_history = Telephony::LogicalCallHistoryQuery.new(
        relation: account.telephony_call_sessions, limit: 20, status: 'no_answer'
      ).call
      expect(missed_history.map(&:id)).to eq([missed.id])
    end

    it 'preserves a missed call with physical_call_id B when an overlapping no-ID answered group contains physical_call_id A (QA R4 P1 #3)' do
      beeline_inbox = create(:inbox, account: account)
      beeline_conv = create(:conversation, account: account, inbox: beeline_inbox)
      t0 = Time.zone.parse('2026-11-26 07:00:00 UTC')
      answered_at = t0 + 2.seconds

      create_call(
        account: account, inbox: beeline_inbox, conversation: beeline_conv, provider: 'beeline',
        external_call_ref: 'beeline:janus:201:no-id-ans',
        started_at: t0, created_at: t0, status: 'completed', answered_at: answered_at, ended_at: answered_at + 10.seconds, duration_seconds: 10,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:rep-grp-a', 'logical_call_group_ref' => 'beeline:janus:201:no-id-ans' } }
      )
      create_call(
        account: account, inbox: beeline_inbox, conversation: beeline_conv, provider: 'beeline',
        external_call_ref: 'beeline:janus:202:phys-a-sib',
        started_at: t0, created_at: t0, status: 'no_answer', end_reason: 'answered_by_other_operator',
        answered_at: nil, ended_at: answered_at, duration_seconds: 0,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: {
          'metadata' => {
            'logical_call_key' => 'janus-inbound:rep-grp-a',
            'logical_call_group_ref' => 'beeline:janus:201:no-id-ans',
            'physical_call_id' => 'phys-call-A'
          }
        }
      )
      create_call(
        account: account, inbox: beeline_inbox, conversation: beeline_conv, provider: 'beeline',
        external_call_ref: 'beeline:janus:203:phys-b-missed',
        started_at: t0 + 1.second, created_at: t0 + 1.second, status: 'no_answer', end_reason: 'remote_hangup',
        answered_at: nil, ended_at: answered_at + 0.5.seconds, duration_seconds: 0,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: {
          'metadata' => {
            'logical_call_key' => 'janus-inbound:rep-grp-b',
            'logical_call_group_ref' => 'beeline:janus:203:phys-b-missed',
            'physical_call_id' => 'phys-call-B'
          }
        }
      )

      report = call_report_for(account: account, date: '2026-11-26')
      expect(report[:summary]).to include(logical_call_count: 2, answered_count: 1, unanswered_count: 1)
    end

    it 'merges a +6s post-answer leg carrying physical_call_id A into a no-ID answered group whose closed sibling holds A (QA R5 P1)' do
      beeline_inbox = create(:inbox, account: account)
      beeline_conv = create(:conversation, account: account, inbox: beeline_inbox)
      t0 = Time.zone.parse('2026-11-26 07:10:00 UTC')
      answered_at = t0 + 44.066.seconds

      create_call(
        account: account, inbox: beeline_inbox, conversation: beeline_conv, provider: 'beeline',
        external_call_ref: 'beeline:janus:301:no-id-ans',
        started_at: t0, created_at: t0, status: 'in_progress', answered_at: answered_at, ended_at: nil, duration_seconds: nil,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:r5-rep-a', 'logical_call_group_ref' => 'beeline:janus:301:no-id-ans' } }
      )
      create_call(
        account: account, inbox: beeline_inbox, conversation: beeline_conv, provider: 'beeline',
        external_call_ref: 'beeline:janus:302:closed-sib-id-a',
        started_at: t0, created_at: t0, status: 'no_answer', end_reason: Telephony::SiblingLegCloser::END_REASON,
        answered_at: nil, ended_at: answered_at, duration_seconds: 0,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: {
          'metadata' => {
            'logical_call_key' => 'janus-inbound:r5-rep-a',
            'logical_call_group_ref' => 'beeline:janus:301:no-id-ans',
            'physical_call_id' => 'phys-r5-A'
          }
        }
      )
      create_call(
        account: account, inbox: beeline_inbox, conversation: beeline_conv, provider: 'beeline',
        external_call_ref: 'beeline:janus:302:late-6s-id-a',
        started_at: answered_at + 6.seconds, created_at: answered_at + 6.seconds, status: 'no_answer', end_reason: 'remote_hangup',
        answered_at: nil, ended_at: answered_at + 6.116.seconds, duration_seconds: 0,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: {
          'metadata' => {
            'logical_call_key' => 'janus-inbound:r5-rep-late-unmerged',
            'logical_call_group_ref' => 'beeline:janus:302:late-6s-id-a',
            'physical_call_id' => 'phys-r5-A'
          }
        }
      )

      report = call_report_for(account: account, date: '2026-11-26')
      expect(report[:summary]).to include(logical_call_count: 1, answered_count: 1, unanswered_count: 0)
    end

    it 'keeps history, report (2/1/1), matcher (cached/uncached), and callback tracker aligned on boundary ID_2 legs (QA R6 P1 #2)' do
      beeline_inbox = create(:inbox, account: account)
      beeline_conv = create(:conversation, account: account, inbox: beeline_inbox)
      t0 = Time.zone.parse('2026-11-26 07:20:00 UTC')
      answered_at = t0 + 2.seconds
      ended_at = t0 + 10.seconds
      common = { account: account, inbox: beeline_inbox, conversation: beeline_conv, provider: 'beeline',
                 from_number: '+77015556677', to_number: '+77085012233' }

      answered = create_call(
        **common, external_call_ref: 'beeline:janus:401:r6-a', started_at: t0, created_at: t0,
                  status: 'completed', answered_at: answered_at, ended_at: ended_at, duration_seconds: 8,
                  metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:r6-p2-a', 'logical_call_group_ref' => 'beeline:janus:401:r6-a' } }
      )
      orig_sib = create_call(
        **common, external_call_ref: 'beeline:janus:402:r6-orig-id1', started_at: t0, created_at: t0, status: 'no_answer',
                  end_reason: Telephony::SiblingLegCloser::END_REASON, answered_at: nil, ended_at: answered_at, duration_seconds: 0,
                  metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:r6-p2-a',
                                              'logical_call_group_ref' => 'beeline:janus:401:r6-a', 'physical_call_id' => 'phys-r6-id1' } }
      )
      missed_id2 = create_call(
        **common, external_call_ref: 'beeline:janus:403:r6-missed-id2', started_at: t0 + 8.seconds, created_at: t0 + 8.seconds,
                  status: 'no_answer', end_reason: 'remote_hangup', answered_at: nil, ended_at: t0 + 8.116.seconds, duration_seconds: 0,
                  metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:r6-p2-b',
                                              'logical_call_group_ref' => 'beeline:janus:403:r6-missed-id2', 'physical_call_id' => 'phys-r6-id2' } }
      )
      boundary_id2 = create_call(
        **common, external_call_ref: 'beeline:janus:404:r6-boundary-id2', started_at: ended_at, created_at: ended_at, status: 'no_answer',
                  end_reason: Telephony::SiblingLegCloser::END_REASON, answered_at: nil, ended_at: ended_at, duration_seconds: 0,
                  metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:r6-p2-a',
                                              'logical_call_group_ref' => 'beeline:janus:401:r6-a', 'physical_call_id' => 'phys-r6-id2' } }
      )

      report = call_report_for(account: account, date: '2026-11-26')
      history = Telephony::LogicalCallHistoryQuery.new(relation: account.telephony_call_sessions, limit: 20).call
      ans_ids = Telephony::OverlappingAnsweredSiblingMatcher.confirmed_group_physical_call_ids([answered, orig_sib, boundary_id2], owner: answered)

      expect(report[:summary]).to include(logical_call_count: 2, answered_count: 1, unanswered_count: 1)
      expect(history.map(&:id)).to contain_exactly(answered.id, missed_id2.id)
      expect(Telephony::OverlappingAnsweredSiblingMatcher.match?(missed_id2, answered)).to be(false)
      expect(
        Telephony::OverlappingAnsweredSiblingMatcher.match?(
          missed_id2, answered, candidate_group_ids: Set['phys-r6-id2'], answered_group_ids: ans_ids
        )
      ).to be(false)
      expect(Telephony::MissedCallCallbackTracker.unanswered_inbound_terminal?(missed_id2)).to be(true)
    end

    it 'never lets a heuristically reconciled ID_2 leg expand the overlap window to merge a separate +8s missed call (QA R6 P1 #2 heuristic)' do
      beeline_inbox = create(:inbox, account: account)
      beeline_conv = create(:conversation, account: account, inbox: beeline_inbox)
      t0 = Time.zone.parse('2026-11-26 07:30:00 UTC')
      answered_at = t0 + 2.seconds
      ended_at = t0 + 12.seconds

      answered = create_call(
        account: account, inbox: beeline_inbox, conversation: beeline_conv, provider: 'beeline',
        external_call_ref: 'beeline:janus:501:r6-no-id-ans',
        started_at: t0, created_at: t0, status: 'completed', answered_at: answered_at, ended_at: ended_at, duration_seconds: 10,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:r6-h-a', 'logical_call_group_ref' => 'beeline:janus:501:r6-no-id-ans' } }
      )
      create_call(
        account: account, inbox: beeline_inbox, conversation: beeline_conv, provider: 'beeline',
        external_call_ref: 'beeline:janus:502:r6-heur-id2',
        started_at: answered_at + 1.second, created_at: answered_at + 1.second, status: 'no_answer',
        end_reason: Telephony::SiblingLegCloser::END_REASON, answered_at: nil, ended_at: answered_at + 1.1.seconds, duration_seconds: 0,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:r6-h-a',
                                    'logical_call_group_ref' => 'beeline:janus:501:r6-no-id-ans',
                                    'physical_call_id' => 'phys-r6-h-id2', 'reconciled_from_terminal' => true,
                                    'reconciled_group_membership' => 'heuristic' } }
      )
      missed_id2 = create_call(
        account: account, inbox: beeline_inbox, conversation: beeline_conv, provider: 'beeline',
        external_call_ref: 'beeline:janus:503:r6-late-8s-id2',
        started_at: answered_at + 8.seconds, created_at: answered_at + 8.seconds, status: 'no_answer', end_reason: 'remote_hangup',
        answered_at: nil, ended_at: answered_at + 8.116.seconds, duration_seconds: 0,
        from_number: '+77015556677', to_number: '+77085012233',
        metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:r6-h-b',
                                    'logical_call_group_ref' => 'beeline:janus:503:r6-late-8s-id2', 'physical_call_id' => 'phys-r6-h-id2' } }
      )

      report = call_report_for(account: account, date: '2026-11-26')
      history = Telephony::LogicalCallHistoryQuery.new(relation: account.telephony_call_sessions, limit: 20).call

      expect(report[:summary]).to include(logical_call_count: 2, answered_count: 1, unanswered_count: 1)
      expect(history.map(&:id)).to contain_exactly(answered.id, missed_id2.id)
      expect(Telephony::OverlappingAnsweredSiblingMatcher.match?(missed_id2, answered)).to be(false)
      expect(Telephony::MissedCallCallbackTracker.unanswered_inbound_terminal?(missed_id2)).to be(true)
    end

    it 'merges confirmed ID_2 leg ended 134ms before answered C into 2/2/0 and keeps ID_3/blank missed calls at 3/2/1 (QA R7 P1 #1)' do
      beeline_inbox = create(:inbox, account: account)
      beeline_conv = create(:conversation, account: account, inbox: beeline_inbox)
      t0 = Time.zone.parse('2026-11-26 06:35:00.000 UTC')
      answered_at = t0 + 44.066.seconds
      common = { account: account, inbox: beeline_inbox, conversation: beeline_conv, provider: 'beeline',
                 from_number: '+77015556677', to_number: '+77085012233' }
      call_a = create_call(
        **common, external_call_ref: 'beeline:janus:601:r7-a', status: 'completed', duration_seconds: 1,
                  created_at: t0, started_at: t0, answered_at: answered_at, ended_at: answered_at + 1.second,
                  metadata: { 'metadata' => { 'logical_call_key' => 'native-sip-group:r7-a', 'logical_call_group_ref' => 'beeline:janus:601:r7-a' } }
      )
      leg_b = create_call(
        **common, external_call_ref: 'beeline:janus:602:r7-b', status: 'no_answer', end_reason: 'remote_hangup', answered_at: nil,
                  duration_seconds: 0, created_at: answered_at + 2.seconds, started_at: answered_at + 2.seconds,
                  ended_at: answered_at + 2.116.seconds,
                  metadata: { 'metadata' => { 'logical_call_key' => 'native-sip-group:r7-b', 'logical_call_group_ref' => 'beeline:janus:602:r7-b',
                                              'physical_call_id' => 'phys-r7-cq-id2' } }
      )
      call_c = create_call(
        **common, external_call_ref: 'beeline:janus:603:r7-c', status: 'completed', duration_seconds: 8,
                  created_at: answered_at + 2.25.seconds, started_at: answered_at + 2.25.seconds,
                  answered_at: answered_at + 2.35.seconds, ended_at: answered_at + 10.seconds,
                  metadata: { 'metadata' => { 'logical_call_key' => 'native-sip-group:r7-c', 'logical_call_group_ref' => 'beeline:janus:603:r7-c',
                                              'physical_call_id' => 'phys-r7-cq-id2' } }
      )

      expect(call_report_for(account: account, date: '2026-11-26')[:summary]).to include(
        logical_call_count: 2, answered_count: 2, unanswered_count: 0
      )
      expect(Telephony::LogicalCallHistoryQuery.new(relation: account.telephony_call_sessions, limit: 20).call.map(&:id)).to contain_exactly(
        call_a.id, call_c.id
      )
      expect(Telephony::MissedCallCallbackTracker.unanswered_inbound_terminal?(leg_b)).to be(false)

      independent_id3 = create_call(
        **common, external_call_ref: 'beeline:janus:604:r7-id3', status: 'no_answer', end_reason: 'remote_hangup', answered_at: nil,
                  duration_seconds: 0, created_at: answered_at + 2.seconds, started_at: answered_at + 2.seconds,
                  ended_at: answered_at + 2.116.seconds,
                  metadata: { 'metadata' => { 'logical_call_key' => 'native-sip-group:r7-id3', 'logical_call_group_ref' => 'beeline:janus:604:r7-id3',
                                              'physical_call_id' => 'phys-r7-cq-id3' } }
      )
      expect(call_report_for(account: account, date: '2026-11-26')[:summary]).to include(
        logical_call_count: 3, answered_count: 2, unanswered_count: 1
      )
      expect(Telephony::MissedCallCallbackTracker.unanswered_inbound_terminal?(independent_id3)).to be(true)
    end
  end
end
