# Keep provider command gating and claim-safe retries in the same lifecycle guard.
# rubocop:disable Metrics/ClassLength
class Reminders::AppointmentProviderGuard
  CONTINUE = :continue
  STOP = :stop
  RETRY_DELAY = 5.minutes
  METADATA_KEY = 'medelement_provider_freshness'.freeze
  CANCELLATION_TTL = 2.hours
  STALE_CANCELLATION_REASON = 'cancellation_notification_stale'.freeze
  LEGACY_CANCELLATION_REASON = 'cancellation_notification_previously_blocked'.freeze
  MISSING_CANCELLATION_COMMAND_REASON = 'provider_remove_command_missing'.freeze
  CANCELLATION_POLICY_CHECKED_KEY = 'cancellation_notification_policy_checked'.freeze

  START_SNAPSHOT_KEY = 'appointment_start_snapshot'.freeze
  STALE_SNAPSHOT_REASON = 'appointment_changed_after_message_render'.freeze

  def self.allow_current_delivery?(message)
    prepare_current_delivery(message) { true }
  end

  # Runs only fast DB checks/updates under FOR UPDATE; never pass network I/O here.
  def self.prepare_current_delivery(message, &)
    touch_id = message.additional_attributes.to_h['touch_id']
    return yield if touch_id.blank? || message.source_id.present?

    reminder = Reminder.find_by(id: touch_id, account_id: message.account_id, remindable_type: 'Scheduling::Appointment', action_type: :send_message)
    return new(reminder: reminder, phase: :delivery).prepare_current_delivery(message, &) if reminder
    return yield if message.additional_attributes.to_h[START_SNAPSHOT_KEY].blank?

    message.with_lock do
      next yield if message.source_id.present?

      message.update!(status: :failed, external_error: STALE_SNAPSHOT_REASON)
      false
    end
  end

  def self.start_snapshot(appointments)
    appointments.to_h { |appointment| [appointment.id.to_s, appointment.starts_at&.utc&.iso8601(6)] }
  end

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

  def prepare_current_delivery(message, &)
    snapshot = message.additional_attributes.to_h[START_SNAPSHOT_KEY].to_h
    appointment_ids = snapshot.keys | [reminder.remindable_id]
    Scheduling::Appointment.transaction do
      appointments = Scheduling::Appointment.where(account_id: reminder.account_id, id: appointment_ids).order(:id).lock.to_a
      reminder.with_lock { prepare_if_current(message, snapshot, appointments, &) }
    end
  end

  private

  def prepare_if_current(message, snapshot, appointments)
    message.reload
    return yield if message.source_id.present?

    reason = current_delivery_error(message, snapshot, appointments)
    return yield unless reason

    cancel!(cancellation_result('cancelled', reason)) if reminder.delivery_materialized_for?(message.id)
    fail_message!(message, reason)
    false
  end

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

    verification.terminal? ? cancel!(verification, fail_materialized_delivery: true) : defer!(verification)
    STOP
  end

  def cancellation_verification(appointment)
    return cancellation_result('cancelled', 'cancellation_event_superseded') unless appointment.status == 'cancelled'

    removed_at = provider_tombstone_removed_at(appointment)
    return cancellation_result('cancelled', STALE_CANCELLATION_REASON) if cancellation_notification_expired?(appointment, removed_at)
    return cancellation_result('cancelled', LEGACY_CANCELLATION_REASON) if previously_blocked_cancellation?

    # A local-only cancellation is final in OneLink by design (no MedElement removal will ever confirm it).
    return cancellation_result('fresh', 'medelement_local_only_cancellation') if Integrations::Medelement::LocalCancellation.marked?(appointment)
    return cancellation_result('fresh', 'medelement_provider_tombstone') if removed_at

    cancellation_command_verification(appointment)
  end

  def cancellation_command_verification(appointment)
    command = cancellation_command(appointment)
    return cancellation_result('blocked', MISSING_CANCELLATION_COMMAND_REASON) if command.blank?
    return cancellation_result('cancelled', 'provider_remove_command_mismatch', command) unless trusted_cancellation_command?(command, appointment)
    return cancellation_result('cancelled', STALE_CANCELLATION_REASON, command) if cancellation_expired?(command.executed_at)
    return cancellation_result('fresh', nil, command) if command.succeeded?
    return cancellation_result('blocked', "provider_command_#{command.logical_status}", command) unless command.terminal?

    cancellation_result('cancelled', "provider_command_#{command.logical_status}", command)
  end

  def cancellation_notification_expired?(appointment, removed_at)
    return true if appointment.starts_at <= Time.current

    marker = Integrations::Medelement::LocalCancellation.marker_attributes(appointment)
    cancellation_expired?([reminder.created_at, removed_at, iso8601_time(marker['at'])].compact.min)
  end

  def cancellation_expired?(timestamp)
    timestamp.present? && timestamp <= CANCELLATION_TTL.ago
  end

  def provider_tombstone_removed_at(appointment)
    attributes = appointment.custom_attributes.to_h
    audit = attributes['provider_status_audit']
    return unless attributes['source_mode'] == 'provider_tombstone' && audit.is_a?(Hash)
    return unless audit.values_at('source', 'status') == %w[medelement_missing_reconciliation cancelled]
    return unless audit['reason'].in?(%w[provider_removed missing_from_two_authoritative_snapshots])

    removed_at = iso8601_time(attributes['medelement_removed_at'])
    removed_at if removed_at && removed_at <= Time.current
  end

  def iso8601_time(value)
    Time.iso8601(value) if value.is_a?(String)
  rescue ArgumentError
    nil
  end

  def previously_blocked_cancellation?
    check = reminder.metadata.to_h[METADATA_KEY]
    check = {} unless check.is_a?(Hash)
    # Claims clear last_error, but keep the prior verification. New deferrals can still wait for a command.
    return false if check[CANCELLATION_POLICY_CHECKED_KEY] == true

    reminder.last_error == MISSING_CANCELLATION_COMMAND_REASON || check['reason'] == MISSING_CANCELLATION_COMMAND_REASON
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

  def cancel!(verification, fail_materialized_delivery: false)
    reminder.with_lock do
      reminder.reload
      next unless guardable? || (reminder.failed? && materialized_message.present?)

      fail_message!(materialized_message, verification.reason) if fail_materialized_delivery
      cancelled_at = Time.current
      # The runtime transition clears the claim without running metadata preservation or rematerializing the schedule.
      # rubocop:disable Rails/SkipsModelValidations
      reminder.update_columns(
        status: Reminder.statuses.fetch('cancelled'),
        cancelled_at: cancelled_at,
        completed_at: nil,
        processing_started_at: nil,
        last_error: verification.reason,
        metadata: metadata(verification),
        updated_at: cancelled_at
      )
      # rubocop:enable Rails/SkipsModelValidations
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
    message = materialized_message
    return unless message

    reason = delivery_timing_error
    return unless reason

    fail_message!(message, reason)
    cancellation_result('cancelled', reason)
  end

  def delivery_timing_error
    Reminders::MissedAutomationTouchPolicy.new(reminder: reminder).delivery_retry_skip_reason ||
      (Reminders::StaleAppointmentNoticePolicy::STARTED_REASON if Reminders::StaleAppointmentNoticePolicy.new(reminder: reminder).after_start?)
  end

  def current_delivery_error(message, snapshot, appointments)
    state_error = delivery_state_error(message, snapshot)
    return state_error if state_error

    appointment = appointments.find { |record| record.id == reminder.remindable_id }
    return STALE_SNAPSHOT_REASON unless appointment
    return 'local_appointment_cancelled' if locally_cancelled?(appointment)
    return STALE_SNAPSHOT_REASON if stale_start_snapshot?(snapshot, appointments)

    reminder.remindable = appointment
    cancellation_delivery_error(appointment) || delivery_timing_error
  end

  def cancellation_delivery_error(appointment)
    return unless provider_cancellation_notification?(appointment)

    verification = cancellation_verification(appointment)
    verification.reason unless verification.allowed?
  end

  def delivery_state_error(message, snapshot)
    return STALE_SNAPSHOT_REASON if snapshot.present? && !reminder.delivery_materialized_for?(message.id)
    return unless reminder.cancelled?

    reminder.last_error.presence || 'appointment_touch_cancelled'
  end

  def locally_cancelled?(appointment)
    appointment.status == 'cancelled' && !provider_cancellation_notification?(appointment)
  end

  def stale_start_snapshot?(snapshot, appointments)
    return false if snapshot.empty?
    return true unless snapshot == self.class.start_snapshot(appointments)

    appointments.any? { |record| record.id != reminder.remindable_id && (record.starts_at <= Time.current || record.status == 'cancelled') }
  end

  def fail_message!(message, reason)
    return if message.nil? || message.source_id.present? || message.read? || message.delivered?

    message.update!(status: :failed, external_error: reason)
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
        'provider_command_status' => verification.command_status,
        CANCELLATION_POLICY_CHECKED_KEY => (true if verification.reason == MISSING_CANCELLATION_COMMAND_REASON)
      }.compact
    )
  end
end
# rubocop:enable Metrics/ClassLength
