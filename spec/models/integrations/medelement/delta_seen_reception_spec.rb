require 'rails_helper'

RSpec.describe Integrations::Medelement::DeltaSeenReception do
  let(:account) { create(:account).tap { |record| record.enable_features!('scheduling') } }
  let(:hook) { create(:integrations_hook, :medelement, account: account) }

  describe '.retry_marker' do
    {
      'no_show' => %w[no_show completed],
      nil => [nil, 'no_show']
    }.each do |remaining, conflicting|
      it "keeps the original retry time when narrowed to #{remaining || 'scheduled'}", :aggregate_failures do
        code = 'rx-narrowed-retry'
        started_at = Time.iso8601('2026-10-07T06:55:00Z')
        version = "unconfirmed:#{started_at.to_i}"
        old_fields = { 'PROVIDER_STATUS' => conflicting }
        new_fields = { 'PROVIDER_STATUS' => remaining }

        travel_to(started_at) do
          marker = described_class.retry_marker(hook.id, code, [], marker: 'first-card', version: version, stale: true, expected: old_fields)
          described_class.record!(hook: hook, reception_code: code, change_marker: marker)
        end

        travel_to(started_at + 5.minutes) do
          marker = described_class.retry_marker(hook.id, code, [], marker: 'later-card', version: version, stale: true, expected: new_fields)
          described_class.record!(hook: hook, reception_code: code, change_marker: marker)
        end

        deferred = described_class.deferred_for(hook.id, cutoff: started_at).fetch(code)
        expect(deferred).to include('at' => started_at.to_i, 'v' => version, 'e' => new_fields)
      end
    end
  end
end
