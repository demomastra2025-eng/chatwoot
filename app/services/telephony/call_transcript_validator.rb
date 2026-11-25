# frozen_string_literal: true

class Telephony::CallTranscriptValidator
  START_TIMESTAMP_TOLERANCE_SECONDS = 2.0
  END_TIMESTAMP_TOLERANCE_SECONDS = 3.0
  MAX_TURNS_PER_SECOND = 1.5
  MAX_SPEECH_TURNS_PER_SECOND = 2.0
  MAX_WORDS_PER_SECOND = 5.5
  MAX_SPEECH_WORDS_PER_SECOND = 6.5
  INTERVAL_CONSONANT_PADDING_SECONDS = 0.45
  SILENT_CHANNEL_MIN_CALL_SECONDS = 10.0
  SILENT_CHANNEL_SPEECH_MAX_SECONDS = 0.5
  SILENT_CHANNEL_RMS_MAX_DB = -52.0
  SILENT_CHANNEL_VOCAL_PEAK_MIN_DB = -38.0
  SILENT_CHANNEL_VOCAL_RMS_PEAK_MIN_DB = -42.0
  SINGLE_CLICK_CALL_MAX_SECONDS = 180.0
  DEAD_CHANNEL_SPEECH_MAX_SECONDS = 0.05
  DEAD_CHANNEL_RMS_MAX_DB = -55.0
  DEAD_CHANNEL_PEAK_MAX_DB = -50.0
  DEAD_CHANNEL_MIN_TURNS = 2
  DEAD_CHANNEL_MIN_WORDS = 8
  MIN_DIALOGUE_TURNS_PER_PARTY = 3
  MIN_DIALOGUE_WORDS_PER_PARTY = 12

  class << self
    delegate :raw_json_artifact?, :artifact_violation, to: :'Telephony::CallTranscriptSchema'
    delegate :channel_role_for, to: :'Telephony::CallTranscript'
    alias canonical_channel_role channel_role_for

    def physical_violation(parsed = nil, duration_seconds: nil, audio_analysis: nil, channel_roles: nil, **extra)
      parsed ||= extra
      artifact = artifact_violation(parsed)
      return artifact if artifact

      items, text = normalized_content(parsed)
      return if items.empty? && text.blank?

      analysis = inspected_hash(audio_analysis)
      duration = max_positive(analysis&.dig('duration_seconds'), duration_seconds).to_f
      evaluate_physical_rules(items, text, duration, analysis, channel_roles)
    end

    def empty_result(reason:, stats: nil, rejected: false)
      { 'text' => '', 'transcript_items' => [], 'summary' => '', 'outcome' => 'no_answer', 'topics' => [], 'guard_reason' => reason,
        'rejected_reason' => (reason if rejected), 'rejected_stats' => (stats if rejected && stats.present?) }.compact
    end

    def explicit_channel_roles(recording_metadata = nil, direction: 'inbound', **extra)
      map = valid_channel_map(recording_metadata || extra)
      return unless map

      roles = channel_aliases(map).map { |aliases| mapped_role(map, aliases, direction: direction) }
      roles if roles.compact.any? && roles.compact.uniq.size == roles.compact.size
    end

    def channel_role_label(recording_metadata, channel_index, default:, direction: 'inbound')
      map = valid_channel_map(recording_metadata)
      return default unless map

      { 'operator' => 'Operator', 'client' => 'Client' }.fetch(mapped_role(map, channel_aliases(map)[channel_index], direction: direction), default)
    end

    def max_positive(*values)
      values.filter_map { |val| val.to_f if val.to_f.positive? }.max
    end

    def count_words(text)
      text.to_s.scan(/[\p{L}\p{N}]+/).size
    end

    private

    def inspected_hash(audio_analysis)
      audio_analysis if audio_analysis.is_a?(Hash) && audio_analysis['inspected']
    end

    def evaluate_physical_rules(items, text, duration, analysis, channel_roles)
      stats = base_stats(analysis, duration, items, text)
      return violation('no_speech_activity', stats) if analysis && !analysis['speech_detected']

      check_duration_and_density(items, duration, analysis, stats) ||
        check_silent_channel(items, duration, analysis, channel_roles, stats)
    end

    def valid_channel_map(recording_metadata)
      map = recording_metadata.to_h['channel_map']
      map if map.is_a?(Hash) && map.present? && !(map_has_key?(map, '0') && map_has_key?(map, '2'))
    end

    def channel_aliases(map)
      map_has_key?(map, '0') ? [%w[0 channel_1 left FL c0], %w[1 channel_2 right FR c1]] : [%w[1 channel_1 left FL c0], %w[2 channel_2 right FR c1]]
    end

    def map_has_key?(map, key)
      map.key?(key) || map.key?(key.to_sym) || (key.match?(/\A\d+\z/) && map.key?(key.to_i))
    end

    def mapped_role(map, aliases, direction: 'inbound')
      role = aliases.filter_map { |key| map[key] || map[key.to_sym] || (map[key.to_i] if key.match?(/\A\d+\z/)) }.first.to_s
      channel_role_for(role, direction: direction)
    end

    def normalized_content(parsed)
      data = parsed.to_h.stringify_keys
      text = data['text'].to_s.strip
      items = Array(data['transcript_items']).filter_map { |item| Telephony::CallTranscript.normalize_item(item) }
      items = Telephony::CallTranscript.parse_lines(text) if items.empty?
      [items, text]
    end

    def base_stats(analysis, duration, items, text)
      spoken = items.any? ? items.map { |i| i['text'].to_s }.join(' ') : text
      { 'duration_seconds' => (duration.round(2) if duration.positive?), 'speech_seconds' => analysis&.dig('speech_seconds'),
        'items_count' => items.size, 'words_count' => count_words(spoken),
        'max_start_sec' => items.filter_map { |i| i['start_sec']&.to_f }.max }.compact
    end

    def check_duration_and_density(items, duration, analysis, stats)
      return unless duration.positive?
      return violation('timestamp_out_of_bounds', stats) if timestamps_out_of_bounds?(items, duration)
      return violation('impossible_turn_density', stats) if turn_density_exceeded?(items.size, duration, analysis)

      violation('impossible_speech_density', stats) if word_density_exceeded?(stats['words_count'].to_i, duration, analysis)
    end

    def timestamps_out_of_bounds?(items, duration)
      tol = [START_TIMESTAMP_TOLERANCE_SECONDS, duration * 0.02].max
      end_tol = [END_TIMESTAMP_TOLERANCE_SECONDS, duration * 0.02].max
      items.any? { |i| bound_exceeded?(i['start_sec'], duration, tol) || bound_exceeded?(i['end_sec'], duration, end_tol) }
    end

    def bound_exceeded?(raw_sec, duration, tol)
      !raw_sec.nil? && (raw_sec.to_f.negative? || raw_sec.to_f > duration + tol)
    end

    def effective_speech_seconds(duration, analysis)
      return if !analysis || analysis['intervals_truncated'] == true

      raw = analysis['channel_speech_seconds'].to_f
      return if quiet_continuous_mic?(analysis, raw, duration)

      (raw + (analysis['speech_intervals_count'].to_i * INTERVAL_CONSONANT_PADDING_SECONDS)).clamp(0.2, [duration, 0.2].max)
    end

    def quiet_continuous_mic?(analysis, raw_speech, duration)
      raw_speech < duration * 0.25 && Array(analysis['channel_stats']&.values).any? { |c| c['active'] && c['rms_db'].to_f >= -50.0 }
    end

    def turn_density_exceeded?(turns_count, duration, analysis)
      return false if turns_count <= 1
      return true if turns_count > (duration * MAX_TURNS_PER_SECOND).ceil + 2

      eff = effective_speech_seconds(duration, analysis)
      eff ? turns_count > [(eff * MAX_SPEECH_TURNS_PER_SECOND).ceil, analysis['speech_intervals_count'].to_i].max + 3 : false
    end

    def word_density_exceeded?(words_count, duration, analysis)
      return true if words_count > (duration * MAX_WORDS_PER_SECOND).ceil + 6

      eff = effective_speech_seconds(duration, analysis)
      eff ? words_count > (eff * MAX_SPEECH_WORDS_PER_SECOND).ceil + 8 : false
    end

    def check_silent_channel(items, duration, analysis, channel_roles, stats)
      return unless stereo_two_role_dialogue?(items, analysis)

      channels = [analysis.dig('channel_stats', '0'), analysis.dig('channel_stats', '1')]
      return violation('silent_speaker_channel', stats) if one_sided_dialogue_fabricated?(items, channels, duration, analysis)

      violation('silent_speaker_channel', stats) if dead_mapped_channel_spoken?(items, channels, channel_roles)
    end

    def stereo_two_role_dialogue?(items, analysis)
      analysis && analysis['channels'].to_i == 2 &&
        items.any? { |i| i['speaker'] == 'operator' } && items.any? { |i| i['speaker'] == 'client' }
    end

    def one_sided_dialogue_fabricated?(items, channels, duration, analysis)
      channels.any? { |stat| speech_free_channel?(stat, duration, analysis) } &&
        substantial_role_speech?(items, 'operator') && substantial_role_speech?(items, 'client')
    end

    def speech_free_channel?(stat, duration, analysis = nil)
      return false if !stat.is_a?(Hash) || analysis&.dig('intervals_truncated') == true
      return true unless stat['active']

      !sustained_vocal_peaks?(stat, duration) && low_energy_channel?(stat, duration)
    end

    def low_energy_channel?(stat, duration)
      duration >= SILENT_CHANNEL_MIN_CALL_SECONDS &&
        stat['speech_seconds'].to_f < SILENT_CHANNEL_SPEECH_MAX_SECONDS && stat['rms_db'].to_f < SILENT_CHANNEL_RMS_MAX_DB
    end

    def sustained_vocal_peaks?(stat, duration)
      peaks = stat.fetch('rms_peak_db', -300.0).to_f >= SILENT_CHANNEL_VOCAL_RMS_PEAK_MIN_DB ||
              stat.fetch('peak_db', -300.0).to_f >= SILENT_CHANNEL_VOCAL_PEAK_MIN_DB
      peaks && !(duration < SINGLE_CLICK_CALL_MAX_SECONDS && stat['intervals_count'].to_i == 1 && stat['rms_db'].to_f < DEAD_CHANNEL_RMS_MAX_DB)
    end

    def dead_mapped_channel_spoken?(items, channels, channel_roles)
      channels.each_with_index.any? do |stat, idx|
        role = Array(channel_roles)[idx]
        role.present? && physically_dead_channel?(stat) &&
          substantial_role_speech?(items, role, min_turns: DEAD_CHANNEL_MIN_TURNS, min_words: DEAD_CHANNEL_MIN_WORDS)
      end
    end

    def physically_dead_channel?(stat)
      stat.is_a?(Hash) && stat.fetch('peak_db', -300.0).to_f <= DEAD_CHANNEL_PEAK_MAX_DB &&
        stat['rms_db'].to_f <= DEAD_CHANNEL_RMS_MAX_DB && stat['speech_seconds'].to_f <= DEAD_CHANNEL_SPEECH_MAX_SECONDS
    end

    def substantial_role_speech?(items, role, min_turns: MIN_DIALOGUE_TURNS_PER_PARTY, min_words: MIN_DIALOGUE_WORDS_PER_PARTY)
      role_items = items.select { |i| i['speaker'] == role }
      role_items.size >= min_turns && count_words(role_items.map { |i| i['text'].to_s }.join(' ')) >= min_words
    end

    def violation(reason, stats)
      { 'reason' => reason, 'stats' => stats }
    end
  end
end
