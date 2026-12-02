# Detect an affirmative public promise, not a request, quotation or a proposal
# awaiting approval. This check never performs or authorizes a handoff.
module Captain::Assistant::HandoffClaim
  STAFF = '(?:персонал\p{L}*|коллег\p{L}*|сотрудник\p{L}*|оператор\p{L}*|администратор\p{L}*|менеджер\p{L}*|руководител\p{L}*|человек\p{L}*)'.freeze
  KK_STAFF = '(?:кызметкер|акимши|ариптес)\p{L}*'.freeze
  RU_DONE = '(?:передал[аи]?|передан[аоы]?|передаю|перевел[аи]?|переведен[аоы]?|перевожу|' \
            'перенаправил[аи]?|перенаправлен[аоы]?|перенаправляю|переключил[аи]?|переключен[аоы]?|переключаю|' \
            'соединил[аи]?|соединяю|подключил[аи]?|подключаю)'.freeze
  RU_FUTURE = '(?:передам|переведу|перенаправлю|переключу|соединю|подключу)'.freeze
  RU_SELF_FOLLOW_UP = '(?:уточню|проверю|узнаю)'.freeze
  RU_STAFF_VERB = '(?:уточн(?:ит|ят)|провер(?:ит|ят)|перезвон(?:ит|ят)|позвон(?:ит|ят)|набер(?:ет|ут)|свяж(?:ет|ут)ся)'.freeze
  KK_PROMISE_VERB = '(?:нактылайды|тексереди|хабарласады|конырау\s+шалады|нактылаймын|тексеремин|сураймын)'.freeze
  KK_NEG_VERB = '(?:нактыламайды|тексермейди|хабарласпайды|шалмайды|нактыламаймын|тексермеймин|сурамаймын)'.freeze
  KK_CONDITION = '(?:егер|каласаныз|(?:кажет|керек)\s+болса)'.freeze
  STAFF_MODIFIER = '(?:(?:наш|ваш|мо[йяие]|сво[йяие]|эт[оаи]|данн|друг|люб|кажд|сам)\p{L}*|' \
                   '(?!котор|как|никак)\p{L}+(?:ый|ий|ой|ая|яя|ое|ее|ые|ие)|' \
                   'биздин|сиздин|менин|осы|сол|баска|кезекши|ага|жауапты|бас|жеке|арнайы|бос|тиисти)'.freeze
  RU_STAFF_CLAUSE = "(?:#{STAFF_MODIFIER}\\s+){0,2}#{STAFF}(?!\\p{L})[^,;]{0,70}?(?<!\\p{L})#{RU_STAFF_VERB}(?!\\p{L})".freeze
  KK_STAFF_CLAUSE = "(?:#{STAFF_MODIFIER}\\s+){0,2}#{KK_STAFF}(?!\\p{L})[^,;]{0,70}?(?<!\\p{L})(?:#{KK_PROMISE_VERB}|#{KK_NEG_VERB})(?!\\p{L})".freeze
  CLAUSE_START = "(?:я|мы|i|we|мен|биз|#{RU_DONE}|#{RU_FUTURE}|#{RU_SELF_FOLLOW_UP}|#{RU_STAFF_CLAUSE}|#{KK_STAFF_CLAUSE})".freeze
  INDEPENDENT_BOUNDARY = /;|\s+(?:но|однако|but|however|бирак|дегенмен)\s+/i
  COMPOUND_BOUNDARY = /(?:,\s*|\s+(?:и|а|поэтому|and|ал|жане)\s+)(?=(?:(?:позже|потом|затем|тогда|сосын)\s+)?#{CLAUSE_START}(?!\p{L}))/i
  CONDITIONAL_OPENING = Regexp.new('(?:\\A\\s*|,\\s*|\\s+(?:и|and|жане)\\s+)(?:if\\b|once\\b|when\\b|after\\b|(?:даже\\s+)?если|' \
                                   "когда|после|с\\s+вашего\\s+разрешения|#{KK_CONDITION}|растаган|растау|руксат)", Regexp::IGNORECASE)
  RU_CLAIM = /(?<!\p{L})(#{RU_DONE}|#{RU_FUTURE})(?!\p{L}).{0,100}?#{STAFF}/i
  EN_SUBJECT = "(?:(?:i|we)(?:\\s+(?:have|will|am|are))?|(?:i|we)['’](?:ve|ll|m|re))".freeze
  EN_STAFF = '(?:staff|operator|administrator|manager|human|person)'.freeze
  EN_CLAIM = Regexp.new("\\b#{EN_SUBJECT}\\s+(?:already\\s+)?(?:transfer(?:red|ring)?|forward(?:ed|ing)?|" \
                        "hand(?:ed|ing)?\\s+off|connect(?:ed|ing)?)\\b.{0,90}?\\b#{EN_STAFF}\\b", Regexp::IGNORECASE)
  EN_PASSIVE = Regexp.new('\\b(?:your|the)\\s+(?:request|query|conversation|chat|case)\\s+(?:has|have)\\s+been\\s+(?:already\\s+)?' \
                          "(?:transferred|forwarded|handed\\s+off|connected)\\b.{0,90}?\\b#{EN_STAFF}\\b", Regexp::IGNORECASE)
  KK_CLAIM = Regexp.new('(?:кызметкерге|акимшиге|операторга|басшыга).{0,70}?' \
                        '(?:жибердим|жиберемин|бердим|беремин|тапсырдым|тапсырамын|багыттадым|багыттаймын|костым|косамын)', Regexp::IGNORECASE)
  CONDITIONAL = Regexp.new('(?:если|когда|после.{0,45}(?:подтвержд|соглас)|с вашего разрешения|могу|можем|можно|хотите|would|could|can i|' \
                           "can we|once|after.{0,35}(?:approv|confirm)|if\\b|#{KK_CONDITION}|растаган|растау|руксат)", Regexp::IGNORECASE)
  NEGATED = /(?:не|not|never|жок)\s+(?:\p{L}+\s+){0,2}(?:#{RU_DONE}|#{RU_FUTURE}|transfer|forward|hand|connect)/i
  RU_STAFF_PROMISE = /(?<!\p{L})#{STAFF}(?!\p{L})[^;]{0,70}?(?<!\p{L})(#{RU_STAFF_VERB})(?!\p{L})/i
  RU_SELF_PROMISE = /(?<!\p{L})(#{RU_SELF_FOLLOW_UP})(?!\p{L})[^,;]{0,45}?(?<!\p{L})(?:у|с)(?!\p{L})[^;]{0,45}?(?<!\p{L})#{STAFF}(?!\p{L})/i
  KK_STAFF_PROMISE = /(?<!\p{L})#{KK_STAFF}(?!\p{L})[^;]{0,70}?(?<!\p{L})(#{KK_PROMISE_VERB})(?!\p{L})/i
  LOCAL_NEGATION = /(?<!\p{L})(?:не|нет|not|never)(?!\p{L})/i
  PREFIX_NEGATION = /(?<!\p{L})(?:не|нет)\s+(?:\p{L}+\s+){0,2}\z/i
  SUBJECT_NEGATION = /(?<!\p{L})(?:не|нет)\s+(?:#{STAFF_MODIFIER}\s+){0,2}\z/i
  DONE = /\A#{RU_DONE}\z/i
  REPORTED = /(?:оператор|сотрудник|пациент|вы|правил\p{L}*|инструкц\p{L}*).{0,35}(?:сказал|написал|сообщил|указан)/
  NON_ASSERTED = Regexp.union(REPORTED, NEGATED)
  OTHER_SUBJECT = /(?<!\p{L})(?:вы|они|он|она|пациент|сотрудник|оператор)(?:\s+\p{L}+){0,2}\s*\z/i
  CONDITIONAL_PREFIX = /(?:если|когда|\bif\b|\bwhen\b|\bonce\b|#{KK_CONDITION})/i
  EN_DONE = /\b(?:transferred|forwarded|handed|connected|transferring|forwarding|handing|connecting)\b/i
  KK_DONE = /(?:жибердим|бердим|тапсырдым|багыттадым|костым)/i

  module_function

  def asserted?(text)
    # Quoted words belong to their author, not to the assistant's current action.
    public_text = text.to_s.gsub(/«[^»]*»|“[^”]*”|"[^"]*"/m, ' ')
    Captain::PatientIntent.folded(public_text).scan(/[^.!?]+[.!?]?/).any? do |sentence|
      !sentence.end_with?('?') && sentence.split(INDEPENDENT_BOUNDARY).any? { |clause| clause_claim?(clause) }
    end
  end

  def clause_claim?(clause)
    clauses = clause.match?(CONDITIONAL_OPENING) ? [clause] : clause.split(COMPOUND_BOUNDARY)
    clauses.any? { |part| affirmative_claim?(part) }
  end

  def affirmative_claim?(sentence)
    return false if sentence.match?(NON_ASSERTED)
    return true if staff_promise?(sentence)

    russian = sentence.match(RU_CLAIM)
    return russian_claim?(sentence, russian) if russian

    english = sentence.match(EN_CLAIM) || sentence.match(EN_PASSIVE)
    return claim_asserted?(sentence, english, english[0].match?(EN_DONE)) if english

    kazakh = sentence.match(KK_CLAIM)
    kazakh.present? && claim_asserted?(sentence, kazakh, kazakh[0].match?(KK_DONE))
  end

  def staff_promise?(sentence)
    ru_staff_promise?(sentence) || ru_self_promise?(sentence) || kk_staff_promise?(sentence)
  end

  def ru_staff_promise?(sentence)
    match = sentence.match(RU_STAFF_PROMISE)
    return false unless match

    verb_prefix = sentence[match.begin(0)...match.begin(1)].split(',').last.to_s
    subject_prefix = sentence[0...match.begin(0)].split(',').last.to_s
    !verb_prefix.match?(LOCAL_NEGATION) && !subject_prefix.match?(SUBJECT_NEGATION) && claim_asserted?(sentence, match, false)
  end

  def ru_self_promise?(sentence)
    match = sentence.match(RU_SELF_PROMISE)
    return false unless match

    verb_prefix = sentence[0...match.begin(1)].split(',').last.to_s
    between = sentence[match.end(1)...match.end(0)]
    !verb_prefix.match?(PREFIX_NEGATION) && !between.match?(/(?<!\p{L})не\s+(?:у|с)(?!\p{L})/i) && claim_asserted?(sentence, match, false)
  end

  def kk_staff_promise?(sentence)
    match = sentence.match(KK_STAFF_PROMISE)
    return false unless match

    !sentence[match.end(1)..].to_s.match?(/\A\s+(?:емес|жок)(?!\p{L})/i) && claim_asserted?(sentence, match, false)
  end

  def russian_claim?(sentence, match)
    prefix = sentence[0...match.begin(0)]
    return false if prefix.match?(OTHER_SUBJECT)

    claim_asserted?(sentence, match, match[1].match?(DONE))
  end

  def claim_asserted?(sentence, match, completed)
    return false if sentence[0...match.begin(0)].match?(CONDITIONAL_PREFIX)
    return true if completed

    !sentence.match?(CONDITIONAL)
  end
end
