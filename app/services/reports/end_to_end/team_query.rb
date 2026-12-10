# frozen_string_literal: true

class Reports::EndToEnd::TeamQuery
  CLOSED_OUTCOMES = %w[won lost].freeze
  MAX_LOGICAL_CALLS = Reports::CallsQuery::MAX_LOGICAL_CALLS
  BOUNDARY_PADDING = Telephony::CallSession::LogicalGrouping::LOGICAL_GROUP_WINDOW

  def initialize(account:, period_range:, preloaded_period_groups: nil, preloaded_appts: nil, preloaded_deals: nil)
    @account = account
    @range = period_range
    @preloaded_period_groups = preloaded_period_groups
    @preloaded_appts = preloaded_appts
    @preloaded_deals = preloaded_deals
  end

  def perform
    return empty_result if @range.inbox_filter_unmatched?

    calls = fetch_agent_calls
    appts = fetch_period_appts
    deals = @range.pipeline_filter_unmatched? ? [] : fetch_period_deals
    kaspis = fetch_period_kaspis(appts, deals)
    units = Reports::EndToEnd::RevenueLedger.commercial_units(appointments: appts, deals: deals, kaspi_payments: kaspis)
    agents = build_agent_rows(calls, appts, deals, units)
    { summary: build_summary(calls, appts, deals, kaspis), agents: agents, agent_detail: agents }
  end

  private

  def fetch_agent_calls
    groups = @preloaded_period_groups || load_logical_call_groups
    return [] if groups.empty?

    sessions = groups.flat_map { |grp| grp.fetch(:sessions) }
    binding_ids = pluck_user_map(Telephony::AgentBinding, sessions.filter_map(&:agent_binding_id).uniq, :user_id)
    conv_ids = pluck_user_map(Conversation, sessions.filter_map(&:conversation_id).uniq, :assignee_id)
    groups.map { |grp| format_agent_call(grp, binding_ids, conv_ids) }
  end

  def pluck_user_map(model, ids, col)
    ids.empty? ? {} : model.where(account_id: @account.id, id: ids).where.not(col => nil).pluck(:id, col).to_h
  end

  def load_logical_call_groups
    scope = @range.inbox_id ? @account.telephony_call_sessions.where(inbox_id: @range.inbox_id) : @account.telephony_call_sessions
    win_from = @range.from_at - BOUNDARY_PADDING
    win_until = @range.until_at + BOUNDARY_PADDING
    cands = Reports::CallsQuery.in_start_window(scope, win_from, win_until)
    Telephony::LogicalCallHistoryQuery.new(relation: scope, candidate_relation: cands, include_group_siblings: true,
                                           include_canonical_group_siblings: true, compact_select: true,
                                           candidate_window: [win_from, win_until], limit: MAX_LOGICAL_CALLS + 1)
                                      .call_with_groups.select { |grp| call_in_period?(grp) }.first(MAX_LOGICAL_CALLS)
  end

  def call_in_period?(grp)
    (ts = grp.fetch(:sessions).filter_map { |sess| sess.started_at || sess.created_at }.min).present? && ts >= @range.from_at && ts < @range.until_at
  end

  def format_agent_call(grp, binding_user_ids, conv_assignee_ids)
    rep = grp.fetch(:representative)
    user_id = Reports::CallsQuery.resolved_group_user_id_from_maps(
      grp, binding_user_ids: binding_user_ids, conversation_assignee_ids: conv_assignee_ids
    )
    { user_id: user_id, direction: rep.direction,
      answered: rep.answered_at.present?, duration_seconds: call_duration_seconds(rep) }
  end

  def call_duration_seconds(rep)
    return rep.duration_seconds.to_i if rep.duration_seconds.present?

    rep.answered_at && rep.ended_at ? [(rep.ended_at - rep.answered_at).round, 0].max : 0
  end

  def fetch_period_appts
    return @preloaded_appts if @preloaded_appts

    Reports::EndToEnd::RevenueLedger.fetch_appointments(
      account_id: @account.id, inbox_id: @range.inbox_id,
      where_sql: '(sa.created_at >= :from_at AND sa.created_at < :until_at) OR (sa.starts_at >= :from_at AND sa.starts_at < :until_at)',
      binds: { from_at: @range.from_at, until_at: @range.until_at }
    )
  end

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

  def fetch_period_kaspis(appts, deals)
    aids = appts.pluck(:id).presence || [-1]
    dids = deals.pluck(:id).presence || [-1]
    Reports::EndToEnd::RevenueLedger.fetch_kaspi_payments(
      account_id: @account.id, inbox_id: @range.inbox_id,
      where_sql: '(COALESCE(kp.paid_at, kp.created_at) >= :from_at AND COALESCE(kp.paid_at, kp.created_at) < :until_at) ' \
                 'OR kp.appointment_id IN (:aids) OR kp.crm_deal_id IN (:dids)',
      binds: { from_at: @range.from_at, until_at: @range.until_at, aids: aids, dids: dids }
    )
  end

  def build_summary(calls, appts, deals, kaspis)
    ledger = Reports::EndToEnd::RevenueLedger.summarize(appointments: appts, deals: deals, kaspi_payments: kaspis)
    summary_calls(calls).merge(summary_outcomes(appts, deals, ledger))
  end

  def summary_calls(calls)
    thresh = @range.call_duration_threshold_seconds
    {
      sla_compliance_percent: nil, previous_sla_compliance_percent: nil,
      overdue_count: 0, frt_minutes: nil, nrt_minutes: nil,
      call_duration_threshold_seconds: thresh, calls_total_count: calls.size,
      calls_over_threshold_count: calls.count { |call| target_call?(call) }
    }
  end

  def summary_outcomes(appts, deals, ledger)
    visits = appts.count { |appt| appt[:completed] }
    won = deals.count { |deal| deal[:outcome] == 'won' }
    closed = deals.count { |deal| CLOSED_OUTCOMES.include?(deal[:outcome]) }
    {
      bookings_count: appts.size, visits_count: visits, visit_rate_percent: pct(visits, appts.size),
      deals_count: deals.size, won_deals_count: won, win_rate_percent: pct(won, closed),
      revenue_kzt: ledger[:revenue_kzt], kaspi_paid_kzt: ledger[:kaspi_paid_kzt], lost_revenue_kzt: ledger[:lost_revenue_kzt]
    }
  end

  def build_agent_rows(calls, appts, deals, units)
    buckets = index_agent_records(calls, appts, deals, units)
    rows = @account.account_users.includes(:user).order(:user_id).filter_map do |au|
      format_agent_row(au, buckets) if au.user
    end
    rows.sort_by { |row| [-row[:revenue_kzt], -row[:calls_over_threshold_count], row[:name].to_s] }
  end

  def index_agent_records(calls, appts, deals, units)
    {
      calls: calls.group_by { |item| item[:user_id] },
      appts: appts.group_by { |item| item[:owner_id] || item[:created_by_id] },
      deals: deals.group_by { |item| item[:owner_id] || item[:creator_id] },
      ledgers: Reports::EndToEnd::TeamRevenueAllocator.allocate(units: units, appointments: appts, deals: deals)
    }
  end

  def empty_agent_ledger = { revenue_kzt: 0, kaspi_paid_kzt: 0, kaspi_paid_count: 0, lost_revenue_kzt: 0 }

  def target_call?(call) = call[:answered] && call[:duration_seconds] >= @range.call_duration_threshold_seconds

  def format_agent_row(account_user, buckets)
    uid = account_user.user_id
    u_calls = buckets[:calls].fetch(uid, [])
    u_appts = buckets[:appts].fetch(uid, [])
    u_deals = buckets[:deals].fetch(uid, [])
    ledger = buckets[:ledgers].fetch(uid, empty_agent_ledger)
    agent_identity(account_user)
      .merge(agent_call_metrics(u_calls))
      .merge(summary_outcomes(u_appts, u_deals, ledger))
      .merge(lost_deals_count: u_deals.count { |deal| deal[:outcome] == 'lost' }, detail: agent_detail(u_calls, u_appts, u_deals, ledger))
  end

  def agent_identity(account_user)
    user = account_user.user
    { id: user.id, user_id: user.id, name: user.name, email: user.email, role: account_user.role }
  end

  def agent_call_metrics(u_calls)
    {
      sla_compliance_percent: nil, overdue_count: 0,
      calls_total_count: u_calls.size, answered_calls_count: u_calls.count { |call| call[:answered] },
      calls_over_threshold_count: u_calls.count { |call| target_call?(call) },
      talk_time_seconds: u_calls.sum { |call| call[:duration_seconds] }
    }
  end

  def agent_detail(u_calls, u_appts, u_deals, ledger)
    over = u_calls.select { |call| target_call?(call) }
    {
      sla: { compliance_percent: nil, overdue_count: 0 },
      calls: call_detail_block(u_calls, over),
      clinic: {
        bookings_count: u_appts.size, visits_count: u_appts.count { |a| a[:completed] },
        no_show_count: u_appts.count { |a| a[:true_no_show] }
      },
      crm: {
        deals_count: u_deals.size, won_count: u_deals.count { |d| d[:outcome] == 'won' },
        lost_count: u_deals.count { |d| d[:outcome] == 'lost' }
      },
      payments: ledger.slice(:revenue_kzt, :kaspi_paid_kzt, :kaspi_paid_count, :lost_revenue_kzt)
    }
  end

  def call_detail_block(u_calls, over)
    {
      total_count: u_calls.size, over_threshold_count: over.size,
      inbound_over_threshold_count: over.count { |call| call[:direction] == 'inbound' },
      outbound_over_threshold_count: over.count { |call| call[:direction] == 'outbound' },
      talk_time_seconds: u_calls.sum { |call| call[:duration_seconds] }
    }
  end

  def empty_result = { summary: build_summary([], [], [], []), agents: [], agent_detail: [] }

  def pct(num, den) = Reports::EndToEnd::PeriodRange.percentage(num, den)
end
