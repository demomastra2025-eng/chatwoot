# frozen_string_literal: true

class Captain::Runtime::ProviderRefusalFallback
  CANDIDATE_MODELS = %w[google/gemini-3.8-flash anthropic/claude-haiku-5.5 google/gemini-3.1-flash-lite openai/gpt-5.4-mini].freeze
  DEEPSEEK_FALLBACK_ERRORS = [RubyLLM::Error, Faraday::Error, Llm::StructuredOutputPolicy::InvalidStructuredOutputError].freeze
  VENDOR_THINKING_KEYS = %i[thinking thinking_signature reasoning reasoning_details native_reasoning].freeze

  class << self
    def effective_model(session) = session[:model_override].presence || session[:current_agent].model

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

      prior_excluded = excluded_tool_call_ids_in_history(context&.dig(:conversation_history))
      extracted = Captain::Runtime::MessageExtractor.extract_messages(old_chat, session[:current_agent], preserve_in_memory_content: true)
      cleaned = drop_trailing_assistant_messages(sanitize_tool_history(strip_vendor_thinking(extracted), extra_excluded: prior_excluded))
      unless cleaned.any? { |msg| hash_field(msg, :role) == 'tool' }
        sanitize_existing_history!(context)
        return false
      end

      context[:conversation_history] = cleaned if context
      true
    end

    def publish_fallback_event(session:, from_model:, to_model:, error:)
      Llm::EventBus.publish('run.provider_refusal_fallback', agent_name: session[:current_agent]&.name,
                                                             from_model: from_model, to_model: to_model,
                                                             turn: session[:current_turn], reason: error.message)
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
      Llm::OpenRouterRoutingProfile.model_fallbacks_allowed?(account: session[:account], runtime_preferences: runtime_prefs_for(session))
    end

    def eligible_candidate?(candidate, current_model:, current_vendor:, session:)
      return false if candidate == current_model
      return false if current_vendor.present? && vendor_for(candidate) == current_vendor
      return false unless provider_only_compatible?(candidate, session)

      supported_for_session?(candidate, session)
    end

    def provider_only_compatible?(candidate, session)
      only = Llm::OpenRouterRoutingProfile.explicit_provider_only(account: session[:account], runtime_preferences: runtime_prefs_for(session))
      Llm::OpenRouterRoutingProfile.provider_only_compatible_with_model?(candidate, only)
    end

    def runtime_prefs_for(session) = session[:context_wrapper]&.context&.dig(:state, :captain_runtime) || {}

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
      Array(messages).dup.tap { |res| res.pop while res.last.is_a?(Hash) && hash_field(res.last, :role) == 'assistant' }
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

    def sanitize_tool_history(messages, extra_excluded: Set.new)
      list = Array(messages)
      excluded_ids = excluded_tool_call_ids_in_history(list) | extra_excluded
      result = []
      index = 0
      index = append_sanitized_history_step(result, list, index, excluded_ids) while index < list.length
      result
    end

    def excluded_tool_call_ids_in_history(list)
      Array(list).each_with_object(Set.new) do |msg, ids|
        next unless msg.is_a?(Hash) && hash_field(msg, :role) == 'assistant'

        collect_ambiguous_or_final_ids!(assistant_tool_calls(msg), ids)
      end
    end

    def collect_ambiguous_or_final_ids!(calls, ids)
      counts = calls.each_with_object(Hash.new(0)) { |tc, map| map[hash_field(tc, :id)] += 1 if hash_field(tc, :id).present? }
      calls.each do |tc|
        id = hash_field(tc, :id)
        ids << id if id.present? && (counts[id] > 1 || hash_field(tc, :name) == Llm::StructuredOutputTool::TOOL_NAME)
      end
    end

    def append_sanitized_history_step(result, list, index, excluded_ids)
      message = list[index]
      if message.is_a?(Hash)
        role = hash_field(message, :role)
        return index + 1 if role == 'tool'
        return append_sanitized_tool_exchange(result, list, index, excluded_ids) if role == 'assistant' && assistant_tool_calls(message).any?
      end
      result << message
      index + 1
    end

    def append_sanitized_tool_exchange(result, list, assistant_index, excluded_ids)
      assistant_msg = list[assistant_index]
      following_tools = list[(assistant_index + 1)..].take_while { |m| m.is_a?(Hash) && hash_field(m, :role) == 'tool' }
      business_calls = extract_business_tool_calls(assistant_msg, excluded_ids)
      kept_tools, answered_ids = match_contiguous_tool_results(business_calls, following_tools)
      sanitized = finalize_assistant_with_tool_calls(assistant_msg, business_calls, answered_ids)
      result << sanitized if sanitized
      result.concat(kept_tools) if sanitized && answered_ids.any?
      assistant_index + 1 + following_tools.length
    end

    def extract_business_tool_calls(message, excluded_ids)
      calls = assistant_tool_calls(message)
      id_counts = calls.each_with_object(Hash.new(0)) { |tc, counts| counts[hash_field(tc, :id)] += 1 if hash_field(tc, :id).present? }
      calls.select do |tc|
        id = hash_field(tc, :id)
        id.present? && id_counts[id] == 1 && excluded_ids.exclude?(id) && hash_field(tc, :name) != Llm::StructuredOutputTool::TOOL_NAME
      end
    end

    def match_contiguous_tool_results(business_calls, following_tools)
      allowed = business_calls.to_set { |tc| hash_field(tc, :id) }
      seen = Set.new
      kept = following_tools.select { |m| (id = hash_field(m, :tool_call_id)).present? && allowed.include?(id) && seen.add?(id) }
      [kept, seen]
    end

    def finalize_assistant_with_tool_calls(message, business_calls, answered_ids)
      kept_calls = business_calls.select { |tc| answered_ids.include?(hash_field(tc, :id)) }
      return replace_tool_calls(message, kept_calls) if kept_calls.present?
      return nil if assistant_tool_calls(message).any? { |tc| hash_field(tc, :name) == Llm::StructuredOutputTool::TOOL_NAME }

      strip_tool_calls_or_drop(message)
    end

    def assistant_tool_calls(message) = Array(message[:tool_calls] || message['tool_calls']).grep(Hash)

    def strip_tool_calls_or_drop(message)
      cleaned = message.except(:tool_calls, 'tool_calls')
      Llm::MessageFormat.content_empty?(cleaned[:content] || cleaned['content']) ? nil : cleaned
    end

    def replace_tool_calls(message, kept) = message.dup.tap { |c| c[c.key?(:tool_calls) ? :tool_calls : 'tool_calls'] = kept }

    def hash_field(hash, key) = (hash[key] || hash[key.to_s]).to_s

    def strip_vendor_thinking(messages)
      Array(messages).map { |msg| msg.is_a?(Hash) ? msg.except(*VENDOR_THINKING_KEYS, *VENDOR_THINKING_KEYS.map(&:to_s)) : msg }
    end
  end
end
