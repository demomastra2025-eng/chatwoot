# frozen_string_literal: true

class Reports::EndToEnd::CallsDiagnosticsQuery
  MAX_LOGICAL_CALLS = 50_000
  MAX_CALL_ROWS = 100
  CALLBACK_WINDOW = 24.hours
  BOUNDARY_PADDING = Telephony::CallSession::LogicalGrouping::LOGICAL_GROUP_WINDOW

  def initialize(account:, period_range:, preloaded_period_groups: nil, preloaded_truncated: false)
    @account = account
    @range = period_range
    @preloaded_period_groups = preloaded_period_groups
    @preloaded_truncated = preloaded_truncated
  end

  def perform
    return empty_result if @range.inbox_filter_unmatched?

    period_groups, outbound_pool, truncated = load_call_groups
    callbacks = match_callbacks(period_groups, outbound_pool)
    preload_associations(period_groups.first(MAX_CALL_ROWS))
    { summary: build_summary(period_groups, callbacks, truncated: truncated), hourly_profile: build_hourly_profile(period_groups),
      call_log: build_call_log(period_groups.first(MAX_CALL_ROWS), callbacks), truncated: truncated }
  end

  private

  def load_call_groups
    scope = base_scope
    period_groups, truncated = resolve_period_groups(scope)
    [period_groups, load_outbound_lookahead(scope, period_groups, truncated: truncated), truncated]
  end

  def resolve_period_groups(scope)
    return [@preloaded_period_groups, @preloaded_truncated] if @preloaded_period_groups

    period_raw = fetch_logical_groups(scope, @range.from_at - BOUNDARY_PADDING, @range.until_at + BOUNDARY_PADDING, limit: MAX_LOGICAL_CALLS + 1)
    in_period_all = period_raw.select { |grp| in_period?(grp) }
    [in_period_all.first(MAX_LOGICAL_CALLS), period_raw.length > MAX_LOGICAL_CALLS || in_period_all.length > MAX_LOGICAL_CALLS]
  end

  def load_outbound_lookahead(scope, period_groups, truncated: false)
    return [] if period_groups.none? { |grp| missed_inbound?(grp) }

    outbound_scope = scope.where(direction: 'outbound')
    return fetch_outbound_window(outbound_scope, @range.from_at) if truncated

    raw_tail = fetch_outbound_raw(outbound_scope, @range.until_at)
    in_period = period_groups.select { |g| g[:representative].direction == 'outbound' }
    return fetch_outbound_window(outbound_scope, @range.from_at) if (raw_tail.size + in_period.size) >= MAX_LOGICAL_CALLS

    (filter_outbound(raw_tail, @range.until_at) + in_period).uniq { |g| g[:representative].id }
  end

  def fetch_outbound_raw(outbound_scope, start_at)
    fetch_logical_groups(outbound_scope, start_at - BOUNDARY_PADDING, @range.until_at + CALLBACK_WINDOW + BOUNDARY_PADDING, limit: MAX_LOGICAL_CALLS)
  end

  def fetch_outbound_window(outbound_scope, start_at) = filter_outbound(fetch_outbound_raw(outbound_scope, start_at), start_at)

  def filter_outbound(groups, start_at) = groups.select { |g| outbound_in_window?(g, start_at) }

  def fetch_logical_groups(scope, win_from, win_until, limit:)
    cands = Reports::CallsQuery.in_start_window(scope, win_from, win_until)
    Telephony::LogicalCallHistoryQuery.new(relation: scope, candidate_relation: cands, include_group_siblings: true,
                                           include_canonical_group_siblings: true, compact_select: true,
                                           candidate_window: [win_from, win_until], limit: limit).call_with_groups
  end

  def base_scope = @range.inbox_id ? @account.telephony_call_sessions.where(inbox_id: @range.inbox_id) : @account.telephony_call_sessions

  def in_period?(grp) = (ts = started_at_for(grp)).present? && ts >= @range.from_at && ts < @range.until_at

  def outbound_in_window?(grp, from_at)
    grp[:representative].direction == 'outbound' && (ts = started_at_for(grp)).present? && ts >= from_at && ts <= (@range.until_at + CALLBACK_WINDOW)
  end

  def match_callbacks(period_groups, outbound_pool)
    index = build_outbound_index(outbound_pool)
    period_groups.select { |grp| missed_inbound?(grp) }.each_with_object({}) do |grp, acc|
      rep = grp.fetch(:representative)
      match = earliest_callback_for(rep, started_at_for(grp), index)
      acc[rep.id] = match if match
    end
  end

  def build_outbound_index(outbound_pool)
    index = %i[contact conv phone].index_with { Hash.new { |h, k| h[k] = [] } }
    outbound_pool.map { |grp| outbound_entry(grp) }
                 .sort_by { |item| [item[:started_at], item[:id]] }
                 .each_with_index { |out, seq| index_outbound_entry(index, out, seq) }
    index
  end

  def index_outbound_entry(index, out, seq)
    out[:seq] = seq
    index[:contact][out[:contact_id]] << out if out[:contact_id]
    index[:conv][out[:conversation_id]] << out if out[:conversation_id]
    index[:phone][out[:phone]] << out if out[:phone].present?
  end

  def outbound_entry(grp)
    rep = grp.fetch(:representative)
    { id: rep.id, started_at: started_at_for(grp), answered: rep.answered_at.present?,
      contact_id: rep.contact_id, conversation_id: rep.conversation_id, phone: normalize_phone(rep.to_number) }
  end

  def earliest_callback_for(missed_rep, missed_at, index)
    phone = normalize_phone(missed_rep.from_number)
    candidates = [(first_in_window(index[:contact][missed_rep.contact_id], missed_at) if missed_rep.contact_id),
                  (first_in_window(index[:conv][missed_rep.conversation_id], missed_at) if missed_rep.conversation_id),
                  (first_in_window(index[:phone][phone], missed_at) if phone.present?)].compact
    candidates.min_by { |cand| [cand[:started_at], cand[:seq]] }
  end

  def first_in_window(bucket, missed_at)
    return if bucket.empty?

    cand = bucket.bsearch { |out| out[:started_at] > missed_at }
    cand if cand && cand[:started_at] <= (missed_at + CALLBACK_WINDOW)
  end

  def build_summary(groups, callbacks, truncated: false)
    answered = groups.select { |grp| grp.fetch(:representative).answered_at.present? }
    missed = groups.select { |grp| missed_inbound?(grp) }
    biz_missed, after_missed = missed.partition { |grp| @range.business_hours?(started_at_for(grp)) }
    cb_biz = biz_missed.count { |grp| callbacks.key?(grp.fetch(:representative).id) }
    cb_after = after_missed.count { |grp| callbacks.key?(grp.fetch(:representative).id) }
    summary_counts(groups, answered, missed, biz_missed, after_missed, cb_biz, cb_after, truncated)
  end

  def summary_counts(groups, answered, missed, biz_missed, after_missed, cb_biz, cb_after, truncated) # rubocop:disable Metrics/ParameterLists
    cb_total = cb_biz + cb_after
    {
      logical_call_count: groups.size,
      inbound_count: count_direction(groups, 'inbound'),
      outbound_count: count_direction(groups, 'outbound'),
      answered_count: answered.size, unanswered_count: groups.size - answered.size,
      answer_rate_percent: pct(answered.size, groups.size), missed_calls_count: missed.size,
      business_hours_missed_count: biz_missed.size, after_hours_missed_count: after_missed.size,
      callback_within_24h_count: cb_total, callback_within_24h_percent: pct(cb_total, missed.size),
      business_hours_callback_percent: pct(cb_biz, biz_missed.size),
      after_hours_callback_percent: pct(cb_after, after_missed.size),
      average_answered_duration_seconds: avg_duration(answered), truncated: truncated
    }.merge(threshold_summary_counts(answered))
  end

  def count_direction(groups, dir) = groups.count { |grp| grp.fetch(:representative).direction == dir }

  def threshold_summary_counts(answered)
    thresh = @range.call_duration_threshold_seconds
    { call_duration_threshold_seconds: thresh,
      calls_over_threshold_count: answered.count { |grp| (duration_for(grp.fetch(:representative)) || 0) >= thresh } }
  end

  def build_hourly_profile(groups)
    by_hr = groups.group_by { |grp| started_at_for(grp).in_time_zone(@range.timezone).hour }
    (0..23).map { |hr| format_hour_row(hr, by_hr.fetch(hr, [])) }
  end

  def format_hour_row(hour, h_groups)
    ans = h_groups.count { |grp| grp.fetch(:representative).answered_at.present? }
    inb = h_groups.count { |grp| grp.fetch(:representative).direction == 'inbound' }
    { hour: hour, total_calls: h_groups.size, inbound_count: inb, outbound_count: h_groups.size - inb,
      answered_count: ans, missed_count: h_groups.count { |grp| missed_inbound?(grp) }, answer_rate_percent: pct(ans, h_groups.size) }
  end

  def build_call_log(row_groups, callbacks) = row_groups.map { |grp| call_log_entry(grp, callbacks) }

  def call_log_entry(grp, callbacks)
    rep = grp[:representative]
    call_log_timing_fields(rep, started_at_for(grp), callbacks[rep.id]).merge(call_log_entity_fields(grp))
  end

  def call_log_timing_fields(rep, started_at, cb_match)
    missed = rep.direction == 'inbound' && rep.answered_at.blank?
    { id: rep.id, started_at: started_at.iso8601, direction: rep.direction, status: rep.canonical_status,
      answered: rep.answered_at.present?, answered_at: rep.answered_at&.iso8601,
      duration_seconds: duration_for(rep), business_hours: @range.business_hours?(started_at),
      missed: missed, callback_within_24h: missed ? cb_match.present? : nil, callback_at: cb_match&.dig(:started_at)&.iso8601 }
  end

  def call_log_entity_fields(grp)
    rep = grp.fetch(:representative)
    agent_user = group_agent(grp)
    conv = same_account_record(rep.conversation)
    { agent_user_id: agent_user&.id, agent_name: agent_user&.name, inbox_id: rep.inbox_id,
      inbox_name: same_account_record(rep.inbox)&.name, contact_id: rep.contact_id,
      contact_name: same_account_record(rep.contact)&.name, conversation_id: rep.conversation_id,
      conversation_display_id: conv&.display_id, from_number: rep.from_number, to_number: rep.to_number, provider: rep.provider }
  end

  def group_agent(grp) = Reports::CallsQuery.resolved_group_agent(grp, account_id: @account.id)

  def same_account_record(record) = record&.account_id == @account.id ? record : nil

  def preload_associations(row_groups)
    return if row_groups.empty?

    ActiveRecord::Associations::Preloader.new(records: row_groups.pluck(:representative), associations: %i[inbox contact]).call
    sessions = row_groups.flat_map { |g| g[:sessions] }
    ActiveRecord::Associations::Preloader.new(records: sessions, associations: [{ agent_binding: :user }, { conversation: :assignee }]).call
  end

  def missed_inbound?(grp) = (rep = grp.fetch(:representative)).direction == 'inbound' && rep.answered_at.blank?

  def started_at_for(grp) = grp.fetch(:sessions).filter_map { |sess| sess.started_at || sess.created_at }.min

  def duration_for(rep) = rep.duration_seconds || (rep.answered_at && rep.ended_at ? [(rep.ended_at - rep.answered_at).round, 0].max : nil)

  def avg_duration(groups) = ((vals = groups.filter_map { |g| duration_for(g[:representative]) }).empty? ? nil : (vals.sum.to_f / vals.size).round(1))

  def normalize_phone(raw) = ((digits = raw.to_s.gsub(/\D/, '')).length >= 7 ? digits.last(10) : digits.presence)

  def empty_result = { summary: build_summary([], {}, truncated: false), hourly_profile: build_hourly_profile([]), call_log: [], truncated: false }
  def pct(num, den) = Reports::EndToEnd::PeriodRange.percentage(num, den)
end
