# frozen_string_literal: true

class Telephony::AudioActivityAnalyzer
  SPEECH_NOISE_THRESHOLD_DB = -46.0
  SILENCE_MIN_DURATION_SECONDS = 0.12
  MIN_SPEECH_SECONDS = 0.12
  RAW_SPAN_MIN_SECONDS = 0.04
  INTER_SYLLABLE_GAP_SECONDS = 0.25
  MIN_PEAK_DB = -44.0
  MIN_RMS_PEAK_DB = -48.0
  MIN_RMS_DB = -50.0
  MIN_CALL_DURATION_SECONDS = 0.2
  SILENCE_FALLBACK_DB = -300.0
  PROMPT_INTERVALS_LIMIT = 40

  class << self
    def analyze(path, duration_seconds: nil, timeout_seconds: Telephony::SafeMediaSubprocess::DEFAULT_TIMEOUT_SECONDS)
      ffmpeg = Llm::OpenRouterAudioInput.ffmpeg_path
      return {} if ffmpeg.blank? || !File.file?(path.to_s)

      filter = "silencedetect=noise=#{SPEECH_NOISE_THRESHOLD_DB.to_i}dB:d=#{SILENCE_MIN_DURATION_SECONDS}:mono=1,astats=reset=0"
      # ffmpeg -i takes a URL spec rather than --; file: blocks both leading-dash flags and network protocols.
      _stdout, stderr, status = Telephony::SafeMediaSubprocess.run(
        ffmpeg, '-nostdin', '-hide_banner', '-nostats', '-loglevel', 'info',
        '-i', "file:#{File.expand_path(path.to_s)}", '-af', filter, '-f', 'null', '-', timeout_seconds: timeout_seconds
      )
      status&.success? ? build_analysis(stderr.to_s, duration_seconds) : {}
    end

    private

    def build_analysis(stderr, fallback_duration)
      astats = parse_astats(stderr)
      duration = resolve_decoded_duration(astats, stderr, fallback_duration)
      channels_count = [astats['channels_count'].to_i, 1].max
      bundle = build_channels(stderr, astats['channels'], channels_count, duration)
      assemble_payload(astats['overall'] || {}, channels_count, duration, bundle)
    end

    def assemble_payload(overall, channels_count, duration, bundle)
      channel_stats = bundle[:stats]
      max_rms_peak = channel_stats.values.filter_map { |c| c['rms_peak_db'] }.max || overall.fetch('rms_peak_db', SILENCE_FALLBACK_DB)
      {
        'inspected' => true, 'channels' => channels_count, 'duration_seconds' => duration,
        'speech_detected' => channel_stats.values.any? { |c| c['active'] }, 'speech_seconds' => bundle[:speech_seconds],
        'channel_speech_seconds' => channel_stats.values.sum { |c| c['speech_seconds'].to_f }.round(2),
        'speech_intervals_count' => channel_stats.values.sum { |c| c['intervals_count'].to_i },
        'peak_db' => overall.fetch('peak_db', SILENCE_FALLBACK_DB), 'rms_db' => overall.fetch('rms_db', SILENCE_FALLBACK_DB),
        'rms_peak_db' => max_rms_peak, 'channel_stats' => channel_stats, 'channel_activity' => bundle[:activity]
      }
    end

    def build_channels(stderr, raw_channels, channels_count, duration)
      stats = {}
      activity = {}
      active_intervals = []
      channels_count.times do |idx|
        ch = idx.to_s
        ch_data = raw_channels.fetch(ch, {})
        all_intervals = active_intervals_for_channel(stderr, ch, duration)
        raw_speech = all_intervals.sum { |s, e| [e - s, 0.0].max }.round(2)
        active = channel_speech_active?(ch_data, duration, raw_speech)
        active_intervals.concat(all_intervals) if active
        activity[ch] = active ? all_intervals.first(PROMPT_INTERVALS_LIMIT) : []
        stats[ch] = channel_stat_entry(ch_data, active ? raw_speech : 0.0, active ? all_intervals.size : 0, active)
      end
      { stats: stats, activity: activity, speech_seconds: merged_speech_seconds(active_intervals) }
    end

    def channel_stat_entry(ch_data, speech_seconds, intervals_count, active)
      {
        'peak_db' => ch_data.fetch('peak_db', SILENCE_FALLBACK_DB), 'rms_db' => ch_data.fetch('rms_db', SILENCE_FALLBACK_DB),
        'rms_peak_db' => ch_data.fetch('rms_peak_db', SILENCE_FALLBACK_DB),
        'speech_seconds' => speech_seconds, 'intervals_count' => intervals_count, 'active' => active
      }
    end

    def channel_speech_active?(ch_data, duration, raw_speech)
      return false if duration < MIN_CALL_DURATION_SECONDS

      peak_db = ch_data.fetch('peak_db', SILENCE_FALLBACK_DB)
      rms_peak_db = ch_data.fetch('rms_peak_db', SILENCE_FALLBACK_DB)
      rms_db = ch_data.fetch('rms_db', SILENCE_FALLBACK_DB)
      (raw_speech >= MIN_SPEECH_SECONDS && peak_db >= MIN_PEAK_DB) || rms_peak_db >= MIN_RMS_PEAK_DB || rms_db >= MIN_RMS_DB
    end

    def parse_astats(stderr)
      meta = { 'channels' => {}, 'overall' => {}, 'channels_count' => 0 }
      current = nil
      stderr.each_line do |line|
        current = next_astats_section(line, meta, current)
        record_metric(line, current, meta)
      end
      meta['sample_rate'] = stderr[/Audio:\s*[^,\n]+,\s*(\d+)\s*Hz/, 1]&.to_i
      meta
    end

    def next_astats_section(line, meta, current)
      if (match = line.match(/\[Parsed_astats[^\]]*\]\s*Channel:\s*(\d+)/))
        idx = (match[1].to_i - 1).to_s
        meta['channels_count'] = [meta['channels_count'], match[1].to_i].max
        meta['channels'][idx] ||= {}
      elsif line.match?(/\[Parsed_astats[^\]]*\]\s*Overall\b/)
        meta['overall']
      else
        current
      end
    end

    def record_metric(line, current, meta)
      if (samples = line[/\[Parsed_astats[^\]]*\]\s*Number of samples:\s*(\d+)/, 1])
        meta['samples'] = samples.to_i
      elsif current && (metric = line.match(/\[Parsed_astats[^\]]*\]\s*(Peak level dB|RMS level dB|RMS peak dB):\s*(\S+)/))
        key = { 'Peak level dB' => 'peak_db', 'RMS level dB' => 'rms_db', 'RMS peak dB' => 'rms_peak_db' }.fetch(metric[1])
        current[key] = parse_db_value(metric[2])
      end
    end

    def parse_db_value(raw)
      text = raw.to_s.strip
      return SILENCE_FALLBACK_DB if text.blank? || text.include?('inf') || text.include?('nan')

      value = Float(text)
      value.finite? ? value.round(2) : SILENCE_FALLBACK_DB
    rescue ArgumentError
      SILENCE_FALLBACK_DB
    end

    def resolve_decoded_duration(astats, stderr, fallback_duration)
      [sample_duration(astats), positive_duration(fallback_duration), header_duration(stderr)].compact.max || 0.0
    end

    def sample_duration(astats)
      samples = astats['samples']
      rate = astats['sample_rate'].to_i
      (samples.to_f / rate).round(3) if samples.is_a?(Integer) && rate.positive?
    end

    def positive_duration(value)
      num = value.to_f
      num.round(3) if num.positive?
    end

    def header_duration(stderr)
      match = stderr.match(/Duration:\s*(\d+):(\d+):([\d.]+)/)
      return unless match

      val = ((match[1].to_i * 3600) + (match[2].to_i * 60) + match[3].to_f).round(3)
      val if val.positive?
    end

    def active_intervals_for_channel(stderr, channel, duration)
      spans = raw_voiced_spans(stderr, channel, duration)
      merge_adjacent_spans(spans, INTER_SYLLABLE_GAP_SECONDS).filter_map do |s, e|
        [s.round(2), e.round(2)] if e - s >= MIN_SPEECH_SECONDS
      end
    end

    def raw_voiced_spans(stderr, channel, duration)
      cursor = 0.0
      spans = []
      events_for_channel(stderr, channel).each do |kind, raw_time|
        time = raw_time.to_f.clamp(0.0, duration)
        kind == 'start' ? (spans << [cursor, time] if time - cursor >= RAW_SPAN_MIN_SECONDS) : (cursor = time)
      end
      spans << [cursor, duration] if duration - cursor >= RAW_SPAN_MIN_SECONDS
      spans
    end

    def merge_adjacent_spans(spans, max_gap)
      spans.each_with_object([]) do |(s, e), acc|
        acc.empty? || s - acc.last[1] > max_gap ? acc << [s, e] : acc.last[1] = [acc.last[1], e].max
      end
    end

    def events_for_channel(stderr, channel)
      stderr.scan(/\[silencedetect[^\]]*\]\s*(?:channel:\s*(\d+)\s*\|\s*)?silence_(start|end):\s*(-?[\d.]+)/).filter_map do |ch, kind, time|
        [kind, time] if (ch || '0') == channel
      end
    end

    def merged_speech_seconds(intervals)
      merge_adjacent_spans(intervals.sort_by(&:first), 0.0).sum { |s, e| [e - s, 0.0].max }.round(2)
    end
  end
end
