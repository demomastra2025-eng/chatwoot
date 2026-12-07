class Integrations::Medelement::SyncCoordinatorService
  SyncUnavailableError = Class.new(StandardError)
  SkippedPhase = Data.define(:reason, :skipped_count)

  def initialize(hook:)
    @hook = hook
    @configuration = Integrations::Medelement::Configuration.new(hook: hook)
    @client = Integrations::Medelement::Client.new(configuration: configuration)
  end

  def perform(sync_run: nil, phases: nil)
    raise SyncUnavailableError, 'Medelement integration is disabled' if hook.disabled?
    raise SyncUnavailableError, 'Scheduling feature is disabled' unless hook.feature_allowed?

    @sync_run = sync_run
    @observed_specialist_codes = []
    @specialists_deadline_exceeded = false
    @schedules_result = @pre_schedule_codes = nil
    @conflict_tracker = Integrations::Medelement::ConflictTracker.new(sync_run: sync_run) if sync_run
    selected_phases(phases).each do |phase|
      run_phase(phase)
      refresh_new_specialist_schedules! if phase == 'specialists'
    end
    sync_run&.finish!
  end

  private

  attr_reader :client, :configuration, :conflict_tracker, :hook, :sync_run

  def selected_phases(phases)
    list = phases.nil? ? Integrations::Medelement::SyncRun::PHASES : Array(phases).map(&:to_s)
    s_idx = list.index('specialists')
    t_idx = list.index('schedules')
    return list unless s_idx && t_idx

    @pre_schedule_codes = cached_specialist_codes
    return list unless s_idx < t_idx && @pre_schedule_codes.any?

    ['schedules'] + (list - ['schedules'])
  end

  def run_phase(phase)
    sync_run&.start_phase!(phase)
    result = send("sync_#{phase}")
    persist_phase_result(phase, result)
  rescue StandardError => e
    sync_run&.record_phase_failure!(phase, e)
    raise
  end

  def persist_phase_result(phase, result)
    return persist_skipped_phase(phase, SkippedPhase.new('disabled_by_configuration', 0)) if result == :disabled
    return persist_skipped_phase(phase, result) if result.is_a?(SkippedPhase)

    sync_run&.complete_phase!(phase, result || {})
    conflict_tracker&.resolve_absent!(phase) unless phase == 'contacts'
  end

  def persist_skipped_phase(phase, result) = sync_run&.skip_phase!(phase, result.reason, skipped_count: result.skipped_count)

  def sync_setup
    Integrations::Medelement::ContactCustomAttributesSetupService.new(account: hook.account).perform
    { configured_fields: Integrations::Medelement::ContactCustomAttributesSetupService::FIELDS.size }
  end

  def sync_specialists
    return :disabled unless configuration.sync_specialists?

    service = Integrations::Medelement::SpecialistsSyncService.new(
      account: hook.account, client: client, configuration: configuration, **tracking_options
    )
    result = service.perform
    @observed_specialist_codes = service.returned_codes
    result
  rescue Integrations::Medelement::RequestDeadline::ExceededError, Integrations::Medelement::Client::ApiError => e
    raise if e.is_a?(Integrations::Medelement::Client::ApiError) && !Integrations::Medelement::RequestRetryPolicy.current_near_deadline&.db_expired?

    @specialists_deadline_exceeded = true
    SkippedPhase.new('deadline_exceeded', 1)
  end

  def sync_schedules
    return :disabled unless configuration.sync_specialists?
    return skip_schedules_on_deadline if @specialists_deadline_exceeded

    options = @observed_specialist_codes.empty? ? { last_seen_max_age: Integrations::Medelement::SchedulesSyncService::CACHED_LAST_SEEN_MAX_AGE } : {}
    @schedules_result = schedules_service(**options).perform
  end

  def skip_schedules_on_deadline
    schedules_service.schedule_followup_retry!(phases: %w[specialists schedules])
    SkippedPhase.new('deadline_exceeded', 1)
  end

  def refresh_new_specialist_schedules!
    return unless @schedules_result && @pre_schedule_codes

    new_codes = cached_specialist_codes - @pre_schedule_codes
    run_schedules_followup(new_codes) if new_codes.any?
  end

  def run_schedules_followup(new_codes)
    sync_run&.start_phase!('schedules')
    extra = schedules_service(specialist_codes: new_codes).perform
    @schedules_result = @schedules_result.merge(extra) { |_k, a, b| a + b }
    sync_run&.complete_phase!('schedules', @schedules_result)
  rescue StandardError => e
    sync_run&.record_phase_failure!('schedules', e)
    raise
  end

  def schedules_service(**) = Integrations::Medelement::SchedulesSyncService.new(hook: hook, client: client, configuration: configuration, **)

  def sync_services
    return :disabled unless configuration.sync_services?

    Integrations::Medelement::ServicesSyncService.new(account: hook.account, client: client, **tracking_options).perform
  rescue Integrations::Medelement::Client::CatalogUnavailableError
    Rails.logger.warn("[MEDELEMENT::SERVICES_SYNC] Provider catalog is unavailable for account=#{hook.account_id} hook=#{hook.id} status=404")
    SkippedPhase.new('provider_catalog_unavailable', 1)
  end

  def sync_contacts
    return :disabled unless configuration.sync_patients?

    Integrations::Medelement::LinkedContactsSyncService.new(
      account: hook.account, client: client, conflict_tracker: conflict_tracker, organization_id: configuration.organization_id
    ).perform
  end

  def sync_receptions
    return :disabled unless configuration.sync_receptions?

    Integrations::Medelement::ReceptionsSyncService.new(
      account: hook.account,
      client: client,
      configuration: configuration,
      hook: hook,
      sync_run: sync_run,
      window_mode: receptions_window_mode,
      authoritative_specialist_codes: @observed_specialist_codes,
      **tracking_options
    ).perform
  end

  def receptions_window_mode
    Integrations::Medelement::ReceptionsWindowSelector.new(hook: hook, sync_run: sync_run).call
  end

  def cached_specialist_codes
    cutoff = Time.current - Integrations::Medelement::SchedulesSyncService::CACHED_LAST_SEEN_MAX_AGE
    code_k = Integrations::Medelement::SpecialistsSyncService::SPECIALIST_CODE_KEY
    seen_k = Integrations::Medelement::SpecialistsSyncService::LAST_SEEN_AT_KEY
    hook.account.scheduling_resources.available_for_scheduling.where("NULLIF(custom_attributes ->> ?, '') IS NOT NULL", code_k)
        .pluck(Arel.sql("custom_attributes ->> '#{code_k}'"), Arel.sql("custom_attributes ->> '#{seen_k}'"))
        .filter_map { |code, seen| code if recent_specialist_timestamp?(seen, cutoff) }
  end

  def recent_specialist_timestamp?(value, cutoff)
    value.present? && Time.iso8601(value) >= cutoff
  rescue ArgumentError, TypeError
    false
  end

  def tracking_options
    conflict_tracker ? { conflict_tracker: conflict_tracker } : {}
  end
end
