# frozen_string_literal: true

class Captain::ShadowTraining::MonthlySpend
  PROJECT = 'shadow_training'

  def initialize(account, now: Time.current)
    @account = account
    local = now.in_time_zone('Asia/Almaty')
    @period = local.beginning_of_month...local.next_month.beginning_of_month
  end

  def call
    # Provider chat calls and native Decisions each carry their own cost; outer chat requests do not.
    usd = LlmEvent.where(account_id: @account.id, project_case_id: PROJECT, created_at: @period)
                  .where(event_name: Llm::UsageLedger::TRACKED_EVENT_NAMES).sum(:estimated_cost)
    pairs = Captain::ShadowTraining::Run.where(account_id: @account.id, status: 'completed', completed_at: @period).count
    { pairs: pairs, usd: usd, kzt: OwnerFinance.to_kzt(usd, 'USD') }
  end
end
