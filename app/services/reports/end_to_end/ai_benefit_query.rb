# frozen_string_literal: true

class Reports::EndToEnd::AiBenefitQuery
  SAVED_MINUTES_PER_CONVERSATION = 4

  def initialize(account:, period_range:)
    @account = account
    @range = period_range
  end

  def perform
    return empty_result if @range.inbox_filter_unmatched?

    fetcher = Reports::EndToEnd::AiEventsFetcher.new(account: @account, period_range: @range)
    events = fetcher.events
    ai_conv_ids = events.pluck(:conversation_id).uniq
    comp_ids = events.select { |ev| ev[:event_type] == 'completion' }.pluck(:conversation_id).uniq
    auto_map = autonomous_resolutions(events, fetcher.human_replied_conversation_ids(comp_ids))
    appts, deals, kaspis = fetch_ai_commercial_records(ai_conv_ids)
    units = Reports::EndToEnd::RevenueLedger.commercial_units(appointments: appts, deals: deals, kaspi_payments: kaspis)
    {
      summary: build_summary(events, ai_conv_ids, appts, deals, kaspis, fetcher.all_resolved_count, auto_map),
      night_weekend: build_night_weekend(events, appts),
      daily_series: build_daily_series(events, appts, deals, kaspis, units: units, autonomous_map: auto_map),
      escalation_reasons: build_escalation_reasons(events)
    }
  end

  private

  def fetch_ai_commercial_records(ai_conv_ids)
    cids = ai_conv_ids.presence || [-1]
    appts = fetch_ai_appts(cids)
    deals = @range.pipeline_filter_unmatched? ? [] : fetch_ai_deals(cids, appts)
    [appts, deals, fetch_ai_kaspis(cids, appts, deals)]
  end

  def fetch_ai_appts(cids)
    where_sql = '(sa.created_at >= :from_at AND sa.created_at < :until_at) OR (sa.starts_at >= :from_at AND sa.starts_at < :until_at)'
    all = Reports::EndToEnd::RevenueLedger.fetch_appointments(
      account_id: @account.id, inbox_id: @range.inbox_id, where_sql: where_sql,
      binds: { from_at: @range.from_at, until_at: @range.until_at }
    )
    conv_set = cids.to_set
    all.select { |appt| (@range.assistant_id.nil? && appt[:ai_created]) || conv_set.include?(appt[:conversation_id]) }
  end

  def fetch_ai_deals(cids, appts)
    aids = appts.pluck(:id).to_set
    appt_dids = appts.filter_map { |appt| appt[:crm_deal_id] }.to_set
    conv_set = cids.to_set
    where_sql = '(d.created_at >= :from_at AND d.created_at < :until_at) OR ' \
                "(st.outcome IN ('won', 'lost') AND COALESCE(d.closed_at, d.updated_at) >= :from_at " \
                'AND COALESCE(d.closed_at, d.updated_at) < :until_at)'
    all = Reports::EndToEnd::RevenueLedger.fetch_deals(
      account_id: @account.id, inbox_id: @range.inbox_id, pipeline_id: @range.pipeline_id,
      where_sql: where_sql, binds: { from_at: @range.from_at, until_at: @range.until_at }
    )
    all.select do |d|
      (@range.assistant_id.nil? && d[:ai_attributed]) || conv_set.include?(d[:conversation_id]) ||
        aids.include?(d[:selected_appointment_id]) || appt_dids.include?(d[:id])
    end
  end

  def fetch_ai_kaspis(cids, appts, deals)
    return [] if appts.empty? && deals.empty? && cids == [-1]

    where_sql = 'kp.appointment_id IN (:aids) OR kp.crm_deal_id IN (:dids) OR ' \
                '(kp.conversation_id IN (:cids) AND COALESCE(kp.paid_at, kp.created_at) >= :from_at ' \
                'AND COALESCE(kp.paid_at, kp.created_at) < :until_at)'
    binds = {
      aids: appts.pluck(:id).presence || [-1], dids: deals.pluck(:id).presence || [-1],
      cids: cids, from_at: @range.from_at, until_at: @range.until_at
    }
    Reports::EndToEnd::RevenueLedger.fetch_kaspi_payments(account_id: @account.id, inbox_id: @range.inbox_id, where_sql: where_sql, binds: binds)
  end

  def autonomous_resolutions(events, human_conv_ids = Set.new)
    excluded = events.select { |ev| ev[:event_type] == 'handoff' }.to_set { |ev| ev[:conversation_id] } | human_conv_ids
    completions = events.select { |ev| ev[:event_type] == 'completion' && excluded.exclude?(ev[:conversation_id]) }
    completions.group_by { |ev| ev[:conversation_id] }.transform_values { |list| list.filter_map { |ev| ev[:event_at] }.min }
  end

  def build_summary(events, ai_conv_ids, appts, deals, kaspis, all_resolved_cnt, auto_map = nil) # rubocop:disable Metrics/ParameterLists
    auto_map ||= autonomous_resolutions(events)
    ledger = Reports::EndToEnd::RevenueLedger.summarize(appointments: appts, deals: deals, kaspi_payments: kaspis)
    summary_dialog_metrics(events, ai_conv_ids.size, all_resolved_cnt, auto_map.size).merge(summary_commercial_metrics(appts, deals, ledger))
  end

  def summary_dialog_metrics(events, conv_cnt, all_resolved_cnt, autonomous_cnt)
    comp_cnt = events.count { |ev| ev[:event_type] == 'completion' }
    handoffs = events.count { |ev| ev[:event_type] == 'handoff' }
    denom = (comp_cnt + handoffs).positive? ? (comp_cnt + handoffs) : conv_cnt
    saved_min = autonomous_cnt * SAVED_MINUTES_PER_CONVERSATION
    unique_stats = unique_outcome_conversation_stats(events, conv_cnt, autonomous_cnt)
    {
      ai_conversations_count: conv_cnt, ai_messages_count: events.count { |ev| ev[:event_type] == 'message' },
      ai_resolved_count: comp_cnt, ai_resolved_conversations_count: autonomous_cnt, ai_handoff_count: handoffs,
      ai_closed_percent: pct(comp_cnt, denom), ai_share_of_all_resolved_percent: pct(autonomous_cnt, all_resolved_cnt),
      minutes_per_conversation: SAVED_MINUTES_PER_CONVERSATION, saved_minutes: saved_min, saved_hours: (saved_min / 60.0).round(1)
    }.merge(unique_stats)
  end

  def unique_outcome_conversation_stats(events, conv_cnt, autonomous_cnt)
    handoff_convs = Set.new
    classified_convs = Set.new
    events.each do |ev|
      next unless ev[:event_type] == 'completion' || ev[:event_type] == 'handoff'

      classified_convs << ev[:conversation_id]
      handoff_convs << ev[:conversation_id] if ev[:event_type] == 'handoff'
    end
    {
      ai_handoff_conversations_count: [handoff_convs.size, conv_cnt].min,
      ai_classified_conversations_count: [classified_convs.size, conv_cnt].min,
      ai_autonomous_percent: pct(autonomous_cnt, conv_cnt)
    }
  end

  def summary_commercial_metrics(appts, deals, ledger)
    {
      ai_bookings_count: appts.size, ai_visits_count: appts.count { |appt| appt[:completed] },
      ai_deals_count: deals.size, ai_won_deals_count: deals.count { |deal| deal[:outcome] == 'won' },
      ai_bookings_revenue_kzt: ledger[:appointments_revenue_kzt], ai_deals_revenue_kzt: ledger[:deals_revenue_kzt],
      ai_kaspi_paid_kzt: ledger[:kaspi_paid_kzt], ai_revenue_kzt: ledger[:revenue_kzt], ai_lost_revenue_kzt: ledger[:lost_revenue_kzt]
    }
  end

  def build_night_weekend(events, appts)
    total_convs = events.pluck(:conversation_id).uniq.size
    after_ev = events.select { |ev| @range.night_or_weekend?(ev[:event_at]) }
    wknd_ev = events.select { |ev| @range.weekend?(ev[:event_at]) }
    after_convs = after_ev.pluck(:conversation_id).uniq.size
    {
      after_hours_conversations_count: after_convs, weekend_conversations_count: wknd_ev.pluck(:conversation_id).uniq.size,
      after_hours_messages_count: after_ev.count { |ev| ev[:event_type] == 'message' },
      after_hours_bookings_count: appts.count { |appt| @range.night_or_weekend?(appt[:created_at]) },
      after_hours_share_percent: pct(after_convs, total_convs)
    }
  end

  def build_daily_series(events, appts, deals, kaspis, units: nil, autonomous_map: nil) # rubocop:disable Metrics/ParameterLists
    units ||= Reports::EndToEnd::RevenueLedger.commercial_units(appointments: appts, deals: deals, kaspi_payments: kaspis)
    autonomous_map ||= autonomous_resolutions(events)
    buckets = index_by_day(events, appts, units, autonomous_map)
    (@range.from_date..@range.to_date).map { |date| format_daily_row(date, buckets) }
  end

  def index_by_day(events, appts, units, autonomous_map)
    {
      ev: events.group_by { |ev| local_date(ev[:event_at]) },
      ap: appts.group_by { |appt| appt_bucket_date(appt) },
      rev: revenue_by_day(units),
      auto: autonomous_map.values.each_with_object(Hash.new(0)) { |ts, h| h[clamped_period_date(ts)] += 1 }
    }
  end

  def appt_bucket_date(appt) = clamped_period_date(in_window?(appt[:starts_at]) ? appt[:starts_at] : (appt[:created_at] || appt[:starts_at]))

  def revenue_by_day(units)
    units.each_with_object(Hash.new(0)) do |unit, acc|
      unit[:revenue_tranches].each { |tranche| acc[clamped_period_date(tranche[:at])] += tranche[:amount_kzt] }
    end
  end

  def clamped_period_date(time) = (local_date(time) || @range.from_date).clamp(@range.from_date, @range.to_date)

  def format_daily_row(date, bkts)
    daily_event_metrics(date, bkts[:ev].fetch(date, []), bkts[:auto].fetch(date, 0))
      .merge(bookings_count: bkts[:ap].fetch(date, []).size, revenue_kzt: bkts[:rev].fetch(date, 0))
  end

  def daily_event_metrics(date, d_events, autonomous_cnt)
    convs = d_events.pluck(:conversation_id).uniq.size
    comp = d_events.count { |ev| ev[:event_type] == 'completion' }
    hand = d_events.count { |ev| ev[:event_type] == 'handoff' }
    saved_min = autonomous_cnt * SAVED_MINUTES_PER_CONVERSATION
    {
      date: date.iso8601, conversations_count: convs, messages_count: d_events.count { |ev| ev[:event_type] == 'message' },
      resolved_count: comp, autonomous_resolved_count: autonomous_cnt, handoff_count: hand,
      ai_closed_percent: pct(comp, (comp + hand).positive? ? (comp + hand) : convs),
      after_hours_conversations_count: d_events.select { |ev| @range.night_or_weekend?(ev[:event_at]) }.pluck(:conversation_id).uniq.size,
      saved_minutes: saved_min, saved_hours: (saved_min / 60.0).round(1)
    }
  end

  def build_escalation_reasons(events)
    handoffs = events.select { |ev| ev[:event_type] == 'handoff' }
    return [] if handoffs.empty?

    rows = handoffs.group_by { |ev| [ev[:reason_id], ev[:reason_label]] }.map do |(rid, label), list|
      { reason_id: rid, label: label, count: list.size, share_percent: pct(list.size, handoffs.size) }
    end
    rows.sort_by { |row| [-row[:count], row[:label].to_s] }
  end

  def in_window?(time) = time.present? && time >= @range.from_at && time < @range.until_at
  def local_date(time) = time&.in_time_zone(@range.timezone)&.to_date

  def empty_result
    { summary: build_summary([], [], [], [], [], 0, {}), night_weekend: build_night_weekend([], []),
      daily_series: build_daily_series([], [], [], [], units: [], autonomous_map: {}), escalation_reasons: [] }
  end

  def pct(num, den) = Reports::EndToEnd::PeriodRange.percentage(num, den)
end
