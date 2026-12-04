# frozen_string_literal: true

module Llm; end

module Llm::OpenRouterServerToolsPatch
  SERVER_TOOLS_PARAM = :openrouter_server_tools_payload
  OMIT_TEMPERATURE_PARAM = :openrouter_omit_temperature
  STREAM_STACK_KEY = :onelink_openrouter_stream_meta_stack
  MESSAGE_STOP_INFO_IVAR = :@onelink_provider_stop_info
  STREAM_TOOL_DELTAS_IVAR = :@onelink_stream_tool_deltas
  STREAM_CHUNK_STATUS_IVAR = :@onelink_stream_chunk_status

  module StreamAccumulatorPatch
    private

    def handle_chunk_content(chunk)
      deltas = Llm::OpenRouterServerToolsPatch.stream_tool_deltas(chunk)
      return accumulate_indexed_tool_deltas(deltas) if deltas.is_a?(Array) && deltas.any?

      super
    end

    def accumulate_indexed_tool_deltas(deltas)
      @tool_calls_by_index ||= {}
      @provisional_tool_call_ids ||= Set.new
      seen_slots = Set.new
      deltas.each { |delta| accumulate_indexed_tool_delta(delta, seen_slots) }
    end

    def accumulate_indexed_tool_delta(delta, seen_slots)
      duplicate_in_event = duplicate_event_slot?(delta, seen_slots)
      existing = duplicate_in_event ? nil : resolve_indexed_tool_call(delta)
      if existing && continuation_tool_delta?(existing, delta)
        append_indexed_tool_delta(existing, delta)
      else
        start_indexed_tool_call(delta)
      end
    end

    def duplicate_event_slot?(delta, seen_slots)
      key = delta_event_slot_key(delta)
      key ? !seen_slots.add?(key) : false
    end

    def delta_event_slot_key(delta)
      return [:index, delta[:index]] unless delta[:index].nil?

      id = delta[:id].to_s.strip.presence
      [:id, id] if id
    end

    def resolve_indexed_tool_call(delta)
      return @tool_calls_by_index[delta[:index]] unless delta[:index].nil?

      id = delta[:id].to_s.strip.presence
      return @tool_calls[id] if id && @tool_calls.key?(id)

      latest = @tool_calls[@latest_tool_call_id]
      latest if id.nil? || provisional_tool_call?(latest)
    end

    def provisional_tool_call?(tool_call) = tool_call && @provisional_tool_call_ids&.include?(tool_call.id)

    def continuation_tool_delta?(existing, delta)
      id = delta[:id].to_s.strip.presence
      name = delta[:name].to_s.strip.presence
      id_ok = id.nil? || existing.id == id || provisional_tool_call?(existing)
      id_ok && (name.nil? || existing.name.blank? || existing.name == name)
    end

    def append_indexed_tool_delta(existing, delta)
      target = update_existing_tool_call(existing, delta)
      fragment = delta[:arguments]
      target.arguments << fragment if fragment.is_a?(String) && !fragment.empty?
      sig = delta[:thought_signature]
      target.thought_signature = sig if sig && target.thought_signature.nil?
    end

    def update_existing_tool_call(existing, delta)
      provider_id = delta[:id].to_s.strip.presence
      new_id = provisional_tool_call?(existing) && provider_id ? provider_id : existing.id
      new_name = existing.name.presence || delta[:name].to_s.strip.presence
      return existing if new_id == existing.id && new_name == existing.name

      replace_tool_call_entry(existing, id: new_id, name: new_name, index: delta[:index])
    end

    def replace_tool_call_entry(existing, id:, name:, index:)
      old_id = existing.id
      updated = RubyLLM::ToolCall.new(
        id: id, name: name, arguments: existing.arguments, thought_signature: existing.thought_signature
      )
      promote_tool_call_key!(existing, updated, old_id: old_id, new_id: id, index: index)
      updated
    end

    def promote_tool_call_key!(existing, updated, old_id:, new_id:, index:)
      @provisional_tool_call_ids.delete(old_id) if old_id != new_id
      replace_tool_call_key_in_place!(old_id, new_id, updated)
      @tool_calls_by_index.transform_values! { |tc| tc.equal?(existing) ? updated : tc }
      @tool_calls_by_index[index] = updated unless index.nil?
      @latest_tool_call_id = new_id if @latest_tool_call_id == old_id
    end

    def replace_tool_call_key_in_place!(old_id, new_id, value)
      return @tool_calls[new_id] = value if old_id == new_id || !@tool_calls.key?(old_id)

      rebuilt = {}
      @tool_calls.each do |key, entry|
        if key == old_id
          rebuilt[new_id] = value
        elsif key != new_id
          rebuilt[key] = entry
        end
      end
      @tool_calls.replace(rebuilt)
    end

    def start_indexed_tool_call(delta)
      provider_id = delta[:id].to_s.strip.presence
      tool_call_id = provider_id || SecureRandom.uuid
      args = delta[:arguments]
      buffer = args.is_a?(String) && !args.empty? ? +args : +''
      tc = RubyLLM::ToolCall.new(
        id: tool_call_id, name: delta[:name].to_s.strip.presence,
        arguments: buffer, thought_signature: delta[:thought_signature]
      )
      @provisional_tool_call_ids << tool_call_id if provider_id.nil?
      @tool_calls[tool_call_id] = tc
      @tool_calls_by_index[delta[:index]] = tc unless delta[:index].nil?
      @latest_tool_call_id = tool_call_id
    end
  end

  def self.provider_stop_info(message)
    return {} unless message.instance_variable_defined?(MESSAGE_STOP_INFO_IVAR)

    message.instance_variable_get(MESSAGE_STOP_INFO_IVAR) || {}
  end

  def self.stream_tool_deltas(chunk)
    return nil unless chunk.instance_variable_defined?(STREAM_TOOL_DELTAS_IVAR)

    chunk.instance_variable_get(STREAM_TOOL_DELTAS_IVAR)
  end

  def self.stream_chunk_status(chunk)
    return nil unless chunk.instance_variable_defined?(STREAM_CHUNK_STATUS_IVAR)

    chunk.instance_variable_get(STREAM_CHUNK_STATUS_IVAR)
  end

  def self.attach_stop_info!(message, **info)
    return message unless message

    payload = build_stop_info_payload(info)
    message.instance_variable_set(MESSAGE_STOP_INFO_IVAR, payload) if payload.any?
    message
  end

  def self.build_stop_info_payload(info)
    calls = normalize_stop_tool_calls(info[:tool_calls])
    {
      finish_reasons: normalize_finish_reasons(info[:finish_reasons]),
      refusal: stripped_string_presence(info[:refusal]),
      tool_call_names: normalized_stop_tool_names(info[:tool_call_names], calls).presence,
      tool_calls: calls.presence,
      content: stripped_string_presence(info[:content])
    }.compact
  end

  def self.normalize_finish_reasons(reasons)
    Array(reasons).filter_map { |item| item.to_s.strip.downcase.presence }.uniq.presence
  end

  def self.stripped_string_presence(value)
    value.is_a?(String) ? value.strip.presence : nil
  end

  def self.normalized_stop_tool_names(raw_names, calls)
    names = Array(raw_names).filter_map { |item| item.to_s.strip.presence }
    names.empty? ? calls.filter_map { |slot| slot[:name] } : names
  end

  def self.normalize_stop_tool_calls(tool_calls)
    Array(tool_calls).filter_map do |slot|
      next unless slot.is_a?(Hash)

      id = (slot[:id] || slot['id']).to_s.strip.presence
      name = (slot[:name] || slot['name']).to_s.strip.presence
      { id: id, name: name } if id || name
    end
  end

  def complete(messages, tools:, temperature:, model:, params: {}, headers: {}, schema: nil, thinking: nil, tool_prefs: nil, &block)
    normalized_params = params.respond_to?(:to_h) ? params.to_h.deep_dup : {}
    if disable_reasoning_with_flag?(model, thinking)
      normalized_params.except!(:reasoning, 'reasoning', :reasoning_effort, 'reasoning_effort')
      normalized_params[:reasoning] = { enabled: false }
      thinking = nil
    end
    server_tools = Array(normalized_params.delete(SERVER_TOOLS_PARAM) || normalized_params.delete(SERVER_TOOLS_PARAM.to_s)).compact_blank
    omit_temperature = normalized_params.delete(OMIT_TEMPERATURE_PARAM) || normalized_params.delete(OMIT_TEMPERATURE_PARAM.to_s)
    normalized_temperature = omit_temperature ? nil : maybe_normalize_temperature(temperature, model)
    if server_tools.blank?
      return super(
        messages,
        tools: tools,
        temperature: normalized_temperature,
        model: model,
        params: normalized_params,
        headers: headers,
        schema: schema,
        thinking: thinking,
        tool_prefs: tool_prefs,
        &block
      )
    end

    payload = render_payload(
      messages,
      tools: tools,
      tool_prefs: tool_prefs,
      temperature: normalized_temperature,
      model: model,
      stream: block.present?,
      schema: schema,
      thinking: thinking
    )
    payload[:tools] = Array(payload[:tools]) + server_tools
    payload = RubyLLM::Utils.deep_merge(payload, normalized_params)

    if block
      stream_response @connection, payload, headers, &block
    else
      sync_response @connection, payload, headers
    end
  end

  def stream_response(connection, payload, additional_headers = {}, &)
    stack = (Thread.current[STREAM_STACK_KEY] ||= [])
    meta = { finish_reasons: [], refusal: +'', content: +'', stream_tool_calls: [], stream_tool_calls_by_index: {} }
    stack.push(meta)
    attach_stream_stop_info!(super, meta)
  rescue JSON::ParserError => e
    attach_stream_stop_info!(e, meta, include_content: true)
    raise
  ensure
    stack&.pop
    Thread.current[STREAM_STACK_KEY] = nil if stack&.empty?
  end

  def build_chunk(data)
    capture_stream_stop_info!(data)
    chunk = super
    attach_stream_tool_deltas!(chunk, data)
    attach_stream_chunk_status!(chunk, data)
    chunk
  end

  def parse_completion_response(response)
    message = super
    attach_sync_stop_info!(message, response)
  rescue JSON::ParserError => e
    attach_sync_stop_info!(e, response, include_content: true)
    raise
  end

  private

  def capture_stream_stop_info!(data)
    meta = Thread.current[STREAM_STACK_KEY]&.last
    choice = data.is_a?(Hash) ? Array(data['choices']).first : nil
    return unless meta && choice.is_a?(Hash)

    delta = choice['delta'].is_a?(Hash) ? choice['delta'] : {}
    meta[:finish_reasons].concat(choice_finish_reasons(choice, delta))
    append_stream_text_fields!(meta, delta)
    capture_stream_tool_calls!(meta, delta['tool_calls'])
  end

  def append_stream_text_fields!(meta, delta)
    meta[:refusal] << delta['refusal'] if delta['refusal'].is_a?(String)
    meta[:content] << delta['content'] if delta['content'].is_a?(String)
  end

  def choice_finish_reasons(choice, nested)
    nested_hash = nested.is_a?(Hash) ? nested : {}
    [
      choice['finish_reason'], choice['native_finish_reason'],
      nested_hash['finish_reason'], nested_hash['native_finish_reason']
    ].compact
  end

  def capture_stream_tool_calls!(meta, raw_calls)
    slots = meta[:stream_tool_calls]
    active_by_index = meta[:stream_tool_calls_by_index]
    seen_in_event = Set.new

    Array(raw_calls).grep(Hash).each do |entry|
      record_stream_tool_entry!(slots, active_by_index, seen_in_event, entry)
    end
  end

  def record_stream_tool_entry!(slots, active_by_index, seen_in_event, entry)
    index = entry['index']
    id = entry['id'].to_s.strip.presence
    name = entry.dig('function', 'name').to_s.strip.presence
    duplicate = duplicate_raw_event_entry?(seen_in_event, index, id)
    slot = resolve_stream_tool_slot(slots, active_by_index, { index: index, id: id, name: name, force_new: duplicate })
    slot[:id] ||= id
    slot[:name] ||= name
  end

  def duplicate_raw_event_entry?(seen_in_event, index, id)
    key = raw_event_entry_key(index, id)
    key ? !seen_in_event.add?(key) : false
  end

  def raw_event_entry_key(index, id)
    return [:index, index] unless index.nil?

    [:id, id] if id
  end

  def resolve_stream_tool_slot(slots, active_by_index, attrs)
    index = attrs[:index]
    current = index.nil? ? slots.last : active_by_index[index]
    return current if reuse_stream_tool_slot?(current, attrs)

    slot = { index: index, id: carried_stream_tool_id(current, attrs), name: carried_stream_tool_name(current, attrs) }
    slots << slot
    active_by_index[index] = slot unless index.nil?
    slot
  end

  def reuse_stream_tool_slot?(current, attrs)
    current && !attrs[:force_new] && !new_stream_tool_slot?(current, attrs)
  end

  def carried_stream_tool_name(current, attrs)
    attrs[:name] || (current[:name] if attrs[:force_new] && current)
  end

  def carried_stream_tool_id(current, attrs)
    return attrs[:id] if attrs[:id].present?
    return current[:id] if current && (attrs[:force_new] || switched_stream_tool_name?(current[:name], attrs[:name]))

    nil
  end

  def new_stream_tool_slot?(current, attrs)
    distinct_stream_tool_id?(current[:id], index: attrs[:index], id: attrs[:id]) ||
      switched_stream_tool_name?(current[:name], attrs[:name])
  end

  def distinct_stream_tool_id?(current_id, index:, id:)
    return false if id.blank?

    (current_id.present? && current_id != id) || (index.nil? && current_id.blank?)
  end

  def switched_stream_tool_name?(current_name, name)
    name.present? && current_name.present? && current_name != name
  end

  def attach_stream_stop_info!(target, meta, include_content: false)
    Llm::OpenRouterServerToolsPatch.attach_stop_info!(
      target,
      finish_reasons: meta[:finish_reasons],
      refusal: meta[:refusal],
      tool_calls: include_content ? [] : meta[:stream_tool_calls],
      content: include_content ? meta[:content] : nil
    )
  end

  def attach_stream_tool_deltas!(chunk, data)
    return unless chunk && data.is_a?(Hash)

    raw_calls = Array(data.dig('choices', 0, 'delta', 'tool_calls')).grep(Hash)
    return if raw_calls.empty?

    deltas = raw_calls.map { |entry| build_stream_tool_delta(entry) }
    chunk.instance_variable_set(STREAM_TOOL_DELTAS_IVAR, deltas)
  end

  def build_stream_tool_delta(entry)
    {
      index: entry['index'],
      id: entry['id'],
      name: entry.dig('function', 'name'),
      arguments: entry.dig('function', 'arguments'),
      thought_signature: (extract_tool_call_thought_signature(entry) if respond_to?(:extract_tool_call_thought_signature, true))
    }
  end

  def attach_stream_chunk_status!(chunk, data)
    return unless chunk && data.is_a?(Hash)

    choice = Array(data['choices']).first
    choice_hash = choice.is_a?(Hash) ? choice : {}
    delta = choice_hash['delta'].is_a?(Hash) ? choice_hash['delta'] : {}
    status = {
      finish_reasons: choice_finish_reasons(choice_hash, delta).filter_map { |r| r.to_s.strip.downcase.presence }.uniq,
      refusal: delta['refusal'].is_a?(String) ? delta['refusal'].strip.presence : nil
    }
    chunk.instance_variable_set(STREAM_CHUNK_STATUS_IVAR, status)
  end

  def attach_sync_stop_info!(message, response, include_content: false)
    choice = parsed_sync_choice(response)
    return message unless message && choice

    msg = choice['message'].is_a?(Hash) ? choice['message'] : {}
    Llm::OpenRouterServerToolsPatch.attach_stop_info!(
      message,
      finish_reasons: choice_finish_reasons(choice, msg),
      refusal: msg['refusal'],
      tool_calls: extract_raw_tool_calls(msg['tool_calls']),
      content: include_content ? msg['content'] : nil
    )
  end

  def parsed_sync_choice(response)
    body = response.respond_to?(:body) ? response.body : nil
    body = JSON.parse(body) if body.is_a?(String)
    choice = body.is_a?(Hash) ? Array(body['choices']).first : nil
    choice if choice.is_a?(Hash)
  rescue JSON::ParserError
    nil
  end

  def extract_raw_tool_calls(raw_calls)
    Array(raw_calls).grep(Hash).filter_map do |tc|
      id = tc['id'].to_s.strip.presence
      name = tc.dig('function', 'name').to_s.strip.presence
      { id: id, name: name } if id || name
    end
  end

  def disable_reasoning_with_flag?(model, thinking)
    effort = thinking.respond_to?(:effort) ? thinking.effort : thinking.to_h[:effort] || thinking.to_h['effort']
    return false unless effort.to_s == 'none'

    model_id = model.respond_to?(:id) ? model.id : model
    Llm::ModelParameters.for(model_id).disabled_reasoning_uses_flag?
  end
end

RubyLLM::Providers::OpenRouter.prepend(Llm::OpenRouterServerToolsPatch) if defined?(RubyLLM::Providers::OpenRouter)
RubyLLM::StreamAccumulator.prepend(Llm::OpenRouterServerToolsPatch::StreamAccumulatorPatch) if defined?(RubyLLM::StreamAccumulator)
