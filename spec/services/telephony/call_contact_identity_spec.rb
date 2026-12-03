require 'rails_helper'

RSpec.describe Telephony::CallContactIdentity do
  it 'gives sibling legs the root call contact identity before either leg attaches to a conversation' do
    root = described_class.new(number: 'anonymous', inbox_id: 1, call_ref: 'root-call')
    sibling = described_class.new(number: nil, inbox_id: 1, call_ref: 'sibling-leg', call_group_ref: 'root-call')
    other_inbox = described_class.new(number: nil, inbox_id: 2, call_ref: 'sibling-leg', call_group_ref: 'root-call')

    expect(sibling.source_id).to eq(root.source_id)
    expect(other_inbox.source_id).not_to eq(root.source_id)
  end

  it 'uses the owner of a secondary phone instead of creating a duplicate' do
    account = create(:account)
    contact = create(:contact, account: account, phone_number: '+77011234567')
    Contacts::PhoneManagementService.new(account: account, contact: contact).add!(raw_phone: '+77078889900')
    identity = described_class.new(number: '0077078889900', inbox_id: 1, call_ref: 'carrier-call')
    expect { expect(identity.contact!(account)).to eq(contact) }.not_to change(Contact, :count)
    expect(identity.source_id).to eq('+77078889900')
  end
end
