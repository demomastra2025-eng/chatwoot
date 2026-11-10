require 'rails_helper'

RSpec.describe Captain::ReplySuggestion::PrefetchJob do
  let(:account) { create(:account, internal_attributes: { captain_shadow_training: 'clinic' }) }
  let(:user) { create(:user, account: account) }
  let(:conversation) { create(:conversation, account: account, assignee: user) }
  let(:incoming) { create(:message, conversation: conversation, sender: conversation.contact, content: 'Цена услуги?') }

  it 'starts the existing generator silently once for a substantive incoming message' do
    service = instance_double(Captain::ReplySuggestion::StartService)
    expect(Captain::ShadowTraining::Decider).to receive(:substantive?).once.and_return(true)
    expect(Captain::ReplySuggestion::StartService).to receive(:new).once.and_return(service)
    expect(service).to receive(:perform).with(background: true)
    2.times { described_class.perform_now(incoming.id) }
  end

  it 'does not precompute after an operator has already replied' do
    message = incoming
    create(:message, conversation: conversation, sender: user, message_type: :outgoing)
    expect(Captain::ShadowTraining::Decider).not_to receive(:substantive?)
    described_class.perform_now(message.id)
  end

  it 'does not precompute for an auto-answering channel' do
    message = incoming
    allow(Message).to receive(:find_by).with(id: message.id).and_return(message)
    allow(message.conversation.inbox).to receive(:captain_auto_reply_allowed?).and_return(true)
    expect(Captain::ShadowTraining::Decider).not_to receive(:substantive?)
    described_class.perform_now(incoming.id)
  end
end
