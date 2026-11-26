# frozen_string_literal: true

# Matches an unanswered inbound browser SIP leg (e.g. a late ring-group / re-ring
# leg arriving right around or shortly after another operator answered) to the
# overlapping answered sibling call from the same caller on the same channel.
#
# Strict temporal bounds ensure genuine missed calls that ended BEFORE a separate
# answered call started, or that arrived AFTER a completed call ended, are NEVER
# matched or suppressed.
class Telephony::OverlappingAnsweredSiblingMatcher
  OVERLAP_GRACE = 30.seconds
  CLOCK_SKEW = 2.seconds
  UNANSWERED_TERMINAL_STATUSES = Telephony::CallSession::UNANSWERED_TERMINAL_STATUSES
  ANSWERED_STATUSES = %w[in_progress completed].freeze

  class << self
    def unanswered_candidate?(session)
      return false if session.blank?
      return false unless per_operator_inbound?(session)
      return false if session.answered_at.present?
      return false unless UNANSWERED_TERMINAL_STATUSES.include?(session.canonical_status.to_s)

      !excluded_candidate_ref?(session.external_call_ref)
    end

    def answered_target?(session)
      return false if session.blank?
      return false unless per_operator_inbound?(session)
      return false if session.answered_at.blank?
      return false unless ANSWERED_STATUSES.include?(session.canonical_status.to_s)

      session.external_call_ref.to_s.exclude?(':janus-server:')
    end

    def match?(candidate, answered)
      return false unless unanswered_candidate?(candidate) && answered_target?(answered)
      return false if candidate.id.present? && candidate.id == answered.id
      return false unless same_scope?(candidate, answered)

      overlapping_times?(candidate, answered)
    end

    def find_for(session)
      return unless unanswered_candidate?(session)

      u_start = session_start(session)
      return if u_start.blank?

      answered_scope_for(session, u_start).detect { |answered| match?(session, answered) }
    end

    private

    def answered_scope_for(session, u_start)
      u_end = [session.ended_at, u_start].compact.max
      scope = Telephony::CallSession.where(
        account_id: session.account_id,
        inbox_id: session.inbox_id,
        provider: session.provider,
        direction: 'inbound',
        status: ANSWERED_STATUSES,
        answered_at: (u_start - OVERLAP_GRACE)..(u_end + CLOCK_SKEW)
      )
      scope = scope.where.not(id: session.id) if session.id.present?
      scope.order(answered_at: :desc, id: :desc)
    end

    def per_operator_inbound?(session)
      Telephony::SiblingLegGrouping.applies?(provider: session.provider, direction: session.direction)
    end

    def excluded_candidate_ref?(call_ref)
      ref = call_ref.to_s
      ref.start_with?('wazo:cdr:') || ref.include?(':janus-server:')
    end

    def same_scope?(candidate, answered)
      same_channel?(candidate, answered) &&
        same_caller?(candidate, answered) &&
        same_destination?(candidate, answered) &&
        !conflicting_physical_call_id?(candidate, answered)
    end

    def same_channel?(candidate, answered)
      candidate.account_id == answered.account_id &&
        candidate.provider == answered.provider &&
        candidate.inbox_id.present? &&
        candidate.inbox_id == answered.inbox_id &&
        same_number_binding?(candidate, answered)
    end

    def same_caller?(candidate, answered)
      digits = Telephony::SiblingLegGrouping.phone_digits(candidate.from_number)
      digits.present? && digits == Telephony::SiblingLegGrouping.phone_digits(answered.from_number)
    end

    def same_number_binding?(candidate, answered)
      candidate.number_binding_id.blank? || answered.number_binding_id.blank? ||
        candidate.number_binding_id == answered.number_binding_id
    end

    def same_destination?(candidate, answered)
      left = confirmed_destination(candidate)
      right = confirmed_destination(answered)
      left.blank? || right.blank? || left == right
    end

    def confirmed_destination(session)
      return if session.metadata.to_h.dig('metadata', 'to_number_source') == 'binding_default'

      Telephony::SiblingLegGrouping.phone_digits(session.to_number).last(10).presence
    end

    def conflicting_physical_call_id?(candidate, answered)
      left = physical_call_id(candidate)
      right = physical_call_id(answered)
      left.present? && right.present? && left != right
    end

    def physical_call_id(session)
      route = session.metadata.to_h['metadata']
      return unless route.is_a?(Hash)

      (route['wazo_conversation_id'].presence || route['physical_call_id'].presence)&.to_s&.strip.presence
    end

    def overlapping_times?(candidate, answered)
      a_start = session_start(answered)
      a_answered = answered.answered_at
      u_start = session_start(candidate)
      u_end = candidate.ended_at || u_start
      return false if a_start.blank? || a_answered.blank? || u_start.blank?

      started_during_answer_window?(u_start, a_start, a_answered, answered.ended_at) &&
        ended_around_answer?(u_end, a_start, a_answered)
    end

    def started_during_answer_window?(u_start, a_start, a_answered, a_end)
      u_start >= a_start - CLOCK_SKEW &&
        (a_end.blank? || u_start <= a_end) &&
        u_start <= a_answered + OVERLAP_GRACE
    end

    def ended_around_answer?(u_end, a_start, a_answered)
      u_end >= a_start &&
        u_end >= a_answered - CLOCK_SKEW &&
        u_end <= a_answered + OVERLAP_GRACE
    end

    def session_start(session)
      session.started_at || session.created_at
    end
  end
end
