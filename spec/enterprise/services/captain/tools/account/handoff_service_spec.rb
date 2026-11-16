require 'rails_helper'

RSpec.describe Captain::Tools::Account::HandoffService do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:conversation) { create(:conversation, account: account, status: 'open') }
  let(:service) { described_class.new(assistant, user: user, conversation: conversation) }

  it 'returns a normalized payload for handoff' do
    freeze_time do
      payload = JSON.parse(service.execute(reason: 'сложный кейс'))

      expect(payload).to include(
        'action' => 'handoff',
        'conversation_id' => conversation.id,
        'conversation_display_id' => conversation.display_id,
        'reason' => 'сложный кейс'
      )
      expect(payload['waiting_since']).to eq(Time.current.iso8601)
    end
  end

  it 'keeps the original exception response while identifying failure inside the actual handoff note stage' do
    conversation.update!(status: 'pending')
    operations = service.send(:conversation_operations)
    error = StandardError.new('SYNTHETIC_FAILURE')
    allow(service).to receive(:conversation_operations).and_return(operations)
    allow(operations).to receive(:add_private_note).and_raise(error)
    result = service.execute(reason: 'SYNTHETIC_REQUEST')
    expect(Captain::ToolResult.render(result)).to eq('ERROR: StandardError: SYNTHETIC_FAILURE')
    expect(result.dig(:audit, :failure_stage)).to eq('handoff_note')
    expect(result.dig(:audit, :failure_metadata, :error_code)).to eq('internal_exception')
  end

  context 'with configured open status reasons' do
    let(:conversation) { create(:conversation, account: account, status: 'pending') }

    it 'returns the canonical status reason written by the transition' do
      account.update!(
        conversation_status_reason_config: {
          open: { options: ['Needs agent'], required: false }
        }
      )

      payload = JSON.parse(service.execute(status_reason: 'needs agent'))

      expect(payload['status']).to eq('open')
      expect(payload['status_reason']).to eq('Needs agent')
      expect(conversation.reload.status_transitions.last.reason).to eq('Needs agent')
    end

    it 'succeeds with no transition reason for an unknown optional status reason' do
      account.update!(
        conversation_status_reason_config: {
          open: { options: ['Needs agent'], required: false }
        }
      )

      payload = JSON.parse(service.execute(reason: 'сложный кейс', status_reason: 'handoff_requested'))

      expect(payload).to include('status' => 'open', 'status_reason' => nil)
      expect(conversation.reload.status_transitions.last).to have_attributes(reason: nil, source: 'system')
      expect(conversation.messages.where(private: true, content: 'сложный кейс').count).to eq(1)
    end
  end
end
