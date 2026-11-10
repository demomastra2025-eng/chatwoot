# frozen_string_literal: true

class Captain::ShadowTraining::SupportWebhookJob < ApplicationJob
  queue_as :low
  retry_on SafeFetch::FetchError, SafeFetch::HttpError, wait: :polynomially_longer, attempts: 5

  def perform(run_id)
    run = Captain::ShadowTraining::Run.find_by(id: run_id)
    return unless run && run.status == 'completed' && run.comparison['verdict'] == 'discrepancy'

    url = setting('CAPTAIN_SHADOW_SUPPORT_WEBHOOK_URL')
    secret = setting('CAPTAIN_SHADOW_SUPPORT_WEBHOOK_SECRET')
    return if url.blank? || secret.blank?

    run.with_lock do
      return if run.comparison['support_webhook_delivered_at']

      Captain::ShadowTraining::Eligibility.ensure_run!(run)
      deliver(run, url, secret)
      run.update!(comparison: run.comparison.merge('support_webhook_delivered_at' => Time.current.iso8601))
    end
  end

  private

  def deliver(run, url, secret)
    payload = payload_for(run)
    body = JSON.generate(payload)
    timestamp = Time.current.to_i.to_s
    signature = OpenSSL::HMAC.hexdigest('SHA256', secret, "#{timestamp}.#{body}")
    SafeFetch.fetch(url, method: :post, body: body, open_timeout: 3, read_timeout: 5, validate_content_type: false,
                         redirects_remaining: 0, max_bytes: 8192,
                         headers: { 'Content-Type' => 'application/json', 'X-OneLink-Delivery' => payload[:delivery_id],
                                    'X-OneLink-Timestamp' => timestamp, 'X-OneLink-Signature' => "sha256=#{signature}" }) do |_response|
      nil
    end
  end

  def payload_for(run)
    category = run.comparison['category'].presence_in(Captain::ShadowTraining::Decider::CATEGORIES.keys) || 'facts'
    repeats = Captain::ShadowTraining::Run.where(account_id: run.account_id, status: 'completed')
                                          .where("comparison ->> 'category' = ?", category).count
    # Stable identity deduplicates send/commit retries; no patient text leaves this event.
    { event: 'captain.shadow_training.discrepancy', delivery_id: "shadow-training-#{run.id}",
      account_id: run.account_id, conversation_id: run.conversation_id, display_id: run.conversation.display_id,
      message_id: run.human_message_id, category: category, description: 'Расхождение требует проверки фактов.',
      repeat_count: repeats, recurring: repeats > 1, review_required: true, automatic_prompt_update: false }
  end

  def setting(name)
    ENV[name].presence || InstallationConfig.find_by(name: name)&.value
  end
end
