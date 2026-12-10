# frozen_string_literal: true

require 'uri'

module Llm::MessageFormat
  module_function

  def restore_messages(chat, history)
    list = Array(history)
    excluded_ids = ambiguous_tool_call_ids(list)
    index = 0

    index = restore_history_step(chat, list, index, excluded_ids) while index < list.length
  end

  def restore_history_step(chat, list, index, excluded_ids)
    message = list[index]
    role = message_role(message)
    if role == :tool
      warn_skipped_tool_result(message)
      return index + 1
    end
    return restore_tool_exchange(chat, list, index, excluded_ids) if role == :assistant && message_tool_calls(message).present?

    params = build_message_params(message, excluded_tool_call_ids: excluded_ids)
    chat.add_message(RubyLLM::Message.new(**params)) if params
    index + 1
  end

  def restore_tool_exchange(chat, list, assistant_index, excluded_ids)
    following_tools = list[(assistant_index + 1)..].take_while { |msg| message_role(msg) == :tool }
    params = build_message_params(list[assistant_index], excluded_tool_call_ids: excluded_ids)
    restore_paired_exchange(chat, params, following_tools) if params
    following_tools.each { |msg| warn_skipped_tool_result(msg) } unless params
    assistant_index + 1 + following_tools.length
  end

  def restore_paired_exchange(chat, params, following_tools)
    tool_calls = params[:tool_calls]
    return add_exchange_messages(chat, params, [], following_tools) if tool_calls.blank?

    matched_tools, answered_ids = match_tool_exchange_results(tool_calls, following_tools)
    kept_calls = tool_calls.select { |id, _| answered_ids.include?(id.to_s) }
    kept_calls.present? ? params[:tool_calls] = kept_calls : params.delete(:tool_calls)
    return if params[:tool_calls].blank? && content_empty?(params[:content])

    add_exchange_messages(chat, params, matched_tools, [])
  end

  def match_tool_exchange_results(tool_calls, following_tools)
    allowed = tool_calls.keys.to_set(&:to_s)
    seen = Set.new
    matched = []
    following_tools.each do |msg|
      tool_params = build_message_params(msg)
      id = tool_params && tool_params[:tool_call_id].to_s
      if id.present? && allowed.include?(id) && seen.add?(id)
        matched << tool_params
      else
        warn_skipped_tool_result(msg)
      end
    end
    [matched, seen]
  end

  def add_exchange_messages(chat, assistant_params, matched_tools, skipped_tools)
    chat.add_message(RubyLLM::Message.new(**assistant_params))
    matched_tools.each { |tool_params| chat.add_message(RubyLLM::Message.new(**tool_params)) }
    skipped_tools.each { |msg| warn_skipped_tool_result(msg) }
  end

  def warn_skipped_tool_result(message)
    tool_call_id = message_tool_call_id(message)
    Rails.logger.warn("[Llm::MessageFormat] Skipping tool message without matching assistant tool_call_id #{tool_call_id}")
  end

  def build_message_params(message, valid_tool_call_ids: nil, excluded_tool_call_ids: nil)
    role = message_role(message)
    return unless %i[user assistant tool].include?(role)
    return if invalid_tool_result?(message, valid_tool_call_ids)
    return unless restorable_message?(message, role)

    params = {
      role: role,
      content: build_content(normalized_content(message, role))
    }

    return if add_tool_payload(params, message, role, excluded_tool_call_ids: excluded_tool_call_ids) == :invalid

    add_thinking_payload(params, message, role)
    params
  end

  def build_content(content)
    return content if content.is_a?(RubyLLM::Content) || content.is_a?(String) || content.nil?
    return content.to_json if content.is_a?(Hash)
    return build_multimodal_content(content) if content.is_a?(Array)

    content.to_s
  end

  def build_multimodal_content(content_parts)
    text, attachments = extract_text_and_attachments(content_parts)
    return RubyLLM::Content.new(content_parts.to_json) if text.blank? && attachments.blank?

    attachments.any? ? RubyLLM::Content.new(text, attachments) : RubyLLM::Content.new(text)
  end

  def extract_text_and_attachments(content)
    case content
    when RubyLLM::Content
      [content.text.presence, extract_attachment_sources(content.attachments)]
    when Array
      [text_content(content), image_attachments(content)]
    else
      [content, []]
    end
  end

  def serialize_content(content)
    return serialize_ruby_llm_content(content) if content.is_a?(RubyLLM::Content)
    return content.deep_stringify_keys if content.is_a?(Hash)

    content
  end

  def content_empty?(content)
    case content
    when String
      content.strip.empty?
    when Hash, Array
      content.empty?
    when RubyLLM::Content
      content.text.to_s.strip.empty? && content.attachments.blank?
    else
      content.nil?
    end
  end

  def build_tool_calls(tool_calls, excluded_ids: nil)
    calls = Array(tool_calls)
    id_counts = tool_call_id_counts(calls)
    calls.each_with_object({}) do |tool_call, hash|
      tool_call_id = tool_call[:id] || tool_call['id']
      next unless tool_call_id.present? && id_counts[tool_call_id.to_s] == 1
      next if excluded_ids&.include?(tool_call_id.to_s)

      hash[tool_call_id] = build_single_tool_call(tool_call, tool_call_id)
    end
  end

  def build_single_tool_call(tool_call, tool_call_id)
    RubyLLM::ToolCall.new(
      id: tool_call_id,
      name: tool_call[:name] || tool_call['name'],
      arguments: tool_call[:arguments] || tool_call['arguments'] || {}
    )
  end

  def ambiguous_tool_call_ids(history)
    assistant_calls = Array(history).select { |m| m.is_a?(Hash) && message_role(m) == :assistant }
                                    .flat_map { |m| Array(message_tool_calls(m)).grep(Hash) }
    tool_call_id_counts(assistant_calls).each_with_object(Set.new) { |(id, count), ids| ids << id if count > 1 }
  end

  def tool_call_id_counts(calls)
    calls.each_with_object(Hash.new(0)) do |tool_call, counts|
      tool_call_id = tool_call[:id] || tool_call['id']
      counts[tool_call_id.to_s] += 1 if tool_call_id.present?
    end
  end

  def message_role(message)
    role = message[:role] || message['role']
    role&.to_sym
  end

  def message_content(message)
    message[:content] || message['content']
  end

  def message_tool_calls(message)
    message[:tool_calls] || message['tool_calls']
  end

  def message_tool_call_id(message)
    message[:tool_call_id] || message['tool_call_id']
  end

  def image_part_payload(source)
    { type: 'image_url', image_url: { url: source.to_s } }
  end

  def text_part_payload(text)
    { type: 'text', text: text }
  end

  def text_content(content_parts)
    Array(content_parts).filter_map { |part| text_part(part) }.join(' ').presence
  end

  def image_attachments(content_parts)
    Array(content_parts).filter_map do |part|
      next unless image_part?(part)

      part.dig(:image_url, :url) || part.dig('image_url', 'url')
    end
  end

  def text_part(part)
    return unless text_part?(part)

    part[:text] || part['text']
  end

  def text_part?(part)
    (part[:type] || part['type']) == 'text'
  end

  def image_part?(part)
    (part[:type] || part['type']) == 'image_url'
  end

  def serialize_ruby_llm_content(content)
    attachment_parts = extract_attachment_sources(content.attachments).map { |source| image_part_payload(source) }
    return content.text.to_s if attachment_parts.empty?

    parts = []
    parts << text_part_payload(content.text) if content.text.present?
    parts.concat(attachment_parts)
    parts
  end

  def extract_attachment_sources(attachments)
    Array(attachments).filter_map do |attachment|
      source = attachment.respond_to?(:source) ? attachment.source : attachment
      next source.to_s if source.is_a?(URI::Generic)
      next source if source.is_a?(String)

      nil
    end
  end

  def register_tool_calls(valid_tool_call_ids, message_params, llm_message)
    return valid_tool_call_ids.delete(message_params[:tool_call_id].to_s) if llm_message.role == :tool

    valid_tool_call_ids.clear
    return unless llm_message.role == :assistant && message_params[:tool_calls]

    valid_tool_call_ids.merge(message_params[:tool_calls].keys.map(&:to_s))
  end

  def restorable_message?(message, role)
    return true if role == :tool
    return true if message_tool_calls(message).present?

    !content_empty?(message_content(message))
  end

  def invalid_tool_result?(message, valid_tool_call_ids)
    tool_call_id = message_tool_call_id(message)
    return false unless message_role(message) == :tool && tool_call_id
    return false unless valid_tool_call_ids
    return false if valid_tool_call_ids.include?(tool_call_id.to_s)

    Rails.logger.warn("[Llm::MessageFormat] Skipping tool message without matching assistant tool_call_id #{tool_call_id}")
    true
  end

  def normalized_content(message, role)
    content = message_content(message)
    return content unless role == :assistant && content.nil?
    return '' if message_tool_calls(message).present?

    content
  end

  def add_tool_payload(params, message, role, excluded_tool_call_ids: nil)
    return add_tool_result_payload(params, message) if role == :tool
    return unless role == :assistant && message_tool_calls(message).present?

    built = build_tool_calls(message_tool_calls(message), excluded_ids: excluded_tool_call_ids)
    return :invalid if built.empty? && content_empty?(params[:content])

    params[:tool_calls] = built if built.present?
  end

  def add_tool_result_payload(params, message)
    tool_call_id = message_tool_call_id(message)
    return :invalid if tool_call_id.blank?

    params[:tool_call_id] = tool_call_id
  end

  def add_thinking_payload(params, message, role)
    return unless role == :assistant

    thinking = RubyLLM::Thinking.build(
      text: message[:thinking] || message['thinking'],
      signature: message[:thinking_signature] || message['thinking_signature']
    )
    params[:thinking] = thinking if thinking
  end
end
