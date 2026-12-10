# frozen_string_literal: true

class Reports::DailyResponseQuery
  INBOX_EVENT_FILTER_SQL = <<~SQL.squish.freeze
    reporting_events.inbox_id = :inbox_id OR (reporting_events.inbox_id IS NULL AND EXISTS (
      SELECT 1 FROM conversations conv
      WHERE conv.id = reporting_events.conversation_id
        AND conv.account_id = reporting_events.account_id
        AND conv.inbox_id = :inbox_id
    ))
  SQL

  attr_reader :account, :params, :date_range, :inbox_id

  def initialize(account:, params: {})
    @account = account
    @params = normalize_params(params)
    @date_range = Reports::DateRange.new(account: account, params: @params)
    @inbox_id, @inbox_filter_present = resolve_inbox_id(@params[:inbox_id])
  end

  def perform
    first_responses = inbox_filter_unmatched? ? {} : load_earliest_first_responses
    daily_conversations = inbox_filter_unmatched? ? {} : group_conversations_by_day(first_responses)
    daily_replies = inbox_filter_unmatched? ? {} : group_reply_times_by_day
    rows = build_daily_rows(daily_conversations, daily_replies)
    {
      summary: build_summary(rows, daily_conversations, daily_replies),
      rows: rows
    }
  end

  def meta
    date_range.meta
  end

  private

  def normalize_params(raw)
    (raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw.to_h).symbolize_keys
  end

  def resolve_inbox_id(raw)
    raise ArgumentError, 'inbox_id must be a scalar value' if raw.is_a?(Array) || raw.is_a?(Hash) || raw.is_a?(ActionController::Parameters)
    return [nil, false] if raw.nil? || raw.to_s.blank?
    raise ArgumentError, 'inbox_id must be a positive integer' unless raw.to_s.match?(/\A[1-9]\d*\z/)

    [account.inboxes.where(account_id: account.id, id: raw.to_i).pick(:id), true]
  end

  def inbox_filter_unmatched? = @inbox_filter_present && @inbox_id.nil?
  def timezone = date_range.timezone

  def build_daily_rows(daily_conversations, daily_replies)
    (date_range.from_date..date_range.to_date).map do |day|
      conv_stats = daily_conversations[day] || { total: 0, answered: 0, first_response_values: [] }
      reply_values = daily_replies[day] || []
      format_day_row(day, conv_stats, reply_values)
    end
  end

  def format_day_row(day, conv_stats, reply_values)
    total = conv_stats[:total]
    answered = conv_stats[:answered]
    {
      date: day.iso8601, iso_weekday: day.cwday, total: total, answered: answered,
      unanswered: total - answered,
      answered_share_percent: total.positive? ? (answered.to_f / total * 100).round(1) : nil,
      avg_first_response_seconds: average(conv_stats[:first_response_values]),
      avg_reply_wait_seconds: average(reply_values), reply_events_count: reply_values.size
    }
  end

  def build_summary(rows, daily_conversations, daily_replies)
    all_fr = daily_conversations.values.flat_map { |item| item[:first_response_values] }
    all_replies = daily_replies.values.flatten
    total_sum = rows.sum { |row| row[:total] }
    answered_sum = rows.sum { |row| row[:answered] }
    {
      days: rows.size, total: total_sum, answered: answered_sum, unanswered: total_sum - answered_sum,
      answered_share_percent: total_sum.positive? ? (answered_sum.to_f / total_sum * 100).round(1) : 0.0,
      avg_first_response_seconds: average(all_fr), avg_reply_wait_seconds: average(all_replies)
    }
  end

  def scoped_reporting_events(name)
    scope = account.reporting_events.where(name: name, event_end_time: date_range.from_at...date_range.until_at)
    inbox_id ? scope.where(INBOX_EVENT_FILTER_SQL, inbox_id: inbox_id) : scope
  end

  def business_hours?
    @business_hours ||= ActiveModel::Type::Boolean.new.cast(@params[:business_hours]) == true &&
                        account.workspace_working_hours_configured?
  end

  def resolved_metric_value(raw_value, business_hours_value)
    selected = business_hours? && !business_hours_value.nil? ? business_hours_value : raw_value
    selected&.to_f
  end

  def load_earliest_first_responses
    events = scoped_reporting_events('first_response')
             .where.not(conversation_id: nil)
             .order(:conversation_id, :event_end_time, :id)
             .pluck(:conversation_id, :event_end_time, :value, :value_in_business_hours)
    events.each_with_object({}) do |(conv_id, event_end_time, value, bh_value), earliest|
      earliest[conv_id] ||= {
        event_end_time: event_end_time,
        value: resolved_metric_value(value, bh_value)
      }
    end
  end

  def group_conversations_by_day(first_responses)
    scope = account.conversations.where(created_at: date_range.from_at...date_range.until_at)
    scope = scope.where(inbox_id: inbox_id) if inbox_id
    scope.pluck(:id, :created_at).each_with_object({}) do |(conv_id, created_at), grouped|
      record_conversation_day(grouped, created_at.in_time_zone(timezone).to_date, created_at, first_responses[conv_id])
    end
  end

  def record_conversation_day(grouped, day, created_at, first_response)
    entry = (grouped[day] ||= { total: 0, answered: 0, first_response_values: [] })
    entry[:total] += 1
    return unless first_response && first_response[:event_end_time] >= created_at

    entry[:answered] += 1
    entry[:first_response_values] << first_response[:value] if first_response[:value]
  end

  def group_reply_times_by_day
    grouped = Hash.new { |h, k| h[k] = [] }
    scoped_reporting_events('reply_time').pluck(:event_end_time, :value, :value_in_business_hours).each do |event_end_time, value, bh_value|
      metric_value = resolved_metric_value(value, bh_value)
      next if event_end_time.nil? || metric_value.nil?

      grouped[event_end_time.in_time_zone(timezone).to_date] << metric_value
    end
    grouped
  end

  def average(values)
    return nil if values.empty?

    (values.sum.to_f / values.size).round(1)
  end
end
