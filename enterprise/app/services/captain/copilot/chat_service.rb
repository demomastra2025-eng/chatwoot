require 'securerandom'

class Captain::Copilot::ChatService < Llm::BaseAiService
  include Captain::ChatHelper

  attr_reader :assistant, :account, :user, :copilot_thread, :previous_history, :messages

  def initialize(assistant, config)
    super()

    @assistant = assistant
    @account = assistant.account
    @user = nil
    @copilot_thread = nil
    @previous_history = []
    @source = config[:source]

    setup_user(config)
    setup_conversation(config)
    setup_copilot_thread(config)
    setup_message_history(config)
    @tools = build_tools
    @messages = build_messages
  end

  def generate_response(input)
    Llm::EventBus.with_context(request_event_context) do
      with_copilot_pii_scope do
        input_moderation_response = moderate_input_response(input)
        return input_moderation_response if input_moderation_response

        @messages << { role: 'user', content: input } if input.present?
        response = unmask_copilot_response(request_chat_completion)

        Rails.logger.debug { "#{self.class.name} Assistant: #{@assistant.id}, Received response #{response}" }
        Rails.logger.info(
          "#{self.class.name} Assistant: #{@assistant.id}, Incrementing response usage for account #{@account.id}"
        )
        @account.increment_response_usage
        @account.increment_token_usage(response.dig('usage', 'total_tokens'))

        response
      end
    end
  end

  private

  def with_copilot_pii_scope(&)
    scope_id = Llm::IinTokenVault.conversation_scope_id(@conversation) || "copilot:#{@copilot_thread&.id || @user&.id || 'session'}"
    Llm::PiiSessionPseudonymizer.with_session_scope(
      account_id: @account&.id, scope_id: scope_id, conversation: @conversation, &
    )
  end

  def unmask_copilot_response(response)
    return response unless response.is_a?(Hash)

    unmasked = response.dup
    unmasked['content'] = Scheduling::IinValidator.redact_customer_text(unmasked['content']) if unmasked['content'].is_a?(String)
    unmasked['reasoning'] = Scheduling::IinValidator.redact_customer_text(unmasked['reasoning']) if unmasked['reasoning'].is_a?(String)
    unmasked
  end

  def setup_conversation(config)
    @conversation_id = config[:conversation_id]
    return if @conversation_id.blank?

    ensure_actor!

    conversations = @account.conversations
    conversations = Conversations::PermissionFilterService.new(conversations, @user, @account).perform
    @conversation = conversations.find_by!(display_id: @conversation_id)
  end

  def setup_user(config)
    return if config[:user_id].blank?

    @user = @account.users.find(config[:user_id])
  end

  def setup_copilot_thread(config)
    return if config[:copilot_thread_id].blank?

    ensure_actor!
    @copilot_thread = @account.copilot_threads.find_by!(
      id: config[:copilot_thread_id],
      user_id: @user.id,
      assistant_id: @assistant.id
    )
  end

  def ensure_actor!
    return if @user.present?

    raise ActiveRecord::RecordNotFound, 'Copilot actor is required'
  end

  def setup_message_history(config)
    Rails.logger.info(
      "#{self.class.name} Assistant: #{@assistant.id}, Previous History: #{config[:previous_history]&.length || 0}, Language: #{config[:language]}"
    )

    @previous_history = if @copilot_thread.present?
                          @copilot_thread.previous_history
                        else
                          config[:previous_history].presence || []
                        end
  end

  def build_messages
    messages = [system_message, account_context_message]
    pending_confirmation_context = pending_confirmation_context_message
    messages << pending_confirmation_context if pending_confirmation_context.present?
    messages += @previous_history if @previous_history.present?
    conversation_context = conversation_context_message
    messages << conversation_context if conversation_context.present?
    messages
  end

  def build_tools
    @active_tool_definitions = []

    @assistant.allowed_assistant_tools.filter_map do |tool_definition|
      tool = Captain::Copilot::ToolCatalog.build_tool(
        tool_definition,
        assistant: @assistant,
        user: @user,
        conversation: @conversation,
        copilot_thread: @copilot_thread
      )
      next unless tool&.active?

      @active_tool_definitions << tool_definition
      tool
    end
  end

  def system_message
    {
      role: 'system',
      content: Captain::Llm::SystemPromptsService.copilot_response_generator(
        @assistant.name,
        @assistant.system_instruction,
        tools_summary,
        @assistant.config
      )
    }
  end

  def tools_summary
    Captain::ToolCatalog.summary_for(@active_tool_definitions || [])
  end

  def account_context_message
    {
      role: 'system',
      content: Captain::Llm::SystemPromptsService.copilot_account_context(@account)
    }
  end

  def pending_confirmation_context_message
    requests = pending_confirmation_requests
    return if requests.blank?

    request_lines = requests.map do |message|
      gate = message.message['confirmation_gate']
      "- tool=#{gate['tool_id']}; digest=#{gate['arguments_digest']}; arguments=#{gate['arguments_preview']}"
    end

    {
      role: 'system',
      content: <<~PROMPT.squish
        [Pending operator confirmations]
        #{request_lines.join("\n")}
        If the latest user message explicitly confirms exactly one pending action, call that same tool again with the same arguments.
        Do not ask for another confirmation and do not claim execution without a successful tool result.
      PROMPT
    }
  end

  def pending_confirmation_requests
    return [] if @copilot_thread.blank?

    @copilot_thread.copilot_messages.assistant_thinking.order(id: :desc).limit(50).select do |message|
      gate = message.message['confirmation_gate']
      gate.present? && gate['status'] == 'pending' && pending_confirmation_fresh?(gate) && pending_confirmation_for_actor?(gate)
    end
  end

  def pending_confirmation_fresh?(gate)
    requested_at = Time.zone.parse(gate['requested_at'].to_s)
    requested_at.blank? || requested_at >= Captain::Copilot::ToolConfirmationGate::CONFIRMATION_TTL.ago
  rescue ArgumentError, TypeError
    false
  end

  def pending_confirmation_for_actor?(gate)
    requested_user_id = gate['requested_by_user_id']
    requested_user_id.blank? || (@user.present? && requested_user_id.to_i == @user.id)
  end

  def conversation_context_message
    return if @conversation.blank?

    Rails.logger.info(
      "#{self.class.name} Assistant: #{@assistant.id}, Setting viewing history for conversation_id=#{@conversation.display_id}"
    )

    {
      role: 'system',
      content: Captain::Llm::SystemPromptsService.copilot_conversation_context(@conversation)
    }
  end

  def persist_message(message, message_type = 'assistant')
    return if @copilot_thread.blank?

    @copilot_thread.copilot_messages.create!(
      message: message,
      message_type: message_type
    )
  end

  def feature_name
    'copilot'
  end

  def response_schema
    Captain::Llm::Schemas::CopilotResponse
  end

  def llm_feature_key
    feature_name
  end

  def llm_model_account
    @account
  end

  def moderate_input_response(input)
    Llm::SafetyPolicy.check!(
      feature: :copilot,
      stage: :input,
      content: input,
      account: @account,
      preferences: runtime_safety_preferences
    )
    nil
  rescue Llm::SafetyPolicy::UnsafeContentError
    blocked_response_payload('Copilot input blocked by moderation policy')
  rescue Llm::SafetyPolicy::UnavailableError
    blocked_response_payload('Copilot input blocked because moderation policy is unavailable')
  end

  def moderate_response_payload(parsed_response)
    Llm::SafetyPolicy.check!(
      feature: :copilot,
      stage: :output,
      content: parsed_response['content'],
      account: @account,
      preferences: runtime_safety_preferences
    )
    parsed_response
  rescue Llm::SafetyPolicy::UnsafeContentError
    blocked_response_payload('Copilot output blocked by moderation policy')
  rescue Llm::SafetyPolicy::UnavailableError
    blocked_response_payload('Copilot output blocked because moderation policy is unavailable')
  end

  def blocked_response_payload(reason)
    { 'content' => "I can't help with that request.", 'reasoning' => reason, 'reply_suggestion' => false, 'ui_actions' => [] }
  end

  def runtime_safety_preferences
    Captain::AssistantSafetyPreferences.for(assistant: @assistant, feature: :copilot)
  end

  def request_event_context
    {
      request_id: SecureRandom.uuid,
      feature: feature_name,
      runtime_mode: 'captain_chat',
      account_id: resolved_account_id,
      assistant_id: @assistant&.id,
      user_id: @user&.id,
      conversation_id: @conversation&.id,
      conversation_display_id: @conversation&.display_id || @conversation_id,
      copilot_thread_id: @copilot_thread&.id,
      channel_type: resolved_channel_type,
      source: @source,
      session_id: copilot_session_id
    }.compact
  end

  def copilot_session_id
    return "#{resolved_account_id}_#{@conversation.display_id}" if @conversation&.display_id.present?
    return "#{resolved_account_id}_copilot_thread_#{@copilot_thread.id}" if @copilot_thread&.id.present?

    nil
  end

  def structured_output_fallback_payload(_error)
    {
      'content' => "I couldn't generate a reliable copilot response. Please try again.",
      'reasoning' => 'Copilot structured output validation failed',
      'reply_suggestion' => false,
      'ui_actions' => []
    }
  end
end
