require 'rails_helper'

RSpec.describe Captain::ShadowTraining::RunJob do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 100 }) }
  let(:user) { create(:user, account: account) }
  let!(:author) { create(:captain_assistant, account: account, routing_description: 'Handles service questions') }
  let!(:lead) { create(:captain_assistant, account: account, routing_description: 'Handles service questions') }

  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
  def compare_draft(late:)
    conversation = create(:conversation, account: account)
    inbound = create(:message, conversation: conversation, sender: conversation.contact, content: 'Цена?')
    human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: '1000')
    request = "draft-#{inbound.id}"
    record = { 'id' => request, 'status' => 'draft', 'account_id' => account.id, 'conversation_id' => conversation.id,
               'based_on_message_id' => inbound.id, 'last_message_id' => inbound.id, 'history_cutoff' => true,
               'finished_at' => 1.minute.from_now.iso8601,
               'result' => { 'message' => '2000', 'agent' => { 'id' => author.id }, 'lead_agent_id' => lead.id } }
    allow(Captain::ReplySuggestion::RequestStore).to receive(:latest_id).and_return(request)
    allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with(request)
                                                                        .and_return(late ? record.merge('status' => 'running') : record)
    run = Captain::ShadowTraining::CaptureService.call(human)
    if late
      Captain::ShadowTraining::RunJob.perform_now(run.id)
      expect(run.reload.status).to eq('awaiting_comparison')
      allow(Captain::ReplySuggestion::RequestStore).to receive(:fetch_raw).with(request).and_return(record)
    end
    Captain::ShadowTraining::RunJob.perform_now(run.id)
    expect(run.reload).to have_attributes(status: 'completed', assistant_id: author.id)
    Captain::ShadowTraining::RunJob.perform_now(run.id)
    run
  end

  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength

  it 'attributes immediate and late council drafts to their author and pauses only that agent after two critical conversations' do
    allow(Captain::ShadowTraining::Generator).to receive(:new).and_raise('must not regenerate')
    allow(Captain::ShadowTraining::Decider).to receive(:decide).and_return('critical_rules')
    rows = [compare_draft(late: false), compare_draft(late: true)]
    evidence = Captain::RolloutEvidence.where(source_key: rows.map { |run| "shadow:#{run.id}" })
    expect(evidence.count).to eq(2)
    expect(evidence.pluck(:kind).uniq).to eq(['critical'])
    expect(Captain::RolloutService.new(author).summary[:pause]['reason']).to be_present
    expect(Captain::RolloutService.new(lead).summary[:open_critical]).to eq(0)
  end
end
