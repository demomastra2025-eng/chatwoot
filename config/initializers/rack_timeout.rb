require 'rack-timeout'

module Rack::Timeout::RouteServiceTimeout
  AUTODIALER_CLIP_REFRESH_PATH = %r{\A/api/v1/accounts/\d+/telephony/autodialer/clips/(?:ru|kk)/refresh(?:\.json|/)?\z}
  AUTODIALER_CLIP_REFRESH_SERVICE_TIMEOUT = 35

  def call(env)
    target_timeout = route_service_timeout(env)
    return super unless target_timeout

    route_timeout_middleware(target_timeout).call(env)
  end

  private

  def route_service_timeout(env)
    base_timeout = service_timeout
    return nil unless base_timeout
    return nil unless autodialer_clip_refresh_request?(env)
    return nil unless base_timeout < AUTODIALER_CLIP_REFRESH_SERVICE_TIMEOUT

    AUTODIALER_CLIP_REFRESH_SERVICE_TIMEOUT
  end

  def autodialer_clip_refresh_request?(env)
    env['REQUEST_METHOD'] == 'POST' && AUTODIALER_CLIP_REFRESH_PATH.match?(env['PATH_INFO'].to_s)
  end

  def route_timeout_middleware(target_timeout)
    self.class.new(
      @app,
      service_timeout: target_timeout,
      wait_timeout: wait_timeout ? [wait_timeout, target_timeout].max : wait_timeout,
      wait_overtime: wait_overtime,
      service_past_wait: service_past_wait,
      term_on_timeout: term_on_timeout
    )
  end
end

Rack::Timeout.prepend(Rack::Timeout::RouteServiceTimeout) unless Rack::Timeout <= Rack::Timeout::RouteServiceTimeout

# Reduce noise by filtering state=ready and state=completed which are logged at INFO level
Rails.application.config.after_initialize do
  Rack::Timeout::Logger.level = Logger::ERROR
end
