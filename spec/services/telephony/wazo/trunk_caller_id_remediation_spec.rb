# frozen_string_literal: true

# Pure Ruby: no Rails boot, database, Wazo or paid API calls.
require 'spec_helper'

module Telephony
end

module Telephony::Wazo
end
require_relative '../../../../app/services/telephony/wazo/trunk_caller_id_remediation'
require_relative '../../../../app/services/telephony/wazo/congestion_noanswer_remediation'

RSpec.describe Telephony::Wazo::TrunkCallerIdRemediation do
  let(:options) { [['context', 'incall-test'], ['callerid', '<unknown>'], ['acl', 'first'], ['acl', 'second']] }
  let(:endpoint) { { 'name' => 'trunk_synthetic', 'tenant_uuid' => 'tenant-test', 'endpoint_section_options' => options } }
  # Pure-Ruby harness deliberately avoids loading the Rails API client.
  # rubocop:disable RSpec/VerifiedDoubles
  let(:client) { double('Confd', tenant_uuid: 'tenant-test', trunk: { 'endpoint_sip' => { 'uuid' => 'endpoint-test' } }) }
  let(:verify) { double('PJSIP verifier', call: true) }
  # rubocop:enable RSpec/VerifiedDoubles
  let(:service) { described_class.new(client: client, verify_runtime: verify) }
  let(:plan) { service.plan(endpoint_uuid: 'endpoint-test', expected_name: 'trunk_synthetic', trunk_id: 1, tenant_uuid: 'tenant-test') }

  before do
    allow(client).to receive(:sip_endpoint).with('endpoint-test') { endpoint }
    allow(client).to receive(:update_sip_endpoint) do |_, payload|
      endpoint['endpoint_section_options'] = payload.fetch(:endpoint_section_options)
    end
  end

  it 'rejects a missing verifier before any API access' do
    expect(client).not_to receive(:update_sip_endpoint)
    expect { described_class.new(client: client, verify_runtime: nil) }.to raise_error(ArgumentError, /must be callable/)
  end

  it 'stages only the exact bad pair, preserving order and repeated options' do
    expect(plan['after']).to eq([%w[context incall-test], %w[acl first], %w[acl second]])
    expect(client).not_to receive(:update_sip_endpoint)
    expect(verify).not_to receive(:call)
    expect(service.apply(plan)).to eq(:dry_run)
  end

  it 'applies, verifies, replays, and rolls back exactly' do
    staged = plan
    expect(service.apply(staged, dry_run: false)).to eq(:changed)
    expect(service.apply(staged, dry_run: false)).to eq(:unchanged)
    expect(service.rollback(staged)).to eq(:dry_run)
    expect(service.rollback(staged, dry_run: false)).to eq(:changed)
    expect(endpoint['endpoint_section_options']).to eq(options)
    expect(service.rollback(staged, dry_run: false)).to eq(:unchanged)
  end

  it 'preserves intentional callerid values' do
    options << ['callerid', 'Synthetic identity']
    expect(plan['after']).to include(['callerid', 'Synthetic identity'])
  end

  it 'rejects concurrent edits before apply and rollback' do
    staged = plan
    endpoint['endpoint_section_options'] = [%w[context changed]]
    expect(client).not_to receive(:update_sip_endpoint)
    expect { service.apply(staged, dry_run: false) }.to raise_error(/changed since staging/)
    expect { service.rollback(staged, dry_run: false) }.to raise_error(/changed since staging/)
  end

  it 'rejects a changed tenant, endpoint name or trunk association' do
    staged = plan
    endpoint['tenant_uuid'] = 'foreign'
    expect { service.apply(staged) }.to raise_error(/Endpoint mismatch/)
    endpoint['tenant_uuid'] = 'tenant-test'
    endpoint['name'] = 'other'
    expect { service.apply(staged) }.to raise_error(/Endpoint mismatch/)
    endpoint['name'] = 'trunk_synthetic'
    allow(client).to receive(:trunk).and_return('endpoint_sip' => { 'uuid' => 'other' })
    expect { service.apply(staged) }.to raise_error(/Trunk mismatch/)
  end

  it 'rejects a tampered delta' do
    staged = plan
    staged['after'] = []
    expect { service.apply(staged) }.to raise_error(/Invalid plan delta/)
  end

  it 'fails closed on an unconfirmed PJSIP reload' do
    staged = plan
    allow(verify).to receive(:call).and_return(false)
    expect { service.apply(staged, dry_run: false) }.to raise_error(/PJSIP verification failed/)
    expect(endpoint['endpoint_section_options']).to eq(staged['after'])
    allow(verify).to receive(:call).and_return(true)
    expect(service.rollback(staged, dry_run: false)).to eq(:changed)
  end

  it 'detects a successful HTTP response without the requested Confd change' do
    staged = plan
    allow(client).to receive(:update_sip_endpoint).and_return({})
    expect(verify).not_to receive(:call)
    expect { service.apply(staged, dry_run: false) }.to raise_error(/Confd verification failed/)
  end
end
