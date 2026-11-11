# frozen_string_literal: true

class Captain::ReplySuggestion::PrefetchJob < ApplicationJob
  queue_as :low

  def perform(message_id)
    message = Message.find_by(id: message_id)
    return unless sampled_inbound?(message)

    conversation = message.conversation
    # Unassigned conversations have no operator permission context; the explicit click still works normally.
    user = conversation.assignee
    return unless operator?(message, user)
    return unless Redis::Alfred.set("captain:prefetch:#{message.account_id}:#{message.id}", '1', nx: true, ex: 6.hours.to_i)
    return reject_non_substantive(message) unless Captain::ShadowTraining::Decider.substantive?(message)
    return clear_prefetch(message) unless eligible?(message.reload)

    result = Captain::ReplySuggestion::StartService.new(account: message.account, user: user, conversation: conversation,
                                                        conversation_display_id: conversation.display_id)
                                                   .perform(background: true, inbound_message: message)
    pin_request(message, result)
  rescue Llm::DecisionChain::ExhaustedError
    # An unavailable optional gate never prevents a manager's explicit request.
    clear_prefetch(message)
    nil
  end

  private

  def reject_non_substantive(message)
    message.update_column(:shadow_training_sampled, false) # rubocop:disable Rails/SkipsModelValidations
    clear_prefetch(message)
  end

  def clear_prefetch(message)
    Redis::Alfred.delete("captain:prefetch:#{message.account_id}:#{message.id}")
  end

  def sampled_inbound?(message)
    eligible?(message) && Captain::ShadowTraining::SamplingPolicy.new(message.account).selected?(message)
  end

  def operator?(message, user)
    user && message.account.users.exists?(id: user.id)
  end

  def pin_request(message, result)
    request_id = result&.body&.fetch(:suggestion_request_id, nil)
    if request_id
      message.update_column(:shadow_training_prefetch_request_id, request_id) # rubocop:disable Rails/SkipsModelValidations
    else
      clear_prefetch(message)
    end
  end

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
