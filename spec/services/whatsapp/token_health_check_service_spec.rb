require 'rails_helper'

RSpec.describe Whatsapp::TokenHealthCheckService do
  let(:account) { create(:account, limits: { non_web_inboxes: ChatwootApp.max_limit }) }
  let(:channel) do
    create(
      :channel_whatsapp,
      account: account,
      provider: 'whatsapp_cloud',
      provider_config: {
        'api_key' => 'token-secret-value',
        'business_account_id' => 'waba-1',
        'phone_number_id' => 'phone-1',
        'source' => 'embedded_signup'
      },
      validate_provider_config: false,
      sync_templates: false
    )
  end

  before do
    allow(Whatsapp::TokenInspectionService).to receive(:new).and_return(token_inspection_service)
  end

  context 'when token health is explicitly healthy' do
    let(:token_inspection_service) { instance_double(Whatsapp::TokenInspectionService, perform: healthy_token_health) }
    let(:healthy_token_health) do
      {
        'status' => 'healthy',
        'checked_at' => Time.current.iso8601,
        'waba_access' => true,
        'phone_number_access' => true
      }
    end

    it 'stores token health and clears an unchanged provider authorization error' do
      channel.record_provider_configuration_error!(
        'Expired token',
        code: 190,
        type: 'OAuthException'
      )

      described_class.new(channel).perform

      expect(channel.reload.provider_config[Channel::Whatsapp::TOKEN_HEALTH_CONFIG_KEY]).to include('status' => 'healthy')
      expect(channel.reauthorization_required?).to be(false)
      expect(channel.provider_config).not_to include('authorization_status')
      expect(channel.provider_config).not_to include('authorization_error')
      expect(channel.meta_credential_health).to have_attributes(status: 'healthy', reason: 'healthy')
    end

    it 'preserves a provider authorization failure recorded during inspection' do
      allow(token_inspection_service).to receive(:perform) do
        channel.record_provider_configuration_error!(
          'Concurrent OAuth failure',
          code: 190,
          type: 'OAuthException'
        )
        healthy_token_health
      end

      described_class.new(channel).perform

      expect(channel.reauthorization_required?).to be(true)
      expect(channel.reload.provider_config).to include(
        'authorization_status' => 'reauthorization_required',
        'authorization_error' => hash_including('message' => 'Concurrent OAuth failure')
      )
      expect(channel.provider_config[Channel::Whatsapp::TOKEN_HEALTH_CONFIG_KEY]).to include('status' => 'healthy')
    end
  end

  context 'when token health requires reauthorization' do
    let(:token_inspection_service) { instance_double(Whatsapp::TokenInspectionService, perform: invalid_token_health) }
    let(:invalid_token_health) do
      {
        'status' => 'invalid',
        'checked_at' => Time.current.iso8601,
        'error' => {
          'code' => 190,
          'type' => 'OAuthException',
          'message' => 'Error validating access token'
        }
      }
    end

    it 'stores token health and prompts reauthorization on the existing channel' do
      described_class.new(channel).perform

      expect(channel.reload.provider_config[Channel::Whatsapp::TOKEN_HEALTH_CONFIG_KEY]).to include('status' => 'invalid')
      expect(channel.reauthorization_required?).to be(true)
      expect(channel.provider_config).to include(
        'authorization_status' => 'reauthorization_required',
        'authorization_error' => hash_including('message' => 'Error validating access token')
      )
      expect(channel.meta_credential_health).to have_attributes(status: 'action_required', reason: 'invalid')
    end
  end

  context 'when token expires soon' do
    let(:token_inspection_service) { instance_double(Whatsapp::TokenInspectionService, perform: expiring_token_health) }
    let(:expiring_token_health) do
      {
        'status' => 'expiring',
        'checked_at' => Time.current.iso8601,
        'expires_at' => 20.days.from_now.iso8601,
        'token_type' => 'SYSTEM_USER',
        'waba_access' => true,
        'phone_number_access' => true
      }
    end

    it 'records the warning without marking a working channel as disconnected' do
      described_class.new(channel).perform

      expect(channel.reload.provider_config[Channel::Whatsapp::TOKEN_HEALTH_CONFIG_KEY]).to include('status' => 'expiring')
      expect(channel.reauthorization_required?).to be(false)
      expect(channel.provider_config).not_to include('authorization_error')
      expect(channel.meta_credential_health).to have_attributes(status: 'expiring', reason: 'expiring')
    end

    it 'preserves a concurrent provider authorization failure' do
      allow(token_inspection_service).to receive(:perform) do
        channel.record_provider_configuration_error!(
          'Expired token',
          code: 190,
          type: 'OAuthException'
        )
        expiring_token_health
      end

      described_class.new(channel).perform

      expect(channel.reauthorization_required?).to be(true)
      expect(channel.reload.provider_config).to include(
        'authorization_status' => 'reauthorization_required',
        'authorization_error' => hash_including('message' => 'Expired token')
      )
      expect(channel.provider_config[Channel::Whatsapp::TOKEN_HEALTH_CONFIG_KEY]).to include('status' => 'expiring')
    end
  end

  context 'when reauthorization rotates the credential during inspection' do
    let(:token_inspection_service) { instance_double(Whatsapp::TokenInspectionService) }
    let(:stale_token_health) do
      {
        'status' => 'invalid',
        'checked_at' => Time.current.iso8601,
        'error' => { 'code' => 190, 'message' => 'Old token expired' }
      }
    end

    it 'ignores the stale result from the previous credential' do
      allow(token_inspection_service).to receive(:perform) do
        channel.with_lock do
          channel.reload
          channel.update_column(:provider_config, channel.provider_config.merge('api_key' => 'rotated-token'))
        end
        stale_token_health
      end

      described_class.new(channel).perform

      expect(channel.reload.provider_config['api_key']).to eq('rotated-token')
      expect(channel.provider_config).not_to include(Channel::Whatsapp::TOKEN_HEALTH_CONFIG_KEY)
      expect(channel.reauthorization_required?).to be(false)
      expect(channel.meta_credential_health).to be_nil
    end
  end

  context 'when token health contains credential-bearing fields' do
    let(:one_time_code) { 'one-time-oauth-code' }
    let(:token_inspection_service) do
      instance_double(
        Whatsapp::TokenInspectionService,
        perform: {
          'status' => 'healthy',
          'checked_at' => Time.current.iso8601,
          'oauth_code' => one_time_code,
          'error' => { 'message' => "code=#{one_time_code}", 'refresh_token' => 'provider-refresh-secret' }
        }
      )
    end

    it 'sanitizes the provider config and durable health before persistence' do
      described_class.new(channel).perform

      config_health = channel.reload.provider_config[Channel::Whatsapp::TOKEN_HEALTH_CONFIG_KEY].to_json
      durable_health = channel.meta_credential_health.reload.metadata.to_json
      expect(config_health).not_to include(one_time_code, 'provider-refresh-secret')
      expect(durable_health).not_to include(one_time_code, 'provider-refresh-secret')
    end
  end

  context 'when token inspection raises with credential-bearing text' do
    let(:token_inspection_service) { instance_double(Whatsapp::TokenInspectionService) }
    let(:channel_token) { channel.provider_config['api_key'] }
    let(:raw_error) do
      "failed access_token=query-secret Authorization: Bearer bearer-secret #{channel_token}"
    end

    before do
      allow(token_inspection_service).to receive(:perform).and_raise(ArgumentError, raw_error)
      allow(Rails.logger).to receive(:error)
    end

    it 'redacts logs, provider config, and persisted health metadata' do
      result = described_class.new(channel).perform
      logged_message = nil
      expect(Rails.logger).to have_received(:error) { |message| logged_message = message }

      expect(result.dig('error', 'message')).not_to include('query-secret', 'bearer-secret', channel_token)
      expect(logged_message).not_to include('query-secret', 'bearer-secret', channel_token)
      config = channel.reload.provider_config
      stored_failure = {
        token_health: config[Channel::Whatsapp::TOKEN_HEALTH_CONFIG_KEY],
        authorization_error: config['authorization_error']
      }.to_json
      expect(stored_failure).not_to include('query-secret', 'bearer-secret', channel_token)
      expect(channel.meta_credential_health.reload.metadata.to_json).not_to include('query-secret', 'bearer-secret', channel_token)
    end
  end

  context 'when token inspection fails transiently' do
    let(:token_inspection_service) { instance_double(Whatsapp::TokenInspectionService) }

    it 'records unknown health for a WABA rate limit without requesting reauthorization' do
      error_payload = {
        'error' => {
          'code' => 80_008,
          'type' => 'OAuthException',
          'message' => 'Too many calls to this WhatsApp Business account'
        }
      }
      response = instance_double(HTTParty::Response, parsed_response: error_payload, body: error_payload.to_json, code: 400)
      provider_error = Whatsapp::FacebookApiClient::Error.new('WABA phone numbers fetch failed', response)
      allow(token_inspection_service).to receive(:perform).and_raise(provider_error)
      allow(Rails.logger).to receive(:error)

      expect(channel).not_to receive(:record_provider_configuration_error!)

      result = described_class.new(channel).perform

      expect(result).to include('status' => 'unknown')
      expect(channel.reload.reauthorization_required?).to be(false)
      expect(channel.provider_config).not_to include('authorization_status', 'authorization_error')
    end

    it 'stores unknown health without clearing an existing hard authorization state' do
      channel.record_provider_configuration_error!(
        'Provider rejected the credential',
        code: 190,
        type: 'OAuthException'
      )
      allow(token_inspection_service).to receive(:perform).and_raise(StandardError, 'temporary provider outage')
      allow(Rails.logger).to receive(:error)

      result = described_class.new(channel).perform

      expect(result).to include('status' => 'unknown')
      expect(channel.reauthorization_required?).to be(true)
      expect(channel.reload.provider_config).to include(
        'authorization_status' => 'reauthorization_required',
        'authorization_error' => hash_including('message' => 'Provider rejected the credential')
      )
      expect(channel.provider_config[Channel::Whatsapp::TOKEN_HEALTH_CONFIG_KEY]).to include('status' => 'unknown')
    end
  end

  context 'when the channel is not WhatsApp Cloud API' do
    let(:token_inspection_service) { instance_double(Whatsapp::TokenInspectionService) }

    it 'does not inspect tokens for 360dialog channels' do
      default_channel = create(:channel_whatsapp, account: account, provider: 'default', validate_provider_config: false, sync_templates: false)

      described_class.new(default_channel).perform

      expect(Whatsapp::TokenInspectionService).not_to have_received(:new)
    end
  end

  context 'when the channel is a demo_seed channel' do
    let(:token_inspection_service) { instance_double(Whatsapp::TokenInspectionService) }

    it 'skips token inspection without HTTP calls and keeps reauthorization_required false' do
      demo_channel = create(
        :channel_whatsapp,
        account: account,
        provider: 'whatsapp_cloud',
        provider_config: {
          'api_key' => 'demo-seed-token',
          'business_account_id' => 'demo-waba-1',
          'phone_number_id' => 'demo-phone-1',
          'demo_seed' => true
        },
        validate_provider_config: false,
        sync_templates: false
      )

      expect(described_class.new(demo_channel).perform).to be_nil
      expect(Whatsapp::TokenInspectionService).not_to have_received(:new)
      expect(demo_channel.reload.reauthorization_required?).to be(false)
    end
  end
end
