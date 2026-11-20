# frozen_string_literal: true

require 'open3'

class Llm::OpenRouterAudioInput
  CHAT_INPUT_FORMATS = %w[mp3 wav].freeze
  TRANSCRIPTION_INPUT_FORMATS = %w[mp3 wav flac m4a ogg aac].freeze
  FORMAT_ALIASES = {
    'mpeg' => 'mp3',
    'mpga' => 'mp3',
    'x-m4a' => 'm4a',
    'x-wav' => 'wav',
    'wave' => 'wav',
    'oga' => 'ogg',
    'opus' => 'ogg'
  }.freeze

  NormalizationError = Class.new(StandardError)

  class << self
    def normalize_for_chat(file_path, logger_context: {})
      normalize(file_path, allowed_formats: CHAT_INPUT_FORMATS, logger_context: logger_context)
    end

    def normalize_for_transcription(file_path, logger_context: {})
      normalize(file_path, allowed_formats: TRANSCRIPTION_INPUT_FORMATS, logger_context: logger_context)
    end

    def format_for(file_path)
      normalized_format(attachment_format(file_path).presence || extension_format(file_path))
    end

    def ffmpeg_path
      ENV.fetch('AUDIO_TRANSCODER_FFMPEG_PATH', nil).presence || system_ffmpeg_path
    end

    private

    def normalize(file_path, allowed_formats:, logger_context:)
      return file_path if format_for(file_path).in?(allowed_formats)

      transcode_to_wav(file_path, logger_context: logger_context)
    end

    def attachment_format(file_path)
      RubyLLM::Attachment.new(file_path).format
    rescue StandardError
      nil
    end

    def extension_format(file_path)
      File.extname(file_path.to_s).delete_prefix('.').downcase
    end

    def normalized_format(value)
      format = value.to_s.downcase.delete_prefix('.')
      FORMAT_ALIASES.fetch(format, format)
    end

    def transcode_to_wav(source_file_path, logger_context:)
      destination_file_path = "#{source_file_path}.openrouter.wav"
      succeeded = false
      ffmpeg = require_ffmpeg!
      probe = Telephony::CallTranscript.probe(source_file_path)
      stdout, stderr, status = run_wav_transcode(ffmpeg, source_file_path, destination_file_path, probe)
      if status&.success? && File.size?(destination_file_path)
        succeeded = true
        Rails.logger.info("OpenRouter audio input normalized #{formatted_context(logger_context)} output_format=wav")
        return destination_file_path
      end

      Rails.logger.warn("OpenRouter audio input normalization failed #{formatted_context(logger_context)} stderr=#{stderr.presence || stdout}")
      raise NormalizationError, 'Audio transcription normalization failed'
    ensure
      FileUtils.rm_f(destination_file_path) unless succeeded
    end

    def require_ffmpeg!
      ffmpeg_path.presence || raise(NormalizationError, 'Audio transcription converter ffmpeg is not available for OpenRouter audio input')
    end

    def run_wav_transcode(ffmpeg, source_file_path, destination_file_path, probe)
      channel_options = probe['channels'] == 2 ? ['-ac', '2'] : []
      known_duration = probe['duration_seconds'].to_f
      effective_timeout = known_duration.positive? ? ((known_duration * 0.05) + 30.0).clamp(30.0, 180.0) : 120.0
      Telephony::SafeMediaSubprocess.run(
        ffmpeg, '-y', '-nostdin', '-hide_banner', '-loglevel', 'error',
        '-i', "file:#{File.expand_path(source_file_path.to_s)}",
        '-vn', '-ar', '16000', *channel_options, '-c:a', 'pcm_s16le',
        '-f', 'wav', "file:#{File.expand_path(destination_file_path)}",
        timeout_seconds: effective_timeout
      )
    end

    def allowed_cpus
      raw = File.readable?('/proc/self/status') ? File.read('/proc/self/status')[/^Cpus_allowed_list:\s*(\S+)/, 1] : nil
      cpus = raw.to_s.split(',').flat_map { |range| expand_cpu_range(range) }
      cpus.empty? ? (0...[Etc.nprocessors, 1].max).to_a : cpus
    rescue SystemCallError
      (0...[Etc.nprocessors, 1].max).to_a
    end

    def expand_cpu_range(range)
      first, last = range.split('-').map(&:to_i)
      last ? (first..last).to_a : [first]
    end

    def system_ffmpeg_path
      ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).map { |path| File.join(path, 'ffmpeg') }.find { |path| File.executable?(path) }
    end

    def formatted_context(context)
      context.to_h.compact.map { |key, value| "#{key}=#{value}" }.join(' ')
    end
  end

  # Pinning ffmpeg 6.1 to one allowed vCPU eliminates KVM cross-core futex ping-pong on 20-24 ms Opus/MP3 packets.
  def self.pin_ffmpeg_args(cmd)
    return cmd unless File.basename(cmd.first.to_s) == 'ffmpeg' && File.executable?('/usr/bin/taskset')

    cpus = allowed_cpus
    ['/usr/bin/taskset', '-c', cpus[(Process.pid + Thread.current.object_id) % cpus.size].to_s, *cmd]
  end
end
