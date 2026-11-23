class Channels::WhatsappWeb::CallCleanupJob < ApplicationJob
  queue_as :scheduled_jobs

  def perform(conversation_id = nil, call_id = nil)
    summary = WhatsappWeb::CallCleanupService.new(
      apply: true,
      conversation_ids: conversation_id.present? ? [conversation_id] : nil,
      call_id: call_id
    ).perform

    return if summary[:conversations_transitioned].zero? && summary[:messages_transitioned].zero?

    reasons = summary[:conversation_transitions_by_reason].merge(summary[:message_transitions_by_reason])
    Rails.logger.info(
      "[WHATSAPP WEB] Cleaned up stale calls conversations=#{summary[:conversations_transitioned]} " \
      "messages=#{summary[:messages_transitioned]} reasons=#{reasons}"
    )
  end
end
