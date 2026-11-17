require 'rails_helper'

RSpec.describe Telephony::AnonymousCallContactRepairService do # rubocop:disable RSpec/SpecFilePathFormat
  describe 'Beeline address extraction' do
    let(:adapter) { Telephony::Beeline::EventAdapter.allocate }
    let(:history) { Telephony::Beeline::CallHistorySyncService.allocate }

    {
      '"Client" <sip:0077015550123@carrier.test;user=phone>' => '0077015550123',
      '<tel:+77015550123;phone-context=kz>' => '+77015550123',
      '"Op" <sip:201@cloudpbx.beeline.kz>' => '201',
      '"Op" <sips:202@cloudpbx.beeline.kz>' => '202',
      'tel:203;phone-context=kz' => '203',
      'sip:204@cloudpbx.beeline.kz' => '204'
    }.each do |raw, expected|
      it "extracts #{raw} for ingress and history", :aggregate_failures do
        expect(adapter.send(:extract_address_number, raw)).to eq(expected)
        expect(adapter.send(:extract_operator_extension, raw)).to eq(expected)
        expect(history.send(:extract_extension, raw)).to eq(expected)
      end
    end

    it 'normalizes the extracted external caller' do
      raw = '"Client" <sip:0077015550123@carrier.test;user=phone>'
      expect(adapter.send(:normalize_phone, adapter.send(:extract_address_number, raw))).to eq('+77015550123')
    end
  end

  describe 'anonymous contact cleanup' do
    let(:account) { create(:account) }
    let(:contact) { create(:contact, account: account, name: '', phone_number: nil, additional_attributes: {}, custom_attributes: {}) }
    let(:target) { create(:contact, account: account) }
    let(:service) { described_class.new(call_session: nil) }

    {
      name: 'Saved name', middle_name: 'Saved middle', last_name: 'Saved last',
      email: 'synthetic@example.test', phone_number: '+77015550123', identifier: 'synthetic-id',
      location: 'Almaty', country_code: 'KZ', additional_attributes: { description: 'Saved description' },
      custom_attributes: { synthetic: 'Saved value' }, company_id: 123,
      blocked: true, notifications_muted: true
    }.each do |field, value|
      it "retains #{field}" do
        # Bypass profile synchronization to exercise each stored field independently.
        contact.update_columns(field => value) # rubocop:disable Rails/SkipsModelValidations
        service.send(:remove_empty_contact!, contact, target)
        expect(Contact.exists?(contact.id)).to be(true)
      end
    end

    [
      [{ client_language: 'en', client_language_source: 'ai', client_language_confidence: 100,
         client_language_counts: { en: 100 }, client_language_breakdown: [{ code: 'en', percentage: 100 }] }, false],
      [{ client_language: 'kk', client_language_source: 'manual' }, true],
      [{ client_language: 'kk', client_language_source: 'import' }, true],
      [{ client_language: 'en', client_language_source: 'ai', description: 'Saved description' }, true]
    ].each do |attributes, retained|
      it "handles language metadata #{attributes} without losing operator data" do
        contact.update!(additional_attributes: attributes)
        service.send(:remove_empty_contact!, contact, target)
        expect(Contact.exists?(contact.id)).to be(retained)
      end
    end

    it 'retains an assigned owner' do
      contact.update_columns(owner_id: create(:user).id) # rubocop:disable Rails/SkipsModelValidations
      service.send(:remove_empty_contact!, contact, target)
      expect(Contact.exists?(contact.id)).to be(true)
    end

    it 'deletes a truly empty card with blank ActiveStorage reflections' do
      service.send(:remove_empty_contact!, contact, target)
      expect(Contact.exists?(contact.id)).to be(false)
    end

    it 'retains the target even when its profile is blank' do
      service.send(:remove_empty_contact!, contact, contact)
      expect(Contact.exists?(contact.id)).to be(true)
    end

    it 'retains an attached avatar' do
      contact.avatar.attach(io: StringIO.new('synthetic avatar'), filename: 'synthetic.png', content_type: 'image/png', identify: false)
      service.send(:remove_empty_contact!, contact, target)
      expect(Contact.exists?(contact.id)).to be(true)
    end

    it 'retains has_many records' do
      create(:note, contact: contact, account: account)
      service.send(:remove_empty_contact!, contact, target)
      expect(Contact.exists?(contact.id)).to be(true)
    end

    it 'retains has_one records' do
      create(:note, contact: contact, account: account)
      reflection = instance_double(ActiveRecord::Reflection::HasOneReflection, name: :notes, macro: :has_one)
      allow(Contact).to receive(:reflect_on_all_associations).and_return([reflection])
      service.send(:remove_empty_contact!, contact, target)
      expect(Contact.exists?(contact.id)).to be(true)
    end

    it 'retains cards referenced by a call session' do
      create(:telephony_call_session, account: account, contact: contact)
      service.send(:remove_empty_contact!, contact, target)
      expect(Contact.exists?(contact.id)).to be(true)
    end
  end
end
