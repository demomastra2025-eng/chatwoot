require 'rails_helper'

RSpec.describe Captain::RolloutSupportJob do
  it 'delivers a safe stable event even when the agent resumed before the notification ran' do
    account = create(:account)
    assistant = create(:captain_assistant, :legacy, account: account)
    actor = create(:user, account: account, role: :agent)
    service = Captain::RolloutService.new(assistant)
    service.pause!(reason: 'manager_pause', actor: actor)
    rollout = Captain::Rollout.for(assistant)
    pause = rollout.pause
    rollout.update!(percentage: 10, pause: { 'history' => [pause] })
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with('CAPTAIN_ROLLOUT_SUPPORT_WEBHOOK_URL', nil).and_return('https://support.example.test/events')
    allow(ENV).to receive(:fetch).with('CAPTAIN_ROLLOUT_SUPPORT_WEBHOOK_SECRET', nil).and_return('test-secret')
    captured = nil
    allow(SafeFetch).to receive(:fetch) { |_url, **options| captured = options }
    described_class.perform_now(rollout.id, pause['generation'])
    payload = JSON.parse(captured[:body])
    expect(payload).to include('event' => 'captain.rollout.paused', 'reason' => 'manager_pause')
    expect(payload.keys).to match_array(%w[event delivery_id account_id assistant_id reason at])
    expect(captured[:redirects_remaining]).to eq(0)
    expect(captured[:headers]['X-OneLink-Signature']).to start_with('sha256=')
  end
end
