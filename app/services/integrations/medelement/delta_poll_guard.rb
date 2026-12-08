class Integrations::Medelement::DeltaPollGuard
  IntegrationChangedError = Class.new(StandardError)
  CONFIGURATION_KEYS = %w[app_id access_token reference_id settings status].freeze

  def initialize(hook:)
    @hook_id = hook.id
    @account_id = hook.account_id
    @configuration = hook.attributes.slice(*CONFIGURATION_KEYS).deep_dup
  end

  def verify! = verify_hook!(Integrations::Hook.find_by!(id: @hook_id, account_id: @account_id))

  def synchronize
    Integrations::Medelement::HookRuntimeLock.with_hook(account_id: @account_id, hook_id: @hook_id) do |current_hook|
      verify_hook!(current_hook)
      yield current_hook
    end
  end

  def finish_poll!(cursor, started_at, interval, advance:)
    previous = cursor.attributes.slice('value', 'last_success_at')
    advanced = Integrations::Medelement::DbConnection.with_retry do
      synchronize do |current_hook|
        cursor.update!(value: advance ? started_at : cursor.value, last_poll_at: started_at,
                       last_success_at: advance ? Time.current : cursor.last_success_at, current_interval_seconds: interval)
        Integrations::Medelement::DeltaMissAudit.new(hook: current_hook).resolve_candidates!(poll_completed_at: Time.current) if advance
        advance
      end
    end
    # The delta job still holds its Redis mutex while the refusal snapshots are checked.
    (persisted = yield) && advanced
  ensure
    Integrations::Medelement::DbConnection.with_retry { cursor.update!(previous) } if advanced && !persisted
  end

  private

  def verify_hook!(current_hook)
    return if current_hook.attributes.slice(*CONFIGURATION_KEYS) == @configuration && current_hook.enabled? && current_hook.feature_allowed?

    raise IntegrationChangedError, 'Medelement integration changed during delta poll'
  end
end
