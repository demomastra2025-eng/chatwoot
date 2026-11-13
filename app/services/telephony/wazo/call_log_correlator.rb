# frozen_string_literal: true

class Telephony::Wazo::CallLogCorrelator
  WINDOW = 90.seconds
  PHYSICAL_FANOUT_START_SKEW = 15.seconds
  ANSWERED_AT_MAX_SKEW = 5.seconds

  def self.find(account:, inbox:, caller:, did:, **options)
    started_at = options[:started_at]
    normalized = normalized_endpoints(inbox, caller, did, started_at)
    return unless normalized

    evidence = correlation_evidence(options)
    matches = matching_candidates(account, inbox, options[:direction], normalized, evidence)
    select_correlated_session(matches, started_at)
  end

  def self.correlation_evidence(options)
    {
      started_at: options[:started_at], answered_at: options[:answered_at], ended_at: options[:ended_at],
      cdr_ref: options[:cdr_ref], conversation_id: options[:conversation_id],
      operator_extension: options[:operator_extension],
      exclude_cdr_sessions: options.fetch(:exclude_cdr_sessions, false)
    }
  end

  def self.normalized_endpoints(inbox, caller, did, started_at)
    return if inbox.blank? || caller.blank? || did.blank? || started_at.blank?

    normalized_caller = normalize(caller)
    normalized_did = normalize(did)
    [normalized_caller, normalized_did] if normalized_caller && normalized_did
  end

  def self.matching_candidates(account, inbox, direction, normalized, evidence)
    normalized_caller, normalized_did = normalized
    candidates = candidate_scope(account, inbox, direction, evidence).order(:id).limit(30).to_a
    candidates.select do |session|
      caller_matches?(session, normalized_caller, direction) &&
        did_matches?(session, normalized_did, direction) &&
        compatible_physical_call?(session, evidence)
    end
  end

  def self.candidate_scope(account, inbox, direction, evidence)
    started_at = evidence[:started_at]
    scope = account.telephony_call_sessions
                   .where(provider: 'wazo', inbox_id: inbox.id, direction: direction)
                   .where('COALESCE(started_at, created_at) BETWEEN ? AND ?', started_at - WINDOW, started_at + WINDOW)
    evidence[:exclude_cdr_sessions] ? scope.where.not("external_call_ref LIKE 'wazo:cdr:%'") : scope
  end

  def self.caller_matches?(session, normalized_caller, direction)
    session_caller = direction == 'inbound' ? session.from_number : session.to_number
    normalize(session_caller) == normalized_caller
  end

  def self.select_correlated_session(matches, started_at)
    return if matches.empty?

    groups = matches.group_by { |session| session.canonical_logical_call_key.presence || "session:#{session.id}" }
    return preferred_group_session(matches) if groups.size > 1 && simultaneous_browser_fanout_groups?(matches, started_at)
    return unless groups.one?

    preferred_group_session(groups.values.first)
  end

  def self.did_matches?(session, normalized_did, direction)
    session_did = direction == 'inbound' ? session.to_number : session.from_number
    normalized_session_did = normalize(session_did)
    return true if normalized_session_did == normalized_did

    binding = session.number_binding || session.inbox&.telephony_number_binding
    return normalize(binding&.phone_number) == normalized_did unless direction == 'inbound'

    inbound_default_did_matches?(session, normalized_session_did, binding, normalized_did)
  end

  def self.inbound_default_did_matches?(session, normalized_session_did, binding, normalized_did)
    return false unless binding&.bound_number?(normalized_did)

    did_source = session.metadata.to_h.dig('metadata', 'to_number_source')
    did_source == 'binding_default' || normalized_session_did.blank?
  end

  def self.compatible_physical_call?(session, evidence)
    route_meta = session.metadata.to_h['metadata'].to_h
    conv_match = conversation_id_decision(route_meta, evidence[:conversation_id])
    return conv_match unless conv_match.nil?
    return true if same_cdr_ref?(route_meta, evidence[:cdr_ref])

    if cdr_session?(session)
      compatible_cdr_only_session?(session, evidence)
    else
      compatible_browser_session?(session, route_meta, evidence)
    end
  end

  def self.conversation_id_decision(route_meta, conversation_id)
    existing_conv = route_meta['wazo_conversation_id'].to_s.strip.presence
    incoming_conv = conversation_id.to_s.strip.presence
    return if existing_conv.blank? || incoming_conv.blank?

    existing_conv == incoming_conv
  end

  def self.same_cdr_ref?(route_meta, cdr_ref)
    existing_cdr_ref = route_meta['wazo_cdr_ref'].to_s.strip.presence
    existing_cdr_ref.present? && cdr_ref.present? && existing_cdr_ref == cdr_ref
  end

  def self.cdr_session?(session)
    session.external_call_ref.to_s.start_with?('wazo:cdr:')
  end

  # Two distinct CDR IDs NEVER merge onto a `wazo:cdr:*` session without matching non-blank `wazo_conversation_id`.
  def self.compatible_cdr_only_session?(session, evidence)
    evidence[:cdr_ref].blank? && compatible_call_timing?(session, evidence)
  end

  def self.compatible_browser_session?(session, route_meta, evidence)
    return false unless compatible_call_timing?(session, evidence)
    return true if route_meta['wazo_cdr_ref'].blank?
    return false if route_meta['wazo_conversation_id'].to_s.strip.present? || evidence[:conversation_id].to_s.strip.present?

    distinct_operator_hop?(route_meta, evidence[:operator_extension])
  end

  def self.compatible_call_timing?(session, evidence)
    started_at = evidence[:started_at]
    return false if started_at_or_after_terminal_end?(session, started_at)
    return false if ended_at_or_before_session_start?(session, evidence[:ended_at])

    within_start_skew?(session, started_at) && compatible_answer_timestamps?(session, evidence)
  end

  def self.started_at_or_after_terminal_end?(session, started_at)
    session.terminal? && session.ended_at.present? && started_at.present? && started_at >= session.ended_at
  end

  def self.ended_at_or_before_session_start?(session, ended_at)
    session_start = session.started_at || session.created_at
    ended_at.present? && session_start.present? && ended_at <= session_start
  end

  def self.compatible_answer_timestamps?(session, evidence)
    session_answer = session.answered_at
    cdr_answer = evidence[:answered_at]
    return true if session_answer.blank? || cdr_answer.blank?
    return false if evidence[:ended_at].present? && session_answer > evidence[:ended_at]
    return false if session.ended_at.present? && cdr_answer > session.ended_at

    (session_answer - cdr_answer).abs <= ANSWERED_AT_MAX_SKEW
  end

  def self.within_start_skew?(session, started_at)
    session_start = session.started_at || session.created_at
    session_start.present? && started_at.present? && (session_start - started_at).abs <= PHYSICAL_FANOUT_START_SKEW
  end

  def self.distinct_operator_hop?(route_meta, operator_extension)
    ext = operator_extension.to_s.strip.presence
    return false if ext.blank?

    existing_exts = Array(route_meta['wazo_cdr_extensions']).map(&:to_s).compact_blank
    existing_exts.exclude?(ext)
  end

  def self.simultaneous_browser_fanout_groups?(matches, started_at)
    return false unless matches.all? { |s| browser_fanout_leg?(s, started_at) }

    profile_ids = matches.filter_map { |s| leg_profile_id(s) }
    profile_ids.size == matches.size && profile_ids.uniq.size == matches.size
  end

  def self.browser_fanout_leg?(session, started_at)
    session.metadata.to_h.dig('metadata', 'wazo_cdr_ref').blank? &&
      session.external_call_ref.to_s.include?(':janus:') &&
      within_start_skew?(session, started_at)
  end

  def self.leg_profile_id(session)
    meta = session.metadata.to_h['metadata'].to_h
    meta['target_sip_profile_id'] || meta['telephony_sip_profile_id']
  end

  def self.preferred_group_session(sessions)
    answered = sessions.select { |s| s.answered_at.present? }.min_by(&:id)
    answered || sessions.first.canonical_logical_call_session
  end

  def self.normalize(value)
    Telephony::NumberBinding.normalize_phone_number(value)
  end
end
