# frozen_string_literal: true

class Reports::EndToEnd::CrmDiagnosticsQuery
  CLOSED_OUTCOMES = %w[won lost].freeze

  def initialize(account:, period_range:, preloaded_deals: nil)
    @account = account
    @range = period_range
    @preloaded_deals = preloaded_deals
  end

  def perform
    return empty_result if @range.inbox_filter_unmatched? || @range.pipeline_filter_unmatched?

    deals = fetch_period_deals
    appts = fetch_linked_appointments(deals)
    kaspis = fetch_linked_kaspis(deals, appts)
    closed = deals.select { |deal| CLOSED_OUTCOMES.include?(deal[:outcome]) && in_window?(deal[:closed_at] || deal[:updated_at]) }
    {
      summary: build_summary(deals, closed, appts, kaspis),
      closing_reasons: build_closing_reasons(closed.select { |deal| deal[:outcome] == 'lost' }),
      stage_conversion_and_time: Reports::EndToEnd::CrmStageAnalyticsQuery.new(account: @account, period_range: @range).perform
    }
  end

  private

  def fetch_period_deals
    return @preloaded_deals if @preloaded_deals

    Reports::EndToEnd::RevenueLedger.fetch_deals(
      account_id: @account.id, inbox_id: @range.inbox_id, pipeline_id: @range.pipeline_id,
      where_sql: '(d.created_at >= :from_at AND d.created_at < :until_at) OR ' \
                 "(st.outcome IN ('won', 'lost') AND COALESCE(d.closed_at, d.updated_at) >= :from_at " \
                 'AND COALESCE(d.closed_at, d.updated_at) < :until_at)',
      binds: { from_at: @range.from_at, until_at: @range.until_at }
    )
  end

  def fetch_linked_appointments(deals)
    return [] if deals.empty?

    dids = deals.pluck(:id)
    aids = deals.filter_map { |deal| deal[:selected_appointment_id] }.uniq
    Reports::EndToEnd::RevenueLedger.fetch_appointments(
      account_id: @account.id, inbox_id: @range.inbox_id,
      where_sql: 'sa.crm_deal_id IN (:dids) OR sa.id IN (:aids)',
      binds: { dids: dids, aids: aids.presence || [-1] }
    )
  end

  def fetch_linked_kaspis(deals, appts)
    return [] if deals.empty?

    dids = deals.pluck(:id)
    aids = appts.pluck(:id).presence || [-1]
    conv_ids = deals.filter_map { |deal| deal[:conversation_id] }.uniq.presence || [-1]
    Reports::EndToEnd::RevenueLedger.fetch_kaspi_payments(
      account_id: @account.id, inbox_id: @range.inbox_id,
      where_sql: 'kp.crm_deal_id IN (:dids) OR kp.appointment_id IN (:aids) OR ' \
                 '(kp.conversation_id IN (:conv_ids) AND COALESCE(kp.paid_at, kp.created_at) >= :from_at ' \
                 'AND COALESCE(kp.paid_at, kp.created_at) < :until_at)',
      binds: { dids: dids, aids: aids, conv_ids: conv_ids, from_at: @range.from_at, until_at: @range.until_at }
    )
  end

  def build_summary(deals, closed, appts, kaspis)
    created = deals.select { |deal| in_window?(deal[:created_at]) }
    won = closed.select { |deal| deal[:outcome] == 'won' }
    lost = closed.select { |deal| deal[:outcome] == 'lost' }
    ledger = Reports::EndToEnd::RevenueLedger.summarize(appointments: appts, deals: closed, kaspi_payments: kaspis)
    summary_counts(created, closed, won, lost).merge(summary_financials(won, lost, closed, ledger))
  end

  def summary_counts(created, closed, won, lost)
    created_won_cnt = won.count { |deal| in_window?(deal[:created_at]) }
    {
      created_deals_count: created.size, open_deals_count: created.count { |deal| deal[:outcome] == 'open' },
      closed_deals_count: closed.size, won_deals_count: won.size, lost_deals_count: lost.size,
      win_rate_percent: pct(won.size, closed.size), lead_to_win_rate_percent: pct(created_won_cnt, created.size)
    }
  end

  def summary_financials(won, lost, closed, ledger)
    raw_won_minor = won.sum { |deal| deal[:amount_minor] }
    eff_won_kzt = ledger[:revenue_kzt]
    {
      won_revenue_kzt: eff_won_kzt, raw_won_deals_kzt: won.sum { |deal| deal[:amount_kzt] },
      kaspi_paid_kzt: ledger[:kaspi_paid_kzt], lost_revenue_kzt: ledger[:lost_revenue_kzt],
      average_check_kzt: won.empty? ? 0 : (eff_won_kzt.to_f / won.size).round(0).to_i,
      average_check_minor: won.empty? ? 0 : (raw_won_minor.to_f / won.size).round(0).to_i,
      average_cycle_days: avg_cycle_days(closed),
      won_average_cycle_days: avg_cycle_days(won), lost_average_cycle_days: avg_cycle_days(lost)
    }
  end

  def avg_cycle_days(deals)
    days = deals.filter_map do |deal|
      closed_at = deal[:closed_at] || deal[:updated_at]
      next unless closed_at && deal[:created_at] && closed_at >= deal[:created_at]

      (closed_at - deal[:created_at]) / 86_400.0
    end
    days.empty? ? nil : (days.sum / days.size).round(2)
  end

  def build_closing_reasons(lost_deals)
    return [] if lost_deals.empty?

    buckets = Hash.new { |hash, key| hash[key] = { count: 0, lost_kzt: 0 } }
    lost_deals.each do |deal|
      (deal[:closing_reasons].presence || ['unspecified']).uniq.each do |reason|
        buckets[reason][:count] += 1
        buckets[reason][:lost_kzt] += deal[:amount_kzt]
      end
    end
    format_reason_rows(buckets, lost_deals.size)
  end

  def format_reason_rows(buckets, total_lost)
    rows = buckets.map do |reason, stats|
      { reason: reason, deals_count: stats[:count], share_percent: pct(stats[:count], total_lost), lost_revenue_kzt: stats[:lost_kzt] }
    end
    rows.sort_by { |row| [-row[:deals_count], -row[:lost_revenue_kzt], row[:reason].to_s] }
  end

  def in_window?(time) = time.present? && time >= @range.from_at && time < @range.until_at
  def empty_result = { summary: build_summary([], [], [], []), closing_reasons: [], stage_conversion_and_time: [] }
  def pct(num, den) = Reports::EndToEnd::PeriodRange.percentage(num, den)
end
