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
