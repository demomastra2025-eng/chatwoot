# frozen_string_literal: true

module Llm; end

module Llm::OpenRouterServerToolsPatch
  SERVER_TOOLS_PARAM = :openrouter_server_tools_payload
  OMIT_TEMPERATURE_PARAM = :openrouter_omit_temperature
  STREAM_STACK_KEY = :onelink_openrouter_stream_meta_stack
  MESSAGE_STOP_INFO_IVAR = :@onelink_provider_stop_info
  STREAM_TOOL_DELTAS_IVAR = :@onelink_stream_tool_deltas

  def self.provider_stop_info(message)
    return {} unless message.instance_variable_defined?(MESSAGE_STOP_INFO_IVAR)

    message.instance_variable_get(MESSAGE_STOP_INFO_IVAR) || {}
  end

  def self.stream_tool_deltas(chunk)
    return nil unless chunk.instance_variable_defined?(STREAM_TOOL_DELTAS_IVAR)

    chunk.instance_variable_get(STREAM_TOOL_DELTAS_IVAR)
  end

  def self.attach_stop_info!(message, finish_reasons: [], refusal: nil, tool_call_names: [], content: nil)
    return message unless message

    payload = {
      finish_reasons: Array(finish_reasons).filter_map { |item| item.to_s.strip.downcase.presence }.uniq.presence,
      refusal: refusal.is_a?(String) ? refusal.strip.presence : nil,
      tool_call_names: Array(tool_call_names).filter_map { |item| item.to_s.strip.presence }.presence,
      content: content.is_a?(String) ? content.strip.presence : nil
    }.compact
    message.instance_variable_set(MESSAGE_STOP_INFO_IVAR, payload) if payload.any?
    message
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

    meta[:finish_reasons].concat([choice['finish_reason'], choice['native_finish_reason']].compact)
    refusal_piece = choice.dig('delta', 'refusal')
    meta[:refusal] << refusal_piece if refusal_piece.is_a?(String)
    content_piece = choice.dig('delta', 'content')
    meta[:content] << content_piece if content_piece.is_a?(String)
    capture_stream_tool_calls!(meta, choice.dig('delta', 'tool_calls'))
  end

  def capture_stream_tool_calls!(meta, raw_calls)
    slots = meta[:stream_tool_calls]
    active_by_index = meta[:stream_tool_calls_by_index]

    Array(raw_calls).grep(Hash).each do |entry|
      index = entry['index']
      id = entry['id'].to_s.strip.presence
      name = entry.dig('function', 'name').to_s.strip.presence
      slot = resolve_stream_tool_slot(slots, active_by_index, index: index, id: id, name: name)
      slot[:id] ||= id
      slot[:name] ||= name
    end
  end

  def resolve_stream_tool_slot(slots, active_by_index, index:, id:, name:)
    current = index.nil? ? slots.last : active_by_index[index]
    return current if current && !new_stream_tool_slot?(current, index: index, id: id, name: name)

    slot = { index: index, id: id, name: name }
    slots << slot
    active_by_index[index] = slot unless index.nil?
    slot
  end

  def new_stream_tool_slot?(current, index:, id:, name:)
    return true if distinct_stream_tool_id?(current[:id], index: index, id: id)

    switched_final_tool_name?(current[:name], name)
  end

  def distinct_stream_tool_id?(current_id, index:, id:)
    return false if id.blank?

    (current_id.present? && current_id != id) || (index.nil? && current_id.blank?)
  end

  def switched_final_tool_name?(current_name, name)
    return false if name.blank? || current_name.blank? || current_name == name

    [current_name, name].include?(Llm::StructuredOutputTool::TOOL_NAME)
  end

  def attach_stream_stop_info!(target, meta, include_content: false)
    Llm::OpenRouterServerToolsPatch.attach_stop_info!(
      target,
      finish_reasons: meta[:finish_reasons],
      refusal: meta[:refusal],
      tool_call_names: include_content ? [] : meta[:stream_tool_calls].filter_map { |slot| slot[:name] },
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

  def attach_sync_stop_info!(message, response, include_content: false)
    choice = parsed_sync_choice(response)
    return message unless message && choice

    Llm::OpenRouterServerToolsPatch.attach_stop_info!(
      message,
      finish_reasons: [choice['finish_reason'], choice['native_finish_reason']],
      refusal: choice.dig('message', 'refusal'),
      tool_call_names: extract_raw_tool_call_names(choice.dig('message', 'tool_calls')),
      content: include_content ? choice.dig('message', 'content') : nil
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

  def extract_raw_tool_call_names(raw_calls)
    Array(raw_calls).grep(Hash).filter_map { |tc| tc.dig('function', 'name').to_s.strip.presence }
  end

  def disable_reasoning_with_flag?(model, thinking)
    effort = thinking.respond_to?(:effort) ? thinking.effort : thinking.to_h[:effort] || thinking.to_h['effort']
    return false unless effort.to_s == 'none'

    model_id = model.respond_to?(:id) ? model.id : model
    Llm::ModelParameters.for(model_id).disabled_reasoning_uses_flag?
  end
end

RubyLLM::Providers::OpenRouter.prepend(Llm::OpenRouterServerToolsPatch) if defined?(RubyLLM::Providers::OpenRouter)
