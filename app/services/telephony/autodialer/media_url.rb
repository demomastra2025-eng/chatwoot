class Telephony::Autodialer::MediaUrl
  def self.for(clip)
    origin = configured_origin
    return unless origin && clip&.ready?

    token = clip.signed_id(purpose: Telephony::Autodialer::Clip::MEDIA_PURPOSE, expires_in: 3.minutes)
    "#{origin}/webhooks/autodialer/audio.wav?#{URI.encode_www_form(token: token)}"
  end

  def self.configured_origin
    uri = URI.parse(ENV.fetch('AUTODIALER_MEDIA_ORIGIN', ''))
    return if uri.host.blank? || [uri.userinfo, uri.query, uri.fragment].any? || !uri.path.in?(['', '/'])
    return unless allowed_scheme?(uri)

    uri.to_s.delete_suffix('/')
  rescue URI::InvalidURIError
    nil
  end

  def self.allowed_scheme?(uri)
    uri.scheme == 'https' || (uri.scheme == 'http' && uri.host == '127.0.0.1')
  end
  private_class_method :allowed_scheme?
end
