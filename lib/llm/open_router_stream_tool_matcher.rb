# frozen_string_literal: true

module Llm::OpenRouterStreamToolMatcher
  module_function

  def reserve(items, slots:, by_index:, by_id:, active_index: nil)
    state = init_reserve_state(items, slots, active_index)
    reserve_indexed_slots!(items, state, by_index)
    reserve_id_slots!(items, state, by_id)
    reserve_known_id_reconciles!(state)
    resolve_step4!(items, state)
    state[:acc]
  end

  def deferred_reconciliations(slot_infos)
    return [] unless SlotPrep.deferred_reconciliation_possible?(slot_infos)

    prepared = slot_infos.map { SlotPrep.prepare_slot(it) }
    donors = SlotPrep.eligible_deferred_donors(prepared)
    donors.empty? ? [] : solve_deferred_reconciliations(prepared, donors)
  end

  def unresolved_contention?(slot_infos)
    donors = slot_infos.select { SlotPrep.raw_donor_slot?(it) }
    return false if donors.empty?

    empties = slot_infos.select { SlotPrep.raw_empty_claimant_slot?(it) }
    donors.any? { |d| empties.any? { |e| !disjoint_events?(d[:events], e[:events]) && patch.compatible_tool_name?(d[:name], e[:name]) } }
  end

  def continuation_tail_candidates(candidates, incoming_args, **, &) = TailSelector.continuation_tail_candidates(candidates, incoming_args, **, &)
  def unique_continuation_slot(candidates, incoming_args, **, &) = TailSelector.unique_continuation_slot(candidates, incoming_args, **, &)
  def disjoint_events?(left_events, right_events) = !left_events.nil? && !right_events.nil? && left_events.intersect?(right_events)
  def patch = Llm::OpenRouterServerToolsPatch
  def prepare_slot(slot) = SlotPrep.prepare_slot(slot)

  def solve_deferred_reconciliations(prepared, donors)
    recipients = prepared.select { !it[:provisional] && !it[:non_blank] }
    placeholders = prepared.select { it[:provisional] && it[:indexed] && !it[:non_blank] }
    claimants = ClaimantBuilder.deferred_claimants(recipients, placeholders)
    Solver.new(TargetIndex.new(donors), claimants).solve[:matches].map { |c, t| [c[:cur_ref], t[:ref]] }
  end

  def init_reserve_state(items, slots, active_index)
    acc = { indexed: Set.new, exact: Set.new, by_pos: {}, target_by_pos: {},
            verified_pos: Set.new, reconcile_by_pos: {}, reconcile_target_by_pos: {} }
    { acc: acc, claimed: Set.new, indexed_pos: [], first_pos: patch.first_event_key_positions(items),
      raw_slots: slots, slots: nil, info_by_ref: nil, active_index: active_index, refs_getting_args: Set.new, incoming_name_by_ref: {} }
  end

  def reserve_indexed_slots!(items, state, by_index)
    items.each_with_index do |item, pos|
      idx = patch.tool_entry_field(item, :index)
      next if idx.nil? || patch.duplicate_event_pos?(item, pos, state[:first_pos])

      id = patch.normalized_tool_token(patch.tool_entry_field(item, :id))
      next unless (ref = by_index.call(idx, id))

      record_indexed_reservation!(state, pos, idx, ref, patch.event_delta_info(item, idx, id))
    end
  end

  def record_indexed_reservation!(state, pos, idx, ref, info)
    state[:acc][:indexed] << ref
    state[:indexed_pos] << [pos, idx, info]
    record_exact_claim!(state, pos, ref, info)
  end

  def reserve_id_slots!(items, state, by_id)
    items.each_with_index do |item, pos|
      next unless patch.tool_entry_field(item, :index).nil? && !patch.duplicate_event_pos?(item, pos, state[:first_pos])

      info = patch.event_delta_info(item, nil)
      next unless info[:id] && (ref = by_id.call(info[:id])) && state[:acc][:indexed].exclude?(ref)

      record_exact_claim!(state, pos, ref, info)
    end
  end

  def record_exact_claim!(state, pos, ref, info)
    state[:acc][:exact] << ref
    state[:claimed] << pos
    state[:refs_getting_args] << ref if patch.non_blank_string?(info[:arguments])
    state[:incoming_name_by_ref][ref] ||= info[:name] if info[:name]
  end

  def reserve_known_id_reconciles!(state)
    ClaimantBuilder.reserve_known_id_reconciles!(state) { |pos, ref, slot| claim_reconciled!(state, pos, ref, slot) }
  end

  def claim_reconciled!(state, pos, target_ref, target_slot = nil)
    acc = state[:acc]
    acc[:indexed] << target_ref
    acc[:exact] << target_ref
    acc[:reconcile_by_pos][pos] = target_ref
    acc[:reconcile_target_by_pos][pos] = target_slot unless target_slot.nil?
  end

  def resolve_step4!(items, state)
    raw = unreserved_slots(state[:raw_slots], state)
    return (state[:acc][:apply_index] = ApplyIndex.new(raw_slots: raw)) if raw.empty? || !SlotPrep.step4_needed?(items, state, raw)

    SlotPrep.ensure_prepared_slots!(state)
    index = TargetIndex.new(unreserved_slots(state[:slots], state))
    claimants = ClaimantBuilder.step4_claimants(items, state)
    apply_step4_result!(state, Solver.new(index, claimants).solve) if claimants.any?
    state[:acc][:apply_index] = ApplyIndex.new(index: index)
  end

  def unreserved_slots(slots, state) = slots.reject { state[:acc][:exact].include?(it[:ref]) }

  def apply_step4_result!(state, result)
    state[:acc][:exact].merge(result[:contended])
    result[:deferred_pos].each { state[:acc][:by_pos][it] = :deferred }
    result[:matches].each { |claimant, target| commit_step4_match!(state, claimant, target) }
  end

  def commit_step4_match!(state, claimant, target)
    return claim_reconciled!(state, claimant[:pos], target[:ref], target[:slot]) if claimant[:kind] == :reconcile

    acc = state[:acc]
    pos = claimant[:pos]
    acc[:exact] << (acc[:by_pos][pos] = target[:ref])
    acc[:target_by_pos][pos] = target[:slot]
    acc[:verified_pos] << pos if SlotPrep.verified_unindexed_match?(claimant, target)
    state[:claimed] << pos
  end
end

require_relative 'open_router_stream_tool_matcher/slot_prep'
require_relative 'open_router_stream_tool_matcher/target_index'
require_relative 'open_router_stream_tool_matcher/solver'
require_relative 'open_router_stream_tool_matcher/claimant_builder'
require_relative 'open_router_stream_tool_matcher/tail_selector'
require_relative 'open_router_stream_tool_matcher/apply_index'
