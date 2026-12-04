# frozen_string_literal: true

# Tracks streamed tool-call slots for AnswerStream, including provisional late-ID continuations and batch guards.
class Captain::Runtime::AnswerStream::ToolTracker
  def initialize
    @final_by_key = {}
    @id_by_key = {}
    @name_by_key = {}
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
    deltas = Llm::OpenRouterServerToolsPatch.stream_tool_deltas(chunk)
    return deltas_piece(deltas, on_suppress) if deltas.is_a?(Array) && deltas.any?

    tool_calls = read_attr(chunk, :tool_calls)
    calls_piece(tool_calls, on_suppress) if tool_calls.respond_to?(:each) && tool_calls.any?
  end

  private

  def deltas_piece(deltas, on_suppress)
    @any_tool_seen = true
    reserved = reserved_delta_keys(deltas)
    seen = Set.new
    join_fragments(deltas.filter_map { |delta| delta_fragment(delta, seen, reserved, on_suppress) })
  end

  def reserved_delta_keys(deltas)
    Llm::OpenRouterServerToolsPatch.reserve_event_tool_slots(
      deltas,
      by_index: ->(idx, id) { @key_by_index[idx] || unindexed_key_for_id(id) },
      by_id: ->(id) { latest_key_for_id(id) }
    )
  end

  def calls_piece(calls, on_suppress)
    @any_tool_seen = true
    join_fragments(calls.filter_map { |map_key, tc| tool_call_fragment(map_key, tc, on_suppress) })
  end

  def delta_fragment(delta, seen, reserved, on_suppress)
    id = normalized_token(delta[:id])
    name = normalized_token(delta[:name])
    key = resolve_delta_key(delta[:index], id, name, seen, reserved)
    on_suppress.call if !key.nil? && !seen.add?(key)
    apply_fragment(key, name: name, id: id, args: delta[:arguments], on_suppress: on_suppress)
  end

  def resolve_delta_key(index, id, name, seen, reserved)
    return resolve_indexed_delta_key(index, id, name, seen, reserved) unless index.nil?
    return resolve_blank_id_key(name, seen, reserved) if id.nil?

    resolve_unindexed_id_key(id, name, seen, reserved)
  end

  def resolve_indexed_delta_key(index, id, name, seen, reserved)
    existing = @key_by_index[index] || unindexed_key_for_id(id) || unindexed_key_for_new_index(id, name, seen, reserved)
    if existing && seen.exclude?(existing) && !switched_name?(existing, name) && !distinct_id?(existing, id)
      return bind_index_to_key!(index, existing)
    end

    bind_index_to_key!(index, next_slot_key!)
  end

  def unindexed_key_for_new_index(id, name, seen, reserved)
    return nil if id && @id_by_key.value?(id)

    Llm::OpenRouterServerToolsPatch.unique_provisional_slot(available_keys(seen, reserved)) do |key|
      !@index_by_key.key?(key) && (id.nil? || @id_by_key[key].nil?) && !switched_name?(key, name)
    end
  end

  def resolve_unindexed_id_key(id, name, seen, reserved)
    existing = latest_key_for_id(id)
    if existing
      return existing if available_known_id_key?(existing, seen, reserved) && !switched_name?(existing, name)

      return next_slot_key!
    end

    unique_provisional_key(name, seen, reserved) || next_slot_key!
  end

  def resolve_blank_id_key(name, seen, reserved)
    candidates = available_keys(seen, reserved).reject { |key| switched_name?(key, name) }
    Llm::OpenRouterServerToolsPatch.pick_blank_id_slot(candidates, latest: @last_key) { |key| @id_by_key[key].nil? } || next_slot_key!
  end

  def unique_provisional_key(name, seen, reserved)
    Llm::OpenRouterServerToolsPatch.unique_provisional_slot(available_keys(seen, reserved)) do |key|
      @id_by_key[key].nil? && !switched_name?(key, name)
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

  def latest_key_for_id(id) = @id_by_key.keys.reverse_each.find { |key| @id_by_key[key] == id }
  def available_keys(seen, reserved) = @id_by_key.each_key.select { |key| seen.exclude?(key) && reserved[:exact].exclude?(key) }
  def available_known_id_key?(key, seen, reserved) = seen.exclude?(key) && reserved[:indexed].exclude?(key)
  def distinct_id?(key, id) = !id.nil? && !@id_by_key[key].nil? && @id_by_key[key] != id
  def normalized_token(value) = Llm::OpenRouterServerToolsPatch.normalized_tool_token(value)
  def next_slot_key! = [:slot, (@slot_seq += 1)]
  def switched_name?(key, name) = !Llm::OpenRouterServerToolsPatch.compatible_tool_name?(@name_by_key[key], name)

  def tool_call_fragment(map_key, tool_call, on_suppress)
    id = normalized_token(read_attr(tool_call, :id))
    key = id || map_key.to_s.presence || @last_key || next_slot_key!
    apply_fragment(key, name: read_attr(tool_call, :name), id: id, args: read_attr(tool_call, :arguments), on_suppress: on_suppress)
  end

  def apply_fragment(key, name:, id:, args:, on_suppress:)
    unless @id_by_key.key?(key)
      @id_by_key[key] = nil
      @last_key = key
    end
    norm_name = normalized_token(name)
    bind_tool_id!(key, id, on_suppress)
    record_tool_name!(key, norm_name, on_suppress) if norm_name
    on_suppress.call if @final_keys.any? && @id_by_key.size > 1
    @final_by_key[key] && non_empty_string?(args) ? args : nil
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
