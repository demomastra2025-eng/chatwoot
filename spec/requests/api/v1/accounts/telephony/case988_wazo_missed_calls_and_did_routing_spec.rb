# frozen_string_literal: true

# rubocop:disable RSpec/MultipleMemoizedHelpers,Metrics/ParameterLists,RSpec/MultipleExpectations
require 'rails_helper'

RSpec.describe 'Case #988 Wazo multi-DID offline missed calls, ring-group convergence, and shared-tenant isolation', type: :request do
  let(:shared_tenant_uuid) { 'tenant-kz-master' }
  let(:shared_incall_context) { 'ctx-master-incall' }
  let(:acc97_internal_context) { 'ctx-acc97-internal' }
  let(:acc60_internal_context) { 'ctx-acc60-internal' }

  let(:old_did) { '+77001001001' }
  let(:new_did) { '+77001001002' }
  let(:acc60_did) { '+77002002001' }
  let(:caller_number) { '+77015550199' }

  let(:acc97) { create(:account) }
  let(:acc60) { create(:account) }

  let(:conn97) do
    create(
      :telephony_provider_connection,
      account: acc97,
      provider_kind: 'wazo',
      status: 'active',
      host: 'wazo-kz.example.test',
      metadata: {
        'wazo_tenant_uuid' => shared_tenant_uuid,
        'wazo_incall_context' => shared_incall_context,
        'wazo_internal_context' => acc97_internal_context,
        'wazo_group_id' => 2,
        'wazo_group_exten' => '2001',
        'wazo_call_log_sync_enabled' => true,
        'wazo_call_log_sync_recordings_enabled' => false
      }
    )
  end

  let(:conn60) do
    create(
      :telephony_provider_connection,
      account: acc60,
      provider_kind: 'wazo',
      status: 'active',
      host: 'wazo-kz.example.test',
      metadata: {
        'wazo_tenant_uuid' => shared_tenant_uuid,
        'wazo_incall_context' => shared_incall_context,
        'wazo_internal_context' => acc60_internal_context,
        'wazo_group_id' => 1,
        'wazo_group_exten' => '2001'
      }
    )
  end

  let(:channel97) do
    create(
      :channel_voice,
      account: acc97,
      provider: 'wazo',
      phone_number: old_did,
      provider_config: {
        provider_kind: 'wazo',
        provider_connection_id: conn97.id,
        number_ref: 'wazo-acc97-line',
        routing_mode: 'operator',
        operator_distribution_mode: 'broadcast',
        wazo_group_id: 2,
        wazo_group_exten: '2001',
        additional_numbers: [new_did]
      }
    )
  end

  let(:channel60) do
    create(
      :channel_voice,
      account: acc60,
      provider: 'wazo',
      phone_number: acc60_did,
      provider_config: {
        provider_kind: 'wazo',
        provider_connection_id: conn60.id,
        number_ref: 'wazo-acc60-line',
        routing_mode: 'operator',
        operator_distribution_mode: 'broadcast',
        wazo_group_id: 1,
        wazo_group_exten: '2001'
      }
    )
  end

  let(:inbox97) { channel97.inbox }
  let(:inbox60) { channel60.inbox }
  let!(:binding97) { Telephony::NumberBinding.sync_from_voice_channel!(channel97) }

  let(:op97_one) { create(:user, account: acc97, role: :agent) }
  let(:op97_two) { create(:user, account: acc97, role: :agent) }
  let(:op60_one) { create(:user, account: acc60, role: :agent) }

  let!(:profile97_1001) { create_wazo_profile(acc97, inbox97, conn97, op97_one, '1001', 'ol97i294u174') }
  let!(:profile97_1002) { create_wazo_profile(acc97, inbox97, conn97, op97_two, '1002', 'ol97i294u6') }

  let(:client) { instance_double(Telephony::Wazo::ApiClient) }
  let(:shared_incalls) do
    [
      {
        'id' => 1,
        'destination' => { 'type' => 'group', 'group_id' => 1 },
        'extensions' => [{ 'context' => shared_incall_context, 'exten' => acc60_did.delete_prefix('+') }]
      },
      {
        'id' => 2,
        'destination' => { 'type' => 'group', 'group_id' => 2 },
        'extensions' => [{ 'context' => shared_incall_context, 'exten' => old_did.delete_prefix('+') }]
      },
      {
        'id' => 4,
        'destination' => { 'type' => 'group', 'group_id' => 2 },
        'extensions' => [{ 'context' => shared_incall_context, 'exten' => new_did.delete_prefix('+') }]
      }
    ]
  end

  let(:auth_tokens) { {} }

  around do |example|
    with_modified_env(
      TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED: 'true',
      TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: conn97.id.to_s,
      TELEPHONY_WAZO_TENANT_UUID: shared_tenant_uuid
    ) do
      example.run
    end
  end

  before do
    acc97.enable_features!('channel_voice')
    acc60.enable_features!('channel_voice')
    Telephony::NumberBinding.sync_from_voice_channel!(channel60)
    create_wazo_profile(acc60, inbox60, conn60, op60_one, '1001', 'ol60i270u6')
    allow(ActionCable.server).to receive(:broadcast)
    allow(client).to receive(:incalls).and_return(shared_incalls)
    allow(client).to receive(:cdr_recording_media)
    allow(client).to receive(:revoke_token!).and_return(true)
  end

  def create_wazo_profile(account, inbox, conn, user, exten, sip_user)
    create(:inbox_member, inbox: inbox, user: user)
    create(
      :telephony_sip_profile,
      account: account,
      inbox: inbox,
      user: user,
      provider_connection: conn,
      internal_extension: exten,
      sip_username: sip_user,
      sip_password: 'test-only-password',
      sip_host: 'wazo-kz.example.test',
      agent_ref: "wazo-profile-#{sip_user}",
      agent_aor: "sip:#{sip_user}@wazo-kz.example.test",
      availability_mode: 'browser_webphone',
      status: 'active'
    )
  end

  def mark_registered!(profile)
    profile.acquire_browser_registration_lease!(client_instance_id: "tab-#{profile.id}", user_id: profile.user_id)
    ctx = sip_presence_params(profile)
    profile.update_browser_registration!(registered: true, registration_context: ctx)
  end

  def sip_presence_params(profile)
    profile.acquire_browser_registration_lease!(client_instance_id: "tab-#{profile.id}", user_id: profile.user_id)
    {
      sip_profile_id: profile.id,
      account_id: profile.account_id,
      inbox_id: profile.inbox_id,
      internal_extension: profile.internal_extension,
      sip_username: profile.sip_username,
      sip_host: profile.sip_host,
      agent_aor: profile.agent_aor,
      registration_config_version: profile.registration_config_version,
      registration_instance_id: profile.reload.metadata.dig('browser_registration_lease', 'registration_instance_id') || "reg-#{profile.id}",
      janus_session_id: "janus-sess-#{profile.id}",
      janus_handle_id: "janus-hdl-#{profile.id}",
      session_key: "sip_profile:#{profile.id}"
    }
  end

  def auth_headers(user)
    auth_tokens[user.id] ||= user.create_new_auth_token
  end

  def report_wazo_incoming(profile, call_id, from: caller_number, extra: {})
    call_ref = "wazo:janus:#{profile.id}:#{call_id}"
    params = {
      inbox_id: profile.inbox_id,
      provider: 'wazo',
      call_ref: call_ref,
      from: "sip:#{from}@wazo-kz.example.test"
    }.merge(sip_presence_params(profile)).merge(extra)

    post "/api/v1/accounts/#{profile.account_id}/telephony/webphone/incoming",
         params: params,
         headers: auth_headers(profile.user),
         as: :json
    expect(response).to have_http_status(:ok), "incoming #{call_id} failed: #{response.body}"
    profile.account.telephony_call_sessions.find_by!(external_call_ref: call_ref)
  end

  def claim_and_answer!(profile, session, answered_at:)
    post "/api/v1/accounts/#{profile.account_id}/telephony/webphone/claim",
         params: { call_ref: session.external_call_ref },
         headers: auth_headers(profile.user),
         as: :json
    expect(response).to have_http_status(:ok)

    post "/api/v1/accounts/#{profile.account_id}/telephony/webphone/answered",
         params: { call_ref: session.external_call_ref, answered_at: answered_at.iso8601 },
         headers: auth_headers(profile.user),
         as: :json
    expect(response).to have_http_status(:ok)
  end

  def hangup_or_miss!(profile, session, status:, reason:, ended_at:)
    post "/api/v1/accounts/#{profile.account_id}/telephony/webphone/reject",
         params: {
           call_ref: session.external_call_ref,
           status: status,
           reason: reason,
           ended_at: ended_at.iso8601
         },
         headers: auth_headers(profile.user),
         as: :json
    expect(response).to have_http_status(:ok), "reject #{session.external_call_ref} failed: #{response.body}"
  end

  def cdr_row(id:, conv_id:, started_at:, ended_at:, did: new_did, answered_at: nil, dest_exten: '2001',
              dest_internal_exten: nil, dest_internal_context: acc97_internal_context, tenant: shared_tenant_uuid,
              caller: caller_number, recordings: [])
    {
      'id' => id,
      'conversation_id' => conv_id,
      'tenant_uuid' => tenant,
      'date' => started_at.iso8601,
      'date_answer' => answered_at&.iso8601,
      'date_end' => ended_at.iso8601,
      'direction' => 'inbound',
      'source_exten' => caller,
      'requested_exten' => did.delete_prefix('+'),
      'requested_context' => shared_incall_context,
      'destination_exten' => dest_exten,
      'destination_internal_exten' => dest_internal_exten,
      'destination_internal_context' => dest_internal_context,
      'reached_voicemail' => false,
      'recordings' => recordings
    }
  end

  def sync_acc97!(rows)
    allow(client).to receive(:cdr).and_return('items' => rows)
    Telephony::Wazo::CallLogSyncService.new(connection: conn97, client: client).perform
  end

  describe 'F2: unified inbound to / to_number / toNumber validation on webphone incoming' do
    before { mark_registered!(profile97_1001) }

    it 'accepts bound OLD and NEW DIDs and records sip_header provenance' do
      sess_new = report_wazo_incoming(profile97_1001, 'did-new', extra: { to: new_did })
      expect(sess_new.to_number).to eq(new_did)
      expect(sess_new.metadata.dig('metadata', 'to_number_source')).to eq('sip_header')

      hangup_or_miss!(profile97_1001, sess_new, status: 'no_answer', reason: 'caller_hangup', ended_at: Time.current)
      card = sess_new.reload.conversation.messages.voice_calls.sole
      expect(card.content_attributes.dig('data', 'to_number')).to eq(new_did)

      sess_old = report_wazo_incoming(profile97_1001, 'did-old', from: '+77015550188', extra: { to: old_did })
      expect(sess_old.to_number).to eq(old_did)
      expect(sess_old.metadata.dig('metadata', 'to_number_source')).to eq('sip_header')
    end

    it 'rejects spoofed foreign DIDs and conflicting alias params by falling back to primary OLD with binding_default' do
      spoof_acc60 = report_wazo_incoming(profile97_1001, 'spoof-acc60', from: '+77015550171', extra: { to: acc60_did })
      expect(spoof_acc60.account_id).to eq(acc97.id)
      expect(spoof_acc60.inbox_id).to eq(inbox97.id)
      expect(spoof_acc60.to_number).to eq(old_did)
      expect(spoof_acc60.metadata.dig('metadata', 'to_number_source')).to eq('binding_default')
      expect(acc60.telephony_call_sessions.count).to eq(0)

      conflicting = report_wazo_incoming(
        profile97_1001,
        'spoof-conflict',
        from: '+77015550172',
        extra: { to: new_did, to_number: old_did }
      )
      expect(conflicting.to_number).to eq(old_did)
      expect(conflicting.metadata.dig('metadata', 'to_number_source')).to eq('binding_default')

      conflicting_camel = report_wazo_incoming(
        profile97_1001,
        'spoof-camel',
        from: '+77015550173',
        extra: { to: new_did, toNumber: '+77009998877' }
      )
      expect(conflicting_camel.to_number).to eq(old_did)
      expect(conflicting_camel.metadata.dig('metadata', 'to_number_source')).to eq('binding_default')
    end
  end

  describe 'F4-1 & F4-2: ALL operator browsers closed (0 browser legs) + repeat sync idempotency' do
    let(:t0) { 2.minutes.ago.change(usec: 0) }

    [
      ['nil destination_internal_exten on group 2001', lambda { |ctx|
        [ctx.cdr_row(id: 901, conv_id: 'conv-offline-nil', started_at: ctx.t0, ended_at: ctx.t0 + 18.seconds,
                     dest_exten: '2001', dest_internal_exten: nil, dest_internal_context: nil)]
      }],
      ['group 2001 destination_internal_exten', lambda { |ctx|
        [ctx.cdr_row(id: 902, conv_id: 'conv-offline-grp', started_at: ctx.t0, ended_at: ctx.t0 + 18.seconds,
                     dest_exten: '2001', dest_internal_exten: '2001')]
      }],
      ['multi-operator unanswered hops 1001 and 1002 without browser legs', lambda { |ctx|
        [
          ctx.cdr_row(id: 903, conv_id: 'conv-offline-hops', started_at: ctx.t0, ended_at: ctx.t0 + 18.seconds,
                      dest_exten: '2001', dest_internal_exten: '1001'),
          ctx.cdr_row(id: 904, conv_id: 'conv-offline-hops', started_at: ctx.t0, ended_at: ctx.t0 + 18.seconds,
                      dest_exten: '2001', dest_internal_exten: '1002')
        ]
      }]
    ].each do |label, rows_builder|
      it "creates exactly 1 missed-call session and 1 timeline card with NEW DID for #{label} and 0 duplicates on replay" do
        # Explicitly verify 0 registered browsers (all operator tabs closed)
        expect(acc97.telephony_sip_profiles.select(&:browser_registered?)).to be_empty

        rows = rows_builder.call(self)
        3.times { sync_acc97!(rows) }

        expect(acc97.telephony_call_sessions.count).to eq(1)
        session = acc97.telephony_call_sessions.sole
        expect(session).to have_attributes(
          inbox_id: inbox97.id,
          number_binding_id: binding97.id,
          direction: 'inbound',
          status: 'missed',
          from_number: caller_number,
          to_number: new_did,
          answered_at: nil,
          answered_by: nil
        )
        expect(session.conversation).to be_present
        cards = session.conversation.messages.voice_calls
        expect(cards.count).to eq(1)
        expect(cards.sole.content_attributes['data']).to include(
          'status' => 'missed',
          'from_number' => caller_number,
          'to_number' => new_did
        )
        expect(acc60.telephony_call_sessions.count).to eq(0)
      end
    end
  end

  describe 'F4-3: multi-operator ring group (2001 -> 1001 + 1002) answered vs missed convergence' do
    let(:t0) { 30.seconds.ago.change(usec: 0) }

    before do
      mark_registered!(profile97_1001)
      mark_registered!(profile97_1002)
    end

    it 'converges to 1 answered card (0 extra CDR sessions) and heals binding_default DID to NEW when 1001 answers and 1002 misses' do
      # Simulate browser legs arriving BEFORE header or with fallback OLD, then CDR confirms NEW
      leg1 = report_wazo_incoming(profile97_1001, 'rg-ans-1')
      leg2 = report_wazo_incoming(profile97_1002, 'rg-ans-2')
      [leg1, leg2].each { |leg| leg.update!(started_at: t0, created_at: t0) }
      expect(leg1.canonical_logical_call_key).to eq(leg2.canonical_logical_call_key)
      expect(leg1.to_number).to eq(old_did)
      expect(leg1.metadata.dig('metadata', 'to_number_source')).to eq('binding_default')

      claim_and_answer!(profile97_1001, leg1, answered_at: t0 + 3.seconds)
      expect(leg2.reload).to have_attributes(status: 'no_answer', end_reason: 'answered_by_other_operator')

      hangup_or_miss!(profile97_1001, leg1, status: 'completed', reason: 'normal_clearing', ended_at: t0 + 25.seconds)

      # Wazo emits BOTH an unanswered hop for 1002 and an answered hop for 1001 (even with nil conversation_id and differing IDs)
      hops = [
        cdr_row(id: 1001, conv_id: nil, started_at: t0, ended_at: t0 + 3.seconds,
                did: new_did, answered_at: nil, dest_internal_exten: '1002'),
        cdr_row(id: 1002, conv_id: nil, started_at: t0, answered_at: t0 + 3.seconds, ended_at: t0 + 25.seconds,
                did: new_did, dest_internal_exten: '1001')
      ]

      expect { 2.times { sync_acc97!(hops) } }.not_to change(Telephony::CallSession, :count)
      expect(leg1.reload).to have_attributes(status: 'completed', to_number: new_did)
      expect(leg2.reload.to_number).to eq(new_did)

      voice_cards = Message.where(inbox_id: inbox97.id, content_type: :voice_call)
      expect(voice_cards.count).to eq(1)
      expect(voice_cards.sole.content_attributes['data']).to include(
        'status' => 'completed',
        'to_number' => new_did
      )
    end

    it 'converges to 1 answered card when a CDR missed hop is synced BEFORE browser legs report with matching wazo_conversation_id' do
      sync_acc97!([
                    cdr_row(id: 1101, conv_id: 'conv-cdr-first', started_at: t0, ended_at: t0 + 4.seconds,
                            did: new_did, answered_at: nil, dest_internal_exten: '1002')
                  ])
      cdr_session = acc97.telephony_call_sessions.sole
      expect(cdr_session.status).to eq('missed')

      leg1 = report_wazo_incoming(profile97_1001, 'cdr-first-1', extra: { to: new_did, wazo_conversation_id: 'conv-cdr-first' })
      leg2 = report_wazo_incoming(profile97_1002, 'cdr-first-2', extra: { to: new_did, wazo_conversation_id: 'conv-cdr-first' })
      [leg1, leg2].each { |leg| leg.update!(started_at: t0, created_at: t0) }
      expect(leg1.canonical_logical_call_key).to eq(cdr_session.reload.canonical_logical_call_key)
      expect(leg2.canonical_logical_call_key).to eq(cdr_session.canonical_logical_call_key)

      claim_and_answer!(profile97_1001, leg1, answered_at: t0 + 4.seconds)
      expect(cdr_session.reload.status).to eq('in_progress')

      hangup_or_miss!(profile97_1001, leg1, status: 'completed', reason: 'normal_clearing', ended_at: t0 + 20.seconds)

      sync_acc97!([
                    cdr_row(id: 1102, conv_id: 'conv-cdr-first', started_at: t0, answered_at: t0 + 4.seconds,
                            ended_at: t0 + 20.seconds, did: new_did, dest_internal_exten: '1001')
                  ])

      voice_cards = Message.where(inbox_id: inbox97.id, content_type: :voice_call)
      expect(voice_cards.count).to eq(1)
      expect(voice_cards.sole.content_attributes.dig('data', 'status')).to eq('completed')
    end

    it 'converges to 1 answered card without premature terminal-CDR join when browser legs lack wazo_conversation_id' do
      sync_acc97!([
                    cdr_row(id: 1105, conv_id: 'conv-cdr-no-hdr', started_at: t0, ended_at: t0 + 4.seconds,
                            did: new_did, answered_at: nil, dest_internal_exten: '1002')
                  ])
      cdr_session = acc97.telephony_call_sessions.sole

      leg1 = report_wazo_incoming(profile97_1001, 'cdr-nohdr-1', extra: { to: new_did })
      leg2 = report_wazo_incoming(profile97_1002, 'cdr-nohdr-2', extra: { to: new_did })
      [leg1, leg2].each { |leg| leg.update!(started_at: t0, created_at: t0) }
      expect(leg1.canonical_logical_call_key).not_to eq(cdr_session.reload.canonical_logical_call_key)
      expect(leg2.canonical_logical_call_key).to eq(leg1.canonical_logical_call_key)

      claim_and_answer!(profile97_1001, leg1, answered_at: t0 + 4.seconds)
      hangup_or_miss!(profile97_1001, leg1, status: 'completed', reason: 'normal_clearing', ended_at: t0 + 20.seconds)

      sync_acc97!([
                    cdr_row(id: 1106, conv_id: 'conv-cdr-no-hdr', started_at: t0, answered_at: t0 + 4.seconds,
                            ended_at: t0 + 20.seconds, did: new_did, dest_internal_exten: '1001')
                  ])

      expect(cdr_session.reload.status).to eq('completed')
      voice_cards = Message.where(inbox_id: inbox97.id, content_type: :voice_call)
      expect(voice_cards.count).to eq(1)
      expect(voice_cards.sole.content_attributes.dig('data', 'status')).to eq('completed')
    end

    it 'produces 1 missed card and 0 extra CDR sessions when both browsers ring, neither answers, and CDR sync runs later' do
      leg1 = report_wazo_incoming(profile97_1001, 'both-miss-1', extra: { to: new_did })
      leg2 = report_wazo_incoming(profile97_1002, 'both-miss-2', extra: { to: new_did })
      [leg1, leg2].each { |leg| leg.update!(started_at: t0, created_at: t0) }
      hangup_or_miss!(profile97_1001, leg1, status: 'no_answer', reason: 'caller_hangup', ended_at: t0 + 8.seconds)
      hangup_or_miss!(profile97_1002, leg2, status: 'no_answer', reason: 'caller_hangup', ended_at: t0 + 8.seconds)

      before_sessions = acc97.telephony_call_sessions.count
      sync_acc97!([
                    cdr_row(id: 1201, conv_id: 'conv-both-miss', started_at: t0, ended_at: t0 + 8.seconds,
                            did: new_did, dest_internal_exten: '2001')
                  ])

      expect(acc97.telephony_call_sessions.count).to eq(before_sessions)
      voice_cards = Message.where(inbox_id: inbox97.id, content_type: :voice_call)
      expect(voice_cards.count).to eq(1)
      expect(voice_cards.sole.content_attributes['data']).to include('status' => 'missed', 'to_number' => new_did)
    end
  end

  describe 'F4-4: two distinct real calls from the same caller are NEVER over-collapsed' do
    let(:t0) { 2.minutes.ago.change(usec: 0) }

    it 'creates 2 distinct missed sessions and 2 distinct timeline cards for two sequential offline missed calls to NEW' do
      rows = [
        cdr_row(id: 1301, conv_id: nil, started_at: t0, ended_at: t0 + 10.seconds,
                did: new_did, dest_internal_exten: '2001'),
        cdr_row(id: 1302, conv_id: nil, started_at: t0 + 35.seconds, ended_at: t0 + 45.seconds,
                did: new_did, dest_internal_exten: '2001')
      ]

      2.times { sync_acc97!(rows) }

      expect(acc97.telephony_call_sessions.count).to eq(2)
      expect(acc97.telephony_call_sessions.pluck(:status)).to eq(%w[missed missed])
      voice_cards = Message.where(inbox_id: inbox97.id, content_type: :voice_call)
      expect(voice_cards.count).to eq(2)
    end

    it 'keeps two simultaneous calls from the same caller — one to OLD and one to NEW — as 2 distinct calls' do
      mark_registered!(profile97_1001)
      t_simul = 5.seconds.ago.change(usec: 0)
      leg_old = report_wazo_incoming(profile97_1001, 'simul-old', extra: { to: old_did })
      leg_new = report_wazo_incoming(profile97_1001, 'simul-new', extra: { to: new_did })
      [leg_old, leg_new].each { |leg| leg.update!(started_at: t_simul, created_at: t_simul) }

      expect(leg_old.canonical_logical_call_key).not_to eq(leg_new.canonical_logical_call_key)
      hangup_or_miss!(profile97_1001, leg_old, status: 'no_answer', reason: 'caller_hangup', ended_at: t_simul + 4.seconds)
      hangup_or_miss!(profile97_1001, leg_new, status: 'no_answer', reason: 'caller_hangup', ended_at: t_simul + 4.seconds)

      sync_acc97!([
                    cdr_row(id: 1311, conv_id: 'simul-cdr-old', started_at: t_simul, ended_at: t_simul + 4.seconds,
                            did: old_did, dest_internal_exten: '1001'),
                    cdr_row(id: 1312, conv_id: 'simul-cdr-new', started_at: t_simul, ended_at: t_simul + 4.seconds,
                            did: new_did, dest_internal_exten: '1001')
                  ])

      voice_cards = Message.where(inbox_id: inbox97.id, content_type: :voice_call).order(:id)
      expect(voice_cards.count).to eq(2)
      expect(voice_cards.map { |m| m.content_attributes.dig('data', 'to_number') }).to contain_exactly(old_did, new_did)
    end

    it 'preserves a second offline missed call arriving 20s after an earlier answered browser call ended' do
      mark_registered!(profile97_1001)
      call1_start = 45.seconds.ago.change(usec: 0)
      call1_end = call1_start + 10.seconds
      call2_start = call1_end + 20.seconds

      leg1 = report_wazo_incoming(profile97_1001, 'ans-then-miss', extra: { to: new_did })
      leg1.update!(started_at: call1_start, created_at: call1_start)
      claim_and_answer!(profile97_1001, leg1, answered_at: call1_start + 2.seconds)
      hangup_or_miss!(profile97_1001, leg1, status: 'completed', reason: 'normal_clearing', ended_at: call1_end)

      sync_acc97!([
                    cdr_row(id: 1321, conv_id: 'conv-call1', started_at: call1_start, answered_at: call1_start + 2.seconds,
                            ended_at: call1_end, did: new_did, dest_internal_exten: '1001'),
                    cdr_row(id: 1322, conv_id: 'conv-call2', started_at: call2_start, answered_at: nil,
                            ended_at: call2_start + 8.seconds, did: new_did, dest_internal_exten: '2001')
                  ])

      voice_cards = Message.where(inbox_id: inbox97.id, content_type: :voice_call).order(:id)
      expect(voice_cards.count).to eq(2)
      expect(voice_cards.map { |m| m.content_attributes.dig('data', 'status') }).to eq(%w[completed missed])
    end
  end

  describe 'F5: shared Wazo tenant + overlapping 2001/1001 extension isolation (acc 60 vs acc 97) & per-connection auth' do
    let(:t0) { 1.minute.ago.change(usec: 0) }

    it 'strictly rejects acc 60 CDRs, foreign internal contexts, and foreign tenant rows with 0 recording downloads' do
      foreign_rows = [
        # acc 60 inbound missed call in SAME master tenant with SAME group 2001 and SAME exten 1001
        cdr_row(id: 1401, conv_id: 'conv-acc60-1', started_at: t0, ended_at: t0 + 15.seconds,
                did: acc60_did, dest_exten: '2001', dest_internal_exten: '1001',
                dest_internal_context: acc60_internal_context, recordings: [{ 'uuid' => 'rec-acc60' }]),
        # Forged row claiming NEW DID but belonging to acc 60 internal context
        cdr_row(id: 1402, conv_id: 'conv-forged-ctx', started_at: t0, ended_at: t0 + 15.seconds,
                did: new_did, dest_exten: '2001', dest_internal_exten: '1001',
                dest_internal_context: acc60_internal_context, recordings: [{ 'uuid' => 'rec-forged-ctx' }]),
        # Foreign tenant row
        cdr_row(id: 1403, conv_id: 'conv-foreign-tenant', started_at: t0, ended_at: t0 + 15.seconds,
                did: new_did, tenant: 'foreign-tenant-uuid', recordings: [{ 'uuid' => 'rec-foreign-tenant' }]),
        # Legitimate acc 97 answered row while wazo_call_log_sync_recordings_enabled is false
        cdr_row(id: 1404, conv_id: 'conv-acc97-ok', started_at: t0, answered_at: t0 + 3.seconds,
                ended_at: t0 + 20.seconds, did: new_did, dest_internal_exten: '1001',
                recordings: [{ 'uuid' => 'rec-acc97-gated' }])
      ]

      sync_acc97!(foreign_rows)

      expect(acc60.telephony_call_sessions.count).to eq(0)
      expect(acc97.telephony_call_sessions.count).to eq(1)
      expect(acc97.telephony_call_sessions.sole.external_call_ref).to eq('wazo:cdr:conv-acc97-ok')
      expect(client).not_to have_received(:cdr_recording_media)
    end

    it 'admits only allowlisted connection IDs in CallLogSyncJob and leaves acc 60 completely untouched' do
      conn60.update!(metadata: conn60.metadata.merge('wazo_call_log_sync_enabled' => true))

      expect do
        Telephony::Wazo::CallLogSyncJob.perform_now
      end.to have_enqueued_job(Telephony::Wazo::CallLogSyncJob).with(connection_id: conn97.id).exactly(:once)
    end

    it 'builds ApiClient per connection and rejects tokens issued for a mismatched Wazo tenant' do
      conn97.update!(
        metadata: conn97.metadata.merge(
          'wazo_api_url' => 'https://wazo-conn97.example.test',
          'wazo_api_username' => 'onelink-cdr-ro',
          'wazo_api_password_env' => 'SECRET_KEY_BASE'
        )
      )
      expect { Telephony::Wazo::ApiClient.for_connection(conn97) }.to raise_error(Telephony::Error)

      conn97.update!(
        metadata: conn97.metadata.merge('wazo_api_password_env' => 'TELEPHONY_WAZO_CONN97_SECRET')
      )

      with_modified_env(TELEPHONY_WAZO_CONN97_SECRET: 'ephemeral-test-secret') do
        stub_request(:post, 'https://wazo-conn97.example.test/api/auth/0.1/token')
          .with(basic_auth: %w[onelink-cdr-ro ephemeral-test-secret])
          .to_return(
            status: 200,
            body: { data: { token: 'tok-1', metadata: { tenant_uuid: 'wrong-tenant' } } }.to_json,
            headers: { 'Content-Type' => 'application/json' }
          )

        revoke_req = stub_request(:delete, 'https://wazo-conn97.example.test/api/auth/0.1/token/tok-1')
                     .with(headers: { 'X-Auth-Token' => 'tok-1', 'Wazo-Tenant' => shared_tenant_uuid })
                     .to_return(status: 204)

        api_client = Telephony::Wazo::ApiClient.for_connection(conn97)
        expect { api_client.incalls }.to raise_error(Telephony::Error) do |err|
          expect(err.code).to eq('WAZO_TENANT_FORBIDDEN')
        end
        expect(revoke_req).to have_been_requested.once
      end
    end
  end

  describe 'F7: cursor bootstrap, cutover lower-bound clamp, and multi-page pagination' do
    let(:memory_cache) { ActiveSupport::Cache::MemoryStore.new }
    let(:cutover_at) { 5.minutes.ago.change(usec: 0) }

    before do
      allow(Rails).to receive(:cache).and_return(memory_cache)
      conn97.update!(metadata: conn97.metadata.merge('wazo_call_log_sync_not_before' => cutover_at.iso8601))
    end

    it 'round-trips seed_cursor! / read_cursor, clamps expired cursor to not_before, skips pre-cutover rows, and paginates >100 rows' do
      seeded = Telephony::Wazo::CallLogSyncService.seed_cursor!(conn97, at: cutover_at)
      expect(Telephony::Wazo::CallLogSyncService.read_cursor(conn97)).to eq(seeded)

      # Even if cursor is cleared/expired, from_time is clamped to cutover_at (not 15m lookback)
      Telephony::Wazo::CallLogSyncService.clear_cursor!(conn97)
      expect(Telephony::Wazo::CallLogSyncService.read_cursor(conn97)).to be_nil

      page1 = Array.new(100) do |idx|
        # First row is pre-cutover and must be skipped even if returned by API; remaining 99 are foreign/unowned except idx 1
        if idx.zero?
          cdr_row(id: 2000, conv_id: 'pre-cutover', started_at: cutover_at - 30.seconds, ended_at: cutover_at - 10.seconds)
        elsif idx == 1
          cdr_row(id: 2001, conv_id: 'post-cutover-p1', started_at: cutover_at + 10.seconds, ended_at: cutover_at + 20.seconds)
        else
          cdr_row(id: 2000 + idx, conv_id: "noise-#{idx}", started_at: cutover_at + 10.seconds,
                  ended_at: cutover_at + 20.seconds, did: acc60_did, dest_internal_context: acc60_internal_context)
        end
      end
      page2 = [
        cdr_row(id: 2201, conv_id: 'post-cutover-p2', started_at: cutover_at + 60.seconds, ended_at: cutover_at + 75.seconds)
      ]

      expect(client).to receive(:cdr).with(hash_including(from: cutover_at, offset: 0)).ordered.and_return('items' => page1)
      expect(client).to receive(:cdr).with(hash_including(from: cutover_at, offset: 100)).ordered.and_return('items' => page2)

      Telephony::Wazo::CallLogSyncService.new(connection: conn97, client: client).perform

      expect(acc97.telephony_call_sessions.pluck(:external_call_ref))
        .to contain_exactly('wazo:cdr:post-cutover-p1', 'wazo:cdr:post-cutover-p2')
      expect(Telephony::Wazo::CallLogSyncService.read_cursor(conn97)).to be > cutover_at
    end
  end

  describe 'v3 independent late CDR adversarial probes' do
    it 'keeps a finished physical call separate from a newer answered browser redial during late CDR reconciliation' do
      t = Time.current.change(usec: 0)
      sync_acc97!([cdr_row(id: 9101, conv_id: 'prior-distinct-call', started_at: t - 12.seconds, ended_at: t - 2.seconds)])
      first = acc97.telephony_call_sessions.sole
      mark_registered!(profile97_1001)
      second = report_wazo_incoming(profile97_1001, 'newer-browser-redial', extra: { to: new_did })
      second.update!(started_at: t, created_at: t)
      claim_and_answer!(profile97_1001, second, answered_at: t + 1.second)
      hangup_or_miss!(profile97_1001, second, status: 'completed', reason: 'normal_clearing', ended_at: t + 10.seconds)
      expect(second.canonical_logical_call_key).not_to eq(first.reload.canonical_logical_call_key)
      sync_acc97!([cdr_row(id: 9102, conv_id: 'prior-distinct-call', started_at: t - 12.seconds,
                           answered_at: t - 10.seconds, ended_at: t - 2.seconds, dest_internal_exten: '1001')])
      expect(first.reload).to have_attributes(status: 'completed', answered_at: t - 10.seconds)
      expect(second.reload.canonical_logical_call_key).not_to eq(first.canonical_logical_call_key)
      expect(Message.where(inbox_id: inbox97.id, content_type: :voice_call).count).to eq(2)
    end

    it 'keeps an earlier answered browser call separate from a newer offline redial and late CDR hops in reverse order' do
      t = Time.current.change(usec: 0)
      mark_registered!(profile97_1001)
      first = report_wazo_incoming(profile97_1001, 'prior-browser-call', extra: { to: new_did })
      first.update!(started_at: t - 12.seconds, created_at: t - 12.seconds)
      claim_and_answer!(profile97_1001, first, answered_at: t - 10.seconds)
      hangup_or_miss!(profile97_1001, first, status: 'completed', reason: 'normal_clearing', ended_at: t - 2.seconds)

      sync_acc97!([cdr_row(id: 9201, conv_id: 'later-offline-redial', started_at: t, ended_at: t + 8.seconds)])
      second = acc97.telephony_call_sessions.find_by!(external_call_ref: 'wazo:cdr:later-offline-redial')
      expect(second.canonical_logical_call_key).not_to eq(first.reload.canonical_logical_call_key)

      sync_acc97!([cdr_row(id: 9202, conv_id: 'later-offline-redial', started_at: t,
                           answered_at: t + 2.seconds, ended_at: t + 8.seconds, dest_internal_exten: '1001')])
      expect(second.reload).to have_attributes(status: 'completed', answered_at: t + 2.seconds)
      expect(second.canonical_logical_call_key).not_to eq(first.reload.canonical_logical_call_key)
      expect(Message.where(inbox_id: inbox97.id, content_type: :voice_call).count).to eq(2)
    end

    it 'requires a nonempty connection allowlist as claimed by manifest v3' do
      allow(client).to receive(:cdr)
      with_modified_env(TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: '') do
        expect(Telephony::Wazo::CallLogSyncService.sync_enabled_for_connection?(conn97)).to be(false)
        expect(Telephony::Wazo::CallLogSyncService).not_to receive(:new)
        expect { Telephony::Wazo::CallLogSyncJob.perform_now }.not_to have_enqueued_job(Telephony::Wazo::CallLogSyncJob)
        Telephony::Wazo::CallLogSyncJob.perform_now(connection_id: conn97.id)
      end
      expect(client).not_to have_received(:cdr)
    end
  end

  describe 'independent adversarial review probes and R1-R4 regressions' do
    it 'creates exactly one offline OLD missed card after two replays' do
      t = 1.minute.ago
      rows = [cdr_row(id: 8401, conv_id: 'offline-old', started_at: t, ended_at: t + 10.seconds, did: old_did)]
      3.times { sync_acc97!(rows) }
      expect(acc97.telephony_call_sessions.count).to eq(1)
      expect(acc97.telephony_call_sessions.sole.to_number).to eq(old_did)
      expect(Message.where(inbox_id: inbox97.id, content_type: :voice_call).sole.content_attributes.dig('data', 'to_number')).to eq(old_did)
    end

    it 'does not merge a new browser call into a completed offline missed call' do
      t = Time.current.change(usec: 0)
      sync_acc97!([cdr_row(id: 8101, conv_id: 'finished-physical-call', started_at: t - 12.seconds, ended_at: t - 2.seconds)])
      first = acc97.telephony_call_sessions.sole
      mark_registered!(profile97_1001)
      second = report_wazo_incoming(profile97_1001, 'brand-new-physical-call', extra: { to: new_did })
      expect(second.canonical_logical_call_key).not_to eq(first.reload.canonical_logical_call_key)
    end

    it 'does not merge fast browser redials into finished missed or answered CDR calls on OLD or NEW' do
      t = Time.current.change(usec: 0)
      sync_acc97!([
                    cdr_row(id: 8111, conv_id: 'finished-old-missed', started_at: t - 12.seconds, ended_at: t - 2.seconds, did: old_did),
                    cdr_row(id: 8112, conv_id: 'finished-new-ans', started_at: t - 15.seconds, answered_at: t - 12.seconds,
                            ended_at: t - 1.second, did: new_did, dest_internal_exten: '1001')
                  ])
      old_cdr = acc97.telephony_call_sessions.find_by!(external_call_ref: 'wazo:cdr:finished-old-missed')
      new_ans = acc97.telephony_call_sessions.find_by!(external_call_ref: 'wazo:cdr:finished-new-ans')

      mark_registered!(profile97_1001)
      redial_old = report_wazo_incoming(profile97_1001, 'redial-old-1')
      hangup_or_miss!(profile97_1001, redial_old, status: 'no_answer', reason: 'caller_hangup', ended_at: t + 2.seconds)

      redial_new = report_wazo_incoming(profile97_1001, 'redial-new-1', extra: { to: new_did, wazo_conversation_id: 'finished-new-ans' })
      expect(redial_old.canonical_logical_call_key).not_to eq(old_cdr.reload.canonical_logical_call_key)
      expect(redial_new.canonical_logical_call_key).not_to eq(new_ans.reload.canonical_logical_call_key)
    end

    it 'keeps two quick offline calls separate when group CDR has no extension or conversation id' do
      t = 1.minute.ago.change(usec: 0)
      rows = [cdr_row(id: 8201, conv_id: nil, started_at: t, ended_at: t + 5.seconds),
              cdr_row(id: 8202, conv_id: nil, started_at: t + 6.seconds, ended_at: t + 11.seconds)]
      3.times { sync_acc97!(rows) }
      expect(acc97.telephony_call_sessions.count).to eq(2)
      expect(Message.where(inbox_id: inbox97.id, content_type: :voice_call).count).to eq(2)
    end

    it 'keeps rapid offline redials on OLD and post-browser 1s offline redials separate when conversation_id is nil' do
      mark_registered!(profile97_1001)
      t0 = 30.seconds.ago.change(usec: 0)
      leg = report_wazo_incoming(profile97_1001, 'ans-before-fast-redial', extra: { to: old_did })
      leg.update!(started_at: t0, created_at: t0)
      claim_and_answer!(profile97_1001, leg, answered_at: t0 + 2.seconds)
      hangup_or_miss!(profile97_1001, leg, status: 'completed', reason: 'normal_clearing', ended_at: t0 + 8.seconds)

      rows = [
        cdr_row(id: 8211, conv_id: nil, started_at: t0, answered_at: t0 + 2.seconds, ended_at: t0 + 8.seconds,
                did: old_did, dest_internal_exten: '1001'),
        cdr_row(id: 8212, conv_id: nil, started_at: t0 + 8.seconds, ended_at: t0 + 13.seconds,
                did: old_did, dest_internal_exten: '2001'),
        cdr_row(id: 8213, conv_id: nil, started_at: t0 + 14.seconds, ended_at: t0 + 19.seconds,
                did: old_did, dest_internal_exten: '2001')
      ]
      2.times { sync_acc97!(rows) }

      cards = Message.where(inbox_id: inbox97.id, content_type: :voice_call).order(:id)
      expect(cards.count).to eq(3)
      expect(cards.map { |m| m.content_attributes.dig('data', 'status') }).to eq(%w[completed missed missed])
    end

    it 'rejects primary binding updates that take another tenant alias' do
      foreign_binding = inbox60.telephony_number_binding
      foreign_binding.phone_number = new_did
      expect(foreign_binding.save).to be(false)
    end

    it 'rejects a matched DID with wrong incall group on an operator hop' do
      allow(client).to receive(:incalls).and_return([
                                                      { 'destination' => { 'type' => 'group', 'group_id' => 1 },
                                                        'extensions' => [{ 'context' => shared_incall_context,
                                                                           'exten' => new_did.delete_prefix('+') }] }
                                                    ])
      t = 1.minute.ago
      sync_acc97!([cdr_row(id: 8301, conv_id: 'wrong-group', started_at: t, ended_at: t + 10.seconds, dest_internal_exten: '1001')])
      expect(acc97.telephony_call_sessions.count).to eq(0)
    end

    it 'fails closed when incall destination or group evidence is missing, empty, or non-group on operator hops' do
      t = 1.minute.ago
      [
        [],
        [{ 'extensions' => [{ 'context' => shared_incall_context, 'exten' => new_did.delete_prefix('+') }] }],
        [{ 'destination' => {}, 'extensions' => [{ 'context' => shared_incall_context, 'exten' => new_did.delete_prefix('+') }] }],
        [{ 'destination' => { 'type' => 'user', 'user_id' => 1 },
           'extensions' => [{ 'context' => shared_incall_context, 'exten' => new_did.delete_prefix('+') }] }],
        [{ 'destination' => { 'type' => 'group', 'group_id' => nil },
           'extensions' => [{ 'context' => shared_incall_context, 'exten' => new_did.delete_prefix('+') }] }]
      ].each_with_index do |bad_incalls, idx|
        allow(client).to receive(:incalls).and_return(bad_incalls)
        sync_acc97!([
                      cdr_row(id: 8310 + idx, conv_id: "missing-dest-#{idx}", started_at: t,
                              answered_at: t + 2.seconds, ended_at: t + 10.seconds, dest_internal_exten: '1001')
                    ])
      end
      expect(acc97.telephony_call_sessions.count).to eq(0)
    end

    it 'requires explicit wazo_call_log_sync_enabled == true even when connection ID is in CONNECTION_IDS' do
      conn97.update!(metadata: conn97.metadata.except('wazo_call_log_sync_enabled'))
      expect { Telephony::Wazo::CallLogSyncJob.perform_now }.not_to have_enqueued_job(Telephony::Wazo::CallLogSyncJob)

      Telephony::Wazo::CallLogSyncService.new(connection: conn97, client: client).perform
      expect(acc97.telephony_call_sessions.count).to eq(0)
    end

    it 'fails closed when connection metadata omits or has blank/nonpositive wazo_group_id' do
      t = 1.minute.ago
      [nil, '', 0, -1].each_with_index do |bad_group, idx|
        meta = conn97.metadata.except('wazo_group_id')
        meta['wazo_group_id'] = bad_group unless bad_group.nil?
        conn97.update!(metadata: meta)

        allow(client).to receive(:incalls).and_return([
                                                        { 'destination' => { 'type' => 'group', 'group_id' => 1 },
                                                          'extensions' => [{ 'context' => shared_incall_context,
                                                                             'exten' => new_did.delete_prefix('+') }] },
                                                        { 'extensions' => [{ 'context' => shared_incall_context,
                                                                             'exten' => old_did.delete_prefix('+') }] }
                                                      ])
        sync_acc97!([
                      cdr_row(id: 8410 + idx, conv_id: "missing-cfg-group-new-#{idx}", started_at: t, ended_at: t + 10.seconds, did: new_did),
                      cdr_row(id: 8420 + idx, conv_id: "missing-cfg-group-old-#{idx}", started_at: t, ended_at: t + 10.seconds, did: old_did)
                    ])
      end
      expect(acc97.telephony_call_sessions.count).to eq(0)
    end
  end
end
# rubocop:enable RSpec/MultipleMemoizedHelpers,Metrics/ParameterLists,RSpec/MultipleExpectations
