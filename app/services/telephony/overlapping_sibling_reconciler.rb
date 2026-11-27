# frozen_string_literal: true

# Reconciles an already-closed unanswered overlapping sibling leg (e.g. a
# separate-group or out-of-order no_answer leg that terminated before the
# winning operator's answer event arrived): merges its logical group, marks it
# answered_by_other_operator, removes any stray non-answered card, and clears
# callback markers referencing this leg.
class Telephony::OverlappingSiblingReconciler
  END_REASON = Telephony::SiblingLegCloser::END_REASON
  HEURISTIC_MEMBERSHIP = 'heuristic'
  ORIGINAL_MEMBERSHIP = 'original'
  CONFIRMED_PHYSICAL_ID_MEMBERSHIP = 'confirmed_physical_id'
  REASSIGN_STALE_ROUTE_KEYS = %w[logical_call_root_ref bridge_call_ref browser_terminal_report detached_from_ended_call_ref].freeze

  class << self
    def heuristically_reconciled?(session)
      return false if session.blank?

      route = session_route(session)
      membership = route['reconciled_group_membership'].to_s.strip
      return membership == HEURISTIC_MEMBERSHIP if membership.present?

      ActiveModel::Type::Boolean.new.cast(route['reconciled_from_terminal']) == true
    end

    def reconcile_leg!(sibling, owner)
      return if sibling.blank? || owner.blank? || sibling.id == owner.id

      group = { key: Telephony::SiblingLegGrouping.group_key(owner), ref: Telephony::SiblingLegGrouping.group_ref(owner) }
      route = session_route(sibling)
      membership = reconciled_group_membership(sibling, owner, route: route, group_key: group[:key], group_ref: group[:ref])
      return unless reconcilable_leg?(sibling, owner, route: route, membership: membership, group: group)

      owner_message_id = owner_voice_message_id(owner, excluding: sibling)
      updated = update_suppressed_sibling!(sibling, owner, group: group, membership: membership)
      cleaned = cleanup_suppressed_sibling!(sibling, owner, owner_message_id: owner_message_id)
      sibling if updated || cleaned
    end

    def cleanup_suppressed_sibling!(sibling, owner, owner_message_id: :lookup)
      return false if sibling.blank?

      resolved_id = owner_message_id == :lookup ? owner_voice_message_id(owner, excluding: sibling) : owner_message_id
      destroyed = destroy_stray_unanswered_voice_message!(
        sibling, owner_message_id: resolved_id, owner_conversation: owner&.conversation
      )
      cleared = Telephony::MissedCallCallbackTracker.clear_for_suppressed_missed_call!(sibling)
      destroyed || cleared
    end

    private

    def owner_voice_message_id(owner, excluding:)
      return if owner.blank?

      exact = owner.exact_voice_message
      return exact.id if exact.present?

      owner.logical_group_sessions.reject { |leg| leg.id == excluding.id }.filter_map(&:exact_voice_message).first&.id
    end

    def reconcilable_leg?(sibling, owner, route:, membership:, group:)
      if attached_to_other_owner?(sibling, owner, route: route)
        return heuristically_reconciled?(sibling) && membership == CONFIRMED_PHYSICAL_ID_MEMBERSHIP
      end
      return true unless membership == HEURISTIC_MEMBERSHIP
      return true if already_reconciled?(sibling, owner, group_key: group[:key], group_ref: group[:ref])

      !own_group_has_active_or_answered_sibling?(sibling, owner)
    end

    def attached_to_other_owner?(sibling, owner, route:)
      return false unless sibling.end_reason.to_s == END_REASON

      answered_ref = route['answered_call_ref'].to_s.strip
      answered_ref.present? && answered_ref != owner.external_call_ref
    end

    def own_group_has_active_or_answered_sibling?(sibling, owner)
      return false unless sibling.persisted?

      sibling.logical_group_sessions(window: Telephony::SiblingLegGrouping::LONG_RING_OWNER_WINDOW).any? do |member|
        member.id != sibling.id && member.id != owner.id && (!member.terminal? || member.answered_at.present?)
      end
    end

    def update_suppressed_sibling!(sibling, owner, group:, membership:)
      return false if already_reconciled?(sibling, owner, group_key: group[:key], group_ref: group[:ref])

      metadata = (sibling.metadata || {}).deep_dup
      switching_owner = attached_to_other_owner?(sibling, owner, route: session_route(sibling))
      metadata.delete('history_handoff') if switching_owner
      metadata['metadata'] = reconciled_route(sibling, owner, group: group, membership: membership, switching_owner: switching_owner)
      sibling.update!(end_reason: END_REASON, duration_seconds: 0, metadata: metadata)
      true
    end

    def reconciled_route(sibling, owner, group:, membership:, switching_owner: false)
      route = session_route(sibling).deep_dup
      route.except!(*REASSIGN_STALE_ROUTE_KEYS) if switching_owner
      route['original_end_reason'] ||= sibling.end_reason if sibling.end_reason.present? && sibling.end_reason != END_REASON
      route.merge(
        'reconciled_from_terminal' => true, 'reconciled_group_membership' => membership,
        'logical_call_key' => group[:key], 'call_group_key' => group[:key],
        'logical_call_group_ref' => group[:ref], 'answered_call_ref' => owner.external_call_ref
      )
    end

    def reconciled_group_membership(sibling, owner, route:, group_key:, group_ref:)
      same_owner = route['answered_call_ref'].to_s.strip == owner.external_call_ref
      existing = route['reconciled_group_membership'].to_s.strip
      return existing if same_owner && [HEURISTIC_MEMBERSHIP, ORIGINAL_MEMBERSHIP, CONFIRMED_PHYSICAL_ID_MEMBERSHIP].include?(existing)
      return ORIGINAL_MEMBERSHIP if original_group_member?(sibling, owner, route: route, group_key: group_key, group_ref: group_ref)
      return CONFIRMED_PHYSICAL_ID_MEMBERSHIP if Telephony::OverlappingAnsweredSiblingMatcher.matching_physical_call_id?(sibling, owner)

      HEURISTIC_MEMBERSHIP
    end

    def original_group_member?(sibling, owner, route:, group_key:, group_ref:)
      return false if ActiveModel::Type::Boolean.new.cast(route['reconciled_from_terminal']) == true

      same_group_key?(sibling, group_key) || same_group_ref?(sibling, owner, group_ref)
    end

    def same_group_key?(sibling, group_key) = group_key.present? && sibling.logical_call_key == group_key

    def same_group_ref?(sibling, owner, group_ref)
      sibling_refs = [sibling.logical_call_group_ref, sibling.external_call_ref].compact_blank
      owner_refs = [group_ref, owner.logical_call_group_ref].compact_blank
      sibling_refs.intersect?(owner_refs)
    end

    def session_route(session)
      top = session.metadata.is_a?(Hash) ? session.metadata : session.metadata.to_h
      route = top['metadata'] || top[:metadata]
      route.is_a?(Hash) ? route.deep_stringify_keys : {}
    end

    def already_reconciled?(sibling, owner, group_key:, group_ref:)
      route = sibling.metadata.to_h['metadata']
      sibling.end_reason.to_s == END_REASON &&
        sibling.duration_seconds.to_i.zero? &&
        route.is_a?(Hash) &&
        route['logical_call_key'] == group_key &&
        route['logical_call_group_ref'] == group_ref &&
        route['answered_call_ref'] == owner.external_call_ref
    end

    def destroy_stray_unanswered_voice_message!(sibling, owner_message_id:, owner_conversation: nil)
      message = stray_unanswered_voice_message_for(sibling, owner_conversation: owner_conversation)
      return false if message.blank? || message.id == owner_message_id

      msg_status = Telephony::CallSession.normalize_status(message_data(message)['status'])
      return false if %w[in_progress completed].include?(msg_status)

      message.destroy!
      true
    end

    def stray_unanswered_voice_message_for(sibling, owner_conversation: nil)
      exact = sibling.exact_voice_message
      return exact if exact.present?

      conversation_voice_message_for_ref(sibling.conversation || owner_conversation, sibling.external_call_ref)
    end

    def conversation_voice_message_for_ref(conversation, call_ref)
      return if conversation.blank?

      conversation.messages.voice_calls.order(created_at: :desc, id: :desc).detect do |msg|
        message_data(msg)['call_sid'] == call_ref
      end
    end

    def message_data(message)
      raw = message.content_attributes
      data = raw.is_a?(Hash) ? raw.deep_stringify_keys['data'] : nil
      data.is_a?(Hash) ? data : {}
    end
  end
end
