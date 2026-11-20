# Keep provider command gating and claim-safe retries in the same lifecycle guard.
# rubocop:disable Metrics/ClassLength
class Reminders::AppointmentProviderGuard
  CONTINUE = :continue
  STOP = :stop
  RETRY_DELAY = 5.minutes
  METADATA_KEY = 'medelement_provider_freshness'.freeze

  def initialize(reminder:, phase:)
    @reminder = reminder
    @phase = phase.to_s
  end

  def verify
    appointment = provider_appointment
    return if appointment.blank?
    return if provider_cancellation_notification?(appointment)

    create_result = create_command_result(appointment)
    return create_result if create_result

    verify_appointment(appointment)
  end

  def perform(verification: nil)
    appointment = provider_appointment
    return CONTINUE if appointment.blank?
    return handle_cancellation_notification(appointment) if provider_cancellation_notification?(appointment)

    verification = verification_for(appointment, verification)
    return CONTINUE if verification.allowed?

    verification.terminal? ? cancel!(verification) : defer!(verification)
    STOP
  end

  private

  attr_reader :reminder, :phase

  def verification_for(appointment, verification)
    return local_cancellation_result if appointment.status == 'cancelled'

    delivery_retry_result || create_command_result(appointment) || verification || verify_appointment(appointment)
  end

  def create_command_result(appointment)
    return unless reminder.metadata.to_h[Reminder::AUTOMATION_EVENT_NAME_KEY] == 'appointment_created'

    status = Integrations::Medelement::AppointmentProviderStatus
    return if appointment.custom_attributes.to_h[status::ATTRIBUTE_KEY].blank?

    command_id = appointment.custom_attributes.to_h[status::COMMAND_ID_KEY]
    if command_id.present?
      command = Integrations::Medelement::ProviderCommand.find_by(
        id: command_id, account_id: appointment.account_id, appointment_id: appointment.id, operation: 'create_reception'
      )
    end
    return if command&.succeeded?

    terminal = command&.status.in?(%w[failed declined cancelled])
    Integrations::Medelement::AppointmentFreshnessVerifier::Result.new(
      status: terminal ? 'cancelled' : 'blocked', reason: 'provider_create_not_succeeded',
      checked_at: Time.current, command_id: command&.id, command_status: command&.status
    )
  end

  def verify_appointment(appointment)
    Integrations::Medelement::AppointmentFreshnessVerifier.new(appointment: appointment).perform
  end

  def local_cancellation_result
    Integrations::Medelement::AppointmentFreshnessVerifier::Result.new(
      status: 'cancelled',
      reason: 'local_appointment_cancelled',
      checked_at: Time.current,
      command_id: nil,
      command_status: nil
    )
  end

  def provider_appointment
    return unless reminder.remindable_type == 'Scheduling::Appointment'

    reminder.remindable&.reload
  end

  def provider_cancellation_notification?(appointment)
    reminder.metadata.to_h[Reminder::AUTOMATION_EVENT_NAME_KEY] == 'appointment_cancelled' &&
      (appointment.source == 'medelement' || appointment.external_ref.to_s.start_with?('medelement:reception:'))
  end

  def handle_cancellation_notification(appointment)
    verification = cancellation_verification(appointment)
    return CONTINUE if verification.allowed?

    verification.terminal? ? cancel!(verification) : defer!(verification)
    STOP
  end

  def cancellation_verification(appointment)
    return cancellation_result('cancelled', 'cancellation_event_superseded') unless appointment.status == 'cancelled'
    # A local-only cancellation is final in OneLink by design (no MedElement removal will ever confirm it).
    return cancellation_result('fresh', 'medelement_local_only_cancellation') if Integrations::Medelement::LocalCancellation.marked?(appointment)

    command = cancellation_command(appointment)
    return cancellation_result('blocked', 'provider_remove_command_missing') if command.blank?
    return cancellation_result('cancelled', 'provider_remove_command_mismatch', command) unless trusted_cancellation_command?(command, appointment)
    return cancellation_result('fresh', nil, command) if command.succeeded?
    return cancellation_result('blocked', "provider_command_#{command.logical_status}", command) unless command.terminal?

    cancellation_result('cancelled', "provider_command_#{command.logical_status}", command)
  end

  def cancellation_command(appointment)
    command_id = appointment.custom_attributes.to_h[
      Integrations::Medelement::AppointmentProviderStatus::CANCELLATION_COMMAND_ID_KEY
    ]
    return if command_id.blank?

    Integrations::Medelement::ProviderCommand.find_by(
      id: command_id,
      account_id: appointment.account_id,
      appointment_id: appointment.id,
      operation: 'remove_reception'
    )
  end

  def trusted_cancellation_command?(command, appointment)
    reception_code = appointment.custom_attributes.to_h['medelement_reception_code'].presence ||
                     appointment.external_ref.to_s.delete_prefix('medelement:reception:').presence

    command.request_snapshot_valid? &&
      command.confirmation_matches_request_snapshot? &&
      command.provider_reception_code.to_s == reception_code.to_s &&
      command.request_snapshot['provider_reception_code'].to_s == reception_code.to_s
  end

  def cancellation_result(status, reason, command = nil)
    Integrations::Medelement::AppointmentFreshnessVerifier::Result.new(
      status: status,
      reason: reason,
      checked_at: Time.current,
      command_id: command&.id,
      command_status: command&.logical_status
    )
  end

  def cancel!(verification)
    reminder.with_lock do
      reminder.reload
      next unless guardable?

      reminder.update!(
        status: :cancelled,
        cancelled_at: Time.current,
        completed_at: nil,
        processing_started_at: nil,
        last_error: verification.reason,
        metadata: metadata(verification)
      )
    end
  end

  def defer!(verification)
    reminder.with_lock do
      reminder.reload
      next unless guardable?

      message = materialized_message
      if message.present?
        retry_materialized_delivery!(verification, message)
        next
      end

      # This is a runtime retry, not a schedule-definition edit. Bypass relative schedule
      # rematerialization while still invalidating the current execution claim.
      # rubocop:disable Rails/SkipsModelValidations
      reminder.update_columns(
        status: Reminder.statuses.fetch('pending'),
        scheduled_at: Time.current + RETRY_DELAY,
        completed_at: nil,
        processing_started_at: nil,
        last_error: verification.reason,
        metadata: retry_metadata(verification),
        schedule_revision: reminder.schedule_revision.to_i + 1,
        updated_at: Time.current
      )
      # rubocop:enable Rails/SkipsModelValidations
    end
  end

  def delivery_retry_result
    return if materialized_message.blank?

    reason = Reminders::MissedAutomationTouchPolicy.new(reminder: reminder).delivery_retry_skip_reason
    return cancellation_result('cancelled', reason) if reason
    return unless Reminders::StaleAppointmentNoticePolicy.new(reminder: reminder).after_start?

    cancellation_result('cancelled', Reminders::StaleAppointmentNoticePolicy::STARTED_REASON)
  end

  def materialized_message
    Reminders::ExecutionFinisher.materialized_message_for(reminder)
  end

  def retry_metadata(verification, schedule_revision: reminder.schedule_revision.to_i + (reminder.manual_schedule_override? ? 1 : 2))
    policy = Reminders::MissedAutomationTouchPolicy.new(reminder: reminder)
    marker = policy.runtime_retry_metadata(schedule_revision: schedule_revision)
    metadata(verification).except(Reminder::APPOINTMENT_PROVIDER_RETRY_KEY).tap do |attributes|
      attributes[Reminder::APPOINTMENT_PROVIDER_RETRY_KEY] = marker if marker
    end
  end

  def retry_materialized_delivery!(verification, message)
    attributes = retry_metadata(verification, schedule_revision: reminder.schedule_revision.to_i).merge(
      Reminder::PROCESSING_CLAIM_KEY => reminder.processing_claim_token
    )
    # Keep the existing message and claim: re-claiming pending would erase materialization metadata.
    # rubocop:disable Rails/SkipsModelValidations
    reminder.update_columns(metadata: attributes, updated_at: Time.current)
    # rubocop:enable Rails/SkipsModelValidations
    Reminders::DeliverMaterializedMessageJob.set(wait: RETRY_DELAY).perform_later(
      reminder.id, message.id, reminder.processing_claim_token
    )
  end

  def guardable?
    reminder.processing? || reminder.completed?
  end

  def metadata(verification)
    reminder.metadata.to_h.except(Reminder::PROCESSING_CLAIM_KEY).merge(
      METADATA_KEY => {
        'phase' => phase,
        'status' => verification.status,
        'reason' => verification.reason,
        'checked_at' => verification.checked_at.iso8601(6),
        'provider_command_id' => verification.command_id,
        'provider_command_status' => verification.command_status
      }.compact
    )
  end
end
# rubocop:enable Metrics/ClassLength
