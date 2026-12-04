require 'rails_helper'

RSpec.describe Telephony::Autodialer::ClipCache do
  let(:setting) do
    create(:telephony_autodialer_setting, voice_id_ru: 'VoiceRU', voice_id_kk: 'VoiceKK', script_template_ru: 'Тест.', script_template_kk: 'Сынақ.')
  end
  let(:pcm) { [0, 1000, 0, -1000].pack('s<*') * 4000 }

  around { |example| with_modified_env('AUTODIALER_ELEVENLABS_API_KEY' => 'synthetic') { example.run } }

  it 'stores and reuses both clips by the static text, language and voice' do
    ru = speech_stub('VoiceRU', 'ru', 'Тест.')
    kk = speech_stub('VoiceKK', 'kk', 'Сынақ.')
    ru_clip = described_class.new(setting, 'ru').fetch!
    kk_clip = described_class.new(setting, 'kk').fetch!

    expect(ru_clip).to be_ready
    expect(kk_clip).to be_ready
    expect(ru_clip.input_sha256).not_to eq(kk_clip.input_sha256)
    expect(described_class.new(setting, 'ru').fetch!).to eq(ru_clip)
    expect(described_class.new(setting, 'kk').cached).to eq(kk_clip)
    expect(ru).to have_been_requested.once
    expect(kk).to have_been_requested.once
    check_wav(ru_clip)
  end

  it 'invalidates a clip when either the text or the voice changes' do
    speech_stub('VoiceRU', 'ru', 'Тест.')
    clip = described_class.new(setting, 'ru').fetch!
    setting.update!(voice_id_ru: 'OtherRU')
    expect(described_class.new(setting, 'ru').cached).to be_nil

    speech_stub('OtherRU', 'ru', 'Тест.')
    changed = described_class.new(setting, 'ru').fetch!
    expect(changed.input_sha256).not_to eq(clip.input_sha256)
    setting.update!(script_template_ru: 'Другой текст.')
    expect(described_class.new(setting, 'ru').cached).to be_nil
  end

  it 'refuses a rate-limited synthesis without attaching an invalid clip' do
    response = stub_request(:post, 'https://api.elevenlabs.io/v1/text-to-speech/VoiceRU?output_format=pcm_16000').to_return(status: 429)
    cache = described_class.new(setting, 'ru')
    expect { cache.fetch! }.to raise_error(Telephony::Autodialer::ElevenLabsClient::Error, /429/)
    expect(cache.cached).not_to be_ready
    expect(response).to have_been_requested.once
  end

  it 'deletes the uploaded WAV file and leaves zero orphan blobs when attach_audio! rolls back before commit' do
    speech_stub('VoiceRU', 'ru', 'Тест.')
    blobs_before = ActiveStorage::Blob.count
    attachments_before = ActiveStorage::Attachment.where(record_type: 'Telephony::Autodialer::Clip').count
    uploaded_blob = capture_uploaded_blob
    fail_clip_metadata_update(ActiveRecord::StatementInvalid.new('db failure'))

    cache = described_class.new(setting, 'ru')
    expect { cache.fetch! }.to raise_error(ActiveRecord::StatementInvalid, /db failure/)
    expect(uploaded_blob.call.service.exist?(uploaded_blob.call.key)).to be(false)
    expect(ActiveStorage::Blob.count).to eq(blobs_before)
    expect(ActiveStorage::Attachment.where(record_type: 'Telephony::Autodialer::Clip').count).to eq(attachments_before)
    expect(cache.cached).not_to be_ready
  end

  it 'deletes the uploaded WAV file when attach_audio! hits ActiveRecord::Rollback' do
    speech_stub('VoiceRU', 'ru', 'Тест.')
    blobs_before = ActiveStorage::Blob.count
    uploaded_blob = capture_uploaded_blob
    fail_clip_metadata_update(ActiveRecord::Rollback.new)

    cache = described_class.new(setting, 'ru')
    expect(cache.fetch!).to be_nil
    expect(uploaded_blob.call.service.exist?(uploaded_blob.call.key)).to be(false)
    expect(ActiveStorage::Blob.count).to eq(blobs_before)
    expect(cache.cached).not_to be_ready
  end

  [true, false].each do |joinable|
    it "deletes the uploaded WAV file and leaves zero orphans when an outer joinable: #{joinable} transaction rolls back" do
      speech_stub('VoiceRU', 'ru', 'Тест.')
      blobs_before = ActiveStorage::Blob.count
      attachments_before = ActiveStorage::Attachment.where(record_type: 'Telephony::Autodialer::Clip').count
      uploaded_blob = capture_uploaded_blob
      cache = described_class.new(setting, 'ru')

      Account.transaction(joinable: joinable) do
        clip = cache.fetch!
        expect(clip).to be_ready
        raise ActiveRecord::Rollback
      end

      expect(uploaded_blob.call.service.exist?(uploaded_blob.call.key)).to be(false)
      expect(ActiveStorage::Blob.count).to eq(blobs_before)
      expect(ActiveStorage::Attachment.where(record_type: 'Telephony::Autodialer::Clip').count).to eq(attachments_before)
      expect(cache.cached).to be_nil
      expect(Redis::Alfred.get(cache.send(:synthesis_lock_key))).to be_nil
    end
  end

  it 'deletes the uploaded WAV file when a nested transaction inside a joinable: false transaction rolls back' do
    speech_stub('VoiceRU', 'ru', 'Тест.')
    blobs_before = ActiveStorage::Blob.count
    uploaded_blob = capture_uploaded_blob
    cache = described_class.new(setting, 'ru')

    Account.transaction(joinable: false) do
      Account.transaction(joinable: true) do
        expect(cache.fetch!).to be_ready
      end
      raise ActiveRecord::Rollback
    end

    expect(uploaded_blob.call.service.exist?(uploaded_blob.call.key)).to be(false)
    expect(ActiveStorage::Blob.count).to eq(blobs_before)
    expect(cache.cached).to be_nil
  end

  it 'preserves the uploaded WAV file when an outer joinable: false transaction commits' do
    speech_stub('VoiceRU', 'ru', 'Тест.')
    uploaded_blob = capture_uploaded_blob
    cache = described_class.new(setting, 'ru')

    Account.transaction(joinable: false) do
      expect(cache.fetch!).to be_ready
    end

    expect(uploaded_blob.call.service.exist?(uploaded_blob.call.key)).to be(true)
    expect(cache.cached).to be_ready
    check_wav(cache.cached)
  end

  it 'deletes the uploaded WAV file and leaves zero orphans when analyze_later raises Redis error inside an outer joinable: false rollback' do
    speech_stub('VoiceRU', 'ru', 'Тест.')
    blobs_before = ActiveStorage::Blob.count
    attachments_before = ActiveStorage::Attachment.where(record_type: 'Telephony::Autodialer::Clip').count
    uploaded_blob = capture_uploaded_blob(analyze_later_error: Redis::CannotConnectError.new('redis down'))
    cache = described_class.new(setting, 'ru')

    expect do
      Account.transaction(joinable: false) do
        cache.fetch!
      end
    end.to raise_error(Redis::CannotConnectError, /redis down/)

    expect(uploaded_blob.call.service.exist?(uploaded_blob.call.key)).to be(false)
    expect(ActiveStorage::Blob.count).to eq(blobs_before)
    expect(ActiveStorage::Attachment.where(record_type: 'Telephony::Autodialer::Clip').count).to eq(attachments_before)
    expect(cache.cached).to be_nil
    expect(Redis::Alfred.get(cache.send(:synthesis_lock_key))).to be_nil
  end

  it 'deletes the uploaded WAV file when analyze_later raises Redis error inside a joinable: true transaction nested in joinable: false' do
    speech_stub('VoiceRU', 'ru', 'Тест.')
    blobs_before = ActiveStorage::Blob.count
    attachments_before = ActiveStorage::Attachment.where(record_type: 'Telephony::Autodialer::Clip').count
    uploaded_blob = capture_uploaded_blob(analyze_later_error: Redis::CannotConnectError.new('redis down'))
    cache = described_class.new(setting, 'ru')

    expect do
      Account.transaction(joinable: false) do
        Account.transaction(joinable: true) do
          cache.fetch!
        end
      end
    end.to raise_error(Redis::CannotConnectError, /redis down/)

    expect(uploaded_blob.call.service.exist?(uploaded_blob.call.key)).to be(false)
    expect(ActiveStorage::Blob.count).to eq(blobs_before)
    expect(ActiveStorage::Attachment.where(record_type: 'Telephony::Autodialer::Clip').count).to eq(attachments_before)
    expect(cache.cached).to be_nil
    expect(Redis::Alfred.get(cache.send(:synthesis_lock_key))).to be_nil
  end

  it 'deletes the uploaded WAV file and leaves zero orphan blobs when storage upload raises IOError after writing bytes' do
    speech_stub('VoiceRU', 'ru', 'Тест.')
    blobs_before = ActiveStorage::Blob.count
    attachments_before = ActiveStorage::Attachment.where(record_type: 'Telephony::Autodialer::Clip').count
    uploaded_blob = capture_uploaded_blob
    wrote_before_failure = false

    allow(ActiveStorage::Blob.service).to receive(:upload).and_wrap_original do |original, key, io, **kwargs|
      original.call(key, io, **kwargs)
      wrote_before_failure = ActiveStorage::Blob.service.exist?(key)
      raise IOError, 'storage upload confirmation failed'
    end

    cache = described_class.new(setting, 'ru')
    expect { cache.fetch! }.to raise_error(IOError, /storage upload confirmation failed/)
    expect(wrote_before_failure).to be(true)
    expect(uploaded_blob.call.service.exist?(uploaded_blob.call.key)).to be(false)
    expect(ActiveStorage::Blob.count).to eq(blobs_before)
    expect(ActiveStorage::Attachment.where(record_type: 'Telephony::Autodialer::Clip').count).to eq(attachments_before)
    expect(cache.cached).not_to be_ready
  end

  it 'leaves clear headroom between synthesis lock wait timeout and default Rack::Timeout service timeout' do
    default_service_timeout = with_modified_env('RACK_TIMEOUT_SERVICE_TIMEOUT' => nil) do
      Rack::Timeout.new(->(_) { [200, {}, []] }).service_timeout
    end

    expect(default_service_timeout).to eq(15)
    expect(described_class::SYNTHESIS_LOCK_WAIT_TIMEOUT).to be <= 10.0
    expect(described_class::SYNTHESIS_LOCK_WAIT_TIMEOUT).to be < default_service_timeout - 4.0
  end

  it 'raises SynthesisInProgressError without calling ElevenLabs when waiting times out on a live Redis lock' do
    stub_const("#{described_class}::SYNTHESIS_LOCK_WAIT_TIMEOUT", 0.15)
    speech = speech_stub('VoiceRU', 'ru', 'Тест.')
    cache = described_class.new(setting, 'ru')
    lock_key = cache.send(:synthesis_lock_key)
    Redis::Alfred.set(lock_key, 'active-owner-token', ex: 60)

    expect { cache.fetch! }.to raise_error(described_class::SynthesisInProgressError) do |error|
      expect(error.retry_after).to eq(described_class::SYNTHESIS_RETRY_AFTER_SECONDS)
    end
    expect(speech).not_to have_been_requested
    expect(Redis::Alfred.get(lock_key)).to eq('active-owner-token')
  ensure
    Redis::Alfred.delete(lock_key) if lock_key
  end

  it 'degrades gracefully and synthesizes the clip when Redis locking is unavailable' do
    speech = speech_stub('VoiceRU', 'ru', 'Тест.')
    allow(Redis::LockManager).to receive(:new).and_wrap_original do |original|
      manager = original.call
      allow(manager).to receive(:lock).and_raise(RedisClient::CannotConnectError, 'redis down')
      manager
    end

    clip = described_class.new(setting, 'ru').fetch!
    expect(clip).to be_ready
    expect(speech).to have_been_requested.once
    check_wav(clip)
  end

  it 'does not release a successor lock owned by another token after lease replacement' do
    speech_stub('VoiceRU', 'ru', 'Тест.')
    cache = described_class.new(setting, 'ru')
    lock_key = cache.send(:synthesis_lock_key)

    allow(Telephony::Autodialer::ElevenLabsClient).to receive(:new).and_wrap_original do |original|
      client = original.call
      allow(client).to receive(:synthesize).and_wrap_original do |synthesize, **kwargs|
        Redis::Alfred.set(lock_key, 'successor-owner-token', ex: 60)
        synthesize.call(**kwargs)
      end
      client
    end

    clip = cache.fetch!
    expect(clip).to be_ready
    expect(Redis::Alfred.get(lock_key)).to eq('successor-owner-token')
  ensure
    Redis::Alfred.delete(lock_key) if lock_key
  end

  def capture_uploaded_blob(analyze_later_error: nil)
    captured = nil
    allow(ActiveStorage::Blob).to receive(:build_after_unfurling).and_wrap_original do |original, **kwargs|
      captured = original.call(**kwargs)
      allow(captured).to receive(:analyze_later).and_raise(analyze_later_error) if analyze_later_error
      captured
    end
    -> { captured }
  end

  def fail_clip_metadata_update(error)
    allow(Telephony::Autodialer::Clip).to receive(:uncached).and_wrap_original do |original, &block|
      clip = original.call(&block)
      allow(clip).to receive(:update!).and_raise(error)
      clip
    end
  end

  def speech_stub(voice, language, text)
    stub_request(:post, "https://api.elevenlabs.io/v1/text-to-speech/#{voice}?output_format=pcm_16000")
      .with(body: { model_id: 'eleven_v3', text: text, language_code: language }, headers: { 'xi-api-key' => 'synthetic' })
      .to_return(status: 200, body: pcm)
  end

  def check_wav(clip)
    bytes = clip.wav_bytes
    expect(bytes.unpack('a4Va4a4VvvVVvva4V')).to eq(
      ['RIFF', bytes.bytesize - 8, 'WAVE', 'fmt ', 16, 1, 1, 8000, 16_000, 2, 16, 'data', bytes.bytesize - 44]
    )
    expect(clip.metadata).to include(duration_ms: 1000, sha256: Digest::SHA256.hexdigest(bytes), sample_rate: 8000)
  end
end
