# frozen_string_literal: true

# Tracks streamed tool-call slots for AnswerStream, including provisional late-ID continuations and batch guards.
class Captain::Runtime::AnswerStream::ToolTracker
  def initialize
    @final_by_key = {}
    @id_by_key = {}
    @name_by_key = {}
    @args_by_key = {}
    @key_by_index = {}
    @index_by_key = {}
    @final_keys = Set.new
    @last_key = nil
    @slot_seq = 0
    @any_tool_seen = false
    @non_final_seen = false
    @id_conflict = false
  end

  def any_tool_seen? = @any_tool_seen
  def clear_last_key! = (@last_key = nil)
  def final_conflict? = @id_conflict || (@final_keys.any? && (@non_final_seen || @id_by_key.size > 1 || @final_keys.size > 1))

  def resolved_final_arguments
    key = !final_conflict? && @id_by_key.size == 1 ? @id_by_key.each_key.first : nil
    key && @final_by_key[key] && non_empty_string?(@args_by_key[key]) ? @args_by_key[key].dup : nil
  end

  def extract_piece(chunk, on_suppress:)
    deltas = patch.stream_tool_deltas(chunk)
    return deltas_piece(deltas, on_suppress) if deltas.is_a?(Array) && deltas.any?

    tool_calls = read_attr(chunk, :tool_calls)
    calls_piece(tool_calls, on_suppress) if tool_calls.respond_to?(:each) && tool_calls.any?
  end

  private

  def deltas_piece(deltas, on_suppress)
    @any_tool_seen = true
    reserved = reserved_delta_keys(deltas)
    seen = patch.event_seen_state(reserved)
    join_fragments(deltas.each_with_index.filter_map { |d, pos| delta_fragment(d, patch.item_seen_state(seen, reserved, pos), on_suppress) })
  end

  def reserved_delta_keys(deltas)
    patch.reserve_event_tool_slots(deltas, slots: @id_by_key.each_key.map { key_slot_info(it) },
                                           by_index: ->(idx, id) { @key_by_index[idx] || unindexed_key_for_id(id) },
                                           by_id: method(:latest_key_for_id), active_index: ->(idx) { @key_by_index[idx] })
  end

  def key_slot_info(key)
    { ref: key, id: @id_by_key[key], name: @name_by_key[key], arguments: @args_by_key[key],
      indexed: @index_by_key.key?(key), provisional: @id_by_key[key].nil? }
  end

  def calls_piece(calls, on_suppress)
    @any_tool_seen = true
    join_fragments(calls.filter_map { |map_key, tc| tool_call_fragment(map_key, tc, on_suppress) })
  end

  def delta_fragment(delta, seen, on_suppress)
    id = normalized_token(delta[:id])
    name = normalized_token(delta[:name])
    key, carried_name = resolve_delta_key(delta[:index], id, name, delta[:arguments], seen)
    on_suppress.call if !key.nil? && !seen[:touched].add?(key)
    apply_fragment(key, name: name || carried_name, id: id, args: delta[:arguments], on_suppress: on_suppress)
  end

  def resolve_delta_key(index, id, name, args, seen)
    return resolve_indexed_delta_key(index, id, name, args, seen) unless index.nil?

    [id.nil? ? resolve_blank_id_key(name, args, seen) : resolve_unindexed_id_key(id, name, args, seen), nil]
  end

  def resolve_indexed_delta_key(index, id, name, args, seen)
    reconciled = reconcile_placeholder_key!(index, seen)
    return reconciled if reconciled

    existing = reusable_indexed_key(index, id, name, args, seen)
    [bind_index_to_key!(index, existing || next_slot_key!), nil]
  end

  def reusable_indexed_key(index, id, name, args, seen)
    existing = @key_by_index[index] || unindexed_key_for_id(id) || unindexed_key_for_new_index(id, name, args, seen)
    existing if existing && seen[:touched].exclude?(existing) && !switched_name?(existing, name) && !distinct_id?(existing, id)
  end

  def reconcile_placeholder_key!(index, seen)
    placeholder, target = reconcilable_keys(index, seen)
    return nil unless placeholder

    carried_name = @name_by_key[placeholder]
    retire_placeholder_key!(placeholder, target)
    [bind_index_to_key!(index, target), carried_name]
  end

  def reconcilable_keys(index, seen)
    placeholder = @key_by_index[index]
    target = seen[:own_reconcile]
    [placeholder, target] if placeholder && target && @id_by_key.key?(target) && [placeholder, target].none? { seen[:touched].include?(it) }
  end

  def retire_placeholder_key!(placeholder, target)
    [@id_by_key, @name_by_key, @args_by_key, @final_by_key, @index_by_key].each { it.delete(placeholder) }
    @key_by_index.delete_if { |_, value| value == placeholder }
    @final_keys.delete_if { |slot_key, _| slot_key == placeholder }
    @last_key = target if @last_key == placeholder
  end

  def unindexed_key_for_new_index(id, name, args, seen)
    return nil if id && @id_by_key.value?(id)

    patch.unique_provisional_slot(available_keys(seen, name)) do |key|
      !@index_by_key.key?(key) && (id.nil? || @id_by_key[key].nil?) &&
        patch.continuable_for_new_index?(@args_by_key[key], args, provisional: @id_by_key[key].nil?, incoming_id: id)
    end
  end

  def resolve_unindexed_id_key(id, name, args, seen)
    if (existing = latest_key_for_id(id))
      return patch.known_id_available?(existing, seen) && !switched_name?(existing, name) ? existing : next_slot_key!
    end

    unique_provisional_key(name, args, seen) || next_slot_key!
  end

  def resolve_blank_id_key(name, args, seen)
    candidates = available_keys(seen, name).select { patch.continuable_slot_args?(@args_by_key[it], args) }
    patch.pick_blank_id_slot(candidates, latest: @last_key) { |key| @id_by_key[key].nil? } || next_slot_key!
  end

  def unique_provisional_key(name, args, seen)
    patch.unique_provisional_slot(available_keys(seen, name)) { @id_by_key[it].nil? && patch.continuable_slot_args?(@args_by_key[it], args) }
  end

  def unindexed_key_for_id(id) = id && patch.unique_provisional_slot(@id_by_key.keys) { @id_by_key[it] == id && !@index_by_key.key?(it) }

  def bind_index_to_key!(index, key) = ((@key_by_index[index] = key).tap { @index_by_key[it] ||= index })

  def patch = Llm::OpenRouterServerToolsPatch
  def latest_key_for_id(id) = @id_by_key.keys.reverse_each.find { |key| @id_by_key[key] == id }
  def available_keys(seen, name = nil) = @id_by_key.each_key.select { |key| patch.compatible_slot?(key, @name_by_key[key], seen, name) }
  def distinct_id?(key, id) = !id.nil? && !@id_by_key[key].nil? && @id_by_key[key] != id
  def normalized_token(value) = patch.normalized_tool_token(value)
  def next_slot_key! = [:slot, (@slot_seq += 1)]
  def switched_name?(key, name) = !patch.compatible_tool_name?(@name_by_key[key], name)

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
    on_suppress.call if immediate_final_conflict?
    final_fragment_piece(key, was_final, args)
  end

  def final_fragment_piece(key, was_final, args)
    return nil unless @final_by_key[key]

    piece = was_final ? args : @args_by_key[key].dup
    piece if non_empty_string?(piece)
  end

  def immediate_final_conflict?
    return true if @id_conflict && @final_keys.any?

    patch.immediate_final_conflict?(
      total_keys: @id_by_key.size, final_keys: @final_keys, non_final_seen: @non_final_seen,
      placeholders: @id_by_key.each_key.select { deferred_final_placeholder?(it) },
      unindexed_finals: @id_by_key.each_key.count { unindexed_final_candidate?(it) }
    )
  end

  def unindexed_final_candidate?(key)
    !@index_by_key.key?(key) && (@final_by_key[key] || @name_by_key[key].nil?) && patch.complete_json_object?(@args_by_key[key])
  end

  def deferred_final_placeholder?(key)
    @index_by_key.key?(key) && @id_by_key[key].nil? && !patch.non_blank_string?(@args_by_key[key]) && (@name_by_key[key].nil? || @final_by_key[key])
  end

  def init_slot_key!(key)
    return if @id_by_key.key?(key)

    @id_by_key[key] = nil
    @args_by_key[key] = +''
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
    return (@final_keys << [key, norm_id] if @final_keys.delete?([key, nil])) if prev.nil?

    @id_conflict = true
    @final_by_key[key] = false
    on_suppress.call if @final_keys.any?
  end

  def read_attr(obj, method_name) = obj.respond_to?(method_name) ? obj.public_send(method_name) : nil
  def join_fragments(fragments) = fragments.empty? ? nil : fragments.join
  def non_empty_string?(value) = value.is_a?(String) && !value.empty?
end
