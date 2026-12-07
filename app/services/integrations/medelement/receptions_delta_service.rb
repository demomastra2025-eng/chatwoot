class Integrations::Medelement::ReceptionsDeltaService
  OVERLAP = 3.minutes
  MAX_CHANGED = 200
  CURSOR_NAME = 'receptions_delta'.freeze
  DeltaSeen = Integrations::Medelement::DeltaSeenReception
  IntegrationChangedError = Integrations::Medelement::DeltaPollGuard::IntegrationChangedError
  # The refusals of the importer for a single reception. The regular sync skips such a reception, the stale status
  # reconciliation too, and so does this poll: one bad reception must not stall the others.
  SKIPPED_ERRORS = [
    Integrations::Medelement::AppointmentSnapshotGuard::StaleSnapshotError,
    Integrations::Medelement::ReceptionsSyncService::InvalidReceptionError,
    Integrations::Medelement::ReceptionServiceRows::InvalidSnapshotError,
    ActiveRecord::RecordInvalid,
    Scheduling::Error
  ].freeze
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
    cursor = find_cursor
    initialize_lower_bound!(cursor)
    changes = changed_codes(cursor)
    counts = apply_codes(changes)
    finish_poll!(cursor, started_at, counts[:complete])
    log_poll(cursor, changes, counts)
    counts.merge(changed_codes: changes.size)
  end

  def validate_detail!(detail, code)
    valid = detail.is_a?(Hash) && detail['RECEPTION_CODE'].to_s == code &&
            (detail['REMOVED'].to_i == 1 || (detail['SERVICES'].is_a?(Array) &&
              (detail['PROFILE_CODE'].presence || detail['PATIENT_CODE'].presence)))
    raise Integrations::Medelement::Client::ApiError, 'Medelement delta reception detail is incomplete' unless valid

    Integrations::Medelement::ProviderScope.validate_write!(detail, organization_id: configuration.organization_id)
  end

  # The detail has no cabinet. entry_cabinet_code is the cabinet the update list reported for the code, if it did.
  # An OutOfScope (with its reason) is returned for a reception whose specialist or cabinet is not mapped.
  def apply_detail!(detail, entry_cabinet_code: nil, snapshot_version: nil)
    with_db_retry { import_guarded_detail!(detail, entry_cabinet_code: entry_cabinet_code, snapshot_version: snapshot_version) }
  rescue Integrations::Medelement::ReceptionsSyncService::OutOfScopeReception => e
    Integrations::Medelement::ReceptionsSyncService::OutOfScope.new(reason: e.reason)
  end

  private

  attr_reader :hook, :client, :configuration

  def import_guarded_detail!(detail, **import_args)
    @poll_guard.verify!
    sync_service = Integrations::Medelement::ReceptionsSyncService.new(
      account: hook.account, client: client, configuration: configuration, write_guard: @poll_guard
    )
    return sync_service.import_reported_reception!(detail, **import_args) if sync_service.is_a?(Integrations::Medelement::ReceptionsSyncService)

    @poll_guard.synchronize { sync_service.import_reported_reception!(detail, **import_args) }
  end

  def finish_poll!(cursor, started_at, complete)
    with_db_retry do
      @poll_guard.synchronize do
        update_cursor!(cursor, started_at, complete)
        Integrations::Medelement::DeltaMissAudit.new(hook: hook).resolve_candidates!(poll_completed_at: Time.current) if complete
      end
    end
  end

  def enabled?
    hook.enabled? && hook.feature_allowed? && configuration.sync_receptions? && configuration.incremental_receptions_enabled?
  end

  def initialize_lower_bound!(cursor)
    cursor.update!(value: cursor.created_at - OVERLAP) unless cursor.value
  end

  def changed_codes(cursor)
    from = cursor.last_success_at ? cursor.value - OVERLAP : cursor.value
    Integrations::Medelement::DbConnection.release_idle!
    entries = client.receptions_by_update_date(update_date_from: from.in_time_zone(configuration.time_zone).strftime('%d.%m.%Y %H:%M'))
    entries.group_by { |entry| reception_code!(entry) }.sort.to_h
  end

  def apply_codes(changes)
    counts = { applied: 0, skipped: 0, complete: true }
    processed = 0
    prioritize_unseen_changes(changes).each do |code, entries|
      outcome = process_code(code, entries, processed)
      next counts[:skipped] += 1 if outcome == :seen
      break counts[:complete] = false if outcome == :cap

      counts[refused?(outcome) ? :skipped : :applied] += 1
      processed += 1
    end
    counts
  end

  def process_code(code, entries, processed)
    @renew_locks&.call
    return :seen if entries_seen?(code, entries)
    return :cap if processed >= MAX_CHANGED

    detail, marker, snapshot_version = fetch_detail(code)
    return :seen if seen?(code, marker)

    result = apply_or_skip(code, detail, entries, snapshot_version)
    record_outcome!(code, detail, marker, result)
    result
  end

  def entries_seen?(code, entries)
    entries.all? { |entry| (marker = update_marker(entry)) && seen?(code, marker) }
  end

  def record_outcome!(code, detail, marker, result)
    # Only permanently out-of-scope or successfully applied receptions are marked seen; transient skips stay retryable.
    mark_seen!(code, marker) unless result.is_a?(Skipped)
    Integrations::Medelement::ScheduleChangeTracker.new(hook: hook).mark_reception!(detail) unless refused?(result)
  end

  def refused?(outcome)
    outcome.is_a?(Skipped) || outcome.is_a?(Integrations::Medelement::ReceptionsSyncService::OutOfScope)
  end

  def apply_or_skip(code, detail, entries, snapshot_version)
    result = apply_detail!(detail, entry_cabinet_code: entry_cabinet_code(entries), snapshot_version: snapshot_version)
    result == :stale_snapshot ? Skipped.new(reason: :stale_snapshot) : result
  rescue *SKIPPED_ERRORS => e
    digest = Integrations::Medelement::ErrorSanitizer.digest(code)
    Rails.logger.warn("[MEDELEMENT::DELTA] Skipping reception for hook=#{hook.id} entity_digest=#{digest} reason=#{e.class}")
    Skipped.new(reason: e.class.name.demodulize.underscore.to_sym)
  end

  def entry_cabinet_code(entries)
    codes = entries.filter_map { |entry| Integrations::Medelement::CabinetAttributes.code(entry) }.uniq
    codes.first if codes.one?
  end

  def update_marker(entry)
    return 'removed' if entry['REMOVED'].to_i == 1
    return unless (Integrations::Medelement::ReceptionChangeMarker::FIELDS - entry.keys).empty?
    return unless entry['PATIENT_CODE'].present? || entry['PROFILE_CODE'].present?

    Integrations::Medelement::ReceptionChangeMarker.call(entry)
  end

  def update_cursor!(cursor, started_at, complete)
    cursor.update!(
      value: complete ? started_at : cursor.value, last_poll_at: started_at,
      last_success_at: complete ? Time.current : cursor.last_success_at,
      current_interval_seconds: configuration.incremental_receptions_interval_seconds
    )
  end

  def log_poll(cursor, codes, counts)
    Rails.logger.info(
      "[MEDELEMENT::DELTA] hook=#{hook.id} changed_codes=#{codes.size} applied=#{counts[:applied]} " \
      "skipped=#{counts[:skipped]} complete=#{counts[:complete]} interval=#{cursor.current_interval_seconds} " \
      "cursor_age_seconds=#{cursor.value ? (Time.current - cursor.value).to_i : 'pending'}"
    )
  end

  def fetch_detail(code)
    snapshot_version = appointment_snapshot_version(code)
    Integrations::Medelement::DbConnection.release_idle!
    detail = client.get_reception(reception_code: code, version: :v2)
    validate_detail!(detail, code)
    [detail, Integrations::Medelement::ReceptionChangeMarker.call(detail), snapshot_version]
  end

  def appointment_snapshot_version(code)
    prefix = Integrations::Medelement::AppointmentImporterService::RECEPTION_EXTERNAL_REF_PREFIX
    version = with_db_retry { hook.account.scheduling_appointments.where(external_ref: "#{prefix}#{code}").pick(:updated_at) }
    { exists: version.present?, updated_at: version }
  end

  def prioritize_unseen_changes(changes)
    return changes if changes.size <= 1

    seen = with_db_retry { DeltaSeen.where(hook_id: hook.id, reception_code: changes.keys).distinct.pluck(:reception_code).to_set }
    return changes if seen.empty? || seen.size == changes.size

    changes.partition { |code, _| seen.exclude?(code) }.flatten(1).to_h
  end

  def seen?(code, marker)
    with_db_retry { DeltaSeen.exists?(hook_id: hook.id, reception_code: code, change_marker: marker) }
  end

  def mark_seen!(code, marker)
    with_db_retry { DeltaSeen.create_or_find_by!(hook: hook, reception_code: code, change_marker: marker) { |s| s.processed_at = Time.current } }
  end

  def find_cursor
    with_db_retry { Integrations::Medelement::SyncCursor.find_or_create_by!(hook: hook, name: CURSOR_NAME) }
  end

  def with_db_retry(&)
    Integrations::Medelement::DbConnection.with_retry(&)
  end

  def reception_code!(entry)
    code = entry.is_a?(Hash) && (entry['RECEPTION_CODE'] || entry['receptionCode'] || entry['reception_code'])
    raise Integrations::Medelement::Client::ApiError, 'Medelement delta entry has no reception code' if code.blank?

    code.to_s
  end
end
