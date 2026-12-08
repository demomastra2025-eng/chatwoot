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

    it 'locks deals in strict id ASC order in BoardPositioner (QA R5 proactive)' do
      acc = create(:account)
      pipe = create(:crm_pipeline, account: acc)
      stage = create(:crm_stage, account: acc, pipeline: pipe, position: 1, outcome: 'open', default: true)
      deal_a = create(:crm_deal, account: acc, pipeline: pipe, stage: stage, position: 2)
      deal_b = create(:crm_deal, account: acc, pipeline: pipe, stage: stage, position: 1)

      lock_sqls = []
      callback = lambda do |_name, _start, _finish, _id, payload|
        lock_sqls << payload[:sql] if payload[:sql].include?('FOR NO KEY UPDATE') && payload[:sql].include?('"crm_deals"')
      end
      ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
        Crm::BoardPositioner.place!(scope: Crm::Deal.where(account: acc, stage: stage), record: deal_a, target_position: 1)
      end

      expect(lock_sqls.any? { |sql| sql.include?('ORDER BY "crm_deals"."id" ASC FOR NO KEY UPDATE') }).to be(true)
      expect(deal_a.reload.position).to eq(1)
      expect(deal_b.reload.position).to eq(2)
    end

    it 'does not deadlock when LinkService split races with Pipelines::UpdateService stage draft (QA R5 H1)' do
      acc = create(:account).tap { |r| r.enable_features!('crm_deals', 'scheduling') }
      pipe = create(:crm_pipeline, account: acc, default: true, appointment_automation: {
                      auto_create_deals: true, auto_create_from_calendar: true,
                      auto_create_from_calendar_enabled_at: 1.day.ago.iso8601, cardinality: 'appointment'
                    })
      Crm::Pipelines::DefaultStageBuilder.new(pipeline: pipe).perform
      stage_a = pipe.stages.find_by!(code: 'new')
      stage_b = create(:crm_stage, account: acc, pipeline: pipe, position: 2, outcome: 'open')
      contact = create(:contact, account: acc)
      deadlocks = []

      3.times do |idx|
        deal = create(:crm_deal, account: acc, pipeline: pipe, stage: stage_a, position: idx + 1)
        create(:crm_deal_contact, deal: deal, contact: contact, primary: true)
        create(:scheduling_appointment, account: acc, contact: contact, crm_deal: deal,
                                        starts_at: (idx + 1).hours.from_now, ends_at: (idx + 2).hours.from_now)
        appt = build(:scheduling_appointment, account: acc, contact: contact,
                                              starts_at: (idx + 10).hours.from_now, ends_at: (idx + 11).hours.from_now)
        ready = Queue.new
        go = Queue.new
        split_deal = nil

        t1 = Thread.new do
          ready << true
          go.pop
          split_deal = Crm::Appointments::LinkService.new(appointment: appt, params: { crm_deal_id: deal.id }).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        draft = {
          stages: pipe.stages.where(outcome: 'open').where.not(code: Crm::Stage::TECHNICAL_STAGE_CODES).order(:position, :id).map do |st|
            { id: st.id, name: st.id == stage_b.id ? "Stage #{idx}" : st.name, color: st.color, active: st.active, default: st.default }
          end,
          terminal_stages: pipe.stages.where(outcome: Crm::Stage::TERMINAL_OUTCOMES).map { |st| { id: st.id, name: st.name } }
        }
        t2 = Thread.new do
          ready << true
          go.pop
          Crm::Pipelines::UpdateService.new(pipeline: Crm::Pipeline.find(pipe.id), attributes: {}, stage_draft: draft).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        2.times { ready.pop }
        2.times { go << true }
        [t1, t2].each(&:join)
        expect(split_deal&.id).not_to eq(deal.id)
      end

      expect(deadlocks).to be_empty
    end

    it 'does not deadlock when BatchUpdateService races with TransitionService from unsorted stage (QA R5 H2)' do
      acc = create(:account).tap { |r| r.enable_features!('crm_deals') }
      pipe = create(:crm_pipeline, account: acc, default: true)
      Crm::Pipelines::DefaultStageBuilder.new(pipeline: pipe).perform
      unsorted = pipe.stages.find_by!(code: 'new')
      stage_b = pipe.stages.create!(account: acc, name: 'Booked', color: '#22c55e', position: 2, outcome: 'open')
      deadlocks = []

      3.times do |idx|
        deal = create(:crm_deal, account: acc, pipeline: pipe, stage: unsorted, position: idx + 1)
        ready = Queue.new
        go = Queue.new

        t1 = Thread.new do
          ready << true
          go.pop
          movable = pipe.stages.where(outcome: 'open').where.not(code: Crm::Stage::TECHNICAL_STAGE_CODES).order(:position, :id).map do |st|
            { id: st.id, name: st.id == stage_b.id ? "Booked #{idx}" : st.name, color: st.color, active: st.active, default: st.default }
          end
          terminals = pipe.stages.where(outcome: Crm::Stage::TERMINAL_OUTCOMES).map do |st|
            { id: st.id, name: st.name, closing_reason_options: st.closing_reason_options, closing_reason_required: st.closing_reason_required }
          end
          Crm::Stages::BatchUpdateService.new(
            pipeline: Crm::Pipeline.find(pipe.id), attributes: { stages: movable, terminal_stages: terminals }
          ).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        t2 = Thread.new do
          ready << true
          go.pop
          fresh = Crm::Deal.find(deal.id)
          Crm::Deals::TransitionService.new(
            account: acc, deal: fresh, params: { stage_id: stage_b.id, lock_version: fresh.lock_version }
          ).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        2.times { ready.pop }
        2.times { go << true }
        [t1, t2].each(&:join)
      end

      expect(deadlocks).to be_empty
    end

    it 'does not deadlock when AutoCreateFromChannelContactService races with cross-pipeline TransitionService (QA R5 H3)' do
      acc = create(:account).tap { |r| r.enable_features!('crm_deals') }
      pipe_a = create(:crm_pipeline, account: acc, name: 'Pipe A', position: 2, default: false, auto_create_deal_on_channel_contact: true)
      pipe_b = create(:crm_pipeline, account: acc, name: 'Pipe B', position: 1, default: true, auto_create_deal_on_channel_contact: true)
      Crm::Pipelines::DefaultStageBuilder.new(pipeline: pipe_a).perform
      Crm::Pipelines::DefaultStageBuilder.new(pipeline: pipe_b).perform
      stage_a = pipe_a.stages.find_by!(code: 'new')
      stage_b = pipe_b.stages.find_by!(code: 'new')
      inbox = create(:inbox, channel: create(:channel_api, account: acc), account: acc)
      deadlocks = []

      3.times do |idx|
        contact = create(:contact, account: acc)
        contact_inbox = create(:contact_inbox, contact: contact, inbox: inbox)
        deal = create(:crm_deal, account: acc, pipeline: pipe_a, stage: stage_a, position: idx + 1)
        ready = Queue.new
        go = Queue.new

        t1 = Thread.new do
          ready << true
          go.pop
          Crm::Deals::AutoCreateFromChannelContactService.new(contact_inbox: contact_inbox).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        t2 = Thread.new do
          ready << true
          go.pop
          fresh = Crm::Deal.find(deal.id)
          Crm::Deals::TransitionService.new(
            account: acc, deal: fresh, params: { stage_id: stage_b.id, lock_version: fresh.lock_version }
          ).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        2.times { ready.pop }
        2.times { go << true }
        [t1, t2].each(&:join)
      end

      expect(deadlocks).to be_empty
    end

    it 'does not deadlock when Pipelines::UpdateService reorder races with Deals::UpsertService (QA R5 H4)' do
      acc = create(:account).tap { |r| r.enable_features!('crm_deals') }
      pipe_a = create(:crm_pipeline, account: acc, name: 'Pipe A', position: 1, default: true)
      pipe_b = create(:crm_pipeline, account: acc, name: 'Pipe B', position: 2, default: false)
      Crm::Pipelines::DefaultStageBuilder.new(pipeline: pipe_a).perform
      Crm::Pipelines::DefaultStageBuilder.new(pipeline: pipe_b).perform
      stage_a = pipe_a.stages.find_by!(code: 'new')
      deadlocks = []

      3.times do |idx|
        contact = create(:contact, account: acc)
        order = idx.even? ? [pipe_b.id, pipe_a.id] : [pipe_a.id, pipe_b.id]
        ready = Queue.new
        go = Queue.new

        t1 = Thread.new do
          ready << true
          go.pop
          Crm::Pipelines::UpdateService.new(pipeline: Crm::Pipeline.find(pipe_b.id), attributes: {}, pipeline_order: order).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        t2 = Thread.new do
          ready << true
          go.pop
          Crm::Deals::UpsertService.new(
            account: acc,
            params: { title: "Deal #{idx}", pipeline_id: pipe_a.id, stage_id: stage_a.id, contact_id: contact.id }
          ).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        2.times { ready.pop }
        2.times { go << true }
        [t1, t2].each(&:join)
      end

      expect(deadlocks).to be_empty
    end

    it 'does not deadlock when StagesController#destroy deletes an empty stage during TransitionService (QA R5 H1b)' do
      acc = create(:account).tap { |r| r.enable_features!('crm_deals') }
      admin = create(:user, account: acc, role: :administrator)
      auth = admin.create_new_auth_token
      pipe = create(:crm_pipeline, account: acc, default: true)
      Crm::Pipelines::DefaultStageBuilder.new(pipeline: pipe).perform
      stage_a = pipe.stages.find_by!(code: 'new')
      stage_b = pipe.stages.create!(account: acc, name: 'Active', color: '#22c55e', position: 2, outcome: 'open')
      deadlocks = []

      3.times do |idx|
        empty_stage = pipe.stages.create!(account: acc, name: "Empty #{idx}", color: '#64748b', position: 3 + idx, outcome: 'open')
        deal = create(:crm_deal, account: acc, pipeline: pipe, stage: stage_a, position: idx + 1)
        ready = Queue.new
        go = Queue.new
        status = nil

        t1 = Thread.new do
          ready << true
          go.pop
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.delete("/api/v1/accounts/#{acc.id}/crm/stages/#{empty_stage.id}", headers: auth)
          status = session.response.status
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        t2 = Thread.new do
          ready << true
          go.pop
          fresh = Crm::Deal.find(deal.id)
          Crm::Deals::TransitionService.new(
            account: acc, deal: fresh, params: { stage_id: stage_b.id, lock_version: fresh.lock_version }
          ).perform
        rescue ActiveRecord::Deadlocked => e
          deadlocks << e
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end

        2.times { ready.pop }
        2.times { go << true }
        [t1, t2].each(&:join)
        expect(status).to eq(204)
        expect(Crm::Stage.exists?(empty_stage.id)).to be(false)
        expect(deal.reload.stage_id).to eq(stage_b.id)
      end

      expect(deadlocks).to be_empty
    end

    def capture_stage_lock_sql(&)
      queries = []
      cb = lambda do |_n, _s, _f, _id, payload|
        sql = payload[:sql].to_s
        queries << sql if sql.include?('"crm_stages"') && sql.include?('FOR UPDATE') && sql.start_with?('SELECT')
      end
      ActiveSupport::Notifications.subscribed(cb, 'sql.active_record', &)
      queries
    end

    def run_h2_concurrent_pairs(work_a, work_b)
      errors = []
      3.times do |idx|
        ready = Queue.new
        go = Queue.new
        threads = [work_a, work_b].map do |work|
          Thread.new do
            (ready << true) && go.pop
            work.call(idx)
          rescue StandardError => e
            errors << e
          ensure
            ActiveRecord::Base.connection_pool.release_connection
          end
        end
        2.times { ready.pop } && 2.times { go << true }
        threads.each(&:join)
      end
      errors
    end

    def build_draft_attrs(movable, unsorted, terminals, default_id:)
      {
        stages: movable.map { |st| { id: st.id, name: st.name, color: st.color, active: true, default: st.id == default_id } },
        technical_stage: { id: unsorted.id, active: unsorted.active },
        terminal_stages: terminals.map { |st| { id: st.id, name: st.name } }
      }
    end

    it 'emits pure ORDER BY crm_stages.id ASC FOR UPDATE across CRM stage mutations (QA R6 H2 SQL)' do
      acc = create(:account).tap { |r| r.enable_features!('crm_deals') }
      auth = create(:user, account: acc, role: :administrator).create_new_auth_token
      pipe = create(:crm_pipeline, account: acc, default: true)
      Crm::Pipelines::DefaultStageBuilder.new(pipeline: pipe).perform
      movable = pipe.stages.where(outcome: 'open').where.not(code: 'new').to_a
      movable << pipe.stages.create!(account: acc, name: 'Second', color: '#2563EB', outcome: 'open') if movable.size < 2
      unsorted = pipe.stages.find_by!(code: 'new')
      terminals = pipe.stages.where(outcome: %w[won lost]).to_a
      session = ActionDispatch::Integration::Session.new(Rails.application)

      batch_sql = capture_stage_lock_sql do
        Crm::Stages::BatchUpdateService.new(
          pipeline: pipe, attributes: build_draft_attrs(movable.reverse, unsorted, terminals, default_id: movable.first.id)
        ).perform
      end
      reorder_sql = capture_stage_lock_sql do
        session.patch("/api/v1/accounts/#{acc.id}/crm/pipelines/#{pipe.id}/reorder_stages",
                      params: { stage_ids: movable.map(&:id) }, headers: auth)
      end
      target = movable.find { |st| !st.reload.default? } || movable.last
      update_sql = capture_stage_lock_sql do
        session.patch("/api/v1/accounts/#{acc.id}/crm/stages/#{target.id}", params: { default: true }, headers: auth)
      end
      other = movable.find { |st| st.id != target.id }
      svc_sql = capture_stage_lock_sql do
        Crm::Pipelines::UpdateService.new(pipeline: pipe.reload, attributes: {}, auto_create_stage_id: other.id).perform
      end

      [batch_sql.first, reorder_sql.first, update_sql.first, svc_sql.first].each do |sql|
        expect(sql).to match(/ORDER BY "crm_stages"\."id" ASC FOR UPDATE/)
        expect(sql).not_to include('CASE')
      end
      expect(reorder_sql.first).not_to include("outcome' = 'open'")
    end

    it 'avoids deadlocks in BatchUpdateService when unsorted has larger ID or swapped normal stages race TransitionService (QA R6 H2a/b)' do
      acc = create(:account).tap { |r| r.enable_features!('crm_deals') }
      pipe = create(:crm_pipeline, account: acc, default: true)
      n1 = pipe.stages.create!(account: acc, name: 'Qualify', color: '#2563EB', position: 1, outcome: 'open', default: true)
      n2 = pipe.stages.create!(account: acc, name: 'Proposal', color: '#16A34A', position: 2, outcome: 'open')
      won = pipe.stages.create!(account: acc, name: 'Won', color: '#16A34A', position: 3, outcome: 'won')
      lost = pipe.stages.create!(account: acc, name: 'Lost', color: '#DC2626', position: 4, outcome: 'lost')
      unsorted = pipe.stages.create!(account: acc, name: 'Неразобранное', code: 'new', color: '#64748B', position: 0, outcome: 'open')
      deal = create(:crm_deal, account: acc, pipeline: pipe, stage: n1, position: 1)
      Crm::StageVisits::Tracker.ensure_initial!(deal: deal, correlation_id: SecureRandom.uuid)

      errors_a = run_h2_concurrent_pairs(
        lambda do |_idx|
          attrs = build_draft_attrs([n1, n2], unsorted, [won, lost], default_id: n1.id)
          Crm::Stages::BatchUpdateService.new(pipeline: Crm::Pipeline.find(pipe.id), attributes: attrs).perform
        end,
        lambda do |idx|
          fresh = Crm::Deal.find(deal.id)
          Crm::Deals::TransitionService.new(
            account: acc, deal: fresh, params: { stage_id: (idx.even? ? unsorted : n1).id, lock_version: fresh.lock_version }
          ).perform
        end
      )

      n2.update!(position: 1)
      n1.update!(position: 2)
      deal_b = create(:crm_deal, account: acc, pipeline: pipe, stage: n1, position: 1)
      Crm::StageVisits::Tracker.ensure_initial!(deal: deal_b, correlation_id: SecureRandom.uuid)

      errors_b = run_h2_concurrent_pairs(
        lambda do |idx|
          ordered = idx.even? ? [n2, n1] : [n1, n2]
          Crm::Stages::BatchUpdateService.new(
            pipeline: Crm::Pipeline.find(pipe.id), attributes: build_draft_attrs(ordered, unsorted, [won, lost], default_id: n1.id)
          ).perform
        end,
        lambda do |idx|
          fresh = Crm::Deal.find(deal_b.id)
          Crm::Deals::TransitionService.new(
            account: acc, deal: fresh, params: { stage_id: (idx.even? ? n2 : n1).id, lock_version: fresh.lock_version }
          ).perform
        end
      )

      expect(unsorted.id).to be > n1.id
      expect(errors_a).to be_empty
      expect(errors_b).to be_empty
    end

    it 'avoids deadlocks in reorder_stages and default-stage switch without draft against TransitionService (QA R6 H2c/d)' do
      acc = create(:account).tap { |r| r.enable_features!('crm_deals') }
      auth = create(:user, account: acc, role: :administrator).create_new_auth_token
      pipe = create(:crm_pipeline, account: acc, default: true)
      won = pipe.stages.create!(account: acc, name: 'Won', color: '#16A34A', position: 3, outcome: 'won')
      pipe.stages.create!(account: acc, name: 'Lost', color: '#DC2626', position: 4, outcome: 'lost')
      pipe.stages.create!(account: acc, name: 'Неразобранное', code: 'new', color: '#64748B', position: 0, outcome: 'open')
      m1 = pipe.stages.create!(account: acc, name: 'Open 1', color: '#2563EB', position: 1, outcome: 'open', default: false)
      m2 = pipe.stages.create!(account: acc, name: 'Open 2', color: '#0891B2', position: 2, outcome: 'open', default: true)

      errors_c = run_h2_concurrent_pairs(
        lambda do |idx|
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.patch("/api/v1/accounts/#{acc.id}/crm/pipelines/#{pipe.id}/reorder_stages",
                        params: { stage_ids: idx.even? ? [m2.id, m1.id] : [m1.id, m2.id] }, headers: auth)
          raise "HTTP #{session.response.status}" unless session.response.status == 200
        end,
        lambda do |idx|
          deal = create(:crm_deal, account: acc, pipeline: pipe, stage: m1, position: idx + 1)
          Crm::StageVisits::Tracker.ensure_initial!(deal: deal, correlation_id: SecureRandom.uuid)
          Crm::Deals::TransitionService.new(account: acc, deal: deal.reload, params: { stage_id: won.id, lock_version: deal.lock_version }).perform
        end
      )

      deal_d = create(:crm_deal, account: acc, pipeline: pipe, stage: m1, position: 10)
      Crm::StageVisits::Tracker.ensure_initial!(deal: deal_d, correlation_id: SecureRandom.uuid)
      errors_d = run_h2_concurrent_pairs(
        lambda do |idx|
          target_default = idx.even? ? m1 : m2
          if idx == 1
            session = ActionDispatch::Integration::Session.new(Rails.application)
            session.patch("/api/v1/accounts/#{acc.id}/crm/stages/#{target_default.id}", params: { default: true }, headers: auth)
            raise "HTTP #{session.response.status}" unless session.response.status == 200
          else
            Crm::Pipelines::UpdateService.new(pipeline: Crm::Pipeline.find(pipe.id), attributes: {}, auto_create_stage_id: target_default.id).perform
          end
        end,
        lambda do |idx|
          fresh = Crm::Deal.find(deal_d.id)
          Crm::Deals::TransitionService.new(
            account: acc, deal: fresh, params: { stage_id: (idx.even? ? m2 : m1).id, lock_version: fresh.lock_version }
          ).perform
        end
      )

      expect(won.id).to be < m1.id
      expect(errors_c).to be_empty
      expect(errors_d).to be_empty
    end
  end
end
