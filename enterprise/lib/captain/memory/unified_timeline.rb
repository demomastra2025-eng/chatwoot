# frozen_string_literal: true

class Captain::Memory::UnifiedTimeline
  DEFAULT_LOOKBACK = 14.days
  DEFAULT_LIMIT = 15
  MAX_SEARCH_LIMIT = 20
  BATCH_MULTIPLIER = 4
  MIN_BATCH_SIZE = 25
  MAX_BATCH_SIZE = 100
  MAX_SCAN_BATCHES = 10
  NOT_SOFT_DELETED_SQL = Captain::Memory::TimelineScopes::NOT_SOFT_DELETED_SQL

  def initialize(account:, contact:, now: Time.current, time_zone: nil, user: nil, as_of: nil, cutoff_message_id: nil) # rubocop:disable Metrics/ParameterLists
    @account = account
    @contact = contact
    @now = now
    @as_of = as_of
    @time_zone = time_zone
    @scopes = Captain::Memory::TimelineScopes.new(
      account: account, contact: contact, user: user, as_of: as_of, cutoff_message_id: cutoff_message_id
    )
  end

  def recent_items(lookback: DEFAULT_LOOKBACK, limit: DEFAULT_LIMIT, exclude_conversation_id: nil)
    return [] if @account.blank? || @contact.blank?

    since = (@as_of || @now) - lookback
    items = recent_messages(since: since, limit: limit, exclude_conversation_id: exclude_conversation_id) +
            recent_calls(since: since, limit: [limit, 6].min)
    sort_items_chronologically(items).last(limit)
  end

  def search(**options)
    return [] if @account.blank? || @contact.blank?

    filters = normalized_search_filters(options)
    items = search_messages(filters) + search_calls(filters)
    sort_items_chronologically(items).reverse.first(filters[:limit])
  end

  def deep_archive_exists?(cutoff:)
    return false if @account.blank? || @contact.blank?

    @scopes.messages_scope.exists?(['messages.created_at < ?', cutoff]) ||
      @scopes.telephony_calls_scope.exists?(['COALESCE(telephony_call_sessions.started_at, telephony_call_sessions.created_at) < ?', cutoff]) ||
      @scopes.legacy_calls_scope.exists?(['COALESCE(calls.started_at, calls.created_at) < ?', cutoff])
  end

  private

  def recent_messages(since:, limit:, exclude_conversation_id:)
    scope = @scopes.messages_scope.where('messages.created_at >= ?', since)
    scope = scope.where.not(conversation_id: exclude_conversation_id) if exclude_conversation_id.present?
    collect_messages_in_batches(scope.reorder(created_at: :desc, id: :desc), limit) { |msg| serialize_message(msg) }
  end

  def recent_calls(since:, limit:)
    telephony = collect_valid_calls(ordered_call_scope(@scopes.telephony_calls_scope, 'telephony_call_sessions', since: since),
                                    table: 'telephony_call_sessions', limit: limit)
    legacy = collect_valid_calls(ordered_call_scope(@scopes.legacy_calls_scope, 'calls', since: since),
                                 table: 'calls', limit: limit)
    sort_items_chronologically(telephony + legacy).last(limit)
  end

  def ordered_call_scope(scope, table, since: nil)
    expr = "COALESCE(#{table}.started_at, #{table}.created_at)"
    scope = scope.where("#{expr} >= ?", since) if since.present?
    scope.reorder(Arel.sql("#{expr} DESC"), id: :desc)
  end

  def normalized_search_filters(options)
    {
      query: options[:query].to_s.strip.presence, from_time: options[:from_time], to_time: options[:to_time],
      channel_filter: normalize_channel_filter(options[:channel]), include_broadcasts: options.fetch(:include_broadcasts, true),
      limit: (options[:limit] || 10).to_i.clamp(1, MAX_SEARCH_LIMIT)
    }
  end

  def search_messages(filters)
    return [] if filters[:channel_filter] == 'звонок'

    scope = filtered_message_scope(@scopes.messages_scope(channel_filter: filters[:channel_filter]), filters)
            .reorder(created_at: :desc, id: :desc)
    collect_messages_in_batches(scope, filters[:limit]) { |msg| serialize_message(msg).then { |it| it if matching_message_item?(it, filters) } }
  end

  def filtered_message_scope(scope, filters)
    scope = apply_time_bounds(scope, 'messages.created_at', filters[:from_time], filters[:to_time])
    return scope if filters[:query].blank?

    pattern = "%#{ActiveRecord::Base.sanitize_sql_like(filters[:query])}%"
    scope.where('messages.content ILIKE :q OR messages.processed_message_content ILIKE :q', q: pattern)
  end

  def matching_message_item?(item, filters)
    return false if item.blank? || (!filters[:include_broadcasts] && item[:background_broadcast])

    filters[:channel_filter].blank? || item[:channel].downcase == filters[:channel_filter]
  end

  def search_calls(filters)
    return [] if filters[:channel_filter].present? && filters[:channel_filter] != 'звонок'

    telephony_scope = filtered_call_scope(@scopes.telephony_calls_scope, 'telephony_call_sessions', 'summary', 'metadata', filters)
    legacy_scope = filtered_call_scope(@scopes.legacy_calls_scope, 'calls', 'transcript', 'meta', filters)
    items = search_call_source(ordered_call_scope(telephony_scope, 'telephony_call_sessions'), table: 'telephony_call_sessions', filters: filters) +
            search_call_source(ordered_call_scope(legacy_scope, 'calls'), table: 'calls', filters: filters)
    sort_items_chronologically(items).reverse.first(filters[:limit])
  end

  def filtered_call_scope(scope, table, text_col, json_col, filters)
    scope = apply_time_bounds(scope, "COALESCE(#{table}.started_at, #{table}.created_at)", filters[:from_time], filters[:to_time])
    return scope if filters[:query].blank?

    pattern = "%#{ActiveRecord::Base.sanitize_sql_like(filters[:query])}%"
    scope.where("COALESCE(#{table}.#{text_col}, '') ILIKE :q OR COALESCE(#{table}.#{json_col}::text, '') ILIKE :q", q: pattern)
  end

  def search_call_source(scope, table:, filters:)
    needle = filters[:query]&.downcase
    collect_calls_in_batches(scope, table: table, limit: filters[:limit]) do |call|
      matched_call_item(call, needle: needle, highlight: filters[:query])
    end
  end

  def matched_call_item(call, needle:, highlight:)
    return unless @scopes.valid_call_record?(call)

    searchable = Captain::Memory::MessageClassifier.call_searchable_text(call)
    return if searchable.blank? || (needle.present? && searchable.downcase.exclude?(needle))

    serialize_call(call, highlight: highlight)
  end

  def collect_valid_calls(scope, table:, limit:)
    collect_calls_in_batches(scope, table: table, limit: limit) { |call| serialize_call(call) if @scopes.valid_call_record?(call) }
  end

  def collect_messages_in_batches(scope, limit, &)
    @scopes.collect_keyset_batches(
      scope, limit: limit, batch_size: batch_size_for(limit), max_batches: MAX_SCAN_BATCHES,
             cursor_for: ->(msg) { [msg.created_at, msg.id] },
             after_cursor: ->(rel, cursor) { rel.where('(messages.created_at, messages.id) < (?, ?)', cursor[0], cursor[1]) }, &
    )
  end

  def collect_calls_in_batches(scope, table:, limit:, &)
    expr = "COALESCE(#{table}.started_at, #{table}.created_at)"
    @scopes.collect_keyset_batches(
      scope, limit: limit, batch_size: batch_size_for(limit), max_batches: MAX_SCAN_BATCHES,
             cursor_for: ->(call) { [call.try(:started_at) || call.created_at, call.id] },
             after_cursor: ->(rel, cursor) { rel.where("(#{expr}, #{table}.id) < (?, ?)", cursor[0], cursor[1]) }, &
    )
  end

  def batch_size_for(limit)
    (limit * BATCH_MULTIPLIER).clamp(MIN_BATCH_SIZE, MAX_BATCH_SIZE)
  end

  def apply_time_bounds(scope, column, from_time, to_time)
    scope = scope.where("#{column} >= ?", from_time) if from_time.present?
    to_time.present? ? scope.where("#{column} <= ?", to_time) : scope
  end

  def serialize_message(message)
    return if Captain::Memory::MessageClassifier.soft_deleted?(message)

    text = Captain::Memory::MessageClassifier.message_text(message)
    return if text.blank?

    additional = Captain::Memory::MessageClassifier.safe_attribute_hash(message, :additional_attributes)
    expires_at = Captain::Memory::TimeContext.effective_expires_at(
      expires_at: additional['expires_at'], text: text, sent_at: message.created_at, time_zone: @time_zone
    )
    build_item(
      kind: :message, source_type: 'Message', id: message.id, conversation_id: message.conversation_id,
      role: message.incoming? ? 'customer' : 'staff_or_ai', channel: Captain::Memory::MessageClassifier.channel_label(message.inbox),
      sent_at: message.created_at, text: sanitize_text(text),
      background_broadcast: Captain::Memory::MessageClassifier.background_broadcast?(message), expires_at: expires_at
    )
  end

  def serialize_call(call_record, highlight: nil)
    text = Captain::Memory::MessageClassifier.call_text(call_record, highlight: highlight)
    return if text.blank?

    sent_at = call_record.try(:started_at) || call_record.created_at
    expires_at = Captain::Memory::TimeContext.infer_expires_at(text, sent_at: sent_at, time_zone: @time_zone)
    build_item(
      kind: :call, source_type: call_record.class.name, id: call_record.id, conversation_id: call_record.try(:conversation_id),
      role: 'call', channel: 'Звонок', sent_at: sent_at, text: sanitize_text(text), background_broadcast: false, expires_at: expires_at
    )
  end

  def build_item(kind:, source_type:, id:, conversation_id:, role:, channel:, sent_at:, text:, background_broadcast:, expires_at:) # rubocop:disable Metrics/ParameterLists
    {
      kind: kind, source_type: source_type, id: id, conversation_id: conversation_id, role: role,
      channel: channel, channel_badge: "[#{channel}]", sent_at: sent_at,
      timestamp: Captain::Memory::TimeContext.format_timestamp(sent_at, time_zone: @time_zone, now: @now),
      relative_age: Captain::Memory::TimeContext.relative_age(sent_at, now: @now),
      tier: Captain::Memory::TimeContext.tier(sent_at, now: @now), background_broadcast: background_broadcast,
      expired: expires_at.present? && expires_at < @now, expires_at: expires_at&.iso8601, text: text
    }
  end

  def sort_items_chronologically(items) = items.sort_by { |item| [item[:sent_at], item[:source_type].to_s, item[:id].to_i] }

  def sanitize_text(text)
    Captain::Memory::ProfileFactExtractor.sanitize_prompt_text(Scheduling::IinValidator.tokenize_or_redact_text(text))
  end

  def normalize_channel_filter(channel)
    value = channel.to_s.strip.downcase
    return nil if value.blank? || value == 'all'

    %w[call voice phone звонок звонки].include?(value) ? 'звонок' : value
  end
end
