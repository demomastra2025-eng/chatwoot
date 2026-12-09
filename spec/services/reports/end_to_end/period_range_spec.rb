# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Reports::EndToEnd::PeriodRange do
  describe '.percentage' do
    it 'computes rounded percentages within 0..100' do
      expect(described_class.percentage(1, 4)).to eq(25.0)
      expect(described_class.percentage(2, 3)).to eq(66.7)
    end

    it 'returns 0.0 for zero or negative denominators' do
      expect(described_class.percentage(10, 0)).to eq(0.0)
      expect(described_class.percentage(10, -5)).to eq(0.0)
    end

    it 'clamps impossible ratios above 100% and negative numerators' do
      expect(described_class.percentage(80, 8)).to eq(100.0)
      expect(described_class.percentage(-4, 10)).to eq(0.0)
    end
  end

  describe 'DST-safe timestamp normalization' do
    let(:berlin_account) do
      account = create(:account)
      account.update!(settings: (account.settings || {}).merge('reporting_timezone' => 'Europe/Berlin'))
      account
    end

    it 'keeps spring-forward 23h Berlin day exact (82,800s) when passed since/until midnight boundaries' do
      tz = ActiveSupport::TimeZone['Europe/Berlin']
      since_ts = tz.parse('2026-03-29 00:00:00').to_i
      until_ts = tz.parse('2026-03-30 00:00:00').to_i

      range = described_class.new(account: berlin_account, params: { since: since_ts, until: until_ts })

      expect(range.from_date).to eq(Date.new(2026, 3, 29))
      expect(range.to_date).to eq(Date.new(2026, 3, 29))
      expect((range.until_at - range.from_at).to_i).to eq(82_800)
      expect(range.until_at).to eq(tz.parse('2026-03-30 00:00:00'))
    end

    it 'keeps fall-back 25h Berlin day exact (90,000s) when passed since/until midnight boundaries' do
      tz = ActiveSupport::TimeZone['Europe/Berlin']
      since_ts = tz.parse('2026-10-25 00:00:00').to_i
      until_ts = tz.parse('2026-10-26 00:00:00').to_i

      range = described_class.new(account: berlin_account, params: { since: since_ts, until: until_ts })

      expect(range.from_date).to eq(Date.new(2026, 10, 25))
      expect(range.to_date).to eq(Date.new(2026, 10, 25))
      expect((range.until_at - range.from_at).to_i).to eq(90_000)
      expect(range.until_at).to eq(tz.parse('2026-10-26 00:00:00'))
    end

    it 'keeps spring-forward 23h Berlin day exact when passed inclusive until_exclusive - 1' do
      tz = ActiveSupport::TimeZone['Europe/Berlin']
      since_ts = tz.parse('2026-03-29 00:00:00').to_i
      until_inclusive = tz.parse('2026-03-30 00:00:00').to_i - 1

      range = described_class.new(account: berlin_account, params: { since: since_ts, until: until_inclusive })

      expect(range.from_date).to eq(Date.new(2026, 3, 29))
      expect(range.to_date).to eq(Date.new(2026, 3, 29))
      expect((range.until_at - range.from_at).to_i).to eq(82_800)
    end

    it 'QA R4 #6: treats Santiago 2026-09-06 DST midnight (04:00 UTC) as an exact exclusive right bound' do
      santiago_account = create(:account)
      santiago_account.update!(settings: (santiago_account.settings || {}).merge('reporting_timezone' => 'America/Santiago'))
      tz = ActiveSupport::TimeZone['America/Santiago']
      since_ts = tz.local(2026, 9, 5, 0, 0, 0).iso8601
      until_ts = Time.iso8601('2026-09-06T04:00:00Z').iso8601

      range = described_class.new(account: santiago_account, params: { since: since_ts, until: until_ts })

      expect(range.from_date).to eq(Date.new(2026, 9, 5))
      expect(range.to_date).to eq(Date.new(2026, 9, 5))
      expect(range.until_at).to eq(Time.iso8601('2026-09-06T04:00:00Z'))
    end

    it 'QA R5 #1: avoids double +1s expansion when until_exclusive: true while keeping inclusive right second for legacy callers' do
      utc_account = create(:account)
      utc_account.update!(settings: (utc_account.settings || {}).merge('reporting_timezone' => 'UTC'))

      legacy = described_class.new(
        account: utc_account,
        params: { since: '2026-03-29T00:00:00Z', until: '2026-03-29T12:00:00Z', timezone: 'UTC' }
      )
      normalized = described_class.new(
        account: utc_account,
        params: { since: '2026-03-29T00:00:00Z', until: '2026-03-29T12:00:01Z', timezone: 'UTC' },
        until_exclusive: true
      )

      expect(legacy.until_at).to eq(Time.iso8601('2026-03-29T12:00:01Z'))
      expect(normalized.until_at).to eq(Time.iso8601('2026-03-29T12:00:01Z'))
    end
  end
end
