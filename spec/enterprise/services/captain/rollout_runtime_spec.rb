require 'rails_helper'

RSpec.describe Captain::RolloutRuntime do
  let(:account) { create(:account) }
  let(:assistant) { create(:captain_assistant, :legacy, account: account) }
  let(:conversation) { create(:conversation, account: account) }

  it 'uses quiet mode when no actor was selected' do
    expect(described_class.draft?(conversation, [])).to be true
  end

  it 'refuses mutating tools and queued sends for a quiet conversation' do
    expect { described_class.ensure_live!(conversation, assistant) }
      .to raise_error(Captain::Conversation::ControlGenerationStaleError, 'rollout_not_live')
  end

  it 'makes every council participant pass the enrollment gate' do
    other = create(:captain_assistant, :legacy, account: account)
    row = instance_double(Captain::RolloutEnrollment)
    allow(Captain::RolloutEnrollment).to receive(:for).with(conversation).and_return(row)
    allow(row).to receive(:live?).with(assistant).and_return(true)
    allow(row).to receive(:live?).with(other).and_return(false)
    expect(described_class.draft?(conversation, [assistant, other])).to be true
  end

  it 'marks automatic evidence only after a completed comparison' do
    run = instance_double(Captain::ShadowTraining::Run, status: 'awaiting_comparison')
    expect(Captain::RolloutService).not_to receive(:new)
    described_class.capture_shadow(run)
  end

  it 'does not count suggestion approval cards as completed bookings' do
    context = { state: { source: 'reply_suggestion' } }
    expect(Captain::RolloutService).not_to receive(:new)
    described_class.capture_booking(context, { 'label' => 'Booked' }, 'operation-key')
  end

  it 'records a supported critical semantic difference as a critical event' do
    service = instance_double(Captain::RolloutService)
    allow(Captain::RolloutService).to receive(:new).with(assistant).and_return(service)
    run = instance_double(Captain::ShadowTraining::Run, id: 9, assistant: assistant, conversation: conversation,
                                                        status: 'completed', comparison: { 'verdict' => 'discrepancy', 'severity' => 'critical' })
    expect(service).to receive(:record!).with(conversation: conversation, kind: 'critical', source_key: 'shadow:9')
    described_class.capture_shadow(run)
  end

  it 'treats historical categorized comparisons without severity as ordinary discrepancies' do
    service = instance_double(Captain::RolloutService)
    allow(Captain::RolloutService).to receive(:new).with(assistant).and_return(service)
    run = instance_double(Captain::ShadowTraining::Run, id: 10, assistant: assistant, conversation: conversation,
                                                        status: 'completed', comparison: { 'verdict' => 'discrepancy', 'category' => 'price' })
    expect(service).to receive(:record!).with(conversation: conversation, kind: 'discrepancy', source_key: 'shadow:10')
    described_class.capture_shadow(run)
  end

  it 'accepts categorized comparison contracts with optional severity' do
    comparison = { 'verdict' => 'discrepancy', 'category' => 'price', 'explanation' => 'Different price',
                   'discrepancies' => [{ 'description' => 'Different price', 'source_refs' => [] }], 'faq_candidates' => [] }
    expect(Captain::ShadowTraining::Comparison.validate!(comparison, facts: [])).to eq(comparison)
    expect(Captain::ShadowTraining::Comparison.validate!(comparison.merge('severity' => 'critical'), facts: []))
      .to include('severity' => 'critical')
  end

  it 'isolates a quiet draft from live routing fences before any action tool is called' do
    runtime = Captain::Assistant::AgentRunnerService.allocate
    runtime.instance_variable_set(:@conversation, conversation)
    graph = instance_double(Captain::AgentGraph)
    allow(graph).to receive(:find).with(assistant.id).and_return(assistant)
    agent_context = instance_double(Captain::AgentRunContext, graph: graph)
    allow(runtime).to receive_messages(graph_run?: true, agent_run_context: agent_context)
    allow(described_class).to receive(:draft?).with(conversation, [assistant]).and_return(true)
    context = { acting_assistant_id: assistant.id, state: { captain_response_fence: { routing_revision: 1 } } }
    expect(agent_context).to receive(:isolate_session!).with(context)
    runtime.send(:configure_rollout_mode, context)
    expect(context[:state][:source]).to eq('reply_suggestion')
    expect(context[:state]).not_to have_key(:captain_response_fence)
  end

  it 'blocks a queued council reply when any participant was paused' do
    other = create(:captain_assistant, :legacy, account: account)
    enrollment = instance_double(Captain::RolloutEnrollment)
    allow(Captain::RolloutEnrollment).to receive(:for).with(conversation).and_return(enrollment)
    allow(enrollment).to receive(:live?).with(assistant).and_return(true)
    allow(enrollment).to receive(:live?).with(other).and_return(false)
    message = instance_double(Message, account_id: account.id, sender_id: assistant.id, conversation: conversation,
                                       sender_type: 'Captain::Assistant', private?: false, status: 'sent', source_id: nil,
                                       content_attributes: { 'council_contributors' => [{ 'id' => other.id }] }, additional_attributes: {})
    expect(message).to receive(:update!).with(status: :failed, external_error: 'AI paused')
    expect(described_class.block_message?(message)).to be true
  end
end
