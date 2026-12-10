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

  it 'pre-warms end_to_end and crm_deals caches for targeted accounts and releases lock' do
    described_class.perform_now(account_ids: [account.id])

    expect(store.keys.any? { |k| k.include?(":acc:#{account.id}:end_to_end:") }).to be(true)
    expect(store.keys.any? { |k| k.include?(":acc:#{account.id}:crm_deals:") }).to be(true)
    expect(store.key?(described_class::LOCK_KEY)).to be(false)
  end

  it 'skips execution when another prewarm lock is already held' do
    store[described_class::LOCK_KEY] = 'other-worker'
    expect(Reports::EndToEndQuery).not_to receive(:new)

    described_class.perform_now(account_ids: [account.id])
  end
end
