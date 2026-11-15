require 'rails_helper'

RSpec.describe 'Webphone channel capacity', type: :request do
  let(:account) { create(:account) }
  let(:administrator) { create(:user, account: account, role: :administrator) }
  let(:headers) { administrator.create_new_auth_token }
  let(:path) { "/api/v1/accounts/#{account.id}/telephony/webphone/channel_capacity" }

  before { account.enable_features!('channel_voice') }

  def read_capacity(params = {})
    # Authenticate and materialize fixtures before observing request side effects.
    request_headers = headers
    administrator.activate_auth_client!(request_headers.fetch('client'))
    request_path = path
    writes = []
    subscriber = lambda do |*args|
      sql = args.last[:sql].to_s
      writes << sql if sql.match?(/\A\s*(INSERT|UPDATE|DELETE)\b/i)
    end
    ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') do
      get request_path, params: params, headers: request_headers, as: :json
    end
    expect(writes).to be_empty
  end

  it 'returns the payload envelope with nil capacity when no Wazo connection exists' do
    expect(Telephony::Wazo::ChannelCapacityService).not_to receive(:new)
    read_capacity
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq('payload' => { 'capacity' => nil, 'transfer_targets' => [] })
  end

  it 'returns the existing snapshot and transfer target without provisioning or capacity probes' do
    connection = create(:telephony_provider_connection, account: account, provider_kind: 'wazo', status: 'active')
    channel = create(:channel_voice, account: account, provider: 'wazo',
                                     provider_config: { provider_connection_id: connection.id, number_ref: 'synthetic-number' })
    target = create(:user, account: account)
    create(:telephony_sip_profile, account: account, inbox: channel.inbox, user: target,
                                   provider_connection: connection, status: 'active', enabled: true, internal_extension: '602')
    snapshot = { 'max_channels' => 10, 'outbound_available' => true }
    capacity_service = instance_double(Telephony::Wazo::ChannelCapacityService, snapshot: snapshot)
    expect(Telephony::Wazo::ChannelCapacityService).to receive(:new).with(connection: connection).and_return(capacity_service)
    expect(Rails.cache).not_to receive(:write)
    expect(Telephony::Wazo::ProvisioningService).not_to receive(:new)

    read_capacity(inbox_id: channel.inbox.id)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq('payload' => {
                                         'capacity' => snapshot,
                                         'transfer_targets' => [{ 'user_id' => target.id, 'name' => target.name, 'internal_extension' => '602' }]
                                       })
  end
end
