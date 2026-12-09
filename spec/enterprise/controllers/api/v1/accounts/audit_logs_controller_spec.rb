require 'rails_helper'

RSpec.describe 'Enterprise Audit API', type: :request do
  let!(:account) { create(:account) }
  let!(:admin) { create(:user, account: account, role: :administrator) }
  let!(:inbox) { create(:inbox, account: account) }

  describe 'GET /api/v1/accounts/{account.id}/audit_logs' do
    context 'when it is an un-authenticated user' do
      it 'does not fetch audit logs associated with the account' do
        get "/api/v1/accounts/#{account.id}/audit_logs",
            as: :json
        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated normal user' do
      let(:user) { create(:user, account: account) }

      it 'fetches audit logs associated with the account' do
        get "/api/v1/accounts/#{account.id}/audit_logs",
            headers: user.create_new_auth_token,
            as: :json
        expect(response).to have_http_status(:unauthorized)
      end
    end

    # check for response in parse
    context 'when it is an authenticated admin user' do
      it 'returns empty array if feature is not enabled' do
        get "/api/v1/accounts/#{account.id}/audit_logs",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        json_response = JSON.parse(response.body)
        expect(json_response['audit_logs']).to eql([])
      end

      it 'fetches audit logs associated with the account' do
        account.enable_features(:audit_logs)
        account.save!

        get "/api/v1/accounts/#{account.id}/audit_logs",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        json_response = JSON.parse(response.body)
        inbox_log = json_response['audit_logs'].find do |audit_log|
          audit_log['auditable_type'] == 'Inbox' && audit_log['action'] == 'create' &&
            audit_log.dig('auditable', 'id') == inbox.id
        end
        expect(inbox_log).to be_present
        expect(inbox_log['auditable']['channel_type']).to eql(inbox.display_channel_type)
        expect(inbox_log['audited_changes']['name']).to eql(inbox.name)
        expect(inbox_log['associated_id']).to eql(account.id)
        # contains audit log for account user as well
        # contains audit logs for account update(enable audit logs)
        expect(json_response.slice('current_page', 'per_page', 'total_entries')).to eql(
          'current_page' => 1,
          'per_page' => 25,
          'total_entries' => 4
        )
      end

      # The Agent Bots were removed, their audit history stays: the entry is listed, without an object payload.
      it 'lists the history of an object whose class no longer exists' do
        account.enable_features(:audit_logs)
        account.save!
        # rubocop:disable Rails/SkipsModelValidations
        Audited::Audit.insert_all!(
          [{ auditable_type: 'AgentBot', auditable_id: 41, associated_type: 'Account', associated_id: account.id,
             action: 'destroy', audited_changes: { 'name' => 'Old bot' }, created_at: Time.current }]
        )
        # rubocop:enable Rails/SkipsModelValidations

        get "/api/v1/accounts/#{account.id}/audit_logs",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        bot_log = response.parsed_body['audit_logs'].find { |audit_log| audit_log['auditable_type'] == 'AgentBot' }
        expect(bot_log).to include('auditable_id' => 41, 'action' => 'destroy', 'auditable' => nil)
        expect(bot_log['audited_changes']).to eq('name' => 'Old bot')
      end

      # An entry written before the channel secrets were filtered at write time is filtered when it is read
      it 'never returns a channel secret stored in an older entry' do
        account.enable_features(:audit_logs)
        account.save!
        # rubocop:disable Rails/SkipsModelValidations
        Audited::Audit.insert_all!(
          [{ auditable_type: 'Inbox', auditable_id: inbox.id, associated_type: 'Account', associated_id: account.id, action: 'update',
             audited_changes: { 'string_session' => [nil, 'stored-telethon-session'], 'provider_config' => [{}, { 'api_key' => 'k-1' }],
                                'runtime_state' => [{ 'sync_groups' => false },
                                                    { 'sync_groups' => true, 'qr_login_url' => 'tg://login?token=t-1' }] },
             created_at: Time.current }]
        )
        # rubocop:enable Rails/SkipsModelValidations

        get "/api/v1/accounts/#{account.id}/audit_logs",
            headers: admin.create_new_auth_token,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response.body).not_to include('stored-telethon-session', 'k-1', 'token=t-1')
        session_log = response.parsed_body['audit_logs'].find { |audit_log| audit_log['audited_changes'].to_h.key?('string_session') }
        expect(session_log['audited_changes']).to eq(
          'string_session' => [nil, '[FILTERED]'],
          'provider_config' => [{}, { 'api_key' => '[FILTERED]' }],
          'runtime_state' => [{ 'sync_groups' => false }, { 'sync_groups' => true }]
        )
      end

      it 'filters audit logs by date range, action_type, auditable_type, and search query safely' do
        account.enable_features(:audit_logs)
        account.save!
        # rubocop:disable Rails/SkipsModelValidations
        Audited::Audit.insert_all!(
          [
            {
              auditable_type: 'Webhook', auditable_id: 901, associated_type: 'Account', associated_id: account.id,
              action: 'create', username: 'alice@example.com', remote_address: '10.20.30.40',
              audited_changes: { 'url' => 'https://example.com', 'api_key' => 'super-secret-value' },
              created_at: Time.zone.parse('2026-11-10 12:00:00')
            },
            {
              auditable_type: 'Team', auditable_id: 902, associated_type: 'Account', associated_id: account.id,
              action: 'destroy', username: 'bob@example.com', remote_address: '10.20.30.99',
              audited_changes: { 'name' => 'Support' },
              created_at: Time.zone.parse('2026-11-20 12:00:00')
            }
          ]
        )
        # rubocop:enable Rails/SkipsModelValidations

        headers = admin.create_new_auth_token

        get "/api/v1/accounts/#{account.id}/audit_logs",
            params: {
              from: '2026-11-01',
              to: '2026-11-15',
              action_type: 'create',
              auditable_type: 'Webhook',
              q: '10.20.30.40'
            },
            headers: headers,
            as: :json

        expect(response).to have_http_status(:success)
        logs = response.parsed_body['audit_logs']
        expect(logs.size).to eq(1)
        expect(logs.first['auditable_id']).to eq(901)

        # Does not leak secrets via search query oracle
        get "/api/v1/accounts/#{account.id}/audit_logs",
            params: { q: 'super-secret-value' },
            headers: headers,
            as: :json

        expect(response).to have_http_status(:success)
        expect(response.parsed_body['audit_logs']).to be_empty

        # Ignores malformed date strings gracefully
        get "/api/v1/accounts/#{account.id}/audit_logs",
            params: { from: 'not-a-date', to: 'also-invalid' },
            headers: headers,
            as: :json

        expect(response).to have_http_status(:success)
      end
    end
  end
end
