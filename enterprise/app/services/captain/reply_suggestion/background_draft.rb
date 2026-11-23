# frozen_string_literal: true

# User-scoped because approval cards and permissions belong to the requesting manager.
class Captain::ReplySuggestion::BackgroundDraft
  MAX_AGE = 6.hours
  CALENDAR = [Captain::Assistant, Captain::AssistantResponse, Captain::Document, Captain::DocumentChunk,
              Captain::KnowledgeGrant, Captain::KnowledgeNode, Captain::KnowledgeEdge, Captain::Scenario, Captain::Skill,
              Captain::CustomTool, Captain::McpServer,
              Scheduling::Appointment, Scheduling::Resource, Scheduling::Service, Scheduling::ServicePrice,
              Scheduling::WorkRule, Scheduling::BreakRule, Scheduling::Holiday, Scheduling::TimeOff,
              Scheduling::WorkdayOverride].freeze

  def self.key(conversation, user_id)
    "captain:background_draft:#{conversation.account_id}:#{conversation.id}:#{user_id}"
  end

  def self.messages(conversation)
    Captain::Conversation::ControlService.messages_scope(conversation)
                                         .where(message_type: %i[incoming outgoing], private: false)
  end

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

  def self.store(record, calendar:, last_message_id:)
    return unless record['status'] == 'draft'

    conversation = Conversation.find(record['conversation_id'])
    payload = { 'record' => record, 'calendar' => calendar, 'last_message_id' => last_message_id }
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
    return unless reusable?(cached, conversation)
    return unless slots_fresh?(record, conversation)

    record
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][BackgroundDraft] cache miss: #{e.class}")
    nil
  end

  def self.reusable?(cached, conversation)
    record = cached.fetch('record')
    cards_fresh?(record, conversation) && !Captain::ReplySuggestion::RequestStore.consumed?(record['id']) &&
      messages(conversation).maximum(:id) == cached['last_message_id'] && context_fresh?(cached, conversation)
  end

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
