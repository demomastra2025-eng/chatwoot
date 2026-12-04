require 'open3'

class Telephony::Autodialer::ClipCache
  Clip = Telephony::Autodialer::Clip
  Client = Telephony::Autodialer::ElevenLabsClient
  WAV_FORMAT = 'wav_pcm16_mono_8000'.freeze
  SYNTHESIS_LOCK_KEY = 'AUTODIALER_CLIP_SYNTHESIS_LOCK::%<account_id>d::%<cache_key>s'.freeze
  SYNTHESIS_LOCK_TTL = 40
  SYNTHESIS_LOCK_WAIT_TIMEOUT = 8.0
  SYNTHESIS_LOCK_POLL_INTERVAL = 0.05
  SYNTHESIS_LOCK_MAX_POLL_INTERVAL = 0.25
  SYNTHESIS_RETRY_AFTER_SECONDS = 5
  REDIS_LOCK_ERRORS = [Redis::BaseError, RedisClient::Error, ConnectionPool::TimeoutError].freeze

  class Unconfigured < StandardError; end

  class SynthesisInProgressError < StandardError
    attr_reader :retry_after

    def initialize(message = 'speech synthesis is already in progress, retry shortly', retry_after: SYNTHESIS_RETRY_AFTER_SECONDS)
      @retry_after = retry_after
      super(message)
    end
  end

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

    with_synthesis_lock(clip.id) do
      current = reload_clip!(clip.id)
      next current if current.ready?

      attach_audio!(clip.id, synthesize_wav)
    end
  end

  private

  def scope
    Clip.where(account_id: @setting.account_id)
  end

  def cache_key
    @cache_key ||= Digest::SHA256.hexdigest([@text, @voice_id, @language, Client::MODEL, Client::FORMAT, WAV_FORMAT].to_json)
  end

  def synthesis_lock_key
    format(SYNTHESIS_LOCK_KEY, account_id: @setting.account_id, cache_key: cache_key)
  end

  def find_or_create_clip!
    Account.transaction do
      Account.lock('FOR KEY SHARE').find(@setting.account_id)
      scope.create_or_find_by!(input_sha256: cache_key) { |row| row.language = @language }
    end
  end

  def reload_clip!(clip_id)
    Clip.uncached { scope.with_attached_audio.find(clip_id) }
  end

  def with_synthesis_lock(clip_id)
    lock_manager = Redis::LockManager.new
    key = synthesis_lock_key
    acquired = acquire_synthesis_lock(lock_manager, key, clip_id)
    return acquired if acquired.is_a?(Clip)

    yield
  ensure
    release_synthesis_lock(lock_manager, key) if acquired == true
  end

  def acquire_synthesis_lock(lock_manager, key, clip_id)
    return true if lock_manager.lock(key, SYNTHESIS_LOCK_TTL)

    wait_for_synthesis_lock(lock_manager, key, clip_id)
  rescue *REDIS_LOCK_ERRORS => e
    Rails.logger.warn("[Autodialer::ClipCache] Redis lock unavailable for #{key}: #{e.class}: #{e.message}")
    false
  end

  def wait_for_synthesis_lock(lock_manager, key, clip_id)
    deadline = monotonic_now + SYNTHESIS_LOCK_WAIT_TIMEOUT
    interval = SYNTHESIS_LOCK_POLL_INTERVAL

    loop do
      current = reload_clip!(clip_id)
      return current if current.ready?
      return true if lock_manager.lock(key, SYNTHESIS_LOCK_TTL)

      remaining = deadline - monotonic_now
      raise SynthesisInProgressError unless remaining.positive?

      sleep([interval, remaining].min)
      interval = [interval * 1.5, SYNTHESIS_LOCK_MAX_POLL_INTERVAL].min
    end
  end

  def release_synthesis_lock(lock_manager, key)
    lock_manager.unlock(key)
  rescue *REDIS_LOCK_ERRORS => e
    Rails.logger.warn("[Autodialer::ClipCache] Failed to release Redis lock #{key}: #{e.class}: #{e.message}")
  end

  def monotonic_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def synthesize_wav
    raw = Client.new.synthesize(text: @text, voice_id: @voice_id, language: @language)
    pcm = resample(raw)
    wav = wav_bytes(pcm)
    { wav: wav, sha256: Digest::SHA256.hexdigest(wav), duration_ms: pcm.bytesize * 500 / Clip::SAMPLE_RATE }
  end

  RollbackGuard = Struct.new(:connection, :cleanup) do
    def trigger_transactional_callbacks?
      true
    end

    def before_committed!; end

    def committed!(**)
      enclosing = connection.current_transaction
      return unless enclosing.open? && !enclosing.state&.finalized?

      enclosing.after_rollback(&cleanup)
      connection.add_transaction_record(self)
    end

    def rolledback!(**)
      cleanup.call
    end
  end

  def attach_audio!(clip_id, audio)
    enclosing = Account.connection.current_transaction
    Account.transaction(requires_new: true) do |transaction|
      Account.lock('FOR KEY SHARE').find(@setting.account_id)
      clip = Clip.uncached { scope.with_attached_audio.lock.find(clip_id) }
      next clip if clip.ready?

      blob = upload_wav_blob!(audio, transaction, enclosing)
      clip.audio.attach(blob)
      clip.update!(sha256: audio[:sha256], duration_ms: audio[:duration_ms])
      clip
    end
  end

  def delete_rolled_back_blob(blob)
    blob.delete
  rescue StandardError => e
    Rails.logger.warn("[Autodialer::ClipCache] Failed to delete rolled-back blob #{blob.key}: #{e.class}: #{e.message}")
  end

  def register_blob_rollback_cleanup(transaction, enclosing, blob)
    deleted = false
    cleanup = lambda do
      next if deleted

      deleted = true
      delete_rolled_back_blob(blob)
    end
    transaction.after_rollback(&cleanup)
    enclosing.after_rollback(&cleanup) if enclosing.open? && !enclosing.state&.finalized?
    Account.connection.add_transaction_record(RollbackGuard.new(Account.connection, cleanup))
  end

  def upload_wav_blob!(audio, transaction, enclosing)
    io = StringIO.new(audio[:wav])
    blob = ActiveStorage::Blob.build_after_unfurling(
      io: io, filename: "#{audio[:sha256]}.wav", content_type: 'audio/wav', identify: false
    )
    register_blob_rollback_cleanup(transaction, enclosing, blob)
    blob.save!
    io.rewind
    blob.upload_without_unfurling(io)
    blob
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
