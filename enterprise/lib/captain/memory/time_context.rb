# frozen_string_literal: true

class Captain::Memory::TimeContext
  RECENT_WINDOW = 24.hours
  DEFAULT_HISTORY_LOOKBACK = 30.days
  ISO_DATE_ONLY_REGEX = /\A\d{4}-\d{2}-\d{2}\z/
  WEEKDAY_PATTERNS = {
    1 => /(?:до\s+понедельника|until\s+monday)/i,
    2 => /(?:до\s+вторника|until\s+tuesday)/i,
    3 => /(?:до\s+среды|until\s+wednesday)/i,
    4 => /(?:до\s+четверга|until\s+thursday)/i,
    5 => /(?:до\s+пятницы|until\s+friday)/i,
    6 => /(?:до\s+субботы|until\s+saturday)/i,
    0 => /(?:до\s+воскресенья|до\s+конца\s+недели|until\s+sunday|until\s+end\s+of\s+week)/i
  }.freeze
  RELATIVE_DAY_PATTERNS = [
    [/(?:послезавтра|day\s+after\s+tomorrow|бүрсігүні)/i, 2],
    [/(?:на\s+завтра|\bзавтра\b|\btomorrow\b|ертең)/i, 1],
    [/(?:на\s+сегодня|\bсегодня\b|\btoday\b|бүгін)/i, 0]
  ].freeze
  EXPLICIT_DATE_REGEX = /до\s+(\d{1,2})\.(\d{1,2})(?:\.(\d{2,4}))?/i

  class << self
    def parse_time(value)
      return value.to_time if value.is_a?(DateTime)
      return value.end_of_day if value.instance_of?(Date)
      return parse_iso_date(value.strip) if value.is_a?(String) && value.strip.match?(ISO_DATE_ONLY_REGEX)

      Captain::PromptClock.parse_time(value)
    end

    def parse_iso_date(str)
      Date.iso8601(str).end_of_day
    rescue ArgumentError
      nil
    end

    def relative_age(time, now: Time.current)
      parsed = parse_time(time)
      return if parsed.blank?

      seconds = (now.to_time - parsed.to_time).to_i
      return 'только что' if seconds < 60

      format_elapsed(seconds)
    end

    def tier(time, now: Time.current, recent_window: RECENT_WINDOW)
      parsed = parse_time(time)
      return :recent if parsed.blank?

      (now.to_time - parsed.to_time) <= recent_window ? :recent : :historical
    end

    def format_timestamp(time, time_zone: nil, now: Time.current)
      parsed = parse_time(time)
      return if parsed.blank?

      local = parsed.in_time_zone(Captain::PromptClock.zone_for(time_zone))
      local_now = now.in_time_zone(local.time_zone)
      fmt = local.year == local_now.year ? '%d.%m %H:%M' : '%d.%m.%Y %H:%M'
      local.strftime(fmt)
    end

    def infer_expires_at(text, sent_at:, time_zone: nil)
      return if text.blank?

      base = parse_time(sent_at)
      return if base.blank?

      local = base.in_time_zone(Captain::PromptClock.zone_for(time_zone))
      infer_explicit_date(text.to_s, local) ||
        infer_weekday_deadline(text.to_s, local) ||
        infer_relative_day(text.to_s, local)
    end

    def effective_expires_at(expires_at: nil, text: nil, sent_at: nil, time_zone: nil)
      parse_time(expires_at) || infer_expires_at(text, sent_at: sent_at, time_zone: time_zone)
    end

    def expired?(expires_at: nil, text: nil, sent_at: nil, now: Time.current, time_zone: nil)
      deadline = effective_expires_at(expires_at: expires_at, text: text, sent_at: sent_at, time_zone: time_zone)
      deadline.present? && deadline < now
    end

    def annotate_history_entry!(entry, message, now:, time_zone: nil)
      broadcast = Captain::Memory::MessageClassifier.background_broadcast?(message)
      expired = message_expired?(message, now: now, time_zone: time_zone)
      historical = tier(message.created_at, now: now) == :historical
      entry[:background_broadcast] = true if broadcast
      entry[:expired] = true if expired
      return entry unless broadcast || expired || historical

      entry[:relative_age] = relative_age(message.created_at, now: now)
      entry
    end

    def message_expired?(message, now:, time_zone: nil)
      additional = Captain::Memory::MessageClassifier.safe_hash(message.try(:additional_attributes))
      expires_at = effective_expires_at(
        expires_at: additional['expires_at'],
        text: message.try(:content),
        sent_at: message.created_at,
        time_zone: time_zone
      )
      expires_at.present? && expires_at < now
    end

    def format_elapsed(seconds)
      return "#{seconds / 60} мин назад" if seconds < 3600
      return "#{seconds / 3600} ч назад" if seconds < 86_400

      days = seconds / 86_400
      return "#{plural_ru(days, 'день', 'дня', 'дней')} назад" if days < 14
      return "#{plural_ru(days / 7, 'неделя', 'недели', 'недель')} назад" if days < 60
      return "#{plural_ru(days / 30, 'месяц', 'месяца', 'месяцев')} назад" if days < 365

      "#{plural_ru(days / 365, 'год', 'года', 'лет')} назад"
    end

    def plural_ru(count, one, few, many)
      mod100 = count % 100
      mod10 = count % 10
      word = if mod10 == 1 && mod100 != 11
               one
             elsif mod10.between?(2, 4) && !mod100.between?(12, 14)
               few
             else
               many
             end
      "#{count} #{word}"
    end

    def infer_explicit_date(text, local)
      match = text.match(EXPLICIT_DATE_REGEX)
      return unless match

      day = match[1].to_i
      month = match[2].to_i
      year = normalize_year(match[3], local.year)
      return unless Date.valid_date?(year, month, day)

      local.time_zone.local(year, month, day, 23, 59, 59)
    rescue ArgumentError
      nil
    end

    def normalize_year(raw_year, fallback_year)
      return fallback_year if raw_year.blank?

      year = raw_year.to_i
      year < 100 ? 2000 + year : year
    end

    def infer_weekday_deadline(text, local)
      WEEKDAY_PATTERNS.each do |wday, pattern|
        next unless text.match?(pattern)

        delta = (wday - local.wday) % 7
        return (local.to_date + delta.days).in_time_zone(local.time_zone).end_of_day
      end
      nil
    end

    def infer_relative_day(text, local)
      RELATIVE_DAY_PATTERNS.each do |pattern, offset|
        return (local.to_date + offset.days).in_time_zone(local.time_zone).end_of_day if text.match?(pattern)
      end
      nil
    end

    def format_history_stamp(message, time_zone:)
      sent_at = message[:sent_at] || message['sent_at']
      base = Captain::PromptClock.message_stamp(sent_at, time_zone)
      return if base.blank?

      meta = history_stamp_tags(message)
      return base if meta.empty?

      "#{base.delete_suffix(']')} | #{meta.join(' | ')}]"
    end

    def history_stamp_tags(message)
      msg = Captain::Memory::MessageClassifier.safe_hash(message)
      [
        msg[:relative_age].presence,
        msg[:channel_badge].to_s.delete('[]').presence,
        ('Фоновая рассылка' if msg[:background_broadcast]),
        ('устарело / истекло' if msg[:expired])
      ].compact
    end
  end
end
