class Whatsapp::ProviderTimestamp
  MINIMUM_TIMESTAMP = Time.utc(2009, 1, 1).to_i
  MILLISECOND_THRESHOLD = 1_000_000_000_000

  class << self
    def normalize(value, now: Time.current)
      raw_value = extract_raw_value(value)
      return unless raw_value&.match?(/\A\d+\z/)

      timestamp = raw_value.to_i
      timestamp /= 1000 if timestamp >= MILLISECOND_THRESHOLD
      return unless timestamp.between?(MINIMUM_TIMESTAMP, now.to_i + 1.day.to_i)

      timestamp
    end

    def time(value, now: Time.current)
      timestamp = normalize(value, now: now)
      Time.zone.at(timestamp) if timestamp.present?
    rescue ArgumentError, RangeError
      nil
    end

    def invalid_supplied?(value, now: Time.current)
      !value.nil? && value != '' && normalize(value, now: now).nil?
    end

    private

    def extract_raw_value(value)
      return extract_long_hash_value(value) if value.is_a?(Hash)

      value.to_s
    end

    def extract_long_hash_value(hash)
      low = unsigned_int32(hash[:low] || hash['low'])
      high = unsigned_int32(hash[:high] || hash['high'] || 0)
      return unless low && high

      ((high << 32) | low).to_s
    end

    def unsigned_int32(value)
      return unless value.is_a?(Integer) || value.to_s.match?(/\A-?\d+\z/)

      int_value = value.to_i
      int_value & 0xffffffff if int_value.between?(-0x8000_0000, 0xffff_ffff)
    end
  end
end
