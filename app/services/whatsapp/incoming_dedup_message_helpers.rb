module Whatsapp::IncomingDedupMessageHelpers
  def find_message_by_source_id(source_id)
    @message = lookup_message_by_source_id(source_id)
  end

  def lookup_message_by_source_id(source_id)
    return if source_id.blank?

    base_source_id = source_id.to_s
    inbox.messages.find_by(source_id: base_source_id) ||
      inbox.messages.find_by(source_id: "#{base_source_id}:contact:0")
  end

  def lock_message_source_id!
    message_dedup_lock&.acquire!
  end

  private

  def message_dedup_lock
    return if messages_data.blank?

    @message_dedup_lock ||= Whatsapp::MessageDedupLock.new(inbox_id: inbox.id, source_id: dedup_lock_source_id)
  end

  def dedup_lock_source_id
    message = messages_data.first
    unsupported_whatsapp_message?(message) ? "#{message[:id]}:unsupported" : message[:id]
  end
end
