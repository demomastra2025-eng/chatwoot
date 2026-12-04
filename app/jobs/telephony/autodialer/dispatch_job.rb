class Telephony::Autodialer::DispatchJob < ApplicationJob
  queue_as :autodialer

  def perform(attempt_id)
    attempt = Telephony::Autodialer::Attempt.find_by(id: attempt_id)
    Telephony::Autodialer::Dispatch.new(attempt).perform if attempt
  end
end
