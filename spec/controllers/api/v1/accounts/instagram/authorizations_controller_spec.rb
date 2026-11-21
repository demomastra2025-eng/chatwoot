require 'rails_helper'

RSpec.describe 'Instagram Authorization API', type: :request do
  let(:account) { create(:account) }
  let(:instagram_app_id) { 'test_instagram_app_id' }
  let(:instagram_app_secret) { 'test_instagram_app_secret' }

  before do
    allow(GlobalConfigService).to receive(:load).and_call_original
    allow(GlobalConfigService).to receive(:load).with('INSTAGRAM_APP_ID', nil).and_return(instagram_app_id)
    allow(GlobalConfigService).to receive(:load).with('INSTAGRAM_APP_SECRET', nil).and_return(instagram_app_secret)
  end

  describe 'POST /api/v1/accounts/{account.id}/instagram/authorization' do
    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        post "/api/v1/accounts/#{account.id}/instagram/authorization"

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:agent) { create(:user, account: account, role: :agent) }
      let(:administrator) { create(:user, account: account, role: :administrator) }

      before { account.enable_features!('channel_instagram') }

      it 'returns unauthorized for agent' do
        post "/api/v1/accounts/#{account.id}/instagram/authorization",
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:unauthorized)
      end

      it 'creates a new authorization and returns the redirect url with weblink fragment', :aggregate_failures do
        post "/api/v1/accounts/#{account.id}/instagram/authorization",
             headers: administrator.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:success)
        expect(response.parsed_body['success']).to be true

        instagram_service = Class.new do
          extend InstagramConcern
          extend Instagram::IntegrationHelper
        end
        frontend_url = ENV.fetch('FRONTEND_URL', 'http://localhost:3000')

        url = response.parsed_body['url']
        parsed_url = URI.parse(url)
        expect(parsed_url.host).to eq('www.instagram.com')
        expect(parsed_url.path).to eq('/oauth/authorize/')
        expect(parsed_url.fragment).to eq('weblink')

        query_params = Rack::Utils.parse_nested_query(parsed_url.query)
        expect(query_params['client_id']).to eq(instagram_app_id)
        expect(query_params['redirect_uri']).to eq("#{frontend_url}/instagram/callback")
        expect(query_params['response_type']).to eq('code')
        expect(query_params['scope']).to eq(Instagram::IntegrationHelper::REQUIRED_SCOPES.join(','))
        expect(query_params['enable_fb_login']).to eq('0')
        expect(query_params['force_authentication']).to eq('1')
        expect(query_params['state']).to be_present

        decoded_account_id = instagram_service.verify_instagram_token(query_params['state'])
        expect(decoded_account_id).to eq(account.id)

        expect(instagram_service.instagram_client.options[:token_url]).to eq('https://api.instagram.com/oauth/access_token')
      end

      it 'handles reauthorization for an existing inbox and preserves weblink fragment', :aggregate_failures do
        inbox = create(:inbox, account: account, channel: create(:channel_instagram, account: account))
        post "/api/v1/accounts/#{account.id}/instagram/authorization",
             params: { inbox_id: inbox.id },
             headers: administrator.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:success)
        expect(response.parsed_body['success']).to be true

        instagram_service = Class.new do
          extend InstagramConcern
          extend Instagram::IntegrationHelper
        end

        parsed_url = URI.parse(response.parsed_body['url'])
        expect(parsed_url.host).to eq('www.instagram.com')
        expect(parsed_url.path).to eq('/oauth/authorize/')
        expect(parsed_url.fragment).to eq('weblink')

        query_params = Rack::Utils.parse_nested_query(parsed_url.query)
        expect(query_params['state']).to be_present
        payload = instagram_service.instagram_token_payload(query_params['state'])
        expect(payload['sub']).to eq(account.id)
        expect(payload['inbox_id']).to eq(inbox.id)
      end
    end
  end
end
