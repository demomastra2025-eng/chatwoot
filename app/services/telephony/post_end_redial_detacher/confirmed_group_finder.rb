# frozen_string_literal: true

# Finds an existing answered, active, or terminal-unanswered redial group in the
# same channel/caller scope that already owns a detached group's exact confirmed
# physical_call_id, and orchestrates detaching or confirmed reattachment.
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
      return reattach_target_group!(group, owner: owner, target: target, owner_ids: owner_ids) if reattachable_target?(target)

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

    private

    def reattachable_target?(target)
      %i[answered terminal_unanswered].include?(target&.fetch(:type, nil))
    end

    def reattach_target_group!(group, owner:, target:, owner_ids: nil)
      reattacher = Telephony::PostEndRedialDetacher::Reattacher
      if target[:type] == :answered
        reattacher.reattach_answered_group!(group, owner: owner, target_owner: target[:session], owner_ids: owner_ids)
      else
        reattacher.reattach_terminal_unanswered_group!(group, owner: owner, target_session: target[:session], owner_ids: owner_ids)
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
      context = { owner: owner, owner_key: Telephony::SiblingLegGrouping.group_key(owner),
                  reference_leg: reference_leg, phys_id: phys_id, visited: Set.new }
      fallbacks = {}

      matches.each do |candidate|
        next unless (target = candidate_target(candidate, context))
        return target if target[:type] == :answered

        fallbacks[target[:type]] ||= target
      end

      fallbacks[:active] || fallbacks[:terminal_unanswered]
    end

    def candidate_target(candidate, context)
      return if context[:visited].include?(candidate.id)
      return unless eligible_candidate?(candidate, context[:owner], context[:owner_key], context[:reference_leg])

      inspect_candidate_group(candidate, owner: context[:owner], phys_id: context[:phys_id], visited: context[:visited])
    end

    def inspect_candidate_group(candidate, owner:, phys_id:, visited:)
      sessions = candidate.logical_group_sessions(window: LONG_RING_WINDOW)
      visited.merge(sessions.map(&:id))
      return if sessions.any? { |session| session.id == owner.id }

      answered_target(sessions, phys_id) ||
        active_target(sessions, phys_id) ||
        terminal_unanswered_target(sessions, phys_id)
    end

    def answered_target(sessions, phys_id)
      answered = select_answered_session(sessions)
      { type: :answered, session: answered } if answered.present? && confirmed_id_in_group?(sessions, answered, phys_id)
    end

    def active_target(sessions, phys_id)
      active = select_active_session(sessions)
      { type: :active, session: active } if active.present? && confirmed_id_in_group?(sessions, active, phys_id)
    end

    def terminal_unanswered_target(sessions, phys_id)
      terminal = select_terminal_unanswered_session(sessions)
      { type: :terminal_unanswered, session: terminal } if terminal.present? && confirmed_id_in_group?(sessions, terminal, phys_id)
    end

    def select_answered_session(sessions)
      sessions.select { |session| Telephony::OverlappingAnsweredSiblingMatcher.answered_target?(session) }
              .max_by { |session| [session.canonical_status == 'in_progress' ? 1 : 0, session.answered_at || Time.zone.at(0), session.id] }
    end

    def select_active_session(sessions)
      sessions.reject(&:terminal?).min_by { |session| [session.started_at || session.created_at || Time.zone.at(0), session.id] }
    end

    def select_terminal_unanswered_session(sessions)
      sessions.select { |session| terminal_unanswered_candidate?(session) }
              .min_by { |session| [session.started_at || session.created_at || Time.zone.at(0), session.id] }
    end

    def terminal_unanswered_candidate?(session)
      Telephony::OverlappingAnsweredSiblingMatcher.unanswered_candidate?(session) &&
        session.end_reason.to_s != END_REASON &&
        !Telephony::OverlappingSiblingReconciler.heuristically_reconciled?(session)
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
