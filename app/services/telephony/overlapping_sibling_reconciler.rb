# frozen_string_literal: true

# Reconciles an already-closed unanswered overlapping sibling leg (e.g. a
# separate-group or out-of-order no_answer leg that terminated before the
# winning operator's answer event arrived): merges its logical group, marks it
# answered_by_other_operator, removes any stray non-answered card, and clears
# callback markers referencing this leg.
class Telephony::OverlappingSiblingReconciler
  END_REASON = Telephony::SiblingLegCloser::END_REASON

  class << self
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
      route = metadata['metadata'].is_a?(Hash) ? metadata['metadata'].deep_dup : {}
      route['original_end_reason'] ||= sibling.end_reason if sibling.end_reason.present? && sibling.end_reason != END_REASON
      route['reconciled_from_terminal'] = true
      route['logical_call_key'] = group_key
      route['call_group_key'] = group_key
      route['logical_call_group_ref'] = group_ref
      route['answered_call_ref'] = owner.external_call_ref
      metadata['metadata'] = route

      sibling.update!(end_reason: END_REASON, duration_seconds: 0, metadata: metadata)
      true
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
