class Integrations::Medelement::RequestDeadline
  ExceededError = Class.new(StandardError)
  DB_DEADLINE_MIN_MS = 100
  DB_TIMEOUT_ERRORS = [ActiveRecord::LockWaitTimeout, ActiveRecord::QueryCanceled, PG::LockNotAvailable, PG::QueryCanceled].freeze

  def self.with_db_transaction(model_class, deadline, always_tx: false, &)
    return deadline.with_db_transaction(model_class, &) if deadline
    return model_class.transaction(requires_new: true) { yield(-> {}) } if always_tx

    yield(-> {})
  end

  def initialize(seconds: 5, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
    @clock = clock
    @ends_at = clock.call + seconds
  end

  def remaining = [@ends_at - @clock.call, 0].max
  def db_expired? = remaining <= DB_DEADLINE_MIN_MS / 1000.0
  def remaining_db_ms! = (remaining * 1000).floor.tap { |ms| raise ExceededError, 'Medelement DB deadline exceeded' if ms <= DB_DEADLINE_MIN_MS }
  def check! = remaining <= 0 && raise(Timeout::Error, 'Medelement interactive request deadline exceeded')

  def with_db_transaction(model_class, &)
    remaining_db_ms!
    model_class.transaction(requires_new: true) { with_db_timeouts(model_class.connection, &) }
  rescue *DB_TIMEOUT_ERRORS
    raise ExceededError, 'Medelement DB deadline exceeded'
  end

  def with_db_timeouts(conn)
    sql = "SELECT current_setting('lock_timeout'), current_setting('statement_timeout')"
    prev = conn.open_transactions > 1 ? conn.raw_connection.exec(sql).values.first : nil
    refresh = -> { set_db_timeouts(conn, Array.new(2, "#{remaining_db_ms!}ms")) }
    refresh.call
    yield(refresh).tap { set_db_timeouts(conn, prev) if prev }
  end

  private

  def set_db_timeouts(conn, values)
    conn.raw_connection.exec_params("SELECT set_config('lock_timeout', $1, true), set_config('statement_timeout', $2, true)", values)
  end
end
