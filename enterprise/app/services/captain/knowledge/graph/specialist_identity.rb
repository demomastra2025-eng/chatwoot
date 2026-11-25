# frozen_string_literal: true

class Captain::Knowledge::Graph::SpecialistIdentity
  LEXICON = Captain::Knowledge::Graph::Lexicon
  STEMMER = Captain::Knowledge::Graph::Stemmer
  TRAILING_NAME_TOKEN_REGEX = /\A(\s+(#{LEXICON::NAME_TOKEN_REGEX}))\b/
  SINGLE_CAP_WORD_REGEX = /\b([А-ЯЁӘІҢҒҮҰҚӨҺ](?:[а-яёәіңғүұқөһ]{2,}|[А-ЯЁӘІҢҒҮҰҚӨҺ]{2,})(?:-[А-ЯЁӘІҢҒҮҰҚӨҺ][\p{Cyrillic}]{1,})?)\b/
  STRONG_ANTHROPONYM_REGEX = /(?:ов|ев|ин|ын|ск|цк|ович|евич|ич|овн|евн|ичн)\p{L}{0,3}\z/i
  ROLE_PREFIX_REGEX = /(?:врач|доктор|специалист)(?:-\p{L}+|\p{L}*)\s+\z/i

  class << self
    def resolve(account, name_parts, resources: nil)
      pool = resources || account.scheduling_resources.to_a
      full_name = name_parts.join(' ')
      matched = match_resource(pool, full_name)
      return :ambiguous if matched == :ambiguous || (matched == :not_found && name_parts.any? { |w| private_surname_token?(w, pool) })
      return [full_name, [name_parts.first, name_parts.first(2).join(' ')].uniq, nil, false] if matched == :not_found

      identity_for_matched_resource(matched)
    end

    def match_resource(resources, extracted_name)
      matches = matching_tier_resources(resources, extracted_name)
      matches.any? ? unique_or_active_specialist(matches) : :not_found
    end

    def scan_person_names(text, resources: [])
      pos = 0
      found = []
      str = text.to_s
      while (match = LEXICON::PERSON_NAME_REGEX.match(str, pos))
        parts = match.captures.compact
        advance = stop_or_lookahead_offset(str, match, parts, resources)
        advance ? (pos = advance) : (entry = build_person_entry(str, match, parts, resources) and found << entry and pos = entry[3])
      end
      found
    end

    def sanitize_attributes(value, resources)
      value.blank? || resources.none?(&:public_display_name_overridden?) ? value : sanitize_value(value, resources)
    end

    def sanitize_text(text, resources)
      return text if text.blank? || resources.none?(&:public_display_name_overridden?)

      scrub_single_private_tokens(*replace_multiword_mentions(text.to_s, resources), resources)
    end

    private

    def sanitize_value(value, resources)
      return sanitize_text(value, resources) if value.is_a?(String)
      return value.transform_values { |val| sanitize_value(val, resources) } if value.is_a?(Hash)

      value.is_a?(Array) ? value.map { |val| sanitize_value(val, resources) } : value
    end

    def identity_for_matched_resource(resource)
      unless resource.public_display_name_overridden?
        parts = resource.name.to_s.split
        return [resource.name, [resource.name, parts.first, parts.first(2).join(' ')].compact.reject(&:blank?).uniq, resource.id, false]
      end

      display_name = resource.public_display_name
      [display_name, [display_name, display_name.to_s.split.first].compact.uniq, resource.id, true]
    end

    def matching_tier_resources(resources, extracted_name)
      tokens = STEMMER.normalized_tokens(extracted_name)
      return [] if tokens.size < 2

      specialist_match_tiers(tokens).each { |matcher| (matches = resources.select(&matcher)).any? && (return matches) }
      []
    end

    def specialist_match_tiers(tokens)
      [->(r) { STEMMER.injective_tokens_match?(tokens, STEMMER.normalized_tokens(r.name)) },
       ->(r) { STEMMER.injective_tokens_match?(tokens, STEMMER.normalized_tokens(r.public_display_name)) },
       ->(r) { STEMMER.injective_name_match?(tokens, STEMMER.normalized_tokens(r.name)) },
       ->(r) { STEMMER.injective_name_match?(tokens, STEMMER.normalized_tokens(r.public_display_name)) },
       ->(r) { STEMMER.superset_name_match?(r.name, tokens) }, ->(r) { STEMMER.superset_name_match?(r.public_display_name, tokens) }]
    end

    def unique_or_active_specialist(matches)
      return matches.first if matches.one?

      active = matches.select { |res| res.active? && !res.deleted_from_scheduling? }
      return active.first if active.one? && unambiguous_active?(matches)

      shared_override(matches) || :ambiguous
    end

    def shared_override(matches) = (matches.first if matches.all?(&:public_display_name_overridden?) && matches.map(&:public_display_name).uniq.one?)

    def unambiguous_active?(list) = list.map { |r| STEMMER.normalize_key(r.name) }.uniq.one? || list.none?(&:public_display_name_overridden?)

    def build_person_entry(text, match, parts, resources)
      if parts.size == 2 && resources.any? && text[match.end(0)..] =~ TRAILING_NAME_TOKEN_REGEX
        extra = Regexp.last_match(1)
        third = Regexp.last_match(2)
        return ["#{match[0]}#{extra}", [*parts, third], match.begin(0), match.end(0) + extra.length] if valid_third_token?(resources, parts, third)
      end
      [match[0], parts, match.begin(0), match.end(0)]
    end

    def valid_third_token?(resources, parts, third)
      !LEXICON.stop_word?(third) &&
        specialist_match_tiers(STEMMER.normalized_tokens("#{parts.join(' ')} #{third}")).first(4).any? { |m| resources.any?(&m) }
    end

    def stop_or_lookahead_offset(text, match, parts, resources)
      stop_offset = stop_token_offset(match, parts)
      return stop_offset if stop_offset
      return unless resources.any? && matching_tier_resources(resources, parts.join(' ')).empty?

      second_start = match.begin(2) || match.begin(4)
      sentence_initial_private_tail?(text, match.begin(0), parts, resources) ? second_start : adjacent_catalog_offset(text, second_start, resources)
    end

    def stop_token_offset(match, parts)
      return (match.begin(2) || match.begin(4)) if LEXICON.stop_word?(parts[0])

      (match.end(2) || match.end(4)) if LEXICON.stop_word?(parts[1])
    end

    def adjacent_catalog_offset(text, second_start, resources)
      adjacent = LEXICON::PERSON_NAME_REGEX.match(text, second_start)
      return unless adjacent&.begin(0) == second_start

      adj_parts = adjacent.captures.compact
      second_start if !LEXICON.stop_word?(adj_parts[1]) && matching_tier_resources(resources, adj_parts.join(' ')).any?
    end

    def sentence_initial_private_tail?(text, offset, parts, resources)
      (offset.zero? || text[0...offset].match?(/[.?!:;\n]\s*\z/)) &&
        !parts[0].match?(STRONG_ANTHROPONYM_REGEX) &&
        private_stem_matches(STEMMER.name_token_stems(parts[1]), resources).any?
    end

    def replace_multiword_mentions(text, resources)
      cursor = 0
      out = +''
      protected_ranges = []
      scan_person_names(text, resources: resources).each do |full, parts, start_idx, end_idx|
        replacement, protect = replacement_for_person_match(parts, resources)
        append_segment!(out, text[cursor...start_idx], full, replacement, protect ? protected_ranges : nil)
        cursor = end_idx
      end
      [out << text[cursor..], protected_ranges]
    end

    def replacement_for_person_match(parts, resources)
      matches = matching_tier_resources(resources, parts.join(' '))
      return [nil, parts.none? { |word| private_surname_token?(word, resources) }] if matches.empty?
      return [nil, true] if matches.none?(&:public_display_name_overridden?)

      resolved = unique_or_active_specialist(matches)
      [resolved == :ambiguous ? :redact_role : (resolved.public_display_name if resolved.public_display_name_overridden?), true]
    end

    def private_surname_token?(word, resources)
      stems = STEMMER.name_token_stems(word)
      resources.select(&:public_display_name_overridden?).any? { |res| private_surname_stems(res).intersect?(stems) }
    end

    def private_surname_stems(res)
      words = res.name.to_s.split
      raw = [words.first, *words.grep(STRONG_ANTHROPONYM_REGEX)].compact.flat_map { |w| STEMMER.name_stems_for_text(w) }.uniq
      raw - STEMMER.name_stems_for_text(res.public_display_name)
    end

    def append_segment!(out, prefix, original, replacement, protected_ranges = nil)
      return out << prefix.sub(/\s+\z/, '') if replacement == :redact_role && prefix.match?(ROLE_PREFIX_REGEX)

      out << prefix
      start_pos = out.length
      out << (replacement == :redact_role ? 'специалист' : (replacement || original))
      protected_ranges << (start_pos...out.length) if protected_ranges
    end

    def scrub_single_private_tokens(text, protected_ranges, resources)
      cursor = 0
      out = +''
      text.to_enum(:scan, SINGLE_CAP_WORD_REGEX).each do
        match = Regexp.last_match
        append_segment!(out, text[cursor...match.begin(0)], match[0], single_token_replacement(text, match, protected_ranges, resources))
        cursor = match.end(0)
      end
      out << text[cursor..]
    end

    def single_token_replacement(text, match, protected_ranges, resources)
      return if skip_single_token?(text, match, protected_ranges, resources)

      matches = private_stem_matches(STEMMER.name_token_stems(match[1]), resources)
      return if matches.empty?

      resolved = unique_or_active_specialist(matches)
      resolved == :ambiguous || !resolved.public_display_name_overridden? ? :redact_role : resolved.public_display_name
    end

    def skip_single_token?(text, match, protected_ranges, resources)
      protected_ranges.any? { |prot| prot.overlap?(match.begin(0)...match.end(0)) } ||
        LEXICON.stop_word?(match[1]) || starts_with_public_override?(text[match.begin(0)..], resources)
    end

    def starts_with_public_override?(slice, resources)
      resources.any? do |res|
        display = res.public_display_name.to_s if res.public_display_name_overridden?
        display.present? && slice.match?(/\A#{Regexp.escape(display)}(?!\p{Alnum})/)
      end
    end

    def private_stem_matches(word_stems, resources)
      matches = resources.select { |res| STEMMER.name_stems_for_text(res.name).intersect?(word_stems) }
      return [] if matches.none?(&:public_display_name_overridden?)
      return [] if matches.all? { |res| STEMMER.name_stems_for_text(res.public_display_name).intersect?(word_stems) }

      matches
    end
  end
end
