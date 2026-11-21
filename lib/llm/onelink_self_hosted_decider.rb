# frozen_string_literal: true

require 'base64'
require 'json'
require 'net/http'
require 'openssl'
require 'uri'
require_relative 'egress_guard'

module Llm::OnelinkSelfHostedDecider
  MODEL_ID = 'onelink/flash-v1.3'
  DEFAULT_MAX_TIMEOUT_SECONDS = 5.5
  EXPLICIT_MAX_TIMEOUT_SECONDS = 8.0
  LANGUAGE_DETECTION_TIMEOUT_SECONDS = 1.35
  SELF_HOSTED_PATH = %r{(?:/alpha/decisions|/v1/(?:raw_predict|decide)|:(?:rawPredict|predict))\z}

  class << self
    def self_hosted?(model)
      model.to_s == MODEL_ID
    end

    def self_hosted_path?(base_path)
      base_path.match?(SELF_HOSTED_PATH)
    end

    def chain_attempt_timeout(base_timeout)
      base = base_timeout.to_f
      return 3.0 if base <= 1.5
      return 5.0 if base <= 2.5

      base
    end

    def resolve_options(options)
      return options unless self_hosted?(options[:model])

      url = setting('ONELINK_DECIDER_ENDPOINT_URL', 'CAPTAIN_ONELINK_DECIDER_URL')
      raise Llm::OpenRouterDecisionClient::Error, 'OneLink self-hosted decision endpoint is not configured.' if url.blank?

      options.merge(api_base: url, api_key: bearer_token(url), provider: nil, timeout: bounded_timeout(options[:timeout]))
    end

    private

    def bounded_timeout(explicit)
      env_cap = ENV['ONELINK_DECIDER_TIMEOUT_SECONDS'].presence&.to_f
      return [explicit.to_f, env_cap || EXPLICIT_MAX_TIMEOUT_SECONDS].min if explicit

      env_cap || DEFAULT_MAX_TIMEOUT_SECONDS
    end

    def setting(env_key, config_key)
      ENV[env_key].to_s.strip.presence || Llm::Config.send(:installation_config_value, config_key).to_s.strip.presence
    rescue StandardError
      ENV[env_key].to_s.strip.presence
    end

    def bearer_token(url)
      static = setting('ONELINK_DECIDER_API_KEY', 'CAPTAIN_ONELINK_DECIDER_API_KEY')
      return static if static.present?

      sa_raw = setting('ONELINK_DECIDER_SA_JSON', 'CAPTAIN_ONELINK_DECIDER_SA_JSON')
      sa_raw.present? ? cached_gcp_token(sa_raw, cloud_run_origin(url)) : 'onelink-local'
    end

    def cloud_run_origin(url)
      uri = URI(url.to_s)
      uri.hostname.to_s.end_with?('.run.app') ? "#{uri.scheme}://#{uri.host}" : nil
    end

    def cached_gcp_token(sa_raw, target_audience)
      @token_mutex ||= Mutex.new
      @token_mutex.synchronize do
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        cache_id = [sa_raw, target_audience].hash
        return @cached_token if @cached_token && @cached_key == cache_id && @cached_exp.to_f > now + 180

        store_token!(cache_id, exchange_gcp_token(JSON.parse(sa_raw), target_audience), now)
      end
    rescue KeyError, JSON::ParserError, OpenSSL::PKey::PKeyError, URI::InvalidURIError
      raise Llm::OpenRouterDecisionClient::Error, 'OneLink self-hosted credentials invalid.'
    end

    def store_token!(key_hash, token, now)
      @cached_key = key_hash
      @cached_token = token
      @cached_exp = now + 3300
      token
    end

    def exchange_gcp_token(creds, target_audience)
      Llm::EgressGuard.check!
      jwt = build_jwt(creds, target_audience)
      code, body = post_form(URI(creds.fetch('token_uri')),
                             grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer', assertion: jwt)
      raise Llm::OpenRouterDecisionClient::Error, 'OneLink self-hosted token exchange failed.' unless code.between?(200, 299)

      parsed = JSON.parse(body)
      tok = target_audience ? parsed['id_token'] : parsed['access_token']
      tok.to_s.presence || raise(Llm::OpenRouterDecisionClient::Error, 'OneLink token missing.')
    end

    def post_form(uri, params)
      Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: 3, read_timeout: 3) do |http|
        req = Net::HTTP::Post.new(uri, 'Content-Type' => 'application/x-www-form-urlencoded')
        req.body = URI.encode_www_form(params)
        res = http.request(req)
        [res.code.to_i, res.body.to_s]
      end
    end

    def build_jwt(creds, target_audience)
      iat = Time.now.to_i
      claims = base_claims(creds, iat, target_audience)
      head = Base64.urlsafe_encode64({ alg: 'RS256', typ: 'JWT' }.to_json, padding: false)
      body = Base64.urlsafe_encode64(claims.to_json, padding: false)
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
