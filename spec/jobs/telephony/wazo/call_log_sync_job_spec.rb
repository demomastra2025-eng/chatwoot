# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Telephony::Wazo::CallLogSyncJob do
  let(:connection) do
    create(:telephony_provider_connection, provider_kind: 'wazo', status: 'active', provisioning_status: 'ready',
                                           metadata: { wazo_call_log_sync_enabled: true, wazo_call_log_sync_not_before: 7.days.ago.iso8601,
                                                       wazo_group_id: 2,
                                                       wazo_call_log_sync_operator_extension: '101' })
  end

  around do |example|
    with_modified_env(TELEPHONY_WAZO_API_URL: 'https://node.example.test', TELEPHONY_WAZO_API_USERNAME: 'test',
                      TELEPHONY_WAZO_API_PASSWORD: 'synthetic') { example.run }
  end

  it 'does nothing when the global flag is off' do
    connection
    with_modified_env(TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED: 'false',
                      TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: connection.id.to_s) do
      expect(Telephony::Wazo::CallLogSyncService).not_to receive(:new)
      expect(described_class.perform_now).to be_nil
    end
  end

  %w[false 0].each do |flag|
    it "returns disabled for a targeted sync when the global flag is #{flag.inspect}" do
      with_modified_env(TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED: flag,
                        TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: connection.id.to_s) do
        expect(Telephony::Wazo::CallLogSyncService).not_to receive(:new)
        expect(described_class.perform_now(connection_id: connection.id)).to eq(
          ok: false, synced: false, skipped: :disabled, connection_id: connection.id
        )
      end
    end
  end

  [:missing, :inactive, :disabled].each do |state|
    it "rejects a #{state} connection without running the service" do
      connection.update!(status: 'disabled') if state == :inactive
      connection.update!(metadata: { wazo_call_log_sync_enabled: false }) if state == :disabled
      id = state == :missing ? -1 : connection.id
      reason = [:missing, :inactive].include?(state) ? :not_found : :disabled

      with_modified_env(TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED: 'true',
                        TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: connection.id.to_s) do
        expect(Telephony::Wazo::CallLogSyncService).not_to receive(:new)
        expect(described_class.perform_now(connection_id: id)).to eq(ok: false, synced: false, skipped: reason, connection_id: id)
      end
    end
  end

  [:no_bindings, :disabled, nil, true].each do |status|
    it "rejects a service result of #{status.inspect}" do
      allow(Redis::LockManager).to receive(:new).and_return(instance_double(Redis::LockManager, lock: true, unlock: true))
      service = instance_double(Telephony::Wazo::CallLogSyncService, perform: status)
      allow(Telephony::Wazo::CallLogSyncService).to receive(:new).and_return(service)

      with_modified_env(TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED: 'true',
                        TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: connection.id.to_s) do
        expect(described_class.perform_now(connection_id: connection.id)).to eq(
          ok: false, synced: false, skipped: :no_bindings, connection_id: connection.id
        )
      end
    end
  end

  it 'accepts only a real service sync that executed sync_cdrs! without an error' do
    allow(Redis::LockManager).to receive(:new).and_return(instance_double(Redis::LockManager, lock: true, unlock: true))
    service = Telephony::Wazo::CallLogSyncService.new(connection: connection)
    allow(Telephony::Wazo::CallLogSyncService).to receive(:new).and_return(service)
    allow(service).to receive(:bindings).and_return([instance_double(Telephony::NumberBinding)])
    expect(service).to receive(:sync_cdrs!).once.and_call_original
    client = instance_double(Telephony::Wazo::ApiClient, cdr: { 'items' => [] }, revoke_token!: true, tenant_uuid: 'synthetic-tenant')
    allow(Telephony::Wazo::ApiClient).to receive(:for_connection).with(connection).and_return(client)

    with_modified_env(TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED: 'true',
                      TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: connection.id.to_s,
                      TELEPHONY_WAZO_TENANT_UUID: 'synthetic-tenant') do
      result = described_class.perform_now(connection_id: connection.id)
      expect(result[:ok] == true && result[:synced] == true).to be(true)
      expect(client).to have_received(:cdr).once
      expect(client).to have_received(:revoke_token!).once
    end
  end

  it 'fans out ready connections despite a stale positive allowlist' do
    connection
    with_modified_env(TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED: nil, TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: '51,55') do
      expect { described_class.perform_now }.to have_enqueued_job(described_class).with(connection_id: connection.id)
    end
  end

  it 'fans out per-connection jobs when called without connection_id' do
    connection
    with_modified_env(TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED: 'true',
                      TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: connection.id.to_s) do
      expect do
        described_class.perform_now
      end.to have_enqueued_job(described_class).with(connection_id: connection.id)
    end
  end

  it 'runs CallLogSyncService under a per-connection Redis mutex lock when connection_id is given' do
    lock_manager = instance_double(Redis::LockManager, lock: true, unlock: true)
    allow(Redis::LockManager).to receive(:new).and_return(lock_manager)
    service = instance_double(Telephony::Wazo::CallLogSyncService, perform: :synced)
    allow(Telephony::Wazo::CallLogSyncService).to receive(:new).with(connection: connection).and_return(service)

    with_modified_env(TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED: 'true',
                      TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: connection.id.to_s) do
      expect(described_class.perform_now(connection_id: connection.id)).to eq(ok: true, synced: true, connection_id: connection.id)
    end

    expect(lock_manager).to have_received(:lock).with(
      "TELEPHONY::WAZO_CALL_LOG_SYNC_MUTEX::#{connection.id}", 90.seconds
    )
    expect(service).to have_received(:perform).once
    expect(lock_manager).to have_received(:unlock).with(
      "TELEPHONY::WAZO_CALL_LOG_SYNC_MUTEX::#{connection.id}"
    )
  end

  it 'skips execution when another worker holds the per-connection Redis lock' do
    lock_manager = instance_double(Redis::LockManager, lock: false)
    allow(Redis::LockManager).to receive(:new).and_return(lock_manager)

    with_modified_env(TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED: 'true',
                      TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: connection.id.to_s) do
      expect(Telephony::Wazo::CallLogSyncService).not_to receive(:new)
      result = described_class.perform_now(connection_id: connection.id)
      expect(result).to eq(ok: false, synced: false, skipped: :locked, connection_id: connection.id)
      expect(result[:ok] == true).to be(false)
    end
  end

  it 'returns an explicit sanitized HTTP 400 failure without raising into periodic retries' do
    connection
    lock_manager = instance_double(Redis::LockManager, lock: true, unlock: true)
    allow(Redis::LockManager).to receive(:new).and_return(lock_manager)
    allow(Rails.logger).to receive(:error)
    service = instance_double(Telephony::Wazo::CallLogSyncService)
    allow(Telephony::Wazo::CallLogSyncService).to receive(:new).and_return(service)
    error = Telephony::Error.new(code: 'WAZO_API_REQUEST_FAILED', message: 'synthetic-private-body', details: { http_status: 400 })
    allow(service).to receive(:perform).and_raise(error)

    with_modified_env(TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED: 'true',
                      TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: connection.id.to_s) do
      result = described_class.perform_now(connection_id: connection.id)
      expect(result).to eq(ok: false, synced: false, connection_id: connection.id, error_class: 'Telephony::Error',
                           error_code: 'WAZO_API_REQUEST_FAILED', http_status: 400)
      expect(result[:ok] == true).to be(false)
      expect(Rails.logger).to have_received(:error).with(
        "WAZO_CDR_SYNC_FAILED connection_id=#{connection.id} error_class=Telephony::Error error_code=WAZO_API_REQUEST_FAILED http_status=400"
      )
      expect(lock_manager).to have_received(:unlock)
    end
  end
end
