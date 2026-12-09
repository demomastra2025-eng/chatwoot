class Calls::JournalEntrySerializer
  UNANSWERED_STATUSES = %w[missed no_answer no-answer busy cancelled canceled rejected declined failed].freeze
  RINGING_STATUSES = %w[created queued initiated ringing connecting].freeze
  IN_PROGRESS_STATUSES = %w[in_progress in-progress answered].freeze

  def initialize(message:, communication_threads_enabled:)
    @message = message
    @communication_threads_enabled = communication_threads_enabled
  end

  def perform
    data = call_data
    direction = normalize_direction(data)
    status = normalize_status(data['status'])

    core_payload(direction, status, data)
      .merge(contact: contact_payload(direction, data))
      .merge(metadata_payload(data))
  end

  private

  attr_reader :message, :communication_threads_enabled

  def conversation
    @conversation ||= message.conversation
  end

  def inbox
    @inbox ||= message.inbox || conversation&.inbox
  end

  def core_payload(direction, status, data)
    {
      id: message.id,
      message_id: message.id,
      conversation_id: conversation&.display_id,
      conversation_db_id: conversation&.id,
      communication_thread_id: thread_display_id,
      inbox_id: inbox&.id,
      inbox_name: inbox&.name,
      channel_type: inbox&.channel_type,
      direction: direction,
      status: status,
      missed: missed_call?(direction, status),
      duration_seconds: extract_duration_seconds(data)
    }
  end

  def contact_payload(direction, data)
    contact = conversation&.contact
    fallback = fallback_phone(direction, data)
    {
      id: contact&.id,
      name: contact&.name.presence || contact&.phone_number.presence || fallback,
      phone_number: contact&.phone_number.presence || fallback,
      thumbnail: contact&.avatar_url.to_s
    }
  end

  def metadata_payload(data)
    timestamp = message.created_at.to_i
    {
      from_number: data['from_number'].presence,
      to_number: data['to_number'].presence,
      provider: data['provider'].presence,
      called_at: timestamp,
      created_at: timestamp,
      has_recording: data['recording_url'].present? || data['recording_ref'].present?,
      transcript_summary: data['transcript_summary'].presence
    }
  end

  def thread_display_id
    return unless communication_threads_enabled

    conversation&.communication_thread&.display_id
  end

  def call_data
    attrs = message.content_attributes
    attrs = JSON.parse(attrs) if attrs.is_a?(String)
    raw = attrs.is_a?(Hash) ? (attrs['data'] || attrs[:data]) : nil
    raw.is_a?(Hash) ? raw.deep_stringify_keys : {}
  rescue JSON::ParserError
    {}
  end

  def normalize_direction(data)
    raw = data['call_direction'].to_s.strip.downcase
    return raw if %w[inbound outbound].include?(raw)

    message.incoming? ? 'inbound' : 'outbound'
  end

  def normalize_status(raw_status)
    status = raw_status.to_s.strip.downcase.tr('-', '_')
    return 'ringing' if RINGING_STATUSES.include?(status)
    return 'in_progress' if IN_PROGRESS_STATUSES.include?(status)
    return 'cancelled' if status == 'canceled'
    return 'rejected' if status == 'declined'

    status.presence || 'completed'
  end

  def missed_call?(direction, status)
    return true if %w[missed no_answer].include?(status)

    direction == 'inbound' && UNANSWERED_STATUSES.include?(status)
  end

  def extract_duration_seconds(data)
    raw = data['duration'] || data['duration_seconds'] || data.dig('recording', 'duration_seconds')
    value = raw.to_i
    value.positive? ? value : 0
  end

  def fallback_phone(direction, data)
    direction == 'inbound' ? data['from_number'].presence : data['to_number'].presence
  end
end
