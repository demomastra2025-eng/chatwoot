require 'rails_helper'

RSpec.describe Captain::ShadowTraining::Decider do
  ['спасибо', 'спасибо большое', 'рахмет', 'рақмет', 'ок', '👍', '😊'].each do |text|
    it "filters #{text} without model tokens" do
      expect(Llm::DecisionChain).not_to receive(:decide)
      expect(described_class.substantive?(instance_double(Message, content: text))).to be(false)
    end
  end

  it 'sends a substantive question to the bounded native decision stack' do
    account = create(:account)
    conversation = create(:conversation, account: account)
    message = create(:message, conversation: conversation, content: 'Спасибо, сколько стоит консультация?')
    expect(Llm::DecisionChain).to receive(:decide).with(hash_including(feature: :agent_routing, total_timeout: 6.5))
                                                  .and_return(Llm::DecisionChain::Result.new(choice: 'prepare'))
    expect(described_class.substantive?(message)).to be(true)
  end

  it 'does not swallow a short follow-up question when the decider falsely returns skip' do
    account = create(:account)
    conversation = create(:conversation, account: account)
    message = create(:message, conversation: conversation, content: 'Уточнили?')
    expect(Llm::DecisionChain).to receive(:decide).and_return(Llm::DecisionChain::Result.new(choice: 'skip'))
    expect(described_class.substantive?(message)).to be(true)
  end

  { 'critical_rules' => %w[discrepancy rules critical],
    'price' => %w[discrepancy price normal],
    'uncertain' => %w[uncertain uncertain normal],
    'equivalent' => %w[equivalent equivalent normal] }.each do |choice, expected|
    it "preserves rollout severity for #{choice}" do
      run = instance_double(Captain::ShadowTraining::Run,
                            snapshot: { 'history' => ['Question'] },
                            shadow_reply: 'AI reply', human_reply: 'Human reply', conversation: nil)
      allow(Captain::ShadowTraining::DataScope).to receive(:with).with(run).and_yield
      allow(described_class).to receive(:decide).and_return(choice)
      result = described_class.compare(run)
      expect(result.values_at('verdict', 'category', 'severity')).to eq(expected)
      expect { Captain::ShadowTraining::Comparison.validate!(result, facts: []) }.not_to raise_error
    end
  end
end
