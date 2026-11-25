# frozen_string_literal: true

class Captain::Knowledge::Graph::SpecialistIdentity
  LEXICON = Captain::Knowledge::Graph::Lexicon
  STEMMER = Captain::Knowledge::Graph::Stemmer
  TRAILING_NAME_TOKEN_REGEX = /\A(\s+(#{LEXICON::NAME_TOKEN_REGEX}))\b/
  STRONG_ANTHROPONYM_REGEX = /(?:ов|ев|ин|ын|ск|цк|ович|евич|ич|овн|евн|ичн|қызы|кызы|ұлы|улы)\p{L}{0,4}\z/i
  SURNAME_MARKER_REGEX = /(?:ов|ев|ин|ын|ск|цк)\p{L}{0,4}\z/i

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
      Captain::Knowledge::Graph::SpecialistSanitizer.sanitize_attributes(value, resources)
    end

    def sanitize_text(text, resources)
      Captain::Knowledge::Graph::SpecialistSanitizer.sanitize_text(text, resources)
    end

    def matching_tier_resources(resources, extracted_name, tiers_limit: nil)
      tokens = STEMMER.normalized_tokens(extracted_name)
      return [] if tokens.size < 2

      tiers = tiers_limit ? specialist_match_tiers(tokens).first(tiers_limit) : specialist_match_tiers(tokens)
      tiers.each { |matcher| (matches = resources.select(&matcher)).any? && (return matches) }
      []
    end

    def unique_or_active_specialist(matches)
      return matches.first if matches.one?

      active = matches.select { |res| res.active? && !res.deleted_from_scheduling? }
      return active.first if active.one? && unambiguous_active?(matches)

      shared_override(matches) || :ambiguous
    end

    def private_surname_token?(word, resources)
      stems = STEMMER.person_token_stems(word)
      resources.any? { |res| res.public_display_name_overridden? && private_surname_stems(res).intersect?(stems) }
    end

    def private_stem_matches(word_stems, resources)
      matches = resources.select { |res| STEMMER.name_stems_for_text(res.name).intersect?(word_stems) }
      return [] if matches.none?(&:public_display_name_overridden?)
      return [] if resources.any? { |res| STEMMER.name_stems_for_text(res.public_display_name).intersect?(word_stems) }

      matches
    end

    private

    def identity_for_matched_resource(resource)
      unless resource.public_display_name_overridden?
        parts = resource.name.to_s.split
        return [resource.name, [resource.name, parts.first, parts.first(2).join(' ')].compact.reject(&:blank?).uniq, resource.id, false]
      end

      display_name = resource.public_display_name
      [display_name, [display_name, display_name.to_s.split.first].compact.uniq, resource.id, true]
    end

    def specialist_match_tiers(tokens)
      [->(r) { STEMMER.injective_tokens_match?(tokens, STEMMER.normalized_tokens(r.name)) },
       ->(r) { STEMMER.injective_tokens_match?(tokens, STEMMER.normalized_tokens(r.public_display_name)) },
       ->(r) { STEMMER.injective_name_match?(tokens, STEMMER.normalized_tokens(r.name)) },
       ->(r) { STEMMER.injective_name_match?(tokens, STEMMER.normalized_tokens(r.public_display_name)) },
       ->(r) { STEMMER.superset_name_match?(r.name, tokens) }, ->(r) { STEMMER.superset_name_match?(r.public_display_name, tokens) }]
    end

    def shared_override(matches)
      matches.first if matches.all?(&:public_display_name_overridden?) && matches.map(&:public_display_name).uniq.one?
    end

    def unambiguous_active?(list)
      list.map { |r| STEMMER.normalize_key(r.name) }.uniq.one? || list.none?(&:public_display_name_overridden?)
    end

    def build_person_entry(text, match, parts, resources)
      tail = parts.size == 2 && resources.any? ? TRAILING_NAME_TOKEN_REGEX.match(text[match.end(0)..]) : nil
      if tail && valid_third_token?(resources, parts, tail[2])
        return ["#{match[0]}#{tail[1]}", [*parts, tail[2]], match.begin(0), match.end(0) + tail[1].length]
      end

      [match[0], parts, match.begin(0), match.end(0)]
    end

    def valid_third_token?(resources, parts, third)
      !LEXICON.stop_word?(third) && matching_tier_resources(resources, "#{parts.join(' ')} #{third}", tiers_limit: 4).any?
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
        private_stem_matches(STEMMER.person_token_stems(parts[1]), resources).any?
    end

    def private_surname_stems(res)
      words = res.name.to_s.split
      surnames = words.grep(SURNAME_MARKER_REGEX).presence || [words.first]
      surnames.compact.flat_map { |w| STEMMER.name_stems_for_text(w) }.uniq - STEMMER.name_stems_for_text(res.public_display_name)
    end
  end
end
