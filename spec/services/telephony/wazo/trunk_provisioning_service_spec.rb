# frozen_string_literal: true

require 'spec_helper'
require 'active_support/all'

module Telephony
end

module Telephony::Wazo
end

require_relative '../../../../app/services/telephony/wazo/api_client'
require_relative '../../../../app/services/telephony/wazo/trunk_provisioning_service'

RSpec.describe Telephony::Wazo::TrunkProvisioningService do
  let(:client) { instance_double(Telephony::Wazo::ApiClient) }
  let(:service) do
    described_class.new(
      client: client,
      incall_context: 'ctx-incall-1',
      outcall_context: 'ctx-outcall-1'
    )
  end

  it 'provisions a SIP trunk endpoint, trunk, outcall dial patterns, and incall DID routing in Wazo' do
    allow(client).to receive(:sip_endpoints).and_return([])
    expect(client).to receive(:create_sip_endpoint).with(
      hash_including(
        name: 'trunk_19995550101',
        endpoint_section_options: array_including(
          %w[from_user synthetic-login],
          ['from_domain', 'astpbx.tele2.kz'],
          %w[transport transport-udp],
          %w[trust_id_inbound yes]
        )
      )
    ).and_return('uuid' => 'ep-trunk-1')

    allow(client).to receive(:trunks).and_return([])
    expect(client).to receive(:create_trunk).with(hash_including(context: 'ctx-incall-1')).and_return('id' => 10)
    expect(client).to receive(:associate_trunk_sip_endpoint).with(10, 'ep-trunk-1')

    allow(client).to receive(:outcalls).and_return([])
    expect(client).to receive(:create_outcall).and_return('id' => 20)
    expect(client).to receive(:associate_outcall_trunks).with(20, [10])

    allow(client).to receive(:extensions).and_return([])
    expect(client).to receive(:create_extension).with(context: 'ctx-outcall-1', exten: '_7XXXXXXXXXX').and_return('id' => 101)
    expect(client).to receive(:create_extension).with(context: 'ctx-outcall-1', exten: '_+7XXXXXXXXXX').and_return('id' => 102)
    expect(client).to receive(:create_extension).with(context: 'ctx-outcall-1', exten: '_8XXXXXXXXXX').and_return('id' => 103)
    expect(client).to receive(:create_extension).with(context: 'ctx-outcall-1', exten: '_007XXXXXXXXXX').and_return('id' => 105)
    expect(client).to receive(:associate_outcall_extension).with(20, 105, hash_including(strip_digits: 2, external_prefix: ''))
    expect(client).to receive(:associate_outcall_extension).with(20, 101, hash_including(caller_id: '19995550101', strip_digits: 0))
    expect(client).to receive(:associate_outcall_extension).with(20, 102, hash_including(caller_id: '19995550101', strip_digits: 1))
    expect(client).to receive(:associate_outcall_extension).with(20, 103,
                                                                 hash_including(caller_id: '19995550101', strip_digits: 1, external_prefix: '7'))

    allow(client).to receive(:incalls).and_return([])
    expect(client).to receive(:create_incall).with(
      destination: { type: 'user', user_id: 3, ring_time: 45 },
      description: 'OneLink DID 19995550101'
    ).and_return('id' => 30)
    expect(client).to receive(:create_extension).with(context: 'ctx-incall-1', exten: '19995550101').and_return('id' => 104)
    expect(client).to receive(:associate_incall_extension).with(30, 104)

    result = service.provision_trunk!(
      did: '+1 999 555 01 01', trunk_username: 'synthetic-login',
      trunk_password: 'secret',
      trunk_domain: 'astpbx.tele2.kz',
      trunk_host: '192.0.2.10',
      target_wazo_user_id: 3
    )

    expect(result).to eq(
      did: '19995550101',
      carrier_kind: 'custom',
      trunk_endpoint_uuid: 'ep-trunk-1',
      trunk_id: 10,
      outcall_id: 20,
      incall_id: 30
    )
  end

  it 'applies carrier preset defaults (send_pai for Kazakhtelecom) and routes incall to a Wazo Ring Group' do
    allow(client).to receive(:sip_endpoints).and_return([])
    expect(client).to receive(:create_sip_endpoint).with(
      hash_including(
        name: 'trunk_19995550102',
        label: 'OneLink Trunk 19995550102',
        endpoint_section_options: array_including(
          ['from_domain', 'sip.telecom.kz'],
          %w[send_pai yes]
        )
      )
    ).and_return('uuid' => 'ep-kt-1')

    allow(client).to receive(:trunks).and_return([])
    expect(client).to receive(:create_trunk).with(hash_including(context: 'ctx-incall-1')).and_return('id' => 11)
    expect(client).to receive(:associate_trunk_sip_endpoint).with(11, 'ep-kt-1')

    allow(client).to receive(:outcalls).and_return([])
    expect(client).to receive(:create_outcall).and_return('id' => 21)
    expect(client).to receive(:associate_outcall_trunks).with(21, [11])

    allow(client).to receive(:extensions).and_return([])
    allow(client).to receive(:create_extension).and_return('id' => 201)
    allow(client).to receive(:associate_outcall_extension)

    allow(client).to receive(:incalls).and_return([])
    expect(client).to receive(:create_incall).with(
      hash_including(
        destination: { type: 'group', group_id: 7, ring_time: 45 },
        description: 'OneLink DID 19995550102'
      )
    ).and_return('id' => 31)
    expect(client).to receive(:associate_incall_extension).with(31, 201)

    result = service.provision_trunk!(
      did: '+1 999 555 01 02',
      carrier_kind: 'kazakhtelecom',
      trunk_username: 'kt_user',
      trunk_password: 'kt_password',
      target_wazo_group_id: 7
    )

    expect(result).to eq(
      did: '19995550102',
      carrier_kind: 'kazakhtelecom',
      trunk_endpoint_uuid: 'ep-kt-1',
      trunk_id: 11,
      outcall_id: 21,
      incall_id: 31
    )
  end

  it 'never creates a callerid override on a new trunk' do
    allow(client).to receive(:sip_endpoints).and_return([])
    expect(client).to receive(:create_sip_endpoint) do |payload|
      expect(payload.fetch(:endpoint_section_options).map(&:first)).not_to include('callerid')
      { 'uuid' => 'synthetic-endpoint' }
    end
    service.send(:upsert_trunk_endpoint!, clean_did: '19995550104', trunk_username: 'synthetic-login',
                                          trunk_password: 'synthetic-secret', trunk_domain: 'carrier.example.test',
                                          trunk_host: '192.0.2.10', trunk_port: 5060)
  end

  it 'merges existing trunk options while restoring inbound identity and keeping outbound routing' do
    allow(client).to receive(:sip_endpoints).and_return([{ 'name' => 'trunk_19995550103', 'uuid' => 'existing-trunk' }])
    allow(client).to receive(:sip_endpoint).with('existing-trunk').and_return(
      'endpoint_section_options' => [
        ['callerid', '<unknown>'], ['trust_id_inbound', 'no'], ['context', 'old-context'],
        ['acl', 'carrier-only'], ['send_pai', 'yes']
      ]
    )
    expect(client).to receive(:update_sip_endpoint).with('existing-trunk', hash_including(
                                                                             outbound_auth_section_options: [%w[username fake-login],
                                                                                                             %w[password fake-secret]],
                                                                             aor_section_options: [
                                                                               ['contact',
                                                                                'sip:fake-login@carrier.example.test:5060'], %w[qualify_frequency 30]
                                                                             ]
                                                                           )) do |_, payload|
      options = payload.fetch(:endpoint_section_options)
      expect(options.to_h).to include('trust_id_inbound' => 'yes',
                                      'acl' => 'carrier-only', 'context' => 'ctx-incall-1', 'from_user' => 'fake-login')
      expect(options.map(&:first)).not_to include('callerid')
      expect(options.to_h).not_to have_key('send_pai')
    end
    allow(client).to receive(:trunks).and_return([{ 'id' => 10, 'endpoint_sip' => { 'uuid' => 'existing-trunk' } }])
    allow(client).to receive(:associate_trunk_sip_endpoint).with(10, 'existing-trunk')
    allow(client).to receive(:outcalls).and_return([{ 'id' => 20, 'name' => 'onelink-outcall-19995550103' }])
    allow(client).to receive(:associate_outcall_trunks).with(20, [10])
    allow(client).to receive(:extensions).and_return([
                                                       { 'id' => 101, 'context' => 'ctx-outcall-1', 'exten' => '_7XXXXXXXXXX' },
                                                       { 'id' => 102, 'context' => 'ctx-outcall-1', 'exten' => '_+7XXXXXXXXXX' },
                                                       { 'id' => 103, 'context' => 'ctx-outcall-1', 'exten' => '_8XXXXXXXXXX' },
                                                       { 'id' => 105, 'context' => 'ctx-outcall-1', 'exten' => '_007XXXXXXXXXX' }
                                                     ])
    expect(client).to receive(:associate_outcall_extension).with(20, 101, caller_id: '19995550103', strip_digits: 0, external_prefix: '')
    expect(client).to receive(:associate_outcall_extension).with(20, 102, caller_id: '19995550103', strip_digits: 1, external_prefix: '')
    expect(client).to receive(:associate_outcall_extension).with(20, 103, caller_id: '19995550103', strip_digits: 1, external_prefix: '7')

    allow(client).to receive(:associate_outcall_extension).with(20, 105, caller_id: '19995550103', strip_digits: 2, external_prefix: '')

    service.provision_trunk!(did: '+19995550103', trunk_username: 'fake-login', trunk_password: 'fake-secret',
                             trunk_domain: 'carrier.example.test')
  end
end
