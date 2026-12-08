class Integrations::Medelement::ReceptionsDeltaService
  OVERLAP = 3.minutes
  MAX_CHANGED = 200
  CURSOR_NAME = 'receptions_delta'.freeze
  PollGuard = Integrations::Medelement::DeltaPollGuard
  DeltaSeen = Integrations::Medelement::DeltaSeenReception
  SyncService = Integrations::Medelement::ReceptionsSyncService
  ChangeMarker = Integrations::Medelement::ReceptionChangeMarker
  IntegrationChangedError = PollGuard::IntegrationChangedError
  SKIPPED_ERRORS = [Integrations::Medelement::AppointmentSnapshotGuard::StaleSnapshotError, SyncService::InvalidReceptionError,
                    Integrations::Medelement::ReceptionServiceRows::InvalidSnapshotError, ActiveRecord::RecordInvalid, Scheduling::Error].freeze

  def initialize(hook:, client: nil, configuration: nil, poll_guard: nil)
    @hook = hook
    @poll_guard = poll_guard || PollGuard.new(hook: hook)
    @configuration = configuration || Integrations::Medelement::Configuration.new(hook: hook)
    @client = client || Integrations::Medelement::Client.new(configuration: @configuration, lane: :sync_near)
  end

  def perform
    return :disabled unless enabled?

    @started_at = Time.current
    counts = { applied: 0, skipped: 0, complete: true }
    cursor = @poll_guard.start_poll!(CURSOR_NAME, overlap: OVERLAP)
    forward, retries = changed_codes(cursor, ApplicationRecord.uncached { deferred_retries })
    total = forward.size + retries.size
    apply_codes(forward, retries, counts)
    @poll_guard.finish_poll!(@started_at, configuration.incremental_receptions_interval_seconds, advance: counts[:complete])
    log_poll(cursor, total, counts)
    counts.merge(changed_codes: total)
  rescue PollGuard::PollAbortedError => e
    Rails.logger.warn("[MEDELEMENT::DELTA] hook=#{hook.id} #{e.message}")
    counts.merge(complete: false, changed_codes: total.to_i)
  end

  def validate_detail!(detail, code)
    valid = detail.is_a?(Hash) && detail['RECEPTION_CODE'].to_s == code &&
            (detail['REMOVED'].to_i == 1 || (detail['SERVICES'].is_a?(Array) && (detail['PROFILE_CODE'].presence || detail['PATIENT_CODE'].presence)))
    raise Integrations::Medelement::Client::ApiError, 'Medelement delta reception detail is incomplete' unless valid

    Integrations::Medelement::ProviderScope.validate_write!(detail, organization_id: configuration.organization_id)
  end

  def apply_detail!(detail, entry_cabinet_code: nil, snapshot_version: nil)
    with_db_retry do
      @poll_guard.verify!
      sync = SyncService.new(account: hook.account, client: client, configuration: configuration, write_guard: @poll_guard)
      sync.import_reported_reception!(detail, entry_cabinet_code: entry_cabinet_code, snapshot_version: snapshot_version)
    end
  rescue SyncService::OutOfScopeReception => e
    e
  end

  private

  attr_reader :hook, :client, :configuration

  def deferred_retries
    deferred = with_db_retry { DeltaSeen.deferred_for(hook.id, cutoff: DeltaSeen::PENDING_RETRY_TTL.ago) }
    @retry_versions = deferred.select { |_, observation| observation.is_a?(Hash) }.transform_values { |observation| observation['v'] }
    load_scope_snapshots(deferred.keys - @retry_versions.keys)
    deferred.filter_map do |code, observation|
      cabinets = observation.is_a?(Hash) ? Array(observation['c']) : changed_scope_cabinets(code, observation)
      [code, Array(cabinets).map { |cabinet| { 'COMPANY_CABINET_CODE' => cabinet } }] if cabinets
    end.to_h
  end

  def load_scope_snapshots(codes)
    return @scope_versions = {} if codes.empty?

    refs = codes.index_with { |code| external_ref(code) }
    @scope_versions, @scope_cabinets = with_db_retry do
      versions = hook.account.scheduling_appointments.where(external_ref: refs.values).pluck(:external_ref, :updated_at).to_h
      [refs.transform_values { |ref| versions[ref] }, SyncService.allowed_cabinets_map(hook.account)]
    end
  end

  def changed_scope_cabinets(code, (specialist, cabinets, stamp)) = (cabinets if scope_snapshot(specialist, @scope_versions[code]) != stamp)
  def enabled? = hook.enabled? && hook.feature_allowed? && configuration.sync_receptions? && configuration.incremental_receptions_enabled?
  def with_db_retry(&) = Integrations::Medelement::DbConnection.with_retry(&)
  def external_ref(code) = "#{ChangeMarker::REF_PREFIX}#{code}"
  def entry_cabinets(rows) = rows.filter_map { |row| Integrations::Medelement::CabinetAttributes.code(row) }.uniq
  def entry_cabinet_code(rows) = (cabinets = entry_cabinets(rows)).one? ? cabinets.first : cabinets.presence
  def scope_snapshot(specialist, updated_at) = ChangeMarker.scope_snapshot(@scope_cabinets.fetch(specialist, 'unmapped'), updated_at)

  def appt_updated_at(code) = with_db_retry { hook.account.scheduling_appointments.where(external_ref: external_ref(code)).pick(:updated_at) }

  def entries_seen?(code, latest, rows)
    markers = rows.map { |row| ChangeMarker.for_list_entry(row, time_zone: configuration.time_zone) }.uniq
    return false unless markers.size == 1 && (marker = markers.first)

    seen_marker?(latest, marker, rows, updated_at: @scope_versions.fetch(code) { appt_updated_at(code) })
  end

  def changed_codes(cursor, retries)
    from = cursor.last_success_at ? cursor.value - OVERLAP : cursor.value
    Integrations::Medelement::DbConnection.release_idle!
    entries = client.receptions_by_update_date(update_date_from: from.in_time_zone(configuration.time_zone).strftime('%d.%m.%Y %H:%M'))
    listed = entries.group_by { |e| reception_code!(e) }.sort.to_h
    @listed_codes = listed.keys.to_set
    retries.each_key { |code| retries[code] = listed.delete(code) || retries[code] }
    [listed, retries]
  end

  def apply_codes(forward, retries, counts)
    processed = 0
    prioritize_unseen_changes(forward).merge(retries).each do |code, entries|
      outcome = process_code(code, entries, processed)
      next counts[:skipped] += 1 if outcome == :seen
      return counts[:complete] = retries.key?(code) if outcome == :cap

      counts[outcome == :retry || outcome.is_a?(SyncService::OutOfScopeReception) ? :skipped : :applied] += 1
      processed += 1
    end
  end

  def process_code(code, entries, processed)
    latest = with_db_retry { DeltaSeen.latest_for(hook.id, code) }
    return :seen if latest && entries_seen?(code, latest, entries)
    return :cap if processed >= MAX_CHANGED

    detail, marker, snapshot = fetch_detail(code)
    pending_version = stale_retry_version(code, entries, detail, marker, latest)
    return :seen if !pending_version && seen_marker?(latest, marker, entries, detail: detail, updated_at: snapshot[:updated_at])

    result = pending_version ? :retry : apply_or_skip(code, detail, entries, snapshot)
    record_outcome!(code, detail, result) { observation_marker(detail, marker, result, entries, pending_version) }
  end

  def stale_retry_version(code, entries, detail, marker, latest)
    retrying = latest&.change_marker.to_s.start_with?(DeltaSeen::RETRY_PREFIX)
    applied = retrying ? with_db_retry { DeltaSeen.latest_applied_for(hook.id, code) } : latest
    observation = { retrying: retrying, applied_at: (applied&.processed_at if retrying), started_at: @started_at,
                    matching_applied_at: matching_time(applied, marker), overlap_start: (@started_at - OVERLAP if @listed_codes.include?(code)) }
    ChangeMarker.stale_retry_version(detail, entries, time_zone: configuration.time_zone, previous: @retry_versions[code], observation: observation)
  end

  def matching_time(applied, marker) = (applied.processed_at if applied&.change_marker == marker)

  def record_outcome!(code, detail, result)
    @poll_guard.synchronize do
      DeltaSeen.record!(hook: hook, reception_code: code, change_marker: yield)
    rescue ActiveRecord::RecordInvalid
      raise PollGuard::PollAbortedError, 'Medelement delta observation failed validation'
    end
    return :retry if result == :retry

    Integrations::Medelement::ScheduleChangeTracker.new(hook: hook).mark_reception!(detail) unless result.is_a?(SyncService::OutOfScopeReception)
    result
  end

  def observation_marker(detail, marker, result, entries, pending_version)
    case result
    when :retry
      code = detail['RECEPTION_CODE'].to_s
      rows = entries + [detail]
      previous = @retry_versions[code] if rows.any? { |row| ChangeMarker.provider_version(row) }
      version = pending_version || ChangeMarker.latest_version(rows, time_zone: configuration.time_zone, previous: previous)
      DeltaSeen.retry_marker(hook.id, code, entry_cabinets(entries), marker: marker, version: version, stale: pending_version.present?)
    when SyncService::OutOfScopeReception
      snapshot = ChangeMarker.scope_snapshot(result.allowed_cabinets, result.appointment_updated_at)
      DeltaSeen.scope_marker(SyncService.specialist_code(detail), reported_cabinets(detail, entries), snapshot, marker)
    else marker
    end
  end

  def reported_cabinets(detail, entries) = Array(detail&.[]('COMPANY_CABINET_CODE').to_s.presence || entry_cabinets(entries).sort)

  def apply_or_skip(code, detail, entries, snapshot_version)
    result = apply_detail!(detail, entry_cabinet_code: entry_cabinet_code(entries), snapshot_version: snapshot_version)
    result == :stale_snapshot ? :retry : result
  rescue *SKIPPED_ERRORS => e
    digest = Integrations::Medelement::ErrorSanitizer.digest(code)
    Rails.logger.warn("[MEDELEMENT::DELTA] Skipping reception for hook=#{hook.id} entity_digest=#{digest} reason=#{e.class}")
    :retry
  end

  def log_poll(cursor, total, counts)
    age = cursor.value ? (Time.current - cursor.value).to_i : 'pending'
    Rails.logger.info("[MEDELEMENT::DELTA] hook=#{hook.id} changed_codes=#{total} applied=#{counts[:applied]} skipped=#{counts[:skipped]} " \
                      "complete=#{counts[:complete]} interval=#{cursor.current_interval_seconds} cursor_age_seconds=#{age}")
  end

  def fetch_detail(code)
    version = appt_updated_at(code)
    Integrations::Medelement::DbConnection.release_idle!
    detail = client.get_reception(reception_code: code, version: :v2).tap { |card| validate_detail!(card, code) }
    [detail, ChangeMarker.call(detail, time_zone: configuration.time_zone), { exists: version.present?, updated_at: version }]
  end

  def prioritize_unseen_changes(changes)
    return changes if changes.size <= 1

    seen = with_db_retry { DeltaSeen.where(hook_id: hook.id, reception_code: changes.keys).distinct.pluck(:reception_code).to_set }
    seen.empty? || seen.size == changes.size ? changes : changes.partition { |code, _| seen.exclude?(code) }.flatten(1).to_h
  end

  def seen_marker?(latest, marker, entries, updated_at:, detail: nil)
    return false if latest.nil? || (updated_at && updated_at > latest.processed_at)

    return true if latest.change_marker == marker
    return false unless @scope_versions.key?(latest.reception_code)

    specialist = SyncService.specialist_code(detail || entries.first)
    latest.change_marker == DeltaSeen.scope_marker(specialist, reported_cabinets(detail, entries), scope_snapshot(specialist, updated_at), marker)
  end

  def reception_code!(entry)
    (entry.is_a?(Hash) && (entry['RECEPTION_CODE'] || entry['receptionCode'] || entry['reception_code'])).presence&.to_s ||
      raise(Integrations::Medelement::Client::ApiError, 'Medelement delta entry has no reception code')
  end
end
