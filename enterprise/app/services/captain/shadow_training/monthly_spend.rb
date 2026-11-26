# frozen_string_literal: true

class Captain::ShadowTraining::MonthlySpend
  PROJECT = 'shadow_training'
  DEFAULT_MONTHLY_BUDGET_USD = BigDecimal('15.0')
  DEFAULT_ESTIMATED_RUN_COST_USD = BigDecimal('0.10')
  UNLIMITED_BUDGET_VALUES = %w[unlimited none off inf infinity].freeze
  SKIPPABLE_RUN_STATUSES = %w[queued awaiting_comparison pending_routing].freeze
  INFLIGHT_KEY_PREFIX = 'captain:shadow_training:inflight_budget'
  INFLIGHT_LOCK_PREFIX = 'captain:shadow_training:inflight_budget_lock'
  INFLIGHT_TTL_SECONDS = 10.minutes.to_i
  INFLIGHT_LOCK_TTL_SECONDS = 5
  INFLIGHT_LOCK_WAIT_SECONDS = 2.0

  def self.skip_run_if_exceeded!(run)
    return false unless run.status.in?(SKIPPABLE_RUN_STATUSES) && new(run.account).budget_exceeded?

    run.with_lock do
      run.update!(status: 'skipped', error_code: 'monthly_budget_exceeded') if run.status.in?(SKIPPABLE_RUN_STATUSES)
    end
    true
  end

  def initialize(account, now: Time.current)
    @account = account
    @now = now
    local = now.in_time_zone('Asia/Almaty')
    @month_key = local.strftime('%Y-%m')
    @period = local.beginning_of_month...local.next_month.beginning_of_month
  end

  def current_usd
    # Provider chat calls and native Decisions each carry their own cost; outer chat requests do not.
    LlmEvent.where(account_id: @account.id, project_case_id: PROJECT, created_at: @period)
            .where(event_name: Llm::UsageLedger::TRACKED_EVENT_NAMES).sum(:estimated_cost).to_d
  end

  def reserved_usd(now: @now)
    sum_reservations(prune_expired_reservations(read_inflight_entries, now))
  rescue StandardError
    BigDecimal(0)
  end

  def effective_usd(now: @now)
    current_usd + reserved_usd(now: now)
  end

  def budget_limit_usd
    raw = raw_budget_limit
    return DEFAULT_MONTHLY_BUDGET_USD if raw.blank?
    return nil if UNLIMITED_BUDGET_VALUES.include?(raw.to_s.strip.downcase)

    parsed = BigDecimal(raw.to_s)
    parsed.positive? ? parsed : nil
  rescue ArgumentError, TypeError
    DEFAULT_MONTHLY_BUDGET_USD
  end

  def budget_exceeded?
    limit = budget_limit_usd
    limit.present? && effective_usd >= limit
  end

  def remaining_usd
    limit = budget_limit_usd
    return nil if limit.nil?

    [limit - effective_usd, BigDecimal(0)].max
  end

  def reserve_inflight!(reservation_id, estimated_cost_usd: nil, ttl: INFLIGHT_TTL_SECONDS, now: Time.current)
    limit = budget_limit_usd
    return true if limit.nil?

    cost = estimated_cost_usd.nil? ? default_estimated_run_cost_usd : BigDecimal(estimated_cost_usd.to_s)
    with_inflight_lock { try_reserve_under_lock(reservation_id.to_s, cost: cost, limit: limit, ttl: ttl, now: now) }
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][ShadowTraining] inflight budget reservation denied (fail closed): #{e.class}: #{e.message}")
    false
  end

  def release_inflight!(reservation_id, now: Time.current)
    with_inflight_lock do
      entries = prune_expired_reservations(read_inflight_entries, now)
      entries.delete(reservation_id.to_s)
      write_inflight_entries(entries, ttl: INFLIGHT_TTL_SECONDS)
    end
  rescue StandardError
    nil
  end

  def call
    usd = current_usd
    pairs = Captain::ShadowTraining::Run.where(account_id: @account.id, status: 'completed', completed_at: @period).count
    { pairs: pairs, usd: usd, kzt: OwnerFinance.to_kzt(usd, 'USD') }
  end

  private

  def try_reserve_under_lock(reservation_key, cost:, limit:, ttl:, now:)
    entries = prune_expired_reservations(read_inflight_entries, now)
    entries.delete(reservation_key)
    committed = current_usd + sum_reservations(entries)
    if committed >= limit || (committed + cost) > limit
      write_inflight_entries(entries, ttl: ttl)
      return false
    end

    entries[reservation_key] = { 'usd' => cost.to_s('F'), 'expires_at' => (now + ttl).to_i }
    write_inflight_entries(entries, ttl: ttl)
    true
  end

  def raw_budget_limit
    @account.shadow_training_settings.to_h['monthly_budget_usd'].presence || ENV.fetch('SHADOW_TRAINING_MONTHLY_BUDGET_USD', nil)
  end

  def default_estimated_run_cost_usd
    raw = ENV.fetch('SHADOW_TRAINING_ESTIMATED_RUN_COST_USD', '').to_s.strip
    return DEFAULT_ESTIMATED_RUN_COST_USD if raw.empty?

    parsed = BigDecimal(raw)
    parsed.positive? ? parsed : DEFAULT_ESTIMATED_RUN_COST_USD
  rescue ArgumentError, TypeError
    DEFAULT_ESTIMATED_RUN_COST_USD
  end

  def inflight_key
    "#{INFLIGHT_KEY_PREFIX}:#{@account.id}:#{@month_key}"
  end

  def inflight_lock_key
    "#{INFLIGHT_LOCK_PREFIX}:#{@account.id}:#{@month_key}"
  end

  def with_inflight_lock
    lock = Redis::LockManager.new
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + INFLIGHT_LOCK_WAIT_SECONDS
    until lock.lock(inflight_lock_key, INFLIGHT_LOCK_TTL_SECONDS)
      raise Timeout::Error, 'shadow_budget_lock_busy' if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep 0.01
    end
    begin
      yield
    ensure
      lock.unlock(inflight_lock_key)
    end
  end

  def read_inflight_entries
    raw = Redis::Alfred.get(inflight_key)
    return {} if raw.blank?

    parsed = JSON.parse(raw)
    parsed.is_a?(Hash) ? parsed : {}
  rescue JSON::ParserError
    {}
  end

  def write_inflight_entries(entries, ttl:)
    if entries.empty?
      Redis::Alfred.delete(inflight_key)
    else
      Redis::Alfred.set(inflight_key, JSON.generate(entries), ex: ttl)
    end
  end

  def prune_expired_reservations(entries, now)
    cutoff = now.to_i
    entries.each_with_object({}) do |(id, payload), kept|
      next unless payload.is_a?(Hash) && payload['expires_at'].to_i > cutoff

      kept[id.to_s] = payload
    end
  end

  def sum_reservations(entries)
    entries.values.sum(BigDecimal(0)) { |payload| BigDecimal(payload['usd'].to_s) }
  rescue ArgumentError, TypeError
    BigDecimal(0)
  end
end
