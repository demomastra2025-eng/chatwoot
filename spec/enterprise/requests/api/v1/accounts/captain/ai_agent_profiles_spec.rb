require 'rails_helper'

RSpec.describe 'Captain AI agent profile API', type: :request do
  let(:account) { create(:account) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:admin_headers) { admin.create_new_auth_token }
  let(:url) { "/api/v1/accounts/#{account.id}/captain/ai_agent_profile" }
  let!(:booking_agent) { create(:captain_assistant, account: account, name: 'Запись') }
  let!(:price_agent) { create(:captain_assistant, account: account, name: 'Цены') }
  let!(:internal) { create(:captain_assistant, account: account, usage_mode: 'internal_assistant') }

  describe 'PATCH /captain/ai_agent_profile' do
    it 'requires authentication' do
      patch url, params: { ai_agent_profile: { display_name: 'Дана' } }, as: :json
      expect(response).to have_http_status(:unauthorized)
    end

    it 'is for administrators only' do
      patch url, params: { ai_agent_profile: { display_name: 'Дана' } }, headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unauthorized)
      expect(account.reload.settings['ai_agent_profile']).to be_nil
    end

    it 'lets the clinic administrator name the AI agent and answers with the summary' do
      patch url, params: { ai_agent_profile: { display_name: ' Дана ' } }, headers: admin_headers, as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['profile']).to include('display_name' => 'Дана', 'custom_name' => true)
      expect(response.parsed_body).to include('active' => true, 'counters' => { 'success' => 0, 'booking' => 0, 'takeover' => 0 })
      expect(account.reload.settings['ai_agent_profile']).to eq('display_name' => 'Дана')
    end

    it 'rejects malformed profile data without changing the profile' do
      [[], 'invalid', { display_name: ['invalid'] }].each do |value|
        patch url, params: { ai_agent_profile: value }, headers: admin_headers, as: :json
        expect(response).to have_http_status(:unprocessable_entity)
      end
      expect(account.reload.settings['ai_agent_profile']).to be_nil
    end

    it 'rejects an empty name' do
      patch url, params: { ai_agent_profile: { display_name: '  ' } }, headers: admin_headers, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body['error']).to eq('display_name_required')
    end

    it 'rejects a name over 80 characters' do
      patch url, params: { ai_agent_profile: { display_name: 'а' * 81 } }, headers: admin_headers, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body['error']).to eq('display_name_too_long')
    end
  end

  describe 'avatar' do
    let(:file) { Rack::Test::UploadedFile.new(Rails.root.join('spec/assets/avatar.png'), 'image/png') }

    it 'uploads and deletes the picture for an administrator' do
      patch "#{url}/avatar", params: { avatar: file }, headers: admin_headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['profile']).to include('custom_avatar' => true)
      expect(response.parsed_body.dig('profile', 'avatar_url')).to be_present
      expect(account.reload.ai_agent_avatar).to be_attached

      delete "#{url}/avatar", headers: admin_headers, as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['profile']).to include('custom_avatar' => false)
      expect(account.reload.ai_agent_avatar).not_to be_attached
    end

    it 'rejects an avatar at the account quota with the standard storage error' do
      account.update!(limits: { 'storage_bytes' => 1 })

      patch "#{url}/avatar", params: { avatar: file }, headers: admin_headers

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body['error']).to include(AccountLimits::StorageUsageService::LIMIT_EXCEEDED_MESSAGE)
      expect(account.reload.ai_agent_avatar).not_to be_attached
    end

    it 'rejects a scalar avatar without raising a server error' do
      patch "#{url}/avatar", params: { avatar: 'invalid' }, headers: admin_headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(account.reload.ai_agent_avatar).not_to be_attached
    end

    it 'rejects an upload from an ordinary agent' do
      patch "#{url}/avatar", params: { avatar: file }, headers: agent.create_new_auth_token

      expect(response).to have_http_status(:unauthorized)
      expect(account.reload.ai_agent_avatar).not_to be_attached
    end

    it 'rejects a file that is not a picture' do
      pdf = Rack::Test::UploadedFile.new(Rails.root.join('spec/assets/sample.pdf'), 'application/pdf')
      patch "#{url}/avatar", params: { avatar: pdf }, headers: admin_headers

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body['error']).to eq('avatar_type_not_supported')
    end
  end

  describe 'POST /captain/ai_agent_profile/toggle' do
    it 'is for administrators only' do
      post "#{url}/toggle", params: { active: false }, headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unauthorized)
      expect(booking_agent.reload.active?).to be(true)
    end

    it 'switches every role of the workspace off and on together, leaving internal assistants alone' do
      post "#{url}/toggle", params: { active: false }, headers: admin_headers, as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['active']).to be(false)
      expect([booking_agent.reload.active?, price_agent.reload.active?]).to eq([false, false])
      expect(internal.reload.active?).to be(true)

      post "#{url}/toggle", params: { active: true }, headers: admin_headers, as: :json

      expect(response.parsed_body['active']).to be(true)
      expect([booking_agent.reload.active?, price_agent.reload.active?]).to eq([true, true])
    end

    it 'brings a half-switched workspace to one state' do
      price_agent.update!(active: false)

      post "#{url}/toggle", params: { active: true }, headers: admin_headers, as: :json

      expect([booking_agent.reload.active?, price_agent.reload.active?]).to eq([true, true])
    end

    it 'needs the target state' do
      post "#{url}/toggle", params: {}, headers: admin_headers, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body['error']).to eq('active_required')
    end

    it 'rejects malformed switch values without activating roles' do
      booking_agent.update!(active: false)
      ['false', [], {}, 1].each do |value|
        post "#{url}/toggle", params: { active: value }, headers: admin_headers, as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(booking_agent.reload.active?).to be(false)
      end
    end

    it 'never touches another account' do
      other = create(:captain_assistant)

      post "#{url}/toggle", params: { active: false }, headers: admin_headers, as: :json

      expect(other.reload.active?).to be(true)
    end

    it 'disables routing, queues a handoff, and reports it as queued' do
      inbox = create(:inbox, account: account)
      create(:captain_inbox, inbox: inbox, ai_enabled: true)
      pending_conv = create(:conversation, account: account, inbox: inbox, status: :pending)
      open_conv = create(:conversation, account: account, inbox: inbox).tap { |conv| conv.update!(status: :open) }

      expect do
        post "#{url}/toggle", params: { active: false }, headers: admin_headers, as: :json
      end.to have_enqueued_job(Captain::WorkspaceHandoffPendingJob).with(account.id, admin.id)

      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect([pending_conv.reload.status, open_conv.reload.status]).to eq(%w[pending open])
      expect(body).to include('active' => false, 'routing_ai_enabled' => false, 'agents_count' => 2, 'reply_time_mode' => 'always')
      expect(body['transition']).to include(
        'action' => 'disabled',
        'transferred_conversations_count' => nil,
        'active_channels_count' => 1,
        'reply_time_mode' => 'always'
      )
      expect(body['transition']['steps'].pluck('key')).to eq(%w[stop_agent transfer_conversations handoff_channels agent_disabled])
      expect(body['transition']['steps']).to include('key' => 'transfer_conversations', 'status' => 'queued')
    end

    it 'leaves open conversations untouched on enable and returns enable transition steps' do
      booking_agent.update!(active: false)
      price_agent.update!(active: false)
      Captain::AccountSettings.new(account).sync_ai_enabled!(false)
      inbox = create(:inbox, account: account)
      create(:captain_inbox, inbox: inbox, ai_enabled: true)
      open_conv = create(:conversation, account: account, inbox: inbox).tap { |conv| conv.update!(status: :open) }

      expect do
        post "#{url}/toggle", params: { active: true }, headers: admin_headers, as: :json
      end.not_to have_enqueued_job(Captain::WorkspaceHandoffPendingJob)

      expect(response).to have_http_status(:ok)
      re_enabled = response.parsed_body
      expect(open_conv.reload.status).to eq('open')
      expect(re_enabled['transition']).to include(
        'action' => 'enabled',
        'transferred_conversations_count' => 0,
        'active_channels_count' => 1
      )
      expect(re_enabled['transition']['steps'].pluck('key')).to eq(%w[check_channels start_agent enable_intake agent_enabled])
    end
  end
end
