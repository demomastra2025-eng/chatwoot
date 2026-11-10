# frozen_string_literal: true

class Captain::ReplySuggestion::PrefetchJob < ApplicationJob
  queue_as :low

  def perform(message_id)
    message = Message.find_by(id: message_id)
    return unless eligible?(message)

    conversation = message.conversation
    # Unassigned conversations have no operator permission context; the explicit click still works normally.
    user = conversation.assignee
    return unless user && message.account.users.exists?(id: user.id)
    return unless Redis::Alfred.set("captain:prefetch:#{message.account_id}:#{message.id}", '1', nx: true, ex: 6.hours.to_i)
    return unless Captain::ShadowTraining::Decider.substantive?(message)

    Captain::ReplySuggestion::StartService.new(account: message.account, user: user, conversation: conversation,
                                               conversation_display_id: conversation.display_id).perform(background: true)
  rescue Llm::DecisionChain::ExhaustedError
    # An unavailable optional gate never prevents a manager's explicit request.
    nil
  end

  private

  def eligible?(message)
    return false unless incoming_text?(message)

    conversation = message.conversation
    Captain::ShadowTraining::Eligibility.allowed?(message.account) &&
      !Compliance::ExplicitAiConsentGate.blocked?(conversation) && !conversation.inbox.captain_auto_reply_allowed? &&
      Captain::ReplySuggestion::BackgroundDraft.messages(conversation).maximum(:id) == message.id
  end

  def incoming_text?(message)
    message&.incoming? && !message.private? && message.sender_type == 'Contact' && message.content.present? &&
      !Captain::ShadowTraining::Eligibility.imported?(message)
  end
end
