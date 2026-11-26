# frozen_string_literal: true

# Re-attaches detached post-end redial legs into an already-existing confirmed
# answered or terminal-unanswered sibling group, and finalizes terminal-unanswered
# reattachments without emitting duplicate missed-call cards or reopening callbacks
# already resolved by a newer answered call.
class Telephony::PostEndRedialDetacher::Reattacher
  END_REASON = Telephony::SiblingLegCloser::END_REASON
  LONG_RING_WINDOW = Telephony::SiblingLegGrouping::LONG_RING_OWNER_WINDOW

  class << self
    def reattach_answered_group!(group, owner:, target_owner:, owner_ids: nil)
      group_ids = {
        key: Telephony::SiblingLegGrouping.group_key(target_owner),
        ref: Telephony::SiblingLegGrouping.group_ref(target_owner)
      }
      group.filter_map do |leg|
        reattach_answered_leg!(leg, owner: owner, target_owner: target_owner, group: group_ids, owner_ids: owner_ids)
      end
    end

    def reattach_terminal_unanswered_group!(group, owner:, target_session:, owner_ids: nil)
      group_ids = {
        key: Telephony::SiblingLegGrouping.group_key(target_session),
        ref: Telephony::SiblingLegGrouping.group_ref(target_session)
      }
      group.filter_map do |leg|
        reattach_terminal_unanswered_leg!(leg, owner: owner, target_session: target_session, group: group_ids, owner_ids: owner_ids)
      end
    end

    def finalize!(session, entry)
      if entry[:state] == :reattached_answered
        Telephony::OverlappingSiblingReconciler.cleanup_suppressed_sibling!(session, entry[:target_owner])
      elsif entry[:state] == :reattached_terminal_unanswered
        finalize_terminal_unanswered!(session, target_session: entry[:target_session], report: entry[:terminal_report])
      end
    end

    def finalize_terminal_unanswered!(session, target_session:, report:)
      target = target_session&.reload
      return reingest_missing_card!(session, report) if target.blank?

      existing_msg = target_group_voice_message(target, excluding: session)
      if existing_msg.present?
        cleanup_stray_card!(session, target, existing_msg)
      elsif report.present?
        reingest_missing_card!(session, report)
        target.reload
        existing_msg = target_group_voice_message(target) || session.reload.exact_voice_message
      end

      callback_session = target.conversation.present? ? target : session.reload
      sync_terminal_group_callback!(callback_session, existing_msg)
    end

    def reattached_attributes(leg, target_owner:, report:, base_metadata:)
      {
        status: reattached_status(leg, report),
        ended_at: reattached_ended_at(leg, report),
        ended_by: report&.fetch('ended_by', nil).presence || leg.ended_by || 'caller',
        end_reason: END_REASON,
        duration_seconds: 0,
        metadata: reattached_answered_metadata(leg, target_owner: target_owner, report: report, base_metadata: base_metadata)
      }
    end

    private

    def reattach_answered_leg!(leg, owner:, target_owner:, group:, owner_ids: nil)
      leg.lock!
      return unless detacher_candidate?(leg, owner, owner_ids: owner_ids)

      base_meta = detacher_metadata(leg, owner, group: group)
      report = detacher_terminal_report(leg)
      leg.update!(reattached_attributes(leg, target_owner: target_owner, report: report, base_metadata: base_meta))
      { session: leg, state: :reattached_answered, target_owner: target_owner }
    end

    def reattach_terminal_unanswered_leg!(leg, owner:, target_session:, group:, owner_ids: nil)
      leg.lock!
      return unless detacher_candidate?(leg, owner, owner_ids: owner_ids)

      report = detacher_terminal_report(leg)
      if report.blank?
        return Telephony::PostEndRedialDetacher.send(
          :detach_leg!, leg, owner, group_key: group[:key], group_ref: group[:ref], owner_ids: owner_ids
        )
      end

      base_meta = detacher_metadata(leg, owner, group: group)
      leg.update!(reattached_terminal_unanswered_attributes(leg, target_session: target_session, report: report, base_metadata: base_meta))
      { session: leg, state: :reattached_terminal_unanswered, target_session: target_session, terminal_report: report }
    end

    def reattached_terminal_unanswered_attributes(leg, target_session:, report:, base_metadata:)
      attrs = {
        status: reattached_status(leg, report),
        ended_at: reattached_ended_at(leg, report),
        ended_by: report['ended_by'].presence || leg.ended_by || 'caller',
        end_reason: restored_terminal_end_reason(report),
        duration_seconds: 0,
        metadata: reattached_terminal_unanswered_metadata(base_metadata)
      }
      attrs[:conversation_id] = target_session.conversation_id if leg.conversation_id.blank? && target_session.conversation_id.present?
      attrs[:contact_id] = target_session.contact_id if leg.contact_id.blank? && target_session.contact_id.present?
      attrs
    end

    def restored_terminal_end_reason(report)
      reason = report['reason'].to_s.strip.presence
      reason && reason != END_REASON ? reason : 'remote_hangup'
    end

    def reattached_terminal_unanswered_metadata(base_metadata)
      route = base_metadata['metadata'].merge(
        'reconciled_group_membership' => Telephony::OverlappingSiblingReconciler::CONFIRMED_PHYSICAL_ID_MEMBERSHIP
      )
      base_metadata.merge('metadata' => route)
    end

    def reattached_status(leg, report)
      return leg.status if report.blank?

      Telephony::CallSession.normalize_status(report['status']) || 'no_answer'
    end

    def reattached_ended_at(leg, report)
      parsed = report ? Telephony::PostEndRedialDetacher.send(:parse_interval_time, report['ended_at']) : nil
      parsed || leg.ended_at || leg.started_at || leg.created_at
    end

    def reattached_answered_metadata(leg, target_owner:, report:, base_metadata:)
      route = base_metadata['metadata'].merge(
        'answered_call_ref' => target_owner.external_call_ref,
        'reconciled_from_terminal' => report.present?,
        'reconciled_group_membership' => reattached_membership(leg, target_owner)
      )
      orig_reason = report&.fetch('reason', nil).presence
      route['original_end_reason'] = orig_reason if orig_reason.present? && orig_reason != END_REASON
      base_metadata.merge('metadata' => route)
    end

    def reattached_membership(leg, target_owner)
      if Telephony::OverlappingAnsweredSiblingMatcher.matching_physical_call_id?(leg, target_owner)
        Telephony::OverlappingSiblingReconciler::CONFIRMED_PHYSICAL_ID_MEMBERSHIP
      else
        Telephony::OverlappingSiblingReconciler::HEURISTIC_MEMBERSHIP
      end
    end

    def target_group_voice_message(target, excluding: nil)
      exact = target.exact_voice_message
      return exact if exact.present?

      target.logical_group_sessions(window: LONG_RING_WINDOW)
            .reject { |leg| excluding.present? && leg.id == excluding.id }
            .filter_map(&:exact_voice_message)
            .first
    end

    def cleanup_stray_card!(session, target, existing_msg)
      Telephony::OverlappingSiblingReconciler.send(
        :destroy_stray_unanswered_voice_message!,
        session, owner_message_id: existing_msg.id, owner_conversation: target.conversation
      )
    end

    def reingest_missing_card!(session, report)
      Telephony::PostEndRedialDetacher.send(:reingest_terminal_redial!, session, report) if report.present?
    end

    def sync_terminal_group_callback!(call_session, existing_msg)
      return if call_session.conversation.blank?
      return unless Telephony::MissedCallCallbackTracker.pending_callback_for?(call_session)

      unless Telephony::MissedCallCallbackTracker.waiting_for_callback?(call_session.conversation)
        Telephony::MissedCallCallbackTracker.sync_for_call_session!(call_session)
      end
      mark_voice_message_waiting_for_callback!(existing_msg)
    end

    def mark_voice_message_waiting_for_callback!(message)
      return if message.blank?

      raw = message.content_attributes
      attrs = raw.is_a?(Hash) ? raw.deep_dup.deep_stringify_keys : {}
      data = attrs['data'].is_a?(Hash) ? attrs['data'] : {}
      return if data['waiting_for_callback'] == true

      data['waiting_for_callback'] = true
      message.update!(content_attributes: attrs.merge('data' => data))
    end

    def detacher_candidate?(leg, owner, owner_ids:)
      Telephony::PostEndRedialDetacher.send(:post_end_redial_candidate?, leg, owner, owner_ids: owner_ids)
    end

    def detacher_metadata(leg, owner, group:)
      Telephony::PostEndRedialDetacher.send(:detached_metadata, leg, owner, group_key: group[:key], group_ref: group[:ref])
    end

    def detacher_terminal_report(leg)
      Telephony::PostEndRedialDetacher.send(:extract_terminal_report, leg)
    end
  end
end
