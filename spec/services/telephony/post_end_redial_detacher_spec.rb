# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Telephony::PostEndRedialDetacher do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:binding) { create(:telephony_number_binding, account: account, inbox: inbox, provider: 'beeline', phone_number: '+77085012233') }
  let(:t0) { Time.zone.parse('2026-11-26 06:34:19 UTC') }
  let(:answered_at) { Time.zone.parse('2026-11-26 06:35:03.066 UTC') }
  let(:ended_at) { answered_at + 1.second }
  let(:group_key) { 'janus-inbound:owner-group-1' }
  let(:owner_ref) { 'beeline:janus:109:owner-1' }

  let!(:owner) do
    create(
      :telephony_call_session,
      account: account, inbox: inbox, number_binding: binding, provider: 'beeline', direction: 'inbound',
      status: 'completed', external_call_ref: owner_ref, from_number: '+77015556677', to_number: '+77085012233',
      started_at: t0, created_at: t0, answered_at: answered_at, ended_at: ended_at,
      metadata: { 'metadata' => { 'logical_call_key' => group_key, 'logical_call_group_ref' => owner_ref, 'physical_call_id' => 'phys-1' } }
    )
  end

  def create_suppressed_leg(ref, started_at:, profile_id: 111, physical_call_id: nil, extra_route: {})
    route = {
      'logical_call_key' => group_key, 'call_group_key' => group_key, 'logical_call_group_ref' => owner_ref,
      'answered_call_ref' => owner_ref, 'source' => Telephony::SiblingLegCloser::END_REASON,
      'target_sip_profile_id' => profile_id, 'physical_call_id' => physical_call_id
    }.merge(extra_route).compact

    create(
      :telephony_call_session,
      account: account, inbox: inbox, number_binding: binding, provider: 'beeline', direction: 'inbound',
      status: 'no_answer', external_call_ref: ref, from_number: '+77015556677', to_number: '+77085012233',
      started_at: started_at, created_at: started_at, ended_at: started_at, ended_by: 'system',
      end_reason: Telephony::SiblingLegCloser::END_REASON,
      metadata: { 'metadata' => route }
    )
  end

  describe '.detach!' do
    it 'detaches multi-operator post-end redial legs into one shared standalone group and is idempotent' do
      leg1 = create_suppressed_leg('beeline:janus:111:redial-a', started_at: answered_at + 2.seconds, profile_id: 111)
      leg2 = create_suppressed_leg('beeline:janus:112:redial-b', started_at: answered_at + 2.1.seconds, profile_id: 112)

      detached = described_class.detach!(owner)

      expect(detached.map { |entry| [entry[:session].id, entry[:state]] }).to eq([[leg1.id, :ringing], [leg2.id, :ringing]])
      expect([leg1.reload, leg2.reload]).to all(have_attributes(status: 'ringing', end_reason: nil, ended_at: nil))
      expect([leg1.logical_call_key, leg2.logical_call_key].uniq).to eq([leg1.logical_call_key])
      expect(leg1.logical_call_key).not_to eq(group_key)
      expect([leg1.logical_call_group_ref, leg2.logical_call_group_ref]).to all(eq(leg1.external_call_ref))
      expect(described_class.detach!(owner)).to eq([])
    end

    it 'never detaches a genuine pre-end late leg (#977) or a leg with a confirmed matching physical_call_id' do
      pre_end_leg = create_suppressed_leg('beeline:janus:111:case977-pre-end', started_at: answered_at + 0.807.seconds)
      same_phys = create_suppressed_leg('beeline:janus:112:same-phys', started_at: answered_at + 2.seconds, physical_call_id: 'phys-1')

      expect(described_class.detach!(owner)).to eq([])
      expect(pre_end_leg.reload.end_reason).to eq(Telephony::SiblingLegCloser::END_REASON)
      expect(same_phys.reload.end_reason).to eq(Telephony::SiblingLegCloser::END_REASON)
    end

    it 'returns :terminal with the saved browser_terminal_report when a redial already ended before Call 1 hangup arrived' do
      leg = create_suppressed_leg(
        'beeline:janus:111:redial-ended',
        started_at: answered_at + 2.seconds,
        extra_route: {
          'browser_terminal_report' => {
            'status' => 'no_answer', 'reason' => 'remote_hangup',
            'ended_at' => (answered_at + 2.5.seconds).iso8601(3), 'ended_by' => 'user:42'
          }
        }
      )

      detached = described_class.detach!(owner)

      expect(detached.size).to eq(1)
      expect(detached.first).to include(session: leg, state: :terminal)
      expect(detached.first[:terminal_report]).to include('status' => 'no_answer', 'reason' => 'remote_hangup', 'ended_by' => 'user:42')
      expect(leg.reload.logical_call_key).not_to eq(group_key)
    end

    it 'returns :terminal for a leg reconciled from a terminal event even when original_end_reason is blank' do
      leg = create_suppressed_leg(
        'beeline:janus:111:reconciled-no-reason',
        started_at: answered_at + 2.seconds,
        extra_route: { 'reconciled_from_terminal' => true }
      )
      leg.update!(ended_at: answered_at + 2.5.seconds)

      detached = described_class.detach!(owner)

      expect(detached.size).to eq(1)
      expect(detached.first).to include(session: leg, state: :terminal)
      expect(detached.first[:terminal_report]).to include('status' => 'no_answer', 'ended_at' => (answered_at + 2.5.seconds).iso8601(3))
    end

    it 'assigns distinct group keys to non-overlapping sequential missed redials on different profiles (QA R4 P1 #2)' do
      redial1 = create_suppressed_leg(
        'beeline:janus:111:seq-1',
        started_at: answered_at + 2.seconds,
        profile_id: 111,
        extra_route: { 'reconciled_from_terminal' => true }
      )
      redial1.update!(ended_at: answered_at + 2.384.seconds)

      redial2 = create_suppressed_leg(
        'beeline:janus:112:seq-2',
        started_at: answered_at + 3.seconds,
        profile_id: 112,
        extra_route: { 'reconciled_from_terminal' => true }
      )
      redial2.update!(ended_at: answered_at + 3.384.seconds)

      detached = described_class.detach!(owner)

      expect(detached.size).to eq(2)
      expect(redial1.reload.logical_call_key).not_to eq(redial2.reload.logical_call_key)
      expect([redial1.logical_call_key, redial2.logical_call_key]).to all(satisfy { |key| key != group_key })
      expect(redial1.logical_call_group_ref).to eq(redial1.external_call_ref)
      expect(redial2.logical_call_group_ref).to eq(redial2.external_call_ref)
    end

    it 'still groups simultaneously ringing sibling legs of the same missed redial into one group' do
      leg1 = create_suppressed_leg(
        'beeline:janus:111:sim-1',
        started_at: answered_at + 2.seconds,
        profile_id: 111,
        extra_route: { 'reconciled_from_terminal' => true }
      )
      leg1.update!(ended_at: answered_at + 2.384.seconds)

      leg2 = create_suppressed_leg(
        'beeline:janus:112:sim-2',
        started_at: answered_at + 2.05.seconds,
        profile_id: 112,
        extra_route: { 'reconciled_from_terminal' => true }
      )
      leg2.update!(ended_at: answered_at + 2.384.seconds)

      described_class.detach!(owner)

      expect(leg1.reload.logical_call_key).to eq(leg2.reload.logical_call_key)
      expect(leg1.logical_call_key).not_to eq(group_key)
    end

    it 'keeps a post-end suppressed leg attached when its physical_call_id matches a pre-end closed sibling of a no-ID owner (QA R5 P1)' do
      owner.update!(metadata: { 'metadata' => { 'logical_call_key' => group_key, 'logical_call_group_ref' => owner_ref } })
      create_suppressed_leg('beeline:janus:110:pre-end-sib', started_at: t0, profile_id: 110, physical_call_id: 'phys-r5-group')
      late_same_id = create_suppressed_leg(
        'beeline:janus:110:post-end-same-id', started_at: answered_at + 6.seconds, profile_id: 110, physical_call_id: 'phys-r5-group'
      )

      expect(described_class.detach!(owner)).to eq([])
      expect(late_same_id.reload.end_reason).to eq(Telephony::SiblingLegCloser::END_REASON)
      expect(late_same_id.logical_call_key).to eq(group_key)
    end

    it 'still detaches post-end redial legs carrying a different or blank physical_call_id, and never lets post-end legs self-confirm' do
      owner.update!(metadata: { 'metadata' => { 'logical_call_key' => group_key, 'logical_call_group_ref' => owner_ref } })
      create_suppressed_leg('beeline:janus:110:pre-end-no-id', started_at: t0, profile_id: 110)
      redial1 = create_suppressed_leg(
        'beeline:janus:111:post-end-id2-a', started_at: answered_at + 2.seconds, profile_id: 111, physical_call_id: 'phys-call-2'
      )
      redial2 = create_suppressed_leg(
        'beeline:janus:112:post-end-id2-b', started_at: answered_at + 2.1.seconds, profile_id: 112, physical_call_id: 'phys-call-2'
      )

      detached = described_class.detach!(owner)

      expect(detached.map { |entry| entry[:session].id }).to contain_exactly(redial1.id, redial2.id)
      expect(redial1.reload.logical_call_key).to eq(redial2.reload.logical_call_key)
      expect(redial1.logical_call_key).not_to eq(group_key)
    end

    it 'ignores a pre-end heuristically reconciled leg when resolving owner_physical_ids so post-end ID_2 still detaches (QA R6 P1 #1)' do
      owner.update!(metadata: { 'metadata' => { 'logical_call_key' => group_key, 'logical_call_group_ref' => owner_ref } })
      create_suppressed_leg(
        'beeline:janus:110:pre-end-heur',
        started_at: ended_at - 0.1.seconds, profile_id: 110, physical_call_id: 'phys-call-2',
        extra_route: { 'reconciled_from_terminal' => true, 'reconciled_group_membership' => 'heuristic' }
      )
      post_end_c = create_suppressed_leg(
        'beeline:janus:111:post-end-id2-c',
        started_at: ended_at + 0.15.seconds, profile_id: 111, physical_call_id: 'phys-call-2'
      )

      detached = described_class.detach!(owner)

      expect(detached.map { |entry| entry[:session].id }).to eq([post_end_c.id])
      expect(post_end_c.reload).to have_attributes(status: 'ringing', end_reason: nil)
      expect(post_end_c.logical_call_key).not_to eq(group_key)
    end

    it 're-attaches a detached terminal leg with confirmed ID_2 to an existing answered redial group (QA R7 P1 #1)' do
      owner.update!(metadata: { 'metadata' => { 'logical_call_key' => group_key, 'logical_call_group_ref' => owner_ref } })
      leg_b = create_suppressed_leg(
        'beeline:janus:111:r7-b',
        started_at: answered_at + 2.seconds, profile_id: 111, physical_call_id: 'phys-r7-id-2',
        extra_route: { 'reconciled_from_terminal' => true, 'reconciled_group_membership' => 'heuristic', 'original_end_reason' => 'remote_hangup' }
      )
      leg_b.update!(ended_at: answered_at + 2.116.seconds)

      leg_c = create(
        :telephony_call_session,
        account: account, inbox: inbox, number_binding: binding, provider: 'beeline', direction: 'inbound',
        status: 'in_progress', external_call_ref: 'beeline:janus:112:r7-c',
        from_number: '+77015556677', to_number: '+77085012233',
        created_at: answered_at + 2.25.seconds, started_at: answered_at + 2.25.seconds, answered_at: answered_at + 2.35.seconds,
        metadata: { 'metadata' => { 'logical_call_key' => 'native-sip-group:r7-c', 'logical_call_group_ref' => 'beeline:janus:112:r7-c',
                                    'physical_call_id' => 'phys-r7-id-2', 'target_sip_profile_id' => 112 } }
      )

      detached = described_class.detach!(owner)
      described_class.finalize!(detached)

      expect(detached.size).to eq(1)
      expect(detached.first).to include(session: leg_b, state: :reattached_answered, target_owner: leg_c)
      expect(leg_b.reload).to have_attributes(status: 'no_answer', end_reason: Telephony::SiblingLegCloser::END_REASON, duration_seconds: 0)
      expect(leg_b.logical_call_key).to eq('native-sip-group:r7-c')
      expect(leg_b.logical_call_group_ref).to eq('beeline:janus:112:r7-c')
      expect(leg_b.metadata.dig('metadata', 'answered_call_ref')).to eq(leg_c.external_call_ref)
      expect(leg_b.metadata.dig('metadata', 'reconciled_group_membership')).to eq('confirmed_physical_id')
    end

    it 're-attaches a legacy reconciled_from_terminal leg with ID_2 and keeps different/blank IDs standalone (QA R7 P1 #1 controls)' do
      owner.update!(metadata: { 'metadata' => { 'logical_call_key' => group_key, 'logical_call_group_ref' => owner_ref } })
      legacy_b = create_suppressed_leg(
        'beeline:janus:111:r7-legacy-b',
        started_at: answered_at + 2.seconds, profile_id: 111, physical_call_id: 'phys-r7-leg-id-2',
        extra_route: { 'reconciled_from_terminal' => true }
      )
      legacy_b.update!(ended_at: answered_at + 2.116.seconds)

      other_id3 = create_suppressed_leg(
        'beeline:janus:113:r7-other-id3',
        started_at: answered_at + 2.02.seconds, profile_id: 113, physical_call_id: 'phys-r7-id-3',
        extra_route: { 'reconciled_from_terminal' => true, 'reconciled_group_membership' => 'heuristic' }
      )
      other_id3.update!(ended_at: answered_at + 2.116.seconds)

      create(
        :telephony_call_session,
        account: account, inbox: inbox, number_binding: binding, provider: 'beeline', direction: 'inbound',
        status: 'completed', external_call_ref: 'beeline:janus:112:r7-leg-c',
        from_number: '+77015556677', to_number: '+77085012233',
        created_at: answered_at + 2.25.seconds, started_at: answered_at + 2.25.seconds,
        answered_at: answered_at + 2.35.seconds, ended_at: answered_at + 8.seconds,
        metadata: { 'metadata' => { 'logical_call_key' => 'native-sip-group:r7-leg-c', 'logical_call_group_ref' => 'beeline:janus:112:r7-leg-c',
                                    'physical_call_id' => 'phys-r7-leg-id-2', 'target_sip_profile_id' => 112 } }
      )

      detached = described_class.detach!(owner)
      by_id = detached.index_by { |entry| entry[:session].id }

      expect(by_id[legacy_b.id][:state]).to eq(:reattached_answered)
      expect(legacy_b.reload.logical_call_key).to eq('native-sip-group:r7-leg-c')
      expect(legacy_b.metadata.dig('metadata', 'reconciled_group_membership')).to eq('confirmed_physical_id')
      expect(by_id[other_id3.id][:state]).to eq(:terminal)
      expect(other_id3.reload.logical_call_key).not_to eq('native-sip-group:r7-leg-c')
      expect(other_id3.logical_call_key).not_to eq(group_key)
    end

    def create_terminal_unanswered_target(ref, physical_call_id:, **overrides)
      create(
        :telephony_call_session,
        {
          account: account, inbox: inbox, number_binding: binding, provider: 'beeline', direction: 'inbound',
          status: 'no_answer', end_reason: 'remote_hangup', external_call_ref: ref,
          from_number: '+77015556677', to_number: '+77085012233',
          created_at: answered_at + 2.seconds, started_at: answered_at + 2.seconds, ended_at: answered_at + 2.116.seconds,
          metadata: { 'metadata' => { 'logical_call_key' => "native-sip-group:#{ref}", 'logical_call_group_ref' => ref,
                                      'physical_call_id' => physical_call_id, 'target_sip_profile_id' => 112 }.compact }
        }.merge(overrides)
      )
    end

    it 're-attaches a detached terminal leg to a terminal-unanswered ID_2 group without duplicating the card (QA R8 P1)' do
      contact = create(:contact, account: account, phone_number: '+77015556677')
      conv = create(:conversation, account: account, inbox: inbox, contact: contact)
      owner.update!(metadata: { 'metadata' => { 'logical_call_key' => group_key, 'logical_call_group_ref' => owner_ref } })
      target_b = create_terminal_unanswered_target(
        'beeline:janus:112:r8-target-b', physical_call_id: 'phys-r8-id-2', conversation: conv, contact: contact
      )
      existing_card = create(:message, account: account, inbox: inbox, conversation: conv, content_type: :voice_call,
                                       source_id: target_b.voice_call_source_id, content_attributes: { data: { status: 'no_answer' } })
      leg_c = create_suppressed_leg(
        'beeline:janus:111:r8-detached-c',
        started_at: answered_at + 2.1.seconds, profile_id: 111, physical_call_id: 'phys-r8-id-2',
        extra_route: { 'reconciled_from_terminal' => true, 'reconciled_group_membership' => 'heuristic',
                       'original_end_reason' => 'remote_hangup' }
      )
      leg_c.update!(ended_at: answered_at + 2.5.seconds, conversation: conv, contact: contact,
                    metadata: leg_c.metadata.merge('history_handoff' => { 'group_ref' => owner_ref }))
      stray_card = create(:message, account: account, inbox: inbox, conversation: conv, content_type: :voice_call,
                                    source_id: leg_c.voice_call_source_id, content_attributes: { data: { status: 'no_answer' } })

      detached = described_class.detach!(owner)
      described_class.finalize!(detached)

      expect(detached.first).to include(session: leg_c, state: :reattached_terminal_unanswered, target_session: target_b)
      expect(leg_c.reload).to have_attributes(
        status: 'no_answer', end_reason: 'remote_hangup', duration_seconds: 0,
        logical_call_key: target_b.logical_call_key, logical_call_group_ref: target_b.external_call_ref
      )
      expect(leg_c.metadata['metadata']).to include('reconciled_group_membership' => 'confirmed_physical_id')
      expect(leg_c.metadata.dig('metadata', 'answered_call_ref')).to be_nil
      expect(leg_c.metadata['history_handoff']).to be_nil
      expect(conv.reload.messages.voice_calls.pluck(:id)).to eq([existing_card.id])
      expect(Message.exists?(stray_card.id)).to be(false)
    end

    it 'emits one missed-call card and callback entry when re-attaching into a terminal-unanswered group with no card yet (QA R8 edge)' do
      contact = create(:contact, account: account, phone_number: '+77015556677')
      conv = create(:conversation, account: account, inbox: inbox, contact: contact)
      owner.update!(metadata: { 'metadata' => { 'logical_call_key' => group_key, 'logical_call_group_ref' => owner_ref } })
      target_b = create_terminal_unanswered_target(
        'beeline:janus:112:r8-nocard-b', physical_call_id: 'phys-r8-nocard', conversation: conv, contact: contact
      )
      leg_c = create_suppressed_leg(
        'beeline:janus:111:r8-nocard-c',
        started_at: answered_at + 2.1.seconds, profile_id: 111, physical_call_id: 'phys-r8-nocard',
        extra_route: { 'reconciled_from_terminal' => true, 'reconciled_group_membership' => 'heuristic',
                       'original_end_reason' => 'remote_hangup' }
      )
      leg_c.update!(ended_at: answered_at + 2.5.seconds, conversation: conv, contact: contact)

      detached = described_class.detach!(owner)
      described_class.finalize!(detached)

      expect(detached.first).to include(session: leg_c, state: :reattached_terminal_unanswered, target_session: target_b)
      expect(conv.reload.messages.voice_calls.count).to eq(1)
      expect(Telephony::MissedCallCallbackTracker.waiting_for_callback?(conv)).to be(true)
    end

    it 'never cross-attaches terminal-unanswered groups with ID_3, blank, wazo:cdr, janus-server, or other inbox (QA R8 controls)' do
      other_inbox = create(:inbox, account: account)
      other_binding = create(:telephony_number_binding, account: account, inbox: other_inbox, provider: 'beeline')
      owner.update!(metadata: { 'metadata' => { 'logical_call_key' => group_key, 'logical_call_group_ref' => owner_ref } })
      t_id3 = create_terminal_unanswered_target('beeline:janus:112:r8-neg-id3', physical_call_id: 'phys-r8-id-3')
      t_blank = create_terminal_unanswered_target('beeline:janus:113:r8-neg-blank', physical_call_id: nil)
      t_cdr = create_terminal_unanswered_target('wazo:cdr:r8-neg-cdr', physical_call_id: 'phys-r8-neg-id2')
      t_srv = create_terminal_unanswered_target('beeline:janus-server:r8-neg-srv', physical_call_id: 'phys-r8-neg-id2')
      t_inbox = create_terminal_unanswered_target(
        'beeline:janus:114:r8-neg-inbox', physical_call_id: 'phys-r8-neg-id2', inbox: other_inbox, number_binding: other_binding
      )
      leg_c = create_suppressed_leg(
        'beeline:janus:111:r8-neg-c',
        started_at: answered_at + 2.1.seconds, profile_id: 111, physical_call_id: 'phys-r8-neg-id2',
        extra_route: { 'reconciled_from_terminal' => true, 'reconciled_group_membership' => 'heuristic' }
      )
      leg_c.update!(ended_at: answered_at + 2.5.seconds)

      detached = described_class.detach!(owner)

      expect(detached.first[:state]).to eq(:terminal)
      forbidden_keys = [group_key] + [t_id3, t_blank, t_cdr, t_srv, t_inbox].map(&:logical_call_key)
      expect(forbidden_keys).not_to include(leg_c.reload.logical_call_key)
    end

    it 'prefers answered over active over terminal-unanswered targets and enforces account isolation (QA R8 tier precedence)' do
      other_account = create(:account)
      other_inbox = create(:inbox, account: other_account)
      owner.update!(metadata: { 'metadata' => { 'logical_call_key' => group_key, 'logical_call_group_ref' => owner_ref } })
      create_terminal_unanswered_target(
        'beeline:janus:119:r8-other-acct', physical_call_id: 'phys-r8-tier',
                                           account: other_account, inbox: other_inbox, number_binding: nil
      )
      t_term = create_terminal_unanswered_target('beeline:janus:112:r8-tier-term', physical_call_id: 'phys-r8-tier')
      leg_c = create_suppressed_leg(
        'beeline:janus:111:r8-tier-c',
        started_at: answered_at + 2.1.seconds, profile_id: 111, physical_call_id: 'phys-r8-tier',
        extra_route: { 'reconciled_from_terminal' => true, 'reconciled_group_membership' => 'heuristic' }
      )
      leg_c.update!(ended_at: answered_at + 2.5.seconds)

      expect(Telephony::PostEndRedialDetacher::ConfirmedGroupFinder.find([leg_c], owner: owner)).to eq(type: :terminal_unanswered, session: t_term)

      t_active = create_terminal_unanswered_target(
        'beeline:janus:113:r8-tier-active', physical_call_id: 'phys-r8-tier', status: 'ringing', end_reason: nil, ended_at: nil
      )
      expect(Telephony::PostEndRedialDetacher::ConfirmedGroupFinder.find([leg_c], owner: owner)).to eq(type: :active, session: t_active)

      t_answered = create_terminal_unanswered_target(
        'beeline:janus:114:r8-tier-ans', physical_call_id: 'phys-r8-tier', status: 'completed', end_reason: nil,
                                         answered_at: answered_at + 2.3.seconds, ended_at: answered_at + 8.seconds
      )
      expect(Telephony::PostEndRedialDetacher::ConfirmedGroupFinder.find([leg_c], owner: owner)).to eq(type: :answered, session: t_answered)
    end
  end
end
