# frozen_string_literal: true

class Telephony::CallTranscriptSchema
  OUTCOMES = %w[booked rescheduled cancelled consultation callback_requested no_answer other].freeze
  SPEAKERS = %w[operator client unknown].freeze
  GUARD_METADATA_KEYS = %w[guard_reason rejected_reason rejected_stats].freeze
  ALLOWED_STRUCTURED_KEYS = %w[summary outcome topics transcript_items items text].freeze
  ALLOWED_DECODE_KEYS = (ALLOWED_STRUCTURED_KEYS + GUARD_METADATA_KEYS + %w[voicecore provider model audio_probe call_quality]).freeze
  BENIGN_FENCE = /\A```(?:json)?[ \t]*\r?\n?(.*?)\r?\n?```\z/im
  RAW_JSON_OBJECT_PATTERN = /\{\s*(?:"|'[^'\r\n]+'\s*:|\}|\z)/
  RAW_JSON_ARRAY_PATTERN = Regexp.new(
    '\\[\\s*(?:[\\{\\["\\]]|(?:true|false|null)\\s*(?:,|\\]|\\z)|' \
    '-?\\d+(?:\\.\\d+)?\\s*,\\s*(?:[\\{\\["]|(?:true|false|null)\\b|-?\\d+(?:\\.\\d+)?\\s*(?:,|\\]|\\z)|\\z)|\\z)'
  ).freeze
  SCHEMA_FIELD_NAMES = %w[
    transcript_items transcriptItems segments dialogue_turns dialogueTurns
    transcript outcome speaker_label speakerLabel start_sec startSec
  ].join('|').freeze
  JSON_SCHEMA_FIELD_PATTERN = /(?:["']|\{\s*)(?:#{SCHEMA_FIELD_NAMES})["']?\s*:/i

  STRICT_JSON_SCHEMA = {
    name: 'call_transcript', strict: true,
    schema: {
      type: 'object', additionalProperties: false, required: %w[summary outcome topics transcript_items],
      properties: {
        summary: { type: 'string' }, outcome: { type: 'string', enum: OUTCOMES },
        topics: { type: 'array', items: { type: 'string' } },
        transcript_items: {
          type: 'array',
          items: {
            type: 'object', additionalProperties: false, required: %w[speaker start_sec text],
            properties: { speaker: { type: 'string', enum: SPEAKERS }, start_sec: { type: 'number' }, text: { type: 'string' } }
          }
        }
      }
    }
  }.freeze

  RESPONSE_FORMAT = { type: 'json_schema', json_schema: STRICT_JSON_SCHEMA }.freeze

  class << self
    def response_format
      RESPONSE_FORMAT.deep_dup
    end

    def raw_json_artifact?(text)
      str = text.to_s.strip
      str.present? && (str.include?('```') || json_pattern_match?(str))
    end

    def artifact_violation(parsed)
      return raw_artifact_error('raw_text') if parsed.is_a?(String) && raw_json_artifact?(parsed)
      return unless parsed.respond_to?(:to_h)

      source = artifact_source_in_hash(parsed.to_h.stringify_keys)
      raw_artifact_error(source) if source
    end

    def invalid_json_payload
      { 'text' => '', 'transcript_items' => [], 'summary' => '', 'outcome' => '', 'topics' => [], 'invalid_json' => true }
    end

    def parse_structured(raw, direction: 'inbound')
      hash, fenced = decode_candidate(raw)
      return unless hash && valid_structured_hash?(hash)

      items = normalize_structured_items(structured_raw_items(hash), direction: direction)
      return if items.nil? || reject_empty_structured?(items, hash, fenced)

      Telephony::CallTranscript.parsed_payload(hash, items)
    end

    def decode(raw, direction: 'inbound')
      return decode_hash_input(raw) if raw.is_a?(Hash)

      str = raw.to_s.strip
      return { 'text' => '' } if str.empty?
      return { 'text' => str } unless raw_json_artifact?(str)

      decode_json_string(str, direction: direction)
    end

    private

    def json_pattern_match?(str)
      str.match?(RAW_JSON_OBJECT_PATTERN) || str.match?(RAW_JSON_ARRAY_PATTERN) || str.match?(JSON_SCHEMA_FIELD_PATTERN)
    end

    def raw_artifact_error(source)
      { 'reason' => 'raw_json_artifact', 'stats' => { 'source' => source } }
    end

    def artifact_source_in_hash(data)
      return 'invalid_json' if data['invalid_json'] == true

      scalar = %w[text summary].find { |key| raw_json_artifact?(data[key]) }
      return scalar if scalar
      return 'topics' if Array(data['topics']).any? { |topic| raw_json_artifact?(topic) }

      'segment_text' if segment_artifact_in_hash?(data)
    end

    def segment_artifact_in_hash?(data)
      raw_items = data.values_at('transcript_items', 'items', 'dialogue_turns').compact.flatten(1)
      raw_items.any? { |item| raw_json_artifact?(extract_raw_item_text(item)) }
    end

    def extract_raw_item_text(item)
      item.is_a?(Array) ? item[2] : (item.to_h.stringify_keys['text'] if item.respond_to?(:to_h))
    end

    def decode_hash_input(raw)
      hash = raw.stringify_keys
      return invalid_json_payload if !valid_decoded_keys?(hash) || artifact_violation(hash)

      hash['transcript_items'] ||= hash['items'] if hash['items'].present?
      hash
    end

    def decode_json_string(str, direction: 'inbound')
      parsed, fenced = decode_candidate(str)
      return invalid_json_payload unless acceptable_decoded_hash?(parsed)

      parsed['transcript_items'] ||= parsed['items'] if parsed['items'].present?
      return invalid_json_payload if fenced && !valid_fenced_payload?(parsed, direction: direction)

      parsed
    end

    def acceptable_decoded_hash?(parsed)
      parsed && valid_decoded_keys?(parsed) && !artifact_violation(parsed)
    end

    def valid_fenced_payload?(parsed, direction:)
      valid_structured_hash?(parsed) &&
        Array(parsed['transcript_items']).filter_map { |i| Telephony::CallTranscript.normalize_item(i, direction: direction) }.any?
    end

    def valid_decoded_keys?(hash)
      hash.empty? || (hash.keys.intersect?(ALLOWED_DECODE_KEYS) && (hash.keys - ALLOWED_DECODE_KEYS).empty?)
    end

    def decode_candidate(raw)
      return [raw.stringify_keys, false] if raw.is_a?(Hash)

      candidate, fenced = extract_json_candidate(raw.to_s.strip)
      return [nil, fenced] if candidate.blank?

      parsed = JSON.parse(candidate)
      [parsed.is_a?(Hash) ? parsed : nil, fenced]
    rescue JSON::ParserError
      [nil, true]
    end

    def extract_json_candidate(str)
      return [BENIGN_FENCE.match(str)&.[](1)&.strip, true] if str.include?('```')

      [str.start_with?('{') ? str : nil, false]
    end

    def structured_raw_items(hash)
      hash.key?('transcript_items') ? hash['transcript_items'] : hash['items']
    end

    def reject_empty_structured?(items, hash, fenced)
      items.empty? && (fenced || hash['outcome'] != 'no_answer')
    end

    def valid_structured_hash?(hash)
      valid_structured_envelope?(hash) && valid_optional_summary?(hash) &&
        valid_optional_topics?(hash) && blank_structured_text?(hash)
    end

    def valid_structured_envelope?(hash)
      hash.present? && (hash.keys - ALLOWED_STRUCTURED_KEYS).empty? &&
        OUTCOMES.include?(hash['outcome'].to_s) && (hash.key?('transcript_items') || hash.key?('items'))
    end

    def valid_optional_summary?(hash)
      summary = hash['summary']
      (summary.nil? || summary.is_a?(String)) && !raw_json_artifact?(summary)
    end

    def valid_optional_topics?(hash)
      !hash.key?('topics') || (hash['topics'].is_a?(Array) && hash['topics'].all? { |t| t.is_a?(String) && !raw_json_artifact?(t) })
    end

    def blank_structured_text?(hash)
      !hash.key?('text') || hash['text'].to_s.strip.empty?
    end

    def normalize_structured_items(raw_items, direction:)
      return unless raw_items.is_a?(Array) && raw_items.all? { |item| valid_structured_raw_item?(item) }

      normalized = raw_items.filter_map { |item| Telephony::CallTranscript.normalize_item(item, direction: direction) }
      normalized if normalized.size == raw_items.size
    end

    def valid_structured_raw_item?(raw_item)
      raw_item.is_a?(Array) ? valid_array_raw_item?(raw_item) : (raw_item.is_a?(Hash) && valid_hash_raw_item?(raw_item.stringify_keys))
    end

    def valid_array_raw_item?(arr)
      sec = arr[0].is_a?(Array) ? arr[0].first : arr[0]
      arr.size >= 3 && sec.is_a?(Numeric) && sec >= 0 &&
        Telephony::CallTranscript.recognized_speaker?(arr[1]) && clean_utterance_string?(arr[2])
    end

    def valid_hash_raw_item?(item)
      Telephony::CallTranscript.recognized_speaker?(item['speaker']) &&
        valid_structured_timestamp?(item) && clean_utterance_string?(item['text'])
    end

    def clean_utterance_string?(value)
      value.is_a?(String) && value.strip.present? && !raw_json_artifact?(value)
    end

    def valid_structured_timestamp?(item)
      sec = item['start_sec']
      sec.nil? ? item['timestamp'].to_s.match?(/\A\d{1,2}:\d{2}(?::\d{2})?\z/) : (sec.is_a?(Numeric) && sec.finite? && sec >= 0)
    end
  end
end
