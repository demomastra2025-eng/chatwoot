# frozen_string_literal: true

class Telephony::CallTranscriptSanitizer
  TRANSCRIPTION_KEYS = {
    text: 'text', items: 'transcript_items', summary: 'summary', topics: 'topics'
  }.freeze
  MESSAGE_DATA_KEYS = {
    text: 'transcript', items: 'transcript_items', summary: 'transcript_summary', topics: 'transcript_topics'
  }.freeze

  class << self
    def sanitize_summary(summary)
      return if summary.nil?

      Telephony::CallTranscript.sanitize_field(summary).presence
    end

    def raw_segments_artifact?(segments)
      Array(segments).any? { |seg| artifact?(segment_raw_text(seg)) }
    end

    def segment_raw_text(seg)
      return seg if seg.is_a?(String)
      return seg[2] if seg.is_a?(Array)
      return seg.text if seg.respond_to?(:text) && !seg.is_a?(Hash)

      seg.to_h.stringify_keys['text'] if seg.respond_to?(:to_h)
    end

    def sanitize_call_metadata(metadata, direction: 'inbound')
      return metadata unless metadata.is_a?(Hash)

      eff_dir = effective_direction(metadata, direction)
      cleaned = metadata.deep_dup
      if cleaned['recording'].is_a?(Hash) && cleaned['recording']['transcription'].is_a?(Hash)
        cleaned['recording']['transcription'] = sanitize_transcription_hash(cleaned['recording']['transcription'], direction: eff_dir)
      end
      sanitize_ai_voice!(cleaned['ai_voice']) if cleaned['ai_voice'].is_a?(Hash)
      cleaned
    end

    def sanitize_transcription_hash(raw_transcription, direction: 'inbound')
      return raw_transcription unless raw_transcription.is_a?(Hash)

      tr = raw_transcription.deep_dup
      sanitize_voicecore!(tr['voicecore']) if tr['voicecore'].is_a?(Hash)
      sanitize_fields!(tr, TRANSCRIPTION_KEYS, direction: normalize_direction(direction))
      tr
    end

    def sanitize_message_data(raw_data, fallback_direction: 'inbound')
      return raw_data unless raw_data.is_a?(Hash) && relevant_message_data?(raw_data)

      data = raw_data.deep_dup
      eff_dir = effective_direction(data, data['call_direction'] || data['callDirection'], fallback: fallback_direction)
      if data['recording'].is_a?(Hash) && data['recording']['transcription'].is_a?(Hash)
        data['recording']['transcription'] = sanitize_transcription_hash(data['recording']['transcription'], direction: eff_dir)
      end
      sanitize_ai_voice!(data['ai_voice']) if data['ai_voice'].is_a?(Hash)
      sanitize_fields!(data, MESSAGE_DATA_KEYS, direction: eff_dir)
      data
    end

    private

    def relevant_message_data?(data)
      MESSAGE_DATA_KEYS.values.any? { |k| data.key?(k) } ||
        data.dig('recording', 'transcription').is_a?(Hash) ||
        data['ai_voice'].is_a?(Hash)
    end

    def sanitize_fields!(target, keys, direction:)
      items = target[keys[:items]]
      return sanitize_with_items!(target, items, keys, direction: direction) if items.is_a?(Array) && items.any?
      return recover_or_scrub_text!(target, keys, direction: direction) if artifact?(target[keys[:text]])

      scrub_summary_and_topics!(target, keys)
    end

    def sanitize_with_items!(target, items, keys, direction:)
      return mark_corrupted!(target, keys) if items.any? { |item| artifact?(extract_item_text(item)) }

      if target.key?(keys[:text]) && artifact?(target[keys[:text]])
        target[keys[:text]] = Telephony::CallTranscript.format(items, direction: direction)
      end
      scrub_summary_and_topics!(target, keys)
    end

    def recover_or_scrub_text!(target, keys, direction:)
      parsed = Telephony::CallTranscript.parse(target[keys[:text]], direction: direction)
      return mark_corrupted!(target, keys) if parsed['invalid_json'] || (parsed['text'].blank? && parsed['transcript_items'].empty?)

      apply_recovered!(target, parsed, keys)
    end

    def apply_recovered!(target, parsed, keys)
      target[keys[:text]] = parsed['text']
      target[keys[:items]] = parsed['transcript_items'] if target.key?(keys[:items]) || parsed['transcript_items'].any?
      apply_recovered_summary!(target, parsed['summary'], keys[:summary])
      apply_recovered_topics!(target, parsed['topics'], keys[:topics])
    end

    def apply_recovered_summary!(target, fallback, key)
      return unless target.key?(key) || fallback.present?

      target[key] = Telephony::CallTranscript.sanitize_field(target[key]).presence || fallback
    end

    def apply_recovered_topics!(target, fallback, key)
      return unless target.key?(key) || fallback.any?

      target[key] = clean_topics(target[key]).presence || fallback
    end

    def mark_corrupted!(target, keys)
      target[keys[:items]] = [] if target.key?(keys[:items])
      target[keys[:text]] = '' if target.key?(keys[:text])
      scrub_summary_and_topics!(target, keys)
      target['transcript_corrupted'] = true
    end

    def scrub_summary_and_topics!(target, keys)
      target[keys[:summary]] = '' if target.key?(keys[:summary]) && artifact?(target[keys[:summary]])
      topics = target[keys[:topics]]
      target[keys[:topics]] = clean_topics(topics) if topics.is_a?(Array) && topics.any? { |t| artifact?(t) }
    end

    def sanitize_voicecore!(voicecore)
      turns = voicecore['dialogue_turns']
      voicecore['dialogue_turns'] = [] if turns.is_a?(Array) && turns.any? { |turn| artifact?(extract_item_text(turn)) }
    end

    def sanitize_ai_voice!(ai_voice)
      if ai_voice['final_transcript'].is_a?(String) && artifact?(ai_voice['final_transcript'])
        ai_voice['final_transcript'] = ''
      elsif ai_voice['final_transcript'].is_a?(Array)
        ai_voice['final_transcript'] = scrub_turn_list(ai_voice['final_transcript'])
      end
      tr = ai_voice['transcript']
      return unless tr.is_a?(Hash)

      %w[final_items partial_items].each { |k| tr[k] = scrub_turn_list(tr[k]) if tr[k].is_a?(Array) }
    end

    def scrub_turn_list(list)
      list.any? { |item| artifact?(extract_item_text(item)) } ? [] : list
    end

    def clean_topics(topics)
      Array(topics).reject { |topic| artifact?(topic) }
    end

    def extract_item_text(item)
      return item[2] if item.is_a?(Array)

      item.to_h.stringify_keys['text'] if item.respond_to?(:to_h)
    end

    def artifact?(value)
      Telephony::CallTranscriptSchema.raw_json_artifact?(value)
    end

    def effective_direction(container, raw_direction, fallback: 'inbound')
      return 'inbound' if container.dig('ai_voice', 'enabled') == true || container.dig('aiVoice', 'enabled') == true

      dir = raw_direction.to_s.strip.downcase
      %w[inbound outbound].include?(dir) ? dir : normalize_direction(fallback)
    end

    def normalize_direction(value)
      value.to_s.strip.casecmp?('outbound') ? 'outbound' : 'inbound'
    end
  end
end
