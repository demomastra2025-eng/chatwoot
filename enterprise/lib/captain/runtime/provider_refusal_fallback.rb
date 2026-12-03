# frozen_string_literal: true

class Captain::Runtime::ProviderRefusalFallback
  CANDIDATE_MODELS = %w[google/gemini-3.8-flash anthropic/claude-haiku-5.5 google/gemini-3.1-flash-lite openai/gpt-5.4-mini].freeze
  DEEPSEEK_FALLBACK_ERRORS = [RubyLLM::Error, Faraday::Error, Llm::StructuredOutputPolicy::InvalidStructuredOutputError].freeze
  VENDOR_THINKING_KEYS = %i[thinking thinking_signature reasoning reasoning_details native_reasoning].freeze

  class << self
    def effective_model(session)
      session[:model_override].presence || session[:current_agent].model
    end

    def next_model(session)
      return if session[:provider_refusal_retried] || !model_fallbacks_allowed?(session)

      current_model = effective_model(session).to_s
      current_vendor = vendor_for(current_model)
      candidates_for(current_model).find do |candidate|
        eligible_candidate?(candidate, current_model: current_model, current_vendor: current_vendor, session: session)
      end
    end

    def next_deepseek_fallback_model(session)
      return if session[:provider_refusal_retried] || !model_fallbacks_allowed?(session)

      current_model = effective_model(session).to_s
      return unless Llm::OpenRouterRoutingProfile.deepseek_v41_flash_model?(current_model)

      candidate = Llm::OpenRouterRoutingProfile::DEEPSEEK_V41_FLASH_FALLBACK_MODEL
      return candidate if eligible_candidate?(candidate, current_model: current_model, current_vendor: vendor_for(current_model), session: session)

      nil
    end

    def preserve_tool_progress!(session, old_chat, initial_count)
      context = session[:context_wrapper]&.context
      unless tool_messages_added?(old_chat, initial_count)
        sanitize_existing_history!(context)
        return false
      end

      extracted = Captain::Runtime::MessageExtractor.extract_messages(old_chat, session[:current_agent])
      cleaned = drop_trailing_assistant_messages(sanitize_tool_history(strip_vendor_thinking(extracted)))
      unless cleaned.any? { |msg| hash_field(msg, :role) == 'tool' }
        sanitize_existing_history!(context)
        return false
      end

      context[:conversation_history] = cleaned if context
      true
    end

    def publish_fallback_event(session:, from_model:, to_model:, error:)
      Llm::EventBus.publish(
        'run.provider_refusal_fallback',
        agent_name: session[:current_agent]&.name, from_model: from_model,
        to_model: to_model, turn: session[:current_turn], reason: error.message
      )
    end

    def vendor_for(model)
      text = model.to_s.strip.downcase
      return text.split('/', 2).first.presence if text.include?('/')
      return 'google' if text.start_with?('gemini-')
      return 'anthropic' if text.start_with?('claude-')
      return 'openai' if text.match?(/\A(?:gpt-|o[134]-)/)

      nil
    end

    private

    def model_fallbacks_allowed?(session)
      runtime_prefs = session[:context_wrapper]&.context&.dig(:state, :captain_runtime) || {}
      Llm::OpenRouterRoutingProfile.model_fallbacks_allowed?(account: session[:account], runtime_preferences: runtime_prefs)
    end

    def eligible_candidate?(candidate, current_model:, current_vendor:, session:)
      return false if candidate == current_model
      return false if current_vendor.present? && vendor_for(candidate) == current_vendor

      supported_for_session?(candidate, session)
    end

    def supported_for_session?(candidate, session)
      agent = session[:current_agent]
      tools = session[:finalization_only] ? [] : agent.tools
      Llm::CapabilityPolicy.ensure_chat_features_supported!(model: candidate, schema: agent.response_schema, tools: tools, account: session[:account])
      Llm::CapabilityPolicy.ensure_input_supported!(model: candidate, content: session[:input], account: session[:account])
      true
    rescue Llm::CapabilityPolicy::UnsupportedCapabilityError
      false
    end

    def candidates_for(current_model)
      return CANDIDATE_MODELS unless Llm::OpenRouterRoutingProfile.deepseek_v41_flash_model?(current_model)

      ([Llm::OpenRouterRoutingProfile::DEEPSEEK_V41_FLASH_FALLBACK_MODEL] + CANDIDATE_MODELS).uniq
    end

    def sanitize_existing_history!(context)
      return unless context.is_a?(Hash) && context[:conversation_history].is_a?(Array)

      context[:conversation_history] = sanitize_tool_history(strip_vendor_thinking(context[:conversation_history]))
    end

    def drop_trailing_assistant_messages(messages)
      result = Array(messages).dup
      result.pop while result.last.is_a?(Hash) && hash_field(result.last, :role) == 'assistant'
      result
    end

    def tool_messages_added?(chat, initial_count)
      return false unless chat.respond_to?(:messages) && chat.messages.is_a?(Array)

      final_tool_ids = structured_output_tool_call_ids(chat.messages)
      Array(chat.messages[initial_count.to_i..]).any? { |msg| business_tool_message?(msg, final_tool_ids) }
    end

    def business_tool_message?(message, final_tool_ids)
      return false unless message.respond_to?(:role) && message.role.to_s == 'tool'

      tool_call_id = message.respond_to?(:tool_call_id) ? message.tool_call_id.to_s : nil
      tool_call_id.blank? || final_tool_ids.exclude?(tool_call_id)
    end

    def structured_output_tool_call_ids(messages)
      Array(messages).each_with_object(Set.new) do |msg, ids|
        next unless msg.respond_to?(:tool_calls) && msg.tool_calls.respond_to?(:each_value)

        msg.tool_calls.each_value { |tc| ids << tc.id.to_s if tc.name.to_s == Llm::StructuredOutputTool::TOOL_NAME && tc.id.present? }
      end
    end

    def sanitize_tool_history(messages)
      final_ids, business_ids = partition_extracted_tool_call_ids(messages)
      paired_ids = business_ids & extracted_answered_tool_ids(messages, final_ids)
      Array(messages).filter_map { |message| sanitize_history_message(message, final_ids, paired_ids) }
    end

    def sanitize_history_message(message, final_ids, paired_ids)
      return message unless message.is_a?(Hash)

      case hash_field(message, :role)
      when 'tool'
        keep_tool_message?(message, final_ids, paired_ids) ? message : nil
      when 'assistant'
        sanitize_assistant_tool_calls(message, paired_ids)
      else
        message
      end
    end

    def keep_tool_message?(message, final_ids, paired_ids)
      tool_call_id = hash_field(message, :tool_call_id)
      tool_call_id.present? && final_ids.exclude?(tool_call_id) && paired_ids.include?(tool_call_id)
    end

    def partition_extracted_tool_call_ids(messages)
      calls = Array(messages).grep(Hash).flat_map { |msg| Array(msg[:tool_calls] || msg['tool_calls']).grep(Hash) }
      calls.each_with_object([Set.new, Set.new]) do |tc, (final_ids, business_ids)|
        id = hash_field(tc, :id)
        next if id.blank?

        (hash_field(tc, :name) == Llm::StructuredOutputTool::TOOL_NAME ? final_ids : business_ids) << id
      end
    end

    def extracted_answered_tool_ids(messages, excluded_ids)
      Array(messages).grep(Hash).each_with_object(Set.new) do |message, ids|
        next unless hash_field(message, :role) == 'tool'

        id = hash_field(message, :tool_call_id)
        ids << id if id.present? && excluded_ids.exclude?(id)
      end
    end

    def sanitize_assistant_tool_calls(message, paired_ids)
      calls = Array(message[:tool_calls] || message['tool_calls']).grep(Hash)
      return message if calls.empty?

      kept = calls.select { |tc| paired_business_tool_call?(tc, paired_ids) }
      return replace_tool_calls(message, kept) if kept.present?
      return nil if calls.any? { |tc| hash_field(tc, :name) == Llm::StructuredOutputTool::TOOL_NAME }

      strip_tool_calls_or_drop(message)
    end

    def paired_business_tool_call?(tool_call, paired_ids)
      hash_field(tool_call, :name) != Llm::StructuredOutputTool::TOOL_NAME && paired_ids.include?(hash_field(tool_call, :id))
    end

    def strip_tool_calls_or_drop(message)
      cleaned = message.except(:tool_calls, 'tool_calls')
      Llm::MessageFormat.content_empty?(cleaned[:content] || cleaned['content']) ? nil : cleaned
    end

    def replace_tool_calls(message, kept)
      cleaned = message.dup
      cleaned.key?(:tool_calls) ? cleaned[:tool_calls] = kept : cleaned['tool_calls'] = kept
      cleaned
    end

    def hash_field(hash, key)
      (hash[key] || hash[key.to_s]).to_s
    end

    def strip_vendor_thinking(messages)
      keys = VENDOR_THINKING_KEYS + VENDOR_THINKING_KEYS.map(&:to_s)
      Array(messages).map { |msg| msg.is_a?(Hash) ? msg.except(*keys) : msg }
    end
  end
end
