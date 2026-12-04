require 'open3'

class Telephony::Autodialer::ClipCache
  Clip = Telephony::Autodialer::Clip
  Client = Telephony::Autodialer::ElevenLabsClient
  WAV_FORMAT = 'wav_pcm16_mono_8000'.freeze

  class Unconfigured < StandardError; end

  def initialize(setting, language)
    raise ArgumentError, 'language must be ru or kk' unless Telephony::Autodialer::Setting::LANGUAGES.include?(language)

    @setting = setting
    @language = language
    @text = setting.public_send("script_template_#{language}").to_s.strip
    @voice_id = setting.public_send("voice_id_#{language}").to_s.strip
  end

  def configured?
    @text.present? && @voice_id.present?
  end

  def cached
    return unless configured?

    scope.with_attached_audio.find_by(input_sha256: cache_key)
  end

  def fetch!
    raise Unconfigured, 'set a voice and a static script for this language' unless configured?

    clip = find_or_create_clip!
    return clip if clip.ready?

    attach_audio!(clip.id, synthesize_wav)
  end

  private

  def scope
    Clip.where(account_id: @setting.account_id)
  end

  def cache_key
    @cache_key ||= Digest::SHA256.hexdigest([@text, @voice_id, @language, Client::MODEL, Client::FORMAT, WAV_FORMAT].to_json)
  end

  def find_or_create_clip!
    Account.transaction do
      Account.lock('FOR KEY SHARE').find(@setting.account_id)
      scope.create_or_find_by!(input_sha256: cache_key) { |row| row.language = @language }
    end
  end

  def synthesize_wav
    raw = Client.new.synthesize(text: @text, voice_id: @voice_id, language: @language)
    pcm = resample(raw)
    wav = wav_bytes(pcm)
    { wav: wav, sha256: Digest::SHA256.hexdigest(wav), duration_ms: pcm.bytesize * 500 / Clip::SAMPLE_RATE }
  end

  def attach_audio!(clip_id, audio)
    blob = nil
    Account.transaction do
      Account.lock('FOR KEY SHARE').find(@setting.account_id)
      clip = scope.lock.find(clip_id)
      next clip if clip.ready?

      blob = upload_wav_blob!(audio)
      clip.audio.attach(blob)
      clip.update!(sha256: audio[:sha256], duration_ms: audio[:duration_ms])
      clip
    end
  rescue StandardError
    blob&.delete
    raise
  end

  def upload_wav_blob!(audio)
    ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new(audio[:wav]), filename: "#{audio[:sha256]}.wav", content_type: 'audio/wav', identify: false
    )
  end

  def resample(raw)
    pcm, _error, status = Open3.capture3(
      'ffmpeg', '-hide_banner', '-loglevel', 'error', '-f', 's16le', '-ar', Client::INPUT_RATE.to_s, '-ac', '1',
      '-i', 'pipe:0', '-f', 's16le', '-ar', Clip::SAMPLE_RATE.to_s, '-ac', '1', 'pipe:1',
      stdin_data: raw, binmode: true
    )
    raise Client::Error, 'invalid WAV conversion' unless status.success? && pcm.bytesize.positive? && pcm.bytesize.even?

    pcm
  rescue Errno::ENOENT
    raise Client::Error, 'audio converter is unavailable'
  end

  def wav_bytes(pcm)
    rate = Clip::SAMPLE_RATE
    size = pcm.bytesize
    header = ['RIFF', size + 36, 'WAVE', 'fmt ', 16, 1, 1, rate, rate * 2, 2, 16, 'data', size]
    header.pack('a4Va4a4VvvVVvva4V') + pcm
  end
end
