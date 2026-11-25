# frozen_string_literal: true

class Captain::Knowledge::Graph::SpecialistSanitizer
  LEXICON = Captain::Knowledge::Graph::Lexicon
  STEMMER = Captain::Knowledge::Graph::Stemmer
  WORD_TOKEN_REGEX = /(?<!\p{Alnum})\p{L}{2,}(?:-\p{L}+)*(?!\p{Alnum})/
  SINGLE_WORD_REGEX = /(?<!\p{Alnum})(\p{L}{3,}(?:-\p{L}+)*)(?!\p{Alnum})/
  CAPITALIZED_TOKEN_REGEX = /\A[А-ЯЁӘІҢҒҮҰҚӨҺ][а-яёәіңғүұқөһ]/
  PATRONYMIC_TAIL_REGEX = /#{LEXICON::PATRONYMIC_SUFFIX_REGEX}\z/io
  ROLE_PREFIX_REGEX = /(?:врач|доктор|специалист|дәрігер|маман)(?:-\p{L}+|\p{L}*)\s+\z/i

  class << self
    def sanitize_attributes(value, resources)
      return value if value.blank? || resources.none?(&:public_display_name_overridden?)

      sanitize_value(value, resources)
    end

    def sanitize_text(text, resources)
      return text if text.blank? || resources.none?(&:public_display_name_overridden?)

      scrub_single_tokens(*replace_multiword_mentions(text.to_s, resources), resources)
    end

    private

    def identity
      Captain::Knowledge::Graph::SpecialistIdentity
    end

    def sanitize_value(value, resources)
      return sanitize_text(value, resources) if value.is_a?(String)
      return value.transform_values { |val| sanitize_value(val, resources) } if value.is_a?(Hash)

      value.is_a?(Array) ? value.map { |val| sanitize_value(val, resources) } : value
    end

    def replace_multiword_mentions(text, resources)
      tokens = scan_word_tokens(text)
      cursor = 0
      idx = 0
      out = +''
      protected_ranges = []
      while idx < tokens.length
        window = window_at(text, tokens, idx, resources)
        cursor = emit_window!(out, text, cursor, window, protected_ranges) if window
        idx += window ? window.first.size : 1
      end
      [out << text[cursor..], protected_ranges]
    end

    def scan_word_tokens(text)
      text.to_enum(:scan, WORD_TOKEN_REGEX).map do
        match = Regexp.last_match
        [match[0], match.begin(0), match.end(0)]
      end
    end

    def emit_window!(out, text, cursor, window, protected_ranges)
      slice, replacement = window
      span_range = slice.first[1]...slice.last[2]
      append_segment!(out, text[cursor...span_range.begin], text[span_range], replacement, protected_ranges)
      span_range.end
    end

    def window_at(text, tokens, idx, resources)
      return if LEXICON.stop_word?(tokens[idx][0])

      [3, 2].each do |size|
        slice, matches = matched_catalog_window(text, tokens, idx, size, resources)
        return [slice, catalog_replacement(matches, text[slice.first[1]...slice.last[2]])] if slice
      end
      [tokens[idx, 2], nil] if unknown_person_pair?(text, tokens, idx, resources)
    end

    def matched_catalog_window(text, tokens, idx, size, resources)
      slice = tokens[idx, size]
      return unless slice.size == size && contiguous_name_slice?(text, slice)

      limit = size == 3 && !slice.last[0].match?(PATRONYMIC_TAIL_REGEX) ? 4 : nil
      matches = identity.matching_tier_resources(resources, slice.map(&:first).join(' '), tiers_limit: limit)
      [slice, matches] if matches.any?
    end

    def contiguous_name_slice?(text, slice)
      slice.none? { |tok| LEXICON.stop_word?(tok[0]) } &&
        slice.each_cons(2).all? { |left, right| text[left[2]...right[1]].match?(/\A[ \t]+\z/) }
    end

    def unknown_person_pair?(text, tokens, idx, resources)
      pair = tokens[idx, 2]
      pair.size == 2 && contiguous_name_slice?(text, pair) &&
        capitalized_anthroponym_pair?(pair, resources) &&
        !matched_catalog_window(text, tokens, idx + 1, 2, resources)
    end

    def capitalized_anthroponym_pair?(pair, resources)
      pair.all? { |tok| tok[0].match?(CAPITALIZED_TOKEN_REGEX) && !identity.private_surname_token?(tok[0], resources) } &&
        pair.any? { |tok| tok[0].match?(identity::STRONG_ANTHROPONYM_REGEX) }
    end

    def catalog_replacement(matches, span)
      return if matches.none?(&:public_display_name_overridden?)

      resolved = identity.unique_or_active_specialist(matches)
      return :redact_role if resolved == :ambiguous || !resolved.public_display_name_overridden?

      resolved.public_display_name unless span == resolved.public_display_name
    end

    def append_segment!(out, prefix, original, replacement, protected_ranges = nil)
      return out << prefix.sub(/\s+\z/, '') if replacement == :redact_role && prefix.match?(ROLE_PREFIX_REGEX)

      out << prefix
      start_pos = out.length
      out << (replacement == :redact_role ? 'специалист' : (replacement || original))
      protected_ranges << (start_pos...out.length) if protected_ranges
    end

    def scrub_single_tokens(text, protected_ranges, resources)
      cursor = 0
      out = +''
      text.to_enum(:scan, SINGLE_WORD_REGEX).each do
        match = Regexp.last_match
        replacement = single_token_replacement(text, match, protected_ranges, resources)
        append_segment!(out, text[cursor...match.begin(0)], match[0], replacement)
        cursor = match.end(0)
      end
      out << text[cursor..]
    end

    def single_token_replacement(text, match, protected_ranges, resources)
      return if skip_single_token?(text, match, protected_ranges, resources)

      matches = identity.private_stem_matches(STEMMER.person_token_stems(match[1]), resources)
      return if matches.empty?

      resolved = identity.unique_or_active_specialist(matches)
      return :redact_role if resolved == :ambiguous || !resolved.public_display_name_overridden? || !match[1].match?(/\A\p{Lu}/)

      resolved.public_display_name
    end

    def skip_single_token?(text, match, protected_ranges, resources)
      protected_ranges.any? { |prot| prot.overlap?(match.begin(0)...match.end(0)) } ||
        LEXICON.stop_word?(match[1]) ||
        starts_with_public_override?(text[match.begin(0)..], resources)
    end

    def starts_with_public_override?(slice, resources)
      resources.any? do |res|
        display = res.public_display_name.to_s if res.public_display_name_overridden?
        display.present? && slice.match?(/\A#{Regexp.escape(display)}(?!\p{Alnum})/i)
      end
    end
  end
end
