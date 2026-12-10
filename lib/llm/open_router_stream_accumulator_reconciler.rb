# frozen_string_literal: true

# Reconciliation, cursor-ownership, and key-promotion helpers for Llm::OpenRouterServerToolsPatch::StreamAccumulatorPatch.
module Llm::OpenRouterStreamAccumulatorReconciler
  private

  def cursor_for_call(call) = (@tool_call_cursors[call.id] ||= Llm::OpenRouterStreamJsonPrefix::Cursor.new)

  def direct_reserved_call(seen)
    slot = patch.direct_reserved_slot(seen)
    slot if slot && @tool_calls[slot.id].equal?(slot)
  end

  def verified_reserved_call(seen)
    slot = seen[:own_slot]
    slot if seen[:own_verified] && patch.reserved_slot_ready?(seen) && @tool_calls[slot.id].equal?(slot)
  end

  def reconcile_deferred_provisional_calls!
    return if @provisional_tool_call_ids.empty?

    by_oid = @tool_calls.values.index_by(&:object_id)
    patch.deferred_provisional_reconciliations(@tool_calls.values.map { call_info(it) }).each do |rec_oid, don_oid|
      next unless (rec = by_oid[rec_oid]) && (don = by_oid[don_oid])

      transfer_deferred_cursor!(don, rec)
      merge_call_events!(don.id, rec.id)
      retire_call_id!(don.id, rec.id)
      append_indexed_tool_delta(rec, { name: don.name, arguments: don.arguments, thought_signature: don.thought_signature })
    end
  end

  def transfer_deferred_cursor!(donor, recipient)
    return unless recipient.arguments.empty? && @tool_call_cursors.key?(donor.id)

    @tool_call_cursors[recipient.id] = @tool_call_cursors.delete(donor.id)
  end

  def reconcilable_target(seen)
    target = seen[:own_reconcile_slot]
    target if target && seen[:touched].exclude?(target.object_id) && @tool_calls[target.id].equal?(target)
  end

  def reconcile_provisional_call!(placeholder, delta, seen)
    target = reconcilable_target(seen)
    seen[:apply_index]&.remove_ref!(placeholder.object_id)
    seen[:apply_index]&.remove_ref!(target.object_id)
    merge_call_events!(placeholder.id, target.id)
    retire_call_id!(placeholder.id, nil)
    clear_tool_call_indices!(placeholder)
    merged = patch.merge_reconciled_delta(delta, name: placeholder.name, thought_signature: placeholder.thought_signature)
    append_indexed_tool_delta(target, merged, seen).tap { @latest_tool_call_id ||= it.id }
  end

  def retire_call_id!(old_id, fallback_id)
    old_call = @tool_calls.delete(old_id)
    clear_tool_call_indices!(old_call) if old_call
    [@provisional_tool_call_ids, @indexed_tool_call_ids, @tool_call_order, @tool_call_events, @tool_call_cursors].each do |map|
      map.delete(old_id)
    end
    @latest_tool_call_id = fallback_id if @latest_tool_call_id == old_id
    @tool_calls_order_dirty = @last_tool_call_order = nil if @tool_calls.empty?
  end

  def merge_call_events!(from_id, to_id) = patch.merge_event_map!(@tool_call_events, from_id, to_id)

  def update_existing_tool_call(existing, delta, seen = nil)
    new_id = (provisional?(existing) && normalized_delta_id(delta)) || existing.id
    new_name = existing.name.presence || patch.normalized_tool_token(delta[:name])
    return bind_existing_index!(existing, delta[:index], seen) if new_id == existing.id && new_name == existing.name

    updated = RubyLLM::ToolCall.new(id: new_id, name: new_name, arguments: existing.arguments, thought_signature: existing.thought_signature)
    promote_key!(existing, updated, new_id, delta[:index], seen)
  end

  def bind_existing_index!(call, index, seen = nil)
    index.nil? || @tool_calls_by_index[index].equal?(call) ? call : promote_key!(call, call, call.id, index, seen)
  end

  def promote_key!(existing, updated, new_id, index, seen = nil)
    reset_replaced_call_state!(new_id, seen) if existing.id != new_id && @tool_calls.key?(new_id)
    patch.rekey_tool_call_state!(existing.id, new_id, index, [@provisional_tool_call_ids, @tool_calls], @indexed_tool_call_ids)
    @tool_call_cursors[new_id] = @tool_call_cursors.delete(existing.id) if existing.id != new_id && @tool_call_cursors.key?(existing.id)
    merge_call_events!(existing.id, new_id)
    @tool_call_order[new_id] = patch.next_tool_call_order(@tool_call_order.delete(existing.id), index) { @next_tool_call_seq += 1 }
    rebind_tool_call_indices!(existing, updated)
    @latest_tool_call_id = new_id if @latest_tool_call_id == existing.id
    store_tool_call!(new_id, updated, index, seen)
  end

  def append_reused_tool_call(existing, delta, seen)
    patch.unindex_apply_ref!(seen, existing.object_id)
    append_indexed_tool_delta(existing, delta, seen)
  end

  def indexed_blank_id_call(delta, seen)
    latest = @tool_calls[@latest_tool_call_id]
    seen[:apply_index].blank_id_slot(name: delta[:name], arguments: delta[:arguments], latest: latest, latest_ref: latest&.object_id)
  end

  def tool_call_order_key(key) = @tool_call_order[key] || [Float::INFINITY, Float::INFINITY]

  def mark_tool_calls_order!(id, existed)
    return @tool_calls_order_dirty = true if existed

    order = tool_call_order_key(id)
    if @tool_calls.size == 1 || (!@tool_calls_order_dirty && @last_tool_call_order && (order <=> @last_tool_call_order) >= 0)
      @last_tool_call_order = order
    else
      @tool_calls_order_dirty = true
    end
  end

  def ensure_tool_calls_ordered!
    return unless @tool_calls_order_dirty

    @tool_calls.replace(@tool_calls.sort_by { |key, _| tool_call_order_key(key) }.to_h)
    last_key = @tool_calls.keys.last
    @last_tool_call_order = last_key ? tool_call_order_key(last_key) : nil
    @tool_calls_order_dirty = false
  end
end

require_relative 'open_router_stream_accumulator_reconciler/index_bindings'
Llm::OpenRouterStreamAccumulatorReconciler.include(Llm::OpenRouterStreamAccumulatorReconciler::IndexBindings)
