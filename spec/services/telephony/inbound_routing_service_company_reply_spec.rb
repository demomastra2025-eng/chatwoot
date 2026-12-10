require 'rails_helper'

RSpec.describe Telephony::InboundRoutingService do
  let(:service) { described_class.allocate }
  let(:inbox) do
    instance_double(
      Inbox,
      out_of_office?: false,
      on_workspace_break?: false,
      workspace_out_of_office_message: 'Company offline',
      workspace_break_message: nil
    )
  end
  let(:policy) { instance_double(Telephony::RoutingPolicy, fallback_message: 'Routing fallback', settings: {}) }

  before do
    allow(service).to receive(:inbox).and_return(inbox)
    allow(service).to receive(:routing_policy).and_return(policy)
  end

  it 'does not announce closure during the company working hours' do
    expect(service.send(:reject_message, prefer_out_of_office_message: true)).to eq('Routing fallback')
  end

  it 'uses the common closure message outside hours when it is preferred' do
    allow(inbox).to receive(:out_of_office?).and_return(true)
    expect(service.send(:reject_message, prefer_out_of_office_message: true)).to eq('Company offline')
  end

  it 'preserves the routing fallback priority otherwise' do
    allow(inbox).to receive(:out_of_office?).and_return(true)
    expect(service.send(:reject_message)).to eq('Routing fallback')
  end

  it 'keeps a disabled common reply out of a call rejection' do
    allow(inbox).to receive(:out_of_office?).and_return(true)
    allow(inbox).to receive(:workspace_out_of_office_message).and_return(nil)
    allow(policy).to receive(:fallback_message).and_return(nil)
    expect(service.send(:reject_message, prefer_out_of_office_message: true)).to eq(described_class::DEFAULT_REJECT_MESSAGE)
  end

  it 'does not treat a workspace break as inbound telephony out-of-office' do
    allow(service).to receive(:external_pbx_routing_authority?).and_return(false)
    allow(service).to receive(:call_routing_inbound_config).and_return({})
    allow(inbox).to receive(:out_of_office?).and_return(true)
    expect(service.send(:inbound_out_of_office?)).to be(true)

    allow(inbox).to receive(:on_workspace_break?).and_return(true)
    expect(service.send(:inbound_out_of_office?)).to be(false)
  end

  it 'uses break message during a workspace break and never falls back to evening offline text' do
    allow(inbox).to receive(:out_of_office?).and_return(true)
    allow(inbox).to receive(:on_workspace_break?).and_return(true)
    expect(service.send(:reject_message, prefer_out_of_office_message: true)).to eq('Routing fallback')

    allow(inbox).to receive(:workspace_break_message).and_return('Lunch break until 14:00')
    expect(service.send(:reject_message, prefer_out_of_office_message: true)).to eq('Lunch break until 14:00')
  end

  it 'evaluates break and out-of-office against one consistent timestamp snapshot per routing decision' do
    allow(service).to receive(:external_pbx_routing_authority?).and_return(false)
    allow(service).to receive(:call_routing_inbound_config).and_return({})
    seen = []
    allow(inbox).to receive(:on_workspace_break?) do |at|
      seen << at
      false
    end
    allow(inbox).to receive(:out_of_office?) do |at|
      seen << at
      true
    end

    expect(service.send(:inbound_out_of_office?)).to be(true)
    expect(seen.size).to eq(2)
    expect(seen.first).to eq(seen.last)
  end
end
