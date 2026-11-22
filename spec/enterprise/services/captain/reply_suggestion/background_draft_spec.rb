require 'rails_helper'

RSpec.describe Captain::ReplySuggestion::BackgroundDraft do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 100 }) }
  let(:user) { create(:user, account: account) }
  let(:conversation) { create(:conversation, account: account) }
  let!(:incoming) { create(:message, conversation: conversation, message_type: :incoming) }
  let(:record) do
    { 'id' => SecureRandom.uuid, 'status' => 'draft', 'created_at' => Time.current.iso8601,
      'user_id' => user.id, 'conversation_id' => conversation.id, 'result' => { 'message' => 'Консультация стоит 15000 тенге.' } }
  end

  def cache
    described_class.store(record, calendar: described_class.stamp(conversation), last_message_id: incoming.id)
  end

  it 'reuses a quiet draft only for its manager' do
    cache
    expect(described_class.fresh(conversation, user.id)).to include('id' => record['id'])
    expect(described_class.fresh(conversation, user.id + 1)).to be_nil
  end

  it 'invalidates on any new message including an operator reply' do
    cache
    create(:message, conversation: conversation, message_type: :outgoing)
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'invalidates when the clinic calendar changes' do
    cache
    create(:scheduling_resource, account: account)
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'rejects expired or missing action cards' do
    record['result']['pending_actions'] = [{ 'action_id' => 'private-card' }]
    cache
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'expires after six hours even in a quiet clinic' do
    record['created_at'] = 7.hours.ago.iso8601
    cache
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'does not reuse times without live evidence' do
    record['result']['message'] = 'Приходите в 12:30'
    cache
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'checks evidenced slots against live availability and rejects a busy window' do
    start = 1.day.from_now.change(sec: 0)
    record['result']['suggestion_meta'] = { 'background_slots' => [{ 'resource_id' => 1, 'starts_at' => start.iso8601 }] }
    lookup = instance_double(Scheduling::AvailableSlotSearchService, perform: { slots: [] })
    expect(Scheduling::AvailableSlotSearchService).to receive(:new).with(hash_including(from: start, to: start)).and_return(lookup)
    cache
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'rejects elapsed slots without querying availability' do
    record['result']['suggestion_meta'] = { 'background_slots' => [{ 'resource_id' => 1, 'starts_at' => 1.minute.ago.iso8601 }] }
    expect(Scheduling::AvailableSlotSearchService).not_to receive(:new)
    cache
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'shortens the lifetime to five minutes at one hundred messages per hour' do
    now = Time.current
    rows = Array.new(100) do
      { account_id: account.id, conversation_id: conversation.id, inbox_id: conversation.inbox_id, content: 'test',
        message_type: 0, created_at: now, updated_at: now }
    end
    Message.insert_all!(rows) # rubocop:disable Rails/SkipsModelValidations -- Synthetic traffic; callbacks are irrelevant to this count.
    expect(described_class.lifetime(conversation)).to eq(5.minutes)
  end

  it 'reuses live cards under the original request identity for the same operator' do
    record['result']['pending_actions'] = [{ 'action_id' => 'live-card' }]
    allow(Captain::ReplySuggestion::ActionApprovalService).to receive(:pending_for)
      .with(account_id: account.id, conversation_id: conversation.id, request_id: record['id'])
      .and_return([{ 'action_id' => 'live-card' }])
    cache
    expect(described_class.fresh(conversation, user.id)).to include('id' => record['id'])
  end

  it 'reuses a future live slot with its original service and duration' do
    start = 1.day.from_now.change(sec: 0)
    record['result']['message'] = 'Свободное окно в 12:30'
    record['result']['suggestion_meta'] = { 'background_slots' => [
      { 'resource_id' => 1, 'starts_at' => start.iso8601, 'service_id' => 8, 'duration_min' => 60 }
    ] }
    lookup = instance_double(Scheduling::AvailableSlotSearchService, perform: { slots: [{ starts_at: start.iso8601 }] })
    expect(Scheduling::AvailableSlotSearchService).to receive(:new)
      .with(hash_including(from: start, to: start, service_id: 8, duration_min: 60)).and_return(lookup)
    cache
    expect(described_class.fresh(conversation, user.id)).to include('id' => record['id'])
  end

  it 'invalidates immediately after a FAQ correction without touching the assistant' do
    assistant = create(:captain_assistant, account: account)
    faq = create(:captain_assistant_response, account: account, assistant: assistant, answer: 'Old rule')
    cache
    previous = assistant.reload.updated_at
    faq.update!(answer: 'New rule')
    expect(assistant.reload.updated_at).to eq(previous)
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'invalidates after assistant instructions change' do
    assistant = create(:captain_assistant, account: account)
    cache
    assistant.update!(description: 'Use the corrected clinic rule')
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'invalidates after account settings change' do
    cache
    account.update!(locale: 'ru')
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'invalidates after document knowledge changes' do
    document = create(:captain_document, account: account)
    cache
    document.update!(name: 'Corrected document')
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'invalidates after global instructions change' do
    setting = InstallationConfig.find_or_create_by!(name: 'CAPTAIN_AI_AGENT_SYSTEM_PROMPT')
    cache
    setting.update!(value: 'New global rules')
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'computes stamp using a consolidated UNION ALL query instead of per-table round trips' do
    queries = []
    callback = lambda { |_name, _start, _finish, _id, payload|
      queries << payload[:sql] unless payload[:name] == 'SCHEMA' || payload[:sql].start_with?('BEGIN', 'COMMIT', 'SAVEPOINT', 'RELEASE')
    }
    ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
      described_class.stamp(conversation)
    end
    expect(queries.size).to be <= 2
  end
end
