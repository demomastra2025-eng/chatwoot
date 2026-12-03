class Telephony::Autodialer::SweepJob < ApplicationJob
  queue_as :scheduled_jobs

  def perform
    Telephony::Autodialer::Scheduler.new.perform
  end
end
