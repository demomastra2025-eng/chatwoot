# frozen_string_literal: true

class Internal::FetchOpenRouterGenerationMetadataJob < ApplicationJob
  queue_as :low

  MAX_NOT_FOUND_RETRIES = 2
  NOT_FOUND_RETRY_BASE_SECONDS = 3
  NOT_FOUND_PATTERN = /404|generation\b.*\bnot found|not_found/i

  def perform(llm_event_id, generation_id = nil, attempt = 1)
    @attempt = attempt.to_i
    event = LlmEvent.find_by(id: llm_event_id)
    resolved_generation_id = resolve_generation_id(event, generation_id)
    return if resolved_generation_id.blank?

    metadata = fetch_metadata(event, resolved_generation_id)
    event.update!(event_update_attributes(event, metadata))
    Llm::UsageLedger.record_event!(event.reload)
  rescue StandardError => e
    handle_fetch_failure(event, resolved_generation_id, e)
  end

  private

  def resolve_generation_id(event, generation_id)
    return if event.blank?

    generation_id.presence || event.payload.to_h['openrouter_generation_id'].presence
  end

  def handle_fetch_failure(event, generation_id, error)
    return retry_not_found(event, generation_id) if transient_not_found?(error)
    return nil if not_found_error?(error)

    record_error(event, generation_id, error) if event.present? && generation_id.present?
    nil
  end

  def fetch_metadata(event, generation_id)
    account = event.account
    Llm::EventBus.publish('metadata.fetch', metadata_fetch_payload(event, generation_id)) do |event_payload|
      metadata = Llm::OpenRouterGenerationClient.fetch(
        generation_id,
        api_key: Llm::Config.api_key('openrouter', account: account),
        api_base: Llm::Config.api_base('openrouter', account: account)
      )
      mark_metadata_success!(event_payload, metadata)
      metadata
    rescue StandardError => e
      mark_metadata_failure!(event_payload, e)
      raise
    end
  end

  def mark_metadata_success!(event_payload, metadata)
    event_payload['status'] = 'success'
    event_payload['error'] = false
    event_payload['endpoint_provider'] = metadata.provider_name if metadata.provider_name.present?
  end

  def mark_metadata_failure!(event_payload, error)
    if transient_not_found?(error)
      event_payload['status'] = 'retrying'
      event_payload['error'] = false
      event_payload['reason'] = 'generation_not_indexed_yet'
    elsif not_found_error?(error)
      event_payload['status'] = 'not_found'
      event_payload['error'] = false
      event_payload['reason'] = 'generation_not_found'
    else
      Llm::ObservabilityPayload.attach_error!(event_payload, error)
    end
  end

  def transient_not_found?(error)
    @attempt.to_i <= MAX_NOT_FOUND_RETRIES && not_found_error?(error)
  end

  def not_found_error?(error)
    error.message.to_s.match?(NOT_FOUND_PATTERN)
  end

  def retry_not_found(event, generation_id)
    next_attempt = @attempt.to_i + 1
    self.class.set(wait: (@attempt.to_i * NOT_FOUND_RETRY_BASE_SECONDS).seconds)
        .perform_later(event.id, generation_id, next_attempt)
    nil
  end

  def metadata_fetch_payload(event, generation_id)
    {
      request_id: event.payload['usage_scope'] == 'provider_response' ? event.payload['parent_request_id'].presence : nil,
      account_id: event.account_id,
      feature: event.feature,
      provider: 'openrouter',
      model: event.model,
      status: 'fetching',
      source_event_id: event.id,
      openrouter_metadata_generation_id: generation_id
    }.compact
  end

  def event_update_attributes(event, metadata)
    attrs = {
      payload: enriched_payload(event.payload, metadata),
      model: metadata.model.presence || event.model,
      reason: metadata_reason(event, metadata),
      error_code: metadata_error_code(event, metadata),
      prompt_tokens: metadata.prompt_tokens || event.prompt_tokens,
      completion_tokens: metadata.completion_tokens || event.completion_tokens,
      thinking_tokens: metadata.reasoning_tokens || event.thinking_tokens,
      duration_ms: metadata.latency_ms || event.duration_ms,
      estimated_cost: metadata.cost.presence || event.estimated_cost
    }
    attrs[:total_tokens] = total_tokens(attrs, event)
    attrs.compact
  end

  def metadata_reason(event, metadata)
    sanitized_error_reason(metadata).presence || metadata.finish_reason.presence || event.reason
  end

  def metadata_error_code(event, metadata)
    metadata.error_code.presence || event.error_code
  end

  def enriched_payload(payload, metadata)
    payload.to_h.merge(
      'openrouter_generation_id' => metadata.generation_id,
      'endpoint_provider' => metadata.provider_name,
      'openrouter_generation' => metadata_payload(metadata)
    ).compact
  end

  def metadata_payload(metadata)
    {
      'id' => metadata.generation_id,
      'provider_name' => metadata.provider_name,
      'model' => metadata.model,
      'cost' => metadata.cost,
      'latency_ms' => metadata.latency_ms,
      'finish_reason' => metadata.finish_reason,
      'error_code' => metadata.error_code,
      'error_reason' => sanitized_error_reason(metadata),
      'prompt_tokens' => metadata.prompt_tokens,
      'completion_tokens' => metadata.completion_tokens,
      'reasoning_tokens' => metadata.reasoning_tokens,
      'cached_tokens' => metadata.cached_tokens
    }.compact
  end

  def sanitized_error_reason(metadata)
    return if metadata.error_reason.blank?

    Llm::ObservabilityPayload.sanitize_error_message(metadata.error_reason)
  end

  def record_error(event, generation_id, error)
    payload = event.payload.to_h.merge(
      'openrouter_generation_id' => generation_id,
      'openrouter_generation_error' => generation_error_payload(generation_id, error)
    )
    event.update!(payload: payload)
  rescue StandardError => e
    Rails.logger.warn(
      "[Internal::FetchOpenRouterGenerationMetadataJob] Failed to record metadata error for LlmEvent #{event&.id}: " \
      "#{e.class}: #{e.message}"
    )
    nil
  end

  def generation_error_payload(generation_id, error)
    classification = Llm::OpenRouterErrorClassifier.classify(error)
    {
      'generation_id' => generation_id,
      'error_class' => error.class.name,
      'message' => Llm::ObservabilityPayload.sanitize_error_message(error),
      'openrouter_error_category' => classification.category,
      'retryable' => classification.retryable,
      'retry_after_seconds' => classification.retry_after_seconds
    }.compact
  end

  def total_tokens(attrs, event)
    values = [
      attrs[:prompt_tokens],
      attrs[:completion_tokens],
      attrs[:thinking_tokens]
    ].compact
    return event.total_tokens if values.empty?

    values.sum
  end
end
