# frozen_string_literal: true

# Streams OpenRouter tool-call deltas into RubyLLM::StreamAccumulator with per-slot cursors and O(1) reserved lookup.
module Llm::OpenRouterServerToolsPatch::StreamAccumulatorPatch
  include Llm::OpenRouterStreamAccumulatorReconciler

  private

  def tool_calls_from_stream
    tool_calls.each_value do |tc|
      next unless tc.arguments.is_a?(String) && !tc.arguments.empty?
      raise JSON::ParserError, 'invalid UTF-8 in tool call arguments' unless Llm::OpenRouterStreamJsonPrefix.valid_utf8_string?(tc.arguments)
    end
    super.each_value do |tc|
      raise JSON::ParserError, 'invalid UTF-8 in parsed tool call arguments' unless Llm::OpenRouterStreamJsonPrefix.valid_utf8_value?(tc.arguments)
    end
  end

  def handle_chunk_content(chunk) = (d = patch.stream_tool_deltas(chunk)).is_a?(Array) && d.any? ? accumulate_indexed_tool_deltas(d) : super

  def accumulate_indexed_tool_deltas(deltas)
    init_indexed_tool_state! unless @tool_call_order
    reserved = reserved_call_oids(deltas)
    event_seq = deltas.size > 1 ? (@tool_event_seq += 1) : nil
    seen = patch.event_seen_state(reserved, track_keys: :slots, event_seq: event_seq)
    deltas.each_with_index { |delta, pos| accumulate_indexed_tool_delta(delta, patch.item_seen_state(seen, reserved, pos)) }
    reconcile_deferred_provisional_calls!
  end

  def reserved_call_oids(deltas)
    patch.reserve_event_tool_slots(deltas, slots: @tool_calls.values.map { call_info(it) },
                                           by_index: ->(i, id) { indexed_or_unindexed_call(i, id)&.object_id },
                                           by_id: ->(id) { @tool_calls[id]&.object_id }, active_index: ->(i) { @tool_calls_by_index[i]&.object_id })
  end

  def init_indexed_tool_state!
    @tool_calls_by_index = {}
    @provisional_tool_call_ids = Set.new
    @indexed_tool_call_ids = Set.new
    @tool_call_order = {}
    @tool_call_events = {}
    @tool_call_cursors = {}
    @tool_event_seq = 0
    @next_tool_call_seq = 0
  end

  def accumulate_indexed_tool_delta(delta, seen)
    existing = patch.duplicate_event_entry?(seen[:slots], delta) ? nil : resolve_indexed_tool_call(delta, seen)
    call = resolve_target_tool_call((existing unless seen[:touched].include?(existing&.object_id)), delta, seen)
    (@tool_call_events[call.id] ||= Set.new) << seen[:event_seq] if seen[:event_seq]
    seen[:touched] << call.object_id
  end

  def resolve_target_tool_call(existing, delta, seen)
    return start_indexed_tool_call(delta) unless existing
    return reconcile_provisional_call!(existing, delta, seen) if seen[:own_reconcile] && reconcilable_target(seen)

    cont = patch.continuation_tool_delta?(existing, normalized_delta_id(delta), delta[:name], provisional: provisional?(existing))
    cont ? append_indexed_tool_delta(existing, delta) : start_indexed_tool_call(delta)
  end

  def normalized_delta_id(delta) = patch.normalized_tool_token(delta[:id])
  def provisional?(tool_call) = tool_call && @provisional_tool_call_ids&.include?(tool_call.id)
  def patch = Llm::OpenRouterServerToolsPatch
  def indexed_or_unindexed_call(idx, id) = @tool_calls_by_index[idx] || (id && @indexed_tool_call_ids.exclude?(id) ? @tool_calls[id] : nil)
  def pick_provisional(delta, seen, &) = patch.unique_provisional_slot(available_calls(seen, delta[:name]), &)

  def call_info(call)
    patch.call_slot_info(call, @indexed_tool_call_ids, @provisional_tool_call_ids, @tool_call_events[call.id], cursor_for_call(call))
  end

  def resolve_indexed_tool_call(delta, seen)
    id = normalized_delta_id(delta)
    return indexed_or_unindexed_call(delta[:index], id) || new_index_slot(delta, id, seen) unless delta[:index].nil?
    return blank_id_call(delta, seen) if id.nil?
    return (patch.known_id_available?(@tool_calls[id].object_id, seen) ? @tool_calls[id] : nil) if @tool_calls[id]

    provisional_id_call(delta, seen)
  end

  def provisional_id_call(delta, seen)
    return verified_reserved_call(seen) if verified_reserved_call(seen)
    return nil if seen[:own_reserved] == :deferred

    cands = available_calls(seen, delta[:name]).select do |call|
      provisional?(call) && patch.continuable_slot_args?(call.arguments, delta[:arguments], cursor_for_call(call))
    end
    patch.unique_continuation_slot(cands, delta[:arguments], **call_tail_opts(delta), &:arguments)
  end

  def new_index_slot(delta, id, seen)
    return nil if @indexed_tool_call_ids.size == @tool_calls.size || (id && @tool_calls.key?(id))

    pick_provisional(delta, seen) { new_idx_ok?(it, id, delta) }
  end

  def new_idx_ok?(call, id, delta) = patch.continuable_new_index_slot?(call_info(call), id, delta[:arguments])

  def blank_id_call(delta, seen)
    return verified_reserved_call(seen) if verified_reserved_call(seen)
    return nil if seen[:own_reserved] == :deferred

    cands = available_calls(seen, delta[:name]).select { patch.continuable_slot_args?(it.arguments, delta[:arguments], cursor_for_call(it)) }
    cands = patch.continuation_tail_candidates(cands, delta[:arguments], **call_tail_opts(delta), &:arguments)
    patch.pick_blank_id_slot(cands, latest: @tool_calls[@latest_tool_call_id]) { provisional?(it) }
  end

  def append_indexed_tool_delta(existing, delta) = patch.append_tool_delta_fields!(update_existing_tool_call(existing, delta), delta)

  def start_indexed_tool_call(delta)
    id = (provider_id = normalized_delta_id(delta)) || SecureRandom.uuid
    @provisional_tool_call_ids << id if provider_id.nil?
    @indexed_tool_call_ids << id unless delta[:index].nil?
    @tool_call_order[id] = [patch.tool_call_index_rank(delta[:index]), (@next_tool_call_seq += 1)]
    store_tool_call!(@latest_tool_call_id = id, patch.build_stream_tool_call(id, delta), delta[:index])
  end

  def store_tool_call!(id, tool_call, index)
    @tool_calls[id] = tool_call
    @tool_calls.replace(@tool_calls.sort_by { |key, _| @tool_call_order[key] || [Float::INFINITY, Float::INFINITY] }.to_h)
    index.nil? ? tool_call : (@tool_calls_by_index[index] = tool_call)
  end
end
