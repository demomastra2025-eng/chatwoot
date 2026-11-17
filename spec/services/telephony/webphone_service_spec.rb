require 'rails_helper'

RSpec.describe Telephony::WebphoneService do
  it 'extracts and normalizes a carrier SIP caller with a display name' do
    service = described_class.allocate
    value = '"Carrier caller" <sip:0077011234567@carrier.test;user=phone>'
    expect(service.send(:browser_sip_user_part, value)).to eq('0077011234567')
    expect(service.send(:browser_sip_incoming_from, { 'from' => value })).to eq('+77011234567')
  end

  it 'returns the CRM name while ringing without a previous voice conversation' do
    account = create(:account)
    contact = create(:contact, account: account, name: 'CRM caller', phone_number: '+77011234567')
    inbox = create(:channel_voice, :sipuni, account: account).inbox
    binding = inbox.telephony_number_binding
    service = described_class.new(account: account)
    allow(service).to receive(:browser_sip_incoming_initial_metadata).and_return({})
    context = { binding: binding, inbox: inbox, provider: 'sipuni', call_ref: 'carrier-ringing',
                params: { 'from' => 'sip:0077011234567@carrier.test' } }
    session = service.send(:ensure_browser_sip_incoming_call_session!, context, {})
    expect(session.from_number).to eq('+77011234567')
    expect(session.contact).to eq(contact)
    expect(session.conversation).to be_nil
    expect(service.send(:browser_sip_incoming_session_payload, session)[:caller]).to include('name' => 'CRM caller')
  end
end
