class Telephony::Autodialer::Scheduler
  Attempt = Telephony::Autodialer::Attempt
  Setting = Telephony::Autodialer::Setting

  def perform(now: Time.current)
    Setting.where(enabled: true).joins(:account).includes(:account).find_each do |setting|
      sweep_account(setting, now)
    end

    Attempt.due(now).joins(:account).find_each { |attempt| Telephony::Autodialer::DispatchJob.perform_later(attempt.id) }
    Attempt.reserved.where(started_at: ..(now - Attempt::RECOVERY_AFTER)).find_each do |attempt|
      Telephony::Autodialer::ReconcileJob.perform_later(attempt.id)
    end
  end

  private

  def sweep_account(setting, now)
    return unless setting.account&.active? && setting.account.feature_enabled?('channel_voice')

    schedule_due_visits(setting, now)
  rescue StandardError => e
    Rails.logger.error(
      "[Autodialer::Scheduler] sweep_account failed account_id=#{setting.account_id} " \
      "setting_id=#{setting.id} error=#{e.class}: #{e.message}"
    )
  end

  def schedule_due_visits(setting, now)
    latest = now + setting.lead_minutes.minutes
    setting.account.scheduling_appointments.where(status: 'scheduled', starts_at: (latest - Attempt::DISPATCH_WINDOW)..latest)
           .find_each { |appointment| schedule(setting, appointment, now) }
  end

  def schedule(setting, appointment, now)
    Account.transaction do
      Account.lock('FOR KEY SHARE').find(appointment.account_id)
      appointment.lock!
      next unless appointment.status == 'scheduled'

      scheduled_at = appointment.starts_at - setting.lead_minutes.minutes
      next unless scheduled_at.between?(now - Attempt::DISPATCH_WINDOW, now) && appointment.starts_at > now

      schedule_version(appointment, scheduled_at)
    end
  rescue ActiveRecord::RecordNotFound
    # The account or visit was deleted before we acquired its row lock.
    nil
  end

  def schedule_version(appointment, scheduled_at)
    attempt = Attempt.lock.find_or_initialize_by(account_id: appointment.account_id, appointment_id: appointment.id, attempt_number: 1)
    return if attempt.started_at.present?
    return if attempt.persisted? && attempt.current_version?(appointment) && attempt.scheduled_at == scheduled_at

    attempt.update!(
      appointment_version: Attempt.version_for(appointment), scheduled_at: scheduled_at, status: 'queued',
      completed_at: nil, reason: nil, contact_id: appointment.patient_contact_id || appointment.contact_id,
      conversation_id: appointment.conversation_id
    )
  end
end
