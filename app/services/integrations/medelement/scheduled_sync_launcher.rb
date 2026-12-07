class Integrations::Medelement::ScheduledSyncLauncher
  PENDING_PHASES_KEY = 'pending_phases'.freeze
  SCHEDULES_NEAR_ONLY_KEY = 'schedules_near_only'.freeze
  PENDING_NEAR_ONLY_KEY = 'pending_schedules_near_only'.freeze

  attr_reader :run

  def initialize(hook:, phases:, preserve_run_on_enqueue_error: false, schedules_near_only: false)
    @hook = hook
    @phases = normalize_phases(phases)
    @preserve_run_on_enqueue_error = preserve_run_on_enqueue_error
    @schedules_near_only = schedules_near_only
  end

  def perform
    @run = nil
    enqueued = false

    Integrations::Medelement::HookRuntimeLock.with_hook(account_id: hook.account_id, hook_id: hook.id) do |locked_hook|
      @run, enqueued = launch_or_merge(locked_hook)
    end

    enqueue_sync_job!(run) if enqueued
    [run, enqueued]
  rescue ActiveRecord::RecordNotUnique
    retry
  rescue StandardError => e
    run&.fail!(e) if enqueued && !preserve_run_on_enqueue_error && !run.terminal?
    raise
  end

  def self.enqueue_pending!(hook:, completed_run:)
    pending_phases, pending_near_only = completed_run.with_lock do
      completed_run.reload
      [Array(completed_run.summary[PENDING_PHASES_KEY]).map(&:to_s).uniq,
       completed_run.summary[PENDING_NEAR_ONLY_KEY] == true]
    end
    return if pending_phases.empty?

    options = { hook: hook, phases: pending_phases }
    options[:schedules_near_only] = true if pending_near_only && pending_phases.include?('schedules')
    new(**options).perform
    completed_run.with_lock do
      completed_run.reload
      completed_run.update!(summary: completed_run.summary.except(PENDING_PHASES_KEY, PENDING_NEAR_ONLY_KEY))
    end
  end

  private

  attr_reader :hook, :phases, :preserve_run_on_enqueue_error

  def enqueue_sync_job!(run)
    job = Integrations::Medelement::SyncJob.perform_later(hook.id, run.id)
    return if job&.successfully_enqueued?

    raise ActiveJob::EnqueueError, 'Failed to enqueue scheduled Medelement sync job'
  end

  def launch_or_merge(locked_hook)
    active_run = Integrations::Medelement::SyncRun.active.find_by(hook_id: locked_hook.id)
    return [active_run, false] if active_run && merge_into_active_run!(active_run)

    summary = near_only_schedules? ? { SCHEDULES_NEAR_ONLY_KEY => true } : {}
    run = Integrations::Medelement::SyncRun.create!(
      account: locked_hook.account,
      hook: locked_hook,
      trigger: 'scheduled',
      requested_phases: phases,
      summary: summary
    )
    [run, true]
  end

  def merge_into_active_run!(run)
    run.with_lock do
      run.reload
      next false if run.terminal?

      if run.queued? || run.retrying?
        merge_queued_run(run)
      else
        merge_running_run(run)
      end
      # A cron merge is demand for work, not evidence that the worker is alive.
      run.save!(touch: false)
      true
    end
  end

  def merge_queued_run(run)
    summary = run.summary
    if near_only_schedules? && run.phases.exclude?('schedules')
      summary = summary.merge(SCHEDULES_NEAR_ONLY_KEY => true)
    elsif phases.include?('schedules') && !@schedules_near_only
      summary = summary.except(SCHEDULES_NEAR_ONLY_KEY)
    end
    run.assign_attributes(requested_phases: ordered_union(run.phases, phases), summary: summary)
  end

  def merge_running_run(run)
    pending = Array(run.summary[PENDING_PHASES_KEY])
    updated = run.summary.merge(PENDING_PHASES_KEY => ordered_union(pending, phases))
    if near_only_schedules? && pending.exclude?('schedules')
      updated[PENDING_NEAR_ONLY_KEY] = true
    elsif phases.include?('schedules') && !@schedules_near_only
      updated = updated.except(PENDING_NEAR_ONLY_KEY)
    end
    run.assign_attributes(summary: updated)
  end

  def near_only_schedules?
    @schedules_near_only && phases.include?('schedules')
  end

  def normalize_phases(values)
    requested = Array(values).map(&:to_s).uniq
    unsupported = requested - Integrations::Medelement::SyncRun::PHASES
    raise ArgumentError, "Unsupported Medelement sync phases: #{unsupported.join(', ')}" if unsupported.present?

    requested.presence || Integrations::Medelement::SyncRun::PHASES
  end

  def ordered_union(first, second)
    Integrations::Medelement::SyncRun::PHASES.select { |phase| phase.in?(Array(first) | Array(second)) }
  end
end
