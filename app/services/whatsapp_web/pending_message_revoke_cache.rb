class WhatsappWeb::PendingMessageRevokeCache
  DEFAULT_TTL = 30.days.to_i
  MAX_TTL = 3650.days.to_i
  TOMBSTONE_EVENT_PREFIX = 'waweb_revoke:'.freeze
  TOMBSTONE_TERMINAL_REASON = 'whatsapp_web_revoke_tombstone'.freeze
  MAX_INDEXED_SOURCE_ID_BYTES = 512

  pattr_initialize [:inbox_id!, :source_id!, { ttl: DEFAULT_TTL, account_id: nil }]

  def self.ttl_for(inbox)
    channel = inbox&.channel
    lookback_days = channel.respond_to?(:history_lookback_days) ? channel.history_lookback_days.to_i : 0
    age_days = channel&.created_at.present? ? [((Time.current - channel.created_at) / 1.day).ceil, 0].max : 0
    [DEFAULT_TTL, (lookback_days + age_days).days.to_i].max.clamp(DEFAULT_TTL, MAX_TTL)
  end

  def self.revoked?(inbox_id:, source_id:, account_id: nil)
    new(inbox_id: inbox_id, source_id: source_id, account_id: account_id).peek.present?
  end

  def write
    return if inbox_id.blank? || normalized_source_id.blank?

    persist_durable_tombstone
    write_redis_marker
    '1'
  end

  def consume
    peek
  end

  def peek
    return if inbox_id.blank? || normalized_source_id.blank?
    return '1' if read_redis_marker.present?
    return unless durable_tombstone_exists?

    write_redis_marker
    '1'
  end

  private

  def normalized_source_id
    @normalized_source_id ||= source_id.to_s.strip
  end

  def durable_source_key
    return normalized_source_id if normalized_source_id.bytesize <= MAX_INDEXED_SOURCE_ID_BYTES

    "sha256:#{Digest::SHA256.hexdigest(normalized_source_id)}"
  end

  def durable_event_id
    "#{TOMBSTONE_EVENT_PREFIX}#{durable_source_key}"
  end

  def resolved_account_id
    @resolved_account_id ||= account_id.presence || ActiveRecord::Base.uncached { Inbox.where(id: inbox_id).pick(:account_id) }
  end

  def persist_durable_tombstone
    return if resolved_account_id.blank?

    now = Time.current
    Whatsapp::PendingMessageMutation.insert_all( # rubocop:disable Rails/SkipsModelValidations
      [tombstone_row_attributes(now)],
      unique_by: %i[inbox_id event_id]
    )
  end

  def tombstone_row_attributes(now)
    {
      account_id: resolved_account_id,
      inbox_id: inbox_id,
      event_id: durable_event_id,
      target_source_id: durable_source_key,
      mutation_type: 'revoke',
      provider_timestamp: 0,
      payload: {},
      status: 'exhausted',
      terminal_reason: TOMBSTONE_TERMINAL_REASON,
      terminal_at: now,
      payload_scrubbed_at: now,
      created_at: now,
      updated_at: now
    }
  end

  def durable_tombstone_exists?
    ActiveRecord::Base.uncached do
      Whatsapp::PendingMessageMutation.exists?(
        inbox_id: inbox_id,
        event_id: durable_event_id,
        mutation_type: 'revoke'
      )
    end
  end

  def write_redis_marker
    Redis::Alfred.set(redis_key, '1', ex: ttl)
  rescue Redis::BaseError => e
    Rails.logger.warn("[WHATSAPP WEB] Pending revoke Redis write failed inbox=#{inbox_id}: #{e.class}")
    nil
  end

  def read_redis_marker
    Redis::Alfred.get(redis_key)
  rescue Redis::BaseError => e
    Rails.logger.warn("[WHATSAPP WEB] Pending revoke Redis read failed inbox=#{inbox_id}: #{e.class}")
    nil
  end

  def redis_key
    format(::Redis::Alfred::WHATSAPP_WEB_PENDING_MESSAGE_REVOKE, inbox_id: inbox_id, source_id: normalized_source_id)
  end
end
