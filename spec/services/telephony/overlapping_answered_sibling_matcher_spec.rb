# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Telephony::OverlappingAnsweredSiblingMatcher do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:number_binding) { create(:telephony_number_binding, account: account, inbox: inbox, provider: 'beeline') }
  let(:caller_number) { '+77015556677' }
  let(:destination_number) { '+77085012233' }
  let(:t0) { Time.zone.parse('2026-11-26 06:34:19 UTC') }
  let(:answered_at) { Time.zone.parse('2026-11-26 06:35:03.066 UTC') }
  let(:completed_at) { Time.zone.parse('2026-11-26 06:38:38.545 UTC') }

  let!(:answered_leg) do
    build_session(
      'beeline:janus:109:session-51099',
      status: 'completed',
      created_at: t0,
      started_at: t0,
      answered_at: answered_at,
      ended_at: completed_at,
      duration_seconds: 215,
      metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:group-a', 'logical_call_group_ref' => 'beeline:janus:108:session-51097' } }
    )
  end

  def build_session(ref, **attrs)
    create(
      :telephony_call_session,
      {
        account: account,
        inbox: inbox,
        number_binding: number_binding,
        conversation: nil,
        contact: nil,
        provider: 'beeline',
        direction: 'inbound',
        external_call_ref: ref,
        from_number: caller_number,
        to_number: destination_number
      }.merge(attrs)
    )
  end

  context 'when the callers have no dialable number' do
    let(:caller_number) { 'unknown' }
    let(:candidate_attrs) do
      { status: 'no_answer', end_reason: 'remote_hangup', from_number: nil,
        started_at: t0 + 0.6.seconds, ended_at: answered_at - 4.seconds }
    end

    before do
      answered_leg.update!(external_call_ref: 'beeline:janus:109:00000001-0000000101-0000000001@sbc.example.test')
    end

    it 'finds an earlier unanswered leg only with the same direct Beeline PBX identity', :aggregate_failures do
      sibling = build_session('beeline:janus:111:00000002-0000000101-0000000002@sbc.example.test', **candidate_attrs)
      other = build_session('beeline:janus:112:00000003-0000000102-0000000003@sbc.example.test', **candidate_attrs)
      opaque = build_session('beeline:janus:113:opaque', **candidate_attrs)

      expect(described_class.find_for(sibling)).to eq(answered_leg)
      expect(described_class.find_for(other)).to be_nil
      expect(described_class.find_for(opaque)).to be_nil
      expect(described_class.find_unanswered_for(answered_leg)).to contain_exactly(sibling)
    end

    it 'does not infer an identity from another leg or match without a confirmed line' do
      candidate = build_session('beeline:janus:111:opaque', **candidate_attrs)
      token = described_class.physical_call_id(answered_leg)
      expect(described_class.match?(candidate, answered_leg, candidate_group_ids: Set[token], answered_group_ids: Set[token])).to be false

      candidate.update!(external_call_ref: 'beeline:janus:111:00000002-0000000101-0000000002@sbc.example.test', number_binding: nil)
      expect(described_class.match?(candidate, answered_leg)).to be false
    end
  end

  it 'matches the exact Case #977 late ring-group leg (created 807ms after answer, ended 116ms later)' do
    late_leg = build_session(
      'beeline:janus:111:session-51102',
      status: 'no_answer',
      end_reason: 'remote_hangup',
      created_at: answered_at + 0.807.seconds,
      started_at: answered_at + 0.807.seconds,
      answered_at: nil,
      ended_at: answered_at + 0.923.seconds,
      duration_seconds: 0,
      metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:group-b', 'logical_call_group_ref' => 'beeline:janus:111:session-51102' } }
    )

    expect(described_class.match?(late_leg, answered_leg)).to be(true)
    expect(described_class.find_for(late_leg)).to eq(answered_leg)
  end

  it 'matches while the answered leg is still in_progress (ended_at nil)' do
    answered_leg.update!(status: 'in_progress', ended_at: nil, duration_seconds: nil)
    late_leg = build_session(
      'beeline:janus:111:session-51102-live',
      status: 'no_answer',
      end_reason: 'remote_hangup',
      created_at: answered_at + 0.807.seconds,
      started_at: answered_at + 0.807.seconds,
      ended_at: answered_at + 0.923.seconds,
      duration_seconds: 0
    )

    expect(described_class.find_for(late_leg)).to eq(answered_leg)
  end

  it 'does not match a genuine 0s missed call that ended BEFORE the answered call started (Case #977 control)' do
    prior_missed = build_session(
      'beeline:janus:111:prior-missed',
      status: 'no_answer',
      end_reason: 'remote_hangup',
      created_at: t0 - 5.seconds,
      started_at: t0 - 5.seconds,
      ended_at: t0 - 4.9.seconds,
      duration_seconds: 0
    )

    expect(described_class.match?(prior_missed, answered_leg)).to be(false)
    expect(described_class.find_for(prior_missed)).to be_nil
  end

  it 'does not match a genuine subsequent missed call AFTER the completed call hung up' do
    later_missed = build_session(
      'beeline:janus:111:later-missed',
      status: 'no_answer',
      end_reason: 'remote_hangup',
      created_at: completed_at + 2.minutes,
      started_at: completed_at + 2.minutes,
      ended_at: completed_at + 2.minutes + 15.seconds,
      duration_seconds: 0
    )

    expect(described_class.match?(later_missed, answered_leg)).to be(false)
    expect(described_class.find_for(later_missed)).to be_nil
  end

  it 'does not match a simultaneous missed call from a different caller or different destination' do
    other_caller = build_session(
      'beeline:janus:111:other-caller',
      from_number: '+77019998877',
      status: 'no_answer',
      created_at: answered_at + 0.5.seconds,
      started_at: answered_at + 0.5.seconds,
      ended_at: answered_at + 0.7.seconds,
      duration_seconds: 0
    )
    other_destination = build_session(
      'beeline:janus:111:other-dest',
      to_number: '+77089990000',
      status: 'no_answer',
      created_at: answered_at + 0.5.seconds,
      started_at: answered_at + 0.5.seconds,
      ended_at: answered_at + 0.7.seconds,
      duration_seconds: 0
    )

    expect(described_class.find_for(other_caller)).to be_nil
    expect(described_class.find_for(other_destination)).to be_nil
  end

  it 'matches an unanswered late leg even when ring duration_seconds is non-zero' do
    late_leg = build_session(
      'beeline:janus:111:session-ring-duration',
      status: 'no_answer',
      end_reason: 'remote_hangup',
      created_at: answered_at - 0.5.seconds,
      started_at: answered_at - 0.5.seconds,
      answered_at: nil,
      ended_at: answered_at + 0.923.seconds,
      duration_seconds: 1
    )

    expect(described_class.match?(late_leg, answered_leg)).to be(true)
    expect(described_class.find_for(late_leg)).to eq(answered_leg)
  end

  it 'never matches wazo:cdr:* sessions heuristically' do
    wazo_inbox = create(:inbox, account: account)
    wazo_binding = create(:telephony_number_binding, account: account, inbox: wazo_inbox, provider: 'wazo')
    wazo_answered = build_session(
      'wazo:janus:109:a',
      provider: 'wazo',
      inbox: wazo_inbox,
      number_binding: wazo_binding,
      status: 'completed',
      created_at: t0,
      started_at: t0,
      answered_at: answered_at,
      ended_at: completed_at,
      duration_seconds: 215
    )
    wazo_cdr = build_session(
      'wazo:cdr:late-1',
      provider: 'wazo',
      inbox: wazo_inbox,
      number_binding: wazo_binding,
      status: 'missed',
      created_at: answered_at + 0.5.seconds,
      started_at: answered_at + 0.5.seconds,
      ended_at: answered_at + 0.7.seconds,
      duration_seconds: 0
    )

    expect(described_class.match?(wazo_cdr, wazo_answered)).to be(false)
    expect(described_class.find_for(wazo_cdr)).to be_nil
  end

  it 'never treats wazo:cdr:* as an answered_target and enforces strict completion boundary (QA R1 P1 #3)' do
    wazo_inbox = create(:inbox, account: account)
    wazo_binding = create(:telephony_number_binding, account: account, inbox: wazo_inbox, provider: 'wazo')
    cdr_start = Time.zone.parse('2026-11-26 06:40:00 UTC')
    cdr_answer = Time.zone.parse('2026-11-26 06:40:05 UTC')
    cdr_end = Time.zone.parse('2026-11-26 06:40:20 UTC')

    wazo_cdr_answered = build_session(
      'wazo:cdr:answered-1',
      provider: 'wazo',
      inbox: wazo_inbox,
      number_binding: wazo_binding,
      status: 'completed',
      created_at: cdr_start,
      started_at: cdr_start,
      answered_at: cdr_answer,
      ended_at: cdr_end,
      duration_seconds: 15
    )
    next_call_missed = build_session(
      'wazo:janus:109:same-second-missed',
      provider: 'wazo',
      inbox: wazo_inbox,
      number_binding: wazo_binding,
      status: 'no_answer',
      end_reason: 'remote_hangup',
      created_at: cdr_end,
      started_at: cdr_end,
      ended_at: cdr_end + 3.seconds,
      duration_seconds: 0
    )

    expect(described_class.answered_target?(wazo_cdr_answered)).to be(false)
    expect(described_class.match?(next_call_missed, wazo_cdr_answered)).to be(false)
    expect(described_class.find_for(next_call_missed)).to be_nil

    # Even for a non-CDR browser answered leg, a new call starting at the exact completion second is separate
    browser_answered = build_session(
      'wazo:janus:108:answered-1',
      provider: 'wazo',
      inbox: wazo_inbox,
      number_binding: wazo_binding,
      status: 'completed',
      created_at: cdr_start,
      started_at: cdr_start,
      answered_at: cdr_answer,
      ended_at: cdr_end,
      duration_seconds: 15
    )

    expect(described_class.match?(next_call_missed, browser_answered)).to be(false)
    expect(described_class.find_for(next_call_missed)).to be_nil
  end

  it 'finds recently closed overlapping unanswered siblings for an answered session via .find_unanswered_for (QA R1 P1 #2)' do
    overlapping = build_session(
      'beeline:janus:111:closed-before-answer-event',
      status: 'no_answer',
      end_reason: 'remote_hangup',
      created_at: answered_at - 1.second,
      started_at: answered_at - 1.second,
      ended_at: answered_at + 0.2.seconds,
      duration_seconds: 1
    )
    unrelated_after = build_session(
      'beeline:janus:111:after-grace',
      status: 'no_answer',
      end_reason: 'remote_hangup',
      created_at: answered_at + 38.seconds,
      started_at: answered_at + 38.seconds,
      ended_at: answered_at + 40.seconds,
      duration_seconds: 2
    )

    expect(described_class.find_unanswered_for(answered_leg)).to eq([overlapping])
    expect(described_class.find_unanswered_for(answered_leg)).not_to include(unrelated_after)
  end

  it 'does not match a +10s redial without physical_call_id while answered.ended_at is still nil (QA R2 P1 #1)' do
    active_answered = build_session(
      'beeline:janus:109:active-no-hangup-yet',
      status: 'in_progress',
      created_at: t0,
      started_at: t0,
      answered_at: answered_at,
      ended_at: nil,
      metadata: { 'metadata' => { 'physical_call_id' => 'phys-r2-1' } }
    )
    redial_no_id = build_session(
      'beeline:janus:111:redial-10s-no-id',
      status: 'no_answer',
      end_reason: 'remote_hangup',
      created_at: answered_at + 10.seconds,
      started_at: answered_at + 10.seconds,
      ended_at: answered_at + 10.5.seconds,
      duration_seconds: 0
    )
    same_phys_leg = build_session(
      'beeline:janus:111:same-phys-10s',
      status: 'no_answer',
      end_reason: 'remote_hangup',
      created_at: answered_at + 10.seconds,
      started_at: answered_at + 10.seconds,
      ended_at: answered_at + 10.5.seconds,
      duration_seconds: 0,
      metadata: { 'metadata' => { 'physical_call_id' => 'phys-r2-1' } }
    )

    expect(described_class.match?(redial_no_id, active_answered)).to be(false)
    expect(described_class.match?(same_phys_leg, active_answered)).to be(true)
  end

  it 'does not match a conflicting physical_call_id against a no-ID answered leg whose group has another physical_call_id (QA R4 P1 #3)' do
    answered_leg.update!(status: 'in_progress', ended_at: nil, duration_seconds: nil)
    build_session(
      'beeline:janus:102:phys-a-sib',
      status: 'no_answer',
      created_at: t0,
      started_at: t0,
      ended_at: answered_at,
      end_reason: 'answered_by_other_operator',
      metadata: {
        'metadata' => {
          'logical_call_key' => 'janus-inbound:group-a',
          'logical_call_group_ref' => 'beeline:janus:108:session-51097',
          'physical_call_id' => 'phys-call-A'
        }
      }
    )
    phys_b_missed = build_session(
      'beeline:janus:103:phys-b-missed',
      status: 'no_answer',
      created_at: t0 + 1.second,
      started_at: t0 + 1.second,
      ended_at: answered_at + 0.5.seconds,
      metadata: {
        'metadata' => {
          'logical_call_key' => 'janus-inbound:group-b',
          'logical_call_group_ref' => 'beeline:janus:103:phys-b-missed',
          'physical_call_id' => 'phys-call-B'
        }
      }
    )

    expect(described_class.match?(phys_b_missed, answered_leg)).to be(false)
    expect(described_class.find_for(phys_b_missed)).to be_nil
    expect(described_class.find_unanswered_for(answered_leg)).not_to include(phys_b_missed)
  end

  it 'uses a closed sibling confirmed physical_call_id to match a +6s late leg against a no-ID answered leg (QA R5 P1)' do
    answered_leg.update!(status: 'in_progress', ended_at: nil, duration_seconds: nil)
    build_session(
      'beeline:janus:102:qa-r5-closed-sib',
      status: 'no_answer',
      created_at: t0,
      started_at: t0,
      ended_at: answered_at,
      end_reason: Telephony::SiblingLegCloser::END_REASON,
      metadata: {
        'metadata' => {
          'logical_call_key' => 'janus-inbound:group-a',
          'logical_call_group_ref' => 'beeline:janus:108:session-51097',
          'physical_call_id' => 'phys-r5-1'
        }
      }
    )
    late_matching = build_session(
      'beeline:janus:102:qa-r5-late-match',
      status: 'no_answer',
      end_reason: 'remote_hangup',
      created_at: answered_at + 6.seconds,
      started_at: answered_at + 6.seconds,
      ended_at: answered_at + 6.116.seconds,
      duration_seconds: 0,
      metadata: {
        'metadata' => {
          'logical_call_key' => 'janus-inbound:late-separate',
          'logical_call_group_ref' => 'beeline:janus:102:qa-r5-late-match',
          'physical_call_id' => 'phys-r5-1'
        }
      }
    )
    late_no_id = build_session(
      'beeline:janus:103:qa-r5-late-no-id',
      status: 'no_answer',
      end_reason: 'remote_hangup',
      created_at: answered_at + 6.seconds,
      started_at: answered_at + 6.seconds,
      ended_at: answered_at + 6.116.seconds,
      duration_seconds: 0
    )

    expect(described_class.match?(late_matching, answered_leg)).to be(true)
    expect(described_class.match?(late_matching, answered_leg,
                                  candidate_group_ids: Set['phys-r5-1'],
                                  answered_group_ids: Set['phys-r5-1'])).to be(true)
    expect(described_class.find_for(late_matching)).to eq(answered_leg)
    expect(described_class.find_unanswered_for(answered_leg)).to include(late_matching)
    expect(described_class.match?(late_no_id, answered_leg)).to be(false)
  end

  it 'excludes heuristically reconciled and post-end legs from confirmed_group_physical_call_ids (QA R6 P1 #1/#2)' do
    answered_leg.update!(status: 'completed', answered_at: t0 + 2.seconds, ended_at: t0 + 10.seconds)
    orig_sib = build_session(
      'beeline:janus:102:r6-orig', status: 'no_answer', created_at: t0, started_at: t0, ended_at: t0 + 2.seconds,
                                   end_reason: Telephony::SiblingLegCloser::END_REASON,
                                   metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:group-a',
                                                               'logical_call_group_ref' => answered_leg.external_call_ref,
                                                               'physical_call_id' => 'phys-id-1',
                                                               'reconciled_from_terminal' => true,
                                                               'reconciled_group_membership' => 'original' } }
    )
    heur_sib = build_session(
      'beeline:janus:103:r6-heur', status: 'no_answer', created_at: t0 + 4.seconds, started_at: t0 + 4.seconds, ended_at: t0 + 4.1.seconds,
                                   end_reason: Telephony::SiblingLegCloser::END_REASON,
                                   metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:group-a',
                                                               'logical_call_group_ref' => answered_leg.external_call_ref,
                                                               'physical_call_id' => 'phys-id-2',
                                                               'reconciled_from_terminal' => true,
                                                               'reconciled_group_membership' => 'heuristic' } }
    )
    boundary_sib = build_session(
      'beeline:janus:104:r6-boundary', status: 'no_answer', created_at: t0 + 10.seconds, started_at: t0 + 10.seconds, ended_at: t0 + 10.seconds,
                                       end_reason: Telephony::SiblingLegCloser::END_REASON,
                                       metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:group-a',
                                                                   'logical_call_group_ref' => answered_leg.external_call_ref,
                                                                   'physical_call_id' => 'phys-id-3' } }
    )

    ids = described_class.confirmed_group_physical_call_ids([answered_leg, orig_sib, heur_sib, boundary_sib], owner: answered_leg)
    expect(ids).to eq(Set['phys-id-1'])
  end

  it 'matches a confirmed physical_call_id leg ended 134ms before the answered leg started, not different/blank IDs (QA R7 P1 #1)' do
    redial_c = build_session(
      'beeline:janus:112:r7-c',
      status: 'completed',
      created_at: answered_at + 2.25.seconds,
      started_at: answered_at + 2.25.seconds,
      answered_at: answered_at + 2.35.seconds,
      ended_at: answered_at + 10.seconds,
      duration_seconds: 8,
      metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:r7-c', 'logical_call_group_ref' => 'beeline:janus:112:r7-c',
                                  'physical_call_id' => 'phys-r7-id-2' } }
    )
    same_id_b = build_session(
      'beeline:janus:111:r7-b-same',
      status: 'no_answer', end_reason: 'remote_hangup',
      created_at: answered_at + 2.seconds, started_at: answered_at + 2.seconds, ended_at: answered_at + 2.116.seconds, duration_seconds: 0,
      metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:r7-b', 'logical_call_group_ref' => 'beeline:janus:111:r7-b-same',
                                  'physical_call_id' => 'phys-r7-id-2' } }
    )
    other_id_b = build_session(
      'beeline:janus:113:r7-b-id3',
      status: 'no_answer', end_reason: 'remote_hangup',
      created_at: answered_at + 2.seconds, started_at: answered_at + 2.seconds, ended_at: answered_at + 2.116.seconds, duration_seconds: 0,
      metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:r7-id3', 'logical_call_group_ref' => 'beeline:janus:113:r7-b-id3',
                                  'physical_call_id' => 'phys-r7-id-3' } }
    )
    blank_id_b = build_session(
      'beeline:janus:114:r7-b-blank',
      status: 'no_answer', end_reason: 'remote_hangup',
      created_at: answered_at + 2.seconds, started_at: answered_at + 2.seconds, ended_at: answered_at + 2.116.seconds, duration_seconds: 0
    )

    expect(described_class.match?(same_id_b, redial_c)).to be(true)
    expect(described_class.find_for(same_id_b)).to eq(redial_c)
    expect(described_class.match?(other_id_b, redial_c)).to be(false)
    expect(described_class.match?(blank_id_b, redial_c)).to be(false)
  end
end
