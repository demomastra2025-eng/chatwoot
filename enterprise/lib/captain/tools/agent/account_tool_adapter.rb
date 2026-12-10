class Captain::Tools::Agent::AccountToolAdapter < Captain::Runtime::Tool
  include Captain::ToolResultOutput

  def initialize(assistant, tool_id:)
    @assistant = assistant
    @tool_id = tool_id.to_s
    super()
  end

  def name
    tool_id
  end

  def description
    definition&.description || delegate_class.description
  end

  def parameters
    delegate_class.parameters
  end

  def params_schema
    @params_schema ||= schema_delegate.params_schema
  end

  def provider_params
    delegate_class.provider_params
  end

  def active?
    true
  end

  def normalize_runtime_arguments(arguments, context:)
    return arguments unless schema_delegate.respond_to?(:normalize_runtime_arguments)

    schema_delegate.normalize_runtime_arguments(arguments, context: context)
  end

  def execute(tool_context, **params)
    ensure_tool_execution_allowed!
    scope = patient_scope(tool_context)
    exec_params = detokenize_iin_arguments? ? Llm::PiiSessionPseudonymizer.unmask_deep(Llm::IinTokenVault.detokenize_deep(params)) : params
    scope.authorize_adapter_tool!(tool_id, exec_params)
    raw_result = invoke_delegate(tool_context, exec_params, scope)
    result = Llm::OutboundIinRedactor.redact_payload(raw_result)
    audit_tool_execution(arguments: params, result: result, runtime_context: runtime_context(tool_context))
    result
  rescue Captain::Tools::Agent::PatientScope::Denied
    result = patient_scope_failure
    audit_tool_execution(arguments: {}, result: result, runtime_context: runtime_context(tool_context))
    result
  rescue StandardError => e
    audit_tool_execution(arguments: params, error: e, runtime_context: runtime_context(tool_context))
    raise
  end

  private

  attr_reader :assistant, :tool_id

  def patient_scope_failure
    result = if tool_id.in?(%w[get_appointment search_appointments])
               JSON.generate(success: false, reason: 'not_found')
             else
               Captain::Tools::Agent::PatientScope::FAILURE
             end
    Captain::ToolResult.normalize(result, audit: { failure_metadata: Captain::ToolResult.failure_metadata(code: 'patient_scope_denied') })
  end

  def detokenize_iin_arguments?
    Llm::IinTokenVault.detokenizable_tool?(account_tool_class)
  end

  def definition
    @definition ||= Captain::ToolRegistry.definition_for(tool_id)
  end

  def tool_definition
    definition&.to_h || { id: tool_id, title: tool_id.humanize, custom: false }
  end

  def ensure_tool_execution_allowed!
    return if Captain::ToolPolicy.execution_allowed?(
      tool_definition,
      assistant: assistant,
      scope_name: Captain::ToolAccess::SCOPE_AGENT
    )

    raise Captain::ToolResult::InputFailure.new('tool_policy_denied',
                                                Captain::ToolPolicy.execution_error_message(
                                                  tool_definition,
                                                  assistant: assistant,
                                                  scope_name: Captain::ToolAccess::SCOPE_AGENT
                                                ))
  end

  def delegate_class
    account_tool_class || raise(ArgumentError, "No delegate tool class registered for #{tool_id}")
  end

  def account_tool_class
    definition&.assistant_tool_class
  end

  def schema_delegate
    @schema_delegate ||= delegate_class.new(assistant, user: assistant)
  end

  def invoke_delegate(tool_context, params, scope)
    delegate = delegate_class.new(
      assistant,
      user: assistant,
      conversation: current_conversation(tool_context)
    )
    delegate.patient_scope = scope if delegate.respond_to?(:patient_scope=)
    delegate.response_fence = state_root_value(tool_context, :captain_response_fence) if delegate.respond_to?(:response_fence=)
    delegate.runtime_context = tool_context.context if delegate.respond_to?(:runtime_context=)
    execute_method = delegate.method(:execute)
    execute_method = execute_method.super_method if execute_method.owner == Captain::Tools::Instrumentation && execute_method.super_method
    execute_method.call(**params)
  end

  def patient_scope(tool_context)
    Captain::Tools::Agent::PatientScope.new(
      assistant: assistant, conversation: current_conversation(tool_context)
    )
  end

  def current_conversation(tool_context)
    conversation_id = state_value(tool_context, :conversation, :id)
    return if conversation_id.blank?

    assistant.account.conversations.find_by(id: conversation_id)
  end

  def state_value(tool_context, group_key, field_key)
    state = tool_context&.state || {}
    group = state[group_key] || state[group_key.to_s] || {}
    group[field_key] || group[field_key.to_s]
  end

  def audit_tool_execution(arguments:, result: nil, error: nil, runtime_context: {})
    Captain::ToolExecutionAuditService.record(
      assistant: assistant,
      scope_name: Captain::ToolAccess::SCOPE_AGENT,
      tool_definition: tool_definition,
      arguments: arguments,
      result: result,
      error: error,
      runtime_context: runtime_context
    )
  end

  def runtime_context(tool_context)
    {
      conversation_id: state_value(tool_context, :conversation, :id),
      conversation_display_id: state_value(tool_context, :conversation, :display_id),
      source: state_root_value(tool_context, :source),
      current_agent: context_value(tool_context, :current_agent)
    }.compact
  end

  def state_root_value(tool_context, key)
    state = tool_context&.state || {}
    state[key] || state[key.to_s]
  end

  def context_value(tool_context, key)
    context = tool_context&.context || {}
    context[key] || context[key.to_s]
  end
end
