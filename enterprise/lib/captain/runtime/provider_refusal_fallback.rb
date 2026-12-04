# frozen_string_literal: true

class Captain::Runtime::ProviderRefusalFallback
  CANDIDATE_MODELS = %w[google/gemini-3.8-flash anthropic/claude-haiku-5.5 google/gemini-3.1-flash-lite openai/gpt-5.4-mini].freeze
  DEEPSEEK_FALLBACK_ERRORS = [RubyLLM::Error, Faraday::Error, Llm::StructuredOutputPolicy::InvalidStructuredOutputError].freeze
  HistorySanitizer = Captain::Runtime::ProviderRefusalHistorySanitizer

  class << self
    def effective_model(session) = session[:model_override].presence || session[:current_agent].model

    def next_model(session)
      return if session[:provider_refusal_retried] || !model_fallbacks_allowed?(session)

      current = effective_model(session).to_s
      vendor = vendor_for(current)
      candidates_for(current).find { |candidate| eligible_candidate?(candidate, current_model: current, current_vendor: vendor, session: session) }
    end

    def next_deepseek_fallback_model(session)
      return if session[:provider_refusal_retried] || !model_fallbacks_allowed?(session)

      current = effective_model(session).to_s
      return unless Llm::OpenRouterRoutingProfile.deepseek_v41_flash_model?(current)

      candidate = Llm::OpenRouterRoutingProfile::DEEPSEEK_V41_FLASH_FALLBACK_MODEL
      candidate if eligible_candidate?(candidate, current_model: current, current_vendor: vendor_for(current), session: session)
    end

    def preserve_tool_progress!(session, old_chat, initial_count)
      context = session[:context_wrapper]&.context
      return sanitize_existing_history!(context) unless tool_messages_added?(old_chat, initial_count)

      prior = HistorySanitizer.sanitize(context&.dig(:conversation_history))
      used = HistorySanitizer.assistant_tool_call_ids(prior)
      current = extract_current_run_messages(old_chat, initial_count, session[:current_agent], used_ids: used)
      return assign_prior_only!(context, prior) unless contains_tool_result?(current)

      context[:conversation_history] = prior + current if context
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

      'openai' if text.match?(/\A(?:gpt-|o[134]-)/)
    end

    private

    def model_fallbacks_allowed?(session)
      Llm::OpenRouterRoutingProfile.model_fallbacks_allowed?(account: session[:account], runtime_preferences: runtime_prefs_for(session))
    end

    def eligible_candidate?(candidate, current_model:, current_vendor:, session:)
      return false if candidate == current_model || (current_vendor.present? && vendor_for(candidate) == current_vendor)

      provider_only_compatible?(candidate, session) && supported_for_session?(candidate, session)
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
      assign_prior_only!(context, HistorySanitizer.sanitize(context[:conversation_history])) if history_array?(context)
      false
    end

    def assign_prior_only!(context, prior)
      context[:conversation_history] = prior if history_array?(context)
      false
    end

    def history_array?(context) = context.is_a?(Hash) && context[:conversation_history].is_a?(Array)
    def contains_tool_result?(messages) = messages.any? { |msg| HistorySanitizer.hash_field(msg, :role) == 'tool' }

    def tool_messages_added?(chat, initial_count)
      return false unless chat.respond_to?(:messages) && chat.messages.is_a?(Array)

      pending_names = {}
      Array(chat.messages[initial_count.to_i..]).any? do |msg|
        role = msg.respond_to?(:role) ? msg.role.to_s : ''
        next business_tool_message?(msg, pending_names) if role == 'tool'

        pending_names = role == 'assistant' ? message_tool_call_names(msg) : {}
        false
      end
    end

    def message_tool_call_names(message)
      return {} unless message.respond_to?(:tool_calls) && message.tool_calls.respond_to?(:each_value)

      message.tool_calls.each_value.with_object({}) { |tc, map| map[tc.id.to_s] = tc.name.to_s if tc.id.present? }
    end

    def business_tool_message?(message, pending_names)
      tool_call_id = message.respond_to?(:tool_call_id) ? message.tool_call_id.to_s : ''
      return true if tool_call_id.blank?

      name = pending_names[tool_call_id]
      name.present? && name != Llm::StructuredOutputTool::TOOL_NAME
    end

    def extract_current_run_messages(old_chat, initial_count, current_agent, used_ids:)
      delta_chat = Struct.new(:messages).new(Array(old_chat.messages[initial_count.to_i..]))
      extracted = Captain::Runtime::MessageExtractor.extract_messages(delta_chat, current_agent, preserve_in_memory_content: true)
      HistorySanitizer.drop_trailing_assistant_messages(HistorySanitizer.sanitize(extracted, global_dedup: false, used_ids: used_ids))
    end
  end
end
