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
end
