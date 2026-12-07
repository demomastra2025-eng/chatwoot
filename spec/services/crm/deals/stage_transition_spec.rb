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

  describe 'concurrent cross-stage transitions on real PostgreSQL (H4)' do
    self.use_transactional_tests = false

    it 'completes simultaneous A->B and B->A TransitionService calls without PostgreSQL deadlocks' do
      acc = create(:account)
      pipe = create(:crm_pipeline, account: acc)
      stage_a = create(:crm_stage, account: acc, pipeline: pipe, position: 1, outcome: 'open')
      stage_b = create(:crm_stage, account: acc, pipeline: pipe, position: 2, outcome: 'open')
      deal_a = create(:crm_deal, account: acc, pipeline: pipe, stage: stage_a, position: 1)
      deal_b = create(:crm_deal, account: acc, pipeline: pipe, stage: stage_b, position: 1)
      Crm::StageVisits::Tracker.ensure_initial!(deal: deal_a, correlation_id: SecureRandom.uuid)
      Crm::StageVisits::Tracker.ensure_initial!(deal: deal_b, correlation_id: SecureRandom.uuid)

      errors = []
      5.times do |round|
        target_for_a, target_for_b = round.even? ? [stage_b, stage_a] : [stage_a, stage_b]
        ready = Queue.new
        go = Queue.new
        threads = [[deal_a, target_for_a], [deal_b, target_for_b]].map do |d, target|
          Thread.new do
            ready << true
            go.pop
            fresh_deal = Crm::Deal.find(d.id)
            Crm::Deals::TransitionService.new(
              account: acc, deal: fresh_deal, params: { stage_id: target.id, lock_version: fresh_deal.lock_version }
            ).perform
          rescue StandardError => e
            errors << e
          ensure
            ActiveRecord::Base.connection_pool.release_connection
          end
        end
        2.times { ready.pop }
        2.times { go << true }
        threads.each(&:join)
      end

      expect(errors).to be_empty
      expect(deal_a.reload.stage_id).to eq(stage_b.id)
      expect(deal_b.reload.stage_id).to eq(stage_a.id)
    end
  end
end
