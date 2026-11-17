require 'rails_helper'

RSpec.describe Telephony::CallContactIdentity do
  it 'uses the owner of a secondary phone instead of creating a duplicate' do
    account = create(:account)
    contact = create(:contact, account: account, phone_number: '+77011234567')
    Contacts::PhoneManagementService.new(account: account, contact: contact).add!(raw_phone: '+77078889900')
    identity = described_class.new(number: '0077078889900', inbox_id: 1, call_ref: 'carrier-call')
    expect { expect(identity.contact!(account)).to eq(contact) }.not_to change(Contact, :count)
    expect(identity.source_id).to eq('+77078889900')
  end
end
