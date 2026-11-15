# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Telephony::Wazo::ApiClient do
  subject(:client) do
    described_class.new(
      base_url: 'https://wazo.example.com',
      username: 'onelink-provisioner',
      password: 'api-password',
      tenant_uuid: 'tenant-uuid'
    )
  end

  it 'authenticates and lists SIP endpoints with the scoped Wazo tenant' do
    stub_request(:post, 'https://wazo.example.com/api/auth/0.1/token')
      .with(basic_auth: %w[onelink-provisioner api-password])
      .to_return(status: 200, body: { data: { token: 'token-value' } }.to_json, headers: { 'Content-Type' => 'application/json' })
    request = stub_request(:get, 'https://wazo.example.com/api/confd/1.1/endpoints/sip?limit=1000')
              .with(headers: { 'X-Auth-Token' => 'token-value', 'Wazo-Tenant' => 'tenant-uuid' })
              .to_return(
                status: 200, body: { items: [{ uuid: 'uuid-1', name: 'endpoint-1' }] }.to_json,
                headers: { 'Content-Type' => 'application/json' }
              )

    expect(client.sip_endpoints).to eq([{ 'uuid' => 'uuid-1', 'name' => 'endpoint-1' }])
    expect(request).to have_been_requested.once
  end

  it 'reads paginated CDRs with the scoped Wazo tenant' do
    stub_request(:post, 'https://wazo.example.com/api/auth/0.1/token')
      .to_return(status: 200, body: { data: { token: 'token-value' } }.to_json)
    stub_request(:get, %r{https://wazo\.example\.com/api/call-logd/1\.0/cdr\?})
      .with { |request| request.uri.query_values['order'] == 'asc' }
      .to_return(status: 400, body: '{}')
    request = stub_request(:get, %r{https://wazo\.example\.com/api/call-logd/1\.0/cdr\?})
              .with(query: { 'from' => '2026-10-06T10:00:00Z', 'until' => '2026-10-06T11:00:00Z',
                             'limit' => '100', 'offset' => '100', 'order' => 'start', 'direction' => 'asc' },
                    headers: { 'X-Auth-Token' => 'token-value', 'Wazo-Tenant' => 'tenant-uuid' })
              .to_return(status: 200, body: { items: [{ id: 'cdr-one' }] }.to_json)

    result = client.cdr(from: Time.zone.parse('2026-10-06T10:00:00Z'),
                        until_time: Time.zone.parse('2026-10-06T11:00:00Z'), offset: 100)

    expect(result['items']).to eq([{ 'id' => 'cdr-one' }])
    expect(request).to have_been_requested.once
  end

  it 'rejects non-HTTPS API URLs' do
    expect do
      described_class.new(base_url: 'http://wazo.example.com', username: 'user', password: 'secret')
    end.to raise_error(Telephony::Error) { |error| expect(error.code).to eq('WAZO_API_URL_INVALID') }
  end

  it 'does not include credentials or response bodies in request errors' do
    stub_request(:post, 'https://wazo.example.com/api/auth/0.1/token')
      .to_return(status: 401, body: 'api-password should never escape')

    expect { client.sip_endpoints }.to raise_error(Telephony::Error) do |error|
      expect(error.message).to eq('Wazo API request failed with HTTP 401')
      expect(error.message).not_to include('api-password')
    end
  end

  it 'uses the Confd graph resource and association paths with tenant isolation', :aggregate_failures do
    stub_request(:post, 'https://wazo.example.com/api/auth/0.1/token')
      .to_return(status: 200, body: { data: { token: 'token-value' } }.to_json)
    headers = { 'X-Auth-Token' => 'token-value', 'Wazo-Tenant' => 'tenant-uuid' }
    user_request = stub_request(:post, 'https://wazo.example.com/api/confd/1.1/users')
                   .with(headers: headers).to_return(status: 201, body: { uuid: 'user-uuid' }.to_json)
    line_request = stub_request(:post, 'https://wazo.example.com/api/confd/1.1/lines')
                   .with(headers: headers).to_return(status: 201, body: { id: 12 }.to_json)
    extension_request = stub_request(:post, 'https://wazo.example.com/api/confd/1.1/extensions')
                        .with(headers: headers).to_return(status: 201, body: { id: 13 }.to_json)
    user_line_request = stub_request(:put, 'https://wazo.example.com/api/confd/1.1/users/user-uuid/lines/12')
                        .with(headers: headers).to_return(status: 204)
    line_extension_request = stub_request(:put, 'https://wazo.example.com/api/confd/1.1/lines/12/extensions/13')
                             .with(headers: headers).to_return(status: 204)
    line_endpoint_request = stub_request(:put, 'https://wazo.example.com/api/confd/1.1/lines/12/endpoints/sip/endpoint-uuid')
                            .with(headers: headers).to_return(status: 204)

    client.create_user({ firstname: 'Operator' })
    client.create_line({ context: 'onelink-test' })
    client.create_extension({ context: 'onelink-test', exten: '101' })
    client.associate_user_line('user-uuid', 12)
    client.associate_line_extension(12, 13)
    client.associate_line_sip_endpoint(12, 'endpoint-uuid')

    expect(user_request).to have_been_requested.once
    expect(line_request).to have_been_requested.once
    expect(extension_request).to have_been_requested.once
    expect(user_line_request).to have_been_requested.once
    expect(line_extension_request).to have_been_requested.once
    expect(line_endpoint_request).to have_been_requested.once
  end

  context 'when reading incalls' do
    before do
      stub_request(:post, 'https://wazo.example.com/api/auth/0.1/token')
        .to_return(status: 200, body: { data: { token: 'token-value' } }.to_json)
    end

    [{}, { items: nil }, { items: {} }, { items: 'invalid' }, [], nil].each do |response|
      it "rejects malformed items in #{response.inspect}" do
        stub_request(:get, 'https://wazo.example.com/api/confd/1.1/incalls?limit=1000')
          .to_return(status: 200, body: response.to_json)
        expect { client.incalls }.to raise_error(Telephony::Error) do |error|
          expect(error.code).to eq('WAZO_API_RESPONSE_INVALID')
        end
      end
    end

    it 'accepts a valid empty items array' do
      stub_request(:get, 'https://wazo.example.com/api/confd/1.1/incalls?limit=1000')
        .to_return(status: 200, body: { items: [] }.to_json)
      expect(client.incalls).to eq([])
    end
  end

  describe '#revoke_token!' do
    it 'returns false without HTTP calls when no token has been acquired' do
      expect(client.revoke_token!).to be(false)
      expect(WebMock).not_to have_requested(:delete, %r{https://wazo\.example\.com/api/auth/0\.1/token})
    end

    it 'revokes the acquired token with X-Auth-Token and Wazo-Tenant and clears cached token' do
      stub_request(:post, 'https://wazo.example.com/api/auth/0.1/token')
        .to_return(status: 200, body: { data: { token: 'token-secret-123' } }.to_json)
      stub_request(:get, 'https://wazo.example.com/api/confd/1.1/incalls?limit=1000')
        .to_return(status: 200, body: { items: [] }.to_json)
      delete_req = stub_request(:delete, 'https://wazo.example.com/api/auth/0.1/token/token-secret-123')
                   .with(headers: { 'Accept' => 'application/json', 'X-Auth-Token' => 'token-secret-123', 'Wazo-Tenant' => 'tenant-uuid' })
                   .to_return(status: 204, body: '')

      client.incalls
      expect(client.revoke_token!).to be(true)
      expect(client.revoke_token!).to be(false)
      expect(delete_req).to have_been_requested.once
    end

    it 'treats HTTP 404 as already revoked' do
      stub_request(:post, 'https://wazo.example.com/api/auth/0.1/token')
        .to_return(status: 200, body: { data: { token: 'token-404' } }.to_json)
      stub_request(:get, 'https://wazo.example.com/api/confd/1.1/incalls?limit=1000')
        .to_return(status: 200, body: { items: [] }.to_json)
      stub_request(:delete, 'https://wazo.example.com/api/auth/0.1/token/token-404')
        .to_return(status: 404, body: '')

      client.incalls
      expect(client.revoke_token!).to be(true)
    end

    it 'returns false without raising and never logs token bytes or body on Faraday error' do
      stub_request(:post, 'https://wazo.example.com/api/auth/0.1/token')
        .to_return(status: 200, body: { data: { token: 'secret-tok-xyz' } }.to_json)
      stub_request(:get, 'https://wazo.example.com/api/confd/1.1/incalls?limit=1000')
        .to_return(status: 200, body: { items: [] }.to_json)
      stub_request(:delete, 'https://wazo.example.com/api/auth/0.1/token/secret-tok-xyz')
        .to_raise(Faraday::TimeoutError.new('timeout secret-tok-xyz body'))

      allow(Rails.logger).to receive(:warn)
      client.incalls
      expect(client.revoke_token!).to be(false)
      expect(Rails.logger).to have_received(:warn).with('[Telephony::Wazo::ApiClient] Token revocation failed: Faraday::TimeoutError')
    end

    it 'revokes a foreign-tenant token before raising WAZO_TENANT_FORBIDDEN' do
      stub_request(:post, 'https://wazo.example.com/api/auth/0.1/token')
        .to_return(status: 200, body: { data: { token: 'foreign-tok-1', metadata: { tenant_uuid: 'other-tenant' } } }.to_json)
      delete_req = stub_request(:delete, 'https://wazo.example.com/api/auth/0.1/token/foreign-tok-1')
                   .with(headers: { 'X-Auth-Token' => 'foreign-tok-1', 'Wazo-Tenant' => 'tenant-uuid' })
                   .to_return(status: 204)

      expect { client.incalls }.to raise_error(Telephony::Error) do |error|
        expect(error.code).to eq('WAZO_TENANT_FORBIDDEN')
      end
      expect(delete_req).to have_been_requested.once
    end
  end

  context 'with node credential isolation' do
    let(:connection) { build(:telephony_provider_connection, metadata: { 'wazo_api_url' => 'https://other.example.test' }) }

    around do |example|
      with_modified_env(TELEPHONY_WAZO_API_URL: 'https://node.example.test', TELEPHONY_WAZO_API_USERNAME: 'node-user',
                        TELEPHONY_WAZO_API_PASSWORD: 'node-secret', TELEPHONY_WAZO_TENANT_UUID: 'node-tenant') { example.run }
    end

    it 'does not borrow a global password for another host' do
      expect { described_class.for_connection(connection) }.to raise_error(Telephony::Error)
    end

    it 'does not borrow a global tenant for another host with explicit credentials' do
      connection.metadata['wazo_api_password_env'] = 'TELEPHONY_WAZO_OTHER_SECRET'
      with_modified_env(TELEPHONY_WAZO_OTHER_SECRET: 'other-secret') do
        expect(described_class.for_connection(connection).tenant_uuid).to be_nil
      end
    end

    it 'shares the configured node secret when the host matches' do
      connection.metadata['wazo_api_url'] = 'https://node.example.test'
      expect(described_class.for_connection(connection).tenant_uuid).to eq('node-tenant')
      expect(connection.metadata).not_to have_key('wazo_api_password')
    end
  end
end
