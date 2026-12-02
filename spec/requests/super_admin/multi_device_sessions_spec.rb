# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'SuperAdmin device sessions', type: :request do
  include ActionCable::Channel::TestCase::Behavior

  tests RoomChannel

  let(:super_admin) { create(:super_admin, password: 'Password1!') }
  let(:account) { create(:account) }
  let(:device_agents) do
    [
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)',
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64)',
      'Mozilla/5.0 (X11; Linux x86_64)',
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) Mobile/15E148',
      'Mozilla/5.0 (Linux; Android 14; Pixel 8) Mobile'
    ]
  end

  describe 'token sessions' do
    before { create(:account_user, account: account, user: super_admin, role: :administrator) }

    it 'keeps three desktops and two phones active without any replacement broadcasts' do
      allow(ActionCable.server).to receive(:broadcast).and_call_original

      devices = device_agents.map { |user_agent| sign_in_on(user_agent) }

      expect(devices.pluck('client').uniq.size).to eq(5)
      expect(ActionCable.server).not_to have_received(:broadcast).with(anything, hash_including(event: 'auth.session_replaced'))
      devices.each { |headers| expect_device_active(headers) }
    end

    it 'revokes only the device that explicitly signs out' do
      devices = device_agents.map { |user_agent| sign_in_on(user_agent) }
      signed_out = devices.delete_at(1)
      open_room = subscribe_room(signed_out)
      expect(open_room).to be_confirmed

      delete '/auth/sign_out', headers: { 'Authorization' => signed_out.fetch('authorization') }, as: :json

      expect(response).to have_http_status(:ok)
      expect(super_admin.reload.tokens).not_to have_key(signed_out.fetch('client'))
      expect_device_revoked(signed_out)
      expect(open_room).not_to receive(:transmit)
      open_room.send(:transmit_user_payload, { event: 'presence.update', data: { account_id: account.id } })
      expect(open_room).to be_rejected
      devices.each { |headers| expect_device_active(headers) }
    end

    it 'revokes every previous device on password reset' do
      devices = device_agents.map { |user_agent| sign_in_on(user_agent) }
      reset_token = super_admin.reload.send(:set_reset_password_token)

      put '/auth/password', params: {
        reset_password_token: reset_token, password: 'NewPassword1!', password_confirmation: 'NewPassword1!'
      }, as: :json

      expect(response).to have_http_status(:ok)
      expect(super_admin.reload.tokens.keys).to eq([response.headers.fetch('client')])
      devices.each { |headers| expect_device_revoked(headers) }
    end

    it 'issues a live device token after email confirmation' do
      pending_admin = create(:super_admin, confirmed_at: nil, confirmation_token: SecureRandom.hex)

      post '/auth/confirmation', params: { confirmation_token: pending_admin.confirmation_token }, as: :json

      expect(response).to have_http_status(:ok)
      expect(pending_admin.reload).to be_confirmed
      expect(pending_admin).to be_active_auth_client(response.headers.fetch('client'))
    end

    it 'keeps multiple devices active after they complete MFA' do
      skip('Skipping since MFA is not configured in this environment') unless Chatwoot.encryption_configured?
      super_admin.enable_two_factor!
      super_admin.update!(otp_required_for_login: true)
      backup_codes = super_admin.generate_backup_codes!

      devices = device_agents.values_at(0, 3).zip(backup_codes).map do |user_agent, backup_code|
        sign_in_with_mfa(user_agent, backup_code)
      end

      devices.each { |headers| expect_device_active(headers) }
    end

    it 'honors the DeviseTokenAuth limit of 25 concurrent devices' do
      oldest = sign_in_on(device_agents.first)

      travel 1.minute do
        devices = Array.new(25) { sign_in_on(device_agents.first) }

        expect(super_admin.reload.active_auth_client_ids).to match_array(devices.pluck('client'))
        expect_device_revoked(oldest)
      end
    end

    it 'revokes every device when all sessions are cleared from a stale instance' do
      stale_admin = super_admin
      devices = device_agents.first(2).map { |user_agent| sign_in_on(user_agent) }

      stale_admin.clear_active_auth_client!

      expect(super_admin.reload.tokens).to be_empty
      devices.each { |headers| expect_device_revoked(headers) }
    end

    it 'requires a valid scoped impersonation context even when its token is active' do
      grant, headers, pubsub_token = begin_impersonation

      expect_device_active(headers, pubsub_token: pubsub_token)
      SuperAdmin::ImpersonationService.revoke!(grant.client_id)

      expect(super_admin.reload.tokens).to have_key(grant.client_id)
      expect_device_revoked(headers, pubsub_token: pubsub_token, error_code: 'session_replaced')
    end

    it 'rejects a revoked impersonation token even with a valid scoped context' do
      grant, headers, pubsub_token = begin_impersonation
      open_room = subscribe_room(headers, pubsub_token: pubsub_token)
      expect(open_room).to be_confirmed

      super_admin.reload.clear_active_auth_client!(grant.client_id)

      expect(SuperAdmin::ImpersonationService.context_for_request(grant.client_id, target_user_id: super_admin.id)).to be_present
      expect_device_revoked(headers, pubsub_token: pubsub_token)
      expect(open_room).not_to receive(:transmit)
      open_room.send(:transmit_support_payload, { event: 'presence.update', data: { account_id: account.id } })
      expect(open_room).to be_rejected
    ensure
      SuperAdmin::ImpersonationService.revoke!(grant.client_id) if grant
    end

    it 'rejects expired tokens even before DeviseTokenAuth prunes them' do
      token = super_admin.create_token(lifespan: 1.minute.to_i)
      super_admin.save!
      headers = super_admin.build_auth_headers(token.token, token.client)

      expect_device_active(headers)
      travel 2.minutes do
        expect(super_admin.reload.tokens).to have_key(token.client)
        expect_device_revoked(headers)
      end
    end
  end

  describe 'platform cookie sessions' do
    it 'keeps another browser signed in after a second login and an explicit sign-out' do
      first_browser = open_session
      second_browser = open_session
      login = { super_admin: { email: super_admin.email, password: 'Password1!' } }
      dashboard_url = super_admin_root_url(host: first_browser.host)
      login_url = new_super_admin_session_url(host: first_browser.host)

      first_browser.post super_admin_session_path, params: login
      expect(first_browser.response).to have_attributes(status: 302, location: dashboard_url)
      second_browser.post super_admin_session_path, params: login
      expect(second_browser.response).to have_attributes(status: 302, location: dashboard_url)

      first_browser.get super_admin_accounts_path
      expect(first_browser.response).to have_http_status(:ok)
      first_browser.delete destroy_super_admin_session_path
      first_browser.get super_admin_accounts_path
      expect(first_browser.response).to have_attributes(status: 302, location: login_url)
      second_browser.get super_admin_accounts_path
      expect(second_browser.response).to have_http_status(:ok)
    end
  end

  def sign_in_on(user_agent)
    post '/auth/sign_in', params: { email: super_admin.email, password: 'Password1!' }, headers: { 'User-Agent' => user_agent }, as: :json
    expect(response).to have_http_status(:ok)
    response.headers.slice('access-token', 'client', 'uid', 'authorization')
  end

  def sign_in_with_mfa(user_agent, backup_code)
    headers = { 'User-Agent' => user_agent }
    post '/auth/sign_in', params: { email: super_admin.email, password: 'Password1!' }, headers: headers, as: :json
    expect(response).to have_http_status(:partial_content)
    mfa_token = response.parsed_body.fetch('mfa_token')

    post '/auth/sign_in', params: { mfa_token: mfa_token, backup_code: backup_code }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    response.headers.slice('access-token', 'client', 'uid')
  end

  def subscribe_room(headers, pubsub_token: super_admin.pubsub_token)
    subscribe(user_id: super_admin.id, account_id: account.id, pubsub_token: pubsub_token, auth_client_id: headers.fetch('client'))
  end

  def expect_device_active(headers, pubsub_token: super_admin.pubsub_token)
    get '/api/v1/profile', headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    get '/auth/validate_token', headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(subscribe_room(headers, pubsub_token: pubsub_token)).to be_confirmed
  end

  def expect_device_revoked(headers, pubsub_token: super_admin.pubsub_token, error_code: nil)
    %w[/api/v1/profile /auth/validate_token].each do |path|
      get path, headers: headers, as: :json
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body['code']).to eq(error_code)
    end
    expect(subscribe_room(headers, pubsub_token: pubsub_token)).to be_rejected
  end

  def begin_impersonation
    grant = SuperAdmin::ImpersonationService.issue_grant!(actor: create(:super_admin), account: account, target_user: super_admin)
    post '/auth/sign_in', params: { email: super_admin.email, sso_auth_token: grant.token }, as: :json
    expect(response).to have_http_status(:ok)
    [grant, response.headers.slice('access-token', 'client', 'uid'), response.parsed_body.dig('data', 'pubsub_token')]
  end
end
