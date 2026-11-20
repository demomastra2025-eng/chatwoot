# frozen_string_literal: true

class Telephony::CallTranscriptValidator
  START_TIMESTAMP_TOLERANCE_SECONDS = 2.0
  END_TIMESTAMP_TOLERANCE_SECONDS = 3.0
  MAX_TURNS_PER_SECOND = 1.5
  MAX_SPEECH_TURNS_PER_SECOND = 2.0
  MAX_WORDS_PER_SECOND = 5.5
  MAX_SPEECH_WORDS_PER_SECOND = 6.5

  class << self
    def physical_violation(parsed, duration_seconds: nil, audio_analysis: nil, channel_roles: nil)
      items, text = normalized_content(parsed)
      return if items.empty? && text.blank?

      analysis = inspected_analysis(audio_analysis)
      duration = resolved_duration(analysis, duration_seconds)
      stats = base_stats(analysis, duration, items, text)
      return violation('no_speech_activity', stats) if analysis && !analysis['speech_detected']

      check_duration_and_density(items, duration, analysis, stats) || check_silent_channel(items, analysis, channel_roles, stats)
    end

    def empty_result(reason:, stats: nil, rejected: false)
      payload = {
        'text' => '', 'transcript_items' => [], 'summary' => '',
        'outcome' => 'no_answer', 'topics' => [], 'guard_reason' => reason
      }
      payload['rejected_reason'] = reason if rejected
      payload['rejected_stats'] = stats if rejected && stats.present?
      payload
    end

    def explicit_channel_roles(recording_metadata)
      map = recording_metadata.to_h['channel_map']
      return unless map.is_a?(Hash) && map.present?

      [mapped_role(map, %w[channel_1 left FL c0 1]), mapped_role(map, %w[channel_2 right FR c1 2])]
    end

    def count_words(text)
      text.to_s.scan(/[\p{L}\p{N}]+/).size
    end

    private

    def inspected_analysis(audio_analysis)
      audio_analysis if audio_analysis.is_a?(Hash) && audio_analysis['inspected']
    end

    def resolved_duration(analysis, duration_seconds)
      (analysis&.dig('duration_seconds') || duration_seconds).to_f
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
      {
        'duration_seconds' => (duration.round(2) if duration.positive?),
        'speech_seconds' => analysis&.dig('speech_seconds'),
        'items_count' => items.size, 'words_count' => count_words(spoken),
        'max_start_sec' => items.filter_map { |i| i['start_sec']&.to_f }.max
      }.compact
    end

    def check_duration_and_density(items, duration, analysis, stats)
      return unless duration.positive?

      return violation('timestamp_out_of_bounds', stats) if timestamps_out_of_bounds?(items, duration)
      return violation('impossible_turn_density', stats) if turn_density_exceeded?(items.size, duration, analysis)

      violation('impossible_speech_density', stats) if word_density_exceeded?(stats['words_count'].to_i, duration, analysis)
    end

    def timestamps_out_of_bounds?(items, duration)
      items.any? { |item| item_timestamp_out_of_bounds?(item, duration) }
    end

    def item_timestamp_out_of_bounds?(item, duration)
      start_out_of_bounds?(item['start_sec'], duration) || end_out_of_bounds?(item['end_sec'], duration)
    end

    def start_out_of_bounds?(raw_start, duration)
      return false if raw_start.nil?

      sec = raw_start.to_f
      sec.negative? || sec > duration + START_TIMESTAMP_TOLERANCE_SECONDS
    end

    def end_out_of_bounds?(raw_end, duration)
      !raw_end.nil? && raw_end.to_f > duration + END_TIMESTAMP_TOLERANCE_SECONDS
    end

    def turn_density_exceeded?(turns_count, duration, analysis)
      return false if turns_count <= 1
      return true if turns_count > (duration * MAX_TURNS_PER_SECOND).ceil + 2
      return false unless analysis

      turns_count > ([analysis['channel_speech_seconds'].to_f, 0.1].max * MAX_SPEECH_TURNS_PER_SECOND).ceil + 3
    end

    def word_density_exceeded?(words_count, duration, analysis)
      return true if words_count > (duration * MAX_WORDS_PER_SECOND).ceil + 6
      return false unless analysis

      words_count > ([analysis['channel_speech_seconds'].to_f, 0.1].max * MAX_SPEECH_WORDS_PER_SECOND).ceil + 8
    end

    def check_silent_channel(items, analysis, channel_roles, stats)
      silent_index = single_silent_stereo_channel_index(analysis, items)
      return if silent_index.nil?
      return violation('silent_speaker_channel', stats) if fabricated_two_party_dialogue?(items)

      silent_role = Array(channel_roles)[silent_index]
      violation('silent_speaker_channel', stats) if silent_role.present? && silent_role_spoken?(items, silent_role)
    end

    def single_silent_stereo_channel_index(analysis, items)
      return unless analysis && analysis['channels'].to_i == 2 && items.any?

      c0_active = analysis.dig('channel_stats', '0', 'active') == true
      c1_active = analysis.dig('channel_stats', '1', 'active') == true
      return if c0_active == c1_active

      c0_active ? 1 : 0
    end

    def fabricated_two_party_dialogue?(items)
      op_items = items.select { |i| i['speaker'] == 'operator' }
      cl_items = items.select { |i| i['speaker'] == 'client' }
      return false unless op_items.any? && cl_items.any?

      items.size >= 3 || (items_word_count(op_items) >= 4 && items_word_count(cl_items) >= 4)
    end

    def silent_role_spoken?(items, silent_role)
      role_items = items.select { |i| i['speaker'] == silent_role }
      role_items.size >= 2 || items_word_count(role_items) >= 6
    end

    def items_word_count(items)
      count_words(items.map { |i| i['text'].to_s }.join(' '))
    end

    def mapped_role(map, aliases)
      role = aliases.filter_map { |key| map[key] || map[key.to_sym] }.first.to_s
      return 'operator' if role.in?(%w[user_audio operator agent])

      'client' if role.in?(%w[peer_audio caller customer client])
    end

    def violation(reason, stats)
      { 'reason' => reason, 'stats' => stats }
    end
  end
end
