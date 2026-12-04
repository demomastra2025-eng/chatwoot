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
  end

  def any_tool_seen? = @any_tool_seen
  def clear_last_key! = (@last_key = nil)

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
    seen = { touched: Set.new, reserved: reserved[:exact], reserved_indexed: reserved[:indexed] }
    join_fragments(deltas.each_with_index.filter_map do |delta, pos|
      delta_fragment(delta, seen.merge(own_reserved: reserved[:by_pos][pos]), on_suppress)
    end)
  end

  def reserved_delta_keys(deltas)
    patch.reserve_event_tool_slots(
      deltas,
      by_index: ->(idx, id) { @key_by_index[idx] || unindexed_key_for_id(id) },
      by_id: ->(id) { latest_key_for_id(id) },
      by_name: ->(info, res) { unique_named_key(info, res) }
    )
  end

  def unique_named_key(info, res)
    return nil if info[:id] && @id_by_key.value?(info[:id])

    patch.unique_named_slot(@id_by_key.keys, info, res) do |key|
      { ref: key, name: @name_by_key[key], arguments: @args_by_key[key], indexed: @index_by_key.key?(key), provisional: @id_by_key[key].nil? }
    end
  end

  def calls_piece(calls, on_suppress)
    @any_tool_seen = true
    join_fragments(calls.filter_map { |map_key, tc| tool_call_fragment(map_key, tc, on_suppress) })
  end

  def delta_fragment(delta, seen, on_suppress)
    id = normalized_token(delta[:id])
    name = normalized_token(delta[:name])
    args = delta[:arguments]
    key = resolve_delta_key(delta[:index], id, name, args, seen)
    on_suppress.call if !key.nil? && !seen[:touched].add?(key)
    apply_fragment(key, name: name, id: id, args: args, on_suppress: on_suppress)
  end

  def resolve_delta_key(index, id, name, args, seen)
    return resolve_indexed_delta_key(index, id, name, args, seen) unless index.nil?
    return resolve_blank_id_key(name, args, seen) if id.nil?

    resolve_unindexed_id_key(id, name, args, seen)
  end

  def resolve_indexed_delta_key(index, id, name, args, seen)
    existing = @key_by_index[index] || unindexed_key_for_id(id) || unindexed_key_for_new_index(id, name, args, seen)
    if existing && seen[:touched].exclude?(existing) && !switched_name?(existing, name) && !distinct_id?(existing, id)
      return bind_index_to_key!(index, existing)
    end

    bind_index_to_key!(index, next_slot_key!)
  end

  def unindexed_key_for_new_index(id, name, args, seen)
    return nil if id && @id_by_key.value?(id)

    patch.unique_provisional_slot(available_keys(seen, name)) do |key|
      !@index_by_key.key?(key) && (id.nil? || @id_by_key[key].nil?) &&
        patch.continuable_for_new_index?(@args_by_key[key], args, provisional: @id_by_key[key].nil?, incoming_id: id)
    end
  end

  def resolve_unindexed_id_key(id, name, args, seen)
    existing = latest_key_for_id(id)
    if existing
      return existing if patch.known_id_available?(existing, seen) && !switched_name?(existing, name)

      return next_slot_key!
    end

    unique_provisional_key(name, args, seen) || next_slot_key!
  end

  def resolve_blank_id_key(name, args, seen)
    candidates = available_keys(seen, name).select { patch.continuable_slot_args?(@args_by_key[it], args) }
    patch.pick_blank_id_slot(candidates, latest: @last_key) { |key| @id_by_key[key].nil? } || next_slot_key!
  end

  def unique_provisional_key(name, args, seen)
    patch.unique_provisional_slot(available_keys(seen, name)) do |key|
      @id_by_key[key].nil? && patch.continuable_slot_args?(@args_by_key[key], args)
    end
  end

  def unindexed_key_for_id(id)
    return nil if id.nil?

    candidates = @id_by_key.each_key.select { |key| @id_by_key[key] == id && !@index_by_key.key?(key) }
    candidates.first if candidates.size == 1
  end

  def bind_index_to_key!(index, key)
    @key_by_index[index] = key
    @index_by_key[key] ||= index
    key
  end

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
    @args_by_key[key] << args if non_empty_string?(args)
    norm_name = normalized_token(name)
    bind_tool_id!(key, id, on_suppress)
    record_tool_name!(key, norm_name, on_suppress) if norm_name
    on_suppress.call if @final_keys.any? && @id_by_key.size > 1
    @final_by_key[key] && non_empty_string?(args) ? args : nil
  end

  def init_slot_key!(key)
    return if @id_by_key.key?(key)

    @id_by_key[key] = nil
    @args_by_key[key] = +''
    @last_key = key
  end

  def record_tool_name!(key, name, on_suppress)
    @name_by_key[key] ||= name
    is_final = (name == Llm::StructuredOutputTool::TOOL_NAME)
    @final_by_key[key] = is_final
    is_final ? @final_keys << [key, @id_by_key[key]] : @non_final_seen = true
    on_suppress.call if (@non_final_seen && @final_keys.any?) || @final_keys.size > 1
  end

  def bind_tool_id!(key, id, on_suppress)
    norm_id = normalized_token(id)
    return if norm_id.nil? || @id_by_key[key] == norm_id

    prev = @id_by_key[key]
    @id_by_key[key] = norm_id
    return (@final_keys << [key, norm_id] if @final_keys.delete?([key, nil])) if prev.nil?

    @final_by_key[key] = false
    on_suppress.call if @final_keys.any?
  end

  def read_attr(obj, method_name) = obj.respond_to?(method_name) ? obj.public_send(method_name) : nil
  def join_fragments(fragments) = fragments.empty? ? nil : fragments.join
  def non_empty_string?(value) = value.is_a?(String) && !value.empty?
end
