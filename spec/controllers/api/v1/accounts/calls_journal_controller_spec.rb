require 'rails_helper'

RSpec.describe 'Calls Journal API', type: :request do
  let(:account) { create(:account) }
  let(:admin) { create(:user, :administrator, account: account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:contact) { create(:contact, account: account, name: 'Aset', phone_number: '+77072817060') }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }

  describe 'GET /api/v1/accounts/:account_id/calls_journal' do
    it 'returns unauthorized for unauthenticated users' do
      get "/api/v1/accounts/#{account.id}/calls_journal", as: :json
      expect(response).to have_http_status(:unauthorized)
    end

    it 'returns voice call journal entries for authenticated users' do
      voice_msg = create(
        :message,
        account: account,
        inbox: inbox,
        conversation: conversation,
        message_type: :incoming,
        content_type: :voice_call,
        content: 'Voice Call',
        content_attributes: {
          data: {
            call_direction: 'inbound',
            status: 'no_answer',
            duration: 15,
            from_number: '+77072817060'
          }
        }
      )

      get "/api/v1/accounts/#{account.id}/calls_journal",
          headers: admin.create_new_auth_token,
          as: :json

      expect(response).to have_http_status(:success)
      body = response.parsed_body
      expect(body['meta']['count']).to eq(1)
      expect(body['meta']['missed_count']).to eq(1)
      expect(body['payload'].first['message_id']).to eq(voice_msg.id)
      expect(body['payload'].first['missed']).to be(true)
    end
  end
end
