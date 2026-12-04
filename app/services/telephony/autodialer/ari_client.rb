require 'base64'
require 'net/http'

class Telephony::Autodialer::AriClient
  APPLICATION = 'onelink-autodial-mvp'.freeze
  RESULT_EVENT = 'LabDialResult'.freeze
  SIP_ENDPOINT = /\A[a-zA-Z0-9._-]{1,80}\z/

  class Error < StandardError
    attr_reader :status

    def initialize(message, status = nil)
      super(message)
      @status = status
    end
  end

  class TransportError < Error; end

  def self.configured?
    origin.present? && ENV['AUTODIALER_ARI_USER'].present? && ENV['AUTODIALER_ARI_PASSWORD'].present? &&
      SIP_ENDPOINT.match?(ENV['AUTODIALER_ARI_ENDPOINT'].to_s)
  end

  def self.origin
    uri = URI.parse(ENV.fetch('AUTODIALER_ARI_URL', ''))
    return unless uri.scheme == 'http' && uri.host == '127.0.0.1' && uri.path.delete_suffix('/') == '/ari'
    return if [uri.userinfo, uri.query, uri.fragment].any?

    uri
  rescue URI::InvalidURIError
    nil
  end

  def initialize
    raise Error, 'ARI is not configured' unless self.class.configured?

    @origin = self.class.origin
    @endpoint = ENV.fetch('AUTODIALER_ARI_ENDPOINT')
    credential = "#{ENV.fetch('AUTODIALER_ARI_USER')}:#{ENV.fetch('AUTODIALER_ARI_PASSWORD')}"
    @authorization = "Basic #{Base64.strict_encode64(credential)}"
  end

  def events
    Telephony::Autodialer::AriEventStream.new(uri_for('events', app: APPLICATION), @authorization)
  end

  def create(attempt, number, setting)
    raise Error, 'destination rejected' unless setting.allows_number?(number)

    request(Net::HTTP::Post, 'channels/create', endpoint: "Local/#{number}@#{APPLICATION}/n", app: APPLICATION,
                                                appArgs: attempt.idempotency_key, channelId: attempt.ari_channel_id,
                                                otherChannelId: attempt.other_channel_id, formats: 'alaw,ulaw')
  end

  def subscribe_endpoint
    name = "PJSIP/#{@endpoint}"
    subscribe("endpoint:#{name}") unless application.fetch('endpoint_ids', []).include?(name)
  end

  def subscribe_channel(channel_id)
    subscribe("channel:#{channel_id}")
  end

  def channels_in_application
    application.fetch('channel_ids')
  end

  def dial(attempt)
    request(Net::HTTP::Post, channel_path(attempt.ari_channel_id, '/dial'), timeout: 25)
  end

  def play(attempt, playback_id, media_url)
    request(Net::HTTP::Post, channel_path(attempt.ari_channel_id, "/play/#{playback_id}"), media: "sound:#{media_url}")
  end

  def sip_peer?(name)
    name.to_s.match?(%r{\APJSIP/#{Regexp.escape(@endpoint)}-[a-fA-F0-9]+\z})
  end

  def reconcile(channel_ids)
    channel_ids.index_with { |id| channel(id) }
  end

  def terminate(channel_ids)
    channel_ids.each { |id| hangup(id) }
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
    loop do
      return true if reconcile(channel_ids).values.none?
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep(0.05)
    end
  end

  private

  def application
    request(Net::HTTP::Get, "applications/#{APPLICATION}")
  end

  def subscribe(source)
    request(Net::HTTP::Post, "applications/#{APPLICATION}/subscription", eventSource: source)
  end

  def channel(id)
    request(Net::HTTP::Get, channel_path(id))
  rescue Error => e
    raise unless e.status == 404

    nil
  end

  def hangup(id)
    request(Net::HTTP::Delete, channel_path(id))
  rescue Error => e
    raise unless e.status == 404
  end

  def channel_path(id, suffix = '')
    "channels/#{URI.encode_www_form_component(id)}#{suffix}"
  end

  def request(verb, path, **query)
    uri = uri_for(path, **query)
    http = Net::HTTP.new(uri.host, uri.port, nil)
    http.open_timeout = http.read_timeout = http.write_timeout = 2
    http.max_retries = 0
    response = http.request(verb.new(uri, { 'Authorization' => @authorization }))
    raise Error.new('ARI rejected the request', response.code.to_i) unless response.is_a?(Net::HTTPSuccess)

    JSON.parse(response.body) if response.body.present?
  rescue Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout, SocketError, IOError, SystemCallError, Net::ProtocolError
    raise TransportError, 'ARI HTTP transport was interrupted'
  rescue JSON::ParserError
    raise Error, 'invalid ARI response'
  end

  def uri_for(path, **query)
    uri = @origin.dup
    uri.path = "/ari/#{path}"
    uri.query = URI.encode_www_form(query) if query.present?
    uri
  end
end
