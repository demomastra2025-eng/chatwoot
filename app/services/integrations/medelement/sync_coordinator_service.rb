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
    @conflict_tracker = Integrations::Medelement::ConflictTracker.new(sync_run: sync_run) if sync_run
    selected_phases(phases).each { |phase| run_phase(phase) }
    sync_run&.finish!
  end

  private

  attr_reader :client, :configuration, :conflict_tracker, :hook, :sync_run

  def selected_phases(phases)
    list = phases.nil? ? Integrations::Medelement::SyncRun::PHASES : Array(phases)
    s_idx = list.index('specialists')
    t_idx = list.index('schedules')
    return list unless s_idx && t_idx && s_idx < t_idx && cached_medelement_specialists?

    list.dup.tap { |ordered| ordered[s_idx], ordered[t_idx] = ordered[t_idx], ordered[s_idx] }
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
    return persist_disabled_phase(phase) if result == :disabled
    return persist_skipped_phase(phase, result) if result.is_a?(SkippedPhase)

    sync_run&.complete_phase!(phase, result || {})
    return if phase == 'contacts'

    conflict_tracker&.resolve_absent!(phase)
  end

  def persist_disabled_phase(phase)
    sync_run&.skip_phase!(phase, 'disabled_by_configuration')
  end

  def persist_skipped_phase(phase, result)
    sync_run&.skip_phase!(phase, result.reason, skipped_count: result.skipped_count)
  end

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

    SkippedPhase.new('deadline_exceeded', 1)
  end

  def sync_schedules
    return :disabled unless configuration.sync_specialists?

    options = @observed_specialist_codes.empty? ? { last_seen_max_age: Integrations::Medelement::SchedulesSyncService::CACHED_LAST_SEEN_MAX_AGE } : {}
    Integrations::Medelement::SchedulesSyncService.new(
      hook: hook, client: client, configuration: configuration, **options
    ).perform
  end

  def sync_services
    return :disabled unless configuration.sync_services?

    Integrations::Medelement::ServicesSyncService.new(
      account: hook.account,
      client: client,
      **tracking_options
    ).perform
  rescue Integrations::Medelement::Client::CatalogUnavailableError
    Rails.logger.warn(
      "[MEDELEMENT::SERVICES_SYNC] Provider catalog is unavailable for account=#{hook.account_id} hook=#{hook.id} status=404"
    )
    SkippedPhase.new('provider_catalog_unavailable', 1)
  end

  def sync_contacts
    return :disabled unless configuration.sync_patients?

    Integrations::Medelement::LinkedContactsSyncService.new(
      account: hook.account,
      client: client,
      conflict_tracker: conflict_tracker,
      organization_id: configuration.organization_id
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

  def cached_medelement_specialists?
    cutoff = Time.current - Integrations::Medelement::SchedulesSyncService::CACHED_LAST_SEEN_MAX_AGE
    hook.account.scheduling_resources.available_for_scheduling
        .where("NULLIF(custom_attributes ->> ?, '') IS NOT NULL", Integrations::Medelement::SpecialistsSyncService::SPECIALIST_CODE_KEY)
        .pluck(Arel.sql("custom_attributes ->> '#{Integrations::Medelement::SpecialistsSyncService::LAST_SEEN_AT_KEY}'"))
        .any? { |value| recent_specialist_timestamp?(value, cutoff) }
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
