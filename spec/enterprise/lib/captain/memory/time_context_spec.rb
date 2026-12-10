require 'rails_helper'

RSpec.describe Captain::Memory::TimeContext do
  let(:almaty) { ActiveSupport::TimeZone['Asia/Almaty'] }
  let(:now) { almaty.local(2026, 12, 6, 14, 0) }

  describe '.relative_age' do
    it 'formats recency buckets in Russian' do
      expect(described_class.relative_age(now - 20.seconds, now: now)).to eq('только что')
      expect(described_class.relative_age(now - 5.minutes, now: now)).to eq('5 мин назад')
      expect(described_class.relative_age(now - 3.hours, now: now)).to eq('3 ч назад')
      expect(described_class.relative_age(now - 1.day, now: now)).to eq('1 день назад')
      expect(described_class.relative_age(now - 3.days, now: now)).to eq('3 дня назад')
      expect(described_class.relative_age(now - 2.weeks, now: now)).to eq('2 недели назад')
      expect(described_class.relative_age(now - 65.days, now: now)).to eq('2 месяца назад')
    end
  end

  describe '.tier' do
    it 'separates recent active context (<= 24h) from historical context (> 24h)' do
      expect(described_class.tier(now - 2.hours, now: now)).to eq(:recent)
      expect(described_class.tier(now - 24.hours, now: now)).to eq(:recent)
      expect(described_class.tier(now - 25.hours, now: now)).to eq(:historical)
    end
  end

  describe '.effective_expires_at and .expired?' do
    it 'respects explicit expires_at timestamps' do
      past = described_class.effective_expires_at(expires_at: (now - 1.day).iso8601, text: 'Обычное сообщение', sent_at: now - 2.days)
      future = described_class.effective_expires_at(expires_at: (now + 2.days).iso8601, text: 'Обычное сообщение', sent_at: now)

      expect(described_class.expired?(expires_at: past, now: now)).to be(true)
      expect(described_class.expired?(expires_at: future, now: now)).to be(false)
    end

    it 'infers TTL for temporal booking and promo phrases and leaves durable text non-expiring' do
      sent_ten_days_ago = now - 10.days
      booking_expiry = described_class.effective_expires_at(
        text: 'Подтверждаю запись на завтра в 15:00', sent_at: sent_ten_days_ago, time_zone: 'Asia/Almaty'
      )
      promo_expiry = described_class.effective_expires_at(
        text: 'Акция до пятницы на чистку зубов', sent_at: sent_ten_days_ago, time_zone: 'Asia/Almaty'
      )
      durable_expiry = described_class.effective_expires_at(
        text: 'Предпочитаю филиал на Абая', sent_at: sent_ten_days_ago, time_zone: 'Asia/Almaty'
      )

      expect(described_class.expired?(expires_at: booking_expiry, now: now)).to be(true)
      expect(described_class.expired?(expires_at: promo_expiry, now: now)).to be(true)
      expect(durable_expiry).to be_nil
    end
  end

  describe 'strict calendar date validation (M7)' do
    it 'rejects impossible calendar dates like Feb 31 instead of wrapping to March 3' do
      expect(described_class.parse_time('2026-02-31')).to be_nil
      expect(described_class.parse_time('2026-02-31T10:00:00Z')).to be_nil
      expect(described_class.parse_time('2026-02-29T10:00:00Z')).to be_nil
      expect(Captain::PromptClock.parse_time('2026-02-31T10:00:00Z')).to be_nil
      expect(described_class.infer_expires_at('Акция до 31.02.2026', sent_at: now, time_zone: 'Asia/Almaty')).to be_nil

      expect(described_class.parse_time('2028-02-29T10:00:00Z')).to eq(Time.utc(2028, 2, 29, 10, 0, 0))
      expect(described_class.parse_time('2026-12-20')).to be_present
    end

    it 'validates ISO calendar dates case-insensitively for lowercase t/z and offsets (R4 M3)' do
      expect(described_class.parse_time('2026-02-31t10:00:00z')).to be_nil
      expect(described_class.parse_time('2026-02-31t10:00:00+05:00')).to be_nil
      expect(Captain::PromptClock.parse_time('2026-02-31t10:00:00z')).to be_nil
      expect(described_class.parse_time('2026-02-28t10:00:00z')).to eq(Time.utc(2026, 2, 28, 10, 0, 0))
    end
  end

  describe '.format_history_stamp (R5 L4)' do
    it 'strips brackets from channel_badge so PromptClock.unstamped removes the full extended stamp cleanly' do
      entry = {
        sent_at: almaty.local(2026, 12, 3, 9, 50),
        relative_age: '3 дня назад',
        channel_badge: '[WhatsApp]',
        background_broadcast: true,
        expired: true
      }

      stamp = described_class.format_history_stamp(entry, time_zone: 'Asia/Almaty')
      expect(stamp).to eq('[Thu 03.12 09:50 | 3 дня назад | WhatsApp | Фоновая рассылка | устарело / истекло]')
      expect(Captain::PromptClock.unstamped("#{stamp} Здравствуйте, приём в 10:00")).to eq('Здравствуйте, приём в 10:00')
    end
  end
end
