# frozen_string_literal: true

class Telephony::Wazo::CallLogCorrelator
  WINDOW = 90.seconds
  PHYSICAL_FANOUT_START_SKEW = 15.seconds
  BROWSER_END_SKEW = 5.seconds

  # rubocop:disable Metrics/ParameterLists,Metrics/AbcSize,Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
  def self.find(account:, inbox:, caller:, did:, direction:, started_at:, ended_at: nil, cdr_ref: nil,
                conversation_id: nil, operator_extension: nil)
    return if inbox.blank? || caller.blank? || did.blank? || started_at.blank?

    normalized_caller = normalize(caller)
    normalized_did = normalize(did)
    return unless normalized_caller && normalized_did

    candidates = account.telephony_call_sessions.where(provider: 'wazo', inbox_id: inbox.id, direction: direction)
                        .where('COALESCE(started_at, created_at) BETWEEN ? AND ?', started_at - WINDOW, started_at + WINDOW)
                        .order(:id).limit(30).to_a
    matches = candidates.select do |session|
      session_caller = direction == 'inbound' ? session.from_number : session.to_number
      next false unless normalize(session_caller) == normalized_caller
      next false unless did_matches?(session, normalized_did, direction)

      compatible_physical_call?(
        session,
        started_at: started_at,
        ended_at: ended_at,
        cdr_ref: cdr_ref,
        conversation_id: conversation_id,
        operator_extension: operator_extension
      )
    end
    return if matches.empty?

    groups = matches.group_by { |session| session.canonical_logical_call_key.presence || "session:#{session.id}" }
    return preferred_group_session(matches) if groups.size > 1 && simultaneous_browser_fanout_groups?(matches, started_at)
    return unless groups.one?

    preferred_group_session(groups.values.first)
  end
  # rubocop:enable Metrics/ParameterLists,Metrics/AbcSize,Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity

  def self.did_matches?(session, normalized_did, direction)
    session_did = direction == 'inbound' ? session.to_number : session.from_number
    normalized_session_did = normalize(session_did)
    return true if normalized_session_did == normalized_did

    binding = session.number_binding || session.inbox&.telephony_number_binding
    if direction == 'inbound'
      did_source = session.metadata.to_h.dig('metadata', 'to_number_source')
      return true if (did_source == 'binding_default' || normalized_session_did.blank?) && binding&.bound_number?(normalized_did)

      false
    else
      bound_did = binding&.phone_number
      normalize(bound_did) == normalized_did
    end
  end

  # rubocop:disable Metrics/AbcSize,Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
  def self.compatible_physical_call?(session, started_at:, ended_at:, cdr_ref:, conversation_id:, operator_extension:)
    route_meta = session.metadata.to_h['metadata'].to_h
    existing_cdr_ref = route_meta['wazo_cdr_ref'].presence
    session_start = session.started_at || session.created_at

    if existing_cdr_ref.present? && cdr_ref.present?
      return true if existing_cdr_ref == cdr_ref

      existing_conv = route_meta['wazo_conversation_id'].to_s.presence
      incoming_conv = conversation_id.to_s.presence
      return true if existing_conv.present? && incoming_conv.present? && existing_conv == incoming_conv
      return false if existing_conv.present? && incoming_conv.present? && existing_conv != incoming_conv

      return false if session_start.blank? || (session_start - started_at).abs > PHYSICAL_FANOUT_START_SKEW

      if ended_at.present? && session.ended_at.present?
        overlap_start = [started_at, session_start].max
        overlap_end = [ended_at, session.ended_at].min + 2.seconds
        return false if overlap_start > overlap_end
      end

      existing_exts = Array(route_meta['wazo_cdr_extensions']).map(&:to_s).compact_blank
      return false if operator_extension.present? && existing_exts.any? && existing_exts.include?(operator_extension.to_s)
    else
      return false if session.ended_at.present? && session.ended_at < (started_at - BROWSER_END_SKEW)
      return false if ended_at.present? && session_start.present? && session_start > (ended_at + PHYSICAL_FANOUT_START_SKEW)
    end
    true
  end
  # rubocop:enable Metrics/AbcSize,Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity

  def self.simultaneous_browser_fanout_groups?(matches, started_at)
    return false unless matches.all? { |s| s.metadata.to_h.dig('metadata', 'wazo_cdr_ref').blank? && s.external_call_ref.to_s.include?(':janus:') }
    return false unless matches.all? { |s| ((s.started_at || s.created_at) - started_at).abs <= PHYSICAL_FANOUT_START_SKEW }

    profile_ids = matches.filter_map do |s|
      meta = s.metadata.to_h['metadata'].to_h
      meta['target_sip_profile_id'] || meta['telephony_sip_profile_id']
    end
    profile_ids.size == matches.size && profile_ids.uniq.size == matches.size
  end

  def self.preferred_group_session(sessions)
    answered = sessions.select { |s| s.answered_at.present? }.min_by(&:id)
    answered || sessions.first.canonical_logical_call_session
  end

  def self.normalize(value)
    Telephony::NumberBinding.normalize_phone_number(value)
  end
end
