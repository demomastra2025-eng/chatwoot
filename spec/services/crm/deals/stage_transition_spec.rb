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

    it 'completes concurrent UndoTransitionService and ReorderService/TransitionService without deadlocks (QA R2 H2a)' do
      acc = create(:account)
      pipe = create(:crm_pipeline, account: acc)
      stage_a = create(:crm_stage, account: acc, pipeline: pipe, position: 1, outcome: 'open')
      stage_b = create(:crm_stage, account: acc, pipeline: pipe, position: 2, outcome: 'open')
      deal_a = create(:crm_deal, account: acc, pipeline: pipe, stage: stage_a, position: 1)
      deal_b = create(:crm_deal, account: acc, pipeline: pipe, stage: stage_b, position: 1)
      Crm::StageVisits::Tracker.ensure_initial!(deal: deal_a, correlation_id: SecureRandom.uuid)
      Crm::StageVisits::Tracker.ensure_initial!(deal: deal_b, correlation_id: SecureRandom.uuid)

      deadlocks = []
      5.times do
        d_a = deal_a.reload
        Crm::Deals::TransitionService.new(account: acc, deal: d_a, params: { stage_id: stage_b.id, lock_version: d_a.lock_version }).perform
        ready = Queue.new
        go = Queue.new
        t1 = Thread.new do
          ready << true
          go.pop
          fresh = Crm::Deal.find(deal_a.id)
          Crm::Deals::UndoTransitionService.new(account: acc, deal: fresh, actor: nil, params: { lock_version: fresh.lock_version }).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        rescue Crm::Error, ActiveRecord::StaleObjectError
          nil
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end
        t2 = Thread.new do
          ready << true
          go.pop
          fresh = Crm::Deal.find(deal_b.id)
          Crm::Deals::ReorderService.new(account: acc, deal: fresh, params: { position: 2, lock_version: fresh.lock_version }).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        rescue Crm::Error, ActiveRecord::StaleObjectError
          nil
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end
        2.times { ready.pop }
        2.times { go << true }
        [t1, t2].each(&:join)
        if deal_a.reload.stage_id != stage_a.id
          d_a = deal_a.reload
          Crm::Deals::TransitionService.new(account: acc, deal: d_a, params: { stage_id: stage_a.id, lock_version: d_a.lock_version }).perform
        end
      end

      expect(deadlocks).to be_empty
    end

    it 'aborts and retries in a fresh tx with updated ascending stage locks when deal stage changes mid-flight (QA R2 H2b)' do
      acc = create(:account)
      pipe = create(:crm_pipeline, account: acc)
      stage_a = create(:crm_stage, account: acc, pipeline: pipe, position: 1, outcome: 'open')
      stage_b = create(:crm_stage, account: acc, pipeline: pipe, position: 2, outcome: 'open')
      stage_c = create(:crm_stage, account: acc, pipeline: pipe, position: 3, outcome: 'open')
      deal_x = create(:crm_deal, account: acc, pipeline: pipe, stage: stage_a, position: 1)
      Crm::StageVisits::Tracker.ensure_initial!(deal: deal_x, correlation_id: SecureRandom.uuid)

      lock_calls = []
      original_lock_stages = described_class.method(:lock_stages!)
      injected = false

      allow(described_class).to receive(:lock_stages!) do |a, *ids|
        sorted = ids.flatten.compact.uniq.sort
        lock_calls << sorted
        result = original_lock_stages.call(a, *ids)
        if !injected && sorted == [stage_a.id, stage_c.id].sort
          injected = true
          # Simulate another connection moving deal_x from stage_a -> stage_b before deal_x.lock!
          Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do
              Crm::Deal.find(deal_x.id).update!(stage_id: stage_b.id)
            end
          end.join
        end
        result
      end

      locked_in_block = nil
      described_class.with_locked_deal(acc, Crm::Deal.find(deal_x.id), stage_c.id) do |locked|
        locked_in_block = locked
      end

      expect(lock_calls).to eq([[stage_a.id, stage_c.id].sort, [stage_b.id, stage_c.id].sort])
      expect(locked_in_block).to eq([stage_b.id, stage_c.id].sort)
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end

    it 'does not deadlock when LinkService splits a second appointment deal concurrently with ReorderService (QA R3 H1)' do
      acc = create(:account)
      acc.enable_features!('crm_deals', 'scheduling')
      pipe = create(:crm_pipeline, account: acc, appointment_automation: { auto_create_deals: true, cardinality: 'appointment' })
      stage_a = create(:crm_stage, account: acc, pipeline: pipe, position: 1, outcome: 'open', default: true)
      stage_b = create(:crm_stage, account: acc, pipeline: pipe, position: 2, outcome: 'open')
      contact = create(:contact, account: acc)
      source_deal = create(:crm_deal, account: acc, pipeline: pipe, stage: stage_b, position: 1)
      create(:crm_deal, account: acc, pipeline: pipe, stage: stage_b, position: 2)
      create(:crm_deal_contact, deal: source_deal, contact: contact, primary: true)
      create(:scheduling_appointment, account: acc, contact: contact, crm_deal: source_deal)
      deadlocks = []

      6.times do |idx|
        second_appt = build(:scheduling_appointment, account: acc, contact: contact, idempotency_key: "h1-split-#{idx}")
        ready = Queue.new
        go = Queue.new
        linked_deal = nil

        t1 = Thread.new do
          ready << true
          go.pop
          linked_deal = Crm::Appointments::LinkService.new(
            appointment: second_appt, params: { crm_deal_id: source_deal.id }
          ).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        t2 = Thread.new do
          ready << true
          go.pop
          fresh = Crm::Deal.find(source_deal.id)
          Crm::Deals::ReorderService.new(
            account: acc, deal: fresh, params: { position: fresh.position == 1 ? 2 : 1, lock_version: fresh.lock_version }
          ).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        rescue Crm::Error, ActiveRecord::StaleObjectError
          nil
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        2.times { ready.pop }
        2.times { go << true }
        [t1, t2].each(&:join)
        expect(linked_deal).to be_present
        expect(linked_deal.id).not_to eq(source_deal.id)
        expect(linked_deal.stage_id).to eq(stage_a.id)
      end

      expect(deadlocks).to be_empty
    end

    it 'enforces the 15-minute undo window by rejecting 20-minute-old transitions and allowing 14-minute ones (QA R3 M5)' do
      acc = create(:account)
      pipe = create(:crm_pipeline, account: acc)
      stage_a = create(:crm_stage, account: acc, pipeline: pipe, position: 1, outcome: 'open')
      stage_b = create(:crm_stage, account: acc, pipeline: pipe, position: 2, outcome: 'open')
      d_ok = create(:crm_deal, account: acc, pipeline: pipe, stage: stage_a, position: 1)
      d_expired = create(:crm_deal, account: acc, pipeline: pipe, stage: stage_a, position: 2)
      [d_ok, d_expired].each { |d| Crm::StageVisits::Tracker.ensure_initial!(deal: d, correlation_id: SecureRandom.uuid) }

      Crm::Deals::TransitionService.new(account: acc, deal: d_ok, params: { stage_id: stage_b.id, lock_version: d_ok.lock_version }).perform
      Crm::Deals::TransitionService.new(account: acc, deal: d_expired, params: { stage_id: stage_b.id, lock_version: d_expired.lock_version }).perform

      travel 14.minutes do
        reloaded = d_ok.reload
        undone = Crm::Deals::UndoTransitionService.new(
          account: acc, deal: reloaded, actor: nil, params: { lock_version: reloaded.lock_version }
        ).perform
        expect(undone.stage_id).to eq(stage_a.id)
      end

      travel 20.minutes do
        reloaded = d_expired.reload
        expect do
          Crm::Deals::UndoTransitionService.new(
            account: acc, deal: reloaded, actor: nil, params: { lock_version: reloaded.lock_version }
          ).perform
        end.to raise_error(Crm::Error) { |err| expect(err.code).to eq('DEAL_TRANSITION_NOT_UNDOABLE') }
        expect(d_expired.reload.stage_id).to eq(stage_b.id)
      end
    end

    it 'does not deadlock when LinkService races with manual Deal UpsertService on the same contact (QA R4 H1)' do
      acc = create(:account)
      acc.enable_features!('crm_deals', 'scheduling')
      Crm::Bootstrap::AccountService.new(account: acc).perform
      pipe = create(:crm_pipeline, account: acc, appointment_automation: {
                      auto_create_deals: true, auto_create_from_calendar: true,
                      auto_create_from_calendar_enabled_at: 1.day.ago.iso8601, cardinality: 'appointment'
                    })
      stage = create(:crm_stage, account: acc, pipeline: pipe, position: 1, outcome: 'open', default: true)
      contact = create(:contact, account: acc)
      deadlocks = []

      10.times do |idx|
        appt = build(:scheduling_appointment, account: acc, contact: contact, idempotency_key: "r4-h1-#{idx}")
        ready = Queue.new
        go = Queue.new
        linked_deal = nil
        manual_deal = nil

        t1 = Thread.new do
          ready << true
          go.pop
          linked_deal = Crm::Appointments::LinkService.new(
            appointment: appt, params: { crm_pipeline_id: pipe.id, crm_deal_selection: 'create' }
          ).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        t2 = Thread.new do
          ready << true
          go.pop
          manual_deal = Crm::Deals::UpsertService.new(
            account: acc,
            params: { pipeline_id: pipe.id, stage_id: stage.id, title: "Manual #{idx}",
                      contact_ids: [contact.id], primary_contact_id: contact.id }
          ).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        2.times { ready.pop }
        2.times { go << true }
        [t1, t2].each(&:join)
        expect(linked_deal).to be_present
        expect(manual_deal).to be_present
      end

      expect(deadlocks).to be_empty
    end

    it 'does not deadlock when AutomationService races with ReorderService on the same deal (QA R4 H2)' do
      acc = create(:account)
      acc.enable_features!('crm_deals', 'scheduling')
      pipe = create(:crm_pipeline, account: acc)
      stage_a = create(:crm_stage, account: acc, pipeline: pipe, position: 1, outcome: 'open', default: true)
      stage_b = create(:crm_stage, account: acc, pipeline: pipe, position: 2, outcome: 'open')
      pipe.update!(appointment_automation: {
                     enabled: true, rules: [{ 'stage_id' => stage_b.id, 'scope' => 'all', 'conditions' => ['scheduled'] }]
                   })
      contact = create(:contact, account: acc)
      deadlocks = []

      10.times do |idx|
        deal = create(:crm_deal, account: acc, pipeline: pipe, stage: stage_a, position: 1)
        create(:crm_deal, account: acc, pipeline: pipe, stage: stage_a, position: 2)
        create(:crm_deal_contact, deal: deal, contact: contact, primary: true)
        create(:scheduling_appointment, account: acc, contact: contact, crm_deal: deal, status: 'scheduled',
                                        starts_at: (idx + 2).hours.from_now, ends_at: (idx + 3).hours.from_now)
        ready = Queue.new
        go = Queue.new

        t1 = Thread.new do
          ready << true
          go.pop
          Crm::Appointments::AutomationService.new(deal: Crm::Deal.find(deal.id)).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        t2 = Thread.new do
          ready << true
          go.pop
          fresh = Crm::Deal.find(deal.id)
          Crm::Deals::ReorderService.new(account: acc, deal: fresh, params: { position: 2, lock_version: fresh.lock_version }).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        rescue Crm::Error, ActiveRecord::StaleObjectError
          nil
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        2.times { ready.pop }
        2.times { go << true }
        [t1, t2].each(&:join)
        expect(deal.reload.stage_id).to eq(stage_b.id)
      end

      expect(deadlocks).to be_empty
    end
  end
end
