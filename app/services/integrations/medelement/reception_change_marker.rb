class Integrations::Medelement::ReceptionChangeMarker
  FIELDS = %w[RECEPTION_CODE STARTTIME ENDTIME ACTIVE REMOVED SPECIALIST_CODE SERVICES VISIT_STATUS_NAME].freeze
  STATUS_KEYS = %w[VISIT_STATUS_NAME RECEPTION_STATUS STATUS].freeze
  UPDATE_VERSION_KEYS = %w[UPDATED_AT UPDATE_DATETIME UPDATE_DATE LAST_UPDATE_DATE UPDATED MODIFIED_AT CHANGE_DATE].freeze
  DOT_TIME_PATTERN = /\A(\d{2})\.(\d{2})\.(\d{4})\s+(\d{2}):(\d{2})(?::(\d{2}))?\z/
  REF_PREFIX = Integrations::Medelement::AppointmentImporterService::RECEPTION_EXTERNAL_REF_PREFIX
  MAX_EXPECTED_VALUES = 24
  MAX_VERSION_BYTES = 128
  RESERVED_VERSION_PREFIXES = %w[unconfirmed: sha256: raw:].freeze

  class << self
    def call(reception, time_zone: nil)
      raw = reception.to_h.stringify_keys
      return 'removed' if removed?(raw['REMOVED'])

      Digest::SHA256.hexdigest(canonical_payload(raw, resolve_time_zone(time_zone)).to_json)
    end

    def provider_version(reception) = raw_code(reception.to_h.stringify_keys, *UPDATE_VERSION_KEYS)
    def status_present?(reception) = raw_code(reception.to_h.stringify_keys, *STATUS_KEYS).present?
    def provider_updated_at(reception, time_zone: nil) = parse_time(provider_version(reception), resolve_time_zone(time_zone))
    def scope_snapshot(allowed, updated_at) = [allowed.to_s, updated_at ? "#{updated_at.to_i}.#{updated_at.usec}" : 'absent'].join(':')
    def compact_version(raw) = raw.to_s.bytesize > MAX_VERSION_BYTES ? encode_opaque(raw) : raw.presence&.to_s

    def encode_opaque(raw)
      return unless (text = raw.presence&.to_s)
      return "sha256:#{Digest::SHA256.hexdigest(text)}" if text.bytesize > MAX_VERSION_BYTES - 'raw:'.bytesize

      text.start_with?(*RESERVED_VERSION_PREFIXES) ? "raw:#{text}" : text
    end

    def latest_version(entries, time_zone:, previous: nil, min_time: nil)
      zone = resolve_time_zone(time_zone)
      times, opaque = version_candidates(entries, zone)
      previous_at = parse_time(previous, zone)
      times = times.select { |at| at > min_time } if min_time && previous.present? && previous_at.nil?
      latest = [previous_at, *times].compact.max
      latest ? iso_version(latest) : (encode_opaque(opaque.max) || previous.presence)
    end

    def stale_retry_state(detail, entries, time_zone:, retry_state:, observation:)
      started_at, previous, expected = retry_state.to_h.values_at('at', 'v', 'e')
      card_at = provider_updated_at(detail, time_zone: time_zone)
      version = latest_version(entries, time_zone: time_zone, previous: previous, min_time: card_at || observation[:applied_at])
      expected = nil if card_at && started_at && card_at > Time.at(started_at.to_i).utc
      fields = stale_fields(detail, version, time_zone: time_zone, entries: entries, observation: observation.merge(expected: expected))
      [version || "unconfirmed:#{observation.fetch(:started_at).to_i}", fields.presence] if fields
    end

    def for_list_entry(entry, time_zone:)
      return 'removed' if entry['REMOVED'].to_i == 1
      return if provider_version(entry).present? || !status_present?(entry)

      call(entry, time_zone: time_zone) if (FIELDS - entry.keys).empty? && (entry['PATIENT_CODE'].present? || entry['PROFILE_CODE'].present?)
    end

    private

    def version_candidates(entries, zone)
      versions = entries.filter_map { |entry| provider_version(entry) }.map { |raw| parse_time(raw, zone) || raw }
      versions.partition { |version| version.respond_to?(:utc) }
    end

    def stale_fields(detail, version, time_zone:, entries:, observation:)
      zone = resolve_time_zone(time_zone)
      detail_raw = provider_version(detail)
      times = [detail_raw, version].map { |raw| parse_time(raw, zone) }
      same_content = observation[:matching_applied_at].present?
      dated = times.all?
      stale = dated ? older_version?(detail_raw, *times, same_content: same_content) : unconfirmed_version?(version, detail_raw, *times, observation)
      context = observation.merge(stale: stale, changed_date: (times.first unless same_content))
      pending = pending_fields(entries, card_fields(detail, zone), zone, times, context)
      pending.presence || ({} if stale)
    end

    def pending_fields(entries, card, zone, times, observation)
      expected, stale, changed_date = observation.values_at(:expected, :stale, :changed_date)
      pending = remaining_expected(expected, card)
      overflowed = pending.select { |_, value| value == true }.keys
      ignore_undated = changed_date && times.last ? card.keys - overflowed : []
      conflicts, removal_reported, confirmed = contradicting_fields(entries, card, zone, times.compact.max, ignore_undated: ignore_undated)
      # A dated row can corroborate an equal-time card even when the retry still holds an opaque version.
      pending.clear if changed_date && [!stale, conflicts.empty?, pending.values.all?(true), (overflowed - confirmed).empty?].all?
      merge_expected(pending, conflicts)
      confirmed_removal?(card, pending, stale, expected, removal_reported) ? {} : pending
    end

    def confirmed_removal?(card, pending, stale, expected, reported)
      !stale && card['REMOVED'] == '1' && !pending.key?('REMOVED') && (reported || unpack_values(expected&.[]('REMOVED')).include?('1'))
    end

    def older_version?(raw, detail_at, expected_at, same_content:)
      minute_precision = !same_content && raw.match?(/\d{2}:\d{2}/) && !raw.match?(/\d{2}:\d{2}:\d{2}/)
      minute_precision ? detail_at.change(sec: 0) < expected_at.change(sec: 0) : detail_at < expected_at
    end

    def unconfirmed_version?(version, detail_raw, detail_at, expected_at, observation)
      return false unless (applied_at = observation[:matching_applied_at])
      return observation[:retrying] || applied_at < expected_at if expected_at
      return encode_opaque(detail_raw) != version if version.present?

      (from = observation[:overlap_start]).present? && [applied_at, detail_at].compact.min < from
    end

    def contradicting_fields(entries, card, zone, cutoff, ignore_undated:)
      rows = relevant_rows(entries, zone, cutoff)
      card_pairs = card.to_a
      confirmed = rows.flat_map { |at, fields| at ? fields.to_a & card_pairs : [] }.map(&:first)
      conflicts = rows.each_with_object({}) { |(at, fields), pending| merge_expected(pending, entry_conflicts(fields, card, at, ignore_undated)) }
      [conflicts, rows.any? { |_, fields| fields['REMOVED'] == '1' }, confirmed]
    end

    def relevant_rows(entries, zone, cutoff)
      rows = entries.map { |entry| [parse_time(provider_version(entry), zone), asserted_fields(entry.stringify_keys, zone)] }
      superseded, relevant = rows.partition { |at, _| at && cutoff && at < cutoff }
      relevant.reject { |at, fields| undated_copy?(at, fields, superseded) }
    end

    def card_fields(detail, zone)
      card = comparable_fields(detail.stringify_keys, zone)
      start_at, end_at = detail.values_at('STARTTIME', 'ENDTIME').map { |raw| parse_time(raw, zone) }
      # Let import validation handle an invalid end time while still checking other fields.
      start_at && end_at && end_at <= start_at ? card.except('ENDTIME') : card
    end

    def asserted_fields(entry, zone)
      fields = comparable_fields(entry, zone).merge('PATIENT_CODE' => raw_code(entry, 'PATIENT_CODE', 'PROFILE_CODE'))
      fields['SERVICES'] = canonical_services(entry) unless entry['SERVICES'].nil?
      fields.delete('REMOVED') if entry['REMOVED'].to_s.strip.empty?
      fields.delete('PROVIDER_STATUS') unless status_present?(entry)
      fields.select { |key, value| value || key == 'PROVIDER_STATUS' }
    end

    def entry_conflicts(fields, card, at, ignore_undated)
      fields.slice(*card.keys).select { |key, value| value != card[key] && (at || ignore_undated.exclude?(key) || terminal_field?(key, value)) }
    end

    def undated_copy?(at, fields, superseded) = at.nil? && fields.present? && superseded.any? { |_, old| fields <= old }
    def terminal_field?(key, value) = key == 'REMOVED' || (key == 'PROVIDER_STATUS' && value.present?)

    def remaining_expected(expected, card)
      comparable = expected.to_h.select { |key, value| card.key?(key) || value == true }
      unresolved = comparable.to_h { |key, value| [key, unpack_values(value) - [card[key]]] }
      unresolved.reject { |_, values| values.empty? }.transform_values { |values| pack_values(values) }
    end

    def merge_expected(left, right) = left.merge!(right) { |_, old, new| pack_values(unpack_values(old) | unpack_values(new)) }
    def unpack_values(value) = value.is_a?(Array) ? value : [value]

    def pack_values(values)
      return true if values.include?(true) || values.size > MAX_EXPECTED_VALUES

      values.size == 1 ? values.first : values
    end

    def canonical_payload(raw, zone)
      codes = { 'PATIENT_CODE' => raw_code(raw, 'PATIENT_CODE', 'PROFILE_CODE'), 'RECEPTION_CODE' => raw_code(raw, 'RECEPTION_CODE') }
      # Preserve fingerprints already stored for applied cards.
      services = Array(raw['SERVICES']).filter_map { |row| canonicalize(row) }
      comparable_fields(raw, zone).merge(codes, 'SERVICES' => services).sort.to_h
    end

    def comparable_fields(raw, zone)
      { 'ACTIVE' => normalize_flag(raw['ACTIVE']), 'ENDTIME' => normalize_time(raw['ENDTIME'], zone),
        'PROVIDER_STATUS' => normalize_provider_status(raw), 'REMOVED' => removed?(raw['REMOVED']) ? '1' : '0',
        'SPECIALIST_CODE' => raw_code(raw, 'SPECIALIST_CODE', 'specialistCode'), 'STARTTIME' => normalize_time(raw['STARTTIME'], zone) }
    end

    def canonical_services(raw)
      Array(raw['SERVICES']).filter_map do |row|
        next canonicalize(row) unless row.is_a?(Hash)

        row = row.stringify_keys
        canonicalize(row.except('DELETED')) unless Integrations::Medelement::ReceptionServiceRows::DELETED_TYPE.cast(row['DELETED'])
      end
    end

    def raw_code(raw, *keys) = keys.filter_map { |key| raw[key].to_s.strip.presence }.first
    def removed?(value) = value == true || value.to_s.strip.casecmp('true').zero? || value.to_s.to_i == 1
    def normalize_flag(value) = value.to_s.strip.then { |text| { 'true' => '1', 'false' => '0', '' => nil }.fetch(text.downcase, text) }
    def normalize_time(value, zone) = (parsed = parse_time(value, zone)) ? parsed.utc.iso8601 : value.to_s.strip.presence
    def iso_version(at) = at.utc.iso8601(at.nsec.zero? ? 0 : 9)
    def resolve_time_zone(zone) = (zone.present? && ActiveSupport::TimeZone[zone]) || ActiveSupport::TimeZone[Scheduling::Constants::DEFAULT_TIMEZONE]

    def normalize_provider_status(raw)
      status = STATUS_KEYS.filter_map { |key| raw[key].to_s.downcase.squish.presence }.first
      imp = Integrations::Medelement::AppointmentImporterService
      return 'no_show' if status.in?(imp::NO_SHOW_PROVIDER_STATUSES)
      return 'cancelled' if status.in?(imp::CANCELLED_PROVIDER_STATUSES)

      'completed' if status.in?(imp::COMPLETED_PROVIDER_STATUSES)
    end

    def parse_time(value, zone)
      return value if value.respond_to?(:utc)
      return nil if (text = value.to_s.strip).empty? || text.start_with?(*RESERVED_VERSION_PREFIXES)

      (m = text.match(DOT_TIME_PATTERN)) ? zone.local(m[3].to_i, m[2].to_i, m[1].to_i, m[4].to_i, m[5].to_i, m[6].to_i) : zone.parse(text)
    rescue ArgumentError
      nil
    end

    def canonicalize(value)
      return value.stringify_keys.transform_values { |item| canonicalize(item) }.compact.sort.to_h if value.is_a?(Hash)
      return value.map { |item| canonicalize(item) } if value.is_a?(Array)
      return normalize_flag(value) if value.in?([true, false])

      value.is_a?(Numeric) ? value.to_s.sub(/\.0+\z/, '') : value.to_s.strip.presence
    end
  end
end
