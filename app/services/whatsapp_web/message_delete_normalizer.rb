module WhatsappWeb::MessageDeleteNormalizer
  extend self

  def extract_delete_source_ids(data)
    delete_entries(data).filter_map do |entry|
      key_hash = entry[:key].is_a?(Hash) ? entry[:key].to_h.deep_symbolize_keys : nil
      key_hash&.dig(:id).to_s.presence || entry[:keyId].to_s.presence || (entry[:id].to_s.presence if key_hash.blank?)
    end.uniq
  end

  def extract_delete_remote_jids(data)
    delete_entries(data).filter_map do |entry|
      key = entry[:key].is_a?(Hash) ? entry[:key].to_h.deep_symbolize_keys : entry
      WhatsappWeb::ProviderPayloadNormalizer.canonical_remote_jid(key[:remoteJid], key[:remoteJidAlt], key[:remoteLid]).presence
    end.uniq
  end

  def extract_protocol_revoke_source_id(record)
    payload = record.to_h.deep_symbolize_keys
    return nil if payload.blank?

    nested_source_id = nested_protocol_revoke_source_id(payload)
    return nested_source_id if nested_source_id.present?
    return payload.dig(:key, :id).to_s.presence if top_level_protocol_revoke?(payload)
    return payload.dig(:key, :id).to_s.presence if revoke_stub?(payload)

    nil
  end

  def delete_message_update?(update_record)
    payload = update_record.to_h.deep_symbolize_keys
    update = payload[:update].is_a?(Hash) ? payload[:update].to_h.deep_symbolize_keys : {}

    deleted_status?(payload, update) || revoke_stub?(payload) ||
      extract_protocol_revoke_source_id(payload).present? || null_message_update?(update)
  end

  def revoke_protocol_type?(value)
    return false if value.nil?
    return value.zero? if value.is_a?(Integer)

    %w[0 REVOKE].include?(value.to_s.strip.upcase)
  end

  def revoke_stub_type?(value)
    return false if value.nil?
    return value == 1 if value.is_a?(Integer)

    %w[1 REVOKE].include?(value.to_s.strip.upcase)
  end

  private

  def top_level_protocol_revoke?(payload)
    revoke_protocol_type?(payload[:type]) && payload[:editedMessage].blank?
  end

  def deleted_status?(payload, update)
    update[:status].to_s.strip.upcase == 'DELETED' || payload[:status].to_s.strip.upcase == 'DELETED'
  end

  def null_message_update?(update)
    update.key?(:message) && update[:message].nil? && update[:status].blank?
  end

  def delete_entries(data)
    return data.flat_map { |item| delete_entries(item) } if data.is_a?(Array)
    return [] unless data.is_a?(Hash)

    symbolized = data.to_h.deep_symbolize_keys
    symbolized[:keys].is_a?(Array) ? symbolized[:keys].map { |k| k.to_h.deep_symbolize_keys } : [symbolized]
  end

  def nested_protocol_revoke_source_id(payload)
    protocol_candidates(payload).each do |candidate|
      next unless candidate.is_a?(Hash)

      proto = candidate.to_h.deep_symbolize_keys
      next unless revoke_protocol_type?(proto[:type])

      target_id = proto.dig(:key, :id).to_s.presence
      return target_id if target_id.present?
    end
    nil
  end

  def protocol_candidates(payload)
    [
      payload[:protocolMessage],
      payload.dig(:message, :protocolMessage),
      WhatsappWeb::MediaMimeNormalizer.unwrap_message_container(payload[:message])[:protocolMessage],
      payload.dig(:editedMessage, :protocolMessage),
      payload.dig(:editedMessage, :message, :protocolMessage),
      payload.dig(:update, :message, :protocolMessage)
    ]
  end

  def revoke_stub?(payload)
    revoke_stub_type?(payload[:messageStubType]) || revoke_stub_type?(payload.dig(:update, :messageStubType))
  end
end
