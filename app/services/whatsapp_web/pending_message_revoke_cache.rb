class WhatsappWeb::PendingMessageRevokeCache
  DEFAULT_TTL = 30.days.to_i
  MAX_TTL = 3650.days.to_i

  pattr_initialize [:inbox_id!, :source_id!, { ttl: DEFAULT_TTL }]

  def self.ttl_for(inbox)
    channel = inbox&.channel
    lookback_days = channel.respond_to?(:history_lookback_days) ? channel.history_lookback_days.to_i : 0
    age_days = channel&.created_at.present? ? [((Time.current - channel.created_at) / 1.day).ceil, 0].max : 0
    [DEFAULT_TTL, (lookback_days + age_days).days.to_i].max.clamp(DEFAULT_TTL, MAX_TTL)
  end

  def write
    return if inbox_id.blank? || source_id.blank?

    Redis::Alfred.set(redis_key, '1', ex: ttl)
  end

  def consume
    value = peek
    Redis::Alfred.delete(redis_key) if value.present?
    value
  end

  def peek
    return if inbox_id.blank? || source_id.blank?

    Redis::Alfred.get(redis_key)
  end

  private

  def redis_key
    format(::Redis::Alfred::WHATSAPP_WEB_PENDING_MESSAGE_REVOKE, inbox_id: inbox_id, source_id: source_id)
  end
end
