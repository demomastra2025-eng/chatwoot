module WhatsappWeb::ProviderPayloadNormalizer
  extend self

  STATUS_ORDER = {
    'sent' => 1,
    'delivered' => 2,
    'read' => 3
  }.freeze

  delegate :extract_delete_source_ids, :extract_delete_remote_jids,
           :extract_protocol_revoke_source_id, :delete_message_update?,
           :revoke_protocol_type?, :revoke_stub_type?,
           to: WhatsappWeb::MessageDeleteNormalizer

  delegate :encrypted_message_edit?, :normalize_message_edit, :edit_control?, to: WhatsappWeb::MessageEditNormalizer

  def normalize_message_update(record)
    payload = record.to_h.deep_symbolize_keys
    return nil if payload.blank?

    key = payload[:key].to_h.deep_symbolize_keys
    update = payload[:update].to_h.deep_symbolize_keys

    if key[:id].present?
      key[:remoteJid] = canonical_remote_jid(key[:remoteJid], key[:remoteJidAlt], key[:remoteLid])
      return payload.merge(key: key, update: update)
    end

    build_flat_message_update(payload)
  end

  def canonical_remote_jid(*candidates)
    values = candidates.filter_map { |candidate| candidate.to_s.presence }
                       .reject { |jid| jid.end_with?('@call') }
    values.find { |jid| !jid.end_with?('@lid') } || values.first
  end

  def map_message_status(status_code)
    case status_code.to_s.upcase
    when 'PENDING', 'SERVER_ACK' then :sent
    when 'DELIVERY_ACK' then :delivered
    when 'READ', 'PLAYED' then :read
    else map_numeric_status(status_code)
    end
  end

  def apply_message_status!(message, status_code)
    mapped_status = map_message_status(status_code)
    return false if mapped_status.blank?
    return false if status_rank(mapped_status) < status_rank(message.status)
    return false if message.status.to_s == mapped_status.to_s

    message.update!(status: mapped_status)
    true
  end

  def provider_lookup_remote_jid(remote_jid)
    value = remote_jid.to_s.strip
    return nil if value.blank? || value.end_with?('@lid', '@call')

    value
  end

  def status_rank(status)
    STATUS_ORDER.fetch(status.to_s, 0)
  end

  private

  def map_numeric_status(status_code)
    case status_code.to_i
    when 1 then :sent
    when 2, 3 then :delivered
    when 4 then :read
    end
  end

  def build_flat_message_update(payload)
    key_id = payload[:keyId].presence || payload[:id].presence
    return nil if key_id.blank?

    update = { status: payload[:status], messageStubType: payload[:messageStubType] }.compact
    update[:message] = payload[:message] if payload.key?(:message)
    metadata = payload.slice(:messageId, :instanceId, :messageTimestamp, :timestampMs, :editId, :messageType, :secretEncryptedMessage).compact
    key = {
      id: key_id,
      remoteJid: canonical_remote_jid(payload[:remoteJid], payload[:remoteJidAlt], payload[:remoteLid]),
      fromMe: ActiveModel::Type::Boolean.new.cast(payload[:fromMe]),
      participant: payload[:participant]
    }.compact
    metadata.merge(key: key, update: update)
  end
end
