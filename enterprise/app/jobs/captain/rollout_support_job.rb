# frozen_string_literal: true

class Captain::RolloutSupportJob < ApplicationJob
  queue_as :low
  retry_on SafeFetch::FetchError, SafeFetch::HttpError, wait: :polynomially_longer, attempts: 5

  def perform(rollout_id, generation)
    rollout = Captain::Rollout.find_by(id: rollout_id)
    return unless rollout

    pause = pause_for(rollout, generation)
    return unless pause && pause['reason']

    url = ENV.fetch('CAPTAIN_ROLLOUT_SUPPORT_WEBHOOK_URL', nil)
    secret = ENV.fetch('CAPTAIN_ROLLOUT_SUPPORT_WEBHOOK_SECRET', nil)
    return if url.blank? || secret.blank?

    deliver(rollout, generation, pause, url, secret)
  end

  private

  def pause_for(rollout, generation)
    if rollout.pause['generation'] == generation
      rollout.pause
    else
      Array(rollout.pause['history']).find do |entry|
        entry['generation'] == generation
      end
    end
  end

  def deliver(rollout, generation, pause, url, secret)
    payload = { event: 'captain.rollout.paused', delivery_id: "rollout-#{rollout.id}-#{generation}",
                account_id: rollout.account_id, assistant_id: rollout.assistant_id,
                reason: pause['reason'], at: pause['at'] }
    body = JSON.generate(payload)
    signature = OpenSSL::HMAC.hexdigest('SHA256', secret, body)
    SafeFetch.fetch(url, method: :post, body: body, redirects_remaining: 0, open_timeout: 3, read_timeout: 5,
                         max_bytes: 8192, validate_content_type: false,
                         headers: { 'Content-Type' => 'application/json', 'X-OneLink-Signature' => "sha256=#{signature}",
                                    'X-OneLink-Delivery' => payload[:delivery_id] }) { nil }
  end
end
