module Captain::Tools::Instrumentation
  extend ActiveSupport::Concern
  include Integrations::LlmInstrumentation

  def execute(**args)
    instrument_tool_call(name, tool_trace_arguments(args), tool_instrumentation_params(args)) do
      policy_result = enforce_tool_execution_policy
      if policy_result.present?
        audit_tool_execution(arguments: args, result: policy_result)
        return policy_result
      end

      confirmation_result = enforce_tool_confirmation(args)
      if confirmation_result.present?
        audit_tool_execution(arguments: args, result: confirmation_result)
        return confirmation_result
      end

      Captain::ToolSafety.check_arguments!(
        feature: tool_safety_feature,
        arguments: tool_safety_arguments(args),
        account: tool_safety_account,
        preferences: tool_safety_preferences
      )
      exec_args = detokenize_iin_arguments? ? Llm::PiiSessionPseudonymizer.unmask_deep(Llm::IinTokenVault.detokenize_deep(args)) : args
      raw_result = exec_args.equal?(args) ? super : super(**exec_args)
      result = if Llm::PiiSessionPseudonymizer.active?
                 Llm::OutboundIinRedactor.redact_payload(raw_result)
               else
                 Llm::OutboundIinRedactor.redact_iin_only(raw_result)
               end
      Captain::ToolSafety.check_result!(
        feature: tool_safety_feature,
        result: result,
        account: tool_safety_account,
        preferences: tool_safety_preferences
      )
      audit_tool_execution(arguments: args, result: result)
      result
    rescue Llm::SafetyPolicy::UnsafeContentError, Llm::SafetyPolicy::UnavailableError => e
      message = Captain::ToolResult.failure(error: Captain::ToolSafety.blocked_message(stage: e.stage, error: e),
                                            audit: { failure_metadata: Captain::ToolResult.failure_metadata(code: safety_failure_code(e)) })
      audit_tool_execution(arguments: args, result: message, error: e)
      message
    end
  rescue StandardError => e
    audit_tool_execution(arguments: args, error: e)
    raise
  end

  private

  def safety_failure_code(error)
    return 'safety_unavailable' if error.is_a?(Llm::SafetyPolicy::UnavailableError)

    error.stage.to_s == 'tool_arguments' ? 'safety_arguments_blocked' : 'safety_result_blocked'
  end

  def detokenize_iin_arguments?
    Llm::IinTokenVault.detokenizable_tool?(self)
  end

  def tool_trace_arguments(arguments)
    Captain::ToolTraceRedactor.call(arguments)
  end

  def audit_tool_execution(arguments:, result: nil, error: nil)
    Captain::ToolExecutionAuditService.record(
      assistant: assistant,
      scope_name: tool_scope_name,
      tool_definition: tool_definition,
      arguments: arguments,
      result: result,
      error: error,
      user: @user,
      runtime_context: tool_runtime_context
    )
  end

  def enforce_tool_execution_policy
    return if Captain::ToolPolicy.execution_allowed?(
      tool_definition,
      assistant: assistant,
      scope_name: tool_scope_name,
      user: @user
    )

    Captain::ToolResult.failure(
      error: ArgumentError.new(
        Captain::ToolPolicy.execution_error_message(
          tool_definition,
          assistant: assistant,
          scope_name: tool_scope_name,
          user: @user
        )
      ), audit: { failure_metadata: Captain::ToolResult.failure_metadata(code: 'tool_policy_denied') }
    )
  end

  def enforce_tool_confirmation(arguments)
    return unless tool_scope_name == Captain::ToolAccess::SCOPE_ASSISTANT
    return inactive_tool_result unless active?

    Captain::Tools::ToolConfirmationGate.new(
      copilot_thread: @copilot_thread,
      tool_definition: tool_definition,
      arguments: arguments,
      user: @user
    ).call
  end

  def inactive_tool_result
    message = account_administrator? ? inactive_tool_error_message : 'Account administrator permission is required'
    Captain::ToolResult.failure(error: ArgumentError.new(message),
                                audit: { failure_metadata: Captain::ToolResult.failure_metadata(code: 'tool_inactive') })
  end

  def tool_instrumentation_params(arguments)
    {
      account: tool_safety_account,
      account_id: tool_safety_account&.id,
      conversation_id: @conversation&.id,
      feature_name: tool_safety_feature,
      trace_preferences: tool_safety_preferences,
      metadata: {
        assistant_id: assistant&.id,
        tool_name: name,
        tool_scope: tool_scope_name,
        tool_definition_id: tool_definition[:id],
        argument_keys: arguments.keys.sort.join(',')
      }.compact
    }
  end
end
