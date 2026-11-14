# frozen_string_literal: true

class Telephony::Wazo::CallLogSyncJob < ApplicationJob
  queue_as :low

  LOCK_TTL = 90.seconds
  LOCK_KEY_PREFIX = 'TELEPHONY::WAZO_CALL_LOG_SYNC_MUTEX'

  def perform(connection_id: nil)
    unless global_sync_enabled? && admitted_connection_ids.present?
      return { ok: false, synced: false, skipped: :disabled, connection_id: connection_id } if connection_id.present?

      return
    end

    return perform_for_connection(connection_id) if connection_id.present?

    Telephony::ProviderConnection.where(provider_kind: 'wazo', status: 'active').find_each do |active_connection|
      next unless sync_enabled_for_connection?(active_connection)

      self.class.perform_later(connection_id: active_connection.id)
    end
  end

  private

  def perform_for_connection(connection_id)
    connection = Telephony::ProviderConnection.find_by(id: connection_id, provider_kind: 'wazo', status: 'active')
    return { ok: false, synced: false, skipped: :not_found, connection_id: connection_id } if connection.blank?
    return { ok: false, synced: false, skipped: :disabled, connection_id: connection.id } unless sync_enabled_for_connection?(connection)

    sync_connection(connection)
  end

  def global_sync_enabled?
    Telephony::Wazo::CallLogSyncService.global_sync_enabled?
  end

  def admitted_connection_ids
    Telephony::Wazo::CallLogSyncService.admitted_connection_ids
  end

  def sync_enabled_for_connection?(connection)
    Telephony::Wazo::CallLogSyncService.sync_enabled_for_connection?(connection)
  end

  def with_connection_lock(connection_id)
    lock_key = "#{LOCK_KEY_PREFIX}::#{connection_id}"
    lock_manager = Redis::LockManager.new
    return { ok: false, synced: false, skipped: :locked, connection_id: connection_id } unless lock_manager.lock(lock_key, LOCK_TTL)

    begin
      yield
    ensure
      lock_manager.unlock(lock_key)
    end
  end

  def sync_connection(connection)
    with_connection_lock(connection.id) do
      status = Telephony::Wazo::CallLogSyncService.new(connection: connection).perform
      next { ok: false, synced: false, skipped: :no_bindings, connection_id: connection.id } unless status == :synced

      { ok: true, synced: true, connection_id: connection.id }
    end
  rescue StandardError => e
    result = { ok: false, synced: false, connection_id: connection.id, error_class: e.class.name,
               error_code: (e.code if e.respond_to?(:code)),
               http_status: (e.details.to_h[:http_status] if e.respond_to?(:details)) }.compact
    Rails.logger.error("WAZO_CDR_SYNC_FAILED #{result.except(:ok, :synced).map { |key, value| "#{key}=#{value}" }.join(' ')}")
    result
  end
end
