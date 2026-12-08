class Integrations::Medelement::ReceptionChangeMarker
  FIELDS = %w[RECEPTION_CODE STARTTIME ENDTIME ACTIVE REMOVED SPECIALIST_CODE SERVICES VISIT_STATUS_NAME].freeze
  STATUS_KEYS = %w[VISIT_STATUS_NAME RECEPTION_STATUS STATUS].freeze
  UPDATE_VERSION_KEYS = %w[UPDATED_AT UPDATE_DATETIME UPDATE_DATE LAST_UPDATE_DATE UPDATED MODIFIED_AT CHANGE_DATE].freeze
  DOT_TIME_PATTERN = /\A(\d{2})\.(\d{2})\.(\d{4})\s+(\d{2}):(\d{2})(?::(\d{2}))?\z/
  REF_PREFIX = Integrations::Medelement::AppointmentImporterService::RECEPTION_EXTERNAL_REF_PREFIX

  class << self
    def call(reception, time_zone: nil)
      raw = reception.to_h.stringify_keys
      return 'removed' if removed?(raw['REMOVED'])

      Digest::SHA256.hexdigest(canonical_payload(raw, resolve_time_zone(time_zone)).to_json)
    end

    def provider_version(reception) = raw_code(reception.to_h.stringify_keys, *UPDATE_VERSION_KEYS)
    def status_present?(reception) = raw_code(reception.to_h.stringify_keys, *STATUS_KEYS).present?
    def provider_updated_at(reception, time_zone: nil) = version_time(provider_version(reception), time_zone: time_zone)

    def latest_version(entries, time_zone:)
      versions = entries.filter_map { |entry| provider_version(entry) }
      zone = resolve_time_zone(time_zone)
      latest = versions.filter_map { |version| parse_time(version, zone) }.max
      return versions.max unless latest

      latest.utc.iso8601(latest.nsec.zero? ? 0 : 9)
    end

    def stale_version?(detail, version, time_zone:)
      return false unless (expected_at = version_time(version, time_zone: time_zone))

      (detail_at = provider_updated_at(detail, time_zone: time_zone)) && detail_at < expected_at
    end

    def for_list_entry(entry, time_zone:)
      return 'removed' if entry['REMOVED'].to_i == 1
      return if provider_version(entry).present? || !status_present?(entry)
      return unless (FIELDS - entry.keys).empty? && (entry['PATIENT_CODE'].present? || entry['PROFILE_CODE'].present?)

      call(entry, time_zone: time_zone)
    end

    def scope_snapshot(allowed, updated_at)
      stamp = updated_at ? "#{updated_at.to_i}.#{updated_at.usec}" : 'absent'
      "#{allowed}:#{stamp}"
    end

    private

    def version_time(version, time_zone:) = parse_time(version, resolve_time_zone(time_zone))

    def canonical_payload(raw, zone)
      { 'ACTIVE' => normalize_flag(raw['ACTIVE']), 'ENDTIME' => normalize_time(raw['ENDTIME'], zone),
        'PATIENT_CODE' => raw_code(raw, 'PATIENT_CODE', 'PROFILE_CODE'), 'PROVIDER_STATUS' => normalize_provider_status(raw),
        'RECEPTION_CODE' => raw_code(raw, 'RECEPTION_CODE'), 'REMOVED' => '0',
        'SERVICES' => Array(raw['SERVICES']).filter_map { |row| canonicalize(row) },
        'SPECIALIST_CODE' => raw_code(raw, 'SPECIALIST_CODE', 'specialistCode'), 'STARTTIME' => normalize_time(raw['STARTTIME'], zone) }
    end

    def raw_code(raw, *keys) = keys.filter_map { |key| raw[key].to_s.strip.presence }.first
    def removed?(value) = value == true || value.to_s.strip.casecmp('true').zero? || value.to_i == 1
    def normalize_time(value, zone) = (parsed = parse_time(value, zone)) ? parsed.utc.iso8601 : value.to_s.strip.presence
    def resolve_time_zone(zone) = (zone.present? && ActiveSupport::TimeZone[zone]) || ActiveSupport::TimeZone[Scheduling::Constants::DEFAULT_TIMEZONE]

    def normalize_flag(value)
      return nil if (text = value.to_s.strip).empty?
      return '1' if value == true || text.casecmp('true').zero?

      value == false || text.casecmp('false').zero? ? '0' : text
    end

    def normalize_provider_status(raw)
      status = STATUS_KEYS.filter_map { |key| raw[key].to_s.downcase.squish.presence }.first
      imp = Integrations::Medelement::AppointmentImporterService
      return 'no_show' if status.in?(imp::NO_SHOW_PROVIDER_STATUSES)
      return 'cancelled' if status.in?(imp::CANCELLED_PROVIDER_STATUSES)

      'completed' if status.in?(imp::COMPLETED_PROVIDER_STATUSES)
    end

    def parse_time(value, zone)
      return value if value.respond_to?(:utc)
      return nil if (text = value.to_s.strip).empty?

      (m = text.match(DOT_TIME_PATTERN)) ? zone.local(m[3].to_i, m[2].to_i, m[1].to_i, m[4].to_i, m[5].to_i, m[6].to_i) : zone.parse(text)
    rescue ArgumentError
      nil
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
