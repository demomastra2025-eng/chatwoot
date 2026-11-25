class Messages::HistoryMediaProjection
  PUBLIC_FIELDS = {
    'history_attachment' => %w[unavailable deferred kind file_name mimetype fetch_state],
    'telegram_unavailable_attachments' => %w[kind filename content_type fetch_state]
  }.freeze

  def self.call(value, fallback_direction = 'inbound', content = nil)
    attributes = value.is_a?(String) ? JSON.parse(value) : value
    return attributes unless attributes.is_a?(Hash)

    projected = attributes.deep_dup.each_with_object({}) do |(key, entry), result|
      fields = PUBLIC_FIELDS[key.to_s]
      result[key] = fields ? project_entry(entry, fields) : entry
    end
    sanitize_transcript_data!(projected, fallback_direction: fallback_direction, content: content)
  rescue JSON::ParserError
    {}
  end

  def self.sanitize_transcript_data!(projected, fallback_direction:, content:)
    if projected['data'].is_a?(Hash)
      projected['data'] = Telephony::CallTranscript.sanitize_message_data(
        projected['data'], fallback_direction: fallback_direction, content: content
      )
    elsif projected[:data].is_a?(Hash)
      stringified = projected[:data].deep_stringify_keys
      if Telephony::CallTranscriptSanitizer.relevant_message_data?(stringified)
        projected[:data] = Telephony::CallTranscript.sanitize_message_data(
          stringified, fallback_direction: fallback_direction, content: content
        )
      end
    end
    projected
  end

  def self.project_entry(entry, fields)
    case entry
    when Hash
      entry.select { |field, value| fields.include?(field.to_s) && scalar?(value) }
    when Array
      entry.grep(Hash).map { |item| project_entry(item, fields) }
    end
  end

  def self.scalar?(value)
    !value.is_a?(Hash) && !value.is_a?(Array)
  end
  private_class_method :sanitize_transcript_data!, :project_entry, :scalar?
end
