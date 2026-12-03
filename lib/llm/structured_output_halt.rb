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
    @finish_reason = safe_attr(message, :finish_reason)
  end

  private

  def safe_attr(message, method_name)
    message.public_send(method_name) if message.respond_to?(method_name)
  end
end
