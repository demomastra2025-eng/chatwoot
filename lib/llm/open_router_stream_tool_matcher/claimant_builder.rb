# frozen_string_literal: true

# Builds step-4 and deferred-reconciliation claimant descriptors for OpenRouterStreamToolMatcher.
module Llm::OpenRouterStreamToolMatcher::ClaimantBuilder
  module_function

  def patch = Llm::OpenRouterServerToolsPatch
  def prep = Llm::OpenRouterStreamToolMatcher::SlotPrep

  def reserve_known_id_reconciles!(state, &)
    return unless prep.known_id_reconcile_possible?(state)

    prep.ensure_prepared_slots!(state)
    by_id = unindexed_slots_by_id(state[:slots])
    state[:indexed_pos].each do |pos, idx, info|
      target = unique_known_id_target(state, by_id, idx, info)
      yield(pos, target[:ref], target[:slot]) if target
    end
  end

  def unindexed_slots_by_id(slots)
    slots.each_with_object(Hash.new { |h, k| h[k] = [] }) { |s, map| map[s[:id]] << s if s[:id] && !s[:indexed] }
  end

  def unique_known_id_target(state, by_id, idx, info)
    cur = state[:info_by_ref][state[:active_index].call(idx)]
    return nil unless cur && patch.reconcilable_indexed_slot?(cur, info)

    matches = Array(by_id[info[:id]]).select do |slot|
      state[:acc][:exact].exclude?(slot[:ref]) && patch.reconcile_compatible_target?(slot, cur, info)
    end
    matches.first if matches.size == 1
  end

  def step4_claimants(items, state)
    known_ids = state[:slots].filter_map { it[:id] }.to_set
    reconciles, active_refs = reconcile_claimants(state, known_ids)
    event_claimants(items, state, known_ids) + reconciles + passive_claimants(state, active_refs)
  end

  def deferred_claimants(recipients, placeholders)
    active = recipients.map { deferred_claimant(it, :recipient, active: true) }
    passive = placeholders.map { deferred_claimant(it, :passive, active: false) }
    active + passive
  end

  def deferred_claimant(slot, kind, active:)
    { kind: kind, cur_ref: slot[:ref], name: slot[:name], events: slot[:events], non_blank: false, active: active, done: false }
  end

  def reconcile_claimants(state, known_ids)
    return [[], Set.new] unless state[:active_index]

    active_refs = Set.new
    list = state[:indexed_pos].filter_map do |pos, idx, info|
      next if state[:acc][:reconcile_by_pos].key?(pos)

      cur = state[:info_by_ref][state[:active_index].call(idx)]
      next unless reconcilable_provisional?(cur, info, known_ids)

      active_refs << cur[:ref]
      { kind: :reconcile, pos: pos, cur_ref: cur[:ref], name: info[:name] || cur[:name],
        events: cur[:events], non_blank: false, active: true, done: false }
    end
    [list, active_refs]
  end

  def reconcilable_provisional?(cur, info, known_ids)
    cur && patch.reconcilable_indexed_slot?(cur, info) &&
      !patch.non_blank_string?(info[:arguments]) && known_ids.exclude?(info[:id])
  end

  def event_claimants(items, state, known_ids)
    items.each_with_index.filter_map do |item, pos|
      next if state[:claimed].include?(pos) || patch.duplicate_event_pos?(item, pos, state[:first_pos])

      unclaimed_item_claimant(pos, patch.event_delta_info(item), known_ids)
    end
  end

  def unclaimed_item_claimant(pos, info, known_ids)
    return nil if info[:id] && known_ids.include?(info[:id])
    return nil if info[:id].nil? && info[:name].nil?

    kind = info[:id] ? :event_provisional : :named_blank_id
    args = info[:arguments]
    nb = patch.non_blank_string?(args)
    { kind: kind, pos: pos, index: info[:index], id: info[:id], name: info[:name], arguments: args,
      events: nil, non_blank: nb, has_args: patch.non_empty_string?(args),
      complete: nb && patch.complete_json_object?(args), active: true, done: false }
  end

  def passive_claimants(state, active_refs)
    state[:slots].filter_map do |slot|
      next unless eligible_passive_slot?(slot, state, active_refs)

      { kind: :passive, cur_ref: slot[:ref], name: slot[:name] || state[:incoming_name_by_ref][slot[:ref]],
        events: slot[:events], non_blank: false, active: false, done: false }
    end
  end

  def eligible_passive_slot?(slot, state, active_refs)
    return false if slot[:non_blank] || (slot[:provisional] && !slot[:indexed])

    active_refs.exclude?(slot[:ref]) && state[:refs_getting_args].exclude?(slot[:ref])
  end
end
