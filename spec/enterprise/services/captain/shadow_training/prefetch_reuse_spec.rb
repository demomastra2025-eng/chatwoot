require 'rails_helper'

RSpec.describe Captain::ShadowTraining::RunJob do # rubocop:disable RSpec/SpecFilePathFormat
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
    allow(Captain::ShadowTraining::Generator).to receive(:new).and_raise('Unexpected shadow regeneration')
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

  it 'uses another exact pre-human draft when the pinned prefetch failed' do
    human
    available = {
      'id' => 'successful-request', 'status' => 'draft', 'account_id' => account.id, 'conversation_id' => conversation.id,
      'based_on_message_id' => inbound.id, 'last_message_id' => inbound.id, 'history_cutoff' => true,
      'result' => { 'message' => '1000', 'agent' => { 'id' => assistant.id } }
    }
    allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('synthetic-request').and_return('status' => 'failed')
    allow(Captain::ReplySuggestion::RequestStore).to receive(:latest_id).with(account.id, user.id, conversation.id).and_return(available['id'])
    allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with(available['id']).and_return(available)
    allow(Captain::ShadowTraining::Decider).to receive(:compare).and_return('verdict' => 'equivalent')

    described_class.perform_now(run.id)

    expect(run.reload).to have_attributes(status: 'completed', error_code: nil, shadow_reply: '1000')
  end

  it 'does not pay for another generator after prefetch fails' do
    allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('synthetic-request').and_return('status' => 'failed')
    described_class.perform_now(run.id)
    expect(run.reload.status).to eq('skipped')
    expect(run.error_code).to eq('prefetch_unavailable_without_regeneration')
  end

  it 'adopts an assignee BackgroundDraft in CaptureService when another operator replies' do
    account.update!(shadow_training_settings: { mode: 'custom', percentage: 100 })
    other_operator = create(:user, account: account)
    conv = create(:conversation, account: account, assignee: user).reload
    msg_in = create(:message, conversation: conv, sender: conv.contact, content: 'Какая цена?')
    msg_out = create(:message, conversation: conv, sender: other_operator, message_type: :outgoing, content: '5000 тг').reload
    draft_record = {
      'id' => 'bg-draft-1', 'status' => 'draft', 'account_id' => account.id, 'conversation_id' => conv.id,
      'based_on_message_id' => msg_in.id, 'last_message_id' => msg_in.id, 'history_cutoff' => true,
      'result' => { 'message' => 'Цена 5000 тг', 'agent' => { 'id' => assistant.id } }
    }
    allow(Captain::ReplySuggestion::BackgroundDraft).to receive(:read).with(conv, other_operator.id).and_return(nil)
    allow(Captain::ReplySuggestion::BackgroundDraft).to receive(:read).with(conv, user.id).and_return('record' => draft_record)
    allow(described_class).to receive(:perform_later)

    captured_run = Captain::ShadowTraining::CaptureService.call(msg_out)
    expect(captured_run.shadow_reply).to eq('Цена 5000 тг')
    expect(captured_run.comparison['source']).to eq('background_draft')
  end

  it 'treats Redis errors reading assignee BackgroundDraft as a cache miss and still captures the run' do
    account.update!(shadow_training_settings: { mode: 'custom', percentage: 100 })
    conv = create(:conversation, account: account, assignee: user).reload
    create(:message, conversation: conv, sender: conv.contact, content: 'Какая цена?')
    msg_out = Message.create!(
      account: account,
      inbox: conv.inbox,
      conversation: conv,
      message_type: :outgoing,
      content: '5000 тг',
      content_attributes: { 'external_echo' => true }
    ).reload
    allow(Captain::ReplySuggestion::BackgroundDraft).to receive(:read).with(conv, user.id)
                                                                      .and_raise(Redis::CannotConnectError, 'redis down')
    allow(Rails.logger).to receive(:warn)
    allow(described_class).to receive(:perform_later)

    captured_run = Captain::ShadowTraining::CaptureService.call(msg_out)
    expect(captured_run).to be_present
    expect(captured_run.shadow_reply).to be_nil
    expect(captured_run.comparison['source']).to eq('shadow_capture')
    expect(Rails.logger).to have_received(:warn).with(/assignee background draft read failed: Redis::CannotConnectError/)
  end
end
