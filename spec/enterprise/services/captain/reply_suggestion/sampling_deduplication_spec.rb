require 'rails_helper'

RSpec.describe 'Sampling draft ownership' do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 100 }) }
  let(:user) { create(:user, account: account) }
  let(:conversation) { create(:conversation, account: account) }
  let!(:incoming) { create(:message, conversation: conversation, sender: conversation.contact, content: 'Цена?') }

  def starter
    service = Captain::ReplySuggestion::StartService.new(account: account, user: user, conversation: conversation,
                                                         conversation_display_id: conversation.display_id)
    task = instance_double(Captain::ReplySuggestionService, start_error_code: nil, suggestion_engine: { engine: 'legacy' })
    allow(service).to receive(:task_service).and_return(task)
    service
  end

  it 'joins interactive generation from background without starting a second job' do
    first = starter.perform
    expect(Captain::ReplySuggestion::GenerateJob).not_to receive(:perform_later)
    second = starter.perform(background: true)
    expect(second.body[:suggestion_request_id]).to eq(first.body[:suggestion_request_id])
  end

  it 'joins quiet generation on click and requests promotion without publishing approval cards early' do
    first = starter.perform(background: true)
    expect(Captain::ReplySuggestion::GenerateJob).not_to receive(:perform_later)
    expect(Captain::ReplySuggestion::ActionApprovalService).not_to receive(:activate_for_request!)
    second = starter.perform
    expect(second.body[:suggestion_request_id]).to eq(first.body[:suggestion_request_id])
    expect(Captain::ReplySuggestion::RequestStore.promoted?(first.body[:suggestion_request_id])).to be(true)
  end

  it 'serializes terminal request and cache publication against a click in the middle' do
    first = starter.perform(background: true)
    store = Captain::ReplySuggestion::RequestStore
    job = Captain::ReplySuggestion::GenerateJob.new
    record = store.fetch_raw(first.body[:suggestion_request_id])
    job.instance_variable_set(:@state, record)
    job.instance_variable_set(:@request_id, record['id'])
    allow(job).to receive_messages(publish_outcome_event: nil, run_duration_ms: 0)
    blocked = nil
    allow(store).to receive(:finish!).and_wrap_original do |original, *args, **kwargs|
      finished = original.call(*args, **kwargs)
      blocked = starter.perform
      finished
    end
    expect(Captain::ReplySuggestion::GenerateJob).not_to receive(:perform_later)
    job.send(:finish_run, { outcome: 'draft', message: 'Консультация стоит 1000 тенге.' })
    expect(blocked.http_status).to eq(:too_many_requests)
    expect(store.fetch_raw(record['id'])['status']).to eq('draft')
    expect(Captain::ReplySuggestion::BackgroundDraft.read(conversation, user.id)).to be_present
  end

  it 'keeps a joined draft quiet until completion, then activates cards and publishes for its operator' do
    first = starter.perform(background: true)
    starter.perform
    store = Captain::ReplySuggestion::RequestStore
    record = store.fetch_raw(first.body[:suggestion_request_id])
    job = Captain::ReplySuggestion::GenerateJob.new
    job.instance_variable_set(:@state, record)
    job.instance_variable_set(:@request_id, record['id'])
    allow(job).to receive_messages(publish_outcome_event: nil, run_duration_ms: 0, apply_side_effects: nil)
    expect(Captain::ReplySuggestion::ActionApprovalService).to receive(:activate_for_request!)
      .with(account_id: account.id, conversation_id: conversation.id, request_id: record['id'])
      .and_return('pending_actions' => [], 'suggestion_meta' => {})
    broadcaster = instance_double(Captain::ReplySuggestion::Broadcaster)
    expect(Captain::ReplySuggestion::Broadcaster).to receive(:new).with(user: user).and_return(broadcaster)
    expect(broadcaster).to receive(:result)
    job.send(:finish_run, { outcome: 'draft', message: 'Консультация стоит 1000 тенге.' })
    expect(store.fetch_raw(record['id'])['background']).to be(false)
  end

  it 'never includes the later human answer in the pinned suggestion history' do
    first = starter.perform(background: true)
    create(:message, conversation: conversation, sender: user, message_type: :outgoing, content: 'HUMAN_TARGET_MUST_STAY_OUT')
    history = Captain::ReplySuggestion::RunControl.with(request_id: first.body[:suggestion_request_id],
                                                        deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5) do
      Captain::ReplySuggestion::HistoryBuilder.new(account: account, conversation: conversation).perform
    end
    expect(history.to_json).to include('Цена?')
    expect(history.to_json).not_to include('HUMAN_TARGET_MUST_STAY_OUT')
  end
end
