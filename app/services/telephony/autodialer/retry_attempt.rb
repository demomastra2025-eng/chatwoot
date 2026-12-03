class Telephony::Autodialer::RetryAttempt
  Attempt = Telephony::Autodialer::Attempt

  def initialize(attempt)
    @attempt = attempt
  end

  def schedule(setting, appointment)
    return unless retryable?(setting)

    at = @attempt.completed_at + setting.retry_delay_minutes.minutes
    return unless at <= appointment.starts_at - Attempt::RETRY_MINIMUM_LEAD

    row = create_retry(at, setting.calling_hours?(at))
    row if row.queued?
  end

  private

  def retryable?(setting)
    @attempt.attempt_number == 1 && @attempt.status.in?(Attempt::RETRYABLE_STATUSES) &&
      setting&.enabled? && setting.max_attempts == 2
  end

  def create_retry(at, can_call)
    attributes = { status: 'skipped_quiet_hours', reason: 'outside_calling_hours', completed_at: Time.current } unless can_call
    Attempt.create!(
      account_id: @attempt.account_id, appointment_id: @attempt.appointment_id, appointment_version: @attempt.appointment_version,
      contact_id: @attempt.contact_id, conversation_id: @attempt.conversation_id, scheduled_at: at, attempt_number: 2, **(attributes || {})
    )
  end
end
