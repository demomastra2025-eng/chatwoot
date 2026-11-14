# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Crm::PayloadBuilder do
  describe '.event' do
    it 'keeps the internal automation snapshot out of timeline payloads' do
      event = create(
        :crm_event,
        meta: {
          'changes' => { 'stage_id' => [1, 2] },
          'automation_matching_snapshot' => { 'matcher_data' => { 'private' => 'value' } }
        }
      )

      payload = described_class.event(event)

      expect(payload.fetch(:meta)).to eq('changes' => { 'stage_id' => [1, 2] })
    end

    it 'serializes actor details and safely handles nil or non-user actors' do
      account = create(:account)
      actor = create(:user, account: account, name: 'Manager A', email: 'manager-a@example.test')
      user_event = create(:crm_event, account: account, actor: actor, event_type: 'task_completed')
      system_event = create(:crm_event, account: account, actor: nil, actor_kind: 'System', event_type: 'task_updated')

      expect(described_class.event(user_event)).to include(
        actor_id: actor.id,
        actor_kind: 'User',
        actor: { id: actor.id, name: 'Manager A', email: 'manager-a@example.test' }
      )
      expect(described_class.event(system_event)).to include(
        actor_id: nil,
        actor_kind: 'System',
        actor: nil
      )

      opaque_actor = Object.new
      allow(system_event).to receive(:actor).and_return(opaque_actor)
      expect(described_class.event(system_event).fetch(:actor)).to be_nil
    end
  end

  describe '.task' do
    it 'serializes completed_by and cancelled_by alongside actor IDs' do
      account = create(:account)
      completer = create(:user, account: account, name: 'Verifier One', email: 'verifier@example.test')
      canceller = create(:user, account: account, name: 'Canceller Two', email: 'canceller@example.test')
      completed_task = create(:crm_task, account: account, completed_at: Time.current, completed_by: completer)
      cancelled_task = create(:crm_task, account: account, cancelled_at: Time.current, cancelled_by: canceller, cancellation_reason: 'Duplicate task')

      expect(described_class.task(completed_task)).to include(
        completed_by_id: completer.id,
        completed_by: { id: completer.id, name: 'Verifier One', email: 'verifier@example.test' },
        cancelled_by_id: nil,
        cancelled_by: nil
      )
      expect(described_class.task(cancelled_task)).to include(
        completed_by_id: nil,
        completed_by: nil,
        cancelled_by_id: canceller.id,
        cancelled_by: { id: canceller.id, name: 'Canceller Two', email: 'canceller@example.test' }
      )
    end
  end

  describe 'account-bound actors' do
    let(:account) { create(:account) }
    let(:foreign_actor) { create(:user, account: create(:account)) }

    it 'hides historical foreign users with and without preloaded memberships' do
      task = create(:crm_task, account: account)
      event = create(:crm_event, account: account, eventable: task)
      # rubocop:disable Rails/SkipsModelValidations -- Reproduces historical cross-account references.
      task.update_columns(completed_by_id: foreign_actor.id, cancelled_by_id: foreign_actor.id)
      allow(event).to receive(:readonly?).and_return(false)
      event.update_columns(actor_id: foreign_actor.id)
      # rubocop:enable Rails/SkipsModelValidations

      expect(described_class.task(task.reload)).to include(completed_by: nil, cancelled_by: nil)
      expect(described_class.event(event.reload)[:actor]).to be_nil
      loaded_task = Crm::Task.includes(completed_by: :account_users, cancelled_by: :account_users).find(task.id)
      loaded_event = Crm::Event.includes(actor: :account_users).find(event.id)
      expect(described_class.task(loaded_task)).to include(completed_by: nil, cancelled_by: nil)
      expect(described_class.event(loaded_event)[:actor]).to be_nil
    end

    it 'fails closed for missing accounts and invalid synthetic users' do
      actor = create(:user, account: account)
      expect(described_class.compact_account_user(actor, account_id: nil)).to be_nil
      expect(described_class.compact_account_user(nil, account_id: account.id)).to be_nil
      expect(described_class.compact_account_user(Object.new, account_id: account.id)).to be_nil
      double_actor = Struct.new(:id, :name, :email, :account_ids).new(1, 'Synthetic', 'synthetic@example.test', [account.id])
      expect(described_class.compact_account_user(double_actor, account_id: account.id)).to include(name: 'Synthetic')
      expect(described_class.compact_account_user(double_actor, account_id: account.id + 1)).to be_nil
    end
  end

  describe '.pipeline' do
    let(:account) { create(:account) }
    let(:pipeline) { create(:crm_pipeline, account: account) }
    let(:stage) { create(:crm_stage, account: account, pipeline: pipeline) }
    let(:other_stage) { create(:crm_stage, account: account, pipeline: pipeline) }

    before do
      account.enable_features!('communication_threads')
    end

    it 'keeps total deal counts separate from deal counts with a dialog context' do
      direct_conversation = create(:conversation, account: account)
      thread_conversation = create(:conversation, account: account)
      contact_conversation = create(:conversation, account: account)
      communication_thread = thread_conversation.refresh_communication_thread!

      create(:crm_deal, account: account, pipeline: pipeline, stage: stage,
                        originating_conversation: direct_conversation)
      create(:crm_deal, account: account, pipeline: pipeline, stage: stage,
                        originating_communication_thread: communication_thread)
      create(:crm_deal, account: account, pipeline: pipeline, stage: stage)
      create(:crm_deal, account: account, pipeline: pipeline, stage: stage,
                        originating_conversation: direct_conversation, archived_at: Time.current)

      contact_deal = create(:crm_deal, account: account, pipeline: pipeline, stage: other_stage)
      create(:crm_deal_contact, account: account, deal: contact_deal, contact: contact_conversation.contact)

      payload = described_class.pipeline(pipeline)
      stages_by_id = payload.fetch(:stages).index_by { |item| item[:id] }

      expect(payload).to include(
        deal_count: 4,
        dialog_deal_count: 3
      )
      expect(stages_by_id.fetch(stage.id)).to include(
        deal_count: 3,
        dialog_deal_count: 2
      )
      expect(stages_by_id.fetch(other_stage.id)).to include(
        deal_count: 1,
        dialog_deal_count: 1
      )
    end
  end
end
