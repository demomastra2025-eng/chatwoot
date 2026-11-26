# frozen_string_literal: true

# Non-reversible PII scrubber for persistent conversation memory (fact cards, rolling summaries, Redis cache).
# Reuses public patterns and lexicons from Llm::PiiSessionPseudonymizer and Llm::PiiNameLexicon while preserving
# clinic doctor/service names and never persisting raw patient names (FIO), phones, emails, or IINs.
class Captain::Conversation::MemoryPiiScrubber
  EMAIL_PATTERN = /\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b/i
  IIN_PATTERN = /(?<!\d)\d{12}(?!\d)/
  PII_NAME_TOKEN = /\[PII_NAME_[0-9A-F]{8}\]/
  PII_PHONE_TOKEN = /\[PII_PHONE_[0-9A-F]{8}\]/
  SURNAME_OR_PATRONYMIC_CYR = /
    (?:ова|ева|ёва|ина|ов|ев|ёв|ин|ская|ский|скую|ской|цкая|цкий|цкую|цкой|кызы|қызы|улы|ұлы|
       ович|евич|овна|евна|овну|евну|овны|евны|овне|евне|овной|евной|ична|ичну|ичны|ичне|ичной|
       тегі|оглы|угли|ко|дзе|швили|ян)
    (?:а|у|ом|е|ой|ей|ым|ім|ға|ге|қа|ке|дан|ден|тан|тен)?\z
  /xiu
  BOOKING_FIO_CYRILLIC = /
    (?<![[:alpha:]])
    ((?i:запишите|записать|запись\s+на|запись\s+для|для\s+пациента)\s+)
    (#{Llm::PiiSessionPseudonymizer::CYR_ANYCASE_WORD}(?:\s+#{Llm::PiiSessionPseudonymizer::CYR_ANYCASE_WORD}){1,2})
    (?![[:alpha:]])
  /xu

  class << self
    def build_context(account_id: nil, conversation: nil)
      resolved_id = account_id || conversation&.account_id
      { doctor_words: clinic_doctor_words(resolved_id), seeded_names: collect_seeded_names(conversation),
        seeded_phones: collect_seeded_phones(conversation) }
    rescue StandardError
      { doctor_words: Set.new, seeded_names: [], seeded_phones: [] }
    end

    def scrub(text, account_id: nil, conversation: nil, context: nil)
      cleaned = text.to_s.squish
      return '' if cleaned.blank?

      ctx = context || build_context(account_id: account_id, conversation: conversation)
      cleaned = scrub_identifiers(cleaned, ctx[:seeded_phones])
      cleaned = scrub_names(cleaned, ctx)
      cleaned.squish
    end

    private

    def scrub_identifiers(text, seeded_phones)
      cleaned = Llm::OutboundIinRedactor.redact_text(text).gsub(IIN_PATTERN, '[IIN]').gsub(PII_PHONE_TOKEN, '[PHONE]')
      mask_seeded_phones(cleaned, seeded_phones)
        .gsub(pii_mod::KZ_CIS_PHONE_PATTERN, '[PHONE]')
        .gsub(pii_mod::INTL_PHONE_PATTERN, '[PHONE]')
        .gsub(EMAIL_PATTERN, '[EMAIL]')
    end

    def scrub_names(text, ctx)
      cleaned = mask_seeded_names(text.gsub(PII_NAME_TOKEN, '[PATIENT]'), ctx[:seeded_names])
      cleaned = mask_booking_target_names(mask_self_intro_names(cleaned, ctx[:doctor_words]), ctx[:doctor_words])
      mask_fio_phrases(cleaned, ctx[:doctor_words])
    end

    def mask_seeded_phones(text, seeded_phones)
      Array(seeded_phones).reduce(text) do |acc, phone|
        acc.include?(phone) ? acc.gsub(/(?<!\d)#{Regexp.escape(phone)}(?!\d)/, '[PHONE]') : acc
      end
    end

    def mask_seeded_names(text, seeded_names)
      Array(seeded_names).reduce(text) do |acc, seeded|
        pattern = seeded_name_pattern(seeded)
        next acc unless acc.match?(pattern)

        acc.gsub(pattern) { |matched| doctor_context?(Regexp.last_match.pre_match.last(32)) ? matched : '[PATIENT]' }
      end
    end

    def mask_self_intro_names(text, doctor_words)
      out = replace_self_intro(text, pii_mod::SELF_INTRO_CYRILLIC, doctor_words)
      replace_self_intro(out, pii_mod::SELF_INTRO_LATIN, doctor_words)
    end

    def replace_self_intro(text, pattern, doctor_words)
      text.gsub(pattern) do |full|
        prefix = Regexp.last_match(1) || Regexp.last_match(3)
        lead, core, tail = trim_boundary_stopwords((Regexp.last_match(2) || Regexp.last_match(4)).to_s.split(/\s+/), doctor_words)
        next full if core.empty? || lead.any?

        "#{prefix}#{join_masked([], tail)}"
      end
    end

    def mask_booking_target_names(text, doctor_words)
      text.gsub(BOOKING_FIO_CYRILLIC) do |full|
        prefix = Regexp.last_match(1)
        lead, core, tail = trim_boundary_stopwords(Regexp.last_match(2).to_s.split(/\s+/), doctor_words)
        next full if core.size < 2 || !valid_multiword_fio?(core, doctor_words, SURNAME_OR_PATRONYMIC_CYR)

        "#{prefix}#{join_masked(lead, tail)}"
      end
    end

    def mask_fio_phrases(text, doctor_words)
      [[pii_mod::CYRILLIC_FIO_CANDIDATE, SURNAME_OR_PATRONYMIC_CYR], [pii_mod::LATIN_FIO_CANDIDATE, pii_mod::SURNAME_OR_PATRONYMIC_LAT]]
        .reduce(text) do |acc, (pat, suf)|
          acc.gsub(pat) { |phrase| replace_fio_candidate(phrase, Regexp.last_match.pre_match.last(32), doctor_words, suf) }
        end
    end

    def replace_fio_candidate(phrase, prefix, doctor_words, suffix_pattern)
      lead, core, tail = trim_boundary_stopwords(phrase.split(/\s+/), doctor_words)
      return phrase if core.empty?

      eff_prefix = lead.empty? ? prefix : "#{prefix}#{lead.join(' ')} ".last(32)
      return phrase unless valid_fio_phrase?(core, eff_prefix, doctor_words, suffix_pattern)

      join_masked(lead, tail)
    end

    def join_masked(lead, tail)
      "#{lead.empty? ? '' : "#{lead.join(' ')} "}[PATIENT]#{tail.empty? ? '' : " #{tail.join(' ')}"}"
    end

    def valid_fio_phrase?(words, prefix, doctor_words, suffix_pattern)
      return false if doctor_context?(prefix)
      return valid_single_person_word?(words.first, doctor_words) if words.one?

      valid_multiword_fio?(words, doctor_words, suffix_pattern)
    end

    def valid_multiword_fio?(words, doctor_words, suffix_pattern)
      return false unless candidate_fio_words?(words, doctor_words)
      return words.all? { |w| known_name_word?(w) } unless words.any? { |w| w.match?(suffix_pattern) }

      words.count { |w| w.match?(suffix_pattern) || known_name_word?(w) } >= words.size - 1
    end

    def candidate_fio_words?(words, doctor_words)
      words.size.between?(2, 3) && words.none? { |w| stopword?(w) } &&
        !(doctor_words.any? && words.all? { |w| doctor_word?(w, doctor_words) })
    end

    def known_name_word?(word)
      Llm::PiiNameLexicon.known_person_name_word?(word)
    end

    def valid_single_person_word?(word, doctor_words)
      return false if doctor_word?(word, doctor_words)

      Llm::PiiNameLexicon.unambiguous_single_name?(word, stopwords: pii_mod::STATIC_STOPWORDS)
    end

    def trim_boundary_stopwords(words, _doctor_words)
      idx_start = 0
      idx_start += 1 while idx_start < words.size && stopword?(words[idx_start])
      idx_end = words.size - 1
      idx_end -= 1 while idx_end >= idx_start && stopword?(words[idx_end])
      return [words, [], []] if idx_start > idx_end

      [words[0...idx_start], words[idx_start..idx_end], words[(idx_end + 1)..] || []]
    end

    def stopword?(word)
      norm = Llm::PiiNameLexicon.normalize_word(word)
      norm.length < 2 || pii_mod::STATIC_STOPWORDS.include?(norm) || pii_mod::STATIC_STOPWORDS.include?(Llm::PiiNameLexicon.stem_word(norm))
    end

    def doctor_word?(word, doctor_words)
      return false if doctor_words.empty?

      norm = Llm::PiiNameLexicon.normalize_word(word)
      doctor_words.include?(norm) || doctor_words.include?(Llm::PiiNameLexicon.stem_word(norm))
    end

    def doctor_context?(prefix)
      prefix.to_s.match?(pii_mod::DOCTOR_CONTEXT_SUFFIX)
    end

    def seeded_name_pattern(seeded)
      words = seeded.scan(/[[:alpha:]-]+/)
      return /(?<![[:alpha:]])#{Regexp.escape(seeded)}(?![[:alpha:]])/iu if words.empty?

      flex = words.map do |w|
        stem = Llm::PiiNameLexicon.stem_word(Llm::PiiNameLexicon.normalize_word(w))
        stem.length >= 3 ? "#{Regexp.escape(stem)}[[:alpha:]]{0,4}" : Regexp.escape(w)
      end
      /(?<![[:alpha:]\[])#{flex.join('\s+')}(?![[:alpha:]\]])/iu
    end

    def clinic_doctor_words(account_id)
      return Set.new unless account_id.present? && defined?(Scheduling::Resource)

      tokens = Scheduling::Resource.where(account_id: account_id).pluck(:name).compact_blank.flat_map { |n| n.to_s.scan(/[[:alpha:]]{2,}/) }
      tokens.each_with_object(Set.new) do |token, words|
        norm = Llm::PiiNameLexicon.normalize_word(token)
        words << norm << Llm::PiiNameLexicon.stem_word(norm)
      end
    rescue StandardError
      Set.new
    end

    def collect_seeded_names(conversation)
      contact = conversation&.try(:contact)
      return [] unless contact

      %i[name last_name middle_name].filter_map { |attr| contact.try(attr).to_s.squish.presence }
                                    .select { |v| usable_seeded_name?(v) }.uniq.sort_by { |v| -v.length }
    end

    def usable_seeded_name?(value)
      value.length >= 3 && !value.match?(/\d/) && pii_mod::IGNORED_CONTACT_NAMES.exclude?(value.downcase) && !stopword?(value)
    end

    def collect_seeded_phones(conversation)
      phone = conversation&.try(:contact)&.try(:phone_number).to_s.strip
      phone.present? ? [phone] : []
    end

    def pii_mod
      Llm::PiiSessionPseudonymizer
    end
  end
end
