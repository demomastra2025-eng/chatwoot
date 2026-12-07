require 'rails_helper'

RSpec.describe Integrations::Medelement::DbConnection do
  describe '.release_idle!' do
    it 'releases active connection when open_transactions is zero' do
      connection = instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, open_transactions: 0)
      pool = instance_double(ActiveRecord::ConnectionAdapters::ConnectionPool, active_connection?: true, active_connection: connection)
      allow(ActiveRecord::Base).to receive(:connection_pool).and_return(pool)
      allow(pool).to receive(:release_connection)

      described_class.release_idle!

      expect(pool).to have_received(:release_connection).once
    end

    it 'does not release when inside an open transaction' do
      connection = instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, open_transactions: 1)
      pool = instance_double(ActiveRecord::ConnectionAdapters::ConnectionPool, active_connection?: true, active_connection: connection)
      allow(ActiveRecord::Base).to receive(:connection_pool).and_return(pool)
      allow(pool).to receive(:release_connection)

      described_class.release_idle!

      expect(pool).not_to have_received(:release_connection)
    end
  end

  describe '.with_retry' do
    before do
      allow(described_class).to receive(:open_transactions_zero?).and_return(true)
      allow(described_class).to receive(:sleep)
      allow(described_class).to receive(:reset_connection!)
    end

    it 'retries ActiveRecord::Deadlocked and returns block value on recovery' do
      attempts = 0
      result = described_class.with_retry do
        attempts += 1
        raise ActiveRecord::Deadlocked, 'PG::TRDeadlockDetected: deadlock detected' if attempts < 3

        :ok
      end

      expect(result).to eq(:ok)
      expect(attempts).to eq(3)
    end

    it 'resets the connection and retries ActiveRecord::ConnectionNotEstablished' do
      attempts = 0
      result = described_class.with_retry do
        attempts += 1
        raise ActiveRecord::ConnectionNotEstablished, "PQsocket() can't get socket descriptor" if attempts == 1

        :recovered
      end

      expect(result).to eq(:recovered)
      expect(described_class).to have_received(:reset_connection!).once
    end

    it 'resets the connection and retries connection-lost ActiveRecord::StatementInvalid' do
      attempts = 0
      result = described_class.with_retry do
        attempts += 1
        raise ActiveRecord::StatementInvalid, "PG::ConnectionBad: PQsocket() can't get socket descriptor" if attempts == 1

        :recovered
      end

      expect(result).to eq(:recovered)
      expect(described_class).to have_received(:reset_connection!).once
    end

    it 'does not retry non-connection StatementInvalid errors' do
      attempts = 0
      expect do
        described_class.with_retry do
          attempts += 1
          raise ActiveRecord::StatementInvalid, 'PG::UndefinedColumn: column foo does not exist'
        end
      end.to raise_error(ActiveRecord::StatementInvalid)
      expect(attempts).to eq(1)
    end

    it 'does not retry inside an outer transaction' do
      allow(described_class).to receive(:open_transactions_zero?).and_return(false)
      attempts = 0
      expect do
        described_class.with_retry do
          attempts += 1
          raise ActiveRecord::Deadlocked, 'deadlock detected'
        end
      end.to raise_error(ActiveRecord::Deadlocked)
      expect(attempts).to eq(1)
    end
  end

  describe 'RequestRetryPolicy idle connection release before HTTP attempts' do
    it 'releases idle DB connection before executing the HTTP request' do
      order = []
      allow(described_class).to receive(:release_idle!) { order << :release_idle }
      rate_limiter = instance_double(Integrations::Medelement::RequestRateLimiter, wait!: nil)
      policy = Integrations::Medelement::RequestRetryPolicy.new(
        rate_limiter: rate_limiter,
        transport_errors: [],
        sleeper: ->(_) {},
        randomizer: -> { 0.5 }
      )
      http_response = Struct.new(:code).new(200)

      response = policy.call(operation: 'get_reception') do
        order << :http
        http_response
      end

      expect(response).to eq(http_response)
      expect(order).to eq(%i[release_idle http])
    end
  end

  describe 'pinned connection ownership for session-level advisory locks (H3)' do
    it 'does not release or reset a connection pinned by with_pinned_connection' do
      pool = instance_double(ActiveRecord::ConnectionAdapters::ConnectionPool, active_connection?: true, release_connection: nil)
      allow(ActiveRecord::Base).to receive(:connection_pool).and_return(pool)

      described_class.with_pinned_connection do
        expect(described_class.connection_pinned?).to be(true)
        described_class.release_idle!
      end

      expect(described_class.connection_pinned?).to be(false)
      expect(pool).not_to have_received(:release_connection)
    end
  end

  describe 'pinned connection ownership on real PostgreSQL (H3)' do
    self.use_transactional_tests = false

    it 'keeps PatientIdentityLock advisory lock session pinned across RequestRetryPolicy HTTP calls under concurrent threads' do
      lock = Integrations::Medelement::ProviderCommands::PatientIdentityLock.new(account_id: 999_001, iin: '940720300129')
      lock_key = lock.send(:lock_key)
      policy = Integrations::Medelement::RequestRetryPolicy.new(
        rate_limiter: instance_double(Integrations::Medelement::RequestRateLimiter, wait!: nil),
        transport_errors: [], sleeper: ->(_) {}, randomizer: -> { 0.5 }
      )
      http_response = Struct.new(:code).new(200)
      t1_pid = nil
      t2_pid = nil
      t2_try_lock = nil
      t1_ready = Queue.new
      t2_done = Queue.new

      t1 = Thread.new do
        # Force a sticky lease first to ensure with_pinned_connection protects even sticky checkouts
        ActiveRecord::Base.connection.select_value('SELECT 1')
        lock.synchronize do
          t1_pid = ActiveRecord::Base.connection.select_value('SELECT pg_backend_pid()')
          policy.call(operation: 'get_patient') do
            t1_ready << true
            t2_done.pop
            http_response
          end
        end
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      t1_ready.pop
      t2 = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          t2_pid = conn.select_value('SELECT pg_backend_pid()')
          t2_try_lock = conn.select_value("SELECT pg_try_advisory_lock(#{conn.quote(lock_key)})")
          begin
            conn.transaction { conn.execute('SELECT 1 / 0') }
          rescue ActiveRecord::StatementInvalid
            nil
          end
        end
      ensure
        t2_done << true
      end

      t2.join
      t1.join

      expect(t2_pid).not_to eq(t1_pid)
      expect(t2_try_lock).to be(false)

      reacquired = ActiveRecord::Base.connection_pool.with_connection do |conn|
        got = conn.select_value("SELECT pg_try_advisory_lock(#{conn.quote(lock_key)})")
        conn.execute("SELECT pg_advisory_unlock(#{conn.quote(lock_key)})") if got
        got
      end
      expect(reacquired).to be(true)
    end
  end
end
