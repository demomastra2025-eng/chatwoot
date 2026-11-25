# frozen_string_literal: true

class Telephony::CallTranscript
  LINE = /\A(?:\[(?<time>\d{2}:\d{2})\]\s*)?(?<role>Сотрудник|Оператор|Клиент|Говорящий|Operator|Agent|Client|Customer|Patient):\s*(?<text>.+)\z/i
  LABELS = { 'operator' => 'Сотрудник', 'client' => 'Клиент', 'unknown' => 'Говорящий', 'ai' => 'AI-агент' }.freeze
  OPERATOR_ROLES = %w[user_audio operator agent employee].freeze
  CLIENT_ROLES = %w[peer_audio customer client patient contact].freeze
  CLIENT_SPEAKER_PATTERN = /\A(?:cl|client|customer|patient|contact|user|клиент|пациент)\z/i
  OPERATOR_SPEAKER_PATTERN = /\A(?:op|operator|agent|employee|staff|receptionist|assistant|сотрудник|оператор)\z/i
  CALLER_SPEAKER_PATTERN = /\A(?:caller|звонящий|инициатор)\z/i
  CALLEE_SPEAKER_PATTERN = /\A(?:callee|получатель|вызываемый)\z/i
  RECOGNIZED_SPEAKER_PATTERN = Regexp.union(
    /\A(?:unknown|говорящий)\z/i,
    CLIENT_SPEAKER_PATTERN,
    OPERATOR_SPEAKER_PATTERN,
    CALLER_SPEAKER_PATTERN,
    CALLEE_SPEAKER_PATTERN
  ).freeze

  class << self
    delegate :response_format, :parse_structured, :recover_legacy, to: :'Telephony::CallTranscriptSchema'
    delegate :sanitize_summary, :sanitize_call_metadata, :sanitize_transcription_hash,
             :sanitize_message_data, :sanitize_conversation_attributes, :audio_attachment_fields,
             :sanitize_ai_voice_turn, :sanitize_ai_voice_turn_text, :raw_segments_artifact?,
             to: :'Telephony::CallTranscriptSanitizer'
  end

  def self.probe(path)
    return {} unless File.file?(path.to_s)

    stdout, _stderr, status = Telephony::SafeMediaSubprocess.run(
      'ffprobe', '-v', 'warning', '-select_streams', 'a:0',
      '-show_entries', 'stream=channels,channel_layout,duration:format=duration', '-of', 'json', '--', path.to_s
    )
    status&.success? ? extract_probe_fields(JSON.parse(stdout.to_s)) : {}
  rescue JSON::ParserError
    {}
  end

  def self.extract_probe_fields(result)
    stream = result.fetch('streams', []).first || {}
    duration = [result.dig('format', 'duration')&.to_f, stream['duration']&.to_f].compact.select(&:positive?).max
    { 'channels' => stream['channels']&.to_i, 'channel_layout' => stream['channel_layout'],
      'duration_seconds' => duration }.compact
  end

  def self.analyze_audio(path, duration_seconds: nil)
    Telephony::AudioActivityAnalyzer.analyze(path, duration_seconds: duration_seconds)
  end

  def self.channel_activity(path, duration_seconds:)
    analyze_audio(path, duration_seconds: duration_seconds).fetch('channel_activity', {})
  end

  def self.physical_violation(parsed, **)
    Telephony::CallTranscriptValidator.physical_violation(parsed, **)
  end

  def self.from_segments(segments, channel_activity: {}, roles: %w[operator client])
    return [] if raw_segments_artifact?(segments)

    Array(segments).filter_map do |seg|
      data = seg.to_h.stringify_keys
      start_sec = data['start'].to_f
      end_sec = [data['end'].to_f, start_sec + 0.1].max
      speaker = segment_speaker(start_sec, end_sec, channel_activity, roles)
      normalize_item('speaker' => speaker, 'start_sec' => start_sec.floor, 'text' => data['text'])
    end
  end

  def self.segment_speaker(start_sec, end_sec, activity, roles)
    c0 = Array(activity['0'])
    c1 = Array(activity['1'])
    return roles.first if c0.empty? && c1.empty?

    o0 = c0.sum { |s, e| [[end_sec, e.to_f].min - [start_sec, s.to_f].max, 0.0].max }
    o1 = c1.sum { |s, e| [[end_sec, e.to_f].min - [start_sec, s.to_f].max, 0.0].max }
    o1 > o0 ? roles.last : roles.first
  end

  def self.parse(raw = nil, direction: 'inbound', **extra_hash)
    raw = extra_hash if raw.nil? && extra_hash.any?
    data = Telephony::CallTranscriptSchema.decode(raw, direction: direction)
    return Telephony::CallTranscriptSchema.invalid_json_payload if data['invalid_json']

    items = Array(data['transcript_items']).filter_map { |item| normalize_item(item, direction: direction) }
    items = parse_lines(data['text'].to_s) if items.empty?
    payload = merge_guard_metadata(parsed_payload(data, items), data)
    Telephony::CallTranscriptSchema.artifact_violation(payload) ? Telephony::CallTranscriptSchema.invalid_json_payload : payload
  end

  def self.parsed_payload(data, items)
    text = sanitize_field(data['text'])
    { 'text' => items.any? ? format(items) : text, 'transcript_items' => items,
      'summary' => sanitize_field(data['summary']), 'outcome' => data['outcome'].to_s.strip,
      'topics' => Array(data['topics']).first(5).map(&:to_s).reject { |t| t.blank? || Telephony::CallTranscriptSchema.raw_json_artifact?(t) } }
  end

  def self.sanitize_field(value)
    str = value.to_s.strip
    Telephony::CallTranscriptSchema.raw_json_artifact?(str) ? '' : str
  end

  def self.merge_guard_metadata(payload, data)
    data.is_a?(Hash) ? payload.merge(data.slice(*Telephony::CallTranscriptSchema::GUARD_METADATA_KEYS).compact) : payload
  end

  def self.parse_lines(text)
    lines = text.to_s.lines.reject(&:blank?)
    items = lines.filter_map { |line| parse_line(line) }
    items.size == lines.size ? items : []
  end

  def self.parse_line(line)
    match = LINE.match(line.strip)
    return if !match || Telephony::CallTranscriptSchema.raw_json_artifact?(match[:text])

    speaker = line_speaker(match[:role])
    timestamp = match[:time]
    { 'speaker' => speaker, 'speaker_label' => LABELS.fetch(speaker), 'timestamp' => timestamp,
      'start_sec' => timestamp_to_seconds(timestamp), 'text' => match[:text].strip }.compact
  end

  def self.line_speaker(role)
    return 'unknown' if role.casecmp?('Говорящий')

    role.match?(/Клиент|Client|Customer|Patient/i) ? 'client' : 'operator'
  end

  def self.normalize_item(raw = nil, direction: 'inbound', **extra_hash)
    raw = extra_hash if raw.nil? && extra_hash.any?
    return normalize_array_item(raw, direction: direction) if raw.is_a?(Array)
    return unless raw.respond_to?(:to_h)

    build_normalized_item(raw.to_h.stringify_keys, direction: direction)
  end

  def self.build_normalized_item(item, direction:)
    text = sanitize_field(item['text'])
    return if text.blank?

    speaker = speaker_for(item['speaker'], direction: direction)
    seconds = seconds_for(item)
    timestamp = valid_timestamp(item['timestamp']) || timestamp_for(seconds)
    end_sec = numeric_seconds(item['end_sec'].nil? ? item['endSec'] : item['end_sec'])
    { 'speaker' => speaker, 'speaker_label' => LABELS.fetch(speaker), 'timestamp' => timestamp,
      'start_sec' => seconds, 'end_sec' => end_sec, 'channel' => item['channel'], 'text' => text }.compact
  end

  def self.normalize_array_item(raw, direction: 'inbound')
    sec = numeric_seconds(raw[0].is_a?(Array) ? raw[0].first : raw[0])
    return unless raw.size >= 3 && !sec.nil?

    normalize_item({ 'start_sec' => sec, 'speaker' => raw[1], 'text' => raw[2] }, direction: direction)
  end

  def self.speaker_for(value, direction: 'inbound')
    token = value.to_s.strip
    return 'ai' if token.casecmp?('ai')
    return 'unknown' if token.casecmp?('unknown') || token.casecmp?('говорящий')

    directional = directional_role(token, direction: direction)
    return directional if directional

    token.match?(/\Acl\z|client|customer|patient|contact|user|клиент|пациент/i) ? 'client' : 'operator'
  end

  def self.directional_role(token, direction: 'inbound')
    outbound = direction.to_s == 'outbound'
    return (outbound ? 'operator' : 'client') if token.match?(CALLER_SPEAKER_PATTERN)
    return (outbound ? 'client' : 'operator') if token.match?(CALLEE_SPEAKER_PATTERN)

    nil
  end

  def self.channel_role_for(role, direction: 'inbound')
    normalized = role.to_s.strip.downcase
    return 'operator' if OPERATOR_ROLES.include?(normalized)
    return 'client' if CLIENT_ROLES.include?(normalized)

    directional_role(normalized, direction: direction)
  end

  def self.recognized_speaker?(value)
    value.to_s.strip.match?(RECOGNIZED_SPEAKER_PATTERN)
  end

  def self.seconds_for(item)
    raw_sec = item.values_at('start_sec', 'startSec', 'start').find { |val| !val.nil? }
    return numeric_seconds(raw_sec.is_a?(Array) ? raw_sec.first : raw_sec) unless raw_sec.nil?

    timestamp_to_seconds(item['timestamp'])
  end

  def self.valid_timestamp(timestamp)
    timestamp.strip if timestamp.is_a?(String) && timestamp.strip.match?(Telephony::CallTranscriptLegacy::TIMESTAMP_PATTERN)
  end

  def self.timestamp_to_seconds(timestamp)
    clean = valid_timestamp(timestamp)
    clean&.split(':')&.map(&:to_i)&.reduce(0) { |total, part| (total * 60) + part }
  end

  def self.numeric_seconds(value)
    return value if value.is_a?(Numeric) && value.finite? && value >= 0

    (value.include?('.') ? value.to_f : value.to_i) if value.is_a?(String) && value.strip.match?(/\A\d+(?:\.\d+)?\z/)
  end

  def self.timestamp_for(seconds)
    return if seconds.nil?

    seconds = seconds.to_i
    Kernel.format('%<minutes>02d:%<seconds>02d', minutes: seconds / 60, seconds: seconds % 60)
  end

  def self.format(items, direction: 'inbound')
    items.filter_map { |item| normalize_item(item, direction: direction) }.map do |item|
      prefix = item['timestamp'].present? ? "[#{item['timestamp']}] " : ''
      "#{prefix}#{item['speaker_label']}: #{item['text']}"
    end.join("\n")
  end
end
