class Integrations::Medelement::ReceptionChangeMarker
  FIELDS = %w[RECEPTION_CODE STARTTIME ENDTIME ACTIVE REMOVED SPECIALIST_CODE SERVICES].freeze
  STATUS_KEYS = %w[VISIT_STATUS_NAME RECEPTION_STATUS STATUS].freeze
  DOT_TIME_PATTERN = /\A(\d{2})\.(\d{2})\.(\d{4})[ T](\d{2}):(\d{2})(?::(\d{2}))?\z/

  class << self
    def call(reception, time_zone: nil)
      raw = reception.to_h.stringify_keys
      return 'removed' if removed?(raw['REMOVED'])

      Digest::SHA256.hexdigest(canonical_payload(raw, resolve_time_zone(time_zone)).to_json)
    end

    private

    def canonical_payload(raw, zone)
      {
        'ACTIVE' => normalize_flag(raw['ACTIVE']), 'ENDTIME' => normalize_time(raw['ENDTIME'], zone),
        'PATIENT_CODE' => raw_code(raw, 'PATIENT_CODE', 'PROFILE_CODE'),
        'PROVIDER_STATUS' => normalize_provider_status(raw), 'RECEPTION_CODE' => raw_code(raw, 'RECEPTION_CODE'),
        'REMOVED' => '0', 'SERVICES' => Array(raw['SERVICES']).filter_map { |row| canonicalize(row) },
        'SPECIALIST_CODE' => raw_code(raw, 'SPECIALIST_CODE', 'specialistCode'),
        'STARTTIME' => normalize_time(raw['STARTTIME'], zone)
      }
    end

    def raw_code(raw, *keys) = keys.filter_map { |key| raw[key].to_s.strip.presence }.first
    def removed?(value) = value == true || value.to_s.strip.casecmp('true').zero? || value.to_i == 1

    def resolve_time_zone(time_zone)
      ActiveSupport::TimeZone[time_zone.presence || Scheduling::Constants::DEFAULT_TIMEZONE] ||
        ActiveSupport::TimeZone[Scheduling::Constants::DEFAULT_TIMEZONE]
    end

    def normalize_flag(value)
      text = value.to_s.strip
      return nil if text.empty?
      return '1' if value == true || text.casecmp('true').zero?

      value == false || text.casecmp('false').zero? ? '0' : text
    end

    def normalize_provider_status(raw)
      status = STATUS_KEYS.filter_map { |key| raw[key].to_s.downcase.squish.presence }.first
      importer = Integrations::Medelement::AppointmentImporterService
      return 'no_show' if status.in?(importer::NO_SHOW_PROVIDER_STATUSES)
      return 'cancelled' if status.in?(importer::CANCELLED_PROVIDER_STATUSES)

      'completed' if status.in?(importer::COMPLETED_PROVIDER_STATUSES)
    end

    def normalize_time(value, zone)
      return value.utc.iso8601 if value.respond_to?(:utc)

      text = value.to_s.strip
      return nil if text.empty?

      match = text.match(DOT_TIME_PATTERN)
      parsed = match ? zone.local(match[3].to_i, match[2].to_i, match[1].to_i, match[4].to_i, match[5].to_i, match[6].to_i) : zone.parse(text)
      parsed ? parsed.utc.iso8601 : text
    rescue ArgumentError
      text
    end

    def canonicalize(value)
      return value.stringify_keys.transform_values { |item| canonicalize(item) }.compact.sort.to_h if value.is_a?(Hash)
      return value.map { |item| canonicalize(item) } if value.is_a?(Array)

      canonicalize_scalar(value)
    end

    def canonicalize_scalar(value)
      return value ? '1' : '0' if value.in?([true, false])

      value.is_a?(Numeric) ? value.to_s.sub(/\.0+\z/, '') : value.to_s.strip.presence
    end
  end
end
