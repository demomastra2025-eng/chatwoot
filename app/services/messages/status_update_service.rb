class Messages::StatusUpdateService
  attr_reader :message, :status, :external_error

  def initialize(message, status, external_error = nil)
    @message = message
    @status = status
    @external_error = external_error
  end

  # Provider callbacks pass metadata preparation to run under the delivery locks.
  def perform(&prepare_callback)
    return false unless Message.statuses.key?(status)

    reminder = touch_delivery_reminder
    updated = prepare_callback ? apply_provider_callback(reminder, &prepare_callback) : update_message_status(reminder)
    return false unless updated

    return unless reminder
    return schedule_confirmed_captain_follow_up(reminder) unless prepare_callback

    ActiveRecord.after_all_transactions_commit { schedule_confirmed_captain_follow_up(reminder) }
  end

  private

  def apply_provider_callback(reminder)
    # Post-delivery actions also lock the reminder before the message.
    (reminder || message).with_lock(requires_new: true) do
      message.lock! if reminder
      yield
      if provider_status_regression?
        save_provider_metadata! if message.changed?
        next false
      end

      @external_error = message.external_error.presence || external_error if message.failed?
      update_message_status(reminder)
    end
  end

  def provider_status_regression?
    return status != message.status if message.read? || message.failed?

    message.delivered? && status.in?(%w[sent failed])
  end

  def save_provider_metadata!
    normalize_legacy_additional_attributes!
    message.save!
  end

  def normalize_legacy_additional_attributes!
    return if message.additional_attributes.is_a?(Hash)

    message.additional_attributes = Message.attributes_hash(message.additional_attributes)
  end

  def update_message_status(reminder)
    return false unless valid_status_transition?

    normalize_legacy_additional_attributes!
    message.update!(
      status: status,
      external_error: (status == 'failed' ? external_error : nil)
    )
    reminder&.record_delivery_status!(
      message_id: message.id,
      stage: touch_delivery_stage,
      error: external_error
    )
    true
  end

  def touch_delivery_reminder
    touch_id = Message.attributes_hash(message.additional_attributes)['touch_id']
    return if touch_id.blank?

    Reminder.find_by(id: touch_id, account_id: message.account_id)
  end

  def schedule_confirmed_captain_follow_up(reminder)
    return unless reminder.captain_follow_up? && reminder.delivery_dispatched_for?(message.id)
    return unless touch_delivery_stage.in?(%w[provider_accepted delivered read])

    Captain::Conversation::FollowUpJob.schedule_after_delivery!(reminder: reminder, message: message)
  rescue *Reminders::ExecuteService::TRANSIENT_DATABASE_ERRORS => e
    Rails.logger.warn("[CAPTAIN][FollowUpJob] Retrying confirmed next-step scheduling: #{e.class.name}")
    raise LockAcquisitionError, 'Could not persist a confirmed Captain follow-up next step'
  end

  def touch_delivery_stage
    return 'template_rejected' if status == 'failed' && external_error.to_s.match?(/template|шаблон/i)
    return 'failed' if status == 'failed'
    return 'read' if status == 'read'
    return 'delivered' if status == 'delivered'

    'provider_accepted'
  end

  def valid_status_transition?
    !(message.read? && status == 'delivered')
  end
end
