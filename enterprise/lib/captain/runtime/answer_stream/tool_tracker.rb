# frozen_string_literal: true

# Tracks streamed tool-call slots for AnswerStream, including provisional late-ID continuations and batch guards.
class Captain::Runtime::AnswerStream::ToolTracker
  include SlotResolver

  def initialize
    @final_by_key = {}
    @id_by_key = {}
    @keys_by_id = {}
    @unindexed_keys_by_id = {}
    @slot_order_by_key = {}
    @name_by_key = {}
    @args_by_key = {}
    @cursor_by_key = {}
    @key_by_index = {}
    @index_by_key = {}
    @events_by_key = {}
    @final_keys = Set.new
    @suppressed_final_keys = Set.new
    @last_key = nil
    @slot_seq = @slot_order_seq = @event_seq = 0
    @any_tool_seen = @non_final_seen = @id_conflict = false
  end

  def any_tool_seen? = @any_tool_seen
  def clear_last_key! = (@last_key = nil)
  def unresolved_contention? = patch.unresolved_provisional_contention?(slot_infos)

  def final_conflict?
    @id_conflict || unresolved_contention? || (@final_keys.any? && (@non_final_seen || @id_by_key.size > 1 || @final_keys.size > 1))
  end

  def resolved_final_arguments
    return nil if final_conflict? || @id_by_key.size != 1

    key = @id_by_key.each_key.first
    args = @final_by_key[key] ? @args_by_key[key] : nil
    args.dup if non_empty_string?(args) && Llm::OpenRouterStreamJsonPrefix.valid_utf8_string?(args)
  end

  def extract_piece(chunk, on_suppress:)
    deltas = patch.stream_tool_deltas(chunk)
    return deltas_piece(deltas, on_suppress) if deltas.is_a?(Array) && deltas.any?

    tool_calls = read_attr(chunk, :tool_calls)
    calls_piece(tool_calls, on_suppress) if tool_calls.respond_to?(:each) && tool_calls.any?
  end

  private

  def with_suppress_guard(on_suppress)
    @any_tool_seen = true
    suppressed = false
    notify = -> { (suppressed = true) && on_suppress.call }
    entries = yield(notify)
    blocked = suppressed || immediate_final_conflict?
    join_fragments(entries.filter_map { |entry| resolve_guarded_piece(entry, blocked) })
  end

  def resolve_guarded_piece(entry, blocked)
    key, piece = entry
    return nil unless non_empty_string?(piece)
    return nil if blocked && @suppressed_final_keys.add?(key)

    piece unless @suppressed_final_keys.include?(key)
  end

  def deltas_piece(deltas, on_suppress)
    with_suppress_guard(on_suppress) do |notify|
      reserved = reserved_delta_keys(deltas)
      seen = patch.event_seen_state(reserved, event_seq: (deltas.size > 1 ? (@event_seq += 1) : nil))
      pieces = deltas.each_with_index.filter_map { |d, pos| delta_fragment(d, patch.item_seen_state(seen, reserved, pos), notify) }
      reconcile_deferred_slots!(notify)
      pieces
    end
  end

  def calls_piece(calls, on_suppress)
    with_suppress_guard(on_suppress) { |notify| calls.filter_map { |map_key, tc| tool_call_fragment(map_key, tc, notify) } }
  end

  def reconcile_deferred_slots!(on_suppress)
    patch.deferred_provisional_reconciliations(slot_infos).each do |rec_key, don_key|
      absorb_deferred_slot!(rec_key, don_key, on_suppress) if @id_by_key.key?(rec_key) && @id_by_key.key?(don_key)
    end
  end

  def absorb_deferred_slot!(rec_key, don_key, on_suppress)
    @cursor_by_key[rec_key] = @cursor_by_key.delete(don_key) if @args_by_key[rec_key].empty? && @cursor_by_key.key?(don_key)
    @args_by_key[rec_key] << @args_by_key[don_key]
    carried_name = @name_by_key[don_key]
    merge_slot_events!(don_key, rec_key)
    retire_placeholder_key!(don_key, rec_key)
    record_tool_name!(rec_key, carried_name) if @name_by_key[rec_key].nil? && carried_name
    on_suppress.call if immediate_final_conflict?
  end

  def reserved_delta_keys(deltas)
    patch.reserve_event_tool_slots(deltas, slots: slot_infos,
                                           by_index: ->(idx, id) { @key_by_index[idx] || unindexed_key_for_id(id) },
                                           by_id: method(:latest_key_for_id), active_index: ->(idx) { @key_by_index[idx] })
  end

  def slot_infos
    @id_by_key.each_key.map do |key|
      { ref: key, slot: key, id: @id_by_key[key], name: @name_by_key[key], arguments: @args_by_key[key],
        cursor: cursor_for_key(key), indexed: @index_by_key.key?(key), provisional: @id_by_key[key].nil?, events: @events_by_key[key] }
    end
  end

  def cursor_for_key(key) = (@cursor_by_key[key] ||= Llm::OpenRouterStreamJsonPrefix::Cursor.new)

  def delta_fragment(delta, seen, on_suppress)
    id = normalized_token(delta[:id])
    name = normalized_token(delta[:name])
    key, carried_name = resolve_delta_key(delta[:index], id, name, delta[:arguments], seen)
    on_suppress.call if !key.nil? && !patch.mark_slot_touched!(seen, key)
    (@events_by_key[key] ||= Set.new) << seen[:event_seq] if key && seen[:event_seq]
    apply_fragment(key, name: name || carried_name, id: id, args: delta[:arguments], on_suppress: on_suppress)
  end

  def tool_call_fragment(map_key, tool_call, on_suppress)
    id = normalized_token(read_attr(tool_call, :id))
    key = id || map_key.to_s.presence || @last_key || next_slot_key!
    apply_fragment(key, name: read_attr(tool_call, :name), id: id, args: read_attr(tool_call, :arguments), on_suppress: on_suppress)
  end

  def apply_fragment(key, name:, id:, args:, on_suppress:)
    init_slot_key!(key)
    was_final = @final_by_key[key]
    @args_by_key[key] << args if non_empty_string?(args)
    bind_tool_id!(key, id, on_suppress)
    record_tool_name!(key, normalized_token(name))
    conflict = immediate_final_conflict?
    on_suppress.call if conflict
    return nil if conflict && @suppressed_final_keys.add?(key)

    final_fragment_entry(key, was_final, args)
  end

  def final_fragment_entry(key, was_final, args)
    return nil if !@final_by_key[key] || @suppressed_final_keys.include?(key)

    piece = was_final ? args : @args_by_key[key].dup
    [key, piece] if non_empty_string?(piece)
  end

  def immediate_final_conflict?
    return false if @final_keys.empty?
    return true if @id_conflict || @non_final_seen
    return false unless @id_by_key.size > 1 || @final_keys.size > 1

    single_placeholder_final_conflict?
  end

  def single_placeholder_final_conflict?
    return true unless @id_by_key.size == 2 && @index_by_key.size == 1

    idx_key = @index_by_key.each_key.first
    unidx_key = @id_by_key.each_key.find { |key| key != idx_key }
    return true unless unindexed_final_candidate?(unidx_key)

    placeholders = deferred_final_placeholder?(idx_key, [unidx_key]) ? [idx_key] : []
    patch.immediate_final_conflict?(total_keys: 2, final_keys: @final_keys, non_final_seen: @non_final_seen,
                                    placeholders: placeholders, unindexed_finals: 1)
  end

  def unindexed_final_candidate?(key)
    !@index_by_key.key?(key) && (@final_by_key[key] || @name_by_key[key].nil?) &&
      patch.complete_json_object?(@args_by_key[key], cursor_for_key(key))
  end

  def deferred_final_placeholder?(key, finals) = empty_final_placeholder?(key) && finals.any? { reconcilable_final_events?(key, it) }

  def empty_final_placeholder?(key)
    @index_by_key.key?(key) && @id_by_key[key].nil? &&
      !patch.non_blank_string?(@args_by_key[key], cursor_for_key(key)) && (@name_by_key[key].nil? || @final_by_key[key])
  end

  def reconcilable_final_events?(p_key, f_key) = !Llm::OpenRouterStreamToolMatcher.disjoint_events?(@events_by_key[p_key], @events_by_key[f_key])

  def init_slot_key!(key)
    return if @id_by_key.key?(key)

    @id_by_key[key] = nil
    @slot_order_by_key[key] = (@slot_order_seq += 1)
    @args_by_key[key] = +''
    @cursor_by_key[key] = Llm::OpenRouterStreamJsonPrefix::Cursor.new
    @last_key = key
  end

  def record_tool_name!(key, name)
    return unless name

    @name_by_key[key] ||= name
    @final_by_key[key] = (name == Llm::StructuredOutputTool::TOOL_NAME)
    @final_by_key[key] ? @final_keys << [key, @id_by_key[key]] : @non_final_seen = true
  end

  def bind_tool_id!(key, id, on_suppress)
    norm_id = normalized_token(id)
    return if norm_id.nil? || @id_by_key[key] == norm_id

    prev = @id_by_key[key]
    @id_by_key[key] = norm_id
    reindex_key_id!(key, prev, norm_id)
    return (@final_keys << [key, norm_id] if @final_keys.delete?([key, nil])) if prev.nil?

    @id_conflict = true
    @final_by_key[key] = false
    on_suppress.call if @final_keys.any?
  end

  def patch = Llm::OpenRouterServerToolsPatch
  def normalized_token(value) = patch.normalized_tool_token(value)
  def read_attr(obj, method_name) = obj.respond_to?(method_name) ? obj.public_send(method_name) : nil
  def join_fragments(fragments) = fragments.empty? ? nil : fragments.join
  def non_empty_string?(value) = value.is_a?(String) && !value.empty?
end
