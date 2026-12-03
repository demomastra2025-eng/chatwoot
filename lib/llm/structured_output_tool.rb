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

  attr_reader :schema

  def initialize(schema:, chat:)
    super()
    @schema = schema
    @chat = chat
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
    return { error: PARALLEL_BATCH_ERROR } if called_alongside_other_tools?

    normalized = Llm::StructuredOutputPolicy.validate_tool_payload!(
      chat: @chat,
      schema: @schema,
      payload: args
    )
    RubyLLM::Tool::Halt.new(normalized)
  rescue Llm::StructuredOutputPolicy::InvalidStructuredOutputError => e
    { error: "Invalid submit_final_response arguments: #{e.message}. Fix the fields and call submit_final_response again." }
  end

  private

  def called_alongside_other_tools?
    tool_names = last_assistant_tool_names
    tool_names.size > 1 && tool_names.any? { |tool_name| tool_name != TOOL_NAME }
  end

  def last_assistant_tool_names
    assistant_msg = latest_assistant_message
    return [] unless assistant_msg.respond_to?(:tool_calls) && assistant_msg.tool_calls.respond_to?(:values)

    assistant_msg.tool_calls.values.map { |tc| tc.name.to_s }
  end

  def latest_assistant_message
    return unless @chat.respond_to?(:messages) && @chat.messages.is_a?(Array)

    @chat.messages.reverse.find { |msg| msg.respond_to?(:role) && msg.role.to_s == 'assistant' }
  end
end
