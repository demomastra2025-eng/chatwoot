require 'rails_helper'

RSpec.describe 'Account API shadow training privacy', type: :request do
  let(:account) { create(:account, shadow_training_settings: { mode: 'custom', percentage: 35 }) }
  let(:administrator) { create(:user, account: account, role: :administrator) }
  let(:headers) { administrator.create_new_auth_token }

  it 'does not return internal controls to client administrators' do
    get api_v1_account_path(account), headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).not_to have_key('shadow_training_settings')
    expect(response.body).not_to include('ramp_up', 'shadow_training')
  end

  it 'never exports turn sampling metadata in message events or webhooks' do
    conversation = create(:conversation, account: account)
    message = create(
      :message,
      conversation: conversation, sender: conversation.contact, shadow_training_sampled: true,
      shadow_training_capture_reason: 'thumbs_down', shadow_training_prefetch_request_id: 'synthetic-request'
    )
    [message.push_event_data, message.external_push_event_data, message.webhook_push_event_data].each do |payload|
      expect(payload.to_json).not_to include('shadow_training_sampled', 'shadow_training_capture_reason', 'shadow_training_prefetch_request_id')
    end
  end

  it 'ignores attempts to change internal controls, including nested settings injection' do
    patch api_v1_account_path(account), headers: headers, params: {
      shadow_training_settings: { mode: 'off' },
      settings: { shadow_training_settings: { mode: 'off' } },
      custom_attributes: { shadow_training_settings: { mode: 'off' } }
    }, as: :json

    expect(response).to have_http_status(:ok)
    expect(account.reload.shadow_training_settings).to eq('mode' => 'custom', 'percentage' => 35)
    expect(account.settings).not_to have_key('shadow_training_settings')
    expect(account.custom_attributes).not_to have_key('shadow_training_settings')
  end
end
