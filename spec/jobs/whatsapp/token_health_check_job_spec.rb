require 'rails_helper'

RSpec.describe Whatsapp::TokenHealthCheckJob do
  let(:health_service) { instance_double(Whatsapp::TokenHealthCheckService, perform: true) }

  before do
    allow(Whatsapp::TokenHealthCheckService).to receive(:new).and_return(health_service)
  end

  it 'checks active WhatsApp Cloud channels and skips demo_seed channels' do
    live_channel = create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false)
    demo_channel = create(
      :channel_whatsapp,
      provider: 'whatsapp_cloud',
      provider_config: {
        'api_key' => 'demo-seed-token',
        'business_account_id' => 'demo-waba-1',
        'phone_number_id' => 'demo-phone-1',
        'demo_seed' => true
      },
      sync_templates: false,
      validate_provider_config: false
    )

    described_class.perform_now

    expect(Whatsapp::TokenHealthCheckService).to have_received(:new).with(live_channel).once
    expect(Whatsapp::TokenHealthCheckService).not_to have_received(:new).with(demo_channel)
    expect(demo_channel.reload.reauthorization_required?).to be(false)
  end
end
