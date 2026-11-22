# frozen_string_literal: true

class Captain::ShadowTraining::Eligibility
  KEY = 'captain_shadow_training'
  IN_FLIGHT_ECHO_LOOKBACK = 60.seconds
  IDENTICAL_ECHO_LOOKBACK = 120.seconds
  ECHO_CLOCK_SKEW_LOOKAHEAD = 5.seconds
  RECENT_OUTGOING_LIMIT = 20

  class Revoked < StandardError; end

  def self.ensure_run!(run)
    run.reload
    account = run.account.reload
    conversation = run.conversation.reload
    conversation.account = account
    run.inbound_message.reload
    allowed = allowed?(account) && run.source_owned? && human_reply?(run.human_message.reload) &&
              !Compliance::ExplicitAiConsentGate.blocked?(conversation) && actor_available?(run)
    raise Revoked, 'shadow_training_eligibility_revoked' unless allowed
  rescue ActiveRecord::RecordNotFound
    raise Revoked, 'shadow_training_source_erased'
  end

  def self.actor_available?(run)
    run.assistant.nil? || run.assistant.entry_eligible?
  end

  def self.allowed?(account)
    Captain::ShadowTraining::SamplingPolicy.new(account).active?
  end

  def self.external_echo?(message)
    attributes = message.content_attributes
    attributes.is_a?(Hash) && [true, 'true'].include?(attributes['external_echo'])
  end

  def self.external_echo_reply?(message)
    message.sender_type.nil? && message.sender_id.nil? && external_echo?(message) && !onelink_originated_echo?(message)
  end

  def self.onelink_originated_echo?(message)
    return false unless message.conversation

    ref_time = message.created_at || Time.current
    normalized_content = message.content.to_s.strip

    recent_onelink_outgoing_candidates(message, ref_time).any? do |candidate|
      next false if external_echo?(candidate) || imported_history?(candidate)

      in_flight_unsourced_match?(candidate, ref_time) ||
        identical_content_match?(candidate, normalized_content)
    end
  end

  def self.human_replies_scope(scope)
    scope.where(message_type: :outgoing, private: false)
         .where("messages.sender_type = 'User' OR (messages.sender_type IS NULL AND messages.sender_id IS NULL)")
         .where.not(status: :failed)
         .without_imported_history
         .where(Message.person_activity_sql)
  end

  def self.human_message_candidate?(message)
    public_text?(message) &&
      (message.sender_type == 'User' || external_echo_reply?(message)) &&
      !message.automated_outbound_message? && !imported?(message)
  end

  def self.human_reply?(message)
    return false unless human_message_candidate?(message)
    return false unless message.conversation.account_id == message.account_id
    return true unless message.sender_type == 'User'

    message.account.users.exists?(id: message.sender_id)
  end

  def self.public_text?(message)
    message.outgoing? && !message.private? && !message.failed? && message.content.present? &&
      !message.voice_call? && !message.ai_voice_transcript_turn?
  end

  def self.imported?(message)
    attributes = message.content_attributes
    !attributes.is_a?(Hash) || ActiveModel::Type::Boolean.new.cast(attributes['imported_history'])
  end

  def self.recent_onelink_outgoing_candidates(message, ref_time)
    content_sql = Message.attributes_object_sql('content_attributes', 'messages')
    scope = message.conversation.messages
                   .where(account_id: message.account_id, message_type: :outgoing, private: false)
                   .where.not(status: :failed)
                   .where(created_at: (ref_time - IDENTICAL_ECHO_LOOKBACK)..(ref_time + ECHO_CLOCK_SKEW_LOOKAHEAD))
                   .without_imported_history
                   .where("COALESCE(#{content_sql} ->> 'external_echo', '') <> 'true'")
    scope = scope.where.not(id: message.id) if message.id.present?
    scope.select(:id, :source_id, :content, :content_attributes, :created_at)
         .reorder(created_at: :desc, id: :desc)
         .limit(RECENT_OUTGOING_LIMIT)
  end
  private_class_method :recent_onelink_outgoing_candidates

  def self.in_flight_unsourced_match?(candidate, ref_time)
    candidate.source_id.blank? &&
      candidate.created_at >= ref_time - IN_FLIGHT_ECHO_LOOKBACK &&
      candidate.created_at <= ref_time + ECHO_CLOCK_SKEW_LOOKAHEAD
  end
  private_class_method :in_flight_unsourced_match?

  def self.identical_content_match?(candidate, normalized_content)
    normalized_content.present? && candidate.content.to_s.strip == normalized_content
  end
  private_class_method :identical_content_match?

  def self.imported_history?(message)
    attributes = message.content_attributes
    attributes.is_a?(Hash) && ActiveModel::Type::Boolean.new.cast(attributes['imported_history']) == true
  end
  private_class_method :imported_history?
end
