module Conversations::LastReactionClassMethods
  def record_actor_reaction!(content_attributes, actor_key:, emoji:, is_outgoing:, reacted_at: nil)
    actors = content_attributes['reaction_actors'].to_h.deep_stringify_keys
    normalized = emoji.to_s.strip
    if normalized.present?
      actors[actor_key.to_s] = {
        'emoji' => normalized,
        'is_outgoing' => ActiveModel::Type::Boolean.new.cast(is_outgoing) == true,
        'reacted_at' => (reacted_at.presence || Time.current.to_i).to_i
      }
    else
      actors.delete(actor_key.to_s)
    end
    actors.present? ? content_attributes['reaction_actors'] = actors : content_attributes.delete('reaction_actors')
    content_attributes
  end

  def record_whatsapp_reaction!(target, content_attributes, **opts)
    is_out = opts[:outgoing_echo] || opts[:actor_id].to_s == 'business'
    reacted_at = [opts[:timestamp] || Time.current.to_i, target.created_at.to_i].max
    record_actor_reaction!(
      content_attributes,
      actor_key: is_out ? 'outgoing' : "in:#{opts[:actor_id]}",
      emoji: opts[:emoji],
      is_outgoing: is_out,
      reacted_at: reacted_at
    )
  end

  def stamp_watermarks!(message)
    actors = message.content_attributes.to_h['reaction_actors']
    return unless actors.is_a?(Hash) && actors.present?

    old_actors = message.content_attributes_in_database.to_h['reaction_actors'].to_h
    watermark = nil
    actors.each do |key, raw|
      item = raw.to_h.stringify_keys
      next unless watermark_needed?(item, old_actors[key.to_s])

      watermark ||= max_public_message_id(message)
      actors[key] = item.merge('after_message_id' => watermark)
    end
  end

  def watermark_needed?(item, old_raw)
    return false if item['emoji'].blank?
    return true if item['after_message_id'].blank?

    old_raw.to_h.stringify_keys.slice('emoji', 'reacted_at') != item.slice('emoji', 'reacted_at')
  end

  def max_public_message_id(message)
    return message.id.to_i unless message.conversation

    conv_max = message.conversation.messages.where(account_id: message.account_id, private: false)
                      .where.not(message_type: Message.message_types[:activity]).maximum(:id).to_i
    [conv_max, message.id.to_i].max
  end

  def active_payload(raw, last_message: :unset)
    return if raw.blank?

    data = raw.to_h.stringify_keys
    return if data['emoji'].blank?
    return data if last_message.equal?(:unset)

    superseded_by_message?(data, last_message) ? nil : data
  end

  def superseded_by_message?(data, last_message)
    return true if last_message.blank?
    return true if data['reacted_at'].to_i < last_message.created_at.to_i

    data['after_message_id'].present? && last_message.id.to_i > data['after_message_id'].to_i
  end
end

class Conversations::LastReactionSyncService
  extend Conversations::LastReactionClassMethods

  MAX_PREVIEW_LENGTH = 80
  CANDIDATE_LIMIT = 30
  REACTION_SQL_KEYS = "ARRAY['reaction_actors','whatsapp_reactions','agent_reactions','telegram_reactions','meta_reactions']".freeze
  VOICE_EXT_REGEX = /\.(ogg|oga|opus)\z/i
  MEDIA_KIND_MAP = {
    'image' => 'photo', 'photo' => 'photo', 'video' => 'video', 'audio' => 'audio', 'voice' => 'voice',
    'file' => 'file', 'document' => 'file', 'sticker' => 'sticker', 'location' => 'location',
    'contact' => 'contact', 'ig_reel' => 'ig_reel', 'story_mention' => 'story', 'ig_story' => 'story'
  }.freeze

  def initialize(conversation)
    @conversation = conversation
  end

  def perform
    return if conversation.blank?

    latest_message = latest_public_message
    payload = latest_message.present? ? build_winning_payload(latest_message) : nil
    persist_payload(payload)
  end

  private

  attr_reader :conversation

  def latest_public_message
    public_messages_scope.reorder(created_at: :desc, id: :desc).select(:id, :created_at, :message_type, :private).first
  end

  def public_messages_scope
    conversation.messages.where(account_id: conversation.account_id, private: false).where.not(message_type: Message.message_types[:activity])
  end

  def build_winning_payload(latest_message)
    eligible = active_reaction_entries.reject { |entry| entry_superseded?(entry, latest_message) }
    winner = eligible.max_by { |entry| [entry[:reacted_at], entry[:message].id, entry[:is_outgoing] ? 1 : 0] }
    return if winner.blank?

    target_preview, target_media_type = extract_target_summary(winner[:message])
    {
      'emoji' => winner[:emoji],
      'is_outgoing' => winner[:is_outgoing],
      'reacted_at' => winner[:reacted_at],
      'message_id' => winner[:message].id,
      'after_message_id' => winner[:after_message_id] || preserved_watermark(winner) || latest_message.id,
      'conversation_display_id' => conversation.display_id,
      'target_preview' => target_preview,
      'target_media_type' => target_media_type
    }.compact
  end

  def entry_superseded?(entry, latest_message)
    return true if entry[:reacted_at] < latest_message.created_at.to_i

    entry[:after_message_id].present? && latest_message.id > entry[:after_message_id]
  end

  def preserved_watermark(winner)
    cached = conversation.additional_attributes.to_h.stringify_keys['last_reaction'].to_h.stringify_keys
    return unless cached['message_id'].to_i == winner[:message].id && cached['reacted_at'].to_i == winner[:reacted_at]

    cached['after_message_id']&.to_i
  end

  def active_reaction_entries
    candidate_messages.flat_map { |msg| entries_for_message(msg) }
  end

  def candidate_messages
    sql = Message.attributes_object_sql('content_attributes', 'messages')
    public_messages_scope.where("(#{sql} ?| #{REACTION_SQL_KEYS}) AND COALESCE(#{sql} ->> 'deleted', 'false') != 'true'")
                         .preload(attachments: { file_attachment: :blob }).reorder(created_at: :desc, id: :desc).limit(CANDIDATE_LIMIT).to_a
  end

  def entries_for_message(msg)
    attrs = msg.content_attributes.to_h.deep_stringify_keys
    return [] if ActiveModel::Type::Boolean.new.cast(attrs['deleted']) || msg.voice_call?

    merged = legacy_entries(msg, attrs).merge(actor_entries(msg, attrs))
    valid_tg = telegram_active_emojis(attrs)
    merged.values.select { |item| item[:emoji].present? && (valid_tg.nil? || valid_tg.include?(strip_vs16(item[:emoji]))) }
  end

  def actor_entries(msg, attrs)
    min_ts = msg.created_at.to_i
    attrs['reaction_actors'].to_h.each_with_object({}) do |(key, data), acc|
      item = data.to_h
      next if item['emoji'].blank?

      acc[key.to_s] = {
        emoji: item['emoji'].to_s,
        is_outgoing: ActiveModel::Type::Boolean.new.cast(item['is_outgoing']) == true,
        reacted_at: [item['reacted_at'].to_i, min_ts].max,
        after_message_id: item['after_message_id']&.to_i,
        message: msg
      }
    end
  end

  def legacy_entries(msg, attrs)
    entries = {}
    merge_channel_map!(entries, msg, attrs['whatsapp_reactions']) { |ts| Whatsapp::ProviderTimestamp.normalize(ts) }
    merge_channel_map!(entries, msg, attrs['meta_reactions']) { |ts| ts.to_i.nonzero? }
    merge_agent_map!(entries, msg, attrs['agent_reactions'])
    entries
  end

  def merge_channel_map!(entries, msg, map_data)
    min_ts = msg.created_at.to_i
    map_data.to_h.each do |actor_id, raw|
      data = raw.to_h
      next if data['emoji'].blank?

      outgoing = actor_id.to_s == 'business'
      ts = yield(data['timestamp']) || min_ts
      entries[outgoing ? 'outgoing' : "in:#{actor_id}"] = {
        emoji: data['emoji'].to_s, is_outgoing: outgoing, reacted_at: [ts.to_i, min_ts].max, message: msg
      }
    end
  end

  def merge_agent_map!(entries, msg, map_data)
    min_ts = msg.created_at.to_i
    map_data.to_h.each_value do |raw|
      data = raw.to_h
      next if data['emoji'].blank?

      parsed_ts = Time.zone.parse(data['updated_at'].to_s)&.to_i || min_ts
      entries['outgoing'] = { emoji: data['emoji'].to_s, is_outgoing: true, reacted_at: [parsed_ts, min_ts].max, message: msg }
    end
  end

  def telegram_active_emojis(attrs)
    return nil unless attrs.key?('telegram_reactions')

    Array(attrs.dig('telegram_reactions', 'results')).each_with_object(Set.new) do |raw, set|
      item = raw.to_h.deep_stringify_keys
      next if item['count'].to_i <= 0

      emoji = telegram_item_emoji(item['reaction'].to_h)
      set << strip_vs16(emoji) if emoji.present?
    end
  end

  def telegram_item_emoji(reaction)
    return reaction['emoji'].to_s if reaction['emoji'].present?
    return '⭐' if reaction['type'] == 'paid'

    reaction['type'] == 'custom_emoji' ? '✨' : nil
  end

  def strip_vs16(value)
    value.to_s.delete("\uFE0F")
  end

  def extract_target_summary(msg)
    return [nil, 'sticker'] if msg.sticker?

    attrs = msg.content_attributes.to_h.deep_stringify_keys
    text = normalized_target_text(msg, attrs)
    return [text.truncate(MAX_PREVIEW_LENGTH, omission: '…'), nil] if text.present?

    [nil, resolve_media_type(msg, attrs)]
  end

  def normalized_target_text(msg, attrs)
    raw = attrs.dig('email', 'subject').presence || msg.content_for_display.to_s
    return '' if raw.blank?

    plain = ChatwootMarkdownRenderer.new(raw).render_markdown_to_plain_text.gsub(/\s+/, ' ').strip
    plain == '[Attachment]' && media_present?(msg, attrs) ? '' : plain
  end

  def media_present?(msg, attrs)
    msg.attachments.any? || attrs['history_attachment'].present? || attrs['telegram_unavailable_attachments'].present?
  end

  def resolve_media_type(msg, attrs)
    return 'voice' if voice_note?(msg, attrs)

    kind = msg.attachments.first&.file_type.to_s.presence ||
           attrs.dig('history_attachment', 'kind').to_s.presence ||
           Array(attrs['telegram_unavailable_attachments']).first.to_h['kind'].to_s
    MEDIA_KIND_MAP[kind] || (attrs['story_id'].present? ? 'story' : 'message')
  end

  def voice_note?(msg, attrs)
    return true if ActiveModel::Type::Boolean.new.cast(attrs['voice_note'] || attrs['voiceNote'])
    return true if attrs.dig('history_attachment', 'kind').to_s == 'voice'

    voice_audio_attachment?(msg.attachments.first)
  end

  def voice_audio_attachment?(att)
    return false unless att&.file_type.to_s == 'audio'
    return true if ActiveModel::Type::Boolean.new.cast(att.meta.to_h['is_recorded_audio'])
    return true unless att.file.attached?

    att.file.content_type.to_s.match?(/ogg|opus/) || att.file.filename.to_s.match?(VOICE_EXT_REGEX)
  end

  def persist_payload(payload)
    attrs = (conversation.additional_attributes || {}).to_h.deep_stringify_keys
    return payload if attrs['last_reaction'] == payload

    payload.present? ? attrs['last_reaction'] = payload : attrs.delete('last_reaction')
    conversation.update_columns(additional_attributes: attrs) # rubocop:disable Rails/SkipsModelValidations
    conversation.additional_attributes = attrs
    payload
  end
end
