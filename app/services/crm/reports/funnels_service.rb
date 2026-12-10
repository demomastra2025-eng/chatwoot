class Crm::Reports::FunnelsService
  include Crm::Reports::FunnelsBreakdowns
  include Crm::Reports::FunnelsTimeSeries
  include Crm::Reports::FunnelsSummaryQueries

  DEFAULT_CURRENCY = 'KZT'.freeze
  DEFAULT_GROUP_BY = 'week'.freeze
  ALLOWED_GROUP_BY = %w[day week month year].freeze

  AGING_BUCKETS = [
    { key: '0_3', min_days: 0, max_days: 3 },
    { key: '4_7', min_days: 4, max_days: 7 },
    { key: '8_14', min_days: 8, max_days: 14 },
    { key: '15_30', min_days: 15, max_days: 30 },
    { key: '31_plus', min_days: 31, max_days: nil }
  ].freeze

  attr_reader :account, :params, :since_time, :until_time, :until_time_exclusive, :group_by, :currency, :reporting_timezone

  def initialize(account:, params: {})
    @account = account
    @params = params.to_h.symbolize_keys
    @reporting_timezone = resolve_reporting_timezone
    @since_time = parse_time(@params[:since]) || 30.days.ago.beginning_of_day
    @until_time = parse_time(@params[:until]) || Time.current.end_of_day
    @until_time_exclusive = normalize_until_exclusive(@since_time, @until_time)
    @group_by = ALLOWED_GROUP_BY.include?(@params[:group_by].to_s) ? @params[:group_by].to_s : DEFAULT_GROUP_BY
    @currency = @params[:currency].presence || dominant_currency || DEFAULT_CURRENCY
  end

  def perform
    {
      diagnostics: diagnostics,
      summary: summary_payload,
      series: deal_activity_series,
      created_by_period: created_by_period,
      stage_distribution: stage_distribution,
      forecast_by_period: forecast_by_period,
      won_lost_by_period: won_lost_by_period,
      source_performance: source_performance,
      owner_performance: owner_performance,
      aging_buckets: aging_buckets,
      by_inbox: by_inbox,
      pipeline_discipline: discipline_query.perform
    }
  end

  def diagnostics
    range = Reports::EndToEnd::PeriodRange.new(account: account, params: diagnostics_range_params, max_range_days: 36_500, until_exclusive: true)
    Reports::EndToEnd::CrmDiagnosticsQuery.new(account: account, period_range: range).perform
  end

  def meta
    { since: since_time.iso8601, until: until_time.iso8601, group_by: group_by,
      timezone: reporting_timezone.tzinfo.name, currency: currency, pipelines_count: account.crm_pipelines.active.count }
  end

  def unmatched_deals_filter?
    (params[:pipeline_id].present? && validated_pipeline_id.nil?) || (params[:inbox_id].present? && validated_inbox_id.nil?)
  end

  def validated_pipeline_id
    return @validated_pipeline_id if defined?(@validated_pipeline_id)

    raw = params[:pipeline_id].to_s
    @validated_pipeline_id = raw.match?(/\A[1-9]\d*\z/) ? account.crm_pipelines.where(account_id: account.id, id: raw.to_i).pick(:id) : nil
  end

  def validated_inbox_id
    return @validated_inbox_id if defined?(@validated_inbox_id)

    raw = params[:inbox_id].to_s
    @validated_inbox_id = raw.match?(/\A[1-9]\d*\z/) ? account.inboxes.where(account_id: account.id, id: raw.to_i).pick(:id) : nil
  end

  private

  def resolve_reporting_timezone
    raw = @params[:timezone].presence || account.try(:reporting_timezone).presence || Time.zone&.name || 'UTC'
    ActiveSupport::TimeZone[raw] || ActiveSupport::TimeZone['UTC']
  end

  def normalize_until_exclusive(since_ts, until_ts)
    since_local = since_ts.in_time_zone(reporting_timezone)
    until_local = until_ts.in_time_zone(reporting_timezone)
    exact_day = until_local.to_date > since_local.to_date && until_local == until_local.beginning_of_day
    exact_day ? until_ts.utc : (until_ts + 1.second).utc
  end

  def parse_time(value)
    return if value.blank?

    value.to_s.match?(/\A\d+\z/) ? Time.zone.at(value.to_i) : Time.zone.parse(value.to_s)
  rescue ArgumentError, TypeError
    nil
  end

  def dominant_currency
    account.crm_deals.where.not(currency: [nil, '']).group(:currency).order(Arel.sql('COUNT(*) DESC')).pick(:currency)
  end

  UNMATCHED_FILTER_SENTINEL = 999_999_999_999

  def diagnostics_range_params
    { since: since_time.iso8601(6), until: until_time_exclusive.iso8601(6),
      timezone: reporting_timezone.tzinfo.name,
      pipeline_id: slice_param_for(:pipeline_id, validated_pipeline_id),
      inbox_id: slice_param_for(:inbox_id, validated_inbox_id) }
  end

  def slice_param_for(key, validated_id)
    return if params[key].blank?

    validated_id || UNMATCHED_FILTER_SENTINEL
  end

  def deals_scope
    scope = account.crm_deals
                   .joins(tenant_join_sql('INNER JOIN crm_pipelines', 'crm_pipelines', 'crm_deals.pipeline_id'))
                   .joins(tenant_join_sql('INNER JOIN crm_stages', 'crm_stages', 'crm_deals.stage_id'))
    return scope.where('1 = 0') if unmatched_deals_filter?

    scope = scope.where(pipeline_id: validated_pipeline_id) if validated_pipeline_id
    validated_inbox_id ? apply_inbox_scope(scope) : scope
  end

  def apply_inbox_scope(scope)
    conv_join = tenant_join_sql('INNER JOIN conversations filter_orig_conv', 'filter_orig_conv', 'crm_deals.originating_conversation_id')
    inbox_join = tenant_join_sql('INNER JOIN inboxes filter_orig_inbox', 'filter_orig_inbox', 'filter_orig_conv.inbox_id')
    scope.joins(conv_join).joins(inbox_join).where(filter_orig_conv: { inbox_id: validated_inbox_id })
  end

  def tenant_join_sql(join_clause, table_ref, foreign_key)
    sql = "#{join_clause} ON #{table_ref}.id = #{foreign_key} AND #{table_ref}.account_id = crm_deals.account_id AND #{table_ref}.account_id = ?"
    ActiveRecord::Base.sanitize_sql_array([sql, account.id])
  end

  def period_deals_scope = deals_scope.kept.where(created_at: since_time...until_time_exclusive)
  def active_deals_scope = deals_scope.kept
  def open_deals_scope = active_deals_scope.where(crm_stages: { outcome: 'open' })
  def closed_period_scope = deals_scope.kept.where(closed_at: since_time...until_time_exclusive)
  def monetary_scope(scope) = scope.where(currency: currency)

  def percentage(numerator, denominator)
    denominator.to_i.zero? ? 0.0 : ((numerator.to_f / denominator) * 100).round(1)
  end

  def summary_payload
    period_row = fetch_period_and_closed_summary_row
    open_row = fetch_open_summary_row
    build_open_summary_hash(open_row).merge(build_period_summary_hash(period_row))
  end

  def stage_distribution
    totals = stage_totals
    account.crm_pipelines.where(account_id: account.id).active.ordered.flat_map do |pipeline|
      pipeline.stages.where(account_id: account.id).active.ordered.map do |stage|
        build_stage_row(pipeline, stage, totals)
      end
    end
  end

  def stage_totals
    weighted_expr = "COALESCE(SUM(CASE WHEN crm_deals.currency = #{quoted_currency} " \
                    'THEN COALESCE(crm_deals.amount_minor, 0) * COALESCE(crm_deals.win_probability, 0) / 100.0 ELSE 0 END), 0)'
    rows = active_deals_scope.group(:stage_id).pluck(:stage_id, Arel.sql('COUNT(*)'), currency_amount_sum_sql, Arel.sql(weighted_expr))
    rows.each_with_object({ counts: {}, amounts: {}, weighted: {} }) do |(stage_id, count, amount, weighted), acc|
      acc[:counts][stage_id] = count.to_i
      acc[:amounts][stage_id] = amount.to_i
      acc[:weighted][stage_id] = weighted.to_d.to_i
    end
  end

  def build_stage_row(pipeline, stage, totals)
    { pipeline_id: pipeline.id, pipeline_name: pipeline.name, stage_id: stage.id, stage_name: stage.name,
      stage_color: stage.color, stage_position: stage.position, outcome: stage.outcome,
      deal_count: totals[:counts][stage.id].to_i, amount_minor: totals[:amounts][stage.id].to_i,
      weighted_amount_minor: totals[:weighted][stage.id].to_i }
  end

  def currency_amount_sum_sql = Arel.sql(currency_amount_sum_sql_string)
  def quoted_currency = ActiveRecord::Base.connection.quote(currency)

  def currency_amount_sum_sql_string
    "COALESCE(SUM(CASE WHEN crm_deals.currency = #{quoted_currency} THEN COALESCE(crm_deals.amount_minor, 0) ELSE 0 END), 0)"
  end

  def discipline_query
    @discipline_query ||= Crm::Reports::PipelineDisciplineQuery.new(
      account: account, open_deals_scope: open_deals_scope, currency: currency
    )
  end
end
