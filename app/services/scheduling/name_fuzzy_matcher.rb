# frozen_string_literal: true

module Scheduling::NameFuzzyMatcher
  # Normalized RU/KZ patronymic forms (nominative and common Russian cases, plus Kazakh улы/кызы after folding).
  PATRONYMIC_PATTERN = /\A[[:alpha:]]{3,}(?:ович|евич|овн|евн|ичн|иничн)(?:а|у|е|ы|о[йм]|е[йм]|и)?\z|\A[[:alpha:]]{3,}(?:улы|кызы)\z/

  module_function

  def patronymic?(normalized_token)
    token = normalized_token.to_s
    token.length >= 6 && token.match?(PATRONYMIC_PATTERN)
  end

  def drop_patronymics(token_list)
    Array(token_list).reject { |token| patronymic?(token) }
  end

  def query_tokens(tokens)
    filtered = drop_patronymics(tokens)
    filtered = tokens if filtered.empty?
    return [] unless eligible_query_tokens?(filtered)

    filtered
  end

  def eligible_query_tokens?(tokens)
    tokens.all? { |token| token.match?(/\A[[:alpha:]]{4,}\z/) } &&
      tokens.any? { |token| token.length >= 5 }
  end

  def all_words(text)
    Scheduling::SearchText.normalize(text, max_length: nil).scan(/[[:alnum:]]+/).uniq
  end

  def matches?(name, query_tokens, stemmed_query, fuzzy: true)
    return false if query_tokens.size > 1 && stemmed_query.uniq.size < query_tokens.size

    name_words = all_words(name)
    return false if name_words.size < query_tokens.size

    stemmed_words = name_words.map { |word| Scheduling::SearchText.stem(word) }
    candidates = query_tokens.each_with_index.map do |token, idx|
      matching_word_indices(token, stemmed_query[idx], name_words, stemmed_words, fuzzy: fuzzy)
    end
    assign_distinct_words?(candidates, 0, Set.new)
  end

  def distinct_substring_match?(text, candidate_tokens)
    words = all_words(text)
    return false if words.size < candidate_tokens.size

    candidates = candidate_tokens.map do |token|
      token_is_patronymic = patronymic?(token)
      words.each_with_index.filter_map do |word, idx|
        idx if word.include?(token) && (token_is_patronymic || !patronymic?(word))
      end
    end
    assign_distinct_words?(candidates, 0, Set.new)
  end

  def matching_word_indices(token, q_stem, name_words, stemmed_words, fuzzy: true)
    name_words.each_with_index.filter_map do |word, w_idx|
      w_idx if token_match?(token, q_stem, word, stemmed_words[w_idx], fuzzy: fuzzy)
    end
  end

  def assign_distinct_words?(candidates, pos, used)
    return true if pos == candidates.length

    candidates[pos].any? do |w_idx|
      next false if used.include?(w_idx)

      assign_distinct_words?(candidates, pos + 1, used + [w_idx])
    end
  end

  def token_match?(token, q_stem, word, w_stem, fuzzy: true)
    return false if !patronymic?(token) && patronymic?(word)
    return true if word == token || (q_stem.length >= 5 && w_stem == q_stem)

    fuzzy && fuzzy_stem_match?(token, q_stem, word, w_stem)
  end

  def fuzzy_stem_match?(token, q_stem, word, w_stem)
    min_len = [q_stem.length, w_stem.length].min
    return false if token[0] != word[0] || min_len < 5

    max_dist = min_len >= 8 ? 2 : 1
    edit_distance(q_stem, w_stem, max_distance: max_dist) <= max_dist
  end

  # Bounded Levenshtein edit distance for controlled KZ/RU spelling-variant fallback on name tokens.
  def edit_distance(left, right, max_distance: 2)
    a = left.to_s
    b = right.to_s
    return max_distance + 1 if (a.length - b.length).abs > max_distance
    return 0 if a == b

    compute_distance(a, b, max_distance)
  end

  def compute_distance(left, right, max_distance)
    prev = (0..right.length).to_a
    left.each_char.with_index(1) do |char, row_idx|
      curr = next_edit_row(prev, char, right, row_idx)
      return max_distance + 1 if curr.min > max_distance

      prev = curr
    end
    prev.last
  end

  def next_edit_row(prev, left_char, right, row_idx)
    curr = [row_idx]
    right.each_char.with_index(1) do |right_char, col_idx|
      cost = left_char == right_char ? 0 : 1
      curr << [prev[col_idx] + 1, curr[col_idx - 1] + 1, prev[col_idx - 1] + cost].min
    end
    curr
  end
end
