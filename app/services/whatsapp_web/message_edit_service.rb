require 'digest'

class WhatsappWeb::MessageEditService
  pattr_initialize [:inbox!, :edit!, :local_content]

  def perform
    return if source_id.blank? || edited_content.nil?
    return if local_content.nil? && ignored_chat?

    message = inbox.messages.find_by(source_id: source_id)
    return missing_original if message.blank?

    message.with_lock { apply_edit(message) }
  end

  private

  def source_id
    edit.dig(:key, :id).to_s.presence
  end

  def ignored_chat?
    remote_jid = edit.dig(:key, :remoteJid).to_s
    inbox.channel.ignored_remote_jid?(remote_jid) || (remote_jid.end_with?('@g.us') && !inbox.channel.sync_groups?)
  end

  def missing_original
    return if WhatsappWeb::PendingMessageRevokeCache.revoked?(inbox_id: inbox.id, account_id: inbox.account_id, source_id: source_id)

    :missing_original
  end

  def apply_edit(message)
    return if WhatsappWeb::MessageSoftDeleteService.revoked_for?(message)
    return unless matching_direction?(message)

    attributes = message.content_attributes.to_h.deep_dup.stringify_keys
    watermark = updated_watermark(attributes)
    return unless watermark

    apply_content = local_content || !self_authored_edit_echo?(message)
    changes = { content_attributes: merged_content_attributes(attributes, watermark, apply_content, message) }
    changes[:content] = edited_content if apply_content
    message.assign_attributes(changes)
    message.save! if message.changed?
  end

  def merged_content_attributes(attributes, watermark, apply_content, message)
    updated = attributes.merge(watermark).merge('edited' => true)
    return updated unless bump_content_version?(attributes, apply_content, message)

    updated.merge(
      'edited_at' => Time.current.iso8601(3),
      'content_version' => updated['content_version'].to_i + 1
    )
  end

  def bump_content_version?(attributes, apply_content, message)
    !attributes['edited'] || (apply_content && edited_content != message.content)
  end

  def matching_direction?(message)
    return false if message.private? || (!message.incoming? && !message.outgoing?)

    from_me = ActiveModel::Type::Boolean.new.cast(edit.dig(:key, :fromMe))
    from_me.nil? || from_me == message.outgoing?
  end

  def updated_watermark(attributes)
    previous_timestamp = attributes['whatsapp_web_edit_timestamp_ms'].to_i
    timestamp = effective_edit_timestamp(previous_timestamp)
    return if timestamp < previous_timestamp

    event_ids = timestamp == previous_timestamp ? Array(attributes['whatsapp_web_edit_ids']) : []
    event_id = edit[:editId].presence || Digest::SHA256.hexdigest(edited_content)
    if event_ids.include?(event_id)
      # A cabinet webhook can arrive before the HTTP response that saves the local text.
      return {} if local_content && event_ids.last == event_id

      return
    end

    {
      'whatsapp_web_edit_timestamp_ms' => timestamp,
      'whatsapp_web_edit_ids' => [*event_ids, event_id].last(32)
    }
  end

  def effective_edit_timestamp(previous_timestamp)
    timestamp = edit[:timestampMs].to_i
    # WhatsApp already accepted a cabinet edit, even if its timestamp is behind the phone clock.
    local_content ? [timestamp, previous_timestamp].max : timestamp
  end

  def edited_content
    return @edited_content if defined?(@edited_content)

    @edited_content = local_content || extract_edited_content
  end

  def extract_edited_content
    edited = edit[:editedMessage]
    return unless edited.is_a?(Hash)

    body = WhatsappWeb::MediaMimeNormalizer.unwrap_message_container(edited[:message].is_a?(Hash) ? edited[:message] : edited)
    text = body[:conversation].presence || body.dig(:extendedTextMessage, :text).presence
    caption = %i[imageMessage videoMessage documentMessage ptvMessage].filter_map { |kind| body.dig(kind, :caption) }.first
    value = text || caption
    value if value.is_a?(String)
  end

  def self_authored_edit_echo?(message)
    return false unless message.outgoing?

    recent_wire_text = ::Redis::Alfred.get(
      format(::Redis::Alfred::WHATSAPP_WEB_RECENT_OUTBOUND_EDIT, inbox_id: inbox.id, source_id: source_id)
    )
    candidates = [recent_wire_text, message.content.to_s, inbox.channel.provider_service.formatted_outgoing_text(message)].compact_blank
    candidates.include?(edited_content)
  end
end
