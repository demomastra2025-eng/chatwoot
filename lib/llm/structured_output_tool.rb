# frozen_string_literal: true

class Llm::StructuredOutputTool < RubyLLM::Tool
  TOOL_NAME = 'submit_final_response'
  TOOL_DESCRIPTION = <<~TEXT.squish.freeze
    Submit the final structured response to the user after all required lookup or action tools
    have completed. Call this tool alone as your final step; never call it to promise a lookup
    or in the same turn as another tool.
  TEXT
  PARALLEL_BATCH_ERROR = <<~TEXT.squish.freeze
    Do not call submit_final_response in the same step as other tools.
    Read the other tool results first, then call submit_final_response alone.
  TEXT
  DUPLICATE_BATCH_ERROR = <<~TEXT.squish.freeze
    Call submit_final_response only once per step. Submit a single final structured response alone.
  TEXT

  attr_reader :schema

  def initialize(schema:, chat:)
    super()
    @schema = schema
    @chat = chat
    @fallback_budget = { attempts: 0, max_attempts: Llm::StructuredOutputPolicy::DEFAULT_MAX_ATTEMPTS }
  end

  def name
    TOOL_NAME
  end

  def description
    TOOL_DESCRIPTION
  end

  def params_schema
    @params_schema ||= Llm::StructuredOutputSchema.definition_for(@schema)
  end

  def metadata
    { read_only: true, risk_level: 'read_only' }
  end

  def call(args)
    assistant_msg = latest_assistant_message
    batch_error = batch_violation_error(assistant_msg)
    return fail_batch!(batch_error) if batch_error

    normalized = Llm::StructuredOutputPolicy.validate_tool_payload!(
      chat: @chat, schema: @schema, payload: args, message: assistant_msg
    )
    Llm::StructuredOutputHalt.new(normalized, message: assistant_msg)
  rescue Llm::StructuredOutputPolicy::InvalidStructuredOutputError => e
    fail_validation!(e)
  end

  private

  def fail_batch!(batch_error)
    Llm::StructuredOutputPolicy.handle_tool_validation_error!(
      chat: @chat,
      error: Llm::StructuredOutputPolicy::InvalidStructuredOutputError.new(batch_error),
      error_text: batch_error,
      publish_invalid: true,
      fallback_budget: @fallback_budget
    )
  end

  def fail_validation!(error)
    Llm::StructuredOutputPolicy.handle_tool_validation_error!(
      chat: @chat,
      error: error,
      error_text: "Invalid submit_final_response arguments: #{error.message}. Fix the fields and call submit_final_response again.",
      publish_invalid: false,
      fallback_budget: @fallback_budget
    )
  end

  def batch_violation_error(assistant_msg)
    tool_names = assistant_tool_names(assistant_msg)
    return if tool_names.size <= 1
    return PARALLEL_BATCH_ERROR if tool_names.any? { |tool_name| tool_name != TOOL_NAME }

    DUPLICATE_BATCH_ERROR
  end

  def assistant_tool_names(assistant_msg)
    return [] unless assistant_msg.respond_to?(:tool_calls) && assistant_msg.tool_calls.respond_to?(:values)

    assistant_msg.tool_calls.values.map { |tc| tc.name.to_s }
  end

  def latest_assistant_message
    return unless @chat.respond_to?(:messages) && @chat.messages.is_a?(Array)

    @chat.messages.reverse.find { |msg| msg.respond_to?(:role) && msg.role.to_s == 'assistant' }
  end
end
