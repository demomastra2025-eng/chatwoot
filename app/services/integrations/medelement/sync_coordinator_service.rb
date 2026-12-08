class Integrations::Medelement::SyncCoordinatorService
  SyncUnavailableError = Class.new(StandardError)
  SkippedPhase = Data.define(:reason, :skipped_count)

  def self.cached_specialist_codes(hook)
    cutoff = Time.current - Integrations::Medelement::SchedulesSyncService::CACHED_LAST_SEEN_MAX_AGE
    code_k = Integrations::Medelement::SpecialistsSyncService::SPECIALIST_CODE_KEY
    seen_k = Integrations::Medelement::SpecialistsSyncService::LAST_SEEN_AT_KEY
    hook.account.scheduling_resources.available_for_scheduling.where("NULLIF(custom_attributes ->> ?, '') IS NOT NULL", code_k)
        .pluck(Arel.sql("custom_attributes ->> '#{code_k}'"), Arel.sql("custom_attributes ->> '#{seen_k}'"))
        .filter_map { |code, seen| code if recent_specialist_timestamp?(seen, cutoff) }
  end

  def self.recent_specialist_timestamp?(value, cutoff)
    value.present? && Time.iso8601(value) >= cutoff
  rescue ArgumentError, TypeError
    false
  end

  def initialize(hook:)
    @hook = hook
    @configuration = Integrations::Medelement::Configuration.new(hook: hook)
    @client = Integrations::Medelement::Client.new(configuration: configuration)
  end

  def perform(sync_run: nil, phases: nil, prefetched_specialists: nil)
    raise SyncUnavailableError, 'Medelement integration is disabled' if hook.disabled?
    raise SyncUnavailableError, 'Scheduling feature is disabled' unless hook.feature_allowed?

    reset_run_state(sync_run, prefetched_specialists)
    ordered = selected_phases(phases)
    ordered.each_with_index do |phase, idx|
      @schedules_pending_after = ordered[(idx + 1)..].include?('schedules')
      @specialists_pending_after = ordered[(idx + 1)..].include?('specialists')
      run_phase(phase)
      refresh_new_specialist_schedules! if phase == 'specialists'
    end
    sync_run&.finish!
  end

  private

  attr_reader :client, :configuration, :conflict_tracker, :hook, :sync_run

  def reset_run_state(sync_run, prefetched_specialists)
    @sync_run = sync_run
    @prefetched_specialists = prefetched_specialists
    @observed_specialist_codes = []
    @specialists_deadline_exceeded = false
    @schedules_result = @pre_schedule_codes = nil
    @schedules_budget = load_schedules_budget
    @conflict_tracker = Integrations::Medelement::ConflictTracker.new(sync_run: sync_run) if sync_run
  end

  def selected_phases(phases)
    list = phases.nil? ? Integrations::Medelement::SyncRun::PHASES : Array(phases).map(&:to_s)
    s_idx = list.index('specialists')
    return list unless s_idx

    t_idx = list.index('schedules')
    return select_reordered_phases(list, s_idx, t_idx) if t_idx

    @pre_schedule_codes = saved_schedules_result['pre_schedule_codes'] || self.class.cached_specialist_codes(hook) if sync_run_completed_schedules?
    list
  end

  def select_reordered_phases(list, s_idx, t_idx)
    @pre_schedule_codes = self.class.cached_specialist_codes(hook)
    s_idx < t_idx && @pre_schedule_codes.any? ? ['schedules'] + (list - ['schedules']) : list
  end

  def run_phase(phase)
    sync_run&.start_phase!(phase)
    persist_phase_result(phase, send("sync_#{phase}"))
  rescue StandardError => e
    phase == 'schedules' ? record_schedules_failure!(e) : sync_run&.record_phase_failure!(phase, e)
    raise
  end

  def persist_phase_result(phase, result)
    return persist_skipped_phase(phase, SkippedPhase.new('disabled_by_configuration', 0)) if result == :disabled
    return persist_skipped_phase(phase, result) if result.is_a?(SkippedPhase)

    sync_run&.complete_phase!(phase, phase_payload(phase, result || {}))
    conflict_tracker&.resolve_absent!(phase) unless phase == 'contacts'
  end

  def phase_payload(phase, res)
    return res unless phase == 'schedules' && sync_run_record?

    res.merge({ remaining_budget: @schedules_budget.presence, pre_schedule_codes: @pre_schedule_codes }.compact)
  end

  def persist_skipped_phase(phase, result) = sync_run&.skip_phase!(phase, result.reason, skipped_count: result.skipped_count)

  def sync_setup
    Integrations::Medelement::ContactCustomAttributesSetupService.new(account: hook.account).perform
    { configured_fields: Integrations::Medelement::ContactCustomAttributesSetupService::FIELDS.size }
  end

  def sync_specialists
    return :disabled unless configuration.sync_specialists?

    prefetched = consume_prefetched_specialists
    return handle_specialists_deadline if prefetched == :deadline

    run_specialists_sync(prefetched ? { source: { specialists: prefetched } } : {})
  rescue Integrations::Medelement::RequestDeadline::ExceededError, Integrations::Medelement::Client::ApiError => e
    raise unless specialists_deadline_error?(e)

    handle_specialists_deadline
  end

  def specialists_deadline_error?(err)
    err.is_a?(Integrations::Medelement::RequestDeadline::ExceededError) ||
      Integrations::Medelement::RequestRetryPolicy.current_near_deadline&.db_expired?
  end

  def consume_prefetched_specialists
    prefetched = @prefetched_specialists
    @prefetched_specialists = nil
    return unless prefetched
    return :deadline if prefetched[:deadline_exceeded]
    raise prefetched[:error] if prefetched[:error]

    prefetched[:rows]
  end

  def run_specialists_sync(source_opt)
    service = Integrations::Medelement::SpecialistsSyncService.new(account: hook.account, client: client, configuration: configuration,
                                                                   **source_opt, **tracking_options)
    service.perform.tap { @observed_specialist_codes = service.returned_codes }
  end

  def handle_specialists_deadline
    @specialists_deadline_exceeded = true
    skip_deadline_phase(retry_followup: !@schedules_pending_after && schedules_completed?)
  end

  def sync_schedules
    return :disabled unless configuration.sync_specialists?
    return skip_deadline_phase if @specialists_deadline_exceeded

    options = (@schedules_budget || {}).merge(near_only: @specialists_pending_after)
    options[:last_seen_max_age] = Integrations::Medelement::SchedulesSyncService::CACHED_LAST_SEEN_MAX_AGE if @observed_specialist_codes.empty?
    service = schedules_service(**options)
    @schedules_result = service.perform
  ensure
    @schedules_budget = service.remaining_budget if service
  end

  def skip_deadline_phase(retry_followup: true)
    schedules_service.schedule_followup_retry!(phases: %w[specialists schedules]) if retry_followup
    SkippedPhase.new('deadline_exceeded', 1)
  end

  def refresh_new_specialist_schedules!
    return if @specialists_deadline_exceeded || !@pre_schedule_codes || !schedules_completed?

    followup_schedules(self.class.cached_specialist_codes(hook) - @pre_schedule_codes)
  end

  def followup_schedules(new_codes)
    deferred = deferred_far_schedules?
    budget_ok = @schedules_budget.nil? || @schedules_budget[:request_cap].to_i.positive?
    run_schedules_followup(deferred ? nil : new_codes, replace_skipped: deferred) if new_codes.any? || (deferred && budget_ok)
  end

  def run_schedules_followup(codes, replace_skipped: false)
    sync_run&.start_phase!('schedules')
    service = schedules_service(**followup_options(codes))
    extra = service.perform
    @schedules_budget = service.remaining_budget if sync_run_record?
    @schedules_result = merged_schedules_result(extra, replace_skipped: replace_skipped)
    sync_run&.complete_phase!('schedules', phase_payload('schedules', @schedules_result))
  rescue StandardError => e
    @schedules_budget = service.remaining_budget if service
    record_schedules_failure!(e)
    raise
  end

  def record_schedules_failure!(err) = sync_run&.record_phase_failure!('schedules', err, *(sync_run_record? ? [phase_payload('schedules', {})] : []))

  def followup_options(codes) = (@schedules_budget || {}).merge(codes ? { specialist_codes: codes } : {})

  def merged_schedules_result(extra, replace_skipped: false)
    base = (@schedules_result || saved_schedules_result.except('status', 'completed_at', 'remaining_budget', 'pre_schedule_codes')).symbolize_keys
    merged = base.merge(extra) { |_k, a, b| a.to_i + b.to_i }
    replace_skipped && extra.key?(:skipped_count) ? merged.merge(skipped_count: extra[:skipped_count].to_i) : merged
  end

  def load_schedules_budget = saved_schedules_result['remaining_budget']&.slice('request_cap', 'first_fill_cap')&.to_h { |k, v| [k.to_sym, v.to_i] }
  def deferred_far_schedules? = saved_schedules_result['skipped_count'].to_i.positive?
  def saved_schedules_result = @schedules_result&.stringify_keys || (sync_run_record? && sync_run.phase_results['schedules']) || {}
  def schedules_completed? = @schedules_result.present? || sync_run_completed_schedules?
  def sync_run_record? = sync_run.is_a?(Integrations::Medelement::SyncRun)
  def sync_run_completed_schedules? = sync_run_record? && sync_run.phase_results.dig('schedules', 'status') == 'succeeded'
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

    Integrations::Medelement::LinkedContactsSyncService.new(account: hook.account, client: client, conflict_tracker: conflict_tracker,
                                                            organization_id: configuration.organization_id).perform
  end

  def sync_receptions
    return :disabled unless configuration.sync_receptions?

    Integrations::Medelement::ReceptionsSyncService.new(account: hook.account, client: client, configuration: configuration, hook: hook,
                                                        sync_run: sync_run, window_mode: receptions_window_mode,
                                                        authoritative_specialist_codes: @observed_specialist_codes, **tracking_options).perform
  end

  def receptions_window_mode = Integrations::Medelement::ReceptionsWindowSelector.new(hook: hook, sync_run: sync_run).call
  def tracking_options = conflict_tracker ? { conflict_tracker: conflict_tracker } : {}
end
