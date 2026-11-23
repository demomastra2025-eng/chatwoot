class WhatsappWeb::MessageSoftDeleteService
  def self.call(inbox:, source_id:)
    normalized_source_id = source_id.to_s.strip
    return if inbox.blank? || normalized_source_id.blank?

    message = Message.find_by(source_id: normalized_source_id, inbox_id: inbox.id)
    if message.blank?
      WhatsappWeb::PendingMessageRevokeCache.new(inbox_id: inbox.id, source_id: normalized_source_id).write
      return nil
    end

    WhatsappWeb::PendingMessageRevokeCache.new(inbox_id: inbox.id, source_id: normalized_source_id).consume
    soft_delete!(message)
  end

  def self.soft_delete!(message)
    return if message.blank?

    (message.changed? ? message.reload : message).with_lock do
      had_attachments = purge_attachments!(message)
      persist_deleted_state!(message, had_attachments)
    end
    message
  end

  def self.purge_attachments!(message)
    return false unless message.attachments.any?

    message.attachments.destroy_all
    message.attachments.reset
    true
  end
  private_class_method :purge_attachments!

  def self.persist_deleted_state!(message, had_attachments)
    deleted_content = I18n.t('conversations.messages.deleted')
    if needs_record_update?(message, deleted_content)
      message.update!(
        content: deleted_content,
        content_type: :text,
        content_attributes: message.content_attributes.to_h.merge('deleted' => true)
      )
    elsif had_attachments
      message.update_columns(updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
      message.send_update_event
    end
  end
  private_class_method :persist_deleted_state!

  def self.needs_record_update?(message, deleted_content)
    message.content != deleted_content ||
      message.content_type != 'text' ||
      message.content_attributes.to_h['deleted'] != true
  end
  private_class_method :needs_record_update?
end
