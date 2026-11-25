# frozen_string_literal: true

class Telephony::CallTranscriptSanitizer
  TRANSCRIPTION_KEYS = { text: 'text', items: 'transcript_items', summary: 'summary', topics: 'topics' }.freeze
  MESSAGE_DATA_KEYS = { text: 'transcript', items: 'transcript_items', summary: 'transcript_summary', topics: 'transcript_topics' }.freeze
  PAYLOAD_TRANSCRIPT_KEYS = %w[final_transcript finalTranscript transcript transcript_items transcriptItems items].freeze

  class << self
    def sanitize_summary(summary)
      Telephony::CallTranscript.sanitize_field(summary).presence unless summary.nil?
    end

    def raw_segments_artifact?(segments)
      Array(segments).any? { |seg| Telephony::CallTranscriptSchema.raw_json_artifact?(segment_raw_text(seg)) }
    end

    def segment_raw_text(seg)
      return seg if seg.is_a?(String)
      return seg[2] if seg.is_a?(Array)
      return seg['text'] || seg[:text] if seg.is_a?(Hash)

      seg.respond_to?(:text) ? seg.text : (seg.to_h.stringify_keys['text'] if seg.respond_to?(:to_h))
    end

    def sanitize_call_metadata(metadata, direction: 'inbound')
      return metadata unless metadata.is_a?(Hash)

      eff_dir = effective_direction(metadata, direction)
      cleaned = metadata.deep_dup
      sanitize_nested_recording!(cleaned, direction: eff_dir)
      sanitize_ai_voice!(cleaned['ai_voice']) if cleaned['ai_voice'].is_a?(Hash)
      cleaned['summary'] = '' if string_artifact?(cleaned['summary'])
      cleaned
    end

    def sanitize_transcription_hash(raw_transcription, direction: 'inbound')
      return raw_transcription unless raw_transcription.is_a?(Hash)

      tr = raw_transcription.deep_dup
      if hash_dig(tr, 'voicecore', 'dialogue_turns').is_a?(Array)
        tr['voicecore']['dialogue_turns'] = scrub_turn_list(tr['voicecore']['dialogue_turns'])
      end
      sanitize_fields!(tr, TRANSCRIPTION_KEYS, direction: normalize_direction(direction))
      tr
    end

    def sanitize_message_data(raw_data, fallback_direction: 'inbound')
      return raw_data unless relevant_message_data?(raw_data)

      data = raw_data.deep_dup
      eff_dir = effective_direction(data, data['call_direction'] || data['callDirection'], fallback: fallback_direction)
      sanitize_nested_recording!(data, direction: eff_dir)
      sanitize_ai_voice!(data['ai_voice']) if data['ai_voice'].is_a?(Hash)
      sanitize_fields!(data, MESSAGE_DATA_KEYS, direction: eff_dir)
      data
    end

    def sanitize_conversation_attributes(raw_attrs)
      return raw_attrs unless relevant_conversation_attributes?(raw_attrs)

      attrs = raw_attrs.deep_dup
      attrs['summary'] = '' if string_artifact?(attrs['summary'])
      attrs[:summary] = '' if string_artifact?(attrs[:summary])
      sanitize_ai_voice!(attrs['ai_voice']) if attrs['ai_voice'].is_a?(Hash)
      sanitize_nested_recording!(attrs, direction: 'inbound')
      attrs
    end

    def audio_attachment_fields(attachment)
      raw = attachment.meta&.[]('transcribed_text').to_s
      return { transcribed_text: raw } unless attachment.audio? && string_artifact?(raw)

      recover_audio_transcript(raw, direction: attachment.message&.outgoing? ? 'outbound' : 'inbound')
    end

    def relevant_message_data?(data)
      data.is_a?(Hash) && (message_transcript_fields?(data) ||
        hash_dig(data, 'recording', 'transcription').is_a?(Hash) || data['ai_voice'].is_a?(Hash))
    end

    private

    def recover_audio_transcript(raw, direction:)
      recovered = Telephony::CallTranscriptLegacy.recover(raw, direction: direction)
      recovered ? { transcribed_text: recovered['text'] } : { transcribed_text: '', transcript_corrupted: true }
    end

    def sanitize_nested_recording!(container, direction:)
      return unless hash_dig(container, 'recording', 'transcription').is_a?(Hash)

      container['recording']['transcription'] = sanitize_transcription_hash(container['recording']['transcription'], direction: direction)
    end

    def message_transcript_fields?(data)
      data['transcript'].is_a?(String) || data['transcript_items'].is_a?(Array) ||
        data['transcript_summary'].is_a?(String) || data['transcript_topics'].is_a?(Array)
    end

    def relevant_conversation_attributes?(attrs)
      attrs.is_a?(Hash) && (string_artifact?(attrs['summary']) || string_artifact?(attrs[:summary]) ||
        attrs['ai_voice'].is_a?(Hash) || hash_dig(attrs, 'recording', 'transcription').is_a?(Hash))
    end

    def sanitize_fields!(target, keys, direction:)
      items = target[keys[:items]]
      return sanitize_with_items!(target, items, keys, direction: direction) if items.is_a?(Array) && items.any?
      return recover_or_scrub_text!(target, keys, direction: direction) if string_artifact?(target[keys[:text]])

      scrub_summary_and_topics!(target, keys)
    end

    def sanitize_with_items!(target, items, keys, direction:)
      return mark_corrupted!(target, keys) if items.any? { |item| item_artifact?(item) }

      target[keys[:text]] = Telephony::CallTranscript.format(items, direction: direction) if string_artifact?(target[keys[:text]])
      scrub_summary_and_topics!(target, keys)
    end

    def recover_or_scrub_text!(target, keys, direction:)
      raw_text = target[keys[:text]]
      parsed = Telephony::CallTranscript.parse(raw_text, direction: direction)
      if parsed['invalid_json'] || (parsed['text'].blank? && parsed['transcript_items'].empty?)
        parsed = Telephony::CallTranscriptLegacy.recover(raw_text, direction: direction)
      end
      parsed ? apply_recovered!(target, parsed, keys) : mark_corrupted!(target, keys)
    end

    def apply_recovered!(target, parsed, keys)
      target[keys[:text]] = parsed['text']
      target[keys[:items]] = parsed['transcript_items'] if target.key?(keys[:items]) || parsed['transcript_items'].any?
      apply_recovered_summary!(target, parsed['summary'], keys[:summary])
      target[keys[:topics]] = clean_topics(target[keys[:topics]]).presence || parsed['topics'] if target.key?(keys[:topics]) || parsed['topics'].any?
    end

    def apply_recovered_summary!(target, fallback, key)
      return unless target.key?(key) || fallback.present?

      target[key] = (target[key].is_a?(String) ? Telephony::CallTranscript.sanitize_field(target[key]) : '').presence || fallback
    end

    def mark_corrupted!(target, keys)
      target[keys[:items]] = [] if target.key?(keys[:items])
      target[keys[:text]] = '' if target.key?(keys[:text])
      scrub_summary_and_topics!(target, keys)
      target['transcript_corrupted'] = true
    end

    def scrub_summary_and_topics!(target, keys)
      target[keys[:summary]] = '' if target.key?(keys[:summary]) && string_artifact?(target[keys[:summary]])
      topics = target[keys[:topics]]
      target[keys[:topics]] = clean_topics(topics) if topics.is_a?(Array) && topics.any? { |t| string_artifact?(t) }
    end

    def sanitize_ai_voice!(ai_voice)
      scrub_transcript_value!(ai_voice, 'final_transcript')
      ai_voice['summary'] = '' if string_artifact?(ai_voice['summary'])
      sanitize_ai_voice_transcript!(ai_voice['transcript']) if ai_voice['transcript'].is_a?(Hash)
      sanitize_finalize_entry!(ai_voice['finalize']) if ai_voice['finalize'].is_a?(Hash)
      Array(ai_voice['finalize_conflicts']).each { |entry| sanitize_finalize_entry!(entry) if entry.is_a?(Hash) }
    end

    def sanitize_ai_voice_transcript!(transcript)
      %w[text summary].each { |k| transcript[k] = '' if string_artifact?(transcript[k]) }
      %w[final_items partial_items].each { |k| transcript[k] = scrub_turn_list(transcript[k]) if transcript[k].is_a?(Array) }
    end

    def sanitize_finalize_entry!(entry)
      entry['summary'] = '' if string_artifact?(entry['summary'])
      scrub_transcript_value!(entry, 'final_transcript')
      sanitize_finalize_payload!(entry['payload']) if entry['payload'].is_a?(Hash)
      sanitize_finalize_entry!(entry['stored_finalize']) if entry['stored_finalize'].is_a?(Hash)
    end

    def sanitize_finalize_payload!(payload)
      payload['summary'] = '' if string_artifact?(payload['summary'])
      PAYLOAD_TRANSCRIPT_KEYS.each { |key| scrub_transcript_value!(payload, key) }
      payload['topics'] = clean_topics(payload['topics']) if payload['topics'].is_a?(Array)
    end

    def scrub_transcript_value!(hash, key)
      val = hash[key]
      return hash[key] = '' if string_artifact?(val)
      return hash[key] = scrub_turn_list(val) if val.is_a?(Array)

      hash[key] = {} if val.is_a?(Hash) && item_artifact?(val)
    end

    def scrub_turn_list(list)
      list.any? { |item| item_artifact?(item) } ? [] : list
    end

    def clean_topics(topics)
      Array(topics).reject { |topic| string_artifact?(topic) }
    end

    def item_artifact?(item)
      return string_artifact?(item) if item.is_a?(String)
      return string_artifact?(item[2].to_s) if item.is_a?(Array)

      item.is_a?(Hash) && (string_artifact?(item['text'] || item[:text]) || string_artifact?(item['raw_text'] || item[:raw_text]))
    end

    def string_artifact?(value)
      value.is_a?(String) && Telephony::CallTranscriptSchema.raw_json_artifact?(value)
    end

    def hash_dig(obj, *keys)
      keys.reduce(obj) { |acc, key| acc.is_a?(Hash) ? acc[key] : nil }
    end

    def effective_direction(container, raw_direction, fallback: 'inbound')
      return 'inbound' if hash_dig(container, 'ai_voice', 'enabled') == true || hash_dig(container, 'aiVoice', 'enabled') == true

      dir = raw_direction.to_s.strip.downcase
      %w[inbound outbound].include?(dir) ? dir : normalize_direction(fallback)
    end

    def normalize_direction(value)
      value.to_s.strip.casecmp?('outbound') ? 'outbound' : 'inbound'
    end
  end
end
