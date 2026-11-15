require 'rails_helper'

# One operator signs in on two clinic computers in turn: the line must follow
# her at once when she asks for it, and a tab that goes away must give the line
# up without waiting for the lease to expire.
RSpec.describe 'Telephony webphone line takeover', type: :request do
  let(:account) { create(:account) }
  let(:operator) { create(:user, account: account, role: :agent) }
  let(:headers) { operator.create_new_auth_token }
  let(:token_path) { "/api/v1/accounts/#{account.id}/telephony/webphone/token" }
  let(:release_path) { "/api/v1/accounts/#{account.id}/telephony/webphone/release" }
  let(:connection) do
    create(:telephony_provider_connection, account: account, provider_kind: 'binotel', host: 'sip53.binotel.com', port: 5060, transport: 'udp')
  end
  let(:channel) do
    create(
      :channel_voice,
      account: account,
      provider: 'binotel',
      phone_number: '+15551239001',
      provider_config: {
        provider_kind: 'binotel', number_ref: 'binotel-number-ref-7810', provider_connection_id: connection.id, routing_mode: 'operator'
      }
    )
  end
  let!(:profile) do
    create(:inbox_member, inbox: channel.inbox, user: operator)
    create(
      :telephony_sip_profile,
      account: account, inbox: channel.inbox, user: operator, provider_connection: connection,
      internal_extension: '7810', sip_username: 'line7810', sip_password: 'binotel-secret',
      agent_ref: 'local-profile-binotel-7810', agent_aor: 'sip:line7810@sip53.binotel.com',
      availability_mode: 'browser_webphone', status: 'active'
    )
  end

  around do |example|
    with_modified_env(TELEPHONY_BINOTEL_JANUS_WS_URL: 'wss://dev.one-link.kz/janus-binotel') { example.run }
  end

  before { account.enable_features!('channel_voice') }

  def request_token(client_instance_id:, browser_instance_id:, takeover: nil)
    params = { inbox_id: profile.inbox_id, client_instance_id: client_instance_id, browser_instance_id: browser_instance_id }
    params[:lease_mode] = 'takeover' if takeover
    post token_path, params: params, headers: headers, as: :json
    response.parsed_body.fetch('payload')
  end

  def register!(payload)
    profile.update_browser_registration!(
      registered: true,
      registration_context: {
        registration_config_version: profile.reload.registration_config_version,
        registration_instance_id: payload.fetch('registration_instance_id'),
        janus_session_id: 'janus-session-pc-1',
        janus_handle_id: 'janus-handle-pc-1'
      }
    )
  end

  def send_presence(payload, sequence:, registered: true, handle: 'replacement')
    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: {
           registered: registered, inbox_id: profile.inbox_id, sip_profile_id: profile.id,
           registration_config_version: profile.reload.registration_config_version,
           registration_instance_id: payload.fetch('registration_instance_id'),
           presence_sequence: sequence, janus_session_id: 'session', janus_handle_id: handle
         }, headers: headers, as: :json
    response.parsed_body.fetch('payload')
  end

  describe 'reconnecting after presence sequence 32' do
    it 'resyncs the same lease and replaces a lost transport without accepting delayed packets' do
      payload = request_token(client_instance_id: 'same-tab', browser_instance_id: 'browser')
      expect(send_presence(payload, sequence: 32, handle: 'morning')).to include('presence_update_accepted' => true)
      renewed = request_token(client_instance_id: 'same-tab', browser_instance_id: 'browser')
      expect(renewed).to include('registration_instance_id' => payload['registration_instance_id'], 'presence_sequence' => 32)
      expect(send_presence(renewed, sequence: 1)).to include(
        'presence_update_accepted' => false, 'reason' => 'sip_profile_registration_sequence_stale', 'presence_sequence' => 32
      )
      expect(send_presence(renewed, sequence: 33)).to include('presence_update_accepted' => true)
      [[32, true], [31, false]].each do |sequence, registered|
        expect(send_presence(renewed, sequence: sequence, registered: registered)).to include('presence_update_accepted' => false)
      end
      expect(profile.reload).to be_registered_for_routing
      offline = send_presence(renewed, sequence: 34, registered: false)
      expect([offline['presence_update_accepted'], profile.reload.registered_for_routing?]).to eq([true, false])
    end

    it 'does not replace a transport while a call is in progress' do
      payload = request_token(client_instance_id: 'same-tab', browser_instance_id: 'browser')
      send_presence(payload, sequence: 32, handle: 'morning')
      create(:telephony_call_session, account: account, status: 'in_progress',
                                      metadata: { 'operator_claim' => { 'user_id' => operator.id, 'sip_profile_id' => profile.id } })
      travel_to(3.minutes.from_now) do
        request_token(client_instance_id: 'same-tab', browser_instance_id: 'browser')
        expect(send_presence(payload, sequence: 33)).to include('presence_update_accepted' => false)
        expect(profile.reload.metadata.dig('registration_context', 'janus_handle_id')).to eq('morning')
      end
    end

    it 'starts a new sequence on legitimate same-user takeover and fences the old instance' do
      old = request_token(client_instance_id: 'old-tab', browser_instance_id: 'old-browser')
      send_presence(old, sequence: 32)
      fresh = request_token(client_instance_id: 'new-tab', browser_instance_id: 'new-browser', takeover: true)
      expect(fresh.fetch('presence_sequence')).to eq(0)
      expect(send_presence(fresh, sequence: 1)).to include('presence_update_accepted' => true)
      expect(send_presence(old, sequence: 99, registered: false)).to include('presence_update_accepted' => false)
      expect(profile.reload).to be_registered_for_routing
    end
  end

  describe 'moving the line here' do
    it 'keeps the line on the other computer for an automatic retry' do
      register!(request_token(client_instance_id: 'tab-pc-1', browser_instance_id: 'browser-pc-1'))

      retry_payload = request_token(client_instance_id: 'tab-pc-2', browser_instance_id: 'browser-pc-2')

      expect(retry_payload).to include('calling_supported' => false, 'reason' => 'sip_profile_registration_lease_owned_by_another_tab')
      expect(retry_payload.keys).not_to include('registration_release_key', 'sip_password')
      expect(profile.reload).to be_registered_for_routing
    end

    it 'takes the line over on the explicit request and tells the old tab' do
      old_payload = request_token(client_instance_id: 'tab-pc-1', browser_instance_id: 'browser-pc-1')
      register!(old_payload)
      allow(ActionCable.server).to receive(:broadcast)

      new_payload = request_token(client_instance_id: 'tab-pc-2', browser_instance_id: 'browser-pc-2', takeover: true)

      expect(new_payload).to include('calling_supported' => true, 'registration_release_key' => be_present)
      expect(new_payload['registration_instance_id']).not_to eq(old_payload['registration_instance_id'])
      expect(profile.reload.metadata.dig('browser_registration_lease', 'browser_instance_id')).to eq('browser-pc-2')
      expect(ActionCable.server).to have_received(:broadcast).with(
        operator.pubsub_token,
        {
          event: 'telephony.webphone_lease_taken_over',
          data: {
            account_id: account.id, sip_profile_id: profile.id, inbox_id: profile.inbox_id,
            registration_instance_id: old_payload['registration_instance_id']
          }
        }
      )
    end

    it 'tells the old tab when the line moves between two tabs of the same browser' do
      old_payload = request_token(client_instance_id: 'tab-1', browser_instance_id: 'browser-pc-1')
      register!(old_payload)
      allow(ActionCable.server).to receive(:broadcast)

      new_payload = request_token(client_instance_id: 'tab-2', browser_instance_id: 'browser-pc-1', takeover: true)

      expect(new_payload).to include('calling_supported' => true)
      expect(ActionCable.server).to have_received(:broadcast).with(
        operator.pubsub_token,
        hash_including(
          event: 'telephony.webphone_lease_taken_over',
          data: hash_including(registration_instance_id: old_payload['registration_instance_id'])
        )
      )
    end

    it 'does not let the displaced tab reclaim the same-browser lease on reconnect' do
      request_token(client_instance_id: 'tab-old', browser_instance_id: 'browser-shared')
      new_payload = request_token(client_instance_id: 'tab-new', browser_instance_id: 'browser-shared', takeover: true)
      register!(new_payload)

      passive_payload = request_token(client_instance_id: 'tab-old', browser_instance_id: 'browser-shared')

      expect(passive_payload).to include(
        'calling_supported' => false, 'registered' => false,
        'reason' => 'sip_profile_registration_lease_owned_by_another_tab'
      )
      expect(profile.reload.metadata.dig('browser_registration_lease', 'registration_instance_id'))
        .to eq(new_payload.fetch('registration_instance_id'))
      expect(request_token(client_instance_id: 'tab-old', browser_instance_id: 'browser-shared', takeover: true))
        .to include('calling_supported' => true)
    end

    it 'tells nobody when the tab that holds the line asks again' do
      register!(request_token(client_instance_id: 'tab-pc-1', browser_instance_id: 'browser-pc-1'))
      allow(ActionCable.server).to receive(:broadcast)

      payload = request_token(client_instance_id: 'tab-pc-1', browser_instance_id: 'browser-pc-1', takeover: true)

      expect(payload).to include('calling_supported' => true)
      expect(ActionCable.server).not_to have_received(:broadcast).with(
        operator.pubsub_token, hash_including(event: 'telephony.webphone_lease_taken_over')
      )
    end

    shared_examples 'protects the active call' do |browser_id|
      it 'says why the line stays in the current window during a call' do
        register!(request_token(client_instance_id: 'tab-pc-1', browser_instance_id: 'browser-pc-1'))
        create(
          :telephony_call_session,
          account: account,
          status: 'in_progress',
          metadata: { 'operator_claim' => { 'user_id' => operator.id, 'sip_profile_id' => profile.id } }
        )

        payload = request_token(client_instance_id: 'tab-pc-2', browser_instance_id: browser_id, takeover: true)

        expect(payload).to include('calling_supported' => false, 'takeover_refused' => 'call_in_progress')
        expect(profile.reload).to be_registered_for_routing
      end
    end

    it_behaves_like 'protects the active call', 'browser-pc-1'
    it_behaves_like 'protects the active call', 'browser-pc-2'

    it 'reports a displaced registration as elsewhere without changing the new owner' do
      old_payload = request_token(client_instance_id: 'tab-old', browser_instance_id: 'browser-old')
      register!(old_payload)
      new_payload = request_token(client_instance_id: 'tab-new', browser_instance_id: 'browser-new', takeover: true)
      register!(new_payload)

      [true, false].each do |registered|
        post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
             params: {
               registered: registered, inbox_id: profile.inbox_id, sip_profile_id: profile.id,
               registration_config_version: profile.reload.registration_config_version,
               registration_instance_id: old_payload.fetch('registration_instance_id'),
               janus_session_id: 'janus-session-pc-1', janus_handle_id: 'janus-handle-pc-1'
             },
             headers: headers, as: :json

        expect(response.parsed_body.fetch('payload')).to include(
          'presence_update_accepted' => false, 'registered' => false,
          'reason' => 'sip_profile_registration_lease_owned_by_another_tab'
        )
        expect(profile.reload).to be_registered_for_routing
        expect(profile.metadata.dig('browser_registration_lease', 'registration_instance_id'))
          .to eq(new_payload.fetch('registration_instance_id'))
      end
    end

    it 'does not present the other window registration as this window being registered' do
      register!(request_token(client_instance_id: 'tab-owner', browser_instance_id: 'browser-owner'))

      payload = request_token(client_instance_id: 'tab-passive', browser_instance_id: 'browser-passive')

      expect(payload).to include('calling_supported' => false, 'registered' => false)
      expect(payload.keys).not_to include('sip', 'janus_server', 'registration_release_key')
      expect(profile.reload).to be_registered_for_routing
    end

    it 'never takes the line for a follower tab that only observes' do
      register!(request_token(client_instance_id: 'tab-pc-1', browser_instance_id: 'browser-pc-1'))

      post token_path,
           params: { inbox_id: profile.inbox_id, client_instance_id: 'tab-follower', lease_mode: 'observe' },
           headers: headers,
           as: :json

      expect(response.parsed_body.dig('payload', 'calling_supported')).to be(false)
      expect(profile.reload.metadata.dig('browser_registration_lease', 'client_instance_id')).to eq('tab-pc-1')
    end
  end

  describe 'expired browser lease with historical or live call rows' do
    def create_busy_row(factory, status:, started_ago:, updated_ago:)
      attributes = if factory == :call
                     { accepted_by_agent_id: operator.id, provider: :whatsapp }
                   else
                     { direction: 'inbound', metadata: {
                       'operator_claim' => { 'user_id' => operator.id, 'sip_profile_id' => profile.id },
                       'metadata' => { 'target_user_id' => operator.id, 'target_sip_profile_id' => profile.id,
                                       'telephony_sip_profile_id' => profile.id }
                     } }
                   end
      call = create(factory, account: account, status: status, **attributes)
      call.update!(created_at: 3.days.ago, started_at: started_ago&.ago, updated_at: updated_ago.ago)
      call
    end

    takeover_modes = [nil, true]
    %i[call telephony_call_session].each do |factory|
      takeover_modes.each do |takeover|
        context "with #{factory} during #{takeover ? 'explicit takeover' : 'passive recovery'}" do
          [
            ['ringing', nil, 2.days],
            ['ringing', 2.days, 4.minutes],
            ['in_progress', nil, 2.days],
            ['in_progress', 2.days, 5.hours]
          ].each do |status, started_ago, updated_ago|
            it "recovers from stale #{status} with start #{started_ago.inspect}" do
              register!(request_token(client_instance_id: 'old-tab', browser_instance_id: 'old-browser'))
              travel_to(3.minutes.from_now) do
                create_busy_row(factory, status: status, started_ago: started_ago, updated_ago: updated_ago)
                result = request_token(client_instance_id: 'new-tab', browser_instance_id: 'new-browser', takeover: takeover)
                expect(result).to include('calling_supported' => true)
                expect(register!(result)).to eq(:updated)
                expect_lease_owner(result)
              end
            end
          end

          [['ringing', nil, 30.seconds], ['in_progress', 90.minutes, 2.days]].each do |status, started_ago, updated_ago|
            it "protects live #{status} despite an expired browser lease" do
              old = request_token(client_instance_id: 'old-tab', browser_instance_id: 'old-browser')
              register!(old)
              travel_to(3.minutes.from_now) do
                call = create_busy_row(factory, status: status, started_ago: started_ago, updated_ago: updated_ago)
                result = request_token(client_instance_id: 'new-tab', browser_instance_id: 'new-browser', takeover: takeover)
                expect(result).to include('calling_supported' => false, 'takeover_refused' => 'call_in_progress')
                expect_call_transport_preserved(old, call)
              end
            end
          end
        end
      end
    end
  end

  describe 'cleared registration during a call' do
    clear_methods = %i[release offline]
    takeover_modes = [nil, true]
    clients = %w[owner other-tab]
    %w[in_progress ringing].each do |status|
      clear_methods.each do |clear_method|
        it "fences new leases and transports after #{clear_method} during #{status}" do
          owner = request_token(client_instance_id: 'owner', browser_instance_id: 'browser')
          expect(send_presence(owner, sequence: 1, handle: 'original')['presence_update_accepted']).to be(true)
          call = create(
            :telephony_call_session, account: account, status: status, direction: 'inbound',
                                     metadata: {
                                       'operator_claim' => { 'user_id' => operator.id, 'sip_profile_id' => profile.id },
                                       'metadata' => { 'target_user_id' => operator.id, 'target_sip_profile_id' => profile.id }
                                     }
          )
          cleared = if clear_method == :release
                      post release_path, params: { release_key: owner.fetch('registration_release_key') }
                      response.parsed_body.dig('payload', 'released')
                    else
                      send_presence(owner, sequence: 2, registered: false, handle: 'original')['presence_update_accepted']
                    end
          expect(cleared).to be(true)
          expect(profile.reload.metadata).not_to have_key('registration_context')
          snapshot = profile.metadata.deep_dup

          takeover_modes.each do |takeover|
            clients.each do |tab|
              result = request_token(client_instance_id: tab, browser_instance_id: 'browser', takeover: takeover)
              expect(result).to include('calling_supported' => false, 'takeover_refused' => 'call_in_progress')
            end
          end
          [owner, owner.merge('registration_instance_id' => 'different-instance')].each do |payload|
            expect(send_presence(payload, sequence: 3)['presence_update_accepted']).to be(false)
          end
          expect(profile.reload.metadata).to eq(snapshot)
          expect(call.reload.status).to eq(status)
        end
      end

      it "rejects transport replacement with a live lease but blank context during #{status}" do
        owner = request_token(client_instance_id: 'owner', browser_instance_id: 'browser')
        create(
          :telephony_call_session, account: account, status: status,
                                   metadata: { 'operator_claim' => { 'user_id' => operator.id, 'sip_profile_id' => profile.id } }
        )
        snapshot = profile.reload.metadata.deep_dup
        expect(send_presence(owner, sequence: 1)['presence_update_accepted']).to be(false)
        expect(profile.reload.metadata).to eq(snapshot)
      end
    end

    [nil, 'in_progress', 'ringing'].each do |historical_status|
      it "allows release and immediate registration with #{historical_status || 'no'} historical call" do
        owner = request_token(client_instance_id: 'owner', browser_instance_id: 'browser')
        expect(send_presence(owner, sequence: 1)['presence_update_accepted']).to be(true)
        if historical_status
          create(
            :telephony_call_session, account: account, status: historical_status,
                                     started_at: 3.days.ago, created_at: 3.days.ago, updated_at: 3.days.ago,
                                     metadata: { 'operator_claim' => { 'user_id' => operator.id, 'sip_profile_id' => profile.id } }
          )
        end
        post release_path, params: { release_key: owner.fetch('registration_release_key') }
        expect(response.parsed_body.dig('payload', 'released')).to be(true)
        replacement = request_token(client_instance_id: 'other-tab', browser_instance_id: 'other-browser')
        expect(replacement).to include('calling_supported' => true)
        expect(send_presence(replacement, sequence: 1)['presence_update_accepted']).to be(true)
        expect_lease_owner(replacement)
      end
    end
  end

  describe 'releasing the line from a closing tab' do
    it 'frees the line with the release key alone, so another computer gets it on its next retry' do
      old_payload = request_token(client_instance_id: 'tab-pc-1', browser_instance_id: 'browser-pc-1')
      register!(old_payload)

      # A beacon carries no auth headers (and a sign-in elsewhere has revoked the session anyway).
      post release_path, params: { release_key: old_payload.fetch('registration_release_key') }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig('payload', 'released')).to be(true)
      expect(profile.reload).not_to be_registered_for_routing
      expect(profile.metadata).not_to have_key('browser_registration_lease')
      expect(request_token(client_instance_id: 'tab-pc-2', browser_instance_id: 'browser-pc-2')).to include('calling_supported' => true)
    end

    it 'works after a sign-in on the other computer replaced the session' do
      old_payload = request_token(client_instance_id: 'tab-pc-1', browser_instance_id: 'browser-pc-1')
      register!(old_payload)
      operator.activate_auth_client!('client-of-pc-2')

      post release_path, params: { release_key: old_payload.fetch('registration_release_key') }, headers: headers

      expect(response).to have_http_status(:ok)
      expect(profile.reload.metadata).not_to have_key('browser_registration_lease')
    end

    it 'does not release a newer lease with the key of an older tab' do
      old_payload = request_token(client_instance_id: 'tab-pc-1', browser_instance_id: 'browser-pc-1')
      new_payload = request_token(client_instance_id: 'tab-pc-2', browser_instance_id: 'browser-pc-2', takeover: true)

      post release_path, params: { release_key: old_payload.fetch('registration_release_key') }

      expect(response.parsed_body.dig('payload', 'released')).to be(false)
      expect(profile.reload.metadata.dig('browser_registration_lease', 'registration_instance_id'))
        .to eq(new_payload.fetch('registration_instance_id'))
    end

    it 'refuses a forged key and a key of another account' do
      other_account = create(:account)
      other_account.enable_features!('channel_voice')
      payload = request_token(client_instance_id: 'tab-pc-1', browser_instance_id: 'browser-pc-1')

      post release_path, params: { release_key: 'forged' }
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/accounts/#{other_account.id}/telephony/webphone/release", params: { release_key: payload.fetch('registration_release_key') }
      expect(response).to have_http_status(:forbidden)
      expect(profile.reload.metadata).to have_key('browser_registration_lease')
    end
  end

  def expect_lease_owner(payload)
    expect(profile.reload.metadata.dig('browser_registration_lease', 'registration_instance_id'))
      .to eq(payload.fetch('registration_instance_id'))
  end

  def expect_call_transport_preserved(old_payload, call)
    expect_lease_owner(old_payload)
    status_before = call.status
    post "/api/v1/accounts/#{account.id}/telephony/webphone/presence",
         params: {
           registered: true, inbox_id: profile.inbox_id, sip_profile_id: profile.id,
           registration_config_version: profile.registration_config_version,
           registration_instance_id: 'stale-tab-instance',
           janus_session_id: 'stale-session', janus_handle_id: 'stale-handle'
         }, headers: headers, as: :json
    expect(response.parsed_body.dig('payload', 'presence_update_accepted')).to be(false)
    expect(call.reload.status).to eq(status_before)
    expect_lease_owner(old_payload)
  end

  it 'expiry must not transfer an active-call lease' do
    old = request_token(client_instance_id: 'tab-before', browser_instance_id: 'browser-shared')
    register!(old)
    call = create(
      :telephony_call_session, account: account, status: 'in_progress',
                               metadata: { 'operator_claim' => { 'user_id' => operator.id, 'sip_profile_id' => profile.id } }
    )
    travel_to(3.minutes.from_now) do
      [nil, true].each do |takeover|
        result = request_token(client_instance_id: 'tab-after', browser_instance_id: 'browser-shared', takeover: takeover)
        expect(result).to include('calling_supported' => false, 'takeover_refused' => 'call_in_progress')
        expect_call_transport_preserved(old, call)
      end
    end
  end

  it 'native inbound ringing must block a takeover before the claim' do
    old = request_token(client_instance_id: 'tab-before', browser_instance_id: 'browser-shared')
    register!(old)
    call = create(
      :telephony_call_session, account: account, inbox: channel.inbox,
                               number_binding: Telephony::NumberBinding.find_by!(account: account, inbox: channel.inbox),
                               status: 'ringing', direction: 'inbound',
                               metadata: { 'metadata' => { 'source' => 'browser_janus_sip', 'telephony_sip_profile_id' => profile.id,
                                                           'target_sip_profile_id' => profile.id, 'target_user_id' => operator.id } }
    )
    result = request_token(client_instance_id: 'tab-after', browser_instance_id: 'browser-other', takeover: true)
    expect(result).to include('calling_supported' => false, 'takeover_refused' => 'call_in_progress')
    expect_call_transport_preserved(old, call)
  end

  it 'displaced owner cannot reclaim after a crash until TTL' do
    register!(request_token(client_instance_id: 'tab-before', browser_instance_id: 'browser-shared'))
    register!(request_token(client_instance_id: 'tab-after', browser_instance_id: 'browser-shared', takeover: true))
    result = request_token(client_instance_id: 'tab-before', browser_instance_id: 'browser-shared')
    expect(result).to include('calling_supported' => false)
    travel_to(3.minutes.from_now) do
      recovered = request_token(client_instance_id: 'tab-before', browser_instance_id: 'browser-shared')
      expect(recovered).to include('calling_supported' => true)
      expect(register!(recovered)).to eq(:updated)
      expect(profile.reload).to be_registered_for_routing
    end
  end
end
