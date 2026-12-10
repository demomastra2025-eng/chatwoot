# frozen_string_literal: true

class Reports::EndToEndQuery
  CLOSED_OUTCOMES = %w[won lost].freeze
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
    call_groups, calls_truncated = shared_period_call_groups
    {
      source_attribution: source_attribution,
      clinic_breakdown: clinic_breakdown_query(preloaded_appointments: shared_starts_appts).perform,
      crm_diagnostics: Reports::EndToEnd::CrmDiagnosticsQuery.new(
        account: account, period_range: period_range, preloaded_deals: shared_period_deals
      ).perform,
      team_end_to_end: Reports::EndToEnd::TeamQuery.new(
        account: account, period_range: period_range,
        preloaded_period_groups: call_groups, preloaded_appts: shared_period_appts, preloaded_deals: shared_period_deals
      ).perform,
      calls_diagnostics: Reports::EndToEnd::CallsDiagnosticsQuery.new(
        account: account, period_range: period_range,
        preloaded_period_groups: call_groups, preloaded_truncated: calls_truncated
      ).perform,
      ai_benefit: Reports::EndToEnd::AiBenefitQuery.new(account: account, period_range: period_range).perform
    }
  end

  def source_attribution
    Reports::EndToEnd::SourceAttributionQuery.new(account: account, period_range: period_range, now: @now).perform
  end

  def clinic_breakdown_query(preloaded_appointments: nil)
    Reports::EndToEnd::ClinicBreakdownQuery.new(
      account: account, period_range: period_range, preloaded_appointments: preloaded_appointments
    )
  end

  def shared_period_call_groups
    return @shared_period_call_groups if defined?(@shared_period_call_groups)
    return @shared_period_call_groups = [[], false] if period_range.inbox_filter_unmatched?

    limit = Reports::EndToEnd::CallsDiagnosticsQuery::MAX_LOGICAL_CALLS
    raw = fetch_raw_period_call_groups(limit)
    in_period = raw.select { |grp| call_group_in_period?(grp) }
    @shared_period_call_groups = [in_period.first(limit), raw.length > limit || in_period.length > limit]
  end

  def fetch_raw_period_call_groups(limit)
    scope = period_range.inbox_id ? account.telephony_call_sessions.where(inbox_id: period_range.inbox_id) : account.telephony_call_sessions
    padding = Telephony::CallSession::LogicalGrouping::LOGICAL_GROUP_WINDOW
    win = [period_range.from_at - padding, period_range.until_at + padding]
    Telephony::LogicalCallHistoryQuery.new(
      relation: scope, candidate_relation: Reports::CallsQuery.in_start_window(scope, *win),
      include_group_siblings: true, include_canonical_group_siblings: true,
      compact_select: true, candidate_window: win, limit: limit + 1
    ).call_with_groups
  end

  def call_group_in_period?(grp)
    ts = grp.fetch(:sessions).filter_map { |sess| sess.started_at || sess.created_at }.min
    ts.present? && ts >= period_range.from_at && ts < period_range.until_at
  end

  def shared_period_appts
    return @shared_period_appts if defined?(@shared_period_appts)
    return @shared_period_appts = [] if period_range.inbox_filter_unmatched?

    @shared_period_appts = Reports::EndToEnd::RevenueLedger.fetch_appointments(
      account_id: account.id, inbox_id: period_range.inbox_id,
      where_sql: '(sa.created_at >= :from_at AND sa.created_at < :until_at) OR (sa.starts_at >= :from_at AND sa.starts_at < :until_at)',
      binds: { from_at: period_range.from_at, until_at: period_range.until_at }
    )
  end

  def shared_starts_appts
    @shared_starts_appts ||= shared_period_appts.select do |appt|
      appt[:starts_at].present? && appt[:starts_at] >= period_range.from_at && appt[:starts_at] < period_range.until_at
    end
  end

  def shared_period_deals
    return @shared_period_deals if defined?(@shared_period_deals)
    return @shared_period_deals = [] if period_range.inbox_filter_unmatched? || period_range.pipeline_filter_unmatched?

    @shared_period_deals = Reports::EndToEnd::RevenueLedger.fetch_deals(
      account_id: account.id, inbox_id: period_range.inbox_id, pipeline_id: period_range.pipeline_id,
      where_sql: '(d.created_at >= :from_at AND d.created_at < :until_at) OR ' \
                 "(st.outcome IN ('won', 'lost') AND COALESCE(d.closed_at, d.updated_at) >= :from_at " \
                 'AND COALESCE(d.closed_at, d.updated_at) < :until_at)',
      binds: { from_at: period_range.from_at, until_at: period_range.until_at }
    )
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
    shared_starts_appts
  end

  def fetch_executive_deals
    shared_period_deals.select do |deal|
      CLOSED_OUTCOMES.include?(deal[:outcome]) &&
        (ts = deal[:closed_at] || deal[:updated_at]).present? &&
        ts >= period_range.from_at && ts < period_range.until_at
    end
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
