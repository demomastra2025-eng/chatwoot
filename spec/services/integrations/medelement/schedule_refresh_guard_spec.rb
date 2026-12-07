require 'rails_helper'

RSpec.describe Integrations::Medelement::ScheduleRefreshGuard do
  let(:hook) { Struct.new(:id).new(901) }
  let(:resource) { Struct.new(:id).new(402) }
  let(:dates) { [Date.new(2026, 4, 20), Date.new(2026, 4, 21)] }

  def build_real_redis_pool
    ConnectionPool.new(size: 2, timeout: 1) { Redis.new(url: ENV.fetch('REDIS_URL', 'redis://127.0.0.1:6379/0')) }
  end

  def cleanup_keys(guard, pool)
    keys = [
      guard.cooldown_key(hook.id, resource.id),
      guard.lock_key(hook.id, resource.id, dates),
      guard.near_retry_dedupe_key(hook.id),
      guard.near_retry_chain_key(hook.id)
    ]
    pool.with { |redis| redis.del(*keys) }
  end

  describe 'with real Redis' do
    let(:pool) { build_real_redis_pool }
    let(:guard_a) { described_class.new(pool: pool) }
    let(:guard_b) { described_class.new(pool: pool) }

    before do
      pool.with(&:ping)
      cleanup_keys(guard_a, pool)
    rescue Redis::BaseConnectionError
      skip 'Real Redis server is not reachable'
    end

    after { cleanup_keys(guard_a, pool) }

    it 'shares the 2-minute live refresh cooldown across separate container instances' do
      expect(guard_a.cooling_down?(hook: hook, resource: resource)).to be(false)

      guard_a.mark_cooldown!(hook: hook, resource: resource)

      expect(guard_b.cooling_down?(hook: hook, resource: resource)).to be(true)
      ttl = pool.with { |redis| redis.ttl(guard_a.cooldown_key(hook.id, resource.id)) }
      expect(ttl).to be_between(100, described_class::LIVE_REFRESH_COOLDOWN_SECONDS)
    end

    it 'enforces single-flight locking per hook, resource, and dates across instances' do
      inner_calls = 0
      concurrent_outcome = nil

      outer_outcome = guard_a.with_live_refresh_lock(hook: hook, resource: resource, dates: dates) do
        inner_calls += 1
        concurrent_outcome = guard_b.with_live_refresh_lock(hook: hook, resource: resource, dates: dates) do
          inner_calls += 1
          :ran_duplicate
        end
        :ran_primary
      end

      expect(outer_outcome).to eq(:ran_primary)
      expect(concurrent_outcome).to eq(:locked)
      expect(inner_calls).to eq(1)
      expect(pool.with { |redis| redis.get(guard_a.lock_key(hook.id, resource.id, dates)) }).to be_nil
    end

    it 'coalesces overlapping date ranges for the same doctor under one lock key' do
      overlap_outcome = nil
      guard_a.with_live_refresh_lock(hook: hook, resource: resource, dates: [dates.first]) do
        overlap_outcome = guard_b.with_live_refresh_lock(hook: hook, resource: resource, dates: dates) { :duplicate }
      end

      expect(overlap_outcome).to eq(:locked)
      expect(guard_a.lock_key(hook.id, resource.id, [dates.first])).to eq(guard_b.lock_key(hook.id, resource.id, dates))
      expect(guard_b.wait_for_live_refresh_release(
               hook: hook, resource: resource, deadline: Integrations::Medelement::RequestDeadline.new(seconds: 1)
             )).to be(true)
    end

    it 'deduplicates near-horizon retries across 8 partial runs and enforces the retry-chain cap until reset' do
      results = Array.new(8) { guard_a.reserve_near_retry!(hook: hook) }
      expect(results.count(true)).to eq(1)

      # Simulate executing each follow-up job with zero progress up to the chain limit.
      (described_class::NEAR_RETRY_MAX_CHAIN - 1).times do
        guard_a.clear_near_retry_dedupe!(hook: hook)
        expect(guard_b.reserve_near_retry!(hook: hook)).to be(true)
      end

      guard_a.clear_near_retry_dedupe!(hook: hook)
      expect(guard_b.reserve_near_retry!(hook: hook)).to be(false)

      # Progress resets the chain so future recovery can schedule again.
      guard_a.reset_near_retry_chain!(hook: hook)
      expect(guard_b.reserve_near_retry!(hook: hook)).to be(true)
    end
  end

  describe 'when Redis is unavailable' do
    let(:broken_pool) do
      instance_double(ConnectionPool).tap do |p|
        allow(p).to receive(:with).and_raise(Redis::CannotConnectError, 'connection refused')
      end
    end
    let(:guard) { described_class.new(pool: broken_pool) }

    it 'degrades gracefully for cooldown and single-flight lock while refusing unguarded retry floods' do
      expect(guard.cooling_down?(hook: hook, resource: resource)).to be(false)
      expect(guard.mark_cooldown!(hook: hook, resource: resource)).to be_nil
      expect(guard.with_live_refresh_lock(hook: hook, resource: resource, dates: dates) { :ran }).to eq(:ran)
      expect(guard.reserve_near_retry!(hook: hook)).to be(false)
    end
  end
end
