class Integrations::Medelement::ReceptionsDeltaJob < ApplicationJob
  queue_as :medelement_sync

  LOCK_TIMEOUT = 30.minutes
  MAX_BACKOFF_SECONDS = 5.minutes.to_i
  NEXT_SCHEDULED_TTL = 90.seconds.to_i
  PollGuard = Integrations::Medelement::DeltaPollGuard

  discard_on ActiveRecord::RecordNotFound

  def perform(hook_id)
    clear_next_scheduled_lease(hook_id)
    hook = Integrations::Hook.find_by!(id: hook_id, app_id: 'medelement')
    configuration = Integrations::Medelement::Configuration.new(hook: hook)
    return unless enabled?(hook, configuration)
    return unless due?(hook, configuration)

    delta_key = "MEDELEMENT_RECEPTIONS_DELTA_MUTEX::#{hook.id}"
    delta_lock = Redis::LockManager.new
    return unless delta_lock.lock(delta_key, LOCK_TIMEOUT)

    begin
      poll_guard = PollGuard.new(hook: hook, verify_lock: -> { delta_lock.renew(delta_key, LOCK_TIMEOUT) })
      run_poll(hook, configuration, poll_guard)
    ensure
      release_lock(delta_lock, delta_key)
      schedule_next(hook, configuration)
    end
  end

  private

  def enabled?(hook, configuration)
    hook.enabled? && hook.feature_allowed? && configuration.sync_receptions? &&
      configuration.incremental_receptions_enabled?
  end

  def due?(hook, configuration)
    cursor = Integrations::Medelement::SyncCursor.find_by(hook_id: hook.id, name: 'receptions_delta')
    return true unless cursor&.last_poll_at

    interval = cursor.current_interval_seconds || configuration.incremental_receptions_interval_seconds
    cursor.last_poll_at + interval.seconds <= Time.current
  end

  def release_lock(lock, key)
    lock.unlock(key)
  rescue *PollGuard::REDIS_ERRORS => e
    Rails.logger.warn("[MEDELEMENT::DELTA] Lock release failed: #{e.class}")
  end

  def run_poll(hook, configuration, poll_guard)
    Integrations::Medelement::ReceptionsDeltaService.new(
      hook: hook, configuration: configuration, poll_guard: poll_guard
    ).perform
  rescue PollGuard::IntegrationChangedError
    nil
  rescue ActiveRecord::RecordNotFound
    raise
  rescue StandardError => e
    record_error!(hook, configuration, e, poll_guard)
  end

  def record_error!(hook, configuration, error, poll_guard)
    interval = nil
    recorded_at = Time.current
    audit = Integrations::Medelement::DeltaMissAudit.new(hook: hook)
    poll_guard.synchronize do
      cursor = Integrations::Medelement::SyncCursor.find_or_create_by!(hook: hook, name: 'receptions_delta')
      interval ||= next_error_interval(cursor, configuration, error)
      cursor.update!(current_interval_seconds: interval, last_poll_at: recorded_at)
      audit.record_poll_error!(error, sync_schedule: false)
    end
    audit.reconcile_schedule!
    Rails.logger.warn(
      "[MEDELEMENT::DELTA] hook=#{hook.id} error=#{error.class.name} " \
      "status=#{error.respond_to?(:status) ? error.status : 'none'} interval=#{interval}"
    )
  rescue PollGuard::IntegrationChangedError, PollGuard::PollAbortedError
    nil
  end

  def next_error_interval(cursor, configuration, error)
    current = cursor.current_interval_seconds || configuration.incremental_receptions_interval_seconds
    retryable?(error) ? [current * 2, MAX_BACKOFF_SECONDS].min : current
  end

  def retryable?(error)
    error.is_a?(Integrations::Medelement::Client::ApiError) && error.retryable?
  end

  def schedule_next(hook, configuration)
    return unless configuration.incremental_receptions_interval_seconds < 60

    fresh_configuration = Integrations::Medelement::Configuration.new(hook: hook.reload)
    return unless enabled?(hook, fresh_configuration)
    return if fresh_configuration.off_hours?

    cursor = Integrations::Medelement::SyncCursor.find_by(hook_id: hook.id, name: 'receptions_delta')
    interval = cursor&.current_interval_seconds || fresh_configuration.incremental_receptions_interval_seconds
    return unless claim_next_scheduled_lease(hook.id, interval)

    self.class.set(wait: interval + (hook.id.to_i % 5)).perform_later(hook.id)
  end

  def next_scheduled_key(hook_id)
    "MEDELEMENT_RECEPTIONS_DELTA_SCHEDULED::#{hook_id}"
  end

  def claim_next_scheduled_lease(hook_id, interval)
    ttl = [interval.to_i + 15, NEXT_SCHEDULED_TTL].max
    Redis::Alfred.set(next_scheduled_key(hook_id), '1', nx: true, ex: ttl)
  rescue StandardError
    true
  end

  def clear_next_scheduled_lease(hook_id)
    Redis::Alfred.delete(next_scheduled_key(hook_id))
  rescue StandardError
    nil
  end
end
