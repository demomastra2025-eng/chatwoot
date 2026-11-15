# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Telephony::ProviderConnection do
  it 'seeds T0 on first readiness and preserves it across repeat provisioning' do
    connection = create(:telephony_provider_connection, provider_kind: 'wazo')
    expect(connection.metadata).not_to have_key('wazo_call_log_sync_not_before')
    connection.update!(provisioning_status: 'ready')
    floor = connection.reload.metadata.fetch('wazo_call_log_sync_not_before')
    expect(Time.iso8601(floor)).to be_within(2.seconds).of(Time.current)
    connection.update!(provisioning_status: 'pending')
    connection.update!(provisioning_status: 'ready')
    expect(connection.reload.metadata['wazo_call_log_sync_not_before']).to eq(floor)
  end

  it 'does not overwrite an established activation floor with stale metadata' do
    connection = create(:telephony_provider_connection, provider_kind: 'wazo')
    stale = described_class.find(connection.id)
    connection.update!(provisioning_status: 'ready')
    floor = connection.metadata['wazo_call_log_sync_not_before']
    stale.update!(provisioning_status: 'ready')
    expect(stale.reload.metadata['wazo_call_log_sync_not_before']).to eq(floor)
  end
end
