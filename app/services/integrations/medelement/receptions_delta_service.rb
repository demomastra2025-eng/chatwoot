class Integrations::Medelement::ReceptionsDeltaService
  OVERLAP = 3.minutes
  MAX_CHANGED = 200
  CURSOR_NAME = 'receptions_delta'.freeze
  DeltaSeen = Integrations::Medelement::DeltaSeenReception
  SyncService = Integrations::Medelement::ReceptionsSyncService
  ChangeMarker = Integrations::Medelement::ReceptionChangeMarker
  IntegrationChangedError = Integrations::Medelement::DeltaPollGuard::IntegrationChangedError
  SKIPPED_ERRORS = [Integrations::Medelement::AppointmentSnapshotGuard::StaleSnapshotError, SyncService::InvalidReceptionError,
                    Integrations::Medelement::ReceptionServiceRows::InvalidSnapshotError, ActiveRecord::RecordInvalid, Scheduling::Error].freeze

  def initialize(hook:, client: nil, configuration: nil, renew_locks: nil)
    @hook = hook
    @poll_guard = Integrations::Medelement::DeltaPollGuard.new(hook: hook)
    @configuration = configuration || Integrations::Medelement::Configuration.new(hook: hook)
    @client = client || Integrations::Medelement::Client.new(configuration: @configuration, lane: :sync_near)
    @renew_locks = renew_locks
  end

  def perform
    return :disabled unless enabled?

    started_at = Time.current
    cursor = prepare_poll_state!
    forward, retries = changed_codes(cursor)
    counts = apply_codes(forward, retries)
    counts[:complete] = finish_poll!(cursor, started_at, counts[:complete])
    log_poll(cursor, total = forward.size + retries.size, counts)
    counts.merge(changed_codes: total)
  end

  def validate_detail!(detail, code)
    valid = detail.is_a?(Hash) && detail['RECEPTION_CODE'].to_s == code &&
            (detail['REMOVED'].to_i == 1 || (detail['SERVICES'].is_a?(Array) && (detail['PROFILE_CODE'].presence || detail['PATIENT_CODE'].presence)))
    raise Integrations::Medelement::Client::ApiError, 'Medelement delta reception detail is incomplete' unless valid

    Integrations::Medelement::ProviderScope.validate_write!(detail, organization_id: configuration.organization_id)
  end

  def apply_detail!(detail, entry_cabinet_code: nil, snapshot_version: nil)
    with_db_retry { import_guarded_detail!(detail, entry_cabinet_code: entry_cabinet_code, snapshot_version: snapshot_version) }
  rescue SyncService::OutOfScopeReception => e
    e
  end

  private

  attr_reader :hook, :client, :configuration

  def prepare_poll_state!
    @allowed_cabinets_map = @retry_queue_overflow = nil
    @scope_refusals = {}
    cursor = with_db_retry { Integrations::Medelement::SyncCursor.find_or_create_by!(hook: hook, name: CURSOR_NAME) }
    cursor.update!(value: cursor.created_at - OVERLAP) unless cursor.value
    @pending_retries = (@retries_loaded = cursor.load_pending_retries)&.dup || {}
    cursor
  end

  def import_guarded_detail!(detail, **args)
    @poll_guard.verify!
    sync = SyncService.new(account: hook.account, client: client, configuration: configuration, write_guard: @poll_guard)
    sync.import_reported_reception!(detail, **args)
  end

  def finish_poll!(cursor, started_at, batch_complete)
    @renew_locks&.call
    advance = batch_complete && !@retry_queue_overflow && !@retries_loaded.nil?
    @poll_guard.finish_poll!(cursor, started_at, configuration.incremental_receptions_interval_seconds, advance: advance) do
      with_db_retry { ChangeMarker.recheck_scope_refusals!(hook.account, @scope_refusals, @pending_retries) { |code, rows| queue_retry(code, rows) } }
      !@retries_loaded.nil? && save_retries!(cursor) && !@retry_queue_overflow
    end
  end

  def enabled? = hook.enabled? && hook.feature_allowed? && configuration.sync_receptions? && configuration.incremental_receptions_enabled?
  def latest_seen(code) = with_db_retry { DeltaSeen.latest_for(hook.id, code) }
  def with_db_retry(&) = Integrations::Medelement::DbConnection.with_retry(&)
  def clear_seen(code) = (@pending_retries.delete(code) && :seen) || :seen
  def save_retries!(cur) = (@retries_loaded.empty? && @pending_retries.empty?) || cur.save_pending_retries!(@pending_retries, limit: MAX_CHANGED)
  def entry_cabinet_code(rows) = (c = rows.filter_map { |r| Integrations::Medelement::CabinetAttributes.code(r) }.uniq).one? ? c[0] : c.presence

  def appt_updated_at(code)
    with_db_retry { hook.account.scheduling_appointments.where(external_ref: "#{ChangeMarker::REF_PREFIX}#{code}").pick(:updated_at) }
  end

  def entries_seen?(code, rows)
    markers = rows.map { |row| update_marker(row) }.uniq
    return false unless markers.size == 1 && (marker = markers.first) && (latest = latest_seen(code))

    seen_marker?(latest, marker, rows, updated_at: appt_updated_at(code))
  end

  def changed_codes(cursor)
    from = cursor.last_success_at ? cursor.value - OVERLAP : cursor.value
    Integrations::Medelement::DbConnection.release_idle!
    entries = client.receptions_by_update_date(update_date_from: from.in_time_zone(configuration.time_zone).strftime('%d.%m.%Y %H:%M'))
    listed = entries.group_by { |e| reception_code!(e) }.sort.to_h
    retries = @pending_retries.each_with_object({}) { |(code, item), acc| acc[code] = listed.delete(code) || item['entries'] }
    [listed, retries]
  end

  def apply_codes(forward, retries)
    counts = { applied: 0, skipped: 0, complete: true }
    processed = run_code_batch(prioritize_unseen_changes(forward), counts, 0, cap_incomplete: true)
    run_code_batch(retries, counts, processed, cap_incomplete: false) if counts[:complete]
    counts
  end

  def run_code_batch(batch, counts, processed, cap_incomplete:)
    batch.each do |code, entries|
      outcome = process_code(code, entries, processed)
      next counts[:skipped] += 1 if outcome == :seen
      return processed.tap { counts[:complete] &&= !cap_incomplete } if outcome == :cap

      counts[outcome == :retry || outcome.is_a?(SyncService::OutOfScopeReception) ? :skipped : :applied] += 1
      processed += 1
    end
    processed
  end

  def process_code(code, entries, processed)
    @renew_locks&.call
    return clear_seen(code) if entries_seen?(code, entries)
    return :cap if processed >= MAX_CHANGED

    detail, marker, snapshot = fetch_detail(code)
    latest = latest_seen(code)
    return clear_seen(code) if latest && seen_marker?(latest, marker, entries, detail: detail, updated_at: snapshot[:updated_at])

    apply_or_skip(code, detail, entries, snapshot).tap { |result| record_outcome!(code, detail, marker, result, entries) }
  end

  def record_outcome!(code, detail, marker, result, entries)
    return queue_retry(code, entries) if result == :retry

    snapshot = ChangeMarker.scope_snapshot(result.allowed_cabinets, result.appointment_updated_at) if result.is_a?(SyncService::OutOfScopeReception)
    seen_value = snapshot ? out_of_scope_marker(marker, detail, entries, snapshot) : marker
    with_db_retry { @poll_guard.synchronize { DeltaSeen.record!(hook: hook, reception_code: code, change_marker: seen_value) } }
    return @scope_refusals[code] = [SyncService.specialist_code(detail), snapshot, entries] if snapshot

    @pending_retries.delete(code)
    Integrations::Medelement::ScheduleChangeTracker.new(hook: hook).mark_reception!(detail)
  end

  def queue_retry(code, entries)
    existing = @pending_retries[code]
    item = Integrations::Medelement::SyncCursor.compact_retry_item(code, 'entries' => entries, 'at' => existing&.dig('at') || Time.current.to_i)
    return @retry_queue_overflow = true if item.nil? || (existing.nil? && @pending_retries.size >= MAX_CHANGED)

    @pending_retries.delete(code)
    @pending_retries[code] = item
  end

  def apply_or_skip(code, detail, entries, snapshot_version)
    result = apply_detail!(detail, entry_cabinet_code: entry_cabinet_code(entries), snapshot_version: snapshot_version)
    result == :stale_snapshot ? :retry : result
  rescue *SKIPPED_ERRORS => e
    digest = Integrations::Medelement::ErrorSanitizer.digest(code)
    Rails.logger.warn("[MEDELEMENT::DELTA] Skipping reception for hook=#{hook.id} entity_digest=#{digest} reason=#{e.class}")
    :retry
  end

  def out_of_scope_marker(marker, detail, entries, snapshot)
    reported = detail.to_h['COMPANY_CABINET_CODE'].to_s.presence || Array(entry_cabinet_code(entries)).map(&:to_s).sort.join(',')
    "out_of_scope:#{reported}:#{snapshot}:#{marker}"
  end

  def update_marker(entry)
    return 'removed' if entry['REMOVED'].to_i == 1
    return if ChangeMarker.provider_version(entry).present? || !ChangeMarker.status_present?(entry)
    return unless (ChangeMarker::FIELDS - entry.keys).empty? && (entry['PATIENT_CODE'].present? || entry['PROFILE_CODE'].present?)

    ChangeMarker.call(entry, time_zone: configuration.time_zone)
  end

  def log_poll(cursor, total, counts)
    age = cursor.value ? (Time.current - cursor.value).to_i : 'pending'
    Rails.logger.info("[MEDELEMENT::DELTA] hook=#{hook.id} changed_codes=#{total} applied=#{counts[:applied]} skipped=#{counts[:skipped]} " \
                      "complete=#{counts[:complete]} interval=#{cursor.current_interval_seconds} cursor_age_seconds=#{age}")
  end

  def fetch_detail(code)
    version = appt_updated_at(code)
    Integrations::Medelement::DbConnection.release_idle!
    detail = client.get_reception(reception_code: code, version: :v2)
    validate_detail!(detail, code)
    [detail, ChangeMarker.call(detail, time_zone: configuration.time_zone), { exists: version.present?, updated_at: version }]
  end

  def prioritize_unseen_changes(changes)
    return changes if changes.size <= 1

    seen = with_db_retry { DeltaSeen.where(hook_id: hook.id, reception_code: changes.keys).distinct.pluck(:reception_code).to_set }
    seen.empty? || seen.size == changes.size ? changes : changes.partition { |code, _| seen.exclude?(code) }.flatten(1).to_h
  end

  def seen_marker?(latest, marker, entries, updated_at:, detail: nil)
    return false if updated_at && updated_at > latest.processed_at

    return latest.change_marker == marker unless latest.change_marker.start_with?('out_of_scope:')

    specialist = SyncService.specialist_code(detail || entries.first)
    refused_snapshot = ChangeMarker.scope_snapshot(allowed_cabinets_map.fetch(specialist, 'unmapped'), updated_at)
    return false unless latest.change_marker == out_of_scope_marker(marker, detail, entries, refused_snapshot)

    @scope_refusals[latest.reception_code] = [specialist, refused_snapshot, entries]
  end

  def allowed_cabinets_map = (@allowed_cabinets_map ||= with_db_retry { SyncService.allowed_cabinets_map(hook.account) })

  def reception_code!(entry)
    (entry.is_a?(Hash) && (entry['RECEPTION_CODE'] || entry['receptionCode'] || entry['reception_code'])).presence&.to_s ||
      raise(Integrations::Medelement::Client::ApiError, 'Medelement delta entry has no reception code')
  end
end
