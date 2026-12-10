# frozen_string_literal: true

require 'rails_helper'
require 'sentry-ruby'

RSpec.describe SentryPiiScrubber do
  it 'strips request bodies, cookies, query strings, sensitive headers, and user PII while preserving user id' do
    env = Rack::MockRequest.env_for(
      '/api/v1/accounts/1/contacts?iin=900101300123&phone=77011112233',
      method: 'POST',
      input: '{"phone_number":"+77011112233","identifier":"900101300123"}'
    )
    env['CONTENT_TYPE'] = 'application/json'
    env['HTTP_AUTHORIZATION'] = 'Bearer secret-token'
    env['HTTP_COOKIE'] = '_session=abc'
    env['HTTP_API_ACCESS_TOKEN'] = 'api-secret'
    env['HTTP_REFERER'] = 'https://app.one-link.kz/contacts?token=secret123'
    env['HTTP_X_REQUEST_ID'] = 'req-123'

    request = Sentry::RequestInterface.new(env: env, send_default_pii: true, rack_env_whitelist: [])
    user = { id: 42, email: 'patient@example.kz', ip_address: '10.0.0.1', username: 'patient' }
    event = Struct.new(:request, :user).new(request, user)

    described_class.scrub!(event)

    expect(request.data).to be_nil
    expect(request.cookies).to be_nil
    expect(request.query_string).to be_nil
    expect(request.url).not_to include('900101300123')
    expect(request.headers.keys.map(&:downcase)).not_to include('authorization', 'cookie', 'api-access-token', 'referer')
    expect(event.user).to eq({ id: 42 })
  end
end
