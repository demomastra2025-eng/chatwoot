require 'rails_helper'

RSpec.describe Integrations::Medelement::ScheduledSyncJob do
  let(:account) { create(:account) }
  let(:hook) { create(:integrations_hook, :medelement, account: account, status: 'enabled') }
  let(:launcher) { instance_double(Integrations::Medelement::ScheduledSyncLauncher, perform: true) }

  before do
    account.enable_features!('scheduling')
    allow(Integrations::Medelement::ScheduledSyncLauncher).to receive(:new).and_return(launcher)
  end

  it 'dispatches enabled hook phases through the durable launcher' do
    described_class.perform_now(hook.id, %w[receptions])

    expect(Integrations::Medelement::ScheduledSyncLauncher).to have_received(:new).with(
      hook: hook,
      phases: %w[receptions]
    )
    expect(launcher).to have_received(:perform)
  end

  it 'does not dispatch a disabled hook' do
    hook.update!(status: 'disabled')

    described_class.perform_now(hook.id, %w[receptions])

    expect(Integrations::Medelement::ScheduledSyncLauncher).not_to have_received(:new)
  end

  it 'clears the near-retry dedupe guard and launches near-only schedules when near_only is true' do
    allow(Integrations::Medelement::SchedulesSyncService).to receive(:clear_near_retry_dedupe!)

    described_class.perform_now(hook.id, %w[schedules], near_only: true)

    expect(Integrations::Medelement::SchedulesSyncService).to have_received(:clear_near_retry_dedupe!).with(hook: hook)
    expect(Integrations::Medelement::ScheduledSyncLauncher).to have_received(:new).with(
      hook: hook,
      phases: %w[schedules],
      schedules_near_only: true
    )
    expect(launcher).to have_received(:perform)
  end
end
