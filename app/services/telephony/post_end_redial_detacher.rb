# frozen_string_literal: true

# Retroactively detaches heuristic post-answer sibling legs suppressed as
# `answered_by_other_operator` once the answered call's delayed completion
# reveals `owner.ended_at <= leg.started_at`.
class Telephony::PostEndRedialDetacher
  END_REASON = Telephony::SiblingLegCloser::END_REASON
  LONG_RING_WINDOW = Telephony::SiblingLegGrouping::LONG_RING_OWNER_WINDOW
  PHYSICAL_KEYS = Telephony::SiblingLegGrouping::PHYSICAL_CALL_ID_KEYS
  STALE_ROUTE_KEYS = %w[answered_call_ref logical_call_root_ref bridge_call_ref browser_terminal_report
                        original_end_reason reconciled_from_terminal reconciled_group_membership].freeze
  TERMINAL_EVENT_TYPES = {
    'no_answer' => 'operator_no_answer', 'missed' => 'missed', 'cancelled' => 'caller_hangup',
    'rejected' => 'rejected', 'busy' => 'busy', 'failed' => 'operator_failed'
  }.freeze

  class << self
    def record_browser_terminal_report!(call_session, status:, reason:, ended_at:, ended_by:)
      return false unless recordable_suppressed_terminal?(call_session, status)

      metadata = (call_session.metadata || {}).deep_dup.deep_stringify_keys
      route = metadata['metadata'].is_a?(Hash) ? metadata['metadata'].deep_dup : {}
      return false if route['browser_terminal_report'].is_a?(Hash)

      route['browser_terminal_report'] = build_terminal_report(status, reason, ended_at, ended_by)
      call_session.update!(metadata: metadata.merge('metadata' => route))
      true
    end

    def detach!(owner)
      return [] unless eligible_owner?(owner)

      group_legs = owner_group_legs(owner)
      ids = owner_physical_ids(owner, group_legs)
      candidates = suppressed_post_end_candidates(owner, group_legs: group_legs, owner_ids: ids)
      return [] if candidates.empty?

      partition_detached_groups(candidates).flat_map { |group| detach_group!(group, owner, owner_ids: ids) }
    end

    def finalize!(entries)
      Array(entries).each do |entry|
        finalize_entry!(entry)
      rescue StandardError => e
        Rails.logger.warn("TELEPHONY_POST_END_REDIAL_FINALIZE_FAILED call_ref=#{entry[:session]&.external_call_ref} error=#{e.class}: #{e.message}")
      end
    end

    private

    def build_terminal_report(status, reason, ended_at, ended_by)
      { 'status' => Telephony::CallSession.normalize_status(status) || 'no_answer', 'reason' => reason.presence || 'remote_hangup',
        'ended_at' => (ended_at || Time.current).iso8601(3), 'ended_by' => ended_by.presence || 'caller' }
    end

    def recordable_suppressed_terminal?(session, status)
      session&.end_reason.to_s == END_REASON &&
        Telephony::CallSession::UNANSWERED_TERMINAL_STATUSES.include?(Telephony::CallSession.normalize_status(status).to_s)
    end

    def eligible_owner?(owner)
      owner&.terminal? && owner.ended_at.present? && owner.answered_at.present? &&
        Telephony::SiblingLegGrouping.applies?(provider: owner.provider, direction: owner.direction)
    end

    def owner_group_legs(owner) = (owner.logical_group_sessions(window: LONG_RING_WINDOW) + answered_ref_candidates(owner)).uniq(&:id)

    def owner_physical_ids(owner, legs = owner_group_legs(owner))
      Telephony::OverlappingAnsweredSiblingMatcher.confirmed_group_physical_call_ids(legs, owner: owner)
    end

    def suppressed_post_end_candidates(owner, group_legs: owner_group_legs(owner), owner_ids: nil)
      group_legs.select { |leg| post_end_redial_candidate?(leg, owner, owner_ids: owner_ids) }
                .sort_by { |leg| [session_start(leg) || Time.zone.at(0), leg.id] }
    end

    def answered_ref_candidates(owner)
      return [] if owner.inbox_id.blank?

      Telephony::CallSession.where(
        account_id: owner.account_id, inbox_id: owner.inbox_id, provider: owner.provider, direction: 'inbound', end_reason: END_REASON
      ).where("metadata -> 'metadata' ->> 'answered_call_ref' = ?", owner.external_call_ref).to_a
    end

    def post_end_redial_candidate?(leg, owner, owner_ids: nil)
      return false unless suppressed_unanswered_sibling?(leg, owner)
      return false if matching_owner_physical_id?(leg, owner, owner_ids)

      (leg_start = session_start(leg)).present? && leg_start >= owner.ended_at
    end

    def matching_owner_physical_id?(leg, owner, ids) = (id = leg_physical_id(leg)).present? && (ids || owner_physical_ids(owner)).include?(id)

    def suppressed_unanswered_sibling?(leg, owner)
      return false if leg.id == owner.id || leg.answered_at.present? || leg.end_reason.to_s != END_REASON

      (answered_ref = leg_route(leg)['answered_call_ref'].to_s.strip.presence).blank? || answered_ref == owner.external_call_ref
    end

    def partition_detached_groups(candidates) = Telephony::PostEndRedialDetacher::GroupPartitioner.partition(candidates)

    def detach_group!(group, owner, owner_ids: nil)
      Telephony::PostEndRedialDetacher::ConfirmedGroupFinder.detach_group!(group, owner: owner, owner_ids: owner_ids)
    end

    def detach_leg!(leg, owner, group_key:, group_ref:, owner_ids: nil)
      leg.lock!
      return unless post_end_redial_candidate?(leg, owner, owner_ids: owner_ids)

      terminal_report = extract_terminal_report(leg)
      leg.update!(
        status: 'ringing', ended_at: nil, ended_by: nil, end_reason: nil, duration_seconds: nil,
        last_event_at: session_start(leg), metadata: detached_metadata(leg, owner, group_key: group_key, group_ref: group_ref)
      )
      { session: leg, state: terminal_report ? :terminal : :ringing, terminal_report: terminal_report }
    end

    def extract_terminal_report(leg)
      route = leg_route(leg)
      return route['browser_terminal_report'] if route['browser_terminal_report'].is_a?(Hash)
      return unless preserved_terminal_report?(leg, route)

      build_terminal_report(leg.canonical_status, route['original_end_reason'], leg.ended_at || session_start(leg), leg.ended_by)
    end

    def preserved_terminal_report?(leg, route)
      route['original_end_reason'].present? || route['reconciled_from_terminal'] || (leg.ended_by.present? && leg.ended_by != 'system')
    end

    def detached_metadata(leg, owner, group_key:, group_ref:)
      metadata = (leg.metadata || {}).deep_dup.deep_stringify_keys
      route = (metadata['metadata'].is_a?(Hash) ? metadata['metadata'].deep_dup : {}).merge(
        'logical_call_key' => group_key, 'call_group_key' => group_key, 'logical_call_group_ref' => group_ref,
        'detached_from_ended_call_ref' => owner.external_call_ref
      )
      route['source'] = 'browser_janus_sip' if route['source'] == END_REASON
      route.except!(*STALE_ROUTE_KEYS)
      metadata.except('history_handoff').merge('metadata' => route)
    end

    def finalize_entry!(entry)
      return if (session = entry[:session]&.reload).blank?
      return cleanup_reattached_answered!(session, entry[:target_owner]) if entry[:state] == :reattached_answered
      return reingest_terminal_redial!(session, entry[:terminal_report]) if entry[:state] == :terminal

      broadcast_restored_incoming!(session) if entry[:state] == :ringing
    end

    def cleanup_reattached_answered!(session, target) = Telephony::OverlappingSiblingReconciler.cleanup_suppressed_sibling!(session, target)

    def reingest_terminal_redial!(session, report)
      status = Telephony::CallSession.normalize_status(report['status']) || 'no_answer'
      event_type = TERMINAL_EVENT_TYPES.fetch(status, 'operator_no_answer')
      ended_at = report['ended_at'].presence || Time.current.iso8601(3)
      key = "detached_redial:#{session.external_call_ref}"
      payload = { account_id: session.account_id, call_ref: session.external_call_ref, provider: session.provider,
                  event: event_type, event_type: event_type, event_key: key, event_id: key, status: status,
                  direction: 'inbound', occurred_at: ended_at, ended_at: ended_at, ended_by: report['ended_by'].presence || 'caller',
                  end_reason: report['reason'].presence || 'remote_hangup', metadata: { detached_post_end_redial: true } }
      Telephony::EventsIngestionService.new(payload: payload).perform
    end

    def broadcast_restored_incoming!(session)
      return unless session.canonical_status == 'ringing' && !session.terminal?

      tokens = operator_pubsub_tokens(session)
      return if tokens.blank? || !mark_restored_incoming_broadcast!(session)

      event = { event: 'voice_call.incoming', data: restored_incoming_payload(session) }
      tokens.each { |token| ActionCable.server.broadcast(token, event) }
    end

    def mark_restored_incoming_broadcast!(session)
      session.with_lock do
        session.reload
        return false if session.terminal? || session.canonical_status != 'ringing' || session.metadata.to_h['fast_incoming_broadcast'].present?

        marker = { 'event' => 'voice_call.incoming', 'event_key' => "detached_redial_incoming:#{session.external_call_ref}",
                   'created_at' => Time.current.iso8601 }
        session.update!(metadata: (session.metadata || {}).deep_dup.deep_stringify_keys.merge('fast_incoming_broadcast' => marker))
        true
      end
    end

    def operator_pubsub_tokens(session)
      route = leg_route(session)
      profile_ids = Array.wrap(route['operator_candidate_sip_profile_ids']) + [route['target_sip_profile_id'], route['telephony_sip_profile_id']]
      user_ids = Array.wrap(route['operator_candidate_user_ids']) + [route['target_user_id']] +
                 session.account.telephony_sip_profiles.where(id: profile_ids.compact_blank).pluck(:user_id)
      session.account.users.where(id: user_ids.compact_blank.map(&:to_i).uniq).filter_map(&:pubsub_token).uniq
    end

    def restored_incoming_payload(session)
      route = leg_route(session)
      key = session.logical_call_key
      sip_profile_id = route['target_sip_profile_id'] || route['telephony_sip_profile_id']
      { account_id: session.account_id, inbox_id: session.inbox_id, provider: session.provider, call_sid: session.external_call_ref,
        callSid: session.external_call_ref, call_ref: session.external_call_ref, logical_call_key: key, logicalCallKey: key,
        call_group_key: key, callGroupKey: key, status: 'ringing', call_direction: 'inbound', direction: 'inbound',
        conversation_id: session.conversation&.display_id, conversation_display_id: session.conversation&.display_id,
        conversation_db_id: session.conversation_id, contact_id: session.contact_id, sender_id: session.contact_id,
        from_number: session.from_number, to_number: session.to_number, sip_profile_id: sip_profile_id, sipProfileId: sip_profile_id,
        janus_call_ref: route['janus_call_ref'], janusCallRef: route['janus_call_ref'],
        janus_session_key: route['janus_session_key'], janusSessionKey: route['janus_session_key'] }.compact
    end

    def leg_route(leg) = (route = leg.metadata.to_h['metadata']).is_a?(Hash) ? route.deep_stringify_keys : {}
    def leg_profile_id(leg) = (leg_route(leg)['target_sip_profile_id'].presence || leg_route(leg)['telephony_sip_profile_id'].presence)&.to_s
    def leg_physical_id(leg) = leg_route(leg).values_at(*PHYSICAL_KEYS).filter_map { |v| v.to_s.strip.presence }.first
    def session_start(leg) = leg.started_at || leg.created_at

    def leg_ring_interval(leg)
      start_time = session_start(leg)
      return if start_time.blank?

      report = extract_terminal_report(leg)
      end_time = report ? parse_interval_time(report['ended_at']) : nil
      [start_time, end_time ? [start_time, end_time].max : nil]
    end

    def parse_interval_time(value)
      value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone) ? value : (Time.zone.parse(value.to_s) if value.present?)
    rescue ArgumentError then nil
    end
  end
end
