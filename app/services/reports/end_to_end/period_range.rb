# frozen_string_literal: true

class Reports::EndToEnd::PeriodRange
  DEFAULT_RANGE_DAYS = 30
  MAX_RANGE_DAYS = 366
  DEFAULT_CALL_THRESHOLD_SECONDS = 25

  attr_reader :account, :from_date, :to_date, :from_at, :until_at, :timezone, :business_timezone,
              :inbox_id, :pipeline_id, :assistant_id, :call_duration_threshold_seconds

  def initialize(account:, params: {}, now: Time.current, max_range_days: MAX_RANGE_DAYS, until_exclusive: false)
    @account = account
    @raw_params = normalize_params(params)
    @max_range_days = max_range_days
    @until_exclusive = until_exclusive
    @timezone = resolve_timezone(account)
    @business_timezone = resolve_business_timezone(account)
    assign_window(now)
    validate_window!
    resolve_filters!
  end

  def inbox_filter_unmatched? = @inbox_filter_present && @inbox_id.nil?
  def pipeline_filter_unmatched? = @pipeline_filter_present && @pipeline_id.nil?

  def business_hours?(time)
    return false if time.blank?

    local = time.in_time_zone(business_timezone)
    day = schedule_for_local_date(local)
    return false unless day

    minute = (local.hour * 60) + local.min
    open_minute?(day, minute) && outside_breaks?(local.wday, minute)
  end

  def night_or_weekend?(time) = !business_hours?(time)

  def weekend?(time)
    return false if time.blank?

    local = time.in_time_zone(business_timezone)
    local.saturday? || local.sunday? || account.workspace_day_off?(local.to_date)
  end

  def meta
    {
      from_date: from_date.iso8601, to_date: to_date.iso8601,
      since: from_at.iso8601, until: until_at.iso8601,
      timezone: timezone.tzinfo.name, business_timezone: business_timezone.tzinfo.name,
      max_range_days: @max_range_days, inbox_id: inbox_id,
      pipeline_id: pipeline_id, assistant_id: assistant_id,
      call_duration_threshold_seconds: call_duration_threshold_seconds
    }
  end

  def self.percentage(numerator, denominator)
    denom = denominator.to_f
    return 0.0 unless denom.positive?

    ((numerator.to_f / denom) * 100.0).round(1).clamp(0.0, 100.0)
  end

  private

  def normalize_params(params)
    (params.respond_to?(:to_unsafe_h) ? params.to_unsafe_h : params.to_h).symbolize_keys
  end

  def resolve_timezone(account)
    ensure_scalar!(@raw_params[:timezone], :timezone)
    tz_name = @raw_params[:timezone].presence || account.reporting_timezone.presence || Time.zone&.name || 'UTC'
    ActiveSupport::TimeZone[tz_name] || raise(ArgumentError, 'Invalid reporting timezone')
  end

  def resolve_business_timezone(account)
    account.workspace_timezone.blank? ? timezone : (ActiveSupport::TimeZone[account.workspace_working_hours_timezone] || timezone)
  end

  def assign_window(now)
    use_dates = @raw_params[:from_date].present? || @raw_params[:to_date].present? ||
                (@raw_params[:since].blank? && @raw_params[:until].blank?)
    use_dates ? assign_date_window(now) : assign_timestamp_window(now)
  end

  def assign_date_window(now)
    today = now.in_time_zone(timezone).to_date
    @to_date = parse_iso_date(@raw_params[:to_date], :to_date) || today
    @from_date = parse_iso_date(@raw_params[:from_date], :from_date) || (@to_date - (DEFAULT_RANGE_DAYS - 1).days)
    raise ArgumentError, 'from_date must be on or before to_date' if @from_date > @to_date

    @from_at = local_midnight(@from_date)
    @until_at = local_midnight(@to_date + 1.day)
  end

  def assign_timestamp_window(now)
    until_ts = parse_timestamp(@raw_params[:until], :until) || now
    since_ts = parse_timestamp(@raw_params[:since], :since) || (until_ts - DEFAULT_RANGE_DAYS.days)
    raise ArgumentError, 'since must be on or before until' if since_ts > until_ts

    @from_at = since_ts.utc
    @until_at = @until_exclusive ? until_ts.utc : normalize_until_timestamp(since_ts, until_ts)
    @from_date = @from_at.in_time_zone(timezone).to_date
    @to_date = [(@until_at - 1.second).in_time_zone(timezone).to_date, @from_date].max
  end

  def normalize_until_timestamp(since_ts, until_ts)
    since_local = since_ts.in_time_zone(timezone)
    until_local = until_ts.in_time_zone(timezone)
    exact_day = until_local.to_date > since_local.to_date && until_local == until_local.beginning_of_day
    exact_day ? until_ts.utc : (until_ts + 1.second).utc
  end

  def validate_window!
    return if ((@to_date - @from_date).to_i + 1) <= @max_range_days

    raise ArgumentError, "Report ranges cannot exceed #{@max_range_days} days"
  end

  def parse_iso_date(value, field)
    ensure_scalar!(value, field)
    return if value.nil? || value.to_s.blank?
    return Date.iso8601(value.to_s) if value.to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    raise ArgumentError, "#{field} must use YYYY-MM-DD"
  rescue Date::Error
    raise ArgumentError, "#{field} must be a valid date"
  end

  def parse_timestamp(value, field)
    ensure_scalar!(value, field)
    return if value.nil? || value.to_s.blank?
    return Time.zone.at(Integer(value.to_s)).utc if value.to_s.match?(/\A-?\d+\z/)

    Time.iso8601(value.to_s).utc
  rescue ArgumentError, TypeError
    raise ArgumentError, "#{field} must be a valid timestamp"
  end

  def resolve_filters!
    @inbox_id, @inbox_filter_present = resolve_scoped_id(:inbox_id, account.inboxes)
    @pipeline_id, @pipeline_filter_present = resolve_scoped_id(:pipeline_id, account.crm_pipelines)
    @assistant_id = resolve_assistant_id(@raw_params[:assistant_id])
    @call_duration_threshold_seconds = resolve_threshold(@raw_params[:call_duration_threshold_seconds])
  end

  def resolve_scoped_id(key, relation)
    raw = @raw_params[key]
    ensure_scalar!(raw, key)
    return [nil, false] if raw.nil? || raw.to_s.blank?
    raise ArgumentError, "#{key} must be a positive integer" unless raw.to_s.match?(/\A[1-9]\d*\z/)

    [relation.where(account_id: account.id, id: raw.to_i).pick(:id), true]
  end

  def resolve_assistant_id(raw)
    ensure_scalar!(raw, :assistant_id)
    return if raw.nil? || raw.to_s.blank?

    id = raw.to_s.to_i if raw.to_s.match?(/\A[1-9]\d*\z/)
    valid = id && id <= Reports::AiAgentsQuery::MAX_ASSISTANT_ID && Captain::Assistant.exists?(account_id: account.id, id: id)
    return id if valid

    raise Reports::AiAgentsQuery::InvalidAssistantFilter, 'assistant_id must identify an assistant in this account'
  end

  def resolve_threshold(raw)
    ensure_scalar!(raw, :call_duration_threshold_seconds)
    return DEFAULT_CALL_THRESHOLD_SECONDS if raw.nil? || raw.to_s.blank?
    raise ArgumentError, 'call_duration_threshold_seconds must be positive' unless raw.to_s.match?(/\A[1-9]\d*\z/)

    raw.to_i
  end

  def ensure_scalar!(value, field)
    return unless value.is_a?(Array) || value.is_a?(Hash) || value.is_a?(ActionController::Parameters)

    raise ArgumentError, "#{field} must be a scalar value"
  end

  def local_midnight(date) = timezone.local(date.year, date.month, date.day).utc

  def schedule_for_local_date(local)
    return if account.workspace_day_off?(local.to_date)

    day = schedule_by_wday[local.wday]
    day unless day.blank? || cast_bool(day['closed_all_day'])
  end

  def schedule_by_wday
    @schedule_by_wday ||= account.workspace_working_hours_schedule.index_by { |entry| entry['day_of_week'].to_i }
  end

  def open_minute?(day, minute)
    return true if cast_bool(day['open_all_day'])

    open_min = (day['open_hour'].to_i * 60) + day['open_minutes'].to_i
    close_min = (day['close_hour'].to_i * 60) + day['close_minutes'].to_i
    minute >= open_min && minute < close_min
  end

  def outside_breaks?(wday, minute)
    breaks_for_wday(wday).none? { |start_min, end_min| minute >= start_min && minute < end_min }
  end

  def breaks_for_wday(wday)
    @breaks_by_wday ||= Hash.new { |h, k| h[k] = [] }.tap do |map|
      account.workspace_break_schedule.each do |entry|
        bounds = [clock_minutes(entry['start_time']), clock_minutes(entry['end_time'])]
        Array(entry['days']).each { |day_num| map[day_num.to_i] << bounds }
      end
    end
    @breaks_by_wday[wday]
  end

  def clock_minutes(value)
    hour, minute = value.to_s.split(':').map(&:to_i)
    (hour * 60) + minute
  end

  def cast_bool(value)
    @bool_type ||= ActiveModel::Type::Boolean.new
    @bool_type.cast(value)
  end
end
