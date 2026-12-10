# frozen_string_literal: true

# Lazy slot preparation and fast-path guards for OpenRouterStreamToolMatcher.
module Llm::OpenRouterStreamToolMatcher::SlotPrep
  module_function

  def patch = Llm::OpenRouterServerToolsPatch
  def raw_donor_slot?(slot) = slot[:provisional] && !slot[:indexed] && patch.non_blank_string?(slot[:arguments], slot[:cursor])
  def raw_empty_claimant_slot?(slot) = (!slot[:provisional] || slot[:indexed]) && !patch.non_blank_string?(slot[:arguments], slot[:cursor])

  def deferred_reconciliation_possible?(slot_infos)
    slot_infos.any? { raw_donor_slot?(it) } && slot_infos.any? { !it[:provisional] && !patch.non_blank_string?(it[:arguments], it[:cursor]) }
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
    state[:active_index] && state[:indexed_pos].any? &&
      state[:raw_slots].any? { |s| s[:provisional] && !patch.non_blank_string?(s[:arguments], s[:cursor]) }
  end

  def prepare_slot(slot)
    args = slot[:arguments]
    nb = patch.non_blank_string?(args, slot[:cursor])
    cursor = resolve_slot_cursor(slot, args, nb)
    complete = nb && patch.complete_json_object?(args, cursor)
    { ref: slot[:ref], slot: slot.fetch(:slot, slot[:ref]), id: slot[:id], name: patch.normalized_tool_token(slot[:name]),
      indexed: slot[:indexed], provisional: slot[:provisional], arguments: args, cursor: cursor,
      events: (slot[:events] if slot[:events]&.any?), non_blank: nb, complete: complete, open: nb && !complete }
  end

  def resolve_slot_cursor(slot, args, non_blank)
    slot[:cursor] || (Llm::OpenRouterStreamJsonPrefix.cursor_for(args) if non_blank)
  end

  def verified_unindexed_match?(claimant, target)
    return false unless claimant[:index].nil?

    !target[:non_blank] || !claimant[:has_args] || (target[:open] && claimant[:non_blank]) || (target[:complete] && !claimant[:non_blank])
  end

  def eligible_deferred_donors(prepared)
    has_orphan_tail = prepared.any? { it[:non_blank] && Llm::OpenRouterStreamJsonPrefix.first_non_ws_byte(it[:arguments], it[:cursor]) != 123 }
    prepared.select { it[:provisional] && !it[:indexed] && it[:non_blank] && (!has_orphan_tail || it[:complete]) }
  end

  def ensure_prepared_slots!(state)
    return if state[:slots]

    prepared = state[:raw_slots].map { prepare_slot(it) }
    state[:slots] = prepared
    state[:info_by_ref] = prepared.index_by { it[:ref] }
  end
end
