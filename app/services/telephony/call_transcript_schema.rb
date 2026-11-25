# frozen_string_literal: true

class Telephony::CallTranscriptSchema
  OUTCOMES = %w[booked rescheduled cancelled consultation callback_requested no_answer other].freeze
  SPEAKERS = %w[operator client unknown].freeze
  GUARD_METADATA_KEYS = %w[guard_reason rejected_reason rejected_stats].freeze
  ALLOWED_STRUCTURED_KEYS = %w[summary outcome topics transcript_items items text].freeze
  ALLOWED_DECODE_KEYS = (ALLOWED_STRUCTURED_KEYS + GUARD_METADATA_KEYS + %w[voicecore provider model audio_probe call_quality]).freeze
  BENIGN_FENCE = /\A```(?:json)?[ \t]*\r?\n?(.*?)\r?\n?```\z/im
  RAW_JSON_OBJECT_PATTERN = /\{\s*(?:"|'[^'\r\n]+'\s*:|\}|\z)/
  JSON_NUMBER_SRC = '-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?'
  SINGLE_JSON_NUM_SRC = '(?:-?\d+\.\d+(?:[eE][+-]?\d+)?|-?\d+(?:\.\d+)?[eE][+-]?\d+|-\d+)'
  RAW_JSON_ARRAY_PATTERN = Regexp.new([
    '\[\s*(?:[\{\["\]]|(?:true|false|null)\s*(?:,|\]|\z)|',
    "#{JSON_NUMBER_SRC}\\s*,\\s*(?:[\\{\\\"]|(?:true|false|null)\\b|",
    "#{JSON_NUMBER_SRC}\\s*(?:,|\\]|\\z)|\\z)|#{SINGLE_JSON_NUM_SRC}\\s*(?:\\]|\\z)|\\z)"
  ].join).freeze
  SCHEMA_FIELD_NAMES = %w[transcript_items transcriptItems segments dialogue_turns dialogueTurns
                          transcript outcome speaker_label speakerLabel start_sec startSec].join('|').freeze
  JSON_SCHEMA_FIELD_PATTERN = /(?:["']|\{\s*)(?:#{SCHEMA_FIELD_NAMES})["']?\s*:/i
  JSON_ESCAPE_MAP = { '"' => '"', '\\' => '\\', '/' => '/', 'b' => "\b", 'f' => "\f", 'n' => "\n", 'r' => "\r", 't' => "\t" }.freeze
  JSON_ESCAPE_PATTERN = %r{\\(?:u([0-9a-fA-F]{4})|(["\\/bfnrt]))}

  ITEM_PROPS = { speaker: { type: 'string', enum: SPEAKERS }, start_sec: { type: 'number' }, text: { type: 'string' } }.freeze
  ITEM_SCHEMA = { type: 'object', additionalProperties: false, required: %w[speaker start_sec text], properties: ITEM_PROPS }.freeze
  SCHEMA_PROPS = { summary: { type: 'string' }, outcome: { type: 'string', enum: OUTCOMES },
                   topics: { type: 'array', items: { type: 'string' } }, transcript_items: { type: 'array', items: ITEM_SCHEMA } }.freeze
  STRICT_JSON_SCHEMA = {
    name: 'call_transcript', strict: true,
    schema: { type: 'object', additionalProperties: false, required: %w[summary outcome topics transcript_items], properties: SCHEMA_PROPS }
  }.freeze
  RESPONSE_FORMAT = { type: 'json_schema', json_schema: STRICT_JSON_SCHEMA }.freeze

  class << self
    def recover_legacy(raw, direction: 'inbound')
      Telephony::CallTranscriptLegacy.recover(raw, direction: direction)
    end

    def response_format
      RESPONSE_FORMAT.deep_dup
    end

    def raw_json_artifact?(text)
      str = text.to_s.strip
      return false if str.empty?
      return true if direct_json_artifact?(str)

      str.include?('\\') && direct_json_artifact?(unescape_json_layer(str).strip)
    end

    def artifact_violation(parsed)
      return { 'reason' => 'raw_json_artifact', 'stats' => { 'source' => 'raw_text' } } if parsed.is_a?(String) && raw_json_artifact?(parsed)
      return unless parsed.respond_to?(:to_h)

      source = artifact_source_in_hash(parsed.to_h.stringify_keys)
      { 'reason' => 'raw_json_artifact', 'stats' => { 'source' => source } } if source
    end

    def invalid_json_payload
      { 'text' => '', 'transcript_items' => [], 'summary' => '', 'outcome' => '', 'topics' => [], 'invalid_json' => true }
    end

    def parse_structured(raw, direction: 'inbound')
      hash, fenced = decode_candidate(raw)
      return unless hash && valid_structured_hash?(hash)

      items = normalize_structured_items(hash.fetch('transcript_items', hash['items']), direction: direction)
      return if reject_structured_items?(items, hash, fenced)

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

    def direct_json_artifact?(str)
      str.include?('```') || str.match?(RAW_JSON_OBJECT_PATTERN) || str.match?(RAW_JSON_ARRAY_PATTERN) || str.match?(JSON_SCHEMA_FIELD_PATTERN)
    end

    def unescape_json_layer(str)
      str.gsub(JSON_ESCAPE_PATTERN) do
        Regexp.last_match(1) ? decode_unicode_escape(Regexp.last_match(1)) : JSON_ESCAPE_MAP.fetch(Regexp.last_match(2))
      end
    end

    def decode_unicode_escape(hex)
      code = hex.to_i(16)
      code.between?(0xD800, 0xDFFF) ? '?' : [code].pack('U')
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
      raw_items.any? { |item| raw_json_artifact?(extract_raw_item_text(item)) || invalid_decoded_item_timing?(item) }
    end

    def invalid_decoded_item_timing?(item)
      return Telephony::CallTranscriptLegacy.extract_seconds_value(item[0]).nil? if item.is_a?(Array)

      item.respond_to?(:to_h) && !Telephony::CallTranscriptLegacy.valid_item_timing?(item.to_h.stringify_keys)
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

    def reject_structured_items?(items, hash, fenced)
      items.nil? || (items.empty? && (fenced || hash['outcome'] != 'no_answer'))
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

    def valid_structured_hash?(hash)
      valid_structured_envelope?(hash) && valid_optional_summary?(hash) &&
        valid_optional_topics?(hash) && (!hash.key?('text') || hash['text'].to_s.strip.empty?)
    end

    def valid_structured_envelope?(hash)
      hash.present? && (hash.keys - ALLOWED_STRUCTURED_KEYS).empty? &&
        OUTCOMES.include?(hash['outcome'].to_s) && (hash.key?('transcript_items') || hash.key?('items'))
    end

    def valid_optional_summary?(hash)
      (hash['summary'].nil? || hash['summary'].is_a?(String)) && !raw_json_artifact?(hash['summary'])
    end

    def valid_optional_topics?(hash)
      !hash.key?('topics') || (hash['topics'].is_a?(Array) && hash['topics'].all? { |t| t.is_a?(String) && !raw_json_artifact?(t) })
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
      Telephony::CallTranscriptLegacy.valid_item_timing?(item) &&
        (!item['start_sec'].nil? || item['timestamp'].to_s.strip.match?(Telephony::CallTranscriptLegacy::TIMESTAMP_PATTERN))
    end
  end
end
