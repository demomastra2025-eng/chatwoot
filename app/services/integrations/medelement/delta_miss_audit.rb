class Integrations::Medelement::DeltaMissAudit
  AuditUnavailableError = Class.new(StandardError)
  SEEN_RETENTION = 7.days
  STEPS_MINUTES = Integrations::Medelement::Configuration::ADAPTIVE_FULL_SWEEP_STEPS_MINUTES
  BACKOFF_CURSOR_NAME = Integrations::Medelement::Configuration::FULL_SWEEP_BACKOFF_CURSOR_NAME
  DEFAULT_SWEEP_SECONDS = Integrations::Medelement::Configuration::RECEPTIONS_SYNC_INTERVAL_MINUTES * 60
  DELTA_HEALTH_MAX_AGE = 5.minutes
  TECHNICAL_CHANGE_FIELDS = %w[custom_attributes.medelement_source_created_at].freeze
  CronSchedule = Integrations::Medelement::CronScheduleService

  def initialize(hook:)
    @hook = hook
    @configuration = Integrations::Medelement::Configuration.new(hook: hook)
  end

  def record_change!(reception_code:, change_marker:, kind:, changed_fields:, **meta)
    return unless configuration.incremental_receptions_enabled?

    changed_fields -= TECHNICAL_CHANGE_FIELDS
    return if technical_only_change_fields?(kind, changed_fields)

    cursor = cursor_scope.first
    return unless cursor&.last_success_at
    return if seen_latest?(reception_code, change_marker, since: meta[:provider_updated_at])

    now = Time.current
    Integrations::Medelement::DeltaMissCandidate.create_or_find_by!(
      hook: hook, reception_code: reception_code, kind: kind, change_marker: change_marker
    ) do |candidate|
      candidate.assign_attributes(detected_at: now, full_sweep_run: meta[:full_sweep_run], changed_fields: changed_fields.sort)
      candidate.delta_cursor_age_seconds = (now - cursor.value).to_i if cursor.value
    end
  end

  def resolve_candidates!(poll_completed_at:, sync_schedule: true)
    unexplained = 0
    candidates_after_delta_opportunity(poll_completed_at).find_each do |candidate|
      missed = !technical_only_change?(candidate) && candidate_missed?(candidate)
      unexplained += 1 if missed && record_miss!(candidate) == 'unexplained'
      candidate.destroy!
    end
    prune_seen!
    reset_full_sweep_backoff!(reason: 'delta_miss', sync_schedule: sync_schedule) if unexplained.positive?
    unexplained
  end

  def record_poll_error!(error, sync_schedule: true)
    return unless configuration.incremental_receptions_enabled?

    now = Time.current
    code = poll_error_code(error)
    miss = Integrations::Medelement::DeltaMiss.find_or_initialize_by(hook: hook, reception_code: "poll_error:#{code}", kind: 'poll_error',
                                                                     change_marker: now.utc.strftime('%Y-%m-%dT%H'))
    miss.update!(detected_at: now, classification: 'provider_error', changed_fields: poll_error_fields(error, code))
    reset_full_sweep_backoff!(reason: code, sync_schedule: sync_schedule) unless rate_limited_poll_error?(error, code)
    miss
  end

  def record_full_sweep_result!
    return unless configuration.incremental_receptions_enabled?

    Integrations::Medelement::DbConnection.with_retry do
      Integrations::Medelement::HookRuntimeLock.with_lock(account_id: hook.account_id, hook_id: hook.id) do
        next unless resolve_candidates!(poll_completed_at: Time.current, sync_schedule: false).zero?

        healthy = delta_cursor_healthy?
        step_up_full_sweep_backoff! if healthy && candidates.none?
        reset_full_sweep_backoff!(reason: 'delta_unhealthy', sync_schedule: false) unless healthy
      end
    end
    reconcile_schedule!
  end

  def reset_full_sweep_backoff!(reason: nil, sync_schedule: true)
    cursor = Integrations::Medelement::SyncCursor.find_by(hook_id: hook.id, name: BACKOFF_CURSOR_NAME)
    return unless cursor

    @pending_schedule_sync ||= (cursor.current_interval_seconds || DEFAULT_SWEEP_SECONDS) != DEFAULT_SWEEP_SECONDS
    cursor.update!(current_interval_seconds: DEFAULT_SWEEP_SECONDS, last_poll_at: Time.current)
    @reset_reason = reason
    reconcile_schedule! if sync_schedule
  end

  def reconcile_schedule!
    return unless (@pending_schedule_sync || schedule_out_of_sync?) && sync_cron_schedule!

    @pending_schedule_sync = false
    Rails.logger.warn("[MEDELEMENT::DELTA_BACKOFF] hook=#{hook.id} reset=#{DEFAULT_SWEEP_SECONDS}s reason=#{@reset_reason}") if @reset_reason
    Rails.logger.info("[MEDELEMENT::DELTA_BACKOFF] hook=#{hook.id} stepped_up_seconds=#{@stepped_up_seconds}") if @stepped_up_seconds
  rescue *Integrations::Medelement::DeltaPollGuard::REDIS_ERRORS => e
    Rails.logger.warn("[MEDELEMENT::DELTA] Schedule sync failed: #{e.class}")
  ensure
    @stepped_up_seconds = @reset_reason = nil
  end

  def prune_seen! = seen_scope.where(processed_at: ...SEEN_RETENTION.ago).delete_all

  private

  attr_reader :hook, :configuration

  def cursor_scope = Integrations::Medelement::SyncCursor.where(hook_id: hook.id, name: 'receptions_delta')
  def candidates = Integrations::Medelement::DeltaMissCandidate.where(hook_id: hook.id)
  def seen_scope = Integrations::Medelement::DeltaSeenReception.where(hook_id: hook.id)

  def candidate_missed?(candidate)
    !seen_scope.exists?(reception_code: candidate.reception_code, change_marker: candidate.change_marker, processed_at: candidate.detected_at..)
  end

  def seen_latest?(reception_code, change_marker, since: nil)
    latest = Integrations::Medelement::DeltaSeenReception.latest_applied_for(hook.id, reception_code)
    latest&.change_marker == change_marker && (since.nil? || latest.processed_at >= since)
  end

  def candidates_after_delta_opportunity(poll_completed_at)
    cursor = cursor_scope.first
    return candidates.none unless cursor&.last_success_at && cursor.value

    # A full sweep cannot prove a miss until the delta watermark covers the candidate and the normal grace.
    covered_at = [cursor.value, poll_completed_at].min - (2 * configuration.incremental_receptions_interval_seconds).seconds
    candidates.where('detected_at <= ?', covered_at)
  end

  def technical_only_change?(candidate) = technical_only_change_fields?(candidate.kind, candidate.changed_fields - TECHNICAL_CHANGE_FIELDS)
  def technical_only_change_fields?(kind, fields) = kind == 'changed' && fields.empty?

  def delta_cursor_healthy?(now = Time.current)
    cursor = cursor_scope.first
    return false unless cursor&.last_success_at
    return false if cursor.last_poll_at && cursor.last_poll_at > cursor.last_success_at

    cursor.last_success_at >= now - delta_health_max_age(now)
  end

  def delta_health_max_age(now = Time.current)
    night_window = configuration.night_delta_interval_minutes.minutes
    in_night_grace = configuration.off_hours?(now) || configuration.off_hours?(now - night_window)
    in_night_grace ? [DELTA_HEALTH_MAX_AGE, night_window + 5.minutes].max : DELTA_HEALTH_MAX_AGE
  end

  def sync_cron_schedule! = Integrations::Medelement::DbConnection.with_retry { ApplicationRecord.uncached { CronSchedule.new(hook: hook).sync! } }

  def schedule_out_of_sync?
    return false unless CronSchedule.cron_enabled?

    scheduled = Sidekiq::Cron::Job.find("#{CronSchedule.job_name_for(hook.id)}_realtime")&.cron
    scheduled != ApplicationRecord.uncached { configuration.receptions_sync_cron_expression }
  end

  def step_up_full_sweep_backoff!
    now = Time.current
    cursor = Integrations::Medelement::SyncCursor.find_or_initialize_by(hook: hook, name: BACKOFF_CURSOR_NAME)
    previous = cursor.current_interval_seconds || DEFAULT_SWEEP_SECONDS
    next_step = STEPS_MINUTES.find { |step| step * 60 > previous } || STEPS_MINUTES.last
    @stepped_up_seconds ||= next_step * 60
    @pending_schedule_sync ||= previous != @stepped_up_seconds
    cursor.update!(current_interval_seconds: @stepped_up_seconds, value: now, last_poll_at: now, last_success_at: now)
  end

  def poll_error_code(error) = error.respond_to?(:status) && error.status.present? ? "http_#{error.status}" : error.class.name.demodulize.underscore

  def rate_limited_poll_error?(error, code)
    code.in?(%w[http_429 rate_limited_error busy_error]) || error.is_a?(Integrations::Medelement::Client::RateLimitedError) ||
      error.is_a?(Integrations::Medelement::RequestRateLimiter::BusyError) || (error.respond_to?(:status) && error.status.to_i == 429)
  end

  def poll_error_fields(error, code)
    msg = (error.provider_message if error.respond_to?(:provider_message)).presence || error.message.to_s.squish
    [code, error.class.name, Integrations::Medelement::ErrorSanitizer.sanitize(msg)].compact_blank
  end

  def record_miss!(candidate)
    classification = own_api_change?(candidate) ? 'own_api_change' : 'unexplained'
    miss = Integrations::Medelement::DeltaMiss.create_or_find_by!(hook: hook, reception_code: candidate.reception_code, kind: candidate.kind,
                                                                  change_marker: candidate.change_marker) do |record|
      record.assign_attributes(detected_at: candidate.detected_at, full_sweep_run: candidate.full_sweep_run, classification: classification,
                               delta_cursor_age_seconds: candidate.delta_cursor_age_seconds, changed_fields: candidate.changed_fields)
    end
    log_unexplained_miss(miss) if classification == 'unexplained' && miss.previously_new_record?
    classification
  end

  def own_api_change?(candidate)
    Integrations::Medelement::ProviderCommand.exists?(
      hook_id: hook.id, provider_reception_code: candidate.reception_code,
      operation: %w[create_reception move_reception remove_reception], status: 'succeeded',
      updated_at: (candidate.detected_at - 30.minutes)..candidate.detected_at
    )
  end

  def log_unexplained_miss(miss)
    return unless Rails.cache.write("medelement-delta-miss-log:#{hook.id}", true, expires_in: 1.hour, unless_exist: true)

    digest = Integrations::Medelement::ErrorSanitizer.digest(miss.reception_code)
    Rails.logger.error("[MEDELEMENT::DELTA_MISS] hook=#{hook.id} kind=#{miss.kind} code_digest=#{digest}")
  end
end
