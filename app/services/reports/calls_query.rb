# frozen_string_literal: true

class Reports::CallsQuery
  MAX_LOGICAL_CALLS = 50_000
  MAX_CALL_ROWS = 100
  BOUNDARY_HANDOFF_PADDING = Telephony::CallSession::LogicalGrouping::LOGICAL_GROUP_WINDOW
  START_WINDOW_SQL = '(started_at >= :from AND started_at < :until) OR (started_at IS NULL AND created_at >= :from AND created_at < :until)'

  def self.in_start_window(scope, from_at, until_at)
    scope.where(START_WINDOW_SQL, from: from_at, until: until_at)
  end

  def self.answered_leg?(session)
    return false if Telephony::CallSession::UNANSWERED_TERMINAL_STATUSES.include?(session.canonical_status)

    session.answered_at.present?
  end

  def self.ordered_group_sessions(group)
    rep = group.fetch(:representative)
    others = group.fetch(:sessions).reject { |sess| sess.id == rep.id }.sort_by do |sess|
      [
        answered_leg?(sess) ? 0 : 1,
        Telephony::LogicalCallHistoryQuery::STATUS_PRIORITY.fetch(sess.canonical_status, 6),
        -(sess.last_event_at || sess.updated_at || sess.created_at).to_f,
        -sess.id
      ]
    end
    [rep, *others]
  end

  def self.attribution_sessions(group)
    ordered = ordered_group_sessions(group)
    return ordered unless answered_leg?(group.fetch(:representative))

    ordered.select { |sess| answered_leg?(sess) }
  end

  def self.resolved_group_agent(group, account_id:)
    first_account_attr(attribution_sessions(group), :agent_binding, :user, account_id) ||
      first_account_attr(ordered_group_sessions(group), :conversation, :assignee, account_id)
  end

  def self.resolved_group_user_id(group, account_id:)
    first_account_attr(attribution_sessions(group), :agent_binding, :user_id, account_id) ||
      first_account_attr(ordered_group_sessions(group), :conversation, :assignee_id, account_id)
  end

  def self.resolved_group_user_id_from_maps(group, binding_user_ids:, conversation_assignee_ids:)
    attribution_sessions(group).filter_map { |sess| binding_user_ids[sess.agent_binding_id] }.first ||
      ordered_group_sessions(group).filter_map { |sess| conversation_assignee_ids[sess.conversation_id] }.first
  end

  def self.first_account_attr(sessions, assoc, attr, account_id)
    sessions.filter_map do |sess|
      rec = sess.public_send(assoc)
      rec.public_send(attr) if rec&.account_id == account_id
    end.first
  end

  attr_reader :account, :params, :date_range, :inbox_id

  def initialize(account:, params: {})
    @account = account
    @params = normalize_params(params)
    @date_range = Reports::DateRange.new(account: account, params: @params)
    @inbox_id, @inbox_filter_present = resolve_inbox_id(@params[:inbox_id])
  end

  def perform
    loaded_groups, truncated = load_logical_call_groups
    groups = loaded_groups.first(MAX_LOGICAL_CALLS)
    row_groups = groups.first(MAX_CALL_ROWS)
    preload_row_associations(row_groups.map { |group| group.fetch(:representative) })

    {
      summary: summary_for(groups),
      daily: daily_breakdown(groups),
      rows: call_rows(row_groups),
      coverage: {
        complete: !truncated,
        sampled_calls: groups.length,
        max_logical_calls: MAX_LOGICAL_CALLS
      },
      diagnostics: diagnostics(period_groups: groups, truncated: truncated)
    }
  end

  def diagnostics(period_groups: nil, truncated: false)
    range_params = { from_date: date_range.from_date.iso8601, to_date: date_range.to_date.iso8601, inbox_id: params[:inbox_id] }
    range = Reports::EndToEnd::PeriodRange.new(account: account, params: range_params)
    Reports::EndToEnd::CallsDiagnosticsQuery.new(
      account: account, period_range: range,
      preloaded_period_groups: period_groups, preloaded_truncated: truncated
    ).perform
  end

  def meta
    date_range.meta
  end

  private

  def normalize_params(raw)
    (raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw.to_h).symbolize_keys
  end

  def resolve_inbox_id(raw)
    raise ArgumentError, 'inbox_id must be a scalar value' if raw.is_a?(Array) || raw.is_a?(Hash) || raw.is_a?(ActionController::Parameters)
    return [nil, false] if raw.nil? || raw.to_s.blank?
    raise ArgumentError, 'inbox_id must be a positive integer' unless raw.to_s.match?(/\A[1-9]\d*\z/)

    [account.inboxes.where(account_id: account.id, id: raw.to_i).pick(:id), true]
  end

  def inbox_filter_unmatched?
    @inbox_filter_present && @inbox_id.nil?
  end

  def load_logical_call_groups
    return [[], false] if inbox_filter_unmatched?

    scope = inbox_id ? account.telephony_call_sessions.where(inbox_id: inbox_id) : account.telephony_call_sessions
    win_from = date_range.from_at - BOUNDARY_HANDOFF_PADDING
    win_until = date_range.until_at + BOUNDARY_HANDOFF_PADDING
    candidates = self.class.in_start_window(scope, win_from, win_until)
    raw_groups = Telephony::LogicalCallHistoryQuery.new(
      relation: scope, candidate_relation: candidates,
      include_group_siblings: true, include_canonical_group_siblings: true,
      compact_select: true, candidate_window: [win_from, win_until], limit: MAX_LOGICAL_CALLS + 1
    ).call_with_groups
    in_period = raw_groups.select { |group| in_selected_period?(group) }
    [in_period, raw_groups.length > MAX_LOGICAL_CALLS || in_period.length > MAX_LOGICAL_CALLS]
  end

  def candidate_sessions(scope)
    self.class.in_start_window(scope, date_range.from_at - BOUNDARY_HANDOFF_PADDING, date_range.until_at + BOUNDARY_HANDOFF_PADDING)
  end

  def preload_row_associations(sessions)
    return if sessions.empty?

    ActiveRecord::Associations::Preloader.new(records: sessions, associations: %i[inbox contact conversation]).call
  end

  def summary_for(groups)
    answered = groups.select { |group| answered?(group.fetch(:representative)) }
    inbound_count = groups.count { |group| group.fetch(:representative).direction == 'inbound' }
    outbound_count = groups.count { |group| group.fetch(:representative).direction == 'outbound' }
    answer_rate_percent = groups.empty? ? 0.0 : ((answered.length.to_f / groups.length) * 100).round(1)
    {
      logical_call_count: groups.length, answered_count: answered.length, unanswered_count: groups.length - answered.length,
      inbound_count: inbound_count, outbound_count: outbound_count, answer_rate_percent: answer_rate_percent,
      average_answered_duration_seconds: average_duration(answered)
    }.merge(threshold_summary_for(answered))
  end

  def threshold_summary_for(answered)
    thresh = Reports::EndToEnd::PeriodRange::DEFAULT_CALL_THRESHOLD_SECONDS
    over_thresh = answered.count { |group| (duration_for(group.fetch(:representative)) || 0) >= thresh }
    { call_duration_threshold_seconds: thresh, calls_over_threshold_count: over_thresh }
  end

  def daily_breakdown(groups)
    grouped = groups.group_by { |group| local_date_for(group) }
    (date_range.from_date..date_range.to_date).map do |date|
      day_calls = grouped.fetch(date, [])
      answered = day_calls.count { |group| answered?(group.fetch(:representative)) }
      { date: date.iso8601, logical_call_count: day_calls.length, answered_count: answered, unanswered_count: day_calls.length - answered }
    end
  end

  def call_rows(groups)
    groups.first(MAX_CALL_ROWS).map { |group| build_call_row(group) }
  end

  def build_call_row(group)
    session = group.fetch(:representative)
    {
      id: session.id, started_at: group_started_at(group).iso8601, direction: session.direction, status: session.canonical_status,
      answered_at: session.answered_at&.iso8601, duration_seconds: duration_for(session),
      inbox_id: session.inbox_id, inbox_name: session.inbox&.name, provider: session.provider,
      contact_id: session.contact_id, contact_name: session.contact&.name,
      conversation_id: session.conversation_id, conversation_display_id: conversation_display_id_for(session),
      from_number: session.from_number, to_number: session.to_number
    }
  end

  def conversation_display_id_for(session)
    conv = session.conversation
    conv.display_id if conv && conv.account_id == account.id
  end

  def answered?(session) = session.answered_at.present?

  def duration_for(session)
    return session.duration_seconds if session.duration_seconds.present?
    return unless session.answered_at.present? && session.ended_at.present?

    [(session.ended_at - session.answered_at).round, 0].max
  end

  def average_duration(groups)
    durations = groups.filter_map { |group| duration_for(group.fetch(:representative)) }
    durations.empty? ? nil : (durations.sum.to_f / durations.length).round(1)
  end

  def in_selected_period?(group)
    started_at = group_started_at(group)
    started_at >= date_range.from_at && started_at < date_range.until_at
  end

  def local_date_for(group) = group_started_at(group).in_time_zone(date_range.timezone).to_date
  def group_started_at(group) = group.fetch(:sessions).filter_map { |session| session.started_at || session.created_at }.min
end
