require 'net/http'

class Webhooks::Trigger
  SUPPORTED_ERROR_HANDLE_EVENTS = %w[message_created message_updated].freeze
  RETRYABLE_WEBHOOK_TYPES = %i[api_inbox_webhook crm_automation_webhook].freeze
  RETRYABLE_HTTP_STATUSES = [408, 425, 429].freeze
  RETRYABLE_NETWORK_ERRORS = [SafeFetch::FetchError, Net::OpenTimeout, Net::ReadTimeout].freeze
  INVALID_URL_ERRORS = [SafeFetch::InvalidUrlError, SafeFetch::UnsafeUrlError].freeze

  class RetryableError < StandardError
    attr_reader :status, :error_class

    def initialize(status:, message:, error_class: nil)
      @status = status
      @error_class = error_class
      super(message)
    end
  end

  def initialize(url, payload, webhook_type, secret: nil, delivery_id: nil)
    @url = url
    @payload = payload
    @webhook_type = normalize_webhook_type(webhook_type)
    @secret = secret
    @delivery_id = delivery_id
  end

  def self.execute(url, payload, webhook_type, secret: nil, delivery_id: nil)
    new(url, payload, webhook_type, secret: secret, delivery_id: delivery_id).execute
  end

  def execute
    perform_request
  rescue StandardError => e
    raise retryable_error(e), cause: nil if retryable_webhook_error?(e)

    handle_failure(e)
  end

  def handle_failure(error)
    handle_error(error)
    Rails.logger.warn failure_log_message(error)
  end

  private

  def normalize_webhook_type(webhook_type)
    return :account_webhook if webhook_type.blank?

    webhook_type.to_s.strip.to_sym
  end

  def api_inbox_webhook?
    @webhook_type == :api_inbox_webhook
  end

  def failure_log_message(error)
    {
      event: 'webhook_delivery_failed',
      webhook_event: @payload[:event],
      webhook_type: @webhook_type,
      delivery_id: @delivery_id,
      account_id: @payload[:account_id] || @payload.dig(:account, :id),
      conversation_id: @payload.dig(:conversation, :id),
      outcome: failure_outcome(error),
      error_class: error.try(:error_class) || error.class.name,
      http_status: error.try(:status) || http_status(error)
    }.compact.to_json
  end

  def failure_outcome(error)
    return 'retries_exhausted' if error.is_a?(RetryableError)
    return 'invalid_url' if INVALID_URL_ERRORS.any? { |error_class| error.is_a?(error_class) }

    'permanent_error'
  end

  def retryable_error(error)
    status = http_status(error)
    error_class = error.class.name
    RetryableError.new(status: status, message: "Webhook delivery error: #{status || error_class}", error_class: error_class)
  end

  def perform_request
    body = @payload.to_json
    SafeFetch.fetch(@url, **safe_fetch_options(body)) { |_response| nil }
  end

  def safe_fetch_options(body)
    options = {
      method: :post,
      body: body,
      headers: request_headers(body),
      open_timeout: webhook_timeout,
      read_timeout: webhook_timeout,
      validate_content_type: false
    }

    allowed_hosts = api_inbox_private_network_allowed_hosts
    options[:private_network_allowed_hosts] = allowed_hosts if allowed_hosts.present?

    options
  end

  def request_headers(body)
    headers = { 'Content-Type' => 'application/json', 'Accept' => 'application/json' }
    headers['X-OneLink-Delivery'] = @delivery_id if @delivery_id.present?
    if @secret.present?
      ts = Time.now.to_i.to_s
      headers['X-OneLink-Timestamp'] = ts
      headers['X-OneLink-Signature'] = "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', @secret, "#{ts}.#{body}")}"
    end
    Onelink::ExternalHeaders.with_legacy_aliases(headers)
  end

  def handle_error(error)
    return unless api_inbox_webhook? && SUPPORTED_ERROR_HANDLE_EVENTS.include?(@payload[:event]) && message

    update_message_status(error)
  end

  def update_message_status(error)
    return if message.failed?

    Messages::StatusUpdateService.new(message, 'failed', error.message).perform
  end

  def message
    return if message_id.blank?

    if defined?(@message)
      @message
    else
      @message = Message.find_by(id: message_id)
    end
  end

  def message_id
    @payload[:id]
  end

  def webhook_timeout
    raw_timeout = GlobalConfig.get_value('WEBHOOK_TIMEOUT')
    timeout = raw_timeout.presence&.to_i

    timeout&.positive? ? timeout : 5
  end

  def api_inbox_private_network_allowed_hosts
    return [] unless api_inbox_webhook?

    ENV.fetch('API_INBOX_WEBHOOK_PRIVATE_NETWORK_ALLOWED_HOSTS', '')
       .split(',')
       .map { |host| host.strip.downcase }
       .compact_blank
       .uniq
  end

  def retryable_webhook_error?(error)
    return false unless RETRYABLE_WEBHOOK_TYPES.include?(@webhook_type) || account_handoff_webhook?
    return true if RETRYABLE_NETWORK_ERRORS.any? { |error_class| error.is_a?(error_class) }

    status = http_status(error)
    status.present? && (RETRYABLE_HTTP_STATUSES.include?(status) || status.between?(500, 599))
  end

  def account_handoff_webhook?
    @webhook_type == :account_webhook && @payload[:event] == 'conversation_bot_handoff'
  end

  def http_status(error)
    return unless error.is_a?(SafeFetch::HttpError)

    error.message.to_s[/\A(\d{3})\b/, 1]&.to_i
  end
end
