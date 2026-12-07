class Integrations::Medelement::DbConnection
  CONNECTION_ERROR_PATTERN = /PQsocket|connection.*closed|server closed the connection|terminating connection/i
  DEADLOCK_JITTER_RANGE = (0.05..0.15)
  PINNED_DEPTH_KEY = :medelement_db_connection_pinned_depth

  class << self
    def with_pinned_connection
      Thread.current[PINNED_DEPTH_KEY] = pinned_depth + 1
      yield
    ensure
      depth = pinned_depth - 1
      Thread.current[PINNED_DEPTH_KEY] = depth.positive? ? depth : nil
    end

    def connection_pinned? = pinned_depth.positive?

    def release_idle!
      return if !defined?(ActiveRecord::Base) || connection_pinned?

      pool = ActiveRecord::Base.connection_pool
      pool.release_connection if pool.active_connection? && !scoped_lease?(pool) && open_transactions_zero?(pool)
    rescue StandardError
      nil
    end

    def discard_connection!(connection)
      return unless connection

      connection.disconnect!
      pool = ActiveRecord::Base.connection_pool
      pool.remove(connection) if pool.respond_to?(:remove) && open_transactions_zero?(pool)
    rescue StandardError
      nil
    end

    def with_retry(connection_attempts: 2, deadlock_attempts: 3, sleeper: nil)
      return yield unless retryable_state?

      conn_tries = deadlock_tries = 0
      begin
        yield
      rescue ActiveRecord::Deadlocked
        raise unless (deadlock_tries += 1) < deadlock_attempts && open_transactions_zero?

        sleep_jitter(sleeper)
        retry
      rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid => e
        raise unless connection_lost?(e) && (conn_tries += 1) < connection_attempts

        reset_connection!
        retry
      end
    end

    def reset_connection!
      return unless defined?(ActiveRecord::Base)

      pool = ActiveRecord::Base.connection_pool
      pool.active_connection&.disconnect!
      pool.release_connection
      ActiveRecord::Base.connection.verify!
    rescue StandardError
      pool&.release_connection
    end

    private

    def pinned_depth = Thread.current[PINNED_DEPTH_KEY].to_i
    def retryable_state? = !connection_pinned? && open_transactions_zero?
    def scoped_lease?(pool) = pool.respond_to?(:connection_lease, true) && pool.send(:connection_lease).sticky == false
    def sleep_jitter(sleeper) = (sleeper || Kernel.method(:sleep)).call(Kernel.rand(DEADLOCK_JITTER_RANGE))

    def open_transactions_zero?(pool = ActiveRecord::Base.connection_pool)
      !defined?(ActiveRecord::Base) || !pool.active_connection? || pool.active_connection.open_transactions.zero?
    rescue StandardError
      true
    end

    def connection_lost?(error)
      error.is_a?(ActiveRecord::ConnectionNotEstablished) || (defined?(PG::ConnectionBad) && error.cause.is_a?(PG::ConnectionBad)) ||
        CONNECTION_ERROR_PATTERN.match?(error.message.to_s)
    end
  end
end
