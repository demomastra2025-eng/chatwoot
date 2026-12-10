# frozen_string_literal: true

require 'digest'

module Reports::Cache
  LIVE_TTL = 5.minutes
  HISTORICAL_TTL = 30.minutes
  CACHE_VERSION = 'v2'

  module_function

  def fetch(account:, report_type:, params: {}, historical: false, options: {})
    enabled = options.key?(:enabled) ? options[:enabled] : default_enabled?
    return yield unless enabled

    key = build_key(account_id: account.id, report_type: report_type, params: params)
    unless options[:force_refresh]
      cached = read(key)
      return cached unless cached.nil?
    end

    value = yield
    write(key, value, ttl: historical ? HISTORICAL_TTL : LIVE_TTL)
    value
  end

  def fetch_end_to_end(account:, query:, previous_from_date: nil, previous_to_date: nil, options: {}, &)
    enabled = options.key?(:enabled) ? options[:enabled] : default_enabled?
    return yield unless enabled

    cache_params = end_to_end_params(query: query, previous_from_date: previous_from_date, previous_to_date: previous_to_date)
    fetch(
      account: account, report_type: 'end_to_end', params: cache_params,
      historical: end_to_end_historical?(query), options: options, &
    )
  end

  def fetch_crm_deals(account:, report:, raw_params: {}, options: {}, &)
    enabled = options.key?(:enabled) ? options[:enabled] : default_enabled?
    return yield unless enabled

    cache_params = crm_deals_params(report: report, raw_params: raw_params)
    fetch(
      account: account, report_type: 'crm_deals', params: cache_params,
      historical: crm_deals_historical?(report), options: options, &
    )
  end

  def end_to_end_params(query:, previous_from_date: nil, previous_to_date: nil)
    pr = query.period_range
    {
      from_date: pr.from_date.iso8601, to_date: pr.to_date.iso8601,
      from_at: pr.from_at.iso8601(6), until_at: pr.until_at.iso8601(6),
      timezone: pr.timezone.name,
      inbox_id: pr.inbox_id, inbox_unmatched: pr.inbox_filter_unmatched?,
      pipeline_id: pr.pipeline_id, pipeline_unmatched: pr.pipeline_filter_unmatched?,
      assistant_id: pr.assistant_id, call_duration_threshold_seconds: pr.call_duration_threshold_seconds,
      previous_from_date: previous_from_date.presence, previous_to_date: previous_to_date.presence
    }
  end

  def end_to_end_historical?(query)
    pr = query.period_range
    pr.to_date < Time.current.in_time_zone(pr.timezone).to_date
  end

  def crm_deals_params(report:, raw_params: {})
    _unused = raw_params
    {
      since: report.since_time.iso8601(6),
      until: report.until_time.iso8601(6),
      until_exclusive: report.until_time_exclusive.iso8601(6),
      group_by: report.group_by, currency: report.currency,
      pipeline_id: report.validated_pipeline_id, inbox_id: report.validated_inbox_id,
      unmatched: report.unmatched_deals_filter?,
      timezone: report.reporting_timezone.tzinfo.name
    }
  end

  def crm_deals_historical?(report)
    tz = report.reporting_timezone
    (report.until_time_exclusive - 1.second).in_time_zone(tz).to_date < Time.current.in_time_zone(tz).to_date
  end

  def default_enabled?
    !Rails.env.test?
  end

  def build_key(account_id:, report_type:, params:)
    canonical = normalize_params(params)
    digest = Digest::SHA256.hexdigest(JSON.generate(canonical))
    "reports_cache:#{CACHE_VERSION}:acc:#{account_id}:#{report_type}:#{digest}"
  end

  def normalize_params(params)
    params.to_h.each_with_object({}) do |(key, value), acc|
      k = key.to_s
      next if %w[refresh force_refresh].include?(k)

      acc[k] = value.is_a?(Hash) ? normalize_params(value) : value
    end.sort.to_h
  end

  def read(key)
    raw = Redis::Alfred.get(key)
    return nil if raw.blank?

    JSON.parse(raw)
  rescue StandardError => e
    Rails.logger.warn("[Reports::Cache] Redis read failed for #{key}: #{e.class}: #{e.message}")
    nil
  end

  def write(key, value, ttl:)
    Redis::Alfred.set(key, JSON.generate(value), ex: ttl.to_i)
  rescue StandardError => e
    Rails.logger.warn("[Reports::Cache] Redis write failed for #{key}: #{e.class}: #{e.message}")
  end
end
