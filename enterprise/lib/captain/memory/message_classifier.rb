# frozen_string_literal: true

class Captain::Memory::MessageClassifier
  CHANNEL_LABELS = {
    'Channel::Whatsapp' => 'WhatsApp',
    'Channel::WhatsappWeb' => 'WhatsApp',
    'Channel::Instagram' => 'Instagram',
    'Channel::Telegram' => 'Telegram',
    'Channel::TelegramPersonal' => 'Telegram',
    'Channel::WebWidget' => 'Web',
    'Channel::FacebookPage' => 'Facebook',
    'Channel::Sms' => 'SMS',
    'Channel::TwilioSms' => 'SMS',
    'Channel::Email' => 'Email',
    'Channel::VkCommunity' => 'VK',
    'Channel::Tiktok' => 'TikTok',
    'Channel::Line' => 'Line',
    'Channel::Voice' => 'Звонок',
    'call' => 'Звонок'
  }.freeze
  BROADCAST_BOOL_KEYS = %w[broadcast background_broadcast system_broadcast marketing_broadcast].freeze
  CAMPAIGN_ID_KEYS = %w[campaign_id campaign_run_id].freeze
  INBOUND_DIRECTIONS = %w[inbound incoming].freeze
  OUTBOUND_DIRECTIONS = %w[outbound outgoing].freeze

  class << self
    def channel_label(source)
      return 'Звонок' if call_record?(source)

      channel_type = source.respond_to?(:channel_type) ? source.channel_type.to_s : source.to_s
      return 'WhatsApp' if channel_type == 'Channel::TwilioSms' && source.try(:channel)&.try(:medium).to_s == 'whatsapp'

      CHANNEL_LABELS[channel_type] || 'Чат'
    end

    def channel_badge(source)
      "[#{channel_label(source)}]"
    end

    def channel_types_for(label)
      CHANNEL_LABELS.filter_map { |type, mapped| type if type != 'call' && mapped.casecmp?(label.to_s.strip) }
    end

    def soft_deleted?(message)
      return false if message.nil?

      content = safe_attribute_hash(message, :content_attributes)
      truthy?(content['deleted'])
    end

    def background_broadcast?(message)
      return false if message.nil?
      return false if message.respond_to?(:incoming?) && message.incoming?

      additional = safe_attribute_hash(message, :additional_attributes)
      content = safe_attribute_hash(message, :content_attributes)

      explicit_broadcast?(additional, content) || campaign_marker?(additional, content) ||
        marketing_template?(additional, content) || automated_system_message?(message, additional, content)
    end

    def safe_attribute_hash(record, attr)
      return {}.with_indifferent_access if record.nil?

      safe_hash(record.try(attr))
    rescue TypeError
      {}.with_indifferent_access
    end

    def safe_hash(raw)
      return raw.with_indifferent_access if raw.is_a?(Hash)
      return {}.with_indifferent_access unless raw.is_a?(String) && raw.strip.start_with?('{')

      parsed = JSON.parse(raw)
      parsed.is_a?(Hash) ? parsed.with_indifferent_access : {}.with_indifferent_access
    rescue JSON::ParserError
      {}.with_indifferent_access
    end

    def message_text(message, max_chars: 220)
      raw = message.try(:processed_message_content).presence ||
            message.try(:content).presence ||
            transcribed_audio_text(message)
      clean = Captain::EncodingNormalizer.string(raw.to_s).squish
      max_chars ? clean.truncate(max_chars) : clean
    end

    def call_text(call_record, max_chars: 240, highlight: nil)
      summary = call_summary_or_transcript(call_record, highlight: highlight)
      meta = call_outcome_prefix(call_record)
      combined = [meta, summary].compact_blank.join(' — ')
      clean = Captain::EncodingNormalizer.string(combined).squish
      return clean if max_chars.blank? || clean.length <= max_chars

      excerpt_around(clean, highlight: highlight, max_chars: max_chars, prefix: meta)
    end

    def call_searchable_text(call_record)
      [call_outcome_prefix(call_record), *call_text_candidates(call_record)].compact_blank.join(' — ')
    end

    def call_record?(source)
      (defined?(Telephony::CallSession) && source.is_a?(Telephony::CallSession)) ||
        (defined?(Call) && source.is_a?(Call)) ||
        source.to_s == 'call'
    end

    def explicit_broadcast?(additional, content)
      BROADCAST_BOOL_KEYS.any? { |key| truthy?(additional[key]) || truthy?(content[key]) }
    end

    def campaign_marker?(additional, content)
      CAMPAIGN_ID_KEYS.any? { |key| additional[key].present? || content[key].present? }
    end

    def marketing_template?(additional, content)
      pricing = safe_hash(safe_hash(content['whatsapp_delivery'])['pricing'])
      categories = [additional['campaign_category'], content['campaign_category'],
                    safe_hash(additional['template_params'])['category'], safe_hash(content['template_params'])['category'], pricing['category']]
      categories.any? { |val| val.to_s.strip.casecmp?('marketing') }
    end

    def automated_system_message?(message, additional, content)
      additional['touch_id'].present? || content['automation_rule_id'].present? || (message.respond_to?(:template?) && message.template?)
    end

    def truthy?(value)
      ActiveModel::Type::Boolean.new.cast(value) == true
    end

    def transcribed_audio_text(message)
      return unless message.respond_to?(:attachments)

      message.attachments.filter_map { |att| safe_hash(att.try(:meta))['transcribed_text'].presence }.join(' ').presence
    end

    def call_summary_or_transcript(call_record, highlight: nil)
      candidates = call_text_candidates(call_record)
      return if candidates.empty?
      return candidates.first if highlight.blank?

      needle = highlight.to_s.downcase
      candidates.find { |text| text.downcase.include?(needle) } || candidates.first
    end

    def call_text_candidates(call_record)
      meta = call_metadata_hash(call_record)
      ai_voice = safe_hash(meta['ai_voice'])
      transcript_turns = call_transcript_items(call_record).filter_map { |item| format_transcript_turn(item) }.join(' | ').presence
      raw = [
        call_record.try(:summary), call_record.try(:transcript), meta['summary'], meta['transcript'],
        ai_voice['summary'], (ai_voice['transcript'] if ai_voice['transcript'].is_a?(String)), transcript_turns
      ]
      raw.filter_map { |val| Captain::EncodingNormalizer.string(val.to_s).squish.presence }.uniq
    end

    def format_transcript_turn(item)
      turn = safe_hash(item)
      text = turn['text'].to_s.strip
      return if text.blank?

      speaker = turn['speaker'].to_s.in?(%w[caller customer contact user]) ? 'Клиент' : 'Ассистент'
      "#{speaker}: #{text}"
    end

    def call_transcript_items(call_record)
      meta = call_metadata_hash(call_record)
      ai_voice = safe_hash(meta['ai_voice'])
      transcript = safe_hash(ai_voice['transcript'])
      raw_items = transcript['final_items'].presence || ai_voice['final_transcript']
      raw_items.is_a?(Array) ? raw_items : []
    end

    def call_metadata_hash(call_record)
      raw = call_record.try(:metadata)
      raw = call_record.try(:meta) if raw.blank?
      safe_hash(raw)
    end

    def call_outcome_prefix(call_record)
      dir = call_direction_label(call_record)
      status = call_record.try(:status).to_s.presence
      duration = call_record.try(:duration_seconds).to_i
      parts = [dir, status]
      parts << "#{duration}с" if duration.positive?
      parts.compact.join(', ')
    end

    def call_direction_label(call_record)
      raw = call_record.try(:direction).to_s.strip.downcase
      return 'входящий' if INBOUND_DIRECTIONS.include?(raw)
      return 'исходящий' if OUTBOUND_DIRECTIONS.include?(raw)

      nil
    end

    def excerpt_around(clean, highlight:, max_chars:, prefix:)
      return clean.truncate(max_chars) if highlight.blank?

      match_index = clean.downcase.index(highlight.downcase)
      return clean.truncate(max_chars) if match_index.nil? || match_index + highlight.length <= max_chars - 3

      header = prefix.present? ? "#{prefix} — " : ''
      budget = max_chars - header.length - 6
      return clean.truncate(max_chars) if budget < highlight.length

      window_start = [match_index - (budget / 3), header.length].max
      snippet = clean[window_start, budget].to_s.strip
      "#{header}...#{snippet}...".truncate(max_chars)
    end
  end
end
