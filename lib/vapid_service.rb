require 'uri'

class VapidService
  DEFAULT_SUBJECT = 'https://app.one-link.kz'.freeze
  ALLOWED_PUSH_HOST_PATTERNS = [
    /\A(?:[a-z0-9-]+\.)*push\.apple\.com\z/i,
    /\Afcm\.googleapis\.com\z/i,
    /\Aandroid\.googleapis\.com\z/i,
    /\A(?:[a-z0-9-]+\.)*push\.services\.mozilla\.com\z/i,
    /\A(?:[a-z0-9-]+\.)*notify\.windows\.com\z/i,
    /\A(?:[a-z0-9-]+\.)*push\.samsungosp\.com\z/i,
    /\A(?:[a-z0-9-]+\.)*push\.opera\.com\z/i,
    /\A(?:[a-z0-9-]+\.)*push\.yandex\.net\z/i,
    /\A(?:[a-z0-9-]+\.)*push\.hicloud\.com\z/i
  ].freeze

  def self.public_key
    vapid_keys['public_key']
  end

  def self.private_key
    vapid_keys['private_key']
  end

  def self.subject
    base = ENV.fetch('FRONTEND_URL', nil).presence || ENV.fetch('INSTALLATION_URL', nil).presence
    return base if base&.match?(%r{\A(?:https?://|mailto:)}i)

    DEFAULT_SUBJECT
  end

  def self.valid_endpoint?(endpoint)
    uri = parse_https_endpoint(endpoint)
    return false unless uri

    ALLOWED_PUSH_HOST_PATTERNS.any? { |pattern| pattern.match?(uri.host) }
  end

  def self.parse_https_endpoint(endpoint)
    return nil if endpoint.blank?

    uri = URI.parse(endpoint.to_s.strip)
    return nil unless uri.is_a?(URI::HTTPS) && uri.port == 443 && uri.host.present?
    return nil if uri.userinfo.present?

    uri
  rescue URI::InvalidURIError
    nil
  end
  private_class_method :parse_https_endpoint

  def self.vapid_keys
    config = GlobalConfig.get('VAPID_KEYS')
    return config['VAPID_KEYS'] if config['VAPID_KEYS'].present?

    # keys don't exist in the database. so let's generate and save them
    keys = WebPush.generate_key
    # TODO: remove the logic on environment variables when we completely deprecate
    public_key = ENV.fetch('VAPID_PUBLIC_KEY') { keys.public_key }
    private_key = ENV.fetch('VAPID_PRIVATE_KEY') { keys.private_key }

    i = InstallationConfig.where(name: 'VAPID_KEYS').first_or_create(value: { public_key: public_key, private_key: private_key })
    i.value
  end

  private_class_method :vapid_keys
end
