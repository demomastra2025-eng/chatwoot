# frozen_string_literal: true

# Finds an existing active or answered redial group in the same channel/caller
# scope that already owns a detached group's exact confirmed physical_call_id,
# and builds confirmed reattachment attributes for already-answered targets.
class Telephony::PostEndRedialDetacher::ConfirmedGroupFinder
  LONG_RING_WINDOW = Telephony::SiblingLegGrouping::LONG_RING_OWNER_WINDOW
  PHYSICAL_KEYS = Telephony::SiblingLegGrouping::PHYSICAL_CALL_ID_KEYS
  END_REASON = Telephony::SiblingLegCloser::END_REASON

  class << self
    def find(group, owner:)
      phys_id = group_physical_id(group)
      return if phys_id.blank? || owner.inbox_id.blank?

      matches = matching_sessions(group, owner, phys_id)
      resolve_target(matches, owner: owner, reference_leg: group.first, phys_id: phys_id)
    end

    def detach_group!(group, owner:, owner_ids: nil)
      target = find(group, owner: owner)
      if target&.fetch(:type) == :answered
        return reattach_answered_group!(
          group, owner: owner, target_owner: target[:session], owner_ids: owner_ids
        )
      end

      group_key, group_ref = detach_group_identity(group, target&.fetch(:session))
      group.filter_map do |leg|
        Telephony::PostEndRedialDetacher.send(:detach_leg!, leg, owner, group_key: group_key, group_ref: group_ref, owner_ids: owner_ids)
      end
    end

    def detach_group_identity(group, target_session)
      return [Telephony::SiblingLegGrouping.group_key(target_session), Telephony::SiblingLegGrouping.group_ref(target_session)] if target_session

      root = group.first
      [Telephony::SiblingLegGrouping.standalone_group_key(root), root.external_call_ref]
    end

    def reattach_answered_group!(group, owner:, target_owner:, owner_ids: nil)
      group_key = Telephony::SiblingLegGrouping.group_key(target_owner)
      group_ref = Telephony::SiblingLegGrouping.group_ref(target_owner)
      group.filter_map do |leg|
        reattach_answered_leg!(leg, owner: owner, target_owner: target_owner, group: { key: group_key, ref: group_ref }, owner_ids: owner_ids)
      end
    end

    def reattached_attributes(leg, target_owner:, report:, base_metadata:)
      {
        status: reattached_status(leg, report),
        ended_at: reattached_ended_at(leg, report),
        ended_by: report&.fetch('ended_by', nil).presence || leg.ended_by || 'caller',
        end_reason: END_REASON,
        duration_seconds: 0,
        metadata: reattached_metadata(leg, target_owner: target_owner, report: report, base_metadata: base_metadata)
      }
    end

    private

    def reattach_answered_leg!(leg, owner:, target_owner:, group:, owner_ids: nil)
      leg.lock!
      return unless Telephony::PostEndRedialDetacher.send(:post_end_redial_candidate?, leg, owner, owner_ids: owner_ids)

      base_meta = Telephony::PostEndRedialDetacher.send(:detached_metadata, leg, owner, group_key: group[:key], group_ref: group[:ref])
      report = Telephony::PostEndRedialDetacher.send(:extract_terminal_report, leg)
      leg.update!(reattached_attributes(leg, target_owner: target_owner, report: report, base_metadata: base_meta))
      { session: leg, state: :reattached_answered, target_owner: target_owner }
    end

    def reattached_status(leg, report)
      return leg.status if report.blank?

      Telephony::CallSession.normalize_status(report['status']) || 'no_answer'
    end

    def reattached_ended_at(leg, report)
      parsed = report ? Telephony::PostEndRedialDetacher.send(:parse_interval_time, report['ended_at']) : nil
      parsed || leg.ended_at || leg.started_at || leg.created_at
    end

    def reattached_metadata(leg, target_owner:, report:, base_metadata:)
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

    def group_physical_id(group)
      group.lazy.filter_map { |leg| Telephony::OverlappingAnsweredSiblingMatcher.physical_call_id(leg) }.first
    end

    def matching_sessions(group, owner, phys_id)
      range = lookup_time_range(group)
      return [] if range.blank?

      base_scope(owner, exclude_ids: group.map(&:id) + [owner.id])
        .where(created_at: range)
        .where(physical_id_clause, id: phys_id)
        .order(id: :asc)
        .to_a
    end

    def lookup_time_range(group)
      starts = group.filter_map { |leg| leg.started_at || leg.created_at }
      (starts.min - LONG_RING_WINDOW)..(starts.max + LONG_RING_WINDOW) if starts.any?
    end

    def base_scope(owner, exclude_ids:)
      Telephony::CallSession
        .where(account_id: owner.account_id, inbox_id: owner.inbox_id, provider: owner.provider, direction: 'inbound')
        .where.not("external_call_ref LIKE 'wazo:cdr:%'")
        .where.not('external_call_ref LIKE ?', '%:janus-server:%')
        .where.not(id: exclude_ids)
    end

    def physical_id_clause
      PHYSICAL_KEYS.map { |key| "metadata -> 'metadata' ->> '#{key}' = :id" }.join(' OR ')
    end

    def resolve_target(matches, owner:, reference_leg:, phys_id:)
      owner_key = Telephony::SiblingLegGrouping.group_key(owner)
      visited = Set.new
      active_fallback = nil

      matches.each do |candidate|
        next if visited.include?(candidate.id) || !eligible_candidate?(candidate, owner, owner_key, reference_leg)

        target = inspect_candidate_group(candidate, owner: owner, phys_id: phys_id, visited: visited)
        return target if target&.fetch(:type) == :answered

        active_fallback ||= target
      end

      active_fallback
    end

    def inspect_candidate_group(candidate, owner:, phys_id:, visited:)
      sessions = candidate.logical_group_sessions(window: LONG_RING_WINDOW)
      visited.merge(sessions.map(&:id))
      return if sessions.any? { |session| session.id == owner.id }

      answered_target(sessions, phys_id) || active_target(sessions, phys_id)
    end

    def answered_target(sessions, phys_id)
      answered = select_answered_session(sessions)
      { type: :answered, session: answered } if answered.present? && confirmed_id_in_group?(sessions, answered, phys_id)
    end

    def active_target(sessions, phys_id)
      active = select_active_session(sessions)
      { type: :active, session: active } if active.present? && confirmed_id_in_group?(sessions, active, phys_id)
    end

    def select_answered_session(sessions)
      sessions.select { |session| Telephony::OverlappingAnsweredSiblingMatcher.answered_target?(session) }
              .max_by { |session| [session.canonical_status == 'in_progress' ? 1 : 0, session.answered_at || Time.zone.at(0), session.id] }
    end

    def select_active_session(sessions)
      sessions.reject(&:terminal?).min_by { |session| [session.started_at || session.created_at || Time.zone.at(0), session.id] }
    end

    def confirmed_id_in_group?(sessions, owner, phys_id)
      Telephony::OverlappingAnsweredSiblingMatcher.confirmed_group_physical_call_ids(sessions, owner: owner).include?(phys_id)
    end

    def eligible_candidate?(candidate, owner, owner_key, reference_leg)
      return false if Telephony::OverlappingSiblingReconciler.heuristically_reconciled?(candidate)
      return false if candidate.logical_call_key == owner_key || candidate_answered_ref(candidate) == owner.external_call_ref

      same_call_scope?(candidate, reference_leg)
    end

    def candidate_answered_ref(session)
      route = session.metadata.to_h['metadata']
      route.is_a?(Hash) ? route['answered_call_ref'].to_s.strip.presence : nil
    end

    def same_call_scope?(left, right)
      same_caller?(left, right) && same_number_binding?(left, right) && same_destination?(left, right)
    end

    def same_caller?(left, right)
      digits = Telephony::SiblingLegGrouping.phone_digits(left.from_number)
      digits.present? && digits == Telephony::SiblingLegGrouping.phone_digits(right.from_number)
    end

    def same_number_binding?(left, right)
      left.number_binding_id.blank? || right.number_binding_id.blank? || left.number_binding_id == right.number_binding_id
    end

    def same_destination?(left, right)
      left_dest = confirmed_destination(left)
      right_dest = confirmed_destination(right)
      left_dest.blank? || right_dest.blank? || left_dest == right_dest
    end

    def confirmed_destination(session)
      return if session.metadata.to_h.dig('metadata', 'to_number_source') == 'binding_default'

      Telephony::SiblingLegGrouping.phone_digits(session.to_number).last(10).presence
    end
  end
end
