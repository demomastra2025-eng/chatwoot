class Conversations::BotHandoff
  PAGE_SIZE = 25
  PHONE_PATTERN = /(?<!\d)\+?\d(?:[ .()\-]*\d){9,}(?!\d)/
  URL_PATTERN = %r{https?://\S+}i

  def initialize(conversation)
    @conversation = conversation
  end

  def transition_metadata(inbound_message_id:, source:, reason:)
    inbound = public_messages.incoming
    anchor = inbound.find_by(id: inbound_message_id) if inbound_message_id.present?
    anchor ||= inbound.reorder(created_at: :desc, id: :desc).first
    {
      source: source,
      reason: safe_excerpt(reason, 240),
      anchor_inbound_message_id: anchor&.id,
      anchor_created_at: anchor&.created_at&.iso8601(6),
      boundary_message_id: anchor&.id || public_messages.maximum(:id) || 0
    }
  end

  def dispatch_after_commit(generation)
    timestamp = Time.current
    performer = Current.executed_by
    ActiveRecord.after_all_transactions_commit do
      Rails.configuration.dispatcher.dispatch(
        Events::Types::CONVERSATION_BOT_HANDOFF, timestamp,
        conversation: @conversation, handoff_generation: generation, performed_by: performer
      )
    end
  end

  def webhook_payload(generation)
    transition = @conversation.status_transitions.find_by(id: generation)
    payload(transition) if transition&.metadata&.key?('bot_handoff')
  end

  def snapshot(generation, after_id:, message_id:)
    transition = active_transition(generation)
    return { active: false } unless transition

    messages = messages_since(transition)
    return { active: false } if human_reply?(messages)

    page = inbound_page(messages, after_id, message_id)
    {
      active: true,
      handoff: payload(transition),
      messages: page.first(PAGE_SIZE).map { |message| message_excerpt(message) },
      has_more: page.length > PAGE_SIZE
    }
  end

  private

  def public_messages
    @conversation.messages.where(account_id: @conversation.account_id, private: false).without_imported_history
  end

  def active_transition(generation)
    return unless @conversation.open?

    transition = @conversation.status_transitions.reorder(id: :desc).first
    # The locked pending -> open transition is the per-conversation generation.
    transition if transition&.id == generation && transition.metadata.key?('bot_handoff')
  end

  def messages_since(transition)
    metadata = transition.metadata.fetch('bot_handoff')
    anchor_time = metadata['anchor_created_at'].presence || transition.created_at.change(usec: 0)
    public_messages.where('messages.id > ? AND messages.created_at >= ?', metadata.fetch('boundary_message_id'), anchor_time)
  end

  def human_reply?(messages)
    messages.outgoing.where("sender_type = 'User' OR (sender_type IS NULL AND source_id IS NOT NULL)")
            .reorder(nil).includes(:sender, :inbox).find_each.any?(&:verified_handoff_reply?)
  end

  def inbound_page(messages, after_id, message_id)
    incoming = messages.incoming.where('messages.id > ?', after_id)
    incoming = incoming.where(id: message_id) if message_id.positive?
    incoming.reorder(id: :asc).limit(PAGE_SIZE + 1).to_a
  end

  def payload(transition)
    metadata = transition.metadata.fetch('bot_handoff')
    anchor_id = metadata['anchor_inbound_message_id']
    anchor = public_messages.incoming.find_by(id: anchor_id) if anchor_id

    conversation_data(transition.to_status).merge(
      event: 'conversation_bot_handoff',
      handoff_source: metadata.fetch('source'),
      handoff_generation: transition.id,
      anchor_inbound_message_id: anchor_id,
      handoff_reason: metadata['reason'],
      last_inbound_message: anchor && message_excerpt(anchor)
    )
  end

  def conversation_data(status)
    inbox = @conversation.inbox
    contact = @conversation.contact
    conversation = { id: @conversation.id, display_id: @conversation.display_id, status: status,
                     inbox_id: inbox.id, channel: inbox.channel_type }
    {
      conversation: conversation,
      account_id: @conversation.account_id,
      conversation_id: conversation[:id],
      conversation_display_id: conversation[:display_id],
      inbox_id: conversation[:inbox_id],
      channel_type: conversation[:channel],
      inbox: { id: inbox.id, name: inbox.name, channel_type: inbox.channel_type },
      contact: { id: contact.id, name: safe_excerpt(contact.display_full_name, 120) }
    }
  end

  def message_excerpt(message)
    { id: message.id, excerpt: safe_excerpt(message.webhook_content, 320), created_at: message.created_at.iso8601(6) }
  end

  def safe_excerpt(value, limit)
    text = Scheduling::IinValidator.redact_text(value.to_s.scrub)
    text.gsub(URL_PATTERN, '[ссылка]').gsub(PHONE_PATTERN, '[номер]').squish.truncate(limit).presence
  end
end
