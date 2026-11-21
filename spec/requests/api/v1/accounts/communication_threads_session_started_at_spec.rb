# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Communication Threads session_started_at serialization', type: :request do
  let(:account) { create(:account).tap { |record| record.enable_features!('communication_threads') } }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:headers) { agent.create_new_auth_token }

  it 'serializes session_started_at consistently across HTTP index, HTTP show, and RealtimeUpdateService', :aggregate_failures do
    conversation = create(:conversation, account: account)
    create(:inbox_member, user: agent, inbox: conversation.inbox)
    create(:message, account: account, conversation: conversation, message_type: :incoming, created_at: 3.hours.ago)
    thread = conversation.reload.communication_thread

    get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}", headers: headers, as: :json
    expect(response).to have_http_status(:success)
    expect(response.parsed_body).to include('session_started_at' => nil)

    reset_at = 1.hour.ago.change(usec: 0)
    thread.update!(session_started_at: reset_at)

    get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}", headers: headers, as: :json
    expect(response).to have_http_status(:success)
    expect(response.parsed_body['session_started_at']).to eq(reset_at.to_i)

    get "/api/v1/accounts/#{account.id}/communication_threads", headers: headers, as: :json
    expect(response).to have_http_status(:success)
    listed_thread = response.parsed_body.dig('data', 'payload')&.find { |item| item['id'] == thread.display_id }
    expect(listed_thread['session_started_at']).to eq(reset_at.to_i)
    expect(listed_thread['last_non_activity_message']).to be_nil

    broadcasts = []
    allow(ActionCableBroadcastJob).to receive(:perform_later) do |members, event, payload|
      broadcasts << [members, event, payload]
    end
    CommunicationThreads::RealtimeUpdateService.new(
      communication_thread_id: thread.id,
      source_conversation_id: conversation.id,
      source_event: 'conversation.updated'
    ).perform
    realtime_payload = broadcasts.find { |_m, event, _p| event == 'communication_thread.updated' }.last
    expect(realtime_payload[:session_started_at]).to eq(reset_at.to_i)
    expect(realtime_payload[:last_non_activity_message]).to be_nil
  end
end
