# frozen_string_literal: true

class Telephony::CallTranscriptLegacy
  TURN_KEYS = %w[transcriptItems transcript_items items segments dialogueTurns dialogue_turns].freeze
  TIMING_KEYS = %w[start_sec startSec start].freeze
  END_TIMING_KEYS = %w[end_sec endSec].freeze
  TIMESTAMP_PATTERN = /\A\d{1,2}:\d{2}(?::\d{2})?\z/

  class << self
    def recover(raw, direction: 'inbound')
      parsed = parse_candidate(raw)
      return unless parsed

      raw_turns, summary, topics, outcome = extract_container(parsed)
      turns = normalize_turns(raw_turns, direction: direction)
      return unless turns

      { 'text' => Telephony::CallTranscript.format(turns, direction: direction),
        'transcript_items' => turns, 'summary' => summary, 'topics' => topics, 'outcome' => outcome }.compact
    end

    def recover_or_parse(raw, direction: 'inbound')
      recover(raw, direction: direction) ||
        Telephony::CallTranscript.parse_structured(raw, direction: direction) ||
        recover_non_container_envelope(raw, direction: direction)
    end

    def turn_container?(raw)
      parsed = parse_candidate(raw)
      parsed.is_a?(Array) || (parsed.is_a?(Hash) && parsed.keys.intersect?(TURN_KEYS))
    end

    def valid_item_timing?(item)
      (TIMING_KEYS + END_TIMING_KEYS).all? { |k| item[k].nil? || !extract_seconds_value(item[k]).nil? } &&
        valid_timestamp_field?(item['timestamp'])
    end

    def valid_timestamp_field?(timestamp)
      timestamp.nil? || (timestamp.is_a?(String) && (timestamp.strip.empty? || timestamp.strip.match?(TIMESTAMP_PATTERN)))
    end

    def extract_seconds_value(value)
      candidate = value.is_a?(Array) ? value.first : value
      candidate if candidate.is_a?(Numeric) && candidate.finite? && candidate >= 0
    end

    private

    def recover_non_container_envelope(raw, direction:)
      return if turn_container?(raw)

      parsed = Telephony::CallTranscript.parse(raw, direction: direction)
      parsed unless parsed['invalid_json'] || (parsed['text'].blank? && parsed['transcript_items'].empty?)
    end

    def parse_candidate(raw)
      candidate = extract_candidate(raw.to_s.strip)
      return if candidate.blank?

      JSON.parse(candidate)
    rescue JSON::ParserError
      nil
    end

    def extract_candidate(str)
      return Telephony::CallTranscriptSchema::BENIGN_FENCE.match(str)&.[](1)&.strip if str.include?('```')

      str if str.start_with?('{', '[')
    end

    def extract_container(parsed)
      return [parsed, '', [], nil] if parsed.is_a?(Array)
      return [nil, '', [], nil] unless parsed.is_a?(Hash)

      key = TURN_KEYS.find { |k| parsed[k].is_a?(Array) }
      topics = Array(parsed['topics']).first(5).filter_map { |t| t.to_s.strip if clean_text?(t) }
      outcome = parsed['outcome'].to_s.presence_in(Telephony::CallTranscriptSchema::OUTCOMES)
      [key ? parsed[key] : nil, Telephony::CallTranscript.sanitize_field(parsed['summary']), topics, outcome]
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
      sec = extract_seconds_value(arr[0])
      return unless arr.size >= 3 && !sec.nil? && valid_speaker?(arr[1]) && clean_text?(arr[2])

      Telephony::CallTranscript.normalize_item({ 'start_sec' => sec, 'speaker' => arr[1], 'text' => arr[2] }, direction: direction)
    end

    def normalize_hash_item(item, direction:)
      return unless valid_speaker?(item['speaker']) && clean_text?(item['text']) && valid_item_timing?(item)

      Telephony::CallTranscript.normalize_item(canonicalize_timing_fields(item), direction: direction)
    end

    def canonicalize_timing_fields(item)
      raw_sec = first_present_timing(item, TIMING_KEYS)
      end_raw = first_present_timing(item, END_TIMING_KEYS)
      merged = item.except('startSec', 'start', 'endSec')
      merged['start_sec'] = raw_sec unless raw_sec.nil?
      merged['end_sec'] = end_raw unless end_raw.nil?
      merged
    end

    def first_present_timing(item, keys)
      val = item.values_at(*keys).find { |v| !v.nil? }
      extract_seconds_value(val) unless val.nil?
    end

    def valid_speaker?(value)
      Telephony::CallTranscript.recognized_speaker?(value) || value.to_s.strip.casecmp?('ai')
    end

    def clean_text?(value)
      value.is_a?(String) && value.strip.present? && !Telephony::CallTranscriptSchema.raw_json_artifact?(value)
    end
  end
end
