# frozen_string_literal: true

# Filters open conversations / communication threads that currently await a reply:
# 1. The latest visible message (private = FALSE, non-activity, non-imported history)
#    is incoming from the client (message_type = incoming), OR
# 2. The conversation / thread has an active AI handoff (`captain_handoff_applied_at IS NOT NULL`)
#    and no human agent (`sender_type = 'User'`) has sent a visible outgoing reply since handoff.
#
# Uses strictly correlated subqueries (NO outer joins) so it stays 100% compatible with
# `SELECT DISTINCT` + `sort_on_last_message_at` across both ConversationFinder and CommunicationThreadFinder.
class Conversations::AwaitingReplyScope
  INCOMING_TYPE = Message.message_types[:incoming]
  OUTGOING_TYPE = Message.message_types[:outgoing]

  class << self
    def apply_to_conversations(scope)
      scope
        .where(status: Conversation.statuses[:open])
        .where(Arel.sql(conversation_predicate_sql))
    end

    def count_conversations(scope)
      apply_to_conversations(scope.except(:order, :includes, :preload, :eager_load))
        .distinct
        .count('conversations.id')
    end

    def awaiting_reply_conversation_ids(account_id:, conversations:)
      open_ids = Array(conversations).select(&:open?).map(&:id).uniq
      return Set.new if open_ids.empty?

      apply_to_conversations(Conversation.where(account_id: account_id, id: open_ids))
        .pluck(:id)
        .to_set
    end

    def apply_to_threads(scope, accessible_conversations: nil)
      scope
        .where(status: CommunicationThread.statuses[:open])
        .where(Arel.sql(thread_predicate_sql(accessible_conversations: accessible_conversations)))
    end

    def count_threads(scope, accessible_conversations: nil)
      apply_to_threads(
        scope.except(:order, :includes, :preload, :eager_load),
        accessible_conversations: accessible_conversations
      ).distinct.count('communication_threads.id')
    end

    def awaiting_reply_thread_ids(account_id:, threads:, accessible_conversations: nil)
      open_ids = Array(threads).select(&:open?).map(&:id).uniq
      return Set.new if open_ids.empty?

      apply_to_threads(
        CommunicationThread.where(account_id: account_id, id: open_ids),
        accessible_conversations: accessible_conversations
      ).pluck(:id).to_set
    end

    def conversation_predicate_sql
      "(#{conversation_latest_incoming_sql} OR #{conversation_open_handoff_sql})"
    end

    def thread_predicate_sql(accessible_conversations: nil)
      latest_sql = thread_latest_incoming_sql(accessible_conversation_clause(accessible_conversations, 'ctc'))
      handoff_sql = thread_open_handoff_sql(accessible_conversation_clause(accessible_conversations, 'handoff_ctc'))
      "(#{latest_sql} OR #{handoff_sql})"
    end

    private

    def visible_message_filter_sql(table_alias = 'm')
      <<~SQL.squish
        #{table_alias}.private = FALSE
        AND #{table_alias}.message_type IN (#{INCOMING_TYPE}, #{OUTGOING_TYPE})
        AND #{Message.not_imported_history_sql(table_alias)}
      SQL
    end

    def conversation_latest_incoming_sql
      <<~SQL.squish
        (
          SELECT m.message_type
          FROM messages m
          WHERE m.account_id = conversations.account_id
            AND m.conversation_id = conversations.id
            AND #{visible_message_filter_sql('m')}
          ORDER BY m.created_at DESC, m.id DESC
          LIMIT 1
        ) = #{INCOMING_TYPE}
      SQL
    end

    def conversation_effective_handoff_at_sql
      <<~SQL.squish
        COALESCE(
          (
            SELECT ct.captain_handoff_applied_at
            FROM communication_thread_conversations ctc_handoff
            INNER JOIN communication_threads ct
              ON ct.id = ctc_handoff.communication_thread_id
             AND ct.account_id = ctc_handoff.account_id
            WHERE ctc_handoff.account_id = conversations.account_id
              AND ctc_handoff.conversation_id = conversations.id
            LIMIT 1
          ),
          conversations.captain_handoff_applied_at
        )
      SQL
    end

    def conversation_open_handoff_sql
      handoff_at_sql = conversation_effective_handoff_at_sql
      <<~SQL.squish
        (
          #{handoff_at_sql} IS NOT NULL
          AND NOT EXISTS (
            SELECT 1
            FROM messages handoff_reply
            WHERE handoff_reply.account_id = conversations.account_id
              AND handoff_reply.conversation_id = conversations.id
              AND handoff_reply.private = FALSE
              AND handoff_reply.message_type = #{OUTGOING_TYPE}
              AND handoff_reply.sender_type = 'User'
              AND #{Message.not_imported_history_sql('handoff_reply')}
              AND handoff_reply.created_at >= #{handoff_at_sql}
          )
        )
      SQL
    end

    def thread_latest_incoming_sql(accessible_clause)
      <<~SQL.squish
        (
          SELECT m.message_type
          FROM messages m
          INNER JOIN communication_thread_conversations ctc
            ON ctc.conversation_id = m.conversation_id
           AND ctc.account_id = m.account_id
          WHERE ctc.communication_thread_id = communication_threads.id
            AND ctc.account_id = communication_threads.account_id
            AND m.account_id = communication_threads.account_id
            #{accessible_clause}
            AND (
              communication_threads.session_started_at IS NULL
              OR m.created_at >= communication_threads.session_started_at
            )
            AND #{visible_message_filter_sql('m')}
          ORDER BY m.created_at DESC, m.id DESC
          LIMIT 1
        ) = #{INCOMING_TYPE}
      SQL
    end

    def thread_open_handoff_sql(accessible_clause)
      <<~SQL.squish
        (
          communication_threads.captain_handoff_applied_at IS NOT NULL
          AND NOT EXISTS (
            SELECT 1 FROM messages handoff_reply
            INNER JOIN communication_thread_conversations handoff_ctc
              ON handoff_ctc.conversation_id = handoff_reply.conversation_id
             AND handoff_ctc.account_id = handoff_reply.account_id
            WHERE handoff_ctc.communication_thread_id = communication_threads.id
              AND handoff_ctc.account_id = communication_threads.account_id
              AND handoff_reply.account_id = communication_threads.account_id
              #{accessible_clause}
              AND handoff_reply.private = FALSE
              AND handoff_reply.message_type = #{OUTGOING_TYPE}
              AND handoff_reply.sender_type = 'User'
              AND #{Message.not_imported_history_sql('handoff_reply')}
              AND handoff_reply.created_at >= communication_threads.captain_handoff_applied_at
          )
        )
      SQL
    end

    def accessible_conversation_clause(accessible_conversations, link_alias)
      return '' if accessible_conversations.nil?
      return '' if CommunicationThreadFinder.unrestricted_account_conversation_scope?(accessible_conversations)

      ids_sql = accessible_conversations.except(:order, :includes, :preload, :eager_load).reselect('conversations.id').to_sql
      "AND #{link_alias}.conversation_id IN (#{ids_sql})"
    end
  end
end
