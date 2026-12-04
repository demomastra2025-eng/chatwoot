# frozen_string_literal: true

module Llm; end

module Llm::OpenRouterServerToolsPatch
  SERVER_TOOLS_PARAM = :openrouter_server_tools_payload
  OMIT_TEMPERATURE_PARAM = :openrouter_omit_temperature
  STREAM_STACK_KEY = :onelink_openrouter_stream_meta_stack
  MESSAGE_STOP_INFO_IVAR = :@onelink_provider_stop_info
  STREAM_TOOL_DELTAS_IVAR = :@onelink_stream_tool_deltas
  STREAM_CHUNK_STATUS_IVAR = :@onelink_stream_chunk_status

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
    meta = {
      finish_reasons: [], refusal: +'', content: +'',
      stream_tool_calls: [], stream_tool_calls_by_index: {}, latest_stream_tool_call_id: nil
    }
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
    meta = Thread.current[STREAM_STACK_KEY]&.last
    chunk_data = sanitize_stream_tool_continuations(data, meta)
    capture_stream_stop_info!(data)
    chunk = super(chunk_data)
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

  def sanitize_stream_tool_continuations(data, meta)
    choice, delta, raw_calls = stream_delta_tool_calls(data)
    return data unless meta && raw_calls

    sanitized_calls = raw_calls.map { |entry| continuation_stream_tool_entry?(meta, entry) ? strip_continuation_identity(entry) : entry }
    return data if sanitized_calls == raw_calls

    clone_chunk_with_tool_calls(data, choice, delta, sanitized_calls)
  end

  def stream_delta_tool_calls(data)
    choice = data.is_a?(Hash) ? Array(data['choices']).first : nil
    delta = choice.is_a?(Hash) ? choice['delta'] : nil
    raw_calls = delta.is_a?(Hash) ? delta['tool_calls'] : nil
    raw_calls.is_a?(Array) && raw_calls.any? ? [choice, delta, raw_calls] : nil
  end

  def continuation_stream_tool_entry?(meta, entry)
    return false unless entry.is_a?(Hash)

    id = entry['id'].to_s.strip.presence
    return false if id.blank? || id != meta[:latest_stream_tool_call_id]

    current = active_stream_slot(meta, entry['index'])
    continuation_slot_match?(current, id, entry.dig('function', 'name').to_s.strip.presence)
  end

  def active_stream_slot(meta, index)
    index.nil? ? meta[:stream_tool_calls].last : meta[:stream_tool_calls_by_index][index]
  end

  def continuation_slot_match?(current, id, name)
    return false unless current && current[:id] == id && current[:name].present?

    name.blank? || current[:name] == name
  end

  def strip_continuation_identity(entry)
    cleaned = entry.dup
    cleaned.delete('id')
    cleaned['function'] = cleaned['function'].except('name') if cleaned['function'].is_a?(Hash)
    cleaned
  end

  def clone_chunk_with_tool_calls(data, choice, delta, sanitized_calls)
    new_choices = data['choices'].dup
    new_choices[0] = choice.merge('delta' => delta.merge('tool_calls' => sanitized_calls))
    data.merge('choices' => new_choices)
  end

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

    Array(raw_calls).grep(Hash).each do |entry|
      id = entry['id'].to_s.strip.presence
      name = entry.dig('function', 'name').to_s.strip.presence
      slot = resolve_stream_tool_slot(slots, active_by_index, index: entry['index'], id: id, name: name)
      slot[:id] ||= id
      slot[:name] ||= name
      meta[:latest_stream_tool_call_id] = slot[:id] if id.present? && slot[:id].present?
    end
  end

  def resolve_stream_tool_slot(slots, active_by_index, index:, id:, name:)
    current = index.nil? ? slots.last : active_by_index[index]
    return current if current && !new_stream_tool_slot?(current, index: index, id: id, name: name)

    slot = { index: index, id: carried_stream_tool_id(current, id, name), name: name }
    slots << slot
    active_by_index[index] = slot unless index.nil?
    slot
  end

  def carried_stream_tool_id(current, id, name)
    return id if id.present?
    return current[:id] if current && switched_stream_tool_name?(current[:name], name)

    nil
  end

  def new_stream_tool_slot?(current, index:, id:, name:)
    return true if distinct_stream_tool_id?(current[:id], index: index, id: id)

    switched_stream_tool_name?(current[:name], name)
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

    deltas = raw_calls.map do |entry|
      {
        index: entry['index'],
        id: entry['id'],
        name: entry.dig('function', 'name'),
        arguments: entry.dig('function', 'arguments')
      }
    end
    chunk.instance_variable_set(STREAM_TOOL_DELTAS_IVAR, deltas)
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
