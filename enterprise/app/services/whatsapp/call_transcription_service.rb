class Whatsapp::CallTranscriptionService < Llm::BaseAiService # rubocop:disable Metrics/ClassLength
  include Integrations::LlmInstrumentation

  DEFAULT_TRANSCRIPTION_MODEL = 'google/gemini-3.8-flash'.freeze
  TranscriptionResult = Struct.new(:text, :segments, keyword_init: true)

  attr_reader :call, :account

  def initialize(call)
    @call = call
    @account = call.account
    super()
  end

  def perform
    return { error: 'AI consent required' } if ai_consent_blocked?
    return { error: 'Transcription not available' } unless can_transcribe?
    return { error: 'No recording attached' } unless call.recording.attached?

    transcribed_text = transcribe_audio
    update_call_and_message(transcribed_text)
    { success: true, transcript: transcribed_text }
  rescue RubyLLM::UnauthorizedError, Faraday::UnauthorizedError
    Rails.logger.warn('[WHATSAPP CALL] Skipping transcription: LLM transcription provider configuration is invalid (401)')
    { error: 'LLM transcription provider configuration is invalid' }
  end

  private

  def ai_consent_blocked?
    call.conversation.present? &&
      defined?(Compliance::ExplicitAiConsentGate) &&
      Compliance::ExplicitAiConsentGate.blocked?(call.conversation)
  end

  def can_transcribe?
    account.call_transcriptions_enabled? && account.call_analysis_quota_available?
  end

  # Transcribe per-direction recordings separately when possible so lines can
  # be attributed to Customer vs Agent. Falls back to the combined recording
  # if the media server isn't available or per-side files are missing.
  def transcribe_audio
    return transcribe_combined if openrouter_chat_transcription? || openrouter_transcription_endpoint?

    if call.media_session_id.present?
      diarized = diarized_transcript
      return diarized if diarized.present?
    end

    transcribe_combined
  end

  def diarized_transcript
    customer_path, agent_path = per_side_temp_paths
    write_per_side_recordings!(customer_path, agent_path)
    probe_diarized_duration(customer_path, agent_path)
    build_diarized_lines(customer_path, agent_path)
  rescue Whatsapp::MediaServerClient::ConnectionError,
         Whatsapp::MediaServerClient::SessionError,
         TelegramPersonal::GatewayClient::GatewayError => e
    Rails.logger.warn "[WHATSAPP CALL] Per-side recording unavailable, falling back to combined transcription: #{e.message}"
    nil
  ensure
    cleanup_temp_files(customer_path, agent_path)
  end

  def per_side_temp_paths
    temp_dir = Rails.root.join('tmp/uploads/call-transcriptions')
    FileUtils.mkdir_p(temp_dir)
    safe_session_id = File.basename(call.media_session_id.to_s)
    [
      File.join(temp_dir, "#{safe_session_id}_customer.ogg"),
      File.join(temp_dir, "#{safe_session_id}_agent.ogg")
    ]
  end

  def build_diarized_lines(customer_path, agent_path)
    segments = transcribe_segments(customer_path, 'Customer') + transcribe_segments(agent_path, 'Agent')
    return nil if segments.empty?

    segments.sort_by { |s| s[:start] }
            .map { |s| "[#{format_ts(s[:start])}] #{s[:speaker]}: #{s[:text].strip}" }
            .reject { |line| line.end_with?(': ') }
            .join("\n")
  end

  def cleanup_temp_files(*paths)
    paths.compact.each { |path| FileUtils.rm_f(path) }
  end

  def write_per_side_recordings!(customer_path, agent_path)
    if call.respond_to?(:telegram_personal?) && call.telegram_personal?
      write_telegram_side_recordings!(customer_path, agent_path)
    else
      write_whatsapp_side_recordings!(customer_path, agent_path)
    end
  end

  def write_telegram_side_recordings!(customer_path, agent_path)
    client = TelegramPersonal::GatewayClient.new(channel: call.inbox.channel)
    call_ref = call.media_session_id.presence || call.provider_call_id
    File.binwrite(customer_path, client.download_call_recording!(call_ref: call_ref, side: 'customer'))
    File.binwrite(agent_path, client.download_call_recording!(call_ref: call_ref, side: 'agent'))
  end

  def write_whatsapp_side_recordings!(customer_path, agent_path)
    client = Whatsapp::MediaServerClient.new
    File.binwrite(customer_path, client.download_recording(call.media_session_id, side: 'customer'))
    File.binwrite(agent_path, client.download_recording(call.media_session_id, side: 'agent'))
  end

  def transcribe_segments(file_path, speaker)
    return [] unless File.exist?(file_path) && File.size(file_path).positive?

    response = transcribe_file(
      file_path,
      temperature: 0.2,
      response_format: 'verbose_json',
      timestamp_granularities: ['segment'],
      observability: instrumentation_params(file_path, 'call_side_transcription')
    )
    segments = Array(response&.segments)

    return [{ speaker: speaker, start: 0.0, text: response.text.to_s }] if segments.empty? && response&.text.present?

    segments.map do |seg|
      segment = seg.with_indifferent_access
      { speaker: speaker, start: segment[:start].to_f, text: segment[:text].to_s }
    end
  end

  def transcribe_combined
    temp_file_path = fetch_combined_recording
    response = transcribe_file(
      temp_file_path,
      temperature: 0.2,
      observability: instrumentation_params(temp_file_path, 'call_transcription')
    )
    response&.text.to_s
  ensure
    FileUtils.rm_f(temp_file_path) if defined?(temp_file_path) && temp_file_path
  end

  def transcribe_file(file_path, temperature:, response_format: nil, timestamp_granularities: nil, observability: {})
    return transcribe_file_with_openrouter_chat(file_path, observability: observability) if openrouter_chat_transcription?
    if openrouter_transcription_endpoint?
      return transcribe_file_with_openrouter_transcription_endpoint(file_path, temperature: temperature, observability: observability)
    end

    options = build_transcription_options(temperature, response_format, timestamp_granularities)
    instrument_audio_transcription(observability) do
      Llm::Runtime.transcribe(
        feature: :audio_transcription, account: account, conversation: call&.conversation, model: model, input: file_path,
        observability: observability.merge(provider: 'openrouter'), options: options
      )
    end
  end

  def build_transcription_options(temperature, response_format, timestamp_granularities)
    options = { temperature: temperature, prompt: account.captain_audio_transcription_prompt }
    options[:response_format] = response_format if response_format.present?
    options[:timestamp_granularities] = timestamp_granularities if timestamp_granularities.present?
    options
  end

  def openrouter_chat_transcription?
    Llm::Config.provider_for_model(model, account: account) == 'openrouter' &&
      Llm::Models.type_for(model, account: account) == 'chat' &&
      Llm::Models.supports_audio_input?(model, account: account)
  end

  def openrouter_transcription_endpoint?
    Llm::Config.provider_for_model(model, account: account) == 'openrouter' &&
      Llm::Models.type_for(model, account: account) == 'transcription'
  end

  def transcribe_file_with_openrouter_chat(file_path, observability: {})
    provider_file_path = Llm::OpenRouterAudioInput.normalize_for_chat(
      file_path,
      logger_context: { account_id: account.id, call_id: call.id }
    )
    response = instrument_audio_transcription(observability) do
      run_openrouter_chat_transcription(provider_file_path, observability)
    end
    TranscriptionResult.new(text: response&.content.to_s, segments: [])
  ensure
    FileUtils.rm_f(provider_file_path) if provider_file_path.present? && provider_file_path != file_path
  end

  def run_openrouter_chat_transcription(provider_file_path, observability)
    Llm::Runtime.chat(
      feature: :audio_transcription,
      account: account,
      conversation: call&.conversation,
      model: model,
      messages: [{ role: 'user', content: RubyLLM::Content.new(openrouter_transcription_prompt, [provider_file_path]) }],
      observability: observability.merge(provider: 'openrouter'),
      options: openrouter_chat_options
    )
  end

  def transcribe_file_with_openrouter_transcription_endpoint(file_path, temperature:, observability: {})
    provider_file_path = Llm::OpenRouterAudioInput.normalize_for_transcription(
      file_path,
      logger_context: { account_id: account.id, call_id: call.id }
    )
    Llm::Runtime.transcribe(
      feature: :audio_transcription,
      account: account,
      conversation: call&.conversation,
      model: model,
      input: provider_file_path,
      observability: observability.merge(provider: 'openrouter'),
      options: { temperature: temperature, prompt: account.captain_audio_transcription_prompt }
    )
  ensure
    FileUtils.rm_f(provider_file_path) if provider_file_path.present? && provider_file_path != file_path
  end

  def openrouter_chat_options
    return { temperature: 0 } unless model.to_s.include?('gemini-3')

    { temperature: 0.1, params: { reasoning: { effort: 'minimal' } } }
  end

  def openrouter_transcription_prompt
    [
      'Transcribe the attached call recording accurately. Return only the transcript text, without markdown or commentary.',
      'If speaker roles are clear, label them as Клиент and Оператор.',
      account.captain_audio_transcription_prompt.presence
    ].compact.join("\n")
  end

  def instrumentation_params(file_path, runtime_mode)
    {
      span_name: 'llm.audio.transcription',
      provider: Llm::Config.provider_for_model(model, account: account),
      model: model,
      account: account,
      account_id: account.id,
      runtime_mode: runtime_mode,
      input: { file_name: File.basename(file_path.to_s) }
    }
  end

  def llm_feature_key
    'audio_transcription'
  end

  def llm_model_account
    account
  end

  def fetch_combined_recording
    blob = call.recording.blob
    temp_dir = Rails.root.join('tmp/uploads/call-transcriptions')
    FileUtils.mkdir_p(temp_dir)

    extension = extension_from_content_type(blob.content_type)
    temp_file_path = File.join(temp_dir, "#{blob.key}.#{extension}")

    File.open(temp_file_path, 'wb') do |file|
      blob.open { |blob_file| IO.copy_stream(blob_file, file) }
    end
    @probed_duration_seconds ||= Telephony::CallTranscript.probe(temp_file_path)['duration_seconds']

    temp_file_path
  end

  def format_ts(seconds)
    total = seconds.to_i
    mins = total / 60
    secs = total % 60
    format('%<mins>02d:%<secs>02d', mins: mins, secs: secs)
  end

  def update_call_and_message(transcribed_text)
    return if transcribed_text.blank?

    store_first_transcript!(transcribed_text)

    sync_transcript_to_message(call.transcript)
  end

  def store_first_transcript!(transcribed_text)
    first_transcription = false
    # Contact merge locks Account before reassigning calls. Use a fresh lock
    # record because the SQL counters can leave this service's account dirty.
    Account.find(account.id).with_lock('FOR NO KEY UPDATE') do
      call.with_lock do
        call.reload
        first_transcription = call.transcript.blank?
        if first_transcription
          call.update!(transcript: transcribed_text)
          account.increment_response_usage
          record_call_analysis_usage!
        end
      end
    end
    first_transcription
  end

  def sync_transcript_to_message(transcribed_text)
    message = call.message
    return unless message

    data = (message.content_attributes || {}).dup
    data['data'] ||= {}
    data['data']['transcript'] = transcribed_text
    data['data']['recording_url'] = call.recording_url
    message.update!(content_attributes: data)
  end

  def probe_diarized_duration(customer_path, agent_path)
    return if call.respond_to?(:duration_seconds) && call.duration_seconds.present?
    return if @probed_duration_seconds.present?

    @probed_duration_seconds = [
      Telephony::CallTranscript.probe(customer_path)['duration_seconds'],
      Telephony::CallTranscript.probe(agent_path)['duration_seconds']
    ].compact.max
  end

  def record_call_analysis_usage!
    duration = call.respond_to?(:duration_seconds) && call.duration_seconds.present? ? call.duration_seconds : @probed_duration_seconds
    Accounts::MonthlyAiUsageService.new(account).record_call_analysis!(
      call: call,
      duration_seconds: duration,
      unanswered: unanswered_whatsapp_call?(duration)
    )
  end

  def unanswered_whatsapp_call?(duration)
    status = call.respond_to?(:status) ? call.status.to_s : ''
    end_reason = call.respond_to?(:end_reason) ? call.end_reason.to_s : ''
    unanswered_statuses = %w[missed unanswered no_answer busy failed canceled cancelled rejected]
    unanswered_statuses.include?(status) || unanswered_statuses.include?(end_reason) ||
      (%w[created ringing connecting].include?(status) && duration.to_f <= 0)
  end

  def extension_from_content_type(content_type)
    subtype = content_type.to_s.downcase.split(';').first.to_s.split('/').last.to_s
    { 'webm' => 'webm', 'ogg' => 'ogg', 'x-m4a' => 'm4a', 'x-wav' => 'wav', 'mpeg' => 'mp3' }.fetch(subtype, 'webm')
  end
end
