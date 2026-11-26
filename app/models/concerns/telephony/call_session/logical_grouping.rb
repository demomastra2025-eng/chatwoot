module Telephony::CallSession::LogicalGrouping
  extend ActiveSupport::Concern

  LOGICAL_GROUP_WINDOW = 2.minutes

  def logical_call_key
    top_metadata = logical_top_metadata
    route_metadata = logical_metadata_hash('metadata', top_metadata)
    last_payload = logical_metadata_hash('last_payload', top_metadata)

    logical_metadata_value(route_metadata, 'logical_call_key', 'logicalCallKey', 'call_group_key', 'callGroupKey') ||
      logical_metadata_value(last_payload, 'logical_call_key', 'logicalCallKey', 'call_group_key', 'callGroupKey') ||
      logical_metadata_value(top_metadata, 'logical_call_key', 'logicalCallKey', 'call_group_key', 'callGroupKey')
  end

  def logical_call_group_ref
    top_metadata = logical_top_metadata
    route_metadata = logical_metadata_hash('metadata', top_metadata)
    last_payload = logical_metadata_hash('last_payload', top_metadata)
    nested_payload = logical_metadata_hash('payload', last_payload)

    logical_metadata_value(route_metadata, 'logical_call_group_ref', 'logical_call_root_ref', 'bridge_call_ref', 'bridgeCallRef') ||
      logical_metadata_value(last_payload, 'logical_call_group_ref', 'logical_call_root_ref', 'bridge_call_ref', 'bridgeCallRef') ||
      logical_metadata_value(nested_payload, 'logical_call_group_ref', 'logical_call_root_ref', 'bridge_call_ref', 'bridgeCallRef') ||
      logical_metadata_value(top_metadata, 'logical_call_group_ref', 'logical_call_root_ref', 'bridge_call_ref', 'bridgeCallRef')
  end

  def logical_history_group_ref
    history_handoff = logical_metadata_hash('history_handoff', logical_top_metadata)
    logical_metadata_value(history_handoff, 'group_ref')
  end

  def logical_history_key
    return "session:#{id}" unless direction == 'inbound'

    group_key = logical_history_group_ref.presence || logical_call_key.presence || logical_call_group_ref.presence
    return "session:#{id}" if group_key.blank?

    ['logical', provider, inbox_id, group_key].join(':')
  end

  # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/MethodLength, Metrics/PerceivedComplexity
  def logical_group_sessions(window: LOGICAL_GROUP_WINDOW, candidates: nil)
    candidates = candidates.nil? ? logical_group_candidate_scope(window: window).to_a : filter_logical_group_candidates(candidates, window: window)
    candidates << self unless candidates.any? { |candidate| candidate.id == id }

    selected_ids = [id].compact.to_set
    selected_refs = heuristically_reconciled_logical_session?(self) ? Set.new : [external_call_ref].compact_blank.to_set
    selected_keys = [logical_call_key].compact_blank.to_set

    loop do
      group_refs = selected_group_refs(candidates, selected_ids)
      related = candidates.select do |candidate|
        selected_ids.include?(candidate.id) ||
          selected_keys.include?(candidate.logical_call_key) ||
          selected_refs.include?(candidate.logical_call_group_ref) ||
          (!heuristically_reconciled_logical_session?(candidate) && group_refs.include?(candidate.external_call_ref))
      end
      new_ids = related.filter_map(&:id).to_set
      new_refs = related.reject { |candidate| heuristically_reconciled_logical_session?(candidate) }.filter_map(&:external_call_ref).to_set
      new_keys = related.filter_map(&:logical_call_key).to_set
      break if new_ids.subset?(selected_ids) && new_refs.subset?(selected_refs) && new_keys.subset?(selected_keys)

      selected_ids.merge(new_ids)
      selected_refs.merge(new_refs)
      selected_keys.merge(new_keys)
    end

    candidates.select { |candidate| selected_ids.include?(candidate.id) }
  end
  # rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/MethodLength, Metrics/PerceivedComplexity

  def canonical_logical_call_session
    logical_group_sessions.min_by { |session| logical_session_sort_key(session) } || self
  end

  def canonical_logical_call_key
    canonical_logical_call_session.logical_call_key.presence || logical_call_key
  end

  def logical_group_voice_message
    message = exact_voice_message
    return message if message.present?

    scoped_logical_group_sessions.sort_by { |session| logical_session_sort_key(session) }
                                 .filter_map(&:exact_voice_message)
                                 .first
  end

  private

  def scoped_logical_group_sessions
    expected_scope = [account_id, inbox_id, conversation_id]
    logical_group_sessions.select do |session|
      expected_scope == [session.account_id, session.inbox_id, session.conversation_id]
    end
  end

  def logical_session_sort_key(session)
    root_rank = session.logical_call_group_ref.blank? || session.logical_call_group_ref == session.external_call_ref ? 0 : 1
    [root_rank, session.started_at || session.created_at || Time.zone.at(0), session.id || 0]
  end

  def filter_logical_group_candidates(candidates, window:)
    reference_time = started_at || created_at || Time.current
    range = (reference_time - window)..(reference_time + window)
    candidates.select { |candidate| candidate_in_logical_scope?(candidate, range) }
  end

  def candidate_in_logical_scope?(candidate, range)
    same_logical_channel?(candidate) &&
      candidate.created_at.present? && candidate.created_at.between?(range.begin, range.end) &&
      (number_binding_id.blank? || candidate.number_binding_id == number_binding_id)
  end

  def same_logical_channel?(candidate)
    [candidate.account_id, candidate.provider, candidate.direction] == [account_id, provider, direction] &&
      (inbox_id.blank? || candidate.inbox_id == inbox_id)
  end

  def logical_group_candidate_scope(window:)
    reference_time = started_at || created_at || Time.current
    scope = self.class.where(
      account_id: account_id,
      provider: provider,
      direction: direction,
      created_at: (reference_time - window)..(reference_time + window)
    )
    scope = scope.where(inbox_id: inbox_id) if inbox_id.present?
    scope = scope.where(number_binding_id: number_binding_id) if number_binding_id.present?
    scope
  end

  def heuristically_reconciled_logical_session?(session)
    Telephony::OverlappingSiblingReconciler.heuristically_reconciled?(session)
  end

  def selected_group_refs(candidates, selected_ids)
    candidates.filter_map do |candidate|
      candidate.logical_call_group_ref if selected_ids.include?(candidate.id)
    end.to_set
  end

  def logical_top_metadata
    metadata.is_a?(Hash) ? metadata : metadata.to_h
  end

  def logical_metadata_hash(key, source = logical_top_metadata)
    return {} unless source.is_a?(Hash)

    value = source[key]
    value = source[key.to_sym] if value.nil? && key.respond_to?(:to_sym)
    value.is_a?(Hash) ? value : {}
  end

  def logical_metadata_value(source, *keys)
    return nil unless source.is_a?(Hash)

    keys.each do |key|
      raw = source[key]
      raw = source[key.to_sym] if raw.nil? && key.respond_to?(:to_sym)
      value = raw.to_s.strip.presence
      return value if value.present?
    end

    nil
  end
end
