# frozen_string_literal: true

# What the words of a patient message ask for, read from keywords of Russian, Kazakh and English. Two checks guard a decision of a model
# with the words themselves (patient text is only read here, never kept or logged):
#
#   booking_change?  the message asks to cancel, move or make a visit («Отмена завтра», «не смогу прийти», «запишите», «болдырмаңыз»,
#                    «ауыстырыңыз», «келе алмаймын», «жазылғым келеді»). A reply suggestion that ended with «no reply needed» for such a
#                    message swallowed a request (suggestion eval of 26.10: «Отмена завтра» followed by an emoji got no_reply), so the
#                    classifier turns it into a note for the manager (see Captain::ReplySuggestion::AgentOutcomeClassifier). A thanks that
#                    only names the action as done («Спасибо, что перенесли», «Благодарю за перенос», «Рахмет, жазылдым») asks for
#                    nothing: it stays a no_reply.
#   human_request?   the message explicitly asks for a person, an operator, an administrator or a call-back, demands to stop writing,
#                    or raises a legal/regulatory escalation («соедините с оператором», «можете позвонить?», «перестаньте мне писать»,
#                    «подам в суд», «маған жазбаңыз», «админге қосыңыз», «stop messaging me», «I will sue»). The router takes human_handoff
#   complaint?       complaints, dissatisfaction or refund demands without an explicit person/stop/legal demand («хочу пожаловаться»,
#                    «отдайте мои деньги», «шағым», «I need a refund»): routed to a complaint specialist when one qualifies, else staff.
#                    The router takes a human_handoff of
#                    the decision model for such a message whatever the include answers say; for any other message the most probable agent
#                    answers (see Captain::Runtime::DecisionRouter::Questions): the evals of 26.10 and 27.10 sent a question about free
#                    times for a child, the first message of a dialog, to staff.
#
# The text is compared in lower case with the Kazakh letters folded to the Russian ones (ә→а, ғ→г, қ→к, ң→н, ө→о, ұ→ү→у, һ→х, і→и),
# because patients write Kazakh on a Russian keyboard without them. A stem matches at the start of a word, with any ending.
module Captain::PatientIntent
  FOLDS = {
    'ё' => 'е', 'ә' => 'а', 'ғ' => 'г', 'қ' => 'к', 'ң' => 'н', 'ө' => 'о', 'ұ' => 'у', 'ү' => 'у', 'һ' => 'х', 'і' => 'и'
  }.freeze
  FOLD_PATTERN = Regexp.union(FOLDS.keys)

  # Cancel, move or make a visit (the stems are folded).
  BOOKING_CHANGE_STEMS = [
    # Russian: отмена, перенос, запись; «не смогу / не приду» is a cancellation
    'отмен', 'перенес', 'перенос', 'перезапис', 'передвин', 'сдвин', 'запиш', 'записат', 'записыв', 'не смогу', 'не сможем', 'не приду',
    'не придем', 'не успе', 'на другое время', 'на другой день',
    # Russian: other ways to say that the patient will not come («спасибо, не буду», «не получится», «не пойду», «не могу прийти»)
    'не буд(?:у|ем)(?![[:alpha:]])', 'не получ', 'не пойд', 'не выйд', 'не (?:могу|можем) (?:прий|прие)',
    # Kazakh: болдырмау, ауыстыру, көшіру, келе алмау, жазылу, жазып қою
    'болдырма', 'ауыстыр', 'кошир', 'келе алмай', 'бара алмай', 'келмей', 'бармай', 'жазыл', 'жазып кой', 'жазып бер', 'жазыныз', 'жазсаныз',
    'жойыныз', 'жойып', 'баска уакыт'
  ].freeze

  # A thanks (the stems are folded): «спасибо», «благодарю», «рахмет» and «рақмет», «алғыс», «thanks».
  THANKS_STEMS = %w[спасиб спс благодар рахмет ракмет алгыс thank thx].freeze

  # A greeting that opens or resumes a dialog (the stems are folded): «здравствуйте», «добрый день», «сәлеметсіз бе», «саламатсызьа».
  GREETING_STEMS = [
    'здравствуй', 'здраст', 'добр\p{L}+ (?:утр|ден|вечер|ноч)', 'привет', 'салеметсиз', 'саламатсыз', 'салем(?![[:alpha:]])',
    'кайырлы (?:тан|кун|кеш)', 'ассалаума', 'ассаляму', 'уагалейкум', 'hello(?![[:alpha:]])', 'hi(?![[:alpha:]])',
    'good (?:morning|afternoon|evening)'
  ].freeze

  # An answer that accepts what was offered (the stems are folded): «да», «ок», «хорошо», «подходит», «давайте», «жарайды», «иә», «yes».
  ACCEPT_STEMS = [
    'да(?![[:alpha:]])', 'ок(?:ей)?(?![[:alpha:]])', 'хорошо', 'ладно', 'подход', 'давайт', 'согласн', 'договорил', 'идет', 'отличн', 'устраивает',
    'удобно', 'жарайды', 'иа(?![[:alpha:]])', 'болады', 'макул', 'ok(?:ay)?(?![[:alpha:]])', 'yes', 'sure', 'fine'
  ].freeze

  # The patient says that they will come («буду», «придём», «приеду», «келемін», «барамыз»); a negation («не буду») is a booking_change?.
  COMING_STEMS = [
    'буд(?:у|ем)(?![[:alpha:]])', 'прид(?:у|ем)(?![[:alpha:]])', 'приед(?:у|ем)(?![[:alpha:]])', 'подъед', 'келем', 'барам', 'жетем'
  ].freeze

  # A question put in words, for the message that has no question mark (the stems are folded): «Спасибо, буду. Адрес какой»,
  # «рахмет, қашан келемін». «что» is left out (it is also the conjunction of «спасибо, что приняли»).
  QUESTION_STEMS = [
    'как(?![[:alpha:]])', 'какой', 'какая', 'какое', 'какие', 'каком', 'какого', 'где', 'когда', 'сколько', 'можно', 'почему', 'зачем', 'куда',
    'откуда', 'каков', 'кто(?![[:alpha:]])', 'ли(?![[:alpha:]])', 'кашан', 'кайда', 'кайсы', 'канша', 'калай', 'кандай', 'неге',
    'ким(?![[:alpha:]])', 'ма(?![[:alpha:]])', 'ме(?![[:alpha:]])', 'ба(?![[:alpha:]])', 'бе(?![[:alpha:]])', 'па(?![[:alpha:]])',
    'пе(?![[:alpha:]])'
  ].freeze

  # A time or a date in a text (the stems are folded): 10:00, 24.10, «завтра», «в четверг», «ертең», «в 10 часов», «25 октября».
  TIME_STEMS = [
    '\d{1,2}[:.]\d{2}(?!\d)', '\d{1,2}[./]\d{1,2}[./]\d{2,4}', '\d{1,2}[[:space:]]*(?:час|утра|вечера|дня|ночи)',
    'сегодня', 'завтра', 'послезавтра', 'понедельник', 'вторник', 'сред[ауые]', 'четверг', 'пятниц', 'суббот', 'воскресень',
    'январ', 'феврал', 'март', 'апрел', 'мая', 'июн', 'июл', 'август', 'сентябр', 'октябр', 'ноябр', 'декабр',
    'бугин', 'ертен', 'дуйсенби', 'сейсенби', 'сарсенби', 'бейсенби', 'жума', 'сенби', 'жексенби',
    'кантар', 'акпан', 'наурыз', 'сауир', 'мамыр', 'маусым', 'шилде', 'тамыз', 'кыркуйек', 'казан', 'караша', 'желтоксан',
    'today', 'tomorrow'
  ].freeze

  # An action named as done, in the words of a thanks («Спасибо, что перенесли», «Благодарю за перенос», «Рақмет, жазылдым»): it asks for
  # nothing, so it is no request to cancel, move or make a visit. Only the past tense, the short participle and the noun after «за» are
  # listed, never the imperative («отмените», «перенесите», «ауыстырыңыз»), which stays a request.
  DONE_STEMS = [
    # Russian: «отменили», «отменена», «перенесли», «перенесено», «передвинули», «сдвинуты», «за отмену», «за перенос»
    'отменил', 'отменен', 'перенесл', 'перенесен', 'перезаписал', 'передвинул', 'передвинут', 'сдвинул', 'сдвинут', 'за отмен', 'за перенос',
    'за перезапис',
    # Kazakh: «жазылдым», «жазылдық», «ауыстырдыңыз», «ауыстырғаныңызға», «көшірдіңіз», «көшірілді»
    'жазылд', 'ауыстырд', 'ауыстырг', 'коширд', 'коширг', 'коширил'
  ].freeze

  # Explicit requests for a live person, operator, administrator, call-back, demand to stop writing, or legal/regulatory escalation
  # The stems are folded. Stop requests are handled separately so a workspace can delegate them to its agent.
  HUMAN_STEMS = [
    # Russian: a person, an operator, an administrator, the front desk, a manager
    'оператор', 'менеджер', 'сотрудник', 'консультант', 'регистратур', 'ресепш', 'руководител', 'директор', 'главврач',
    'главн\p{L}* врач', 'начальник', 'начальств', 'живо\p{L}* человек', 'живо\p{L}* оператор', '(?:с|к) человек',
    'дай\p{L}* (?:живо\p{L}* )?человек', 'не бот', 'не робот', 'бот(?:а|у|ом|е|ы|ов)?(?![[:alpha:]])', 'робот(?:а|у|ом|е|ы|ов)?(?![[:alpha:]])',
    # Russian: a call, a call-back, to get in touch or to talk («позвоночник», «позвонок» and «позвоню» are no call)
    'позвон(?!о[кч]|к|ю)', 'перезвон', 'звон(?:и|ок|к)', 'набери(?:те)?(?![[:alpha:]])', 'свяж', 'связат', 'соедин', 'переключ',
    'переведит', 'позов', 'позвать', 'зовите', 'поговор', 'пообщ',
    # Russian: anybody alive there, the doctor in person, a demand to stop writing
    'кто живо\p{L}*', '(?:с|со) (?:врач|доктор)\p{L}* лично', 'лично (?:с|со) (?:врач|доктор)', 'обсуд\p{L}* лично',
    # Russian: a legal or regulatory matter
    'судебн', 'суд', 'иск', 'прокуратур', 'юрист', 'адвокат', 'полици', 'роспотреб', 'минздрав',
    'министерств', 'защит\p{L}* прав',
    # Kazakh: a person or an operator, a call-back, a demand to stop writing, a legal matter
    'тири адам', 'тири оператор', 'адаммен', 'акимши', 'кызметкер', 'басшы', 'бас даригер', 'байланыстыр', 'хабарлас', 'конырау', 'звонда',
    'сот', 'соттас', 'зангер', 'занды шара', 'прокуратура', 'денсаулык сактау министр', 'кукык коргау',
    # English: a person, a call-back, a demand to stop writing, or a legal/regulatory matter
    'operator', 'admin', 'manager', 'supervisor', 'director', 'human', 'real person', 'live person', 'live agent', 'real agent', 'human agent',
    'support agent', 'customer service', 'representative', 'staff', 'reception', 'call me', 'call back', 'callback', 'phone me',
    'talk to', 'talk with', 'speak to', 'speak with', 'connect me (?:to|with)', 'transfer me',
    'bot(?:s)?(?![[:alpha:]])', 'robot(?:s)?(?![[:alpha:]])', 'a person(?![[:alpha:]])', '(?:anyone|anybody|somebody) (?:there|alive)',
    'lawyer', 'attorney', 'lawsuit', 'legal action', 'su(?:e|es|ed|ing)(?![[:alpha:]])', 'court(?:s)?(?![[:alpha:]])',
    'police(?![[:alpha:]])', 'prosecut', 'ombudsman', 'ministry of health', 'health ministry', 'consumer protection'
  ].freeze

  STOP_CONTACT_STEMS = [
    'хватит (?:мне )?(?:писать|слать|присылать)', 'не пиши', 'не надо (?:мне )?писать', 'больше не пиш', 'не присылай', 'не шлите',
    'отпиш\p{L}* меня', 'отписат\p{L}* от рассылк', 'отстан', 'не беспокой', '(?:перестан|прекрат)\p{L}* (?:мне )?(?:писать|слать|присылать)',
    'жазбаныз', 'маган жазба', 'енди жазба', 'артык жазба', 'жаза берме', 'жазуды токтат', 'хабарлама жиберме', 'мазалама', 'мазамды алма',
    'stop (?:messaging|texting|writing|contacting|sending|spamming|bothering|harassing)', 'quit (?:messaging|texting|writing|contacting)',
    "(?:do not|don['’]?t|never) (?:message|text|write|contact|bother)", 'leave me alone', 'unsubscribe', 'opt out', 'opt-out'
  ].freeze
  STAFF_TARGET = '(?:админ(?!истратив)|руководств)\p{L}*'
  STAFF_TITLE = "(?:ваш\\p{L}* )?(?:жив\\p{L}* |старш\\p{L}* )?#{STAFF_TARGET}(?: (?:клиник|филиал|центр|отделени)\\p{L}*)?".freeze
  STAFF_REQUEST_END = '(?:[,\s]+(?:срочно|немедленно|к телефону|на минут(?:у|ку)|пожалуйста|(?:прямо )?сейчас))*(?=[,\s]*(?:[.!?;…？]|\z))'
  # A bare staff title or an explicit request for it. A vacancy or coordination with one's own management is not a request.
  DIRECT_STAFF_TARGET = /\A#{STAFF_TITLE}[[:punct:]]*\z/i

  # Complaints, dissatisfaction and refund demands (without an explicit demand for a live person, call or legal escalation). Clinics
  # with a dedicated patient-care / complaints agent can route these to that agent; clinics without one keep human_handoff.
  COMPLAINT_STEMS = [
    # Russian: a complaint, dissatisfaction, rude service («добро пожаловать» is no complaint)
    'жалов', 'пожаловат\p{L}*с', 'пожаловалс', 'жалоб', 'жалуюсь', 'пожалуюсь', 'претензи', 'недовол', 'не довол', 'возмущ', 'возмути', 'безобраз',
    'хамств', 'нахамил', 'нагруб', 'плох\p{L}* обслужив', 'ужасн\p{L}* обслужив',
    # Russian: a refund or compensation demand
    'возврат', 'верните', 'вернуть деньги', 'мои деньги', 'свои деньги', 'деньги назад', 'деньги обратно', 'отда\p{L}*(?: \p{L}+)? деньг',
    'возмест', 'компенсац', 'обман', 'мошенн',
    # Kazakh: a complaint, dissatisfaction, a refund
    'шагым', 'арыз', 'наразы', 'акшамды кайтар', 'кайтарыныз', 'кайтарым',
    # English: a complaint, a refund
    'complain', 'refund'
  ].freeze

  # \p{L} in a stem is a letter of the same word; spaces are any run of spaces. whole_word: the match takes the rest of the word too.
  def self.pattern(stems, whole_word: false)
    parts = stems.map { |stem| stem.gsub(' ', '[[:space:]]+') }
    Regexp.new("(?<![[:alpha:]])(?:#{parts.join('|')})#{'[[:alpha:]]*' if whole_word}", Regexp::IGNORECASE)
  end
  private_class_method :pattern

  BOOKING_CHANGE = pattern(BOOKING_CHANGE_STEMS)
  THANKS = pattern(THANKS_STEMS)
  GREETING = pattern(GREETING_STEMS)
  DONE = pattern(DONE_STEMS, whole_word: true)
  # «суд» and «иск» are whole words (not «судороги», «искать»), the others stems.
  HUMAN = pattern(HUMAN_STEMS - %w[суд иск сот])
  STOP_CONTACT = pattern(STOP_CONTACT_STEMS)
  GENERIC_STOP = pattern(['перестань', 'прекратите', 'прекрати(?![[:alpha:]])'])
  STAFF_REQUEST_STEMS = [
    '(?:можно(?: ли)?(?: мне)?|нуж(?:ен|на|но)|дайте(?: мне)?|мне(?: бы)?|хочу|пожалуйста),? ' \
    "(?:пожалуйста,? )?(?:(?:с|со|к) )?#{STAFF_TITLE}#{STAFF_REQUEST_END}",
    "#{STAFF_TITLE},? (?:нуж(?:ен|на|но)|можно(?: ли)?|пожалуйста|мне|хочу)#{STAFF_REQUEST_END}",
    "#{STAFF_TARGET} (?:керек|кос|сойлес|шакыр)"
  ].freeze
  STAFF_REQUEST = pattern(STAFF_REQUEST_STEMS)
  STAFF_RETELLING = pattern(["#{STAFF_TITLE} (?:сказал|сообщил|ответил|попросил|посоветовал|предложил|позвонил)\\p{L}*[^.!?;…]*"])
  WHOLE_WORD_HUMAN = /(?<![[:alpha:]])(?:суд|иск|сот)(?:у|а|е|ы|ом|ка|ке|та|те|ты|ти|тын|тин|тан|тен|пен)?(?![[:alpha:]])/
  COMPLAINT = pattern(COMPLAINT_STEMS)
  ACCEPT = pattern(ACCEPT_STEMS)
  COMING = pattern(COMING_STEMS)
  CLINIC_INQUIRY_STEMS = [
    'стоим', 'цен(?:а|ы|у|е|ой)(?![[:alpha:]])', 'прайс', 'свободн', 'окошк', 'окн(?:а|о)(?![[:alpha:]])',
    'расписани', 'график', 'адрес', 'прием', 'врем\p{L}* работ', 'режим работ', 'консультаци',
    'бага', 'бос уакыт', 'кесте', 'мекенжай', 'price', 'schedule', 'available', 'slot'
  ].freeze
  STAFF_TRANSFER_STEMS = [
    '(?:переда|перевед|перевож|перевод|перевел|перенаправ|переключ)\p{L}* ' \
    '(?:диалог |запрос |обращени\p{L}* |чат |клиент\p{L}* |пациент\p{L}* |вас )?(?:на |к )?(?:живо\p{L}* )?' \
    '(?:сотрудник|оператор|админ|менеджер|специалист|коллег|человек)',
    'кызметкерге (?:бер|тапсыр|багытта)',
    'transfer\p{L}* to (?:(?:a|an|the) )?(?:live |human )?(?:staff|human|operator|agent|admin|manager)',
    'hand\p{L}* off to (?:(?:a|an|the) )?(?:live |human )?(?:staff|human|operator|agent|admin|manager)'
  ].freeze

  QUESTION = pattern(QUESTION_STEMS)
  TIME_OR_DATE = pattern(TIME_STEMS)
  CLINIC_INQUIRY = pattern(CLINIC_INQUIRY_STEMS)
  STAFF_TRANSFER_CLAIM = pattern(STAFF_TRANSFER_STEMS)

  module_function

  # The patient asks to cancel, move or make a visit. A thanks that only names the action as done is no request: the words of that
  # action are left out of a thanks before the check, so «Спасибо, что перенесли» is none, while «Спасибо, перенесите на пятницу» is one.
  def booking_change?(text)
    folded = folded(text)
    return false unless folded.match?(BOOKING_CHANGE)
    return true unless folded.match?(THANKS)

    folded.gsub(DONE, ' ').match?(BOOKING_CHANGE)
  end

  # The patient explicitly asks for a live person, operator, call-back, stop-writing, or raises a legal/regulatory matter.
  def human_request?(text, stop_contact_handoff: true)
    normalized = folded(text)
    return true if normalized.match?(WHOLE_WORD_HUMAN) || normalized.match?(HUMAN)

    request = normalized.gsub(STAFF_RETELLING, '')
    return true if request.match?(DIRECT_STAFF_TARGET) || request.match?(STAFF_REQUEST)
    return stop_contact_handoff if normalized.match?(STOP_CONTACT)

    normalized.match?(GENERIC_STOP)
  end

  def stop_contact?(text)
    folded(text).match?(STOP_CONTACT)
  end

  # The patient complains, expresses dissatisfaction or asks for a refund/compensation.
  def complaint?(text)
    folded(text).match?(COMPLAINT)
  end

  def thanks?(text)
    folded(text).match?(THANKS)
  end

  # The patient greets the clinic («Здравствуйте», «Добрый день», «Сәлеметсіз бе», «Саламатсызьа», «Қайырлы күн»).
  def greeting?(text)
    folded = folded(text)
    folded.match?(GREETING) && !folded.match?(THANKS)
  end

  # The patient accepts what was offered («да», «ок», «хорошо, подходит», «жарайды»).
  def accepts?(text)
    folded(text).match?(ACCEPT)
  end

  # The patient says that they will come («спасибо, буду», «рахмет, келемін»).
  def confirms_visit?(text)
    folded(text).match?(COMING)
  end

  # The patient puts a question in words, with or without a question mark («Спасибо, буду. Адрес какой», «қашан келемін»).
  def question?(text)
    folded(text).match?(QUESTION)
  end

  def clinic_inquiry?(text)
    folded_text = folded(text)
    return false if folded_text.match?(THANKS) && !folded_text.match?(QUESTION) && !text.to_s.match?(/[?？]/)

    folded_text.match?(CLINIC_INQUIRY)
  end

  def actionable_request?(text)
    return false if text.to_s.squish.blank?

    booking_change?(text) || human_request?(text) || complaint?(text) || question?(text) || text.to_s.match?(/[?？]/) ||
      greeting?(text) || clinic_inquiry?(text) || (names_time?(text) && !thanks?(text) && !confirms_visit?(text))
  end

  def claims_staff_transfer?(text)
    return false if text.to_s.squish.blank?

    folded(text).match?(STAFF_TRANSFER_CLAIM)
  end

  # The text names a time or a date: 10:00, 24.10, «завтра», «в четверг», «ертең».
  def names_time?(text)
    folded(text).match?(TIME_OR_DATE)
  end

  # The clock times the text names («10:00», «9:30»), as HH:MM. A dotted number is a date («12.10»), never a clock time.
  def clock_times(text)
    text.to_s.scan(/(?<![\d:.])([01]?\d|2[0-3]):([0-5]\d)(?![\d:])/).map do |hour, minute|
      format('%<hour>02d:%<minute>s', hour: hour.to_i, minute: minute)
    end.uniq
  end

  def folded(text)
    text.to_s.downcase.gsub(FOLD_PATTERN, FOLDS).squish
  end
end
