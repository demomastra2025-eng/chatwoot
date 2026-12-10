# frozen_string_literal: true

class Captain::Tools::Account::SearchCustomerHistoryService < Captain::Tools::Account::BaseAccountTool
  attr_accessor :runtime_context

  MONTH_NUMBERS = {
    'январ' => 1, 'jan' => 1, 'қаңтар' => 1, 'феврал' => 2, 'feb' => 2, 'ақпан' => 2,
    'март' => 3, 'мар' => 3, 'mar' => 3, 'наурыз' => 3, 'апрел' => 4, 'apr' => 4, 'сәуір' => 4,
    'май' => 5, 'мая' => 5, 'мае' => 5, 'may' => 5, 'мамыр' => 5, 'июн' => 6, 'jun' => 6, 'маусым' => 6,
    'июл' => 7, 'jul' => 7, 'шілде' => 7, 'август' => 8, 'aug' => 8, 'тамыз' => 8,
    'сентябр' => 9, 'sep' => 9, 'қыркүйек' => 9, 'октябр' => 10, 'oct' => 10, 'қазан' => 10,
    'ноябр' => 11, 'nov' => 11, 'қараша' => 11, 'декабр' => 12, 'dec' => 12, 'желтоқсан' => 12
  }.freeze

  def self.name
    'search_customer_history'
  end

  description 'Search older chats and voice calls of the current customer by keyword, date range, month, or channel'
  param :query, type: :string, desc: 'Optional keyword or phrase to search in messages and call summaries', required: false
  param :month, type: :string, desc: 'Optional month filter (YYYY-MM or month name, e.g. "2026-08", "август", "august")', required: false
  param :from_date, type: :string, desc: 'Optional start date (YYYY-MM-DD)', required: false
  param :to_date, type: :string, desc: 'Optional end date (YYYY-MM-DD)', required: false
  param :channel, type: :string, desc: 'Optional channel filter: all, call, whatsapp, instagram, telegram, web, sms, email', required: false
  param :include_broadcasts, type: :boolean, desc: 'Whether to include background marketing/system broadcasts (default true)', required: false
  param :contact_id, type: :number, desc: 'Contact ID (staff/Copilot only; customer agents are always locked to current contact)', required: false
  param :limit, type: :number, desc: 'Maximum number of matching snippets to return (default 10, max 20)', required: false

  def execute(query: nil, month: nil, from_date: nil, to_date: nil, channel: nil, include_broadcasts: true, contact_id: nil, limit: 10) # rubocop:disable Metrics/ParameterLists
    return forbidden_payload if unauthorized_actor?

    contact = resolve_scoped_contact(contact_id)
    return compact_payload(success: false, reason: 'not_found', items: []) if contact.blank?

    execute_for_contact(contact: contact, query: query, month: month, from_date: from_date, to_date: to_date,
                        channel: channel, include_broadcasts: include_broadcasts, limit: limit)
  rescue Captain::Tools::Agent::PatientScope::Denied
    Captain::Tools::Agent::PatientScope::FAILURE
  rescue ArgumentError => e
    tool_failure(e.message)
  end

  def active?
    return true if agent_scope?

    user_has_permission('conversation_manage') ||
      user_has_permission('conversation_unassigned_manage') ||
      user_has_permission('conversation_participating_manage')
  end

  private

  def resolve_scoped_contact(contact_id)
    if patient_scope
      patient_scope.require_contact_filter!(contact_id, tool: 'search_customer_history')
      contact = patient_scope.contacts.first
      return valid_conversation_link?(contact) ? contact : nil
    end

    return account.contacts.find_by(id: contact_id) if contact_id.present?

    contact = current_contact
    valid_conversation_link?(contact) ? contact : nil
  end

  def valid_conversation_link?(contact)
    return false if contact.blank? || contact.account_id != account.id
    return true if current_conversation.blank?

    Captain::Memory::CustomerProfileStore.valid_conversation_contact?(
      conversation: current_conversation, contact: contact, account: account
    )
  end

  def search_items(contact:, query:, from_time:, to_time:, channel:, include_broadcasts:, limit:, now:, time_zone:, # rubocop:disable Metrics/ParameterLists
                   as_of: nil, cutoff_message_id: nil)
    timeline = Captain::Memory::UnifiedTimeline.new(
      account: account, contact: contact, now: now, time_zone: time_zone,
      user: effective_scoped_user, as_of: as_of, cutoff_message_id: cutoff_message_id
    )
    timeline.search(
      query: query.to_s.strip.presence, from_time: from_time, to_time: to_time, channel: channel,
      include_broadcasts: cast_boolean(include_broadcasts, default: true), limit: limit.presence || 10
    )
  end

  def render_result(items:, query:, from_time:, to_time:, channel:)
    compact_payload(
      success: true, total_matches: items.size,
      filters: {
        query: query.to_s.strip.presence, from_date: from_time&.to_date&.iso8601,
        to_date: to_time&.to_date&.iso8601, channel: channel.to_s.strip.presence || 'all'
      }.compact,
      items: items.map { |item| serialize_item(item) }
    )
  end

  def serialize_item(item)
    {
      kind: item[:kind].to_s, timestamp: item[:timestamp], sent_at: item[:sent_at]&.utc&.iso8601,
      relative_age: item[:relative_age], channel: item[:channel], channel_badge: item[:channel_badge],
      role: item[:role], background_broadcast: item[:background_broadcast], expired: item[:expired], snippet: item[:text]
    }
  end

  def resolve_date_bounds(month:, from_date:, to_date:, now:, time_zone:)
    zone = Captain::PromptClock.zone_for(time_zone)
    return parse_month_range(month, now: now, zone: zone) if month.present?

    [parse_date_bound(from_date, zone: zone, edge: :start), parse_date_bound(to_date, zone: zone, edge: :end)]
  end

  def parse_month_range(raw_month, now:, zone:)
    value = raw_month.to_s.strip.downcase
    if (iso = value.match(/\A(\d{4})-(\d{1,2})\z/))
      build_month_bounds(iso[1].to_i, iso[2].to_i, zone)
    elsif (num = detect_month_number(value))
      local_now = now.in_time_zone(zone)
      build_month_bounds(num > local_now.month ? local_now.year - 1 : local_now.year, num, zone)
    else
      raise ArgumentError, "Invalid month filter: #{raw_month}"
    end
  end

  def detect_month_number(value)
    return value.to_i if value.match?(/\A(0?[1-9]|1[0-2])\z/)

    MONTH_NUMBERS.each { |prefix, num| return num if value.include?(prefix) }
    nil
  end

  def build_month_bounds(year, month_num, zone)
    start_date = Date.new(year, month_num, 1)
    [zone.local(start_date.year, start_date.month, 1).beginning_of_day,
     zone.local(start_date.year, start_date.month, start_date.end_of_month.day).end_of_day]
  rescue Date::Error
    raise ArgumentError, "Invalid month: #{year}-#{month_num}"
  end

  def parse_date_bound(raw, zone:, edge:)
    return if raw.blank?

    date = Date.iso8601(raw.to_s.strip)
    local = zone.local(date.year, date.month, date.day)
    edge == :start ? local.beginning_of_day : local.end_of_day
  rescue Date::Error
    raise ArgumentError, "Invalid date filter: #{raw}"
  end

  def unauthorized_actor?
    draft_mode? ? effective_operator_user.blank? : (!agent_scope? && @user.blank?)
  end

  def draft_mode?
    runtime_state_value(:source).to_s == 'reply_suggestion' || Captain::ReplySuggestion::RunControl.current&.request_id.present?
  end

  def effective_scoped_user
    return effective_operator_user if draft_mode?

    agent_scope? ? nil : @user
  end

  def effective_operator_user
    return @user if @user.is_a?(User)

    operator_id = runtime_state_value(:operator_user_id)
    @effective_operator_user ||= account.users.find_by(id: operator_id) if operator_id.present?
  end

  def runtime_state_value(key)
    ctx = Captain::Memory::MessageClassifier.safe_hash(runtime_context)
    Captain::Memory::MessageClassifier.safe_hash(ctx[:state])[key].presence || ctx[key]
  end

  def forbidden_payload
    compact_payload(success: false, reason: 'forbidden', items: [])
  end

  def execute_for_contact(contact:, query:, month:, from_date:, to_date:, channel:, include_broadcasts:, limit:) # rubocop:disable Metrics/ParameterLists
    cutoff = active_draft_cutoff
    return render_result(items: [], query: query, from_time: nil, to_time: nil, channel: channel) if cutoff&.dig(:empty)

    now = Time.current
    time_zone = resolved_time_zone
    from_time, to_time = resolve_date_bounds(month: month, from_date: from_date, to_date: to_date, now: now, time_zone: time_zone)
    items = search_items(contact: contact, query: query, from_time: from_time, to_time: to_time,
                         channel: channel, include_broadcasts: include_broadcasts, limit: limit,
                         now: now, time_zone: time_zone, as_of: cutoff&.dig(:anchor_time),
                         cutoff_message_id: cutoff&.dig(:anchor_id))
    render_result(items: items, query: query, from_time: from_time, to_time: to_time, channel: channel)
  end

  def active_draft_cutoff
    request_id = runtime_state_value(:reply_suggestion_request_id).presence || Captain::ReplySuggestion::RunControl.current&.request_id
    Captain::ReplySuggestion::HistoryBuilder.cutoff_for(current_conversation, request_id: request_id) if request_id.present?
  end

  def resolved_time_zone
    current_conversation&.inbox&.timezone.presence || account.try(:reporting_timezone)
  end
end
