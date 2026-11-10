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
end
