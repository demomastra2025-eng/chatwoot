# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'In-chat Messages Search API', type: :request do
  let(:account) { create(:account) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:contact) { create(:contact, account: account) }
  let(:inbox_a) { create(:inbox, account: account) }
  let(:inbox_b) { create(:inbox, account: account) }

  before do
    account.enable_features!('communication_threads')
    InboxMember.where(inbox: inbox_b, user: agent).delete_all
    create(:inbox_member, inbox: inbox_a, user: agent) unless InboxMember.exists?(inbox: inbox_a, user: agent)
  end

  describe 'GET /api/v1/accounts/:account_id/communication_threads/:id/messages/search' do
    let!(:thread) do
      create(
        :communication_thread,
        account: account,
        contact: contact,
        session_started_at: 1.day.ago
      )
    end
    let!(:conv_a) { create(:conversation, account: account, inbox: inbox_a, contact: contact) }
    let!(:conv_b) { create(:conversation, account: account, inbox: inbox_b, contact: contact) }

    before do
      [conv_a, conv_b].each do |conversation|
        next if CommunicationThreadConversation.exists?(conversation: conversation)

        create(:communication_thread_conversation, account: account, communication_thread: thread, conversation: conversation)
      end
      thread.update!(session_started_at: 1.day.ago)
    end

    it 'searches across all accessible channels including pre-session history and voice transcripts' do
      old_msg = create(
        :message,
        account: account,
        inbox: inbox_a,
        conversation: conv_a,
        content: 'Архивный заказ #991',
        created_at: 5.days.ago
      )
      voice_msg = create(
        :message,
        account: account,
        inbox: inbox_b,
        conversation: conv_b,
        content: nil,
        created_at: 2.hours.ago
      )
      voice_msg.attachments.create!(
        account: account,
        file_type: :audio,
        meta: { 'transcribed_text' => 'Уточнение по заказу #991' }
      )

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages/search",
          params: { q: '#991' },
          headers: admin.create_new_auth_token,
          as: :json

      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body['meta']).to include('total_count' => 2, 'truncated' => false, 'query' => '#991')
      expect(body['payload'].pluck('id')).to eq([old_msg.id, voice_msg.id])
      expect(body['payload'].pluck('match_source')).to eq(%w[content audio_transcript])
    end

    it 'opens an old result with the surrounding accessible messages and pagination cursors' do
      earlier = create(:message, account: account, inbox: inbox_a, conversation: conv_a, created_at: 4.days.ago)
      match = create(:message, account: account, inbox: inbox_a, conversation: conv_a, created_at: 3.days.ago)
      later = create(:message, account: account, inbox: inbox_a, conversation: conv_a, created_at: 2.days.ago)
      create(:message, account: account, inbox: inbox_a, conversation: conv_a, created_at: 1.hour.ago)
      create(:message, account: account, inbox: inbox_b, conversation: conv_b, created_at: match.created_at + 1.minute)

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages",
          params: { around: match.id, around_limit: 1 },
          headers: agent.create_new_auth_token,
          as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch('payload').pluck('id')).to eq([earlier.id, match.id, later.id])
      expect(response.parsed_body.fetch('meta')).to include('has_more_before' => false, 'has_more_after' => true)
    end

    it 'enforces inbox permission scoping for non-admin agents' do
      allowed_msg = create(:message, account: account, inbox: inbox_a, conversation: conv_a, content: 'Секрет доступный')
      forbidden_msg = create(:message, account: account, inbox: inbox_b, conversation: conv_b, content: 'Секрет закрытый')

      get "/api/v1/accounts/#{account.id}/communication_threads/#{thread.display_id}/messages/search",
          params: { q: 'Секрет' },
          headers: agent.create_new_auth_token,
          as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['payload'].pluck('id')).to eq([allowed_msg.id])
      expect(response.parsed_body['payload'].pluck('id')).not_to include(forbidden_msg.id)
    end
  end

  describe 'GET /api/v1/accounts/:account_id/conversations/:conversation_id/messages/search' do
    let!(:conversation) { create(:conversation, account: account, inbox: inbox_a, contact: contact) }
    let!(:other_conversation) { create(:conversation, account: account, inbox: inbox_a, contact: contact) }

    it 'searches only within the target conversation including call transcript summaries' do
      m1 = create(:message, account: account, inbox: inbox_a, conversation: conversation, content: 'Оплата картой', created_at: 2.hours.ago)
      m2 = create(
        :message,
        account: account,
        inbox: inbox_a,
        conversation: conversation,
        content: 'Voice Call',
        content_type: :voice_call,
        content_attributes: {
          data: {
            transcript_summary: 'Клиент подтвердил оплата картой при получении'
          }
        },
        created_at: 1.hour.ago
      )
      create(:message, account: account, inbox: inbox_a, conversation: other_conversation, content: 'Оплата картой в другом чате')

      get "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/search",
          params: { q: 'оплата картой' },
          headers: admin.create_new_auth_token,
          as: :json

      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body['meta']).to include('total_count' => 2, 'truncated' => false)
      expect(body['payload'].pluck('id')).to eq([m1.id, m2.id])
      expect(body['payload'].pluck('match_source')).to eq(%w[content call_transcript])
    end

    it 'returns unauthorized for unauthenticated callers' do
      get "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/search",
          params: { q: 'hello' },
          as: :json

      expect(response).to have_http_status(:unauthorized)
    end
  end
end
