require 'rails_helper'

RSpec.describe Crm::Deals::StageTransition do
  let(:account) { create(:account) }
  let(:pipeline) { create(:crm_pipeline, account: account) }
  let(:first_stage) { create(:crm_stage, account: account, pipeline: pipeline, position: 1, outcome: 'open') }
  let(:second_stage) { create(:crm_stage, account: account, pipeline: pipeline, position: 2, outcome: 'open') }
  let(:deal) { create(:crm_deal, account: account, pipeline: pipeline, stage: first_stage, position: 1) }

  before do
    Crm::StageVisits::Tracker.ensure_initial!(deal: deal, correlation_id: SecureRandom.uuid)
  end

  def build_transition(target_stage)
    context = described_class::Context.new(
      account: account,
      actor: nil,
      correlation_id: SecureRandom.uuid,
      deal: deal,
      params: { command_fingerprint: 'fp-1' },
      requested_position: nil,
      target_stage: target_stage
    )
    described_class.new(context)
  end

  it 'locks source and target stages in deterministic ascending stage_id order for both forward and backward moves' do
    locked_stage_ids = []
    allow(Crm::BoardPositioner).to receive(:normalize!) do |scope:|
      locked_stage_ids << scope.where_values_hash['stage_id']
    end
    allow(Crm::BoardPositioner).to receive(:place!) do |scope:, **|
      locked_stage_ids << scope.where_values_hash['stage_id']
    end

    low_id, high_id = [first_stage.id, second_stage.id].sort

    build_transition(second_stage).perform([])
    expect(locked_stage_ids).to eq([low_id, high_id])

    locked_stage_ids.clear
    build_transition(first_stage).perform([])
    expect(locked_stage_ids).to eq([low_id, high_id])
  end
end
