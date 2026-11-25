class WhatsappWeb::MessageSoftDeleteService
  def self.call(inbox:, source_id:)
    normalized_source_id = source_id.to_s.strip
    return if inbox.blank? || normalized_source_id.blank?

    # Write tombstone before DB lookup so concurrent OutgoingEchoJob cannot commit an undeleted message unobserved.
    cache = WhatsappWeb::PendingMessageRevokeCache.new(
      inbox_id: inbox.id,
      source_id: normalized_source_id,
      ttl: WhatsappWeb::PendingMessageRevokeCache.ttl_for(inbox)
    )
    cache.write

    message = Message.find_by(source_id: normalized_source_id, inbox_id: inbox.id)
    return nil if message.blank?

    soft_delete!(message).tap { cache.consume }
  end

  def self.apply_pending_revoke!(message, consume: false)
    return false if message.blank? || message.inbox_id.blank? || message.source_id.blank?

    cache = WhatsappWeb::PendingMessageRevokeCache.new(inbox_id: message.inbox_id, source_id: message.source_id)
    return false if cache.peek.blank?

    soft_delete!(message)
    cache.consume if consume
    true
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
      cleaned_attrs = message.content_attributes.to_h.except('history_attachment', :history_attachment).merge('deleted' => true)
      message.update!(
        content: deleted_content,
        content_type: :text,
        content_attributes: cleaned_attrs
      )
    elsif had_attachments
      message.update_columns(updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
      message.send_update_event
    end
  end
  private_class_method :persist_deleted_state!

  def self.needs_record_update?(message, deleted_content)
    attrs = message.content_attributes.to_h
    message.content != deleted_content ||
      message.content_type != 'text' ||
      attrs['deleted'] != true ||
      attrs.key?('history_attachment') ||
      attrs.key?(:history_attachment)
  end
  private_class_method :needs_record_update?
end
