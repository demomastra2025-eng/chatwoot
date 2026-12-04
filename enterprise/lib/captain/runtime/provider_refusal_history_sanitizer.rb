# frozen_string_literal: true

module Captain::Runtime::ProviderRefusalHistorySanitizer
  VENDOR_THINKING_KEYS = %w[thinking thinking_signature reasoning reasoning_details native_reasoning].flat_map { |k| [k.to_sym, k] }.freeze

  module_function

  def sanitize(messages, global_dedup: true, used_ids: nil)
    list = strip_vendor_thinking(messages)
    excluded = global_dedup ? excluded_tool_call_ids(list) : Set.new
    reserved = used_ids ? (used_ids | assistant_tool_call_ids(list)) : nil
    ctx = { excluded: excluded, used_ids: used_ids, reserved: reserved }
    result = []
    index = 0
    index = append_step(result, list, index, ctx) while index < list.length
    result
  end

  def drop_trailing_assistant_messages(messages)
    Array(messages).dup.tap { |res| res.pop while res.last.is_a?(Hash) && hash_field(res.last, :role) == 'assistant' }
  end

  def assistant_tool_call_ids(list) = all_assistant_tool_calls(list).filter_map { |tc| hash_field(tc, :id).presence }.to_set

  def strip_vendor_thinking(messages) = Array(messages).map { |m| m.is_a?(Hash) ? m.except(*VENDOR_THINKING_KEYS) : m }

  def excluded_tool_call_ids(list)
    counts = Hash.new(0)
    ids = Set.new
    all_assistant_tool_calls(list).each { |tc| tally_tool_call!(tc, counts, ids) }
    counts.each_with_object(ids) { |(id, count), acc| acc << id if count > 1 }
  end

  def all_assistant_tool_calls(list)
    Array(list).select { |msg| msg.is_a?(Hash) && hash_field(msg, :role) == 'assistant' }.flat_map { |msg| assistant_tool_calls(msg) }
  end

  def tally_tool_call!(tool_call, counts, ids)
    id = hash_field(tool_call, :id)
    return if id.blank?

    counts[id] += 1
    ids << id if hash_field(tool_call, :name) == Llm::StructuredOutputTool::TOOL_NAME
  end

  def append_step(result, list, index, ctx)
    message = list[index]
    if message.is_a?(Hash)
      role = hash_field(message, :role)
      return index + 1 if role == 'tool'
      return append_tool_exchange(result, list, index, ctx) if role == 'assistant' && assistant_tool_calls(message).any?
    end
    result << message
    index + 1
  end

  def append_tool_exchange(result, list, assistant_index, ctx)
    assistant_msg = list[assistant_index]
    following_tools = list[(assistant_index + 1)..].take_while { |m| m.is_a?(Hash) && hash_field(m, :role) == 'tool' }
    business_calls = extract_business_tool_calls(assistant_msg, ctx[:excluded])
    kept_tools, answered_ids = match_contiguous_tool_results(business_calls, following_tools)
    kept_calls, kept_tools = disambiguate_exchange_ids(business_calls, kept_tools, answered_ids, ctx)
    sanitized = finalize_assistant(assistant_msg, kept_calls)
    result << sanitized if sanitized
    result.concat(kept_tools) if sanitized && kept_calls.any?
    assistant_index + 1 + following_tools.length
  end

  def disambiguate_exchange_ids(business_calls, kept_tools, answered_ids, ctx)
    kept_calls = business_calls.select { |tc| answered_ids.include?(hash_field(tc, :id)) }
    return [kept_calls, kept_tools] unless ctx[:used_ids] && kept_calls.any?

    remap = allocate_id_remap(kept_calls, ctx[:used_ids], ctx[:reserved])
    [remap_field(kept_calls, :id, remap), remap_field(kept_tools, :tool_call_id, remap)]
  end

  def allocate_id_remap(kept_calls, used_ids, reserved)
    kept_calls.each_with_object({}) do |tc, remap|
      old_id = hash_field(tc, :id)
      new_id = used_ids.include?(old_id) ? next_unique_id(old_id, used_ids, reserved) : old_id
      used_ids << new_id
      reserved << new_id
      remap[old_id] = new_id
    end
  end

  def next_unique_id(base_id, used_ids, reserved)
    seq = 2
    seq += 1 while used_ids.include?("#{base_id}__#{seq}") || reserved.include?("#{base_id}__#{seq}")
    "#{base_id}__#{seq}"
  end

  def remap_field(items, field, remap)
    items.map { |item| (new_id = remap[hash_field(item, field)]) == hash_field(item, field) ? item : set_field(item, field, new_id) }
  end

  def extract_business_tool_calls(message, excluded_ids)
    calls = assistant_tool_calls(message)
    counts = calls.each_with_object(Hash.new(0)) { |tc, map| map[hash_field(tc, :id)] += 1 if hash_field(tc, :id).present? }
    calls.select do |tc|
      id = hash_field(tc, :id)
      id.present? && counts[id] == 1 && excluded_ids.exclude?(id) && hash_field(tc, :name) != Llm::StructuredOutputTool::TOOL_NAME
    end
  end

  def match_contiguous_tool_results(business_calls, following_tools)
    allowed = business_calls.to_set { |tc| hash_field(tc, :id) }
    seen = Set.new
    kept = following_tools.select { |m| (id = hash_field(m, :tool_call_id)).present? && allowed.include?(id) && seen.add?(id) }
    [kept, seen]
  end

  def finalize_assistant(message, kept_calls)
    return set_field(message, :tool_calls, kept_calls) if kept_calls.present?
    return nil if assistant_tool_calls(message).any? { |tc| hash_field(tc, :name) == Llm::StructuredOutputTool::TOOL_NAME }

    cleaned = message.except(:tool_calls, 'tool_calls')
    Llm::MessageFormat.content_empty?(cleaned[:content] || cleaned['content']) ? nil : cleaned
  end

  def assistant_tool_calls(message) = Array(message[:tool_calls] || message['tool_calls']).grep(Hash)
  def set_field(hash, key, value) = hash.dup.tap { |c| c[c.key?(key) ? key : key.to_s] = value }
  def hash_field(hash, key) = (hash[key] || hash[key.to_s]).to_s
end
