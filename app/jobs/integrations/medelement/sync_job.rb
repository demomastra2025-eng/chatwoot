class Integrations::Medelement::SyncJob < MutexApplicationJob
  queue_as :medelement_sync
  LOCK_TIMEOUT = 30.minutes
  API_RETRY_BASE_SECONDS = 30
  API_RETRY_MAX_SECONDS = 5.minutes.to_i
  API_RETRY_WAIT = lambda do |executions|
    maximum = [API_RETRY_BASE_SECONDS * (2**(executions - 1)), API_RETRY_MAX_SECONDS].min.to_f
    Kernel.rand((maximum / 2)..maximum)
  end
  ScheduledSyncBusyError = Class.new(StandardError)

  retry_on ScheduledSyncBusyError, wait: 5.minutes, attempts: 24
  retry_on LockAcquisitionError, wait: 1.minute, attempts: 15
  retry_on Integrations::Medelement::SyncRunHeartbeat::LockLeaseLostError, wait: 30.seconds, attempts: 6
  retry_on ActiveJob::EnqueueError, wait: 30.seconds, attempts: 3
  retry_on Integrations::Medelement::Client::ApiError, wait: API_RETRY_WAIT, attempts: 6
  retry_on Integrations::Medelement::ReceptionsSyncService::IncompleteSnapshotError, wait: 5.minutes, attempts: 3
  retry_on Integrations::Medelement::ServicesSyncService::IncompleteSnapshotError, wait: 5.minutes, attempts: 3
  retry_on Integrations::Medelement::SpecialistsSnapshotService::IncompleteSnapshotError, wait: 5.minutes, attempts: 3
  retry_on ActiveRecord::ConnectionNotEstablished, wait: 15.seconds, attempts: 3
  retry_on ActiveRecord::Deadlocked, wait: 5.seconds, attempts: 3
  discard_on ActiveRecord::RecordNotFound

  def perform(hook_id, sync_run_id = nil, scheduled_phases = nil)
    return reroute_legacy_queue(hook_id, sync_run_id, scheduled_phases) if queue_name != self.class.queue_name

    hook = Integrations::Hook.find(hook_id)
    execute_and_continue(hook, sync_run_id, scheduled_phases)
  rescue StandardError => e
    handle_sync_error(hook, @sync_run, e)
    raise
  end

  private

  def execute_and_continue(hook, sync_run_id, scheduled_phases)
    @sync_run = find_or_create_sync_run(hook, sync_run_id, scheduled_phases)
    return unless @sync_run

    bind_retry_sync_run!(hook.id, @sync_run.id, scheduled_phases) if sync_run_id.blank?
    prefetched = prefetch_specialists(hook, @sync_run)
    with_lock(lock_key(hook.account_id), LOCK_TIMEOUT) do |renew_lock|
      @lock_started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      execute_sync(hook, @sync_run, renew_lock: renew_lock, prefetched_specialists: prefetched)
    end
    enqueue_pending_sync(hook, @sync_run)
    @sync_run
  end

  def handle_sync_error(hook, sync_run, error)
    Integrations::Medelement::DbConnection.with_retry do
      next if sync_run_terminal?(sync_run)
      next sync_run&.retry!(error) if retry_will_be_enqueued?(error)

      sync_run&.fail!(error) unless sync_run&.failed?
      enqueue_pending_sync(hook, sync_run) if hook && sync_run
    end
  end

  def reroute_legacy_queue(hook_id, sync_run_id, scheduled_phases)
    rerouted_job = self.class.set(queue: self.class.queue_name).perform_later(hook_id, sync_run_id, scheduled_phases)
    return true if rerouted_job.respond_to?(:successfully_enqueued?) && rerouted_job.successfully_enqueued?

    raise ActiveJob::EnqueueError, 'Failed to reroute legacy Medelement sync job'
  end

  def execute_sync(hook, sync_run, renew_lock: nil, prefetched_specialists: nil)
    hook.reload
    worker = sync_worker_identity
    phases = start_sync_run(hook, sync_run, worker)
    return unless phases

    options = prefetched_coordinator_options(hook, phases, prefetched_specialists)
    with_schedules_near_deadline(sync_run, phases) do
      Integrations::Medelement::SyncRunHeartbeat.new(sync_run, renew_lock: renew_lock, worker_token: worker[:token]).around do
        Integrations::Medelement::SyncCoordinatorService.new(hook: hook).perform(sync_run: sync_run, phases: phases, **options)
      end
    end
  end

  def start_sync_run(hook, sync_run, worker)
    Integrations::Medelement::HookRuntimeLock.with_hook(account_id: hook.account_id, hook_id: hook.id) do
      sync_run.reload
      next if sync_run.terminal?

      sync_run.start!(worker: worker)
      sync_run.remaining_phases
    end
  end

  def prefetched_coordinator_options(hook, phases, prefetched_specialists)
    return {} if phases.exclude?('specialists')

    valid = Integrations::Medelement::SpecialistsSnapshotService.valid_prefetch(prefetched_specialists, hook: hook)
    valid ? { prefetched_specialists: valid } : {}
  end

  def prefetch_specialists(hook, sync_run)
    rem = sync_run.remaining_phases
    return if sync_run.terminal? || sync_run.phases.exclude?('schedules') || rem.exclude?('specialists') ||
              (schedules_before_specialists?(hook, rem) && !specialists_deadline_deferred?(hook, sync_run)) ||
              Redis::LockManager.new.locked?(lock_key(hook.account_id))

    Integrations::Medelement::SpecialistsSnapshotService.prefetch(hook: hook)
  end

  def specialists_deadline_deferred?(hook, sync_run)
    Integrations::Medelement::SyncRun.where(hook_id: hook.id).where.not(id: sync_run.id)
                                     .where("phase_results -> 'specialists' IS NOT NULL").order(id: :desc)
                                     .pick(Arel.sql("phase_results -> 'specialists' ->> 'reason'")) == 'deadline_exceeded'
  end

  def schedules_before_specialists?(hook, phases)
    s_idx, t_idx = %w[specialists schedules].map { |phase| phases.index(phase) }
    s_idx && t_idx ? t_idx < s_idx || Integrations::Medelement::SyncCoordinatorService.cached_specialist_codes(hook).any? : false
  end

  def with_schedules_near_deadline(sync_run, phases, &)
    return yield unless phases.include?('schedules') || (phases.include?('specialists') && sync_run.phases.include?('schedules'))

    elapsed = @lock_started_at ? Process.clock_gettime(Process::CLOCK_MONOTONIC) - @lock_started_at : 0.0
    remaining = [Integrations::Medelement::RequestRetryPolicy::SYNC_NEAR_MAX_WAIT_SECONDS - elapsed, 0.0].max
    Integrations::Medelement::RequestRetryPolicy.with_near_deadline(seconds: remaining, &)
  end

  def sync_worker_identity
    { job_id: job_id, provider_job_id: provider_job_id, process_id: Thread.current[:sidekiq_capsule]&.identity, token: SecureRandom.uuid }.compact
  end

  def enqueue_pending_sync(hook, sync_run) = Integrations::Medelement::ScheduledSyncLauncher.enqueue_pending!(hook: hook, completed_run: sync_run)

  def sync_run_terminal?(sync_run)
    sync_run&.reload&.terminal?
  rescue ActiveRecord::RecordNotFound
    true
  end

  def find_or_create_sync_run(hook, sync_run_id, scheduled_phases)
    return create_scheduled_sync_run(hook, scheduled_phases) if sync_run_id.blank?

    Integrations::Medelement::SyncRun.find_by!(id: sync_run_id, account_id: hook.account_id, hook_id: hook.id)
  end

  def create_scheduled_sync_run(hook, scheduled_phases = nil)
    normalized_phases = normalized_scheduled_phases(scheduled_phases)
    Integrations::Medelement::HookRuntimeLock.with_hook(account_id: hook.account_id, hook_id: hook.id) do |locked_hook|
      active_run = Integrations::Medelement::SyncRun.active.find_by(hook_id: locked_hook.id)
      return active_run if resumable_scheduled_run?(active_run, normalized_phases)
      next if scheduled_phases_covered_by?(active_run, normalized_phases)
      raise ScheduledSyncBusyError, 'Medelement scheduled phases are waiting for the active sync run' if active_run

      Integrations::Medelement::SyncRun.create!(
        account: locked_hook.account, hook: locked_hook, trigger: 'scheduled', requested_phases: normalized_phases
      )
    end
  rescue ActiveRecord::RecordNotUnique
    raise ScheduledSyncBusyError, 'Medelement scheduled phases collided with another sync run'
  end

  def normalized_scheduled_phases(phases)
    requested = Array(phases).map(&:to_s).uniq
    unsupported = requested - Integrations::Medelement::SyncRun::PHASES
    raise ArgumentError, "Unsupported Medelement sync phases: #{unsupported.join(', ')}" if unsupported.present?

    requested
  end

  def scheduled_phases_covered_by?(active_run, scheduled_phases)
    active_run.present? && ((scheduled_phases.presence || Integrations::Medelement::SyncRun::PHASES) - covered_phases_for(active_run)).empty?
  end

  def covered_phases_for(run)
    run.phases.reject do |p|
      r = run.phase_results[p].to_h
      r['status'] == 'skipped' || (r['status'] == 'succeeded' && r['skipped_count'].to_i.positive?)
    end
  end

  def bind_retry_sync_run!(hook_id, run_id, scheduled_phases)
    self.arguments = scheduled_phases.nil? ? [hook_id, run_id] : [hook_id, run_id, scheduled_phases]
  end

  def resumable_scheduled_run?(active_run, scheduled_phases)
    return false unless active_run&.trigger == 'scheduled' && active_run.retrying?

    own_sync_run?(active_run) || scheduled_phases_covered_by?(active_run, scheduled_phases)
  end

  def own_sync_run?(active_run) = active_run.worker_state['job_id'].present? && active_run.worker_state['job_id'] == job_id

  def retry_will_be_enqueued?(error) = retry_error_class(error).present? && current_retry_execution(error) < retry_attempts_for(error)

  def current_retry_execution(error)
    return executions unless exception_executions

    exception_executions.fetch([retry_error_class(error)].to_s, 0) + 1
  end

  def retry_error_class(error) = retry_error_classes.find { |error_class| error.is_a?(error_class) }

  def retry_error_classes
    [
      ScheduledSyncBusyError, LockAcquisitionError, Integrations::Medelement::SyncRunHeartbeat::LockLeaseLostError,
      ActiveJob::EnqueueError, Integrations::Medelement::Client::ApiError,
      Integrations::Medelement::ReceptionsSyncService::IncompleteSnapshotError,
      Integrations::Medelement::ServicesSyncService::IncompleteSnapshotError,
      Integrations::Medelement::SpecialistsSnapshotService::IncompleteSnapshotError,
      ActiveRecord::ConnectionNotEstablished,
      ActiveRecord::Deadlocked
    ]
  end

  def retry_attempts_for(error)
    return 24 if error.is_a?(ScheduledSyncBusyError)
    return 15 if error.is_a?(LockAcquisitionError)
    return 6 if error.is_a?(Integrations::Medelement::SyncRunHeartbeat::LockLeaseLostError) || error.is_a?(Integrations::Medelement::Client::ApiError)

    3
  end

  def lock_key(account_id) = format(::Redis::Alfred::MEDELEMENT_SYNC_MUTEX, account_id: account_id)
end
