require 'rails_helper'

RSpec.describe 'Native shadow capture' do
  def capture(content = 'Цена услуги?')
    account = create(:account, custom_attributes: { plan_tariff: 'text_call' },
                               shadow_training_settings: { mode: 'custom', percentage: 100 })
    user = create(:user, account: account)
    conversation = create(:conversation, account: account)
    create(:captain_assistant, account: account)
    create(:message, conversation: conversation, sender: conversation.contact, content: content)
    human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: '1000 тенге')
    Captain::ShadowTraining::CaptureService.call(human)
  end

  it 'analyzes an explicitly enabled non-AI tariff without enabling customer AI or requiring a local judge' do
    run = capture
    expect(run.comparison['source']).to eq('shadow_capture')
    expect(Captain::ShadowTraining::LocalJudge).not_to receive(:new)
    allow(Llm::SafetyPolicy).to receive(:check!)
    expect(Llm::Runtime).to receive(:chat).once.and_return(Struct.new(:content).new({ 'response' => '1000 тенге' }))
    expect(Llm::DecisionChain).to receive(:decide).twice.and_return(
      Llm::DecisionChain::Result.new(choice: 'prepare'), Llm::DecisionChain::Result.new(choice: 'equivalent')
    )
    run.update!(status: 'pending_routing')
    Captain::ShadowTraining::RunJob.perform_now(run.id)
    expect(run.reload.status).to eq('pending_routing')
    Captain::ShadowTraining::RunJob.perform_now(run.id, resume: true)
    expect(run.reload.status).to eq('completed')
    expect(run.comparison['verdict']).to eq('equivalent')
    expect(run.account.reload.custom_attributes['plan_tariff']).to eq('text_call')
  end

  it 'skips a closing turn without paying for either classifier or generator' do
    run = capture('Спасибо')
    expect(Llm::DecisionChain).not_to receive(:decide)
    expect(Llm::Runtime).not_to receive(:chat)
    Captain::ShadowTraining::RunJob.perform_now(run.id)
    expect(run.reload.status).to eq('skipped')
    expect(run.error_code).to eq('non_substantive')
  end

  it 'retains retryable state when the substantive gate exhausts its providers' do
    run = capture
    expect(Llm::DecisionChain).to receive(:decide).and_raise(Llm::DecisionChain::ExhaustedError.new(feature: :agent_routing, attempts: []))
    expect(Llm::Runtime).not_to receive(:chat)
    Captain::ShadowTraining::RunJob.perform_now(run.id)
    expect(run.reload.status).to eq('awaiting_comparison')
    expect(run.error_code).to eq('semantic_gate_unavailable')
    expect(run.execution_token).to be_present
  end

  it 'honors a later explicit zero-percent setting before making any model call' do
    run = capture
    run.account.update!(shadow_training_settings: { mode: 'off' })
    expect(Llm::DecisionChain).not_to receive(:decide)
    expect(Llm::Runtime).not_to receive(:chat)
    Captain::ShadowTraining::RunJob.perform_now(run.id)
    expect(run.reload.status).to eq('skipped')
    expect(run.error_code).to eq('no_longer_eligible')
  end
end
