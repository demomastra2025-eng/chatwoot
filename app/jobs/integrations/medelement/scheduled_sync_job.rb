class Integrations::Medelement::ScheduledSyncJob < ApplicationJob
  queue_as :scheduled_jobs

  retry_on ActiveJob::EnqueueError, wait: 30.seconds, attempts: 3
  discard_on ActiveRecord::RecordNotFound

  def perform(hook_id, phases, near_only: false)
    hook = Integrations::Hook.find_by!(id: hook_id, app_id: 'medelement')
    Integrations::Medelement::SchedulesSyncService.clear_near_retry_dedupe!(hook: hook) if near_only
    return unless hook.enabled?

    if near_only
      Integrations::Medelement::ScheduledSyncLauncher.new(hook: hook, phases: phases, schedules_near_only: true).perform
    else
      Integrations::Medelement::ScheduledSyncLauncher.new(hook: hook, phases: phases).perform
    end
  end
end
