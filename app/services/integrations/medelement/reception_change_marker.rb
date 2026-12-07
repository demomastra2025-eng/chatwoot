class Integrations::Medelement::ReceptionChangeMarker
  # Canonical fields present identically in both get_reception (delta) and full-sweep list+detail payloads.
  # List-only / volatile fields (COMPANY_CABINET_CODE, PAID, NOTIFY, MARKER_CODE, UPDATE_DATE) are excluded.
  FIELDS = %w[
    RECEPTION_CODE STARTTIME ENDTIME ACTIVE REMOVED SPECIALIST_CODE SERVICES
  ].freeze

  DOT_TIME_PATTERN = /\A(\d{2})\.(\d{2})\.(\d{4})[ T](\d{2}):(\d{2})(?::(\d{2}))?\z/
  ISO_TIME_PATTERN = /\A(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2})(?::(\d{2}))?(?:\.\d+)?\z/

  class << self
    def call(reception)
      raw = reception.to_h.stringify_keys
      return 'removed' if removed?(raw['REMOVED'])

      payload = {
        'ACTIVE' => normalize_flag(raw['ACTIVE']),
        'ENDTIME' => normalize_time(raw['ENDTIME']),
        'PATIENT_CODE' => normalize_code(raw['PATIENT_CODE'].presence || raw['PROFILE_CODE']),
        'RECEPTION_CODE' => normalize_code(raw['RECEPTION_CODE']),
        'REMOVED' => '0',
        'SERVICES' => normalize_services(raw['SERVICES']),
        'SPECIALIST_CODE' => normalize_code(raw['SPECIALIST_CODE'].presence || raw['specialistCode']),
        'STARTTIME' => normalize_time(raw['STARTTIME'])
      }
      Digest::SHA256.hexdigest(payload.to_json)
    end

    private

    def removed?(value)
      value == true || value.to_s.strip.casecmp('true').zero? || value.to_i == 1
    end

    def normalize_code(value)
      value.to_s.strip.presence
    end

    def normalize_flag(value)
      text = value.to_s.strip
      return nil if text.empty?
      return '1' if value == true || text.casecmp('true').zero?
      return '0' if value == false || text.casecmp('false').zero?

      text
    end

    def normalize_time(value)
      text = value.to_s.strip
      return nil if text.empty?

      if (match = text.match(DOT_TIME_PATTERN))
        return "#{match[3]}-#{match[2]}-#{match[1]} #{match[4]}:#{match[5]}:#{match[6] || '00'}"
      end
      if (match = text.match(ISO_TIME_PATTERN))
        return "#{match[1]}-#{match[2]}-#{match[3]} #{match[4]}:#{match[5]}:#{match[6] || '00'}"
      end

      text
    end

    def normalize_services(services)
      return [] unless services.is_a?(Array)

      services.filter_map { |row| canonicalize_value(row) }.sort_by(&:to_json)
    end

    def canonicalize_value(value)
      case value
      when Hash
        value.stringify_keys.transform_values { |item| canonicalize_value(item) }.compact.sort.to_h
      when Array
        value.map { |item| canonicalize_value(item) }
      else
        canonicalize_scalar(value)
      end
    end

    def canonicalize_scalar(value)
      return value ? '1' : '0' if value.in?([true, false])
      return value.to_s.sub(/\.0+\z/, '') if value.is_a?(Numeric)

      value.to_s.strip.presence
    end
  end
end
