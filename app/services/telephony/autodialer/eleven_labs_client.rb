require 'net/http'

class Telephony::Autodialer::ElevenLabsClient
  MODEL = 'eleven_v3'.freeze
  FORMAT = 'pcm_16000'.freeze
  INPUT_RATE = 16_000
  MAX_BYTES = 45 * INPUT_RATE * 2

  class Error < StandardError; end

  def synthesize(text:, voice_id:, language:)
    api_key = ENV['AUTODIALER_ELEVENLABS_API_KEY'].presence
    raise Error, 'speech synthesis is not configured' unless api_key
    raise Error, 'invalid voice ID' unless voice_id.match?(Telephony::Autodialer::Setting::VOICE_FORMAT)

    uri = URI::HTTPS.build(host: 'api.elevenlabs.io', path: "/v1/text-to-speech/#{voice_id}", query: "output_format=#{FORMAT}")
    http = Net::HTTP.new(uri.host, uri.port, nil)
    http.use_ssl = true
    http.open_timeout = 2
    http.read_timeout = 8
    http.write_timeout = 3
    http.max_retries = 0

    request = Net::HTTP::Post.new(uri, { 'xi-api-key' => api_key, 'Content-Type' => 'application/json' })
    request.body = { model_id: MODEL, text: text, language_code: language }.to_json
    read_pcm(http, request)
  rescue Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout, SocketError, IOError, SystemCallError, OpenSSL::SSL::SSLError
    raise Error, 'speech provider is unavailable'
  end

  private

  def read_pcm(http, request)
    pcm = String.new(encoding: Encoding::BINARY)

    http.request(request) do |response|
      raise Error, "speech provider returned HTTP #{response.code}" unless response.code == '200'

      response.read_body do |chunk|
        raise Error, 'speech clip exceeds 45 seconds' if pcm.bytesize + chunk.bytesize > MAX_BYTES

        pcm << chunk
      end
    end

    raise Error, 'speech provider returned invalid PCM' if pcm.empty? || pcm.bytesize.odd?

    pcm
  end
end
