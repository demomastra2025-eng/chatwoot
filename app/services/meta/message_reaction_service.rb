class Meta::MessageReactionService
  PRESET_EMOJIS = {
    'love' => '❤️',
    'smile' => '😆',
    'wow' => '😮',
    'sad' => '😢',
    'angry' => '😠',
    'like' => '👍',
    'dislike' => '👎'
  }.freeze

  def initialize(inbox:, messaging:, channel_identifier: nil)
    @inbox = inbox
    @messaging = messaging.to_h.with_indifferent_access
    @channel_identifier = channel_identifier.to_s.presence
  end

  def perform
    reaction = messaging[:reaction].to_h.with_indifferent_access
    target = find_target(reaction[:mid])
    return if target.blank? || target.private? || target.activity?

    target.with_lock { apply_reaction(target, reaction) }
  end

  private

  attr_reader :inbox, :messaging, :channel_identifier

  def find_target(mid)
    return if mid.blank?

    inbox.messages.find_by(source_id: mid.to_s)
  end

  def apply_reaction(target, reaction)
    content_attributes = (target.content_attributes || {}).to_h.deep_dup.deep_stringify_keys
    emoji = resolved_emoji(reaction)
    reacted_at = [normalized_timestamp, target.created_at.to_i].max
    update_meta_reactions!(content_attributes, emoji, reacted_at)
    Conversations::LastReactionSyncService.record_actor_reaction!(
      content_attributes,
      actor_key: outgoing_reaction?(reaction) ? 'outgoing' : "in:#{actor_id(reaction)}",
      emoji: emoji,
      is_outgoing: outgoing_reaction?(reaction),
      reacted_at: reacted_at
    )
    target.update!(content_attributes: content_attributes)
  end

  def update_meta_reactions!(content_attributes, emoji, reacted_at)
    reactions = content_attributes['meta_reactions'].to_h
    key = actor_id_key
    if emoji.present?
      reactions[key] = { 'emoji' => emoji, 'timestamp' => reacted_at }
    else
      reactions.delete(key)
    end
    reactions.present? ? content_attributes['meta_reactions'] = reactions : content_attributes.delete('meta_reactions')
  end

  def resolved_emoji(reaction)
    return '' if reaction[:action].to_s == 'unreact'

    reaction[:emoji].to_s.presence || PRESET_EMOJIS[reaction[:reaction].to_s].to_s
  end

  def outgoing_reaction?(reaction)
    ActiveModel::Type::Boolean.new.cast(reaction[:is_echo]) ||
      (channel_identifier.present? && messaging.dig(:sender, :id).to_s == channel_identifier)
  end

  def actor_id(reaction)
    outgoing_reaction?(reaction) ? 'business' : (messaging.dig(:sender, :id).presence || 'contact').to_s
  end

  def actor_id_key
    actor_id(messaging[:reaction].to_h.with_indifferent_access)
  end

  def normalized_timestamp
    raw = messaging[:timestamp].to_i
    return Time.current.to_i if raw <= 0

    raw > 10_000_000_000 ? raw / 1000 : raw
  end
end
