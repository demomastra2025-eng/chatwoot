# frozen_string_literal: true

class Captain::Conversation::FactCardExtractor
  MAX_FACTS_PER_CATEGORY = 3
  MAX_FACT_VALUE_CHARS = 120
  MAX_FACT_CARD_CHARS = 700
  MAX_SUMMARY_LINE_CHARS = 150
  MAX_SUMMARY_LINES = 10
  MAX_ROLLING_SUMMARY_CHARS = 1200

  CATEGORY_LABELS = {
    'branch' => 'Preferred branch/location',
    'doctor' => 'Preferred doctor/specialist',
    'patient_profile' => 'Patient/child profile',
    'service' => 'Service/clinical interest',
    'constraints' => 'Constraints/preferences',
    'prior_context' => 'Prior booking/call context'
  }.freeze

  CATEGORY_PATTERNS = {
    'branch' => /(?:филиал\p{L}*|адрес\p{L}*|левый\s+берег|правый\s+берег|жк\s+[\p{L}\p{N}-]+|мкр\.?\s+[\p{L}\p{N}-]+|
                 ул\.?\s+[\p{L}\p{N}-]+|пр\.?\s+[\p{L}\p{N}-]+|проспект\p{L}*|branch|location|мекенжай\p{L}*)/ix,
    'doctor' => /(?:(?:к|у)\s+(?:врач\p{L}*|доктор\p{L}*|специалист\p{L}*|дәрігер\p{L}*)|
                 педиатр\p{L}*|терапевт\p{L}*|лор(?:\b|[\s,.!?])|невролог\p{L}*|кардиолог\p{L}*|гинеколог\p{L}*|
                 стоматолог\p{L}*|дерматолог\p{L}*|хирург\p{L}*|офтальмолог\p{L}*|окулист\p{L}*|узист\p{L}*|
                 эндокринолог\p{L}*|ортопед\p{L}*|аллерголог\p{L}*|уролог\p{L}*|гастроэнтеролог\p{L}*|
                 доктор\s+[\p{L}-]+|врач\s+[\p{L}-]+|дәрігер\s+[\p{L}-]+|doctor\s+[a-z-]+)/ix,
    'patient_profile' => /(?:реб[её]нк\p{L}*|сын\p{L}*|доч\p{L}*|малыш\p{L}*|бала\p{L}*|ұлым\p{L}*|қызым\p{L}*|
                          \b\d{1,2}\s*(?:год\p{L}*|лет|месяц\p{L}*|мес\.?|жас\p{L}*|ай\p{L}*|years?\s*old|months?\s*old)\b|
                          для\s+(?:мамы|папы|мужа|жены|бабушки|дедушки|реб[её]нка|сына|дочери))/ix,
    'service' => /(?:\bузи\b|\bмрт\b|\bкт\b|\bэкг\b|\bээг\b|\bфгдс\b|\bоак\b|\bоам\b|\bпцр\b|рентген\p{L}*|
                  анализ\p{L}*|прививк\p{L}*|вакцин\p{L}*|чек-?ап\p{L}*|консультац\p{L}*|при[её]м\p{L}*|
                  лечени\p{L}*|удалени\p{L}*|имплант\p{L}*|брекет\p{L}*|чистк\p{L}*|массаж\p{L}*|
                  физио\p{L}*|осмотр\p{L}*|справк\p{L}*|обследован\p{L}*|процедур\p{L}*|тексеру\p{L}*)/ix,
    'constraints' => /(?:(?:после|до)\s+\d{1,2}(?:[:.]\d{2})?|утром|вечером|дн[её]м|в\s+выходн\p{L}*|в\s+будн\p{L}*|
                      суббот\p{L}*|воскресен\p{L}*|аллерг\p{L}*|беремен\p{L}*|только\s+(?:женщин\p{L}*|мужчин\p{L}*)|
                      страховк\p{L}*|\bдмс\b|\bосмс\b|рассрочк\p{L}*|kaspi|каспи|срочно|острая\s+боль|не\s+могу\s+в|
                      кешке|таңертең|демалыста|allergy|pregnant|after\s+\d{1,2}|weekends?)/ix,
    'prior_context' => /(?:записа\p{L}*|перенес\p{L}*|отмен\p{L}*|звон\p{L}*|phone\s+call\s+transcript|
                        жазыл\p{L}*|ауыстыр\p{L}*|appointment|booked|reschedul\p{L}*|cancel\p{L}*)/ix
  }.freeze

  TRIVIAL_TURN_PATTERN = /\A(?:\[[^\]]+\]\s*)?(?:спасибо(?:\s+большое)?|благодарю|спс|рахмет|рақмет|ок|окей|оке|ok|okay|
    хорошо|понял(?:а)?|понятно|ясно|ладно|угу|ага|принял(?:а)?|жақсы|жаксы|түсіндім|жарайды|
    здравствуйте|привет|добрый\s+(?:день|вечер)|доброе\s+утро|сәлеметсіз\s+бе|салеметсиз\s+бе|сәлем|
    hello|hi|thanks|thank\s+you|bye|got\s+it)[\s.,!?\p{Emoji_Presentation}\p{Extended_Pictographic}]*\z/ix

  EMAIL_PATTERN = /\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b/i
  IIN_PATTERN = /(?<!\d)\d{12}(?!\d)/

  class << self
    def sanitize_for_memory(text)
      cleaned = text.to_s.squish
      return '' if cleaned.blank?

      cleaned = Llm::OutboundIinRedactor.redact_text(cleaned)
      cleaned = cleaned.gsub(IIN_PATTERN, '[IIN]')
      cleaned = cleaned.gsub(Llm::PiiSessionPseudonymizer::KZ_CIS_PHONE_PATTERN, '[PHONE]')
      cleaned = cleaned.gsub(Llm::PiiSessionPseudonymizer::INTL_PHONE_PATTERN, '[PHONE]')
      cleaned = cleaned.gsub(EMAIL_PATTERN, '[EMAIL]')
      cleaned = mask_self_intro_names(cleaned)
      cleaned.squish
    end

    def extract_facts(entries, existing_facts: {})
      facts = deep_copy_facts(existing_facts)
      Array(entries).each do |entry|
        text = sanitize_for_memory(entry_text(entry))
        next if text.blank?

        extract_facts_from_text(facts, text, source_tag: entry_source_tag(entry))
      end
      facts
    end

    def summarize_turns(entries, existing_lines: [])
      lines = Array(existing_lines).dup
      Array(entries).each do |entry|
        line = compact_turn_line(entry)
        next if line.blank? || lines.last == line

        lines << line
      end
      trim_summary_lines(lines)
    end

    def render_fact_card(facts)
      return '' if facts.blank?

      lines = CATEGORY_LABELS.filter_map do |category, label|
        values = Array(facts[category]).compact_blank
        next if values.empty?

        "- #{label}: #{values.join('; ')}"
      end
      truncate_lines(lines, MAX_FACT_CARD_CHARS)
    end

    def render_rolling_summary(lines)
      return '' if lines.blank?

      truncate_lines(Array(lines), MAX_ROLLING_SUMMARY_CHARS)
    end

    private

    def mask_self_intro_names(text)
      masked = text.gsub(Llm::PiiSessionPseudonymizer::SELF_INTRO_CYRILLIC) do
        prefix = Regexp.last_match(1) || Regexp.last_match(3)
        "#{prefix}[PATIENT]"
      end
      masked.gsub(Llm::PiiSessionPseudonymizer::SELF_INTRO_LATIN) do
        prefix = Regexp.last_match(1) || Regexp.last_match(3)
        "#{prefix}[PATIENT]"
      end
    end

    def extract_facts_from_text(facts, text, source_tag:)
      clauses = split_clauses(text)
      CATEGORY_PATTERNS.each do |category, pattern|
        clauses.each do |clause|
          next unless clause.match?(pattern)

          value = format_fact_clause(clause, source_tag: source_tag)
          append_fact(facts, category, value)
        end
      end
    end

    def split_clauses(text)
      text.split(/(?:\r?\n|[.!?]+)\s*/).map(&:squish).reject(&:blank?)
    end

    def format_fact_clause(clause, source_tag:)
      stripped = clause.sub(/\A\[[^\]]+\]\s*/, '').sub(/\APhone call transcript[^:]*:\s*/i, '').squish
      prefixed = source_tag.present? ? "[#{source_tag}] #{stripped}" : stripped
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

    def compact_turn_line(entry)
      raw_text = entry_text(entry)
      sanitized = sanitize_for_memory(raw_text)
      return if sanitized.blank? || trivial_turn?(sanitized)

      speaker = entry_role(entry) == 'assistant' ? 'Clinic' : 'Patient'
      snippet = sanitized.sub(/\APhone call transcript[^:]*:\s*/i, '[call] ').first(MAX_SUMMARY_LINE_CHARS)
      "- #{speaker}: #{snippet}"
    end

    def trivial_turn?(text)
      !text.match?(/[\p{L}\p{N}]/) || text.match?(TRIVIAL_TURN_PATTERN)
    end

    def trim_summary_lines(lines)
      deduped = lines.uniq
      kept = deduped.last(MAX_SUMMARY_LINES)
      kept.shift while kept.join("\n").length > MAX_ROLLING_SUMMARY_CHARS && kept.size > 1
      kept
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
      facts.to_h.each_with_object({}) do |(key, values), out|
        out[key.to_s] = Array(values).map(&:to_s)
      end
    end

    def entry_text(entry)
      content = entry.is_a?(Hash) ? (entry[:content] || entry['content']) : entry.to_s
      return content.to_s unless content.is_a?(Array)

      content.filter_map { |part| part[:text] || part['text'] if part.is_a?(Hash) }.join(' ')
    end

    def entry_role(entry)
      entry.is_a?(Hash) ? (entry[:role] || entry['role']).to_s : 'user'
    end

    def entry_source_tag(entry)
      return unless entry.is_a?(Hash)

      entry[:source_tag] || entry['source_tag'] || ('call' if entry[:voice_call] || entry['voice_call'])
    end
  end
end
