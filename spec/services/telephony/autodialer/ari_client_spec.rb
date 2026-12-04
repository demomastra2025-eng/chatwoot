require 'rails_helper'

RSpec.describe Telephony::Autodialer::AriClient do
  let(:origin) { 'http://127.0.0.1:8088/ari' }
  let(:attempt) { create(:telephony_autodialer_attempt) }
  let(:setting) { build(:telephony_autodialer_setting, allowlisted_numbers: ['+12025550101']) }

  around do |example|
    with_modified_env(
      'AUTODIALER_ARI_URL' => origin, 'AUTODIALER_ARI_USER' => 'fake',
      'AUTODIALER_ARI_PASSWORD' => 'fake', 'AUTODIALER_ARI_ENDPOINT' => 'synthetic'
    ) { example.run }
  end

  it 'checks the allowlist before any ARI route or channel is used' do
    create_request = stub_request(:post, "#{origin}/channels/create")
    expect { described_class.new.create(attempt, '+12025550102', setting) }.to raise_error(described_class::Error, 'destination rejected')
    expect(create_request).not_to have_been_requested
  end

  it 'creates the non-optimizable Local pair with reserved identifiers and does a separate dial' do
    app = described_class::APPLICATION
    create_request = stub_request(:post, "#{origin}/channels/create").with(
      query: {
        endpoint: "Local/+12025550101@#{app}/n", app: app, appArgs: attempt.idempotency_key,
        channelId: attempt.ari_channel_id, otherChannelId: attempt.other_channel_id, formats: 'alaw,ulaw'
      },
      basic_auth: %w[fake fake]
    ).to_return(status: 200, body: { id: attempt.ari_channel_id }.to_json)
    dial_request = stub_request(:post, "#{origin}/channels/#{attempt.ari_channel_id}/dial").with(query: { timeout: '25' }).to_return(status: 204)

    client = described_class.new
    expect(client.create(attempt, '+12025550101', setting)).to eq('id' => attempt.ari_channel_id)
    client.dial(attempt)
    expect(create_request).to have_been_requested.once
    expect(dial_request).to have_been_requested.once
  end

  it 'reconciles an exact set of channels and releases only after they disappear' do
    id = attempt.ari_channel_id
    get_request = stub_request(:get, "#{origin}/channels/#{id}")
                  .to_return({ status: 200, body: { id: id, state: 'Up' }.to_json }, { status: 404 })
    delete_request = stub_request(:delete, "#{origin}/channels/#{id}").to_return(status: 204)
    client = described_class.new

    expect(client.reconcile([id])).to eq(id => { 'id' => id, 'state' => 'Up' })
    expect(client.terminate([id])).to be true
    expect(get_request).to have_been_requested.twice
    expect(delete_request).to have_been_requested.once
  end

  it 'surfaces an ambiguous POST timeout without retrying it' do
    request = stub_request(:post, "#{origin}/channels/#{attempt.ari_channel_id}/dial").with(query: { timeout: '25' }).to_timeout
    expect { described_class.new.dial(attempt) }.to raise_error(described_class::TransportError)
    expect(request).to have_been_requested.once
  end

  it 'requires a loopback ARI tunnel destination' do
    with_modified_env('AUTODIALER_ARI_URL' => 'http://invalid.example.test/ari') do
      expect(described_class).not_to be_configured
    end
  end
end
