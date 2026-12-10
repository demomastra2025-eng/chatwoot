# frozen_string_literal: true

class Reports::PrewarmAccountReportsJob < ApplicationJob
  queue_as :scheduled_jobs

  LOCK_KEY = 'reports_cache:prewarm_account_reports:lock'
  LOCK_TTL = 4.minutes.to_i
  MIN_RECENT_CALLS = 100
  MIN_RECENT_DEALS = 50
  DEFAULT_WINDOW_DAYS = 30

  def perform(account_ids: nil)
    return unless acquire_lock

    target_accounts(account_ids).find_each do |account|
      prewarm_account(account)
    rescue StandardError => e
      Rails.logger.error("[Reports::PrewarmAccountReportsJob] Failed for account #{account.id}: #{e.class}: #{e.message}")
    end
  ensure
    release_lock
  end

  private

  def acquire_lock
    @lock_token = SecureRandom.uuid
    @lock_acquired = Redis::Alfred.set(LOCK_KEY, @lock_token, nx: true, ex: LOCK_TTL).present?
  rescue StandardError => e
    Rails.logger.warn("[Reports::PrewarmAccountReportsJob] Lock error: #{e.class}: #{e.message}")
    false
  end

  def release_lock
    return unless @lock_acquired

    Redis::Alfred.delete_if_value(LOCK_KEY, @lock_token)
  rescue StandardError
    nil
  end

  def target_accounts(account_ids)
    return Account.where(id: account_ids, status: :active) if account_ids.present?

    cutoff = DEFAULT_WINDOW_DAYS.days.ago
    call_ids = Telephony::CallSession.where('created_at >= ?', cutoff).group(:account_id).having('COUNT(*) >= ?', MIN_RECENT_CALLS).pluck(:account_id)
    deal_ids = Crm::Deal.where('created_at >= ?', cutoff).group(:account_id).having('COUNT(*) >= ?', MIN_RECENT_DEALS).pluck(:account_id)
    Account.where(id: (call_ids + deal_ids).uniq, status: :active)
  end

  def prewarm_account(account)
    prewarm_end_to_end(account)
    prewarm_crm_deals(account)
  end

  def prewarm_end_to_end(account)
    tz = ActiveSupport::TimeZone[account.try(:reporting_timezone).presence || 'UTC'] || ActiveSupport::TimeZone['UTC']
    today = Time.current.in_time_zone(tz).to_date
    from_date = (today - (DEFAULT_WINDOW_DAYS - 1)).iso8601
    to_date = today.iso8601
    query = Reports::EndToEndQuery.new(account: account, params: { from_date: from_date, to_date: to_date })
    cache_params = Reports::Cache.end_to_end_params(query: query)
    Reports::Cache.fetch(
      account: account, report_type: 'end_to_end', params: cache_params,
      historical: false, options: { force_refresh: true, enabled: true }
    ) { query.perform }
  end

  def prewarm_crm_deals(account)
    tz = ActiveSupport::TimeZone[account.try(:reporting_timezone).presence || 'UTC'] || ActiveSupport::TimeZone['UTC']
    today = Time.current.in_time_zone(tz).to_date
    since_ts = (today - DEFAULT_WINDOW_DAYS).in_time_zone(tz).beginning_of_day.to_i
    until_ts = today.in_time_zone(tz).end_of_day.to_i
    raw_params = { since: since_ts, until: until_ts, group_by: Crm::Reports::FunnelsService::DEFAULT_GROUP_BY }
    report = Crm::Reports::FunnelsService.new(account: account, params: raw_params)
    cache_params = Reports::Cache.crm_deals_params(report: report, raw_params: raw_params)
    Reports::Cache.fetch(
      account: account, report_type: 'crm_deals', params: cache_params,
      historical: false, options: { force_refresh: true, enabled: true }
    ) { { 'data' => report.perform, 'meta' => report.meta } }
  end
end
