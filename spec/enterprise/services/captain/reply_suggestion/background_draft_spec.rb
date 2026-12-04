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

  it 'invalidates reusable? when the latest message is soft-deleted via MessageSoftDeleteService' do
    cache
    expect(described_class.reusable?(described_class.read(conversation, user.id), conversation)).to be(true)

    WhatsappWeb::MessageSoftDeleteService.soft_delete!(incoming)

    expect(described_class.reusable?(described_class.read(conversation, user.id), conversation)).to be(false)
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'invalidates reusable? when an earlier message in the conversation is soft-deleted via MessageSoftDeleteService' do
    create(:message, conversation: conversation, message_type: :outgoing, content: 'Уточните удобное время')
    latest = create(:message, conversation: conversation, message_type: :incoming, content: 'Давайте на 15:00')
    described_class.store(record, calendar: described_class.stamp(conversation), last_message_id: latest.id)
    expect(described_class.reusable?(described_class.read(conversation, user.id), conversation)).to be(true)

    WhatsappWeb::MessageSoftDeleteService.soft_delete!(incoming)

    expect(described_class.messages(conversation).maximum(:id)).to eq(latest.id)
    expect(described_class.reusable?(described_class.read(conversation, user.id), conversation)).to be(false)
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'keeps reusable? true when a voice_call message transitions from ringing to completed' do
    call = create(:message, conversation: conversation, message_type: :incoming, content_type: :voice_call, content: 'WhatsApp Call',
                            content_attributes: { 'data' => { 'provider' => 'whatsapp_web', 'status' => 'ringing' } })
    follow_up = create(:message, conversation: conversation, message_type: :incoming, content: 'Перезвоните, пожалуйста')
    described_class.store(record, calendar: described_class.stamp(conversation), last_message_id: follow_up.id)
    expect(described_class.reusable?(described_class.read(conversation, user.id), conversation)).to be(true)

    call.update!(content_attributes: { 'data' => { 'provider' => 'whatsapp_web', 'status' => 'completed', 'duration' => 42 } })

    expect(described_class.reusable?(described_class.read(conversation, user.id), conversation)).to be(true)
    expect(described_class.fresh(conversation, user.id)).to include('id' => record['id'])
  end

  it 'preserves backward compatibility for legacy cached entries without history_stamp until a message is soft-deleted' do
    legacy_cached = { 'record' => record, 'calendar' => described_class.stamp(conversation), 'last_message_id' => incoming.id }
    Redis::Alfred.set(described_class.key(conversation, user.id), JSON.generate(legacy_cached), ex: 3600)
    expect(described_class.reusable?(described_class.read(conversation, user.id), conversation)).to be(true)

    WhatsappWeb::MessageSoftDeleteService.soft_delete!(incoming)

    expect(described_class.reusable?(described_class.read(conversation, user.id), conversation)).to be(false)
  end

  it 'ignores pre-fix drafts cached under the unversioned Redis key or pre-versioned history_stamp' do
    legacy_key = "captain:background_draft:#{conversation.account_id}:#{conversation.id}:#{user.id}"
    legacy_payload = {
      'record' => record,
      'calendar' => described_class.stamp(conversation),
      'last_message_id' => incoming.id,
      'history_stamp' => 'pre-v2-stamp'
    }
    Redis::Alfred.set(legacy_key, JSON.generate(legacy_payload), ex: 3600)

    expect(described_class.key(conversation, user.id)).not_to eq(legacy_key)
    expect(described_class.fresh(conversation, user.id)).to be_nil

    Redis::Alfred.set(described_class.key(conversation, user.id), JSON.generate(legacy_payload), ex: 3600)
    expect(described_class.reusable?(described_class.read(conversation, user.id), conversation)).to be(false)
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'computes history_stamp safely when content_attributes holds a JSON string with 1e131072' do
    conn = ActiveRecord::Base.connection
    conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"n": 1e131072}'.to_json)}::json WHERE id = #{incoming.id}")

    expect { described_class.history_stamp(conversation) }.not_to raise_error
  end

  it 'keeps draft fresh across a cross-inbox catalog-only MARKETING broadcast and invalidates on reverse catalog sync' do
    wa_channel = create(
      :channel_whatsapp, account: account, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false,
                         message_templates: [{ 'name' => 'promo_bg', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' }]
    )
    InboxMember.find_or_create_by!(user: user, inbox: conversation.inbox)
    InboxMember.find_or_create_by!(user: user, inbox: wa_channel.inbox)
    wa_conv = create(:conversation, account: account, inbox: wa_channel.inbox, contact: conversation.contact)
    thread = create(:communication_thread, account: account, contact: conversation.contact)
    create(:communication_thread_conversation, communication_thread: thread, conversation: conversation)
    create(:communication_thread_conversation, communication_thread: thread, conversation: wa_conv)
    conversation.association(:communication_thread_conversation).reset
    conversation.association(:communication_thread).reset

    cache
    broadcast = create(:message, account: account, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                                 content: 'Catalog promo',
                                 additional_attributes: { 'template_params' => { 'name' => 'promo_bg', 'language' => 'ru' } })
    expect(described_class.fresh(conversation, user.id)).to include('id' => record['id'])

    wa_channel.update_column(:message_templates, []) # rubocop:disable Rails/SkipsModelValidations
    described_class.store(record, calendar: described_class.stamp(conversation), last_message_id: broadcast.id)
    expect(described_class.fresh(conversation, user.id)).to include('id' => record['id'])

    wa_channel.update_column( # rubocop:disable Rails/SkipsModelValidations
      :message_templates,
      [{ 'name' => 'promo_bg', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' }]
    )
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'ignores v2 cached drafts under v3 and handles raw PG json objects in history_stamp' do
    v2_key = "captain:background_draft:v2:#{conversation.account_id}:#{conversation.id}:#{user.id}"
    payload = { 'record' => record, 'calendar' => described_class.stamp(conversation), 'last_message_id' => incoming.id }
    Redis::Alfred.set(v2_key, JSON.generate(payload), ex: 3600)

    expect(described_class.key(conversation, user.id)).not_to eq(v2_key)
    expect(described_class.fresh(conversation, user.id)).to be_nil

    conn = ActiveRecord::Base.connection
    conn.execute("UPDATE messages SET content_attributes = #{conn.quote('{"weird": 1e131072}')}::json WHERE id = #{incoming.id}")
    expect { described_class.history_stamp(conversation) }.not_to raise_error
  end

  it 'invalidates history_stamp when a double-space template name changes category' do
    wa_channel = create(
      :channel_whatsapp, account: account, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false,
                         message_templates: [{ 'name' => 'promo  v1', 'language' => 'ru', 'category' => 'UTILITY', 'status' => 'APPROVED' }]
    )
    InboxMember.find_or_create_by!(user: user, inbox: conversation.inbox)
    InboxMember.find_or_create_by!(user: user, inbox: wa_channel.inbox)
    wa_conv = create(:conversation, account: account, inbox: wa_channel.inbox, contact: conversation.contact)
    thread = create(:communication_thread, account: account, contact: conversation.contact)
    create(:communication_thread_conversation, communication_thread: thread, conversation: conversation)
    create(:communication_thread_conversation, communication_thread: thread, conversation: wa_conv)
    conversation.association(:communication_thread_conversation).reset
    conversation.association(:communication_thread).reset

    broadcast = create(:message, account: account, inbox: wa_channel.inbox, conversation: wa_conv, message_type: :outgoing,
                                 content: 'Double-space promo',
                                 additional_attributes: { 'template_params' => { 'name' => 'promo  v1', 'language' => 'ru' } })
    described_class.store(record, calendar: described_class.stamp(conversation), last_message_id: broadcast.id)
    expect(described_class.fresh(conversation, user.id)).to include('id' => record['id'])

    wa_channel.update_column( # rubocop:disable Rails/SkipsModelValidations
      :message_templates,
      [{ 'name' => 'promo  v1', 'language' => 'ru', 'category' => 'MARKETING', 'status' => 'APPROVED' }]
    )
    expect(described_class.fresh(conversation, user.id)).to be_nil
  end

  it 'scopes messages and draft freshness to inboxes visible to a restricted agent' do
    restricted_inbox = create(:inbox, account: account)
    InboxMember.find_or_create_by!(user: user, inbox: conversation.inbox)
    InboxMember.where(user: user, inbox: restricted_inbox).delete_all
    restricted_conv = create(:conversation, account: account, inbox: restricted_inbox, contact: conversation.contact)
    thread = create(:communication_thread, account: account, contact: conversation.contact)
    create(:communication_thread_conversation, communication_thread: thread, conversation: conversation)
    create(:communication_thread_conversation, communication_thread: thread, conversation: restricted_conv)
    conversation.association(:communication_thread_conversation).reset
    conversation.association(:communication_thread).reset

    cache
    secret = create(:message, account: account, inbox: restricted_inbox, conversation: restricted_conv,
                              message_type: :incoming, content: 'Secret inbox message')

    expect(described_class.messages(conversation, user: user, require_user_authorization: true).pluck(:id)).to eq([incoming.id])
    expect(described_class.messages(conversation, user: user, require_user_authorization: true).pluck(:id)).not_to include(secret.id)
    expect(described_class.fresh(conversation, user.id)).to include('id' => record['id'])
  end

  it 'enforces operator authorization on a standalone non-linked conversation when access is revoked' do
    expect(conversation.communication_thread).to be_nil
    empty_conv = create(:conversation, account: account)
    empty_stamp = described_class.history_stamp(empty_conv)

    InboxMember.where(user: user, inbox: conversation.inbox).delete_all
    history = Captain::ReplySuggestion::HistoryBuilder.new(
      account: account, conversation: conversation, user: user, require_user_authorization: true
    ).perform

    expect(history).to eq([{ role: 'user', content: Captain::ReplySuggestion::HistoryBuilder::FALLBACK_USER_PROMPT }])
    expect(described_class.messages(conversation, user: user, require_user_authorization: true)).to be_empty
    expect(described_class.history_stamp(conversation, user: user, require_user_authorization: true)).to eq(empty_stamp)

    InboxMember.find_or_create_by!(user: user, inbox: conversation.inbox)
    expect(described_class.messages(conversation, user: user, require_user_authorization: true).pluck(:id)).to eq([incoming.id])
    expect(described_class.history_stamp(conversation, user: user, require_user_authorization: true)).not_to eq(empty_stamp)
  end
end
