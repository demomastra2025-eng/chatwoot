class TelegramPersonal::UpdateMessageService
  pattr_initialize [:inbox!, :params!]

  def perform
    message = find_message
    return if message.blank?

    message.with_lock do
      content = params[:text].presence || params[:caption].presence || message.content
      attrs = (message.content_attributes || {}).to_h.deep_dup.deep_stringify_keys
      apply_updated_content_attributes!(message, attrs, content_changed: content != message.content)
      message.update!(content: content, content_attributes: attrs)
    end
  end

  private

  def apply_updated_content_attributes!(message, attrs, content_changed:)
    attrs['edited'] = true if content_changed
    if params.key?(:reactions)
      sync_telegram_personal_reaction_actors!(message, attrs, params[:reactions].to_h)
      attrs['telegram_reactions'] = params[:reactions].to_h
    end
    attrs['telegram_forwarded_from'] = params[:forwarded_from].to_h if params[:forwarded_from].present?
  end

  def sync_telegram_personal_reaction_actors!(message, attrs, incoming_reactions)
    prev_map = summarize_tg_results(attrs.dig('telegram_reactions', 'results'))
    next_map = summarize_tg_results(incoming_reactions[:results] || incoming_reactions['results'])
    reacted_at = [params[:date].to_i.nonzero? || Time.current.to_i, message.created_at.to_i].max
    sync_tg_outgoing_actor!(attrs, prev_map, next_map, reacted_at)
    sync_tg_incoming_actors!(attrs, prev_map, next_map, reacted_at)
  end

  def summarize_tg_results(results)
    Array(results).each_with_object({}) do |raw, map|
      item = raw.to_h.deep_stringify_keys
      emoji = tg_display_emoji(item['reaction'].to_h)
      next if emoji.blank?

      chosen = ActiveModel::Type::Boolean.new.cast(item['chosen'])
      count = item['count'].to_i
      map[emoji] = { chosen: chosen, incoming_count: [count - (chosen ? 1 : 0), 0].max }
    end
  end

  def sync_tg_outgoing_actor!(attrs, prev_map, next_map, reacted_at)
    prev_out = prev_map.find { |_k, v| v[:chosen] }&.first.to_s
    next_out = next_map.find { |_k, v| v[:chosen] }&.first.to_s
    return if prev_out == next_out

    Conversations::LastReactionSyncService.record_actor_reaction!(
      attrs, actor_key: 'outgoing', emoji: next_out, is_outgoing: true, reacted_at: reacted_at
    )
  end

  def sync_tg_incoming_actors!(attrs, prev_map, next_map, reacted_at)
    (prev_map.keys | next_map.keys).each do |emoji|
      prev_in = prev_map.dig(emoji, :incoming_count).to_i
      next_in = next_map.dig(emoji, :incoming_count).to_i
      if next_in <= 0 && prev_in.positive?
        Conversations::LastReactionSyncService.record_actor_reaction!(
          attrs, actor_key: "in:#{emoji}", emoji: '', is_outgoing: false, reacted_at: reacted_at
        )
      elsif next_in > prev_in
        Conversations::LastReactionSyncService.record_actor_reaction!(
          attrs, actor_key: "in:#{emoji}", emoji: emoji, is_outgoing: false, reacted_at: reacted_at
        )
      end
    end
  end

  def tg_display_emoji(reaction)
    return reaction['emoji'].to_s if reaction['emoji'].present?
    return '⭐' if reaction['type'] == 'paid'
    return '✨' if reaction['type'] == 'custom_emoji'

    ''
  end

  def find_message
    message_id = params[:message_id].to_s
    return if message_id.blank?

    scope = scoped_messages
    candidates = TelegramPersonal::MessageSourceId.candidates(message_id, chat_id: target_chat_id)
    raw_id = TelegramPersonal::MessageSourceId.provider_id(message_id)

    content_attrs = Message.attributes_object_sql('content_attributes', 'messages')

    scope.where(source_id: candidates).first ||
      scope.where(
        "jsonb_typeof(#{content_attrs} -> 'telegram_message_ids') = 'array' " \
        "AND (#{content_attrs} -> 'telegram_message_ids') @> CAST(? AS jsonb)",
        [raw_id].to_json
      ).first
  end

  def scoped_messages
    return inbox.messages if target_chat_id.blank?

    contact_inbox = inbox.contact_inboxes.find_by(source_id: target_chat_id)
    return inbox.messages.none if contact_inbox.blank?

    inbox.messages.joins(:conversation).where(conversations: { contact_inbox_id: contact_inbox.id })
  end

  def target_chat_id
    (params[:chat_id] || params[:peer_user_id]).to_s.presence
  end
end
