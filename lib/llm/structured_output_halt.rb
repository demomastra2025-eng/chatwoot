# frozen_string_literal: true

class Llm::StructuredOutputHalt < RubyLLM::Tool::Halt
  attr_reader :input_tokens, :output_tokens, :thinking_tokens, :cached_tokens, :cache_creation_tokens,
              :model_id, :raw, :finish_reason

  def initialize(content, message: nil)
    super(content)
    @input_tokens = safe_attr(message, :input_tokens)
    @output_tokens = safe_attr(message, :output_tokens)
    @thinking_tokens = safe_attr(message, :thinking_tokens)
    @cached_tokens = safe_attr(message, :cached_tokens)
    @cache_creation_tokens = safe_attr(message, :cache_creation_tokens)
    @model_id = safe_attr(message, :model_id)
    @raw = safe_attr(message, :raw)
    @finish_reason = resolved_finish_reason(message)
    copy_stop_info!(message)
  end

  private

  def safe_attr(message, method_name)
    message.public_send(method_name) if message.respond_to?(method_name)
  end

  def resolved_finish_reason(message)
    return unless message

    safe_attr(message, :finish_reason).to_s.strip.presence ||
      stop_info_finish_reason(message) ||
      raw_finish_reason(message)
  end

  def stop_info_finish_reason(message)
    Array(Llm::OpenRouterServerToolsPatch.provider_stop_info(message)[:finish_reasons]).first.to_s.strip.presence
  end

  def raw_finish_reason(message)
    choice = first_raw_choice(safe_attr(message, :raw))
    return unless choice

    choice['finish_reason'].to_s.strip.presence || choice['native_finish_reason'].to_s.strip.presence
  end

  def first_raw_choice(raw_resp)
    body = raw_resp.respond_to?(:body) ? raw_resp.body : raw_resp
    body = JSON.parse(body) if body.is_a?(String) && body.present?
    choice = body.is_a?(Hash) ? Array(body['choices']).first : nil
    choice if choice.is_a?(Hash)
  rescue JSON::ParserError
    nil
  end

  def copy_stop_info!(message)
    return unless message

    info = Llm::OpenRouterServerToolsPatch.provider_stop_info(message)
    return if info.blank?

    Llm::OpenRouterServerToolsPatch.attach_stop_info!(
      self,
      finish_reasons: info[:finish_reasons],
      refusal: info[:refusal],
      tool_call_names: info[:tool_call_names]
    )
  end
end
