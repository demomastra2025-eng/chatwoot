# frozen_string_literal: true

class Captain::Knowledge::Graph::Stemmer
  MIN_STEM_LENGTH = 3
  MIN_TRIM_STEM_LENGTH = 4
  STOP_WORDS = (
    Captain::Knowledge::FaqRelevance::STOP_WORDS + %w[
      какие какой какая какое каких сколько когда где кто чем при без или для как что есть ли нужны нужно нужна
      стоит цена цены прием приём записаться запись принимает ведут ведет врач врачи доктор клинике клиника
      год года лет день дни час часа часов тенге тг kzt
      қандай қанша қашан қайда кім неге бар ма ба па пе ме бе үшін мен бен пен керек болады дәрігер бағасы
    ]
  ).uniq.freeze

  SYNONYM_MAP = {
    'лор' => %w[лор отоларинголог оториноларинголог],
    'отоларинголог' => %w[лор отоларинголог],
    'оториноларинголог' => %w[лор отоларинголог],
    'фгдс' => %w[фгдс гастроскоп эндоскоп],
    'гастроскоп' => %w[фгдс гастроскоп эндоскоп],
    'эндоскоп' => %w[фгдс гастроскоп эндоскоп],
    'невролог' => %w[невролог невропатолог],
    'невропатолог' => %w[невролог невропатолог],
    'обп' => %w[обп брюшн],
    'экг' => %w[экг электрокардиограф],
    'ээг' => %w[ээг электроэнцефалограф],
    'эхокг' => %w[эхокг эхокардиограф сердц],
    'уздг' => %w[уздг допплер сосуд],
    'воп' => %w[воп терапевт общ практик]
  }.freeze

  CYRILLIC_SUFFIXES = Captain::Knowledge::FaqRelevance::INFLECTION_SUFFIXES[:cyrillic]
                      .reject(&:empty?)
                      .sort_by { |s| -s.length }
                      .freeze
  LATIN_SUFFIXES = Captain::Knowledge::FaqRelevance::INFLECTION_SUFFIXES[:latin]
                   .reject(&:empty?)
                   .sort_by { |s| -s.length }
                   .freeze

  FLEETING_NAME_STEMS = {
    /\Aпавл(?:а|у|ом|е)\z/ => 'павел',
    /\Aльв(?:а|у|ом|е)\z/ => 'лев',
    /\Aлюбви\z/ => 'любов'
  }.freeze

  FIXED_NAME_STEM_PATTERNS = [
    /\A(.{2,}(?:ович|евич|ич))(?:а|у|ем|ом|е)?\z/,
    /\A(.{2,}(?:овн|евн|ичн|вн))(?:а|ы|е|у|ой|ою)?\z/,
    /\A(.{2,}(?:қызы|кызы|ұлы|улы))(?:ның|нің|на|не|нан|нен|мен|ға|ге|да|де|нда|нде|ны|ні|н)?\z/,
    /\A(.{2,}(?:ов|ев|ин|ын))(?:а|ы|у|ым|ом|е|ой|ою)?\z/,
    /\A(.{2,}(?:ск|цк))(?:ий|ой|ого|ому|им|ом|ая|ою|ую)\z/,
    /\A(.{1,}и)(?:ем|ей|ею|й|я|ю|и|е)\z/
  ].freeze

  KAZAKH_CASE_SUFFIXES = %w[
    ның нің дың дің тың тің
    нан нен дан ден тан тен
    мен бен пен
    ға ге қа ке да де та те
    ны ні ды ді ты ті
  ].freeze

  NAME_CASE_SUFFIXES = %w[ого его ому ему ый ая яя ую юю ою ею ой ей ью а я у ю е и ы й ь].freeze

  class << self
    def normalize_key(text)
      text.to_s.downcase.tr('ё', 'е').gsub(/[^\p{Alnum}]+/, '_').gsub(/\A_|_\z/, '')
    end

    def normalized_tokens(text)
      normalize_key(text).split('_')
    end

    def name_stems_for_text(text)
      normalized_tokens(text).select { |tok| tok.length >= 3 }.flat_map { |tok| person_token_stems(tok) }.uniq
    end

    def extract_stems(*texts, include_synonyms: true)
      tokens = texts.flatten.compact.join(' ').downcase.tr('ё', 'е').scan(/[\p{Alnum}]+/)
      meaningful = tokens.reject { |token| STOP_WORDS.include?(token) || token.length < MIN_STEM_LENGTH }
      raw_stems = meaningful.flat_map { |token| [token, stem_token(token), consonant_root(stem_token(token))] }.uniq
      return raw_stems unless include_synonyms

      expanded = raw_stems.flat_map { |stem| [stem] + Array(SYNONYM_MAP[stem]) }
      expanded.uniq
    end

    def stem_token(token)
      return token if token.length <= MIN_TRIM_STEM_LENGTH

      suffixes = if token.match?(/\A\p{Cyrillic}+\z/)
                   CYRILLIC_SUFFIXES
                 elsif token.match?(/\A\p{Latin}+\z/)
                   LATIN_SUFFIXES
                 else
                   []
                 end

      suffixes.each do |suffix|
        next unless token.end_with?(suffix)

        candidate = token[0...-suffix.length]
        return candidate if candidate.length >= MIN_TRIM_STEM_LENGTH
      end

      token
    end

    def consonant_root(stem)
      return stem unless stem.match?(/\A\p{Cyrillic}+\z/) && stem.length > MIN_TRIM_STEM_LENGTH

      trimmed = stem.sub(/[аяуюеиыоэ]+\z/, '')
      trimmed.length >= MIN_TRIM_STEM_LENGTH ? trimmed : stem
    end

    def person_token_stems(raw_token)
      token = raw_token.to_s.downcase.tr('ё', 'е')
      return [] if token.empty?
      return token.split('-').select { |part| part.length >= 3 }.flat_map { |part| person_token_stems(part) }.uniq if token.include?('-')

      (russian_name_stems(token) + kazakh_derived_stems(token)).uniq
    end
    alias name_token_stems person_token_stems

    def injective_tokens_match?(needles, haystack_tokens)
      return false unless needles.size.between?(2, haystack_tokens.size)

      match_stem_lists?(needles.zip, haystack_tokens.zip, haystack_tokens.each_index.to_a)
    end

    def injective_name_match?(needles, haystack_tokens)
      return false unless needles.size.between?(2, haystack_tokens.size)

      haystack_stems = haystack_tokens.map { |tok| person_token_stems(tok) }
      match_stem_lists?(needles.map { |tok| person_token_stems(tok) }, haystack_stems, haystack_stems.each_index.to_a)
    end

    def superset_name_match?(candidate_name, tokens)
      cand = normalized_tokens(candidate_name)
      cand.size >= 2 && cand.size < tokens.size && injective_name_match?(cand, tokens)
    end

    private

    def russian_name_stems(token)
      return [Regexp.last_match(1), "#{Regexp.last_match(1)}и"] if token =~ /\A(.{2,}[гкхжшчщ])ий\z/

      fixed = fixed_name_stem(token)
      return [fixed] if fixed
      return [token, Regexp.last_match(1)] if token =~ /\A(.{2,})(?:ом|ем|ым|им)\z/

      general_name_stems(token)
    end

    def kazakh_derived_stems(token)
      return [] if fixed_name_stem(token) || token.match?(/\A.{2,}[гкхжшчщ]ий\z/)

      base = strip_kazakh_case(token)
      return [] unless base
      return [base, *russian_name_stems(base)].uniq if fixed_name_stem(base) || base.match?(/[аяйь]\z/)

      [base]
    end

    def strip_kazakh_case(token)
      KAZAKH_CASE_SUFFIXES.each do |suf|
        return token[0...-suf.length] if token.end_with?(suf) && (token.length - suf.length) >= MIN_TRIM_STEM_LENGTH
      end
      token[/\A(.{4,}[ыі])(?:на|не|нда|нде)\z/, 1] || token[/\A(.{4,})(?:а|е)\z/, 1]
    end

    def fixed_name_stem(token)
      FLEETING_NAME_STEMS.each { |regex, base| return base if token.match?(regex) }
      FIXED_NAME_STEM_PATTERNS.each do |regex|
        stem = token[regex, 1]
        return stem if stem
      end
      nil
    end

    def general_name_stems(token)
      stems = NAME_CASE_SUFFIXES.filter_map do |suf|
        token[0...-suf.length] if token.end_with?(suf) && (token.length - suf.length) >= 2
      end
      stems.empty? ? [token] : stems.uniq
    end

    def match_stem_lists?(needle_stems, haystack_stems, remaining_idx)
      return true if needle_stems.empty?

      head = needle_stems.first
      remaining_idx.any? do |idx|
        head.intersect?(haystack_stems[idx]) &&
          match_stem_lists?(needle_stems.drop(1), haystack_stems, remaining_idx - [idx])
      end
    end
  end
end
