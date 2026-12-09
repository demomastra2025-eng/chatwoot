# frozen_string_literal: true

class Reports::EndToEnd::ClinicRemindersQuery
  PENDING_STATUSES = [1, 2].freeze

  REMINDERS_SQL = <<~SQL.squish.freeze
    SELECT r.id, r.status, r.scheduled_at, r.completed_at, r.response_action,
           r.template_params, r.metadata, sa.starts_at, cr.status AS cr_status
    FROM reminders r
    INNER JOIN scheduling_appointments sa
      ON sa.id = r.remindable_id AND sa.account_id = :account_id AND r.remindable_type = 'Scheduling::Appointment'
    LEFT JOIN LATERAL (
      SELECT c.status FROM confirmation_requests c
      WHERE c.account_id = :account_id
        AND (c.reminder_id = r.id OR (c.subject_type = 'Scheduling::Appointment' AND c.subject_id = sa.id))
      ORDER BY (c.reminder_id = r.id) DESC, c.id DESC LIMIT 1
    ) cr ON true
    WHERE r.account_id = :account_id
      AND COALESCE(r.completed_at, r.scheduled_at, r.created_at) >= :from_at
      AND COALESCE(r.completed_at, r.scheduled_at, r.created_at) < :until_at
      AND (:inbox_id IS NULL OR r.target_inbox_id = :inbox_id OR EXISTS (
        SELECT 1 FROM conversations conv
        WHERE conv.id = COALESCE(r.target_conversation_id, sa.conversation_id)
          AND conv.account_id = :account_id AND conv.inbox_id = :inbox_id
      ))
  SQL

  CONFIRMATIONS_SQL = <<~SQL.squish.freeze
    SELECT cr.id, cr.status
    FROM confirmation_requests cr
    WHERE cr.account_id = :account_id AND cr.subject_type = 'Scheduling::Appointment'
      AND cr.created_at >= :from_at AND cr.created_at < :until_at
      AND (:inbox_id IS NULL OR cr.inbox_id = :inbox_id)
  SQL

  def initialize(account:, period_range:)
    @account = account
    @range = period_range
  end

  def perform
    return self.class.empty if @range.inbox_filter_unmatched?

    binds = { account_id: @account.id, from_at: @range.from_at, until_at: @range.until_at, inbox_id: @range.inbox_id }
    rows = ActiveRecord::Base.connection.select_all(ActiveRecord::Base.sanitize_sql_array([REMINDERS_SQL, binds])).to_a
    confs = ActiveRecord::Base.connection.select_all(ActiveRecord::Base.sanitize_sql_array([CONFIRMATIONS_SQL, binds])).to_a
    summarize(rows, confs)
  end

  def self.empty
    new(account: nil, period_range: nil).send(:summarize, [], [])
  end

  private

  def summarize(rows, confs)
    sent = rows.select { |row| row['status'].to_i == 3 }
    by_kind = sent.group_by { |row| classify_reminder(row) }
    delivery_counts(rows, sent)
      .merge(day_before_counts(by_kind.fetch(:day_before, [])))
      .merge(follow_up_and_confirmation_counts(by_kind, confs))
  end

  def delivery_counts(rows, sent)
    statuses = rows.map { |row| row['status'].to_i }
    {
      total_reminders_count: rows.size, sent_count: sent.size,
      pending_count: statuses.count { |st| PENDING_STATUSES.include?(st) },
      failed_count: statuses.count(5), cancelled_count: statuses.count(4)
    }
  end

  def day_before_counts(r1d)
    confirmed = r1d.count { |row| row['cr_status'] == 'confirmed' }
    {
      reminder_1d_sent_count: r1d.size, reminder_1d_confirmed_count: confirmed,
      reminder_1d_declined_count: r1d.count { |row| row['cr_status'] == 'declined' },
      reminder_1d_reschedule_requested_count: r1d.count { |row| row['cr_status'] == 'reschedule_requested' },
      reminder_1d_confirmation_rate_percent: Reports::EndToEnd::PeriodRange.percentage(confirmed, r1d.size)
    }
  end

  def follow_up_and_confirmation_counts(by_kind, confs)
    conf_ok = confs.count { |row| row['status'] == 'confirmed' }
    {
      reminder_2h_sent_count: by_kind.fetch(:two_hours, []).size,
      review_request_sent_count: by_kind.fetch(:review, []).size,
      confirmation_requests_total_count: confs.size,
      confirmation_confirmed_count: conf_ok,
      confirmation_rate_percent: Reports::EndToEnd::PeriodRange.percentage(conf_ok, confs.size)
    }
  end

  def classify_reminder(row)
    blob = "#{row['template_params']} #{row['metadata']}".downcase
    return :review if review_blob?(blob)
    return :two_hours if two_hour_blob?(blob)
    return :day_before if day_before_blob?(blob) || row['response_action'] == 'confirm_appointment'

    classify_by_timing(row)
  end

  def review_blob?(blob) = blob.include?('feedback') || blob.include?('review')
  def two_hour_blob?(blob) = blob.include?('reminder_2h') || blob.include?('two_hours')
  def day_before_blob?(blob) = %w[reminder_1d 24h day_before].any? { |token| blob.include?(token) }

  def classify_by_timing(row)
    starts = Reports::EndToEnd::LedgerRowParser.parse_utc(row['starts_at'])
    sched = Reports::EndToEnd::LedgerRowParser.parse_utc(row['scheduled_at'] || row['completed_at'])
    return :other unless starts && sched
    return :review if sched >= starts

    (starts - sched) >= 12.hours ? :day_before : :two_hours
  end
end
