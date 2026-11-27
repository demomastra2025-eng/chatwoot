require 'rails_helper'

RSpec.describe Telephony::CallRecordingTranscriptionService, type: :service do
  let(:account) do
    create(
      :account,
      audio_transcriptions: false,
      call_transcriptions: true
    )
  end
  let(:conversation) { create(:conversation, account: account) }
  let(:voice_message) do
    create(
      :message,
      account: account,
      conversation: conversation,
      inbox: conversation.inbox,
      content_type: :voice_call,
      source_id: 'voice_call:operator-call-1',
      content_attributes: { 'data' => { 'status' => 'completed' } }
    )
  end
  let(:call_session) do
    create(
      :telephony_call_session,
      account: account,
      conversation: conversation,
      inbox: conversation.inbox,
      external_call_ref: 'operator-call-1',
      status: 'completed',
      direction: 'inbound',
      recording_ref: 'rec_operator_1',
      metadata: {
        'recording' => {
          'recording_ref' => 'rec_operator_1',
          'storage_key' => 'voice-recordings/1/operator-call-1/recording.wav',
          'content_type' => 'audio/wav',
          'source' => 'onelink_runtime'
        },
        'metadata' => { 'routing_mode' => 'operator' }
      }
    )
  end
  let(:transcript) { 'Клиент: Сәлеметсіз бе, можно записаться?\nОператор: Иә, әрине.' }
  let(:recording_path) { Rails.root.join('storage/voice-recordings/1/operator-call-1/recording.wav') }
  let(:response) { described_class::TranscriptionResult.new(text: transcript) }

  before do
    voice_message
    FileUtils.mkdir_p(recording_path.dirname)
    File.binwrite(recording_path, "RIFF\x24\x00\x00\x00WAVEfmt ")
    allow(Llm::Config).to receive(:provider_for_model).and_return('openai')
    allow(Llm::Config).to receive(:api_key).and_return('test-key')
    allow(Llm::Config).to receive(:api_base).and_return(nil)
    allow(Llm::Config).to receive(:with_api_key).and_yield(:llm_context)
    allow(Llm::Runtime).to receive(:transcribe).and_return(response)
  end

  after do
    FileUtils.rm_f(recording_path)
  end

  it 'transcribes a stored call recording into the native voice call bubble' do
    result = described_class.new(call_session).perform

    expect(result).to include(success: true, transcript: transcript)
    expect(Llm::Runtime).to have_received(:transcribe).with(
      hash_including(
        feature: :audio_transcription,
        account: account,
        input: recording_path.to_s,
        options: { temperature: 0.2 }
      )
    )

    call_session.reload
    expect(call_session.transcript_ref).to eq('call_recording_transcript:operator-call-1')
    expect(call_session.metadata.dig('recording', 'transcription')).to include('status' => 'completed', 'text' => transcript)

    data = voice_message.reload.content_attributes['data']
    expect(data['transcript_ref']).to eq('call_recording_transcript:operator-call-1')
    expect(data['transcript']).to eq(transcript)
    expect(data['recording']).to include('storage_key' => 'voice-recordings/1/operator-call-1/recording.wav')
  end

  it 'persists structured dialogue, summary and probed channel data on the call and message' do
    allow(Telephony::CallTranscript).to receive(:probe).and_return(
      'channels' => 2, 'channel_layout' => 'stereo', 'duration_seconds' => 12.5
    )
    allow(Llm::Runtime).to receive(:transcribe).and_return(
      described_class::TranscriptionResult.new(text: {
        transcript_items: [{ speaker: 'operator', start_sec: 2, text: 'Добрый день' },
                           { speaker: 'client', start_sec: 7, text: 'Нужна запись' }],
        summary: 'Пациент попросил запись.', outcome: 'booked', topics: ['запись']
      }.to_json)
    )

    described_class.new(call_session).perform

    recording = call_session.reload.metadata['recording']
    expect(recording['audio_probe']).to include('channels' => 2, 'channel_layout' => 'stereo')
    expect(recording['transcription']).to include('summary' => 'Пациент попросил запись.', 'outcome' => 'booked', 'channels' => 2)
    expect(recording.dig('transcription', 'text')).to eq("[00:02] Сотрудник: Добрый день\n[00:07] Клиент: Нужна запись")
    expect(voice_message.reload.content_attributes['data']).to include(
      'transcript_summary' => 'Пациент попросил запись.', 'transcript_outcome' => 'booked', 'transcript_topics' => ['запись']
    )
  end

  it 'attaches 1-pass call_quality to both call_session metadata and voice_message content_attributes when configured' do
    rec = InstallationConfig.find_or_initialize_by(name: 'CAPTAIN_OPENROUTER_API_KEY')
    rec.value = 'synth-openrouter-key'
    rec.save!
    answers = Telephony::CallQualityEvaluationService::QUESTIONS.keys.to_h do |key|
      choice = key == 'critical_red_flag' ? 'clean' : 'yes'
      [key, Llm::OpenRouterDecisionClient::Answer.new(choice: choice, confidence: 0.95, probabilities: { choice => 0.95 })]
    end
    allow(Llm::Runtime).to receive(:decide).and_return(
      Llm::OpenRouterDecisionClient::Result.new(choice: 'ok', confidence: 0.95, probabilities: {}, answers: answers, model: 'onelink/flash-v1.3')
    )
    allow(Llm::Runtime).to receive(:transcribe).and_return(
      described_class::TranscriptionResult.new(text: {
        transcript_items: [{ speaker: 'operator', start_sec: 1, text: 'Здравствуйте, клиника, чем помочь?' },
                           { speaker: 'client', start_sec: 5, text: 'Запишите завтра на приём в 10:00' }],
        summary: 'Запись оформлена.', outcome: 'booked', topics: ['запись']
      }.to_json)
    )

    described_class.new(call_session).perform

    expect(call_session.reload.metadata.dig('recording', 'transcription', 'call_quality')).to include(
      'score_pct' => 100, 'red_flag' => false, 'passed_count' => 11
    )
    expect(voice_message.reload.content_attributes.dig('data', 'call_quality')).to include(
      'score_pct' => 100, 'red_flag' => false
    )
  end

  describe 'transcription result validation' do
    [nil, '', '   ', '{}', '{"summary":"Unsupported"}', '{"outcome":"consultation","summary":"Unsupported"}'].each do |raw|
      it "rejects empty ASR #{raw.inspect} without persistence or usage" do
        service = described_class.new(call_session)
        allow(service).to receive(:transcribe_recording).and_return(raw)
        expect(service).not_to receive(:update_call_and_message!)
        expect(account).not_to receive(:increment_response_usage)

        expect(service.perform).to eq(error: 'Empty transcript')
        expect(call_session.reload.metadata.dig('recording', 'transcription')).to be_nil
        expect(Accounts::AiUsageEvent.count).to eq(0)
      end
    end

    it 'persists confirmed no_answer without unsupported claims from OpenRouter JSON' do
      payload = { text: '', transcript_items: [], summary: 'Выдуманная задолженность', outcome: 'no_answer', topics: ['Долг'] }
      allow(Llm::Runtime).to receive(:transcribe).and_return(described_class::TranscriptionResult.new(text: payload.to_json))

      expect(described_class.new(call_session).perform).to eq(success: true, transcript: '')
      expect(call_session.reload.metadata.dig('recording', 'transcription')).to include(
        'status' => 'completed', 'outcome' => 'no_answer', 'summary' => '', 'topics' => []
      )
    end

    it 'preserves factual summary and topics for real consultation dialogue' do
      payload = { items: [[0, 'op', 'Чем помочь?'], [1, 'cl', 'Уточните время приёма.']],
                  outcome: 'consultation', summary: 'Клиент уточнил время приёма.', topics: ['расписание'] }
      allow(Llm::Runtime).to receive(:transcribe).and_return(described_class::TranscriptionResult.new(text: payload.to_json))

      result = described_class.new(call_session).perform
      expect(result[:success]).to be(true)
      expect(result[:transcript]).to be_present
      expect(call_session.reload.metadata.dig('recording', 'transcription')).to include(
        'status' => 'completed', 'outcome' => 'consultation', 'summary' => payload[:summary], 'topics' => payload[:topics]
      )
    end
  end

  describe 'atomic call metering' do
    let(:metering) { Accounts::MonthlyAiUsageService.new(account) }

    before do
      allow(Telephony::CallTranscript).to receive(:probe).and_return('channels' => 1, 'duration_seconds' => 31)
      allow(Accounts::MonthlyAiUsageService).to receive(:new).with(account).and_return(metering)
    end

    it 'rolls back transcript, billed_at and usage if a fault occurs after the counter write' do
      allow(metering).to receive(:record_call_analysis!).and_wrap_original do |original, **args|
        original.call(**args)
        raise ActiveRecord::StatementInvalid, 'injected after usage write'
      end
      expect { described_class.new(call_session).perform }.to raise_error(ActiveRecord::StatementInvalid)
      expect([call_session.reload.transcript_ref, call_session.metadata.dig('recording', 'transcription')]).to eq([nil, nil])
      expect(Accounts::AiUsageEvent.count).to eq(0)
      expect(metering.class.new(account.reload).call_analysis_seconds_consumed).to eq(0)

      allow(metering).to receive(:record_call_analysis!).and_call_original
      described_class.new(call_session).perform
      described_class.new(call_session, force: true).perform
      expect(metering.class.new(account.reload).call_analysis_seconds_consumed).to eq(31)
      expect(Accounts::AiUsageEvent.count).to eq(1)
      expect(call_session.reload.metadata.dig('recording', 'transcription', 'billed_at')).to be_present
    end

    it 'keeps historical billed calls free on forced retranscription after the additive migration' do
      metadata = call_session.metadata.deep_dup
      metadata['recording']['transcription'] = { 'billed_at' => 1.day.ago.iso8601 }
      call_session.update!(metadata: metadata)
      described_class.new(call_session, force: true).perform
      expect(Accounts::AiUsageEvent.count).to eq(0)
      expect(metering.class.new(account.reload).call_analysis_seconds_consumed).to eq(0)
    end
  end

  it 'does not transcribe when workspace call transcription is disabled' do
    account.update!(call_transcriptions: false)

    expect(described_class.new(call_session).perform).to eq(error: 'Transcription not available')
    expect(Llm::Runtime).not_to have_received(:transcribe)
  end

  it 'persists a completed transcription status from the canonical AI voice runtime transcript without another LLM call' do
    call_session.update!(
      metadata: call_session.metadata.deep_merge(
        'recording' => { 'transcription' => { 'status' => 'queued' } },
        'ai_voice' => {
          'transcript' => {
            'final_items' => [
              { 'speaker' => 'caller', 'text' => 'Подскажите статус заказа' },
              { 'speaker' => 'assistant', 'text' => 'Сейчас проверю' }
            ]
          }
        }
      )
    )

    result = described_class.new(call_session).perform

    expect(result).to include(success: true, transcript: "Клиент: Подскажите статус заказа\nСотрудник: Сейчас проверю")
    expect(Llm::Runtime).not_to have_received(:transcribe)
    expect(call_session.reload.metadata.dig('recording', 'transcription')).to include(
      'status' => 'completed',
      'source' => 'ai_voice_runtime'
    )
  end

  it 'does not attach a recording transcript to a newer unsourced legacy voice_call when exact bubble exists' do
    legacy_voice_message = create(
      :message,
      account: account,
      conversation: conversation,
      inbox: conversation.inbox,
      content_type: :voice_call,
      content_attributes: { 'data' => { 'status' => 'completed' } }
    )

    described_class.new(call_session).perform

    expect(voice_message.reload.content_attributes.dig('data', 'transcript_ref')).to eq('call_recording_transcript:operator-call-1')
    expect(legacy_voice_message.reload.content_attributes.dig('data', 'transcript_ref')).to be_blank
    expect(legacy_voice_message.content_attributes.dig('data', 'transcript')).to be_blank
  end

  it 'rejects recording storage keys that resolve through symlinks outside storage' do
    outside_path = Rails.root.join('tmp/operator-call-secret.wav')
    FileUtils.rm_f(recording_path)
    File.binwrite(outside_path, "RIFF\x24\x00\x00\x00WAVEfmt ")
    FileUtils.ln_s(outside_path, recording_path)

    expect { described_class.new(call_session).perform }.to raise_error(described_class::RecordingNotFound)
    expect(Llm::Runtime).not_to have_received(:transcribe)
  ensure
    FileUtils.rm_f(outside_path) if defined?(outside_path) && outside_path.present?
  end

  it 'uses the native OpenRouter transcription endpoint for dedicated STT models' do
    service = described_class.new(call_session)
    allow(service).to receive(:model).and_return('openai/gpt-4o-mini-transcribe')
    allow(Llm::Config).to receive(:provider_for_model).with('openai/gpt-4o-mini-transcribe', account: account).and_return('openrouter')
    allow(Llm::Models).to receive(:type_for).with('openai/gpt-4o-mini-transcribe', account: account).and_return('transcription')
    allow(Llm::Config).to receive(:api_key).with('openrouter', account: account).and_return('openrouter-key')
    allow(Llm::Config).to receive(:api_base).with('openrouter', account: account).and_return('https://openrouter.ai/api/v1')

    expect(Llm::Runtime).to receive(:transcribe).with(
      feature: :audio_transcription,
      account: account,
      conversation: call_session.conversation,
      model: 'openai/gpt-4o-mini-transcribe',
      input: recording_path.to_s,
      observability: hash_including(runtime_mode: 'call_recording_transcription'),
      options: { temperature: 0.2 }
    ).and_return(response)

    expect(service.perform).to include(success: true, transcript: transcript)
  end

  it 'does not send a language or example prompt for dual-channel recordings' do
    call_session.update!(
      metadata: call_session.metadata.deep_merge(
        'recording' => {
          'layout' => 'dual_channel',
          'channels' => 2,
          'channel_layout' => 'stereo',
          'channel_map' => {
            'channel_1' => 'user_audio',
            'channel_2' => 'peer_audio'
          }
        }
      )
    )

    expect(Llm::Runtime).to receive(:transcribe).with(hash_including(options: { temperature: 0.2 })).and_return(response)

    expect(described_class.new(call_session).perform).to include(success: true, transcript: transcript)
  end

  it 'uses inspected stereo channels and an explicit channel map for attribution' do
    call_session.update!(metadata: call_session.metadata.deep_merge(
      'recording' => { 'channel_map' => { 'FL' => 'client', 'FR' => 'operator' } }
    ))
    service = described_class.new(call_session)
    service.instance_variable_set(:@audio_probe, { 'channels' => 2 })

    expect(service.send(:speaker_channel_prompt)).to include(
      'Channel 1 (Left channel) is Client', 'Channel 2 (Right channel) is Operator'
    )
  end

  it 'stages and transcribes a recording from remote S3 storage when not cached on local disk' do
    FileUtils.rm_f(recording_path)
    allow(Storage::VoiceRecordingRemoteStorage).to receive(:download)
      .with('voice-recordings/1/operator-call-1/recording.wav')
      .and_return("RIFF\x24\x00\x00\x00WAVEfmt ")

    result = described_class.new(call_session).perform

    expect(result).to include(success: true, transcript: transcript)
    expect(Storage::VoiceRecordingRemoteStorage).to have_received(:download)
      .with('voice-recordings/1/operator-call-1/recording.wav')
  end

  it 'uses OpenRouter chat with minimal reasoning, clinic doctors and IVR pre-roll stripping for Gemini 3.8 Flash' do
    create(:scheduling_resource, account: account, name: 'Куатова Алия Даулетбековна')
    service = described_class.new(call_session)
    allow(service).to receive(:model).and_return('google/gemini-3.8-flash')
    allow(Llm::Config).to receive(:provider_for_model).with('google/gemini-3.8-flash', account: account).and_return('openrouter')
    allow(Llm::Models).to receive(:type_for).with('google/gemini-3.8-flash', account: account).and_return('chat')
    allow(Llm::Models).to receive(:supports_audio_input?).with('google/gemini-3.8-flash', account: account).and_return(true)

    payload = '{"summary":"Запись к врачу.","outcome":"booked","topics":["УЗИ"],' \
              '"items":[[1,"op","Добрый день"],[4,"cl","Здравствуйте"]]}'
    chat_response = instance_double(RubyLLM::Message, content: payload)
    expect(Llm::Runtime).to receive(:chat) do |args|
      prompt_text = args[:messages].first[:content].text
      expect(prompt_text).to include('Куатова Алия Даулетбековна', 'Сервисті жақсарту үшін жазамыз')
      expected_params = { reasoning: { effort: 'minimal' }, response_format: Telephony::CallTranscript.response_format }
      expect(args[:options]).to eq(temperature: 0.1, params: expected_params)
      chat_response
    end

    result = service.perform
    expect(result).to include(success: true, transcript: "[00:01] Сотрудник: Добрый день\n[00:04] Клиент: Здравствуйте")
    expect(call_session.reload.metadata.dig('recording', 'transcription', 'model')).to eq('google/gemini-3.8-flash')
  end

  it 'clears unsupported summary and stale transcript text when a forced re-transcription finds only IVR pre-roll' do
    call_session.update!(
      metadata: call_session.metadata.deep_merge(
        'recording' => {
          'transcription' => {
            'status' => 'completed',
            'text' => '[00:00] Сотрудник: Сервис тажахсартуишен жазамас.',
            'transcript_items' => [{ 'speaker' => 'operator', 'start_sec' => 0, 'text' => 'Сервис тажахсартуишен жазамас.' }]
          }
        }
      )
    )
    service = described_class.new(call_session, force: true)
    allow(service).to receive(:model).and_return('google/gemini-3.8-flash')
    allow(Llm::Config).to receive(:provider_for_model).with('google/gemini-3.8-flash', account: account).and_return('openrouter')
    allow(Llm::Models).to receive(:type_for).with('google/gemini-3.8-flash', account: account).and_return('chat')
    allow(Llm::Models).to receive(:supports_audio_input?).with('google/gemini-3.8-flash', account: account).and_return(true)

    payload = '{"summary":"Звонок прервался на приветствии автоответчика оператора связи, разговора не было.",' \
              '"outcome":"no_answer","topics":[],"items":[]}'
    allow(Llm::Runtime).to receive(:chat).and_return(instance_double(RubyLLM::Message, content: payload))

    result = service.perform
    expect(result).to include(
      success: true,
      transcript: ''
    )
    tr = call_session.reload.metadata.dig('recording', 'transcription')
    expect(tr).to include(
      'status' => 'completed',
      'model' => 'google/gemini-3.8-flash',
      'outcome' => 'no_answer',
      'summary' => '',
      'text' => '',
      'transcript_items' => []
    )
  end

  it 'removes model claims on blank speech or no_answer but preserves real speech summaries' do
    service = described_class.new(call_session)
    ['', " \n\t", 'Actual speech'].each do |text|
      payload = { text: text, summary: 'Unsupported claim', outcome: 'no_answer' }
      result = service.send(:safe_transcription_result, payload.to_json)
      expect(result['summary']).to eq('')
    end
    result = service.send(:safe_transcription_result, { text: 'Actual speech', summary: 'Factual summary', outcome: 'consultation' }.to_json)
    expect(result).to include('text' => 'Actual speech', 'summary' => 'Factual summary')
  end

  it 'does not ask a text model to summarize blank or whitespace dialogue' do
    service = described_class.new(call_session)
    allow(Llm::Runtime).to receive(:chat)

    ['', " \n\t"].each do |blank|
      result = JSON.parse(service.send(:enrich_segmented_transcript, [], blank))
      expect(result).to include('text' => '', 'summary' => '', 'transcript_items' => [])
    end
    expect(Llm::Runtime).not_to have_received(:chat)
  end

  it 'attributes automated inbound announcements to the caller rather than the clinic' do
    service = described_class.new(call_session)
    expect(service.send(:transcription_prompt)).to include('Входящий автоинформатор со стороны звонящего', 'Never attribute debt')
    call_session.direction = 'outbound'
    expect(service.send(:transcription_prompt)).not_to include('Never attribute debt')
  end

  describe 'selected DEV VoiceCore provider' do
    let(:adapter) { instance_double(Telephony::VoiceCoreRecordingTranscription) }
    let(:local_result) do
      { 'text' => '[00:00] Говорящий: Тест',
        'transcript_items' => [{ 'speaker' => 'unknown', 'channel' => 0, 'start_sec' => 0.2, 'end_sec' => 1.1, 'text' => 'Тест' }],
        'summary' => '', 'outcome' => '', 'topics' => [],
        'provider' => 'voicecore', 'model' => Telephony::VoiceCoreClient::APPROVED_MANIFEST_SHA256,
        'voicecore' => { 'channel_status' => 'mono', 'model_version' => Telephony::VoiceCoreClient::APPROVED_MANIFEST_SHA256 },
        'audio_probe' => { 'channels' => 1, 'duration_seconds' => 31 } }
    end

    before do
      allow(Telephony::VoiceCoreClient).to receive(:selected_for?).with(account).and_return(true)
      allow(Telephony::VoiceCoreRecordingTranscription).to receive(:new).with(call_session).and_return(adapter)
      allow(adapter).to receive(:perform) { local_result.deep_dup }
      allow(Llm::Runtime).to receive(:chat)
      allow(Telephony::CallTranscript).to receive(:probe)
      allow(Telephony::CallTranscript).to receive(:channel_activity)
    end

    it 'uses native storage/message without cloud normalization, probes or enrichment' do
      described_class.new(call_session).perform
      expect(Llm::Runtime).not_to have_received(:transcribe)
      expect(Llm::Runtime).not_to have_received(:chat)
      expect(Telephony::CallTranscript).not_to have_received(:probe)
      expect(Telephony::CallTranscript).not_to have_received(:channel_activity)
      metadata = call_session.reload.metadata.dig('recording', 'transcription')
      expect(metadata).to include('provider' => 'voicecore', 'model' => Telephony::VoiceCoreClient::APPROVED_MANIFEST_SHA256,
                                  'source' => 'audio_transcription')
      expect(metadata['transcript_items'].first).to include('speaker' => 'unknown', 'channel' => 0, 'start_sec' => 0.2, 'end_sec' => 1.1)
      expect(voice_message.reload.content_attributes.dig('data', 'transcript_items')).to eq(metadata['transcript_items'])
    end

    it 'completes empty VoiceCore dialogue without unsupported claims' do
      native_response = { 'dialogue_turns' => [], 'channels' => 1, 'duration_sec' => 31,
                          'model_version' => Telephony::VoiceCoreClient::APPROVED_MANIFEST_SHA256 }
      native_result = Telephony::VoiceCoreRecordingTranscription.allocate.send(:result_for, native_response)
      allow(adapter).to receive(:perform) { native_result.deep_dup }

      expect(described_class.new(call_session).perform).to eq(success: true, transcript: '')
      expect(call_session.reload.metadata.dig('recording', 'transcription')).to include(
        'status' => 'completed', 'outcome' => 'no_answer', 'summary' => '', 'topics' => []
      )
    end

    it 'preserves native cache, force and one-time call metering' do
      described_class.new(call_session).perform
      described_class.new(call_session).perform
      described_class.new(call_session, force: true).perform
      expect(Accounts::AiUsageEvent.count).to eq(1)
      expect(Accounts::MonthlyAiUsageService.new(account.reload).call_analysis_seconds_consumed).to eq(31)
      expect(adapter).to have_received(:perform).twice
    end

    it 'returns a fixed local error without inference fallback or usage on failure' do
      allow(adapter).to receive(:perform).and_raise(Telephony::VoiceCoreClient::Error.new('invalid_response'))
      result = described_class.new(call_session).perform
      expect(result).to eq(error: 'VoiceCore transcription unavailable', error_code: 'invalid_response', retryable: false)
      expect(Llm::Runtime).not_to have_received(:transcribe)
      expect(Llm::Runtime).not_to have_received(:chat)
      expect(Accounts::AiUsageEvent.count).to eq(0)
      expect(call_session.reload.metadata.dig('recording', 'transcription')).to be_nil
    end

    it 'does not persist or meter an unapproved manifest and never switches to paid inference' do
      allow(adapter).to receive(:perform).and_raise(Telephony::VoiceCoreClient::Error.new('unapproved_manifest'))
      expect(described_class.new(call_session).perform).to include(error_code: 'unapproved_manifest', retryable: false)
      expect(call_session.reload.metadata.dig('recording', 'transcription')).to be_nil
      expect(Accounts::AiUsageEvent.count).to eq(0)
      expect(Llm::Runtime).not_to have_received(:transcribe)
      expect(Llm::Runtime).not_to have_received(:chat)
    end

    it 'keeps the native account flag and quota before local inference' do
      account.update!(call_transcriptions: false)
      expect(described_class.new(call_session).perform).to eq(error: 'Transcription not available')
      account.update!(call_transcriptions: true)
      allow(account).to receive(:call_analysis_quota_available?).and_return(false)
      expect(described_class.new(call_session).perform).to eq(error: 'Transcription not available')
      expect(adapter).not_to have_received(:perform)
    end

    it 'retries VoiceCore once on raw JSON turn artifact and fails closed without no_answer, raw JSON, or billing' do
      bad_response = {
        'text' => '{"segments":[]}',
        'dialogue_turns' => [{ 'speaker' => 'unknown', 'channel' => 0, 'start_sec' => 0.1, 'end_sec' => 0.5, 'text' => '{"segments":[]}' }],
        'language' => 'ru', 'channels' => 1, 'channel_status' => 'mono', 'duration_sec' => 31,
        'model_version' => Telephony::VoiceCoreClient::APPROVED_MANIFEST_SHA256
      }
      calls = 0
      allow(adapter).to receive(:perform) do
        calls += 1
        Telephony::VoiceCoreRecordingTranscription.allocate.send(:result_for, bad_response)
      end
      expect(account).not_to receive(:increment_response_usage)

      result = described_class.new(call_session).perform
      expect([calls, result]).to eq([2, { error: 'Invalid transcript format', error_code: 'invalid_transcript_format', retryable: false }])

      tr = call_session.reload.metadata.dig('recording', 'transcription')
      expect(tr).to include('status' => 'failed', 'error' => 'invalid_transcript_format', 'model' => 'voicecore')
      expect(tr.keys).not_to include('outcome', 'voicecore', 'text', 'transcript_items')
      expect([voice_message.reload.content_attributes.dig('data', 'transcript'), Accounts::AiUsageEvent.count]).to eq([nil, 0])
    end

    it 'retries once on truncated VoiceCore HTTP JSON body and persists failed transcription state without billing' do
      spool = instance_double(Telephony::VoiceCoreAudioSpool, job_id: 'a' * 32, audio_filename: 'audio.wav')
      allow(Telephony::VoiceCoreRecordingSpool).to receive(:new).with(call_session).and_return(spool)
      allow(spool).to receive(:open).and_yield(spool)
      allow(Telephony::VoiceCoreRecordingTranscription).to receive(:new).and_call_original

      http_stub = stub_request(:post, 'http://127.0.0.1:8095/transcribe').to_return(
        status: 200, body: '{"dialogue_turns":[{"text":"Алло', headers: { 'Content-Type' => 'application/json' }
      )
      expect(account).not_to receive(:increment_response_usage)

      result = with_modified_env('ONELINK_VOICECORE_URL' => 'http://127.0.0.1:8095', 'ONELINK_VOICECORE_TOKEN' => 't' * 32) do
        described_class.new(call_session).perform
      end

      expect(http_stub).to have_been_requested.twice
      expect(result).to eq(error: 'Invalid transcript format', error_code: 'invalid_transcript_format', retryable: false)
      tr = call_session.reload.metadata.dig('recording', 'transcription')
      expect(tr).to include(
        'status' => 'failed',
        'error' => 'invalid_transcript_format',
        'error_reason' => 'invalid_json',
        'model' => 'voicecore'
      )
      expect(Accounts::AiUsageEvent.count).to eq(0)
    end
  end

  describe 'acoustic silence gate and physical hallucination guard' do
    def generate_ffmpeg_wav(path, expr:, duration:)
      ok = system(
        'ffmpeg', '-y', '-nostdin', '-hide_banner', '-loglevel', 'error',
        '-f', 'lavfi', '-i', "aevalsrc='#{expr}':s=8000:d=#{duration}", path.to_s
      )
      raise 'ffmpeg failed to generate test fixture' unless ok
    end

    def configure_gemini_chat!(service)
      allow(service).to receive(:model).and_return('google/gemini-3.8-flash')
      allow(Llm::Config).to receive(:provider_for_model).with('google/gemini-3.8-flash', account: account).and_return('openrouter')
      allow(Llm::Models).to receive(:type_for).with('google/gemini-3.8-flash', account: account).and_return('chat')
      allow(Llm::Models).to receive(:supports_audio_input?).with('google/gemini-3.8-flash', account: account).and_return(true)
    end

    it 'skips LLM with zero quota/billing on 3.66s silence (-60.45 / -300 dBFS) and stays idempotent on retry' do
      generate_ffmpeg_wav(recording_path, expr: '0.00134*sin(2*PI*400*t)|0', duration: 3.66)
      service = described_class.new(call_session)
      configure_gemini_chat!(service)
      allow(Llm::Runtime).to receive(:chat)
      expect(account).not_to receive(:increment_response_usage)

      expect(service.perform).to eq(success: true, transcript: '')
      expect([Llm::Runtime, Accounts::AiUsageEvent.count]).to satisfy do |(_, events)|
        events.zero? && Accounts::MonthlyAiUsageService.new(account.reload).call_analysis_seconds_consumed.zero?
      end
      expect(Llm::Runtime).not_to have_received(:chat)
      expect(call_session.reload.metadata.dig('recording', 'transcription')).to include(
        'status' => 'completed', 'text' => '', 'outcome' => 'no_answer', 'guard_reason' => 'no_speech_activity', 'billed_at' => nil
      ).or(satisfy { |tr| tr['guard_reason'] == 'no_speech_activity' && tr['billed_at'].nil? })

      retry_service = described_class.new(call_session.reload)
      configure_gemini_chat!(retry_service)
      expect(Telephony::CallTranscript).not_to receive(:probe)
      expect(retry_service.perform).to eq(success: true, transcript: '')
    end

    it 'preserves a 360-second (6-minute) call with a turn at start_sec=310 online and in cleanup apply mode' do
      generate_ffmpeg_wav(
        recording_path, duration: 360,
                        expr: '0.2*sin(2*PI*240*t)*(between(t,1,7)+between(t,310,318))|0.2*sin(2*PI*300*t)*(between(t,10,18)+between(t,295,304))'
      )
      call_session.update!(duration_seconds: 360)
      service = described_class.new(call_session)
      configure_gemini_chat!(service)
      payload = {
        items: [[2, 'op', 'Добрый день, клиника'], [11, 'cl', 'Хочу записаться к кардиологу на пятницу'],
                [296, 'cl', 'Десять утра отлично подойдёт'], [310, 'op', 'Записала вас на пятницу в десять утра']],
        outcome: 'booked', summary: 'Запись к кардиологу на пятницу.', topics: ['кардиолог']
      }.to_json
      allow(Llm::Runtime).to receive(:chat).and_return(instance_double(RubyLLM::Message, content: payload))

      expect(service.perform[:transcript]).to include('[05:10] Сотрудник: Записала вас на пятницу в десять утра')
      report = Telephony::HallucinatedTranscriptCleanupService.new(account_id: account.id, apply: true).perform
      expect(report).to include(flagged_count: 0, cleaned_count: 0, kept_count: 1)
      expect(call_session.reload.metadata.dig('recording', 'transcription', 'text')).to include('[05:10]')
    end

    it 'preserves a 180-second call with 60 short 0.35s phrases and 275 words without density rejection' do
      generate_ffmpeg_wav(recording_path, expr: '0.22*sin(2*PI*260*t)*lt(mod(t,3.0),0.35)|0.2*sin(2*PI*310*t)*between(t,1.5,2.2)', duration: 180)
      call_session.update!(duration_seconds: 180)
      service = described_class.new(call_session)
      configure_gemini_chat!(service)
      turns = Array.new(60) do |idx|
        text = idx < 35 ? 'да конечно хорошо запишите пожалуйста' : 'поняла спасибо жду приёма'
        [idx * 3, idx.even? ? 'op' : 'cl', text]
      end
      payload = { items: turns, outcome: 'booked', summary: 'Подробное согласование записи.', topics: ['запись'] }.to_json
      allow(Llm::Runtime).to receive(:chat).and_return(instance_double(RubyLLM::Message, content: payload))

      res = service.perform
      expect(Telephony::CallTranscriptValidator.count_words(res[:transcript])).to be >= 275
      expect(call_session.reload.metadata.dig('recording', 'transcription', 'outcome')).to eq('booked')
    end

    it 'preserves stereo and mono calls with a quiet client microphone (-45.8 dBFS RMS)' do
      generate_ffmpeg_wav(recording_path, expr: '0.2*sin(2*PI*220*t)*between(t,0.5,4.0)|0.00725*sin(2*PI*280*t)', duration: 12)
      call_session.update!(metadata: call_session.metadata.deep_merge(
        'recording' => { 'channel_map' => { 'channel_1' => 'user_audio', 'channel_2' => 'peer_audio' } }
      ))
      service = described_class.new(call_session)
      configure_gemini_chat!(service)
      payload = {
        items: [[1, 'op', 'Добрый день, клиника слушаю вас'], [4, 'cl', 'Алло здравствуйте запишите меня пожалуйста к врачу'],
                [8, 'op', 'Хорошо записала вас на завтра'], [10, 'cl', 'Да спасибо большое до свидания']],
        outcome: 'booked', summary: 'Запись пациента с тихим микрофоном.', topics: ['запись']
      }.to_json
      allow(Llm::Runtime).to receive(:chat).and_return(instance_double(RubyLLM::Message, content: payload))

      expect(service.perform[:transcript]).to include('Алло здравствуйте запишите меня пожалуйста к врачу')
      expect(call_session.reload.metadata.dig('recording', 'audio_probe', 'rms_db')).to be_present
    end

    it 'preserves an appointment confirmation stereo call with a 0.20s client "Да" reply' do
      generate_ffmpeg_wav(
        recording_path, duration: 9.5,
                        expr: '0.22*sin(2*PI*220*t)*(between(t,0.5,3.5)+between(t,5.0,7.5))|0.25*sin(2*PI*280*t)*between(t,4.0,4.20)'
      )
      call_session.update!(metadata: call_session.metadata.deep_merge(
        'recording' => { 'channel_map' => { 'channel_1' => 'user_audio', 'channel_2' => 'peer_audio' } }
      ))
      service = described_class.new(call_session)
      configure_gemini_chat!(service)
      payload = {
        items: [[0, 'op', 'Здравствуйте, подтверждаете приём завтра в десять утра?'], [4, 'cl', 'Да'], [5, 'op', 'Отлично, ждём вас']],
        outcome: 'booked', summary: 'Пациент подтвердил приём.', topics: ['подтверждение']
      }.to_json
      allow(Llm::Runtime).to receive(:chat).and_return(instance_double(RubyLLM::Message, content: payload))

      expect(service.perform[:transcript]).to include('[00:04] Клиент: Да')
      expect(call_session.reload.metadata.dig('recording', 'transcription', 'outcome')).to eq('booked')
    end

    it 'preserves a one-sided client monologue even when 1 turn has a misattributed operator role' do
      generate_ffmpeg_wav(recording_path, expr: '0|0.22*sin(2*PI*260*t)*(between(t,0.5,5.5)+between(t,6.2,12.0))', duration: 14)
      call_session.update!(metadata: call_session.metadata.deep_merge(
        'recording' => { 'channel_map' => { 'channel_1' => 'user_audio', 'channel_2' => 'peer_audio' } }
      ))
      service = described_class.new(call_session)
      configure_gemini_chat!(service)
      payload = {
        items: [[0, 'op', 'Алло здравствуйте'], [2, 'cl', 'Перезвоните мне пожалуйста по поводу анализов'],
                [7, 'cl', 'Я оставлял заявку утром'], [10, 'cl', 'Буду ждать звонка']],
        outcome: 'callback_requested', summary: 'Клиент попросил перезвонить по анализам.', topics: ['анализы']
      }.to_json
      allow(Llm::Runtime).to receive(:chat).and_return(instance_double(RubyLLM::Message, content: payload))

      expect(service.perform[:transcript]).to include('Перезвоните мне пожалуйста по поводу анализов')
      expect(call_session.reload.metadata.dig('recording', 'transcription', 'outcome')).to eq('callback_requested')
    end

    it 'blocks a fabricated 10-turn clinic dialogue on a 47.1s 425Hz ringback call with a single 0.30s rustle (-58 dBFS RMS)' do
      generate_ffmpeg_wav(recording_path, expr: '0.18*sin(2*PI*425*t)*lt(mod(t,5),1)|0.022*sin(2*PI*300*t)*between(t,12.0,12.30)', duration: 47.1)
      call_session.update!(
        summary: 'Устаревшее резюме',
        metadata: call_session.metadata.deep_merge('recording' => { 'channel_map' => { '0' => 'operator', '1' => 'client' } })
      )
      service = described_class.new(call_session)
      configure_gemini_chat!(service)
      fake_10 = Array.new(10) { |i| [i * 4, i.even? ? 'op' : 'cl', 'Здравствуйте клиника слушаю запишите меня пожалуйста сегодня'] }
      hallucinated = { items: fake_10, outcome: 'booked', summary: 'Фейковая запись.', topics: ['запись'] }.to_json
      allow(Llm::Runtime).to receive(:chat).and_return(instance_double(RubyLLM::Message, content: hallucinated))

      expect(service.perform).to eq(success: true, transcript: '')
      tr = call_session.reload.metadata.dig('recording', 'transcription')
      expect(tr).to include('text' => '', 'outcome' => 'no_answer', 'rejected_reason' => 'silent_speaker_channel')
      expect(call_session.summary).to be_nil
    end

    it 'blocks a 4-turn (2+2) fabricated booking dialogue on a 47.1s 425Hz ringback call with a dead mapped channel' do
      generate_ffmpeg_wav(recording_path, expr: '0.18*sin(2*PI*425*t)*lt(mod(t,5),1)|0', duration: 47.1)
      call_session.update!(
        summary: 'Ложная запись',
        metadata: call_session.metadata.deep_merge('recording' => { 'channel_map' => { '0' => 'operator', '1' => 'client' } })
      )
      service = described_class.new(call_session)
      configure_gemini_chat!(service)
      fake_4 = [
        [2, 'op', 'Здравствуйте клиника слушаю вас чем помочь'],
        [6, 'cl', 'Добрый день запишите меня пожалуйста к врачу'],
        [12, 'op', 'Хорошо записала вас на завтра в десять'],
        [17, 'cl', 'Отлично большое спасибо буду вовремя']
      ]
      allow(Llm::Runtime).to receive(:chat).and_return(
        instance_double(RubyLLM::Message, content: { items: fake_4, outcome: 'booked', summary: 'Фейк 4 реплики.', topics: ['запись'] }.to_json)
      )

      expect(service.perform).to eq(success: true, transcript: '')
      tr = call_session.reload.metadata.dig('recording', 'transcription')
      expect(tr).to include('text' => '', 'outcome' => 'no_answer', 'rejected_reason' => 'silent_speaker_channel')
      expect(call_session.summary).to be_nil
    end

    it 'retains staged S3 tempfile across GC.start before ffprobe/ffmpeg inspection' do
      Tempfile.create(['s3-source', '.wav']) do |src_wav|
        generate_ffmpeg_wav(src_wav.path, expr: '0.22*sin(2*PI*260*t)|0', duration: 2.5)
        wav_bytes = File.binread(src_wav.path)
        FileUtils.rm_f(recording_path)
        allow(Storage::VoiceRecordingRemoteStorage).to receive(:download)
          .with('voice-recordings/1/operator-call-1/recording.wav').and_return(wav_bytes)
        allow(Telephony::CallTranscript).to receive(:probe).and_wrap_original do |orig, path|
          GC.start(full_mark: true, immediate_sweep: true)
          expect(File.exist?(path)).to be(true)
          orig.call(path)
        end

        service = described_class.new(call_session)
        configure_gemini_chat!(service)
        payload = { items: [[0, 'op', 'Алло слушаю вас']], outcome: 'consultation', summary: 'Короткий ответ.', topics: [] }.to_json
        allow(Llm::Runtime).to receive(:chat).and_return(instance_double(RubyLLM::Message, content: payload))

        expect(service.perform[:transcript]).to include('Алло слушаю вас')
        expect(call_session.reload.metadata.dig('recording', 'audio_probe', 'speech_detected')).to be(true)
      end
    end
  end

  describe 'strict schema fallback, fail-closed 1-retry parser, and outbound direction mapping' do
    def stub_openrouter_gemini_chat!(service)
      allow(service).to receive(:model).and_return('google/gemini-3.8-flash')
      allow(Llm::Config).to receive(:provider_for_model).with('google/gemini-3.8-flash', account: account).and_return('openrouter')
      allow(Llm::Models).to receive(:type_for).with('google/gemini-3.8-flash', account: account).and_return('chat')
      allow(Llm::Models).to receive(:supports_audio_input?).with('google/gemini-3.8-flash', account: account).and_return(true)
    end

    it 'falls back cleanly without response_format when a provider rejects strict json_schema' do
      service = described_class.new(call_session)
      stub_openrouter_gemini_chat!(service)

      valid_payload = {
        summary: 'Пациент уточнил цену.',
        outcome: 'consultation',
        topics: ['цены'],
        transcript_items: [
          { speaker: 'operator', start_sec: 1, text: 'Здравствуйте, клиника.' },
          { speaker: 'client', start_sec: 4, text: 'Сколько стоит приём?' }
        ]
      }.to_json

      seen_options = []
      call_count = 0
      allow(Llm::Runtime).to receive(:chat) do |args|
        call_count += 1
        seen_options << args[:options]
        raise RubyLLM::BadRequestError.new(nil, 'Provider rejected response_format json_schema strict mode') if call_count == 1

        instance_double(RubyLLM::Message, content: valid_payload)
      end

      result = service.perform
      expect(result).to include(
        success: true,
        transcript: "[00:01] Сотрудник: Здравствуйте, клиника.\n[00:04] Клиент: Сколько стоит приём?"
      )
      expect(seen_options.size).to eq(2)
      expect(seen_options[0][:params]).to include(response_format: Telephony::CallTranscript.response_format)
      expect(seen_options[1][:params]).not_to have_key(:response_format)
    end

    it 'parses benign markdown-fenced valid schema JSON without retrying when real utterances exist' do
      service = described_class.new(call_session)
      stub_openrouter_gemini_chat!(service)

      fenced = <<~RAW
        ```json
        {"summary":"Консультация.","outcome":"consultation","topics":["приём"],"transcript_items":[{"speaker":"operator","start_sec":0,"text":"Алло, клиника"},{"speaker":"client","start_sec":3,"text":"Здравствуйте"}]}
        ```
      RAW
      expect(Llm::Runtime).to receive(:chat).once.and_return(instance_double(RubyLLM::Message, content: fenced))

      result = service.perform
      expect(result).to eq(success: true, transcript: "[00:00] Сотрудник: Алло, клиника\n[00:03] Клиент: Здравствуйте")
      expect(voice_message.reload.content_attributes.dig('data', 'transcript')).not_to include('```')
    end

    it 'retries once with a strict JSON reminder when attempt 1 returns non-schema or malformed JSON and succeeds on attempt 2' do
      service = described_class.new(call_session)
      stub_openrouter_gemini_chat!(service)

      bad_first = "```json\n{\"segments\":[{\"text\":\"Алло\"}]}\n```"
      good_second = {
        summary: 'Запись на УЗИ.',
        outcome: 'booked',
        topics: ['УЗИ'],
        transcript_items: [
          { speaker: 'operator', start_sec: 1, text: 'Добрый день, клиника.' },
          { speaker: 'client', start_sec: 4, text: 'Запишите на УЗИ.' }
        ]
      }.to_json

      prompts = []
      responses = [
        instance_double(RubyLLM::Message, content: bad_first),
        instance_double(RubyLLM::Message, content: good_second)
      ]
      allow(Llm::Runtime).to receive(:chat) do |args|
        prompts << args[:messages].first[:content].text
        responses.shift
      end

      result = service.perform
      expect(result).to eq(success: true, transcript: "[00:01] Сотрудник: Добрый день, клиника.\n[00:04] Клиент: Запишите на УЗИ.")
      expect(prompts.size).to eq(2)
      expect(prompts[0]).not_to include('CRITICAL: Your previous response was invalid JSON')
      expect(prompts[1]).to include('CRITICAL: Your previous response was invalid JSON')
    end

    it 'fails closed after 1 retry (2 total attempts) and never persists raw or fenced JSON on call_session or voice_message' do
      service = described_class.new(call_session)
      stub_openrouter_gemini_chat!(service)

      raw_json_dump = "```json\n{\"segments\":[{\"speaker\":\"op\",\"text\":\"Алло\"}],\"transcript\":\"сырой дамп\"}\n```"
      expect(Llm::Runtime).to receive(:chat).twice.and_return(instance_double(RubyLLM::Message, content: raw_json_dump))
      expect(account).not_to receive(:increment_response_usage)

      result = service.perform
      expect(result).to eq(error: 'Invalid transcript format', error_code: 'invalid_transcript_format', retryable: false)

      tr = call_session.reload.metadata.dig('recording', 'transcription')
      expect(call_session.transcript_ref).to be_nil
      expect(tr).to include('status' => 'failed', 'error' => 'invalid_transcript_format', 'model' => 'google/gemini-3.8-flash')
      expect(tr.keys).not_to include('text', 'transcript_items')
      expect([voice_message.reload.content_attributes.dig('data', 'transcript'), Accounts::AiUsageEvent.count]).to eq([nil, 0])
    end

    it 'ignores legacy poisoned raw-JSON cached transcripts instead of short-circuiting' do
      call_session.update!(
        metadata: call_session.metadata.deep_merge(
          'recording' => {
            'transcription' => {
              'status' => 'queued',
              'text' => "```json\n{\"segments\":[]}\n```"
            }
          }
        )
      )

      service = described_class.new(call_session)
      stub_openrouter_gemini_chat!(service)
      clean_payload = {
        summary: 'Чистая расшифровка.',
        outcome: 'consultation',
        topics: ['вопрос'],
        transcript_items: [{ speaker: 'operator', start_sec: 1, text: 'Здравствуйте!' }]
      }.to_json
      expect(Llm::Runtime).to receive(:chat).once.and_return(instance_double(RubyLLM::Message, content: clean_payload))

      result = service.perform
      expect(result).to eq(success: true, transcript: '[00:01] Сотрудник: Здравствуйте!')
    end

    it 'passes explicit OUTBOUND vs INBOUND call direction into prompts and maps caller/callee roles accurately' do
      outbound_session = create(
        :telephony_call_session,
        account: account,
        conversation: conversation,
        inbox: conversation.inbox,
        number_binding: call_session.number_binding,
        external_call_ref: 'outbound-call-42',
        status: 'completed',
        direction: 'outbound',
        recording_ref: 'rec_outbound_42',
        metadata: {
          'recording' => {
            'storage_key' => 'voice-recordings/1/operator-call-1/recording.wav',
            'layout' => 'dual_channel',
            'channels' => 2,
            'channel_map' => { 'channel_1' => 'caller', 'channel_2' => 'callee' }
          }
        }
      )

      outbound_service = described_class.new(outbound_session)
      stub_openrouter_gemini_chat!(outbound_service)

      outbound_payload = {
        summary: 'Клиника позвонила пациенту для подтверждения записи.',
        outcome: 'booked',
        topics: ['подтверждение'],
        transcript_items: [
          { speaker: 'callee', start_sec: 1, text: 'Алло, слушаю.' },
          { speaker: 'caller', start_sec: 3, text: 'Здравствуйте, беспокоит клиника, подтверждаете приём?' }
        ]
      }.to_json

      seen_outbound_prompt = nil
      expect(Llm::Runtime).to receive(:chat).once do |args|
        seen_outbound_prompt = args[:messages].first[:content].text
        instance_double(RubyLLM::Message, content: outbound_payload)
      end

      outbound_result = outbound_service.perform
      expect(seen_outbound_prompt).to include(
        'Call direction: OUTBOUND',
        'Channel 1 (Left channel) is Operator, and Channel 2 (Right channel) is Client.'
      )
      expect(seen_outbound_prompt).not_to include('Входящий автоинформатор со стороны звонящего')
      expect(outbound_result[:transcript]).to eq(
        "[00:01] Клиент: Алло, слушаю.\n[00:03] Сотрудник: Здравствуйте, беспокоит клиника, подтверждаете приём?"
      )

      inbound_prompt = described_class.new(call_session).send(:transcription_prompt)
      expect(inbound_prompt).to include('Call direction: INBOUND', 'Входящий автоинформатор со стороны звонящего')
    end

    it 'rejects embedded JSON arrays and Unicode-keyed JSON inside utterances while accepting {пауза} speech' do
      service = described_class.new(call_session)
      stub_openrouter_gemini_chat!(service)

      embedded_array = {
        summary: 'Ок.', outcome: 'consultation', topics: [],
        transcript_items: [{ speaker: 'operator', start_sec: 1, text: 'Ответ модели: ["Добрый день","Спасибо"]' }]
      }.to_json
      clean_pause = {
        summary: 'Пациент подтвердил визит.', outcome: 'booked', topics: ['визит'],
        transcript_items: [{ speaker: 'client', start_sec: 2, text: '{пауза} Да, подтверждаю.' }]
      }.to_json

      responses = [
        instance_double(RubyLLM::Message, content: embedded_array),
        instance_double(RubyLLM::Message, content: clean_pause)
      ]
      expect(Llm::Runtime).to(receive(:chat).twice { responses.shift })

      result = service.perform
      expect(result).to eq(success: true, transcript: '[00:02] Клиент: {пауза} Да, подтверждаю.')
      expect(voice_message.reload.content_attributes.dig('data', 'transcript')).to eq('[00:02] Клиент: {пауза} Да, подтверждаю.')
    end

    it 'preserves an existing valid completed transcript when force: true re-transcription fails twice' do
      initial_service = described_class.new(call_session)
      stub_openrouter_gemini_chat!(initial_service)
      valid_payload = {
        summary: 'Первичная запись подтверждена.', outcome: 'booked', topics: ['запись'],
        transcript_items: [{ speaker: 'operator', start_sec: 1, text: 'Добрый день, клиника!' }]
      }.to_json
      expect(Llm::Runtime).to receive(:chat).once.and_return(instance_double(RubyLLM::Message, content: valid_payload))
      expect(initial_service.perform).to include(success: true)

      forced_service = described_class.new(call_session.reload, force: true)
      stub_openrouter_gemini_chat!(forced_service)
      expect(Llm::Runtime).to receive(:chat).twice.and_return(
        instance_double(RubyLLM::Message, content: '{"summary":"truncated')
      )

      forced_result = forced_service.perform
      expect(forced_result).to eq(error: 'Invalid transcript format', error_code: 'invalid_transcript_format', retryable: false)

      tr = call_session.reload.metadata.dig('recording', 'transcription')
      expect(tr).to include(
        'status' => 'completed',
        'text' => '[00:01] Сотрудник: Добрый день, клиника!',
        'summary' => 'Первичная запись подтверждена.',
        'outcome' => 'booked'
      )
      expect(tr['last_error']).to include('error' => 'invalid_transcript_format', 'error_reason' => 'invalid_structured_json')
      expect(voice_message.reload.content_attributes.dig('data', 'transcript')).to eq('[00:01] Сотрудник: Добрый день, клиника!')
    end

    it 'retries native STT when any raw segment contains JSON instead of silently dropping part of stereo dialogue' do
      call_session.update!(
        metadata: call_session.metadata.deep_merge(
          'recording' => { 'channels' => 2, 'layout' => 'dual_channel' }
        )
      )
      allow(Telephony::CallTranscript).to receive(:probe).and_return('channels' => 2, 'duration_seconds' => 10.0)
      allow(Telephony::CallTranscript).to receive(:analyze_audio).and_return(
        'inspected' => true, 'channels' => 2, 'duration_seconds' => 10.0, 'speech_detected' => true,
        'speech_seconds' => 5.0, 'channel_activity' => { '0' => [[0.0, 2.0]], '1' => [[2.0, 5.0]] }
      )
      bad_stt = instance_double(
        RubyLLM::Transcription,
        text: 'Здравствуйте',
        segments: [
          { 'start' => 0.0, 'end' => 1.5, 'text' => 'Здравствуйте' },
          { 'start' => 2.0, 'end' => 4.0, 'text' => '{"segments":[]}' }
        ]
      )
      good_stt = instance_double(
        RubyLLM::Transcription,
        text: 'Здравствуйте Запишите меня',
        segments: [
          { 'start' => 0.0, 'end' => 1.5, 'text' => 'Здравствуйте' },
          { 'start' => 2.0, 'end' => 4.0, 'text' => 'Запишите меня' }
        ]
      )
      attempts = [bad_stt, good_stt]
      expect(Llm::Runtime).to(receive(:transcribe).twice { attempts.shift })
      allow(Llm::Runtime).to receive(:chat).and_return(
        instance_double(
          RubyLLM::Message,
          content: { summary: 'Запись.', outcome: 'booked', topics: ['запись'], transcript_items: [] }.to_json
        )
      )

      result = described_class.new(call_session).perform
      expect(result).to eq(success: true, transcript: "[00:00] Сотрудник: Здравствуйте
[00:02] Клиент: Запишите меня")
    end

    it 'rejects double-encoded JSON utterances after 1 retry without writing raw JSON to message or call session' do
      service = described_class.new(call_session)
      stub_openrouter_gemini_chat!(service)
      double_encoded_turn = "Ответ модели: #{JSON.generate(JSON.generate({ 'текст' => 'Здравствуйте' }))}"
      bad_payload = {
        summary: 'Итог.', outcome: 'other', topics: [],
        transcript_items: [{ speaker: 'operator', start_sec: 1, text: double_encoded_turn }]
      }.to_json
      expect(Llm::Runtime).to receive(:chat).twice.and_return(instance_double(RubyLLM::Message, content: bad_payload))

      result = service.perform
      expect(result).to eq(error: 'Invalid transcript format', error_code: 'invalid_transcript_format', retryable: false)
      expect(voice_message.reload.content_attributes.dig('data', 'transcript')).to be_nil
      expect(call_session.reload.metadata.dig('recording', 'transcription', 'status')).to eq('failed')
    end
  end
end
