# frozen_string_literal: true

class Llm::Monitoring::EventRecorder
  PERSISTED_EVENTS = Set.new(
    %w[
      captain.agent.routed
      captain.agent.routing_failed
      captain.agent.transfer
      captain.agent.transfer_guard
      captain.agent.return
      captain.agent.reset
      captain.agent.staff_handoff
      captain.council.started
      captain.council.finished
      captain.council.edited
      captain.council.editor_fallback
      captain.council.part_started
      captain.council.part_finished
      captain.customer_notice.fallback
      captain.customer_notice.generated
      captain.image.read
      captain.reply_suggestion.complete
      captain.tool.technical_failure
      llm.agent.handoff
      llm.budget.blocked
      llm.budget.warning
      llm.captain.tool.denied
      llm.chat.complete
      llm.chat.request
      llm.chat.runtime_complete
      llm.context_transform.applied
      llm.context_transform.failed
      llm.copilot.feedback
      llm.embedding.complete
      llm.decision.complete
      llm.moderation.complete
      llm.moderation.unavailable
      llm.metadata.fetch
      llm.run.complete
      llm.run.retry
      llm.rerank.complete
      llm.request.compile
      llm.safety.flagged
      llm.safety.blocked
      llm.schema.fallback
      llm.schema.invalid
      llm.schema.repair_requested
      llm.transcription.complete
      llm.tool.complete
      llm.tool.omitted
      llm.tool.requested
      llm.zero_completion.detected
      llm.zero_completion.failed
      llm.zero_completion.recovered
      llm.zero_completion.retry
    ]
  ).freeze

  PERSISTED_PAYLOAD_MAX_BYTES = 8.kilobytes
  DISPLAY_ID_COLUMN_RANGE = (-2_147_483_648..2_147_483_647)
  ESSENTIAL_PAYLOAD_KEYS = %w[
    failure_metadata result_success
    canonical_event_name event_name_alias error_class error_code failure_mode openrouter_generation_id parent_request_id
    run_source from_agent_id to_agent_id participants outcome part_id part_version executor_agent_id state
    lane inline acted mutations_succeeded mutations_failed mutations_unknown tools_called turns duration_ms stage mutating
    payload_bytes payload_budget_bytes project_case_id queue_wait_ms retry_count schema_invalid_count status
    snippet_hash thinking_tokens tool_calls_count usage_scope provider_response_count provider_observability_error_count
    cached_tokens cache_creation_tokens actual_model endpoint_provider requested_model
    user_id user_name decision_choice decision_confidence decision_chain_position decision_chain_length
    copilot_action suggestion_outcome edited_before_send follow_up_count
    generated_reply_preview final_reply_preview message_id
    engine reason_source reason_preview total_ms budget_ms detail suggestion_request_id handoffs_count stale
    preloaded preload_ms steps tool_steps parallel_steps max_tools_in_step
    suggestion_text final_text suggestion_text_truncated final_text_truncated initial_suggestion_text
    next_message_id next_message_delay_seconds based_on_message_id
    decision_key kind target_ids decided_by confidence first_choice first_confidence first_answers first_model chain_position escalated
    escalation_trigger escalation_reason guard criteria_count candidate_count first_message mode latency_chain_ms
    latency_escalation_ms latency_total_ms reason models_tried routing_request_id decision_criteria_count escalation_choice
    parts_count split_fallback default_to
  ].freeze
  CHAT_ACCOUNTING_KEYS = %w[
    usage_scope request_id parent_request_id trace_id session_id account_id user_id assistant_id conversation_id
    conversation_display_id copilot_thread_id feature runtime_mode current_agent channel_type source project_case_id
    provider model requested_model actual_model endpoint_provider openrouter_generation_id status error error_class
    error_code reason prompt_tokens completion_tokens total_tokens thinking_tokens cached_tokens cache_creation_tokens
    estimated_cost provider_response_count provider_observability_error_count
  ].freeze

  PROMOTED_PAYLOAD_KEYS = Set.new(
    %w[
      account_id assistant_id blocked channel_type completion_tokens conversation_display_id
      conversation_id copilot_thread_id current_agent error estimated_cost error_code feature model
      moderation_skipped payload_bytes payload_truncated project_case_id prompt_tokens provider queue_wait_ms
      reason request_id retry_count rule runtime_mode schema_invalid schema_invalid_count schema_name session_id
      source status thinking_tokens tool_calls_count tool_failure tool_name total_tokens trace_id
    ]
  ).freeze

  class << self
    def record_notification(**args)
      new(**args).record
    end
  end

  def initialize(event_name:, started_at:, finished_at:, payload:)
    @event_name = event_name.to_s
    @started_at = started_at
    @finished_at = finished_at
    payload = payload.to_h.stringify_keys
    payload = payload.slice('failure_metadata', 'result_success', 'error_code').merge(payload) if @event_name == 'llm.tool.complete'
    if %w[provider_response outer_request].include?(payload['usage_scope'])
      payload = payload.slice(*CHAT_ACCOUNTING_KEYS).merge(payload.except(*CHAT_ACCOUNTING_KEYS))
    end
    @payload = Llm::Monitoring::PayloadSanitizer.call(payload, redact_raw_content: true)
  end

  def record
    return unless PERSISTED_EVENTS.include?(@event_name)

    event = LlmEvent.create!(event_attributes)
    record_usage(event)
    enqueue_openrouter_generation_metadata(event)
    project_conversation_timeline(event)
    event
  rescue StandardError => e
    if @event_name == 'llm.tool.complete'
      ActiveSupport::Notifications.instrument('captain.telemetry.persistence_failure', count: 1)
      Rails.logger.warn('[Llm::Monitoring::EventRecorder] Tool completion persistence failed')
    else
      Rails.logger.warn("[Llm::Monitoring::EventRecorder] Failed to persist #{@event_name}: #{e.class}: #{e.message}")
    end
    nil
  end

  private

  def event_attributes
    model_name = @payload['model']
    prompt_tokens = integer_value(@payload['prompt_tokens'] || @payload['input_tokens'])
    completion_tokens = integer_value(@payload['completion_tokens'] || @payload['output_tokens'])
    total_tokens = integer_value(@payload['total_tokens']) || compact_sum(prompt_tokens, completion_tokens)

    {
      event_name: @event_name,
      feature: @payload['feature'],
      runtime_mode: @payload['runtime_mode'],
      status: @payload['status'],
      reason: @payload['reason'],
      provider: @payload['provider'].presence || provider_for(model_name),
      model: model_name,
      tool_name: @payload['tool_name'],
      schema_name: @payload['schema_name'],
      current_agent: @payload['current_agent'],
      channel_type: @payload['channel_type'],
      source: @payload['source'],
      request_id: @payload['request_id'],
      trace_id: @payload['trace_id'],
      session_id: @payload['session_id'],
      project_case_id: project_case_id,
      error_code: error_code,
      queue_wait_ms: summary_fields['queue_wait_ms'],
      thinking_tokens: summary_fields['thinking_tokens'],
      payload_bytes: summary_fields['payload_bytes'],
      payload_truncated: payload_over_budget?,
      retry_count: summary_fields['retry_count'],
      tool_calls_count: summary_fields['tool_calls_count'],
      schema_invalid_count: summary_fields['schema_invalid_count'],
      account_id: integer_value(@payload['account_id']),
      assistant_id: integer_value(@payload['assistant_id']),
      conversation_id: integer_value(@payload['conversation_id']),
      conversation_display_id: column_display_id,
      copilot_thread_id: integer_value(@payload['copilot_thread_id']),
      prompt_tokens: prompt_tokens,
      completion_tokens: completion_tokens,
      total_tokens: total_tokens,
      duration_ms: duration_ms,
      credit_multiplier: credit_multiplier(model_name),
      estimated_cost: estimated_cost(model_name, prompt_tokens: prompt_tokens, completion_tokens: completion_tokens),
      blocked: blocked?,
      moderation_skipped: moderation_skipped?,
      schema_invalid: schema_invalid?,
      tool_failure: tool_failure?,
      error: error?,
      payload: summarized_payload
    }.compact
  end

  def summarized_payload
    enforce_payload_budget(@payload.except(*PROMOTED_PAYLOAD_KEYS.to_a).merge(summary_fields).merge(oversized_display_id).compact)
  end

  # The column is a 32-bit integer. A synthetic (Playground) display id can lie outside it: the event is still stored,
  # with the column empty and the value kept in the payload, instead of being lost to a range error.
  def column_display_id
    value = integer_value(@payload['conversation_display_id'])
    value if value && DISPLAY_ID_COLUMN_RANGE.cover?(value)
  end

  def oversized_display_id
    value = integer_value(@payload['conversation_display_id'])
    value && !DISPLAY_ID_COLUMN_RANGE.cover?(value) ? { 'conversation_display_id' => value } : {}
  end

  def enqueue_openrouter_generation_metadata(event)
    # The Decisions endpoint supplies native usage; chat generation lookup is not part of its contract.
    return if event.event_name == 'llm.decision.complete'

    generation_id = @payload['openrouter_generation_id'].presence
    return if generation_id.blank?
    return unless event.provider.to_s == 'openrouter'

    Internal::FetchOpenRouterGenerationMetadataJob.perform_later(event.id, generation_id)
  rescue StandardError => e
    Rails.logger.warn(
      "[Llm::Monitoring::EventRecorder] Failed to enqueue OpenRouter generation metadata for event #{event.id}: " \
      "#{e.class}: #{e.message}"
    )
    nil
  end

  def project_conversation_timeline(event)
    Llm::Monitoring::ConversationTimelineProjector.new(event).call
  rescue StandardError => e
    Rails.logger.warn(
      "[Llm::Monitoring::EventRecorder] Failed to project timeline event #{event.id}: #{e.class}: #{e.message}"
    )
    nil
  end

  def record_usage(event)
    Llm::UsageLedger.record_event!(event)
  rescue StandardError => e
    Rails.logger.warn(
      "[Llm::Monitoring::EventRecorder] Failed to record usage ledger for event #{event.id}: #{e.class}: #{e.message}"
    )
    nil
  end

  def summary_fields
    {
      'payload_bytes' => payload_bytes,
      'payload_budget_bytes' => PERSISTED_PAYLOAD_MAX_BYTES,
      'retry_count' => retry_count,
      'tool_calls_count' => tool_calls_count,
      'schema_invalid_count' => schema_invalid_count,
      'error_code' => error_code,
      'queue_wait_ms' => integer_value(@payload['queue_wait_ms']),
      'thinking_tokens' => integer_value(@payload['thinking_tokens'] || @payload['reasoning_tokens'])
    }
  end

  def project_case_id
    Llm::ProjectCaseId.normalize(@payload['project_case_id'])
  end

  def error_code
    Llm::EventCode.normalize(@payload['error_code'])
  end

  def enforce_payload_budget(payload)
    return payload unless payload_over_budget?(payload)

    essential = payload.slice(*ESSENTIAL_PAYLOAD_KEYS)
    budgeted = essential.merge(
      'payload_truncated' => true,
      '_truncated_payload_keys_count' => [payload.keys.size - essential.keys.size, 0].max
    )
    return budgeted unless payload_over_budget?(budgeted)

    minimal_payload(payload, budgeted)
  end

  def minimal_payload(original_payload, budgeted_payload)
    minimal = budgeted_payload.slice(
      'failure_metadata', 'result_success', 'error_code', 'stage',
      'payload_bytes',
      'payload_budget_bytes',
      'project_case_id',
      'queue_wait_ms',
      'retry_count',
      'schema_invalid_count',
      'thinking_tokens',
      'tool_calls_count'
    ).compact.merge(
      'payload_truncated' => true,
      '_truncated_payload_keys_count' => original_payload.keys.size
    )
    return minimal unless payload_over_budget?(minimal)

    {
      'payload_bytes' => payload_bytes,
      'payload_budget_bytes' => PERSISTED_PAYLOAD_MAX_BYTES,
      'payload_truncated' => true,
      '_truncated_payload_keys_count' => original_payload.keys.size
    }
  end

  def payload_over_budget?(payload = @payload.except(*PROMOTED_PAYLOAD_KEYS.to_a).merge(summary_fields).compact)
    payload.to_json.bytesize > PERSISTED_PAYLOAD_MAX_BYTES
  rescue StandardError
    payload.to_s.bytesize > PERSISTED_PAYLOAD_MAX_BYTES
  end

  def payload_bytes
    @payload.to_json.bytesize
  rescue StandardError
    @payload.to_s.bytesize
  end

  def retry_count
    integer_value(@payload['retry_count']) || (@event_name == 'llm.run.retry' ? 1 : nil)
  end

  def tool_calls_count
    integer_value(@payload['tool_calls_count']) || (@event_name == 'llm.tool.complete' ? 1 : nil)
  end

  def schema_invalid_count
    integer_value(@payload['schema_invalid_count']) || (@event_name == 'llm.schema.invalid' ? 1 : nil)
  end

  def provider_for(model_name)
    return if model_name.blank?

    Llm::Config.provider_for_model(model_name)
  rescue StandardError
    nil
  end

  def credit_multiplier(model_name)
    return integer_value(@payload['credit_multiplier']) if @payload['credit_multiplier'].present?
    return if budget_event?

    Llm::Models.credit_multiplier_for(model_name)
  rescue StandardError
    nil
  end

  def estimated_cost(model_name, prompt_tokens:, completion_tokens:)
    return @payload['estimated_cost'].to_d if @payload['estimated_cost'].present?
    return if model_name.blank?
    return if prompt_tokens.nil? && completion_tokens.nil?

    Llm::Models.estimated_text_cost(
      model_name,
      input_tokens: prompt_tokens.to_i,
      output_tokens: completion_tokens.to_i
    )
  rescue StandardError
    nil
  end

  def duration_ms
    # The SDK after_message callback supplies usage, without HTTP timing.
    return if @payload['usage_scope'] == 'provider_response'
    return unless @started_at && @finished_at

    ((@finished_at - @started_at) * 1000).round
  end

  def blocked?
    boolean_value(@payload['blocked']) || @event_name == 'llm.safety.blocked'
  end

  def moderation_skipped?
    boolean_value(@payload['moderation_skipped']) ||
      (@event_name == 'llm.moderation.unavailable' && @payload['failure_mode'].to_s == 'fail_open')
  end

  def schema_invalid?
    boolean_value(@payload['schema_invalid']) || @event_name == 'llm.schema.invalid'
  end

  def tool_failure?
    boolean_value(@payload['tool_failure']) ||
      (@event_name == 'llm.tool.complete' && boolean_value(@payload['error']))
  end

  def error?
    boolean_value(@payload['error']) || @event_name == 'llm.moderation.unavailable' || tool_failure?
  end

  def budget_event?
    @event_name.start_with?('llm.budget.')
  end

  def integer_value(value)
    return if value.blank?

    Integer(value)
  rescue ArgumentError, TypeError
    nil
  end

  def boolean_value(value)
    ActiveModel::Type::Boolean.new.cast(value)
  end

  def compact_sum(*values)
    compact = values.compact
    return if compact.empty?

    compact.sum
  end
end
