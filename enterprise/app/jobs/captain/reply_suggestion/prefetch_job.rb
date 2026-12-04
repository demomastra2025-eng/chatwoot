# frozen_string_literal: true

class Captain::ReplySuggestion::PrefetchJob < ApplicationJob
  BURST_DEBOUNCE_SECONDS = 8.seconds
  REUSED_RETRY_DELAY = 10.seconds
  MAX_REUSED_RETRIES = 1

  queue_as :low

  def perform(message_id, retry_count: 0)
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
    pin_request(message, result, retry_count: retry_count)
  rescue Llm::DecisionChain::ExhaustedError
    # An unavailable optional gate never prevents a manager's explicit request.
    clear_prefetch(message)
    nil
  end

  private

  def reject_non_substantive(message)
    message.update_column(:shadow_training_sampled, false) # rubocop:disable Rails/SkipsModelValidations
    Captain::ShadowTraining::SamplingPolicy.new(message.account).release_ramp_up_slot!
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

  def pin_request(message, result, retry_count: 0)
    body = result&.body.is_a?(Hash) ? result.body : {}
    request_id = body[:suggestion_request_id] || body['suggestion_request_id']
    if request_id.blank?
      clear_prefetch(message)
      return
    end
    return defer_mismatched_reuse(message, retry_count) if mismatched_reused_request?(message, body, request_id)

    message.update_column(:shadow_training_prefetch_request_id, request_id) # rubocop:disable Rails/SkipsModelValidations
  end

  def mismatched_reused_request?(message, body, request_id)
    return false unless body[:reused] || body['reused']

    record = Captain::ReplySuggestion::RequestStore.fetch_raw(request_id)
    record.present? && record['based_on_message_id'].present? && record['based_on_message_id'].to_i != message.id
  end

  def defer_mismatched_reuse(message, retry_count)
    clear_prefetch(message)
    return if retry_count >= MAX_REUSED_RETRIES

    self.class.set(wait: REUSED_RETRY_DELAY).perform_later(message.id, retry_count: retry_count + 1)
  end

  def eligible?(message)
    return false unless incoming_text?(message)

    conversation = message.conversation
    Captain::ShadowTraining::Eligibility.allowed?(message.account) &&
      !Captain::ShadowTraining::MonthlySpend.new(message.account).budget_exceeded? &&
      !Compliance::ExplicitAiConsentGate.blocked?(conversation) && !conversation.inbox.captain_auto_reply_allowed? &&
      Captain::ReplySuggestion::BackgroundDraft.messages(
        conversation, user: conversation.assignee, require_user_authorization: conversation.assignee.present?
      ).maximum(:id) == message.id
  end

  def incoming_text?(message)
    message&.incoming? && !message.private? && message.sender_type == 'Contact' && message.content.present? &&
      !Captain::ShadowTraining::Eligibility.imported?(message)
  end
end
