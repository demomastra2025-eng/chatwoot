# frozen_string_literal: true

# The marker stays on the inbound turn until its first human answer exists, including late ratings.
class Captain::ShadowTraining::ForcedCapture
  REASONS = %w[thumbs_down handoff].freeze

  def self.call(conversation, reason:, inbound_message_id: nil)
    new(conversation, reason, inbound_message_id).call
  end

  def initialize(conversation, reason, inbound_message_id)
    @conversation = conversation
    @reason = reason
    @inbound_message_id = inbound_message_id
  end

  def call
    return unless eligible?

    inbound = incoming
    return unless inbound && inbound.content.present?

    # An internal evidence marker must not trigger message delivery callbacks.
    inbound.update_column(:shadow_training_capture_reason, @reason) # rubocop:disable Rails/SkipsModelValidations
    human = first_human_after(inbound)
    if human
      human.account = @conversation.account
      human.conversation = @conversation
      Captain::ShadowTraining::CaptureService.call(human, refreshed: true)
    end
  rescue StandardError => e
    # Optional evidence collection must never roll back a handoff or operator feedback.
    Rails.logger.warn("[CAPTAIN][ShadowTraining] forced capture skipped: #{e.class}")
    nil
  end

  private

  def eligible?
    return false unless REASONS.include?(@reason)

    account = @conversation.association(:account).loaded? ? @conversation.account.reload : @conversation.account
    return false unless Captain::ShadowTraining::Eligibility.allowed?(account)

    @conversation.contact.reload if @conversation.association(:contact).loaded? && @conversation.contact
    !Compliance::ExplicitAiConsentGate.blocked?(@conversation)
  end

  def messages
    @conversation.messages.where(account_id: @conversation.account_id).without_imported_history
  end

  def incoming
    scope = messages.where(message_type: :incoming, sender_type: 'Contact', sender_id: @conversation.contact_id, private: false)
    @inbound_message_id ? scope.find_by(id: @inbound_message_id) : scope.reorder(created_at: :desc, id: :desc).first
  end

  def first_human_after(inbound)
    candidates = Captain::ShadowTraining::Eligibility.human_replies_scope(messages)
                                                     .where('(created_at, id) > (?, ?)', inbound.created_at, inbound.id)
                                                     .reorder(:created_at, :id)
                                                     .limit(10)
                                                     .select do |candidate|
      candidate.account = @conversation.account
      candidate.conversation = @conversation
      Captain::ShadowTraining::Eligibility.human_reply?(candidate) &&
        !Captain::ShadowTraining::Prefilter.auto_greeting_reply?(candidate.content)
    end
    candidates.find { |candidate| !Captain::ShadowTraining::Prefilter.short_non_substantive_human_reply?(candidate.content) } ||
      candidates.first
  end
end
