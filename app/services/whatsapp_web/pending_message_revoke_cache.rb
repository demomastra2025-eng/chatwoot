class WhatsappWeb::PendingMessageRevokeCache
  DEFAULT_TTL = 10.minutes.to_i

  pattr_initialize [:inbox_id!, :source_id!, { ttl: DEFAULT_TTL }]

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
