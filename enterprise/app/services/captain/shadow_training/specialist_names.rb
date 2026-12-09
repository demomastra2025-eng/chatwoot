# frozen_string_literal: true

# Expand only names that identify exactly one specialist in the captured catalog.
class Captain::ShadowTraining::SpecialistNames
  LEXICON = Captain::Knowledge::Graph::Lexicon
  STEMMER = Captain::Knowledge::Graph::Stemmer
  NAME = /(?!#{Regexp.union(LEXICON::NAME_STOP_WORDS)}(?![[:alpha:]]))#{LEXICON::NAME_TOKEN_REGEX}/
  INITIAL = /[[:upper:]]\./
  NAME_PART = /(?:#{NAME}|#{INITIAL})/
  MENTION = /(?<![[:alpha:]-])#{NAME_PART}(?:[ \t]*#{INITIAL}|[ \t]+#{NAME}){1,3}(?![[:alpha:]-])/

  def initialize(facts)
    @names = facts.filter_map do |fact|
      next unless fact.fetch('ref').start_with?('resource:')

      name = fact.dig('data', 'name').to_s
      tokens = name.scan(/[[:alpha:]-]+/)
      [name, tokens] if tokens.size.between?(2, 4)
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
    parts = mention.scan(NAME_PART)
    return unless parts.any? { |part| !part.end_with?('.') }

    matches = @names.select { |_name, tokens| matches?(parts, tokens) }
    matches.first.first if matches.one?
  end

  def matches?(parts, tokens)
    tokens.permutation(parts.size).any? do |order|
      parts.zip(order).all? { |part, word| word_matches?(part, word) }
    end
  end

  def word_matches?(part, word)
    normalized_part = Scheduling::SearchText.normalize(part)
    normalized_word = Scheduling::SearchText.normalize(word)
    return normalized_word.start_with?(normalized_part.delete_suffix('.')) if part.end_with?('.')

    normalized_part == normalized_word ||
      STEMMER.person_token_stems(normalized_part).intersect?(STEMMER.person_token_stems(normalized_word))
  end
end
