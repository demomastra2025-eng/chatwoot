require 'rails_helper'
RSpec.describe Captain::ReplySuggestion::PrefetchJob do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 100 }) }
  let(:user) { create(:user, account: account) }
  let(:conversation) { create(:conversation, account: account, assignee: user) }
  let!(:inbound) { create(:message, conversation: conversation, sender: conversation.contact, content: 'Synthetic question') }

  it 'excludes the human answer arriving after final prefetch eligibility but before request snapshot' do
    allow(Captain::ShadowTraining::Decider).to receive(:substantive?).and_return(true)
    task = instance_double(Captain::ReplySuggestionService, start_error_code: nil)
    allow(Captain::ReplySuggestion::StartService).to receive(:new).and_wrap_original do |original, **options|
      original.call(**options).tap { |service| allow(service).to receive(:task_service).and_return(task) }
    end
    allow(task).to receive(:suggestion_engine) do
      create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'LATE_HUMAN_TARGET')
      { engine: 'legacy' }
    end
    described_class.new.perform(inbound.id)
    request_id = inbound.reload.shadow_training_prefetch_request_id
    expect(request_id).to be_present
    history = Captain::ReplySuggestion::RunControl.with(request_id: request_id,
                                                        deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5) do
      Captain::ReplySuggestion::HistoryBuilder.new(account: account, conversation: conversation).perform
    end
    expect(history.to_json).to include('Synthetic question')
    expect(history.to_json).not_to include('LATE_HUMAN_TARGET')
  end

  it 'rejects an interactive draft started after the reference answer in capture and delayed adoption' do
    human = create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'HUMAN_TARGET')
    task = instance_double(Captain::ReplySuggestionService, start_error_code: nil, suggestion_engine: { engine: 'legacy' })
    service = Captain::ReplySuggestion::StartService.new(account: account, user: user, conversation: conversation,
                                                         conversation_display_id: conversation.display_id)
    allow(service).to receive(:task_service).and_return(task)
    result = service.perform
    store = Captain::ReplySuggestion::RequestStore
    record = store.finish!(store.fetch_raw(result.body[:suggestion_request_id]), status: 'draft', result: { 'message' => 'Leaked draft' })
    expect(record['last_message_id']).to eq(human.id)
    run = Captain::ShadowTraining::CaptureService.call(human)
    expect(run).to be_present
    expect(run.shadow_reply).to be_nil
    allow(Captain::ShadowTraining::Generator).to receive(:new).and_raise('must not regenerate')
    Captain::ShadowTraining::RunJob.perform_now(run.id)
    expect(run.reload.status).to eq('skipped')
    expect(run.shadow_reply).to be_nil
  end

  it 'keeps conversation history intact and background drafts reusable when activity or private notes follow the customer message' do
    create(:message, conversation: conversation, message_type: :activity, content: 'Conversation assigned to staff')
    create(:message, conversation: conversation, sender: user, message_type: :outgoing, private: true, content: 'Internal staff note')

    task = instance_double(Captain::ReplySuggestionService, start_error_code: nil, suggestion_engine: { engine: 'legacy' })
    service = Captain::ReplySuggestion::StartService.new(account: account, user: user, conversation: conversation,
                                                         conversation_display_id: conversation.display_id)
    allow(service).to receive(:task_service).and_return(task)
    result = service.perform
    request_id = result.body[:suggestion_request_id]
    record = Captain::ReplySuggestion::RequestStore.fetch_raw(request_id)

    expect(record['last_message_id']).to eq(inbound.id)
    history = Captain::ReplySuggestion::RunControl.with(request_id: request_id,
                                                        deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5) do
      Captain::ReplySuggestion::HistoryBuilder.new(account: account, conversation: conversation).perform
    end
    expect(history.pluck(:content)).to eq(['Synthetic question'])
  end
end
