# frozen_string_literal: true

class Telephony::CallTranscriptLegacy
  TURN_KEYS = %w[transcriptItems transcript_items items segments dialogueTurns dialogue_turns].freeze
  TIMESTAMP_PATTERN = /\A\d{1,2}:\d{2}(?::\d{2})?\z/

  class << self
    def recover(raw, direction: 'inbound')
      candidate = extract_candidate(raw.to_s.strip)
      return if candidate.blank?

      raw_turns, summary, topics = extract_container(JSON.parse(candidate))
      turns = normalize_turns(raw_turns, direction: direction)
      return unless turns

      { 'text' => Telephony::CallTranscript.format(turns, direction: direction),
        'transcript_items' => turns, 'summary' => summary, 'topics' => topics }
    rescue JSON::ParserError
      nil
    end

    private

    def extract_candidate(str)
      return Telephony::CallTranscriptSchema::BENIGN_FENCE.match(str)&.[](1)&.strip if str.include?('```')

      str if str.start_with?('{', '[')
    end

    def extract_container(parsed)
      return [parsed, '', []] if parsed.is_a?(Array)
      return [nil, '', []] unless parsed.is_a?(Hash)

      key = TURN_KEYS.find { |k| parsed[k].is_a?(Array) }
      topics = Array(parsed['topics']).first(5).filter_map { |t| t.to_s.strip if clean_text?(t) }
      [key ? parsed[key] : nil, Telephony::CallTranscript.sanitize_field(parsed['summary']), topics]
    end

    def normalize_turns(raw_turns, direction:)
      return unless raw_turns.is_a?(Array) && raw_turns.any?

      turns = raw_turns.filter_map { |item| normalize_item(item, direction: direction) }
      turns if turns.size == raw_turns.size
    end

    def normalize_item(raw_item, direction:)
      return normalize_array_item(raw_item, direction: direction) if raw_item.is_a?(Array)
      return unless raw_item.is_a?(Hash)

      normalize_hash_item(raw_item.stringify_keys, direction: direction)
    end

    def normalize_array_item(arr, direction:)
      sec = arr[0].is_a?(Array) ? arr[0].first : arr[0]
      return unless arr.size >= 3 && non_negative_number?(sec) && valid_speaker?(arr[1]) && clean_text?(arr[2])

      Telephony::CallTranscript.normalize_item({ 'start_sec' => sec, 'speaker' => arr[1], 'text' => arr[2] }, direction: direction)
    end

    def normalize_hash_item(item, direction:)
      raw_sec = item.values_at('start_sec', 'startSec', 'start').find { |val| !val.nil? }
      return unless valid_speaker?(item['speaker']) && clean_text?(item['text']) && valid_timing?(raw_sec, item['timestamp'])

      Telephony::CallTranscript.normalize_item(item.merge('start_sec' => raw_sec), direction: direction)
    end

    def valid_timing?(raw_sec, timestamp)
      (raw_sec.nil? || non_negative_number?(raw_sec)) && (timestamp.blank? || timestamp.to_s.strip.match?(TIMESTAMP_PATTERN))
    end

    def non_negative_number?(value)
      value.is_a?(Numeric) && value.finite? && value >= 0
    end

    def valid_speaker?(value)
      Telephony::CallTranscript.recognized_speaker?(value) || value.to_s.strip.casecmp?('ai')
    end

    def clean_text?(value)
      value.is_a?(String) && value.strip.present? && !Telephony::CallTranscriptSchema.raw_json_artifact?(value)
    end
  end
end
