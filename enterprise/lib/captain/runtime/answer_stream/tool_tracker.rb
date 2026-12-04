# frozen_string_literal: true

# Tracks streamed tool-call slots for AnswerStream, including provisional late-ID continuations and batch guards.
class Captain::Runtime::AnswerStream::ToolTracker
  def initialize
    @final_by_key = {}
    @id_by_key = {}
    @name_by_key = {}
    @final_keys = Set.new
    @last_key = nil
    @provisional_seq = 0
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
    reserved = deltas.filter_map { |delta| delta[:index] unless delta[:index].nil? }.to_set
    seen = Set.new
    join_fragments(deltas.filter_map { |delta| delta_fragment(delta, seen, reserved, on_suppress) })
  end

  def calls_piece(calls, on_suppress)
    @any_tool_seen = true
    join_fragments(calls.filter_map { |map_key, tc| tool_call_fragment(map_key, tc, on_suppress) })
  end

  def delta_fragment(delta, seen, reserved, on_suppress)
    key = resolve_delta_key(delta, seen, reserved)
    on_suppress.call if !key.nil? && !seen.add?(key)
    apply_fragment(key, name: delta[:name], id: delta[:id], args: delta[:arguments], on_suppress: on_suppress)
  end

  def resolve_delta_key(delta, seen, reserved)
    return delta[:index] unless delta[:index].nil?

    id = delta[:id].to_s.strip.presence
    return unindexed_blank_id_key(reserved) if id.nil?

    existing = @id_by_key.key(id)
    return existing if existing && reserved.exclude?(existing)

    unique_provisional_key(delta[:name], seen, reserved) || id
  end

  def unindexed_blank_id_key(reserved)
    !@last_key.nil? && reserved.exclude?(@last_key) ? @last_key : next_provisional_key!
  end

  def unique_provisional_key(name, seen, reserved)
    open_keys = @id_by_key.each_key.select { |key| @id_by_key[key].nil? }
    key = open_keys.size == 1 ? open_keys.first : nil
    return nil if key.nil? || blocked_provisional_key?(key, name, seen, reserved)

    key
  end

  def blocked_provisional_key?(key, name, seen, reserved)
    seen.include?(key) || reserved.include?(key) || switched_name?(key, name)
  end

  def switched_name?(key, name)
    prev = @name_by_key[key]
    name.present? && prev.present? && prev != name.to_s
  end

  def next_provisional_key! = [:provisional, (@provisional_seq += 1)]

  def tool_call_fragment(map_key, tool_call, on_suppress)
    id = read_attr(tool_call, :id)
    key = id.present? ? id.to_s : (map_key.to_s.presence || @last_key || next_provisional_key!)
    apply_fragment(key, name: read_attr(tool_call, :name), id: id, args: read_attr(tool_call, :arguments), on_suppress: on_suppress)
  end

  def apply_fragment(key, name:, id:, args:, on_suppress:)
    @id_by_key[key] = nil unless @id_by_key.key?(key)
    @last_key = key
    bind_tool_id!(key, id, on_suppress)
    record_tool_name!(key, name, on_suppress) if name.present?
    on_suppress.call if @final_keys.any? && @id_by_key.size > 1
    @final_by_key[key] && non_empty_string?(args) ? args : nil
  end

  def record_tool_name!(key, name, on_suppress)
    @name_by_key[key] ||= name.to_s
    is_final = (name.to_s == Llm::StructuredOutputTool::TOOL_NAME)
    @final_by_key[key] = is_final
    is_final ? @final_keys << [key, @id_by_key[key]] : @non_final_seen = true
    on_suppress.call if (@non_final_seen && @final_keys.any?) || @final_keys.size > 1
  end

  def bind_tool_id!(key, id, on_suppress)
    norm_id = id.to_s.strip.presence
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
