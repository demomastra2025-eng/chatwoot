require 'rails_helper'
require 'openssl'
require 'socket'

RSpec.describe 'Autodialer clip refresh Rack::Timeout budget', type: :request do
  self.use_transactional_tests = false

  let(:default_timeout) { 15 }
  let(:route_timeout) { Rack::Timeout::RouteServiceTimeout::AUTODIALER_CLIP_REFRESH_SERVICE_TIMEOUT }

  it 'applies the 35s service timeout only to autodialer clip refresh POST routes and keeps 15s elsewhere' do
    observed = {}
    app = lambda do |env|
      observed[env['PATH_INFO']] = env['rack-timeout.info'].timeout
      [200, {}, ['ok']]
    end
    middleware = with_modified_env('RACK_TIMEOUT_SERVICE_TIMEOUT' => nil) { Rack::Timeout.new(app) }

    %w[ru kk].each do |language|
      middleware.call('REQUEST_METHOD' => 'POST', 'PATH_INFO' => "/api/v1/accounts/42/telephony/autodialer/clips/#{language}/refresh")
    end
    middleware.call('REQUEST_METHOD' => 'POST', 'PATH_INFO' => '/api/v1/accounts/42/telephony/autodialer/clips/ru/refresh.json')
    middleware.call('REQUEST_METHOD' => 'GET', 'PATH_INFO' => '/api/v1/accounts/42/telephony/autodialer')
    middleware.call('REQUEST_METHOD' => 'GET', 'PATH_INFO' => '/api/v1/accounts/42/telephony/autodialer/clips/ru')
    middleware.call('REQUEST_METHOD' => 'POST', 'PATH_INFO' => '/api/v1/accounts/42/telephony/autodialer/clips/en/refresh')
    middleware.call('REQUEST_METHOD' => 'GET', 'PATH_INFO' => '/api/v1/accounts/42/conversations')

    expect(observed).to eq(
      '/api/v1/accounts/42/telephony/autodialer/clips/ru/refresh' => route_timeout,
      '/api/v1/accounts/42/telephony/autodialer/clips/kk/refresh' => route_timeout,
      '/api/v1/accounts/42/telephony/autodialer/clips/ru/refresh.json' => route_timeout,
      '/api/v1/accounts/42/telephony/autodialer' => default_timeout,
      '/api/v1/accounts/42/telephony/autodialer/clips/ru' => default_timeout,
      '/api/v1/accounts/42/telephony/autodialer/clips/en/refresh' => default_timeout,
      '/api/v1/accounts/42/conversations' => default_timeout
    )
  end

  it 'preserves disabled and higher global timeouts and enforces default timeout on non-refresh routes' do
    observed_timeout = nil
    app = lambda do |env|
      observed_timeout = env['rack-timeout.info'].timeout
      [200, {}, ['ok']]
    end
    refresh_env = { 'REQUEST_METHOD' => 'POST', 'PATH_INFO' => '/api/v1/accounts/42/telephony/autodialer/clips/ru/refresh' }

    Rack::Timeout.new(app, service_timeout: 0).call(refresh_env.dup)
    expect(observed_timeout).to be_nil

    Rack::Timeout.new(app, service_timeout: 60).call(refresh_env.dup)
    expect(observed_timeout).to eq(60)

    Rack::Timeout.new(app, service_timeout: default_timeout).call(
      refresh_env.merge('HTTP_X_REQUEST_START' => format('t=%.3f', Time.now.to_f - 0.05))
    )
    expect(observed_timeout).to be > 34.0

    slow_app = lambda do |_env|
      sleep(0.5)
      [200, {}, ['ok']]
    end
    expect do
      Rack::Timeout.new(slow_app, service_timeout: 0.15).call('REQUEST_METHOD' => 'GET', 'PATH_INFO' => '/api/v1/accounts/42/conversations')
    end.to raise_error(Rack::Timeout::RequestTimeoutError)
  end

  it 'completes a 17.5s owner synthesis with HTTP 200 while a concurrent waiter returns 503 under 15s Rack::Timeout' do
    with_shared_alfred_pool do
      account, headers, setting = create_autodialer_refresh_context
      pcm = [0, 1000, 0, -1000].pack('s<*') * 4000
      request_received = Queue.new

      with_modified_env('AUTODIALER_ELEVENLABS_API_KEY' => 'synthetic', 'RACK_TIMEOUT_SERVICE_TIMEOUT' => nil) do
        with_rack_timeout_observer do |timed_out_events|
          with_chunked_tls_server(pcm: pcm, chunks: 7, delay: 2.5, on_request: -> { request_received << true }) do |port, requests|
            redirect_elevenlabs_to_local_tls(port)
            timed_app = Rack::Timeout.new(Rails.application)
            owner_thread = post_refresh_in_thread(timed_app, account.id, headers)
            Timeout.timeout(10) { request_received.pop }

            waiter = post_refresh_sync(timed_app, account.id, headers)
            owner = Timeout.timeout(30) { owner_thread.value }

            expect(owner).to include(status: 200)
            expect(owner[:elapsed]).to be >= 17.0
            expect(waiter).to include(status: 503, retry_after: Telephony::Autodialer::ClipCache::SYNTHESIS_RETRY_AFTER_SECONDS.to_s)
            expect(waiter[:body]).to include('code' => 'SYNTHESIS_IN_PROGRESS')
            expect(requests.value).to eq(1)
            expect(timed_out_events.value).to eq(0)
            verify_saved_clip_and_unlocked(setting, headers)
          end
        end
      end
    end
  end

  it 'returns typed 503 SYNTHESIS_UNAVAILABLE instead of 500 Rack::Timeout when slow trailers hit the client deadline past 15s' do
    stub_const('Telephony::Autodialer::ElevenLabsClient::TOTAL_TIMEOUT_SECONDS', 16.0)

    with_shared_alfred_pool do
      account, headers, setting = create_autodialer_refresh_context
      pcm = [0, 1000, 0, -1000].pack('s<*') * 200

      with_modified_env('AUTODIALER_ELEVENLABS_API_KEY' => 'synthetic', 'RACK_TIMEOUT_SERVICE_TIMEOUT' => nil) do
        with_rack_timeout_observer do |timed_out_events|
          with_chunked_tls_server(pcm: pcm, chunks: 1, delay: 0.05, trailers: 10, trailer_delay: 4.0) do |port, requests|
            redirect_elevenlabs_to_local_tls(port)
            timed_app = Rack::Timeout.new(Rails.application)
            result = post_refresh_sync(timed_app, account.id, headers)

            expect(result[:status]).to eq(503)
            expect(result[:body]).to include('code' => 'SYNTHESIS_UNAVAILABLE', 'error' => 'speech provider timed out')
            expect(result[:elapsed]).to be >= 15.5
            expect(result[:elapsed]).to be < 20.0
            expect(timed_out_events.value).to eq(0)
            expect(requests.value).to eq(1)
            verify_no_saved_clip_and_unlocked(setting)
          end
        end
      end
    end
  end

  def create_autodialer_refresh_context
    account = create(:account)
    account.enable_features!('channel_voice')
    administrator = create(:user, account: account, role: :administrator)
    headers = administrator.create_new_auth_token
    setting = create(:telephony_autodialer_setting, account: account, voice_id_ru: 'VoiceRU', script_template_ru: 'Тест.')
    [account, headers, setting]
  end

  def verify_saved_clip_and_unlocked(setting, headers)
    cache = Telephony::Autodialer::ClipCache.new(setting, 'ru')
    clip = cache.cached
    expect(clip).to be_ready
    expect(Redis::Alfred.get(cache.send(:synthesis_lock_key))).to be_nil
    verify_clip_preview(setting.account_id, clip, headers)
  end

  def verify_clip_preview(account_id, clip, headers)
    get "/api/v1/accounts/#{account_id}/telephony/autodialer/clips/ru", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.body.b).to eq(clip.wav_bytes.b)
    expect(response.body.b.bytesize).to eq(16_044)
  end

  def verify_no_saved_clip_and_unlocked(setting)
    cache = Telephony::Autodialer::ClipCache.new(setting, 'ru')
    expect(cache.cached).not_to be_ready
    expect(Redis::Alfred.get(cache.send(:synthesis_lock_key))).to be_nil
  end

  def post_refresh_in_thread(app, account_id, headers)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        post_refresh_sync(app, account_id, headers)
      end
    end
  end

  def post_refresh_sync(app, account_id, headers)
    session = ActionDispatch::Integration::Session.new(app)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    session.post("/api/v1/accounts/#{account_id}/telephony/autodialer/clips/ru/refresh", headers: headers, as: :json)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    {
      status: session.response.status,
      retry_after: session.response.headers['Retry-After'],
      body: session.response.parsed_body,
      elapsed: elapsed
    }
  end

  def with_rack_timeout_observer
    timed_out_events = Concurrent::AtomicFixnum.new(0)
    observer_id = :"autodialer_rack_timeout_spec_#{SecureRandom.hex(6)}"
    Rack::Timeout.register_state_change_observer(observer_id) do |env|
      timed_out_events.increment if env[Rack::Timeout::ENV_INFO_KEY]&.state == :timed_out
    end
    yield timed_out_events
  ensure
    Rack::Timeout.unregister_state_change_observer(observer_id) if observer_id
  end

  def with_shared_alfred_pool
    original_pool = $alfred # rubocop:disable Style/GlobalVars
    shared_redis = MockRedis.new
    $alfred = ConnectionPool.new(size: 4, timeout: 5) do # rubocop:disable Style/GlobalVars
      Redis::Namespace.new('alfred', redis: shared_redis, warning: true)
    end
    yield
  ensure
    $alfred = original_pool # rubocop:disable Style/GlobalVars
  end

  def redirect_elevenlabs_to_local_tls(port)
    allow(Net::HTTP).to receive(:new).and_wrap_original do |original, host, target_port, *rest|
      http = host == 'api.elevenlabs.io' ? original.call('127.0.0.1', port, *rest) : original.call(host, target_port, *rest)
      http.verify_mode = OpenSSL::SSL::VERIFY_NONE if host == 'api.elevenlabs.io'
      http
    end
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
    options[:on_request]&.call
    conn.write("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
    conn.flush
    write_pcm_chunks(conn, options)
    write_chunked_trailers(conn, options)
  rescue IOError, Errno::EPIPE, Errno::ECONNRESET, OpenSSL::SSL::SSLError
    nil
  end

  def write_pcm_chunks(conn, options)
    slices = split_even_chunks(options.fetch(:pcm), options.fetch(:chunks))
    slices.each do |slice|
      sleep(options.fetch(:delay))
      conn.write("#{slice.bytesize.to_s(16)}\r\n#{slice}\r\n")
      conn.flush
    end
  end

  def split_even_chunks(pcm, count)
    base = (pcm.bytesize / count) & ~1
    Array.new(count) do |index|
      offset = index * base
      length = index == count - 1 ? pcm.bytesize - offset : base
      pcm.byteslice(offset, length)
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
