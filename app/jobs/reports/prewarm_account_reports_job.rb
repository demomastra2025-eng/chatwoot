# frozen_string_literal: true

class Reports::PrewarmAccountReportsJob < ApplicationJob
  queue_as :scheduled_jobs

  LOCK_KEY = 'reports_cache:prewarm_account_reports:lock'
  LOCK_TTL = 10.minutes.to_i
  MIN_RECENT_CALLS = 100
  MIN_RECENT_DEALS = 50
  DEFAULT_WINDOW_DAYS = 30
  DEFAULT_CRM_GROUP_BY = 'day'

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
    tz = account_timezone(account)
    today = Time.current.in_time_zone(tz).to_date
    prewarm_end_to_end(account, today)
    prewarm_crm_deals(account, tz, today)
  end

  def account_timezone(account)
    tz_name = account.try(:reporting_timezone).presence || account.try(:workspace_timezone).presence || Time.zone&.name || 'UTC'
    ActiveSupport::TimeZone[tz_name] || ActiveSupport::TimeZone['UTC']
  end

  def prewarm_end_to_end(account, today)
    from_date = today - (DEFAULT_WINDOW_DAYS - 1)
    query = Reports::EndToEndQuery.new(account: account, params: { from_date: from_date.iso8601, to_date: today.iso8601 })
    base_payload = query.perform
    write_end_to_end_cache(account, query, base_payload)

    prev_from = (from_date - DEFAULT_WINDOW_DAYS).iso8601
    prev_to = (from_date - 1).iso8601
    previous = Reports::EndToEndQuery.new(account: account, params: { from_date: prev_from, to_date: prev_to })
    write_end_to_end_cache(account, query, base_payload.merge(comparison: previous.sales_comparison),
                           previous_from_date: prev_from, previous_to_date: prev_to)
  end

  def write_end_to_end_cache(account, query, payload, previous_from_date: nil, previous_to_date: nil)
    cache_params = Reports::Cache.end_to_end_params(
      query: query, previous_from_date: previous_from_date, previous_to_date: previous_to_date
    )
    Reports::Cache.fetch(
      account: account, report_type: 'end_to_end', params: cache_params,
      historical: false, options: { force_refresh: true, enabled: true }
    ) { payload }
  end

  def prewarm_crm_deals(account, timezone, today)
    from_date = today - (DEFAULT_WINDOW_DAYS - 1)
    since_ts = from_date.in_time_zone(timezone).beginning_of_day.to_i
    until_exclusive_ts = (today + 1.day).in_time_zone(timezone).beginning_of_day.to_i
    raw_params = { since: since_ts, until: until_exclusive_ts, group_by: DEFAULT_CRM_GROUP_BY, timezone: timezone.tzinfo.name }
    report = Crm::Reports::FunnelsService.new(account: account, params: raw_params)
    cache_params = Reports::Cache.crm_deals_params(report: report, raw_params: raw_params)
    Reports::Cache.fetch(
      account: account, report_type: 'crm_deals', params: cache_params,
      historical: false, options: { force_refresh: true, enabled: true }
    ) { { 'data' => report.perform, 'meta' => report.meta } }
  end
end
