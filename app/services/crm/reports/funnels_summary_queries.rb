# frozen_string_literal: true

module Crm::Reports::FunnelsSummaryQueries
  private

  def build_open_summary_hash(row)
    {
      open_deals_count: row['open_deals_count'].to_i,
      pipeline_amount_minor: row['pipeline_amount_minor'].to_i,
      weighted_pipeline_amount_minor: row['weighted_pipeline_amount_minor'].to_d.to_i,
      overdue_deals_count: row['overdue_deals_count'].to_i,
      deals_without_next_action_count: discipline_query.total_without_next_action,
      currency: currency
    }
  end

  def build_period_summary_hash(row)
    won_count = row['won_deals_count'].to_i
    lost_count = row['lost_deals_count'].to_i
    {
      created_deals_count: row['created_deals_count'].to_i,
      created_cohort_won_count: row['created_cohort_won_count'].to_i,
      won_deals_count: won_count, won_amount_minor: row['won_amount_minor'].to_i,
      lost_deals_count: lost_count, lost_amount_minor: row['lost_amount_minor'].to_i,
      win_rate: percentage(won_count, won_count + lost_count)
    }
  end

  def fetch_period_and_closed_summary_row
    s_q = ActiveRecord::Base.connection.quote(since_time)
    u_q = ActiveRecord::Base.connection.quote(until_time_exclusive)
    in_created = "crm_deals.created_at >= #{s_q} AND crm_deals.created_at < #{u_q}"
    in_closed = "crm_deals.closed_at >= #{s_q} AND crm_deals.closed_at < #{u_q}"
    sql = active_deals_scope.where("(#{in_created}) OR (#{in_closed})").select(*period_summary_selects(in_created, in_closed)).to_sql
    ActiveRecord::Base.connection.select_one(sql) || {}
  end

  def period_summary_selects(in_created, in_closed)
    cur = "crm_deals.currency = #{quoted_currency}"
    amt = 'COALESCE(crm_deals.amount_minor, 0)'
    [
      Arel.sql("COUNT(*) FILTER (WHERE #{in_created}) AS created_deals_count"),
      Arel.sql("COUNT(*) FILTER (WHERE #{in_created} AND crm_stages.outcome = 'won') AS created_cohort_won_count"),
      Arel.sql("COUNT(*) FILTER (WHERE #{in_closed} AND crm_stages.outcome = 'won') AS won_deals_count"),
      Arel.sql("COALESCE(SUM(#{amt}) FILTER (WHERE #{in_closed} AND crm_stages.outcome = 'won' AND #{cur}), 0) AS won_amount_minor"),
      Arel.sql("COUNT(*) FILTER (WHERE #{in_closed} AND crm_stages.outcome = 'lost') AS lost_deals_count"),
      Arel.sql("COALESCE(SUM(#{amt}) FILTER (WHERE #{in_closed} AND crm_stages.outcome = 'lost' AND #{cur}), 0) AS lost_amount_minor")
    ]
  end

  def fetch_open_summary_row
    today_q = ActiveRecord::Base.connection.quote(Time.zone.today)
    cur = "crm_deals.currency = #{quoted_currency}"
    w_expr = 'COALESCE(crm_deals.amount_minor, 0) * COALESCE(crm_deals.win_probability, 0) / 100.0'
    sql = open_deals_scope.select(
      Arel.sql('COUNT(*) AS open_deals_count'),
      Arel.sql("COALESCE(SUM(COALESCE(crm_deals.amount_minor, 0)) FILTER (WHERE #{cur}), 0) AS pipeline_amount_minor"),
      Arel.sql("COALESCE(SUM(#{w_expr}) FILTER (WHERE #{cur}), 0) AS weighted_pipeline_amount_minor"),
      Arel.sql("COUNT(*) FILTER (WHERE crm_deals.expected_close_on < #{today_q}) AS overdue_deals_count")
    ).to_sql
    ActiveRecord::Base.connection.select_one(sql) || {}
  end
end
