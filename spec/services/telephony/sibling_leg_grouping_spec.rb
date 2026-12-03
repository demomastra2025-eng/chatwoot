require 'rails_helper'

RSpec.describe Telephony::SiblingLegGrouping do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:number_binding) { create(:telephony_number_binding, account: account, inbox: inbox, provider: 'beeline') }
  let(:caller_number) { '+70000000001' }
  let(:now) { Time.zone.parse('2026-10-05 07:30:40 UTC') }

  def create_leg(ref, created_at:, **attributes)
    create(
      :telephony_call_session,
      { account: account, inbox: inbox, conversation: nil, contact: nil, number_binding: nil, provider: 'beeline',
        direction: 'inbound', status: 'ringing', external_call_ref: ref, from_number: caller_number,
        to_number: '+70000000099',
        created_at: created_at }.merge(attributes)
    )
  end

  def route(profile_id, group_ref: nil)
    { 'metadata' => { 'target_sip_profile_id' => profile_id, 'logical_call_group_ref' => group_ref }.compact }
  end

  def root_leg(call_ref: 'beeline:janus:new-leg', **overrides)
    described_class.root_leg(number_binding: number_binding, caller_number: caller_number, call_ref: call_ref, now: now, **overrides)
  end

  describe '.applies?' do
    it 'covers per-operator inbound legs only' do
      expect(described_class.applies?(provider: 'beeline')).to be(true)
      expect(described_class.applies?(provider: 'beeline', direction: 'outbound')).to be(false)
      expect(described_class.applies?(provider: 'sipuni')).to be(true)
      expect(described_class.applies?(provider: 'sipuni', direction: 'outbound')).to be(false)
    end
  end

  describe '.root_leg' do
    context 'when the caller number is hidden' do
      let(:caller_number) { 'anonymous' }
      let(:ref) { 'beeline:janus:2:00000002-0000000101-0000000002@sbc.example.test' }

      it 'reads a legacy Beeline Call-ID without physical ID metadata' do
        first = create_leg('beeline:janus:1:00000001-0000000101-0000000001@sbc.example.test',
                           created_at: now - 1.second, number_binding: number_binding)

        expect(root_leg(call_ref: ref)).to eq(first)
      end

      it 'does not match the same token on a different account, inbox or confirmed destination' do
        foreign_account = create(:account)
        foreign_inbox = create(:inbox, account: foreign_account)
        foreign_binding = create(:telephony_number_binding, account: foreign_account, inbox: foreign_inbox, provider: 'beeline')
        other_inbox = create(:inbox, account: account)
        other_binding = create(:telephony_number_binding, account: account, inbox: other_inbox, provider: 'beeline')
        create_leg('beeline:janus:1:00000001-0000000101-0000000001@sbc.example.test',
                   created_at: now - 1.second, account: foreign_account, inbox: foreign_inbox, number_binding: foreign_binding)
        create_leg('beeline:janus:3:00000003-0000000101-0000000003@sbc.example.test',
                   created_at: now - 1.second, inbox: other_inbox, number_binding: other_binding)
        create_leg('beeline:janus:4:00000004-0000000101-0000000004@sbc.example.test',
                   created_at: now - 1.second, number_binding: number_binding)

        expect(root_leg(call_ref: ref, destination_number: '+70000000098')).to be_nil
      end

      it 'requires a real physical ID for an opaque SIP reference' do
        first = create_leg('beeline:janus:1:opaque-ref', created_at: now - 1.second, number_binding: number_binding,
                                                         metadata: { 'metadata' => { 'physical_call_id' => 'pbx-explicit-42' } })

        expect(root_leg).to be_nil
        expect(root_leg(physical_call_id: 'pbx-explicit-42')).to eq(first)
        expect(root_leg(physical_call_id: 'pbx-explicit-43')).to be_nil
      end

      it 'rejects malformed Call-IDs and placeholders instead of using them as group evidence' do
        metadata = { 'metadata' => { 'physical_call_id' => 'unknown' } }
        create_leg('beeline:janus:1:1-0000000101-1@sbc.example.test',
                   created_at: now - 1.second, number_binding: number_binding, metadata: metadata)

        expect(root_leg(call_ref: 'beeline:janus:2:2-0000000101-2@sbc.example.test')).to be_nil
        expect(root_leg(physical_call_id: 'unknown')).to be_nil
        expect(root_leg(physical_call_id: true)).to be_nil
      end

      it 'does not extend the grouping window when only a newer sibling is in range' do
        first_ref = 'beeline:janus:1:00000001-0000000101-0000000001@sbc.example.test'
        create_leg(first_ref, created_at: now - 121.seconds, number_binding: number_binding)
        create_leg('beeline:janus:3:00000003-0000000101-0000000003@sbc.example.test',
                   created_at: now - 1.second, number_binding: number_binding, metadata: route(3, group_ref: first_ref))

        expect(root_leg(call_ref: ref)).to be_nil
      end
    end

    it 'is nil for the first leg of a call' do
      expect(root_leg).to be_nil
    end

    it 'returns the oldest leg of the same caller on the same channel' do
      first = create_leg('beeline:janus:1:a', created_at: now - 3.seconds)
      create_leg('beeline:janus:2:b', created_at: now - 2.seconds)

      expect(root_leg).to eq(first)
    end

    it 'is nil for the oldest leg itself when its report is retried' do
      create_leg('beeline:janus:1:a', created_at: now - 3.seconds)
      create_leg('beeline:janus:2:b', created_at: now - 2.seconds)

      expect(root_leg(call_ref: 'beeline:janus:1:a')).to be_nil
    end

    it 'points a retried later leg at the oldest leg' do
      first = create_leg('beeline:janus:1:a', created_at: now - 3.seconds)
      create_leg('beeline:janus:2:b', created_at: now - 2.seconds)

      expect(root_leg(call_ref: 'beeline:janus:2:b')).to eq(first)
    end

    it 'matches the caller by its digits, whatever the notation' do
      first = create_leg('beeline:janus:1:a', created_at: now - 2.seconds, from_number: '70000000001')

      expect(root_leg(caller_number: 'sip:+70000000001@pbx.example.test')).to eq(first)
    end

    it 'ignores legs of another caller, another channel, another provider and outbound legs' do
      create_leg('beeline:janus:1:a', created_at: now - 2.seconds, from_number: '+70000000002')
      create_leg('beeline:janus:2:b', created_at: now - 2.seconds, inbox: create(:inbox, account: account))
      create_leg('sipuni:janus:3:c', created_at: now - 2.seconds, provider: 'sipuni')
      create_leg('beeline:janus:4:d', created_at: now - 2.seconds, direction: 'outbound')
      create_leg('beeline:janus-server:5:e', created_at: now - 2.seconds)

      expect(root_leg).to be_nil
    end

    it 'does not merge a call that started longer ago than the sibling window' do
      create_leg('beeline:janus:1:a', created_at: now - described_class::SIBLING_LEG_WINDOW - 1.second)

      expect(root_leg).to be_nil
    end

    it 'does not merge two calls of the same client when the first is over' do
      create_leg('beeline:janus:1:a', created_at: now - 8.seconds, status: 'cancelled')

      expect(root_leg).to be_nil
    end

    it 'never counts a leg that is already over, however recent: a caller who dials again has a call of its own' do
      create_leg('beeline:janus:1:a', created_at: now - 2.seconds, status: 'cancelled')
      create_leg('beeline:janus:2:b', created_at: now - 1.second, status: 'no_answer')

      expect(root_leg).to be_nil
    end

    it 'joins the oldest leg that is still open and passes over the ones that are over' do
      create_leg('beeline:janus:1:a', created_at: now - 4.seconds, status: 'rejected')
      open_leg = create_leg('beeline:janus:2:b', created_at: now - 3.seconds)
      create_leg('beeline:janus:3:c', created_at: now - 2.seconds)

      expect(root_leg).to eq(open_leg)
    end

    context 'when the destination of the legs differs' do
      it 'never groups a leg that was dialled to another number' do
        create_leg('beeline:janus:1:a', created_at: now - 2.seconds, to_number: '+70000000098')

        expect(root_leg(destination_number: '+70000000099')).to be_nil
      end

      it 'groups legs of the same destination, whatever its notation' do
        first = create_leg('beeline:janus:1:a', created_at: now - 2.seconds, to_number: 'sip:+70000000099@pbx.example.test')

        expect(root_leg(destination_number: '70000000099')).to eq(first)
      end

      it 'never groups a leg that belongs to another number binding of the channel' do
        other_binding = create(:telephony_number_binding, account: account, inbox: create(:inbox, account: account), provider: 'beeline')
        create_leg('beeline:janus:1:a', created_at: now - 2.seconds, number_binding: other_binding)

        expect(root_leg).to be_nil
      end

      it 'does not constrain the destination when the new leg does not report one' do
        first = create_leg('beeline:janus:1:a', created_at: now - 2.seconds, to_number: '+70000000098')

        expect(root_leg).to eq(first)
      end
    end

    context 'when the same operator profile already has a leg of the group' do
      it 'treats a repeated leg of one operator profile as a call of its own' do
        create_leg('beeline:janus:1:a', created_at: now - 3.seconds, metadata: route(11))

        expect(root_leg(operator_profile_id: 11)).to be_nil
      end

      it 'still groups legs of different operator profiles (the genuine call to N operators)' do
        first = create_leg('beeline:janus:1:a', created_at: now - 3.seconds, metadata: route(11))
        create_leg('beeline:janus:2:b', created_at: now - 2.seconds, metadata: route(12, group_ref: 'beeline:janus:1:a'))

        expect(root_leg(operator_profile_id: 13)).to eq(first)
      end

      it 'joins the call that does not have the operator profile yet and passes over the one that has' do
        create_leg('beeline:janus:1:a', created_at: now - 6.seconds, metadata: route(11, group_ref: 'beeline:janus:1:a'))
        create_leg('beeline:janus:2:b', created_at: now - 5.seconds, metadata: route(12, group_ref: 'beeline:janus:1:a'))
        second_call = create_leg('beeline:janus:3:c', created_at: now - 2.seconds, metadata: route(11, group_ref: 'beeline:janus:3:c'))

        expect(root_leg(operator_profile_id: 12)).to eq(second_call)
      end

      it 'keeps the retried report of a leg in its own group' do
        first = create_leg('beeline:janus:1:a', created_at: now - 3.seconds, metadata: route(11, group_ref: 'beeline:janus:1:a'))
        create_leg('beeline:janus:2:b', created_at: now - 2.seconds, metadata: route(12, group_ref: 'beeline:janus:1:a'))

        expect(root_leg(call_ref: 'beeline:janus:2:b', operator_profile_id: 12)).to eq(first)
        expect(root_leg(call_ref: 'beeline:janus:1:a', operator_profile_id: 11)).to be_nil
      end
    end

    it 'keeps an unanswered leg of a long ringing call in the group until the window ends' do
      first = create_leg('beeline:janus:1:a', created_at: now - 18.seconds)

      expect(root_leg).to eq(first)
    end

    context 'when an operator already claimed or answered a call without confirmed physical_call_id (Case #977 / QA R3)' do
      it 'keeps a post-answer leg beyond SIBLING_LEG_WINDOW separate without physical_call_id so live redials stay ringing' do
        create_leg(
          'beeline:janus:109:a',
          created_at: now - 44.873.seconds,
          status: 'in_progress',
          answered_at: now - 0.807.seconds,
          metadata: route(109, group_ref: 'beeline:janus:108:root')
        )

        expect(root_leg(operator_profile_id: 111)).to be_nil
      end

      it 'keeps a repeating-profile leg separate without physical_call_id even when its prior leg in the group already closed' do
        create_leg(
          'beeline:janus:109:short-answered',
          created_at: now - 4.seconds,
          status: 'in_progress',
          answered_at: now - 2.seconds,
          metadata: route(109, group_ref: 'beeline:janus:109:short-answered')
        )
        create_leg(
          'beeline:janus:111:short-closed',
          created_at: now - 4.seconds,
          status: 'no_answer',
          ended_at: now - 2.seconds,
          end_reason: 'answered_by_other_operator',
          metadata: route(111, group_ref: 'beeline:janus:109:short-answered')
        )

        expect(root_leg(operator_profile_id: 111)).to be_nil
      end

      it 'joins beyond SIBLING_LEG_WINDOW and for a repeating profile when physical_call_id matches' do
        answered = create_leg(
          'beeline:janus:111:a',
          created_at: now - 3.minutes,
          status: 'in_progress',
          answered_at: now - 1.second,
          metadata: {
            'metadata' => {
              'target_sip_profile_id' => 111,
              'logical_call_group_ref' => 'beeline:janus:108:root',
              'physical_call_id' => 'phys-call-977'
            }
          }
        )

        expect(root_leg(operator_profile_id: 111, physical_call_id: 'phys-call-977')).to eq(answered)
      end

      it 'does not merge a late leg into a call that has been in progress for many minutes without physical_call_id' do
        create_leg(
          'beeline:janus:109:old-active',
          created_at: now - 10.minutes,
          status: 'in_progress',
          answered_at: now - 9.minutes,
          metadata: route(109, group_ref: 'beeline:janus:109:old-active')
        )

        expect(root_leg(operator_profile_id: 111)).to be_nil
      end
    end

    context 'when an active answered call is beyond the 5-second heuristic post-answer window (QA R2 P1 #1)' do
      let!(:answered) do
        create_leg(
          'beeline:janus:109:short-redial-window',
          created_at: now - 54.seconds,
          status: 'in_progress',
          answered_at: now - 10.seconds,
          metadata: {
            'metadata' => {
              'target_sip_profile_id' => 109,
              'logical_call_group_ref' => 'beeline:janus:109:short-redial-window',
              'physical_call_id' => 'phys-call-r2'
            }
          }
        )
      end

      it 'does not join a redial at +10s after answer without physical_call_id' do
        expect(root_leg(operator_profile_id: 111)).to be_nil
      end

      it 'joins at +10s after answer when physical_call_id matches' do
        expect(root_leg(operator_profile_id: 111, physical_call_id: 'phys-call-r2')).to eq(answered)
      end

      it 'does not join even inside the 5s window when physical_call_id conflicts' do
        answered.update!(answered_at: now - 2.seconds)
        expect(root_leg(operator_profile_id: 111, physical_call_id: 'phys-call-other')).to be_nil
      end
    end

    context 'when Call 1 is owned inside SIBLING_LEG_WINDOW without confirmed physical_call_id (QA R4 P1 #1)' do
      let!(:answered) do
        create_leg(
          'beeline:janus:109:fast-answered',
          created_at: now - 4.seconds,
          status: 'in_progress',
          answered_at: now - 2.seconds,
          metadata: {
            'metadata' => {
              'target_sip_profile_id' => 109,
              'logical_call_group_ref' => 'beeline:janus:109:fast-answered',
              'physical_call_id' => 'phys-fast-1'
            }
          }
        )
      end

      it 'keeps a brand-new profile redial separate without confirmed physical_call_id' do
        expect(root_leg(operator_profile_id: 111)).to be_nil
      end

      it 'does not join through an unclosed ringing sibling of an already-owned group without confirmed physical_call_id' do
        create_leg(
          'beeline:janus:108:unclosed-sibling',
          created_at: now - 4.seconds,
          status: 'ringing',
          metadata: route(108, group_ref: 'beeline:janus:109:fast-answered')
        )

        expect(root_leg(operator_profile_id: 111)).to be_nil
      end

      it 'joins immediately when physical_call_id matches' do
        expect(root_leg(operator_profile_id: 111, physical_call_id: 'phys-fast-1')).to eq(answered)
      end
    end

    context 'when an earliest no-ID leg shares a group with a confirmed physical_call_id leg (QA R4 P1 #3)' do
      let!(:no_id_root) do
        create_leg(
          'beeline:janus:101:no-id-root',
          created_at: now - 3.seconds,
          metadata: {
            'metadata' => {
              'target_sip_profile_id' => 101,
              'logical_call_key' => 'janus-inbound:group-a',
              'logical_call_group_ref' => 'beeline:janus:101:no-id-root'
            }
          }
        )
      end

      before do
        create_leg(
          'beeline:janus:102:phys-a',
          created_at: now - 2.seconds,
          metadata: {
            'metadata' => {
              'target_sip_profile_id' => 102,
              'logical_call_key' => 'janus-inbound:group-a',
              'logical_call_group_ref' => 'beeline:janus:101:no-id-root',
              'physical_call_id' => 'phys-call-A'
            }
          }
        )
      end

      it 'does not attach a leg with a different confirmed physical_call_id to the no-ID root' do
        expect(root_leg(operator_profile_id: 103, physical_call_id: 'phys-call-B')).to be_nil
      end

      it 'joins another leg with the same confirmed physical_call_id to that group' do
        expect(root_leg(operator_profile_id: 103, physical_call_id: 'phys-call-A')).to eq(no_id_root)
      end

      it 'prefers a group with confirmed matching physical_call_id over an older unconfirmed no-ID group' do
        phys_b_root = create_leg(
          'beeline:janus:104:phys-b-root',
          created_at: now - 1.second,
          metadata: {
            'metadata' => {
              'target_sip_profile_id' => 104,
              'logical_call_key' => 'janus-inbound:group-b',
              'logical_call_group_ref' => 'beeline:janus:104:phys-b-root',
              'physical_call_id' => 'phys-call-B'
            }
          }
        )
        other_no_id = create_leg(
          'beeline:janus:105:older-no-id',
          created_at: now - 5.seconds,
          metadata: {
            'metadata' => {
              'target_sip_profile_id' => 105,
              'logical_call_key' => 'janus-inbound:group-other',
              'logical_call_group_ref' => 'beeline:janus:105:older-no-id'
            }
          }
        )

        expect(other_no_id).to be_present
        expect(root_leg(operator_profile_id: 106, physical_call_id: 'phys-call-B')).to eq(phys_b_root)
      end
    end

    context 'when an active answered call is beyond the 30-second post-answer window (QA R1 P1 #1)' do
      let!(:answered) do
        create_leg(
          'beeline:janus:109:delayed-hangup',
          created_at: now - 43.seconds,
          status: 'in_progress',
          answered_at: now - 38.seconds,
          metadata: {
            'metadata' => {
              'target_sip_profile_id' => 109,
              'logical_call_group_ref' => 'beeline:janus:109:delayed-hangup',
              'physical_call_id' => 'phys-call-1'
            }
          }
        )
      end

      it 'does not join a redial at +38s after answer by caller number alone when hangup is delayed' do
        expect(root_leg(operator_profile_id: 111)).to be_nil
      end

      it 'does not join at +38s after answer when physical_call_id differs' do
        expect(root_leg(operator_profile_id: 111, physical_call_id: 'phys-call-2')).to be_nil
      end

      it 'joins beyond 30s after answer only when physical_call_id matches' do
        expect(root_leg(operator_profile_id: 111, physical_call_id: 'phys-call-1')).to eq(answered)
      end
    end

    context 'when confirmed physical_call_id is only on a closed sibling of an active no-ID answered leg (QA R5 P1)' do
      let(:group_key) { 'janus-inbound:qa-r5-group' }
      let(:answered_ref) { 'beeline:janus:109:qa-r5-answered' }

      let!(:answered) do
        create_leg(
          answered_ref,
          created_at: now - 50.066.seconds,
          status: 'in_progress',
          answered_at: now - 6.seconds,
          metadata: {
            'metadata' => {
              'target_sip_profile_id' => 109,
              'logical_call_key' => group_key,
              'logical_call_group_ref' => answered_ref
            }
          }
        )
      end

      let!(:closed_sibling) do
        create_leg(
          'beeline:janus:110:qa-r5-closed-sib',
          created_at: now - 50.066.seconds,
          status: 'no_answer',
          ended_at: now - 6.seconds,
          end_reason: Telephony::SiblingLegCloser::END_REASON,
          metadata: {
            'metadata' => {
              'target_sip_profile_id' => 110,
              'logical_call_key' => group_key,
              'logical_call_group_ref' => answered_ref,
              'answered_call_ref' => answered_ref,
              'physical_call_id' => 'phys-r5-1'
            }
          }
        )
      end

      it 'joins a late leg on an already-participating profile beyond 20s when physical_call_id matches the closed sibling' do
        expect(closed_sibling).to be_present
        expect(root_leg(operator_profile_id: 110, physical_call_id: 'phys-r5-1')).to eq(answered)
      end

      it 'does not join a late leg carrying a different physical_call_id or no physical_call_id' do
        expect(closed_sibling).to be_present
        expect(root_leg(operator_profile_id: 111, physical_call_id: 'phys-r5-other')).to be_nil
        expect(root_leg(operator_profile_id: 111)).to be_nil
      end
    end

    context 'when a ringing group spans across the 20-second window boundary' do
      let(:group_key) { 'janus-inbound:cross-boundary-r5' }
      let(:root_ref) { 'beeline:janus:101:old-phys-a' }

      it 'does not bridge a conflicting physical_call_id into a no-ID leg whose older root carries another ID' do
        create_leg(
          root_ref,
          created_at: now - 25.seconds,
          status: 'ringing',
          metadata: {
            'metadata' => {
              'target_sip_profile_id' => 101,
              'logical_call_key' => group_key,
              'logical_call_group_ref' => root_ref,
              'physical_call_id' => 'phys-call-A'
            }
          }
        )
        create_leg(
          'beeline:janus:102:recent-no-id',
          created_at: now - 10.seconds,
          status: 'ringing',
          metadata: {
            'metadata' => {
              'target_sip_profile_id' => 102,
              'logical_call_key' => group_key,
              'logical_call_group_ref' => root_ref
            }
          }
        )

        expect(root_leg(operator_profile_id: 103, physical_call_id: 'phys-call-B')).to be_nil
      end
    end

    context 'when a leg with ID_2 was heuristically reconciled to an active no-ID answered group (QA R6 P1 #1)' do
      let(:group_key) { 'janus-inbound:qa-r6-heur' }
      let(:answered_ref) { 'beeline:janus:109:qa-r6-ans' }

      def create_heuristically_reconciled_leg(ref, membership: 'heuristic', created_offset: 2.seconds)
        route = {
          'target_sip_profile_id' => 110, 'logical_call_key' => group_key,
          'logical_call_group_ref' => answered_ref, 'answered_call_ref' => answered_ref,
          'physical_call_id' => 'phys-r6-id2', 'reconciled_from_terminal' => true
        }
        route['reconciled_group_membership'] = membership if membership.present?
        create_leg(
          ref, created_at: now - created_offset, status: 'no_answer', ended_at: now - created_offset + 0.1.seconds,
               end_reason: Telephony::SiblingLegCloser::END_REASON, metadata: { 'metadata' => route }
        )
      end

      it 'never treats a heuristically reconciled leg as a confirmed ID source beyond 20s or within 20s' do
        create_leg(
          answered_ref, created_at: now - 46.seconds, status: 'in_progress', answered_at: now - 2.25.seconds,
                        metadata: { 'metadata' => { 'target_sip_profile_id' => 109, 'logical_call_key' => group_key,
                                                    'logical_call_group_ref' => answered_ref } }
        )
        create_heuristically_reconciled_leg('beeline:janus:110:qa-r6-heur-b', membership: 'heuristic', created_offset: 0.25.seconds)
        expect(root_leg(operator_profile_id: 111, physical_call_id: 'phys-r6-id2')).to be_nil

        # Legacy reconciled_from_terminal without membership key is also treated as heuristic inside 20s
        short_ref = 'beeline:janus:108:qa-r6-short-ans'
        create_leg(
          short_ref, created_at: now - 5.seconds, status: 'in_progress', answered_at: now - 2.seconds,
                     metadata: { 'metadata' => { 'target_sip_profile_id' => 108, 'logical_call_key' => 'janus-inbound:short-r6',
                                                 'logical_call_group_ref' => short_ref } }
        )
        create_leg(
          'beeline:janus:112:qa-r6-legacy-heur', created_at: now - 1.second, status: 'no_answer', ended_at: now - 0.9.seconds,
                                                 end_reason: Telephony::SiblingLegCloser::END_REASON,
                                                 metadata: { 'metadata' => { 'target_sip_profile_id' => 112,
                                                                             'logical_call_key' => 'janus-inbound:short-r6',
                                                                             'logical_call_group_ref' => short_ref,
                                                                             'physical_call_id' => 'phys-r6-short-id2',
                                                                             'reconciled_from_terminal' => true } }
        )
        expect(root_leg(operator_profile_id: 113, physical_call_id: 'phys-r6-short-id2')).to be_nil
      end

      it 'still uses an original sibling marked reconciled_group_membership=original as a confirmed ID source' do
        answered = create_leg(
          answered_ref, created_at: now - 46.seconds, status: 'in_progress', answered_at: now - 6.seconds,
                        metadata: { 'metadata' => { 'target_sip_profile_id' => 109, 'logical_call_key' => group_key,
                                                    'logical_call_group_ref' => answered_ref } }
        )
        create_heuristically_reconciled_leg('beeline:janus:110:qa-r6-orig-sib', membership: 'original', created_offset: 46.seconds)

        expect(root_leg(operator_profile_id: 111, physical_call_id: 'phys-r6-id2')).to eq(answered)
      end

      it 'loads confirmed owner groups in a single batched query regardless of closed sibling count (QA R6 P2 #1)' do
        answered = create_leg(
          answered_ref, created_at: now - 50.seconds, status: 'in_progress', answered_at: now - 6.seconds,
                        metadata: { 'metadata' => { 'target_sip_profile_id' => 109, 'logical_call_key' => group_key,
                                                    'logical_call_group_ref' => answered_ref } }
        )
        8.times do |idx|
          create_leg(
            "beeline:janus:#{120 + idx}:batch-sib", created_at: now - 50.seconds, status: 'no_answer', ended_at: now - 6.seconds,
                                                    end_reason: Telephony::SiblingLegCloser::END_REASON,
                                                    metadata: { 'metadata' => { 'target_sip_profile_id' => 120 + idx,
                                                                                'logical_call_key' => group_key,
                                                                                'logical_call_group_ref' => answered_ref,
                                                                                'physical_call_id' => 'phys-batch-1' } }
          )
        end

        selects = 0
        counter = ->(_n, _s, _f, _id, payload) { selects += 1 if payload[:sql].include?('telephony_call_sessions') && payload[:name] != 'SCHEMA' }
        found = ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') do
          root_leg(operator_profile_id: 130, physical_call_id: 'phys-batch-1')
        end

        expect(found).to eq(answered)
        expect(selects).to be <= 3
      end
    end
  end

  describe '.group_key and .group_ref' do
    it 'reuses the key and group ref the root leg already has' do
      route = { 'logical_call_key' => 'janus-inbound:abc', 'logical_call_group_ref' => 'beeline:janus:0:z' }
      root = create_leg('beeline:janus:1:a', created_at: now, metadata: { 'metadata' => route })

      expect(described_class.group_key(root)).to eq('janus-inbound:abc')
      expect(described_class.group_ref(root)).to eq('beeline:janus:0:z')
    end

    it 'derives the same key from the root leg for every caller when it has none' do
      root = create_leg('beeline:janus:1:a', created_at: now)

      expect(described_class.group_key(root)).to start_with('native-sip-group:')
      expect(described_class.group_key(root)).to eq(described_class.group_key(root.reload))
      expect(described_class.group_ref(root)).to eq('beeline:janus:1:a')
    end
  end

  describe '.late_leg_decision?' do
    it 'is true for an operator decision and for a reject (a busy operator)' do
      expect(described_class.late_leg_decision?(action: 'operator')).to be(true)
      expect(described_class.late_leg_decision?('action' => 'reject', 'reason' => 'target_operator_busy')).to be(true)
    end

    it 'is false for an AI decision and for no decision' do
      expect(described_class.late_leg_decision?(action: 'ai')).to be(false)
      expect(described_class.late_leg_decision?({})).to be(false)
    end
  end

  describe '.owner_leg' do
    let(:group_metadata) { { 'metadata' => { 'logical_call_key' => 'janus-inbound:one-call', 'logical_call_group_ref' => 'beeline:janus:1:a' } } }
    let!(:first) { create_leg('beeline:janus:1:a', created_at: now - 3.seconds, metadata: group_metadata) }
    let!(:second) { create_leg('beeline:janus:2:b', created_at: now - 2.seconds, metadata: group_metadata) }

    it 'is nil while the call rings for everybody' do
      expect(described_class.owner_leg(first)).to be_nil
    end

    it 'is the leg an operator claimed' do
      second.update!(status: 'connecting')

      expect(described_class.owner_leg(first)).to eq(second)
    end

    it 'is the leg an operator answered' do
      second.update!(status: 'in_progress', answered_at: Time.current)

      expect(described_class.owner_leg(first)).to eq(second)
    end

    it 'counts the leg that is asked about' do
      first.update!(status: 'connecting')

      expect(described_class.owner_leg(first)).to eq(first)
    end

    it 'skips the leg that is being admitted' do
      first.update!(status: 'connecting')

      expect(described_class.owner_leg(first, except: first)).to be_nil
    end

    it 'is nil when the leg that owned the call is over' do
      second.update!(status: 'completed', answered_at: Time.current, ended_at: Time.current)

      expect(described_class.owner_leg(first)).to be_nil
    end

    it 'ignores a claim on a call of another group' do
      other_group = { 'logical_call_key' => 'janus-inbound:other', 'logical_call_group_ref' => 'beeline:janus:3:c' }
      create_leg('beeline:janus:3:c', created_at: now - 1.second, status: 'connecting', metadata: { 'metadata' => other_group })

      expect(described_class.owner_leg(first)).to be_nil
    end
  end

  describe 'Wazo terminal CDR leg join protection (Case #988 R1)' do
    let(:wazo_binding) { create(:telephony_number_binding, account: account, inbox: inbox, provider: 'wazo') }

    def create_wazo_cdr_leg(ref, status: 'missed', conv_id: 'wazo-conv-1', answered_at: nil)
      create(
        :telephony_call_session,
        account: account,
        inbox: inbox,
        number_binding: wazo_binding,
        provider: 'wazo',
        direction: 'inbound',
        status: status,
        external_call_ref: ref,
        from_number: caller_number,
        to_number: wazo_binding.phone_number,
        started_at: now - 10.seconds,
        answered_at: answered_at,
        ended_at: now - 2.seconds,
        metadata: { 'metadata' => { 'wazo_cdr_ref' => ref, 'wazo_conversation_id' => conv_id }.compact }
      )
    end

    it 'never joins a terminal wazo:cdr:* leg when incoming browser leg has no physical_call_id or mismatched physical_call_id' do
      create_wazo_cdr_leg('wazo:cdr:finished-1', status: 'missed', conv_id: 'conv-1')

      expect(
        described_class.root_leg(number_binding: wazo_binding, caller_number: caller_number, call_ref: 'wazo:janus:1:new', now: now)
      ).to be_nil
      expect(
        described_class.root_leg(
          number_binding: wazo_binding, caller_number: caller_number, call_ref: 'wazo:janus:1:new',
          physical_call_id: 'conv-different', now: now
        )
      ).to be_nil
    end

    it 'joins an unanswered missed wazo:cdr:* leg only when both legs carry identical non-blank physical_call_id, and never joins completed calls' do
      missed_cdr = create_wazo_cdr_leg('wazo:cdr:conv-same', status: 'missed', conv_id: 'conv-same')
      expect(
        described_class.root_leg(
          number_binding: wazo_binding, caller_number: caller_number, call_ref: 'wazo:janus:1:late',
          physical_call_id: 'conv-same', now: now
        )
      ).to eq(missed_cdr)

      missed_cdr.update!(status: 'completed', answered_at: now - 8.seconds)
      expect(
        described_class.root_leg(
          number_binding: wazo_binding, caller_number: caller_number, call_ref: 'wazo:janus:1:after-complete',
          physical_call_id: 'conv-same', now: now
        )
      ).to be_nil
    end
  end

  describe 'heuristic reconciliation traversal isolation (QA R7 P1 #2)' do
    it 'never bridges a live sibling C to A through a heuristically reconciled leg B (new and legacy markers)' do
      owner_a = create_leg(
        'beeline:janus:1:r7-a',
        status: 'in_progress', created_at: now - 44.seconds, started_at: now - 44.seconds, answered_at: now - 4.seconds,
        metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:r7-a', 'logical_call_group_ref' => 'beeline:janus:1:r7-a' } }
      )
      heur_b = create_leg(
        'beeline:janus:2:r7-b',
        status: 'no_answer', end_reason: Telephony::SiblingLegCloser::END_REASON,
        created_at: now - 2.seconds, started_at: now - 2.seconds, ended_at: now - 1.884.seconds,
        metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:r7-a', 'logical_call_group_ref' => 'beeline:janus:1:r7-a',
                                    'answered_call_ref' => owner_a.external_call_ref, 'physical_call_id' => 'phys-r7-p2',
                                    'reconciled_from_terminal' => true, 'reconciled_group_membership' => 'heuristic' } }
      )
      live_c = create_leg(
        'beeline:janus:3:r7-c',
        status: 'ringing', created_at: now - 1.9.seconds, started_at: now - 1.9.seconds,
        metadata: { 'metadata' => { 'logical_call_key' => 'janus-inbound:r7-b', 'logical_call_group_ref' => heur_b.external_call_ref,
                                    'physical_call_id' => 'phys-r7-p2' } }
      )

      expect(live_c.logical_group_sessions.map(&:id)).to eq([live_c.id])
      expect(live_c.canonical_logical_call_session).to eq(live_c)
      expect(owner_a.logical_group_sessions.map(&:id)).to contain_exactly(owner_a.id, heur_b.id)

      # Legacy marker without reconciled_group_membership behaves identically
      meta = heur_b.metadata.deep_dup
      meta['metadata'].delete('reconciled_group_membership')
      heur_b.update!(metadata: meta)

      expect(live_c.reload.logical_group_sessions.map(&:id)).to eq([live_c.id])
      expect(owner_a.reload.logical_group_sessions.map(&:id)).to contain_exactly(owner_a.id, heur_b.id)
    end
  end
end
