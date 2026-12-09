class WebhookJob < ApplicationJob
  self.log_arguments = false
  queue_as :medium
  retry_on ActiveRecord::ConnectionNotEstablished, ActiveRecord::ConnectionTimeoutError, wait: :polynomially_longer, attempts: 5 do |job, error|
    Rails.logger.warn("Webhook signing lookup failed job_id=#{job.job_id} error_class=#{error.class.name}")
  end
  retry_on Webhooks::Trigger::RetryableError, wait: :polynomially_longer, attempts: 5 do |job, error|
    url, payload, webhook_type, options = extract_trigger_arguments(job.arguments)
    Webhooks::Trigger.new(url, payload, webhook_type, **options).handle_failure(error)
  end

  def serialize
    super.tap { |data| redact_legacy_secret(data) }
  end

  def deserialize(data)
    redact_legacy_secret(data)
    super
  end

  # Jobs from the previous version identify signed deliveries by the legacy secret argument.
  def perform(url, payload, webhook_type = :account_webhook, **options)
    if options[:webhook_id] || options[:secret].present? || webhook_type.to_s == 'crm_automation_webhook'
      signing_secret = signing_target(url, payload.with_indifferent_access, webhook_type, options[:webhook_id])&.secret
      return if signing_secret.blank?
    end

    Webhooks::Trigger.execute(url, payload, webhook_type, secret: signing_secret, delivery_id: options[:delivery_id])
  end

  def self.extract_trigger_arguments(arguments)
    url, payload, *rest = arguments
    kwargs = rest.last.is_a?(Hash) ? rest.pop : {}
    webhook_type = rest.first.presence || :account_webhook
    symbolized_kwargs = kwargs.symbolize_keys

    [
      url,
      payload,
      webhook_type,
      { delivery_id: symbolized_kwargs[:delivery_id] }
    ]
  end
  private_class_method :extract_trigger_arguments

  private

  def redact_legacy_secret(data)
    # In a two-argument job the last hash is the webhook body, never the job options.
    arguments = data['arguments']
    return unless arguments.is_a?(Array) && arguments.length > 2 && arguments.last.is_a?(Hash)

    options = arguments.last
    options['secret'] = options['secret'].present? if options.key?('secret')
  end

  def signing_target(url, payload, webhook_type, webhook_id)
    account_id = webhook_account_id(payload)
    case webhook_type.to_s
    when 'api_inbox_webhook'
      return api_channel(url, inbox_id(payload), account_id, webhook_id)
    when 'crm_automation_webhook'
      return crm_automation_webhook(url, account_id, webhook_id)
    end

    account_webhook(url, payload[:event], account_id, webhook_id)
  end

  def webhook_account_id(payload)
    payload[:account_id] || payload.dig(:account, :id) || payload.dig(:conversation, :account_id) ||
      payload[:channel].try(:with_indifferent_access)&.[](:account_id)
  end

  def account_webhook(url, event, account_id, webhook_id)
    return unless webhook_id || account_id

    scope = Webhook.account_type.where(url: url)
    scope = scope.where(account_id: account_id) if account_id
    webhook = webhook_id ? scope.find_by(id: webhook_id) : scope.first
    webhook if Array(webhook&.subscriptions).include?(event)
  end

  # The automation rule chooses the event and URL. The account webhook supplies only the signing key.
  def crm_automation_webhook(url, account_id, webhook_id)
    return unless account_id && webhook_id

    Webhook.account_type.find_by(account_id: account_id, url: url, id: webhook_id)
  end

  def inbox_id(payload)
    payload[:inbox_id] || payload.dig(:inbox, :id) || payload.dig(:conversation, :inbox_id)
  end

  def api_channel(url, inbox_id, account_id, webhook_id)
    return unless inbox_id

    scope = Inbox.where(channel_type: 'Channel::Api')
    scope = scope.where(account_id: account_id) if account_id
    scope = scope.where(channel_id: webhook_id) if webhook_id
    channel = scope.find_by(id: inbox_id)&.channel
    channel if channel&.webhook_url == url
  end
end
