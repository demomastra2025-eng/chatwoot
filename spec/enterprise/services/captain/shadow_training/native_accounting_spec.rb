require 'rails_helper'

RSpec.describe 'Independent native shadow accounting integration' do
  let(:account) { create(:account) }
  let(:conversation) { create(:conversation, account: account) }

  before do
    allow(Llm::Config).to receive(:api_key).and_call_original
    allow(Llm::Config).to receive(:api_key).with('openrouter', account: account).and_return('synthetic-review-key')
    allow(Llm::Config).to receive(:api_base).and_call_original
    allow(Llm::Config).to receive(:api_base).with('openrouter', account: account).and_return('https://openrouter.example/api/v1')
    allow(Llm::DecisionChain).to receive(:models).with(:agent_routing).and_return(['perplexity/pplx-decider-v1.2'])
    stub_request(:post, 'https://openrouter.example/api/alpha/decisions').to_return(
      status: 200, body: {
        id: 'gen-shadow-review-synthetic', model: 'perplexity/pplx-decider-v1.2', provider: 'Perplexity',
        answers: { reason: { choice: 'prepare', confidence: 0.9 } },
        usage: { input_tokens: 100, output_tokens: 1, total_tokens: 101, cost: 0.0000042 }
      }.to_json
    )
  end

  [false, true].each do |subscriber|
    it "persists real Decider native cost in the account counter with subscriber=#{subscriber}" do
      Llm::EventSubscriber.install! if subscriber
      choice = Captain::ShadowTraining::Decider.decide(conversation, { message: 'Synthetic price request' },
                                                       { 'prepare' => 'Prepare', 'skip' => 'Skip' })
      expect(choice).to eq('prepare')
      rows = LlmEvent.where(account_id: account.id, event_name: 'llm.decision.complete')
      expect(rows.count).to eq(1)
      expect(rows.first.project_case_id).to eq('shadow_training')
      expect(rows.first.estimated_cost).to eq(BigDecimal('0.0000042'))
      expect(Captain::ShadowTraining::MonthlySpend.new(account).call[:usd]).to eq(BigDecimal('0.0000042'))
    ensure
      Llm::EventSubscriber.uninstall! if subscriber
    end
  end
end
