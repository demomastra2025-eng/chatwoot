# frozen_string_literal: true

class Captain::Instagram::NoiseFilter
  NOISE_FILTERED_ATTRIBUTE = 'captain_noise_filtered'
  STORY_REPLY_IMAGE_TYPES = %w[ig_story_reply ig_story].freeze
  MEDIA_ATTACHMENT_TYPES = %w[image video story_mention].freeze
  STORY_MENTION_CONTENT_PATTERN = /\A\S+\s+(?:упомянул(?:а)?\s+Вас\s+в\s+истории|mentioned\s+you\s+in\s+(?:the|their)\s+story):?\s*\z/i
  KEYCAP_EMOJI_PATTERN = /[0-9#*]\uFE0F?\u20E3/
  MEANINGFUL_TEXT_PATTERN = /[\p{L}\p{N}]/

  def self.skip_reason(message)
    new(message: message).skip_reason
  end

  def self.skip_with_log?(message)
    new(message: message).skip_with_log?
  end

  def initialize(message:)
    @message = message
  end

  def skip_reason
    return nil unless eligible_message?

    flags = effective_flags
    return nil unless flags.values.any?

    match_reason(flags)
  end

  def skip_with_log?
    reason = skip_reason
    return false if reason.blank?

    mark_noise_filtered(reason)
    log_skipped(reason)
    true
  end

  private

  def eligible_message?
    return false if @message.blank?
    return false unless @message.incoming? && !@message.private?

    instagram_inbox? && account.present?
  end

  def inbox
    @inbox ||= @message.inbox
  end

  def account
    @account ||= @message.account || @message.conversation&.account
  end

  def instagram_inbox?
    return false if inbox.blank?
    return true if inbox.respond_to?(:instagram_direct?) && inbox.instagram_direct?

    inbox.respond_to?(:instagram?) && inbox.instagram? && instagram_direct_conversation?
  end

  def instagram_direct_conversation?
    attributes = @message.conversation&.additional_attributes
    attributes.is_a?(Hash) && attributes['type'] == 'instagram_direct_message'
  end

  def effective_flags
    Captain::AccountSettings.new(account).instagram_noise_filter_for(inbox)
  end

  def match_reason(flags)
    return (flags['ignore_story_mentions'] ? :story_mention : nil) if story_mention?
    return :empty_reel if flags['ignore_empty_reels'] && empty_reel?

    story_reply? ? story_reply_reason(flags) : nil
  end

  def mark_noise_filtered(reason)
    reason_value = reason.to_s
    return mark_persisted_noise_filtered(reason_value) if @message.persisted?

    attributes = normalized_additional_attributes(@message.additional_attributes)
    @message.additional_attributes = attributes.merge(NOISE_FILTERED_ATTRIBUTE => reason_value)
  end

  def mark_persisted_noise_filtered(reason_value)
    @message.with_lock do
      attributes = normalized_additional_attributes(@message.additional_attributes)
      next if attributes[NOISE_FILTERED_ATTRIBUTE] == reason_value

      # Callback-free JSONB marker so Captain buffer/fence queries ignore skipped noise.
      # rubocop:disable Rails/SkipsModelValidations
      @message.update_column(:additional_attributes, attributes.merge(NOISE_FILTERED_ATTRIBUTE => reason_value))
      # rubocop:enable Rails/SkipsModelValidations
    end
  end

  def normalized_additional_attributes(raw)
    raw.is_a?(Hash) ? raw.dup : {}
  end

  def log_skipped(reason)
    Rails.logger.info(
      "[CAPTAIN][InstagramNoiseFilter] skipped_instagram_noise: #{reason} " \
      "account_id=#{account&.id} inbox_id=#{inbox&.id} " \
      "conversation_id=#{@message.conversation_id} message_id=#{@message.id}"
    )
  end

  def story_reply_reason(flags)
    return :emoji_story_reply if flags['ignore_emoji_story_replies'] && emoji_or_empty_content?
    return :story_reply if flags['ignore_all_story_replies']

    nil
  end

  def story_mention?
    @story_mention = compute_story_mention? if @story_mention.nil?
    @story_mention
  end

  def compute_story_mention?
    return true if @message.respond_to?(:instagram_story_mention?) && @message.instagram_story_mention?
    return true if image_type == 'story_mention'
    return true if attachment_file_types.include?('story_mention')

    story_metadata_without_reply? &&
      attachment_file_types.intersect?(MEDIA_ATTACHMENT_TYPES) &&
      STORY_MENTION_CONTENT_PATTERN.match?(message_content.strip)
  end

  def empty_reel?
    attachment_file_types.any? &&
      attachment_file_types.all?('ig_reel') &&
      message_content.strip.empty?
  end

  def story_reply?
    return false if story_mention?

    STORY_REPLY_IMAGE_TYPES.include?(image_type) ||
      attachment_file_types.include?('ig_story') ||
      content_attributes[:story_id].present?
  end

  def story_metadata_without_reply?
    content_attributes[:story_id].present? &&
      STORY_REPLY_IMAGE_TYPES.exclude?(image_type) &&
      attachment_file_types.exclude?('ig_story')
  end

  def emoji_or_empty_content?
    stripped = message_content.gsub(KEYCAP_EMOJI_PATTERN, '')
    !MEANINGFUL_TEXT_PATTERN.match?(stripped)
  end

  def image_type
    @image_type ||= content_attributes[:image_type].to_s
  end

  def message_content
    @message_content ||= @message.content.to_s
  end

  def attachment_file_types
    @attachment_file_types ||= @message.attachments.filter_map { |attachment| attachment.file_type&.to_s }
  end

  def content_attributes
    @content_attributes ||= parse_content_attributes(@message.content_attributes)
  end

  def parse_content_attributes(raw)
    parsed = raw.is_a?(String) ? JSON.parse(raw) : raw
    parsed.is_a?(Hash) ? parsed.with_indifferent_access : {}.with_indifferent_access
  rescue JSON::ParserError
    {}.with_indifferent_access
  end
end
