class WhatsappWeb::MessageSoftDeleteService
  def self.call(inbox:, source_id:)
    normalized_source_id = source_id.to_s.strip
    return if inbox.blank? || normalized_source_id.blank?

    # Write durable tombstone before DB lookup so concurrent workers cannot commit or fetch media unobserved.
    WhatsappWeb::PendingMessageRevokeCache.new(
      inbox_id: inbox.id,
      account_id: inbox.account_id,
      source_id: normalized_source_id,
      ttl: WhatsappWeb::PendingMessageRevokeCache.ttl_for(inbox)
    ).write

    message = Message.find_by(source_id: normalized_source_id, inbox_id: inbox.id)
    return nil if message.blank?

    soft_delete!(message)
  end

  def self.revoked?(inbox_id:, source_id:, account_id: nil, message: nil)
    normalized_source_id = source_id.to_s.strip
    return false if inbox_id.blank? || normalized_source_id.blank?
    return true if deleted_attributes?(message&.content_attributes)

    return true if WhatsappWeb::PendingMessageRevokeCache.revoked?(
      inbox_id: inbox_id,
      account_id: account_id,
      source_id: normalized_source_id
    )

    deleted_message_in_db?(inbox_id, normalized_source_id)
  end

  def self.revoked_for?(message)
    return false if message.blank? || message.inbox_id.blank? || message.source_id.blank?

    revoked?(inbox_id: message.inbox_id, account_id: message.account_id, source_id: message.source_id, message: message)
  end

  def self.apply_pending_revoke!(message, **_options)
    return false unless revoked_for?(message)

    soft_delete!(message)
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

  def self.deleted_message_in_db?(inbox_id, normalized_source_id)
    attrs = ActiveRecord::Base.uncached do
      Message.where(inbox_id: inbox_id, source_id: normalized_source_id).pick(:content_attributes)
    end
    deleted_attributes?(attrs)
  end
  private_class_method :deleted_message_in_db?

  def self.deleted_attributes?(raw_attrs)
    attrs = raw_attrs.is_a?(String) ? JSON.parse(raw_attrs) : raw_attrs
    return false unless attrs.is_a?(Hash)

    ActiveModel::Type::Boolean.new.cast(attrs['deleted'] || attrs[:deleted]) == true
  rescue JSON::ParserError
    false
  end
  private_class_method :deleted_attributes?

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
