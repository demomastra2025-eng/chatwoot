# frozen_string_literal: true

# Lazy slot preparation and fast-path guards for OpenRouterStreamToolMatcher.
module Llm::OpenRouterStreamToolMatcher::SlotPrep
  module_function

  def patch = Llm::OpenRouterServerToolsPatch
  def raw_donor_slot?(slot) = slot[:provisional] && !slot[:indexed] && patch.non_blank_string?(slot[:arguments])
  def raw_empty_claimant_slot?(slot) = (!slot[:provisional] || slot[:indexed]) && !patch.non_blank_string?(slot[:arguments])

  def deferred_reconciliation_possible?(slot_infos)
    slot_infos.any? { raw_donor_slot?(it) } && slot_infos.any? { !it[:provisional] && !patch.non_blank_string?(it[:arguments]) }
  end

  def known_id_reconcile_possible?(state)
    state[:active_index] && state[:indexed_pos].any? && state[:raw_slots].any? { |s| s[:id] && !s[:indexed] }
  end

  def step4_needed?(items, state, available_raw)
    any_unclaimed_identifiable?(items, state) ||
      reconcilable_provisional_present?(state) ||
      available_raw.any? { raw_donor_slot?(it) }
  end

  def any_unclaimed_identifiable?(items, state)
    state[:claimed].size < items.size && items.each_with_index.any? { |item, pos| unclaimed_identifiable_item?(item, pos, state) }
  end

  def unclaimed_identifiable_item?(item, pos, state)
    return false if state[:claimed].include?(pos) || patch.duplicate_event_pos?(item, pos, state[:first_pos])

    !patch.normalized_tool_token(patch.tool_entry_field(item, :id)).nil? ||
      !patch.normalized_tool_token(patch.tool_entry_function_field(item, :name)).nil?
  end

  def reconcilable_provisional_present?(state)
    state[:active_index] && state[:indexed_pos].any? && state[:raw_slots].any? { |s| s[:provisional] && !patch.non_blank_string?(s[:arguments]) }
  end

  def prepare_slot(slot)
    args = slot[:arguments]
    complete = (nb = patch.non_blank_string?(args)) && patch.complete_json_object?(args)
    { ref: slot[:ref], id: slot[:id], name: patch.normalized_tool_token(slot[:name]), indexed: slot[:indexed],
      provisional: slot[:provisional], arguments: args, events: (slot[:events] if slot[:events]&.any?),
      non_blank: nb, complete: complete, open: nb && !complete }
  end

  def ensure_prepared_slots!(state)
    return if state[:slots]

    prepared = state[:raw_slots].map { prepare_slot(it) }
    state[:slots] = prepared
    state[:info_by_ref] = prepared.index_by { it[:ref] }
  end
end
