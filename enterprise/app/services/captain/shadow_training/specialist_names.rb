# frozen_string_literal: true

# Expand only names that identify exactly one specialist in the captured catalog.
class Captain::ShadowTraining::SpecialistNames
  LEXICON = Captain::Knowledge::Graph::Lexicon
  STEMMER = Captain::Knowledge::Graph::Stemmer
  NAME_STOP_WORDS = LEXICON::NAME_STOP_WORDS + Scheduling::SearchText::ORDER_WORDS.map(&:capitalize)
  NAME_WORD = /\p{Lu}\p{Ll}+/
  COMPOUND_SEPARATOR = /[ \t]*[-\u2010\u2011][ \t]*/
  NAME = /(?!#{Regexp.union(NAME_STOP_WORDS)}(?![[:alpha:]]))#{NAME_WORD}(?:#{COMPOUND_SEPARATOR}\p{L}\p{Ll}+)*/
  INITIAL = /\p{Lu}\./
  NAME_PART = /(?:#{NAME}|#{INITIAL})/
  CATALOG_PART = /#{INITIAL}|[[:alpha:]]+(?:#{COMPOUND_SEPARATOR}[[:alpha:]]+)*/
  PATRONYMIC_ENDING = /#{LEXICON::PATRONYMIC_SUFFIX_REGEX}\z/
  MENTION = /(?<![[:alpha:]\p{Pd}])#{NAME_PART}(?:[ \t]*#{INITIAL}|[ \t]+#{NAME}){1,4}(?![[:alpha:]\p{Pd}])/

  def initialize(facts)
    @names = facts.filter_map do |fact|
      next unless fact.fetch('ref').start_with?('resource:')

      name = fact.dig('data', 'name').to_s
      tokens = name.scan(CATALOG_PART).map { |part| Scheduling::SearchText.normalize(part) }
      [name, tokens] if tokens.size.between?(2, 5)
    end
  end

  def normalize_replies(payload)
    payload.merge(ai_reply: normalize(payload.fetch(:ai_reply)), human_reply: normalize(payload.fetch(:human_reply)))
  end

  private

  def normalize(text)
    return text if @names.empty?

    text.to_s.gsub(MENTION) { |mention| catalog_name(mention) || mention }
  end

  def catalog_name(mention)
    parts = mention.scan(NAME_PART).map { |part| Scheduling::SearchText.normalize(part) }
    return unless parts.any? { |part| !part.end_with?('.') }

    matches = @names.select { |_name, tokens| matches?(parts, tokens) }
    matches.first.first if matches.one?
  end

  def matches?(parts, tokens)
    words, initials = parts.partition { |part| !part.end_with?('.') }
    return matches_initials?(words, initials, tokens) if initials.any?
    return false if tokens.length > 3 && parts.length != tokens.length

    tokens.permutation(parts.size).any? do |order|
      parts.zip(order).all? { |part, word| word_matches?(part, word) }
    end
  end

  def matches_initials?(words, initials, tokens)
    [tokens, tokens.rotate(-words.size)].any? do |order|
      names = order.drop(words.size)
      next false unless initials.size == names.size || optional_patronymic?(initials, names)

      words.zip(order).all? { |part, word| word_matches?(part, word) } &&
        initials.zip(names).all? { |initial, word| word_matches?(initial, word) }
    end
  end

  def optional_patronymic?(initials, names)
    initials.one? && names.size == 2 && names.last.match?(PATRONYMIC_ENDING)
  end

  def word_matches?(part, word)
    return word.start_with?(part.delete_suffix('.')) if part.end_with?('.')

    left = part.split(COMPOUND_SEPARATOR)
    right = word.split(COMPOUND_SEPARATOR)
    left.size == right.size && left.zip(right).all? do |a, b|
      a == b || STEMMER.person_token_stems(a).intersect?(STEMMER.person_token_stems(b))
    end
  end
end
