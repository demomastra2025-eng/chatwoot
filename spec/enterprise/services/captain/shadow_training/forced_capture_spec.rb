require 'rails_helper'

RSpec.describe Captain::ShadowTraining::ForcedCapture do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 1 }) }
  let(:user) { create(:user, account: account) }
  let(:conversation) { create(:conversation, account: account) }
  let!(:inbound) { create(:message, conversation: conversation, sender: conversation.contact, content: 'Как записаться?') }

  before do
    allow_any_instance_of(Captain::ShadowTraining::SamplingPolicy).to receive(:bucket).and_return(99)
  end

  %w[thumbs_down handoff].each do |reason|
    it "captures an unsampled #{reason} turn after the first human answer, once" do
      described_class.call(conversation, reason: reason, inbound_message_id: inbound.id)
      expect(inbound.reload.shadow_training_capture_reason).to eq(reason)
      human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Выберите время')
      run = Captain::ShadowTraining::CaptureService.call(human)
      expect(run).to be_persisted
      expect(run.comparison).to include('source' => 'forced_capture', 'capture_reason' => reason)
      expect(Captain::ShadowTraining::CaptureService.call(human).id).to eq(run.id)
    end
  end

  it 'captures a late negative rating after the human has already answered' do
    human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Выберите время')
    expect(Captain::ShadowTraining::CaptureService.call(human)).to be_nil
    described_class.call(conversation, reason: 'thumbs_down', inbound_message_id: inbound.id)
    expect(Captain::ShadowTraining::Run.find_by(inbound_message_id: inbound.id)).to be_present
  end

  it 'upgrades unfinished or failed sampled pairs without resetting an active comparison' do
    human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'Ответ')
    run = Captain::ShadowTraining::Run.create!(account: account, conversation: conversation, user: user,
                                               inbound_message: inbound, human_message: human, human_reply: human.content,
                                               snapshot: { 'mode' => 'test' })
    %w[queued awaiting_comparison pending_routing pending_input failed skipped interrupted_pending_review].each do |status|
      run.update!(status: status, comparison: {})
      described_class.call(conversation, reason: 'thumbs_down', inbound_message_id: inbound.id)
      expect(run.reload.status).to eq('queued')
      expect(run.comparison['source']).to eq('forced_capture')
    end
    %w[generating comparing completed].each do |status|
      run.update!(status: status)
      described_class.call(conversation, reason: 'handoff', inbound_message_id: inbound.id)
      expect(run.reload.status).to eq(status)
    end
  end

  it 'does not capture anything in disabled mode, including handoff and negative rating' do
    account.update!(shadow_training_settings: { mode: 'off' })
    described_class.call(conversation, reason: 'handoff')
    described_class.call(conversation, reason: 'thumbs_down', inbound_message_id: inbound.id)
    expect(inbound.reload.shadow_training_capture_reason).to be_nil
  end

  it 'connects the explicit thumbs-down feedback outcome to the owned inbound turn' do
    record = { 'id' => 'synthetic-rating', 'account_id' => account.id, 'user_id' => user.id,
               'conversation_id' => conversation.id, 'based_on_message_id' => inbound.id, 'status' => 'draft' }
    allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with('synthetic-rating').and_return(record)
    allow(Captain::CopilotFeedbackRecorder).to receive(:record!)
    expect(described_class).to receive(:call).with(conversation, reason: 'thumbs_down', inbound_message_id: inbound.id)
    Captain::ReplySuggestion::FeedbackService.new(account: account, user: user, conversation: conversation,
                                                  outcome: 'thumbs_down', copilot_action: 'reply_suggestion',
                                                  suggestion_request_id: 'synthetic-rating').perform
  end

  it 'connects negative feedback on a sent AI message to its inbound turn' do
    assistant = create(:captain_assistant, account: account)
    ai_reply = create(:message, conversation: conversation, sender: assistant, message_type: :outgoing, content: 'Ответ AI')
    allow(Captain::CopilotFeedbackRecorder).to receive(:record!)
    expect(described_class).to receive(:call).with(conversation, reason: 'thumbs_down', inbound_message_id: inbound.id)
    Captain::ReplySuggestion::FeedbackService.new(account: account, user: user, conversation: conversation,
                                                  outcome: 'thumbs_down', copilot_action: 'reply_suggestion',
                                                  message_id: ai_reply.id).perform
  end

  it 'connects an applied bot handoff to forced capture' do
    control = instance_double(Captain::Conversation::ControlService, handoff!: :applied)
    allow(conversation).to receive(:captain_control_service).and_return(control)
    allow(conversation).to receive(:dispatcher_dispatch)
    expect(described_class).to receive(:call).with(conversation, reason: 'handoff')
    expect(conversation.bot_handoff!).to eq(:applied)
  end

  it 'ignores another conversation inbound ID' do
    other = create(:message, account: account)
    described_class.call(conversation, reason: 'thumbs_down', inbound_message_id: other.id)
    expect(other.reload.shadow_training_capture_reason).to be_nil
  end
end
