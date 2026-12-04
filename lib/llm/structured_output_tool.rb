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
  DUPLICATE_ID_BATCH_ERROR = <<~TEXT.squish.freeze
    Each tool call in a step must have a unique tool call ID and name.
    Retry with clean tool calls that use distinct tool call IDs.
  TEXT

  attr_reader :schema

  class << self
    def batch_violation_error(assistant_msg)
      return DUPLICATE_ID_BATCH_ERROR if ambiguous_tool_calls?(assistant_msg)

      slots = assistant_tool_slots(assistant_msg)
      return if slots.size <= 1

      final_batch_violation_error(slots) || duplicate_id_violation_error(slots)
    end

    private

    def final_batch_violation_error(slots)
      names = slots.filter_map { |slot| slot[:name].to_s.strip.presence }
      return PARALLEL_BATCH_ERROR if names.include?(TOOL_NAME) && names.any? { |tool_name| tool_name != TOOL_NAME }
      return DUPLICATE_BATCH_ERROR if names.count(TOOL_NAME) > 1

      nil
    end

    def ambiguous_tool_calls?(assistant_msg)
      assistant_msg && Llm::OpenRouterServerToolsPatch.provider_stop_info(assistant_msg)[:ambiguous_tool_calls] == true
    end

    def duplicate_id_violation_error(slots)
      ids = slots.filter_map { |slot| slot[:id].to_s.strip.presence }
      DUPLICATE_ID_BATCH_ERROR if ids.size != ids.uniq.size
    end

    def assistant_tool_slots(assistant_msg)
      parsed = parsed_tool_slots(assistant_msg)
      raw = raw_tool_slots(assistant_msg)
      raw.size >= parsed.size && raw.any? ? raw : parsed
    end

    def parsed_tool_slots(assistant_msg)
      return [] unless assistant_msg.respond_to?(:tool_calls) && assistant_msg.tool_calls.respond_to?(:values)

      assistant_msg.tool_calls.values.map { |tc| { id: tc.id.to_s.strip.presence, name: tc.name.to_s.strip.presence } }
    end

    def raw_tool_slots(assistant_msg)
      return [] unless assistant_msg

      stop_info = Llm::OpenRouterServerToolsPatch.provider_stop_info(assistant_msg)
      from_calls = Array(stop_info[:tool_calls])
      return from_calls if from_calls.any?

      from_names = Array(stop_info[:tool_call_names]).map { |name| { id: nil, name: name.to_s.strip.presence } }
      return from_names if from_names.any?

      raw_body_tool_slots(assistant_msg)
    end

    def raw_body_tool_slots(assistant_msg)
      body = parsed_raw_body(assistant_msg)
      return [] unless body

      Array(body.dig('choices', 0, 'message', 'tool_calls')).grep(Hash).filter_map do |tc|
        id = tc['id'].to_s.strip.presence
        name = tc.dig('function', 'name').to_s.strip.presence
        next if id.nil? && name.nil?

        { id: id, name: name }
      end
    end

    def parsed_raw_body(assistant_msg)
      body = assistant_msg.respond_to?(:raw) ? assistant_msg.raw&.body : nil
      body = JSON.parse(body) if body.is_a?(String) && body.present?
      body if body.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end
  end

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
    batch_error = self.class.batch_violation_error(assistant_msg)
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

  def latest_assistant_message
    return unless @chat.respond_to?(:messages) && @chat.messages.is_a?(Array)

    @chat.messages.reverse.find { |msg| msg.respond_to?(:role) && msg.role.to_s == 'assistant' }
  end
end
