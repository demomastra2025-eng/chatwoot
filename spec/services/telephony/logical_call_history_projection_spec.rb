# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Telephony::LogicalCallHistoryProjection do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:number_binding) { create(:telephony_number_binding, account: account, inbox: inbox) }
  let(:now) { Time.zone.parse('2026-12-10 10:00:00 UTC') }

  def build_leg(attrs)
    create(:telephony_call_session, { account: account, inbox: inbox, number_binding: number_binding }.merge(attrs))
  end

  it 'preserves logical grouping parity between compact_select + candidate_window and full select' do
    root_leg = build_leg(
      provider: 'beeline', direction: 'inbound', status: 'no_answer', external_call_ref: 'beeline:janus:1:root',
      from_number: '+77015550101', to_number: '+77010000001', started_at: now - 30.minutes, created_at: now - 30.minutes,
      metadata: { 'metadata' => { 'logical_call_key' => "\t\n\v", 'logical_call_group_ref' => 'beeline:janus:1:root',
                                  'physical_call_id' => 12.5, 'route_reason' => 'broadcast' },
                  'last_payload' => { 'logical_call_key' => 'vgrp-key-1v', 'huge_blob' => 'x' * 5_000 } }
    )
    answered_leg = build_leg(
      provider: 'beeline', direction: 'inbound', status: 'completed', external_call_ref: 'beeline:janus:2:ans',
      from_number: '+77015550101', to_number: '+77010000001', started_at: now - 29.minutes, answered_at: now - 28.minutes,
      ended_at: now - 26.minutes, duration_seconds: 120, created_at: now - 29.minutes,
      metadata: { 'metadata' => { 'logical_call_key' => 'vgrp-key-1v', 'logical_call_group_ref' => 'beeline:janus:1:root' },
                  'last_payload' => { 'huge_blob' => 'y' * 5_000 } }
    )

    win_from = now - 1.hour
    scope = account.telephony_call_sessions
    cands = Reports::CallsQuery.in_start_window(scope, win_from, now)
    full_groups = Telephony::LogicalCallHistoryQuery.new(
      relation: scope, candidate_relation: cands, include_group_siblings: true, include_canonical_group_siblings: true, limit: 100
    ).call_with_groups
    compact_groups = Telephony::LogicalCallHistoryQuery.new(
      relation: scope, candidate_relation: cands, include_group_siblings: true, include_canonical_group_siblings: true,
      compact_select: true, candidate_window: [win_from, now], limit: 100
    ).call_with_groups

    expect(compact_groups.size).to eq(1)
    expect(compact_groups.first[:representative].id).to eq(answered_leg.id)
    expect(compact_groups.first[:representative].id).to eq(full_groups.first[:representative].id)
    expect(compact_groups.first[:sessions].map(&:id)).to contain_exactly(root_leg.id, answered_leg.id)
    projected_root = compact_groups.first[:sessions].find { |s| s.id == root_leg.id }
    expect(projected_root.metadata.dig('metadata', 'physical_call_id')).to eq(12.5)
    expect(projected_root.metadata.dig('metadata', 'logical_call_key')).to eq('vgrp-key-1v')
    expect(compact_groups.first[:representative].metadata['last_payload']).to be_nil
  end

  it 'loads answered_at siblings whose started_at preceded the candidate window' do
    win_from = now - 1.hour
    early_answered = build_leg(
      provider: 'beeline', direction: 'inbound', status: 'completed', external_call_ref: 'beeline:early:1',
      from_number: '+77015550222', to_number: '+77010000001',
      started_at: win_from - 90.minutes, answered_at: win_from + 10.seconds, created_at: win_from - 90.minutes
    )
    missed_in_window = build_leg(
      provider: 'beeline', direction: 'inbound', status: 'no_answer', external_call_ref: 'beeline:win:2',
      from_number: '+77015550222', to_number: '+77010000001',
      started_at: win_from + 15.seconds, created_at: win_from + 15.seconds
    )

    scope = account.telephony_call_sessions
    cands = Reports::CallsQuery.in_start_window(scope, win_from, now)
    groups = Telephony::LogicalCallHistoryQuery.new(
      relation: scope, candidate_relation: cands, include_group_siblings: true, include_canonical_group_siblings: true,
      compact_select: true, candidate_window: [win_from, now], limit: 100
    ).call_with_groups

    expect(groups.size).to eq(1)
    expect(groups.first[:representative].id).to eq(early_answered.id)
    expect(groups.first[:sessions].map(&:id)).to contain_exactly(early_answered.id, missed_in_window.id)
  end

  it 'loads boundary canonical siblings outside candidate_window via coalesce condition' do
    earlier_leg = build_leg(
      provider: 'wazo', direction: 'inbound', status: 'completed', external_call_ref: 'wazo:leg:1',
      from_number: '+77015550199', started_at: now - 3.hours, answered_at: now - 3.hours + 5.seconds, created_at: now - 3.hours,
      metadata: { 'history_handoff' => { 'group_ref' => 'handoff-boundary-1' } }
    )
    in_window_leg = build_leg(
      provider: 'wazo', direction: 'inbound', status: 'no_answer', external_call_ref: 'wazo:leg:2',
      from_number: '+77015550199', started_at: now - 10.minutes, created_at: now - 10.minutes,
      metadata: { 'history_handoff' => { 'group_ref' => 'handoff-boundary-1' } }
    )

    win_from = now - 1.hour
    scope = account.telephony_call_sessions
    cands = Reports::CallsQuery.in_start_window(scope, win_from, now)
    groups = Telephony::LogicalCallHistoryQuery.new(
      relation: scope, candidate_relation: cands, include_group_siblings: true, include_canonical_group_siblings: true,
      compact_select: true, candidate_window: [win_from, now], limit: 100
    ).call_with_groups

    expect(groups.size).to eq(1)
    expect(groups.first[:representative].id).to eq(earlier_leg.id)
    expect(groups.first[:sessions].map(&:id)).to contain_exactly(earlier_leg.id, in_window_leg.id)
  end
end
