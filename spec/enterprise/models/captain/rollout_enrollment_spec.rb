require 'rails_helper'

RSpec.describe Captain::RolloutEnrollment do
  let(:account) { create(:account) }
  let(:assistant) { create(:captain_assistant, :legacy, account: account) }
  let(:conversation) { create(:conversation, account: account) }
  let(:rollout) { Captain::Rollout.for(assistant) }

  before do
    graph = instance_double(Captain::AgentGraph, candidates: [assistant])
    allow(Captain::AgentGraph).to receive(:new).and_return(graph)
  end

  it 'never enrolls a quiet conversation midway after a stage increase' do
    row = described_class.for(conversation)
    rollout.update!(percentage: 100)
    expect(row.reload.live?(assistant)).to be false
  end

  it 'keeps a selected whole conversation on later steps and invalidates it permanently on pause' do
    rollout.update!(percentage: 100)
    row = described_class.for(conversation)
    expect(row.live?(assistant)).to be true
    Captain::RolloutService.new(assistant).pause!(reason: 'manager_pause')
    rollout.reload.update!(percentage: 100)
    expect(row.live?(assistant)).to be false
  end

  it 'does not reactivate a conversation after human takeover' do
    rollout.update!(percentage: 100)
    row = described_class.for(conversation)
    row.update!(human_owned: true)
    expect(row.live?(assistant)).to be false
  end

  it 'rejects a foreign agent' do
    row = described_class.for(conversation)
    expect(row.live?(create(:captain_assistant, :legacy))).to be false
  end

  it 'enrolls a pre-existing open conversation as live when rollout is at 100 percent and not paused' do
    old_conversation = create(:conversation, account: account, created_at: 3.days.ago)
    rollout.update!(percentage: 100, stage_started_at: 1.hour.ago, pause: {})
    row = described_class.for(old_conversation)
    expect(row.live?(assistant)).to be true
  end
end
