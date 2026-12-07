class Integrations::Medelement::RequestRetryPolicy
  Attempt = Struct.new(:response, :error, keyword_init: true)
  CallState = Struct.new(:operation, :write, :retry_429, :lane, :limit, :wait_budget, :deadline, keyword_init: true)
  READ_RETRY_LIMIT = 7
  SYNC_NEAR_MAX_RETRIES = 1
  SYNC_NEAR_MAX_WAIT_SECONDS = 20.0
  SYNC_NEAR_MIN_ATTEMPT_SECONDS = 1.0
  BASE_RETRY_DELAY_SECONDS = 5
  MAX_RETRY_DELAY_SECONDS = 5.minutes.to_i
  MAX_ROLLOVER_WAIT_MS = 60_000
  # A command (a write and the reads right before it) has someone waiting for the answer, so a failing read is retried
  # only twice and quickly. Background reads and syncs keep the patient default above.
  COMMAND_PROFILE = { read_retry_limit: 2, base_delay_seconds: 1, max_delay_seconds: 5 }.freeze
  LOOKUP_PROFILE = { read_retry_limit: 1, base_delay_seconds: 0.25, max_delay_seconds: 0.5 }.freeze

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
    with_active_deadline(state.deadline) do
      retry_index = 0
      loop do
        @deadline&.check!
        result = resolve_attempt(attempt_with_busy_wait(state, &), state, retry_index)
        return result if result

        retry_index += 1
      end
    end
  end

  private

  attr_reader :base_delay_seconds, :clock, :max_delay_seconds, :randomizer, :rate_limiter, :read_retry_limit, :sleeper, :transport_errors

  def with_active_deadline(deadline)
    previous = @active_deadline
    @active_deadline = deadline
    yield
  ensure
    @active_deadline = previous
  end

  def build_state(operation, write, retry_429, lane)
    near = lane.to_s == 'sync_near'
    bounded_near = near && retry_429
    CallState.new(
      operation: operation, write: write, retry_429: retry_429, lane: lane,
      limit: near ? [read_retry_limit, SYNC_NEAR_MAX_RETRIES].min : read_retry_limit,
      wait_budget: bounded_near ? { remaining: SYNC_NEAR_MAX_WAIT_SECONDS } : nil,
      deadline: effective_call_deadline(bounded_near)
    )
  end

  def effective_call_deadline(bounded_near)
    return @deadline unless bounded_near
    return Integrations::Medelement::RequestDeadline.new(seconds: SYNC_NEAR_MAX_WAIT_SECONDS) unless @deadline

    @deadline.remaining <= SYNC_NEAR_MAX_WAIT_SECONDS ? @deadline : Integrations::Medelement::RequestDeadline.new(seconds: SYNC_NEAR_MAX_WAIT_SECONDS)
  end

  def within_wait_budget?(state, delay)
    if state.wait_budget
      remaining = [state.wait_budget[:remaining], state.deadline&.remaining].compact.min
      return delay + SYNC_NEAR_MIN_ATTEMPT_SECONDS <= remaining
    end
    return true unless state.deadline

    delay < state.deadline.remaining
  end

  def consume_wait_budget!(state, delay) = state.wait_budget && (state.wait_budget[:remaining] -= delay)
  def interactive_or_write?(state) = state.write || @deadline.present? || %w[live live_refresh].include?(state.lane.to_s)
  def rollover_wait_allowed?(error, busy_retries) = !error.paused? && busy_retries.zero? && error.retry_after_ms.to_f <= MAX_ROLLOVER_WAIT_MS
  def elapsed_ms(started) = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
  def retryable_response?(response, write) = !write && (response.code.to_i == 408 || response.code.to_i == 429 || response.code.to_i >= 500)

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
      @deadline&.check!
    end
  end

  def resolve_attempt(attempt, state, retry_index)
    return resolve_error_attempt(attempt.error, state, retry_index) if attempt.error
    return attempt.response if final_response?(attempt.response, state, retry_index)

    delay = retry_delay(retry_index, attempt.response)
    return attempt.response unless within_wait_budget?(state, delay)

    consume_wait_budget!(state, delay)
    wait_before_retry(state, retry_index, delay, response: attempt.response)
    nil
  end

  def resolve_error_attempt(error, state, retry_index)
    raise error if state.write || retry_index >= state.limit

    delay = retry_delay(retry_index, nil)
    raise error unless within_wait_budget?(state, delay)

    consume_wait_budget!(state, delay)
    wait_before_retry(state, retry_index, delay, error: error)
    nil
  end

  def final_response?(response, state, retry_index)
    return true unless retryable_response?(response, state.write)
    return true if !state.retry_429 && response.code.to_i == 429

    retry_index >= state.limit
  end

  def wait_for_busy_slot?(error, state, busy_retries, delay)
    return false if interactive_or_write?(state) || error.retry_after_ms.to_f > max_delay_seconds.to_f * 1000
    return false if !state.retry_429 && !rollover_wait_allowed?(error, busy_retries)

    busy_retries < state.limit && within_wait_budget?(state, delay)
  end

  def busy_slot_delay(error, lane)
    base_wait = [error.retry_after_ms.to_f / 1000.0, 0.05].max
    jitter = error.paused? && lane.to_s != 'sync_near' ? randomizer.call(1.0, 3.0) : randomizer.call(0.05, 0.5)
    [base_wait + jitter, max_delay_seconds.to_f].min
  end

  def wait_for_busy_slot(state, delay, busy_retries)
    Rails.logger.info(
      "[MEDELEMENT::REQUEST] waiting_for_budget operation=#{state.operation} " \
      "attempt=#{busy_retries}/#{state.limit} wait_seconds=#{format('%.3f', delay)}"
    )
    release_idle_db_connection
    sleeper.call(delay)
  end

  def release_idle_db_connection
    return unless defined?(ActiveRecord::Base) && ActiveRecord::Base.connection_pool.active_connection?
    return unless ActiveRecord::Base.connection.open_transactions.zero?

    ActiveRecord::Base.connection_pool.release_connection
  rescue StandardError
    nil
  end

  # Every attempt, including a retry, takes its own slot for this request type before it goes out.
  def perform_attempt(state, &)
    wait_for_slot(state)
    @deadline&.check!
    Attempt.new(response: execute_and_observe(state, &))
  rescue *transport_errors => e
    Attempt.new(error: e)
  end

  def wait_for_slot(state)
    state.deadline&.check! if @deadline || state.wait_budget
    rate_limiter.wait!(**{ operation: state.operation, write: state.write, max_wait_ms: effective_slot_wait_ms(state), lane: state.lane }.compact)
  end

  def effective_slot_wait_ms(state)
    return @slot_wait_ms unless state.deadline

    [@slot_wait_ms, (state.deadline.remaining * 1000).floor].compact.min
  end

  def execute_and_observe(state, &)
    effective_lane = state.lane || :other_jobs
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    response = with_deadline_timeout(state, &)
    finalize_response(response, state, effective_lane, started)
  rescue *transport_errors => e
    @observer&.record(operation: state.operation, lane: effective_lane, error: e, duration_ms: elapsed_ms(started))
    raise
  end

  def finalize_response(response, state, effective_lane, started)
    @observer&.record(operation: state.operation, lane: effective_lane, response: response, duration_ms: elapsed_ms(started))
    record_rate_limit_pause(response) if response.code.to_i == 429
    @deadline&.check! unless state.write
    response
  end

  def with_deadline_timeout(state)
    return yield if state.write || state.deadline.nil?

    state.deadline.check!
    Timeout.timeout(state.deadline.remaining) { |_sec| yield }
  end

  def record_rate_limit_pause(response)
    return unless rate_limiter.respond_to?(:record_429!)

    @observer&.record_pause(rate_limiter.record_429!(retry_after_seconds: retry_after_seconds(response, maximum: 3600)))
  end

  def wait_before_retry(state, retry_index, delay, response: nil, error: nil)
    @deadline&.check!
    delay = [delay, @deadline.remaining].min if @deadline
    reason = response ? "status=#{response.code.to_i}" : "transport=#{error.class.name}"
    Rails.logger.warn(
      "[MEDELEMENT::REQUEST] retrying operation=#{state.operation} #{reason} " \
      "attempt=#{retry_index + 1}/#{state.limit} wait_seconds=#{format('%.3f', delay)}"
    )
    release_idle_db_connection unless @deadline
    sleeper.call(delay)
  end

  def retry_delay(retry_index, response)
    retry_after_seconds(response) || randomizer.call(([base_delay_seconds * (2**retry_index), max_delay_seconds].min / 2.0),
                                                     [base_delay_seconds * (2**retry_index), max_delay_seconds].min.to_f)
  end

  def retry_after_seconds(response, maximum: max_delay_seconds)
    raw_value = response && (response.respond_to?(:headers) ? response.headers['retry-after'] : response['Retry-After'])
    return if raw_value.blank?

    delay = Float(raw_value, exception: false) || (Time.httpdate(raw_value.to_s) - clock.call)
    delay.clamp(0, maximum).to_f
  rescue ArgumentError
    nil
  end
end
