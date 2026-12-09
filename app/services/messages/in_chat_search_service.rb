# frozen_string_literal: true

class Messages::InChatSearchService
  DEFAULT_LIMIT = 200
  MAX_LIMIT = 500
  MAX_QUERY_LENGTH = 200

  # Safely normalize content_attributes regardless of whether PostgreSQL stored
  # a JSON object or a double-encoded JSON string (legacy voice call payloads).
  NORMALIZED_ATTRS_SQL = <<~SQL.squish.freeze
    (CASE
      WHEN messages.content_attributes IS NULL THEN '{}'::jsonb
      WHEN json_typeof(messages.content_attributes) = 'object' THEN messages.content_attributes::jsonb
      WHEN json_typeof(messages.content_attributes) = 'string'
        AND (messages.content_attributes #>> '{}') IS JSON OBJECT
        THEN (messages.content_attributes #>> '{}')::jsonb
      ELSE '{}'::jsonb
    END)
  SQL

  VOICE_CALL_CONTENT_TYPE = Message.content_types[:voice_call]
  ACTIVITY_MESSAGE_TYPE = Message.message_types[:activity]

  def initialize(messages_scope:, query:, limit: nil)
    @messages_scope = messages_scope
    @query = normalize_query(query)
    @limit = normalize_limit(limit)
  end

  def perform
    return empty_result if @query.blank?

    matched_scope = filtered_scope
    total_count = matched_scope.count
    return empty_result if total_count.zero?

    rows = fetch_latest_matches(matched_scope)
    {
      payload: rows.reverse.map { |row| serialize_row(row) },
      meta: {
        total_count: total_count,
        truncated: total_count > rows.size,
        query: @query
      }
    }
  end

  private

  def normalize_query(raw)
    raw.to_s.strip.slice(0, MAX_QUERY_LENGTH).to_s
  end

  def normalize_limit(raw)
    return DEFAULT_LIMIT unless raw.is_a?(String) || raw.is_a?(Numeric)

    value = raw.to_i
    return DEFAULT_LIMIT unless value.positive?

    value.clamp(1, MAX_LIMIT)
  end

  def like_pattern
    @like_pattern ||= "%#{ActiveRecord::Base.sanitize_sql_like(@query)}%"
  end

  def empty_result
    {
      payload: [],
      meta: {
        total_count: 0,
        truncated: false,
        query: @query
      }
    }
  end

  def filtered_scope
    @messages_scope
      .reorder(nil)
      .where.not(message_type: ACTIVITY_MESSAGE_TYPE)
      .where("COALESCE(#{NORMALIZED_ATTRS_SQL}->>'deleted', 'false') <> 'true'")
      .where(
        "(#{content_match_sql}) OR (#{audio_transcript_match_sql}) OR (#{attachment_text_match_sql}) OR (#{call_transcript_match_sql})",
        pattern: like_pattern,
        voice_call_type: VOICE_CALL_CONTENT_TYPE
      )
  end

  def fetch_latest_matches(scope)
    match_source_sql = ActiveRecord::Base.sanitize_sql_array(
      [
        <<~SQL.squish,
          CASE
            WHEN #{content_match_sql} THEN 'content'
            WHEN #{audio_transcript_match_sql} THEN 'audio_transcript'
            WHEN #{call_transcript_match_sql} THEN 'call_transcript'
            ELSE 'attachment'
          END
        SQL
        { pattern: like_pattern, voice_call_type: VOICE_CALL_CONTENT_TYPE }
      ]
    )

    scope
      .order(created_at: :desc, id: :desc)
      .limit(@limit)
      .pluck(:id, :conversation_id, :created_at, Arel.sql(match_source_sql))
  end

  def content_match_sql
    "(messages.content_type <> :voice_call_type AND messages.content ILIKE :pattern) OR (#{NORMALIZED_ATTRS_SQL}->'email'->>'subject') ILIKE :pattern"
  end

  def audio_transcript_match_sql
    <<~SQL.squish
      EXISTS (
        SELECT 1 FROM attachments a
        WHERE a.message_id = messages.id
          AND a.meta IS NOT NULL
          AND (a.meta->>'transcribed_text') ILIKE :pattern
      )
    SQL
  end

  def attachment_text_match_sql
    <<~SQL.squish
      EXISTS (
        SELECT 1 FROM attachments a
        WHERE a.message_id = messages.id
          AND a.meta IS NOT NULL
          AND (a.meta->>'parsed_text') ILIKE :pattern
      )
    SQL
  end

  def jsonb_items_text_match_sql(jsonb_expr)
    <<~SQL.squish
      EXISTS (
        SELECT 1
        FROM jsonb_array_elements(
          CASE WHEN jsonb_typeof(#{jsonb_expr}) = 'array' THEN #{jsonb_expr} ELSE '[]'::jsonb END
        ) elem
        WHERE CASE
          WHEN jsonb_typeof(elem) = 'object' THEN COALESCE(elem->>'text', elem->>'content', '')
          WHEN jsonb_typeof(elem) = 'string' THEN elem #>> '{}'
          ELSE ''
        END ILIKE :pattern
      )
    SQL
  end

  def call_transcript_match_sql
    data_expr = "(#{NORMALIZED_ATTRS_SQL}->'data')"
    ai_voice_transcript_expr = "(#{data_expr}->'ai_voice'->'transcript')"

    <<~SQL.squish
      (
        messages.content_type = :voice_call_type
        AND (
          (#{data_expr}->>'transcript') ILIKE :pattern
          OR (#{data_expr}->>'transcript_summary') ILIKE :pattern
          OR #{jsonb_items_text_match_sql("#{data_expr}->'transcript_items'")}
          OR (#{data_expr}->'recording'->'transcription'->>'text') ILIKE :pattern
          OR (#{data_expr}->'recording'->'transcription'->>'summary') ILIKE :pattern
          OR #{jsonb_items_text_match_sql("#{data_expr}->'recording'->'transcription'->'transcript_items'")}
          OR (jsonb_typeof(#{ai_voice_transcript_expr}) = 'string' AND (#{ai_voice_transcript_expr} #>> '{}') ILIKE :pattern)
          OR #{jsonb_items_text_match_sql(ai_voice_transcript_expr)}
        )
      )
    SQL
  end

  def serialize_row(row)
    id, conversation_id, created_at, match_source = row
    {
      id: id,
      conversation_id: conversation_id,
      created_at: created_at.to_i,
      match_source: match_source
    }
  end
end
