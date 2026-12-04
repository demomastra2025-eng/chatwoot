# frozen_string_literal: true

require 'json_schemer'

class Llm::StructuredOutputPolicy # rubocop:disable Metrics/ClassLength
  CHAT_SCHEMA_IVAR = :@onelink_structured_output_schema
  CHAT_TOOL_TRANSPORT_IVAR = :@onelink_structured_output_tool_transport
  ATTEMPT_BUDGET_IVAR = :@onelink_structured_output_attempt_budget
  TOOL_REFUSAL_GUARD_IVAR = :@onelink_structured_output_tool_refusal_guard
  DEFAULT_MAX_ATTEMPTS = 3
  MALFORMED_JSON_ERROR_MESSAGE = 'Malformed JSON in structured output response (json_parse_error)'
  CONTENT_FILTER_FINISH_REASONS = %w[content_filter safety refusal prohibited_content blocklist].freeze
  PUBLIC_TEXT_KEYS = %w[response customer_text reply].freeze
  TOOL_TRANSPORT_MODELS = [Llm::OpenRouterRoutingProfile::DEEPSEEK_V41_FLASH_MODEL].freeze
  TOOL_TRANSPORT_INSTRUCTIONS = 'When you have finished all required tool calls and are ready to deliver the final ' \
                                'structured reply, call the `submit_final_response` tool alone with every required field. ' \
                                'Never call `submit_final_response` to promise a lookup or in the same turn as another tool.'
  StructuredOutputError = Class.new(StandardError)
  InvalidStructuredOutputError = Class.new(StructuredOutputError)
  ProviderRefusalError = Class.new(StructuredOutputError)

  class << self
    def bind!(chat:, schema:)
      return chat if schema.blank?

      validate_schema!(schema)
      chat.instance_variable_set(CHAT_SCHEMA_IVAR, schema)
      chat.instance_variable_set(CHAT_TOOL_TRANSPORT_IVAR, false)
      install_tool_refusal_guard!(chat)
      return bind_tool_transport!(chat: chat, schema: schema) if tool_transport_required?(chat)

      enforce_openrouter_required_parameters!(chat)
      chat.with_schema(schema)
    end

    def tool_transport_model?(model_name)
      Llm::OpenRouterRoutingProfile.deepseek_v41_flash_model?(model_name)
    end

    def validate_tool_payload!(chat:, schema:, payload:, message: nil)
      assistant_message = message || latest_assistant_message(chat)
      ensure_not_raw_provider_refusal!(assistant_message) if assistant_message
      normalized_content = normalize_content(payload, schema: schema)
      ensure_not_structured_provider_refusal!(normalized_content)
      validate_content!(schema, normalized_content)
      validate_semantic_content!(schema, normalized_content)
      normalized_content
    rescue ProviderRefusalError => e
      handle_provider_refusal!(chat: chat, response: assistant_message, schema: schema, error: e)
    rescue InvalidStructuredOutputError => e
      publish_invalid_event(chat: chat, response: assistant_message, error: e)
      raise InvalidStructuredOutputError, "#{e.message} for schema #{Llm::StructuredOutputSchema.name_for(schema)}"
    end

    def handle_tool_validation_error!(chat:, error:, error_text:, publish_invalid: false, fallback_budget: nil)
      budget = active_attempt_budget(chat) || fallback_budget || { attempts: 0, max_attempts: DEFAULT_MAX_ATTEMPTS }
      publish_invalid_event(chat: chat, response: latest_assistant_message(chat), error: error) if publish_invalid
      budget[:attempts] += 1
      raise error if budget[:attempts] >= budget[:max_attempts]

      publish_repair_requested_event(chat: chat, error: error, attempt: budget[:attempts])
      { error: "#{error_text} (Attempt #{budget[:attempts]}/#{budget[:max_attempts]})" }
    end

    def execute(chat:, max_attempts: DEFAULT_MAX_ATTEMPTS, &)
      with_attempt_budget(chat, max_attempts: max_attempts) do |budget|
        execute_with_budget(chat: chat, budget: budget, &)
      end
    end

    def normalize_response!(chat:, response:)
      schema = schema_for(chat)
      return response if schema.blank?
      return validate_halt_response!(chat, response) if halt_result?(response)
      return response unless should_normalize_response?(schema, response)

      normalize_non_halt_response!(response: response, schema: schema)
    rescue ProviderRefusalError => e
      handle_provider_refusal!(chat: chat, response: response, schema: schema, error: e)
    rescue InvalidStructuredOutputError => e
      publish_invalid_event(chat: chat, response: response, error: e)
      raise InvalidStructuredOutputError, "#{e.message} for schema #{Llm::StructuredOutputSchema.name_for(schema)}"
    end

    def schema_for(chat)
      chat.instance_variable_get(CHAT_SCHEMA_IVAR)
    end

    def tool_transport_enabled?(chat)
      chat.respond_to?(:instance_variable_get) && chat.instance_variable_get(CHAT_TOOL_TRANSPORT_IVAR) == true
    end

    def valid_payload?(schema, payload)
      return false unless payload.is_a?(Hash)

      normalized = Llm::CaptainResponseContentNormalizer.apply_defaults(schema, payload.with_indifferent_access)
      ensure_not_structured_provider_refusal!(normalized)
      return true if schema.blank?

      validate_content!(schema, normalized)
      validate_semantic_content!(schema, normalized)
      true
    rescue InvalidStructuredOutputError, ProviderRefusalError
      false
    end

    private

    def with_attempt_budget(chat, max_attempts:)
      budget = { attempts: 0, max_attempts: max_attempts }
      previous = active_attempt_budget(chat)
      set_attempt_budget(chat, budget)
      yield(budget)
    ensure
      set_attempt_budget(chat, previous)
    end

    def active_attempt_budget(chat)
      chat.instance_variable_get(ATTEMPT_BUDGET_IVAR) if chat.respond_to?(:instance_variable_get)
    end

    def set_attempt_budget(chat, budget)
      chat.instance_variable_set(ATTEMPT_BUDGET_IVAR, budget) if chat.respond_to?(:instance_variable_set)
    end

    def validate_halt_response!(chat, response)
      assistant_message = latest_assistant_message(chat)
      ensure_not_raw_provider_refusal!(assistant_message) if assistant_message
      response
    end

    def normalize_non_halt_response!(response:, schema:)
      ensure_not_raw_provider_refusal!(response)
      normalized_content = normalize_content(response.content, schema: schema)
      ensure_not_structured_provider_refusal!(normalized_content)
      validate_content!(schema, normalized_content)
      validate_semantic_content!(schema, normalized_content)
      response.content = normalized_content if response.respond_to?(:content=)
      response
    end

    def execute_with_budget(chat:, budget:)
      response = nil
      invocation = 0

      begin
        response = nil
        invocation += 1
        response = yield(invocation)
        normalize_response!(chat: chat, response: response)
      rescue JSON::ParserError => e
        handle_json_parser_error!(chat: chat, budget: budget, error: e)
        retry
      rescue InvalidStructuredOutputError => e
        fallback = handle_invalid_output_error!(chat: chat, budget: budget, response: response, error: e)
        return fallback if fallback

        retry
      end

      response
    end

    def handle_json_parser_error!(chat:, budget:, error:)
      raise error if schema_for(chat).blank?

      check_json_error_provider_refusal!(chat: chat, error: error)
      wrapped = InvalidStructuredOutputError.new(MALFORMED_JSON_ERROR_MESSAGE)
      publish_invalid_event(chat: chat, response: nil, error: wrapped)
      budget[:attempts] += 1
      raise wrapped if budget[:attempts] >= budget[:max_attempts]

      prepare_retry!(chat: chat, response: nil, error: wrapped, attempt: budget[:attempts])
    end

    def check_json_error_provider_refusal!(chat:, error:)
      ensure_not_raw_provider_refusal!(error)
    rescue ProviderRefusalError => e
      handle_provider_refusal!(chat: chat, response: nil, schema: schema_for(chat), error: e)
    end

    def handle_invalid_output_error!(chat:, budget:, response:, error:)
      raise error if schema_for(chat).blank?

      budget[:attempts] += 1 if budget[:attempts] < budget[:max_attempts] && !tool_budget_exhausted?(budget, response)
      if budget[:attempts] >= budget[:max_attempts]
        unless tool_transport_required?(chat)
          fallback_response = fallback_invalid_captain_response!(chat: chat, response: response)
          return fallback_response if fallback_response
        end

        raise error
      end

      prepare_retry!(chat: chat, response: response, error: error, attempt: budget[:attempts])
      nil
    end

    def install_tool_refusal_guard!(chat)
      return unless chat.respond_to?(:before_tool_call)
      return if chat.instance_variable_defined?(TOOL_REFUSAL_GUARD_IVAR)

      chat.instance_variable_set(TOOL_REFUSAL_GUARD_IVAR, true)
      chat.before_tool_call do |_tool_call|
        assistant_msg = latest_assistant_message(chat)
        next unless assistant_msg

        ensure_not_raw_provider_refusal!(assistant_msg)
        ensure_valid_tool_call_batch!(chat, assistant_msg)
      rescue ProviderRefusalError => e
        handle_provider_refusal!(chat: chat, response: assistant_msg, schema: schema_for(chat), error: e)
      end
    end

    def ensure_valid_tool_call_batch!(chat, assistant_msg)
      return if schema_for(chat).blank?

      batch_error = Llm::StructuredOutputTool.batch_violation_error(assistant_msg)
      return if batch_error.blank?

      error = InvalidStructuredOutputError.new(batch_error)
      rollback_failed_response!(chat, assistant_msg)
      publish_invalid_event(chat: chat, response: assistant_msg, error: error)
      raise error
    end

    def tool_budget_exhausted?(budget, response)
      response.nil? && budget[:attempts] >= budget[:max_attempts]
    end

    def latest_assistant_message(chat)
      return unless chat.respond_to?(:messages) && chat.messages.is_a?(Array)

      chat.messages.reverse.find { |msg| msg.respond_to?(:role) && msg.role.to_s == 'assistant' }
    end

    def prepare_retry!(chat:, response:, error:, attempt:)
      rollback_failed_response!(chat, response)
      publish_repair_requested_event(chat: chat, error: error, attempt: attempt)
      append_repair_instruction!(chat, error: error, attempt: attempt)
    end

    def validate_schema!(schema)
      Llm::StrictStructuredOutputSchemaValidator.validate!(schema)
    end

    def tool_transport_required?(chat)
      chat.respond_to?(:with_tool) &&
        chat_has_tools?(chat) &&
        tool_transport_model?(resolved_model_name(chat))
    end

    def chat_has_tools?(chat)
      return false unless chat.respond_to?(:tools)

      tools = chat.tools
      tools.present?
    end

    def bind_tool_transport!(chat:, schema:)
      chat.instance_variable_set(CHAT_TOOL_TRANSPORT_IVAR, true)
      chat.with_tool(Llm::StructuredOutputTool.new(schema: schema, chat: chat))
      chat.with_instructions(TOOL_TRANSPORT_INSTRUCTIONS, append: true) if chat.respond_to?(:with_instructions)
      apply_required_tool_choice!(chat)
      Llm::OpenRouterRequestPolicy.require_parameters!(chat, tools: bound_tools_for(chat), schema: false)
      chat
    end

    def apply_required_tool_choice!(chat)
      return unless chat.respond_to?(:with_params)

      existing_params = chat.respond_to?(:params) && chat.params.respond_to?(:to_h) ? chat.params.to_h.deep_dup : {}
      existing_params.delete('tool_choice')
      chat.with_params(**existing_params.symbolize_keys, tool_choice: 'required')
    end

    def bound_tools_for(chat)
      return true unless chat.respond_to?(:tools)

      chat.tools.respond_to?(:values) ? chat.tools.values : Array(chat.tools)
    end

    def enforce_openrouter_required_parameters!(chat)
      Llm::OpenRouterRequestPolicy.require_structured_output!(chat)
    end

    def should_normalize_response?(schema, response)
      schema.present? && response.respond_to?(:content) && !halt_result?(response) &&
        !(response.respond_to?(:tool_call?) && response.tool_call?)
    end

    def normalize_content(content, schema:)
      normalized_content =
        if content.respond_to?(:with_indifferent_access)
          content.with_indifferent_access
        elsif hash_like?(content)
          content.to_h.with_indifferent_access
        elsif content.is_a?(Array)
          content
        else
          normalize_json_string(content)
        end

      Llm::CaptainResponseContentNormalizer.apply_defaults(schema, normalized_content)
    end

    def normalize_json_string(content)
      raise InvalidStructuredOutputError, 'Structured output response was blank' if content.blank?
      raise InvalidStructuredOutputError, 'Structured output response was not JSON' unless content.is_a?(String)

      parsed = parse_json_content(content)
      return parsed.with_indifferent_access if parsed.is_a?(Hash)
      return parsed if parsed.is_a?(Array)

      raise InvalidStructuredOutputError, 'Structured output response was not a JSON object or array'
    rescue JSON::ParserError
      raise InvalidStructuredOutputError, 'Structured output response was not valid JSON'
    end

    def parse_json_content(content)
      JSON.parse(content)
    rescue JSON::ParserError
      candidate = Llm::JsonDocumentExtractor.call(content)
      raise if candidate.blank?

      JSON.parse(candidate)
    end

    def hash_like?(content)
      content.respond_to?(:to_h) && !content.is_a?(String) && content.to_h.is_a?(Hash)
    rescue StandardError
      false
    end

    def validate_content!(schema, content)
      validation_errors = JSONSchemer.schema(Llm::StructuredOutputSchema.definition_for(schema)).validate(content).to_a
      return if validation_errors.empty?

      raise InvalidStructuredOutputError, "Structured output response did not match schema: #{format_validation_errors(validation_errors)}"
    end

    def validate_semantic_content!(schema, content)
      return unless Llm::CaptainResponseContentNormalizer.applicable?(schema)
      return unless content.respond_to?(:[])

      if Llm::CaptainResponseContentNormalizer.invalid_public_response?(content['response'])
        raise InvalidStructuredOutputError,
              Llm::CaptainResponseContentNormalizer.invalid_public_response_message(content['response'])
      end

      return if content['reasoning'].to_s.strip.present?

      raise InvalidStructuredOutputError, 'Captain response reasoning must be present'
    end

    def handle_provider_refusal!(chat:, response:, schema:, error:)
      rollback_failed_response!(chat, response)
      publish_invalid_event(chat: chat, response: response, error: error, provider_refusal: true)
      raise ProviderRefusalError, "#{error.message} for schema #{Llm::StructuredOutputSchema.name_for(schema)}"
    end

    def ensure_not_raw_provider_refusal!(response)
      finish = response_finish_reasons(response).find { |reason| CONTENT_FILTER_FINISH_REASONS.include?(reason) }
      raise ProviderRefusalError, "Provider stopped output with finish_reason=#{finish}" if finish.present?
      raise ProviderRefusalError, 'Provider returned an explicit refusal payload' if raw_provider_refusal_text(response).present?

      content = response.respond_to?(:content) ? response.content : Llm::OpenRouterServerToolsPatch.provider_stop_info(response)[:content]
      return unless Llm::CaptainResponseContentNormalizer.provider_refusal?(content)

      raise ProviderRefusalError, 'Provider returned a plain-text safety refusal'
    end

    def ensure_not_structured_provider_refusal!(content)
      return unless content.respond_to?(:[])
      return unless PUBLIC_TEXT_KEYS.any? { |key| Llm::CaptainResponseContentNormalizer.provider_refusal?(content[key]) }

      raise ProviderRefusalError, 'Provider returned a structured safety refusal'
    end

    def response_finish_reasons(response)
      reasons = []
      reasons << response.finish_reason if response.respond_to?(:finish_reason)
      reasons.concat(Array(Llm::OpenRouterServerToolsPatch.provider_stop_info(response)[:finish_reasons]))
      reasons.concat(raw_choice_finish_reasons(raw_choice(response)))
      reasons.filter_map { |item| item.to_s.strip.downcase.presence }.uniq
    rescue StandardError
      []
    end

    def raw_choice_finish_reasons(choice)
      return [] unless choice

      [
        choice['finish_reason'], choice['native_finish_reason'],
        choice.dig('message', 'finish_reason'), choice.dig('message', 'native_finish_reason'),
        choice.dig('delta', 'finish_reason'), choice.dig('delta', 'native_finish_reason')
      ]
    end

    def raw_provider_refusal_text(response)
      stop_info = Llm::OpenRouterServerToolsPatch.provider_stop_info(response)
      return stop_info[:refusal] if stop_info[:refusal].present?

      raw_choice(response)&.dig('message', 'refusal').to_s.strip.presence
    rescue StandardError
      nil
    end

    def raw_choice(response)
      body = response.respond_to?(:raw) ? response.raw&.body : nil
      body = JSON.parse(body) if body.is_a?(String) && body.present?
      return unless body.is_a?(Hash)

      choice = Array(body['choices']).first
      choice if choice.is_a?(Hash)
    end

    def fallback_invalid_captain_response!(chat:, response:)
      schema = schema_for(chat)
      return unless response.respond_to?(:content)

      fallback = Llm::CaptainResponseContentNormalizer.plain_text_fallback(schema, response.content)
      return if fallback.blank?

      normalized_content = fallback.with_indifferent_access
      validate_content!(schema, normalized_content)
      validate_semantic_content!(schema, normalized_content)
      response.content = normalized_content if response.respond_to?(:content=)
      response
    end

    def format_validation_errors(errors)
      errors.first(3).map do |error|
        pointer = error['data_pointer'].presence || '/'
        "#{pointer} #{error['type']}"
      end.join(', ')
    end

    def rollback_failed_response!(chat, response)
      return unless response
      return unless chat.respond_to?(:messages)
      return unless chat.messages.is_a?(Array)
      return unless chat.messages.last.equal?(response)

      chat.messages.pop
    end

    def append_repair_instruction!(chat, error:, attempt:)
      return unless chat.respond_to?(:with_instructions)

      chat.with_instructions(repair_prompt(error: error, attempt: attempt, tool_transport: tool_transport_required?(chat)), append: true)
    end

    def repair_prompt(error:, attempt:, tool_transport: false)
      return tool_transport_repair_prompt(error: error, attempt: attempt) if tool_transport

      <<~PROMPT.squish
        The previous response did not satisfy the required structured output schema.
        Retry the answer and return only valid JSON that exactly matches the schema already provided.
        Use the completed tool results already present in the conversation when forming the response.
        If the schema includes a reasoning field, it must be non-empty and user-visible, not hidden chain-of-thought.
        Do not call another tool while repairing a schema error unless the answer is impossible without new data.
        Do not include markdown, prose, comments, or code fences.
        Attempt: #{attempt + 1}. Validation error: #{error.message}
      PROMPT
    end

    def tool_transport_repair_prompt(error:, attempt:)
      <<~PROMPT.squish
        The previous submit_final_response tool call failed or had malformed/truncated JSON arguments.
        Retry by calling submit_final_response alone with complete, valid JSON arguments matching every required schema field.
        Use the completed tool results already present in the conversation when forming the response.
        Do not call any other tool while repairing this error.
        Attempt: #{attempt + 1}. Validation error: #{error.message}
      PROMPT
    end

    def publish_invalid_event(chat:, response:, error:, provider_refusal: false)
      schema = schema_for(chat)
      extra = provider_refusal ? { provider_refusal: true } : {}
      Llm::EventBus.publish(
        'schema.invalid',
        schema_name: Llm::StructuredOutputSchema.name_for(schema),
        model: resolved_model_name(chat),
        reason: error.message,
        response_type: response.respond_to?(:content) ? response_type(response.content) : nil,
        response_size: response.respond_to?(:content) ? response_size(response.content) : nil,
        response_healing_enabled: response_healing_enabled?(chat),
        **extra,
        **Llm::MessageTokenPayload.for(response)
      )
    end

    def publish_repair_requested_event(chat:, error:, attempt:)
      schema = schema_for(chat)
      Llm::EventBus.publish(
        'schema.repair_requested',
        schema_name: Llm::StructuredOutputSchema.name_for(schema),
        model: resolved_model_name(chat),
        attempt: attempt + 1,
        reason: error.message,
        response_healing_enabled: response_healing_enabled?(chat)
      )
    end

    def resolved_model_name(chat)
      chat_model = chat.model if chat.respond_to?(:model)
      return chat_model.id if chat_model.respond_to?(:id)
      return chat_model if chat_model.present?

      nil
    end

    def response_healing_enabled?(chat)
      response_healing_plugin_ids(chat).include?(Llm::OpenRouterRequestPolicy::RESPONSE_HEALING_PLUGIN_ID)
    rescue StandardError
      false
    end

    def response_healing_plugin_ids(chat)
      Array(chat_params_value(chat, :plugins)).filter_map do |plugin|
        next unless plugin.respond_to?(:[])

        plugin[:id] || plugin['id']
      end.map(&:to_s)
    end

    def chat_params_value(chat, key)
      params = chat.respond_to?(:params) ? chat.params : {}
      return unless params.respond_to?(:[])

      params[key] || params[key.to_s]
    end

    def halt_result?(response)
      defined?(RubyLLM::Tool::Halt) && response.is_a?(RubyLLM::Tool::Halt)
    end

    def response_type(content)
      case content
      when Hash
        'hash'
      when Array
        'array'
      else
        content.class.name.demodulize.underscore
      end
    end

    def response_size(content)
      case content
      when Hash, Array
        content.to_json.bytesize
      else
        content.to_s.bytesize
      end
    end
  end
end
