# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Contacts::PhoneNumberNormalizer do
  describe '.normalize' do
    it 'keeps compact e164 values as is' do
      expect(described_class.normalize('+77011234567')).to eq('+77011234567')
    end

    it 'normalizes Kazakhstan numbers using the default country' do
      expect(described_class.normalize('87011234567', default_country: 'KZ')).to eq('+77011234567')
    end

    it 'normalizes Kazakhstan numbers starting with 8 and formatting characters' do
      expect(described_class.normalize('8 (701) 123-45-67', default_country: 'KZ')).to eq('+77011234567')
    end

    it 'normalizes formatted numbers using the provided default country' do
      expect(described_class.normalize('(415) 555-2671', default_country: 'US')).to eq('+14155552671')
    end

    it 'normalizes international numbers that already include a plus sign' do
      expect(described_class.normalize('+7 701 123 4567')).to eq('+77011234567')
    end

    it 'returns nil for invalid values' do
      expect(described_class.normalize('whatsapp:7701')).to be_nil
    end

    it 'returns nil when a local number has no explicit country context' do
      expect(described_class.normalize('87011234567')).to be_nil
    end

    {
      '0077011234567' => '+77011234567',
      '81077011234567' => '+77011234567',
      '00996555123456' => '+996555123456',
      '00998901234567' => '+998901234567',
      '"Caller" <sip:0077011234567@carrier.test;user=phone>' => '+77011234567',
      '<sip:%2B77011234567@carrier.test>' => '+77011234567',
      'tel:+77011234567' => '+77011234567'
    }.each do |raw, expected|
      it "normalizes carrier input #{raw} with and without a country" do
        expect(described_class.normalize(raw)).to eq(expected)
        expect(described_class.normalize(raw, default_country: 'KZ')).to eq(expected)
      end
    end

    %w[101 001 1001 1003 2001 00123 unknown anonymous unavailable restricted private voice-anonymous:abc
       77000000000_id00123 +0077011234567].each do |raw|
      it "rejects non-phone input #{raw}" do
        expect(described_class.normalize(raw, default_country: 'KZ')).to be_nil
      end
    end
  end
end
