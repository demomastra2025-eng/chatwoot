# frozen_string_literal: true

# Bidirectional index bindings and eviction cleanup for Llm::OpenRouterServerToolsPatch::StreamAccumulatorPatch.
module Llm::OpenRouterStreamAccumulatorReconciler::IndexBindings
  private

  def bind_tool_call_index!(index, tool_call)
    return tool_call if index.nil?

    prev = @tool_calls_by_index[index]
    return tool_call if prev.equal?(tool_call)

    unbind_tool_call_index!(index, prev) if prev
    @tool_calls_by_index[index] = tool_call
    (@indices_by_tool_call[tool_call] ||= {})[index] = true
    tool_call
  end

  def unbind_tool_call_index!(index, tool_call)
    return unless (indices = @indices_by_tool_call[tool_call])

    indices.delete(index)
    @indices_by_tool_call.delete(tool_call) if indices.empty?
  end

  def rebind_tool_call_indices!(existing, updated)
    return if existing.equal?(updated)
    return unless (indices = @indices_by_tool_call.delete(existing))

    target_indices = (@indices_by_tool_call[updated] ||= {})
    indices.each_key do |idx|
      @tool_calls_by_index[idx] = updated
      target_indices[idx] = true
    end
  end

  def clear_tool_call_indices!(tool_call)
    return unless (indices = @indices_by_tool_call.delete(tool_call))

    indices.each_key { |idx| @tool_calls_by_index.delete(idx) }
  end

  def evict_replaced_tool_call!(evicted, seen)
    return unless evicted

    patch.unindex_apply_ref!(seen, evicted.object_id) if seen
    clear_tool_call_indices!(evicted)
  end

  def reset_replaced_call_state!(id, seen)
    evict_replaced_tool_call!(@tool_calls[id], seen)
    [@provisional_tool_call_ids, @indexed_tool_call_ids, @tool_call_cursors, @tool_call_events].each { it.delete(id) }
  end
end
