# frozen_string_literal: true

# Non-reversible PII scrubber for persistent conversation memory (defense-in-depth over structured clinical facts).
# Reuses public patterns and lexicons from Llm::PiiSessionPseudonymizer and Llm::PiiNameLexicon while preserving
# clinic doctor/branch/service names and never persisting raw patient names (FIO), phones, emails, or IINs.
class Captain::Conversation::MemoryPiiScrubber # rubocop:disable Metrics/ClassLength
  EMAIL_PATTERN = /\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b/i
  IIN_PATTERN = /(?<!\d)\d{12}(?!\d)/
  IIN_SEPARATED_PATTERN = /
    (?<!\d)
    (?:\d{6}[\s.-]\d{6}|\d{6}[\s.-]\d{3}[\s.-]\d{3}|\d{3}[\s.-]\d{3}[\s.-]\d{3}[\s.-]\d{3}|\d{2}[\s.-]\d{2}[\s.-]\d{2}[\s.-]\d{6})
    (?!\d)
  /x
  GENERIC_PHONE_PATTERN = /(?<![0-9A-Za-z_])\+?(?:\d[\s().-]*){9,11}\d(?!\d)/
  ISO_DATE_PREFIX = %r{\A(?:19|20)\d{2}[./-]\d{2}[./-]\d{2}}
  DMY_DATE_PREFIX = %r{\A\d{2}[./-]\d{2}[./-](?:19|20)\d{2}}
  PII_NAME_TOKEN = /\[PII_NAME_[0-9A-F]{8}\]/
  PII_PHONE_TOKEN = /\[PII_PHONE_[0-9A-F]{8}\]/

  CYR_UPPER = 'А-ЯЁӘІҢҒҮҰҚӨҺ'
  CYR_LOWER = 'а-яёәіңғүұқөһ'
  CYR_WORD = "[#{CYR_UPPER}][#{CYR_LOWER}]{1,24}(?:-[#{CYR_UPPER}][#{CYR_LOWER}]{1,24})?".freeze
  CYR_CASED_WORD = "[#{CYR_UPPER}][#{CYR_UPPER}#{CYR_LOWER}]{1,24}(?:-[#{CYR_UPPER}#{CYR_LOWER}]{1,24})?".freeze
  CYR_ANYCASE_WORD = "[#{CYR_UPPER}#{CYR_LOWER}]{2,24}(?:-[#{CYR_UPPER}#{CYR_LOWER}]{2,24})?".freeze
  CYR_ALLCAPS_WORD = "[#{CYR_UPPER}]{2,24}(?:-[#{CYR_UPPER}]{2,24})?".freeze
  LAT_WORD = '[A-Z][a-z]{1,24}(?:-[A-Z][a-z]{1,24})?'
  LAT_ANYCASE_WORD = '[A-Za-z]{2,24}(?:-[A-Za-z]{2,24})?'
  LAT_CASED_WORD = '[A-Z][A-Za-z]{1,24}(?:-[A-Z][A-Za-z]{1,24})?'

  SELF_INTRO_CYRILLIC = /
    (?<![[:alpha:]])
    (?:
      ((?i:меня\s+зовут|менің\s+атым|аты-жөнім|аты-жөні|фио|запишите\s+на\s+имя)\s*[:=-]?\s*)
      (#{CYR_ANYCASE_WORD}(?:\s+#{CYR_ANYCASE_WORD}){0,2})
      |
      ((?i:запишите\s+пациента|пациент(?:ка)?|клиент|емделуші|(?:здравствуйте|привет|сәлеметсіз\s+бе|салеметсиз\s+бе)\s*,?\s*я)\s*[:=-]?\s*)
      (#{CYR_CASED_WORD}(?:\s+#{CYR_CASED_WORD}){0,2})
    )
    (?![[:alpha:]])
  /xu

  SELF_INTRO_LATIN = /
    (?<![[:alpha:]])
    (?:
      ((?i:my\s+name\s+is|patient\s+name|full\s+name)\s*[:=-]?\s*)
      (#{LAT_ANYCASE_WORD}(?:\s+#{LAT_ANYCASE_WORD}){0,2})
      |
      ((?i:i\s+am)\s*[:=-]?\s*)
      (#{LAT_WORD}(?:\s+#{LAT_WORD}){0,2})
    )
    (?![[:alpha:]])
  /x

  CYRILLIC_FIO_CANDIDATE = /(?<![[:alpha:]\[])(#{CYR_WORD}(?:\s+#{CYR_WORD}){0,3})(?![[:alpha:]\]])/u
  LATIN_FIO_CANDIDATE = /(?<![[:alpha:]\[])(#{LAT_WORD}(?:\s+#{LAT_WORD}){0,3})(?![[:alpha:]\]])/
  SURNAME_OR_PATRONYMIC_LAT = /(?:ova|eva|ina|ov|ev|uly|kyzy|ovich|evna|skaya|skiy)\z/i

  DOCTOR_CONTEXT_SUFFIX = /
    (?:\A|[^[:alpha:]])
    (?:к|у|врач[ауеом]*|доктор[ауеом]*|специалист[ауеом]*|профессор[ауеом]*|дәрігер[гедің]*|маман[ғадр]*|
       doctor|dr\.?|prof\.?|physician|specialist|
       [а-яёәіңғүұқөһ-]+(?:лог|певт|иатр|ург|ортопед|окулист|стоматолог|акушер|узист|массажист)[ауеом]*|лор[уаом]*)
    \s+\z
  /xiu

  SURNAME_OR_PATRONYMIC_CYR = /
    (?:ова|ева|ёва|ина|ов|ев|ёв|ин|ская|ский|скую|ской|цкая|цкий|цкую|цкой|кызы|қызы|улы|ұлы|
       ович|евич|овна|евна|овну|евну|овны|евны|овне|евне|овной|евной|ична|ичну|ичны|ичне|ичной|
       тегі|оглы|угли|ко|дзе|швили|ян)
    (?:а|у|ом|е|ой|ей|ым|ім|ға|ге|қа|ке|дан|ден|тан|тен|нан|нен|
       ның|нің|дың|дің|тың|тің|ны|ні|ды|ді|ты|ті|да|де|та|те|нда|нде|мен|бен|пен|на|не|н)?\z
  /xiu

  KK_CASE_SUFFIX = /
    (?:ның|нің|дың|дің|тың|тің|нда|нде|нан|нен|дан|ден|тан|тен|
       ға|ге|қа|ке|ны|ні|ды|ді|ты|ті|да|де|та|те|мен|бен|пен|на|не|н)\z
  /xiu

  ALLCAPS_CYRILLIC_FIO_CANDIDATE = /(?<![[:alpha:]\[])(#{CYR_ALLCAPS_WORD}(?:\s+#{CYR_ALLCAPS_WORD}){1,2})(?![[:alpha:]\]])/u

  BOOKING_FIO_CYRILLIC = /
    (?<![[:alpha:]])
    ((?i:запишите|записать|запись\s+на|запись\s+для|для\s+пациента|жазыңызшы|жазып\s+қойыңыз|тіркеңізші)\s+)
    (#{CYR_ANYCASE_WORD}(?:\s+#{CYR_ANYCASE_WORD}){0,2})
    (?![[:alpha:]])
  /xu

  BOOKING_FIO_LATIN = /
    (?<![[:alpha:]])
    ((?i:book(?:\s+(?:for|patient|an?\s+appointment\s+for))?|schedule(?:\s+(?:for|patient))?|
         register(?:\s+(?:for|patient))?|appointment\s+for|patient\s*:?)\s+)
    (#{LAT_CASED_WORD}(?:\s+#{LAT_CASED_WORD}){1,2})
    (?![[:alpha:]])
  /x

  LOCATION_CONTEXT_SUFFIX = /
    (?:\A|[^[:alpha:]])
    (?:филиал\p{L}*(?:\s+(?:на|в))?|адрес\p{L}*|ул\.?|улиц\p{L}*|пр\.?|проспект\p{L}*|мкр\.?|жк|branch(?:\s+(?:at|on))?)\s+\z
  /xiu

  EN_CLINICAL_STOPWORDS = %w[
    branch clinic center hospital department office address location room
    cardiologist pediatrician dentist therapist neurologist ophthalmologist gynecologist
    dermatologist surgeon urologist endocrinologist orthopedist allergist gastroenterologist ent
    ultrasound mri ct ecg eeg consultation checkup vaccination blood test cleaning massage examination procedure
    appointment booking visit schedule reschedule cancel morning afternoon evening weekend weekday
    today tomorrow monday tuesday wednesday thursday friday saturday sunday
    for with at in on to by of the an and or please urgent allergy pregnant
  ].to_set.freeze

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
      cleaned = Llm::OutboundIinRedactor.redact_text(text)
                                        .gsub(IIN_PATTERN, '[IIN]')
                                        .gsub(IIN_SEPARATED_PATTERN, '[IIN]')
                                        .gsub(PII_PHONE_TOKEN, '[PHONE]')
      cleaned = mask_seeded_phones(cleaned, seeded_phones)
                .gsub(pii_mod::KZ_CIS_PHONE_PATTERN, '[PHONE]')
                .gsub(pii_mod::INTL_PHONE_PATTERN, '[PHONE]')
      mask_generic_phones(cleaned).gsub(EMAIL_PATTERN, '[EMAIL]')
    end

    def mask_generic_phones(text)
      text.gsub(GENERIC_PHONE_PATTERN) do |matched|
        next matched if date_like_number?(matched)

        digits = matched.gsub(/\D/, '')
        digits.length.between?(10, 12) ? '[PHONE]' : matched
      end
    end

    def date_like_number?(value)
      stripped = value.strip
      stripped.match?(ISO_DATE_PREFIX) || stripped.match?(DMY_DATE_PREFIX)
    end

    def scrub_names(text, ctx)
      cleaned = mask_seeded_names(text.gsub(PII_NAME_TOKEN, '[PATIENT]'), ctx[:seeded_names])
      cleaned = mask_self_intro_names(cleaned, ctx[:doctor_words])
      cleaned = mask_booking_target_names(cleaned, ctx[:doctor_words])
      cleaned = mask_latin_booking_names(cleaned, ctx[:doctor_words])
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

        acc.gsub(pattern) { |matched| protected_context?(Regexp.last_match.pre_match.last(32)) ? matched : '[PATIENT]' }
      end
    end

    def mask_self_intro_names(text, doctor_words)
      out = replace_self_intro(text, SELF_INTRO_CYRILLIC, doctor_words)
      replace_self_intro(out, SELF_INTRO_LATIN, doctor_words)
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
        valid = core.one? ? valid_single_person_word?(core.first, doctor_words) : valid_multiword_fio?(core, doctor_words, SURNAME_OR_PATRONYMIC_CYR)
        next full unless core.any? && valid

        "#{prefix}#{join_masked(lead, tail)}"
      end
    end

    def mask_latin_booking_names(text, doctor_words)
      text.gsub(BOOKING_FIO_LATIN) do |full|
        prefix = Regexp.last_match(1)
        lead, core, tail = trim_boundary_stopwords(Regexp.last_match(2).to_s.split(/\s+/), doctor_words)
        next full unless core.size.between?(2, 3) && core.none? { |w| doctor_word?(w, doctor_words) }

        "#{prefix}#{join_masked(lead, tail)}"
      end
    end

    def mask_fio_phrases(text, doctor_words)
      [
        [ALLCAPS_CYRILLIC_FIO_CANDIDATE, SURNAME_OR_PATRONYMIC_CYR],
        [CYRILLIC_FIO_CANDIDATE, SURNAME_OR_PATRONYMIC_CYR],
        [LATIN_FIO_CANDIDATE, SURNAME_OR_PATRONYMIC_LAT]
      ].reduce(text) do |acc, (pat, suf)|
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
      return false if protected_context?(prefix)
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
      word_variants(word).any? { |variant| Llm::PiiNameLexicon.known_person_name_word?(variant) }
    end

    def valid_single_person_word?(word, doctor_words)
      return false if doctor_word?(word, doctor_words)

      word_variants(word).any? do |variant|
        Llm::PiiNameLexicon.unambiguous_single_name?(variant, stopwords: pii_mod::STATIC_STOPWORDS)
      end
    end

    def word_variants(word)
      norm = Llm::PiiNameLexicon.normalize_word(word)
      stripped = norm.sub(KK_CASE_SUFFIX, '')
      stripped.length >= 3 && stripped != norm ? [word, stripped] : [word]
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
      norm.length < 2 ||
        EN_CLINICAL_STOPWORDS.include?(norm) ||
        pii_mod::STATIC_STOPWORDS.include?(norm) ||
        pii_mod::STATIC_STOPWORDS.include?(Llm::PiiNameLexicon.stem_word(norm))
    end

    def doctor_word?(word, doctor_words)
      return false if doctor_words.empty?

      norm = Llm::PiiNameLexicon.normalize_word(word)
      doctor_words.include?(norm) || doctor_words.include?(Llm::PiiNameLexicon.stem_word(norm))
    end

    def protected_context?(prefix)
      prefix_str = prefix.to_s
      prefix_str.match?(DOCTOR_CONTEXT_SUFFIX) || prefix_str.match?(LOCATION_CONTEXT_SUFFIX)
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
