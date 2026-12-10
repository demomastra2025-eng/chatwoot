# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Telephony Calls Security', type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:account) { create(:account) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:other_agent) { create(:user, account: account, role: :agent) }
  let(:assigned_inbox) { create(:channel_voice, :sipuni, account: account, phone_number: '+15550001111').inbox }
  let(:unassigned_inbox) { create(:channel_voice, :sipuni, account: account, phone_number: '+15550002222').inbox }
  let(:assigned_conversation) { create(:conversation, account: account, inbox: assigned_inbox, assignee: agent) }
  let(:other_conversation) { create(:conversation, account: account, inbox: assigned_inbox, assignee: other_agent) }
  let(:unassigned_conversation) { create(:conversation, account: account, inbox: unassigned_inbox) }
  let!(:assigned_call) do
    create(:telephony_call_session, account: account, inbox: assigned_inbox,
                                    conversation: assigned_conversation,
                                    number_binding: assigned_inbox.telephony_number_binding,
                                    external_call_ref: 'assigned-call-1',
                                    started_at: Time.zone.parse('2026-10-20 12:00'))
  end
  let!(:unassigned_call) do
    create(:telephony_call_session, account: account, inbox: unassigned_inbox,
                                    conversation: unassigned_conversation,
                                    number_binding: unassigned_inbox.telephony_number_binding,
                                    external_call_ref: 'unassigned-call-2',
                                    started_at: Time.zone.parse('2026-10-20 12:05'))
  end

  before do
    account.enable_features!('channel_voice')
    assigned_inbox.inbox_members.find_or_create_by!(user: agent)
    unassigned_inbox.inbox_members.where(user: agent).destroy_all
  end

  it 'scopes calls#index for non-admin agents to assigned inboxes only' do
    get "/api/v1/accounts/#{account.id}/telephony/calls", headers: agent.create_new_auth_token

    expect(response).to have_http_status(:ok)
    refs = response.parsed_body.fetch('payload').pluck('call_ref')
    expect(refs).to contain_exactly('assigned-call-1')
  end

  it 'enforces custom role conversation visibility in calls#index' do
    role = create(:custom_role, account: account, permissions: ['conversation_participating_manage'])
    account.account_users.find_by!(user: agent).update!(custom_role: role)
    create(:telephony_call_session, account: account, inbox: assigned_inbox,
                                    conversation: other_conversation,
                                    number_binding: assigned_inbox.telephony_number_binding,
                                    external_call_ref: 'other-agent-call-3',
                                    started_at: Time.zone.parse('2026-10-20 12:10'))

    get "/api/v1/accounts/#{account.id}/telephony/calls", headers: agent.create_new_auth_token

    expect(response).to have_http_status(:ok)
    refs = response.parsed_body.fetch('payload').pluck('call_ref')
    expect(refs).to contain_exactly('assigned-call-1')
  end

  it 'blocks non-admin agents from viewing calls in unassigned inboxes via calls#show' do
    get "/api/v1/accounts/#{account.id}/telephony/calls/#{unassigned_call.external_call_ref}",
        headers: agent.create_new_auth_token

    expect(response).to have_http_status(:unauthorized)
  end

  it 'allows administrators to view all account calls' do
    get "/api/v1/accounts/#{account.id}/telephony/calls/#{unassigned_call.external_call_ref}",
        headers: admin.create_new_auth_token

    expect(response).to have_http_status(:ok)
  end

  it 'rejects CSV bulk call export for regular agents without admin or report_manage role' do
    get "/api/v1/accounts/#{account.id}/telephony/calls/export",
        params: { since: '2026-10-20', until: '2026-10-21', format: 'csv' },
        headers: agent.create_new_auth_token

    expect(response).to have_http_status(:unauthorized)
  end

  it 'expires signed call recording playback tokens after TOKEN_TTL and rejects legacy v1 tokens' do
    storage_key = 'voice-recordings/1/assigned-call-1/recording.wav'
    token = Telephony::CallRecordingPlaybackUrl.token_for(assigned_call, storage_key: storage_key)
    legacy_v1_token = Rails.application.message_verifier(:telephony_call_recording_playback).generate(
      {
        account_id: assigned_call.account_id,
        call_session_id: assigned_call.id,
        call_ref: assigned_call.external_call_ref,
        storage_key: storage_key
      },
      purpose: :telephony_call_recording_playback
    )

    expect(
      Telephony::CallRecordingPlaybackUrl.valid?(token: token, call_session: assigned_call, storage_key: storage_key)
    ).to be(true)
    expect(
      Telephony::CallRecordingPlaybackUrl.valid?(token: legacy_v1_token, call_session: assigned_call, storage_key: storage_key)
    ).to be(true)

    ClimateControl.modify(REJECT_LEGACY_RECORDING_TOKENS: 'true') do
      expect(
        Telephony::CallRecordingPlaybackUrl.valid?(token: legacy_v1_token, call_session: assigned_call, storage_key: storage_key)
      ).to be(false)
      expect(
        Telephony::CallRecordingPlaybackUrl.valid?(token: token, call_session: assigned_call, storage_key: storage_key)
      ).to be(true)
    end

    travel Telephony::CallRecordingPlaybackUrl::TOKEN_TTL + 1.minute do
      expect(
        Telephony::CallRecordingPlaybackUrl.valid?(token: token, call_session: assigned_call, storage_key: storage_key)
      ).to be(false)
    end
  end
end
