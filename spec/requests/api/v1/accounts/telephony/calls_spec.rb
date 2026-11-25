require 'rails_helper'

RSpec.describe 'Telephony Calls API', type: :request do
  let(:account) { create(:account) }
  let(:administrator) { create(:user, account: account, role: :administrator) }
  let(:headers) { administrator.create_new_auth_token }
  let(:voice_channel) { create(:channel_voice, :sipuni, account: account, phone_number: '+15551230000') }
  let(:voice_inbox) { voice_channel.inbox }
  let(:contact) { create(:contact, account: account, phone_number: '+15551239999', name: 'Voice Contact') }
  let(:path) { "/api/v1/accounts/#{account.id}/telephony/calls/outbound" }

  before do
    account.enable_features!('channel_voice')
  end

  describe 'GET /api/v1/accounts/:account_id/voice/calls/export' do
    let(:export_path) { "/api/v1/accounts/#{account.id}/voice/calls/export" }
    let(:agent) { create(:user, account: account, role: :agent) }

    before do
      create(:inbox_member, inbox: voice_inbox, user: agent)
    end

    it 'exports calls from the selected inbox in the requested period' do
      call = create(:telephony_call_session, account: account, inbox: voice_inbox,
                                             number_binding: voice_inbox.telephony_number_binding,
                                             started_at: Time.zone.parse('2026-10-20 12:00'),
                                             metadata: { 'recording' => { 'transcription' => {
                                               'text' => '[00:02] Сотрудник: Добрый день', 'outcome' => 'booked'
                                             } } })
      other_inbox = create(:inbox, account: account)
      create(:telephony_call_session, account: account, inbox: other_inbox,
                                      started_at: Time.zone.parse('2026-10-20 12:00'))

      get export_path, params: { since: '2026-10-20', until: '2026-10-21', inbox_id: voice_inbox.id },
                       headers: agent.create_new_auth_token

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['payload'].pluck('call_id')).to eq([call.id])
      expect(response.parsed_body.dig('payload', 0, 'outcome')).to eq('booked')
    end

    it 'returns a CSV download' do
      get "#{export_path}.csv", params: { since: '2026-10-20', until: '2026-10-21' }, headers: headers

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq('text/csv')
      expect(CSV.parse(response.body).first).to include('transcript', 'outcome')
    end

    it 'sanitizes legacy raw JSON in calls index, show, and export endpoints while keeping other metadata intact' do
      poisoned = create(
        :telephony_call_session,
        account: account,
        inbox: voice_inbox,
        number_binding: voice_inbox.telephony_number_binding,
        external_call_ref: 'legacy-json-call-1',
        direction: 'outbound',
        summary: '{"segments":[]}',
        started_at: Time.zone.parse('2026-10-20 12:30'),
        metadata: {
          'custom_tag' => 'keep_me',
          'recording' => {
            'storage_key' => 'voice-recordings/1/legacy-json-call-1/recording.wav',
            'transcription' => {
              'status' => 'completed',
              'text' => '{"segments":[{"text":"raw"}]}',
              'summary' => '{"segments":[]}'
            }
          }
        }
      )

      get "/api/v1/accounts/#{account.id}/telephony/calls/#{poisoned.external_call_ref}", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include('segments')
      expect(response.parsed_body.dig('payload', 'metadata', 'custom_tag')).to eq('keep_me')

      get "/api/v1/accounts/#{account.id}/telephony/calls", headers: headers
      expect(response.body).not_to include('segments')

      get "#{export_path}.csv", params: { since: '2026-10-20', until: '2026-10-21' }, headers: headers
      expect(response.body).not_to include('segments')
    end

    it 'scrubs nested AI Voice finalize.payload copies and conversation additional_attributes summaries across projections' do
      conv = create(
        :conversation,
        account: account,
        inbox: voice_inbox,
        additional_attributes: { 'summary' => '{"segments":[{"text":"conv_leak"}]}', 'telephony_provider' => 'sipuni' }
      )
      bad_turn = { 'speaker' => 'ai', 'text' => '{"segments":[{"text":"ai_leak"}]}' }
      ai_call = create(
        :telephony_call_session,
        account: account,
        conversation: conv,
        inbox: voice_inbox,
        number_binding: voice_inbox.telephony_number_binding,
        external_call_ref: 'ai-voice-finalize-leak-1',
        summary: '{"segments":[{"text":"top_leak"}]}',
        metadata: {
          'ai_voice' => {
            'enabled' => true,
            'summary' => '{"segments":[{"text":"ai_summary_leak"}]}',
            'final_transcript' => [bad_turn],
            'finalize' => {
              'status' => 'completed',
              'payload' => {
                'summary' => '{"segments":[{"text":"payload_summary_leak"}]}',
                'final_transcript' => [bad_turn]
              }
            },
            'finalize_conflicts' => [
              { 'payload' => { 'final_transcript' => [bad_turn] }, 'stored_finalize' => { 'payload' => { 'summary' => '{"raw":1}' } } }
            ]
          }
        }
      )

      get "/api/v1/accounts/#{account.id}/telephony/calls/#{ai_call.external_call_ref}", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include('ai_leak', 'payload_summary_leak', 'top_leak', 'ai_summary_leak')
      expect(response.parsed_body.dig('payload', 'metadata', 'ai_voice', 'finalize', 'payload')).to include(
        'final_transcript' => [], 'summary' => ''
      )

      get "/api/v1/accounts/#{account.id}/conversations/#{conv.display_id}", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['additional_attributes']).to include('summary' => '', 'telephony_provider' => 'sipuni')
      expect([conv.push_event_data, conv.webhook_data].to_json).not_to include('conv_leak')
    end

    it 'preserves readable AI Voice dialog turns normalized from Captain JSON while omitting internal raw_text' do
      caller_turn = { 'speaker' => 'caller', 'text' => 'Алло', 'final' => true, 'at' => '2026-10-20T10:00:01Z' }
      ai_turn = Telephony::AiVoice::TranscriptItemNormalizer.call(
        'speaker' => 'ai', 'text' => '{"response":"Добрый день"}', 'final' => true, 'at' => '2026-10-20T10:00:02Z'
      )
      normal_ai_call = create(
        :telephony_call_session,
        account: account,
        inbox: voice_inbox,
        number_binding: voice_inbox.telephony_number_binding,
        external_call_ref: 'ai-voice-normal-dialog-1',
        metadata: {
          'ai_voice' => {
            'enabled' => true,
            'final_transcript' => [caller_turn, { 'speaker' => 'ai', 'text' => '{"response":"Добрый день"}' }],
            'transcript' => { 'final_items' => [caller_turn, ai_turn] }
          }
        }
      )

      get "/api/v1/accounts/#{account.id}/telephony/calls/#{normal_ai_call.external_call_ref}", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include('raw_text', 'structured_response', '{"response"')
      ai_meta = response.parsed_body.dig('payload', 'metadata', 'ai_voice')
      expect(ai_meta.dig('transcript', 'final_items').pluck('text')).to eq(['Алло', 'Добрый день'])
      expect(ai_meta['final_transcript'].pluck('text')).to eq(['Алло', 'Добрый день'])
    end
  end

  describe 'GET /api/v1/accounts/:account_id/telephony/calls/operator_activity' do
    let(:operator) { create(:user, account: account, role: :agent, name: 'Aigerim Operator', display_name: 'Aigerim') }
    let(:colleague) { create(:user, account: account, role: :agent) }
    let(:colleague_headers) { colleague.create_new_auth_token }
    let(:conversation) { create(:conversation, account: account, inbox: voice_inbox) }
    let(:activity_path) { "/api/v1/accounts/#{account.id}/telephony/calls/operator_activity" }

    before do
      [operator, colleague].each { |user| create(:inbox_member, inbox: voice_inbox, user: user) }
    end

    def create_activity_session(overrides = {})
      create(
        :telephony_call_session,
        {
          account: account,
          conversation: conversation,
          contact: conversation.contact,
          inbox: voice_inbox,
          number_binding: voice_inbox.telephony_number_binding,
          direction: 'outbound',
          status: 'ringing',
          started_at: 5.seconds.ago,
          metadata: { 'metadata' => { 'chatwoot_user_id' => operator.id } }
        }.merge(overrides)
      )
    end

    it 'tells a colleague which operator is calling the client of the conversation' do
      session = create_activity_session

      get activity_path, params: { conversation_id: conversation.display_id }, headers: colleague_headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['payload']).to eq(
        [
          {
            'account_id' => account.id,
            'call_id' => session.external_call_ref,
            'conversation_id' => conversation.display_id,
            'operator_user_id' => operator.id,
            'operator_name' => 'Aigerim',
            'state' => 'calling'
          }
        ]
      )
    end

    it 'does not tell the operator about his own call' do
      create_activity_session

      get activity_path, params: { conversation_id: conversation.display_id }, headers: operator.create_new_auth_token

      expect(response.parsed_body['payload']).to eq([])
    end

    it 'leaves out calls that ended and lines that went stale' do
      create_activity_session(status: 'completed')
      create_activity_session(started_at: 10.minutes.ago)

      get activity_path, params: { conversation_id: conversation.display_id }, headers: colleague_headers

      expect(response.parsed_body['payload']).to eq([])
    end

    it 'reports every operator talking inside a communication thread' do
      account.enable_features!('communication_threads')
      thread = conversation.refresh_communication_thread!
      create_activity_session(status: 'in_progress', answered_at: 1.minute.ago)

      get activity_path, params: { communication_thread_id: thread.display_id }, headers: colleague_headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['payload']).to contain_exactly(
        include('operator_user_id' => operator.id, 'state' => 'talking', 'communication_thread_id' => thread.display_id)
      )
    end

    it 'shows nothing about a conversation the user cannot see' do
      create_activity_session
      outsider = create(:user, account: account, role: :agent)
      voice_inbox.inbox_members.where(user: outsider).destroy_all

      get activity_path, params: { conversation_id: conversation.display_id }, headers: outsider.create_new_auth_token

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['payload']).to eq([])
    end

    it 'does not leak calls of another account' do
      foreign_account = create(:account)
      foreign_account.enable_features!('channel_voice')
      foreign_conversation = create(:conversation, account: foreign_account)

      get activity_path, params: { conversation_id: foreign_conversation.display_id }, headers: colleague_headers

      expect(response.parsed_body['payload']).to eq([])
    end

    it 'requires the conversation' do
      get activity_path, headers: colleague_headers

      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe 'GET /api/v1/accounts/:account_id/telephony/calls' do
    it 'returns one completed logical call for multiple inbound operator branches' do
      logical_key = 'janus-inbound:shared-provider-call'
      primary_ref = 'sipuni:janus:79:primary-call-id'
      primary = create_history_session(
        call_ref: primary_ref,
        status: 'completed',
        logical_key: logical_key,
        group_ref: primary_ref,
        answered_at: 12.seconds.ago,
        ended_at: 2.seconds.ago
      )
      create_history_session(
        call_ref: 'sipuni:janus:80:duplicate-call-id',
        status: 'no_answer',
        logical_key: logical_key,
        group_ref: primary_ref,
        route_reason: 'duplicate_broadcast_branch'
      )
      create_history_session(
        call_ref: 'sipuni:janus:81:duplicate-call-id',
        status: 'rejected',
        logical_key: 'janus-inbound:late-branch-race-key',
        group_ref: 'sipuni:janus:80:duplicate-call-id',
        route_reason: 'duplicate_broadcast_branch'
      )

      get "/api/v1/accounts/#{account.id}/telephony/calls", headers: headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['meta']['count']).to eq(1)
      expect(response.parsed_body['payload']).to contain_exactly(
        include('id' => primary.id, 'call_ref' => primary_ref, 'status' => 'completed')
      )
    end

    it 'applies status filters to the logical call result instead of duplicate branches' do
      logical_key = 'janus-inbound:answered-provider-call'
      primary_ref = 'sipuni:janus:79:answered-call-id'
      create_history_session(
        call_ref: primary_ref,
        status: 'completed',
        logical_key: logical_key,
        group_ref: primary_ref,
        answered_at: 10.seconds.ago
      )
      create_history_session(
        call_ref: 'sipuni:janus:80:missed-branch-id',
        status: 'no_answer',
        logical_key: logical_key,
        group_ref: primary_ref,
        route_reason: 'duplicate_broadcast_branch'
      )

      get "/api/v1/accounts/#{account.id}/telephony/calls", params: { status: 'no_answer' }, headers: headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include('payload' => [], 'meta' => { 'count' => 0 })
    end

    it 'does not report a call as missed when it was answered on a leg other than the root' do
      logical_key = 'janus-inbound:non-root-winner'
      root_ref = 'sipuni:janus:1:root-leg'
      create_history_session(
        call_ref: root_ref, status: 'no_answer', logical_key: logical_key, group_ref: root_ref,
        created_at: 30.seconds.ago, ended_at: 20.seconds.ago
      )
      winner = create_history_session(
        call_ref: 'sipuni:janus:2:winner-leg', status: 'completed', logical_key: logical_key, group_ref: root_ref,
        created_at: 29.seconds.ago, answered_at: 25.seconds.ago, ended_at: 5.seconds.ago
      )
      create_history_session(
        call_ref: 'sipuni:janus:3:other-leg', status: 'no_answer', logical_key: logical_key, group_ref: root_ref,
        created_at: 28.seconds.ago, ended_at: 20.seconds.ago
      )

      get "/api/v1/accounts/#{account.id}/telephony/calls", params: { status: 'no_answer' }, headers: headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include('payload' => [], 'meta' => { 'count' => 0 })

      get "/api/v1/accounts/#{account.id}/telephony/calls", params: { status: 'completed' }, headers: headers

      expect(response.parsed_body['payload']).to contain_exactly(include('id' => winner.id, 'status' => 'completed'))
    end

    it 'still returns a logical call that nobody answered when its legs are closed as no answer' do
      logical_key = 'janus-inbound:nobody-answered'
      root_ref = 'sipuni:janus:1:unanswered-root'
      root = create_history_session(call_ref: root_ref, status: 'no_answer', logical_key: logical_key, group_ref: root_ref,
                                    created_at: 30.seconds.ago)
      create_history_session(call_ref: 'sipuni:janus:2:unanswered-leg', status: 'no_answer', logical_key: logical_key, group_ref: root_ref,
                             created_at: 29.seconds.ago)

      get "/api/v1/accounts/#{account.id}/telephony/calls", params: { status: 'no_answer' }, headers: headers

      expect(response.parsed_body['payload'].size).to eq(1)
      expect(response.parsed_body['payload'].first['call_ref']).to be_in([root.external_call_ref, 'sipuni:janus:2:unanswered-leg'])
    end

    it 'applies the limit to distinct logical calls and keeps separate real calls separate' do
      newest_ref = 'sipuni:janus:79:newest-call-id'
      5.times do |index|
        create_history_session(
          call_ref: "sipuni:janus:#{80 + index}:newest-duplicate-#{index}",
          status: 'no_answer',
          logical_key: 'janus-inbound:newest-real-call',
          group_ref: newest_ref,
          route_reason: 'duplicate_broadcast_branch',
          created_at: 1.minute.ago + (index / 1000.0)
        )
      end
      newest = create_history_session(
        call_ref: newest_ref,
        status: 'ringing',
        logical_key: 'janus-inbound:newest-real-call',
        group_ref: newest_ref,
        created_at: 1.minute.ago
      )
      older = create_history_session(
        call_ref: 'sipuni:janus:79:older-call-id',
        status: 'no_answer',
        logical_key: 'janus-inbound:older-real-call',
        group_ref: 'sipuni:janus:79:older-call-id',
        created_at: 2.minutes.ago
      )
      create_history_session(
        call_ref: 'sipuni:janus:79:oldest-call-id',
        status: 'completed',
        logical_key: 'janus-inbound:oldest-real-call',
        group_ref: 'sipuni:janus:79:oldest-call-id',
        created_at: 3.minutes.ago
      )

      get "/api/v1/accounts/#{account.id}/telephony/calls", params: { limit: 2 }, headers: headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['meta']['count']).to eq(2)
      expect(response.parsed_body['payload'].pluck('id')).to eq([newest.id, older.id])
    end

    it 'does not merge outbound calls even when a provider reuses a grouping value' do
      first = create_history_session(
        call_ref: 'sipuni:local:first-outbound',
        status: 'completed',
        logical_key: 'shared-outbound-key',
        group_ref: 'shared-outbound-ref',
        direction: 'outbound'
      )
      second = create_history_session(
        call_ref: 'sipuni:local:second-outbound',
        status: 'completed',
        logical_key: 'shared-outbound-key',
        group_ref: 'shared-outbound-ref',
        direction: 'outbound'
      )

      get "/api/v1/accounts/#{account.id}/telephony/calls", params: { direction: 'outbound' }, headers: headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['payload'].pluck('id')).to contain_exactly(first.id, second.id)
    end
  end

  it 'creates a local Janus SIP outbound call session' do
    create(:inbox_member, inbox: voice_inbox, user: administrator)

    post path,
         params: {
           inbox_id: voice_inbox.id,
           contact_id: contact.id
         },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:created)
    expect(response.parsed_body['call_sid']).to start_with('sipuni:local:')

    call_session = account.telephony_call_sessions.find_by!(external_call_ref: response.parsed_body['call_sid'])
    expect(call_session.conversation).to be_present
    expect(call_session.contact_id).to eq(contact.id)
    expect(call_session.inbox_id).to eq(voice_inbox.id)
    expect(call_session.number_binding.number_ref).to eq(voice_inbox.telephony_number_binding.number_ref)
    expect(call_session.status).to eq('created')
    expect(call_session.direction).to eq('outbound')
    expect(call_session.metadata['telephony_call_ref']).to eq(call_session.external_call_ref)
    expect(call_session.conversation.additional_attributes['telephony_call_ref']).to eq(call_session.external_call_ref)
  end

  it 'uses the inbox SIP profile instead of a legacy user agent binding for native SIP outbound calls' do
    create(
      :telephony_agent_binding,
      account: account,
      user: administrator,
      provider: 'sipuni',
      agent_ref: 'legacy-agent-1001',
      agent_aor: 'sip:1001@operator.example.test'
    )
    create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      internal_extension: '504',
      sip_username: '015856100014',
      agent_ref: 'local-profile-530-179-504',
      agent_aor: 'sip:504@ats01.kz.sipuni.com',
      availability_mode: 'browser_webphone'
    )

    post path,
         params: {
           inbox_id: voice_inbox.id,
           contact_id: contact.id
         },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:created)
    expect(response.parsed_body['browser_join_supported']).to be(true)

    call_session = account.telephony_call_sessions.find_by!(external_call_ref: response.parsed_body['call_sid'])
    expect(call_session.agent_binding_id).to be_nil
    expect(call_session.metadata['browser_join_supported']).to be(true)
    expect(call_session.metadata.dig('operator_identity', 'operator_identity_source')).to eq('sip_profile')
    expect(call_session.metadata.dig('operator_identity', 'operator_agent_ref')).to eq('local-profile-530-179-504')
  end

  it 'streams a stored OneLink runtime recording through an account-scoped route' do
    call_session = create_recorded_call_session('recording-call-1')
    recording_path = Rails.root.join('storage', call_session.metadata.dig('recording', 'storage_key'))
    FileUtils.mkdir_p(recording_path.dirname)
    File.binwrite(recording_path, "RIFF\x24\x00\x00\x00WAVEfmt ")

    get "/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}", headers: headers

    expect(response).to have_http_status(:ok)
    signed_recording_url = response.parsed_body.dig('payload', 'recording_url')
    expect(signed_recording_url).to start_with("/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}/recording?")
    expect(signed_recording_url).to include('recording_token=')

    get signed_recording_url

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('audio/wav')
    expect(response.headers['Content-Disposition']).to start_with('inline')
    expect(response.headers['X-Content-Type-Options']).to eq('nosniff')
    expect(response.body).to start_with('RIFF')

    get signed_recording_url.sub(/recording_token=[^&]+/, 'recording_token=tampered')

    expect(response).to have_http_status(:not_found)

    get "/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}/recording"

    expect(response).to have_http_status(:unauthorized)

    get "/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}/recording", headers: headers

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('audio/wav')
    expect(response.body).to start_with('RIFF')
  ensure
    FileUtils.rm_f(recording_path) if defined?(recording_path) && recording_path.present? && recording_path.present?
  end

  it 'stores a browser SIP recording upload and exposes it through the telephony recording route' do
    call_session = create_recorded_call_session(
      'asterisk_analog:local:recording-upload-1',
      {},
      recording_ref: nil,
      provider: 'asterisk_analog'
    )
    call_session.update!(status: 'completed', direction: 'outbound', ended_at: Time.current, duration_seconds: 3)
    mark_call_session_owned_by(call_session, administrator)
    recording_body = 'webm-audio-from-browser'
    upload_file = Tempfile.new(['janus-recording', '.webm'])
    upload_file.binmode
    upload_file.write(recording_body)
    upload_file.rewind

    post "/api/v1/accounts/#{account.id}/telephony/calls/#{CGI.escape(call_session.external_call_ref)}/upload_recording",
         params: {
           recording: Rack::Test::UploadedFile.new(upload_file.path, 'audio/webm', true),
           duration_ms: 3100
         },
         headers: headers

    expect(response).to have_http_status(:created)

    storage_key = call_session.reload.metadata.dig('recording', 'storage_key')
    recording_path = Rails.root.join('storage', storage_key)
    expect(storage_key).to start_with("voice-recordings/asterisk_analog/#{account.id}/#{call_session.id}/")
    expect(call_session).to have_attributes(recording_ref: storage_key)
    expect(call_session.metadata['recording']).to include(
      'content_type' => 'audio/webm',
      'sha256' => Digest::SHA256.hexdigest(recording_body),
      'writer' => 'browser_janus_media_recorder',
      'layout' => 'dual_channel',
      'channels' => 2,
      'channel_layout' => 'stereo',
      'channel_map' => {
        'channel_1' => 'user_audio',
        'channel_2' => 'peer_audio'
      }
    )
    expect(File.binread(recording_path)).to eq(recording_body)

    voice_message = call_session.voice_message_for_current_call
    signed_recording_url = voice_message.content_attributes.dig('data', 'recording_url')
    recording_url_prefix =
      "/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}/recording?"
    expect(signed_recording_url).to start_with(recording_url_prefix)

    get signed_recording_url

    expect([response.status, response.media_type, response.body]).to eq([200, 'audio/webm', recording_body])
  ensure
    upload_file&.close
    upload_file&.unlink
    FileUtils.rm_f(recording_path) if defined?(recording_path) && recording_path.present? && recording_path.present?
  end

  it 'rejects browser SIP recording uploads from another inbox-visible user' do
    call_session = create_recorded_call_session(
      'asterisk_analog:local:recording-upload-other-user',
      {},
      recording_ref: nil,
      provider: 'asterisk_analog'
    )
    mark_call_session_owned_by(call_session, administrator)
    other_agent = create(:user, account: account, role: :agent)
    create(:inbox_member, user: other_agent, inbox: voice_inbox)
    metadata = call_session.metadata.to_h.deep_stringify_keys
    metadata['metadata']['operator_candidate_user_ids'] = [other_agent.id]
    call_session.update!(metadata: metadata)
    upload_file = Tempfile.new(['janus-recording-other-user', '.webm'])
    upload_file.binmode
    upload_file.write('other-user-audio')
    upload_file.rewind

    post "/api/v1/accounts/#{account.id}/telephony/calls/#{CGI.escape(call_session.external_call_ref)}/upload_recording",
         params: { recording: Rack::Test::UploadedFile.new(upload_file.path, 'audio/webm', true) },
         headers: other_agent.create_new_auth_token

    expect(response).to have_http_status(:not_found)
    expect(call_session.reload.recording_ref).to be_nil
  ensure
    upload_file&.close
    upload_file&.unlink
  end

  it 'stores a browser SIP recording upload for Sipuni calls when provider recording is unavailable' do
    call_session = create_recorded_call_session(
      'sipuni:local:recording-upload-1',
      {},
      recording_ref: nil,
      provider: 'sipuni'
    )
    mark_call_session_owned_by(call_session, administrator)
    create(:inbox_member, inbox: voice_inbox, user: administrator)
    call_session.update!(
      direction: 'outbound',
      status: 'created',
      metadata: call_session.metadata.merge(
        'telephony_call_ref' => call_session.external_call_ref
      )
    )
    upload_file = Tempfile.new(['sipuni-recording', '.webm'])
    upload_file.binmode
    upload_file.write('duplicate-sipuni-audio')
    upload_file.rewind

    post "/api/v1/accounts/#{account.id}/telephony/calls/#{CGI.escape(call_session.external_call_ref)}/upload_recording",
         params: {
           recording: Rack::Test::UploadedFile.new(upload_file.path, 'audio/webm', true),
           duration_ms: 10_000,
           terminal_status: 'completed',
           reason: 'remote_hangup'
         },
         headers: headers

    expect(response).to have_http_status(:created)
    storage_key = call_session.reload.metadata.dig('recording', 'storage_key')
    expect(storage_key).to start_with("voice-recordings/sipuni/#{account.id}/#{call_session.id}/")
    expect(call_session.recording_ref).to eq(storage_key)
    expect(call_session.metadata['recording']).to include(
      'content_type' => 'audio/webm',
      'writer' => 'browser_janus_media_recorder'
    )
    expect(call_session).to have_attributes(
      status: 'completed',
      end_reason: 'remote_hangup',
      answered_at: be_within(1.second).of(call_session.ended_at - 10.seconds)
    )
    expect(call_session.ended_at).to be_present
    expect(call_session.events.where(event_type: 'session_completed')).to exist
  ensure
    upload_file&.close
    upload_file&.unlink
    FileUtils.rm_f(Rails.root.join('storage', storage_key)) if defined?(storage_key) && storage_key.present?
  end

  it 'does not persist recording when terminal release is rejected' do
    call_session = create_recorded_call_session(
      'sipuni:local:recording-terminal-release-rejected',
      {},
      recording_ref: nil,
      provider: 'sipuni'
    )
    mark_call_session_owned_by(call_session, administrator)
    call_session.update!(
      direction: 'outbound',
      status: 'created',
      metadata: call_session.metadata.merge(
        'telephony_call_ref' => call_session.external_call_ref
      )
    )
    upload_file = Tempfile.new(['sipuni-recording-release-rejected', '.webm'])
    upload_file.binmode
    upload_file.write('release-rejected-audio')
    upload_file.rewind
    allow(Telephony::OperatorCallRejectService).to receive(:new).and_raise(
      Telephony::Error.new(
        code: 'TERMINAL_RELEASE_FAILED',
        message: 'Terminal release failed',
        status: :unprocessable_content
      )
    )
    expect(Telephony::BrowserRecordingUploadService).not_to receive(:perform!)

    post "/api/v1/accounts/#{account.id}/telephony/calls/#{CGI.escape(call_session.external_call_ref)}/upload_recording",
         params: {
           recording: Rack::Test::UploadedFile.new(upload_file.path, 'audio/webm', true),
           terminal_status: 'completed',
           reason: 'remote_hangup'
         },
         headers: headers

    expect(response).to have_http_status(:unprocessable_content)
    expect(call_session.reload).to have_attributes(
      status: 'created',
      recording_ref: nil,
      ended_at: nil
    )
    expect(call_session.events.where(event_type: %w[recording_ready session_completed])).not_to exist
  ensure
    upload_file&.close
    upload_file&.unlink
    FileUtils.rm_rf(
      Rails.root.join('storage/voice-recordings/sipuni', account.id.to_s, call_session&.id.to_s)
    )
  end

  it 'does not accept browser recording uploads with an explicit non-audio content type' do
    call_session = create_recorded_call_session(
      'binotel:local:recording-upload-unsupported-mime',
      {},
      recording_ref: nil,
      provider: 'binotel'
    )
    mark_call_session_owned_by(call_session, administrator)
    upload_file = Tempfile.new(['not-audio-recording', '.webm'])
    upload_file.binmode
    upload_file.write('not-audio')
    upload_file.rewind

    post "/api/v1/accounts/#{account.id}/telephony/calls/#{CGI.escape(call_session.external_call_ref)}/upload_recording",
         params: { recording: Rack::Test::UploadedFile.new(upload_file.path, 'application/x-msdownload', true) },
         headers: headers

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['code']).to eq('RECORDING_CONTENT_TYPE_UNSUPPORTED')
    expect(call_session.reload.recording_ref).to be_nil
  ensure
    upload_file&.close
    upload_file&.unlink
  end

  it 'streams a signed WhatsApp runtime recording when the call ref contains dots and padding' do
    call_ref = 'whatsapp:wacid.IhggMDBENkUxMUQ3QTNGMzZGMjE0QjVBMTA0QUYwNzM0MjUcGAs3NzA4MDA4NzQyMRUCABUIAA=='
    storage_key = 'voice-recordings/1/whatsapp-wacid-safe/recording.wav'
    call_session = create_recorded_call_session(
      call_ref,
      recording_metadata.merge('storage_key' => storage_key),
      recording_ref: storage_key
    )
    recording_path = Rails.root.join('storage', call_session.metadata.dig('recording', 'storage_key'))
    FileUtils.mkdir_p(recording_path.dirname)
    File.binwrite(recording_path, "RIFF\x24\x00\x00\x00WAVEfmt ")

    get "/api/v1/accounts/#{account.id}/telephony/calls/#{CGI.escape(call_ref)}", headers: headers

    expect(response).to have_http_status(:ok)
    signed_recording_url = response.parsed_body.dig('payload', 'recording_url')
    expect(signed_recording_url).to include('recording_token=')

    get signed_recording_url

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('audio/wav')
    expect(response.body).to start_with('RIFF')
  ensure
    FileUtils.rm_f(recording_path) if defined?(recording_path) && recording_path.present? && recording_path.present?
  end

  it 'rejects an invalid signed recording playback URL without falling back to account auth' do
    call_session = create_recorded_call_session('invalid-token-recording-call')

    get "/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}/recording?recording_token=invalid"

    expect(response).to have_http_status(:not_found)
  end

  it 'rejects a signed recording token minted for another account call session' do
    call_session = create_recorded_call_session('target-token-recording-call')
    other_account = create(:account)
    other_account.enable_features!('channel_voice')
    other_call_session = create(
      :telephony_call_session,
      account: other_account,
      external_call_ref: 'other-token-recording-call',
      recording_ref: 'voice-recordings/999/other-token-recording-call/recording.wav',
      metadata: {
        'recording' => recording_metadata.merge('storage_key' => 'voice-recordings/999/other-token-recording-call/recording.wav')
      }
    )
    other_storage_key = other_call_session.metadata.dig('recording', 'storage_key')
    other_token = Telephony::CallRecordingPlaybackUrl.token_for(other_call_session, storage_key: other_storage_key)

    get "/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}/recording",
        params: { recording_token: other_token }

    expect(response).to have_http_status(:not_found)
  end

  it 'returns and redirects to an account-scoped external provider recording URL' do
    external_url = 'https://cloud.vconsult.kz/api/recordings/operator-call.wav'
    call_session = create_recorded_call_session(
      'external-recording-call',
      recording_metadata.merge('storage_key' => nil, 'recording_ref' => external_url),
      recording_ref: external_url
    )

    get "/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}", headers: headers

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'recording_url')).to eq(external_url)

    get "/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}/recording", headers: headers

    expect(response).to redirect_to(external_url)
  end

  it 'returns and proxies a Sipuni external recording through a same-origin signed URL' do
    external_url = 'https://sipuni.com/api/crm/record?id=1782816260.483832&hash=recording-signature&user=015856'
    call_session = create_recorded_call_session(
      'sipuni-recording-call',
      recording_metadata.merge('storage_key' => nil, 'recording_ref' => external_url, 'recording_url' => external_url),
      recording_ref: external_url,
      provider: 'sipuni'
    )
    allow(SafeFetch).to receive(:resolve_public_ip!).and_return('93.184.216.34')
    stub_request(:get, external_url)
      .with(headers: { 'User-Agent' => 'OneLink-RecordingPlayback/1.0', 'Range' => 'bytes=0-24575' })
      .to_return(status: 200, body: "RIFF\x24\x00\x00\x00WAVEfmt ", headers: { 'Content-Type' => 'audio/wav' })

    get "/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}", headers: headers

    expect(response).to have_http_status(:ok)
    signed_recording_url = response.parsed_body.dig('payload', 'recording_url')
    expect(signed_recording_url).to start_with("/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}/recording?")
    expect(signed_recording_url).to include('recording_token=')

    get signed_recording_url

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('audio/wav')
    expect(response.body).to start_with('RIFF')

    cached_storage_key = call_session.reload.metadata.dig('recording', 'storage_key')
    expect(cached_storage_key).to start_with("voice-recordings/sipuni/#{account.id}/#{call_session.id}/")
    expect(File.binread(Rails.root.join('storage', cached_storage_key))).to start_with('RIFF')

    get signed_recording_url

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('audio/wav')
    expect(response.body).to start_with('RIFF')
    expect(a_request(:get, external_url).with(headers: { 'Range' => 'bytes=0-24575' })).to have_been_made.once
  ensure
    FileUtils.rm_f(Rails.root.join('storage', cached_storage_key)) if defined?(cached_storage_key) && cached_storage_key.present?
  end

  it 'proxies slow Sipuni recordings with small byte ranges before caching them' do
    external_url = 'https://sipuni.com/api/crm/record?id=1782816261.483833&hash=recording-signature&user=015856'
    call_session = create_recorded_call_session(
      'sipuni-range-recording-call',
      recording_metadata.merge('storage_key' => nil, 'recording_ref' => external_url, 'recording_url' => external_url),
      recording_ref: external_url,
      provider: 'sipuni'
    )
    first_chunk = 'a' * Telephony::ExternalRecordingPlaybackProxy::RANGE_CHUNK_BYTES
    last_chunk = 'b' * 4096
    allow(SafeFetch).to receive(:resolve_public_ip!).and_return('93.184.216.34')
    stub_request(:get, external_url)
      .with(headers: { 'User-Agent' => 'OneLink-RecordingPlayback/1.0', 'Range' => 'bytes=0-24575' })
      .to_return(status: 206, body: first_chunk, headers: { 'Content-Type' => 'audio/mpeg' })
    stub_request(:get, external_url)
      .with(headers: { 'User-Agent' => 'OneLink-RecordingPlayback/1.0', 'Range' => 'bytes=24576-49151' })
      .to_return(status: 206, body: last_chunk, headers: { 'Content-Type' => 'audio/mpeg' })

    get "/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}", headers: headers
    signed_recording_url = response.parsed_body.dig('payload', 'recording_url')

    get signed_recording_url

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('audio/mpeg')
    expect(response.body).to eq(first_chunk + last_chunk)

    cached_storage_key = call_session.reload.metadata.dig('recording', 'storage_key')
    expect(cached_storage_key).to start_with("voice-recordings/sipuni/#{account.id}/#{call_session.id}/")
    expect(call_session.metadata.dig('recording', 'byte_size')).to eq(first_chunk.bytesize + last_chunk.bytesize)
    expect(a_request(:get, external_url).with(headers: { 'Range' => 'bytes=0-24575' })).to have_been_made.once
    expect(a_request(:get, external_url).with(headers: { 'Range' => 'bytes=24576-49151' })).to have_been_made.once
  ensure
    FileUtils.rm_f(Rails.root.join('storage', cached_storage_key)) if defined?(cached_storage_key) && cached_storage_key.present?
  end

  it 'retries a not-yet-ready Sipuni recording range before caching it' do
    external_url = 'https://sipuni.com/api/crm/record?id=1782837791.495454&hash=recording-signature&user=015856'
    call_session = create_recorded_call_session(
      'sipuni-delayed-recording-call',
      recording_metadata.merge('storage_key' => nil, 'recording_ref' => external_url, 'recording_url' => external_url),
      recording_ref: external_url,
      provider: 'sipuni'
    )
    allow(SafeFetch).to receive(:resolve_public_ip!).and_return('93.184.216.34')
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch)
      .with('TELEPHONY_EXTERNAL_RECORDING_RANGE_RETRY_DELAY_SECONDS', anything)
      .and_return('0.001')
    stub_request(:get, external_url)
      .with(headers: { 'User-Agent' => 'OneLink-RecordingPlayback/1.0', 'Range' => 'bytes=0-24575' })
      .to_timeout
      .then
      .to_return(status: 200, body: "ID3\x04incoming", headers: { 'Content-Type' => 'audio/mpeg' })

    get "/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}", headers: headers
    signed_recording_url = response.parsed_body.dig('payload', 'recording_url')

    get signed_recording_url

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('audio/mpeg')
    expect(response.body).to start_with('ID3')

    cached_storage_key = call_session.reload.metadata.dig('recording', 'storage_key')
    expect(cached_storage_key).to start_with("voice-recordings/sipuni/#{account.id}/#{call_session.id}/")
    expect(a_request(:get, external_url).with(headers: { 'Range' => 'bytes=0-24575' })).to have_been_made.twice
  ensure
    FileUtils.rm_f(Rails.root.join('storage', cached_storage_key)) if defined?(cached_storage_key) && cached_storage_key.present?
  end

  it 'does not expose a second tenant recording through a support session scoped to this tenant' do
    other_account = create(:account)
    other_account.enable_features!('channel_voice')
    other_channel = create(
      :channel_voice, :sipuni, account: other_account, phone_number: '+15551230001'
    )
    other_contact = create(:contact, account: other_account, phone_number: '+15551230002')
    other_conversation = create(
      :conversation, account: other_account, inbox: other_channel.inbox, contact: other_contact
    )
    create(
      :telephony_call_session,
      account: other_account,
      provider: 'sipuni',
      external_call_ref: 'support-scope-other-tenant-call',
      conversation: other_conversation,
      inbox: other_channel.inbox,
      number_binding: other_channel.inbox.telephony_number_binding,
      contact: other_contact,
      recording_ref: 'voice-recordings/sipuni/other-tenant/call.wav',
      metadata: { 'recording' => { 'storage_key' => 'voice-recordings/sipuni/other-tenant/call.wav' } }
    )
    create(:account_user, account: other_account, user: administrator, role: :administrator)
    support_actor = create(:super_admin)
    grant = SuperAdmin::ImpersonationService.issue_grant!(
      actor: support_actor, account: account, target_user: administrator
    )
    post '/auth/sign_in', params: { email: administrator.email, sso_auth_token: grant.token }, as: :json
    expect(response).to have_http_status(:success)
    support_headers = response.headers.slice('access-token', 'client', 'uid')

    get "/api/v1/accounts/#{other_account.id}/telephony/calls/support-scope-other-tenant-call/recording",
        headers: support_headers

    expect(response).to have_http_status(:unauthorized)

    get '/auth/validate_token', headers: support_headers, as: :json
    expect(response).to have_http_status(:success)
    validated_headers = support_headers.merge(response.headers.slice('access-token', 'client', 'uid'))
    expect(validated_headers['client']).to eq(support_headers['client'])
    expect(response.parsed_body.dig('payload', 'data')).not_to include('access_token')

    get "/api/v1/accounts/#{other_account.id}/telephony/calls/support-scope-other-tenant-call/recording",
        headers: validated_headers
    expect(response).to have_http_status(:unauthorized)

    storage_key = "voice-recordings/sipuni/#{account.id}/support-scoped/recording.wav"
    recording_path = Rails.root.join('storage', storage_key)
    FileUtils.mkdir_p(recording_path.dirname)
    File.binwrite(recording_path, 'scoped call audio')
    active_session = create_recorded_call_session(
      'support-scope-active-call',
      recording_metadata.merge('storage_key' => storage_key),
      recording_ref: storage_key
    )
    get "/api/v1/accounts/#{account.id}/telephony/calls/#{active_session.external_call_ref}/recording",
        headers: validated_headers
    expect(response).to have_http_status(:ok)
    expect(response.body).to eq('scoped call audio')

    travel 16.minutes do
      get "/api/v1/accounts/#{account.id}/telephony/calls/#{active_session.external_call_ref}/recording",
          headers: validated_headers
      expect(response).to have_http_status(:unauthorized)
    end
  ensure
    FileUtils.rm_f(recording_path) if defined?(recording_path) && recording_path.present?
  end

  it 'does not expose another account recording for the same call ref' do
    other_account = create(:account)
    create(:telephony_call_session, account: other_account, external_call_ref: 'other-recording-call', metadata: recording_metadata)

    get "/api/v1/accounts/#{account.id}/telephony/calls/other-recording-call/recording", headers: headers

    expect(response).to have_http_status(:not_found)
  end

  it 'rejects recording storage keys outside the OneLink recording root' do
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'unsafe-recording-call',
      metadata: { 'recording' => recording_metadata.merge('storage_key' => '../secrets.wav') }
    )

    get "/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}/recording", headers: headers

    expect(response).to have_http_status(:not_found)
  end

  it 'rejects recording storage keys that resolve through symlinks outside storage' do
    call_session = create_recorded_call_session('symlink-recording-call')
    outside_path = Rails.root.join('tmp/recording-secret.wav')
    symlink_path = Rails.root.join('storage', call_session.metadata.dig('recording', 'storage_key'))
    FileUtils.mkdir_p(symlink_path.dirname)
    File.binwrite(outside_path, 'secret audio')
    FileUtils.ln_s(outside_path, symlink_path)

    get "/api/v1/accounts/#{account.id}/telephony/calls/#{call_session.external_call_ref}/recording", headers: headers

    expect(response).to have_http_status(:not_found)
  ensure
    FileUtils.rm_f(symlink_path) if defined?(symlink_path) && symlink_path.present?
    FileUtils.rm_f(outside_path) if defined?(outside_path) && outside_path.present?
  end

  def create_recorded_call_session(call_ref, metadata = recording_metadata, recording_ref: metadata['storage_key'], provider: 'sipuni')
    conversation = create(:conversation, account: account, inbox: voice_inbox, contact: contact)
    create(
      :telephony_call_session,
      account: account,
      provider: provider,
      conversation: conversation,
      inbox: voice_inbox,
      contact: contact,
      number_binding: voice_inbox.telephony_number_binding,
      external_call_ref: call_ref,
      recording_ref: recording_ref,
      metadata: { 'recording' => metadata }
    )
  end

  def create_history_session(call_ref:, status:, logical_key:, group_ref:, **attributes)
    route_reason = attributes.delete(:route_reason)
    direction = attributes.delete(:direction) || 'inbound'
    route_metadata = {
      'logical_call_key' => logical_key,
      'logical_call_group_ref' => group_ref,
      'route_reason' => route_reason
    }.compact

    create(
      :telephony_call_session,
      account: account,
      conversation: create(:conversation, account: account, inbox: voice_inbox, contact: contact),
      inbox: voice_inbox,
      contact: contact,
      number_binding: voice_inbox.telephony_number_binding,
      provider: 'sipuni',
      external_call_ref: call_ref,
      status: status,
      direction: direction,
      metadata: { 'metadata' => route_metadata },
      **attributes
    )
  end

  def mark_call_session_owned_by(call_session, user)
    metadata = call_session.metadata.to_h.deep_dup.deep_stringify_keys
    route_metadata = metadata['metadata'].is_a?(Hash) ? metadata['metadata'] : {}
    metadata['metadata'] = route_metadata.merge('chatwoot_user_id' => user.id)
    call_session.update!(metadata: metadata)
  end

  def recording_metadata
    {
      'storage_key' => 'voice-recordings/1/recording-call-1/recording.wav',
      'content_type' => 'audio/wav',
      'byte_size' => 16,
      'source' => 'onelink_runtime'
    }
  end
end
