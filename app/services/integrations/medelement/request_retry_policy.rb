class Integrations::Medelement::RequestRetryPolicy
  Attempt = Struct.new(:response, :error, keyword_init: true)
  CallState = Struct.new(:operation, :write, :retry_429, :lane, :limit, :wait_budget, :deadline, keyword_init: true)
  NEAR_DEADLINE_KEY = :medelement_sync_near_deadline
  READ_RETRY_LIMIT = 7
  SYNC_NEAR_MAX_RETRIES = 1
  SYNC_NEAR_MAX_WAIT_SECONDS = 19.0
  SYNC_NEAR_MIN_ATTEMPT_SECONDS = 1.0
  BASE_RETRY_DELAY_SECONDS = 5
  MAX_RETRY_DELAY_SECONDS = 5.minutes.to_i
  MAX_ROLLOVER_WAIT_MS = 60_000
  COMMAND_PROFILE = { read_retry_limit: 2, base_delay_seconds: 1, max_delay_seconds: 5 }.freeze
  LOOKUP_PROFILE = { read_retry_limit: 1, base_delay_seconds: 0.25, max_delay_seconds: 0.5 }.freeze

  def self.with_near_deadline(deadline = nil, seconds: SYNC_NEAR_MAX_WAIT_SECONDS)
    previous = Thread.current[NEAR_DEADLINE_KEY]
    Thread.current[NEAR_DEADLINE_KEY] = deadline || Integrations::Medelement::RequestDeadline.new(seconds: seconds)
    yield
  ensure
    Thread.current[NEAR_DEADLINE_KEY] = previous
  end

  def self.current_near_deadline = Thread.current[NEAR_DEADLINE_KEY]

  # rubocop:disable Metrics/ParameterLists
  def initialize(rate_limiter:, transport_errors:, sleeper:, randomizer:, clock: nil, read_retry_limit: READ_RETRY_LIMIT,
                 base_delay_seconds: BASE_RETRY_DELAY_SECONDS, max_delay_seconds: MAX_RETRY_DELAY_SECONDS,
                 deadline: nil, slot_wait_ms: nil, observer: nil)
    @rate_limiter = rate_limiter
    @transport_errors = transport_errors
    @sleeper = sleeper
    @randomizer = randomizer
    @clock = clock || -> { Time.current }
    @read_retry_limit = read_retry_limit
    @base_delay_seconds = base_delay_seconds
    @max_delay_seconds = max_delay_seconds
    @deadline = deadline
    @slot_wait_ms = slot_wait_ms
    @observer = observer
  end
  # rubocop:enable Metrics/ParameterLists

  attr_reader :active_deadline

  def call(operation:, write: false, retry_429: true, lane: nil, &)
    state = build_state(operation, write, retry_429, lane)
    previous = @active_deadline
    @active_deadline = state.deadline
    retry_index = 0
    loop do
      state.deadline&.check!
      result = resolve_attempt(attempt_with_busy_wait(state, &), state, retry_index)
      return result if result

      retry_index += 1
    end
  ensure
    @active_deadline = previous
  end

  private

  attr_reader :base_delay_seconds, :clock, :max_delay_seconds, :randomizer, :rate_limiter, :read_retry_limit, :sleeper, :transport_errors

  def build_state(operation, write, retry_429, lane)
    near = lane.to_s == 'sync_near'
    deadline = effective_call_deadline(near && retry_429, shared_bounded: lane.to_s == 'sync_far' || operation.to_s == 'specialists')
    CallState.new(operation: operation, write: write, retry_429: retry_429, lane: lane,
                  limit: near ? [read_retry_limit, SYNC_NEAR_MAX_RETRIES].min : read_retry_limit,
                  wait_budget: (near && retry_429 ? { remaining: deadline.remaining } : nil), deadline: deadline)
  end

  def effective_call_deadline(bounded_near, shared_bounded: false)
    return @deadline unless bounded_near || shared_bounded

    chosen = [@deadline, self.class.current_near_deadline].compact.min_by(&:remaining)
    return chosen if !bounded_near || (chosen && chosen.remaining <= SYNC_NEAR_MAX_WAIT_SECONDS)

    Integrations::Medelement::RequestDeadline.new(seconds: SYNC_NEAR_MAX_WAIT_SECONDS)
  end

  def within_wait_budget?(state, delay)
    return delay + SYNC_NEAR_MIN_ATTEMPT_SECONDS <= [state.wait_budget[:remaining], state.deadline&.remaining].compact.min if state.wait_budget

    state.deadline.nil? || delay < state.deadline.remaining
  end

  def consume_wait_budget!(state, delay) = state.wait_budget && (state.wait_budget[:remaining] -= delay)
  def interactive_or_write?(state) = state.write || @deadline.present? || state.lane.to_s == 'live'
  def rollover_wait_allowed?(error, busy_retries) = !error.paused? && busy_retries.zero? && error.retry_after_ms.to_f <= MAX_ROLLOVER_WAIT_MS
  def elapsed_ms(started) = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
  def retryable_response?(response, write) = !write && (response.code.to_i == 408 || response.code.to_i == 429 || response.code.to_i >= 500)
  def effective_slot_wait_ms(state) = state.deadline ? [@slot_wait_ms, (state.deadline.remaining * 1000).floor].compact.min : @slot_wait_ms

  def final_response?(res, state, idx) = !retryable_response?(res, state.write) || (!state.retry_429 && res.code.to_i == 429) || idx >= state.limit

  def attempt_with_busy_wait(state, &)
    busy_retries = 0
    loop do
      return perform_attempt(state, &)
    rescue Integrations::Medelement::RequestRateLimiter::BusyError => e
      delay = busy_slot_delay(e, state.lane)
      raise unless wait_for_busy_slot?(e, state, busy_retries, delay)

      busy_retries += 1
      consume_wait_budget!(state, delay)
      wait_for_busy_slot(state, delay, busy_retries)
      state.deadline&.check!
    end
  end

  def resolve_attempt(attempt, state, retry_index)
    return resolve_error_attempt(attempt.error, state, retry_index) if attempt.error
    return attempt.response if final_response?(attempt.response, state, retry_index)

    delay = retry_delay(retry_index, attempt.response)
    return attempt.response unless within_wait_budget?(state, delay)

    wait_before_retry(state, retry_index, delay, response: attempt.response)
  end

  def resolve_error_attempt(error, state, retry_index)
    delay = retry_delay(retry_index, nil)
    raise error if state.write || retry_index >= state.limit || !within_wait_budget?(state, delay)

    wait_before_retry(state, retry_index, delay, error: error)
  end

  def wait_for_busy_slot?(error, state, busy_retries, delay)
    return false if interactive_or_write?(state) || error.retry_after_ms.to_f > max_delay_seconds.to_f * 1000
    return false if !state.retry_429 && !rollover_wait_allowed?(error, busy_retries)

    busy_retries < state.limit && within_wait_budget?(state, delay)
  end

  def busy_slot_delay(error, lane)
    base_wait = [error.retry_after_ms.to_f / 1000.0, 0.05].max
    jitter = error.paused? && lane.to_s != 'sync_near' ? randomizer.call(2.0, 12.0) : randomizer.call(0.05, 0.5)
    [base_wait + jitter, max_delay_seconds.to_f].min
  end

  def wait_for_busy_slot(state, delay, busy_retries)
    msg = "waiting_for_budget operation=#{state.operation} attempt=#{busy_retries}/#{state.limit} wait_seconds=#{format('%.3f', delay)}"
    Rails.logger.info("[MEDELEMENT::REQUEST] #{msg}")
    Integrations::Medelement::DbConnection.release_idle!
    sleeper.call(delay)
  end

  def perform_attempt(state, &)
    state.deadline&.check!
    rate_limiter.wait!(**{ operation: state.operation, write: state.write, max_wait_ms: effective_slot_wait_ms(state), lane: state.lane }.compact)
    state.deadline&.check!
    Integrations::Medelement::DbConnection.release_idle! unless @deadline
    Attempt.new(response: execute_and_observe(state, &))
  rescue *transport_errors => e
    Attempt.new(error: e)
  end

  def execute_and_observe(state, &)
    effective_lane = state.lane || :other_jobs
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    observe_response(with_deadline_timeout(state, &), state, effective_lane, started)
  rescue *transport_errors => e
    @observer&.record(operation: state.operation, lane: effective_lane, error: e, duration_ms: elapsed_ms(started))
    raise
  end

  def observe_response(response, state, effective_lane, started)
    @observer&.record(operation: state.operation, lane: effective_lane, response: response, duration_ms: elapsed_ms(started))
    record_rate_limit_status(response)
    @deadline&.check! unless state.write
    response
  end

  def record_rate_limit_status(response)
    status = response.code.to_i
    return rate_limiter.record_success! if ((200..299).cover?(status) || status == 404) && rate_limiter.respond_to?(:record_success!)
    return unless status == 429 && rate_limiter.respond_to?(:record_429!)

    pause_ms = rate_limiter.record_429!(retry_after_seconds: retry_after_seconds(response, maximum: 3600))
    @observer&.record_pause(pause_ms)
  end

  def with_deadline_timeout(state, &)
    return yield if state.write || state.deadline.nil?

    state.deadline.check!
    Timeout.timeout(state.deadline.remaining) { |_sec| yield }
  end

  def wait_before_retry(state, retry_index, delay, response: nil, error: nil)
    consume_wait_budget!(state, delay)
    state.deadline&.check!
    delay = [delay, state.deadline.remaining].min if state.deadline
    reason = response ? "status=#{response.code.to_i}" : "transport=#{error.class.name}"
    msg = "retrying operation=#{state.operation} #{reason} attempt=#{retry_index + 1}/#{state.limit} wait_seconds=#{format('%.3f', delay)}"
    Rails.logger.warn("[MEDELEMENT::REQUEST] #{msg}")
    Integrations::Medelement::DbConnection.release_idle! unless @deadline
    sleeper.call(delay)
    nil
  end

  def retry_delay(retry_index, response)
    maximum = [base_delay_seconds * (2**retry_index), max_delay_seconds].min.to_f
    retry_after_seconds(response) || randomizer.call(maximum / 2.0, maximum)
  end

  def retry_after_seconds(response, maximum: max_delay_seconds)
    raw_value = response && (response.respond_to?(:headers) ? response.headers['retry-after'] : response['Retry-After'])
    return if raw_value.blank?

    (Float(raw_value, exception: false) || (Time.httpdate(raw_value.to_s) - clock.call)).clamp(0, maximum).to_f
  rescue ArgumentError
    nil
  end
end
