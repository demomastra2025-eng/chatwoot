require 'rails_helper'

RSpec.describe 'Public history media metadata', type: :request do
  let(:message) { create(:message, content: 'Historical caption', content_attributes: attributes) }
  let(:provider_url) { 'https://media.example.test/private.enc?token=synthetic-private' }
  let(:attributes) do
    {
      'history_attachment' => { 'kind' => 'image', 'file_name' => 'old.png', 'unavailable' => true, 'deferred' => true,
                                'fetch_state' => 'unavailable', 'media_url' => provider_url, 'media_key' => 'synthetic-key' },
      'telegram_unavailable_attachments' => [{ 'kind' => 'photo', 'filename' => 'old.png', 'url' => provider_url }],
      'prompt' => 'Dashboard AI context', 'imported_history' => true
    }
  end

  it 'keeps private media references out of REST while preserving captions and safe states' do
    admin = create(:user, account: message.account, role: :administrator)
    get "/api/v1/accounts/#{message.account_id}/conversations/#{message.conversation.display_id}/messages", headers: admin.create_new_auth_token
    expect(response).to have_http_status(:success)
    expect(response.body).not_to include(provider_url, 'synthetic-key')
    expect(response.body).to include('Historical caption', 'old.png', 'fetch_state')
    expect(message.reload.content_attributes).to eq(attributes)
  end

  it 'uses the same projection for dashboard, external, webhook and previous values without changing AI visibility' do
    payloads = [message.push_event_data, message.external_push_event_data, message.webhook_push_event_data, message.webhook_data,
                message.external_content_attributes, message.public_previous_changes(content_attributes: [attributes, attributes]),
                message.external_previous_changes(content_attributes: [attributes, attributes])]
    expect(payloads.to_json).not_to include(provider_url, 'synthetic-key')
    expect(message.push_event_data[:content_attributes]['prompt']).to eq('Dashboard AI context')
    expect(message.external_content_attributes).not_to have_key('prompt')
    expect(message.public_content_attributes['history_attachment']).to include('kind' => 'image', 'deferred' => true)
  end

  it 'filters dashboard and customer websocket previous_changes as well as the current message' do
    agent = create(:user, account: message.account, role: :agent)
    create(:inbox_member, inbox: message.inbox, user: agent)
    event = Events::Base.new(:'message.updated', Time.current, message: message, previous_changes: { content_attributes: [attributes, attributes] })
    payloads = []
    allow(ActionCableBroadcastJob).to receive(:perform_later) { |_, name, data| payloads << data if name == 'message.updated' }
    ActionCableListener.instance.message_updated(event)
    expect(payloads.size).to eq(2)
    expect(payloads.to_json).not_to include(provider_url, 'synthetic-key')
    expect(payloads.first[:previous_changes][:content_attributes].first['history_attachment']).to include('kind' => 'image')
  end

  it 'normalizes legacy encoded metadata and handles malformed buckets without exposing private fields' do
    expect(Messages::HistoryMediaProjection.call(attributes.to_json).to_json).not_to include(provider_url, 'synthetic-key')
    expect(Messages::HistoryMediaProjection.call('not json')).to eq({})
    expect(Messages::HistoryMediaProjection.call('history_attachment' => provider_url)).to eq('history_attachment' => nil)
    malformed = { 'history_attachment' => { 'kind' => 'image', 'file_name' => { 'url' => provider_url }, 'mimetype' => [provider_url],
                                            'unavailable' => true, 'fetch_state' => nil } }
    expect(Messages::HistoryMediaProjection.call(malformed)).to eq(
      'history_attachment' => { 'kind' => 'image', 'unavailable' => true, 'fetch_state' => nil }
    )
  end

  it 'sanitizes legacy raw JSON in voice call message content_attributes across REST and events while preserving metadata' do
    voice_msg = create(
      :message,
      account: message.account,
      conversation: message.conversation,
      inbox: message.inbox,
      message_type: :outgoing,
      content_type: :voice_call,
      content: 'Voice Call',
      content_attributes: {
        'data' => {
          'call_sid' => 'call-legacy-99',
          'status' => 'completed',
          'transcript' => '{"segments":[{"id":0,"text":"leak"}]}',
          'transcript_summary' => '{"segments":[]}',
          'transcript_topics' => ['запись', '{"raw":1}'],
          'recording' => {
            'storage_key' => 'voice-recordings/1/call-legacy-99/recording.wav',
            'transcription' => { 'status' => 'completed', 'text' => '{"segments":[]}', 'summary' => '{"segments":[]}' }
          }
        },
        'prompt' => 'Keep internal prompt'
      }
    )
    admin = create(:user, account: message.account, role: :administrator)
    get "/api/v1/accounts/#{message.account_id}/conversations/#{message.conversation.display_id}/messages", headers: admin.create_new_auth_token

    expect(response).to have_http_status(:success)
    expect(response.body).not_to include('segments')
    payload = response.parsed_body['payload'].find { |m| m['id'] == voice_msg.id }
    expect(payload.dig('content_attributes', 'data')).to include(
      'call_sid' => 'call-legacy-99', 'status' => 'completed', 'transcript' => '', 'transcript_summary' => '',
      'transcript_topics' => ['запись'], 'transcript_corrupted' => true
    )
    expect(voice_msg.push_event_data[:content_attributes]['prompt']).to eq('Keep internal prompt')
    expect(voice_msg.external_push_event_data.to_json).not_to include('segments')
  end

  it 'recovers stored legacy caller/callee JSON arrays with call direction without marking transcript_corrupted' do
    legacy_msg = create(
      :message,
      account: message.account,
      conversation: message.conversation,
      inbox: message.inbox,
      message_type: :outgoing,
      content_type: :voice_call,
      content: 'Voice Call',
      content_attributes: {
        'data' => {
          'call_direction' => 'outbound',
          'transcript' => '[{"speaker":"caller","start_sec":0,"text":"Алло"},{"speaker":"callee","start_sec":3,"text":"Добрый день"}]'
        }
      }
    )
    admin = create(:user, account: message.account, role: :administrator)
    get "/api/v1/accounts/#{message.account_id}/conversations/#{message.conversation.display_id}/messages", headers: admin.create_new_auth_token

    expect(response).to have_http_status(:success)
    data = response.parsed_body['payload'].find { |m| m['id'] == legacy_msg.id }.dig('content_attributes', 'data')
    expect(data['transcript']).to eq("[00:00] Сотрудник: Алло
[00:03] Клиент: Добрый день")
    expect(data['transcript_items'].pluck('speaker')).to eq(%w[operator client])
    expect(data['transcript_corrupted']).to be_nil
  end

  it 'does not raise TypeError when ordinary or voice messages contain scalar recording or ai_voice fields' do
    scalar_msg = create(
      :message,
      account: message.account,
      conversation: message.conversation,
      inbox: message.inbox,
      message_type: :incoming,
      content: 'Plain note',
      content_attributes: {
        'data' => { 'recording' => 'yes', 'ai_voice' => 'disabled', 'custom_flag' => 42 }
      }
    )
    admin = create(:user, account: message.account, role: :administrator)
    get "/api/v1/accounts/#{message.account_id}/conversations/#{message.conversation.display_id}/messages", headers: admin.create_new_auth_token

    expect(response).to have_http_status(:success)
    data = response.parsed_body['payload'].find { |m| m['id'] == scalar_msg.id }.dig('content_attributes', 'data')
    expect(data).to eq('recording' => 'yes', 'ai_voice' => 'disabled', 'custom_flag' => 42)
    expect(scalar_msg.push_event_data.dig(:content_attributes, 'data')).to eq(data)
  end

  it 'scrubs unrecoverable JSON in purged/active audio attachments with transcript_corrupted while preserving documents' do
    audio = message.attachments.new(
      account_id: message.account_id, file_type: :audio,
      meta: { 'transcribed_text' => '{"segments":[{"id":0,"text":"leak"}]}' }
    )
    audio.file.attach(io: StringIO.new('RIFF'), filename: 'note.wav', content_type: 'audio/wav')
    audio.skip_storage_limit_validation!
    audio.save!
    expect(audio.push_event_data).to include(transcribed_text: '', transcript_corrupted: true)

    audio.file.purge
    audio.skip_storage_limit_validation!
    audio.update!(meta: audio.meta.merge('file_purged_at' => Time.current.iso8601))
    expect(audio.reload.push_event_data).to include(file_purged: true, transcribed_text: '', transcript_corrupted: true)

    public_json = ApplicationController.render(
      template: 'public/api/v1/models/_message', formats: [:json], locals: { resource: message.reload }
    )
    expect(public_json).not_to include('segments', 'leak')
    expect(JSON.parse(public_json)['attachments'].first).to include('transcribed_text' => '', 'transcript_corrupted' => true)

    doc = message.attachments.create!(
      account_id: message.account_id, file_type: :file, external_url: 'https://example.test/doc.json',
      meta: { 'file_purged_at' => Time.current.iso8601, 'parsed_text' => '{"invoice_id":42}', 'transcribed_text' => '["line1"]' }
    )
    expect(doc.push_event_data).to include(file_purged: true, parsed_text: '{"invoice_id":42}', transcribed_text: '["line1"]')
    expect(doc.push_event_data).not_to have_key(:transcript_corrupted)
  end

  it 'scrubs legacy persisted ai_voice_transcript_turn raw JSON across content_for_display, projection, REST, and events' do
    double_encoded = "Ответ модели: #{JSON.generate(JSON.generate({ 'текст' => 'Здравствуйте' }))}"
    legacy_turn = create(
      :message,
      account: message.account, conversation: message.conversation, inbox: message.inbox,
      message_type: :incoming, content_type: :text, content: double_encoded,
      content_attributes: {
        'data' => {
          'type' => 'ai_voice_transcript_turn', 'speaker' => 'caller', 'turn_index' => 1, 'final' => true,
          'items' => [{ 'speaker' => 'caller', 'text' => double_encoded, 'final' => true }]
        }
      }
    )

    expect(legacy_turn.content_for_display).to eq('')
    expect(Messages::HistoryMediaProjection.call(legacy_turn.content_attributes)['data']).to include('items' => [], 'transcript_corrupted' => true)

    admin = create(:user, account: message.account, role: :administrator)
    get "/api/v1/accounts/#{message.account_id}/conversations/#{message.conversation.display_id}/messages", headers: admin.create_new_auth_token

    expect(response).to have_http_status(:success)
    expect(response.body).not_to include('Ответ модели', 'Здравствуйте')
    turn_json = response.parsed_body['payload'].find { |m| m['id'] == legacy_turn.id }
    expect(turn_json).to include('content' => '', 'content_attributes' => { 'data' => hash_including('items' => [], 'transcript_corrupted' => true) })
    events = [legacy_turn.push_event_data, legacy_turn.external_push_event_data, legacy_turn.webhook_push_event_data, legacy_turn.webhook_data]
    expect(events.to_json).not_to include('Ответ модели', 'Здравствуйте')
  end

  it 'guards malformed legacy items containers without NoMethodError and preserves startSec=65 in message history' do
    malformed_msg = create(
      :message,
      account: message.account, conversation: message.conversation, inbox: message.inbox,
      message_type: :incoming, content_type: :voice_call, content: 'Voice Call',
      content_attributes: { 'data' => { 'transcript' => '{"items":[{"speaker":"caller","start_sec":true,"text":"Алло"}]}' } }
    )
    valid_65_msg = create(
      :message,
      account: message.account, conversation: message.conversation, inbox: message.inbox,
      message_type: :incoming, content_type: :voice_call, content: 'Voice Call',
      content_attributes: { 'data' => { 'transcript' => '{"items":[{"speaker":"caller","startSec":65,"text":"Алло"}]}' } }
    )

    admin = create(:user, account: message.account, role: :administrator)
    get "/api/v1/accounts/#{message.account_id}/conversations/#{message.conversation.display_id}/messages", headers: admin.create_new_auth_token

    expect(response).to have_http_status(:success)
    malformed_data = response.parsed_body['payload'].find { |m| m['id'] == malformed_msg.id }.dig('content_attributes', 'data')
    expect(malformed_data).to include('transcript' => '', 'transcript_corrupted' => true)

    valid_data = response.parsed_body['payload'].find { |m| m['id'] == valid_65_msg.id }.dig('content_attributes', 'data')
    expect(valid_data['transcript']).to eq('[01:05] Клиент: Алло')
    expect(valid_data['transcript_corrupted']).to be_nil
  end

  it 'scrubs raw JSON from operator and contact message.updated previous_changes when re-syncing legacy ai_voice_transcript_turn' do
    raw_turn = 'Ответ модели: {"segments":[]}'
    agent = create(:user, account: message.account, role: :agent)
    create(:inbox_member, inbox: message.inbox, user: agent)
    call_session = create(
      :telephony_call_session,
      account: message.account, conversation: message.conversation, inbox: message.inbox, external_call_ref: 'call-r4-resync',
      metadata: { 'ai_voice' => { 'transcript' => { 'final_items' => [{ 'speaker' => 'ai', 'text' => raw_turn, 'final' => true }] } } }
    )
    legacy_turn = create(
      :message,
      account: message.account, conversation: message.conversation, inbox: message.inbox,
      message_type: :outgoing, content_type: :text, private: false, skip_send_reply: true,
      source_id: 'ai_voice_turn:call-r4-resync:0:ai', content: raw_turn,
      content_attributes: { 'data' => { 'type' => 'ai_voice_transcript_turn', 'speaker' => 'ai', 'turn_index' => 0, 'final' => true } }
    )
    expect(legacy_turn.processed_message_content).to eq(raw_turn)

    payloads = []
    allow(ActionCableBroadcastJob).to receive(:perform_later) do |_, name, data|
      payloads << data if name == 'message.updated' && data[:id] == legacy_turn.id
    end
    Telephony::AiVoice::ConversationTimelineService.new(call_session: call_session).sync_transcript_turns!

    expect(payloads.size).to eq(2)
    expect(payloads.to_json).not_to include('Ответ модели', 'segments')
    expect(payloads).to all(include(content: '', processed_message_content: ''))
    expect(payloads.map { |p| p[:previous_changes].slice('content', 'processed_message_content') }).to all(
      eq('content' => ['', ''], 'processed_message_content' => ['', ''])
    )
    expect(payloads.map { |p| p.dig(:content_attributes, 'data', 'transcript_corrupted') }).to eq([true, true])
  end

  it 'sanitizes both old and new call transcript previous_changes while preserving normal message diffs' do
    raw_turn = 'Ответ модели: {"segments":[]}'
    voice_msg = create(
      :message,
      account: message.account, conversation: message.conversation, inbox: message.inbox,
      message_type: :incoming, content_type: :voice_call, content: 'Voice Call',
      content_attributes: { 'data' => { 'transcript' => '[00:00] Клиент: Алло' } }
    )
    voice_changes = {
      'content' => [raw_turn, raw_turn], 'processed_message_content' => [raw_turn, 'Voice Call'],
      'content_attributes' => [{ 'data' => { 'transcript' => raw_turn } }, voice_msg.content_attributes]
    }
    expect(voice_msg.public_previous_changes(voice_changes)).to include(
      'content' => ['', ''], 'processed_message_content' => ['', 'Voice Call']
    )
    expect(voice_msg.external_previous_changes(voice_changes).to_json).not_to include('Ответ модели', 'segments')
    expect(voice_msg.external_previous_changes(voice_changes)['content_attributes'].first['data']).to include(
      'transcript' => '', 'transcript_corrupted' => true
    )

    normal_changes = { 'content' => [raw_turn, 'plain update'], 'processed_message_content' => [raw_turn, 'plain update'] }
    expect(message.public_previous_changes(normal_changes)).to eq(normal_changes)
    expect(message.external_previous_changes(normal_changes)).to eq(normal_changes)
  end
end
