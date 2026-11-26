# frozen_string_literal: true

class Captain::ShadowTraining::MonthlySpend
  PROJECT = 'shadow_training'
  DEFAULT_MONTHLY_BUDGET_USD = BigDecimal('15.0')
  UNLIMITED_BUDGET_VALUES = %w[unlimited none off inf infinity].freeze
  SKIPPABLE_RUN_STATUSES = %w[queued awaiting_comparison pending_routing].freeze

  def self.skip_run_if_exceeded!(run)
    return false unless run.status.in?(SKIPPABLE_RUN_STATUSES) && new(run.account).budget_exceeded?

    run.with_lock do
      run.update!(status: 'skipped', error_code: 'monthly_budget_exceeded') if run.status.in?(SKIPPABLE_RUN_STATUSES)
    end
    true
  end

  def initialize(account, now: Time.current)
    @account = account
    local = now.in_time_zone('Asia/Almaty')
    @period = local.beginning_of_month...local.next_month.beginning_of_month
  end

  def current_usd
    # Provider chat calls and native Decisions each carry their own cost; outer chat requests do not.
    LlmEvent.where(account_id: @account.id, project_case_id: PROJECT, created_at: @period)
            .where(event_name: Llm::UsageLedger::TRACKED_EVENT_NAMES).sum(:estimated_cost).to_d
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
    limit.present? && current_usd >= limit
  end

  def remaining_usd
    limit = budget_limit_usd
    return nil if limit.nil?

    [limit - current_usd, BigDecimal(0)].max
  end

  def call
    usd = current_usd
    pairs = Captain::ShadowTraining::Run.where(account_id: @account.id, status: 'completed', completed_at: @period).count
    { pairs: pairs, usd: usd, kzt: OwnerFinance.to_kzt(usd, 'USD') }
  end

  private

  def raw_budget_limit
    @account.shadow_training_settings.to_h['monthly_budget_usd'].presence || ENV.fetch('SHADOW_TRAINING_MONTHLY_BUDGET_USD', nil)
  end
end
