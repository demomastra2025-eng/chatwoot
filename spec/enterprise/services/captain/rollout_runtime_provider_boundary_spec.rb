require 'rails_helper'

RSpec.describe Captain::RolloutRuntime, type: :service do
  # Exercises the queued-send entry point, including the follow-up guard.

  it 'does not call a provider after pause completed while the job was waiting' do
    account = create(:account)
    assistant = create(:captain_assistant, :legacy, account: account)
    conversation = create(:conversation, account: account)
    rollout = Captain::Rollout.for(assistant)
    rollout.update!(percentage: 100)
    Captain::RolloutEnrollment.create!(account_id: account.id, conversation_id: conversation.id,
                                       cohort: { assistant.id.to_s => { selected: true, generation: rollout.generation, percentage: 100 } })
    message = create(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                               sender: assistant, private: false, message_type: :outgoing)
    allow(Captain::Conversation::FollowUpDispatchGuard).to receive(:with_provider_boundary) do |_message, &block|
      Captain::RolloutService.new(assistant).pause!(reason: 'manager_pause')
      expect(Captain::Rollout.for(assistant).percentage).to eq(0)
      block.call
    end
    job = SendReplyJob.new
    expect(job).not_to receive(:dispatch_message)
    job.perform(message.id)
  end

  it 'dispatches a grandfathered 100 percent assistant reply on a pre-existing open conversation without AI paused failure' do
    account = create(:account)
    assistant = create(:captain_assistant, :legacy, account: account, active: true, usage_mode: 'external_agent')
    conversation = create(:conversation, account: account, status: :pending, created_at: 5.days.ago)
    create(:captain_inbox, inbox: conversation.inbox, ai_enabled: true)
    Captain::Rollout.for(assistant).update!(percentage: 100, stage_started_at: assistant.created_at, pause: {})
    message = create(:message, account: account, inbox: conversation.inbox, conversation: conversation,
                               sender: assistant, private: false, message_type: :outgoing)

    expect(described_class.draft?(conversation, [assistant])).to be false
    expect(described_class.block_message?(message)).to be false

    job = SendReplyJob.new
    tx_before = ActiveRecord::Base.connection.open_transactions
    tx_during_io = nil
    expect(job).to receive(:dispatch_message).with(message) do
      tx_during_io = ActiveRecord::Base.connection.open_transactions
      true
    end
    job.perform(message.id)
    expect(tx_during_io).to eq(tx_before)
    expect(message.reload.status).not_to eq('failed')
    expect(message.external_error).to be_nil
  end
end
