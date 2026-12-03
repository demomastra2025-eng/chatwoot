# frozen_string_literal: true

require 'csv'

class Telephony::CallTranscriptsExportService
  COLUMNS = %w[call_id external_call_ref conversation_display_id inbox_id direction status started_at duration_seconds
               caller_number callee_number assignee_name channels outcome topics summary transcript call_quality].freeze

  # A persisted claim or answer identifies the call operator ahead of routing hints.
  # Inbound candidates are invitees and do not identify who handled the call.
  # A missed Binotel event can carry an extension even for a previously answered call.
  OPERATOR_JOIN_SQL = <<~SQL.squish.freeze
    LEFT JOIN telephony_agent_bindings AS export_binding
      ON export_binding.id = telephony_call_sessions.agent_binding_id
      AND export_binding.account_id = telephony_call_sessions.account_id
    LEFT JOIN telephony_sip_profiles AS export_profile
      ON export_profile.account_id = telephony_call_sessions.account_id
      AND export_profile.profile_kind = 'human_operator'
      AND export_profile.id::text = COALESCE(
        telephony_call_sessions.metadata #>> '{operator_claim,sip_profile_id}',
        CASE WHEN telephony_call_sessions.direction = 'outbound' THEN COALESCE(
          telephony_call_sessions.metadata #>> '{operator_identity,sip_profile_id}',
          telephony_call_sessions.metadata #>> '{metadata,sip_profile_id}',
          telephony_call_sessions.metadata #>> '{metadata,telephony_sip_profile_id}'
        ) END
      )
    LEFT JOIN account_users AS export_membership
      ON export_membership.account_id = telephony_call_sessions.account_id
      AND export_membership.user_id = COALESCE(
        SUBSTRING(telephony_call_sessions.metadata #>> '{operator_claim,user_id}' FROM '^[0-9]{1,10}$')::bigint,
        SUBSTRING(telephony_call_sessions.metadata #>> '{operator_claim,chatwoot_user_id}' FROM '^[0-9]{1,10}$')::bigint,
        SUBSTRING(telephony_call_sessions.answered_by FROM '^user:([0-9]{1,10})$')::bigint,
        CASE WHEN telephony_call_sessions.direction = 'outbound'
          OR (telephony_call_sessions.answered_at IS NOT NULL
            AND telephony_call_sessions.answered_by = telephony_call_sessions.metadata #>> '{metadata,chatwoot_user_id}')
          THEN SUBSTRING(telephony_call_sessions.metadata #>> '{metadata,chatwoot_user_id}' FROM '^[0-9]{1,10}$')::bigint END,
        CASE WHEN telephony_call_sessions.direction = 'outbound'
          THEN SUBSTRING(telephony_call_sessions.metadata #>> '{operator_identity,user_id}' FROM '^[0-9]{1,10}$')::bigint END,
        export_profile.user_id,
        CASE WHEN telephony_call_sessions.provider = 'binotel'
          AND telephony_call_sessions.answered_at IS NOT NULL
          AND telephony_call_sessions.metadata #>> '{metadata,binotel_disposition}' IN (:binotel_answer_dispositions)
          THEN (
            SELECT MIN(binotel_profile.user_id) FILTER (WHERE binotel_profile.profile_kind = 'human_operator')
            FROM telephony_sip_profiles AS binotel_profile
            WHERE binotel_profile.account_id = telephony_call_sessions.account_id
              AND binotel_profile.inbox_id = telephony_call_sessions.inbox_id
              AND binotel_profile.internal_extension = NULLIF(BTRIM(telephony_call_sessions.metadata #>> '{metadata,binotel_internal_number}'), '')
            HAVING COUNT(*) = 1
          )
        END,
        export_binding.user_id,
        CASE WHEN telephony_call_sessions.direction = 'outbound'
          THEN SUBSTRING(telephony_call_sessions.metadata #>> '{metadata,operator_candidate_user_ids,0}' FROM '^[0-9]{1,10}$')::bigint END
      )
    LEFT JOIN users AS export_operator ON export_operator.id = export_membership.user_id
  SQL

  def initialize(relation:, since:, until_at:, filters: {})
    @relation = relation
    @since = parse_boundary(since.to_s)
    @until_at = parse_boundary(until_at.to_s)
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
    calls_with_operator(calls).preload(:conversation).order(:started_at, :id).map { |call| row(call) }
  end

  def csv
    CSV.generate do |csv|
      csv << COLUMNS
      rows.each { |row| csv << COLUMNS.map { |column| csv_safe(row[column]) } }
    end
  end

  private

  def parse_boundary(text)
    now = Time.zone.now
    parts = Date._parse(text, false)
    if (day = parts[:mday])
      year = parts.fetch(:year, now.year)
      month = parts.fetch(:mon, now.month)
      valid_date = day.positive? && Date.valid_date?(year, month, day, Date::GREGORIAN)
      raise ArgumentError, 'since and until must contain valid calendar dates' unless valid_date
    end
    Time.zone.parse(text, now)
  end

  def calls_with_operator(calls)
    binds = { binotel_answer_dispositions: Telephony::Binotel::EventAdapter::SUCCESSFUL_STATUSES }
    calls = calls.joins(Telephony::CallSession.sanitize_sql_array([OPERATOR_JOIN_SQL, binds]))
    calls = calls.where(export_operator: { id: @filters[:user_id] }) if @filters[:user_id].present?
    calls.select('telephony_call_sessions.*', 'export_operator.name AS export_operator_name')
  end

  def row(call)
    recording = call_recording(call)
    dir = export_direction(call)
    transcription = sanitized_transcription(recording, dir)
    call_quality = transcription['call_quality']
    identity_columns(call).merge(
      'channels' => transcription['channels'] || hash_or_empty(recording['audio_probe'])['channels'],
      'outcome' => transcription['outcome'], 'topics' => Array(transcription['topics']),
      'summary' => Telephony::CallTranscript.sanitize_field(transcription['summary']),
      'transcript' => formatted_transcript_text(transcription, dir),
      'call_quality' => (call_quality if call_quality.is_a?(Hash))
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

  def hash_or_empty(value)
    value.is_a?(Hash) ? value : {}
  end

  def identity_columns(call)
    caller = call.direction == 'inbound' ? call.from_number : call.to_number
    callee = call.direction == 'inbound' ? call.to_number : call.from_number
    conversation = account_association(call.conversation, call.account_id)
    {
      'call_id' => call.id, 'external_call_ref' => call.external_call_ref,
      'conversation_display_id' => conversation&.display_id, 'inbox_id' => call.inbox_id,
      'direction' => call.direction, 'status' => call.status, 'started_at' => call.started_at&.iso8601,
      'duration_seconds' => call.duration_seconds, 'caller_number' => caller, 'callee_number' => callee,
      'assignee_name' => call[:export_operator_name]
    }
  end

  def account_association(record, account_id)
    record if record&.account_id == account_id
  end

  def csv_safe(value)
    text = case value
           when Array then value.join(', ')
           when Hash then value.to_json
           else value.to_s
           end
    text.match?(/\A\s*[=+@\-]/) ? "'#{text}" : text
  end
end
