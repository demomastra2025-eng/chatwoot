require 'rails_helper'

RSpec.describe Captain::ShadowTraining::CaptureService do
  let(:author) { instance_double(Captain::Assistant, id: 12) }
  let(:lead) { instance_double(Captain::Assistant, id: 13) }

  it 'attributes a council draft to its actual author rather than the lead' do
    record = { 'result' => { 'agent' => { 'id' => author.id }, 'lead_agent_id' => lead.id } }
    expect(described_class.draft_assistant(record, [lead, author])).to eq(author)
  end

  it 'rejects an author outside the eligible account routing candidates' do
    record = { 'result' => { 'agent' => { 'id' => 99 } } }
    expect(described_class.draft_assistant(record, [author])).to be_nil
  end

  it 'does not guess an author for an unattributed multiagent draft' do
    expect(described_class.draft_assistant({ 'result' => {} }, [lead, author])).to be_nil
  end

  it 'does not reassign an unattributed ready draft after routing shrinks to one agent' do
    expect(described_class.draft_assistant({ 'result' => {} }, [author])).to be_nil
  end

  it 'skips capturing new shadow runs when the clinic monthly shadow budget is exceeded' do
    account = create(:account, shadow_training_settings: { mode: 'custom', percentage: 100, monthly_budget_usd: 1.0 })
    user = create(:user, account: account)
    conversation = create(:conversation, account: account)
    create(:message, conversation: conversation, sender: conversation.contact, content: 'Сколько стоит УЗИ?')
    human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: '15 000 тг')
    create(:llm_event, account: account, project_case_id: 'shadow_training',
                       event_name: 'llm.chat.complete', created_at: Time.current, estimated_cost: '2.0')

    expect { described_class.call(human) }.not_to change(Captain::ShadowTraining::Run, :count)
  end
end
