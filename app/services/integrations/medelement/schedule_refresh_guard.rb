class Integrations::Medelement::ScheduleRefreshGuard
  LIVE_REFRESH_COOLDOWN_SECONDS = 2.minutes.to_i
  LIVE_REFRESH_LOCK_TTL_SECONDS = 15
  LIVE_REFRESH_POLL_SECONDS = 0.05
  NEAR_RETRY_DEDUPE_TTL_SECONDS = 7.minutes.to_i
  NEAR_RETRY_CHAIN_TTL_SECONDS = 1.hour.to_i
  NEAR_RETRY_MAX_CHAIN = 3
  UNLOCK_SCRIPT = <<~LUA.freeze
    if redis.call('GET', KEYS[1]) == ARGV[1] then
      return redis.call('DEL', KEYS[1])
    end
    return 0
  LUA
  RESERVE_NEAR_RETRY_SCRIPT = <<~LUA.freeze
    local chain = tonumber(redis.call('GET', KEYS[2]) or 0)
    if chain >= tonumber(ARGV[3]) then return 0 end
    if not redis.call('SET', KEYS[1], '1', 'NX', 'EX', tonumber(ARGV[1])) then return 0 end
    redis.call('INCR', KEYS[2])
    redis.call('EXPIRE', KEYS[2], tonumber(ARGV[2]))
    return 1
  LUA

  def initialize(pool: nil)
    @pool = pool || $alfred # rubocop:disable Style/GlobalVars
  end

  def cooldown_key(hook_id, resource_id)
    "medelement:schedule_live_refresh:#{hook_id}:#{resource_id}"
  end

  def lock_key(hook_id, resource_id, _dates = nil)
    "medelement:schedule_live_refresh:inflight:#{hook_id}:#{resource_id}"
  end

  def near_retry_dedupe_key(hook_id)
    "medelement:schedule_near_retry:scheduled:#{hook_id}"
  end

  def near_retry_chain_key(hook_id)
    "medelement:schedule_near_retry:chain:#{hook_id}"
  end

  def cooling_down?(hook:, resource:)
    with_redis(false) { |redis| redis.get(cooldown_key(hook.id, resource.id)).present? }
  end

  def mark_cooldown!(hook:, resource:)
    with_redis(nil) { |redis| redis.set(cooldown_key(hook.id, resource.id), '1', ex: LIVE_REFRESH_COOLDOWN_SECONDS) }
  end

  def with_live_refresh_lock(hook:, resource:, dates: nil)
    key = lock_key(hook.id, resource.id, dates)
    token = acquire_lock(key)
    return :locked if token == :locked

    begin
      yield
    ensure
      release_lock(key, token) if token.is_a?(String)
    end
  end

  def wait_for_live_refresh_release(hook:, resource:, deadline:, poll_interval: LIVE_REFRESH_POLL_SECONDS)
    return false unless deadline

    key = lock_key(hook.id, resource.id)
    loop do
      return true if with_redis(nil) { |redis| redis.get(key) }.blank?

      remaining = deadline.remaining
      return false if remaining <= 0

      Kernel.sleep([poll_interval, remaining].min)
    end
  end

  def reserve_near_retry!(hook:, dedupe_ttl: NEAR_RETRY_DEDUPE_TTL_SECONDS)
    dedupe_key = near_retry_dedupe_key(hook.id)
    chain_key = near_retry_chain_key(hook.id)
    with_redis(false) do |redis|
      if mock_redis?(redis)
        reserve_near_retry_with_mock(redis, dedupe_key, chain_key, dedupe_ttl)
      else
        eval_script(
          redis, RESERVE_NEAR_RETRY_SCRIPT,
          keys: [dedupe_key, chain_key],
          argv: [dedupe_ttl, NEAR_RETRY_CHAIN_TTL_SECONDS, NEAR_RETRY_MAX_CHAIN]
        ).to_i == 1
      end
    end
  end

  def rollback_near_retry!(hook:)
    dedupe_key = near_retry_dedupe_key(hook.id)
    chain_key = near_retry_chain_key(hook.id)
    with_redis(nil) do |redis|
      redis.del(dedupe_key)
      redis.decr(chain_key) if redis.get(chain_key).to_i.positive?
    end
  end

  def clear_near_retry_dedupe!(hook:)
    with_redis(nil) { |redis| redis.del(near_retry_dedupe_key(hook.id)) }
  end

  def reset_near_retry_chain!(hook:)
    with_redis(nil) { |redis| redis.del(near_retry_chain_key(hook.id)) }
  end

  private

  attr_reader :pool

  def acquire_lock(key)
    token = SecureRandom.hex(16)
    acquired = with_redis(:degraded) { |redis| redis.set(key, token, nx: true, ex: LIVE_REFRESH_LOCK_TTL_SECONDS) }
    return nil if acquired == :degraded

    acquired ? token : :locked
  end

  def release_lock(key, token)
    with_redis(nil) do |redis|
      if mock_redis?(redis)
        redis.del(key) if redis.get(key) == token
      else
        eval_script(redis, UNLOCK_SCRIPT, keys: [key], argv: [token])
      end
    end
  end

  def reserve_near_retry_with_mock(redis, dedupe_key, chain_key, dedupe_ttl = NEAR_RETRY_DEDUPE_TTL_SECONDS)
    return false if redis.get(chain_key).to_i >= NEAR_RETRY_MAX_CHAIN
    return false unless redis.set(dedupe_key, '1', nx: true, ex: dedupe_ttl)

    redis.incr(chain_key)
    redis.expire(chain_key, NEAR_RETRY_CHAIN_TTL_SECONDS)
    true
  end

  def with_redis(fallback, &)
    return fallback unless pool

    pool.with(&)
  rescue Redis::BaseConnectionError, ConnectionPool::TimeoutError => e
    Rails.logger.warn("[MEDELEMENT::SCHEDULE_REFRESH_GUARD] Redis unavailable: #{e.class.name}")
    fallback
  end

  def eval_script(connection, script, keys:, argv:)
    return connection.call_with_namespace(:eval, script, keys: keys, argv: argv) if connection.respond_to?(:call_with_namespace)

    connection.eval(script, keys: keys, argv: argv)
  end

  def mock_redis?(connection)
    return false unless defined?(::MockRedis)

    connection.instance_of?(::MockRedis) || (connection.respond_to?(:redis) && connection.redis.instance_of?(::MockRedis))
  end
end
