# frozen_string_literal: true

# Matches an unanswered inbound browser SIP leg (e.g. a late ring-group / re-ring
# leg arriving right around or shortly after another operator answered) to the
# overlapping answered sibling call from the same caller on the same channel.
#
# Strict temporal bounds ensure genuine missed calls that ended BEFORE a separate
# answered call started, or that arrived AT OR AFTER a completed call ended, are
# NEVER matched or suppressed. `wazo:cdr:*` sessions are excluded on both sides.
class Telephony::OverlappingAnsweredSiblingMatcher
  OVERLAP_GRACE = 30.seconds
  POST_ANSWER_START_GRACE = Telephony::SiblingLegGrouping::OWNED_LEG_ANSWER_GRACE
  LONG_RING_WINDOW = Telephony::SiblingLegGrouping::LONG_RING_OWNER_WINDOW
  CLOCK_SKEW = 2.seconds
  ANSWER_EVENT_DELAY_GRACE = 3.seconds
  UNANSWERED_TERMINAL_STATUSES = Telephony::CallSession::UNANSWERED_TERMINAL_STATUSES
  UNANSWERED_DB_STATUSES = (
    UNANSWERED_TERMINAL_STATUSES +
    Telephony::CallSession::STATUS_ALIASES.filter_map { |raw, canonical| raw if UNANSWERED_TERMINAL_STATUSES.include?(canonical) }
  ).uniq.freeze
  ANSWERED_STATUSES = %w[in_progress completed].freeze
  ANSWERED_DB_STATUSES = (
    ANSWERED_STATUSES +
    Telephony::CallSession::STATUS_ALIASES.filter_map { |raw, canonical| raw if ANSWERED_STATUSES.include?(canonical) }
  ).uniq.freeze

  class << self
    def unanswered_candidate?(session)
      return false if session.blank?
      return false unless per_operator_inbound?(session)
      return false if session.answered_at.present?
      return false unless UNANSWERED_TERMINAL_STATUSES.include?(session.canonical_status.to_s)

      !excluded_ref?(session.external_call_ref)
    end

    def answered_target?(session)
      return false if session.blank?
      return false unless per_operator_inbound?(session)
      return false if session.answered_at.blank?
      return false unless ANSWERED_STATUSES.include?(session.canonical_status.to_s)

      !excluded_ref?(session.external_call_ref)
    end

    def match?(candidate, answered, candidate_group_ids: nil, answered_group_ids: nil)
      return false unless eligible_pair?(candidate, answered) && same_call_scope?(candidate, answered)

      left_ids, right_ids = resolved_physical_id_sets(
        candidate, answered, candidate_group_ids: candidate_group_ids, answered_group_ids: answered_group_ids
      )
      return false if disjoint_physical_id_sets?(left_ids, right_ids)

      overlapping_times?(candidate, answered, matched_physical_id: matching_physical_id_sets?(left_ids, right_ids))
    end

    def find_for(session)
      return unless unanswered_candidate?(session) && (u_start = session_start(session)).present?

      select_best_answered(session, answered_scope_for(session, u_start))
    end

    def find_unanswered_for(answered)
      return [] unless answered_target?(answered)

      a_start = session_start(answered)
      a_answered = answered.answered_at
      return [] if a_start.blank? || a_answered.blank?

      unanswered_scope_for(answered, a_start, a_answered).select { |candidate| match?(candidate, answered) }
    end

    def matching_physical_call_id?(candidate, answered, candidate_group_ids: nil, answered_group_ids: nil)
      left_ids, right_ids = resolved_physical_id_sets(
        candidate, answered, candidate_group_ids: candidate_group_ids, answered_group_ids: answered_group_ids
      )
      matching_physical_id_sets?(left_ids, right_ids)
    end

    def physical_call_id(session) = Telephony::PhysicalCallIdentity.for_session(session)

    def confirmed_group_physical_call_ids(sessions, owner:, except: nil)
      Array(sessions).each_with_object(Set.new) do |member, ids|
        next unless confirmed_group_physical_id_member?(member, owner: owner, except: except)

        id = physical_call_id(member)
        ids.add(id) if id.present?
      end
    end

    private

    def base_sibling_scope(session)
      scope = Telephony::CallSession.where(
        account_id: session.account_id,
        inbox_id: session.inbox_id,
        provider: session.provider,
        direction: 'inbound'
      )
      scope = scope.where.not("external_call_ref LIKE 'wazo:cdr:%'").where.not('external_call_ref LIKE ?', '%:janus-server:%')
      session.id.present? ? scope.where.not(id: session.id) : scope
    end

    def answered_scope_for(session, u_start)
      u_end = [session.ended_at, u_start].compact.max
      upper_grace = physical_call_id(session).present? ? LONG_RING_WINDOW : ANSWER_EVENT_DELAY_GRACE
      base_sibling_scope(session)
        .where(status: ANSWERED_DB_STATUSES, answered_at: (u_start - OVERLAP_GRACE)..(u_end + upper_grace))
        .order(answered_at: :desc, id: :desc)
    end

    def unanswered_scope_for(answered, a_start, a_answered)
      min_end = [a_start - CLOCK_SKEW, a_answered - ANSWER_EVENT_DELAY_GRACE].min
      base_sibling_scope(answered)
        .where(answered_at: nil, status: UNANSWERED_DB_STATUSES)
        .where('COALESCE(started_at, created_at) BETWEEN ? AND ?', a_start - CLOCK_SKEW, a_answered + OVERLAP_GRACE)
        .where('COALESCE(ended_at, started_at, created_at) BETWEEN ? AND ?', min_end, a_answered + OVERLAP_GRACE)
        .order(id: :asc)
    end

    def eligible_pair?(cand, ans) = unanswered_candidate?(cand) && answered_target?(ans) && (cand.id.blank? || cand.id != ans.id)
    def same_call_scope?(cand, ans) = same_channel?(cand, ans) && same_caller?(cand, ans) && same_destination?(cand, ans)

    def per_operator_inbound?(session) = Telephony::SiblingLegGrouping.applies?(provider: session.provider, direction: session.direction)
    def excluded_ref?(call_ref) = (ref = call_ref.to_s).start_with?('wazo:cdr:') || ref.include?(':janus-server:')

    def same_channel?(candidate, answered)
      candidate.account_id == answered.account_id && candidate.provider == answered.provider &&
        candidate.inbox_id.present? && candidate.inbox_id == answered.inbox_id && same_number_binding?(candidate, answered)
    end

    def same_caller?(candidate, answered)
      left = Telephony::SiblingLegGrouping.caller_digits(candidate.from_number)
      right = Telephony::SiblingLegGrouping.caller_digits(answered.from_number)
      return left.present? && left == right if left.present? || right.present?

      candidate.number_binding_id.present? && candidate.number_binding_id == answered.number_binding_id &&
        (id = physical_call_id(candidate)).present? && id == physical_call_id(answered)
    end

    def same_number_binding?(left, right) = [left.number_binding_id, right.number_binding_id].compact.uniq.size <= 1

    def same_destination?(candidate, answered)
      left = confirmed_destination(candidate)
      right = confirmed_destination(answered)
      left.blank? || right.blank? || left == right
    end

    def confirmed_destination(session)
      return if session.metadata.to_h.dig('metadata', 'to_number_source') == 'binding_default'

      Telephony::SiblingLegGrouping.phone_digits(session.to_number).last(10).presence
    end

    def resolved_physical_id_sets(candidate, answered, candidate_group_ids: nil, answered_group_ids: nil)
      direct = direct_physical_id_sets(candidate, answered) if candidate_group_ids.nil? && answered_group_ids.nil?
      return direct if direct

      answered_sessions = answered_group_ids.nil? ? logical_group_members(answered) : nil
      right_ids = answered_group_ids || confirmed_group_physical_call_ids(answered_sessions, owner: answered, except: candidate)
      left_ids = candidate_group_ids || candidate_physical_call_ids(candidate, answered, answered_sessions)
      [left_ids, right_ids]
    end

    def direct_physical_id_sets(candidate, answered)
      left = physical_call_id(candidate)
      right = physical_call_id(answered)
      [Set[left], Set[right]] if left.present? && right.present?
    end

    def candidate_physical_call_ids(candidate, answered, answered_sessions)
      return Array(physical_call_id(candidate)).to_set if member_in_sessions?(candidate, answered_sessions)

      confirmed_group_physical_call_ids(logical_group_members(candidate), owner: candidate, except: answered)
    end

    def member_in_sessions?(candidate, sessions) = candidate.id.present? && sessions&.any? { |member| member.id == candidate.id }
    def disjoint_physical_id_sets?(left_ids, right_ids) = left_ids.present? && right_ids.present? && !left_ids.intersect?(right_ids)
    def matching_physical_id_sets?(left_ids, right_ids) = left_ids.present? && right_ids.present? && left_ids.intersect?(right_ids)

    def logical_group_members(sess) = sess.persisted? ? sess.logical_group_sessions(window: LONG_RING_WINDOW) : [sess]

    def confirmed_group_physical_id_member?(member, owner:, except: nil)
      return false if member.blank? || same_session?(member, except)
      return true if same_session?(member, owner)
      return false if Telephony::OverlappingSiblingReconciler.heuristically_reconciled?(member)

      !post_end_member?(member, owner)
    end

    def same_session?(left, right) = left.present? && right.present? && (left.equal?(right) || (left.id.present? && left.id == right.id))

    def post_end_member?(member, owner)
      return false if owner.blank? || owner.answered_at.blank? || owner.ended_at.blank? || member.answered_at.present?

      (member_start = session_start(member)).blank? || member_start >= owner.ended_at
    end

    def overlapping_times?(candidate, answered, matched_physical_id: false)
      a_start = session_start(answered)
      a_answered = answered.answered_at
      u_start = session_start(candidate)
      u_end = candidate.ended_at || u_start
      return false if a_start.blank? || a_answered.blank? || u_start.blank?

      start_grace = matched_physical_id ? OVERLAP_GRACE : POST_ANSWER_START_GRACE
      started_during_answer_window?(u_start, a_start, a_answered, answered.ended_at, start_grace) &&
        ended_around_answer?(u_end, a_start, a_answered, matched_physical_id: matched_physical_id)
    end

    def started_during_answer_window?(u_start, a_start, a_answered, a_end, start_grace = POST_ANSWER_START_GRACE)
      u_start.between?(a_start - CLOCK_SKEW, a_answered + start_grace) && (a_end.blank? || u_start < a_end)
    end

    def select_best_answered(session, candidates)
      return candidates.detect { |answered| match?(session, answered) } if physical_call_id(session).blank?

      matched = candidates.select { |answered| match?(session, answered) }
      matched.find { |answered| matching_physical_call_id?(session, answered) } || matched.first
    end

    def ended_around_answer?(u_end, a_start, a_answered, matched_physical_id: false)
      return u_end.between?(a_start - CLOCK_SKEW, a_answered + OVERLAP_GRACE) if matched_physical_id

      u_end >= a_start && u_end.between?(a_answered - ANSWER_EVENT_DELAY_GRACE, a_answered + OVERLAP_GRACE)
    end

    def session_start(session) = session.started_at || session.created_at
  end
end
