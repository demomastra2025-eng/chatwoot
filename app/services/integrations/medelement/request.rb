class Integrations::Medelement::Request
  EMPTY_RECEPTIONS_MESSAGE = 'Приемы не найдены'.freeze
  REQUEST_TIMEOUT = 20
  TRANSPORT_ERRORS = [
    SocketError,
    Timeout::Error,
    EOFError,
    Errno::ECONNRESET,
    Errno::ECONNREFUSED,
    OpenSSL::SSL::SSLError,
    Integrations::Medelement::RequestRateLimiter::UnavailableError
  ].freeze

  def initialize(
    configuration:,
    sleeper: ->(seconds) { Kernel.sleep(seconds) },
    randomizer: ->(minimum, maximum) { Kernel.rand(minimum..maximum) },
    rate_limiter: nil,
    clock: nil,
    retry_profile: nil,
    deadline: nil,
    lane: nil
  )
    @configuration = configuration
    @retry_profile = retry_profile
    @deadline = deadline
    @lane = lane || (%w[command lookup].include?(retry_profile.to_s) ? :live : :other_jobs)
    limiter = rate_limiter || Integrations::Medelement::RequestRateLimiter.new(
      integrator_key: configuration.integrator_key,
      account_login: configuration.company_login,
      interval_ms: configuration.throttle_ms,
      global_interval_ms: configuration.global_throttle_ms,
      sleeper: sleeper,
      budget_per_minute: configuration.request_budget_per_minute,
      live_reserve_per_minute: configuration.live_reserve_per_minute
    )
    @retry_policy = Integrations::Medelement::RequestRetryPolicy.new(
      rate_limiter: limiter,
      transport_errors: TRANSPORT_ERRORS,
      sleeper: sleeper,
      randomizer: randomizer,
      clock: clock,
      deadline: deadline,
      slot_wait_ms: (1000 if retry_profile.to_s == 'lookup'),
      observer: Integrations::Medelement::RequestTelemetry.new(configuration: configuration),
      **retry_options_for(retry_profile)
    )
  end

  # Public transport boundary mirrors the provider request options.
  # rubocop:disable Metrics/CyclomaticComplexity, Metrics/ParameterLists
  def call(method, path, operation:, query: nil, body: nil, write: false, empty_not_found: false, retry_429: true, lane: nil)
    url = "#{Integrations::Medelement::Client::BASE_URL}#{path}"
    url = "#{url}?#{query}" if query.is_a?(String)
    retry_options = { operation: operation, write: write, lane: lane || @lane }
    retry_options[:retry_429] = false unless retry_429
    response = retry_policy.call(**retry_options) do
      HTTParty.public_send(method, url, request_options(query.is_a?(String) ? nil : query, body))
    end
    parsed_response = response.parsed_response
    return [] if empty_not_found && response.code.to_i == 404 && parsed_response == []
    return validate_provider_scope!(parsed_response) if response.success?

    raise_api_error(operation, response.code.to_i, write: write, body: (response.body if write))
  rescue *TRANSPORT_ERRORS => e
    raise Integrations::Medelement::Client::ApiError.new(
      "Medelement #{operation} transport failed: #{e.class}",
      ambiguous: write
    )
  rescue Integrations::Medelement::RequestRateLimiter::BusyError => e
    raise rate_limited_error(e)
  end

  # rubocop:enable Metrics/CyclomaticComplexity, Metrics/ParameterLists

  # rubocop:disable Metrics/AbcSize
  def indexed_get(path, query:, operation:, empty_not_found: false)
    uri = URI("#{Integrations::Medelement::Client::BASE_URL}#{path}")
    uri.query = query
    request = Net::HTTP::Get.new(uri)
    request.basic_auth(configuration.company_login, configuration.password)
    headers(false).each { |key, value| request[key] = value }
    response = retry_policy.call(operation: operation, lane: @lane) do
      perform_indexed_get(uri, request)
    end
    parsed_response = parse_body(response.body)
    return [] if empty_not_found && response.code.to_i == 404 && parsed_response == []
    return validate_provider_scope!(parsed_response) if response.is_a?(Net::HTTPSuccess)

    raise_api_error(operation, response.code.to_i)
  rescue *TRANSPORT_ERRORS => e
    raise Integrations::Medelement::Client::ApiError, "Medelement #{operation} transport failed: #{e.class}"
  rescue Integrations::Medelement::RequestRateLimiter::BusyError => e
    raise rate_limited_error(e)
  end

  # rubocop:enable Metrics/AbcSize

  def receptions(company_cabinet_code:, specialist_code:, begin_datetime:, end_datetime:, skip: 0)
    response = retry_policy.call(operation: 'receptions', lane: @lane) do
      HTTParty.post(
        "#{Integrations::Medelement::Client::BASE_URL}/v1/timetable/get_receptions",
        request_options(nil, receptions_body(company_cabinet_code, specialist_code, begin_datetime, end_datetime, skip))
      )
    end
    parsed_response = response.parsed_response
    return [] if empty_receptions_response?(response, parsed_response)
    return scoped_receptions(parsed_response) if response.success?

    raise_api_error('receptions', response.code.to_i)
  rescue *TRANSPORT_ERRORS => e
    raise Integrations::Medelement::Client::ApiError, "Medelement receptions transport failed: #{e.class}"
  rescue Integrations::Medelement::RequestRateLimiter::BusyError => e
    raise rate_limited_error(e)
  end

  private

  attr_reader :configuration, :retry_policy

  # A latency-sensitive caller (a command with someone waiting) retries a failing read only briefly.
  def retry_options_for(profile)
    return Integrations::Medelement::RequestRetryPolicy::COMMAND_PROFILE if profile.to_s == 'command'
    return Integrations::Medelement::RequestRetryPolicy::LOOKUP_PROFILE if profile.to_s == 'lookup'

    {}
  end

  def perform_indexed_get(uri, request)
    timeout = interactive_timeout
    Net::HTTP.start(
      uri.host,
      uri.port,
      use_ssl: true,
      open_timeout: timeout,
      read_timeout: timeout,
      write_timeout: timeout,
      max_retries: active_deadline ? 0 : 1
    ) { |http| http.request(request) }
  end

  def receptions_body(company_cabinet_code, specialist_code, begin_datetime, end_datetime, skip)
    {
      companyCabinetCode: company_cabinet_code,
      specialistCode: specialist_code,
      beginDatetime: begin_datetime,
      endDatetime: end_datetime,
      skip: skip
    }
  end

  def request_options(query, body)
    timeout = interactive_timeout
    options = {
      basic_auth: {
        username: configuration.company_login,
        password: configuration.password
      },
      headers: headers(body.present?),
      timeout: timeout,
      open_timeout: timeout,
      read_timeout: timeout,
      write_timeout: timeout
    }
    options[:query] = query if query.present?
    options[:body] = body if body.present?
    options
  end

  def interactive_timeout
    return lookup_timeout if @retry_profile.to_s == 'lookup'

    active = active_deadline
    return REQUEST_TIMEOUT unless active

    active.check!
    [active.remaining, REQUEST_TIMEOUT].min
  end

  def lookup_timeout
    active = active_deadline
    active&.check!
    [active&.remaining || 2.0, 2.0].min
  end

  def active_deadline
    @deadline || retry_policy.active_deadline
  end

  def validate_provider_scope!(payload)
    Integrations::Medelement::ProviderScope.validate!(
      payload,
      organization_id: configuration.organization_id
    )
  end

  def scoped_receptions(payload)
    validated = validate_provider_scope!(payload)
    return Array(validated['receptions']) if validated.is_a?(Hash)

    Array(validated)
  end

  def validate_configuration!
    validate_provider_scope!({})
  end

  def headers(form_encoded)
    validate_configuration!
    values = {
      'Accept' => 'application/json',
      'X-Integrator-Key' => configuration.integrator_key
    }
    values['Content-Type'] = 'application/x-www-form-urlencoded' if form_encoded
    values
  end

  def rate_limited_error(error)
    Integrations::Medelement::Client::RateLimitedError.new(
      "Medelement #{error.operation} request slot is busy", operation: error.operation, retry_after_ms: error.retry_after_ms, write: error.write?
    )
  end

  def raise_api_error(operation, status, write: false, body: nil)
    raise Integrations::Medelement::Client::ApiError.new(
      "Medelement #{operation} request failed",
      status: status,
      ambiguous: write && (status == 408 || status == 429 || status >= 500),
      provider_message: (Integrations::Medelement::ErrorSanitizer.sanitize(body.to_s.squish) if body.present?)
    )
  end

  def empty_receptions_response?(response, parsed_response)
    return false unless response.code.to_i == 404

    messages = [
      response.body.to_s,
      parsed_response.is_a?(Hash) ? parsed_response['message'] : nil,
      parsed_response
    ]
    messages.any? { |message| message.to_s.include?(EMPTY_RECEPTIONS_MESSAGE) }
  end

  def parse_body(body)
    JSON.parse(body)
  rescue JSON::ParserError
    body
  end
end
