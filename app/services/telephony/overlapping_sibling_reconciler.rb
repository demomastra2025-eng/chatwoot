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

      group_key = Telephony::SiblingLegGrouping.group_key(owner)
      group_ref = Telephony::SiblingLegGrouping.group_ref(owner)
      owner_message_id = owner.logical_group_voice_message&.id

      updated = update_suppressed_sibling!(sibling, owner, group_key: group_key, group_ref: group_ref)
      destroyed = destroy_stray_unanswered_voice_message!(
        sibling, owner_message_id: owner_message_id, owner_conversation: owner.conversation
      )
      cleared = Telephony::MissedCallCallbackTracker.clear_for_suppressed_missed_call!(sibling)
      sibling if [updated, destroyed, cleared].any?
    end

    private

    def update_suppressed_sibling!(sibling, owner, group_key:, group_ref:)
      return false if already_reconciled?(sibling, owner, group_key: group_key, group_ref: group_ref)

      metadata = (sibling.metadata || {}).deep_dup
      metadata['metadata'] = reconciled_route(sibling, owner, group_key: group_key, group_ref: group_ref)
      sibling.update!(end_reason: END_REASON, duration_seconds: 0, metadata: metadata)
      true
    end

    def reconciled_route(sibling, owner, group_key:, group_ref:)
      route = session_route(sibling).deep_dup
      membership = reconciled_group_membership(sibling, owner, route: route, group_key: group_key, group_ref: group_ref)
      route['original_end_reason'] ||= sibling.end_reason if sibling.end_reason.present? && sibling.end_reason != END_REASON
      route.merge(
        'reconciled_from_terminal' => true, 'reconciled_group_membership' => membership,
        'logical_call_key' => group_key, 'call_group_key' => group_key,
        'logical_call_group_ref' => group_ref, 'answered_call_ref' => owner.external_call_ref
      )
    end

    def reconciled_group_membership(sibling, owner, route:, group_key:, group_ref:)
      existing = route['reconciled_group_membership'].to_s.strip
      return existing if [HEURISTIC_MEMBERSHIP, ORIGINAL_MEMBERSHIP].include?(existing)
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
