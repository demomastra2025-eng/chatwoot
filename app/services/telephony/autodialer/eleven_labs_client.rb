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

  module DeadlineIO
    attr_writer :elevenlabs_deadline

    def wait_readable(timeout = nil)
      remaining = @elevenlabs_deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return nil unless remaining.positive?

      super(timeout ? [timeout, remaining].min : remaining)
    end

    def wait_writable(timeout = nil)
      remaining = @elevenlabs_deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return nil unless remaining.positive?

      super(timeout ? [timeout, remaining].min : remaining)
    end
  end

  module DeadlineBufferedIO
    attr_writer :elevenlabs_deadline

    def read(*)
      raise Net::ReadTimeout, @io unless elevenlabs_remaining.positive?

      super
    end

    def readuntil(*)
      raise Net::ReadTimeout, @io unless elevenlabs_remaining.positive?

      super
    end

    private

    def rbuf_fill
      remaining = elevenlabs_remaining
      raise Net::ReadTimeout, @io unless remaining.positive?

      @read_timeout = [READ_TIMEOUT_SECONDS, remaining].min
      super
    end

    def write0(*)
      remaining = elevenlabs_remaining
      raise Net::WriteTimeout, @io unless remaining.positive?

      @write_timeout = [WRITE_TIMEOUT_SECONDS, remaining].min
      super
    end

    def elevenlabs_remaining
      @elevenlabs_deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end

  module DeadlineHTTP
    attr_writer :elevenlabs_deadline

    private

    def timeouted_connect(conn_addr, conn_port)
      remaining = elevenlabs_remaining
      raise Net::OpenTimeout unless remaining.positive?

      @open_timeout = [OPEN_TIMEOUT_SECONDS, remaining].min
      socket = super
      apply_deadline_io(socket)
      socket
    end

    def ssl_socket_connect(socket, timeout)
      remaining = elevenlabs_remaining
      raise Net::OpenTimeout unless remaining.positive?

      bounded_timeout = timeout ? [timeout, remaining].min : remaining
      super(socket, bounded_timeout)
    end

    def on_connect
      super
      return unless @socket

      @socket.extend(DeadlineBufferedIO)
      @socket.elevenlabs_deadline = @elevenlabs_deadline
      raw_io = @socket.io.respond_to?(:to_io) ? @socket.io.to_io : nil
      apply_deadline_io(raw_io) if raw_io
    end

    def apply_deadline_io(io)
      io.extend(DeadlineIO) unless io.is_a?(DeadlineIO)
      io.elevenlabs_deadline = @elevenlabs_deadline
    end

    def elevenlabs_remaining
      @elevenlabs_deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end

  private_constant :DeadlineIO, :DeadlineBufferedIO, :DeadlineHTTP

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
    http.extend(DeadlineHTTP)
    http.elevenlabs_deadline = deadline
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
