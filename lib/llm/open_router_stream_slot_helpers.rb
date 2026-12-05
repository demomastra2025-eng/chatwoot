# frozen_string_literal: true

# Shared slot-matching, JSON-continuation, and reservation helpers extended onto Llm::OpenRouterServerToolsPatch.
module Llm::OpenRouterStreamSlotHelpers
  def compatible_tool_name?(slot_name, delta_name)
    norm_slot = normalized_tool_token(slot_name)
    norm_delta = normalized_tool_token(delta_name)
    norm_delta.nil? || norm_slot.nil? || norm_slot == norm_delta
  end

  def exact_tool_name?(slot_name, delta_name)
    !(norm_slot = normalized_tool_token(slot_name)).nil? && norm_slot == normalized_tool_token(delta_name)
  end

  def non_empty_string?(value) = value.is_a?(String) && !value.empty?
  def non_blank_string?(value, cursor = nil) = Llm::OpenRouterStreamJsonPrefix.non_blank_bytes?(value, cursor)
  def open_partial_json?(raw, cursor = nil) = non_blank_string?(raw, cursor) && !complete_json_object?(raw, cursor)
  def complete_json_object?(raw, cursor = nil) = Llm::OpenRouterStreamJsonPrefix.complete?(raw, cursor)

  def valid_open_continuation?(slot_args, incoming_args, cursor = nil)
    open_partial_json?(slot_args, cursor) && Llm::OpenRouterStreamJsonPrefix.valid_continuation?(slot_args, incoming_args, cursor)
  end

  def continuable_slot_args?(slot_args, incoming_args, cursor = nil)
    return false if complete_json_object?(slot_args, cursor) && non_blank_string?(incoming_args)
    return true unless non_empty_string?(incoming_args) && open_partial_json?(slot_args, cursor)

    Llm::OpenRouterStreamJsonPrefix.valid_continuation?(slot_args, incoming_args, cursor)
  end

  def continuable_for_new_index?(slot_args, incoming_args, provisional:, incoming_id:, cursor: nil)
    return continuable_slot_args?(slot_args, incoming_args, cursor) unless complete_json_object?(slot_args, cursor)

    provisional && incoming_id.present? && !non_blank_string?(incoming_args)
  end

  def continuable_new_index_slot?(slot_info, incoming_id, incoming_args)
    !slot_info[:indexed] && (incoming_id.nil? || slot_info[:provisional]) &&
      continuable_for_new_index?(slot_info[:arguments], incoming_args,
                                 provisional: slot_info[:provisional], incoming_id: incoming_id, cursor: slot_info[:cursor])
  end

  def compatible_slot?(ref, slot_name, seen, name)
    return false if seen[:touched].include?(ref)
    return ref == seen[:own_reserved] if seen[:own_reserved]

    seen[:reserved].exclude?(ref) && compatible_tool_name?(slot_name, name)
  end

  def known_id_available?(ref, seen) = seen[:reserved_indexed].exclude?(ref) && seen[:touched].exclude?(ref)
  def empty_provisional_slot?(slot_info) = slot_info[:provisional] && !non_blank_string?(slot_info[:arguments], slot_info[:cursor])

  def reconcilable_indexed_slot?(current_info, delta_info)
    !delta_info[:id].nil? && empty_provisional_slot?(current_info) && compatible_tool_name?(current_info[:name], delta_info[:name])
  end

  def event_seen_state(reserved, track_keys: nil, event_seq: nil)
    state = { touched: Set.new, reserved: reserved[:exact], reserved_indexed: reserved[:indexed],
              event_seq: event_seq, apply_index: reserved[:apply_index] }
    state[track_keys] = Set.new if track_keys
    state
  end

  def unindex_apply_ref!(seen, ref) = seen[:apply_index]&.remove_ref!(ref)
  def mark_slot_touched!(seen, ref) = seen[:touched].add?(ref).tap { unindex_apply_ref!(seen, ref) }

  def item_seen_state(seen, reserved, pos)
    seen.merge(
      own_reserved: reserved[:by_pos][pos], own_slot: reserved[:target_by_pos][pos],
      own_verified: reserved[:verified_pos].include?(pos),
      own_reconcile: reserved[:reconcile_by_pos][pos], own_reconcile_slot: reserved[:reconcile_target_by_pos][pos]
    )
  end

  def reserved_slot_ready?(seen) = !seen[:own_reserved].nil? && seen[:own_reserved] != :deferred && seen[:touched].exclude?(seen[:own_reserved])
  def direct_reserved_slot(seen) = reserved_slot_ready?(seen) ? seen[:own_slot] : nil

  def new_slot_set(order_map) = order_map.compare_by_identity? ? {}.compare_by_identity : {}
  def ordered_slot_id_present?(by_id, id) = !id.nil? && id != '' && by_id.key?(id)
  def latest_ordered_slot_for_id(by_id, id) = ordered_slot_id_present?(by_id, id) ? by_id[id][:latest] : nil

  def index_ordered_slot_id!(by_id, order_map, id, slot, rank = nil)
    return if id.nil? || id == ''

    bucket = (by_id[id] ||= { members: new_slot_set(order_map), latest: nil, latest_rank: nil })
    return if bucket[:members].key?(slot)

    rank ||= order_map[slot]
    bucket[:members][slot] = rank
    promote_latest_ordered_slot!(bucket, slot, rank)
  end

  def promote_latest_ordered_slot!(bucket, slot, rank)
    return unless bucket[:latest_rank].nil? || rank > bucket[:latest_rank]

    bucket[:latest] = slot
    bucket[:latest_rank] = rank
  end

  def index_unindexed_slot_id!(unindexed_by_id, order_map, id, slot)
    (unindexed_by_id[id] ||= new_slot_set(order_map))[slot] = true unless id.nil? || id == ''
  end

  def unindex_unindexed_slot_id!(unindexed_by_id, id, slot)
    return unless (pool = unindexed_by_id&.[](id)) && pool.delete(slot)

    unindexed_by_id.delete(id) if pool.empty?
  end

  def unique_unindexed_slot_for_id(unindexed_by_id, id) = ((pool = unindexed_by_id&.[](id)) && pool.size == 1 ? pool.each_key.first : nil)

  def register_ordered_slot!(meta, slot)
    order = meta[:stream_tool_order]
    rank = (order[slot] ||= (meta[:stream_tool_seq] += 1))
    index_ordered_slot_id!(meta[:stream_tool_calls_by_id], order, slot[:id], slot, rank)
    index_unindexed_slot_id!((meta[:stream_unindexed_by_id] ||= {}), order, slot[:id], slot) if slot[:index].nil?
  end

  def retire_ordered_slot!(meta, slot)
    unindex_ordered_slot_id!(meta[:stream_tool_calls_by_id], meta[:stream_tool_order], slot[:id], slot)
    unindex_unindexed_slot_id!(meta[:stream_unindexed_by_id], slot[:id], slot)
    meta[:stream_tool_order].delete(slot)
  end

  def unindex_ordered_slot_id!(by_id, order_map, id, slot)
    return unless (bucket = by_id[id]) && bucket[:members].delete(slot)
    return by_id.delete(id) if bucket[:members].empty?
    return unless same_ordered_slot?(order_map, bucket[:latest], slot)

    bucket[:latest], bucket[:latest_rank] = bucket[:members].max_by { |_, rank| rank }
  end

  def same_ordered_slot?(order_map, left, right) = order_map.compare_by_identity? ? left.equal?(right) : left == right
end
