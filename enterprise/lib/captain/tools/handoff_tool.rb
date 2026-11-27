class Captain::Tools::HandoffTool < Captain::Tools::BasePublicTool
  AUTHORIZED_CONTEXT_KEY = :captain_v2_handoff_authorized_tool_call

  description 'Hand off the current conversation to a human team'
  param :in_scope, type: 'boolean',
                   desc: 'True only for a workspace-relevant request or legitimate escalation to staff, never a pure off-topic refusal',
                   required: true
  param :reason, type: 'string', desc: 'Optional handoff reason for the human team', required: false

  # The tool writes no customer message. The platform sends the configured handoff notice when enabled.
  # Older `message` and `clinic_related` arguments are accepted for backward compatibility.
  def perform(tool_context, reason: nil, in_scope: nil, clinic_related: nil, **_legacy_options)
    return tool_failure('Handoff tool is not enabled for this assistant') unless handoff_enabled?

    conversation = find_conversation(tool_context.state)
    return 'Conversation not found' unless conversation

    preflight = handoff_preflight(tool_context.context, in_scope, clinic_related)
    return preflight if preflight

    # Log the handoff with reason
    log_tool_usage('tool_handoff', {
                     conversation_id: conversation.id,
                     reason: reason || 'Agent requested handoff'
                   })
    request_handoff(tool_context, reason)

    tool_success(
      message: "Conversation handed off to human support team#{" (Reason: #{reason})" if reason}",
      data: { action: 'handoff', status: 'handoff_queued', reason: reason.presence }.compact
    )
  rescue StandardError => e
    ChatwootExceptionTracker.new(e).capture_exception
    tool_failure('Failed to handoff conversation')
  end

  def self.off_topic_refusal
    Captain::ToolResult.failure(error: 'Handoff requires a workspace-relevant request', retryable: false,
                                audit: { failure_metadata: Captain::ToolResult.failure_metadata(code: 'tool_policy_denied') })
  end

  def self.handoff_eligible?(context, in_scope)
    ctx = context.is_a?(Hash) ? context : {}
    return false if ctx[:captain_in_scope] == false || ctx[:captain_clinical_topic] == false

    return in_scope == true unless in_scope.nil?

    # Legacy internal callers have neither the routing verdict nor the required LLM argument.
    !ctx.key?(:captain_in_scope) && !ctx.key?(:captain_clinical_topic) && !ctx.key?(:captain_v2_current_input)
  end

  class << self
    alias clinical_refusal off_topic_refusal
    alias clinical_eligible? handoff_eligible?
  end

  private

  def handoff_enabled?
    assistant.handoff_enabled? && assistant.selected_agent_tool_ids.include?('handoff')
  end

  def handoff_preflight(context, in_scope, clinic_related = nil)
    scope_flag = in_scope.nil? ? clinic_related : in_scope
    return off_topic_refusal unless handoff_eligible?(context, scope_flag)
    return unless context[:pending_human_handoff]

    tool_success(
      message: 'Conversation handoff already requested',
      data: { action: 'handoff', status: 'already_requested', reason: context.dig(:pending_human_handoff, :reason) }.compact
    )
  end

  def off_topic_refusal
    self.class.off_topic_refusal
  end
  alias clinical_refusal off_topic_refusal

  def handoff_eligible?(context, in_scope)
    self.class.handoff_eligible?(context, in_scope)
  end
  alias clinical_eligible? handoff_eligible?

  def request_handoff(tool_context, reason)
    faq_result = tool_context.context[:captain_faq_outcome].to_h
    faq_miss = faq_result[:assistant_id] == assistant.id && faq_result[:result] == 'not_found' && !faq_result[:unavailable]
    tool_context.context[:pending_human_handoff] = {
      reason: reason.presence,
      outcome_signal: faq_miss ? 'faq_no_answer' : nil,
      timestamp: Time.current
    }.compact
    tool_context.context[AUTHORIZED_CONTEXT_KEY] = true
    done = Captain::DoneActions.handoff_entry(
      reason: reason,
      request: Captain::Runtime::OperationScope.request(tool_context.context),
      user_message: tool_context.context[:captain_v2_current_input]
    )
    return unless done

    tool_context.context[:agent_session]&.record_done(done)
    tool_context.context[:done_actions] = Captain::DoneActions.remember(tool_context.context[:done_actions], done)
  end

  # TODO: Future enhancement - Add team assignment capability
  # This tool could be enhanced to:
  # 1. Accept team_id parameter for routing to specific teams
  # 2. Set conversation priority based on handoff reason
  # 3. Add metadata for intelligent agent assignment
  # 4. Support escalation levels (L1 -> L2 -> L3)
  #
  # Example future signature:
  # param :team_id, type: 'string', desc: 'ID of team to assign conversation to', required: false
  # param :priority, type: 'string', desc: 'Priority level (low/medium/high/urgent)', required: false
  # param :escalation_level, type: 'string', desc: 'Support level (L1/L2/L3)', required: false
end
