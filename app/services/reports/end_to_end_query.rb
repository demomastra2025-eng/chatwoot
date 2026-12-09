# frozen_string_literal: true

class Reports::EndToEndQuery
  attr_reader :account, :params, :period_range

  def initialize(account:, params: {}, now: Time.current)
    @account = account
    @params = params
    @now = now
    @period_range = Reports::EndToEnd::PeriodRange.new(account: account, params: params, now: now)
  end

  def perform
    @perform ||= begin
      sections = build_sections
      { meta: meta, summary: build_executive_summary(sections) }.merge(sections)
    end
  end

  def meta
    period_range.meta
  end

  def to_csv(section: nil)
    Reports::EndToEnd::CsvExporter.new(perform, section: section).perform
  end

  def with_sales_comparison(previous_from_date:, previous_to_date:)
    return perform if previous_from_date.nil? && previous_to_date.nil?
    raise ArgumentError, 'Both previous report dates are required' if previous_from_date.blank? || previous_to_date.blank?

    previous_params = params.merge(from_date: previous_from_date, to_date: previous_to_date)
    previous = self.class.new(account: account, params: previous_params)
    perform.merge(comparison: previous.sales_comparison)
  end

  def sales_comparison
    summary = source_attribution.fetch(:summary).slice(:leads_count, :booked_leads_count, :visited_leads_count, :won_leads_count)
    { summary: summary, clinic_breakdown: { attendance: clinic_breakdown_query.attendance } }
  end

  private

  def build_sections
    {
      source_attribution: source_attribution,
      clinic_breakdown: clinic_breakdown_query.perform,
      crm_diagnostics: Reports::EndToEnd::CrmDiagnosticsQuery.new(account: account, period_range: period_range).perform,
      team_end_to_end: Reports::EndToEnd::TeamQuery.new(account: account, period_range: period_range).perform,
      calls_diagnostics: Reports::EndToEnd::CallsDiagnosticsQuery.new(account: account, period_range: period_range).perform,
      ai_benefit: Reports::EndToEnd::AiBenefitQuery.new(account: account, period_range: period_range).perform
    }
  end

  def source_attribution
    Reports::EndToEnd::SourceAttributionQuery.new(account: account, period_range: period_range, now: @now).perform
  end

  def clinic_breakdown_query
    Reports::EndToEnd::ClinicBreakdownQuery.new(account: account, period_range: period_range)
  end

  def build_executive_summary(sections)
    ledger = compute_period_revenue_ledger
    src = sections.dig(:source_attribution, :summary)
    clinic = sections.dig(:clinic_breakdown, :attendance)
    crm = sections.dig(:crm_diagnostics, :summary)
    team = sections.dig(:team_end_to_end, :summary)
    calls = sections.dig(:calls_diagnostics, :summary)
    ai_sum = sections.dig(:ai_benefit, :summary)
    merge_executive_kpis(ledger, src, clinic, crm, team, calls, ai_sum)
  end

  def merge_executive_kpis(ledger, src, clinic, crm, team, calls, ai_sum) # rubocop:disable Metrics/ParameterLists
    {
      leads_count: src[:leads_count], booked_leads_count: src[:booked_leads_count],
      visited_leads_count: src[:visited_leads_count], dealt_leads_count: src[:dealt_leads_count],
      won_leads_count: src[:won_leads_count], bookings_count: clinic[:total_appointments],
      visits_count: clinic[:completed_count], attendance_rate_percent: clinic[:attendance_rate_percent],
      net_attendance_rate_percent: clinic[:net_attendance_rate_percent],
      deals_created_count: crm[:created_deals_count], won_deals_count: crm[:won_deals_count],
      lost_deals_count: crm[:lost_deals_count], win_rate_percent: crm[:win_rate_percent],
      average_check_kzt: crm[:average_check_kzt].positive? ? crm[:average_check_kzt] : clinic[:average_visit_check_kzt],
      sla_compliance_percent: team[:sla_compliance_percent], sla_overdue_count: team[:overdue_count],
      missed_calls_count: calls[:missed_calls_count], callback_within_24h_percent: calls[:callback_within_24h_percent],
      ai_closed_percent: ai_sum[:ai_closed_percent], ai_saved_hours: ai_sum[:saved_hours], ai_revenue_kzt: ai_sum[:ai_revenue_kzt]
    }.merge(ledger)
  end

  def compute_period_revenue_ledger
    return Reports::EndToEnd::RevenueLedger.summarize if period_range.inbox_filter_unmatched?

    appts = fetch_executive_appts
    deals = period_range.pipeline_filter_unmatched? ? [] : fetch_executive_deals
    kaspis = fetch_executive_kaspis(appts, deals)
    Reports::EndToEnd::RevenueLedger.summarize(appointments: appts, deals: deals, kaspi_payments: kaspis)
  end

  def fetch_executive_appts
    Reports::EndToEnd::RevenueLedger.fetch_appointments(
      account_id: account.id, inbox_id: period_range.inbox_id,
      where_sql: 'sa.starts_at >= :from_at AND sa.starts_at < :until_at',
      binds: { from_at: period_range.from_at, until_at: period_range.until_at }
    )
  end

  def fetch_executive_deals
    Reports::EndToEnd::RevenueLedger.fetch_deals(
      account_id: account.id, inbox_id: period_range.inbox_id, pipeline_id: period_range.pipeline_id,
      where_sql: "st.outcome IN ('won', 'lost') AND COALESCE(d.closed_at, d.updated_at) >= :from_at " \
                 'AND COALESCE(d.closed_at, d.updated_at) < :until_at',
      binds: { from_at: period_range.from_at, until_at: period_range.until_at }
    )
  end

  def fetch_executive_kaspis(appts, deals)
    aids = appts.pluck(:id).presence || [-1]
    dids = deals.pluck(:id).presence || [-1]
    Reports::EndToEnd::RevenueLedger.fetch_kaspi_payments(
      account_id: account.id, inbox_id: period_range.inbox_id,
      where_sql: '(COALESCE(kp.paid_at, kp.created_at) >= :from_at AND COALESCE(kp.paid_at, kp.created_at) < :until_at) ' \
                 'OR kp.appointment_id IN (:aids) OR kp.crm_deal_id IN (:dids)',
      binds: { from_at: period_range.from_at, until_at: period_range.until_at, aids: aids, dids: dids }
    )
  end
end
