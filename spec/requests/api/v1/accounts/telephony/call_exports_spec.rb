require 'rails_helper'

RSpec.describe 'Telephony call exports', type: :request do
  let(:account) { create(:account) }
  let(:inbox) { create(:channel_voice, :sipuni, account: account).inbox }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:headers) { { api_access_token: agent.access_token.token } }
  let(:export_path) { "/api/v1/accounts/#{account.id}/telephony/calls/export" }
  let(:mcp_path) { "/api/v1/accounts/#{account.id}/mcp" }
  let(:mcp_tool) { 'api__export_call_transcripts' }
  let(:period) { { since: '2026-10-20', until: '2026-10-20' } }
  let(:quality) do
    {
      'score_pct' => 88, 'raw_score_pct' => 87.5, 'grade' => 'good', 'red_flag' => false, 'earned_points' => 7,
      'missed_keys' => ['next_step'],
      'items' => [{ 'key' => 'greeting', 'choice' => 'yes', 'confidence' => 0.9 }]
    }
  end

  before do
    account.enable_features!('channel_voice')
    create(:inbox_member, inbox: inbox, user: agent)
  end

  describe 'GET /api/v1/accounts/:account_id/telephony/calls/export' do
    it 'returns stored quality and existing call details, with null for an unevaluated call' do
      evaluated = create_evaluated_call
      unevaluated = create_call

      get export_path, params: period, headers: headers

      expect(response).to have_http_status(:ok)
      expect(response).to conform_schema(200)
      expect(response.parsed_body.fetch('payload')).to match(
        [include('call_id' => evaluated.id, 'call_quality' => quality, 'channels' => 2, 'outcome' => 'booked',
                 'topics' => ['registration'], 'summary' => 'Appointment booked.', 'transcript' => 'Hello.'),
         include('call_id' => unevaluated.id, 'call_quality' => nil)]
      )
    end

    it 'appends the quality object as JSON in CSV for administrators and leaves unevaluated cells empty' do
      account.account_users.find_by!(user: agent).update!(role: :administrator)
      create_evaluated_call
      create_call

      get export_path, params: period.merge(format: 'csv'), headers: headers

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq('text/csv')
      expect(response.headers.fetch('Content-Disposition')).to include('attachment', 'call-transcripts.csv')
      csv = CSV.parse(response.body, headers: true)
      expect(csv.headers.last(2)).to eq(%w[transcript call_quality])
      expect(JSON.parse(csv[0]['call_quality'])).to eq(quality)
      expect(csv[1]['call_quality']).to be_blank
    end

    it 'filters by a workspace user inside the existing date and inbox restrictions' do
      binding = create(:telephony_agent_binding, account: account)
      matching_call = create_evaluated_call(agent_binding: binding)
      create_call(agent_binding: create(:telephony_agent_binding, account: account))
      unassigned_inbox = create(:inbox, account: account)
      unassigned_inbox.inbox_members.find_by!(user: agent).destroy!
      create_call(agent_binding: binding, inbox: unassigned_inbox)
      create_call(agent_binding: binding, started_at: Time.zone.parse('2026-10-21'))
      create_call

      get export_path, params: period.merge(user_id: binding.user_id), headers: headers

      expect(response).to have_http_status(:ok)
      expect(response).to conform_schema(200)
      expect(response.parsed_body.fetch('payload')).to contain_exactly(
        include('call_id' => matching_call.id, 'assignee_name' => binding.user.name)
      )
    end

    it 'returns an empty list for a user outside the workspace' do
      foreign_binding = create(:telephony_agent_binding)
      create_call(agent_binding: foreign_binding)
      create_call(agent_binding: create(:telephony_agent_binding, account: account, user: foreign_binding.user))
      create_call(metadata: { 'operator_claim' => { 'user_id' => foreign_binding.user_id } })

      get export_path, params: period.merge(user_id: foreign_binding.user_id), headers: headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch('payload')).to be_empty
    end

    it 'filters SIP answers and binding calls by the actual operator' do
      binding = create(:telephony_agent_binding, account: account)
      profile = create(:telephony_sip_profile, account: account, inbox: inbox, user: binding.user)
      conversation = create(:conversation, account: account, inbox: inbox, assignee: agent)
      claim = { 'user_id' => profile.user_id, 'sip_profile_id' => profile.id, 'internal_extension' => profile.internal_extension }
      answered = create_call(conversation: conversation, direction: 'inbound', metadata: { 'operator_claim' => claim })
      bound = create_call(agent_binding: binding)
      create_call(conversation: conversation, direction: 'inbound',
                  metadata: { 'metadata' => { 'operator_candidate_user_ids' => [profile.user_id] } })

      get export_path, params: period.merge(user_id: profile.user_id), headers: headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch('payload')).to contain_exactly(
        include('call_id' => answered.id, 'assignee_name' => profile.user.name),
        include('call_id' => bound.id, 'assignee_name' => profile.user.name)
      )
    end

    it 'rejects an impossible end date' do
      get export_path, params: { since: '2026-02-01', until: '2026-02-31' }, headers: headers

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include('code' => 'VALIDATION_ERROR')
    end

    it 'rejects a token without membership in the requested workspace' do
      foreign_account = create(:account)
      foreign_account.enable_features!('channel_voice')

      get "/api/v1/accounts/#{foreign_account.id}/telephony/calls/export", params: period, headers: headers

      expect(response).to have_http_status(:unauthorized)
    end

    it 'requires authentication' do
      get export_path, params: period

      expect(response).to have_http_status(:unauthorized)
    end

    ['', '0', '-1', '123abc', '1.5', '2147483648', ['1'], { id: '1' }].each do |value|
      it "rejects user_id #{value.inspect}" do
        get export_path, params: period.merge(user_id: value), headers: headers

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to include('code' => 'VALIDATION_ERROR', 'error' => 'user_id must be a positive 32-bit integer')
      end
    end
  end

  context 'with a role limited to assigned and participating conversations' do
    let(:other_agent) { create(:user, account: account, role: :agent) }
    let(:assigned) { create(:conversation, account: account, inbox: inbox, assignee: agent) }
    let(:participating) { create(:conversation, account: account, inbox: inbox, assignee: other_agent) }
    let(:restricted) { create(:conversation, account: account, inbox: inbox, assignee: other_agent) }

    before do
      role = create(:custom_role, account: account, permissions: ['conversation_participating_manage'])
      account.account_users.find_by!(user: agent).update!(custom_role: role)
      create(:conversation_participant, account: account, conversation: participating, user: agent)
    end

    it 'exports only visible conversations via REST and MCP', :aggregate_failures do
      allowed_calls = [assigned, participating].map { |conversation| create_evaluated_call(conversation: conversation) }
      create_evaluated_call(conversation: restricted)
      create_evaluated_call.update!(conversation: nil)

      get export_path, params: period, headers: headers

      expect(response).to have_http_status(:ok)
      expected_rows = allowed_calls.map { |call| include('call_id' => call.id, 'call_quality' => quality, 'transcript' => 'Hello.') }
      expect(response.parsed_body.fetch('payload')).to match_array(expected_rows)

      result = call_mcp_export(period)

      expect(result['isError']).to be(false)
      expect(result.dig('structuredContent', 'payload')).to match_array(expected_rows)
    end

    it 'honors the custom role when the workspace membership is an administrator' do
      account.account_users.find_by!(user: agent).update!(role: :administrator)
      visible_call = create_evaluated_call(conversation: assigned)
      create_evaluated_call(conversation: restricted)

      get export_path, params: period, headers: headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch('payload')).to contain_exactly(include('call_id' => visible_call.id, 'call_quality' => quality))
    end
  end

  describe 'OneLink MCP' do
    it 'discovers and invokes the export as a read-only tool with the same user filter' do
      binding = create(:telephony_agent_binding, account: account)
      expected_call = create_evaluated_call(agent_binding: binding)
      create_call
      post mcp_path, params: { jsonrpc: '2.0', id: 1, method: 'tools/list' }, headers: headers, as: :json

      expect(response).to have_http_status(:ok)
      tool = response.parsed_body.dig('result', 'tools').find { |entry| entry['name'] == mcp_tool }
      expect(tool.dig('annotations', 'readOnlyHint')).to be(true)
      expect(tool.dig('inputSchema', 'properties')).to include('user_id' => include('type' => 'integer'))
      expect(tool.dig('inputSchema', 'required')).to contain_exactly('since', 'until')

      result = call_mcp_export(period.merge(user_id: binding.user_id))

      expect(result['isError']).to be(false)
      expect(result.dig('structuredContent', 'payload')).to contain_exactly(include('call_id' => expected_call.id, 'call_quality' => quality))
    end

    it 'redacts CSV cells and preserves quoting, all 17 columns and the stored quality' do
      account.account_users.find_by!(user: agent).update!(role: :administrator)
      stored_quality = quality.merge('access_token' => 'fixture-only')
      create_evaluated_call(transcription: { 'summary' => "Note, \"quoted\"\npassword=fixture-only", 'call_quality' => stored_quality })
      create_call

      result = call_mcp_export(period.merge(format: 'csv'))
      csv = result.dig('content', 0, 'text')

      expect(result['isError']).to be(false)
      expect(csv).not_to include('fixture-only')
      expect(CSV.parse(csv).map(&:size)).to eq([17, 17, 17])
      rows = CSV.parse(csv, headers: true)
      expect(rows.headers.last(3)).to eq(%w[summary transcript call_quality])
      expect(rows[0].to_h).to include('summary' => "Note, \"quoted\"\n[FILTERED]", 'transcript' => 'Hello.')
      expect(JSON.parse(rows[0]['call_quality'])).to eq(quality.merge('access_token' => '[FILTERED]'))
      expect(rows[1]['call_quality']).to be_blank
    end

    context 'with a CSV response over SSE' do
      subject(:result) { call_mcp_export(period.merge(format: 'csv'), accept: 'text/event-stream') }

      let(:csv_body) { "call_id,summary\r\n1,\"Запись, password=fixture-only\"\r\n".b }

      before do
        allow(Rails.application).to receive(:call).and_wrap_original do |application, env|
          if env['PATH_INFO'] == export_path
            [200, { 'content-type' => 'text/csv; charset=utf-8' }, [csv_body]]
          else
            application.call(env)
          end
        end
      end

      it 'redacts UTF-8 Cyrillic in a binary-tagged CSV response' do
        expect(result['isError']).to be(false)
        expect(CSV.parse(result.dig('content', 0, 'text'))).to eq([%w[call_id summary], ['1', 'Запись, [FILTERED]']])
      end

      {
        'a damaged byte' => "call_id,summary\n1,\xFF\n".b,
        'an unclosed quote' => "call_id,summary\n1,\"unfinished\n"
      }.each do |description, body|
        context "with #{description}" do
          let(:csv_body) { body }

          it 'returns the structured tool error' do
            expect(result).to include(
              'isError' => true,
              'structuredContent' => { 'code' => 'execution_failed', 'message' => 'OpenAPI tool execution failed', 'status' => nil }
            )
          end
        end
      end
    end
  end

  def call_mcp_export(arguments, accept: 'application/json')
    post mcp_path, params: { jsonrpc: '2.0', id: 2, method: 'tools/call', params: {
      name: mcp_tool, arguments: arguments
    } }, headers: headers.merge('Accept' => accept), as: :json

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq(accept)
    return response.parsed_body.fetch('result') if accept == 'application/json'

    event_prefix = "event: message\ndata: "
    body = response.body
    expect(body).to start_with(event_prefix)
    JSON.parse(body.delete_prefix(event_prefix)).fetch('result')
  end

  def create_evaluated_call(transcription: {}, **attributes)
    defaults = {
      'call_quality' => quality, 'channels' => 2, 'outcome' => 'booked', 'topics' => ['registration'],
      'summary' => 'Appointment booked.', 'text' => 'Hello.'
    }
    create_call(metadata: { 'recording' => { 'transcription' => defaults.merge(transcription) } }, **attributes)
  end

  def create_call(inbox: self.inbox, conversation: create(:conversation, account: inbox.account, inbox: inbox), **attributes)
    create(:telephony_call_session, account: inbox.account, inbox: inbox, conversation: conversation,
                                    number_binding: inbox.telephony_number_binding, status: 'completed',
                                    started_at: Time.zone.parse('2026-10-20 23:59:59'), **attributes)
  end
end
