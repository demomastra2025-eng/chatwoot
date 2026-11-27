# Existing transcription provider orchestration is intentionally retained in one service; this storage patch only adds safe metadata writes.
# rubocop:disable Metrics/ClassLength
class Telephony::CallRecordingTranscriptionService < Llm::BaseAiService
  include Integrations::LlmInstrumentation

  SCHEMA_REJECTED_PATTERN = Regexp.union(
    /response_format|json_schema|strict|invalid schema|schema invalid/i,
    /structured_output|unsupported parameter|requested parameters|require_parameters/i
  ).freeze
  STRICT_JSON_RETRY_PROMPT = [
    'CRITICAL: Your previous response was invalid JSON or violated the required call_transcript schema.',
    'Return ONLY a single raw JSON object with keys summary, outcome, topics, and transcript_items.',
    'Do NOT wrap in markdown code fences (no ```json), do NOT include prose, and do NOT use keys such as segments or transcript.'
  ].join(' ').freeze

  class RecordingNotFound < StandardError; end

  class InvalidTranscriptFormatError < StandardError
    attr_reader :reason

    def initialize(reason = 'invalid_transcript_format')
      @reason = reason
      super(reason)
    end
  end

  class EarlyTranscriptionCompletion < StandardError
    attr_reader :silent

    def initialize(silent: false)
      @silent = silent
      super()
    end
  end

  TranscriptionResult = Struct.new(:text, keyword_init: true)

  attr_reader :call_session, :account

  def initialize(call_session, force: false)
    @call_session = call_session
    @account = call_session.account
    @force = force
    super()
  end

  def perform
    return { error: 'Transcription not available' } unless can_transcribe?
    return complete_cached_transcript! if cached_transcript.present? && !@force

    result = safe_transcription_result(transcribe_recording)
    transcript = result['text']
    return { error: 'Empty transcript' } if transcript.blank? && result['outcome'] != 'no_answer'

    update_call_and_message!(result, source: 'audio_transcription')
    account.increment_response_usage
    { success: true, transcript: transcript }
  rescue InvalidTranscriptFormatError => e
    handle_invalid_transcript_format!(e)
  rescue Telephony::VoiceCoreClient::Error, EarlyTranscriptionCompletion => e
    early_or_voicecore_result(e)
  rescue RubyLLM::UnauthorizedError, Faraday::UnauthorizedError
    unauthorized_provider_error_result
  end

  private

  def complete_cached_transcript!
    persist_cached_transcript!
    { success: true, transcript: cached_transcript }
  end

  def unauthorized_provider_error_result
    Rails.logger.warn(
      '[TELEPHONY] Skipping call recording transcription: LLM provider configuration is invalid ' \
      "account_id=#{account.id} call_session_id=#{call_session.id}"
    )
    { error: 'LLM transcription provider configuration is invalid' }
  end

  def safe_transcription_result(raw)
    result = Telephony::CallTranscript.parse(raw, direction: call_direction)
    raise InvalidTranscriptFormatError, 'raw_json_artifact' if result['invalid_json'] || Telephony::CallTranscriptValidator.artifact_violation(result)

    if result['text'].blank? || result['outcome'] == 'no_answer'
      result['summary'] = ''
      result['topics'] = []
    end
    result
  end

  def handle_invalid_transcript_format!(error)
    Rails.logger.warn(
      '[TELEPHONY] Failing closed on invalid call transcript format after retry ' \
      "account_id=#{account.id} call_session_id=#{call_session.id} reason=#{error.reason} model=#{effective_model_name}"
    )
    persist_failed_transcription!(error)
    { error: 'Invalid transcript format', error_code: 'invalid_transcript_format', retryable: false }
  end

  def persist_failed_transcription!(error)
    call_session.with_lock do
      metadata = (call_session.reload.metadata || {}).deep_dup
      recording = metadata['recording'] ||= {}
      existing = recording['transcription']
      failure = failed_attempt_metadata(error)
      if valid_completed_transcription?(existing)
        recording['transcription'] = existing.merge('last_error' => failure)
      else
        recording['audio_probe'] = @audio_probe if @audio_probe.present?
        recording['transcription'] = failure.merge('status' => 'failed', 'billed_at' => existing&.dig('billed_at')).compact
      end
      call_session.update!(metadata: metadata)
    end
  end

  def valid_completed_transcription?(transcription)
    transcription.is_a?(Hash) &&
      transcription['status'] == 'completed' &&
      !Telephony::CallTranscriptValidator.artifact_violation(transcription)
  end

  def failed_attempt_metadata(error)
    {
      'error' => 'invalid_transcript_format',
      'error_reason' => error.reason,
      'model' => effective_model_name,
      'failed_at' => Time.current.iso8601
    }.compact
  end

  def effective_model_name
    @voicecore_selected ? 'voicecore' : model
  end

  def voicecore_error_result(error)
    Rails.logger.warn("[VoiceCore] Transcription failed account_id=#{account.id} call_session_id=#{call_session.id} code=#{error.code}")
    { error: 'VoiceCore transcription unavailable', error_code: error.code, retryable: error.retryable }
  end

  def can_transcribe?
    account.call_transcriptions_enabled? && account.call_analysis_quota_available?
  end

  def cached_transcript
    [
      call_session.metadata&.dig('recording', 'transcription', 'text'),
      ai_voice_runtime_transcript,
      voice_message&.content_attributes&.dig('data', 'transcript')
    ].find { |candidate| candidate.present? && !Telephony::CallTranscriptValidator.raw_json_artifact?(candidate) }
  end

  def persist_cached_transcript!
    return if recording_metadata.dig('transcription', 'status') == 'completed'

    update_call_and_message!(safe_transcription_result(cached_transcript), source: cached_transcript_source)
  end

  def cached_transcript_source
    stored_text = recording_metadata.dig('transcription', 'text')
    if stored_text.present? && !Telephony::CallTranscriptValidator.raw_json_artifact?(stored_text)
      return recording_metadata.dig('transcription', 'source').presence || 'audio_transcription'
    end
    return 'ai_voice_runtime' if ai_voice_runtime_transcript.present?

    'voice_message'
  end

  def ai_voice_runtime_transcript
    @ai_voice_runtime_transcript ||= begin
      raw_transcript = call_session.metadata&.dig('ai_voice', 'transcript', 'final_items').presence ||
                       call_session.metadata&.dig('ai_voice', 'final_transcript')
      format_runtime_transcript(raw_transcript)
    end
  end

  def format_runtime_transcript(raw_transcript)
    return raw_transcript if raw_transcript.is_a?(String)

    Array(raw_transcript).filter_map do |raw_item|
      item = raw_item.to_h.with_indifferent_access
      text = item[:text].to_s.strip
      next if text.blank?

      "#{transcript_speaker_label(item[:speaker])}: #{text}"
    end.join("\n")
  end

  def transcript_speaker_label(speaker)
    speaker.to_s.in?(%w[caller customer contact user]) ? 'Клиент' : 'Сотрудник'
  end

  def transcribe_recording
    raise EarlyTranscriptionCompletion if already_completed_empty_transcription?

    @voicecore_selected = Telephony::VoiceCoreClient.selected_for?(account)
    return transcribe_with_voicecore if @voicecore_selected

    with_recording_file! do |file_path|
      provider_file_path = prepare_provider_audio!(file_path)
      raise EarlyTranscriptionCompletion.new(silent: true) if silent_recording?

      formatted = transcribe_provider_audio_with_retry(provider_file_path)
      guard_transcription_output(formatted)
    ensure
      FileUtils.rm_f(provider_file_path) if provider_file_path.present? && provider_file_path != file_path
    end
  end

  def with_format_retry
    attempt = 0
    begin
      yield(attempt)
    rescue InvalidTranscriptFormatError => e
      raise if attempt >= 1

      attempt += 1
      Rails.logger.warn(
        '[TELEPHONY] Retrying call recording transcription after invalid format ' \
        "account_id=#{account.id} call_session_id=#{call_session.id} reason=#{e.reason} model=#{effective_model_name}"
      )
      retry
    end
  end

  def transcribe_provider_audio_with_retry(provider_file_path)
    with_format_retry do |attempt|
      response = transcribe_provider_audio(provider_file_path, retry_attempt: attempt)
      formatted = format_transcription_response(response)
      validate_provider_transcript!(formatted, response: response)
    end
  end

  def validate_provider_transcript!(formatted, response:)
    raw_text = extract_response_text(response)
    if openrouter_chat_transcription? || json_or_fenced_output?(raw_text)
      structured = Telephony::CallTranscript.parse_structured(raw_text, direction: call_direction)
      raise InvalidTranscriptFormatError, 'invalid_structured_json' unless structured
      raise InvalidTranscriptFormatError, 'raw_json_artifact' if Telephony::CallTranscriptValidator.artifact_violation(structured)

      return structured.to_json
    end

    parsed = Telephony::CallTranscript.parse(formatted, direction: call_direction)
    raise InvalidTranscriptFormatError, 'raw_json_artifact' if parsed['invalid_json'] || Telephony::CallTranscriptValidator.artifact_violation(parsed)

    formatted
  end

  def extract_response_text(response)
    return response.to_json if response.is_a?(Hash)
    return response.text.to_s if response.respond_to?(:text)

    response.to_s
  end

  def json_or_fenced_output?(text)
    Telephony::CallTranscriptValidator.raw_json_artifact?(text)
  end

  def transcribe_with_voicecore
    candidate = with_format_retry do
      res = perform_voicecore_transcription
      validate_voicecore_result!(res)
      res
    end
    @voicecore_result = candidate
    @audio_probe = @voicecore_result.delete('audio_probe')
    guard_transcription_output(@voicecore_result.to_json)
  end

  def perform_voicecore_transcription
    Telephony::VoiceCoreRecordingTranscription.new(call_session).perform
  rescue Telephony::VoiceCoreClient::Error => e
    raise InvalidTranscriptFormatError, e.code if e.format_error?

    raise
  end

  def validate_voicecore_result!(res)
    raise InvalidTranscriptFormatError, 'raw_json_artifact' unless res.is_a?(Hash) && !res['invalid_json']
    raise InvalidTranscriptFormatError, 'raw_json_artifact' if Telephony::CallTranscriptValidator.artifact_violation(res)

    turns = res.dig('voicecore', 'dialogue_turns')
    raise InvalidTranscriptFormatError, 'raw_json_artifact' if Telephony::CallTranscript.raw_segments_artifact?(turns)
  end

  def probe_audio!(file_path, provider_path: file_path)
    @audio_probe = Telephony::CallTranscript.probe(file_path)
    if provider_path != file_path && @audio_probe['duration_seconds'].blank?
      @audio_probe = @audio_probe.merge(Telephony::CallTranscript.probe(provider_path))
    end
    @audio_analysis = Telephony::CallTranscript.analyze_audio(provider_path, duration_seconds: @audio_probe['duration_seconds'])
    merge_audio_analysis_into_probe!
  end

  def format_transcription_response(response)
    raw_text = extract_response_text(response)
    segments = response.respond_to?(:segments) ? Array(response.segments) : []
    return raw_text if segments.empty?

    if Telephony::CallTranscriptValidator.raw_json_artifact?(raw_text) || Telephony::CallTranscript.raw_segments_artifact?(segments)
      raise InvalidTranscriptFormatError, 'raw_json_artifact'
    end

    roles = [
      channel_role_label('channel_1', default: 'Operator').downcase,
      channel_role_label('channel_2', default: 'Client').downcase
    ]
    items = Telephony::CallTranscript.from_segments(segments, channel_activity: @channel_activity.to_h, roles: roles)
    return { 'transcript_items' => items }.to_json if transcription_violation?({ 'transcript_items' => items })

    enrich_segmented_transcript(items, response.text.to_s)
  end

  def enrich_segmented_transcript(items, fallback_text)
    dialogue = [Telephony::CallTranscript.format(items), fallback_text].find(&:present?)
    return { 'transcript_items' => items, 'text' => '', 'summary' => '' }.to_json if dialogue.blank?

    analyze_segmented_transcript(items, dialogue)
  end

  def analyze_segmented_transcript(items, dialogue)
    prompt = [
      'Analyze this clinic call transcript. Return ONLY valid compact JSON matching call_transcript schema with ' \
      'summary (1-2 factual sentences in Russian), outcome (booked/rescheduled/cancelled/consultation/callback_requested/no_answer/other), ' \
      'topics (1-5 Russian tags), and transcript_items (speaker operator/client, start_sec, text).',
      call_direction_prompt
    ].join("\n")
    chat = chat_with_schema_fallback(
      feature: :customer_notice,
      messages: [{ role: 'user', content: "#{prompt}\n\n#{dialogue}" }],
      base_options: { temperature: 0.1 }
    )
    parsed = Telephony::CallTranscript.decode(normalize_chat_content(chat&.content), direction: call_direction)
    return { 'transcript_items' => items }.to_json if parsed['invalid_json']

    parsed['transcript_items'] = items if dual_channel_recording? || Array(parsed['transcript_items']).empty?
    parsed.to_json
  rescue StandardError
    { 'transcript_items' => items }.to_json
  end

  def transcribe_with_transcription_endpoint(file_path)
    observability = instrumentation_params(file_path)
    instrument_audio_transcription(observability) do
      Llm::Runtime.transcribe(
        feature: :audio_transcription,
        account: account,
        conversation: call_session&.conversation,
        model: model,
        input: file_path,
        observability: observability.merge(runtime_mode: 'call_recording_transcription', provider: 'openrouter'),
        options: { temperature: 0.2 }
      )
    end
  end

  def transcribe_with_openrouter_chat(file_path, retry_attempt: 0)
    observability = instrumentation_params(file_path).merge(provider: 'openrouter')
    prompt = openrouter_transcription_prompt(retry_attempt: retry_attempt)
    response = instrument_audio_transcription(observability) do
      chat_with_schema_fallback(
        feature: :audio_transcription,
        target_model: model,
        messages: [{ role: 'user', content: RubyLLM::Content.new(prompt, [file_path]) }],
        observability: observability.merge(runtime_mode: 'call_recording_transcription'),
        base_options: base_openrouter_chat_options
      )
    end

    TranscriptionResult.new(text: normalize_chat_content(response&.content))
  end

  def chat_with_schema_fallback(feature:, messages:, base_options:, target_model: nil, observability: nil)
    use_schema = structured_output_supported?(target_model)
    invoke_runtime_chat(
      feature: feature, target_model: target_model, messages: messages,
      observability: observability, options: merge_schema_option(base_options, include_schema: use_schema)
    )
  rescue RubyLLM::BadRequestError, Faraday::BadRequestError, RubyLLM::Error => e
    raise unless use_schema && strict_schema_rejected?(e)

    Rails.logger.warn(
      '[TELEPHONY] Provider rejected strict json_schema response_format; retrying without schema ' \
      "account_id=#{account.id} call_session_id=#{call_session.id} model=#{target_model || 'default'}"
    )
    invoke_runtime_chat(
      feature: feature, target_model: target_model, messages: messages,
      observability: observability, options: merge_schema_option(base_options, include_schema: false)
    )
  end

  def invoke_runtime_chat(feature:, target_model:, messages:, observability:, options:)
    kwargs = { feature: feature, account: account, conversation: call_session&.conversation, messages: messages, options: options }
    kwargs[:model] = target_model if target_model.present?
    kwargs[:observability] = observability if observability.present?
    Llm::Runtime.chat(**kwargs)
  end

  def normalize_chat_content(content)
    content.is_a?(Hash) ? content.to_json : content.to_s
  end

  def base_openrouter_chat_options
    return { temperature: 0 } unless model.to_s.include?('gemini-3')

    { temperature: 0.1, params: { reasoning: { effort: 'minimal' } } }
  end

  def openrouter_chat_options(include_schema: true)
    merge_schema_option(base_openrouter_chat_options, include_schema: include_schema && structured_output_supported?(model))
  end

  def merge_schema_option(base_options, include_schema:)
    opts = base_options.deep_dup
    return opts unless include_schema

    opts[:params] = (opts[:params] || {}).merge(response_format: Telephony::CallTranscript.response_format)
    opts
  end

  def structured_output_supported?(target_model)
    return true if target_model.blank?

    Llm::Models.supports_structured_output?(target_model, account: account)
  rescue StandardError
    false
  end

  def strict_schema_rejected?(error)
    return true if error.message.to_s.match?(SCHEMA_REJECTED_PATTERN)

    classified = Llm::OpenRouterErrorClassifier.classify(error)
    %w[schema_invalid routing_requirements_unsatisfied].include?(classified&.category.to_s)
  rescue StandardError
    false
  end

  def with_recording_file!(&)
    local_path = local_recording_file_path
    return yield(local_path) if local_path.present?

    with_staged_remote_recording_file(&)
  end

  def local_recording_file_path
    storage_key = validated_recording_storage_key!
    storage_root = Rails.root.join('storage').realpath
    candidate_storage_keys(storage_key).each do |candidate_key|
      resolved = validated_local_candidate_path(storage_root, candidate_key)
      return resolved if resolved.present?
    end

    nil
  rescue Errno::ENOENT, Errno::EACCES, Errno::ELOOP
    nil
  end

  def validated_recording_storage_key!
    storage_key = recording_storage_key
    raise RecordingNotFound, 'Recording storage key is missing' if storage_key.blank?
    raise RecordingNotFound, 'Recording file could not be found' unless storage_key.start_with?('voice-recordings/')

    storage_key
  end

  def validated_local_candidate_path(storage_root, candidate_key)
    path = storage_root.join(candidate_key).cleanpath
    return unless path.to_s.start_with?("#{storage_root}/") && File.file?(path)

    real_path = Pathname.new(File.realpath(path.to_s))
    raise RecordingNotFound, 'Recording file could not be found' unless real_path.to_s.start_with?("#{storage_root}/")

    real_path.to_s
  end

  def with_staged_remote_recording_file
    storage_key = validated_recording_storage_key!
    candidate_storage_keys(storage_key).each do |candidate_key|
      bytes = Storage::VoiceRecordingRemoteStorage.download(candidate_key)
      next if bytes.blank?

      return Tempfile.create(['call-recording-remote-', File.extname(candidate_key).presence || '.mp3'], binmode: true) do |tempfile|
        tempfile.write(bytes)
        tempfile.close
        yield(tempfile.path)
      end
    end

    raise RecordingNotFound, 'Recording file could not be found'
  end

  def candidate_storage_keys(storage_key)
    keys = [storage_key]
    keys << storage_key.sub(/\.(wav|wave|pcm)\z/i, '.mp3') if storage_key.match?(/\.(wav|wave|pcm)\z/i)
    keys.uniq
  end

  def recording_storage_key
    recording_metadata['storage_key'].presence || recording_metadata['recording_ref'].presence || call_session.recording_ref.presence
  end

  def recording_metadata
    metadata = call_session.metadata
    recording = metadata.is_a?(Hash) ? metadata['recording'] : nil
    recording.is_a?(Hash) ? recording.deep_stringify_keys : {}
  end

  def update_call_and_message!(result, source:)
    attach_call_quality!(result) if result['text'].present?
    transcript_ref = "call_recording_transcript:#{call_session.external_call_ref}"
    persist_call_transcript!(result, source, transcript_ref)

    # Message callbacks and competing voice-event writes can be slow. Do not keep the
    # call-session row locked while waiting for the message row or its callbacks.
    message = update_voice_message!(result, transcript_ref)
    refresh_call_contact_language!(message)
    message&.reload&.send_update_event
  end

  def refresh_call_contact_language!(message)
    target_contact = call_session.contact || message&.conversation&.contact
    return unless target_contact

    before_attrs = target_contact.additional_attributes.to_h
    Contacts::LanguageStatsService.refresh!(target_contact)
    target_contact.dispatch_shared_phone_update_event if target_contact.additional_attributes.to_h != before_attrs
  end

  def persist_call_transcript!(result, source, transcript_ref)
    billable_source = source.to_s == 'audio_transcription' && !pre_llm_silent_guard?(result)
    # Match contact merge's Account -> Call order. The fresh record also allows
    # retrying this service after a SQL counter refreshed its in-memory account.
    Account.find(account.id).with_lock('FOR NO KEY UPDATE') do
      call_session.with_lock do
        write_locked_call_transcript!(result, source, transcript_ref, billable_source)
      end
    end
  end

  def write_locked_call_transcript!(result, source, transcript_ref, billable_source)
    metadata = (call_session.reload.metadata || {}).deep_dup
    recording = metadata['recording'] ||= {}
    existing_billed_at = recording.dig('transcription', 'billed_at')
    recording['audio_probe'] = @audio_probe if @audio_probe.present?
    billed_at = transcription_billed_at(existing_billed_at, billable_source)
    recording['transcription'] = transcription_metadata(result, source, recording, billed_at: billed_at)
    call_session.update!(call_session_update_attrs(metadata, transcript_ref, result))
    record_call_metering!(build_call_metering_payload(recording, metadata, result)) if billable_source && existing_billed_at.blank?
  end

  def call_session_update_attrs(metadata, transcript_ref, result)
    attrs = { metadata: metadata, transcript_ref: transcript_ref }
    if result['text'].blank? && result['outcome'] == 'no_answer' && call_session.has_attribute?(:summary) && call_session.summary.present?
      attrs[:summary] = nil
    end
    attrs
  end

  def transcription_billed_at(existing, billable_source)
    existing || (Time.current.iso8601 if billable_source)
  end

  def build_call_metering_payload(recording, metadata, result)
    {
      duration_seconds: resolve_call_duration_seconds(recording, metadata),
      unanswered: unanswered_call?(result, metadata)
    }
  end

  def record_call_metering!(payload)
    return unless payload

    Accounts::MonthlyAiUsageService.new(account).record_call_analysis!(call: call_session, **payload)
  end

  def transcription_metadata(result, source, recording, billed_at: nil)
    payload = result.merge('status' => 'completed', 'source' => source, 'model' => model,
                           'channels' => @audio_probe&.dig('channels') || recording['channels'],
                           'completed_at' => Time.current.iso8601)
    payload['billed_at'] = billed_at if billed_at.present?
    payload.merge!(@voicecore_result.slice('voicecore', 'provider', 'model')) if @voicecore_result
    payload
  end

  def resolve_call_duration_seconds(recording, metadata)
    @audio_probe&.dig('duration_seconds') ||
      recording.dig('audio_probe', 'duration_seconds') ||
      recording['duration_seconds'] ||
      metadata['duration_seconds'] ||
      call_session_duration_seconds
  end

  def call_session_duration_seconds
    return call_session.duration_seconds if call_session.respond_to?(:duration_seconds) && call_session.duration_seconds.present?
    return unless call_session.respond_to?(:answered_at) && call_session.respond_to?(:ended_at)
    return unless call_session.answered_at.present? && call_session.ended_at.present?

    call_session.ended_at - call_session.answered_at
  end

  def unanswered_call?(result, metadata)
    unanswered_statuses = %w[created ringing connecting missed unanswered no_answer busy failed canceled cancelled rejected]
    end_reason = call_session.respond_to?(:end_reason) ? call_session.end_reason.to_s : ''
    result['outcome'].to_s == 'no_answer' ||
      unanswered_statuses.include?(call_session.status.to_s) ||
      unanswered_statuses.include?(end_reason) ||
      %w[NO_ANSWER USER_BUSY ORIGINATOR_CANCEL].include?(metadata['hangup_cause'].to_s)
  end

  def update_voice_message!(result, transcript_ref)
    message = voice_message
    return unless message

    message.with_lock do
      message.reload
      attributes = normalized_content_attributes(message)
      attributes['data'] ||= {}
      attributes['data'].merge!(voice_transcript_data(result, transcript_ref))
      latest_recording = recording_metadata
      attributes['data']['recording'] = latest_recording if latest_recording.present?
      message.update!(content_attributes: attributes)
    end
    message
  end

  def attach_call_quality!(result)
    existing = recording_metadata.dig('transcription', 'call_quality')
    return result['call_quality'] = existing if existing.present? && !@force

    quality = Telephony::CallQualityEvaluationService.new(
      call_session: call_session, result: result, unanswered: unanswered_call?(result, call_session.metadata.to_h)
    ).perform
    result['call_quality'] = quality if quality.present?
  end

  def voice_transcript_data(result, transcript_ref)
    { 'transcript_ref' => transcript_ref, 'transcript' => result['text'],
      'transcript_items' => result['transcript_items'], 'transcript_summary' => result['summary'],
      'transcript_outcome' => result['outcome'], 'transcript_topics' => result['topics'],
      'call_quality' => result['call_quality'] }
  end

  def voice_message
    @voice_message ||= call_session.voice_message_for_current_call
  end

  def normalized_content_attributes(message)
    raw_attributes = message&.content_attributes
    attributes = if raw_attributes.is_a?(String)
                   JSON.parse(raw_attributes)
                 elsif raw_attributes.respond_to?(:to_h)
                   raw_attributes.to_h
                 else
                   {}
                 end

    return {} unless attributes.is_a?(Hash)

    attributes.deep_dup.deep_stringify_keys
  rescue JSON::ParserError
    {}
  end

  def instrumentation_params(file_path)
    {
      span_name: 'llm.telephony.call_recording_transcription',
      provider: provider_name,
      model: model,
      account_id: account.id,
      feature_name: 'audio_transcription',
      input: { file_name: File.basename(file_path.to_s) }
    }
  end

  def call_direction
    call_session.direction.to_s == 'outbound' ? 'outbound' : 'inbound'
  end

  def outbound_call?
    call_direction == 'outbound'
  end

  def call_direction_prompt
    if outbound_call?
      'Call direction: OUTBOUND (clinic initiated this call to the client/patient). ' \
        'The caller (инициатор звонка / звонящий) is "operator" (Сотрудник клиники) calling from the clinic; ' \
        'the callee (получатель звонка / вызываемый абонент, who answers the phone e.g. "Алло" / "Слушаю") is "client" (Клиент / пациент). ' \
        'Do NOT assume the person answering "Алло" is the operator: on outbound calls the person answering is the client, ' \
        'and the clinic representative introducing the clinic or confirming/booking visits is "operator". ' \
        'Any carrier auto-attendant, voicemail, or out-of-service announcement belongs to the callee ("client") side; ' \
        'never attribute carrier notices to the clinic.'
    else
      'Call direction: INBOUND (client/patient called into the clinic). ' \
        'The caller (звонящий) is "client" (Клиент / пациент); ' \
        'the callee answering on behalf of the clinic is "operator" (Сотрудник клиники).'
    end
  end

  def incoming_automated_caller_prompt
    return if outbound_call?

    'For inbound calls, announcements heard on the caller/peer channel belong to the CALLER side. ' \
      'When transcribed speech supports a summary of an automated caller, begin the Russian summary with ' \
      '«Входящий автоинформатор со стороны звонящего». Never attribute debt, account restrictions or service notices ' \
      'from that channel to the clinic or its phone line. If no speech is audible, return an empty summary.'
  end

  def transcription_prompt
    [
      'Transcribe the attached clinic call recording accurately in the languages spoken (Russian, Kazakh, or mixed). ' \
      'On silence, ringback tones (КПВ), carrier voicemail/auto-attendant, or unintelligible noise with no human speech, ' \
      'return strictly empty transcript_items: [], outcome: "no_answer", summary: "", and topics: []. ' \
      'Strictly forbidden to invent example dialogues, fictitious patient or doctor names, clinic names, or timestamps beyond audio duration. ' \
      'Preserve code switching; do not translate. Ignore carrier IVR pre-roll ' \
      '("Сервисті жақсарту үшін жазамыз / Ведётся запись для улучшения сервиса"). ' \
      'If the recording has only carrier IVR pre-roll, ringback, or silence with no human conversation, return transcript_items: [], ' \
      'outcome: "no_answer", summary: "", and topics: []. Do not infer claims when transcribed speech is empty. ' \
      'Return ONLY valid compact JSON (no markdown code fences) with summary in Russian (1-2 factual sentences), ' \
      'outcome (booked/rescheduled/cancelled/consultation/callback_requested/no_answer/other), topics (1-5 strings), ' \
      'and transcript_items ([{ "speaker": "operator"|"client", "start_sec": number, "text": "..." }]).',
      call_direction_prompt,
      incoming_automated_caller_prompt,
      clinic_doctors_prompt,
      speaker_channel_prompt,
      account.captain_audio_transcription_prompt.presence
    ].compact.join("\n")
  end

  def clinic_doctors_prompt
    names = Scheduling::Resource.where(account_id: account.id).where.not(name: [nil, '']).distinct.limit(80).pluck(:name)
    return if names.empty?

    "Clinic doctors and specialists: #{names.join('; ')}."
  rescue StandardError
    nil
  end

  def speaker_channel_prompt
    return mono_speaker_prompt unless dual_channel_recording?

    channel_1_role = channel_role_label('channel_1', default: 'Operator')
    channel_2_role = channel_role_label('channel_2', default: 'Client')
    base = [
      'This is a 2-channel stereo call recording where each speaker is recorded on a separate channel:',
      "Channel 1 (Left channel) is #{channel_1_role}, and Channel 2 (Right channel) is #{channel_2_role}.",
      stereo_role_definition_prompt
    ].join(' ')
    return base if @channel_activity.blank?

    "#{base} Activity windows in seconds, left=#{@channel_activity['0']}, right=#{@channel_activity['1']}."
  end

  def mono_speaker_prompt
    if outbound_call?
      'For mono outbound audio, distinguish Сотрудник ("operator": clinic representative who initiated the call from the clinic, ' \
        'introduces the clinic, confirms/books visits or explains services) versus Клиент ("client": called patient/recipient ' \
        'who answered the phone) from call direction, dialogue and acoustic cues. Include turn timestamps.'
    else
      'For mono audio, infer Сотрудник ("operator": clinic representative who greets, answers questions or books visits) ' \
        'versus Клиент ("client": patient/caller) from dialogue and acoustic cues. Include turn timestamps.'
    end
  end

  def stereo_role_definition_prompt
    if outbound_call?
      'Attribute each speaker consistently by channel, voice and role throughout this outbound call: ' \
        '"operator" (Сотрудник) is the clinic representative who initiated the call on behalf of the clinic ' \
        '(introduces the clinic, explains services/prices/doctors or confirms/books visits), and ' \
        '"client" (Клиент) is the called recipient/patient who answered the phone.'
    else
      'Attribute each speaker consistently by channel, voice and role throughout this inbound call: ' \
        '"operator" (Сотрудник) is the clinic representative or receptionist who answers on behalf of the clinic, ' \
        'explains services/prices/doctors or books visits, and "client" (Клиент) is the caller/patient.'
    end
  end

  def dual_channel_recording?
    return @audio_probe['channels'] == 2 if @audio_probe&.dig('channels').present?

    recording_metadata['layout'].to_s == 'dual_channel' ||
      recording_metadata['channel_layout'].to_s == 'stereo' ||
      recording_metadata['channels'].to_i == 2 ||
      recording_metadata['channel_map'].is_a?(Hash)
  end

  def channel_role_label(channel_key, default:)
    Telephony::CallTranscriptValidator.channel_role_label(
      recording_metadata, channel_key == 'channel_1' ? 0 : 1, default: default, direction: call_direction
    )
  end

  def openrouter_transcription_prompt(retry_attempt: 0)
    return transcription_prompt if retry_attempt.zero?

    "#{transcription_prompt}\n#{STRICT_JSON_RETRY_PROMPT}"
  end

  def openrouter_chat_transcription?
    provider_name == 'openrouter' &&
      Llm::Models.type_for(model, account: account) == 'chat' &&
      Llm::Models.supports_audio_input?(model, account: account)
  end

  def openrouter_transcription_endpoint?
    provider_name == 'openrouter' && Llm::Models.type_for(model, account: account) == 'transcription'
  end

  def audio_file_path_for_provider(file_path)
    if openrouter_chat_transcription?
      return Llm::OpenRouterAudioInput.normalize_for_chat(
        file_path,
        logger_context: { account_id: account.id, call_session_id: call_session.id }
      )
    end

    if openrouter_transcription_endpoint?
      return Llm::OpenRouterAudioInput.normalize_for_transcription(
        file_path,
        logger_context: { account_id: account.id, call_session_id: call_session.id }
      )
    end

    file_path
  end

  def provider_name
    @provider_name ||= Llm::Config.provider_for_model(model, account: account)
  end

  def llm_feature_key
    'audio_transcription'
  end

  def llm_model_account
    account
  end

  def merge_audio_analysis_into_probe!
    return unless @audio_analysis&.dig('inspected')

    @audio_probe['channels'] ||= @audio_analysis['channels']
    best_duration = Telephony::CallTranscriptValidator.max_positive(@audio_probe['duration_seconds'], @audio_analysis['duration_seconds'])
    @audio_probe['duration_seconds'] = best_duration if best_duration
    @audio_probe.merge!(@audio_analysis.slice('speech_detected', 'speech_seconds', 'peak_db', 'rms_db', 'rms_peak_db', 'intervals_truncated'))
    @channel_activity = @audio_analysis['channel_activity'] if @audio_probe['channels'] == 2
  end

  def silent_recording?
    @audio_analysis&.dig('inspected') == true && !@audio_analysis['speech_detected']
  end

  def early_or_voicecore_result(error)
    return voicecore_error_result(error) unless error.is_a?(EarlyTranscriptionCompletion)
    return { success: true, transcript: '' } unless error.silent

    complete_silent_recording!
  end

  def complete_silent_recording!
    Rails.logger.info(
      "[TELEPHONY] Skipping LLM transcription: no speech activity account_id=#{account.id} " \
      "call_session_id=#{call_session.id} duration_seconds=#{@audio_analysis&.dig('duration_seconds')} peak_db=#{@audio_analysis&.dig('peak_db')}"
    )
    result = Telephony::CallTranscriptValidator.empty_result(reason: 'no_speech_activity')
    update_call_and_message!(result, source: 'audio_transcription')
    { success: true, transcript: '' }
  end

  def already_completed_empty_transcription?
    return false if @force

    tr = recording_metadata['transcription']
    return false unless tr.is_a?(Hash) && tr['status'] == 'completed' && tr['text'].to_s.empty?

    completed_empty_marker?(tr)
  end

  def completed_empty_marker?(transcription)
    transcription.values_at('guard_reason', 'rejected_reason').any?(&:present?) || transcription['outcome'] == 'no_answer'
  end

  def pre_llm_silent_guard?(result)
    result['guard_reason'] == 'no_speech_activity' && result['rejected_reason'].blank?
  end

  def guard_transcription_output(raw)
    parsed = Telephony::CallTranscript.parse(raw, direction: call_direction)
    raise InvalidTranscriptFormatError, 'raw_json_artifact' if parsed['invalid_json']

    violation = transcription_violation?(parsed)
    return raw unless violation
    raise InvalidTranscriptFormatError, 'raw_json_artifact' if violation['reason'] == 'raw_json_artifact'

    Rails.logger.warn(
      "[TELEPHONY] Rejecting hallucinated call transcript account_id=#{account.id} " \
      "call_session_id=#{call_session.id} reason=#{violation['reason']} stats=#{violation['stats'].to_json}"
    )
    Telephony::CallTranscriptValidator.empty_result(reason: violation['reason'], stats: violation['stats'], rejected: true).to_json
  end

  def transcription_violation?(parsed)
    Telephony::CallTranscript.physical_violation(
      parsed,
      duration_seconds: probed_audio_duration_seconds,
      audio_analysis: @audio_analysis,
      channel_roles: Telephony::CallTranscriptValidator.explicit_channel_roles(recording_metadata, direction: call_direction)
    )
  end

  def prepare_provider_audio!(file_path)
    probe_audio!(file_path)
    return file_path if silent_recording?

    provider_path = audio_file_path_for_provider(file_path)
    probe_audio!(file_path, provider_path: provider_path) if provider_path != file_path && !@audio_analysis&.dig('inspected')
    provider_path
  end

  def transcribe_provider_audio(provider_file_path, retry_attempt: 0)
    return transcribe_with_openrouter_chat(provider_file_path, retry_attempt: retry_attempt) if openrouter_chat_transcription?

    transcribe_with_transcription_endpoint(provider_file_path)
  end

  def probed_audio_duration_seconds
    Telephony::CallTranscriptValidator.max_positive(
      @audio_analysis&.dig('duration_seconds'), @audio_probe&.dig('duration_seconds'),
      metadata_audio_duration_seconds, call_session_duration_seconds
    )
  end

  def metadata_audio_duration_seconds
    ms = recording_metadata['duration_ms'].to_f
    return ms / 1000.0 if ms.positive?

    recording_metadata['duration_seconds']&.to_f
  end
  # rubocop:enable Metrics/ClassLength
end
