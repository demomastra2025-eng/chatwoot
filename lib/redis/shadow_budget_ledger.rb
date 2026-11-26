# frozen_string_literal: true

# Atomic Redis Hash ledger for shadow-training in-flight budget reservations and monotonic DB spend floor.
# Executes as a single Lua EVAL on real Redis (no expiring lock window) with a mutex-guarded MockRedis fallback for tests.
class Redis::ShadowBudgetLedger
  RESERVATION_FIELD_PREFIX = 'res:'
  FLOOR_FIELD = '__floor__'
  UNKNOWN_ACTUAL_MICROUSD = -1
  MOCK_LOCK = Mutex.new

  RESERVE_SCRIPT = <<~LUA
    local key, res_field = KEYS[1], ARGV[1]
    local cost, actual, limit = tonumber(ARGV[2]), tonumber(ARGV[3]), tonumber(ARGV[4])
    local now, expires_at, ttl, floor_field = tonumber(ARGV[5]), tonumber(ARGV[6]), tonumber(ARGV[7]), ARGV[8]
    local raw, reserved, active_count, floor_val = redis.call('HGETALL', key), 0, 0, 0
    for i = 1, #raw, 2 do
      local field, val = raw[i], raw[i + 1]
      local sep = string.find(val, ':', 1, true)
      local amount = sep and tonumber(string.sub(val, 1, sep - 1)) or 0
      local exp = sep and tonumber(string.sub(val, sep + 1)) or 0
      if exp <= now then
        redis.call('HDEL', key, field)
      elseif field == floor_field then
        floor_val = amount
      elseif field ~= res_field then
        reserved = reserved + amount
        active_count = active_count + 1
      end
    end
    local effective_actual = math.max(actual, floor_val)
    local committed = effective_actual + reserved
    if committed >= limit or (committed + cost) > limit then
      if effective_actual > 0 then
        redis.call('HSET', key, floor_field, tostring(effective_actual) .. ':' .. tostring(expires_at))
        if redis.call('TTL', key) < ttl then redis.call('EXPIRE', key, ttl) end
      elseif active_count == 0 then
        redis.call('DEL', key)
      end
      return 0
    end
    redis.call('HSET', key, res_field, tostring(cost) .. ':' .. tostring(expires_at))
    if effective_actual > 0 then
      redis.call('HSET', key, floor_field, tostring(effective_actual) .. ':' .. tostring(expires_at))
    end
    if redis.call('TTL', key) < ttl then redis.call('EXPIRE', key, ttl) end
    return 1
  LUA

  RELEASE_SCRIPT = <<~LUA
    local key, res_field = KEYS[1], ARGV[1]
    local actual, now = tonumber(ARGV[2]), tonumber(ARGV[3])
    local floor_expires_at, ttl, floor_field = tonumber(ARGV[4]), tonumber(ARGV[5]), ARGV[6]
    if actual < 0 then
      local existing = redis.call('HGET', key, res_field)
      local sep = existing and string.find(existing, ':', 1, true)
      local amount = sep and tonumber(string.sub(existing, 1, sep - 1)) or 0
      local exp = sep and tonumber(string.sub(existing, sep + 1)) or 0
      if amount > 0 and exp > now then
        redis.call('HSET', key, res_field, tostring(amount) .. ':' .. tostring(floor_expires_at))
        if redis.call('TTL', key) < ttl then redis.call('EXPIRE', key, ttl) end
      end
      return 0
    end
    redis.call('HDEL', key, res_field)
    local raw, active_count, floor_val = redis.call('HGETALL', key), 0, 0
    for i = 1, #raw, 2 do
      local field, val = raw[i], raw[i + 1]
      local sep = string.find(val, ':', 1, true)
      local amount = sep and tonumber(string.sub(val, 1, sep - 1)) or 0
      local exp = sep and tonumber(string.sub(val, sep + 1)) or 0
      if exp <= now then
        redis.call('HDEL', key, field)
      elseif field == floor_field then
        floor_val = amount
      else
        active_count = active_count + 1
      end
    end
    local new_floor = math.max(floor_val, actual)
    if new_floor > 0 then
      redis.call('HSET', key, floor_field, tostring(new_floor) .. ':' .. tostring(floor_expires_at))
      if redis.call('TTL', key) < ttl then redis.call('EXPIRE', key, ttl) end
    elseif active_count == 0 then
      redis.call('DEL', key)
    end
    return 1
  LUA

  class << self
    def reserve(connection_pool, key, params)
      now_i = params.fetch(:now_i).to_i
      ttl = params.fetch(:ttl).to_i
      argv = [reservation_field(params.fetch(:reservation_id)), params.fetch(:cost_microusd).to_i,
              params.fetch(:actual_microusd).to_i, params.fetch(:limit_microusd).to_i, now_i, now_i + ttl, ttl, FLOOR_FIELD]
      execute_script(connection_pool, key, RESERVE_SCRIPT, argv, :reserve_mock) == 1
    end

    def release(connection_pool, key, params)
      now_i = params.fetch(:now_i).to_i
      ttl = params.fetch(:ttl).to_i
      actual_i = params[:actual_microusd].nil? ? UNKNOWN_ACTUAL_MICROUSD : params[:actual_microusd].to_i
      argv = [reservation_field(params.fetch(:reservation_id)), actual_i, now_i, now_i + ttl, ttl, FLOOR_FIELD]
      execute_script(connection_pool, key, RELEASE_SCRIPT, argv, :release_mock) == 1
    end

    def parse_entry(raw_value) = raw_value.to_s.split(':', 2).then { |a, e| [a.to_i, e.to_i] }

    private

    def execute_script(connection_pool, key, script, argv, mock_method)
      connection_pool.with do |conn|
        next send(mock_method, conn, key, argv) if mock_redis?(conn)

        eval_lua(conn, script, keys: [key], argv: argv)
      end.to_i
    end

    def reservation_field(reservation_id) = "#{RESERVATION_FIELD_PREFIX}#{reservation_id}"

    def reserve_mock(connection, key, argv)
      res_field, cost, actual, limit, now_i, expires_at, ttl, floor_field = argv
      MOCK_LOCK.synchronize do
        state = inspect_mock_hash(connection, key, now_i: now_i, skip_field: res_field, floor_field: floor_field)
        effective_actual = [actual, state[:floor]].max
        opts = { expires_at: expires_at, ttl: ttl }
        if exceeded?(effective_actual + state[:reserved], cost, limit)
          persist_mock_floor(connection, key, effective_actual, state[:active], opts)
          next 0
        end

        write_mock_reservation(connection, key, res_field, "#{cost}:#{expires_at}", opts.merge(floor: effective_actual))
        1
      end
    end

    def release_mock(connection, key, argv)
      res_field, actual, now_i, expires_at, ttl, floor_field = argv
      opts = { now_i: now_i, expires_at: expires_at, ttl: ttl }
      MOCK_LOCK.synchronize do
        return retain_mock_reservation(connection, key, res_field, opts) if actual.negative?

        connection.hdel(key, res_field)
        state = inspect_mock_hash(connection, key, now_i: now_i, skip_field: nil, floor_field: floor_field)
        persist_mock_floor(connection, key, [state[:floor], actual].max, state[:active], opts)
        1
      end
    end

    def retain_mock_reservation(connection, key, res_field, opts)
      amount, exp = parse_entry(connection.hget(key, res_field))
      if amount.positive? && exp > opts[:now_i]
        connection.hset(key, res_field, "#{amount}:#{opts[:expires_at]}")
        connection.expire(key, opts[:ttl]) if connection.ttl(key).to_i < opts[:ttl]
      end
      0
    end

    def exceeded?(committed, cost, limit) = committed >= limit || (committed + cost) > limit

    def write_mock_reservation(connection, key, res_field, payload, opts)
      connection.hset(key, res_field, payload)
      connection.hset(key, FLOOR_FIELD, "#{opts[:floor]}:#{opts[:expires_at]}") if opts[:floor].positive?
      connection.expire(key, opts[:ttl]) if connection.ttl(key).to_i < opts[:ttl]
    end

    def inspect_mock_hash(connection, key, now_i:, skip_field:, floor_field:)
      state = { reserved: 0, active: 0, floor: 0 }
      connection.hgetall(key).each do |field, raw_value|
        amount, exp = parse_entry(raw_value)
        if exp <= now_i
          connection.hdel(key, field)
        elsif field == floor_field
          state[:floor] = amount
        elsif field != skip_field
          state[:reserved] += amount
          state[:active] += 1
        end
      end
      state
    end

    def persist_mock_floor(connection, key, effective_actual, active_count, opts)
      if effective_actual.positive?
        connection.hset(key, FLOOR_FIELD, "#{effective_actual}:#{opts[:expires_at]}")
        connection.expire(key, opts[:ttl]) if connection.ttl(key).to_i < opts[:ttl]
      elsif active_count.zero?
        connection.del(key)
      end
    end

    def mock_redis?(conn)
      defined?(::MockRedis) && (conn.instance_of?(::MockRedis) || (conn.respond_to?(:redis) && conn.redis.instance_of?(::MockRedis)))
    end

    def eval_lua(connection, script, keys:, argv:)
      return connection.call_with_namespace(:eval, script, keys: keys, argv: argv) if connection.respond_to?(:call_with_namespace)

      connection.eval(script, keys: keys, argv: argv)
    end
  end
end
