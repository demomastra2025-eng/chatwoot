# Find the various telegram payload samples here: https://core.telegram.org/bots/webhooks#testing-your-bot-with-updates
# https://core.telegram.org/bots/api#available-types

class Telegram::UpdateMessageService
  pattr_initialize [:inbox!, :params!]

  def perform
    if params[:message_reaction].present?
      process_message_reaction
      return
    end

    transform_business_message!
    find_contact_inbox
    find_conversation
    find_message
    update_message
  rescue StandardError => e
    Rails.logger.error "Error while processing telegram message update #{e.message}"
  end

  private

  def find_contact_inbox(chat_id = nil)
    resolved_chat_id = chat_id || params.dig(:edited_message, :chat, :id)
    @contact_inbox = inbox.contact_inboxes.find_by!(source_id: resolved_chat_id)
  end

  def find_conversation
    @conversation = @contact_inbox.conversations.last
  end

  def find_message(message_id = nil)
    resolved_message_id = message_id || params.dig(:edited_message, :message_id)
    @message = @conversation.messages.find_by(source_id: resolved_message_id.to_s)
  end

  def update_message
    edited_message = params[:edited_message]
    updated_content = edited_message[:text].presence || edited_message[:caption].presence
    return if updated_content.blank? || @message.blank?

    @message.update!(
      content: updated_content,
      content_attributes: (@message.content_attributes || {}).merge(edited: true)
    )
  end

  def process_message_reaction
    reaction_event = params[:message_reaction].to_h.with_indifferent_access
    return unless locate_reaction_message(reaction_event)

    @message.with_lock do
      attrs = (@message.content_attributes || {}).to_h.deep_dup.deep_stringify_keys
      existing = attrs['telegram_reactions'].to_h.with_indifferent_access
      attrs['telegram_reactions'] = reaction_payload(existing, reaction_event)
      record_telegram_actor_reaction!(attrs, reaction_event)
      @message.update!(content_attributes: attrs)
    end
  end

  def locate_reaction_message(reaction_event)
    chat_id = reaction_event.dig(:chat, :id)
    message_id = reaction_event[:message_id]
    return false if chat_id.blank? || message_id.blank?

    find_contact_inbox(chat_id)
    find_conversation
    return false if @conversation.blank?

    find_message(message_id).present?
  end

  def record_telegram_actor_reaction!(content_attributes, reaction_event)
    is_out = telegram_bot_actor?(reaction_event[:user])
    actor = reaction_event.dig(:user, :id) || reaction_event.dig(:actor_chat, :id) || 'contact'
    latest_item = Array(reaction_event[:new_reaction]).filter_map { |raw| normalize_telegram_reaction_item(raw) }.last
    Conversations::LastReactionSyncService.record_actor_reaction!(
      content_attributes,
      actor_key: is_out ? 'outgoing' : "in:#{actor}",
      emoji: telegram_item_display_emoji(latest_item),
      is_outgoing: is_out,
      reacted_at: [reaction_event[:date].to_i.nonzero? || Time.current.to_i, @message.created_at.to_i].max
    )
  end

  def telegram_bot_actor?(user_payload)
    user = user_payload.to_h.with_indifferent_access
    ActiveModel::Type::Boolean.new.cast(user[:is_bot]) == true &&
      user[:username].to_s.casecmp?(inbox.channel.try(:bot_name).to_s)
  end

  def telegram_item_display_emoji(item)
    return '' if item.blank?
    return item['emoji'].to_s if item['emoji'].present?
    return '⭐' if item['type'] == 'paid'
    return '✨' if item['type'] == 'custom_emoji'

    ''
  end

  def reaction_payload(existing, event)
    new_reactions = Array(event[:new_reaction])
    payload = apply_telegram_reaction_diff(existing, old_reactions: Array(event[:old_reaction]), new_reactions: new_reactions)
    recent = update_recent_reactions(existing[:recent_reactions], actor: telegram_reaction_actor(event), new_reactions: new_reactions)
    payload['recent_reactions'] = recent if recent.present?
    payload
  end

  def apply_telegram_reaction_diff(existing_payload, old_reactions:, new_reactions:)
    results = Array(existing_payload.to_h.with_indifferent_access[:results]).map do |entry|
      item = entry.to_h.deep_stringify_keys
      item['reaction'] = item['reaction'].to_h
      item['count'] = item['count'].to_i
      item
    end

    old_reactions.each do |raw|
      norm = normalize_telegram_reaction_item(raw)
      next if norm.blank?

      found = results.find { |r| r['reaction'] == norm }
      next unless found

      found['count'] = [found['count'] - 1, 0].max
    end

    new_reactions.each do |raw|
      norm = normalize_telegram_reaction_item(raw)
      next if norm.blank?

      found = results.find { |r| r['reaction'] == norm }
      if found
        found['count'] += 1
      else
        results << { 'reaction' => norm, 'count' => 1 }
      end
    end

    results.reject! { |r| r['count'].to_i <= 0 }
    total_count = results.sum { |r| r['count'].to_i }

    {
      'total_count' => total_count,
      'results' => results
    }
  end

  def update_recent_reactions(existing_recent, actor:, new_reactions:)
    recent = Array(existing_recent).map { |entry| entry.to_h.deep_stringify_keys }
    return recent if actor.blank?

    peer_id = actor['peer_id']
    recent.reject! { |entry| entry['peer_id'] == peer_id }

    new_reactions.each do |raw|
      norm = normalize_telegram_reaction_item(raw)
      next if norm.blank?

      recent << {
        'peer_id' => peer_id,
        'user_name' => actor['user_name'],
        'reaction' => norm
      }.compact
    end
    recent.last(50)
  end

  def telegram_reaction_actor(reaction_event)
    user = reaction_event[:user].to_h.with_indifferent_access
    return telegram_peer('user', user[:id], telegram_user_name(user)) if user[:id].present?

    actor_chat = reaction_event[:actor_chat].to_h.with_indifferent_access
    return if actor_chat[:id].blank?

    telegram_peer('chat', actor_chat[:id], actor_chat[:title].to_s.strip.presence)
  end

  def telegram_peer(type, id, name)
    { 'peer_id' => { 'type' => type, 'id' => id.to_s }, 'user_name' => name }.compact
  end

  def telegram_user_name(user)
    name = [user[:first_name], user[:last_name]].compact_blank.join(' ').presence
    username = user[:username].to_s.strip.presence
    name || (username && "@#{username.delete_prefix('@')}")
  end

  def normalize_telegram_reaction_item(raw)
    item = raw.to_h.with_indifferent_access
    type = item[:type].to_s.presence || 'emoji'
    if type == 'emoji' && item[:emoji].present?
      { 'type' => 'emoji', 'emoji' => item[:emoji].to_s }
    elsif type == 'custom_emoji' && item[:custom_emoji_id].present?
      { 'type' => 'custom_emoji', 'custom_emoji_id' => item[:custom_emoji_id].to_s }
    elsif type == 'paid'
      { 'type' => 'paid' }
    end
  end

  def transform_business_message!
    params[:edited_message] = params[:edited_business_message] if params[:edited_business_message].present?
  end
end
