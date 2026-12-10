# frozen_string_literal: true

module Telephony::LogicalCallHistoryProjection
  METADATA_VALUE_CHUNK_SIZE = 1_500
  WHITESPACE_CHARS = "E' \\t\\n\\r\\f\\v'"

  COMPACT_COLUMNS = %w[
    id account_id inbox_id contact_id conversation_id agent_binding_id number_binding_id
    provider direction status end_reason external_call_ref from_number to_number
    started_at answered_at ended_at duration_seconds last_event_at created_at updated_at
  ].freeze

  LOGICAL_CALL_KEY_KEYS = %w[logical_call_key logicalCallKey call_group_key callGroupKey].freeze
  LOGICAL_CALL_KEY_PATHS = ['{metadata,', '{last_payload,', '{'].product(LOGICAL_CALL_KEY_KEYS).map do |prefix, key|
    "#{prefix}#{key}}"
  end.freeze

  GROUP_PARENT_KEYS = %w[logical_call_group_ref logical_call_root_ref bridge_call_ref bridgeCallRef].freeze
  GROUP_PARENT_PATHS = ['{metadata,', '{last_payload,', '{last_payload,payload,', '{'].product(GROUP_PARENT_KEYS).map do |prefix, key|
    "#{prefix}#{key}}"
  end.freeze

  HISTORY_GROUP_REF_PATHS = ['{history_handoff,group_ref}'].freeze

  ROUTE_JSON_FIELDS = %w[
    reconciled_group_membership to_number_source route_reason
    wazo_conversation_id physical_call_id linked_id linkedid call_group_id
  ].freeze

  module_function

  def apply_compact_select(scope)
    scope.select(Arel.sql(compact_select_sql))
  end

  def compact_select_sql
    @compact_select_sql ||= begin
      cols = COMPACT_COLUMNS.map { |col| "telephony_call_sessions.#{col}" }.join(', ')
      "#{cols}, #{compact_metadata_sql} AS metadata"
    end
  end

  def compact_metadata_sql
    json_pairs = ROUTE_JSON_FIELDS.map { |k| "'#{k}', telephony_call_sessions.metadata -> 'metadata' -> '#{k}'" }.join(', ')
    <<~SQL.squish
      jsonb_strip_nulls(jsonb_build_object(
        'history_handoff', CASE
          WHEN NULLIF(BTRIM(telephony_call_sessions.metadata #>> '{history_handoff,group_ref}', #{WHITESPACE_CHARS}), '') IS NOT NULL
          THEN jsonb_build_object('group_ref', telephony_call_sessions.metadata -> 'history_handoff' -> 'group_ref')
        END,
        'metadata', jsonb_strip_nulls(jsonb_build_object(
          'logical_call_key', #{coalesce_metadata_sql(LOGICAL_CALL_KEY_PATHS)},
          'logical_call_group_ref', #{coalesce_metadata_sql(GROUP_PARENT_PATHS)},
          'reconciled_from_terminal', telephony_call_sessions.metadata -> 'metadata' -> 'reconciled_from_terminal',
          #{json_pairs}
        ))
      ))
    SQL
  end

  def coalesce_metadata_sql(paths)
    exprs = paths.map do |path|
      "NULLIF(BTRIM(telephony_call_sessions.metadata #>> #{connection.quote(path)}, #{WHITESPACE_CHARS}), '')"
    end
    exprs.size == 1 ? exprs.first : "COALESCE(#{exprs.join(', ')})"
  end

  def metadata_coalesce_condition(paths, values)
    expr = coalesce_metadata_sql(paths)
    ActiveRecord::Base.sanitize_sql_array(["#{expr} IN (?)", values])
  end

  def outside_window_bands(time_range, window_from, window_until)
    bands = []
    bands << [time_range.begin, window_from, :exclusive] if time_range.begin < window_from
    bands << [window_until, time_range.end, :inclusive] if time_range.end >= window_until
    bands
  end

  def apply_start_bands(scope, bands)
    return scope.none if bands.empty?

    scope.where(start_band_clauses(bands).join(' OR '))
  end

  def apply_window_sibling_bands(scope, bands, answer_range:, window:)
    win_from, win_until = window
    clauses = start_band_clauses(bands)
    clauses << ActiveRecord::Base.sanitize_sql_array([
                                                       '(answered_at >= ? AND answered_at <= ? AND ' \
                                                       '((started_at < ? OR started_at >= ?) OR ' \
                                                       '(started_at IS NULL AND (created_at < ? OR created_at >= ?))))',
                                                       answer_range.begin, answer_range.end, win_from, win_until, win_from, win_until
                                                     ])
    scope.where(clauses.join(' OR '))
  end

  def start_band_clauses(bands)
    bands.map do |band_from, band_to, bound_mode|
      op = bound_mode == :exclusive ? '<' : '<='
      ActiveRecord::Base.sanitize_sql_array([
                                              "((started_at >= ? AND started_at #{op} ?) OR " \
                                              "(started_at IS NULL AND created_at >= ? AND created_at #{op} ?))",
                                              band_from, band_to, band_from, band_to
                                            ])
    end
  end

  def connection
    ActiveRecord::Base.connection
  end
end
