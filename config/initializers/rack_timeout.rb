require 'uri'
require 'rack-timeout'

module Rack::Timeout::RouteServiceTimeout
  AUTODIALER_CLIP_REFRESH_CONTROLLER = 'api/v1/accounts/telephony/autodialer'.freeze
  AUTODIALER_CLIP_REFRESH_ACTION = 'refresh'.freeze
  AUTODIALER_CLIP_REFRESH_LANGUAGES = %w[ru kk].freeze
  AUTODIALER_CLIP_REFRESH_SERVICE_TIMEOUT = 35
  FALLBACK_AUTODIALER_CLIP_REFRESH_PATH = %r{
    \A/api/v1/accounts/[^/.?\s]+/telephony/autodialer/clips/([^/.?\s]+)/refresh(?:\.[^/.?\s]+)?\z
  }x

  def call(env)
    target_timeout = route_service_timeout(env)
    return super unless target_timeout

    route_timeout_middleware(target_timeout).call(env)
  end

  private

  def route_service_timeout(env)
    base_timeout = service_timeout
    return nil unless base_timeout
    return nil unless base_timeout < AUTODIALER_CLIP_REFRESH_SERVICE_TIMEOUT || !service_past_wait
    return nil unless autodialer_clip_refresh_request?(env)

    [base_timeout, AUTODIALER_CLIP_REFRESH_SERVICE_TIMEOUT].max
  end

  def autodialer_clip_refresh_request?(env)
    return false unless env['REQUEST_METHOD'] == 'POST'

    path = env['PATH_INFO'].to_s
    return false if path.empty? || path.include?('://') || path.include?('?')

    routes = rails_routes
    return recognize_autodialer_clip_refresh_route?(routes, path) if routes

    fallback_autodialer_clip_refresh_path?(path)
  end

  def rails_routes
    return nil unless defined?(Rails) && Rails.respond_to?(:application)

    application = Rails.application
    return nil unless application.respond_to?(:routes)

    routes = application.routes
    routes.respond_to?(:recognize_path) ? routes : nil
  end

  def recognize_autodialer_clip_refresh_route?(routes, path)
    recognized = routes.recognize_path(path, method: 'POST')
    recognized.is_a?(Hash) &&
      recognized[:controller] == AUTODIALER_CLIP_REFRESH_CONTROLLER &&
      recognized[:action] == AUTODIALER_CLIP_REFRESH_ACTION &&
      AUTODIALER_CLIP_REFRESH_LANGUAGES.include?(recognized[:language].to_s)
  rescue *route_recognition_errors
    false
  end

  def route_recognition_errors
    errors = [URI::InvalidURIError, ArgumentError]
    errors << ActionController::RoutingError if defined?(ActionController::RoutingError)
    errors
  end

  def fallback_autodialer_clip_refresh_path?(path)
    normalized = path.squeeze('/').sub(%r{/+\z}, '')
    return false if normalized.match?(/%(?![0-9A-Fa-f]{2})/)

    match = FALLBACK_AUTODIALER_CLIP_REFRESH_PATH.match(normalized)
    return false unless match

    AUTODIALER_CLIP_REFRESH_LANGUAGES.include?(URI.decode_uri_component(match[1]))
  rescue ArgumentError
    false
  end

  def route_timeout_middleware(target_timeout)
    self.class.new(
      @app,
      service_timeout: target_timeout,
      wait_timeout: wait_timeout,
      wait_overtime: wait_overtime,
      service_past_wait: true,
      term_on_timeout: term_on_timeout
    )
  end
end

Rack::Timeout.prepend(Rack::Timeout::RouteServiceTimeout) unless Rack::Timeout <= Rack::Timeout::RouteServiceTimeout

# Reduce noise by filtering state=ready and state=completed which are logged at INFO level
Rails.application.config.after_initialize do
  Rack::Timeout::Logger.level = Logger::ERROR
end
