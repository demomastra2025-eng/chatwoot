# frozen_string_literal: true

class Reports::EndToEnd::CrmStageAnalyticsQuery
  STAGE_ANALYTICS_SQL = <<~SQL.squish.freeze
    WITH scoped_deals AS (
      SELECT d.id, d.pipeline_id, d.stage_id, d.created_at, d.closed_at, d.updated_at, st.outcome AS deal_outcome,
             (st.outcome IN ('won', 'lost') AND COALESCE(d.closed_at, d.updated_at) >= :from_at
              AND COALESCE(d.closed_at, d.updated_at) < :until_at) AS closed_in_period
      FROM crm_deals d
      INNER JOIN crm_pipelines p ON p.id = d.pipeline_id AND p.account_id = d.account_id AND p.account_id = :account_id
      INNER JOIN crm_stages st ON st.id = d.stage_id AND st.account_id = d.account_id AND st.account_id = :account_id
      LEFT JOIN conversations conv ON conv.id = d.originating_conversation_id AND conv.account_id = d.account_id
      WHERE d.account_id = :account_id AND d.archived_at IS NULL
        AND (:pipeline_id IS NULL OR d.pipeline_id = :pipeline_id)
        AND (:inbox_id IS NULL OR conv.inbox_id = :inbox_id)
    ), raw_visits AS (
      SELECT sv.id, sv.deal_id, sv.pipeline_id, sv.stage_id, sv.entered_at, sv.exited_at,
             sv.stage_outcome, sd.deal_outcome, sd.pipeline_id AS deal_pipeline_id, sd.stage_id AS deal_stage_id,
             LEAD(sv.stage_outcome) OVER (PARTITION BY sv.deal_id ORDER BY sv.entered_at ASC, sv.id ASC) AS next_stage_outcome,
             LEAD(sv.pipeline_id) OVER (PARTITION BY sv.deal_id ORDER BY sv.entered_at ASC, sv.id ASC) AS next_pipeline_id
      FROM crm_stage_visits sv
      INNER JOIN scoped_deals sd ON sd.id = sv.deal_id
      WHERE sv.account_id = :account_id
        AND ((sv.entered_at >= :from_at AND sv.entered_at < :until_at)
             OR (sv.exited_at IS NOT NULL AND sv.exited_at >= :from_at AND sv.exited_at < :until_at))
      UNION ALL
      SELECT (-sd.id) AS id, sd.id AS deal_id, sd.pipeline_id,
             CASE WHEN sd.deal_outcome IN ('won', 'lost') AND NOT sd.closed_in_period THEN COALESCE(
               (SELECT st_open.id FROM crm_stages st_open
                WHERE st_open.pipeline_id = sd.pipeline_id AND st_open.account_id = :account_id
                  AND st_open.active = true AND st_open.outcome = 'open'
                ORDER BY st_open.position ASC, st_open.id ASC LIMIT 1), sd.stage_id
             ) ELSE sd.stage_id END AS stage_id,
             sd.created_at AS entered_at,
             CASE WHEN sd.closed_in_period THEN COALESCE(sd.closed_at, sd.updated_at) ELSE NULL END AS exited_at,
             CASE WHEN sd.closed_in_period THEN sd.deal_outcome ELSE 'open' END AS stage_outcome,
             CASE WHEN sd.closed_in_period THEN sd.deal_outcome ELSE 'open' END AS deal_outcome,
             sd.pipeline_id AS deal_pipeline_id, sd.stage_id AS deal_stage_id,
             NULL::text AS next_stage_outcome, NULL::bigint AS next_pipeline_id
      FROM scoped_deals sd
      WHERE ((sd.created_at >= :from_at AND sd.created_at < :until_at) OR sd.closed_in_period)
        AND NOT EXISTS (SELECT 1 FROM crm_stage_visits sv0 WHERE sv0.deal_id = sd.id AND sv0.account_id = :account_id)
    ), pipeline_stats AS (
      SELECT rv.pipeline_id,
             COUNT(DISTINCT rv.deal_id) AS pipeline_entered_deals_count,
             COUNT(DISTINCT rv.deal_id) FILTER (
               WHERE rv.deal_outcome = 'won'
                 AND rv.pipeline_id = rv.deal_pipeline_id
                 AND rv.stage_id = rv.deal_stage_id
                 AND rv.stage_outcome = 'won'
             ) AS pipeline_won_deals_count
      FROM raw_visits rv
      GROUP BY rv.pipeline_id
    ), stage_stats AS (
      SELECT rv.stage_id,
             COUNT(DISTINCT rv.deal_id) AS entered_deals_count,
             COUNT(DISTINCT rv.deal_id) FILTER (
               WHERE rv.exited_at IS NOT NULL AND rv.stage_outcome = 'open'
                 AND COALESCE(rv.next_stage_outcome, 'open') <> 'lost'
             ) AS progressed_deals_count,
             COUNT(DISTINCT rv.deal_id) FILTER (
               WHERE rv.deal_outcome = 'won'
                 AND rv.pipeline_id = rv.deal_pipeline_id
                 AND EXISTS (
                   SELECT 1 FROM raw_visits wv
                   WHERE wv.deal_id = rv.deal_id
                     AND wv.pipeline_id = rv.pipeline_id
                     AND wv.stage_id = rv.deal_stage_id
                     AND wv.stage_outcome = 'won'
                 )
             ) AS won_deals_count,
             COUNT(DISTINCT rv.deal_id) FILTER (
               WHERE rv.stage_outcome = 'lost'
                  OR (rv.next_stage_outcome = 'lost' AND rv.next_pipeline_id = rv.pipeline_id)
                  OR (rv.deal_outcome = 'lost' AND rv.pipeline_id = rv.deal_pipeline_id
                      AND EXISTS (
                        SELECT 1 FROM raw_visits lv
                        WHERE lv.deal_id = rv.deal_id
                          AND lv.pipeline_id = rv.pipeline_id
                          AND lv.stage_id = rv.deal_stage_id
                          AND lv.stage_outcome = 'lost'
                      ))
             ) AS lost_deals_count,
             COUNT(*) FILTER (WHERE rv.exited_at IS NOT NULL AND rv.exited_at >= rv.entered_at) AS completed_visits_count,
             AVG(EXTRACT(EPOCH FROM (rv.exited_at - rv.entered_at)))
               FILTER (WHERE rv.exited_at IS NOT NULL AND rv.exited_at >= rv.entered_at) AS avg_seconds,
             PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY EXTRACT(EPOCH FROM (rv.exited_at - rv.entered_at)))
               FILTER (WHERE rv.exited_at IS NOT NULL AND rv.exited_at >= rv.entered_at) AS median_seconds,
             PERCENTILE_CONT(0.75) WITHIN GROUP (ORDER BY EXTRACT(EPOCH FROM (rv.exited_at - rv.entered_at)))
               FILTER (WHERE rv.exited_at IS NOT NULL AND rv.exited_at >= rv.entered_at) AS p75_seconds
      FROM raw_visits rv GROUP BY rv.stage_id
    )
    SELECT p.id AS pipeline_id, p.name AS pipeline_name, p.position AS pipeline_position,
           st.id AS stage_id, st.name AS stage_name, st.position AS stage_position, st.outcome AS stage_outcome,
           COALESCE(ps.pipeline_entered_deals_count, 0) AS pipeline_entered_deals_count,
           COALESCE(ps.pipeline_won_deals_count, 0) AS pipeline_won_deals_count,
           COALESCE(ss.entered_deals_count, 0) AS entered_deals_count,
           COALESCE(ss.progressed_deals_count, 0) AS progressed_deals_count,
           COALESCE(ss.won_deals_count, 0) AS won_deals_count,
           COALESCE(ss.lost_deals_count, 0) AS lost_deals_count,
           COALESCE(ss.completed_visits_count, 0) AS completed_visits_count,
           ss.avg_seconds, ss.median_seconds, ss.p75_seconds
    FROM crm_pipelines p
    INNER JOIN crm_stages st ON st.pipeline_id = p.id AND st.account_id = :account_id AND st.active = true
    LEFT JOIN pipeline_stats ps ON ps.pipeline_id = p.id
    LEFT JOIN stage_stats ss ON ss.stage_id = st.id
    WHERE p.account_id = :account_id AND p.active = true
      AND (:pipeline_id IS NULL OR p.id = :pipeline_id)
    ORDER BY p.position ASC, p.id ASC, st.position ASC, st.id ASC
  SQL

  def initialize(account:, period_range:)
    @account = account
    @range = period_range
  end

  def perform
    binds = {
      account_id: @account.id, from_at: @range.from_at, until_at: @range.until_at,
      pipeline_id: @range.pipeline_id, inbox_id: @range.inbox_id
    }
    sql = ActiveRecord::Base.sanitize_sql_array([STAGE_ANALYTICS_SQL, binds])
    ActiveRecord::Base.connection.select_all(sql, 'EndToEnd StageAnalytics').map { |row| format_row(row) }
  end

  private

  def format_row(row)
    stage_identity(row).merge(stage_conversions(row)).merge(stage_durations(row))
  end

  def stage_identity(row)
    {
      pipeline_id: row['pipeline_id'].to_i, pipeline_name: row['pipeline_name'],
      stage_id: row['stage_id'].to_i, stage_name: row['stage_name'],
      position: row['stage_position'].to_i, stage_outcome: row['stage_outcome']
    }
  end

  def stage_conversions(row)
    entered = row['entered_deals_count'].to_i
    progressed = row['progressed_deals_count'].to_i
    won = row['won_deals_count'].to_i
    next_num = row['stage_outcome'] == 'open' ? progressed : entered
    {
      pipeline_entered_deals_count: row['pipeline_entered_deals_count'].to_i,
      pipeline_won_deals_count: row['pipeline_won_deals_count'].to_i,
      entered_deals_count: entered, progressed_deals_count: progressed,
      won_deals_count: won, lost_deals_count: row['lost_deals_count'].to_i,
      conversion_to_next_percent: Reports::EndToEnd::PeriodRange.percentage(next_num, entered),
      win_conversion_percent: Reports::EndToEnd::PeriodRange.percentage(won, entered)
    }
  end

  def stage_durations(row)
    avg_sec = round_opt(row['avg_seconds'], 1)
    {
      completed_visits_count: row['completed_visits_count'].to_i,
      avg_duration_seconds: avg_sec,
      median_duration_seconds: round_opt(row['median_seconds'], 1),
      p75_duration_seconds: round_opt(row['p75_seconds'], 1),
      avg_duration_hours: avg_sec ? (avg_sec / 3600.0).round(2) : nil,
      avg_duration_days: avg_sec ? (avg_sec / 86_400.0).round(2) : nil
    }
  end

  def round_opt(val, digits) = val&.to_f&.round(digits)
end
