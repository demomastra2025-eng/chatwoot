class Integrations::Medelement::DbConnection
  CONNECTION_ERROR_PATTERN = /PQsocket|connection.*closed|server closed the connection|terminating connection/i
  DEADLOCK_JITTER_RANGE = (0.05..0.15)

  class << self
    def release_idle!
      return unless defined?(ActiveRecord::Base)

      pool = ActiveRecord::Base.connection_pool
      return unless pool.active_connection?
      return unless open_transactions_zero?(pool)

      pool.release_connection
    rescue StandardError
      nil
    end

    def with_retry(connection_attempts: 2, deadlock_attempts: 3, sleeper: nil)
      return yield unless open_transactions_zero?

      conn_tries = 0
      deadlock_tries = 0
      begin
        yield
      rescue ActiveRecord::Deadlocked
        deadlock_tries += 1
        raise if deadlock_tries >= deadlock_attempts || !open_transactions_zero?

        sleep_jitter(sleeper)
        retry
      rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid => e
        raise unless connection_lost?(e)

        conn_tries += 1
        raise if conn_tries >= connection_attempts

        reset_connection!
        retry
      end
    end

    def reset_connection!
      return unless defined?(ActiveRecord::Base)

      pool = ActiveRecord::Base.connection_pool
      connection = pool.active_connection
      connection&.disconnect!
      pool.release_connection
      ActiveRecord::Base.connection.verify!
    rescue StandardError
      pool&.release_connection
    end

    private

    def open_transactions_zero?(pool = ActiveRecord::Base.connection_pool)
      return true unless defined?(ActiveRecord::Base) && pool.active_connection?

      pool.active_connection.open_transactions.zero?
    rescue StandardError
      true
    end

    def connection_lost?(error)
      return true if error.is_a?(ActiveRecord::ConnectionNotEstablished)
      return true if defined?(PG::ConnectionBad) && error.cause.is_a?(PG::ConnectionBad)

      CONNECTION_ERROR_PATTERN.match?(error.message.to_s)
    end

    def sleep_jitter(sleeper)
      delay = Kernel.rand(DEADLOCK_JITTER_RANGE)
      sleeper ? sleeper.call(delay) : Kernel.sleep(delay)
    end
  end
end
