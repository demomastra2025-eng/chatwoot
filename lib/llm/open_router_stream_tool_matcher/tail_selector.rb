# frozen_string_literal: true

# Selects open partial-JSON continuation slots vs exact-name empty slots across stream layers.
module Llm::OpenRouterStreamToolMatcher::TailSelector
  module_function

  def patch = Llm::OpenRouterServerToolsPatch

  def continuation_tail_candidates(candidates, incoming_args, name: nil, slot_name: nil, slot_cursor: nil, &)
    return candidates if candidates.size <= 1 || !patch.non_empty_string?(incoming_args)

    norm_name = patch.normalized_tool_token(name)
    prefer_exact_empty = !norm_name.nil? && patch.complete_json_object?(incoming_args) &&
                         exact_named_empty_slot?(candidates, norm_name, slot_name, slot_cursor, &)
    opts = { norm_name: norm_name, prefer_exact_empty: prefer_exact_empty, slot_name: slot_name, slot_cursor: slot_cursor }
    open_slots = candidates.select { |slot| open_tail_candidate?(slot, incoming_args, opts, &) }
    open_slots.empty? ? candidates : open_slots
  end

  def unique_continuation_slot(candidates, incoming_args, name: nil, slot_name: nil, slot_cursor: nil, &)
    narrowed = continuation_tail_candidates(candidates, incoming_args, name: name, slot_name: slot_name, slot_cursor: slot_cursor, &)
    narrowed.first if narrowed.size == 1
  end

  def exact_named_empty_slot?(candidates, norm_name, slot_name, slot_cursor)
    return false unless slot_name

    candidates.any? do |slot|
      !patch.non_blank_string?(yield(slot), read_slot_cursor(slot, slot_cursor)) &&
        patch.exact_tool_name?(read_slot_name(slot, slot_name), norm_name)
    end
  end

  def open_tail_candidate?(slot, incoming_args, opts)
    args = yield(slot)
    cursor = read_slot_cursor(slot, opts[:slot_cursor])
    return false unless patch.valid_open_continuation?(args, incoming_args, cursor)
    return true unless opts[:prefer_exact_empty]

    Llm::OpenRouterStreamJsonPrefix.accepts_value?(args, cursor) &&
      patch.exact_tool_name?(read_slot_name(slot, opts[:slot_name]), opts[:norm_name])
  end

  def read_slot_name(slot, slot_name) = slot_name.is_a?(Symbol) ? slot.public_send(slot_name) : slot_name.call(slot)
  def read_slot_cursor(slot, slot_cursor) = slot_cursor&.call(slot)
end
