require 'rails_helper'

RSpec.describe Captain::WorkspaceHandoffPendingJob do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }

  it 'hands off pending conversations in the requested workspace once and keeps them system-attributed' do
    actor = create(:user, account: account, role: :administrator)
    pending = create(:conversation, account: account, inbox: inbox, status: :pending)
    resolved = create(:conversation, account: account, inbox: inbox, status: :resolved)
    foreign = create(:conversation, status: :pending)
    Captain::AccountSettings.new(account).sync_ai_enabled!(false)

    2.times { described_class.perform_now(account.id, actor.id) }

    expect([pending.reload.status, resolved.reload.status, foreign.reload.status]).to eq(%w[open resolved pending])
    transitions = pending.status_transitions.where(from_status: 'pending', to_status: 'open')
    expect(transitions.size).to eq(1)
    expect(transitions.first).to have_attributes(source: 'system', actor: nil)
    expect(transitions.first.metadata).to include('trigger' => 'workspace_ai_disabled', 'requested_by_user_id' => actor.id)
  end

  it 'leaves pending conversations alone if the workspace was re-enabled' do
    Captain::AccountSettings.new(account).sync_ai_enabled!(false)
    pending = create(:conversation, account: account, inbox: inbox, status: :pending)
    Captain::AccountSettings.new(account).sync_ai_enabled!(true)

    expect { described_class.perform_now(account.id) }.not_to(change { pending.reload.status })
  end

  it 'skips orphaned, deleting-inbox, and invalid conversations and hands off valid ones' do
    deleting_inbox = create(:inbox, account: account)
    orphaned = create(:conversation, account: account, inbox: inbox, status: :pending)
    deleting = create(:conversation, account: account, inbox: deleting_inbox, status: :pending)
    invalid = create(:conversation, account: account, inbox: inbox, status: :pending)
    valid = create(:conversation, account: account, inbox: inbox, status: :pending)
    orphaned.update_columns(contact_inbox_id: nil) # rubocop:disable Rails/SkipsModelValidations
    deleting_inbox.update_columns(deleting_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    Captain::AccountSettings.new(account).sync_ai_enabled!(false)

    failing_service = instance_double(Captain::Conversation::ControlService)
    allow(failing_service).to receive(:handoff!).and_raise(ActiveRecord::RecordInvalid, invalid)
    allow(Captain::Conversation::ControlService).to receive(:new).and_call_original
    allow(Captain::Conversation::ControlService).to receive(:new).with(invalid, anything).and_return(failing_service)
    allow(Rails.logger).to receive(:warn)

    described_class.perform_now(account.id)

    expect([orphaned, deleting, invalid, valid].map { |conversation| conversation.reload.status }).to eq(%w[pending pending pending open])
    expect(Rails.logger).to have_received(:warn).with(/conversation=#{invalid.id}/)
  end
end
