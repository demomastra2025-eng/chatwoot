# frozen_string_literal: true

# Selects open partial-JSON continuation slots vs exact-name empty slots across stream layers.
module Llm::OpenRouterStreamToolMatcher::TailSelector
  module_function

  def patch = Llm::OpenRouterServerToolsPatch

  def continuation_tail_candidates(candidates, incoming_args, name: nil, slot_name: nil, &)
    return candidates unless patch.non_empty_string?(incoming_args)

    norm_name = patch.normalized_tool_token(name)
    prefer_exact_empty = !norm_name.nil? && patch.complete_json_object?(incoming_args) &&
                         exact_named_empty_slot?(candidates, norm_name, slot_name, &)
    open_slots = candidates.select { |slot| open_tail_candidate?(slot, incoming_args, norm_name, prefer_exact_empty, slot_name, &) }
    open_slots.empty? ? candidates : open_slots
  end

  def unique_continuation_slot(candidates, incoming_args, name: nil, slot_name: nil, &)
    narrowed = continuation_tail_candidates(candidates, incoming_args, name: name, slot_name: slot_name, &)
    narrowed.first if narrowed.size == 1
  end

  def exact_named_empty_slot?(candidates, norm_name, slot_name)
    return false unless slot_name

    candidates.any? { |slot| !patch.non_blank_string?(yield(slot)) && patch.exact_tool_name?(read_slot_name(slot, slot_name), norm_name) }
  end

  def open_tail_candidate?(slot, incoming_args, norm_name, prefer_exact_empty, slot_name)
    args = yield(slot)
    return false unless patch.valid_open_continuation?(args, incoming_args)
    return true unless prefer_exact_empty

    Llm::OpenRouterStreamJsonPrefix.accepts_value?(args) && patch.exact_tool_name?(read_slot_name(slot, slot_name), norm_name)
  end

  def read_slot_name(slot, slot_name) = slot_name.is_a?(Symbol) ? slot.public_send(slot_name) : slot_name.call(slot)
end
