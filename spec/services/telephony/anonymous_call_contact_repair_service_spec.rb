require 'rails_helper'

RSpec.describe Telephony::AnonymousCallContactRepairService do
  let(:account) { create(:account) }
  let(:contact) { create(:contact, account: account, phone_number: '+77011234567', name: 'Test Caller') }
  let(:anonymous) { create(:contact, account: account, name: '', phone_number: nil) }
  let(:inbox) { create(:channel_voice, :sipuni, account: account, provider: 'wazo', phone_number: '+77070001001').inbox }
  let(:contact_inbox) { create(:contact_inbox, inbox: inbox, contact: anonymous, source_id: 'voice-anonymous:test-call') }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: anonymous, contact_inbox: contact_inbox) }
  let(:session) do
    create(:telephony_call_session, account: account, inbox: inbox, contact: anonymous, conversation: conversation,
                                    direction: 'inbound', from_number: '0077011234567', number_binding: inbox.telephony_number_binding)
  end
  let(:service) { described_class.new(call_session: session) }

  it 'rebinds caller, messages and thread to the real owner and is idempotent', :aggregate_failures do
    contact
    old_thread = Conversations::CommunicationThreadResolver.new(conversation: conversation).perform
    message = create(:message, conversation: conversation, account: account, inbox: inbox, sender: anonymous,
                               content_attributes: { data: { from_number: '0077011234567' } })
    expect(service.perform).to be(true)
    expect(session.reload.contact).to eq(contact)
    expect(session.from_number).to eq('+77011234567')
    expect(conversation.reload.contact).to eq(contact)
    expect(conversation.contact_inbox.source_id).to eq('+77011234567')
    expect(message.reload.content_attributes.dig('data', 'from_number')).to eq('+77011234567')
    expect(message.sender).to eq(contact)
    expect(conversation.communication_thread.contact_id).to eq(contact.id)
    expect(CommunicationThread.exists?(old_thread.id)).to be(false)
    expect(ContactInbox.exists?(contact_inbox.id)).to be(false)
    expect(Contact.exists?(anonymous.id)).to be(false)
    expect(service.perform).to be(false)
  end

  it 'preserves a truly anonymous call' do
    session.update!(from_number: 'unknown')
    expect(service.perform).to be(false)
    expect(conversation.reload.contact).to eq(anonymous)
  end

  it 'retains valid links for every leg of the shared conversation when the caller number is recovered', :aggregate_failures do
    sibling = create(:telephony_call_session, account: account, inbox: inbox, contact: anonymous, conversation: conversation,
                                              direction: 'inbound', from_number: 'anonymous', number_binding: inbox.telephony_number_binding)
    contact

    expect(service.perform).to be(true)
    expect(sibling.reload.contact).to eq(contact)
    expect(sibling).to be_tenant_links_match(account)
    expect(sibling.from_number).to eq('anonymous')
  end

  it 'rolls back all rebindings if thread resolution fails' do
    contact
    session
    resolver = instance_double(Conversations::CommunicationThreadResolver)
    allow(Conversations::CommunicationThreadResolver).to receive(:new).and_return(resolver)
    allow(resolver).to receive(:perform).and_raise('thread failure')
    expect { service.perform }.to raise_error('thread failure')
    expect(session.reload.contact).to eq(anonymous)
    expect(conversation.reload.contact_inbox).to eq(contact_inbox)
  end

  it 'retains a former anonymous contact with notes' do
    create(:note, contact: anonymous, account: account)
    expect(service.perform).to be(true)
    expect(Contact.exists?(anonymous.id)).to be(true)
  end

  it 'uses the secondary phone owner' do
    Contacts::PhoneManagementService.new(account: account, contact: contact).add!(raw_phone: '+77078889900')
    session.update!(from_number: '0077078889900')
    expect(service.perform).to be(true)
    expect(session.reload.contact).to eq(contact)
  end

  it 'repairs the customer side of an outbound anonymous call' do
    contact
    session.update!(direction: 'outbound', to_number: '0077011234567')
    expect(service.perform).to be(true)
    expect(session.reload.to_number).to eq('+77011234567')
    expect(session.contact).to eq(contact)
  end
end
