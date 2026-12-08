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
    def provider_updated_at(reception, time_zone: nil) = parse_time(provider_version(reception), resolve_time_zone(time_zone))

    def latest_version(entries, time_zone:, previous: nil)
      versions = entries.filter_map { |entry| provider_version(entry) }
      zone = resolve_time_zone(time_zone)
      latest = (versions + [previous]).filter_map { |version| parse_time(version, zone) }.max
      return versions.max || previous.presence unless latest

      latest.utc.iso8601(latest.nsec.zero? ? 0 : 9)
    end

    def stale_version?(detail, version, time_zone:, entries:, observation:)
      zone = resolve_time_zone(time_zone)
      detail_raw = provider_version(detail)
      detail_at, expected_at = [detail_raw, version].map { |raw| parse_time(raw, zone) }
      same_content = observation[:matching_applied_at].present?
      return true if same_content && contradicts_detail?(entries, detail, zone, [detail_at, expected_at].compact.max)
      return older_version?(detail_raw, detail_at, expected_at, same_content: same_content) if detail_at && expected_at

      unconfirmed_version?(version, detail_raw, detail_at, expected_at, observation)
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

    def older_version?(raw, detail_at, expected_at, same_content:)
      return detail_at < expected_at if raw.match?(/\d{2}:\d{2}:\d{2}/) || !raw.match?(/\d{2}:\d{2}/)

      detail_minute = detail_at.change(sec: 0)
      expected_minute = expected_at.change(sec: 0)
      detail_minute < expected_minute || (same_content && detail_minute == expected_minute)
    end

    def unconfirmed_version?(version, detail_raw, detail_at, expected_at, observation)
      return false unless (applied_at = observation[:matching_applied_at])
      return observation[:retrying] || applied_at < expected_at if expected_at
      return detail_raw != version if version.present?

      from = observation[:overlap_start]
      from.present? && [applied_at, detail_at].compact.min < from
    end

    def contradicts_detail?(entries, detail, zone, cutoff)
      card = comparable_fields(detail.stringify_keys, zone)
      entries.any? do |entry|
        at = parse_time(provider_version(entry), zone)
        (!at || !cutoff || at >= cutoff) && contradicts_card?(entry.stringify_keys, card, zone)
      end
    end

    def contradicts_card?(entry, card, zone)
      fields = comparable_fields(entry, zone)
      fields.delete('REMOVED') if entry['REMOVED'].to_s.strip.empty?
      fields.delete('PROVIDER_STATUS') unless status_present?(entry)
      fields.any? { |key, value| (value || key == 'PROVIDER_STATUS') && value != card[key] }
    end

    def canonical_payload(raw, zone)
      comparable_fields(raw, zone).merge(
        'PATIENT_CODE' => raw_code(raw, 'PATIENT_CODE', 'PROFILE_CODE'), 'RECEPTION_CODE' => raw_code(raw, 'RECEPTION_CODE'),
        'SERVICES' => Array(raw['SERVICES']).filter_map { |row| canonicalize(row) }
      ).sort.to_h
    end

    def comparable_fields(raw, zone)
      { 'ACTIVE' => normalize_flag(raw['ACTIVE']), 'ENDTIME' => normalize_time(raw['ENDTIME'], zone),
        'PROVIDER_STATUS' => normalize_provider_status(raw), 'REMOVED' => removed?(raw['REMOVED']) ? '1' : '0',
        'SPECIALIST_CODE' => raw_code(raw, 'SPECIALIST_CODE', 'specialistCode'), 'STARTTIME' => normalize_time(raw['STARTTIME'], zone) }
    end

    def raw_code(raw, *keys) = keys.filter_map { |key| raw[key].to_s.strip.presence }.first
    def removed?(value) = value == true || value.to_s.strip.casecmp('true').zero? || value.to_s.to_i == 1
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
      return nil if (text = value.to_s.strip).empty? || text.start_with?('unconfirmed:')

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
