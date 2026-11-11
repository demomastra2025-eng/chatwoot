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
end
