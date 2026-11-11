require 'rails_helper'

RSpec.describe 'Captain platform surfaces', type: :request do
  let(:account) { create(:account) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:platform) { create(:super_admin).tap { |user| create(:account_user, account: account, user: user, role: :administrator) } }
  let(:server) { create(:captain_mcp_server, account: account, enabled: false) }
  let(:base) { "/api/v1/accounts/#{account.id}/captain" }

  def support_headers
    grant = SuperAdmin::ImpersonationService.issue_grant!(actor: platform, account: account, target_user: admin)
    post '/auth/sign_in', params: { email: admin.email, sso_auth_token: grant.token }, as: :json
    expect(response).to have_http_status(:ok)
    response.headers.slice('access-token', 'client', 'uid')
  end

  %i[administrator agent].each do |role|
    context "when a client has role #{role}" do
      let(:admin) { create(:user, account: account, role: role) }

      it 'denies every MCP management operation before network execution' do
        expect(Captain::Mcp::ServerSurfaceService).not_to receive(:new)
        headers = admin.create_new_auth_token
        [[:get, ''], [:get, "/#{server.id}"], [:post, ''], [:patch, "/#{server.id}"],
         [:delete, "/#{server.id}"], [:post, '/test'], [:get, "/#{server.id}/surface"],
         [:post, "/#{server.id}/fetch_prompt"], [:post, "/#{server.id}/read_resource"],
         [:post, "/#{server.id}/fetch_resource_template"], [:post, "/#{server.id}/task_get"],
         [:post, "/#{server.id}/task_result"], [:post, "/#{server.id}/task_cancel"],
         [:post, "/#{server.id}/oauth_start"], [:delete, "/#{server.id}/oauth_disconnect"]].each do |method, suffix|
          public_send(method, "#{base}/mcp_servers#{suffix}", headers: headers, as: :json)
          expect(response).to have_http_status(:forbidden), "#{method} #{suffix}: #{response.status}"
        end
      end
    end
  end

  %i[platform support].each do |access|
    it "allows #{access} to list, create and inspect MCP servers" do
      headers = access == :support ? support_headers : platform.create_new_auth_token
      surface = instance_double(Captain::Mcp::ServerSurfaceService, snapshot: { tools: [], prompts: [] })
      allow(Captain::Mcp::ServerSurfaceService).to receive(:new).and_return(surface)
      get "#{base}/mcp_servers", headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      post "#{base}/mcp_servers", headers: headers, params: { mcp_server: {
        name: 'Disabled test server', transport_type: 'streamable', enabled: false, server_config: { url: 'https://example.com/mcp' }
      } }, as: :json
      expect(response).to have_http_status(:ok)
      get "#{base}/mcp_servers/#{server.id}/surface", headers: headers, as: :json
      expect(response).to have_http_status(:ok)
    end
  end

  it 'preserves retired archive models on business preference saves without disclosing or using them' do
    archived = { 'assistant' => 'archive/legacy-model', 'copilot' => 'retired/no-longer-supported' }
    # Retired model names must be seeded without the current catalog validation.
    account.update_columns(settings: account.settings.merge('captain_models' => archived)) # rubocop:disable Rails/SkipsModelValidations
    put "#{base}/preferences", headers: admin.create_new_auth_token, params: { captain_features: { assistant: true } }, as: :json
    expect(response).to have_http_status(:ok)
    expect(account.reload.captain_models).to eq(archived)
    expect(account.captain_features).to include('assistant' => true)
    expect(response.body).not_to include('archive/legacy-model', 'retired/no-longer-supported')
    expect(Llm::Config.model_for(feature: 'assistant', account: account)).not_to eq(archived['assistant'])
  end

  %i[client platform support].each do |access|
    it "projects observability JSON, CSV, metrics and account tools for #{access}", :aggregate_failures do
      event = create(:llm_event, account: account, model: 'private-platform-model', provider: 'private-provider',
                                 duration_ms: 123, payload: { model: 'private-platform-model', nested: [{ provider: 'private-provider' }] })
      user = access == :platform ? platform : admin
      headers = access == :support ? support_headers : user.create_new_auth_token
      ["#{base}/observability", "#{base}/observability/export", "#{base}/observability/export?export_format=csv",
       "#{base}/observability/metrics"].each do |url|
        get url, headers: headers, as: :json
        expect(response).to have_http_status(:ok)
        if access == :client
          expect(response.body).not_to include('private-platform-model', 'private-provider')
          expect(response.body).not_to include('by_model', 'top_models', 'cost_by_model', 'by_provider', 'top_providers')
        else
          expect(response.body).to include('private-platform-model')
        end
      end
      get "#{base}/observability", headers: headers, as: :json
      expect(response.parsed_body.fetch('payload').find { |row| row['id'] == event.id }).to include('duration_ms' => 123)
      assistant = create(:captain_assistant, account: account)
      service = Captain::Tools::Account::GetAccountHealthService.new(assistant, user: access == :platform ? platform : admin)
      result = JSON.parse(service.execute)
      expect(result.fetch('snapshot')).to include('total_events' => 1)
      if access == :platform
        expect(result.fetch('snapshot').fetch('by_model')).to include('private-platform-model' => 1)
      else
        expect(result.fetch('snapshot')).not_to have_key('by_model')
      end
      base_service = Captain::Tools::Account::BaseObservabilityService.new(assistant, user: access == :platform ? platform : admin)
      serialized = base_service.send(:formatted_payload, base_service.send(:serialize_llm_event, event))
      if access == :platform
        expect(serialized).to include('private-platform-model')
      else
        expect(serialized).not_to include('private-platform-model', 'private-provider')
      end
    end
  end
end
