module Crm::Reports::FunnelsTimeSeries
  private

  def deal_activity_series
    created_map = grouped_created_counts
    won_map = grouped_won_counts
    bucket_dates.map { |date| { period: date.iso8601, created_count: created_map[date].to_i, won_count: won_map[date].to_i } }
  end

  def created_by_period
    grouped_created_counts.map { |period, count| { period: period.iso8601, deal_count: count.to_i } }
  end

  def grouped_created_counts
    expr = zoned_period_sql('crm_deals.created_at')
    @grouped_created_counts ||= period_deals_scope.group(expr).order(expr).pluck(expr, Arel.sql('COUNT(*)')).to_h
  end

  def grouped_won_counts
    won_lost_by_period.each_with_object({}) do |row, acc|
      acc[Date.iso8601(row[:period])] = row[:deal_count] if row[:outcome] == 'won'
    end
  end

  def bucket_dates
    start_date, end_date = local_period_date_bounds.map { |date| truncate_bucket_date(date) }
    dates = []
    cursor = start_date
    while cursor <= end_date
      dates << cursor
      cursor = next_bucket_date(cursor)
    end
    dates
  end

  def local_period_date_bounds
    from_date = since_time.in_time_zone(reporting_timezone).to_date
    to_date = [(until_time_exclusive - 1.second).in_time_zone(reporting_timezone).to_date, from_date].max
    [from_date, to_date]
  end

  def truncate_bucket_date(date)
    case group_by
    when 'week' then date.beginning_of_week(:monday)
    when 'month' then date.beginning_of_month
    when 'year' then date.beginning_of_year
    else date
    end
  end

  def next_bucket_date(date)
    case group_by
    when 'week' then date + 1.week
    when 'month' then date.next_month.beginning_of_month
    when 'year' then date.next_year.beginning_of_year
    else date + 1.day
    end
  end

  def forecast_by_period
    from_date, to_date = local_period_date_bounds
    scope = monetary_scope(open_deals_scope.where(expected_close_on: from_date..to_date))
    expr = period_sql('crm_deals.expected_close_on::timestamp')
    scope.group(expr).order(expr)
         .pluck(expr, Arel.sql('COUNT(*)'), Arel.sql('COALESCE(SUM(crm_deals.amount_minor), 0)'), forecast_weighted_sql)
         .map { |period, count, amount, weighted| format_forecast_row(period, count, amount, weighted) }
  end

  def forecast_weighted_sql
    Arel.sql('COALESCE(SUM(COALESCE(crm_deals.amount_minor, 0) * COALESCE(crm_deals.win_probability, 0) / 100.0), 0)')
  end

  def format_forecast_row(period, count, amount, weighted)
    { period: period.iso8601, deal_count: count.to_i, amount_minor: amount.to_i, weighted_amount_minor: weighted.to_i }
  end

  def won_lost_by_period
    @won_lost_by_period ||= begin
      scope = closed_period_scope.where(crm_stages: { outcome: %w[won lost] })
      expr = zoned_period_sql('crm_deals.closed_at')
      scope.group(expr, 'crm_stages.outcome').order(expr)
           .pluck(expr, Arel.sql('crm_stages.outcome'), Arel.sql('COUNT(*)'), currency_amount_sum_sql)
           .map { |period, outcome, count, amount| { period: period.iso8601, outcome: outcome, deal_count: count.to_i, amount_minor: amount.to_i } }
    end
  end

  def period_sql(column_sql) = Arel.sql("DATE_TRUNC('#{group_by}', #{column_sql})::date")

  def zoned_period_sql(column_sql)
    tz_literal = ActiveRecord::Base.connection.quote(reporting_timezone.tzinfo.name)
    Arel.sql("DATE_TRUNC('#{group_by}', (#{column_sql} AT TIME ZONE 'UTC') AT TIME ZONE #{tz_literal})::date")
  end

  def aging_buckets
    now = Time.current
    selects = self.class::AGING_BUCKETS.flat_map { |bucket| aging_bucket_selects(bucket, now) }
    row = ActiveRecord::Base.connection.select_one(open_deals_scope.select(*selects).to_sql) || {}
    self.class::AGING_BUCKETS.map do |bucket|
      { key: bucket[:key], min_days: bucket[:min_days], max_days: bucket[:max_days],
        deal_count: row["cnt_#{bucket[:key]}"].to_i, amount_minor: row["amt_#{bucket[:key]}"].to_i }
    end
  end

  def aging_bucket_selects(bucket, now)
    cond = aging_bucket_sql_condition(bucket, now)
    amt = 'COALESCE(crm_deals.amount_minor, 0)'
    [Arel.sql("COUNT(*) FILTER (WHERE #{cond}) AS cnt_#{bucket[:key]}"),
     Arel.sql("COALESCE(SUM(#{amt}) FILTER (WHERE #{cond} AND crm_deals.currency = #{quoted_currency}), 0) AS amt_#{bucket[:key]}")]
  end

  def aging_bucket_sql_condition(bucket, now)
    conn = ActiveRecord::Base.connection
    upper = conn.quote(now - bucket[:min_days].days)
    return "crm_deals.created_at < #{upper}" if bucket[:max_days].blank?

    lower = conn.quote(now - (bucket[:max_days] + 1).days)
    "crm_deals.created_at >= #{lower} AND crm_deals.created_at < #{upper}"
  end
end
