class Telephony::Autodialer::ReconcileJob < ApplicationJob
  queue_as :autodialer

  def perform(attempt_id)
    attempt = Telephony::Autodialer::Attempt.find_by(id: attempt_id)
    return unless attempt

    attempt.with_lock do
      next unless attempt.line_reserved? && attempt.started_at <= Telephony::Autodialer::Attempt::RECOVERY_AFTER.ago

      attempt.line_reserved = !released?(attempt)
      if attempt.status.in?(Telephony::Autodialer::Attempt::LIVE_STATUSES)
        attempt.finish!('dispatch_unknown', reason: 'worker_interrupted')
      else
        attempt.save!
      end
    end
  end

  private

  def released?(attempt)
    channel_ids = [attempt.ari_channel_id, attempt.other_channel_id, attempt.sip_channel_id].compact
    Telephony::Autodialer::AriClient.new.terminate(channel_ids)
  rescue Telephony::Autodialer::AriClient::Error
    false
  end
end
