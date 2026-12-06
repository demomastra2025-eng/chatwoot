class CaptainListener < BaseListener
  include ::Events::Types

  def conversation_resolved(event)
    conversation = extract_conversation_and_account(event)[0]
    # The dialog is over: no agent leads the next suggestions of «Предложить ответ» (see ReplySuggestion::StickyAgent).
    Captain::ReplySuggestion::StickyAgent.clear!(conversation)
  end

  # A manager's message after a dismissed reply suggestion is recorded on the dismissal (what they wrote instead). A message the
  # manager wrote by hand ends the lead of the sticky agent of «Предложить ответ» (see ReplySuggestion::StickyAgent::ManualReply).
  def message_created(event)
    message = event.data[:message]
    return if message.whatsapp_recoverable_placeholder?

    Captain::ReplySuggestion::StickyAgent::ManualReply.mark!(message)
    track_dismissal(message)
    capture_shadow_training(message)
    prefetch_reply(message)
  end

  private

  def prefetch_reply(message)
    return unless message.incoming? && Captain::ShadowTraining::Eligibility.allowed?(message.account)
    return if Captain::ShadowTraining::Decider.free_prefilter_skip?(message)

    Captain::ReplySuggestion::PrefetchJob.set(
      wait: Captain::ReplySuggestion::PrefetchJob::BURST_DEBOUNCE_SECONDS
    ).perform_later(message.id)
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][CaptainListener] prefetch skipped: #{e.class}")
  end

  def capture_shadow_training(message)
    Captain::ShadowTraining::CaptureService.call(message)
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][CaptainListener] shadow capture skipped: #{e.class}")
  end

  def track_dismissal(message)
    Captain::ReplySuggestion::DismissalTracker.message_created(message)
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][CaptainListener] dismissal tracking skipped: #{e.class}: #{e.message}")
  end
end
