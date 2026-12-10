module SentryPatientSearchPrivacy
  PATH = '/scheduling/medelement_patients'.freeze

  def self.redact_request!(event)
    request = event.request
    request.data = nil if request&.url.to_s.include?(PATH)
    event
  end
end

module SentryWebhookJobPrivacy
  def self.redact_arguments!(event)
    sidekiq = event.contexts[:sidekiq] || event.contexts['sidekiq']
    if sidekiq && (sidekiq['wrapped'] || sidekiq[:wrapped]) == 'WebhookJob'
      sidekiq.delete('args')
      sidekiq.delete(:args)
      sidekiq.delete('jobstr')
      sidekiq.delete(:jobstr)
    end
    if (event.extra[:active_job] || event.extra['active_job']) == 'WebhookJob'
      event.extra.delete(:arguments)
      event.extra.delete('arguments')
    end
    event
  end
end

module SentryPiiScrubber
  SENSITIVE_HEADERS = %w[
    authorization cookie set-cookie x-api-key api-access-token
    access-token client uid token x-csrf-token referer
  ].freeze
  USER_PII_KEYS = %w[email ip_address username name phone].freeze

  def self.scrub!(event)
    scrub_request!(event.request) if event.respond_to?(:request) && event.request
    scrub_user!(event.user) if event.respond_to?(:user) && event.user.is_a?(Hash)
    event
  end

  def self.scrub_request!(request)
    %i[data cookies query_string].each do |attr|
      request.public_send(:"#{attr}=", nil) if request.respond_to?(:"#{attr}=")
    end
    scrub_request_url!(request)
    scrub_request_headers!(request)
  end

  def self.scrub_request_url!(request)
    return unless request.respond_to?(:url) && request.url.is_a?(String) && request.url.include?('?')

    request.url = request.url.split('?', 2).first
  end

  def self.scrub_request_headers!(request)
    return unless request.respond_to?(:headers) && request.headers.is_a?(Hash)

    request.headers.reject! { |key, _| SENSITIVE_HEADERS.include?(key.to_s.downcase) }
  end

  def self.scrub_user!(user)
    USER_PII_KEYS.each do |key|
      user.delete(key)
      user.delete(key.to_sym)
    end
  end

  private_class_method :scrub_request!, :scrub_request_url!, :scrub_request_headers!, :scrub_user!
end

if ENV['SENTRY_DSN'].present?
  Sentry.init do |config|
    enable_transactions = ActiveModel::Type::Boolean.new.cast(ENV.fetch('ENABLE_SENTRY_TRANSACTIONS', nil))
    disable_pii = ENV.fetch('DISABLE_SENTRY_PII', nil).to_s.strip.casecmp('true').zero?
    enable_pii = ENV.fetch('ENABLE_SENTRY_PII', nil).to_s.strip.casecmp('true').zero?

    config.dsn = ENV['SENTRY_DSN']
    config.enabled_environments = %w[staging production]
    config.release = GIT_HASH if defined?(GIT_HASH)

    # To activate performance monitoring, set one of these options.
    # We recommend adjusting the value in production:
    config.traces_sample_rate = ENV.fetch('SENTRY_TRACES_SAMPLE_RATE', 0.1).to_f if enable_transactions

    config.excluded_exceptions += ['Rack::Timeout::RequestTimeoutException', 'MutexApplicationJob::LockAcquisitionError']

    # Default to PII-free error telemetry; require explicit opt-in via ENABLE_SENTRY_PII=true
    # while always honoring DISABLE_SENTRY_PII=true.
    config.send_default_pii = enable_pii == true && disable_pii != true

    # Indexed patient lookups carry an IIN, phone or name in the provider URL.
    # Drop those outbound HTTP records rather than retaining their query strings.
    patient_lookup_path = '/doctor/v1/patients'
    config.before_breadcrumb = lambda do |breadcrumb, _hint|
      values = [breadcrumb.message, *breadcrumb.data.to_h.values]
      breadcrumb unless values.any? { |value| value.to_s.include?(patient_lookup_path) }
    end
    config.before_send = lambda do |event, _hint|
      SentryPatientSearchPrivacy.redact_request!(event)
      SentryWebhookJobPrivacy.redact_arguments!(event)
      SentryPiiScrubber.scrub!(event)
    end
    config.before_send_transaction = lambda do |event, _hint|
      SentryPatientSearchPrivacy.redact_request!(event)
      SentryWebhookJobPrivacy.redact_arguments!(event)
      SentryPiiScrubber.scrub!(event)
      event.spans.reject! do |span|
        values = [span[:description], span['description'], *span.fetch(:data, {}).to_h.values, *span.fetch('data', {}).to_h.values]
        values.any? { |value| value.to_s.include?(patient_lookup_path) }
      end
      event
    end
  end
end
