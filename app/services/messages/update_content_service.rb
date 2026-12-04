class Messages::UpdateContentService
  class Error < StandardError; end

  EDITABLE_ATTACHMENT_TYPES = %w[image video].freeze
  WHATSAPP_WEB_EDIT_WINDOW = 15.minutes
  TELEGRAM_BOT_EDIT_WINDOW = 48.hours

  pattr_initialize [:message!, :content!]

  def perform
    validate_message!

    sanitized_content = content.to_s.strip
    raise Error, 'Message content cannot be blank' if sanitized_content.blank?

    requested_at = Time.current
    response = channel.update_message(message: message, content: sanitized_content)
    return persist_whatsapp_web_edit(response, sanitized_content, requested_at) if channel.is_a?(Channel::WhatsappWeb)

    persist_edited_content!(sanitized_content)
    message
  rescue StandardError => e
    raise e if e.is_a?(Error)

    raise Error, e.message
  end

  private

  delegate :conversation, :attachments, to: :message
  delegate :inbox, to: :conversation
  delegate :channel, to: :inbox

  def persist_whatsapp_web_edit(response, sanitized_content, requested_at)
    provider_edit = WhatsappWeb::ProviderPayloadNormalizer.normalize_message_edit(response) if response.is_a?(Hash)
    edit = {
      key: { id: message.source_id, fromMe: true },
      timestampMs: provider_edit&.fetch(:timestampMs, nil) || (requested_at.to_f * 1000).to_i,
      editId: provider_edit&.fetch(:editId, nil)
    }
    WhatsappWeb::MessageEditService.new(inbox: inbox, edit: edit, local_content: sanitized_content).perform
    message.reload
  end

  def persist_edited_content!(sanitized_content)
    message.with_lock do
      message.update!(
        content: sanitized_content,
        content_attributes: edited_content_attributes
      )
    end
  end

  def edited_content_attributes
    current_attrs = (message.content_attributes || {}).deep_dup.stringify_keys
    current_attrs.merge(
      'edited' => true,
      'edited_at' => Time.current.iso8601(3),
      'content_version' => current_attrs['content_version'].to_i + 1
    )
  end

  def validate_message!
    raise Error, 'Message editing is only available for WhatsApp Web, Telegram, and Telegram Personal' unless editable_channel?
    raise Error, 'Only outgoing messages can be edited' unless message.outgoing?
    raise Error, "Private notes cannot be edited in #{channel_name}" if message.private?
    raise Error, 'Deleted messages cannot be edited' if (message.content_attributes || {}).with_indifferent_access[:deleted]
    raise Error, 'Message source_id is missing' if message.source_id.blank?
    raise Error, 'Only text and media caption messages can be edited' unless editable_payload?

    validate_edit_window!
  end

  def validate_edit_window!
    return unless message.respond_to?(:created_at) && message.created_at.present?

    if channel.is_a?(Channel::WhatsappWeb) && message.created_at < WHATSAPP_WEB_EDIT_WINDOW.ago
      raise Error, 'WhatsApp Web message edit window has expired'
    elsif channel.is_a?(Channel::Telegram) && message.created_at < TELEGRAM_BOT_EDIT_WINDOW.ago
      raise Error, 'Telegram message edit window has expired'
    end
  end

  def editable_channel?
    channel.is_a?(Channel::WhatsappWeb) ||
      channel.is_a?(Channel::Telegram) ||
      channel.is_a?(Channel::TelegramPersonal)
  end

  def channel_name
    return 'Telegram' if channel.is_a?(Channel::Telegram)
    return 'Telegram Personal' if channel.is_a?(Channel::TelegramPersonal)

    'WhatsApp Web'
  end

  def editable_payload?
    return true if attachments.blank?
    return false unless attachments.one?

    attachment_type = attachments.first.file_type.to_s
    EDITABLE_ATTACHMENT_TYPES.include?(attachment_type)
  end
end
