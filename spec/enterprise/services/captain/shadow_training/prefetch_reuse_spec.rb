require 'rails_helper'

RSpec.describe Captain::ShadowTraining::RunJob do
  let(:account) { create(:account, shadow_training_settings: { mode: 'maintenance' }) }
  let(:user) { create(:user, account: account) }
  let(:conversation) { create(:conversation, account: account) }
  let!(:inbound) { create(:message, conversation: conversation, sender: conversation.contact, content: 'Цена?') }
  let!(:assistant) { create(:captain_assistant, account: account) }
  let(:human) { create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: '1000') }
  let(:run) do
    Captain::ShadowTraining::Run.create!(account: account, conversation: conversation, user: user,
                                         inbound_message: inbound, human_message: human, human_reply: human.content,
                                         snapshot: { 'mode' => 'test', 'history' => [], 'limitations' => [] })
  end

  before do
    inbound.update!(shadow_training_prefetch_request_id: 'synthetic-request')
    expect(Captain::ShadowTraining::Generator).not_to receive(:new)
  end

  it 'waits for existing generation instead of generating twice' do
    allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('synthetic-request').and_return('status' => 'running')
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('awaiting_comparison')
    expect(run.error_code).to eq('prefetch_pending')
  end

  it 'reuses a successful late draft with history pinned before the human reply' do
    human
    allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('synthetic-request').and_return(
      'id' => 'synthetic-request', 'status' => 'draft', 'account_id' => account.id, 'conversation_id' => conversation.id,
      'based_on_message_id' => inbound.id, 'last_message_id' => inbound.id, 'history_cutoff' => true, 'finished_at' => 1.minute.from_now.iso8601,
      'result' => { 'message' => '1000', 'agent' => { 'id' => assistant.id } }
    )
    allow(Captain::ShadowTraining::Decider).to receive(:compare).and_return('verdict' => 'equivalent')
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('completed')
    expect(run.shadow_reply).to eq('1000')
  end

  it 'does not pay for another generator after prefetch fails' do
    allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('synthetic-request').and_return('status' => 'failed')
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('skipped')
    expect(run.error_code).to eq('prefetch_unavailable_without_regeneration')
  end
end
