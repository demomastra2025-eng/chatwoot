# frozen_string_literal: true

class Reports::EndToEnd::AiEventsFetcher
  AI_EVENTS_SQL = <<~SQL.squish.freeze
    SELECT m.conversation_id, m.sender_id AS assistant_id, m.created_at AS event_at, 'message'::text AS event_type,
           NULL::text AS reason_id, NULL::text AS reason_label
    FROM messages m
    INNER JOIN conversations conv ON conv.id = m.conversation_id AND conv.account_id = :account_id
    LEFT JOIN captain_assistants ca ON ca.id = m.sender_id
    WHERE m.account_id = :account_id AND m.sender_type = 'Captain::Assistant' AND m.sender_id IS NOT NULL
      AND NOT (conv.additional_attributes ? 'captain_playground_source')
      AND NOT (conv.additional_attributes ? 'captain_benchmark_source')
      AND m.message_type = :outgoing_type AND m.private = FALSE
      AND m.created_at >= :from_at AND m.created_at < :until_at
      AND (ca.id IS NULL OR ca.account_id = :account_id)
      AND (:assistant_id IS NULL OR m.sender_id = :assistant_id)
      AND (:inbox_id IS NULL OR conv.inbox_id = :inbox_id)
    UNION ALL
    SELECT tr.conversation_id, tr.actor_id AS assistant_id, tr.created_at AS event_at,
           CASE WHEN tr.to_status = 'resolved' THEN 'completion' ELSE 'handoff' END AS event_type,
           COALESCE(NULLIF(BTRIM(tr.metadata ->> 'outcome_reason_id'), ''), NULLIF(BTRIM(tr.reason), ''), 'unspecified') AS reason_id,
           COALESCE(
             (SELECT item ->> 'label'
              FROM jsonb_array_elements(CASE
                WHEN jsonb_typeof(tr.metadata #> '{outcome_classification,reasons}') = 'array'
                THEN tr.metadata #> '{outcome_classification,reasons}' ELSE '[]'::jsonb END) AS item
              WHERE item ->> 'id' = tr.metadata ->> 'outcome_reason_id' LIMIT 1),
             NULLIF(BTRIM(tr.reason), ''), NULLIF(BTRIM(tr.metadata ->> 'outcome_reason_id'), ''), 'Без причины'
           ) AS reason_label
    FROM conversation_status_transitions tr
    INNER JOIN conversations conv ON conv.id = tr.conversation_id AND conv.account_id = :account_id
    LEFT JOIN captain_assistants ca ON ca.id = tr.actor_id
    WHERE tr.account_id = :account_id AND tr.actor_type = 'Captain::Assistant' AND tr.actor_id IS NOT NULL
      AND NOT (conv.additional_attributes ? 'captain_playground_source')
      AND NOT (conv.additional_attributes ? 'captain_benchmark_source')
      AND tr.source IN ('captain', 'system') AND tr.to_status IN ('open', 'resolved') AND tr.from_status <> tr.to_status
      AND tr.created_at >= :from_at AND tr.created_at < :until_at
      AND (ca.id IS NULL OR ca.account_id = :account_id)
      AND (:assistant_id IS NULL OR tr.actor_id = :assistant_id)
      AND (:inbox_id IS NULL OR conv.inbox_id = :inbox_id)
  SQL

  ALL_RESOLVED_SQL = <<~SQL.squish.freeze
    SELECT COUNT(DISTINCT tr.conversation_id) AS resolved_conversations_count
    FROM conversation_status_transitions tr
    INNER JOIN conversations conv ON conv.id = tr.conversation_id AND conv.account_id = :account_id
    WHERE tr.account_id = :account_id AND tr.to_status = 'resolved' AND tr.from_status <> tr.to_status
      AND NOT (conv.additional_attributes ? 'captain_playground_source')
      AND NOT (conv.additional_attributes ? 'captain_benchmark_source')
      AND tr.created_at >= :from_at AND tr.created_at < :until_at
      AND (:inbox_id IS NULL OR conv.inbox_id = :inbox_id)
  SQL

  HUMAN_REPLIED_SQL = <<~SQL.squish.freeze
    SELECT DISTINCT m.conversation_id
    FROM messages m
    WHERE m.account_id = :account_id AND m.conversation_id IN (:conversation_ids)
      AND m.sender_type = 'User' AND m.message_type = :outgoing_type AND m.private = FALSE
      AND m.created_at >= :from_at AND m.created_at < :until_at
  SQL

  def initialize(account:, period_range:)
    @account = account
    @range = period_range
  end

  def events
    binds = {
      account_id: @account.id, from_at: @range.from_at, until_at: @range.until_at,
      assistant_id: @range.assistant_id, inbox_id: @range.inbox_id,
      outgoing_type: Message.message_types.fetch('outgoing')
    }
    sql = ActiveRecord::Base.sanitize_sql_array([AI_EVENTS_SQL, binds])
    ActiveRecord::Base.connection.select_all(sql, 'EndToEnd AiEvents').map do |row|
      {
        conversation_id: row['conversation_id'].to_i, assistant_id: row['assistant_id'].to_i,
        event_at: Reports::EndToEnd::LedgerRowParser.parse_utc(row['event_at']),
        event_type: row['event_type'], reason_id: row['reason_id'], reason_label: row['reason_label']
      }
    end
  end

  def all_resolved_count
    binds = { account_id: @account.id, from_at: @range.from_at, until_at: @range.until_at, inbox_id: @range.inbox_id }
    sql = ActiveRecord::Base.sanitize_sql_array([ALL_RESOLVED_SQL, binds])
    ActiveRecord::Base.connection.select_value(sql, 'EndToEnd AllResolved').to_i
  end

  def human_replied_conversation_ids(conversation_ids)
    return Set.new if conversation_ids.blank?

    binds = {
      account_id: @account.id, conversation_ids: conversation_ids,
      from_at: @range.from_at, until_at: @range.until_at,
      outgoing_type: Message.message_types.fetch('outgoing')
    }
    sql = ActiveRecord::Base.sanitize_sql_array([HUMAN_REPLIED_SQL, binds])
    ActiveRecord::Base.connection.select_values(sql, 'EndToEnd HumanReplied').to_set(&:to_i)
  end
end
