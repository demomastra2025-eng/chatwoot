require 'rails_helper'

RSpec.describe Conversations::BotHandoff do
  let(:conversation) { create(:conversation, status: :pending) }
  let(:event_type) { Events::Types::CONVERSATION_BOT_HANDOFF }

  def create_incoming(content = 'Public client text', **)
    create(:message, conversation: conversation, inbox: conversation.inbox, account: conversation.account,
                     message_type: :incoming, sender: conversation.contact, content: content, skip_runtime_events: true, **)
  end

  it 'dispatches only after the outer transaction commits with the captured generation' do
    anchor = create_incoming
    allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original

    Conversation.transaction(requires_new: true) do
      expect(conversation.bot_handoff!).to eq(:applied)
      expect(Rails.configuration.dispatcher).not_to have_received(:dispatch).with(event_type, anything, anything)
    end

    generation = conversation.status_transitions.maximum(:id)
    expect(Rails.configuration.dispatcher).to have_received(:dispatch).with(
      event_type, anything, hash_including(conversation: conversation, handoff_generation: generation)
    ).once
    expect(described_class.new(conversation).webhook_payload(generation)).to include(anchor_inbound_message_id: anchor.id)
  end

  it 'does not dispatch for an outer rollback' do
    create_incoming
    allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original

    Conversation.transaction(requires_new: true) do
      conversation.bot_handoff!
      raise ActiveRecord::Rollback
    end

    expect(conversation.reload).to be_pending
    expect(Rails.configuration.dispatcher).not_to have_received(:dispatch).with(event_type, anything, anything)
  end

  it 'issues a greater generation on a second committed handoff' do
    create_incoming
    conversation.bot_handoff!
    first_generation = conversation.status_transitions.maximum(:id)

    Conversations::StatusTransitionService.new(conversation: conversation, params: { status: 'pending' }).perform
    conversation.bot_handoff!
    second_generation = conversation.status_transitions.maximum(:id)

    expect(second_generation).to be > first_generation
    query = described_class.new(conversation.reload)
    expect(query.snapshot(first_generation, after_id: 0, message_id: 0)).to eq(active: false)
    expect(query.snapshot(second_generation, after_id: 0, message_id: 0)).to include(active: true)
  end

  it 'provides a system handoff with no inbound message or reason' do
    conversation.bot_handoff!
    generation = conversation.status_transitions.maximum(:id)

    expect(described_class.new(conversation).webhook_payload(generation)).to include(
      last_inbound_message: nil, anchor_inbound_message_id: nil, handoff_source: 'system', handoff_reason: nil
    )
  end
end
