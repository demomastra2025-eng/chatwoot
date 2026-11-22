# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Llm::Monitoring::RetentionEnforcer do
  describe '#call' do
    let(:account) { create(:account, captain_observability: { 'retention_days' => 30 }) }
    let(:user) { create(:user, account: account, role: :administrator) }
    let!(:old_event) { create(:llm_event, account: account, created_at: 45.days.ago) }
    let!(:old_transfer_event) do
      create(:llm_event, account: account, event_name: 'captain.agent.transfer', created_at: 60.days.ago)
    end
    let!(:recent_event) { create(:llm_event, account: account, created_at: 10.days.ago) }
    let!(:global_old_event) { create(:llm_event, account: nil, created_at: 120.days.ago) }
    let!(:old_annotation) { create(:llm_event_annotation, account: account, user: user, llm_event: old_event) }
    let!(:recent_annotation) { create(:llm_event_annotation, account: account, user: user, llm_event: recent_event) }
    let!(:old_usage_event) { create(:llm_usage_event, account: account, llm_event: old_event, occurred_at: old_event.created_at) }
    let!(:recent_usage_event) { create(:llm_usage_event, account: account, llm_event: recent_event, occurred_at: recent_event.created_at) }

    it 'keeps current Almaty month shadow cost evidence even when retention is shorter' do
      now = Time.utc(2026, 11, 30, 18)
      account.update!(captain_observability: { 'retention_days' => 7 })
      first_day = create(:llm_event, account: account, project_case_id: 'shadow_training', created_at: Time.utc(2026, 10, 31, 19))
      previous = create(:llm_event, account: account, project_case_id: 'shadow_training', created_at: Time.utc(2026, 10, 31, 18, 59))
      scope = LlmEvent.where(id: [first_day.id, previous.id])
      described_class.new(account_scope: Account.where(id: account.id), event_scope: scope, now: now).call
      expect(LlmEvent.exists?(first_day.id)).to be(true)
      expect(LlmEvent.exists?(previous.id)).to be(false)
      described_class.new(account_scope: Account.where(id: account.id), event_scope: scope, now: now + 1.day).call
      expect(LlmEvent.exists?(first_day.id)).to be(false)
      expect(LlmEvent.exists?(previous.id)).to be(false)
    end

    it 'preserves ledger-backed events on legacy schemas that cannot detach usage rows' do
      ActiveRecord::Base.connection.change_column_null(:llm_usage_events, :llm_event_id, false)
      LlmUsageEvent.reset_column_information
      scope = LlmEvent.where(id: [old_event.id, global_old_event.id])
      summary = described_class.new(account_scope: Account.where(id: account.id), event_scope: scope).call
      expect(summary[:deleted_events]).to eq(1)
      expect(old_event.reload).to be_present
      expect(old_usage_event.reload.llm_event_id).to eq(old_event.id)
      expect(old_annotation.reload).to be_present
      expect(LlmEvent.exists?(global_old_event.id)).to be(false)
    ensure
      LlmUsageEvent.reset_column_information
    end

    it 'ignores detached ledger rows when cached schema metadata still reports NOT NULL' do
      ActiveRecord::Base.connection.change_column_null(:llm_usage_events, :llm_event_id, true)
      LlmUsageEvent.reset_column_information
      create(:llm_usage_event, account: account, llm_event: nil)
      columns = LlmUsageEvent.columns_hash
      legacy_column = columns.fetch('llm_event_id').dup
      allow(legacy_column).to receive(:null).and_return(false)
      allow(LlmUsageEvent).to receive(:columns_hash).and_return(columns.merge('llm_event_id' => legacy_column))

      scope = LlmEvent.where(id: [old_event.id, global_old_event.id])
      summary = described_class.new(account_scope: Account.where(id: account.id), event_scope: scope).call

      expect(summary[:deleted_events]).to eq(1)
      expect(old_usage_event.reload.llm_event_id).to eq(old_event.id)
      expect(LlmEvent.exists?(global_old_event.id)).to be(false)
    ensure
      LlmUsageEvent.reset_column_information
    end

    it 'removes stale llm events and dependent annotations while preserving usage ledger and transfer report events' do
      connection = ActiveRecord::Base.connection
      connection.change_column_null(:llm_usage_events, :llm_event_id, true)
      LlmUsageEvent.reset_column_information
      summary = described_class.new(
        account_scope: Account.where(id: account.id),
        event_scope: LlmEvent.where(id: [old_event.id, old_transfer_event.id, recent_event.id, global_old_event.id]),
        now: Time.current
      ).call

      expect(summary).to include(
        processed_accounts: be >= 1,
        deleted_events: 2,
        deleted_annotations: 1
      )
      expect(LlmEvent.exists?(old_event.id)).to be(false)
      expect(LlmEvent.exists?(global_old_event.id)).to be(false)
      expect(LlmEvent.exists?(old_transfer_event.id)).to be(true)
      expect(LlmEvent.exists?(recent_event.id)).to be(true)
      expect(LlmEventAnnotation.exists?(old_annotation.id)).to be(false)
      expect(LlmEventAnnotation.exists?(recent_annotation.id)).to be(true)
      expect(LlmUsageEvent.exists?(old_usage_event.id)).to be(true)
      expect(old_usage_event.reload.llm_event_id).to be_nil
      expect(LlmUsageEvent.exists?(recent_usage_event.id)).to be(true)
    ensure
      LlmUsageEvent.reset_column_information
    end
  end
end
