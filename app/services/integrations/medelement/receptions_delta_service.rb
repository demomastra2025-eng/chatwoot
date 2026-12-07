class Integrations::Medelement::ReceptionsDeltaService
  OVERLAP = 3.minutes
  MAX_CHANGED = 200
  CURSOR_NAME = 'receptions_delta'.freeze
  DeltaSeen = Integrations::Medelement::DeltaSeenReception
  IntegrationChangedError = Integrations::Medelement::DeltaPollGuard::IntegrationChangedError
  SKIPPED_ERRORS = [
    Integrations::Medelement::AppointmentSnapshotGuard::StaleSnapshotError,
    Integrations::Medelement::ReceptionsSyncService::InvalidReceptionError,
    Integrations::Medelement::ReceptionServiceRows::InvalidSnapshotError,
    ActiveRecord::RecordInvalid, Scheduling::Error
  ].freeze
  CABINET_RETRY_KEYS = %w[RECEPTION_CODE COMPANY_CABINET_CODE companyCabinetCode company_cabinet_code].freeze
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
    cursor.update!(value: cursor.created_at - OVERLAP) unless cursor.value
    @pending_retries = cursor.load_pending_retries
    changes = changed_codes(cursor)
    counts = apply_codes(changes)
    saved = cursor.save_pending_retries!(@pending_retries, limit: MAX_CHANGED)
    finish_poll!(cursor, started_at, counts[:complete] && (saved || @pending_retries.empty?))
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

  def enabled? = hook.enabled? && hook.feature_allowed? && configuration.sync_receptions? && configuration.incremental_receptions_enabled?

  def changed_codes(cursor)
    from = cursor.last_success_at ? cursor.value - OVERLAP : cursor.value
    Integrations::Medelement::DbConnection.release_idle!
    entries = client.receptions_by_update_date(update_date_from: from.in_time_zone(configuration.time_zone).strftime('%d.%m.%Y %H:%M'))
    @pending_retries.transform_values { |item| item['entries'] }.merge(entries.group_by { |e| reception_code!(e) }).sort.to_h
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
    return (@pending_retries.delete(code) && :seen) || :seen if entries_seen?(code, entries)
    return :cap if processed >= MAX_CHANGED

    detail, marker, snapshot_version = fetch_detail(code)
    if seen_marker?(latest_seen(code), code, marker, entries, detail: detail, snapshot: snapshot_version)
      @pending_retries.delete(code)
      return :seen
    end

    result = apply_or_skip(code, detail, entries, snapshot_version)
    record_outcome!(code, detail, marker, result, entries)
    result
  end

  def entries_seen?(code, entries)
    (latest = latest_seen(code)).present? && entries.all? { |e| (m = update_marker(e)) && seen_marker?(latest, code, m, entries) }
  end

  def record_outcome!(code, detail, marker, result, entries)
    if result.is_a?(Skipped)
      @pending_retries[code] = { 'entries' => entries.map { |e| e.slice(*CABINET_RETRY_KEYS) },
                                 'at' => (@pending_retries.dig(code, 'at') || Time.current.to_i) }
      return
    end

    @pending_retries.delete(code)
    seen_value = result.is_a?(Integrations::Medelement::ReceptionsSyncService::OutOfScope) ? out_of_scope_marker(marker, detail, entries) : marker
    with_db_retry { DeltaSeen.record!(hook: hook, reception_code: code, change_marker: seen_value) }
    Integrations::Medelement::ScheduleChangeTracker.new(hook: hook).mark_reception!(detail) unless refused?(result)
  end

  def refused?(outcome) = outcome.is_a?(Skipped) || outcome.is_a?(Integrations::Medelement::ReceptionsSyncService::OutOfScope)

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
    codes.one? ? codes.first : codes.presence
  end

  def out_of_scope_marker(marker, detail, entries)
    "out_of_scope:#{detail&.dig('COMPANY_CABINET_CODE').to_s.presence || Array(entry_cabinet_code(entries)).map(&:to_s).sort.join(',')}:#{marker}"
  end

  def update_marker(entry)
    return 'removed' if entry['REMOVED'].to_i == 1
    return unless (Integrations::Medelement::ReceptionChangeMarker::FIELDS - entry.keys).empty? &&
                  (entry['PATIENT_CODE'].present? || entry['PROFILE_CODE'].present?)

    Integrations::Medelement::ReceptionChangeMarker.call(entry, time_zone: configuration.time_zone)
  end

  def update_cursor!(cursor, started_at, complete)
    cursor.update!(value: complete ? started_at : cursor.value, last_poll_at: started_at,
                   last_success_at: complete ? Time.current : cursor.last_success_at,
                   current_interval_seconds: configuration.incremental_receptions_interval_seconds)
  end

  def log_poll(cursor, codes, counts)
    Rails.logger.info(
      "[MEDELEMENT::DELTA] hook=#{hook.id} changed_codes=#{codes.size} applied=#{counts[:applied]} skipped=#{counts[:skipped]} " \
      "complete=#{counts[:complete]} interval=#{cursor.current_interval_seconds} " \
      "cursor_age_seconds=#{cursor.value ? (Time.current - cursor.value).to_i : 'pending'}"
    )
  end

  def fetch_detail(code)
    version = appointment_updated_at(code)
    Integrations::Medelement::DbConnection.release_idle!
    detail = client.get_reception(reception_code: code, version: :v2)
    validate_detail!(detail, code)
    [detail, Integrations::Medelement::ReceptionChangeMarker.call(detail, time_zone: configuration.time_zone),
     { exists: version.present?, updated_at: version }]
  end

  def appointment_updated_at(code)
    ref = "#{Integrations::Medelement::AppointmentImporterService::RECEPTION_EXTERNAL_REF_PREFIX}#{code}"
    with_db_retry { hook.account.scheduling_appointments.where(external_ref: ref).pick(:updated_at) }
  end

  def prioritize_unseen_changes(changes)
    return changes if changes.size <= 1

    seen = with_db_retry { DeltaSeen.where(hook_id: hook.id, reception_code: changes.keys).distinct.pluck(:reception_code).to_set }
    seen.empty? || seen.size == changes.size ? changes : changes.partition { |code, _| seen.exclude?(code) }.flatten(1).to_h
  end

  def latest_seen(code) = with_db_retry { DeltaSeen.latest_for(hook.id, code) }

  def seen_marker?(latest, code, marker, entries, **context)
    return false unless latest
    return true if latest.change_marker == out_of_scope_marker(marker, context[:detail], entries)
    return false unless latest.change_marker == marker

    updated_at = context[:snapshot] ? context[:snapshot][:updated_at] : appointment_updated_at(code)
    !(updated_at && updated_at > latest.processed_at)
  end

  def find_cursor = with_db_retry { Integrations::Medelement::SyncCursor.find_or_create_by!(hook: hook, name: CURSOR_NAME) }
  def with_db_retry(&) = Integrations::Medelement::DbConnection.with_retry(&)

  def reception_code!(entry)
    code = entry.is_a?(Hash) && (entry['RECEPTION_CODE'] || entry['receptionCode'] || entry['reception_code'])
    raise Integrations::Medelement::Client::ApiError, 'Medelement delta entry has no reception code' if code.blank?

    code.to_s
  end
end
