# frozen_string_literal: true

class Conversations::CallsStreamMeta
  CACHE_TTL = 5.minutes
  CACHE_KEY_PREFIX = 'account:%<account_id>s:has_calls_stream:v1'

  class << self
    def for_conversations(account:, scope:)
      has_calls = calls_stream?(account: account)
      missed = has_calls ? missed_calls_count_for_conversations(account: account, scope: scope) : 0
      { has_calls_stream: has_calls, missed_calls_count: missed }
    end

    def for_threads(account:, scope:)
      has_calls = calls_stream?(account: account)
      missed = has_calls ? missed_calls_count_for_threads(account: account, scope: scope) : 0
      { has_calls_stream: has_calls, missed_calls_count: missed }
    end

    private

    def calls_stream?(account:)
      return false if account.blank?

      Rails.cache.fetch(cache_key(account.id), expires_in: CACHE_TTL) do
        compute_calls_stream?(account: account)
      end
    end

    def cache_key(account_id)
      format(CACHE_KEY_PREFIX, account_id: account_id)
    end

    def compute_calls_stream?(account:)
      return true if account.inboxes.exists?(channel_type: Conversations::CallsOnlyScope::VOICE_CHANNEL_TYPE)
      return true if Telephony::ProviderConnection.exists?(account_id: account.id)
      return true if Telephony::CallSession.exists?(account_id: account.id)
      return true if calls_table_has_rows?(account.id)

      legacy_open_call_conversations_exist?(account: account)
    end

    def legacy_open_call_conversations_exist?(account:)
      attrs_sql = Conversations::CallsOnlyScope::JSONB_CALL_ATTRIBUTES_SQL
      callback_sql = Conversations::CallsOnlyScope::WAITING_FOR_CALLBACK_SQL
      account.conversations
             .except(:order, :includes, :preload, :eager_load)
             .where(status: Conversation.statuses[:open])
             .where(Arel.sql("(#{attrs_sql} OR #{callback_sql})"))
             .exists?
    end

    def missed_calls_count_for_conversations(account:, scope:)
      missed_scope = scope
                     .except(:order, :includes, :eager_load, :preload)
                     .where(status: Conversation.statuses[:open])
                     .where(Arel.sql(Conversations::CallsOnlyScope::WAITING_FOR_CALLBACK_SQL))
      Conversations::ThreadRowDeduplicator.apply(missed_scope, account: account).count
    end

    def missed_calls_count_for_threads(account:, scope:)
      matching_conversation_ids = scope
                                  .except(:order, :includes, :eager_load, :preload)
                                  .where(status: Conversation.statuses[:open])
                                  .where(Arel.sql(Conversations::CallsOnlyScope::WAITING_FOR_CALLBACK_SQL))
                                  .select(:id)
      matching_thread_ids = CommunicationThreadConversation
                            .where(account_id: account.id, conversation_id: matching_conversation_ids)
                            .select(:communication_thread_id)
      CommunicationThread
        .where(account_id: account.id, status: CommunicationThread.statuses[:open], id: matching_thread_ids)
        .count
    end

    def calls_table_has_rows?(account_id)
      sql = ActiveRecord::Base.sanitize_sql_array(
        ['SELECT 1 FROM calls WHERE account_id = ? LIMIT 1', account_id]
      )
      ActiveRecord::Base.connection.select_value(sql).present?
    end
  end
end
