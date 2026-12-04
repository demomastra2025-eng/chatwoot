require 'net/http'

class Telephony::Autodialer::ElevenLabsClient
  MODEL = 'eleven_v3'.freeze
  FORMAT = 'pcm_16000'.freeze
  INPUT_RATE = 16_000
  MAX_BYTES = 45 * INPUT_RATE * 2
  OPEN_TIMEOUT_SECONDS = 2
  READ_TIMEOUT_SECONDS = 8
  WRITE_TIMEOUT_SECONDS = 3
  TOTAL_TIMEOUT_SECONDS = 25.0

  class Error < StandardError; end

  def synthesize(text:, voice_id:, language:)
    api_key = ENV['AUTODIALER_ELEVENLABS_API_KEY'].presence
    raise Error, 'speech synthesis is not configured' unless api_key
    raise Error, 'invalid voice ID' unless voice_id.match?(Telephony::Autodialer::Setting::VOICE_FORMAT)

    deadline = monotonic_now + TOTAL_TIMEOUT_SECONDS
    uri = URI::HTTPS.build(host: 'api.elevenlabs.io', path: "/v1/text-to-speech/#{voice_id}", query: "output_format=#{FORMAT}")
    http = build_http(uri, deadline)
    request = Net::HTTP::Post.new(uri, { 'xi-api-key' => api_key, 'Content-Type' => 'application/json' })
    request.body = { model_id: MODEL, text: text, language_code: language }.to_json
    read_pcm(http, request, deadline)
  rescue Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout
    raise Error, 'speech provider timed out'
  rescue SocketError, IOError, SystemCallError, OpenSSL::SSL::SSLError
    raise Error, 'speech provider is unavailable'
  end

  private

  def build_http(uri, deadline)
    remaining = remaining_time!(deadline)
    http = Net::HTTP.new(uri.host, uri.port, nil)
    http.use_ssl = true
    http.open_timeout = [OPEN_TIMEOUT_SECONDS, remaining].min
    http.read_timeout = [READ_TIMEOUT_SECONDS, remaining].min
    http.write_timeout = [WRITE_TIMEOUT_SECONDS, remaining].min
    http.max_retries = 0
    http
  end

  def read_pcm(http, request, deadline)
    pcm = String.new(encoding: Encoding::BINARY)

    http.start do |conn|
      apply_timeouts!(conn, deadline)
      conn.request(request) { |response| read_response_body!(conn, response, pcm, deadline) }
    end

    remaining_time!(deadline)
    raise Error, 'speech provider returned invalid PCM' if pcm.empty? || pcm.bytesize.odd?

    pcm
  end

  def read_response_body!(conn, response, pcm, deadline)
    raise Error, "speech provider returned HTTP #{response.code}" unless response.code == '200'

    apply_read_timeout!(conn, deadline)
    response.read_body do |chunk|
      apply_read_timeout!(conn, deadline)
      raise Error, 'speech clip exceeds 45 seconds' if pcm.bytesize + chunk.bytesize > MAX_BYTES

      pcm << chunk
    end
  end

  def apply_timeouts!(conn, deadline)
    remaining = remaining_time!(deadline)
    conn.write_timeout = [WRITE_TIMEOUT_SECONDS, remaining].min
    conn.read_timeout = [READ_TIMEOUT_SECONDS, remaining].min
  end

  def apply_read_timeout!(conn, deadline)
    conn.read_timeout = [READ_TIMEOUT_SECONDS, remaining_time!(deadline)].min
  end

  def remaining_time!(deadline)
    remaining = deadline - monotonic_now
    raise Error, 'speech provider timed out' unless remaining.positive?

    remaining
  end

  def monotonic_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
