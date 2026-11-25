# frozen_string_literal: true

require 'csv'

class Telephony::CallTranscriptsExportService
  COLUMNS = %w[call_id external_call_ref conversation_display_id inbox_id direction status started_at duration_seconds
               caller_number callee_number assignee_name channels outcome topics summary transcript].freeze

  def initialize(relation:, since:, until_at:, filters: {})
    @relation = relation
    @since = Time.zone.parse(since.to_s)
    @until_at = Time.zone.parse(until_at.to_s)
    @until_at = @until_at.end_of_day if until_at.to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/)
    raise ArgumentError, 'since and until are required' if @since.blank? || @until_at.blank?
    raise ArgumentError, 'until must be on or after since' if @until_at < @since

    @filters = filters
  end

  def rows
    calls = @relation.where(started_at: @since..@until_at)
    %i[inbox_id direction status].each do |filter|
      calls = calls.where(filter => @filters[filter]) if @filters[filter].present?
    end
    calls.includes(:conversation, agent_binding: :user).order(:started_at, :id).map { |call| row(call) }
  end

  def csv
    CSV.generate do |csv|
      csv << COLUMNS
      rows.each { |row| csv << COLUMNS.map { |column| csv_safe(row[column]) } }
    end
  end

  private

  def row(call)
    recording = call_recording(call)
    dir = export_direction(call)
    transcription = sanitized_transcription(recording, dir)
    identity_columns(call).merge(
      'channels' => transcription['channels'] || recording.dig('audio_probe', 'channels'),
      'outcome' => transcription['outcome'], 'topics' => Array(transcription['topics']),
      'summary' => Telephony::CallTranscript.sanitize_field(transcription['summary']),
      'transcript' => formatted_transcript_text(transcription, dir)
    )
  end

  def call_recording(call)
    meta = call.metadata.is_a?(Hash) ? call.metadata : {}
    meta['recording'].is_a?(Hash) ? meta['recording'] : {}
  end

  def sanitized_transcription(recording, dir)
    raw = recording['transcription'].is_a?(Hash) ? recording['transcription'] : {}
    Telephony::CallTranscript.sanitize_transcription_hash(raw, direction: dir)
  end

  def formatted_transcript_text(transcription, dir)
    items = Array(transcription['transcript_items'])
    return Telephony::CallTranscript.format(items, direction: dir) if items.present?

    Telephony::CallTranscript.parse(transcription['text'], direction: dir)['text']
  end

  def export_direction(call)
    ai_voice = call.metadata['ai_voice'] if call.metadata.is_a?(Hash)
    return 'inbound' if ai_voice.is_a?(Hash) && ai_voice['enabled'] == true

    call.direction.to_s == 'outbound' ? 'outbound' : 'inbound'
  end

  def identity_columns(call)
    caller = call.direction == 'inbound' ? call.from_number : call.to_number
    callee = call.direction == 'inbound' ? call.to_number : call.from_number
    {
      'call_id' => call.id, 'external_call_ref' => call.external_call_ref,
      'conversation_display_id' => call.conversation&.display_id, 'inbox_id' => call.inbox_id,
      'direction' => call.direction, 'status' => call.status, 'started_at' => call.started_at&.iso8601,
      'duration_seconds' => call.duration_seconds, 'caller_number' => caller, 'callee_number' => callee,
      'assignee_name' => call.agent_binding&.user&.name
    }
  end

  def csv_safe(value)
    text = value.is_a?(Array) ? value.join(', ') : value.to_s
    text.match?(/\A\s*[=+@\-]/) ? "'#{text}" : text
  end
end
