# frozen_string_literal: true

class Captain::Memory::ProfileFactExtractor
  MAX_VALUE_CHARS = 160
  MAX_KEY_CHARS = 64
  MAX_SOURCE_CHARS = 40
  MAX_CATEGORY_CHARS = 32
  CONTROL_AND_BIDI_REGEX = /[\u0000-\u001F\u007F\u202A-\u202E\u2066-\u2069]+/

  DURABLE_PATTERNS = [
    ['preferred_branch', 'preference', /(?:предпочитаю|удобнее|хожу\s+в|нужен)\s+(филиал\s+(?:на\s+)?[^.,;!\n]{2,60})/i],
    ['child_name', 'family', /(?:сына|дочь|дочку|реб[её]нка)\s+(?:зовут\s+)?([А-ЯЁA-Z][а-яёa-zА-ЯЁA-Z-]{1,30})/],
    ['preferred_doctor', 'preference', /(?:(?:предпочитаю|хочу)\s+)?к\s+(?:врачу|доктору)\s+([А-ЯЁA-Z][а-яёa-zА-ЯЁA-Z\s-]{2,40})/],
    ['preferred_language', 'preference', /(?:пишите|говорите|удобнее)\s+на\s+(русском|казахском|английском)/i]
  ].freeze

  SENTENCE_SCAN_REGEX = /[^.!?\n]+[.!?\n]?/
  ADVERSATIVE_SPLIT_REGEX = /\s*[;]+\s*|\s*,\s*а\s+|(?:\s*,\s*|\s+)(?:но|однако|зато|but|however|though|бірақ|алайда)\s+/i
  CLAUSE_SPLIT_REGEX = Regexp.new(
    '[,]+|\s+(?:and|or|и|или|және)\s+(?=.*?(?:аллерги|allerg|(?:^|[^\p{L}])(?:нет|нету|не|ни|без|no|not|without|never|жоқ|емес)(?=$|[^\p{L}])))',
    Regexp::IGNORECASE
  )
  ALLERGY_AFFIRMATIVE_RESET_REGEX = /(?:^|[^\p{L}])(?:есть|имеется|имею|страда\p{L}*|i\s+have|i(?:'m|\s+am)|have\s+an?|allergic|бар)(?=$|[^\p{L}])/i
  ALLERGY_RU_REGEX = /аллерги[яиюей]\s+на\s+([^.,;!?\n]{2,60})/i
  ALLERGY_EN_REGEX = /\ballerg(?:y|ic)\s+to\s+([^.,;!?\n]{1,60})/i
  ALLERGY_KK_BAR_REGEX = /([\p{L}\d-]{2,40}(?:\s+[\p{L}\d-]{2,30})?)\s+аллерги(?:я|ям|ясы)\s+бар(?=$|[^\p{L}])/i
  ALLERGY_KK_SUBJECT_REGEX = Regexp.new(
    '(?:^|[^\p{L}])(?:маған|менде|менің|баламда|балада|қызымда|ұлымда)\s+([\p{L}\d-]{2,40})\s+аллерги(?:я|ям|ясы)(?=$|[^\p{L}])', Regexp::IGNORECASE
  )
  KK_SUBJECT_PREFIX_REGEX = /\A(?:маған|менде|менің|баламда|балада|қызымда|ұлымда|оның|онда|бізде)\s+/i
  KK_IGNORED_ALLERGENS = %w[маған менде менің баламда балада қызымда ұлымда оның онда бізде бұл].freeze
  ALLERGY_NEGATION_BEFORE = Regexp.new(
    '(?:(?:^|[^\p{L}])(?:не|ни|никак\p{L}*|нет|нету|отсутству\p{L}*|без|исключен\p{L}*|no|not|without|never|don\'?t\s+have|do\s+not\s+have)' \
    '(?=$|[^\p{L}])|жоқ|емес)', Regexp::IGNORECASE
  )
  ALLERGY_NEGATION_AFTER = Regexp.new(
    '(?:^|[^\p{L}])(?:нет|нету|отсутству\p{L}*|не\s+было|не\s+бывает|не\s+выявлен\p{L}*|не\s+подтвержден\p{L}*|исключен\p{L}*|жоқ|емес)' \
    '(?=$|[^\p{L}])', Regexp::IGNORECASE
  )
  ALLERGY_QUESTION_REGEX = Regexp.new(
    '\?\s*\z|(?:^|[^\p{L}])(?:есть\s+ли\s+аллерги\p{L}*|бывает\s+ли\s+аллерги\p{L}*|аллерги\p{L}*\s+ли|может\s+ли\s+быть\s+аллерги\p{L}*|' \
    '(?:подскажите|скажите|уточните),?\s+(?:есть|бывает|может)\s+ли\b|бар\s+(?:ма|ме|ба|бе|па|пе)|аллерги\p{L}*\s+(?:ма|ме)|' \
    '(?:is|are)\s+there\b.*?\ballerg\p{L}*|can\s+there\s+be\b.*?\ballerg\p{L}*|do\s+i\s+have\b.*?\ballerg\p{L}*|' \
    '(?:is|could)\s+(?:it|that|this)\b.*?\ballerg\p{L}*)(?=$|[^\p{L}])', Regexp::IGNORECASE
  )
  ALLERGY_UNCERTAIN_REGEX = Regexp.new(
    '(?:^|[^\p{L}])(?:возможно|наверное|кажется|может\s+быть|не\s+уверен\p{L}*|не\s+знаю|вроде|похоже\s+на|сомневаюсь|если\s+есть\s+аллерги\p{L}*|' \
    'maybe|possibly|might(?:\s+be)?|not\s+sure|unsure|could\s+be|wonder\s+if|if\s+i\s+have|мүмкін|белгісіз|білмеймін|сияқты)(?=$|[^\p{L}])',
    Regexp::IGNORECASE
  )

  class << self
    def extract(text, sent_at: Time.current, time_zone: nil)
      normalized = normalize_preserving_lines(text)
      return [] if normalized.blank?

      extracted = extract_durable_facts(normalized)
      allergy = extract_allergy_fact(normalized)
      extracted << allergy if allergy
      temporal = extract_temporal_fact(normalized.squish, sent_at: sent_at, time_zone: time_zone)
      extracted << temporal if temporal
      extracted
    end

    def sanitize_prompt_text(value)
      Captain::EncodingNormalizer.string(value.to_s).gsub(CONTROL_AND_BIDI_REGEX, ' ').squish
    end

    def clean_value(value) = sanitize_prompt_text(value).truncate(MAX_VALUE_CHARS).presence
    def clean_source(value) = sanitize_prompt_text(value).first(MAX_SOURCE_CHARS).presence || 'chat'
    def clean_category(value) = sanitize_prompt_text(value).downcase.first(MAX_CATEGORY_CHARS).presence || 'durable'

    def normalize_key(key)
      key.to_s.strip.downcase.gsub(/[^a-z0-9_]+/, '_').gsub(/\A_+|_+\z/, '').first(MAX_KEY_CHARS).gsub(/_+\z/, '')
    end

    def normalize_input_fact(raw, now:, source:, observed_at: now, source_message_id: nil, source_inbox_id: nil) # rubocop:disable Metrics/ParameterLists
      hash = Captain::Memory::MessageClassifier.safe_hash(raw)
      key = normalize_key(hash[:key])
      value = clean_value(hash[:value])
      category = clean_category(hash[:category])
      expires_at = resolve_expires_at(hash, now: now)
      return unless valid_input_fact?(key: key, value: value, category: category, expires_at: expires_at, now: now)

      build_normalized_fact(hash, key: key, value: value, category: category, expires_at: expires_at,
                                  source: source, observed_at: observed_at,
                                  source_message_id: source_message_id, source_inbox_id: source_inbox_id)
    end

    def build_normalized_fact(hash, key:, value:, category:, expires_at:, source:, observed_at:, source_message_id:, source_inbox_id:) # rubocop:disable Metrics/ParameterLists
      iso_ts = resolved_fact_timestamp(hash, observed_at).utc.iso8601(6)
      {
        key: key, value: value, category: category, updated_at: iso_ts, source_timestamp: iso_ts,
        source: clean_source(hash[:source].presence || source), expires_at: expires_at&.utc&.iso8601,
        source_message_id: positive_integer(hash[:source_message_id] || source_message_id),
        source_inbox_id: positive_integer(hash[:source_inbox_id] || source_inbox_id)
      }.compact
    end

    def positive_integer(value) = Integer(value, exception: false).then { |n| n if n&.positive? }
    def resolved_fact_timestamp(hash, fallback) = Captain::Memory::TimeContext.parse_time(hash[:source_timestamp] || hash[:observed_at]) || fallback

    def valid_input_fact?(key:, value:, category:, expires_at:, now:)
      return false if key.blank? || value.blank? || expires_at == :invalid
      return false if category == 'temporal' && expires_at.blank?

      expires_at.blank? || expires_at > now
    end

    def resolve_expires_at(hash, now:)
      return Captain::Memory::TimeContext.parse_time(hash[:expires_at]).presence || :invalid if hash[:expires_at].present?
      return resolve_ttl_duration(hash[:ttl_seconds], :seconds, now) if hash.key?(:ttl_seconds) && !hash[:ttl_seconds].nil?
      return resolve_ttl_duration(hash[:ttl_days], :days, now) if hash.key?(:ttl_days) && !hash[:ttl_days].nil?

      nil
    end

    def resolve_ttl_duration(raw, unit, now)
      num = Integer(raw, exception: false)
      num&.positive? ? now + num.public_send(unit) : :invalid
    end

    private

    def extract_durable_facts(clean)
      DURABLE_PATTERNS.filter_map do |key, category, regex|
        match = clean.match(regex)
        next unless match

        val = clean_value(match[1])
        next if val.blank?

        { key: key, value: val.sub(/\A./, &:upcase), category: category }
      end
    end

    def extract_allergy_fact(clean)
      clean.scan(SENTENCE_SCAN_REGEX).each do |sentence|
        trimmed = sentence.strip
        next if trimmed.blank? || trimmed.match?(ALLERGY_QUESTION_REGEX)

        fact = extract_allergy_from_sentence(trimmed.delete_suffix('.').delete_suffix('!'))
        return fact if fact
      end
      nil
    end

    def normalize_preserving_lines(text)
      Captain::EncodingNormalizer.string(text.to_s).gsub(/\r\n?/, "\n").split("\n").filter_map { |line| line.squish.presence }.join("\n")
    end

    def extract_allergy_from_sentence(sentence)
      sentence.split(ADVERSATIVE_SPLIT_REGEX).each do |segment|
        fact = extract_allergy_from_segment(segment.strip)
        return fact if fact
      end
      nil
    end

    def extract_allergy_from_segment(segment)
      return if segment.blank? || segment.match?(ALLERGY_QUESTION_REGEX) || segment.match?(ALLERGY_UNCERTAIN_REGEX)

      carried_negation = false
      segment.split(CLAUSE_SPLIT_REGEX).each do |clause|
        fact, negated = evaluate_allergy_clause(clause.strip, carried_negation: carried_negation)
        return fact if fact

        carried_negation ||= negated
      end
      nil
    end

    def evaluate_allergy_clause(snippet, carried_negation:)
      return [nil, false] if snippet.blank?

      match, raw_allergen = match_allergy_clause(snippet)
      return [nil, false] if match.nil?
      return [nil, true] if negated_allergy_clause?(snippet, match)
      return [nil, true] if carried_negation && !snippet.match?(ALLERGY_AFFIRMATIVE_RESET_REGEX)

      val = clean_allergen_value(raw_allergen)
      [val.present? ? { key: 'allergies', value: val.sub(/\A./, &:upcase), category: 'medical' } : nil, false]
    end

    def match_allergy_clause(snippet)
      if (match = snippet.match(ALLERGY_RU_REGEX) || snippet.match(ALLERGY_EN_REGEX) || snippet.match(ALLERGY_KK_SUBJECT_REGEX))
        return [match, match[1]]
      end

      (match = snippet.match(ALLERGY_KK_BAR_REGEX)) ? [match, match[1].to_s.sub(KK_SUBJECT_PREFIX_REGEX, '')] : [nil, nil]
    end

    def clean_allergen_value(raw)
      val = clean_value(raw)
      return if val.blank? || KK_IGNORED_ALLERGENS.include?(val.downcase)

      val
    end

    def negated_allergy_clause?(clause, match)
      prefix = clause[0...match.begin(0)].to_s
      captured = match[1].to_s
      suffix = clause[match.end(0)..].to_s
      prefix.match?(ALLERGY_NEGATION_BEFORE) ||
        captured.match?(ALLERGY_NEGATION_AFTER) ||
        suffix.match?(ALLERGY_NEGATION_AFTER)
    end

    def extract_temporal_fact(clean, sent_at:, time_zone:)
      expires_at = Captain::Memory::TimeContext.infer_expires_at(clean, sent_at: sent_at, time_zone: time_zone)
      return if expires_at.blank?

      { key: 'temporal_intent', value: clean.truncate(MAX_VALUE_CHARS), category: 'temporal', expires_at: expires_at }
    end
  end
end
