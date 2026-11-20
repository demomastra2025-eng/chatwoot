# frozen_string_literal: true

# An appointment notice made by an automation rule on «запись создана» or «запись перенесена» is cancelled instead of
# sent when it can only confuse the patient:
#   - an appointment-created confirmation has less than 60 minutes between booking and visit, or less than 60 minutes remain;
#   - the visit has already started, including when the message was delayed or the appointment was imported late;
#   - the action opted in with metadata.skip_if_imported_late and the MedElement reception reached OneLink more than an
#     hour after it was created there (appointment_created only).
# The start cutoff applies to pre-visit messages. The lead-time and import-lag rules below apply to booking notices;
# Reminders::MissedAutomationTouchPolicy also checks the specific due time of visit-timed touches.
class Reminders::StaleAppointmentNoticePolicy
  NOTICE_EVENT_NAMES = %w[appointment_created appointment_rescheduled appointment_updated].freeze
  VISIT_ANCHORS = Reminders::MissedAutomationTouchPolicy::APPOINTMENT_ANCHORS
  LATE_IMPORT_OPT_IN_KEY = 'skip_if_imported_late'
  MAX_IMPORT_LAG = 1.hour
  MAX_NOTICE_DELAY = Reminders::AppointmentTouchTiming::PROMPT_NOTICE_WINDOW
  STARTED_REASON = 'appointment_notice_after_start'
  LATE_IMPORT_REASON = 'appointment_notice_late_import'
  SHORT_LEAD_REASON = 'appointment_notice_short_lead_time'
  CANCELLED_VIA = 'stale_appointment_notice'
  UNSCOPED_PROCESSING_CLAIM = Object.new.freeze

  attr_reader :now, :processing_claim, :reminder

  # processing_claim: pass the claim of the execution that is about to send the touch, then only that execution's
  # processing touch can be cancelled; without it any open touch can.
  def initialize(reminder:, now: Time.current, processing_claim: UNSCOPED_PROCESSING_CLAIM)
    @reminder = reminder
    @now = now
    @execution_scoped = !processing_claim.equal?(UNSCOPED_PROCESSING_CLAIM)
    @processing_claim = @execution_scoped ? processing_claim : nil
  end

  def cancel_if_stale!
    return false unless reminder.persisted? && stale_reason.present?

    reminder.with_lock do
      reminder.reload
      reason = stale_reason
      next false if reason.blank?

      cancel!(reason)
      true
    end
  end

  def stale_reason
    return unless cancellable_state?
    return STARTED_REASON if after_start?
    return unless notice?
    return SHORT_LEAD_REASON if short_lead_time?

    LATE_IMPORT_REASON if late_import?
  end

  def after_start?
    return false unless appointment&.starts_at && appointment.starts_at <= now

    pre_visit?
  end

  private

  def pre_visit?
    return false unless automation_touch? && appointment && reminder.send_message?
    return false unless NOTICE_EVENT_NAMES.include?(metadata[Reminder::AUTOMATION_EVENT_NAME_KEY].to_s)

    definition = reminder.slice(:action_type, :timing_mode, :relative_anchor, :relative_time_mode)
    Reminders::AppointmentTouchTiming.pre_visit?(appointment, definition: definition, due_at: planned_due_at, now: now, event_time: event_time)
  end

  def planned_due_at
    return reminder.relative_due_at if reminder.relative? && (!reminder.manual_schedule_override? || working_hours_rescheduled?)

    previous_due = metadata['working_hours_previous_scheduled_at'] if working_hours_rescheduled?
    previous_due.present? ? Time.zone.parse(previous_due) : reminder.scheduled_at
  end

  def short_lead_time?
    return false unless prompt_notice? || reminder.relative_anchor.to_s.in?(%w[appointment.created_at touch.created_at])

    event_name = metadata[Reminder::AUTOMATION_EVENT_NAME_KEY].to_s
    rule = automation_rule
    action = matching_rule_action(rule)
    return configured_short_lead?(rule, action, event_name) if configured_lead_minutes?(rule, action)

    event_name == 'appointment_created' && AutomationRules::AppointmentNotificationLeadTime.short?(appointment, rule: rule, now: now)
  end

  def configured_lead_minutes?(rule, action)
    AutomationRules::AppointmentNotificationLeadTime.configured_minutes(rule, action: action).present?
  end

  def configured_short_lead?(rule, action, event_name)
    ref = notice_event_reference_time(event_name)
    AutomationRules::AppointmentNotificationLeadTime.short?(
      appointment,
      rule: rule,
      action: action,
      event_name: event_name,
      reference_time: ref,
      enforce_remaining_time: enforce_remaining_time?(ref),
      now: now
    )
  end

  def enforce_remaining_time?(ref)
    working_hours_rescheduled? || (now - ref > AutomationRules::AppointmentNotificationLeadTime::HOLD_RELEASE_GRACE)
  end

  def automation_rule
    rule_id = metadata['automation_rule_id']
    return if rule_id.blank?

    scope = AutomationRule.where(id: rule_id)
    scope = scope.where(account_id: appointment.account_id) if appointment.account_id.present?
    scope.first
  end

  def matching_rule_action(rule)
    raw_key = metadata[Reminder::AUTOMATION_ACTION_KEY].to_s
    return if rule.blank? || raw_key.blank?

    stripped_key = raw_key.delete_prefix("#{rule.id}:")
    Array(rule.actions).find do |entry|
      action_id = entry.to_h['action_id'].to_s
      action_id.present? && (action_id == raw_key || action_id == stripped_key)
    end
  end

  def notice_event_reference_time(event_name)
    event_name == 'appointment_created' ? (appointment.created_at || reminder.created_at || now) : (reminder.created_at || now)
  end

  def notice?
    automation_notice? && !visit_timed? && pre_visit?
  end

  def cancellable_state?
    return false if reminder.delivery_materialized?
    return Reminder::OPEN_STATUSES.include?(reminder.status) unless @execution_scoped

    reminder.processing? && reminder.processing_claim_token == processing_claim
  end

  def automation_notice?
    reminder.send_message? && reminder.once? && automation_touch? &&
      NOTICE_EVENT_NAMES.include?(metadata[Reminder::AUTOMATION_EVENT_NAME_KEY].to_s)
  end

  def automation_touch?
    metadata['touch_source'] == 'automation' || metadata[Reminder::POST_DELIVERY_AUDIT_SOURCE_KEY] == 'automation'
  end

  def visit_timed?
    reminder.relative? && VISIT_ANCHORS.include?(reminder.relative_anchor.to_s)
  end

  # A notice goes out right after the event; a message planned for days later is a follow-up, not a notice.
  def prompt_notice?
    return true if working_hours_rescheduled? && (!reminder.relative? || reminder.relative_offset_seconds.to_i <= MAX_NOTICE_DELAY.to_i)

    reminder.scheduled_at.blank? || reminder.scheduled_at - event_time <= MAX_NOTICE_DELAY
  end

  def working_hours_rescheduled?
    Reminders::BooleanParam.truthy?(metadata['rescheduled_by_working_hours'])
  end

  def event_time
    anchor = reminder.relative_anchor == 'appointment.created_at' ? appointment.created_at : reminder.created_at
    anchor || appointment.created_at || now
  end

  def late_import?
    return false unless metadata[Reminder::AUTOMATION_EVENT_NAME_KEY] == 'appointment_created'
    return false unless Reminders::BooleanParam.truthy?(metadata[LATE_IMPORT_OPT_IN_KEY])
    return false unless medelement_appointment? && appointment.created_at.present?

    source_created_at = Crm::Appointments::SourceCreationTime.for(appointment)
    source_created_at.present? && appointment.created_at - source_created_at > MAX_IMPORT_LAG
  end

  def medelement_appointment?
    appointment.source == 'medelement' || appointment.external_ref.to_s.start_with?('medelement:reception:')
  end

  def appointment
    reminder.remindable if reminder.remindable.is_a?(Scheduling::Appointment)
  end

  def metadata
    reminder.metadata.to_h
  end

  def cancel!(reason)
    cancelled_at = Time.current
    reminder.update!(
      status: :cancelled,
      cancelled_at: cancelled_at,
      processing_started_at: nil,
      last_error: reason,
      metadata: metadata.merge('cancelled_via' => CANCELLED_VIA, 'stale_notice_cancelled_at' => cancelled_at.iso8601(6))
    )
    Rails.logger.info(
      event: 'stale_appointment_notice_cancelled',
      account_id: reminder.account_id,
      reminder_id: reminder.id,
      appointment_id: reminder.remindable_id,
      reason: reason
    )
  end
end
