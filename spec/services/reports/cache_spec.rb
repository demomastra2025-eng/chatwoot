# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Reports::Cache do
  let(:account) { create(:account) }
  let(:other_account) { create(:account) }
  let(:store) { {} }

  before do
    allow(Redis::Alfred).to receive(:get) { |key| store[key] }
    allow(Redis::Alfred).to receive(:set) do |key, value, ex: nil|
      store[key] = value
      store["#{key}:ttl"] = ex
      'OK'
    end
  end

  it 'caches JSON values on miss and returns cached payload on subsequent hit' do
    calls = 0
    first = described_class.fetch(account: account, report_type: 'end_to_end', params: { from_date: '2026-11-01', to_date: '2026-11-30' },
                                  historical: true, options: { enabled: true }) do
      calls += 1
      { 'summary' => { 'leads_count' => 42 } }
    end

    second = described_class.fetch(account: account, report_type: 'end_to_end', params: { to_date: '2026-11-30', from_date: '2026-11-01' },
                                   historical: true, options: { enabled: true }) do
      calls += 1
      { 'summary' => { 'leads_count' => 99 } }
    end

    expect(calls).to eq(1)
    expect(first).to eq({ 'summary' => { 'leads_count' => 42 } })
    expect(second).to eq({ 'summary' => { 'leads_count' => 42 } })
  end

  it 'uses shorter TTL for live periods and longer TTL for historical periods' do
    live_key = described_class.build_key(account_id: account.id, report_type: 'end_to_end', params: { range: 'live' })
    hist_key = described_class.build_key(account_id: account.id, report_type: 'end_to_end', params: { range: 'hist' })

    described_class.fetch(
      account: account, report_type: 'end_to_end', params: { range: 'live' }, historical: false, options: { enabled: true }
    ) { { 'a' => 1 } }
    described_class.fetch(
      account: account, report_type: 'end_to_end', params: { range: 'hist' }, historical: true, options: { enabled: true }
    ) { { 'a' => 2 } }

    expect(store["#{live_key}:ttl"]).to eq(described_class::LIVE_TTL.to_i)
    expect(store["#{hist_key}:ttl"]).to eq(described_class::HISTORICAL_TTL.to_i)
  end

  it 'isolates cache keys per account and honors force_refresh' do
    described_class.fetch(
      account: account, report_type: 'crm_deals', params: { group_by: 'week' }, historical: false, options: { enabled: true }
    ) { { 'v' => 1 } }
    other = described_class.fetch(
      account: other_account, report_type: 'crm_deals', params: { group_by: 'week' }, historical: false, options: { enabled: true }
    ) { { 'v' => 2 } }
    refreshed = described_class.fetch(
      account: account, report_type: 'crm_deals', params: { group_by: 'week' }, historical: false, options: { force_refresh: true, enabled: true }
    ) { { 'v' => 3 } }

    expect(other).to eq({ 'v' => 2 })
    expect(refreshed).to eq({ 'v' => 3 })
  end

  it 'falls back cleanly when Redis raises an error' do
    allow(Redis::Alfred).to receive(:get).and_raise(Redis::CannotConnectError, 'down')
    allow(Redis::Alfred).to receive(:set).and_raise(Redis::CannotConnectError, 'down')

    result = described_class.fetch(
      account: account, report_type: 'end_to_end', params: { a: 1 }, historical: false, options: { enabled: true }
    ) { { 'ok' => true } }
    expect(result).to eq({ 'ok' => true })
  end
end
