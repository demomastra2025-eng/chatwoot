# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::ShadowTraining::Routing do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 100 }) }
  let(:user) { create(:user, account: account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, assignee: user) }
  let!(:agent_a) do
    create(:captain_assistant, account: account, name: 'Doctors', description: 'Doctor visits', routing_description: 'Doctor visits')
  end
  let!(:agent_b) do
    create(:captain_assistant, account: account, name: 'Labs', description: 'Lab tests', routing_description: 'Lab tests')
  end
  let!(:inbound) { create(:message, conversation: conversation, sender: conversation.contact, content: 'Сколько стоит приём?') }
  let!(:human) { create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: '10000 тг') }

  def build_run(current_assistant_id: nil)
    rows = [agent_a, agent_b].map { |assistant| { 'id' => assistant.id, 'label' => assistant.name, 'card' => assistant.routing_description } }
    Captain::ShadowTraining::Run.create!(
      account: account, conversation: conversation, user: user,
      inbound_message: inbound, human_message: human, human_reply: human.content,
      snapshot: {
        'mode' => 'canonical_prompt_without_tools',
        'limitations' => [],
        'history' => [{ 'role' => 'user', 'content' => inbound.content, 'message_id' => inbound.id }],
        'current_assistant_id' => current_assistant_id,
        'routing_agents' => rows,
        'agent_contexts' => {},
        'facts' => []
      }
    )
  end

  it 'reuses a cached routing decision for the same message without calling DecisionRouter again' do
    run = build_run
    decision = Captain::Runtime::DecisionRouter::Decision.new(kind: 'agent', agent_ids: [agent_b.id])
    described_class.cache_decision!(
      account_id: account.id, conversation_id: conversation.id, message_id: inbound.id,
      candidate_ids: [agent_a.id, agent_b.id], current_assistant_id: nil, decision: decision
    )

    expect(Captain::Runtime::DecisionRouter).not_to receive(:new)
    actor, reason = described_class.select(run)
    expect(actor).to eq(agent_b)
    expect(reason).to be_nil
  end

  it 're-runs DecisionRouter if candidate agents or current assistant changed since caching' do
    run = build_run(current_assistant_id: agent_a.id)
    stale_decision = Captain::Runtime::DecisionRouter::Decision.new(kind: 'agent', agent_ids: [agent_b.id])
    described_class.cache_decision!(
      account_id: account.id, conversation_id: conversation.id, message_id: inbound.id,
      candidate_ids: [agent_a.id, agent_b.id], current_assistant_id: nil, decision: stale_decision
    )

    router = instance_double(Captain::Runtime::DecisionRouter)
    fresh_decision = Captain::Runtime::DecisionRouter::Decision.new(kind: 'stay', agent_ids: [agent_a.id])
    expect(Captain::Runtime::DecisionRouter).to receive(:new).once.and_return(router)
    expect(router).to receive(:decide).once.and_return(fresh_decision)

    actor, reason = described_class.select(run)
    expect(actor).to eq(agent_a)
    expect(reason).to be_nil
  end
end
