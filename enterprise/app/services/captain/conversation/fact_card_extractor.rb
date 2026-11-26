# frozen_string_literal: true

class Captain::Conversation::FactCardExtractor # rubocop:disable Metrics/ClassLength
  MAX_FACTS_PER_CATEGORY = 5
  MAX_FACT_VALUE_CHARS = 80
  MAX_FACT_CARD_CHARS = 700
  MAX_ROLLING_SUMMARY_CHARS = 1200

  ALLOWED_FACT_KEYS = %w[
    branch
    doctor
    specialty
    service
    patient_profile
    preferred_time
    preferred_date
    constraints
    booking_status
    intent
    language
  ].freeze

  CATEGORY_LABELS = {
    'branch' => 'Preferred branch/location',
    'doctor' => 'Preferred doctor',
    'specialty' => 'Specialty',
    'service' => 'Service/clinical interest',
    'patient_profile' => 'Patient/child profile',
    'preferred_time' => 'Preferred time',
    'preferred_date' => 'Preferred date',
    'constraints' => 'Constraints/preferences',
    'booking_status' => 'Booking status',
    'intent' => 'Intent',
    'language' => 'Language'
  }.freeze

  PII_PLACEHOLDER_PATTERN = /\[(?:PATIENT|PHONE|IIN|EMAIL|СКРЫТО)\]/

  DOCTOR_PATTERN = /(?:(?:врач\p{L}*|доктор\p{L}*|дәрігер\p{L}*|doctor|dr\.?)\s+[\p{L}-]+)/iu

  SPECIALTY_PATTERN = /
    (?:(?:детск\p{L}*\s+)?
       (?:педиатр\p{L}*|терапевт\p{L}*|\bлор\p{L}*\b|невролог\p{L}*|кардиолог\p{L}*|гинеколог\p{L}*|
          стоматолог\p{L}*|дерматолог\p{L}*|хирург\p{L}*|офтальмолог\p{L}*|окулист\p{L}*|узист\p{L}*|
          эндокринолог\p{L}*|ортопед\p{L}*|аллерголог\p{L}*|уролог\p{L}*|гастроэнтеролог\p{L}*|
          онколог\p{L}*|травматолог\p{L}*|маммолог\p{L}*|проктолог\p{L}*|психолог\p{L}*|психиатр\p{L}*|
          логопед\p{L}*|массажист\p{L}*|
          cardiologist|pediatrician|dentist|therapist|neurologist|ophthalmologist|gynecologist|
          dermatologist|surgeon|urologist|endocrinologist|orthopedist|allergist|gastroenterologist|\bent\b))
  /xiu

  SERVICE_PATTERN = /
    (?:\bузи(?:\s+(?:брюшной\s+полости|щитовидной\s+железы|малого\s+таза|молочных\s+желез|почек|печени|сердца|плода|сосудов))?|
       \bмрт\b|\bкт\b|\bэкг\b|\bэхо\b|\bээг\b|\bфгдс\b|\bоак\b|\bоам\b|\bпцр\b|
       рентген\p{L}*|анализ\p{L}*(?:\s+(?:крови|мочи))?|прививк\p{L}*|вакцин\p{L}*|чек-?ап\p{L}*|
       консультац\p{L}*|при[её]м\p{L}*|лечени\p{L}*|удалени\p{L}*|имплант\p{L}*|брекет\p{L}*|
       чистк\p{L}*|массаж\p{L}*|физио\p{L}*|осмотр\p{L}*|справк\p{L}*|обследован\p{L}*|
       процедур\p{L}*|тексеру\p{L}*|
       \bultrasound\b|\bmri\b|\bct\b|\becg\b|\bconsultation\b|\bcheck-?up\b|\bblood\s+test\b|
       \bvaccination\b|\bcleaning\b|\bmassage\b|\bexamination\b|\bprocedure\b)
  /xiu

  PATIENT_PROFILE_PATTERN = /
    (?:\b\d{1,2}\s*(?:год\p{L}*|лет|месяц\p{L}*|мес\.?|жас\p{L}*|ай\p{L}*|years?\s*old|months?\s*old)\b|
       для\s+(?:мамы|папы|мужа|жены|бабушки|дедушки|реб[её]нка|сына|дочери)|
       реб[её]нк\p{L}*|малыш\p{L}*|бала\p{L}*|ұлым\p{L}*|қызым\p{L}*)
  /xiu

  PREFERRED_TIME_PATTERN = /
    (?:(?:после|до|в|к|after|before|at)\s+(?:[01]?\d|2[0-3])[:.][0-5]\d|
       \b(?:после|до|after|before)\s+(?:[01]?\d|2[0-3])\b|
       \b(?:утром|вечером|дн[её]м|кешке|таңертең|morning|afternoon|evening)\b)
  /xiu

  PREFERRED_DATE_PATTERN = /
    \b(?:сегодня|завтра|послезавтра|в\s+выходн\p{L}*|в\s+будн\p{L}*|
         понедельник\p{L}*|вторник\p{L}*|сред[ауе]|четверг\p{L}*|пятниц\p{L}*|суббот\p{L}*|воскресен\p{L}*|
         бүгін|ертең\p{L}*|демалыста|
         today|tomorrow|weekends?|weekdays?|monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b
  /xiu

  CONSTRAINTS_PATTERN = /
    (?:аллерг\p{L}*(?:\s+на\s+[\p{L}-]+)?|allergy(?:\s+to\s+[A-Za-z-]+)?|
       беремен\p{L}*|\bpregnant\b|только\s+(?:женщин\p{L}*|мужчин\p{L}*)|
       страховк\p{L}*|\bдмс\b|\bосмс\b|рассрочк\p{L}*|\bkaspi\b|\bкаспи\b|срочно|острая\s+боль)
  /xiu

  ENTITY_PATTERNS = {
    'specialty' => SPECIALTY_PATTERN,
    'service' => SERVICE_PATTERN,
    'patient_profile' => PATIENT_PROFILE_PATTERN,
    'preferred_time' => PREFERRED_TIME_PATTERN,
    'preferred_date' => PREFERRED_DATE_PATTERN,
    'constraints' => CONSTRAINTS_PATTERN
  }.freeze

  NON_DOCTOR_TAIL_WORDS = %w[
    нужен нужна нужно нужны принимает работает сегодня завтра утром вечером
    есть будет был была сказал сказала назначил назначила посоветуйте подскажите
    пожалуйста можно хочу хотела хотел к в на по для у с и или но а
    керек бар ма ме ба бе па пе қабылдайды
    needed available today tomorrow morning evening please visit appointment consultation
    for at in on to by of the a an is was will can with
  ].to_set.freeze

  class << self
    def sanitize_for_memory(text, account_id: nil, conversation: nil, pii_context: nil)
      Captain::Conversation::MemoryPiiScrubber.scrub(
        text, account_id: account_id, conversation: conversation, context: pii_context
      )
    end

    def filter_allowed_facts(facts)
      facts.to_h.each_with_object({}) do |(key, values), out|
        key_str = key.to_s
        next unless ALLOWED_FACT_KEYS.include?(key_str)

        cleaned = Array(values).map { |v| v.to_s.squish }.compact_blank
        out[key_str] = cleaned.first(MAX_FACTS_PER_CATEGORY) if cleaned.any?
      end
    end

    def extract_facts(entries, existing_facts: {}, account_id: nil, conversation: nil, known_branches: nil)
      facts = deep_copy_facts(existing_facts)
      pii_context = Captain::Conversation::MemoryPiiScrubber.build_context(account_id: account_id, conversation: conversation)
      branch_directory = resolve_branch_directory(account_id: account_id, conversation: conversation, known_branches: known_branches)
      pending_home_address = false
      Array(entries).each do |entry|
        pending_home_address = extract_entry_facts(
          facts, entry, pii_context: pii_context, branch_directory: branch_directory,
                        pending_home_address: pending_home_address
        )
      end
      facts
    end

    # Deterministic non-PII summary derived strictly from structured clinical facts (never verbatim patient text).
    def summarize_turns(entries, existing_lines: [], account_id: nil, conversation: nil, known_branches: nil)
      facts = extract_facts(entries, account_id: account_id, conversation: conversation, known_branches: known_branches)
      rendered = render_structured_summary(facts, compressed_count: Array(entries).size)
      rendered.present? ? rendered.split("\n") : Array(existing_lines).reject { |line| line.to_s.match?(PII_PLACEHOLDER_PATTERN) }
    end

    def render_fact_card(facts)
      filtered = filter_allowed_facts(facts)
      return '' if filtered.empty?

      lines = CATEGORY_LABELS.filter_map do |category, label|
        values = Array(filtered[category]).compact_blank
        next if values.empty?

        "- #{label}: #{values.join('; ')}"
      end
      truncate_lines(lines, MAX_FACT_CARD_CHARS)
    end

    def render_structured_summary(facts, compressed_count: nil)
      filtered = filter_allowed_facts(facts)
      return '' if filtered.empty?

      parts = CATEGORY_LABELS.filter_map do |category, label|
        values = Array(filtered[category]).compact_blank
        next if values.empty?

        "- #{label}: #{values.join(', ')}"
      end
      return '' if parts.empty?

      header = compressed_count.to_i.positive? ? "- Compressed #{compressed_count} earlier turns" : '- Earlier structured context'
      truncate_lines([header, *parts], MAX_ROLLING_SUMMARY_CHARS)
    end

    def render_rolling_summary(lines)
      return '' if lines.blank?

      truncate_lines(Array(lines), MAX_ROLLING_SUMMARY_CHARS)
    end

    private

    def resolve_branch_directory(account_id:, conversation:, known_branches:)
      return known_branches if known_branches.is_a?(Captain::Conversation::ClinicBranchDirectory)

      Captain::Conversation::ClinicBranchDirectory.for(
        account_id: account_id, conversation: conversation, known_branches: known_branches
      )
    end

    def extract_entry_facts(facts, entry, pii_context:, branch_directory:, pending_home_address:)
      role = entry_role(entry)
      text = sanitize_for_memory(entry_text(entry), pii_context: pii_context)
      return role == 'user' ? pending_home_address : false if text.blank?

      continuation = pending_home_address && role == 'user'
      extract_structured_facts(
        facts, text, source_tag: entry_source_tag(entry), branch_directory: branch_directory,
                     home_address_continuation: continuation
      )
      role == 'user' && Captain::Conversation::ClinicBranchDirectory.home_address_intro?(text)
    end

    def extract_structured_facts(facts, text, source_tag:, branch_directory:, home_address_continuation: false)
      cleaned = Captain::Conversation::ClinicBranchDirectory.strip_home_addresses(
        text, continuation: home_address_continuation
      )
      return if cleaned.blank?

      extract_branches(facts, cleaned, source_tag: source_tag, branch_directory: branch_directory)
      extract_doctors(facts, cleaned, source_tag: source_tag)
      extract_entity_patterns(facts, cleaned, source_tag: source_tag)
      extract_intent_and_status(facts, cleaned, source_tag: source_tag)
      extract_language(facts, cleaned)
    end

    def extract_branches(facts, text, source_tag:, branch_directory:)
      return if branch_directory.blank?

      branch_directory.match_all(text).each do |canonical|
        next if canonical.blank? || unsafe_fact_value?(canonical)

        append_fact(facts, 'branch', format_fact_value(canonical, source_tag: source_tag))
      end
    end

    def extract_doctors(facts, text, source_tag:)
      text.scan(DOCTOR_PATTERN).each do |raw|
        candidate = raw.to_s.squish
        next unless valid_doctor_candidate?(candidate)

        append_fact(facts, 'doctor', format_fact_value(candidate, source_tag: source_tag))
      end
    end

    def valid_doctor_candidate?(candidate)
      return false if candidate.blank? || unsafe_fact_value?(candidate)

      tail = candidate.split(/\s+/).last.to_s.downcase
      return false if tail.length < 3 || NON_DOCTOR_TAIL_WORDS.include?(tail)

      !tail.match?(SPECIALTY_PATTERN)
    end

    def extract_entity_patterns(facts, text, source_tag:)
      ENTITY_PATTERNS.each do |category, pattern|
        text.scan(pattern).each do |raw|
          candidate = raw.to_s.squish
          next if candidate.blank? || unsafe_fact_value?(candidate)

          append_fact(facts, category, format_fact_value(candidate, source_tag: source_tag))
        end
      end
    end

    INTENT_PATTERNS = {
      'reschedule' => /перенес\p{L}*|ауыстыр\p{L}*|reschedul\p{L}*/iu,
      'cancel' => /отмен\p{L}*|cancel\p{L}*/iu,
      'booking' => /записа\p{L}*|запис[ьи]\p{L}*|жазыл\p{L}*|жазың\p{L}*|\bbook(?:ing)?\b|appointment/iu,
      'pricing' => /\bцен[ауеы]?\b|стоимост\p{L}*|баға\p{L}*|\bprice\b|\bcost\b/iu
    }.freeze

    def extract_intent_and_status(facts, text, source_tag:)
      INTENT_PATTERNS.each { |intent, pattern| append_fact(facts, 'intent', intent) if text.match?(pattern) }
      append_fact(facts, 'booking_status', 'booked') if text.match?(/\b(?:записан\p{L}*|подтвержд\p{L}*|booked|confirmed)\b/iu)
      append_fact(facts, 'booking_status', 'prior_call') if source_tag.to_s.include?('call') || text.match?(/phone\s+call\s+transcript/i)
    end

    def extract_language(facts, text)
      lang = if text.match?(/[әіңғүұқөһ]/iu)
               'kk'
             elsif text.match?(/[а-яё]/iu)
               'ru'
             elsif text.match?(/[a-z]/i)
               'en'
             end
      append_fact(facts, 'language', lang) if lang
    end

    def unsafe_fact_value?(value)
      value.match?(PII_PLACEHOLDER_PATTERN) || value.match?(/\d{6,}/)
    end

    def format_fact_value(value, source_tag:)
      prefixed = source_tag.present? ? "[#{source_tag}] #{value}" : value
      prefixed.first(MAX_FACT_VALUE_CHARS)
    end

    def append_fact(facts, category, value)
      return if value.blank?

      bucket = (facts[category] ||= [])
      normalized = value.downcase
      return if bucket.any? { |item| item.downcase.include?(normalized) || normalized.include?(item.downcase) }

      bucket << value
      bucket.shift while bucket.size > MAX_FACTS_PER_CATEGORY
    end

    def truncate_lines(lines, max_chars)
      kept = []
      used = 0
      lines.each do |line|
        addition = line.length + (kept.empty? ? 0 : 1)
        break if used + addition > max_chars && kept.any?

        kept << line
        used += addition
      end
      kept.join("\n").first(max_chars)
    end

    def deep_copy_facts(facts)
      filter_allowed_facts(facts).transform_values(&:dup)
    end

    def entry_text(entry)
      content = entry.is_a?(Hash) ? (entry[:content] || entry['content']) : entry.to_s
      raw = content.is_a?(Array) ? extract_array_text(content) : content.to_s
      Captain::PromptClock.unstamped(raw)
    end

    def extract_array_text(parts)
      parts.filter_map { |part| part[:text] || part['text'] if part.is_a?(Hash) }.join(' ')
    end

    def entry_role(entry)
      return 'user' unless entry.is_a?(Hash)

      (entry[:role] || entry['role']).to_s.presence || 'user'
    end

    def entry_source_tag(entry)
      return unless entry.is_a?(Hash)

      entry[:source_tag] || entry['source_tag'] || ('call' if entry[:voice_call] || entry['voice_call'])
    end
  end
end
