require 'rails_helper'
require 'openssl'
require 'socket'

RSpec.describe Telephony::Autodialer::ElevenLabsClient do
  around { |example| with_modified_env('AUTODIALER_ELEVENLABS_API_KEY' => 'synthetic') { example.run } }

  before { Telephony::Autodialer::Setting::VOICE_FORMAT }

  it 'keeps total synthesis timeout strictly below route timeout and ClipCache synthesis lock TTL' do
    route_timeout = Rack::Timeout::RouteServiceTimeout::AUTODIALER_CLIP_REFRESH_SERVICE_TIMEOUT
    lock_ttl = Telephony::Autodialer::ClipCache::SYNTHESIS_LOCK_TTL

    expect(described_class::TOTAL_TIMEOUT_SECONDS).to be <= 25.0
    expect(described_class::TOTAL_TIMEOUT_SECONDS).to be < route_timeout
    expect(route_timeout).to be < lock_ttl
  end

  it 'aborts a slow chunked response before the total synthesis deadline expires' do
    stub_const("#{described_class}::READ_TIMEOUT_SECONDS", 3.0)
    stub_const("#{described_class}::TOTAL_TIMEOUT_SECONDS", 0.9)

    with_chunked_tls_server(chunks: 12, delay: 0.14) do |port, requests|
      redirect_elevenlabs_to_local_tls(port)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect do
        described_class.new.synthesize(text: 'Тест.', voice_id: 'VoiceRU', language: 'ru')
      end.to raise_error(described_class::Error, /timed out/)

      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      expect(elapsed).to be >= 0.75
      expect(elapsed).to be < 1.8
      expect(requests.value).to eq(1)
    end
  end

  it 'tightens socket read_timeout to the remaining total deadline when a later chunk stalls' do
    stub_const("#{described_class}::READ_TIMEOUT_SECONDS", 4.0)
    stub_const("#{described_class}::TOTAL_TIMEOUT_SECONDS", 0.9)

    with_chunked_tls_server(chunks: 2, delay: 0.25, stall_after_first: 2.5) do |port, requests|
      redirect_elevenlabs_to_local_tls(port)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect do
        described_class.new.synthesize(text: 'Тест.', voice_id: 'VoiceRU', language: 'ru')
      end.to raise_error(described_class::Error, /timed out/)

      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      expect(elapsed).to be >= 0.75
      expect(elapsed).to be < 1.8
      expect(requests.value).to eq(1)
    end
  end

  it 'aborts slow chunked trailers at the total synthesis deadline without retrying' do
    stub_const("#{described_class}::READ_TIMEOUT_SECONDS", 3.0)
    stub_const("#{described_class}::TOTAL_TIMEOUT_SECONDS", 1.2)

    with_chunked_tls_server(chunks: 1, delay: 0.02, trailers: 20, trailer_delay: 0.15) do |port, requests|
      redirect_elevenlabs_to_local_tls(port)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect do
        described_class.new.synthesize(text: 'Тест.', voice_id: 'VoiceRU', language: 'ru')
      end.to raise_error(described_class::Error, /timed out/)

      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      expect(elapsed).to be >= 1.0
      expect(elapsed).to be < 2.2
      expect(requests.value).to eq(1)
    end
  end

  it 'aborts slow response headers at the total synthesis deadline without retrying' do
    stub_const("#{described_class}::READ_TIMEOUT_SECONDS", 3.0)
    stub_const("#{described_class}::TOTAL_TIMEOUT_SECONDS", 1.2)

    with_chunked_tls_server(chunks: 1, delay: 0.02, slow_headers: 20, header_delay: 0.15) do |port, requests|
      redirect_elevenlabs_to_local_tls(port)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect do
        described_class.new.synthesize(text: 'Тест.', voice_id: 'VoiceRU', language: 'ru')
      end.to raise_error(described_class::Error, /timed out/)

      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      expect(elapsed).to be >= 1.0
      expect(elapsed).to be < 2.2
      expect(requests.value).to eq(1)
    end
  end

  it 'aborts a stalled TLS handshake at the total synthesis deadline without retrying' do
    stub_const("#{described_class}::OPEN_TIMEOUT_SECONDS", 2.0)
    stub_const("#{described_class}::TOTAL_TIMEOUT_SECONDS", 0.5)

    with_stalled_tls_handshake_server do |port, connections|
      redirect_elevenlabs_to_local_tls(port)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect do
        described_class.new.synthesize(text: 'Тест.', voice_id: 'VoiceRU', language: 'ru')
      end.to raise_error(described_class::Error, /timed out/)

      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      expect(elapsed).to be >= 0.4
      expect(elapsed).to be < 1.2
      expect(connections.value).to eq(1)
    end
  end

  it 'returns concatenated PCM when a chunked response finishes within the total deadline' do
    stub_const("#{described_class}::READ_TIMEOUT_SECONDS", 1.5)
    stub_const("#{described_class}::TOTAL_TIMEOUT_SECONDS", 2.0)
    chunk_bytes = [0, 1000, 0, -1000].pack('s<*') * 100

    with_chunked_tls_server(chunks: 3, delay: 0.05, payload: chunk_bytes) do |port, requests|
      redirect_elevenlabs_to_local_tls(port)
      pcm = described_class.new.synthesize(text: 'Тест.', voice_id: 'VoiceRU', language: 'ru')
      expect(pcm).to eq(chunk_bytes * 3)
      expect(requests.value).to eq(1)
    end
  end

  def redirect_elevenlabs_to_local_tls(port)
    allow(Net::HTTP).to receive(:new).and_wrap_original do |original, host, target_port, *rest|
      http = host == 'api.elevenlabs.io' ? original.call('127.0.0.1', port, *rest) : original.call(host, target_port, *rest)
      http.verify_mode = OpenSSL::SSL::VERIFY_NONE if host == 'api.elevenlabs.io'
      http
    end
  end

  def with_stalled_tls_handshake_server
    WebMock.disable!
    tcp = TCPServer.new('127.0.0.1', 0)
    connections = Concurrent::AtomicFixnum.new(0)
    held = []
    ready = Queue.new
    server_thread = Thread.new { accept_stalled_connections(tcp, connections, held, ready) }
    Timeout.timeout(5) { ready.pop }
    yield tcp.addr[1], connections
  ensure
    tcp&.close
    held&.each { |conn| conn.close unless conn.closed? }
    server_thread&.join(5)
    WebMock.enable!
  end

  def accept_stalled_connections(tcp, connections, held, ready)
    ready << true
    loop do
      client = tcp.accept
      connections.increment
      held << client
    end
  rescue IOError, Errno::EBADF
    nil
  end

  def with_chunked_tls_server(**options)
    WebMock.disable!
    tcp = TCPServer.new('127.0.0.1', 0)
    ssl_server = OpenSSL::SSL::SSLServer.new(tcp, self_signed_ssl_context)
    requests = Concurrent::AtomicFixnum.new(0)
    stop = false
    ready = Queue.new
    server_thread = Thread.new do
      ready << true
      serve_chunked_connections(ssl_server, requests, options) { stop }
    end
    Timeout.timeout(5) { ready.pop }
    yield tcp.addr[1], requests
  ensure
    stop = true
    ssl_server&.close
    server_thread&.join(5)
    WebMock.enable!
  end

  def serve_chunked_connections(ssl_server, requests, options)
    until yield
      client = ssl_server.accept
      Thread.new(client) do |conn|
        write_chunked_response(conn, requests, options)
      ensure
        conn.close unless conn.closed?
      end
    end
  rescue IOError, Errno::EBADF, OpenSSL::SSL::SSLError
    nil
  end

  def write_chunked_response(conn, requests, options)
    read_http_request(conn)
    requests.increment
    write_response_headers(conn, options)
    write_pcm_chunks(conn, options)
    write_chunked_trailers(conn, options)
  rescue IOError, Errno::EPIPE, Errno::ECONNRESET, OpenSSL::SSL::SSLError
    nil
  end

  def write_response_headers(conn, options)
    conn.write("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n")
    conn.flush
    options.fetch(:slow_headers, 0).times do |index|
      sleep(options.fetch(:header_delay, 0.15))
      conn.write("X-Slow-Header-#{index}: keepalive\r\n")
      conn.flush
    end
    conn.write("\r\n")
    conn.flush
  end

  def write_pcm_chunks(conn, options)
    payload = options.fetch(:payload, [0, 1000].pack('s<*') * 200)
    delay = options.fetch(:delay)
    stall_after_first = options[:stall_after_first]
    options.fetch(:chunks).times do |index|
      sleep(index.positive? && stall_after_first ? stall_after_first : delay)
      conn.write("#{payload.bytesize.to_s(16)}\r\n#{payload}\r\n")
      conn.flush
    end
  end

  def write_chunked_trailers(conn, options)
    conn.write("0\r\n")
    conn.flush
    options.fetch(:trailers, 0).times do |index|
      sleep(options.fetch(:trailer_delay, 0.15))
      conn.write("X-Slow-Trailer-#{index}: keepalive\r\n")
      conn.flush
    end
    conn.write("\r\n")
    conn.flush
  end

  def read_http_request(conn)
    content_length = 0
    while (line = conn.gets)
      break if line == "\r\n"

      content_length = Regexp.last_match(1).to_i if line =~ /\AContent-Length:\s*(\d+)/i
    end
    conn.read(content_length) if content_length.positive?
  end

  def self_signed_ssl_context
    key = OpenSSL::PKey::RSA.new(2048)
    OpenSSL::SSL::SSLContext.new.tap do |ctx|
      ctx.cert = build_self_signed_cert(key)
      ctx.key = key
    end
  end

  def build_self_signed_cert(key)
    now = Time.now.utc
    OpenSSL::X509::Certificate.new.tap do |cert|
      cert.version = 2
      cert.serial = 1
      cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=127.0.0.1')
      cert.public_key = key.public_key
      cert.not_before = now - 60
      cert.not_after = now + 3600
      cert.sign(key, OpenSSL::Digest.new('SHA256'))
    end
  end
end
