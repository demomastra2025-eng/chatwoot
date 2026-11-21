# frozen_string_literal: true

require 'base64'
require 'json'
require 'net/http'
require 'openssl'
require 'timeout'
require 'uri'
require_relative 'egress_guard'

class Llm::OnelinkSelfHostedDecider
  MODEL_ID = 'onelink/flash-v1.3'
  DEFAULT_MAX_TIMEOUT_SECONDS = 5.5
  EXPLICIT_MAX_TIMEOUT_SECONDS = 8.0
  LANGUAGE_CALLER_TIMEOUT_SECONDS = 2.0
  LANGUAGE_DETECTION_TIMEOUT_SECONDS = 1.05
  CALLER_BUDGET_FACTOR = 0.92
  PRIMARY_BUDGET_SHARE = 0.55
  MIN_ATTEMPT_SECONDS = 0.2
  MIN_TRANSPORT_SECONDS = 0.02
  MAX_TOKEN_RESPONSE_BYTES = 65_536
  SELF_HOSTED_PATH = %r{(?:/alpha/decisions|/v1/(?:raw_predict|decide)|:(?:rawPredict|predict))\z}

  ChainBudget = Struct.new(:deadline, :total) do
    def remaining = deadline - Llm::OnelinkSelfHostedDecider.monotonic_now
    def exhausted? = remaining < MIN_ATTEMPT_SECONDS

    def next_timeout(model, models_left)
      rem = remaining
      raise Llm::OpenRouterDecisionClient::Error, 'OpenRouter decision transport unavailable.' if rem < MIN_ATTEMPT_SECONDS
      return rem.round(4) if models_left <= 1
      if Llm::OnelinkSelfHostedDecider.self_hosted?(model)
        return [DEFAULT_MAX_TIMEOUT_SECONDS, total * PRIMARY_BUDGET_SHARE, rem - MIN_ATTEMPT_SECONDS].min.round(4)
      end

      (rem >= 1.2 ? [EXPLICIT_MAX_TIMEOUT_SECONDS, rem * 0.62].min : rem).round(4)
    end
  end

  class << self
    def self_hosted?(model) = model.to_s == MODEL_ID
    def self_hosted_path?(base_path) = base_path.match?(SELF_HOSTED_PATH)
    def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def chain_attempt_timeout(base_timeout)
      base = base_timeout.to_f
      return 3.0 if base <= 1.5

      base <= 2.5 ? 5.0 : base
    end

    def run_attempts(request, models)
      budget = runtime_chain_budget(request, models)
      models.each_with_index do |attempt_model, idx|
        bound = budget&.next_timeout(attempt_model, models.size - idx)
        return yield(attempt_model, (idx + 1 if models.size > 1), models.size, bound)
      rescue Llm::OpenRouterDecisionClient::Error => e
        raise if idx == models.size - 1 || budget&.exhausted?

        Rails.logger.warn("[LLM][Decisions] fallback feature=#{request.feature_key} model=#{attempt_model} error_class=#{e.class.name}")
      end
    end

    def runtime_chain_budget(request, models)
      return nil unless request.options[:decision_timeout_seconds].nil? && models.size > 1 && self_hosted?(models.first)

      ceiling = request.profile.timeout_seconds.to_f
      ceiling = [ceiling, LANGUAGE_CALLER_TIMEOUT_SECONDS].min if request.feature_key == 'language_detection'
      total = ceiling * CALLER_BUDGET_FACTOR
      ChainBudget.new(monotonic_now + total, total)
    end

    def resolve_options(options)
      return options unless self_hosted?(options[:model])

      validate_timeout!(options[:timeout])
      url = setting('ONELINK_DECIDER_ENDPOINT_URL', 'CAPTAIN_ONELINK_DECIDER_URL')
      raise Llm::OpenRouterDecisionClient::Error, 'OneLink self-hosted decision endpoint is not configured.' if url.blank?

      deadline = monotonic_now + bounded_timeout(options[:timeout])
      key = bearer_token(url, deadline)
      rem = deadline - monotonic_now
      raise Llm::OpenRouterDecisionClient::Error, 'OneLink self-hosted decision timeout.' if rem < MIN_TRANSPORT_SECONDS

      options.merge(api_base: url, api_key: key, provider: nil, timeout: rem.round(4))
    end

    private

    def validate_timeout!(timeout)
      return if timeout.nil?
      return if timeout.is_a?(Numeric) && timeout.finite? && timeout.positive? &&
                timeout <= Llm::OpenRouterDecisionClient::REQUEST_TIMEOUT_SECONDS

      raise ArgumentError, 'Invalid decision timeout.'
    end

    def bounded_timeout(explicit)
      env_cap = ENV['ONELINK_DECIDER_TIMEOUT_SECONDS'].presence&.to_f
      explicit ? [explicit.to_f, env_cap || EXPLICIT_MAX_TIMEOUT_SECONDS].min : (env_cap || DEFAULT_MAX_TIMEOUT_SECONDS)
    end

    def setting(env_key, config_key)
      ENV[env_key].to_s.strip.presence || Llm::Config.send(:installation_config_value, config_key).to_s.strip.presence
    rescue StandardError
      ENV[env_key].to_s.strip.presence
    end

    def bearer_token(url, deadline)
      static = setting('ONELINK_DECIDER_API_KEY', 'CAPTAIN_ONELINK_DECIDER_API_KEY')
      return static if static.present?

      sa_raw = setting('ONELINK_DECIDER_SA_JSON', 'CAPTAIN_ONELINK_DECIDER_SA_JSON')
      sa_raw.present? ? cached_gcp_token(sa_raw, cloud_run_origin(url), deadline) : 'onelink-local'
    end

    def cloud_run_origin(url)
      uri = URI(url.to_s)
      uri.hostname.to_s.end_with?('.run.app') ? "#{uri.scheme}://#{uri.host}" : nil
    end

    def cached_gcp_token(sa_raw, target_audience, deadline)
      @token_mutex ||= Mutex.new
      rem = deadline - monotonic_now
      raise Llm::OpenRouterDecisionClient::Error, 'OneLink self-hosted token timeout.' if rem <= 0

      Timeout.timeout(rem) { @token_mutex.synchronize { fetch_or_refresh_token(sa_raw, target_audience, deadline) } }
    rescue Timeout::Error, OpenSSL::SSL::SSLError, EOFError, SocketError, SystemCallError, Net::HTTPBadResponse
      raise Llm::OpenRouterDecisionClient::Error, 'OneLink self-hosted token unavailable.'
    rescue KeyError, JSON::ParserError, OpenSSL::PKey::PKeyError, URI::InvalidURIError
      raise Llm::OpenRouterDecisionClient::Error, 'OneLink self-hosted credentials invalid.'
    end

    def fetch_or_refresh_token(sa_raw, target_audience, deadline)
      now = monotonic_now
      cache_id = [sa_raw, target_audience].hash
      return @cached_token if @cached_token && @cached_key == cache_id && @cached_exp.to_f > now + 180

      tok = exchange_gcp_token(JSON.parse(sa_raw), target_audience, deadline)
      Thread.handle_interrupt(Timeout::Error => :never) { store_token!(cache_id, tok, monotonic_now) }
    end

    def store_token!(key_hash, token, now)
      @cached_key = key_hash
      @cached_token = token
      @cached_exp = now + 3300
      token
    end

    def exchange_gcp_token(creds, target_audience, deadline)
      Llm::EgressGuard.check!
      rem = deadline - monotonic_now
      raise Llm::OpenRouterDecisionClient::Error, 'OneLink self-hosted token timeout.' if rem <= 0

      code, body = post_form(URI(creds.fetch('token_uri')),
                             { grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
                               assertion: build_jwt(creds, target_audience) }, rem)
      raise Llm::OpenRouterDecisionClient::Error, 'OneLink self-hosted token exchange failed.' unless code.between?(200, 299)

      extract_token!(body, target_audience)
    end

    def extract_token!(body, target_audience)
      parsed = JSON.parse(body)
      tok = target_audience ? parsed['id_token'] : parsed['access_token']
      tok.to_s.presence || raise(Llm::OpenRouterDecisionClient::Error, 'OneLink token missing.')
    end

    def post_form(uri, params, timeout = 3.0)
      bound = [3.0, timeout.to_f].min
      Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: bound, read_timeout: bound, write_timeout: bound) do |http|
        http.max_retries = 0
        req = Net::HTTP::Post.new(uri, 'Content-Type' => 'application/x-www-form-urlencoded')
        req.body = URI.encode_www_form(params)
        read_token_response(http, req)
      end
    end

    def read_token_response(http, req)
      http.request(req) do |res|
        body = +''
        res.read_body do |chunk|
          body << chunk
          raise Llm::OpenRouterDecisionClient::Error, 'OneLink token response too large.' if body.bytesize > MAX_TOKEN_RESPONSE_BYTES
        end
        return [res.code.to_i, body]
      end
    end

    def build_jwt(creds, target_audience)
      iat = Time.now.to_i
      head = Base64.urlsafe_encode64({ alg: 'RS256', typ: 'JWT' }.to_json, padding: false)
      body = Base64.urlsafe_encode64(base_claims(creds, iat, target_audience).to_json, padding: false)
      sig = OpenSSL::PKey::RSA.new(creds.fetch('private_key')).sign('SHA256', "#{head}.#{body}")
      "#{head}.#{body}.#{Base64.urlsafe_encode64(sig, padding: false)}"
    end

    def base_claims(creds, iat, target_audience)
      extra = target_audience ? { target_audience: target_audience } : { scope: 'https://www.googleapis.com/auth/cloud-platform' }
      { iss: creds.fetch('client_email'), sub: creds.fetch('client_email'), aud: creds.fetch('token_uri'),
        iat: iat, exp: iat + 3600 }.merge(extra)
    end
  end
end
