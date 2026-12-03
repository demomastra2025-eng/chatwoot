class Whatsapp::ProviderTimestamp
  MINIMUM_TIMESTAMP = Time.utc(2009, 1, 1).to_i
  MILLISECOND_THRESHOLD = 1_000_000_000_000

  class << self
    def normalize(value, now: Time.current)
      milliseconds(value, now: now)&.div(1000)
    end

    def milliseconds(value, now: Time.current)
      raw_value = extract_raw_value(value)
      return unless raw_value&.match?(/\A\d+\z/)

      timestamp = raw_value.to_i
      timestamp *= 1000 if timestamp < MILLISECOND_THRESHOLD
      timestamp if timestamp.div(1000).between?(MINIMUM_TIMESTAMP, now.to_i + 1.day.to_i)
    end

    def normalize_any(*values, now: Time.current)
      values.each do |value|
        normalized = normalize(value, now: now)
        return normalized if normalized.present?
      end
      nil
    end

    def time(value, now: Time.current)
      timestamp = normalize(value, now: now)
      Time.zone.at(timestamp) if timestamp.present?
    rescue ArgumentError, RangeError
      nil
    end

    def time_any(*values, now: Time.current)
      timestamp = normalize_any(*values, now: now)
      Time.zone.at(timestamp) if timestamp.present?
    rescue ArgumentError, RangeError
      nil
    end

    def record_candidates(record)
      return [] unless record.is_a?(Hash)

      candidates = []
      append_hash_candidate(candidates, record, :timestamp)
      append_hash_candidate(candidates, record, :messageTimestamp)
      nested = hash_entry_value(record, :message)
      append_hash_candidate(candidates, nested, :messageTimestamp) if nested.is_a?(Hash)
      candidates
    end

    def invalid_supplied?(value, now: Time.current)
      !value.nil? && value != '' && normalize(value, now: now).nil?
    end

    private

    def append_hash_candidate(candidates, hash, key)
      return unless hash.key?(key) || hash.key?(key.to_s)

      candidates << hash_entry_value(hash, key)
    end

    def hash_entry_value(hash, key)
      hash.key?(key) ? hash[key] : hash[key.to_s]
    end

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
