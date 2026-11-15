# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Telephony::Wazo::RingGroupProvisioningService do
  let(:account) { create(:account) }
  let(:connection) do
    create(:telephony_provider_connection, account: account, provider_kind: 'wazo', status: 'active')
  end
  let(:channel) do
    create(:channel_voice, account: account, provider: 'wazo', phone_number: '+77085012233',
                           provider_config: { number_ref: 'altel-did-1', provider_connection_id: connection.id,
                                              routing_mode: 'operator' })
  end
  let(:inbox) { channel.inbox }
  let!(:binding) { Telephony::NumberBinding.sync_from_voice_channel!(channel) }
  let(:user1) { create(:user, account: account, role: :agent) }
  let(:user2) { create(:user, account: account, role: :agent) }
  let!(:profile1) do
    create(:telephony_sip_profile, account: account, inbox: inbox, provider_connection: connection,
                                   user: user1, internal_extension: '1001', status: 'active', enabled: true,
                                   metadata: { 'wazo_user_uuid' => 'wazo-u-1' })
  end
  let!(:profile2) do
    create(:telephony_sip_profile, account: account, inbox: inbox, provider_connection: connection,
                                   user: user2, internal_extension: '1002', status: 'active', enabled: true,
                                   metadata: { 'wazo_user_uuid' => 'wazo-u-2' })
  end
  let(:client) { instance_double(Telephony::Wazo::ApiClient) }
  let(:service) { described_class.new(account: account, inbox: inbox, client: client, sip_context: 'ctx-internal-1') }

  it 'creates a Wazo ring group, syncs all active inbox operator members, binds extension 2001, and routes the DID incall to the group' do
    allow(client).to receive(:groups).and_return([])
    expect(client).to receive(:create_group).with(
      hash_including(
        label: "OneLink Inbox #{inbox.id}",
        ring_strategy: 'all',
        timeout: 45,
        user_timeout: 25,
        retry_delay: 5,
        ring_in_use: false
      )
    ).and_return('id' => 1, 'uuid' => 'grp-uuid-1')

    expect(client).to receive(:update_group_user_members).with(
      'grp-uuid-1',
      [
        { uuid: 'wazo-u-1', priority: 1 },
        { uuid: 'wazo-u-2', priority: 2 }
      ]
    )

    allow(client).to receive(:extensions).and_return([])
    expect(client).to receive(:create_extension).with(hash_including(context: 'ctx-internal-1', exten: '2001')).and_return('id' => 7)
    expect(client).to receive(:associate_group_extension).with('grp-uuid-1', 7)

    allow(client).to receive(:incalls).and_return([
                                                    { 'id' => 1, 'extensions' => [{ 'exten' => '77085012233', 'context' => 'ctx-incall-1' }] }
                                                  ])
    expect(client).to receive(:update_incall).with(1, hash_including(destination: { type: 'group', group_id: 1, ring_time: 45 }))

    result = service.sync!(ring_strategy: 'all', group_extension: '2001')

    expect(connection.reload.metadata).to include('wazo_group_id' => 1, 'wazo_group_extension' => '2001',
                                                  'wazo_incall_context' => 'ctx-incall-1', 'wazo_internal_context' => 'ctx-internal-1')
    expect(result).to eq(
      group_id: 1,
      group_uuid: 'grp-uuid-1',
      group_label: "OneLink Inbox #{inbox.id}",
      ring_strategy: 'all',
      member_user_uuids: %w[wazo-u-1 wazo-u-2],
      group_extension: '2001',
      group_extension_id: 7,
      bound_incall_ids: [1], incall_id: 1, incall_context: 'ctx-incall-1', internal_context: 'ctx-internal-1'
    )
  end

  %w[foreign-user orphan-user].each do |uuid|
    it "refuses #{uuid} before any mutation" do
      create(:telephony_sip_profile, status: 'active', metadata: { 'wazo_user_uuid' => uuid }) if uuid == 'foreign-user'
      connection.update!(metadata: { 'wazo_group_id' => 1 })
      allow(client).to receive(:incalls).and_return([])
      allow(client).to receive(:groups).and_return([{ 'id' => 1, 'uuid' => 'group' }])
      allow(client).to receive(:group).with('group').and_return('members' => { 'users' => [{ 'uuid' => uuid }] })
      expect(client).not_to receive(:update_group)
      expect(client).not_to receive(:create_group)
      expect(client).not_to receive(:update_group_user_members)
      expect { service.sync! }.to raise_error(Telephony::Error) { |error| expect(error.code).to eq('WAZO_GROUP_OWNERSHIP_INVALID') }
    end
  end

  it 'refuses ambiguous DID contexts before writes' do
    allow(client).to receive(:incalls).and_return([
                                                    { 'id' => 1, 'extensions' => [{ 'exten' => binding.phone_number, 'context' => 'one' }] },
                                                    { 'id' => 2, 'extensions' => [{ 'exten' => binding.phone_number, 'context' => 'two' }] }
                                                  ])
    expect(client).not_to receive(:groups)
    expect { service.sync! }.to raise_error(Telephony::Error)
  end

  it 'keeps owned members and chooses the configured incall context when DIDs overlap' do
    connection.update!(metadata: { 'wazo_group_id' => 1, 'wazo_incall_id' => 2, 'wazo_incall_context' => 'owned' })
    allow(client).to receive(:groups).and_return([{ 'id' => 1, 'uuid' => 'group' }])
    allow(client).to receive(:group).with('group').and_return('members' => { 'users' => [{ 'uuid' => 'wazo-u-1' }] })
    allow(client).to receive(:update_group)
    allow(client).to receive(:update_group_user_members)
    allow(client).to receive(:extensions).and_return([{ 'id' => 7, 'exten' => '2001', 'context' => 'ctx-internal-1' }])
    allow(client).to receive(:associate_group_extension)
    allow(client).to receive(:incalls).and_return([
                                                    { 'id' => 2, 'extensions' => [{ 'exten' => binding.phone_number, 'context' => 'foreign' },
                                                                                  { 'exten' => binding.phone_number, 'context' => 'owned' }] },
                                                    { 'id' => 3, 'extensions' => [{ 'exten' => binding.phone_number, 'context' => 'foreign' }] }
                                                  ])
    expect(client).to receive(:update_incall).with(2, anything)
    expect(client).not_to receive(:update_incall).with(3, anything)

    result = service.sync!(group_extension: '2001')

    expect(result[:member_user_uuids]).to contain_exactly(profile1.metadata['wazo_user_uuid'], profile2.metadata['wazo_user_uuid'])
    expect(connection.reload.metadata).to include('wazo_group_id' => 1, 'wazo_group_uuid' => 'group',
                                                  'wazo_group_extension_id' => 7, 'wazo_incall_id' => 2, 'wazo_incall_context' => 'owned')
  end

  it 'validates ambiguous incalls before mutations even with a configured context' do
    connection.update!(metadata: { 'wazo_group_id' => 1, 'wazo_incall_context' => 'owned' })
    allow(client).to receive(:incalls).and_return([1, 2].map do |id|
      { 'id' => id, 'extensions' => [{ 'exten' => binding.phone_number, 'context' => 'owned' }] }
    end)
    expect(client).not_to receive(:create_group)
    expect(client).not_to receive(:update_group)
    expect(client).not_to receive(:update_group_user_members)
    expect { service.sync! }.to raise_error(Telephony::Error)
  end

  it 'refuses a missing configured route before mutations' do
    connection.update!(metadata: { 'wazo_incall_id' => 99, 'wazo_incall_context' => 'owned' })
    allow(client).to receive(:incalls).and_return([])
    expect(client).not_to receive(:groups)
    expect(client).not_to receive(:create_group)
    expect(client).not_to receive(:update_group_user_members)
    expect { service.sync! }.to raise_error(Telephony::Error)
  end
end
