# frozen_string_literal: true

class Telephony::HallucinatedTranscriptCleanupService
  MAX_BATCH_LIMIT = 50_000
  BATCH_SIZE = 200

  def initialize(account_id:, apply: false, dry_run: nil, **options)
    @account_id = account_id.to_i
    raise ArgumentError, 'account_id is required' unless @account_id.positive?

    @apply = dry_run == true ? false : (ActiveModel::Type::Boolean.new.cast(apply) || dry_run == false)
    @dry_run = !@apply
    @call_session_ids = parse_session_ids(options[:call_session_ids])
    @inspect_remote_audio = ActiveModel::Type::Boolean.new.cast(options.fetch(:inspect_remote_audio, true))
    @limit = options[:limit].present? ? options[:limit].to_i.clamp(1, MAX_BATCH_LIMIT) : nil
  end

  def perform
    flagged = []
    kept = []
    each_candidate_session { |session| process_session(session, flagged, kept) }
    { account_id: @account_id, dry_run: @dry_run, scanned_count: flagged.size + kept.size,
      flagged_count: flagged.size, cleaned_count: @apply ? flagged.size : 0,
      kept_count: kept.size, flagged_sessions: flagged, kept_sessions: kept }
  end

  private

  def parse_session_ids(raw_ids)
    return if raw_ids.nil?

    (raw_ids.is_a?(String) ? raw_ids.split(/[,\s;]+/) : Array(raw_ids)).map(&:to_i).select(&:positive?).uniq
  end

  def each_candidate_session(&)
    cursor = nil
    remaining = @limit
    loop do
      batch_limit = remaining ? [remaining, BATCH_SIZE].min : BATCH_SIZE
      batch = batch_limit.positive? ? next_candidate_batch(cursor, batch_limit) : []
      break if batch.empty?

      batch.each(&)
      cursor = batch.last.id
      remaining -= batch.size if remaining
      break if batch.size < batch_limit
    end
  end

  def next_candidate_batch(cursor, batch_limit)
    scope = Telephony::CallSession.where(account_id: @account_id).where(stored_transcript_sql)
    scope = scope.where(id: @call_session_ids) unless @call_session_ids.nil?
    scope = scope.where('telephony_call_sessions.id < ?', cursor) if cursor
    scope.order(id: :desc).limit(batch_limit).to_a
  end

  def stored_transcript_sql
    "COALESCE(metadata #>> '{recording,transcription,text}', '') <> '' OR " \
      "(jsonb_typeof(metadata #> '{recording,transcription,transcript_items}') = 'array' AND " \
      "jsonb_array_length(metadata #> '{recording,transcription,transcript_items}') > 0)"
  end

  def process_session(session, flagged, kept)
    ctx = evaluate_session(session)
    entry = build_audit_entry(session, ctx)
    if (violation = ctx[:violation])
      clean_session!(session, violation, ctx[:probe], ctx[:analysis]) if @apply
      flagged << entry.merge(action: @apply ? 'cleaned' : 'would_clean', reason: violation['reason'])
    else
      kept << entry.merge(action: 'kept', reason: nil)
    end
  end

  def evaluate_session(session)
    recording = (session.metadata.is_a?(Hash) ? session.metadata['recording'] : nil).to_h.deep_stringify_keys
    transcription = recording['transcription'].to_h.deep_stringify_keys
    parsed = parsed_stored_transcript(transcription)
    probe, analysis = inspect_session_audio(session, recording)
    duration = Telephony::CallTranscriptValidator.max_positive(
      analysis['duration_seconds'], probe['duration_seconds'], metadata_duration_seconds(session, recording)
    )
    violation = Telephony::CallTranscript.physical_violation(
      parsed, duration_seconds: duration, audio_analysis: analysis,
              channel_roles: Telephony::CallTranscriptValidator.explicit_channel_roles(recording)
    )
    { transcription: transcription, parsed: parsed, probe: probe, analysis: analysis, duration: duration, violation: violation }
  end

  def parsed_stored_transcript(transcription)
    items = Array(transcription['transcript_items']).filter_map { |item| Telephony::CallTranscript.normalize_item(item) }
    items = Telephony::CallTranscript.parse(transcription['text'].to_s)['transcript_items'] if items.empty?
    { 'text' => transcription['text'].to_s, 'transcript_items' => items, 'summary' => transcription['summary'].to_s,
      'outcome' => transcription['outcome'].to_s, 'topics' => Array(transcription['topics']) }
  end

  def inspect_session_audio(session, recording)
    with_session_audio_file(session, recording) do |path|
      return [{}, {}] if path.blank?

      probe = Telephony::CallTranscript.probe(path)
      [probe, Telephony::CallTranscript.analyze_audio(path, duration_seconds: probe['duration_seconds'])]
    end
  end

  def with_session_audio_file(session, recording, &)
    candidates = candidate_keys(session, recording)
    return yield(nil) if candidates.empty?

    local = candidates.lazy.filter_map { |key| Storage::RecordingPaths.resolve(key, account_id: @account_id)&.to_s }.first
    local.present? ? yield(local) : with_remote_audio_tempfile(candidates, &)
  end

  def candidate_keys(session, recording)
    raw = recording['storage_key'].presence || recording['recording_ref'].presence || session.recording_ref.presence
    raw.present? ? [raw, raw.sub(/\.(wav|wave|pcm)\z/i, '.mp3')].uniq : []
  end

  def with_remote_audio_tempfile(candidates)
    return yield(nil) unless @inspect_remote_audio

    candidates.each do |key|
      remote_key = Storage::RecordingMetadata.local_key(key, account_id: @account_id)
      next unless remote_key&.start_with?('voice-recordings/') && (bytes = Storage::VoiceRecordingRemoteStorage.download(remote_key)).present?

      return Tempfile.create(['cleanup-call-audio-', File.extname(remote_key).presence || '.webm'], binmode: true) do |tf|
        tf.write(bytes)
        tf.close
        yield(tf.path)
      end
    end
    yield(nil)
  end

  def metadata_duration_seconds(session, recording)
    Telephony::CallTranscriptValidator.max_positive(recording.dig('audio_probe', 'duration_seconds'),
                                                    recording['duration_ms'].to_f / 1000.0, recording['duration_seconds'], session.duration_seconds)
  end

  def build_audit_entry(session, ctx)
    items = ctx[:parsed]['transcript_items']
    spoken = items.any? ? items.map { |i| i['text'].to_s }.join(' ') : ctx[:parsed]['text']
    { call_session_id: session.id, conversation_id: session.conversation_id,
      voice_message_id: session.voice_message_for_current_call&.id, model: ctx[:transcription]['model'],
      duration_seconds: ctx[:duration]&.round(2), previous_outcome: ctx[:transcription]['outcome'] }
      .merge(acoustic_and_text_metrics(ctx[:analysis], items, spoken))
  end

  def acoustic_and_text_metrics(analysis, items, spoken)
    { audio_inspected: analysis['inspected'] == true, speech_seconds: analysis['speech_seconds'],
      peak_db: analysis['peak_db'], rms_db: analysis['rms_db'], items_count: items.size,
      words_count: Telephony::CallTranscriptValidator.count_words(spoken),
      max_start_sec: items.filter_map { |i| i['start_sec']&.to_f }.max }
  end

  def clean_session!(session, violation, probe, analysis)
    clean_call_session_metadata!(session, violation, probe, analysis)
    message = clean_voice_message!(session)
    target_contact = session.contact || message&.conversation&.contact
    Contacts::LanguageStatsService.refresh!(target_contact) if target_contact
    message&.reload&.send_update_event
  end

  def clean_call_session_metadata!(session, violation, probe, analysis)
    session.with_lock do
      metadata = (session.reload.metadata || {}).deep_dup
      recording = metadata['recording'] ||= {}
      recording['audio_probe'] = merged_audio_probe(recording['audio_probe'], probe, analysis) if analysis['inspected']
      recording['transcription'] = (recording['transcription'] || {}).merge(cleaned_transcription_fields(violation))
      attrs = { metadata: metadata }
      attrs[:summary] = nil if session.has_attribute?(:summary) && session.summary.present?
      session.update!(attrs)
    end
  end

  def merged_audio_probe(existing, probe, analysis)
    (existing.is_a?(Hash) ? existing : {}).merge(probe).merge(
      analysis.slice('channels', 'duration_seconds', 'speech_detected', 'speech_seconds', 'peak_db', 'rms_db', 'rms_peak_db', 'intervals_truncated')
    )
  end

  def cleaned_transcription_fields(violation)
    { 'text' => '', 'transcript_items' => [], 'summary' => '', 'outcome' => 'no_answer', 'topics' => [],
      'call_quality' => nil, 'guard_reason' => violation['reason'], 'cleaned_at' => Time.current.iso8601,
      'cleaned_reason' => violation['reason'], 'cleaned_stats' => violation['stats'] }
  end

  def clean_voice_message!(session)
    message = session.voice_message_for_current_call
    return unless message

    message.with_lock do
      attrs = normalized_message_attrs(message.reload.content_attributes)
      (attrs['data'] ||= {}).merge!('transcript' => '', 'transcript_items' => [], 'transcript_summary' => '',
                                    'transcript_outcome' => 'no_answer', 'transcript_topics' => [], 'call_quality' => nil)
      attrs['data']['recording'] = session.metadata['recording'] if session.metadata.is_a?(Hash) && session.metadata['recording'].present?
      message.update!(content_attributes: attrs)
    end
    message
  end

  def normalized_message_attrs(raw)
    parsed = raw.is_a?(String) ? JSON.parse(raw) : raw.to_h
    parsed.is_a?(Hash) ? parsed.deep_dup.deep_stringify_keys : {}
  rescue JSON::ParserError, NoMethodError
    {}
  end
end
