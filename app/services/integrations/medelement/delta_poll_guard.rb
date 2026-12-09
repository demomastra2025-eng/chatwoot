class Integrations::Medelement::DeltaPollGuard
  IntegrationChangedError = Class.new(StandardError)
  PollAbortedError = Class.new(StandardError)
  CONFIGURATION_KEYS = %w[app_id access_token reference_id settings status].freeze
  REDIS_ERRORS = [Redis::BaseError, (RedisClient::Error if defined?(RedisClient::Error)), ConnectionPool::Error, Timeout::Error].compact.freeze

  def initialize(hook:, verify_lock: nil)
    @hook = hook
    @configuration = hook.attributes.slice(*CONFIGURATION_KEYS).deep_dup
    @verify_lock = verify_lock
  end

  def start_poll!(name, overlap:)
    @cursor_stamp = nil
    @cursor = synchronize do
      cursor = ApplicationRecord.uncached { Integrations::Medelement::SyncCursor.find_or_create_by!(hook: @hook, name: name) }
      cursor.update!(value: cursor.created_at - overlap) unless cursor.value
      cursor
    end
    @cursor.tap { |cursor| @cursor_stamp = cursor_stamp(cursor) }
  end

  def verify! = verify_hook!(Integrations::Hook.find_by!(id: @hook.id, account_id: @hook.account_id))

  def synchronize
    Integrations::Medelement::DbConnection.with_retry do
      Integrations::Medelement::HookRuntimeLock.with_hook(account_id: @hook.account_id, hook_id: @hook.id) do |current_hook|
        verify_hook!(current_hook)
        verify_poll!
        yield current_hook
      end
    end
  end

  def finish_poll!(started_at, interval, advance:)
    audit = Integrations::Medelement::DeltaMissAudit.new(hook: @hook) if advance
    @cursor_stamp = synchronize do
      @cursor.update!(value: advance ? started_at : @cursor.value, last_poll_at: started_at,
                      last_success_at: advance ? Time.current : @cursor.last_success_at, current_interval_seconds: interval)
      audit&.resolve_candidates!(poll_completed_at: Time.current, sync_schedule: false)
      cursor_stamp(@cursor)
    end
    audit&.reconcile_schedule!
  end

  private

  def cursor_stamp(cursor) = [cursor.value, cursor.last_poll_at, cursor.updated_at]

  def verify_poll!
    raise PollAbortedError, 'Medelement delta lock lease lost' if @verify_lock && !@verify_lock.call
    raise PollAbortedError, 'Medelement delta cursor changed during poll' if @cursor_stamp && cursor_stamp(@cursor.reload) != @cursor_stamp
  rescue *REDIS_ERRORS => e
    raise PollAbortedError, "Medelement delta lock verification failed (#{e.class})"
  end

  def verify_hook!(current_hook)
    return if current_hook.attributes.slice(*CONFIGURATION_KEYS) == @configuration && current_hook.enabled? && current_hook.feature_allowed?

    raise IntegrationChangedError, 'Medelement integration changed during delta poll'
  end
end
