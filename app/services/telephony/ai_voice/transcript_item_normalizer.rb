# frozen_string_literal: true

class Telephony::AiVoice::TranscriptItemNormalizer
  CAPTAIN_PAYLOAD_KEYS = %w[
    response
    reasoning
    reasoning_summary
    artifact_ids
    handoff_message
    handoff_reason
    handoff_status_reason
  ].freeze
  PRESENTATION_INTERNAL_KEYS = %w[
    raw_text
    structured_response
    reasoning
    artifact_ids
    handoff_message
    handoff_reason
    handoff_status_reason
    normalized_from
  ].freeze
  HANDOFF_LITERAL = 'conversation_handoff'
  DEFAULT_HANDOFF_MESSAGE = 'Сейчас соединю вас со специалистом.'
  DEFAULT_EMPTY_RESPONSE = 'Понял.'

  def self.call(item)
    new(item).call
  end

  def self.presentation_item(item)
    new(item).presentation_item
  end

  def self.project_item(item)
    item.is_a?(Hash) ? presentation_item(item) : item
  end

  def self.sanitize_ai_voice_turn(content:, data:)
    cleaned = data.is_a?(Hash) ? data.deep_dup.deep_stringify_keys : {}
    has_items = cleaned['items'].is_a?(Array)
    items = has_items ? cleaned['items'].map { |i| project_item(i) } : []
    text = resolve_turn_display_text(content, cleaned['speaker'], items)
    return mark_corrupted_turn(cleaned, has_items) if turn_corrupted?(text, items, has_items, cleaned)

    cleaned['items'] = items if has_items
    { content: text, data: cleaned }
  end

  def self.sanitize_ai_voice_turn_text(content, content_attributes)
    attrs = content_attributes.is_a?(String) ? JSON.parse(content_attributes) : content_attributes
    data = attrs.is_a?(Hash) ? (attrs['data'] || attrs[:data]) : {}
    sanitize_ai_voice_turn(content: content, data: data)[:content]
  rescue JSON::ParserError
    Telephony::CallTranscriptSchema.raw_json_artifact?(content.to_s) ? '' : content.to_s
  end

  def self.resolve_turn_display_text(content, speaker, items)
    str = content.to_s
    return str unless speaker.to_s == 'ai' && Telephony::CallTranscriptSchema.raw_json_artifact?(str)

    joined = items.grep(Hash).filter_map { |i| i['text'].to_s.strip.presence }.join(' ')
    return joined if joined.present? && !Telephony::CallTranscriptSchema.raw_json_artifact?(joined)

    presentation_item('speaker' => 'ai', 'text' => str)['text'].to_s
  end

  def self.turn_corrupted?(text, items, has_items, cleaned)
    (has_items && items.any? { |i| Telephony::CallTranscriptSanitizer.item_artifact?(i) }) ||
      Telephony::CallTranscriptSchema.raw_json_artifact?(text) ||
      (cleaned['transcript_corrupted'] == true && text.strip.empty?)
  end

  def self.mark_corrupted_turn(cleaned, has_items)
    cleaned['items'] = [] if has_items
    cleaned['transcript_corrupted'] = true
    { content: '', data: cleaned }
  end
  private_class_method :resolve_turn_display_text, :turn_corrupted?, :mark_corrupted_turn

  def initialize(item)
    @item = (item || {}).deep_stringify_keys
  end

  def call
    normalized = normalized_item
    return normalized unless normalized['speaker'].to_s == 'ai'
    return normalized if normalized['text'].blank?

    payload = parsed_captain_payload(normalized['text'])
    return normalized if payload.blank?

    response = visible_response(payload)
    return normalized if response.blank? && !captain_payload?(payload)

    apply_captain_payload(normalized, payload, response)
  end

  def presentation_item
    call.except(*PRESENTATION_INTERNAL_KEYS).compact
  end

  private

  def normalized_item
    normalized = @item.deep_dup
    normalized['text'] = normalized['text'].to_s.strip
    normalized
  end

  def apply_captain_payload(normalized, payload, response)
    normalized.merge(captain_payload_attributes(normalized['text'], payload, response)).compact
  end

  def captain_payload_attributes(raw_text, payload, response)
    {
      'raw_text' => raw_text,
      'text' => response.presence || DEFAULT_EMPTY_RESPONSE,
      'reasoning' => normalized_text(payload['reasoning'] || payload['reasoning_summary']),
      'artifact_ids' => normalized_artifact_ids(payload['artifact_ids']),
      'handoff_message' => normalized_text(payload['handoff_message']),
      'handoff_reason' => normalized_text(payload['handoff_reason']),
      'handoff_status_reason' => normalized_text(payload['handoff_status_reason']),
      'structured_response' => structured_response(payload),
      'normalized_from' => 'captain_json_response'
    }
  end

  def parsed_captain_payload(text)
    document = Llm::JsonDocumentExtractor.call(text)
    return if document.blank?

    payload = JSON.parse(document)
    return unless payload.is_a?(Hash)

    payload.deep_stringify_keys
  rescue JSON::ParserError
    nil
  end

  def captain_payload?(payload)
    CAPTAIN_PAYLOAD_KEYS.any? { |key| payload.key?(key) }
  end

  def visible_response(payload)
    response = normalized_text(payload['response'] || payload['message'] || payload['content'] || payload['answer'])
    return normalized_text(payload['handoff_message']).presence || DEFAULT_HANDOFF_MESSAGE if response == HANDOFF_LITERAL

    response
  end

  def normalized_text(value)
    text = value.to_s.strip
    text.presence
  end

  def normalized_artifact_ids(value)
    Array.wrap(value).filter_map { |item| normalized_text(item) }.presence
  end

  def structured_response(payload)
    payload.slice(*CAPTAIN_PAYLOAD_KEYS).compact
  end
end
