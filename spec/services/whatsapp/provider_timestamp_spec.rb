require 'rails_helper'

RSpec.describe Whatsapp::ProviderTimestamp do
  describe '.normalize' do
    it 'normalizes seconds and milliseconds to the same epoch value' do
      travel_to(Time.zone.at(1_800_000_000)) do
        expect(described_class.normalize('1700000100')).to eq(1_700_000_100)
        expect(described_class.normalize('1700000100000')).to eq(1_700_000_100)
      end
    end

    it 'normalizes protobuf Long hashes with symbol or string keys' do
      travel_to(Time.zone.at(1_800_000_000)) do
        expect(described_class.normalize({ low: 1_700_000_100, high: 0, unsigned: true })).to eq(1_700_000_100)
        expect(described_class.normalize({ 'low' => -806_949_216, 'high' => 395 })).to eq(1_700_000_100)
      end
    end

    it 'rejects malformed, implausibly old, and future timestamps' do
      travel_to(Time.zone.at(1_800_000_000)) do
        expect(described_class.normalize('invalid')).to be_nil
        expect(described_class.normalize({})).to be_nil
        expect(described_class.normalize({ low: 'bad' })).to be_nil
        expect(described_class.normalize({ low: 999_999_999_999_999, high: 0 })).to be_nil
        expect(described_class.normalize('1')).to be_nil
        expect(described_class.normalize('999999999999999999')).to be_nil
      end
    end
  end

  describe '.invalid_supplied?' do
    it 'distinguishes missing timestamps from supplied invalid values' do
      expect(described_class.invalid_supplied?(nil)).to be(false)
      expect(described_class.invalid_supplied?('')).to be(false)
      expect(described_class.invalid_supplied?('invalid')).to be(true)
      expect(described_class.invalid_supplied?(false)).to be(true)
    end
  end

  describe '.time_any and .record_candidates' do
    it 'skips invalid top-level messageTimestamp={} and extracts valid nested messageTimestamp' do
      travel_to(Time.zone.at(1_800_000_000)) do
        payload = { messageTimestamp: {}, message: { messageTimestamp: 1_799_999_910, conversation: 'Mixed' } }
        candidates = described_class.record_candidates(payload)

        expect(candidates).to eq([{}, 1_799_999_910])
        expect(described_class.normalize_any(*candidates)).to eq(1_799_999_910)
        expect(described_class.time_any(*candidates)).to eq(Time.zone.at(1_799_999_910))
      end
    end
  end
end
