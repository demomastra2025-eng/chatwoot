require 'rails_helper'

RSpec.describe Integrations::Medelement::DeltaSeenReception do
  let(:account) { create(:account).tap { |record| record.enable_features!('scheduling') } }
  let(:hook) { create(:integrations_hook, :medelement, account: account) }

  describe '.retry_marker' do
    it 'keeps terminal expectations when nonterminal fields overflow the marker', :aggregate_failures, :mini_r21 do
      terminal = { 'PROVIDER_STATUS' => [nil, 'no_show'], 'REMOVED' => '1' }
      expected = terminal.merge('STARTTIME' => 'x' * 3000)
      marker = described_class.retry_marker(hook.id, 'rx-terminal', ['cabinet-1'], marker: 'card', stale: true, expected: expected)

      expect(marker.bytesize).to be <= 2048
      expect(JSON.parse(marker.delete_prefix('retry:'))).to include('c' => ['cabinet-1'], 'm' => 'card', 'e' => terminal.merge('STARTTIME' => true))
    end

    it 'stores a valid retry with oversized expectations, cabinets and version', :aggregate_failures, :mini_r21 do
      code = 'rx-overflow'
      version = 'я' * 3000
      token = "sha256:#{Digest::SHA256.hexdigest(version)}"
      exact = { 'PROVIDER_STATUS' => 'no_show', 'REMOVED' => '1' }
      expected = exact.merge('STARTTIME' => Array.new(100) { |index| "time-#{index}-#{version}" })

      first_poll = Time.iso8601('2026-10-07T06:55:00Z')
      travel_to(first_poll) do
        marker = described_class.retry_marker(hook.id, code, [version], marker: 'card', version: version, stale: true, expected: expected)

        expect(marker.bytesize).to be <= 2048
        expect(JSON.parse(marker.delete_prefix('retry:')))
          .to eq('at' => first_poll.to_i, 'm' => 'card', 'v' => token, 'e' => exact.merge('STARTTIME' => true))
        expect(described_class.record!(hook: hook, reception_code: code, change_marker: marker).reload.change_marker).to eq(marker)
      end

      travel_to(first_poll + 5.minutes) do
        marker = described_class.retry_marker(hook.id, code, [version], marker: 'card', version: version, stale: true, expected: expected)

        expect(JSON.parse(marker.delete_prefix('retry:')).fetch('at')).to eq(first_poll.to_i)
      end
    end

    it 'keeps full expected values when cabinets alone would overflow the marker', :aggregate_failures, :mini_r21 do
      expected = { 'STARTTIME' => Array.new(24) { |index| format('2026-10-07T05:%02d:00Z', index) }, 'PROVIDER_STATUS' => 'no_show' }
      marker = described_class.retry_marker(hook.id, 'rx-large-cabinets', ['я' * 1050], marker: 'card', stale: true, expected: expected)

      expect(marker.bytesize).to be <= 2048
      data = JSON.parse(marker.delete_prefix('retry:'))
      expect(data).to include('m' => 'card', 'e' => expected)
      expect(data).not_to have_key('c')
    end

    it 'keeps the original retry time for a legacy marker with the same full version', :mini_r21 do
      code = 'rx-legacy-version'
      version = 'я' * 200
      started_at = 5.minutes.ago.to_i
      legacy = { 'at' => started_at, 'm' => 'card', 'v' => version, 'e' => { 'PROVIDER_STATUS' => 'no_show' } }
      described_class.record!(hook: hook, reception_code: code, change_marker: "retry:#{legacy.to_json}")

      marker = described_class.retry_marker(hook.id, code, [], marker: 'card', version: version, stale: true)

      expect(JSON.parse(marker.delete_prefix('retry:'))).to include(legacy.merge('v' => "sha256:#{Digest::SHA256.hexdigest(version)}"))
    end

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
