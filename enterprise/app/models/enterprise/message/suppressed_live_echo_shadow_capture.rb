# frozen_string_literal: true

module Enterprise::Message::SuppressedLiveEchoShadowCapture
  private

  def execute_suppressed_after_create_callbacks
    super
    capture_shadow_training_for_suppressed_live_echo
  end

  def capture_shadow_training_for_suppressed_live_echo
    return if Current.suppress_runtime_events || imported_history_message?
    return unless outgoing? && live_external_echo_reply?

    Captain::ShadowTraining::CaptureService.call(self)
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][Message] suppressed live echo shadow capture skipped: #{e.class}")
  end
end
