class Integrations::Medelement::ReceptionsDeltaService
  OVERLAP = 3.minutes
  MAX_CHANGED = 200
  CURSOR_NAME = 'receptions_delta'.freeze
  DeltaSeen = Integrations::Medelement::DeltaSeenReception
  SyncService = Integrations::Medelement::ReceptionsSyncService
  ChangeMarker = Integrations::Medelement::ReceptionChangeMarker
  REF_PREFIX = Integrations::Medelement::AppointmentImporterService::RECEPTION_EXTERNAL_REF_PREFIX
  IntegrationChangedError = Integrations::Medelement::DeltaPollGuard::IntegrationChangedError
  SKIPPED_ERRORS = [Integrations::Medelement::AppointmentSnapshotGuard::StaleSnapshotError, SyncService::InvalidReceptionError,
                    Integrations::Medelement::ReceptionServiceRows::InvalidSnapshotError, ActiveRecord::RecordInvalid, Scheduling::Error].freeze
  Skipped = Data.define(:reason)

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
    counts[:complete] = !@retries_loaded.nil? && save_retries!(cursor) && counts[:complete] && !@retry_queue_overflow
    finish_poll!(cursor, started_at, counts[:complete])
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
    SyncService::OutOfScope.new(reason: e.reason, allowed_cabinets: e.allowed_cabinets, appointment_updated_at: e.appointment_updated_at)
  end

  private

  attr_reader :hook, :client, :configuration

  def prepare_poll_state!
    @allowed_cabinets_map = @retry_queue_overflow = nil
    cursor = find_cursor
    cursor.update!(value: cursor.created_at - OVERLAP) unless cursor.value
    @had_retries = (@retries_loaded = cursor.load_pending_retries).present?
    @pending_retries = @retries_loaded ? @retries_loaded.dup : {}
    cursor
  end

  def import_guarded_detail!(detail, **args)
    @poll_guard.verify!
    sync = SyncService.new(account: hook.account, client: client, configuration: configuration, write_guard: @poll_guard)
    return sync.import_reported_reception!(detail, **args) if sync.is_a?(SyncService)

    @poll_guard.synchronize { sync.import_reported_reception!(detail, **args) }
  end

  def finish_poll!(cursor, started_at, complete)
    audit = Integrations::Medelement::DeltaMissAudit.new(hook: hook) if complete
    with_db_retry do
      @poll_guard.synchronize do
        cursor.update!(value: complete ? started_at : cursor.value, last_poll_at: started_at,
                       last_success_at: complete ? Time.current : cursor.last_success_at,
                       current_interval_seconds: configuration.incremental_receptions_interval_seconds)
        audit&.resolve_candidates!(poll_completed_at: Time.current)
      end
    end
  end

  def enabled? = hook.enabled? && hook.feature_allowed? && configuration.sync_receptions? && configuration.incremental_receptions_enabled?
  def refused?(outcome) = outcome.is_a?(Skipped) || outcome.is_a?(SyncService::OutOfScope)
  def latest_seen(code) = with_db_retry { DeltaSeen.latest_for(hook.id, code) }
  def find_cursor = with_db_retry { Integrations::Medelement::SyncCursor.find_or_create_by!(hook: hook, name: CURSOR_NAME) }
  def with_db_retry(&) = Integrations::Medelement::DbConnection.with_retry(&)
  def appt_updated_at(code) = with_db_retry { hook.account.scheduling_appointments.where(external_ref: "#{REF_PREFIX}#{code}").pick(:updated_at) }
  def clear_seen(code) = (@pending_retries.delete(code) && :seen) || :seen

  def entries_seen?(key, rows) = (lat = rows.any? && latest_seen(key)) && rows.all? { |r| (m = update_marker(r)) && seen_marker?(lat, key, m, rows) }
  def save_retries!(cur) = (!@had_retries && @pending_retries.empty?) || cur.save_pending_retries!(@pending_retries, limit: MAX_CHANGED)
  def entry_cabinet_code(rows) = (c = rows.filter_map { |r| Integrations::Medelement::CabinetAttributes.code(r) }.uniq).one? ? c[0] : c.presence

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

      counts[refused?(outcome) ? :skipped : :applied] += 1
      processed += 1
    end
    processed
  end

  def process_code(code, entries, processed)
    @renew_locks&.call
    return clear_seen(code) if entries_seen?(code, entries)
    return :cap if processed >= MAX_CHANGED

    detail, marker, snapshot = fetch_detail(code)
    return clear_seen(code) if seen_marker?(latest_seen(code), code, marker, entries, detail: detail, snapshot: snapshot)

    apply_or_skip(code, detail, entries, snapshot).tap { |result| record_outcome!(code, detail, marker, result, entries) }
  end

  def record_outcome!(code, detail, marker, result, entries)
    return queue_retry(code, entries) if result.is_a?(Skipped)

    seen_value = result.is_a?(SyncService::OutOfScope) ? out_of_scope_marker(marker, detail, entries, scope: result) : marker
    with_db_retry { @poll_guard.synchronize { DeltaSeen.record!(hook: hook, reception_code: code, change_marker: seen_value) } }
    return queue_retry(code, entries) if result.is_a?(SyncService::OutOfScope) && seen_value != fresh_scope_marker(code, marker, detail, entries)

    @pending_retries.delete(code)
    Integrations::Medelement::ScheduleChangeTracker.new(hook: hook).mark_reception!(detail) unless refused?(result)
  end

  # Marker of the current DB state, mapping re-read instead of memoized. It differs from the recorded refusal when another
  # session changed the scope meanwhile, so the code stays queued and a poll outside OVERLAP re-reads it.
  def fresh_scope_marker(code, *) = (@allowed_cabinets_map = nil) || out_of_scope_marker(*, updated_at: appt_updated_at(code))

  def queue_retry(code, entries)
    existing = @pending_retries[code]
    item = Integrations::Medelement::SyncCursor.compact_retry_item(code, 'entries' => entries, 'at' => existing&.dig('at') || Time.current.to_i)
    return @retry_queue_overflow = true if item.nil? || (existing.nil? && @pending_retries.size >= MAX_CHANGED)

    @pending_retries.delete(code)
    @pending_retries[code] = item
  end

  def apply_or_skip(code, detail, entries, snapshot_version)
    result = apply_detail!(detail, entry_cabinet_code: entry_cabinet_code(entries), snapshot_version: snapshot_version)
    result == :stale_snapshot ? Skipped.new(reason: :stale_snapshot) : result
  rescue *SKIPPED_ERRORS => e
    digest = Integrations::Medelement::ErrorSanitizer.digest(code)
    Rails.logger.warn("[MEDELEMENT::DELTA] Skipping reception for hook=#{hook.id} entity_digest=#{digest} reason=#{e.class}")
    Skipped.new(reason: e.class.name.demodulize.underscore.to_sym)
  end

  def out_of_scope_marker(marker, detail, entries, scope: nil, updated_at: nil)
    reported = detail.to_h['COMPANY_CABINET_CODE'].to_s.presence || Array(entry_cabinet_code(entries)).map(&:to_s).sort.join(',')
    allowed = scope&.allowed_cabinets || allowed_cabinets_for(detail || entries.first)
    stamp = SyncService.appointment_stamp(scope ? scope.appointment_updated_at : updated_at)
    "out_of_scope:#{reported}:#{allowed}:#{stamp}:#{marker}"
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

  def seen_marker?(latest, code, marker, entries, **context)
    return false unless latest

    updated_at = context[:snapshot] ? context[:snapshot][:updated_at] : appt_updated_at(code)
    return false if updated_at && updated_at > latest.processed_at

    return latest.change_marker == marker unless latest.change_marker.start_with?('out_of_scope:')

    latest.change_marker == out_of_scope_marker(marker, context[:detail], entries, updated_at: updated_at)
  end

  def allowed_cabinets_for(row) = (s = SyncService.specialist_code(row)).blank? ? 'unmapped' : allowed_cabinets_map.fetch(s, 'unmapped')
  def allowed_cabinets_map = (@allowed_cabinets_map ||= with_db_retry { SyncService.allowed_cabinets_map(hook.account) })

  def reception_code!(entry)
    (entry.is_a?(Hash) && (entry['RECEPTION_CODE'] || entry['receptionCode'] || entry['reception_code'])).presence&.to_s ||
      raise(Integrations::Medelement::Client::ApiError, 'Medelement delta entry has no reception code')
  end
end
