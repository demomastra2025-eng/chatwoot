# frozen_string_literal: true

class Captain::ShadowTraining::MonthlySpend
  PROJECT = 'shadow_training'
  DEFAULT_MONTHLY_BUDGET_USD = BigDecimal('15.0')
  DEFAULT_ESTIMATED_RUN_COST_USD = BigDecimal('0.10')
  UNLIMITED_BUDGET_VALUES = %w[unlimited none off inf infinity].freeze
  SKIPPABLE_RUN_STATUSES = %w[queued awaiting_comparison pending_routing].freeze
  INFLIGHT_KEY_PREFIX = 'captain:shadow_training:inflight_budget:v2'
  INFLIGHT_TTL_SECONDS = 10.minutes.to_i
  MICROUSD_SCALE = 1_000_000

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
    cutoff = now.to_i
    total_microusd = read_inflight_hash.sum do |field, raw_value|
      next 0 unless field.to_s.start_with?(Redis::ShadowBudgetLedger::RESERVATION_FIELD_PREFIX)

      amount, expires_at = Redis::ShadowBudgetLedger.parse_entry(raw_value)
      expires_at > cutoff ? amount : 0
    end
    from_microusd(total_microusd)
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
    # Read PostgreSQL spend BEFORE the atomic Redis step so slow DB queries never race an expiring lock.
    actual_microusd = to_microusd(current_usd)
    Redis::Alfred.reserve_shadow_budget(
      inflight_key,
      reservation_id: reservation_id.to_s,
      cost_microusd: to_microusd(cost),
      actual_microusd: actual_microusd,
      limit_microusd: to_microusd(limit),
      ttl: ttl.to_i,
      now_i: now.to_i
    )
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][ShadowTraining] inflight budget reservation denied (fail closed): #{e.class}: #{e.message}")
    false
  end

  def release_inflight!(reservation_id, now: Time.current, cost_incurred: true)
    actual_microusd = read_actual_microusd_for_release(cost_incurred: cost_incurred)
    Redis::Alfred.release_shadow_budget(
      inflight_key,
      reservation_id: reservation_id.to_s,
      actual_microusd: actual_microusd,
      ttl: INFLIGHT_TTL_SECONDS,
      now_i: now.to_i
    )
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][ShadowTraining] inflight budget release retained reservation (fail closed): #{e.class}: #{e.message}")
    false
  end

  def call
    usd = current_usd
    summary = Captain::ShadowTraining::AccuracySummary.new(account: @account, period: @period).call
    {
      pairs: summary[:completed_count],
      usd: usd,
      kzt: OwnerFinance.to_kzt(usd, 'USD'),
      accuracy: summary[:accuracy],
      accuracy_percent: summary[:accuracy_percent],
      verifiable_count: summary[:verifiable_count],
      equivalent_count: summary[:equivalent_count],
      discrepancy_count: summary[:discrepancy_count],
      uncertain_count: summary[:uncertain_count],
      factual_errors: summary[:factual_errors]
    }
  end

  private

  def read_actual_microusd_for_release(cost_incurred:)
    return 0 unless cost_incurred

    to_microusd(current_usd)
  rescue StandardError => e
    Rails.logger.warn(
      "[CAPTAIN][ShadowTraining] inflight budget release retained reservation after DB error (fail closed): #{e.class}: #{e.message}"
    )
    nil
  end

  def read_inflight_hash
    raw = Redis::Alfred.hgetall(inflight_key)
    raw.is_a?(Hash) ? raw : {}
  end

  def to_microusd(value)
    (BigDecimal(value.to_s) * MICROUSD_SCALE).round(0, :half_up).to_i
  end

  def from_microusd(microusd)
    BigDecimal(microusd.to_i) / MICROUSD_SCALE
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
end
