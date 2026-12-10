# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Reports::PrewarmAccountReportsJob do
  let(:account) { create(:account) }
  let(:store) { {} }

  before do
    allow(Redis::Alfred).to receive(:set) do |key, value, nx: false, ex: nil|
      _ = ex
      next nil if nx && store.key?(key)

      store[key] = value
      'OK'
    end
    allow(Redis::Alfred).to receive(:get) { |key| store[key] }
    allow(Redis::Alfred).to receive(:delete_if_value) do |key, value|
      if store[key] == value
        store.delete(key)
        1
      else
        0
      end
    end
  end

  it 'pre-warms exact controller cache keys for LiveReports, SalesReports, and CRM deals' do
    described_class.perform_now(account_ids: [account.id])

    tz = ActiveSupport::TimeZone[account.try(:reporting_timezone).presence || 'UTC']
    today = Time.current.in_time_zone(tz).to_date
    from_date = today - 29
    e2e_query = Reports::EndToEndQuery.new(account: account, params: { from_date: from_date.iso8601, to_date: today.iso8601 })
    live_key = Reports::Cache.build_key(
      account_id: account.id, report_type: 'end_to_end', params: Reports::Cache.end_to_end_params(query: e2e_query)
    )
    sales_key = Reports::Cache.build_key(
      account_id: account.id, report_type: 'end_to_end',
      params: Reports::Cache.end_to_end_params(
        query: e2e_query, previous_from_date: (from_date - 30).iso8601, previous_to_date: (from_date - 1).iso8601
      )
    )
    crm_report = Crm::Reports::FunnelsService.new(
      account: account,
      params: {
        since: from_date.in_time_zone(tz).beginning_of_day.to_i,
        until: (today + 1.day).in_time_zone(tz).beginning_of_day.to_i,
        group_by: 'day', timezone: tz.tzinfo.name
      }
    )
    crm_key = Reports::Cache.build_key(
      account_id: account.id, report_type: 'crm_deals', params: Reports::Cache.crm_deals_params(report: crm_report)
    )

    expect(store).to have_key(live_key)
    expect(store).to have_key(sales_key)
    expect(store).to have_key(crm_key)
    expect(store.key?(described_class::LOCK_KEY)).to be(false)
  end

  it 'skips execution when another prewarm lock is already held' do
    store[described_class::LOCK_KEY] = 'other-worker'
    expect(Reports::EndToEndQuery).not_to receive(:new)

    described_class.perform_now(account_ids: [account.id])
  end
end
