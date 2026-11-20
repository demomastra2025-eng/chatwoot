# frozen_string_literal: true

class Reminders::AppointmentTouchTiming
  PROMPT_NOTICE_WINDOW = 1.hour

  def self.after_start?(appointment, event_name:, now:, **schedule)
    return false unless Reminders::StaleAppointmentNoticePolicy::NOTICE_EVENT_NAMES.include?(event_name)
    return false unless appointment.starts_at && appointment.starts_at <= now

    pre_visit?(appointment, now: now, **schedule)
  end

  def self.pre_visit?(appointment, definition:, now:, due_at: nil, event_time: now)
    params = definition.with_indifferent_access
    return false unless (params[:action_type].presence || 'send_message') == 'send_message'

    due_at ||= planned_due_at(appointment, params, now, event_time)
    pre_visit_schedule?(appointment, due_at, prompt_event_time(params, event_time))
  end

  def self.pre_visit_schedule?(appointment, due_at, event_time = nil)
    return false unless appointment.starts_at && due_at

    due_at < appointment.starts_at || (event_time.present? && due_at <= event_time + PROMPT_NOTICE_WINDOW)
  end

  def self.planned_due_at(appointment, params, now, event_time)
    unless params[:timing_mode] == 'relative'
      return Time.zone.parse(params[:scheduled_at].to_s) if params[:scheduled_at].present?

      return now + params[:delay_minutes].to_i.minutes
    end

    Reminders::RelativeScheduleProbe.new(
      account: appointment.account, remindable: appointment, definition: params, created_at: event_time
    ).due_at
  end

  def self.prompt_event_time(params, event_time)
    return if params[:timing_mode] == 'relative' &&
              (Reminders::MissedAutomationTouchPolicy::APPOINTMENT_ANCHORS.include?(params[:relative_anchor]) ||
               params[:relative_time_mode] == Reminder::RELATIVE_TIME_MODE_FIXED_TIME_OF_DAY)

    event_time
  end
  private_class_method :planned_due_at, :prompt_event_time
end
