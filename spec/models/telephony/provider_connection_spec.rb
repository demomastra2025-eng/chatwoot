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

  it 'preserves durable progress against stale replacement, deletion and rollback' do
    connection = create(:telephony_provider_connection, provider_kind: 'wazo')
    stale = described_class.find(connection.id)
    connection.update!(provisioning_status: 'ready')
    floor = connection.metadata.fetch('wazo_call_log_sync_not_before')
    cursor = 1.hour.ago.change(usec: 0)
    Telephony::Wazo::CallLogSyncService.seed_cursor!(connection, at: cursor)
    [{}, { 'wazo_call_log_sync_not_before' => 1.day.ago.iso8601,
           'wazo_call_log_last_synced_at' => 2.hours.ago.iso8601 }].each do |replacement|
      stale.update!(metadata: replacement)
      expect(connection.reload.metadata).to include('wazo_call_log_sync_not_before' => floor)
      expect(Telephony::Wazo::CallLogSyncService.read_cursor(connection)).to eq(cursor)
    end
    Telephony::Wazo::CallLogSyncService.clear_cursor!(connection)
    expect(connection.reload.metadata).not_to have_key('wazo_call_log_last_synced_at')
    expect(Telephony::Wazo::CallLogSyncService.read_cursor(connection)).to be_nil
  end

  it 'merges stale capacity reports without losing fresh progress or unrelated metadata' do
    connection = create(:telephony_provider_connection, provider_kind: 'wazo')
    stale = described_class.find(connection.id)
    connection.update!(provisioning_status: 'ready', metadata: { 'unrelated' => 'fresh' })
    floor = connection.metadata.fetch('wazo_call_log_sync_not_before')
    cursor = 1.hour.ago.change(usec: 0)
    Telephony::Wazo::CallLogSyncService.seed_cursor!(connection, at: cursor)
    Telephony::Wazo::ChannelCapacityService.new(connection: stale).report_provider_rejection!(reason_code: 'CONGESTION', active_count: 2)
    Rails.cache.delete(Telephony::Wazo::CallLogSyncService.cursor_key_for(connection.id))
    expect(connection.reload.metadata).to include('wazo_call_log_sync_not_before' => floor, 'unrelated' => 'fresh', 'detected_channel_limit' => 2)
    expect(Telephony::Wazo::CallLogSyncService.read_cursor(connection)).to eq(cursor)
  end

  it 'merges unchanged stale keys and permits explicit deletion only from an up-to-date snapshot' do
    connection = create(:telephony_provider_connection, provider_kind: 'wazo', metadata: { 'shared' => 'old' })
    stale = described_class.find(connection.id)
    connection.update!(provisioning_status: 'ready', metadata: { 'shared' => 'new' })
    stale.update!(metadata: stale.metadata.merge('own' => 'value'), provisioning_status: 'ready')
    expect(connection.reload.metadata).to include('shared' => 'new', 'own' => 'value')
    connection.update!(metadata: connection.metadata.except('wazo_call_log_sync_not_before'))
    expect(connection.reload.metadata).not_to have_key('wazo_call_log_sync_not_before')
  end
end
