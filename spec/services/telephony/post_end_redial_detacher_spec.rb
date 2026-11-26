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
  end
end
