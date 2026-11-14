# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Telephony::Wazo::CallLogSyncJob do
  let(:connection) do
    create(:telephony_provider_connection, provider_kind: 'wazo', status: 'active',
                                           metadata: { wazo_call_log_sync_enabled: true,
                                                       wazo_group_id: 2,
                                                       wazo_call_log_sync_operator_extension: '101' })
  end

  it 'does nothing when the global flag is off' do
    connection
    with_modified_env(TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED: nil,
                      TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: connection.id.to_s) do
      expect(Telephony::Wazo::CallLogSyncService).not_to receive(:new)
      described_class.perform_now
    end
  end

  it 'fails closed with zero syncs when TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS is empty' do
    connection
    with_modified_env(TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED: 'true',
                      TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: '') do
      expect(Telephony::Wazo::CallLogSyncService).not_to receive(:new)
      expect { described_class.perform_now }.not_to have_enqueued_job(described_class)
      described_class.perform_now(connection_id: connection.id)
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
    service = instance_double(Telephony::Wazo::CallLogSyncService, perform: true)
    allow(Telephony::Wazo::CallLogSyncService).to receive(:new).with(connection: connection).and_return(service)

    with_modified_env(TELEPHONY_WAZO_CALL_LOG_SYNC_ENABLED: 'true',
                      TELEPHONY_WAZO_CALL_LOG_SYNC_CONNECTION_IDS: connection.id.to_s) do
      expect(described_class.perform_now(connection_id: connection.id)).to eq(ok: true, connection_id: connection.id)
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
      expect(described_class.perform_now(connection_id: connection.id)).to eq(ok: true, skipped: :locked, connection_id: connection.id)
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
      expect(result).to eq(ok: false, connection_id: connection.id, error_class: 'Telephony::Error',
                           error_code: 'WAZO_API_REQUEST_FAILED', http_status: 400)
      expect(result[:ok] == true).to be(false)
      expect(Rails.logger).to have_received(:error).with(
        "WAZO_CDR_SYNC_FAILED connection_id=#{connection.id} error_class=Telephony::Error error_code=WAZO_API_REQUEST_FAILED http_status=400"
      )
      expect(lock_manager).to have_received(:unlock)
    end
  end
end
