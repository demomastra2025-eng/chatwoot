module WhatsappWeb::MessageEditNormalizer
  extend self

  def encrypted_message_edit?(record)
    payload = record.to_h.deep_symbolize_keys
    body = message_edit_body(payload)
    encrypted = body[:secretEncryptedMessage] || payload[:secretEncryptedMessage]
    subtype = encrypted[:secretEncType].to_s.upcase if encrypted.is_a?(Hash)
    return %w[2 MESSAGE_EDIT].include?(subtype) if subtype.present?

    encrypted.present? || body.key?(:secretEncryptedMessage) || payload.key?(:secretEncryptedMessage) ||
      payload[:messageType].to_s == 'secretEncryptedMessage'
  end

  def normalize_message_edit(record, explicit: false)
    payload = record.to_h.deep_symbolize_keys
    body = message_edit_body(payload)
    protocol = payload[:protocolMessage] || body[:protocolMessage]
    return normalize_protocol_edit(payload, protocol) if protocol.is_a?(Hash)

    return build_message_edit(payload, payload[:key].to_h, payload[:editedMessage] || body) if explicit_edit?(payload, explicit)

    return unless edited_message_wrapper?(payload)

    build_message_edit(payload, payload[:key].to_h, body)
  end

  def edit_control?(payload)
    encrypted_message_edit?(payload) || normalize_message_edit(payload).present?
  end

  private

  def explicit_edit?(payload, explicit)
    edit_protocol_type?(payload[:type]) || (explicit && payload[:type].nil?)
  end

  def edited_message_wrapper?(payload)
    message = payload.dig(:update, :message) || payload[:message]
    message.is_a?(Hash) && message[:editedMessage].is_a?(Hash)
  end

  def message_edit_body(payload)
    message = payload.dig(:update, :message) || payload[:message]
    WhatsappWeb::MediaMimeNormalizer.unwrap_message_container(message.is_a?(Hash) ? message : {})
  end

  def normalize_protocol_edit(payload, protocol)
    return unless edit_protocol_type?(protocol[:type])

    key = payload[:key].to_h
    original_id = protocol.dig(:key, :id)
    edit_id = key[:id] if key[:id] != original_id
    metadata = { editId: edit_id, timestampMs: protocol[:timestampMs] }.compact
    build_message_edit(payload.merge(metadata), key.merge(id: original_id), protocol[:editedMessage])
  end

  def edit_protocol_type?(value)
    %w[14 MESSAGE_EDIT].include?(value.to_s.upcase)
  end

  def build_message_edit(payload, key, edited_message)
    remote_jid = WhatsappWeb::ProviderPayloadNormalizer.canonical_remote_jid(key[:remoteJid], key[:remoteJidAlt], key[:remoteLid])
    key = key.merge(remoteJid: remote_jid)
    timestamps = [payload[:timestampMs], payload.dig(:update, :messageTimestamp), payload[:messageTimestamp], payload[:timestamp]]
    timestamp = timestamps.filter_map { |value| Whatsapp::ProviderTimestamp.milliseconds(value) }.first

    {
      key: key,
      type: 14,
      editedMessage: edited_message,
      editId: payload[:editId],
      timestampMs: timestamp
    }.compact
  end
end
