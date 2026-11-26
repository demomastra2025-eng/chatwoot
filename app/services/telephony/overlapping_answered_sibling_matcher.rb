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
      return unless unanswered_candidate?(session)

      u_start = session_start(session)
      return if u_start.blank?

      answered_scope_for(session, u_start).detect { |answered| match?(session, answered) }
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

    def physical_call_id(session)
      route = session.metadata.to_h['metadata']
      return unless route.is_a?(Hash)

      Telephony::SiblingLegGrouping::PHYSICAL_CALL_ID_KEYS.lazy.filter_map { |key| route[key].to_s.strip.presence }.first
    end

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
      base_sibling_scope(session)
        .where(status: ANSWERED_DB_STATUSES, answered_at: (u_start - OVERLAP_GRACE)..(u_end + ANSWER_EVENT_DELAY_GRACE))
        .order(answered_at: :desc, id: :desc)
    end

    def unanswered_scope_for(answered, a_start, a_answered)
      base_sibling_scope(answered)
        .where(answered_at: nil, status: UNANSWERED_DB_STATUSES)
        .where('COALESCE(started_at, created_at) BETWEEN ? AND ?', a_start - CLOCK_SKEW, a_answered + OVERLAP_GRACE)
        .where('COALESCE(ended_at, started_at, created_at) BETWEEN ? AND ?',
               a_answered - ANSWER_EVENT_DELAY_GRACE, a_answered + OVERLAP_GRACE)
        .order(id: :asc)
    end

    def eligible_pair?(candidate, answered)
      unanswered_candidate?(candidate) && answered_target?(answered) && (candidate.id.blank? || candidate.id != answered.id)
    end

    def same_call_scope?(candidate, answered)
      same_channel?(candidate, answered) && same_caller?(candidate, answered) && same_destination?(candidate, answered)
    end

    def per_operator_inbound?(session) = Telephony::SiblingLegGrouping.applies?(provider: session.provider, direction: session.direction)
    def excluded_ref?(call_ref) = (ref = call_ref.to_s).start_with?('wazo:cdr:') || ref.include?(':janus-server:')

    def same_channel?(candidate, answered)
      candidate.account_id == answered.account_id && candidate.provider == answered.provider &&
        candidate.inbox_id.present? && candidate.inbox_id == answered.inbox_id && same_number_binding?(candidate, answered)
    end

    def same_caller?(candidate, answered)
      (digits = Telephony::SiblingLegGrouping.phone_digits(candidate.from_number)).present? &&
        digits == Telephony::SiblingLegGrouping.phone_digits(answered.from_number)
    end

    def same_number_binding?(candidate, answered)
      candidate.number_binding_id.blank? || answered.number_binding_id.blank? || candidate.number_binding_id == answered.number_binding_id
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

    def logical_group_members(session)
      session.persisted? ? session.logical_group_sessions(window: Telephony::SiblingLegGrouping::LONG_RING_OWNER_WINDOW) : [session]
    end

    def confirmed_group_physical_id_member?(member, owner:, except: nil)
      return false if member.blank? || same_session?(member, except)
      return true if same_session?(member, owner)
      return false if Telephony::OverlappingSiblingReconciler.heuristically_reconciled?(member)

      !post_end_member?(member, owner)
    end

    def same_session?(left, right)
      left.present? && right.present? && (left.equal?(right) || (left.id.present? && left.id == right.id))
    end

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
        ended_around_answer?(u_end, a_start, a_answered)
    end

    def started_during_answer_window?(u_start, a_start, a_answered, a_end, start_grace = POST_ANSWER_START_GRACE)
      u_start >= a_start - CLOCK_SKEW && (a_end.blank? || u_start < a_end) && u_start <= a_answered + start_grace
    end

    def ended_around_answer?(u_end, a_start, a_answered)
      u_end >= a_start && u_end >= a_answered - ANSWER_EVENT_DELAY_GRACE && u_end <= a_answered + OVERLAP_GRACE
    end

    def session_start(session) = session.started_at || session.created_at
  end
end
