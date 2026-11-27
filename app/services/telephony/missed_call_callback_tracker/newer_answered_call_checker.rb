# frozen_string_literal: true

# Checks whether an unanswered inbound call group has already been superseded by
# a newer answered call for the same contact/conversation so delayed detaches or
# re-ingestions never re-open waiting_for_callback.
class Telephony::MissedCallCallbackTracker::NewerAnsweredCallChecker
  ANSWERED_STATUSES = Telephony::MissedCallCallbackTracker::ANSWERED_STATUSES
  SUPPRESSED_END_REASON = Telephony::SiblingLegCloser::END_REASON

  class << self
    def resolved?(call_session)
      account = call_session&.account
      return false if account.blank?

      group = logical_group(call_session)
      missed_start, missed_end = missed_bounds(group)
      scope = contact_scope(account, call_session)
      return false if missed_start.blank? || scope.blank?

      newer_answered_exists?(scope, exclude_ids: group.filter_map(&:id), missed_start: missed_start, missed_end: missed_end)
    end

    private

    def logical_group(call_session)
      call_session.respond_to?(:logical_group_sessions) ? Array(call_session.logical_group_sessions) : [call_session]
    end

    def missed_bounds(group)
      missed_start = group.filter_map { |session| session.started_at || session.created_at }.min
      missed_end = group.filter_map { |session| session.ended_at || session.started_at || session.created_at }.max
      [missed_start, [missed_end, missed_start].compact.max]
    end

    def contact_scope(account, call_session)
      cid = call_session.contact_id || call_session.conversation&.contact_id
      if cid.blank?
        return call_session.conversation_id.present? ? account.telephony_call_sessions.where(conversation_id: call_session.conversation_id) : nil
      end

      conv_ids = account.conversations.where(contact_id: cid).select(:id)
      account.telephony_call_sessions.where(contact_id: cid).or(account.telephony_call_sessions.where(conversation_id: conv_ids))
    end

    def newer_answered_exists?(scope, exclude_ids:, missed_start:, missed_end:)
      scope = scope.where.not(id: exclude_ids) if exclude_ids.present?
      scope.where(status: ANSWERED_STATUSES)
           .where('end_reason IS NULL OR end_reason != ?', SUPPRESSED_END_REASON)
           .where('answered_at >= ?', missed_start)
           .exists?(['ended_at IS NULL OR ended_at >= ?', missed_end])
    end
  end
end
