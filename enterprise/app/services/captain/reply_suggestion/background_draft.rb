# frozen_string_literal: true

# User-scoped because approval cards and permissions belong to the requesting manager.
class Captain::ReplySuggestion::BackgroundDraft
  CACHE_VERSION = 'v3'
  MAX_AGE = 6.hours
  CALENDAR = [Captain::Assistant, Captain::AssistantResponse, Captain::Document, Captain::DocumentChunk,
              Captain::KnowledgeGrant, Captain::KnowledgeNode, Captain::KnowledgeEdge, Captain::Scenario, Captain::Skill,
              Captain::CustomTool, Captain::McpServer,
              Scheduling::Appointment, Scheduling::Resource, Scheduling::Service, Scheduling::ServicePrice,
              Scheduling::WorkRule, Scheduling::BreakRule, Scheduling::Holiday, Scheduling::TimeOff,
              Scheduling::WorkdayOverride].freeze

  def self.key(conversation, user_id)
    "captain:background_draft:#{CACHE_VERSION}:#{conversation.account_id}:#{conversation.id}:#{user_id}"
  end

  def self.messages(conversation, **auth)
    scope = visible_messages_scope(conversation, **auth)
    Captain::Conversation::ContextMemory.exclude_cross_inbox_campaign_broadcasts(
      scope.where(message_type: %i[incoming outgoing], private: false),
      conversation: conversation
    )
  end

  def self.visible_messages_scope(conversation, user: nil, account_user: nil, require_user_authorization: false)
    return conversation.messages.where(account_id: conversation.account_id) unless conversation.communication_thread

    effective_user = user || Current.user
    return Captain::Conversation::ControlService.messages_scope(conversation) unless effective_user.present? || require_user_authorization

    permitted_ids = Captain::ReplySuggestion::HistoryBuilder.permitted_conversation_ids(
      conversation, user: effective_user, account_user: account_user, require_user_authorization: require_user_authorization
    )
    permitted_ids.empty? ? Message.none : Message.where(account_id: conversation.account_id, conversation_id: permitted_ids)
  end
  private_class_method :visible_messages_scope

  STAMP_TIME_EXPR = "to_char(MAX(updated_at), 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"') AS max_updated_at"

  def self.stamp(conversation)
    rows = calendar_stamp_rows(conversation.account_id)
    sources = CALENDAR.each_index.map do |idx|
      row = rows[idx] || {}
      [row['cnt'].to_i, row['max_updated_at']]
    end
    config_digest = Digest::SHA256.hexdigest(
      InstallationConfig.where("name LIKE 'CAPTAIN_%'").order(:name).pluck(:name, :serialized_value).to_json
    )
    sources + [rows.dig(-1, 'max_updated_at'), config_digest]
  end

  def self.calendar_stamp_rows(account_id)
    conn = ActiveRecord::Base.connection
    quoted_id = conn.quote(account_id)
    unions = CALENDAR.each_with_index.map do |model, idx|
      "SELECT #{idx} AS idx, COUNT(*)::bigint AS cnt, #{STAMP_TIME_EXPR} FROM #{conn.quote_table_name(model.table_name)} " \
        "WHERE account_id = #{quoted_id}"
    end
    unions << "SELECT -1 AS idx, COUNT(*)::bigint AS cnt, #{STAMP_TIME_EXPR} FROM #{conn.quote_table_name(Account.table_name)} " \
              "WHERE id = #{quoted_id}"
    conn.select_all(unions.join(' UNION ALL ')).index_by { |row| row['idx'].to_i }
  end
  private_class_method :calendar_stamp_rows

  HISTORY_SNAPSHOT_SQL = <<~SQL.squish.freeze
    WITH scoped AS (%<scoped_sql>s)
    SELECT COUNT(*)::bigint AS cnt, MAX(scoped.id) AS max_id,
           COUNT(*) FILTER (WHERE scoped.mutated)::bigint AS mutated_cnt,
           COALESCE(md5(string_agg(scoped.entry, '|' ORDER BY scoped.id)), 'empty') AS entries_md5,
           (SELECT CONCAT_WS(':', COUNT(*)::text, COALESCE(MAX(a.id)::text, ''),
                   COALESCE(to_char(MAX(a.updated_at), 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'), ''))
            FROM attachments a WHERE a.message_id IN (SELECT id FROM scoped)) AS attachments_sig
    FROM scoped
  SQL

  def self.history_stamp(conversation, **auth) = history_snapshot(conversation, **auth)[:stamp]

  def self.history_snapshot(conversation, **auth)
    scoped_sql = messages(conversation, **auth).reorder(nil).select(history_entry_projection).to_sql
    row = ActiveRecord::Base.connection.select_one(format(HISTORY_SNAPSHOT_SQL, scoped_sql: scoped_sql)) || {}
    stamp = Digest::SHA256.hexdigest("#{CACHE_VERSION}:#{row['cnt']}:#{row['max_id']}:#{row['entries_md5']}:#{row['attachments_sig']}")
    { max_id: row['max_id']&.to_i, mutated_count: row['mutated_cnt'].to_i, stamp: stamp }
  end
  private_class_method :history_snapshot

  def self.history_entry_projection
    attrs = Message.attributes_json_object_sql('content_attributes', Message.table_name)
    vc = Message.content_types.fetch('voice_call')
    entry = "CASE WHEN messages.content_type = #{vc} THEN messages.id::text || ':vc' " \
            "ELSE CONCAT_WS(':', messages.id::text, messages.content_type::text, md5(COALESCE(messages.content, '')), " \
            "COALESCE(#{attrs} ->> 'deleted', ''), COALESCE(#{attrs} ->> 'edited', '')) END"
    mutated = "messages.content_type <> #{vc} AND (COALESCE(#{attrs} ->> 'deleted', '') = 'true' OR COALESCE(#{attrs} ->> 'edited', '') = 'true')"
    "messages.id AS id, (#{entry}) AS entry, (#{mutated}) AS mutated"
  end
  private_class_method :history_entry_projection

  def self.store(record, calendar:, last_message_id:, history_stamp: nil, user: nil)
    return unless record['status'] == 'draft'

    conversation = Conversation.find(record['conversation_id'])
    effective_user = user || resolve_user(record['user_id'])
    stamp_value = history_stamp || self.history_stamp(conversation, user: effective_user, require_user_authorization: effective_user.present?)
    payload = { 'record' => record, 'calendar' => calendar, 'last_message_id' => last_message_id, 'history_stamp' => stamp_value }
    saved = Redis::Alfred.set(key(conversation, record['user_id']), JSON.generate(payload), ex: MAX_AGE.to_i)
    discard_unused_actions(record) if saved
    saved
  end

  def self.discard_unused_actions(record)
    actions = Captain::ReplySuggestion::ActionApprovalService
    cards = actions.pending_records(record['account_id'], record['conversation_id'], request_id: record['id'])
                   .select { |card| card['background'] && card['suggestion_request_id'] == record['id'] }
    result = record['result'] || {}
    used = (Array(result['pending_actions']) + Array(result.dig('suggestion_meta', 'pending_actions'))).pluck('action_id')
    actions.discard!(action_ids: cards.pluck('action_id') - used, reason: 'unused_background_action')
  end

  def self.read(conversation, user_id)
    raw = Redis::Alfred.get(key(conversation, user_id))
    JSON.parse(raw) if raw.present?
  rescue JSON::ParserError
    nil
  end

  def self.fresh(conversation, user_id)
    return unless Captain::ShadowTraining::Eligibility.allowed?(conversation.account)
    return if Compliance::ExplicitAiConsentGate.blocked?(conversation)

    cached = read(conversation, user_id)
    return unless cached

    record = cached.fetch('record')
    return unless reusable?(cached, conversation, user: resolve_user(user_id))
    return unless slots_fresh?(record, conversation)

    record
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][BackgroundDraft] cache miss: #{e.class}")
    nil
  end

  def self.reusable?(cached, conversation, user: nil)
    record = cached.fetch('record')
    effective_user = user || resolve_user(record['user_id'])
    cards_fresh?(record, conversation) && !Captain::ReplySuggestion::RequestStore.consumed?(record['id']) &&
      history_fresh?(cached, conversation, user: effective_user) && context_fresh?(cached, conversation)
  end

  def self.history_fresh?(cached, conversation, user: nil)
    effective_user = user || resolve_user(cached.dig('record', 'user_id'))
    snapshot = history_snapshot(conversation, user: effective_user, require_user_authorization: effective_user.present?)
    return false unless snapshot[:max_id] == cached['last_message_id']
    return snapshot[:mutated_count].zero? unless cached.key?('history_stamp')

    cached['history_stamp'].present? && snapshot[:stamp] == cached['history_stamp']
  end
  private_class_method :history_fresh?

  def self.resolve_user(user_id) = (User.find_by(id: user_id) if user_id.present?)
  private_class_method :resolve_user

  def self.cards_fresh?(record, conversation)
    cards = Array(record.dig('result', 'pending_actions')) + Array(record.dig('result', 'suggestion_meta', 'pending_actions'))
    return true if cards.empty?
    return false if Time.current - Time.iso8601(record.fetch('created_at')) > 20.minutes

    live = Captain::ReplySuggestion::ActionApprovalService.pending_for(
      account_id: conversation.account_id, conversation_id: conversation.id, request_id: record['id']
    ).pluck('action_id')
    cards.all? { |card| card['action_id'].present? && live.include?(card['action_id']) }
  end

  def self.context_fresh?(cached, conversation)
    age = Time.current - Time.iso8601(cached.fetch('record').fetch('created_at'))
    age <= lifetime(conversation) && cached['calendar'] == stamp(conversation)
  end

  def self.slots_fresh?(record, conversation)
    slots = Array(record.dig('result', 'suggestion_meta', 'background_slots'))
    named_times = Captain::ReplySuggestion::DraftTimes.times(record.dig('result', 'message'))
    return named_times.empty? if slots.empty?

    slots.all? do |slot|
      next false if slot['ambiguous']

      start = Time.iso8601(slot.fetch('starts_at'))
      next false unless start > Time.current

      result = Scheduling::AvailableSlotSearchService.new(account: conversation.account, from: start, to: start,
                                                          resource_ids: [slot.fetch('resource_id')], service_id: slot['service_id'],
                                                          duration_min: slot['duration_min'], limit: 1).perform
      Array(result[:slots]).any? { |live| Time.iso8601(live.fetch(:starts_at)) == start }
    end
  end

  def self.lifetime(conversation)
    activity = Message.where(account_id: conversation.account_id).where('created_at > ?', 1.hour.ago).limit(101).count
    bookings = Scheduling::Appointment.where(account_id: conversation.account_id).where('updated_at > ?', 1.hour.ago).limit(21).count
    return 5.minutes if activity >= 100 || bookings >= 20
    return 30.minutes if activity >= 20 || bookings >= 5

    MAX_AGE
  end
end
