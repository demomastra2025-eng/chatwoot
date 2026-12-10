class Notification::PushTestService
  pattr_initialize [:user!, :subscription_ids!, :title, :body]

  DEFAULT_INSTALLATION_NAME = 'OneLink'.freeze
  DEFAULT_FRONTEND_URL = 'https://app.one-link.kz'.freeze

  # The text of a test push is read by the user on their device, so it is Russian like the rest of the product.
  def self.default_title
    I18n.t('super_admin.push_diagnostics.test_push.title',
           installation_name: GlobalConfigService.load('INSTALLATION_NAME', DEFAULT_INSTALLATION_NAME))
  end

  def self.default_body
    I18n.t('super_admin.push_diagnostics.test_push.body')
  end

  def perform
    selected_subscriptions.map { |subscription| test_send(subscription) }
  end

  private

  # The fixed answers of the test (the answers of the push services themselves are passed on as they come)
  def message_for(key)
    I18n.t("super_admin.push_diagnostics.messages.#{key}")
  end

  def resolved_title
    title.presence || self.class.default_title
  end

  def resolved_body
    body.presence || self.class.default_body
  end

  def selected_subscriptions
    user.notification_subscriptions.where(id: subscription_ids).order(:id)
  end

  def test_send(subscription)
    if subscription.browser_push?
      test_browser_push(subscription)
    elsif subscription.fcm?
      test_fcm(subscription)
    else
      result(subscription, subscription.subscription_type.to_s, :skipped, message_for(:unknown_type))
    end
  end

  def test_browser_push(subscription)
    return result(subscription, 'browser_push', :skipped, message_for(:vapid_missing)) unless VapidService.public_key

    endpoint = subscription.subscription_attributes['endpoint']
    return result(subscription, 'browser_push', :failure, 'Invalid push endpoint') unless VapidService.valid_endpoint?(endpoint)

    WebPush.payload_send(**browser_push_payload(subscription))
    result(subscription, 'browser_push', :success, message_for(:web_push_accepted))
  rescue StandardError => e
    result(subscription, 'browser_push', :failure, "#{e.class.name}: #{e.message}")
  end

  def test_fcm(subscription)
    if firebase_credentials_present?
      test_fcm_direct(subscription)
    elsif chatwoot_hub_enabled?
      test_fcm_via_hub(subscription)
    else
      result(subscription, 'fcm', :skipped, message_for(:no_firebase))
    end
  end

  def test_fcm_direct(subscription)
    fcm_service = Notification::FcmService.new(
      GlobalConfigService.load('FIREBASE_PROJECT_ID', nil),
      GlobalConfigService.load('FIREBASE_CREDENTIALS', nil)
    )
    response = fcm_service.fcm_client.send_v1(fcm_options(subscription))
    status_code = response[:status_code].to_i
    status = status_code.between?(200, 299) ? :success : :failure
    result(subscription, 'fcm', status, formatted_response_message(status_code, response[:body], subscription))
  rescue StandardError => e
    result(subscription, 'fcm', :failure, "#{e.class.name}: #{e.message}")
  end

  def test_fcm_via_hub(subscription)
    response = ChatwootHub.send_push_with_response(fcm_options(subscription))
    result(subscription, 'fcm_via_hub', :success, formatted_response_message(response.code, response.body, subscription))
  rescue RestClient::ExceptionWithResponse => e
    result(subscription, 'fcm_via_hub', :failure, formatted_response_message(e.response&.code, e.response&.body, subscription))
  rescue StandardError => e
    result(subscription, 'fcm_via_hub', :failure, "#{e.class.name}: #{e.message}")
  end

  def firebase_credentials_present?
    GlobalConfigService.load('FIREBASE_PROJECT_ID', nil) && GlobalConfigService.load('FIREBASE_CREDENTIALS', nil)
  end

  def chatwoot_hub_enabled?
    ActiveModel::Type::Boolean.new.cast(ENV.fetch('ENABLE_PUSH_RELAY_SERVER', true))
  end

  def formatted_response_message(status_code, body, subscription)
    "HTTP #{status_code} — #{sanitized_response_body(body, subscription)}"
  end

  def sanitized_response_body(body, subscription)
    attrs = subscription.subscription_attributes || {}
    sensitive_values = [
      attrs['push_token'],
      attrs['endpoint'],
      attrs['p256dh'],
      attrs['auth']
    ].compact_blank

    sensitive_values.reduce(body.to_s) do |message, value|
      message.gsub(value.to_s, redacted_value(value))
    end
  end

  def redacted_value(value)
    value = value.to_s
    return '[REDACTED]' if value.blank?

    "…#{value.last(6)}"
  end

  def browser_push_payload(subscription)
    {
      message: JSON.generate(
        title: resolved_title,
        body: resolved_body,
        tag: "push_test_#{Time.zone.now.to_i}",
        url: VapidService.subject
      ),
      endpoint: subscription.subscription_attributes['endpoint'],
      p256dh: subscription.subscription_attributes['p256dh'],
      auth: subscription.subscription_attributes['auth'],
      vapid: {
        subject: VapidService.subject,
        public_key: VapidService.public_key,
        private_key: VapidService.private_key
      },
      ssl_timeout: 5,
      open_timeout: 5,
      read_timeout: 5
    }
  end

  def fcm_options(subscription)
    {
      'token': subscription.subscription_attributes['push_token'],
      'data': { payload: { data: { notification: { type: 'test' } } }.to_json },
      'notification': { title: resolved_title, body: resolved_body },
      'android': { priority: 'high' },
      'apns': { payload: { aps: { sound: 'default', category: Time.zone.now.to_i.to_s } } },
      'fcm_options': { analytics_label: 'SuperAdminTest' }
    }
  end

  def result(subscription, type, status, message)
    attrs = subscription.subscription_attributes || {}
    {
      id: subscription.id,
      type: type.to_s,
      device: device_label(subscription, attrs),
      token_tail: token_tail(subscription, attrs),
      status: status,
      message: message
    }
  end

  def device_label(subscription, attrs)
    if subscription.browser_push?
      endpoint_host(attrs['endpoint'].to_s)
    else
      attrs['device_id'].present? ? "…#{attrs['device_id'].to_s.last(6)}" : '—'
    end
  end

  def endpoint_host(endpoint)
    return '—' if endpoint.blank?

    URI.parse(endpoint).host.presence || endpoint
  rescue URI::InvalidURIError
    endpoint
  end

  def token_tail(subscription, attrs)
    if subscription.browser_push?
      endpoint = attrs['endpoint'].to_s
      endpoint.present? ? "…#{endpoint.last(6)}" : '—'
    else
      attrs['push_token'].present? ? "…#{attrs['push_token'].to_s.last(6)}" : '—'
    end
  end
end
