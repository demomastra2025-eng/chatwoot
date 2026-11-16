require 'rails_helper'

RSpec.describe 'Telephony Webphone API', type: :request do
  let(:account) { create(:account) }
  let(:administrator) { create(:user, account: account, role: :administrator) }
  let(:headers) { administrator.create_new_auth_token }
  let(:voice_phone_number) { "+1555#{SecureRandom.random_number(10**8).to_s.rjust(8, '0')}" }
  let(:voice_channel) { create(:channel_voice, :sipuni, account: account, phone_number: voice_phone_number) }
  let(:voice_inbox) { voice_channel.inbox }
  let(:path) { "/api/v1/accounts/#{account.id}/telephony/webphone/token" }

  before do
    account.enable_features!('channel_voice')
  end

  def sip_presence_params(profile, overrides = {})
    profile.acquire_browser_registration_lease!(client_instance_id: 'test-tab', user_id: profile.user_id)

    {
      sip_profile_id: profile.id,
      account_id: profile.account_id,
      inbox_id: profile.inbox_id,
      internal_extension: profile.internal_extension,
      sip_username: profile.sip_username,
      sip_host: profile.sip_host,
      agent_aor: profile.agent_aor,
      registration_config_version: profile.registration_config_version,
      registration_instance_id: profile.reload.metadata.dig('browser_registration_lease', 'registration_instance_id') ||
        "registration-#{profile.id}",
      janus_session_id: "janus-session-#{profile.id}",
      janus_handle_id: "janus-handle-#{profile.id}",
      session_key: "sip_profile:#{profile.id}"
    }.merge(overrides)
  end

  def mark_sip_profile_registered!(profile)
    profile.acquire_browser_registration_lease!(client_instance_id: 'test-tab', user_id: profile.user_id)
    profile.update_browser_registration!(registered: true, registration_context: sip_presence_params(profile))
  end

  def expect_janus_server_recording(payload, provider)
    expect(payload).to include(
      'provider' => provider,
      'recording_strategy' => 'janus_server',
      'recording_fallback_strategy' => 'browser_fallback'
    )
    expect(payload['janus_recording']).to include('audio' => true, 'peer_audio' => true, 'layout' => 'dual_channel')
  end

  def expect_authorized_janus_url(url, server_url:, profile:)
    uri = URI.parse(url)
    ticket = URI.decode_www_form(uri.query.to_s).to_h.fetch('janus_ticket')

    expect("#{uri.scheme}://#{uri.host}#{uri.path}").to eq(server_url)
    expect(
      Telephony::JanusWebsocketTicket.valid?(
        ticket: ticket,
        origin: "https://#{uri.host}",
        path: uri.path
      )
    ).to be(true)
    expect(profile.reload).to be_enabled
  end

  def create_wazo_webphone_channel(provider_connection)
    channel = create(
      :channel_voice,
      account: account,
      provider: 'wazo',
      phone_number: voice_phone_number,
      provider_config: {
        provider_kind: 'wazo',
        provider_connection_id: provider_connection.id,
        number_ref: 'wazo-browser-number-ref',
        routing_mode: 'operator',
        operator_distribution_mode: 'broadcast'
      }
    )
    create(:inbox_member, inbox: channel.inbox, user: administrator)
    channel
  end

  def create_wazo_webphone_profile(channel, provider_connection)
    create(
      :telephony_sip_profile,
      account: account, inbox: channel.inbox, user: administrator,
      internal_extension: '601', provider_connection: provider_connection,
      sip_username: 'onelink-601', sip_password: 'test-wazo-sip-password',
      sip_host: 'wazo.example.test', agent_ref: 'wazo-profile-601',
      availability_mode: 'browser_webphone', status: 'active',
      agent_aor: 'sip:onelink-601@wazo.example.test'
    )
  end

  it 'returns an unsupported payload instead of raising for non-voice inboxes' do
    instagram_inbox = create(:channel_instagram, account: account).inbox

    post path,
         params: { client_instance_id: 'test-tab', inbox_id: instagram_inbox.id },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload']).to include(
      'provider' => nil,
      'calling_supported' => false,
      'registered' => false,
      'registered_for_routing' => false,
      'reason' => 'agent_binding_missing'
    )
  end

  it 'returns a Janus SIP webphone contract for native Sipuni browser profiles' do
    provider_connection = create(
      :telephony_provider_connection,
      account: account,
      provider_kind: 'sipuni',
      host: 'ats01.kz.sipuni.com',
      port: 5060,
      transport: 'udp',
      username: '990001000021'
    )
    sipuni_channel = create(
      :channel_voice,
      account: account,
      provider: 'sipuni',
      phone_number: '+15551231999',
      provider_config: {
        provider_kind: 'sipuni',
        provider_connection_id: provider_connection.id,
        number_ref: 'sipuni-browser-number-ref',
        sipuni_events_webhook_token: 'sipuni-webhook-token',
        routing_mode: 'operator',
        operator_distribution_mode: 'broadcast'
      }
    )
    sipuni_inbox = sipuni_channel.inbox
    create(:inbox_member, inbox: sipuni_inbox, user: administrator)
    sip_profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: sipuni_inbox,
      user: administrator,
      internal_extension: '501',
      provider_connection: provider_connection,
      sip_username: '990001000021',
      sip_password: 'test-sip-password',
      sip_host: 'operator.cloud.vconsult.kz',
      agent_ref: 'local-profile-501',
      availability_mode: 'browser_webphone',
      status: 'active',
      agent_aor: 'sip:990001000021@ats01.kz.sipuni.com'
    )
    mark_sip_profile_registered!(sip_profile)

    with_modified_env(
      TELEPHONY_SIPUNI_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni',
      TELEPHONY_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni',
      TELEPHONY_JANUS_SERVER_RECORDING_ENABLED: 'false',
      TELEPHONY_SIPUNI_JANUS_SERVER_RECORDING_ENABLED: 'false',
      TELEPHONY_JANUS_ICE_SERVERS_JSON: "'[{\"urls\":\"stun:stun.l.google.com:19302\"}]'"
    ) do
      post path,
           params: { client_instance_id: 'test-tab', inbox_id: sipuni_inbox.id },
           headers: headers,
           as: :json
    end

    payload = response.parsed_body.fetch('payload')
    expect(response).to have_http_status(:ok)
    expect(payload['provider']).to eq('sipuni')
    expect_authorized_janus_url(
      payload['janus_server'],
      server_url: 'wss://dev.one-link.kz/janus-sipuni',
      profile: sip_profile
    )
    expect(payload['janusServer']).to eq(payload['janus_server'])
    expect(payload['sip']).to include(
      'username' => '990001000021',
      'auth_username' => '990001000021',
      'password' => 'test-sip-password',
      'host' => 'ats01.kz.sipuni.com',
      'port' => 5060,
      'transport' => 'udp',
      'uri' => 'sip:990001000021@ats01.kz.sipuni.com',
      'proxy' => 'sip:ats01.kz.sipuni.com:5060',
      'internal_extension' => '501'
    )
    expect(payload['sipUsername']).to eq('990001000021')
    expect(payload['sipPassword']).to eq('test-sip-password')
    expect(payload['ice_servers']).to eq([{ 'urls' => 'stun:stun.l.google.com:19302' }])
    expect(payload['browser_join_supported']).to be(true)
    expect(payload['calling_supported']).to be(true)
    expect(payload['registered_for_routing']).to be(true)
    expect(payload['recording_strategy']).to eq('provider_api')
    expect(payload['recording_fallback_strategy']).to eq('browser_fallback')
  end

  it 'returns the same native Janus SIP calling contract for Wazo browser profiles' do
    provider_connection = create(
      :telephony_provider_connection,
      account: account,
      provider_kind: 'wazo',
      host: 'wazo.example.test',
      port: 5060,
      transport: 'udp',
      metadata: { codec: 'pcma' }
    )
    wazo_channel = create_wazo_webphone_channel(provider_connection)
    sip_profile = create_wazo_webphone_profile(wazo_channel, provider_connection)
    mark_sip_profile_registered!(sip_profile)

    with_modified_env(
      TELEPHONY_WAZO_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-wazo',
      TELEPHONY_WAZO_JANUS_SERVER_RECORDING_ENABLED: 'true'
    ) do
      post path,
           params: { client_instance_id: 'test-tab', inbox_id: wazo_channel.inbox.id },
           headers: headers,
           as: :json
    end

    payload = response.parsed_body.fetch('payload')
    expect(response).to have_http_status(:ok)
    expect(payload).to include(
      'provider' => 'wazo',
      'calling_supported' => true,
      'browser_join_supported' => true,
      'registered_for_routing' => true
    )
    expect_authorized_janus_url(
      payload['janus_server'],
      server_url: 'wss://dev.one-link.kz/janus-wazo',
      profile: sip_profile
    )
    expect(payload['sip']).to include(
      'username' => 'onelink-601',
      'password' => 'test-wazo-sip-password',
      'host' => 'wazo.example.test',
      'port' => 5060,
      'transport' => 'udp',
      'internal_extension' => '601',
      'codec' => 'pcma'
    )
    expect_janus_server_recording(payload, 'wazo')
  end

  it 'returns Beeline SIP domain, outbound proxy, and PCMA in the Janus contract' do
    provider_connection = create(
      :telephony_provider_connection,
      account: account,
      provider_kind: 'beeline',
      host: 'cloudpbx.beeline.kz',
      port: 5060,
      transport: 'udp',
      metadata: {
        sip_domain: 'vpbx-company-test.cloudpbx.beeline.kz',
        outbound_proxy: '46.227.186.231:6050',
        codec: 'pcma'
      }
    )
    beeline_channel = create(
      :channel_voice,
      account: account,
      provider: 'beeline',
      phone_number: '+77000001001',
      provider_config: {
        provider_kind: 'beeline',
        provider_connection_id: provider_connection.id,
        number_ref: 'beeline-browser-number-ref',
        routing_mode: 'operator',
        operator_distribution_mode: 'broadcast'
      }
    )
    create(:inbox_member, inbox: beeline_channel.inbox, user: administrator)
    sip_profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: beeline_channel.inbox,
      user: administrator,
      internal_extension: '1001',
      provider_connection: provider_connection,
      sip_username: '1001',
      sip_password: 'test-beeline-password',
      sip_host: 'vpbx-company-test.cloudpbx.beeline.kz',
      agent_ref: 'local-profile-beeline-1001',
      availability_mode: 'browser_webphone',
      status: 'active',
      agent_aor: 'sip:1001@vpbx-company-test.cloudpbx.beeline.kz'
    )

    with_modified_env(
      TELEPHONY_BEELINE_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni',
      TELEPHONY_JANUS_SERVER_RECORDING_ENABLED: 'false'
    ) do
      post path,
           params: { client_instance_id: 'test-tab', inbox_id: beeline_channel.inbox.id },
           headers: headers,
           as: :json
    end

    payload = response.parsed_body.fetch('payload')
    expect(response).to have_http_status(:ok)
    expect(payload['provider']).to eq('beeline')
    expect_authorized_janus_url(
      payload['janus_server'],
      server_url: 'wss://dev.one-link.kz/janus-sipuni',
      profile: sip_profile
    )
    expect(payload['sip']).to include(
      'username' => '1001',
      'auth_username' => '1001',
      'password' => 'test-beeline-password',
      'host' => 'vpbx-company-test.cloudpbx.beeline.kz',
      'port' => 5060,
      'transport' => 'udp',
      'uri' => 'sip:1001@vpbx-company-test.cloudpbx.beeline.kz',
      'proxy' => 'sip:cloudpbx.beeline.kz',
      'outbound_proxy' => 'sip:46.227.186.231:6050;lr',
      'outboundProxy' => 'sip:46.227.186.231:6050;lr',
      'outbound_dial_format' => 'e164_plus',
      'codec' => 'pcma',
      'internal_extension' => '1001'
    )
    expect(payload).to include(
      'sipProxy' => 'sip:cloudpbx.beeline.kz',
      'sipOutboundProxy' => 'sip:46.227.186.231:6050;lr',
      'sip_outbound_proxy' => 'sip:46.227.186.231:6050;lr'
    )
    expect(payload['recording_strategy']).to eq('browser_fallback')
  end

  it 'uses an explicit Beeline registrar and keeps a stored outbound dial format' do
    provider_connection = create(
      :telephony_provider_connection,
      account: account, provider_kind: 'beeline', host: 'cloudpbx.beeline.kz', port: 5060, transport: 'udp',
      metadata: {
        sip_domain: 'vpbx-company-test.cloudpbx.beeline.kz',
        registrar: 'registrar.cloudpbx.beeline.kz',
        outbound_proxy: 'sip:46.227.186.231:6050;lr',
        outbound_dial_format: 'kz_trunk',
        codec: 'pcma'
      }
    )
    beeline_channel = create(
      :channel_voice,
      account: account, provider: 'beeline', phone_number: '+77000001002',
      provider_config: { provider_kind: 'beeline', provider_connection_id: provider_connection.id, number_ref: 'beeline-registrar-ref' }
    )
    create(:inbox_member, inbox: beeline_channel.inbox, user: administrator)
    create(
      :telephony_sip_profile,
      account: account, inbox: beeline_channel.inbox, user: administrator, internal_extension: '1002',
      provider_connection: provider_connection, sip_username: '1002', sip_password: 'test-beeline-password',
      sip_host: 'vpbx-company-test.cloudpbx.beeline.kz', agent_ref: 'local-profile-beeline-1002',
      availability_mode: 'browser_webphone', status: 'active', agent_aor: 'sip:1002@vpbx-company-test.cloudpbx.beeline.kz'
    )

    with_modified_env(TELEPHONY_BEELINE_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni') do
      post path, params: { client_instance_id: 'test-tab', inbox_id: beeline_channel.inbox.id }, headers: headers, as: :json
    end

    expect(response.parsed_body.dig('payload', 'sip')).to include(
      'proxy' => 'sip:registrar.cloudpbx.beeline.kz',
      'outbound_proxy' => 'sip:46.227.186.231:6050;lr',
      'outbound_dial_format' => 'kz_trunk'
    )
  end

  # Beeline hands out the SIP domain in upper case (VPBX-COMPANY-….CLOUDPBX.BEELINE.KZ). The token
  # carries it as typed, the SIP profile stores its host downcased; SIP host names are
  # case-insensitive (RFC 3261 19.1.4), so the browser presence must still be accepted.
  context 'when the Beeline SIP domain is stored in upper case' do
    let(:beeline_connection) do
      create(
        :telephony_provider_connection,
        account: account, provider_kind: 'beeline', host: 'cloudpbx.beeline.kz', port: 5060, transport: 'udp',
        metadata: { sip_domain: 'VPBX-COMPANY-TEST.CLOUDPBX.BEELINE.KZ', outbound_proxy: '46.227.186.231:6050', codec: 'pcma' }
      )
    end
    let(:beeline_channel) do
      create(
        :channel_voice,
        account: account, provider: 'beeline', phone_number: '+77000001003',
        provider_config: { provider_kind: 'beeline', provider_connection_id: beeline_connection.id, number_ref: 'beeline-upper-ref' }
      )
    end
    let!(:beeline_profile) do
      create(:inbox_member, inbox: beeline_channel.inbox, user: administrator)
      create(
        :telephony_sip_profile,
        account: account, inbox: beeline_channel.inbox, user: administrator, internal_extension: '1003',
        provider_connection: beeline_connection, sip_username: '1003', sip_password: 'test-beeline-password',
        sip_host: 'VPBX-COMPANY-TEST.CLOUDPBX.BEELINE.KZ', agent_ref: 'local-profile-beeline-1003',
        availability_mode: 'browser_webphone', status: 'active', agent_aor: 'sip:1003@VPBX-COMPANY-TEST.CLOUDPBX.BEELINE.KZ'
      )
    end

    # What janusSipVoiceClient#presenceContext sends after Janus reports `registered`.
    def browser_presence_context(token_payload, sequence)
      {
        sip_profile_id: token_payload['sip_profile_id'],
        registration_config_version: token_payload['registration_config_version'],
        registration_instance_id: token_payload['registration_instance_id'],
        account_id: token_payload['account_id'],
        inbox_id: token_payload['inbox_id'],
        internal_extension: token_payload.dig('sip', 'internal_extension'),
        sip_username: token_payload.dig('sip', 'username'),
        sip_host: token_payload.dig('sip', 'host'),
        agent_aor: token_payload.dig('sip', 'uri'),
        session_key: token_payload['session_key'],
        janus_session_id: 4_223_353_468_373_970,
        janus_handle_id: 5_643_901_401_044_634,
        janus_unique_id: 'janus-unique-upper',
        presence_sequence: sequence
      }
    end

    def fetch_beeline_token
      with_modified_env(TELEPHONY_BEELINE_JANUS_WS_URL: 'wss://janus-beeline.example.test/janus-beeline') do
        post path, params: { client_instance_id: 'test-tab', inbox_id: beeline_channel.inbox.id }, headers: headers, as: :json
      end
      response.parsed_body.fetch('payload')
    end

    it 'accepts the browser presence built from the token contract' do
      token_payload = fetch_beeline_token
      expect(token_payload.dig('sip', 'host')).to eq('VPBX-COMPANY-TEST.CLOUDPBX.BEELINE.KZ')
      expect(beeline_profile.reload.sip_host).to eq('vpbx-company-test.cloudpbx.beeline.kz')

      post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
           params: { registered: true, inbox_id: beeline_channel.inbox.id }.merge(browser_presence_context(token_payload, 1)),
           headers: headers,
           as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['payload']).to include('presence_update_accepted' => true, 'registered_for_routing' => true)
      expect(response.parsed_body['payload']).not_to include('reason' => 'sip_profile_registration_context_mismatch')
      expect(beeline_profile.reload.registered_for_routing?).to be(true)
    end

    it 'keeps the SIP failure of an offline report built from the token contract' do
      token_payload = fetch_beeline_token

      post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
           params: { registered: false, inbox_id: beeline_channel.inbox.id }.merge(
             browser_presence_context(token_payload, 1).merge(registration_failure_code: 403, registration_failure_reason: 'Forbidden')
           ),
           headers: headers,
           as: :json

      expect(response.parsed_body['payload']).to include('presence_update_accepted' => true)
      expect(beeline_profile.reload.metadata['last_registration_failure']).to include('code' => 403, 'reason' => 'Forbidden')
    end

    it 'still rejects a presence for another SIP host and logs the differing key' do
      token_payload = fetch_beeline_token
      allow(Rails.logger).to receive(:info).and_call_original

      post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
           params: { registered: true, inbox_id: beeline_channel.inbox.id }.merge(
             browser_presence_context(token_payload, 1).merge(sip_host: 'vpbx-company-other.cloudpbx.beeline.kz')
           ),
           headers: headers,
           as: :json

      expect(response.parsed_body['payload']).to include(
        'presence_update_accepted' => false,
        'reason' => 'sip_profile_registration_context_mismatch'
      )
      expect(beeline_profile.reload.registered_for_routing?).to be(false)
      expect(Rails.logger).to have_received(:info).with(
        a_string_including('TELEPHONY_WEBPHONE_PRESENCE_CONTEXT_MISMATCH', "sip_profile_id=#{beeline_profile.id}", 'keys=sip_host')
      )
    end
  end

  it 'keeps the registrar-only Janus contract for other native SIP providers' do
    %w[sipuni binotel asterisk_analog wazo].each_with_index do |provider_kind, index|
      provider_connection = create(
        :telephony_provider_connection,
        account: account, provider_kind: provider_kind, host: "pbx-#{index}.example.test", port: 5060, transport: 'udp',
        metadata: { outbound_proxy: "10.0.0.#{index + 1}:5070" }
      )
      channel = create(
        :channel_voice,
        account: account, provider: provider_kind, phone_number: "+7700000200#{index}",
        provider_config: { provider_kind: provider_kind, provider_connection_id: provider_connection.id, number_ref: "#{provider_kind}-ref" }
      )
      create(:inbox_member, inbox: channel.inbox, user: administrator)
      create(
        :telephony_sip_profile,
        account: account, inbox: channel.inbox, user: administrator, internal_extension: "20#{index}",
        provider_connection: provider_connection, sip_username: "user-20#{index}", sip_password: 'test-password',
        sip_host: "pbx-#{index}.example.test", agent_ref: "local-profile-#{provider_kind}", availability_mode: 'browser_webphone',
        status: 'active', agent_aor: "sip:user-20#{index}@pbx-#{index}.example.test"
      )

      with_modified_env(TELEPHONY_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni') do
        post path, params: { client_instance_id: "test-tab-#{index}", inbox_id: channel.inbox.id }, headers: headers, as: :json
      end

      sip = response.parsed_body.dig('payload', 'sip')
      expect(sip).to include('proxy' => "sip:10.0.0.#{index + 1}:5070")
      expect(sip.keys).not_to include('outbound_proxy', 'outboundProxy')
      expect(response.parsed_body['payload'].keys).not_to include('sipOutboundProxy', 'sip_outbound_proxy')
      expect(sip['outbound_dial_format']).not_to eq('e164_plus')
    end
  end

  it 'keeps the SIP registration failure from an offline presence until the next registration' do
    sip_profile = create(
      :telephony_sip_profile,
      account: account, inbox: voice_inbox, user: administrator, internal_extension: '504',
      agent_ref: 'local-profile-504', agent_aor: 'sip:504@operator.cloud.vconsult.kz', availability_mode: 'browser_webphone'
    )
    presence_path = "/api/v1/accounts/#{account.id}/telephony/webphone/presence"

    post presence_path,
         params: {
           registered: false, inbox_id: voice_inbox.id,
           registration_failure_code: 403, registration_failure_reason: "Forbidden\n"
         }.merge(sip_presence_params(sip_profile)),
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'last_registration_failure')).to include('code' => 403, 'reason' => 'Forbidden')
    failure = sip_profile.reload.metadata.fetch('last_registration_failure')
    expect(failure).to include('code' => 403, 'reason' => 'Forbidden')
    expect(failure['at']).to be_present

    post presence_path,
         params: { registered: true, inbox_id: voice_inbox.id }.merge(sip_presence_params(sip_profile)),
         headers: headers,
         as: :json

    expect(response.parsed_body.dig('payload', 'presence_update_accepted')).to be(true)
    expect(sip_profile.reload.metadata).not_to have_key('last_registration_failure')
    expect(sip_profile.metadata.fetch('registration_context').keys).not_to include('registration_failure_code', 'registration_failure_reason')
  end

  it 'falls back to browser recording for native Sipuni browser profiles without webhook/API recording' do
    provider_connection = create(
      :telephony_provider_connection,
      account: account,
      provider_kind: 'sipuni',
      host: 'ats01.kz.sipuni.com',
      port: 5060,
      transport: 'udp',
      username: '990001000022'
    )
    sipuni_channel = create(
      :channel_voice,
      account: account,
      provider: 'sipuni',
      phone_number: '+15551232000',
      provider_config: {
        provider_kind: 'sipuni',
        provider_connection_id: provider_connection.id,
        number_ref: 'sipuni-browser-number-no-webhook',
        routing_mode: 'operator',
        operator_distribution_mode: 'broadcast'
      }
    )
    sipuni_inbox = sipuni_channel.inbox
    create(:inbox_member, inbox: sipuni_inbox, user: administrator)
    create(
      :telephony_sip_profile,
      account: account,
      inbox: sipuni_inbox,
      user: administrator,
      internal_extension: '502',
      provider_connection: provider_connection,
      sip_username: '990001000022',
      sip_password: 'test-sip-password',
      availability_mode: 'browser_webphone',
      status: 'active',
      agent_aor: 'sip:990001000022@ats01.kz.sipuni.com'
    )

    with_modified_env(
      TELEPHONY_SIPUNI_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni',
      TELEPHONY_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni',
      TELEPHONY_JANUS_SERVER_RECORDING_ENABLED: 'false',
      TELEPHONY_SIPUNI_JANUS_SERVER_RECORDING_ENABLED: 'false',
      SIPUNI_WEBHOOK_TOKEN: nil,
      TELEPHONY_SIPUNI_WEBHOOK_TOKEN: nil,
      SIPUNI_INTEGRATION_USER: nil,
      SIPUNI_INTEGRATION_SECRET: nil
    ) do
      post path,
           params: { client_instance_id: 'test-tab', inbox_id: sipuni_inbox.id },
           headers: headers,
           as: :json
    end

    payload = response.parsed_body.fetch('payload')
    expect(response).to have_http_status(:ok)
    expect(payload['provider']).to eq('sipuni')
    expect(payload['recording_strategy']).to eq('browser_fallback')
    expect(payload['recording_fallback_strategy']).to be_nil
  end

  it 'returns a Janus SIP webphone contract for native Binotel browser profiles' do
    provider_connection = create(
      :telephony_provider_connection,
      account: account,
      provider_kind: 'binotel',
      host: 'sip53.binotel.com',
      port: 5060,
      transport: 'udp',
      username: 'pq4dyw5f'
    )
    binotel_channel = create(
      :channel_voice,
      account: account,
      provider: 'binotel',
      phone_number: '+15550001755',
      provider_config: {
        provider_kind: 'binotel',
        provider_connection_id: provider_connection.id,
        number_ref: 'binotel-browser-number-ref',
        routing_mode: 'operator',
        operator_distribution_mode: 'broadcast'
      }
    )
    binotel_inbox = binotel_channel.inbox
    create(:inbox_member, inbox: binotel_inbox, user: administrator)
    sip_profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: binotel_inbox,
      user: administrator,
      internal_extension: '901',
      provider_connection: provider_connection,
      sip_username: 'pq4dyw5f',
      sip_password: 'test-binotel-password',
      agent_ref: 'local-binotel-profile-901',
      availability_mode: 'browser_webphone',
      status: 'active',
      agent_aor: 'sip:pq4dyw5f@sip53.binotel.com'
    )
    mark_sip_profile_registered!(sip_profile)

    with_modified_env(
      TELEPHONY_BINOTEL_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni',
      TELEPHONY_JANUS_SERVER_RECORDING_ENABLED: 'false',
      TELEPHONY_BINOTEL_JANUS_SERVER_RECORDING_ENABLED: 'false'
    ) do
      post path,
           params: { client_instance_id: 'test-tab', inbox_id: binotel_inbox.id },
           headers: headers,
           as: :json
    end

    payload = response.parsed_body.fetch('payload')
    expect(response).to have_http_status(:ok)
    expect(payload['provider']).to eq('binotel')
    expect_authorized_janus_url(
      payload['janus_server'],
      server_url: 'wss://dev.one-link.kz/janus-sipuni',
      profile: sip_profile
    )
    expect(payload['janusServer']).to eq(payload['janus_server'])
    expect(payload['sip']).to include(
      'username' => 'pq4dyw5f',
      'auth_username' => 'pq4dyw5f',
      'password' => 'test-binotel-password',
      'host' => 'sip53.binotel.com',
      'port' => 5060,
      'transport' => 'udp',
      'uri' => 'sip:pq4dyw5f@sip53.binotel.com',
      'proxy' => 'sip:sip53.binotel.com:5060',
      'internal_extension' => '901'
    )
    expect(payload['calling_supported']).to be(true)
    expect(payload['registered_for_routing']).to be(true)
    expect(payload['recording_strategy']).to eq('browser_fallback')
  end

  it 'grants one Janus bootstrap lease per SIP profile across browser tabs' do
    _sipuni_profile, binotel_profile, _asterisk_profile = create_native_janus_browser_profiles

    with_modified_env(TELEPHONY_BINOTEL_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-binotel') do
      post path,
           params: { inbox_id: binotel_profile.inbox_id, client_instance_id: 'tab-owner' },
           headers: headers,
           as: :json
      owner_payload = response.parsed_body.fetch('payload')

      post path,
           params: { inbox_id: binotel_profile.inbox_id, client_instance_id: 'tab-competing' },
           headers: headers,
           as: :json
      competing_payload = response.parsed_body.fetch('payload')

      expect(owner_payload).to include(
        'calling_supported' => true,
        'registration_instance_id' => be_present,
        'registration_lease_expires_at' => be_present
      )
      expect(competing_payload).to include(
        'calling_supported' => false,
        'reason' => 'sip_profile_registration_lease_owned_by_another_tab'
      )
      expect(competing_payload['registration_instance_id']).to be_nil
      expect(competing_payload['janus_server']).to be_nil
      expect(competing_payload.keys).not_to include('sip', 'sip_username', 'sipUsername', 'sip_password', 'sipPassword')
    end
  end

  it 'moves the Janus lease to the owner tab of the same browser without waiting for expiry' do
    _sipuni_profile, binotel_profile, _asterisk_profile = create_native_janus_browser_profiles
    request_token = lambda do |client_instance_id, browser_instance_id|
      post path,
           params: { inbox_id: binotel_profile.inbox_id, client_instance_id: client_instance_id,
                     browser_instance_id: browser_instance_id },
           headers: headers,
           as: :json
      response.parsed_body.fetch('payload')
    end

    with_modified_env(TELEPHONY_BINOTEL_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-binotel') do
      owner_payload = request_token.call('tab-owner', 'browser-1')
      other_browser_payload = request_token.call('tab-other-browser', 'browser-2')
      successor_payload = request_token.call('tab-reloaded', 'browser-1')

      expect(owner_payload).to include('calling_supported' => true, 'registration_instance_id' => be_present)
      expect(other_browser_payload).to include(
        'calling_supported' => false,
        'reason' => 'sip_profile_registration_lease_owned_by_another_tab'
      )
      expect(successor_payload).to include('calling_supported' => true, 'registration_instance_id' => be_present)
      expect(successor_payload['registration_instance_id']).not_to eq(owner_payload['registration_instance_id'])
      expect(binotel_profile.reload.metadata.dig('browser_registration_lease', 'client_instance_id')).to eq('tab-reloaded')
    end
  end

  it 'lets a follower tab observe the Janus lease without keeping it from the owner tab' do
    _sipuni_profile, binotel_profile, _asterisk_profile = create_native_janus_browser_profiles
    request_token = lambda do |instance_params|
      post path, params: { inbox_id: binotel_profile.inbox_id }.merge(instance_params), headers: headers, as: :json
      response.parsed_body.fetch('payload')
    end

    with_modified_env(TELEPHONY_BINOTEL_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-binotel') do
      follower_payload = request_token.call(client_instance_id: 'tab-follower', lease_mode: 'observe')
      lease_after_follower = binotel_profile.reload.metadata.to_h['browser_registration_lease']
      owner_payload = request_token.call(client_instance_id: 'tab-owner', browser_instance_id: 'browser-1')
      follower_again_payload = request_token.call(client_instance_id: 'tab-follower', lease_mode: 'observe')

      expect(lease_after_follower).to be_blank
      expect(follower_payload).to include(
        'calling_supported' => false,
        'reason' => 'sip_profile_registration_lease_owned_by_another_tab'
      )
      expect(follower_payload.keys).not_to include('sip', 'sip_username', 'sipUsername', 'sip_password', 'sipPassword')
      expect(owner_payload).to include('calling_supported' => true, 'registration_instance_id' => be_present)
      expect(follower_again_payload).to include('calling_supported' => false)
      expect(follower_again_payload['registration_instance_id']).to be_nil
      expect(binotel_profile.reload.metadata.dig('browser_registration_lease', 'client_instance_id')).to eq('tab-owner')
    end
  end

  it 'requires a browser client instance before issuing a Janus ticket' do
    _sipuni_profile, binotel_profile, _asterisk_profile = create_native_janus_browser_profiles

    with_modified_env(TELEPHONY_BINOTEL_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-binotel') do
      post path,
           params: { inbox_id: binotel_profile.inbox_id },
           headers: headers,
           as: :json
    end

    payload = response.parsed_body.fetch('payload')
    expect(payload).to include(
      'calling_supported' => false,
      'reason' => 'webphone_client_instance_id_required'
    )
    expect(payload['janus_server']).to be_nil
    expect(payload.keys).not_to include('sip', 'sip_username', 'sipUsername', 'sip_password', 'sipPassword')
  end

  it 'uses Janus server recording with a browser safety fallback when enabled' do
    sipuni_profile, binotel_profile, asterisk_profile = create_native_janus_browser_profiles

    with_modified_env(
      TELEPHONY_ASTERISK_ANALOG_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni',
      TELEPHONY_SIPUNI_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni',
      TELEPHONY_BINOTEL_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni',
      TELEPHONY_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni',
      TELEPHONY_JANUS_SERVER_RECORDING_ENABLED: 'true',
      TELEPHONY_SIPUNI_JANUS_SERVER_RECORDING_ENABLED: 'true',
      TELEPHONY_BINOTEL_JANUS_SERVER_RECORDING_ENABLED: 'true',
      TELEPHONY_ASTERISK_ANALOG_JANUS_SERVER_RECORDING_ENABLED: 'true',
      TELEPHONY_JANUS_RECORDING_FILENAME_PREFIX: 'janus-prod'
    ) do
      post path,
           params: { client_instance_id: 'test-tab', inbox_id: asterisk_profile.inbox_id },
           headers: headers,
           as: :json

      payload = response.parsed_body.fetch('payload')
      expect(response).to have_http_status(:ok)
      expect_janus_server_recording(payload, 'asterisk_analog')

      post path,
           params: { client_instance_id: 'test-tab', inbox_id: sipuni_profile.inbox_id },
           headers: headers,
           as: :json

      sipuni_payload = response.parsed_body.fetch('payload')
      expect_janus_server_recording(sipuni_payload, 'sipuni')

      post path,
           params: { client_instance_id: 'test-tab', inbox_id: binotel_profile.inbox_id },
           headers: headers,
           as: :json

      binotel_payload = response.parsed_body.fetch('payload')
      expect_janus_server_recording(binotel_payload, 'binotel')
    end
  end

  it 'returns provider-specific outbound dialing settings for native Janus SIP profiles' do
    _sipuni_profile, _binotel_profile, asterisk_profile = create_native_janus_browser_profiles
    asterisk_profile.provider_connection.update!(metadata: { outbound_dial_format: 'kz_trunk' })

    with_modified_env(
      TELEPHONY_ASTERISK_ANALOG_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-asterisk'
    ) do
      post path,
           params: { client_instance_id: 'test-tab', inbox_id: asterisk_profile.inbox_id },
           headers: headers,
           as: :json
    end

    payload = response.parsed_body.fetch('payload')
    expect(response).to have_http_status(:ok)
    expect(payload['provider']).to eq('asterisk_analog')
    expect(payload.dig('sip', 'outbound_dial_format')).to eq('kz_trunk')
    expect(payload.dig('sip', 'outboundDialFormat')).to eq('kz_trunk')
    expect(payload['outbound_dial_format']).to eq('kz_trunk')
    expect(payload['outboundDialFormat']).to eq('kz_trunk')
  end

  it 'returns all native Janus SIP browser profiles for no-inbox bootstrap' do
    profiles = create_native_janus_browser_profiles

    with_modified_env(
      TELEPHONY_ASTERISK_ANALOG_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni',
      TELEPHONY_SIPUNI_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni',
      TELEPHONY_BINOTEL_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni',
      TELEPHONY_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni',
      TELEPHONY_JANUS_SERVER_RECORDING_ENABLED: 'false',
      TELEPHONY_SIPUNI_JANUS_SERVER_RECORDING_ENABLED: 'false',
      TELEPHONY_BINOTEL_JANUS_SERVER_RECORDING_ENABLED: 'false',
      TELEPHONY_ASTERISK_ANALOG_JANUS_SERVER_RECORDING_ENABLED: 'false',
      SIPUNI_WEBHOOK_TOKEN: nil,
      TELEPHONY_SIPUNI_WEBHOOK_TOKEN: nil
    ) do
      post path, params: { client_instance_id: 'test-tab' }, headers: headers, as: :json
    end

    payload = response.parsed_body.fetch('payload')
    sessions = payload.fetch('sessions')
    expect(response).to have_http_status(:ok)
    expect(payload['multi_session']).to be(true)
    expect(sessions.pluck('provider')).to match_array(%w[sipuni binotel asterisk_analog])
    expect(sessions.pluck('sip_profile_id')).to match_array(profiles.map(&:id))
    expect(sessions.map { |session| session.dig('sip', 'username') }).to match_array(profiles.map(&:sip_username))
    sessions.each do |session|
      expect_authorized_janus_url(
        session.fetch('janus_server'),
        server_url: 'wss://dev.one-link.kz/janus-sipuni',
        profile: profiles.find { |profile| profile.id == session.fetch('sip_profile_id') }
      )
    end
    recording_strategies =
      sessions.index_by { |session| session['provider'] }
              .transform_values { |session| session['recording_strategy'] }
    expect(recording_strategies).to include(
      'sipuni' => 'browser_fallback',
      'binotel' => 'browser_fallback',
      'asterisk_analog' => 'browser_fallback'
    )
  end

  it 'creates an operator call session from a native Janus SIP incoming event' do
    _sipuni_profile, binotel_profile, _asterisk_profile = create_native_janus_browser_profiles
    incoming_path = "/api/v1/accounts/#{account.id}/telephony/webphone/incoming"
    raw_call_ref = 'janus-binotel-incoming-1'
    expected_call_ref = "binotel:janus:#{binotel_profile.id}:#{raw_call_ref}"

    post incoming_path,
         params: {
           inbox_id: binotel_profile.inbox_id,
           provider: 'binotel',
           call_ref: raw_call_ref,
           from: 'sip:+77475318623@sip53.binotel.com',
           session_key: "sip_profile:#{binotel_profile.id}",
           sip_profile_id: binotel_profile.id,
           internal_extension: binotel_profile.internal_extension
         }.merge(sip_presence_params(binotel_profile)),
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    payload = response.parsed_body.fetch('payload')
    call_session = account.telephony_call_sessions.find_by!(external_call_ref: expected_call_ref)
    route_metadata = call_session.metadata.fetch('metadata')

    expect(payload).to include(
      'call_sid' => expected_call_ref,
      'callSid' => expected_call_ref,
      'provider' => 'binotel',
      'status' => 'ringing',
      'direction' => 'inbound',
      'inbox_id' => binotel_profile.inbox_id,
      'from_number' => '+77475318623',
      'operator_internal_extension' => binotel_profile.internal_extension,
      'sip_profile_id' => binotel_profile.id,
      'browser_join_supported' => true,
      'route_action' => 'operator'
    )
    expect(call_session).to have_attributes(
      account_id: account.id,
      inbox_id: binotel_profile.inbox_id,
      provider: 'binotel',
      status: 'ringing',
      direction: 'inbound',
      from_number: '+77475318623'
    )
    expect(route_metadata).to include(
      'source' => 'browser_janus_sip',
      'registration_instance_id' => binotel_profile.metadata.dig('browser_registration_lease', 'registration_instance_id'),
      'registration_config_version' => binotel_profile.registration_config_version,
      'target_sip_profile_id' => binotel_profile.id,
      'target_user_id' => administrator.id,
      'operator_candidate_sip_profile_ids' => include(binotel_profile.id),
      'operator_candidate_user_ids' => include(administrator.id)
    )
    expect(binotel_profile.reload.registered_for_routing?).to be(true)
  end

  it 'notifies only the Beeline SIP profile chosen by the PBX in a broadcast channel' do
    connection = create(:telephony_provider_connection, account: account, provider_kind: 'beeline', host: 'cloudpbx.beeline.kz')
    channel = create(
      :channel_voice, account: account, provider: 'beeline', phone_number: voice_phone_number,
                      provider_config: { provider_kind: 'beeline', provider_connection_id: connection.id,
                                         number_ref: 'beeline-company-number', routing_mode: 'operator',
                                         operator_distribution_mode: 'broadcast' }
    )
    other_operator = create(:user, account: account, role: :agent)
    [administrator, other_operator].each { |user| create(:inbox_member, inbox: channel.inbox, user: user) }
    profiles = [administrator, other_operator].each_with_index.map do |user, index|
      extension = (1001 + index).to_s
      create(
        :telephony_sip_profile, account: account, inbox: channel.inbox, user: user,
                                provider_connection: connection, internal_extension: extension,
                                sip_username: extension, sip_password: 'test-only-password',
                                sip_host: 'cloudpbx.beeline.kz', agent_ref: "beeline-profile-#{extension}",
                                agent_aor: "sip:#{extension}@cloudpbx.beeline.kz",
                                availability_mode: 'browser_webphone', status: 'active'
      )
    end
    profiles.each { |profile| mark_sip_profile_registered!(profile) }
    selected_profile = profiles.last
    allow(ActionCable.server).to receive(:broadcast)

    post "/api/v1/accounts/#{account.id}/telephony/webphone/incoming",
         params: {
           inbox_id: channel.inbox.id, provider: 'beeline', call_ref: 'beeline-pbx-selected-1002',
           from: 'sip:+77000000001@cloudpbx.beeline.kz', to: "sip:#{selected_profile.sip_username}@cloudpbx.beeline.kz"
         }.merge(sip_presence_params(selected_profile)),
         headers: other_operator.create_new_auth_token, as: :json

    expect(response).to have_http_status(:ok)
    call_ref = "beeline:janus:#{selected_profile.id}:beeline-pbx-selected-1002"
    session = account.telephony_call_sessions.find_by!(external_call_ref: call_ref)
    expect(session.metadata.dig('metadata', 'operator_candidate_sip_profile_ids')).to eq([selected_profile.id])
    expect(ActionCable.server).to have_received(:broadcast).with(selected_profile.user.pubsub_token, anything)
    expect(ActionCable.server).not_to have_received(:broadcast).with(administrator.pubsub_token, anything)
  end

  inactive_profile_statuses = %w[disabled deleting failed]
  %w[beeline wazo].each do |provider_kind|
    context "when #{provider_kind} selects an operator SIP profile" do
      let(:selected_operator) { create(:user, account: account, role: :agent) }
      let(:selected_headers) { selected_operator.create_new_auth_token }
      let(:connection) do
        create(:telephony_provider_connection, account: account, provider_kind: provider_kind, host: 'pbx.example.test',
                                               username: 'test-trunk-user', password_secret_ref: 'test-trunk-password-reference')
      end
      let(:channel) do
        create(:channel_voice, account: account, provider: provider_kind, phone_number: voice_phone_number,
                               provider_config: { provider_kind: provider_kind, provider_connection_id: connection.id,
                                                  number_ref: 'selected-profile-company-number', routing_mode: 'operator',
                                                  operator_distribution_mode: 'broadcast' })
      end
      let(:profiles) do
        [administrator, selected_operator].each_with_index.map do |user, index|
          create(:inbox_member, inbox: channel.inbox, user: user)
          extension = (1001 + index).to_s
          create(:telephony_sip_profile, account: account, inbox: channel.inbox, user: user,
                                         provider_connection: connection, internal_extension: extension,
                                         sip_username: "operator-#{extension}", sip_password: "test-operator-password-#{extension}",
                                         sip_host: 'pbx.example.test', agent_ref: "selected-profile-#{extension}",
                                         agent_aor: "sip:operator-#{extension}@pbx.example.test",
                                         availability_mode: 'browser_webphone', status: 'active')
        end
      end
      let(:selected_profile) { profiles.last }
      let(:incoming_event) do
        {
          inbox_id: channel.inbox.id, provider: provider_kind, call_ref: 'pbx-selected-operator',
          from: 'sip:+15555550123@pbx.example.test', to: "sip:#{selected_profile.sip_username}@pbx.example.test"
        }.merge(sip_presence_params(selected_profile))
      end

      before do
        profiles.each { |profile| mark_sip_profile_registered!(profile) }
        allow(ActionCable.server).to receive(:broadcast)
      end

      def incoming_path
        "/api/v1/accounts/#{account.id}/telephony/webphone/incoming"
      end

      def provider_route_payload
        binding = Telephony::NumberBinding.sync_from_voice_channel!(channel)
        {
          account_id: account.id, inbox_id: channel.inbox.id, number_ref: binding.number_ref,
          provider: channel.provider, call_ref: 'provider-selected-profile', direction: 'inbound',
          caller_number: '+15555550123', ingress_number: channel.phone_number
        }
      end

      def expect_selected_operator_route
        payload = response.parsed_body.fetch('payload')
        expect(payload).to include('route_action' => 'operator', 'sip_profile_id' => selected_profile.id)
        session = account.telephony_call_sessions.find_by!(external_call_ref: payload.fetch('call_ref'))
        expect(session.metadata.dig('metadata', 'operator_candidate_sip_profile_ids')).to eq([selected_profile.id])
      end

      def expect_selected_operator_notification
        expect_selected_operator_route
        expect(ActionCable.server).to have_received(:broadcast)
          .with(selected_operator.pubsub_token, hash_including(event: 'voice_call.incoming')).once
        expect(ActionCable.server).not_to have_received(:broadcast).with(administrator.pubsub_token, anything)
      end

      def expect_no_incoming_side_effects
        expect(account.telephony_call_sessions).to be_empty
        expect(ActionCable.server).not_to have_received(:broadcast)
      end

      it 'notifies only the authenticated selected profile and persists its route candidate' do
        post incoming_path, params: incoming_event, headers: selected_headers, as: :json

        expect(response).to have_http_status(:ok)
        expect_selected_operator_notification
      end

      it 'uses the selected profile when the incoming destination is the shared business number' do
        post incoming_path, params: incoming_event.merge(to: channel.phone_number), headers: selected_headers, as: :json

        expect(response).to have_http_status(:ok)
        expect_selected_operator_notification
      end

      it 'uses the selected profile when the incoming destination is absent' do
        post incoming_path, params: incoming_event.except(:to), headers: selected_headers, as: :json

        expect(response).to have_http_status(:ok)
        expect_selected_operator_notification
      end

      it 'does not repeat the notification or create another session for the same incoming event' do
        2.times { post incoming_path, params: incoming_event, headers: selected_headers, as: :json }

        expect(response).to have_http_status(:ok)
        expect(account.telephony_call_sessions.count).to eq(1)
        expect_selected_operator_notification
      end

      it 'ignores event fields that attempt to select another operator or change the provider' do
        post incoming_path,
             params: incoming_event.merge(provider: 'sipuni', target_sip_profile_id: profiles.first.id,
                                          trusted_target_sip_profile_id: profiles.first.id, target_user_id: administrator.id),
             headers: selected_headers, as: :json

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig('payload', 'provider')).to eq(provider_kind)
        expect_selected_operator_notification
      end

      it 'preserves configured broadcast routing when a provider payload only claims a trusted profile ID' do
        decision = Telephony::InboundRoutingService.new(
          payload: provider_route_payload.merge(
            trusted_target_sip_profile_id: selected_profile.id,
            metadata: { trusted_target_sip_profile_id: selected_profile.id, target_sip_profile_id: selected_profile.id }
          )
        ).perform

        expect(decision[:action]).to eq('operator')
        expect(decision[:operator_candidates].pluck(:sip_profile_id)).to match_array(profiles.map(&:id))
        profiles.each do |profile|
          expect(ActionCable.server).to have_received(:broadcast)
            .with(profile.user.pubsub_token, hash_including(event: 'voice_call.incoming')).once
        end
      end

      it 'routes a trusted profile ID without requiring a duplicated extension in the payload' do
        decision = Telephony::InboundRoutingService.new(
          payload: provider_route_payload, trusted_target_sip_profile_id: selected_profile.id
        ).perform

        expect(decision[:action]).to eq('operator')
        expect(decision[:operator_candidates].pluck(:sip_profile_id)).to eq([selected_profile.id])
        expect(ActionCable.server).to have_received(:broadcast)
          .with(selected_operator.pubsub_token, hash_including(event: 'voice_call.incoming')).once
        expect(ActionCable.server).not_to have_received(:broadcast).with(administrator.pubsub_token, anything)
      end

      it 'rejects a trusted profile outside the account rather than falling back to broadcast' do
        foreign_profile = create(:telephony_sip_profile)
        decision = Telephony::InboundRoutingService.new(
          payload: provider_route_payload, trusted_target_sip_profile_id: foreign_profile.id
        ).perform

        expect(decision).to include(action: 'reject', reason: 'target_operator_not_found')
        expect_no_incoming_side_effects
      end

      it 'rejects an explicit profile belonging to another operator in the same channel' do
        post incoming_path, params: incoming_event.merge(sip_profile_id: profiles.first.id), headers: selected_headers, as: :json

        expect(response).to have_http_status(:not_found)
        expect_no_incoming_side_effects
      end

      it 'rejects a profile belonging to another account' do
        foreign_profile = create(:telephony_sip_profile)
        post incoming_path, params: incoming_event.merge(sip_profile_id: foreign_profile.id), headers: selected_headers, as: :json

        expect(response).to have_http_status(:not_found)
        expect_no_incoming_side_effects
      end

      it 'rejects a profile belonging to another inbox of the same account' do
        foreign_inbox = create(:inbox, account: account)
        foreign_profile = create(
          :telephony_sip_profile,
          account: account, user: selected_operator, inbox: foreign_inbox,
          availability_mode: 'browser_webphone', status: 'active'
        )
        post incoming_path, params: incoming_event.merge(sip_profile_id: foreign_profile.id), headers: selected_headers, as: :json

        expect(response).to have_http_status(:not_found)
        expect_no_incoming_side_effects
      end

      it 'rejects an incoming event from an old browser registration without replacing the current one' do
        original_context = selected_profile.reload.metadata.fetch('registration_context')
        post incoming_path, params: incoming_event.merge(registration_instance_id: 'old-browser-registration'),
                            headers: selected_headers, as: :json

        expect(response).to have_http_status(:conflict)
        expect(selected_profile.reload.metadata.fetch('registration_context')).to eq(original_context)
        expect_no_incoming_side_effects
      end

      it 'routes the selected profile only to the tab that took the phone over in the same browser' do
        stale_event = incoming_event
        same_browser_tabs = [%w[test-tab browser-1], %w[tab-reloaded browser-1]]
        with_modified_env("TELEPHONY_#{provider_kind.upcase}_JANUS_WS_URL" => 'wss://app.example.test/janus-pbx') do
          same_browser_tabs.each do |client_instance_id, browser_instance_id|
            post path, params: { client_instance_id: client_instance_id, browser_instance_id: browser_instance_id,
                                 inbox_id: channel.inbox.id }, headers: selected_headers, as: :json
          end
        end
        successor_registration_id = response.parsed_body.dig('payload', 'registration_instance_id')

        expect(successor_registration_id).to be_present
        expect(successor_registration_id).not_to eq(stale_event[:registration_instance_id])
        expect(selected_profile.reload.registered_for_routing?).to be(false)

        post incoming_path, params: stale_event, headers: selected_headers, as: :json
        expect(response).to have_http_status(:conflict)
        expect(account.telephony_call_sessions).to be_empty

        current_event = stale_event.merge(registration_instance_id: successor_registration_id)
        expect(selected_profile.update_browser_registration!(registered: true, registration_context: current_event)).to eq(:updated)
        post incoming_path, params: current_event, headers: selected_headers, as: :json

        expect(response).to have_http_status(:ok)
        expect_selected_operator_notification
      end

      it 'rejects an event prepared before the selected SIP configuration changed' do
        event = incoming_event
        selected_profile.update!(sip_username: 'changed-operator-username')
        post incoming_path, params: event, headers: selected_headers, as: :json

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body['code']).to eq('WEBPHONE_SIP_REGISTRATION_CONTEXT_MISMATCH')
        expect_no_incoming_side_effects
      end

      it 'rejects an event after the selected browser has unregistered' do
        event = incoming_event
        selected_profile.update_browser_registration!(registered: false, registration_context: event)
        post incoming_path, params: event, headers: selected_headers, as: :json

        expect(response).to have_http_status(:conflict)
        expect(selected_profile.reload.registered_for_routing?).to be(false)
        expect_no_incoming_side_effects
      end

      it 'rejects a disabled selected profile without notifying the available operator' do
        event = incoming_event
        selected_profile.update!(enabled: false)
        post incoming_path, params: event, headers: selected_headers, as: :json

        expect(response).to have_http_status(:not_found)
        expect_no_incoming_side_effects
      end

      inactive_profile_statuses.each do |profile_status|
        it "rejects a #{profile_status} selected profile without routing to another employee" do
          event = incoming_event
          selected_profile.update!(status: profile_status)
          post incoming_path, params: event, headers: selected_headers, as: :json

          expect(response).to have_http_status(:not_found)
          expect_no_incoming_side_effects
        end
      end

      it 'rejects an event for a deleted selected profile' do
        event = incoming_event
        selected_profile.destroy!
        post incoming_path, params: event, headers: selected_headers, as: :json

        expect(response).to have_http_status(:not_found)
        expect_no_incoming_side_effects
      end

      it 'rejects a busy selected profile rather than notifying the available operator' do
        create(:telephony_call_session, account: account, status: 'ringing',
                                        metadata: { 'operator_claim' => { 'sip_profile_id' => selected_profile.id } })
        post incoming_path, params: incoming_event, headers: selected_headers, as: :json

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig('payload', 'route_action')).to eq('reject')
        expect(ActionCable.server).not_to have_received(:broadcast)
      end

      if provider_kind == 'wazo'
        it 'supersedes only the same profile ringing dialog when a new INVITE arrives' do
          post incoming_path, params: incoming_event, headers: selected_headers, as: :json
          previous = account.telephony_call_sessions.find_by!(external_call_ref: response.parsed_body.dig('payload', 'call_ref'))
          post incoming_path, params: incoming_event.merge(call_ref: 'new-synthetic-invite'),
                              headers: selected_headers, as: :json

          expect(response).to have_http_status(:ok)
          expect(previous.reload).to have_attributes(status: 'missed', end_reason: 'superseded_browser_sip_invite')
          expect(response.parsed_body.dig('payload', 'route_action')).to eq('operator')
          expect(response.parsed_body.dig('payload', 'status')).to eq('ringing')
        end

        it 'keeps the newer ringing dialog when a terminal incoming request is replayed' do
          event = incoming_event
          post incoming_path, params: event, headers: selected_headers, as: :json
          previous = account.telephony_call_sessions.find_by!(external_call_ref: response.parsed_body.dig('payload', 'call_ref'))
          post incoming_path, params: event.merge(call_ref: 'newer-synthetic-invite'), headers: selected_headers, as: :json
          expect(response).to have_http_status(:ok)
          current = account.telephony_call_sessions.find_by!(external_call_ref: response.parsed_body.dig('payload', 'call_ref'))
          expect(previous.reload).to be_terminal

          post incoming_path, params: event, headers: selected_headers, as: :json

          expect(current.reload.status).to eq('ringing')
          expect(previous.reload).to be_terminal
        end

        it 'keeps an answered dialog protected from a new INVITE' do
          post incoming_path, params: incoming_event, headers: selected_headers, as: :json
          previous = account.telephony_call_sessions.find_by!(external_call_ref: response.parsed_body.dig('payload', 'call_ref'))
          previous.update!(status: 'in_progress', answered_at: Time.current)
          post incoming_path, params: incoming_event.merge(call_ref: 'answered-synthetic-invite'), headers: selected_headers, as: :json

          expect(response).to have_http_status(:conflict)
          expect(response.parsed_body['code']).to eq('OPERATOR_BUSY')
          expect(previous.reload.status).to eq('in_progress')
        end

        it 'does not release another operator dialog by a raw Janus reference' do
          post incoming_path, params: incoming_event, headers: selected_headers, as: :json
          previous = account.telephony_call_sessions.find_by!(external_call_ref: response.parsed_body.dig('payload', 'call_ref'))
          post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
               params: { call_ref: incoming_event[:call_ref], status: 'no_answer' },
               headers: administrator.create_new_auth_token, as: :json

          expect(response).to have_http_status(:not_found)
          expect(previous.reload.status).to eq('ringing')
        end

        it 'releases the persisted leg by its raw Janus reference without creating a second session' do
          post incoming_path, params: incoming_event, headers: selected_headers, as: :json
          previous = account.telephony_call_sessions.find_by!(external_call_ref: response.parsed_body.dig('payload', 'call_ref'))
          post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
               params: { call_ref: incoming_event[:call_ref], status: 'no_answer', reason: 'remote_hangup' },
               headers: selected_headers, as: :json

          expect(response).to have_http_status(:ok)
          expect(previous.reload.status).to eq('no_answer')
          expect(account.telephony_call_sessions.count).to eq(1)
        end
      end

      it 'returns the selected operator SIP credentials separately from the provider connection credentials' do
        with_modified_env("TELEPHONY_#{provider_kind.upcase}_JANUS_WS_URL" => 'wss://app.example.test/janus-pbx') do
          post path, params: { client_instance_id: 'test-tab', inbox_id: channel.inbox.id }, headers: selected_headers, as: :json
        end

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig('payload', 'sip')).to include(
          'username' => selected_profile.sip_username, 'password' => selected_profile.sip_password, 'host' => connection.host
        )
        expect(response.parsed_body.dig('payload', 'sip', 'username')).not_to eq(connection.username)
        expect(response.body).not_to include(connection.password_secret_ref)
      end
    end
  end

  it 'accepts a legacy incoming event missing only the registration instance from the active browser lease' do
    _sipuni_profile, binotel_profile, _asterisk_profile = create_native_janus_browser_profiles
    mark_sip_profile_registered!(binotel_profile)
    raw_call_ref = 'legacy-janus-binotel-incoming'

    post "/api/v1/accounts/#{account.id}/telephony/webphone/incoming",
         params: {
           inbox_id: binotel_profile.inbox_id,
           provider: 'binotel',
           call_ref: raw_call_ref,
           from: 'sip:+774****0001@sip53.binotel.com',
           session_key: "sip_profile:#{binotel_profile.id}",
           internal_extension: binotel_profile.internal_extension
         }.merge(sip_presence_params(binotel_profile).except(:registration_instance_id)),
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    call_session = account.telephony_call_sessions.find_by!('external_call_ref LIKE ?', "%#{raw_call_ref}%")
    active_registration_instance_id = binotel_profile.reload.metadata.dig('browser_registration_lease', 'registration_instance_id')
    expect(call_session.metadata.dig('metadata', 'registration_instance_id')).to eq(active_registration_instance_id)
  end

  it 'rejects a legacy incoming event when its Janus session does not match the active browser lease' do
    _sipuni_profile, binotel_profile, _asterisk_profile = create_native_janus_browser_profiles
    mark_sip_profile_registered!(binotel_profile)
    raw_call_ref = 'legacy-stale-janus-binotel-incoming'

    post "/api/v1/accounts/#{account.id}/telephony/webphone/incoming",
         params: {
           inbox_id: binotel_profile.inbox_id,
           provider: 'binotel',
           call_ref: raw_call_ref,
           from: 'sip:+774****0002@sip53.binotel.com',
           session_key: "sip_profile:#{binotel_profile.id}",
           internal_extension: binotel_profile.internal_extension
         }.merge(
           sip_presence_params(binotel_profile).except(:registration_instance_id).merge(
             janus_session_id: 'stale-janus-session'
           )
         ),
         headers: headers,
         as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['code']).to eq('WEBPHONE_SIP_REGISTRATION_CONTEXT_INCOMPLETE')
    expect(account.telephony_call_sessions.where('external_call_ref LIKE ?', "%#{raw_call_ref}%")).to be_empty
  end

  it 'rejects a stale native Janus incoming event without replacing the active browser lease' do
    _sipuni_profile, binotel_profile, _asterisk_profile = create_native_janus_browser_profiles
    mark_sip_profile_registered!(binotel_profile)
    active_context = binotel_profile.reload.metadata.fetch('registration_context')

    post "/api/v1/accounts/#{account.id}/telephony/webphone/incoming",
         params: {
           inbox_id: binotel_profile.inbox_id,
           provider: 'binotel',
           call_ref: 'stale-janus-binotel-incoming',
           from: 'sip:+77470000000@sip53.binotel.com',
           session_key: "sip_profile:#{binotel_profile.id}",
           sip_profile_id: binotel_profile.id,
           internal_extension: binotel_profile.internal_extension
         }.merge(
           sip_presence_params(
             binotel_profile,
             registration_instance_id: 'stale-registration-instance',
             janus_session_id: 'stale-janus-session',
             janus_handle_id: 'stale-janus-handle'
           )
         ),
         headers: headers,
         as: :json

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body['code']).to eq('WEBPHONE_SIP_REGISTRATION_LEASE_CONFLICT')
    expect(account.telephony_call_sessions.where('external_call_ref LIKE ?', '%stale-janus-binotel-incoming%')).to be_empty
    expect(binotel_profile.reload.metadata.fetch('registration_context')).to eq(active_context)
  end

  it 'rejects native Janus incoming events missing any required registration identifier' do
    _sipuni_profile, binotel_profile, _asterisk_profile = create_native_janus_browser_profiles

    %i[
      sip_profile_id
      registration_config_version
      registration_instance_id
      janus_session_id
      janus_handle_id
    ].each do |missing_key|
      call_ref = "incomplete-janus-binotel-incoming-#{missing_key}"
      params = {
        inbox_id: binotel_profile.inbox_id,
        provider: 'binotel',
        call_ref: call_ref,
        from: 'sip:+774****0000@sip53.binotel.com',
        session_key: "sip_profile:#{binotel_profile.id}",
        sip_profile_id: binotel_profile.id,
        internal_extension: binotel_profile.internal_extension
      }.merge(sip_presence_params(binotel_profile)).except(missing_key)

      post "/api/v1/accounts/#{account.id}/telephony/webphone/incoming",
           params: params,
           headers: headers,
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['code']).to eq('WEBPHONE_SIP_REGISTRATION_CONTEXT_INCOMPLETE')
      expect(account.telephony_call_sessions.find_by(external_call_ref: call_ref)).to be_nil
    end
  end

  it 'creates a Sipuni operator call session from native Janus SIP incoming without requiring the webhook' do
    sipuni_profile, _binotel_profile, _asterisk_profile = create_native_janus_browser_profiles
    incoming_path = "/api/v1/accounts/#{account.id}/telephony/webphone/incoming"
    raw_call_ref = 'raw-sipuni-native-no-webhook@91.215.136.2:8217'
    expected_call_ref = "sipuni:janus:#{sipuni_profile.id}:#{raw_call_ref}"

    with_modified_env(
      SIPUNI_WEBHOOK_TOKEN: nil,
      TELEPHONY_SIPUNI_WEBHOOK_TOKEN: nil
    ) do
      post incoming_path,
           params: {
             inbox_id: sipuni_profile.inbox_id,
             provider: 'sipuni',
             call_ref: raw_call_ref,
             from: 'sip:+15555550123@91.215.136.2:8217',
             session_key: "sip_profile:#{sipuni_profile.id}",
             sip_profile_id: sipuni_profile.id,
             internal_extension: sipuni_profile.internal_extension
           }.merge(sip_presence_params(sipuni_profile)),
           headers: headers,
           as: :json
    end

    expect(response).to have_http_status(:ok)
    payload = response.parsed_body.fetch('payload')
    call_session = account.telephony_call_sessions.find_by!(external_call_ref: expected_call_ref)
    route_metadata = call_session.metadata.fetch('metadata')

    expect(payload).to include(
      'call_sid' => expected_call_ref,
      'callSid' => expected_call_ref,
      'provider' => 'sipuni',
      'status' => 'ringing',
      'direction' => 'inbound',
      'inbox_id' => sipuni_profile.inbox_id,
      'sip_profile_id' => sipuni_profile.id,
      'logical_call_key' => route_metadata.fetch('logical_call_key'),
      'logicalCallKey' => route_metadata.fetch('logical_call_key'),
      'browser_join_supported' => true,
      'route_action' => 'operator'
    )
    expect(account.telephony_call_sessions.where(provider: 'sipuni').count).to eq(1)
    expect(route_metadata).to include(
      'source' => 'browser_janus_sip',
      'target_sip_profile_id' => sipuni_profile.id,
      'target_user_id' => administrator.id,
      'operator_candidate_sip_profile_ids' => include(sipuni_profile.id),
      'operator_candidate_user_ids' => include(administrator.id)
    )
  end

  it 'returns one canonical logical call for parallel Sipuni Janus operator branches' do
    sipuni_profile, _binotel_profile, _asterisk_profile = create_native_janus_browser_profiles
    second_operator = create(:user, account: account, role: :agent)
    create(:inbox_member, inbox: sipuni_profile.inbox, user: second_operator)
    second_profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: sipuni_profile.inbox,
      user: second_operator,
      provider_connection: sipuni_profile.provider_connection,
      internal_extension: '506',
      sip_username: '015856100022',
      sip_password: 'second-sipuni-secret',
      agent_ref: 'local-profile-sipuni-506',
      agent_aor: 'sip:015856100022@ats01.kz.sipuni.com',
      availability_mode: 'browser_webphone',
      status: 'active'
    )
    mark_sip_profile_registered!(sipuni_profile)
    mark_sip_profile_registered!(second_profile)
    incoming_path = "/api/v1/accounts/#{account.id}/telephony/webphone/incoming"
    caller = 'sip:+77072817060@91.215.136.2:8217'
    responses = []

    travel_to Time.zone.parse('2026-07-17 11:49:03 UTC') do
      [
        [sipuni_profile, headers, 'root-branch@91.215.136.2:8217'],
        [second_profile, second_operator.create_new_auth_token, 'parallel-branch@91.215.136.2:8217']
      ].each do |profile, auth_headers, raw_call_ref|
        post incoming_path,
             params: {
               inbox_id: profile.inbox_id,
               provider: 'sipuni',
               call_ref: raw_call_ref,
               from: caller,
               session_key: "sip_profile:#{profile.id}",
               sip_profile_id: profile.id,
               internal_extension: profile.internal_extension
             }.merge(sip_presence_params(profile)),
             headers: auth_headers,
             as: :json

        expect(response).to have_http_status(:ok)
        responses << response.parsed_body.fetch('payload')
      end
    end

    sessions = account.telephony_call_sessions.where(provider: 'sipuni').order(:id).last(2)
    root = sessions.first
    expect(sessions.map(&:logical_call_key).uniq).to eq([root.logical_call_key])
    expect(sessions.map(&:logical_call_group_ref).uniq).to eq([root.external_call_ref])
    expect(responses.pluck('logical_call_key').uniq).to eq([root.logical_call_key])
    expect(responses.pluck('call_group_key').uniq).to eq([root.logical_call_key])
  end

  it 'attaches a pending native Janus SIP incoming call to AI voice without creating an operator route' do
    sipuni_profile, _binotel_profile, _asterisk_profile = create_native_janus_browser_profiles
    voice_agent_profile = create(
      :telephony_sip_profile,
      :voice_agent,
      account: account,
      inbox: sipuni_profile.inbox,
      provider_connection: sipuni_profile.provider_connection,
      internal_extension: '9098',
      sip_username: 'ai-agent-9098',
      availability_mode: 'browser_webphone',
      status: 'active'
    )
    incoming_path = "/api/v1/accounts/#{account.id}/telephony/webphone/incoming"
    raw_call_ref = 'raw-sipuni-ai-pending@91.215.136.2:8217'
    expected_call_ref = "sipuni:janus:#{voice_agent_profile.id}:#{raw_call_ref}"
    binding = Telephony::NumberBinding.sync_from_voice_channel!(sipuni_profile.inbox.channel)
    assistant = create(:captain_assistant, account: account)
    binding.routing_policy.update!(
      mode: 'operator',
      ai_enabled: true,
      ai_deployment_mode: 'onelink_managed',
      onelink_ai_app_ref: 'onelink-managed-voice-agent',
      captain_assistant: assistant
    )
    contact = create(:contact, account: account, phone_number: '+77475318623')
    contact_inbox = create(:contact_inbox, contact: contact, inbox: sipuni_profile.inbox, source_id: '+77475318623')
    conversation = create(
      :conversation,
      account: account,
      inbox: sipuni_profile.inbox,
      contact: contact,
      contact_inbox: contact_inbox,
      status: 'pending'
    )

    with_modified_env(
      ONELINK_AI_VOICE_BASE_URL: 'http://voice.internal:8083',
      ONELINK_AI_VOICE_INTERNAL_TOKEN: 'voice-secret'
    ) do
      runtime_stub = stub_request(:post, 'http://voice.internal:8083/internal/janus-sip/calls')
                     .with(headers: { 'Authorization' => 'Bearer voice-secret', 'Content-Type' => 'application/json' }) do |request|
                       body = JSON.parse(request.body)
                       expect(body).to include(
                         'call_ref' => expected_call_ref,
                         'bridge_call_ref' => expected_call_ref,
                         'account_id' => account.id.to_s,
                         'inbox_id' => sipuni_profile.inbox_id.to_s,
                         'conversation_id' => conversation.id.to_s,
                         'provider' => 'sipuni',
                         'transport' => 'janus_sip',
                         'sip_profile_id' => voice_agent_profile.id.to_s
                       )
                       expect(body['sip_profile']).to include(
                         'id' => voice_agent_profile.id,
                         'profile_kind' => 'voice_agent',
                         'voice_agent' => true,
                         'internal_extension' => '9098',
                         'sip_username' => 'ai-agent-9098'
                       )
                       expect(body.to_json).not_to include('voice-agent-secret')
                       expect(body['routing']).to include(
                         'action' => 'ai',
                         'reason' => 'pending_conversation_ai_route',
                         'conversation_status' => 'pending',
                         'captain_assistant_id' => assistant.id
                       )
                       expect(body.dig('routing', 'ai_context')).to include(
                         'call_ref' => expected_call_ref,
                         'account_id' => account.id,
                         'conversation_id' => conversation.id,
                         'number_ref' => binding.number_ref
                       )
                       expect(body.dig('routing', 'ai_context', 'tools').pluck('name')).to include('faq_lookup')
                       expect(body['ai_context']).to eq(body.dig('routing', 'ai_context'))
                       expect(body['janus']).to include(
                         'session_id' => 'janus-session-1',
                         'handle_id' => 'janus-handle-1',
                         'unique_id' => 'janus-unique-1',
                         'master_id' => 'janus-master-1'
                       )
                     end
                     .to_return(
                       status: 202,
                       body: { status: 'accepted', mode: 'accepted', call_ref: expected_call_ref, transport: 'janus_sip' }.to_json,
                       headers: { 'Content-Type' => 'application/json' }
                     )

      post incoming_path,
           params: {
             inbox_id: sipuni_profile.inbox_id,
             provider: 'sipuni',
             call_ref: raw_call_ref,
             from: 'sip:+77475318623@91.215.136.2:8217',
             session_key: "sip_profile:#{voice_agent_profile.id}",
             sip_profile_id: voice_agent_profile.id,
             janus_session_id: 'janus-session-1',
             janus_handle_id: 'janus-handle-1',
             janus_unique_id: 'janus-unique-1',
             janus_master_id: 'janus-master-1',
             internal_extension: voice_agent_profile.internal_extension
           }.merge(
             sip_presence_params(
               voice_agent_profile,
               janus_session_id: 'janus-session-1',
               janus_handle_id: 'janus-handle-1'
             )
           ),
           headers: headers,
           as: :json

      expect(runtime_stub).to have_been_requested
    end

    expect(response).to have_http_status(:ok)
    payload = response.parsed_body.fetch('payload')
    call_session = account.telephony_call_sessions.find_by!(external_call_ref: expected_call_ref)
    expect(payload).to include(
      'call_sid' => expected_call_ref,
      'provider' => 'sipuni',
      'route_action' => 'ai'
    )
    expect(payload['sip_profile_id']).to eq(voice_agent_profile.id)
    expect(payload['ai_voice']).to include(
      'state' => 'attached',
      'transport' => 'janus_sip',
      'provider' => 'sipuni'
    )
    expect(call_session).to have_attributes(
      conversation_id: conversation.id,
      contact_id: contact.id,
      status: 'ringing',
      direction: 'inbound'
    )
    expect(call_session.metadata.dig('metadata', 'route_action')).to eq('ai')
    expect(call_session.metadata.dig('metadata', 'voice_agent')).to be(true)
    expect(call_session.metadata.dig('metadata', 'voice_agent_sip_profile_id')).to eq(voice_agent_profile.id)
    expect(call_session.metadata.dig('metadata', 'janus_unique_id')).to eq('janus-unique-1')
    expect(call_session.metadata.dig('ai_voice', 'state')).to eq('attached')
  end

  it 'rejects a native Janus SIP AI route when the explicit SIP profile is not a voice agent' do
    sipuni_profile, _binotel_profile, _asterisk_profile = create_native_janus_browser_profiles
    incoming_path = "/api/v1/accounts/#{account.id}/telephony/webphone/incoming"
    binding = Telephony::NumberBinding.sync_from_voice_channel!(sipuni_profile.inbox.channel)
    assistant = create(:captain_assistant, account: account)
    binding.routing_policy.update!(
      mode: 'operator',
      ai_enabled: true,
      ai_deployment_mode: 'onelink_managed',
      onelink_ai_app_ref: 'onelink-managed-voice-agent',
      captain_assistant: assistant
    )
    create(
      :telephony_sip_profile,
      :voice_agent,
      account: account,
      inbox: sipuni_profile.inbox,
      provider_connection: sipuni_profile.provider_connection,
      internal_extension: '9099',
      sip_username: 'ai-agent-9099',
      availability_mode: 'browser_webphone',
      status: 'active'
    )
    contact = create(:contact, account: account, phone_number: '+77475318624')
    contact_inbox = create(:contact_inbox, contact: contact, inbox: sipuni_profile.inbox, source_id: '+77475318624')
    create(
      :conversation,
      account: account,
      inbox: sipuni_profile.inbox,
      contact: contact,
      contact_inbox: contact_inbox,
      status: 'pending'
    )

    with_modified_env(
      ONELINK_AI_VOICE_BASE_URL: 'http://voice.internal:8083',
      ONELINK_AI_VOICE_INTERNAL_TOKEN: 'voice-secret'
    ) do
      runtime_stub = stub_request(:post, 'http://voice.internal:8083/internal/janus-sip/calls')

      post incoming_path,
           params: {
             inbox_id: sipuni_profile.inbox_id,
             provider: 'sipuni',
             call_ref: 'raw-sipuni-ai-no-profile@91.215.136.2:8217',
             from: 'sip:+77475318624@91.215.136.2:8217',
             session_key: "sip_profile:#{sipuni_profile.id}",
             sip_profile_id: sipuni_profile.id,
             janus_session_id: 'janus-session-2',
             janus_handle_id: 'janus-handle-2',
             janus_unique_id: 'janus-unique-2',
             janus_master_id: 'janus-master-2',
             internal_extension: sipuni_profile.internal_extension
           }.merge(sip_presence_params(sipuni_profile)),
           headers: headers,
           as: :json

      expect(runtime_stub).not_to have_been_requested
    end

    expect(response).to have_http_status(:ok)
    payload = response.parsed_body.fetch('payload')
    call_session = account.telephony_call_sessions.find_by!(
      external_call_ref: "sipuni:janus:#{sipuni_profile.id}:raw-sipuni-ai-no-profile@91.215.136.2:8217"
    )
    expect(payload).to include(
      'route_action' => 'reject',
      'browser_join_supported' => true
    )
    expect(call_session.metadata.dig('metadata', 'route_reason')).to eq('voice_agent_sip_profile_missing')
    expect(call_session.metadata['ai_voice']).to be_blank
  end

  it 'reuses a recent Sipuni webhook provider call when native Janus incoming arrives after the webhook' do
    sipuni_profile, _binotel_profile, _asterisk_profile = create_native_janus_browser_profiles
    incoming_path = "/api/v1/accounts/#{account.id}/telephony/webphone/incoming"
    binding = Telephony::NumberBinding.sync_from_voice_channel!(sipuni_profile.inbox.channel)
    provider_call_ref = 'sipuni:1782935393.293686'
    existing_call_session = create(
      :telephony_call_session,
      account: account,
      inbox: sipuni_profile.inbox,
      conversation: create(:conversation, account: account, inbox: sipuni_profile.inbox),
      number_binding: binding,
      provider: 'sipuni',
      provider_call_sid: '1782935393.293686',
      external_call_ref: provider_call_ref,
      status: 'ringing',
      direction: 'inbound',
      from_number: '+77475318623',
      to_number: binding.phone_number,
      started_at: 10.seconds.ago,
      metadata: {
        'metadata' => {
          'source' => 'sipuni_http_api',
          'operator_internal_extension' => sipuni_profile.internal_extension
        }
      }
    )

    post incoming_path,
         params: {
           inbox_id: sipuni_profile.inbox_id,
           provider: 'sipuni',
           call_ref: 'raw-sipuni-call-id@91.215.136.2:8217',
           from: 'sip:+77475318623@91.215.136.2:8217',
           session_key: "sip_profile:#{sipuni_profile.id}",
           sip_profile_id: sipuni_profile.id,
           internal_extension: sipuni_profile.internal_extension
         }.merge(sip_presence_params(sipuni_profile)),
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    payload = response.parsed_body.fetch('payload')
    expect(payload).to include(
      'call_sid' => provider_call_ref,
      'callSid' => provider_call_ref,
      'provider' => 'sipuni',
      'status' => 'ringing',
      'inbox_id' => sipuni_profile.inbox_id
    )
    expect(account.telephony_call_sessions.where(provider: 'sipuni').count).to eq(1)
    expect(account.telephony_call_sessions.where("external_call_ref LIKE 'sipuni:janus:%'")).to be_empty
    expect(existing_call_session.reload.metadata.dig('metadata', 'janus_call_ref')).to eq('raw-sipuni-call-id@91.215.136.2:8217')
    expect(existing_call_session.metadata.dig('metadata', 'target_sip_profile_id')).to eq(sipuni_profile.id)
  end

  it 'returns an unsupported payload for provider-managed Sipuni extensions' do
    sipuni_channel = create(
      :channel_voice,
      :sipuni,
      account: account,
      phone_number: '+15550129999',
      provider_config: { provider_kind: 'sipuni', number_ref: 'sipuni-number-ref' }
    )
    sipuni_inbox = sipuni_channel.inbox
    create(:inbox_member, inbox: sipuni_inbox, user: administrator)
    create(
      :telephony_sip_profile,
      account: account,
      inbox: sipuni_inbox,
      user: administrator,
      internal_extension: '501',
      availability_mode: 'external_extension',
      status: 'active',
      agent_aor: 'sip:501@ats01.kz.sipuni.com'
    )

    post path,
         params: { client_instance_id: 'test-tab', inbox_id: sipuni_inbox.id },
         headers: headers,
         as: :json

    payload = response.parsed_body.fetch('payload')
    expect(response).to have_http_status(:ok)
    expect(payload['reason']).to eq('provider_managed_external_extension')
    expect(payload['browser_join_supported']).to be(false)
    expect(payload['calling_supported']).to be(false)
    expect(payload['registered_for_routing']).to be(true)
  end

  it 'returns an unsupported payload for provider-managed Binotel extensions' do
    binotel_channel = create(
      :channel_voice,
      :sipuni,
      account: account,
      phone_number: '+15550001755',
      provider_config: { provider_kind: 'binotel', number_ref: 'binotel-number-ref' }
    )
    binotel_inbox = binotel_channel.inbox
    create(:inbox_member, inbox: binotel_inbox, user: administrator)
    create(
      :telephony_sip_profile,
      account: account,
      inbox: binotel_inbox,
      user: administrator,
      internal_extension: '207',
      availability_mode: 'external_extension',
      status: 'active',
      agent_aor: 'sip:207@sip53.binotel.example'
    )

    post path,
         params: { client_instance_id: 'test-tab', inbox_id: binotel_inbox.id },
         headers: headers,
         as: :json

    payload = response.parsed_body.fetch('payload')
    expect(response).to have_http_status(:ok)
    expect(payload['reason']).to eq('provider_managed_external_extension')
    expect(payload['browser_join_supported']).to be(false)
    expect(payload['calling_supported']).to be(false)
    expect(payload['registered_for_routing']).to be(true)
  end

  it 'uses the latest browser SIP profile for no-inbox auto webphone bootstrap' do
    older_voice_channel = create(
      :channel_voice,
      :sipuni,
      account: account,
      phone_number: "+1556#{SecureRandom.random_number(10**8).to_s.rjust(8, '0')}"
    )
    create(
      :telephony_sip_profile,
      account: account,
      inbox: older_voice_channel.inbox,
      user: administrator,
      internal_extension: '9098',
      agent_ref: 'local-profile-9098',
      agent_aor: 'sip:9098@operator.cloud.vconsult.kz',
      availability_mode: 'browser_webphone',
      sip_password: 'older-profile-password'
    )
    latest_profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      internal_extension: '505',
      agent_ref: 'local-profile-505',
      agent_aor: 'sip:505@operator.cloud.vconsult.kz',
      availability_mode: 'browser_webphone',
      sip_password: 'latest-profile-password'
    )

    with_modified_env(
      TELEPHONY_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-sipuni'
    ) do
      post path, params: { client_instance_id: 'test-tab' }, headers: headers, as: :json
    end

    payload = response.parsed_body.fetch('payload')
    expect(payload['provider']).to eq('sipuni')
    expect(payload['sip_profile_id']).to eq(latest_profile.id)
    expect(payload['agent_ref']).to eq('local-profile-505')
    expect(payload['sip']).to include(
      'username' => latest_profile.sip_username,
      'password' => 'latest-profile-password',
      'internal_extension' => '505'
    )
    expect(payload['browser_join_supported']).to be(true)
    expect(payload['calling_supported']).to be(true)
  end

  it 'does not fall back to a hidden account binding for a managed inbox without a SIP profile' do
    create(
      :telephony_agent_binding,
      account: account,
      user: administrator,
      provider: 'sipuni',
      agent_ref: 'legacy-agent-1001',
      agent_aor: 'sip:1001@operator.cloud.vconsult.kz'
    )
    voice_inbox.telephony_number_binding.update!(
      managed_by: Telephony::NumberBinding::MANAGED_BY_ONELINK,
      ownership_status: 'local'
    )

    post path,
         params: { client_instance_id: 'test-tab', inbox_id: voice_inbox.id },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload']).to include(
      'provider' => 'sipuni',
      'calling_supported' => false,
      'registered' => false,
      'registered_for_routing' => false,
      'reason' => 'agent_binding_missing'
    )
  end

  it 'does not record browser registration presence on a legacy agent binding without a SIP profile' do
    agent_binding = create(:telephony_agent_binding, account: account, user: administrator, provider: 'sipuni')

    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: true },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(agent_binding.reload.registered_for_routing?).to be(false)
    expect(agent_binding.metadata).not_to include('last_presence_source')
    expect(response.parsed_body['payload']).to include(
      'provider' => nil,
      'calling_supported' => false,
      'registered_for_routing' => false,
      'reason' => 'agent_binding_missing'
    )
  end

  it 'does not write browser presence to a disabled legacy binding without an inbox' do
    disabled_binding = create(
      :telephony_agent_binding,
      account: account,
      user: administrator,
      provider: 'sipuni',
      enabled: false,
      metadata: {
        'disabled_reason' => 'managed_voice_inboxes_do_not_use_legacy_bindings',
        'registration_state' => 'offline'
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: true },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(disabled_binding.reload.metadata).to include(
      'disabled_reason' => 'managed_voice_inboxes_do_not_use_legacy_bindings',
      'registration_state' => 'offline'
    )
    expect(response.parsed_body['payload']).to include(
      'calling_supported' => false,
      'registered_for_routing' => false,
      'reason' => 'agent_binding_missing'
    )
  end

  it 'records browser registration presence on the current inbox SIP profile' do
    legacy_binding = create(
      :telephony_agent_binding,
      account: account,
      user: administrator,
      provider: 'sipuni',
      agent_ref: 'legacy-agent-1001',
      agent_aor: 'sip:1001@operator.cloud.vconsult.kz'
    )
    sip_profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      internal_extension: '504',
      agent_ref: 'local-profile-504',
      agent_aor: 'sip:504@operator.cloud.vconsult.kz',
      availability_mode: 'browser_webphone'
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: true, inbox_id: voice_inbox.id }.merge(sip_presence_params(sip_profile)),
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(sip_profile.reload.registered_for_routing?).to be(true)
    expect(legacy_binding.reload.metadata).not_to include('last_presence_source')
    expect(response.parsed_body.dig('payload', 'id')).to eq(sip_profile.id)
    expect(response.parsed_body.dig('payload', 'registered_for_routing')).to be(true)
    expect(response.parsed_body.dig('payload', 'presence_update_accepted')).to be(true)
    expect(response.parsed_body.dig('payload', 'calling_supported')).to be(true)
  end

  it 'rejects an online browser presence without a complete Janus registration instance' do
    sip_profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      internal_extension: '504',
      agent_ref: 'local-profile-504',
      agent_aor: 'sip:504@operator.cloud.vconsult.kz',
      availability_mode: 'browser_webphone'
    )
    incomplete_context = sip_presence_params(sip_profile).except(:janus_handle_id)

    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: true, inbox_id: voice_inbox.id }.merge(incomplete_context),
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(sip_profile.reload.registered_for_routing?).to be(false)
    expect(response.parsed_body['payload']).to include(
      'registered_for_routing' => false,
      'presence_update_accepted' => false,
      'reason' => 'sip_profile_registration_context_incomplete'
    )
  end

  it 'rejects a second fresh browser lease for the same SIP profile' do
    sip_profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      internal_extension: '504',
      agent_ref: 'local-profile-504',
      agent_aor: 'sip:504@operator.cloud.vconsult.kz',
      availability_mode: 'browser_webphone'
    )
    current_context = sip_presence_params(sip_profile)
    competing_context = current_context.merge(
      registration_instance_id: 'competing-registration',
      janus_session_id: 'competing-session',
      janus_handle_id: 'competing-handle'
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: true, inbox_id: voice_inbox.id }.merge(current_context),
         headers: headers,
         as: :json
    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: true, inbox_id: voice_inbox.id }.merge(competing_context),
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload']).to include(
      'registered_for_routing' => true,
      'presence_update_accepted' => false,
      'reason' => 'sip_profile_registration_lease_owned_by_another_tab'
    )
    expect(sip_profile.reload.metadata.dig('registration_context', 'registration_instance_id')).to eq(
      current_context[:registration_instance_id]
    )
  end

  it 'rejects stale browser registration context after SIP profile changes' do
    sip_profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      internal_extension: '504',
      sip_username: 'old-login',
      sip_host: 'ats01.kz.sipuni.com',
      agent_ref: 'local-profile-504',
      agent_aor: 'sip:old-login@ats01.kz.sipuni.com',
      availability_mode: 'browser_webphone'
    )
    stale_context = sip_presence_params(sip_profile)

    sip_profile.update!(
      sip_username: 'new-login',
      agent_aor: 'sip:new-login@ats01.kz.sipuni.com'
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: true, inbox_id: voice_inbox.id }.merge(stale_context),
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(sip_profile.reload.registered_for_routing?).to be(false)
    expect(response.parsed_body['payload']).to include(
      'registered_for_routing' => false,
      'reason' => 'sip_profile_registration_context_mismatch'
    )
  end

  it 'ignores an offline event from a replaced Janus registration instance' do
    sip_profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      internal_extension: '504',
      sip_username: 'current-login',
      sip_host: 'ats01.kz.sipuni.com',
      agent_ref: 'local-profile-504',
      agent_aor: 'sip:current-login@ats01.kz.sipuni.com',
      availability_mode: 'browser_webphone'
    )
    current_context = sip_presence_params(sip_profile)

    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: true, inbox_id: voice_inbox.id }.merge(current_context),
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(sip_profile.reload.registered_for_routing?).to be(true)

    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: false, inbox_id: voice_inbox.id }.merge(
           current_context.merge(registration_instance_id: 'stale-registration')
         ),
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(sip_profile.reload.registered_for_routing?).to be(true)
    expect(response.parsed_body['payload']).to include(
      'registered_for_routing' => true,
      'presence_update_accepted' => false,
      'reason' => 'sip_profile_registration_lease_owned_by_another_tab'
    )
  end

  it 'ignores a delayed online heartbeat after a newer unload event' do
    sip_profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      internal_extension: '514',
      availability_mode: 'browser_webphone'
    )
    context = sip_presence_params(sip_profile)

    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: true, presence_sequence: 1 }.merge(context),
         headers: headers,
         as: :json
    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: false, presence_sequence: 3 }.merge(context),
         headers: headers,
         as: :json
    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: true, presence_sequence: 2 }.merge(context),
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload']).to include(
      'registered_for_routing' => false,
      'presence_update_accepted' => false,
      'reason' => 'sip_profile_registration_context_stale'
    )
    expect(sip_profile.reload.registered_for_routing?).to be(false)
  end

  it 'records no-inbox browser registration presence on the only browser SIP profile' do
    sip_profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      internal_extension: '505',
      agent_ref: 'local-profile-505',
      agent_aor: 'sip:505@operator.cloud.vconsult.kz',
      availability_mode: 'browser_webphone'
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: true }.merge(sip_presence_params(sip_profile)),
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(sip_profile.reload.registered_for_routing?).to be(true)
    expect(response.parsed_body.dig('payload', 'id')).to eq(sip_profile.id)
    expect(response.parsed_body.dig('payload', 'registered_for_routing')).to be(true)
    expect(response.parsed_body.dig('payload', 'calling_supported')).to be(true)
  end

  it 'does not write no-inbox browser presence to an arbitrary SIP profile when multiple profiles exist' do
    first_profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      internal_extension: '506',
      agent_ref: 'local-profile-506',
      agent_aor: 'sip:506@operator.cloud.vconsult.kz',
      availability_mode: 'browser_webphone',
      metadata: {
        'registration_state' => 'registered',
        'presence' => 'online',
        'registered' => true,
        'last_presence_source' => 'browser_webphone',
        'last_presence_event_at' => Time.current.iso8601
      }
    )
    mark_sip_profile_registered!(first_profile)
    second_voice_inbox = create(:inbox, account: account)
    second_profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: second_voice_inbox,
      user: administrator,
      internal_extension: '507',
      agent_ref: 'local-profile-507',
      agent_aor: 'sip:507@operator.cloud.vconsult.kz',
      availability_mode: 'browser_webphone'
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: false },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(first_profile.reload.metadata).to include(
      'registration_state' => 'registered',
      'presence' => 'online',
      'registered' => true
    )
    expect(second_profile.reload.metadata).to include(
      'last_presence_source' => 'profile_config',
      'registered' => false
    )
    expect(response.parsed_body['payload']).to include(
      'calling_supported' => false,
      'registered_for_routing' => false,
      'reason' => 'ambiguous_sip_profile_presence'
    )
  end

  it 'does not write browser presence to a hidden account binding for a managed inbox without a SIP profile' do
    legacy_binding = create(
      :telephony_agent_binding,
      account: account,
      user: administrator,
      provider: 'sipuni',
      agent_ref: 'legacy-agent-1001',
      agent_aor: 'sip:1001@operator.cloud.vconsult.kz'
    )
    voice_inbox.telephony_number_binding.update!(
      managed_by: Telephony::NumberBinding::MANAGED_BY_ONELINK,
      ownership_status: 'local'
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: true, inbox_id: voice_inbox.id },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(legacy_binding.reload.metadata).not_to include('last_presence_source')
    expect(legacy_binding.registered_for_routing?).to be(false)
    expect(response.parsed_body['payload']).to include(
      'provider' => 'sipuni',
      'calling_supported' => false,
      'registered' => false,
      'registered_for_routing' => false,
      'reason' => 'agent_binding_missing'
    )
  end

  it 'treats browser presence without an operator binding as a quiet unsupported state' do
    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: { registered: false },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload']).to include(
      'provider' => nil,
      'calling_supported' => false,
      'registered' => false,
      'registered_for_routing' => false,
      'reason' => 'agent_binding_missing'
    )
  end

  it 'claims an incoming operator pool call for the current registered candidate' do
    agent_binding = create(:telephony_agent_binding, :registered, account: account, user: administrator, provider: 'sipuni')
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'operator-pool-claim-1',
      status: 'ringing',
      metadata: {
        'metadata' => {
          'operator_candidate_user_ids' => [administrator.id],
          'operator_candidate_agent_refs' => [agent_binding.agent_ref]
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/claim",
         params: { call_ref: call_session.external_call_ref },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'claimed')).to be(true)
    expect(call_session.reload).to have_attributes(
      agent_binding_id: agent_binding.id,
      answered_by: "user:#{administrator.id}",
      status: 'connecting'
    )
    expect(call_session.metadata.dig('operator_claim', 'user_id')).to eq(administrator.id)
  end

  it 'records an outbound browser SIP answer idempotently for the initiating operator' do
    answered_at = 5.seconds.ago.change(usec: 0)
    call_session = create(
      :telephony_call_session,
      account: account,
      provider: 'sipuni',
      external_call_ref: 'sipuni:local:browser-answered-1',
      status: 'created',
      direction: 'outbound',
      started_at: answered_at - 10.seconds,
      metadata: {
        'telephony_call_ref' => 'sipuni:local:browser-answered-1',
        'metadata' => {
          'source' => 'onelink_browser_janus_sip',
          'route_action' => 'operator',
          'chatwoot_user_id' => administrator.id,
          'operator_candidate_user_ids' => [administrator.id]
        }
      }
    )

    2.times do
      post "/api/v1/accounts/#{account.id}/telephony/webphone/answered",
           params: { call_ref: call_session.external_call_ref, answered_at: answered_at.iso8601(3) },
           headers: headers,
           as: :json
    end

    aggregate_failures do
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig('payload', 'answered')).to be(true)
      expect(call_session.reload).to have_attributes(
        status: 'in_progress',
        answered_at: answered_at,
        answered_by: "user:#{administrator.id}"
      )
      expect(call_session.events.where(event_type: 'callee_answered').count).to eq(1)
    end
  end

  it 'records an inbound Janus answer for the operator who claimed the call' do
    answered_at = 5.seconds.ago.change(usec: 0)
    agent_binding = create(
      :telephony_agent_binding,
      :registered,
      account: account,
      user: administrator,
      provider: 'sipuni'
    )
    call_session = create(
      :telephony_call_session,
      account: account,
      provider: 'sipuni',
      external_call_ref: 'sipuni:janus:51:browser-inbound-answered-1',
      status: 'connecting',
      direction: 'inbound',
      started_at: answered_at - 10.seconds,
      agent_binding: agent_binding,
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_user_ids' => [administrator.id]
        },
        'operator_claim' => {
          'user_id' => administrator.id,
          'agent_binding_id' => agent_binding.id
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/answered",
         params: { call_ref: call_session.external_call_ref, answered_at: answered_at.iso8601(3) },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(call_session.reload).to have_attributes(
      status: 'in_progress',
      answered_at: answered_at,
      answered_by: "user:#{administrator.id}"
    )
    expect(call_session.events.where(event_type: 'operator_answered').count).to eq(1)
  end

  it 'repairs the answer state when the browser report arrives after call completion' do
    answered_at = 8.seconds.ago.change(usec: 0)
    call_session = create(
      :telephony_call_session,
      account: account,
      provider: 'sipuni',
      external_call_ref: 'sipuni:local:browser-answered-late-1',
      status: 'completed',
      direction: 'outbound',
      started_at: answered_at - 5.seconds,
      ended_at: answered_at + 5.seconds,
      metadata: {
        'metadata' => {
          'source' => 'onelink_browser_janus_sip',
          'route_action' => 'operator',
          'chatwoot_user_id' => administrator.id
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/answered",
         params: { call_ref: call_session.external_call_ref, answered_at: answered_at.iso8601(3) },
         headers: headers,
         as: :json

    aggregate_failures do
      expect(response).to have_http_status(:ok)
      expect(call_session.reload).to have_attributes(
        status: 'completed',
        answered_at: answered_at,
        answered_by: "user:#{administrator.id}",
        duration_seconds: 5
      )
      expect(call_session.events.where(event_type: 'callee_answered').count).to eq(1)
    end
  end

  it 'rejects the second operator when an incoming call was already claimed' do
    winner = create(:telephony_agent_binding, :registered, account: account, user: administrator, provider: 'sipuni')
    loser_user = create(:user, account: account, role: :agent)
    loser_headers = loser_user.create_new_auth_token
    loser = create(:telephony_agent_binding, :registered, account: account, user: loser_user, provider: 'sipuni')
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'operator-pool-claim-2',
      status: 'ringing',
      metadata: {
        'metadata' => {
          'operator_candidate_user_ids' => [administrator.id, loser_user.id],
          'operator_candidate_agent_refs' => [winner.agent_ref, loser.agent_ref]
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/claim",
         params: { call_ref: call_session.external_call_ref },
         headers: headers,
         as: :json
    expect(response).to have_http_status(:ok)

    post "/api/v1/accounts/#{account.id}/telephony/webphone/claim",
         params: { call_ref: call_session.external_call_ref },
         headers: loser_headers,
         as: :json

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body['code']).to eq('CALL_ALREADY_CLAIMED')
    expect(response.parsed_body.dig('details', 'user_id')).to eq(administrator.id)
    expect(call_session.reload.agent_binding_id).to eq(winner.id)
  end

  it 'rejects claim attempts from registered operators outside the route candidate pool' do
    agent_binding = create(:telephony_agent_binding, :registered, account: account, user: administrator, provider: 'sipuni')
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'operator-pool-claim-3',
      status: 'ringing',
      metadata: {
        'metadata' => {
          'operator_candidate_user_ids' => [administrator.id + 10_000],
          'operator_candidate_agent_refs' => [agent_binding.agent_ref]
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/claim",
         params: { call_ref: call_session.external_call_ref },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body['code']).to eq('OPERATOR_NOT_CANDIDATE')
    expect(call_session.reload.agent_binding_id).to be_nil
  end

  it 'returns structured claim details when the current operator browser is not registered' do
    agent_binding = create(
      :telephony_agent_binding,
      account: account,
      user: administrator,
      provider: 'sipuni',
      metadata: {
        registration_state: 'offline',
        registered: false,
        last_presence_event_at: Time.current.iso8601
      }
    )
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'operator-pool-claim-unregistered',
      status: 'ringing',
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_user_ids' => [administrator.id],
          'operator_candidate_agent_refs' => [agent_binding.agent_ref]
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/claim",
         params: { call_ref: call_session.external_call_ref },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body['code']).to eq('OPERATOR_NOT_CANDIDATE')
    expect(response.parsed_body['details']).to include(
      'reason' => 'operator_not_registered',
      'agent_binding_id' => agent_binding.id,
      'registered_for_routing' => false,
      'registration_state' => 'offline'
    )
    expect(call_session.reload.agent_binding_id).to be_nil
  end

  it 'marks an operator call rejected when the browser phone cannot decline the SIP leg' do
    agent_binding = create(
      :telephony_agent_binding,
      :registered,
      account: account,
      user: administrator,
      provider: 'sipuni',
      agent_aor: 'sip:1001@operator.cloud.vconsult.kz'
    )
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'operator-browser-reject-1',
      status: 'ringing',
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_user_ids' => [administrator.id],
          'operator_candidate_agent_refs' => [agent_binding.agent_ref]
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: { call_ref: call_session.external_call_ref, reason: 'operator_declined' },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'status')).to eq('rejected')
    expect(call_session.reload).to have_attributes(
      status: 'rejected',
      ended_by: "user:#{administrator.id}",
      end_reason: 'operator_declined'
    )
    expect(call_session.ended_at).to be_present
  end

  it 'terminates a Sipuni internal gateway target route without explicit candidate arrays' do
    create(:inbox_member, inbox: voice_inbox, user: administrator)
    profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      internal_extension: '504',
      availability_mode: 'browser_webphone',
      status: 'active',
      agent_ref: 'profile-local-504',
      agent_aor: 'sip:504@operator.cloud.vconsult.kz',
      metadata: {
        registration_state: 'registered',
        presence: 'online',
        last_presence_event_at: Time.current.iso8601
      }
    )
    mark_sip_profile_registered!(profile)
    number_binding = Telephony::NumberBinding.find_by!(inbox_id: voice_inbox.id)
    call_session = create(
      :telephony_call_session,
      account: account,
      inbox: voice_inbox,
      conversation: create(:conversation, account: account, inbox: voice_inbox),
      number_binding: number_binding,
      external_call_ref: 'sipuni-target-reject-1',
      status: 'ringing',
      metadata: {
        'metadata' => {
          'source' => 'sipuni_internal_asterisk_gateway',
          'routeMode' => 'internal_asterisk_gateway',
          'target_extension' => '504',
          'onelink_user_id' => administrator.id,
          'telephony_sip_profile_id' => profile.id,
          'target_operator_agent_aor' => 'sip:504@operator.cloud.vconsult.kz'
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: { call_ref: call_session.external_call_ref, reason: 'operator_declined' },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(call_session.reload).to have_attributes(
      status: 'rejected',
      ended_by: "user:#{administrator.id}",
      end_reason: 'operator_declined'
    )
  end

  it 'hangs up a native Sipuni provider call through the Sipuni API when the operator releases it' do
    create(:inbox_member, inbox: voice_inbox, user: administrator)
    profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      internal_extension: '505',
      availability_mode: 'browser_webphone',
      status: 'active',
      agent_ref: 'sipuni-profile-505',
      agent_aor: 'sip:505@ats01.kz.sipuni.com',
      metadata: {
        registration_state: 'registered',
        presence: 'online',
        last_presence_event_at: Time.current.iso8601
      }
    )
    mark_sip_profile_registered!(profile)
    call_id = '1234567890.54321'
    call_session = create(
      :telephony_call_session,
      account: account,
      inbox: voice_inbox,
      conversation: create(:conversation, account: account, inbox: voice_inbox),
      number_binding: Telephony::NumberBinding.find_by!(inbox_id: voice_inbox.id),
      provider: 'sipuni',
      provider_call_sid: call_id,
      external_call_ref: "sipuni:#{call_id}",
      status: 'in_progress',
      direction: 'inbound',
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_sip_profile_ids' => [profile.id],
          'operator_candidate_user_ids' => [administrator.id],
          'operator_candidate_agent_refs' => [profile.agent_ref]
        },
        'operator_claim' => {
          'user_id' => administrator.id,
          'sip_profile_id' => profile.id
        }
      }
    )
    sipuni_user = '015856'
    sipuni_secret = 'sipuni-secret'
    expected_hash = Digest::MD5.hexdigest([call_id, sipuni_user, sipuni_secret].join('+'))

    with_modified_env(
      SIPUNI_INTEGRATION_USER: sipuni_user,
      SIPUNI_INTEGRATION_SECRET: sipuni_secret,
      SIPUNI_API_BASE_URL: 'https://sipuni.com'
    ) do
      hangup_request = stub_request(:post, 'https://sipuni.com/api/events/call/hangup')
                       .with(
                         body: hash_including(
                           'user' => sipuni_user,
                           'callId' => call_id,
                           'hash' => expected_hash
                         )
                       )
                       .to_return(status: 200, body: { success: true }.to_json, headers: { 'Content-Type' => 'application/json' })

      post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
           params: { call_ref: call_session.external_call_ref, status: 'completed', reason: 'operator_hangup' },
           headers: headers,
           as: :json

      expect(hangup_request).to have_been_requested
    end

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'status')).to eq('completed')
    expect(call_session.reload).to have_attributes(
      status: 'completed',
      ended_by: "user:#{administrator.id}",
      end_reason: 'operator_hangup'
    )
  end

  it 'releases a Janus-backed Sipuni browser call without calling the Sipuni hangup API' do
    create(:inbox_member, inbox: voice_inbox, user: administrator)
    provider_connection = create(:telephony_provider_connection, account: account, provider_kind: 'sipuni')
    profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      internal_extension: '507',
      availability_mode: 'browser_webphone',
      status: 'active',
      provider_connection: provider_connection,
      agent_ref: 'sipuni-profile-507',
      agent_aor: 'sip:507@ats01.kz.sipuni.com',
      metadata: {
        registration_state: 'registered',
        presence: 'online',
        last_presence_event_at: Time.current.iso8601
      }
    )
    mark_sip_profile_registered!(profile)
    call_session = create(
      :telephony_call_session,
      account: account,
      inbox: voice_inbox,
      conversation: create(:conversation, account: account, inbox: voice_inbox),
      number_binding: Telephony::NumberBinding.find_by!(inbox_id: voice_inbox.id),
      provider: 'sipuni',
      provider_call_sid: nil,
      external_call_ref: 'sipuni:janus:48:test-ref',
      status: 'ringing',
      direction: 'inbound',
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_sip_profile_ids' => [profile.id],
          'operator_candidate_user_ids' => [administrator.id],
          'operator_candidate_agent_refs' => [profile.agent_ref]
        }
      }
    )

    with_modified_env(
      SIPUNI_INTEGRATION_USER: '015856',
      SIPUNI_INTEGRATION_SECRET: 'sipuni-secret',
      SIPUNI_API_BASE_URL: 'https://sipuni.com'
    ) do
      post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
           params: { call_ref: call_session.external_call_ref, status: 'rejected', reason: 'operator_declined' },
           headers: headers,
           as: :json

      expect(WebMock).not_to have_requested(:post, 'https://sipuni.com/api/events/call/hangup')
    end

    expect(response).to have_http_status(:ok)
    expect(call_session.reload).to have_attributes(
      status: 'rejected',
      ended_by: "user:#{administrator.id}",
      end_reason: 'operator_declined'
    )
  end

  it 'still releases the local Sipuni call when the Sipuni hangup API fails' do
    create(:inbox_member, inbox: voice_inbox, user: administrator)
    profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      internal_extension: '506',
      availability_mode: 'browser_webphone',
      status: 'active',
      agent_ref: 'sipuni-profile-506',
      agent_aor: 'sip:506@ats01.kz.sipuni.com',
      metadata: {
        registration_state: 'registered',
        presence: 'online',
        last_presence_event_at: Time.current.iso8601
      }
    )
    mark_sip_profile_registered!(profile)
    call_id = '1234567890.54322'
    call_session = create(
      :telephony_call_session,
      account: account,
      inbox: voice_inbox,
      conversation: create(:conversation, account: account, inbox: voice_inbox),
      number_binding: Telephony::NumberBinding.find_by!(inbox_id: voice_inbox.id),
      provider: 'sipuni',
      provider_call_sid: call_id,
      external_call_ref: "sipuni:#{call_id}",
      status: 'ringing',
      direction: 'inbound',
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_sip_profile_ids' => [profile.id],
          'operator_candidate_user_ids' => [administrator.id],
          'operator_candidate_agent_refs' => [profile.agent_ref]
        }
      }
    )

    with_modified_env(
      SIPUNI_INTEGRATION_USER: '015856',
      SIPUNI_INTEGRATION_SECRET: 'sipuni-secret',
      SIPUNI_API_BASE_URL: 'https://sipuni.com'
    ) do
      stub_request(:post, 'https://sipuni.com/api/events/call/hangup')
        .to_return(status: 502, body: { error: 'sipuni unavailable' }.to_json, headers: { 'Content-Type' => 'application/json' })

      post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
           params: { call_ref: call_session.external_call_ref, status: 'rejected', reason: 'operator_declined' },
           headers: headers,
           as: :json
    end

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'status')).to eq('rejected')
    expect(call_session.reload).to have_attributes(
      status: 'rejected',
      ended_by: "user:#{administrator.id}",
      end_reason: 'operator_declined'
    )
    expect(call_session.metadata.dig('last_payload', 'metadata', 'sipuni_termination_error')).to eq('SIPUNI_REQUEST_FAILED')
  end

  it 'marks an operator call as no-answer when claim succeeded but browser SIP had no pending call' do
    agent_binding = create(:telephony_agent_binding, :registered, account: account, user: administrator, provider: 'sipuni')
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'operator-browser-no-answer-1',
      status: 'connecting',
      agent_binding: agent_binding,
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_user_ids' => [administrator.id]
        },
        'operator_claim' => {
          'user_id' => administrator.id,
          'agent_binding_id' => agent_binding.id
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: { call_ref: call_session.external_call_ref, status: 'no_answer', reason: 'browser_webphone_not_ready' },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'status')).to eq('no_answer')
    expect(call_session.reload).to have_attributes(
      status: 'no_answer',
      ended_by: "user:#{administrator.id}",
      end_reason: 'browser_webphone_not_ready'
    )
  end

  it 'marks an active operator call as completed when the browser hangup releases it' do
    agent_binding = create(:telephony_agent_binding, :registered, account: account, user: administrator, provider: 'sipuni')
    answered_at = 20.seconds.ago
    reported_ended_at = 5.seconds.ago
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'operator-browser-hangup-1',
      status: 'in_progress',
      started_at: answered_at - 5.seconds,
      answered_at: answered_at,
      agent_binding: agent_binding,
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_user_ids' => [administrator.id]
        },
        'operator_claim' => {
          'user_id' => administrator.id,
          'agent_binding_id' => agent_binding.id
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: {
           call_ref: call_session.external_call_ref,
           status: 'completed',
           reason: 'operator_hangup',
           ended_at: reported_ended_at.iso8601(3)
         },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'status')).to eq('completed')
    expect(call_session.reload).to have_attributes(
      status: 'completed',
      duration_seconds: 15,
      ended_by: "user:#{administrator.id}",
      end_reason: 'operator_hangup'
    )
    expect(call_session.ended_at).to be_within(0.001).of(reported_ended_at)
  end

  it 'releases a claimed SIP profile call after Janus marks the profile offline' do
    create(:inbox_member, inbox: voice_inbox, user: administrator)
    profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      availability_mode: 'browser_webphone',
      status: 'active',
      agent_ref: 'sipuni-profile-claimed-offline',
      agent_aor: 'sip:508@ats01.kz.sipuni.com'
    )
    mark_sip_profile_registered!(profile)
    profile.update_browser_registration!(
      registered: false,
      registration_context: sip_presence_params(profile)
    )
    call_session = create(
      :telephony_call_session,
      account: account,
      inbox: voice_inbox,
      number_binding: Telephony::NumberBinding.find_by!(inbox_id: voice_inbox.id),
      contact: create(:contact, account: account),
      conversation: nil,
      provider: 'sipuni',
      external_call_ref: 'sipuni:janus:51:claimed-profile-offline',
      status: 'in_progress',
      direction: 'inbound',
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_sip_profile_ids' => [profile.id],
          'operator_candidate_user_ids' => [administrator.id],
          'operator_candidate_agent_refs' => [profile.agent_ref]
        },
        'operator_claim' => {
          'user_id' => administrator.id,
          'sip_profile_id' => profile.id,
          'agent_ref' => profile.agent_ref
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: { call_ref: call_session.external_call_ref, status: 'completed', reason: 'remote_hangup' },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok), response.parsed_body.inspect
    expect(call_session.reload).to have_attributes(
      status: 'completed',
      ended_by: "user:#{administrator.id}",
      end_reason: 'remote_hangup'
    )
  end

  it 'releases a SIP profile call that retained a legacy binding owned by the same operator' do
    create(:inbox_member, inbox: voice_inbox, user: administrator)
    legacy_binding = create(
      :telephony_agent_binding,
      account: account,
      user: administrator,
      provider: 'sipuni'
    )
    profile = create(
      :telephony_sip_profile,
      account: account,
      inbox: voice_inbox,
      user: administrator,
      availability_mode: 'browser_webphone',
      agent_ref: 'sipuni-profile-with-legacy-binding',
      agent_aor: 'sip:509@ats01.kz.sipuni.com'
    )
    call_session = create(
      :telephony_call_session,
      account: account,
      inbox: voice_inbox,
      number_binding: Telephony::NumberBinding.find_by!(inbox_id: voice_inbox.id),
      agent_binding: legacy_binding,
      contact: create(:contact, account: account),
      conversation: nil,
      provider: 'sipuni',
      external_call_ref: 'sipuni:janus:51:profile-with-legacy-binding',
      status: 'in_progress',
      direction: 'inbound',
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_sip_profile_ids' => [profile.id],
          'operator_candidate_user_ids' => [administrator.id],
          'operator_candidate_agent_refs' => [profile.agent_ref]
        },
        'operator_claim' => {
          'user_id' => administrator.id,
          'sip_profile_id' => profile.id,
          'agent_ref' => profile.agent_ref
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: { call_ref: call_session.external_call_ref, status: 'completed', reason: 'remote_hangup' },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(call_session.reload).to have_attributes(
      status: 'completed',
      ended_by: "user:#{administrator.id}",
      end_reason: 'remote_hangup'
    )
  end

  it 'repairs a timed-out claimed browser call when the accepted media later reports remote hangup' do
    agent_binding = create(
      :telephony_agent_binding,
      account: account,
      user: administrator,
      provider: 'sipuni'
    )
    answered_at = 20.seconds.ago
    timed_out_ended_at = answered_at + 10.seconds
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'operator-browser-late-remote-hangup-1',
      status: 'no_answer',
      direction: 'inbound',
      answered_at: answered_at,
      ended_at: timed_out_ended_at,
      duration_seconds: 10,
      end_reason: 'operator_unavailable',
      agent_binding: agent_binding,
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_user_ids' => [administrator.id]
        },
        'operator_claim' => {
          'user_id' => administrator.id,
          'agent_binding_id' => agent_binding.id
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: { call_ref: call_session.external_call_ref, status: 'completed', reason: 'remote_hangup' },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(call_session.reload).to have_attributes(
      status: 'completed',
      duration_seconds: 10,
      ended_by: "user:#{administrator.id}",
      end_reason: 'remote_hangup'
    )
    expect(call_session.answered_at).to be_within(0.001).of(answered_at)
    expect(call_session.ended_at).to be_within(0.001).of(timed_out_ended_at)
  end

  it 'treats repeated browser hangup release for a completed operator call as idempotent' do
    agent_binding = create(:telephony_agent_binding, :registered, account: account, user: administrator, provider: 'sipuni')
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'operator-browser-hangup-repeat-1',
      status: 'in_progress',
      agent_binding: agent_binding,
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_user_ids' => [administrator.id]
        },
        'operator_claim' => {
          'user_id' => administrator.id,
          'agent_binding_id' => agent_binding.id
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: { call_ref: call_session.external_call_ref, status: 'completed', reason: 'operator_hangup' },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: { call_ref: call_session.external_call_ref, status: 'completed', reason: 'remote_hangup' },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'status')).to eq('completed')
    expect(call_session.reload).to have_attributes(
      status: 'completed',
      ended_by: "user:#{administrator.id}",
      end_reason: 'operator_hangup'
    )
  end

  it 'allows the current operator to hang up an outbound native SIP operator-mode call' do
    agent_binding = create(
      :telephony_agent_binding,
      :registered,
      account: account,
      user: administrator,
      provider: 'sipuni',
      agent_ref: '1001',
      agent_aor: 'sip:1001@operator.cloud.vconsult.kz'
    )
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'outbound-operator-mode-hangup-1',
      status: 'in_progress',
      direction: 'outbound',
      agent_binding: agent_binding,
      metadata: {
        'metadata' => {
          'mode' => 'operator',
          'routing_mode' => 'operator',
          'direction' => 'outbound',
          'call_direction' => 'outbound',
          'chatwoot_user_id' => administrator.id.to_s,
          'operator_agent_ref' => '1001',
          'operator_agent_aor' => 'sip:1001@operator.cloud.vconsult.kz'
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: { call_ref: call_session.external_call_ref, status: 'completed', reason: 'operator_hangup' },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('payload', 'status')).to eq('completed')
    expect(call_session.reload).to have_attributes(
      status: 'completed',
      direction: 'outbound',
      ended_by: "user:#{administrator.id}",
      end_reason: 'operator_hangup'
    )
  end

  describe 'ending an outbound call that another operator started' do
    let(:colleague) { create(:user, account: account, role: :agent) }
    let(:colleague_headers) { colleague.create_new_auth_token }
    let(:conversation) { create(:conversation, account: account, inbox: voice_inbox) }

    def create_outbound_call(owner_metadata:, status: 'in_progress')
      create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        contact: conversation.contact,
        inbox: voice_inbox,
        number_binding: voice_inbox.telephony_number_binding,
        external_call_ref: "outbound-owned-#{SecureRandom.hex(4)}",
        status: status,
        direction: 'outbound',
        metadata: {
          'telephony_call_ref' => 'outbound-owned',
          'metadata' => { 'route_action' => 'operator', 'direction' => 'outbound' }.merge(owner_metadata)
        }
      )
    end

    before do
      create(:inbox_member, inbox: voice_inbox, user: administrator)
      create(:inbox_member, inbox: voice_inbox, user: colleague)
    end

    it 'does not let a colleague with access to the inbox hang up the operator\'s call' do
      call_session = create_outbound_call(owner_metadata: { 'chatwoot_user_id' => administrator.id })

      post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
           params: { call_ref: call_session.external_call_ref, status: 'completed', reason: 'operator_hangup' },
           headers: colleague_headers,
           as: :json

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body['code']).to eq('OPERATOR_NOT_CANDIDATE')
      expect(call_session.reload).to have_attributes(status: 'in_progress', ended_by: nil)
    end

    it 'does not let a colleague cancel the operator\'s call while it is still ringing' do
      call_session = create_outbound_call(owner_metadata: { 'chatwoot_user_id' => administrator.id }, status: 'ringing')

      post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
           params: { call_ref: call_session.external_call_ref, status: 'cancelled', reason: 'operator_cancelled' },
           headers: colleague_headers,
           as: :json

      expect(response).to have_http_status(:forbidden)
      expect(call_session.reload.status).to eq('ringing')
    end

    it 'does not let anyone end an outbound call that has no recorded operator' do
      call_session = create_outbound_call(owner_metadata: {})

      post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
           params: { call_ref: call_session.external_call_ref, status: 'completed', reason: 'operator_hangup' },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:forbidden)
      expect(call_session.reload.status).to eq('in_progress')
    end

    it 'lets the operator who started the call hang it up' do
      call_session = create_outbound_call(owner_metadata: { 'chatwoot_user_id' => administrator.id })

      post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
           params: { call_ref: call_session.external_call_ref, status: 'completed', reason: 'operator_hangup' },
           headers: headers,
           as: :json

      expect(response).to have_http_status(:ok)
      expect(call_session.reload).to have_attributes(status: 'completed', ended_by: "user:#{administrator.id}")
    end
  end

  describe 'releasing an incoming call' do
    let(:colleague) { create(:user, account: account, role: :agent) }
    let(:colleague_headers) { colleague.create_new_auth_token }

    def create_inbound_call(metadata:, status: 'ringing')
      create(
        :telephony_call_session,
        account: account,
        external_call_ref: "inbound-release-#{SecureRandom.hex(4)}",
        status: status,
        direction: 'inbound',
        metadata: metadata
      )
    end

    it 'does not let a registered colleague decline a call that rings for other operators only' do
      create(:telephony_agent_binding, :registered, account: account, user: colleague, provider: 'sipuni')
      binding = create(:telephony_agent_binding, :registered, account: account, user: administrator, provider: 'sipuni')
      call_session = create_inbound_call(
        metadata: {
          'metadata' => {
            'route_action' => 'operator',
            'operator_candidate_user_ids' => [administrator.id],
            'operator_candidate_agent_refs' => [binding.agent_ref]
          }
        }
      )

      post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
           params: { call_ref: call_session.external_call_ref, reason: 'operator_declined' },
           headers: colleague_headers,
           as: :json

      expect(response).to have_http_status(:forbidden)
      expect(call_session.reload.status).to eq('ringing')
    end

    it 'does not let a registered colleague decline a call that is not addressed to any operator' do
      create(:telephony_agent_binding, :registered, account: account, user: colleague, provider: 'sipuni')
      call_session = create_inbound_call(metadata: { 'metadata' => { 'route_action' => 'operator' } })

      post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
           params: { call_ref: call_session.external_call_ref, reason: 'operator_declined' },
           headers: colleague_headers,
           as: :json

      expect(response).to have_http_status(:forbidden)
      expect(call_session.reload.status).to eq('ringing')
    end

    it 'does not let a colleague end a call another operator has taken' do
      colleague_binding = create(:telephony_agent_binding, :registered, account: account, user: colleague, provider: 'sipuni')
      binding = create(:telephony_agent_binding, :registered, account: account, user: administrator, provider: 'sipuni')
      call_session = create_inbound_call(
        status: 'in_progress',
        metadata: {
          'operator_claim' => { 'user_id' => administrator.id },
          'metadata' => {
            'route_action' => 'operator',
            'operator_candidate_user_ids' => [administrator.id, colleague.id],
            'operator_candidate_agent_refs' => [binding.agent_ref, colleague_binding.agent_ref]
          }
        }
      )

      post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
           params: { call_ref: call_session.external_call_ref, status: 'completed', reason: 'operator_hangup' },
           headers: colleague_headers,
           as: :json

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body['code']).to eq('CALL_ALREADY_CLAIMED')
      expect(call_session.reload).to have_attributes(status: 'in_progress', ended_by: nil)
    end
  end

  it 'allows the operator who started a pending outbound native SIP call to cancel it' do
    create(:inbox_member, inbox: voice_inbox, user: administrator)
    conversation = create(:conversation, account: account, inbox: voice_inbox)
    call_session = create(
      :telephony_call_session,
      account: account,
      conversation: conversation,
      contact: conversation.contact,
      inbox: voice_inbox,
      number_binding: voice_inbox.telephony_number_binding,
      external_call_ref: 'outbound-pending-cancel-1',
      status: 'created',
      direction: 'outbound',
      from_number: voice_channel.phone_number,
      to_number: conversation.contact.phone_number || '+15551230001',
      metadata: {
        'telephony_call_ref' => 'outbound-pending-cancel-1',
        'metadata' => { 'chatwoot_user_id' => administrator.id }
      }
    )
    message = conversation.messages.create!(
      account: account,
      inbox: voice_inbox,
      message_type: :outgoing,
      content_type: :voice_call,
      content: 'Voice Call',
      source_id: call_session.voice_call_source_id,
      content_attributes: {
        'data' => {
          'call_sid' => call_session.external_call_ref,
          'status' => 'created',
          'call_direction' => 'outbound'
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: {
           call_ref: call_session.external_call_ref,
           status: 'cancelled',
           reason: 'operator_cancelled'
         },
         headers: headers,
         as: :json

    aggregate_failures do
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig('payload', 'status')).to eq('cancelled')
      expect(call_session.reload).to have_attributes(
        status: 'cancelled',
        direction: 'outbound',
        ended_by: "user:#{administrator.id}",
        end_reason: 'operator_cancelled'
      )
      expect(message.reload.content_attributes.dig('data', 'status')).to eq(
        'cancelled'
      )
      expect(conversation.reload.additional_attributes).to include(
        'call_status' => 'cancelled',
        'call_direction' => 'outbound',
        'telephony_call_ref' => call_session.external_call_ref
      )
    end
  end

  it 'rejects browser release attempts from unregistered operators before a claim' do
    agent_binding = create(:telephony_agent_binding, account: account, user: administrator, provider: 'sipuni')
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'operator-browser-unregistered-1',
      status: 'ringing',
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_user_ids' => [administrator.id],
          'operator_candidate_agent_refs' => [agent_binding.agent_ref]
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: { call_ref: call_session.external_call_ref, reason: 'operator_rejected_from_browser' },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body['code']).to eq('OPERATOR_NOT_CANDIDATE')
    expect(call_session.reload.status).to eq('ringing')
  end

  it 'ignores stale browser release attempts for AI voice calls' do
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'ai-browser-release-ignored-1',
      status: 'in_progress',
      metadata: {
        'metadata' => {
          'route_action' => 'ai',
          'route_reason' => 'pending_conversation_ai_route'
        },
        'ai_voice' => {
          'state' => 'attached'
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: { call_ref: call_session.external_call_ref, reason: 'operator_rejected_from_browser' },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['payload']).to include(
      'released' => false,
      'ignored' => true,
      'reason' => 'ai_voice_call'
    )
    expect(call_session.reload).to have_attributes(status: 'in_progress', ended_by: nil, end_reason: nil)
  end

  it 'does not let a second operator release a call claimed by someone else' do
    winner = create(:telephony_agent_binding, :registered, account: account, user: administrator, provider: 'sipuni')
    loser_user = create(:user, account: account, role: :agent)
    loser_headers = loser_user.create_new_auth_token
    loser = create(:telephony_agent_binding, :registered, account: account, user: loser_user, provider: 'sipuni')
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'operator-browser-claimed-other-1',
      status: 'connecting',
      agent_binding: winner,
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_user_ids' => [administrator.id, loser_user.id],
          'operator_candidate_agent_refs' => [winner.agent_ref, loser.agent_ref]
        },
        'operator_claim' => {
          'user_id' => administrator.id,
          'agent_binding_id' => winner.id
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: { call_ref: call_session.external_call_ref, status: 'no_answer', reason: 'browser_webphone_not_ready' },
         headers: loser_headers,
         as: :json

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body['code']).to eq('CALL_ALREADY_CLAIMED')
    expect(call_session.reload.status).to eq('connecting')
  end

  it 'does not let stale operator claim metadata override a different claimed binding' do
    winner = create(:telephony_agent_binding, :registered, account: account, user: administrator, provider: 'sipuni')
    stale_metadata_user = create(:user, account: account, role: :agent)
    stale_headers = stale_metadata_user.create_new_auth_token
    stale_binding = create(:telephony_agent_binding, :registered, account: account, user: stale_metadata_user, provider: 'sipuni')
    call_session = create(
      :telephony_call_session,
      account: account,
      external_call_ref: 'operator-browser-stale-claim-1',
      status: 'connecting',
      agent_binding: winner,
      metadata: {
        'metadata' => {
          'route_action' => 'operator',
          'operator_candidate_user_ids' => [administrator.id, stale_metadata_user.id],
          'operator_candidate_agent_refs' => [winner.agent_ref, stale_binding.agent_ref]
        },
        'operator_claim' => {
          'user_id' => stale_metadata_user.id,
          'agent_binding_id' => stale_binding.id
        }
      }
    )

    post "/api/v1/accounts/#{account.id}/telephony/webphone/reject",
         params: { call_ref: call_session.external_call_ref, status: 'no_answer', reason: 'browser_webphone_not_ready' },
         headers: stale_headers,
         as: :json

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body['code']).to eq('CALL_ALREADY_CLAIMED')
    expect(call_session.reload.status).to eq('connecting')
  end

  def create_native_janus_browser_profiles
    [
      { provider: 'sipuni', host: 'ats01.kz.sipuni.com', phone_number: '+15551230001', extension: '505', username: '015856100021',
        password: 'sipuni-secret' },
      { provider: 'binotel', host: 'sip53.binotel.com', phone_number: '+15551230002', extension: '901', username: 'pq4dyw5f',
        password: 'binotel-secret' },
      { provider: 'asterisk_analog', host: '10.77.0.2', phone_number: '+15551230003', extension: '9098', username: '9098',
        password: 'asterisk-secret' }
    ].map { |attributes| create_native_janus_browser_profile(attributes) }
  end

  def create_native_janus_browser_profile(attributes)
    connection = create(
      :telephony_provider_connection,
      account: account,
      provider_kind: attributes.fetch(:provider),
      host: attributes.fetch(:host),
      port: 5060,
      transport: 'udp'
    )
    channel = create_native_janus_voice_channel(attributes, connection)
    create(:inbox_member, inbox: channel.inbox, user: administrator)
    create_native_janus_sip_profile(attributes, connection, channel.inbox)
  end

  def create_native_janus_voice_channel(attributes, connection)
    create(
      :channel_voice,
      account: account,
      provider: attributes.fetch(:provider),
      phone_number: attributes.fetch(:phone_number),
      provider_config: {
        provider_kind: attributes.fetch(:provider),
        number_ref: "#{attributes.fetch(:provider)}-number-ref-#{attributes.fetch(:extension)}",
        provider_connection_id: connection.id,
        routing_mode: 'operator'
      }
    )
  end

  def create_native_janus_sip_profile(attributes, connection, inbox)
    create(
      :telephony_sip_profile,
      account: account,
      inbox: inbox,
      user: administrator,
      provider_connection: connection,
      internal_extension: attributes.fetch(:extension),
      sip_username: attributes.fetch(:username),
      sip_password: attributes.fetch(:password),
      agent_ref: "local-profile-#{attributes.fetch(:provider)}-#{attributes.fetch(:extension)}",
      agent_aor: "sip:#{attributes.fetch(:username)}@#{connection.host}",
      availability_mode: 'browser_webphone',
      status: 'active'
    )
  end

  context 'with browser incoming generation release fence' do
    include_context 'with three Beeline operator browsers'

    let(:profile) { profiles.first }
    let(:session) { leg_session(profile, 'same-call') }
    let(:reject_path) { "/api/v1/accounts/#{account.id}/telephony/webphone/reject" }
    let(:previous) { session.metadata.fetch('metadata').slice('registration_instance_id', 'janus_session_id', 'janus_handle_id') }

    before do
      report_leg(profile, 'same-call')
      previous
      params = leg_params(profile, 'same-call').merge(janus_session_id: 'replacement-session', janus_handle_id: 'replacement-handle')
      # Seed the already registered replacement; this spec covers call release, not lease admission.
      profile.send(:persist_browser_registration!, registered: true, occurred_at: Time.current, registration_context: params)
      post incoming_path, params: params, headers: auth_headers(profile.user), as: :json
    end

    it 'updates generation metadata without creating another canonical leg' do
      expect(response).to have_http_status(:ok)
      expect(leg_session(profile, 'same-call').id).to eq(session.id)
      expect(session.reload.metadata.dig('metadata', 'janus_session_id')).to eq('replacement-session')
    end

    it 'ignores a stale generation release' do
      post reject_path, params: previous.merge(call_ref: session.external_call_ref, status: 'no_answer'),
                        headers: auth_headers(profile.user), as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch('payload')).to include('released' => false, 'reason' => 'stale_browser_generation')
      expect(session.reload).not_to be_terminal
    end

    it 'keeps ordinary operator release unchanged' do
      post reject_path, params: { call_ref: session.external_call_ref, status: 'no_answer' },
                        headers: auth_headers(profile.user), as: :json
      expect(response).to have_http_status(:ok)
      expect(session.reload).to be_terminal
    end
  end
end
