# frozen_string_literal: true

# Deterministic zero-token pre-filter for empty, emoji-only, punctuation-only, sticker,
# media-placeholder, pure RU/KK/EN greeting/farewell, reaction, context-aware pure thanks,
# and non-evaluable admin replies (post-booking confirmations & WhatsApp auto-greetings).
class Captain::ShadowTraining::Prefilter # rubocop:disable Metrics/ClassLength
  NONTRIVIAL_ATTACHMENT_TYPES = %w[image file audio video].freeze
  TRAILING_ACK = '[.,!\s\p{Emoji_Presentation}\p{Extended_Pictographic}\uFE0F\u200D\u{1F3FB}-\u{1F3FF}]*\z'
  THANKS_PHRASE = '(?:(?:огромное|большое)\s+спасибо|спасибочки|' \
                  'спасибо(?:\s+(?:большое|огромное|вам|за\s+ответ|за\s+информацию|за\s+помощь))?|' \
                  'благодарю(?:\s+вас)?|спс|' \
                  '(?:(?:көп|коп|үлкен|улкен)\s+)?(?:рахмет|рақмет)(?:\s+(?:көп|коп|үлкен|улкен|сізге|сизге))?|' \
                  '(?:many\s+)?thanks(?:\s+(?:a\s+lot|so\s+much))?|thank\s+you(?:\s+so\s+much)?|appreciate\s+it|thx|ty)'
  CLOSING = /\A(?:(?:#{THANKS_PHRASE}[,\s]+)?(?:до\s+свидания|до\s+встречи|всего\s+доброго|всего\s+хорошего|
    хорошего\s+дня|спокойной\s+ночи|сау\s+болыңыз|сау\s+болыныз|аман\s+болыңыз|аман\s+болыныз|қайырлы\s+түн|кайырлы\s+тун|
    see\s+you|bye(?:\s+bye)?|goodbye|good\s+night))#{TRAILING_ACK}/ix
  THANKS_ONLY = /\A#{THANKS_PHRASE}#{TRAILING_ACK}/ix
  CLINIC_ACTION_PROMPT = /[?？]|(?<![[:alpha:]])(?:назовит|напишит|уточнит|сообщит|пришлит|отправ(?:ьте|ь(?![[:alpha:]])|ить)|
    выберит|подскаж|укажит|ответьт|дайте\s+знать|подтверд(?:ит[еь]|и(?![[:alpha:]])|ьте)|
    раста(?:ңыз|ныз|шы|у|(?![[:alpha:]]))|нақтыла|нактыла|хабарла|жібер|жибер|таңда|танда|көрсет|корсет|
    жауап\s+бер|confirm(?![[:alpha:]])|let\s+us\s+know|please)/ix
  PURE_GREETING = /\A(?:здравствуйте|здравствуй|привет(?:ствую)?|здрасьте|здрасте|
    добрый\s+(?:день|вечер)|доброе(?:\s+утро)?|доброй\s+ночи|доброго\s+времени\s+суток|
    сәлеметсіз\s*бе|салеметсиз\s*бе|сәлеметсіздер\s*ме|салеметсиздер\s*ме|
    сәламатсыз\s*ба|саламатсыз\s*ба|сәлем|салем|
    ассалаумағалейк[уү]м|ассалаумагалейкум|ассаляму\s+алейкум|
    (?:қайырлы|кайырлы)\s+(?:таң|тан|күн|кун|кеш)|
    hello|hi|hey|good\s+(?:morning|afternoon|evening))#{TRAILING_ACK}/ix
  MEDIA_PLACEHOLDER_TOKEN = '(?:sticker|стикер|photo|фото|image|картинка|video|видео|gif|audio|аудио|voice|голосовое|' \
                            'document|документ|файл|media|медиа)'
  MEDIA_PLACEHOLDER = /\A\s*(?:\[#{MEDIA_PLACEHOLDER_TOKEN}\]|<#{MEDIA_PLACEHOLDER_TOKEN}>|\(#{MEDIA_PLACEHOLDER_TOKEN}\))\s*\z/ix
  REACTION_TEXT = /\A(?:отреагировал(?:\(а\)|а)?\b|поставил(?:\(а\)|а)?\s+реакцию\b|понравилось\s+сообщение\b|
                     reacted\b|liked\s+(?:a|your)\s+message\b|(?:а?хах[ах]*|хех+|лол|ого|вау)[.!?\s]*\z)/ix

  BOOKING_CONFIRMATION_NEGATION = /(?<![[:alpha:]])(?:не\s+(?:были\s+)?записан[ыа]?|не\s+подтвержден[аоы]?|
    жазылма(?:ған|ган|ды)|жазылған\s+жоқ|расталма(?:ған|ган|ды)|
    not\s+(?:yet\s+)?(?:booked|scheduled|confirmed))(?![[:alpha:]])/ix
  BOOKING_CONFIRMATION_QUESTION = /(?<![[:alpha:]])(?:
    (?:вы|сіз|сиз)\s+(?:уже\s+|бұрын\s+)?(?:записаны|жазылды[ңн]ыз)\s*(?:ба|бе|ма|ме)|
    (?:жазылды[ңн]ыз(?:дар)?|расталды)\s*(?:ба|бе|ма|ме)|
    (?:подтвержден[аоы]?|записаны)\s+ли|
    (?:are|were|did|do|have|would|could|can)\s+you|
    is\s+your|
    или\s+(?:подобрать|выбрать|перенести|удобнее|лучше|другое|другую|на\s+другой)|
    or\s+(?:would\s+you|do\s+you|prefer|another|reschedule)|
    немесе\s+(?:басқа|ауыстыр)
  )(?![[:alpha:]])/ix
  BOOKING_CONFIRMATION_CONDITIONAL = /(?<![[:alpha:]])(?:
    если|когда|егер|болса(?:ңыз|ныз)?|в\s+случае\s+если|при\s+условии|
    if|unless|when|whether|in\s+case|provided\s+that|
    please\s+bring|возьмите\s+с\s+собой|приходите\s+натощак
  )(?![[:alpha:]])/ix
  BOOKING_PRICE_OR_INSTRUCTION = /(?<![[:alpha:]])(?:
    тг|тенге|теңге|kzt|руб(?:л\p{L}*)?|стоимост\p{L}*|стоит|цен[аыуе]|оплат\p{L}*|
    бағас\p{L}*|құны|төлем\p{L}*|cost\p{L}*|price\p{L}*|fee\p{L}*|payment|
    натощак|аш\s+қарын|тамақ\s+ішпе|ішпеңіз|жемеңіз|не\s+ешьте|не\s+пейте|нельзя|запрещ\p{L}*|
    fast(?:ing)?|do\s+not\s+eat|don['’]t\s+eat|before\s+the\s+(?:test|exam|appointment|procedure)|
    алдында\s+\d|за\s+\d+\s*(?:час|ч\.?|мин|дн|сут)|подготов\p{L}*|дайындық|
    приходите\s+за|arrive\s+\d+|возьмите|с\s+собой|bring|удостоверени|паспорт|направлени|жолдама|
    отменяет\p{L}*|переносит\p{L}*|
    работае[тм]\s+(?:с|от|до|\d)|открыт\p{L}*\s+(?:с|от|до|\d)|принимае[тм]\s+(?:с|от|до|\d)
  )(?![[:alpha:]])|[₸₽$€]/ix
  BOOKING_CONFIRMATION = /(?<![[:alpha:]])(?:
    (?:сіз\s+(?:сәтті\s+)?|сиз\s+(?:сатти\s+)?)?жазылды[ңн]ыз(?:дар)?(?![[:alpha:]])(?!\s*(?:ба|бе|ма|ме|\?))|
    жазба(?:ңыз|ныз)?\s+(?:сәтті\s+|сатти\s+)?расталды(?![[:alpha:]])|
    (?:сізді|сизди)\s+[^!?\n]{0,80}(?<![[:alpha:]])(?:жазды[қк]|тіркеп\s+қойдым|тиркеп\s+койдым|тіркеді[мк]|тиркеди[мк])(?![[:alpha:]])|
    қабылдауға\s+жазылды[ңн]ыз(?![[:alpha:]])|
    вы\s+(?:успешно\s+)?записаны(?![[:alpha:]])(?!\s*\?)|
    записаны\s*(?:[✅✔☑👍!.]|\z)|
    (?:я\s+|мы\s+)?записал[аи]?\s+(?:вас|реб[её]нка|пациента)(?![[:alpha:]])|
    (?:ваша\s+)?запись\s+(?:успешно\s+)?(?:подтверждена|оформлена|создана)(?![[:alpha:]])|
    (?:мы\s+)?(?:подтверждаем|подтвердили)\s+(?:вашу\s+)?запись(?![[:alpha:]])|
    you(?:['’]re|\s+are)\s+(?:successfully\s+)?(?:booked|scheduled)(?![[:alpha:]])(?!\s*\?)|
    (?:your\s+)?(?:appointment|booking)(?:\s+(?:with|for|at|on)\s+[^!?\n]{1,40})?\s+(?:is\s+|has\s+been\s+)?confirmed(?![[:alpha:]])|
    successfully\s+booked\s+(?:for|on|at)(?![[:alpha:]])
  )/ix
  BOOKING_CONFIRMATION_CORE = /(?<![[:alpha:]])(?:
    (?:сіз\s+(?:сәтті\s+)?|сиз\s+(?:сатти\s+)?)?жазылды[ңн]ыз(?:дар)?|
    жазба(?:ңыз|ныз)?\s+(?:сәтті\s+|сатти\s+)?расталды|
    қабылдауға\s+жазылды[ңн]ыз|
    сізді|сизди|жазды[қк]|тіркеп\s+қойдым|тиркеп\s+койдым|тіркеді[мк]|тиркеди[мк]|
    вы\s+(?:успешно\s+)?записаны|записаны|
    (?:я\s+|мы\s+)?записал[аи]?\s+(?:вас|реб[её]нка|пациента)|
    (?:ваша\s+)?запись\s+(?:успешно\s+)?(?:подтверждена|оформлена|создана)|
    (?:мы\s+)?(?:подтверждаем|подтвердили)\s+(?:вашу\s+)?запись|
    you(?:['’]re|\s+are)\s+(?:successfully\s+)?(?:booked|scheduled)|
    (?:your\s+)?(?:appointment|booking)\s+(?:is\s+|has\s+been\s+)?confirmed|(?:is\s+|has\s+been\s+)?confirmed|
    successfully\s+booked
  )(?![[:alpha:]])/ix
  BOOKING_METADATA_LINE = /\A\s*(?:
    адрес|филиал|клиника|врач|доктор|специалист|пациент|клиент|услуга|дата|время|кабинет|этаж|
    мекенжай(?:ы)?|дәрігер|маман|қызмет|күні|уақыты|
    address|location|clinic|branch|doctor|specialist|patient|service|date|time|room|floor
  )\s*:\s*[^!?;]{1,80}\z/ix
  BOOKING_POLITE_PHRASE = /(?<![[:alpha:]])(?:
    (?:мы\s+)?жд[её]м\s+вас(?:\s+в\s+нашей\s+клинике)?|
    будем\s+рады\s+(?:вас\s+)?видеть|до\s+встречи|хорошего\s+дня|
    (?:сізді\s+)?күтеміз|көріскенше|
    see\s+you(?:\s+(?:then|soon|there))?|
    (?:we\s+)?look(?:ing)?\s+forward\s+to\s+seeing\s+you|
    хорошо|отлично|готово|да|ок|окей|жақсы|дайын|иә|ok|okay|great|done|sure|all\s+set|
    #{THANKS_PHRASE}
  )(?![[:alpha:]])/ix
  BOOKING_ADDRESS_CLAUSE = %r{(?<![[:alpha:]])(?:
    (?:по\s+адресу|адрес\s*:|мекенжай(?:ы)?\s*:|address\s*:|location\s*:)\s*
      (?:(?:ул|улица|пр|проспект|мкр|көш|көшесі|б-р|бульвар|дом|д|стр|st|ave|blvd)\.?\s+)?
      [\p{L}\d№\#-]+(?:(?:,\s*|\s+|/)(?:(?:д|дом|стр|корп|кв|оф)\.?\s*)?[\p{L}\d№\#-]+){0,4}
  )(?=[.,!;\n\s]|\z)}ix
  BOOKING_SPECIALIST_CLAUSE = /(?<![[:alpha:]])(?:
    врач\p{L}*|доктор\p{L}*|дәрігер\p{L}*|специалист\p{L}*|маман\p{L}*|
    терапевт\p{L}*|кардиолог\p{L}*|педиатр\p{L}*|гинеколог\p{L}*|невролог\p{L}*|
    дерматолог\p{L}*|уролог\p{L}*|эндокринолог\p{L}*|офтальмолог\p{L}*|хирург\p{L}*|
    стоматолог\p{L}*|лор\p{L}*|гастроэнтеролог\p{L}*|травматолог\p{L}*|аллерголог\p{L}*|
    онколог\p{L}*|маммолог\p{L}*|ревматолог\p{L}*|психолог\p{L}*|психиатр\p{L}*|
    ортопед\p{L}*|пульмонолог\p{L}*|проктолог\p{L}*|флеболог\p{L}*|узист\p{L}*|
    косметолог\p{L}*|массажист\p{L}*|
    dr\.?|doctor|specialist|therapist|cardiologist|pediatrician|dentist|surgeon|
    gynecologist|neurologist|dermatologist
  )(?:\s+(?-i:\p{Lu}\p{L}+)|\s*(?-i:\p{Lu}\.)){0,4}(?![[:alpha:]])/ix
  BOOKING_ROOM_CLAUSE = /(?<![[:alpha:]])(?:
    (?:каб(?:инет\p{L}*|\.)?|комн(?:ата|\.)?|офис|окно|этаж|қабат\p{L}*|room|rm\.?|office|suite|floor|cabinet)
      \s*(?:№|\#)?\s*\d+[[:alpha:]]?(?:[-–]\d+)?|
    \d+(?:-?(?:й|я|ші|шы))?\s*(?:каб(?:инет\p{L}*|\.)?|этаж|қабат\p{L}*)
  )(?![[:alpha:]])/ix
  BOOKING_DATE_TIME_CLAUSE = %r{(?<!\d)(?:
    \d{1,2}[./-]\d{1,2}(?:[./-]\d{2,4})?(?:\s*-?\s*(?:ге|ға|ке|қа|на|не|де|да|те|та))?|
    \d{1,2}[:.]\d{2}(?:\s*(?:am|pm))?(?:\s*-?\s*(?:ге|ға|ке|қа|де|да|те|та))?(?:\s*[-–—]\s*\d{1,2}[:.]\d{2}(?:\s*(?:am|pm))?)?
  )(?!\d)|(?<![[:alpha:]])(?:
    сегодня|завтра|послезавтра|бүгін(?:гі)?|ертең(?:гі)?|ертен(?:ги)?|бүрсігүні|today|tomorrow|
    понедельник\p{L}*|вторник\p{L}*|сред[уеа]|четверг\p{L}*|пятниц[уеа]|суббот[уеа]|воскресень\p{L}*|
    пн|вт|ср|чт|пт|сб|вс|
    дүйсенбі\p{L}*|сейсенбі\p{L}*|сәрсенбі\p{L}*|бейсенбі\p{L}*|жұма\p{L}*|сенбі\p{L}*|жексенбі\p{L}*|
    monday|tuesday|wednesday|thursday|friday|saturday|sunday|mon|tue|wed|thu|fri|sat|sun|
    (?:\d{1,2}\s+)?(?:
      январ\p{L}*|феврал\p{L}*|март\p{L}*|апрел\p{L}*|ма[яйе]|июн\p{L}*|июл\p{L}*|август\p{L}*|
      сентябр\p{L}*|октябр\p{L}*|ноябр\p{L}*|декабр\p{L}*|
      қаңтар\p{L}*|ақпан\p{L}*|наурыз\p{L}*|сәуір\p{L}*|мамыр\p{L}*|маусым\p{L}*|
      шілде\p{L}*|тамыз\p{L}*|қыркүйек\p{L}*|қазан\p{L}*|қараша\p{L}*|желтоқсан\p{L}*|
      jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|
      sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?
    )(?:\s+\d{1,2}(?:st|nd|rd|th)?)?(?:\s+\d{4})?|
    сағат|сағ\.?|года|жыл\p{L}*|г\.|ж\.
  )(?![[:alpha:]])}ix
  BOOKING_SERVICE_NOUN = /(?<![[:alpha:]])(?:
    при[её]м\p{L}*|консультаци\p{L}*|осмотр\p{L}*|обследовани\p{L}*|узи|экг|мрт|кт|рентген|
    анализ\p{L}*|чек-?ап\p{L}*|қабылдау\p{L}*|кеңес\p{L}*|тексеру\p{L}*|талдау\p{L}*|
    appointment|consultation|check-?up|visit|exam(?:ination)?|ultrasound|scan
  )(?![[:alpha:]])/ix
  BOOKING_FILLER_TOKENS = /(?<![[:alpha:]])(?:
    на|в|во|к|ко|у|по|и|вы|вас|вам|мы|я|ваша|ваш|реб[её]нка|пациента|
    сіз|сиз|сәтті|сатти|успешно|
    for|on|at|with|in|to|the|a|an|your|you|we|and
  )(?![[:alpha:]])/ix

  UNAMBIGUOUS_AUTO_GREETING = /(?<![[:alpha:]])(?:
    (?:спасибо|благодарим)\s+за\s+сообщение|
    (?:сіздің\s+|сиздин\s+)?хабарлама(?:ңыз|ныз)\s+(?:үшін|ушин)\s+(?:рақмет|рахмет)|
    thank(?:s|\s+you)\s+for\s+(?:your\s+message|contacting\s+us|reaching\s+out)|
    в\s+данный\s+момент\s+мы\s+не\s+можем\s+ответить|
    сейчас\s+(?:мы\s+не\s+на\s+месте|мы\s+не\s+в\s+сети|нерабочее\s+время)|
    қазір\s+біз\s+жауап\s+бере\s+алмаймыз|
    казир\s+биз\s+жауап\s+бере\s+алмаймыз|
    қазір\s+жұмыс\s+уақыты\s+емес|
    we(?:['’]re|\s+are)\s+(?:currently\s+)?(?:not\s+available|unavailable|away|closed|out\s+of\s+office)
      (?:\s+(?:right\s+now|at\s+the\s+moment|at\s+this\s+time))?|
    это\s+автоматическое\s+сообщение|автоматический\s+ответ|automated\s+reply
  )(?![[:alpha:]])/ix
  AUTO_ACK_OPENER = /(?<![[:alpha:]])(?:(?:спасибо|благодарим)\s+за\s+обращение|
    мы\s+получили\s+ваше\s+сообщение|ваше\s+сообщение\s+получено|
    хабарласқаныңыз\s+(?:үшін|ушин)\s+(?:рақмет|рахмет)|
    бізге\s+жазғаныңыз\s+(?:үшін|ушин)\s+(?:рақмет|рахмет)|
    біз\s+сіздің\s+хабарламаңызды\s+алдық|
    we\s+(?:have\s+)?received\s+your\s+message)(?![[:alpha:]])/ix
  AUTO_DEFERRED_PROMISE = /(?<![[:alpha:]])(?:
    (?:(?:мы|наш(?:и)?\s+(?:менеджер(?:ы)?|администратор(?:ы)?|оператор(?:ы)?|специалист(?:ы)?))\s+)?
      (?:обязательно\s+|сразу\s+|скоро\s+)?(?:ответим|ответит)(?:\s+вам)?
      (?:[,\s]+(?:в\s+ближайшее\s+время|как\s+только(?:\s+(?:освободимся|сможем))?|скоро|позже|в\s+рабочее\s+время))|
    (?:(?:мы|наш(?:и)?\s+(?:менеджер(?:ы)?|администратор(?:ы)?|оператор(?:ы)?|специалист(?:ы)?))\s+)?
      (?:скоро\s+(?:ответим|ответит)(?:\s+вам)?)|
    (?:(?:мы|наш(?:и)?\s+(?:менеджер(?:ы)?|администратор(?:ы)?|оператор(?:ы)?|специалист(?:ы)?))\s+)?
      (?:свяжемся|свяжется)\s+с\s+вами[,\s]+(?:в\s+ближайшее\s+время|скоро|как\s+только(?:\s+(?:освободимся|сможем))?|в\s+рабочее\s+время)|
    (?:біз\s+|биз\s+|(?:біздің\s+)?(?:менеджер\p{L}*|оператор\p{L}*|әкімші\p{L}*|маман\p{L}*)\s+)?
      (?:(?:сізге|сизге)\s+)?(?:жақын\s+арада|жакын\s+арада|жұмыс\s+уақытында|босаған\s+бойда|мүмкіндігінше\s+тезірек)
      (?:\s+міндетті\s+түрде)?\s+(?:(?:сізге|сизге)\s+)?(?:жауап\s+(?:береміз|береді|береди)|хабарласа(?:мыз|ды))|
    (?:(?:we(?:\s+will|['’]ll)?|our\s+team\s+will|will)\s+)?
      (?:get\s+back\s+to\s+you(?:\s+(?:shortly|soon|as\s+soon\s+as\s+possible|as\s+soon\s+as\s+we\s+can))?|
       (?:respond|reply)(?:\s+to\s+you)?\s+(?:shortly|soon|as\s+soon\s+as\s+possible|as\s+soon\s+as\s+we\s+can))
  )(?![[:alpha:]])/ix
  AUTO_GREETING_SALUTATION = /(?<![[:alpha:]])(?:
    здравствуйте|здравствуй|добрый\s+(?:день|вечер)|доброе(?:\s+утро)?|доброй\s+ночи|доброго\s+времени\s+суток|
    привет(?:ствуем(?:\s+вас)?)?|сәлеметсіз(?:\s*бе)?|салеметсиз(?:\s*бе)?|
    сәлеметсіздер\s*ме|салеметсиздер\s*ме|сәламатсыз\s*ба|саламатсыз\s*ба|сәлем|салем|
    (?:қайырлы|кайырлы)\s+(?:таң|тан|күн|кун|кеш)|hello|hi|welcome|good\s+(?:morning|afternoon|evening)
  )(?![[:alpha:]])/ix
  AUTO_HELP_PROMPT = /(?<![[:alpha:]])(?:
    (?:пожалуйста[,\s]+)?(?:сообщите|напишите|расскажите|уточните|подскажите)[,\s]+
      (?:чем|как)\s+(?:мы\s+можем|я\s+могу|могу|можем)\s+(?:вам\s+)?помочь|
    (?:чем|как)\s+(?:мы\s+можем|я\s+могу|могу|можем)\s+(?:вам\s+)?помочь|
    (?:пожалуйста[,\s]+)?(?:оставьте|напишите)\s+(?:ваш\s+)?вопрос|
    (?:сізге\s+|сизге\s+)?(?:қалай|калай)\s+(?:көмектесе|комектесе)\s+(?:аламыз|аламын)|
    (?:сұрағыңызды|сурагынызды)\s+(?:жазыңыз|жазыныз|қалдырыңыз|калдырыныз)|
    (?:қандай|кандай)\s+(?:сұрағыңыз|сурагыныз)\s+бар|
    (?:please\s+)?(?:let\s+us\s+know\s+)?how\s+(?:(?:we|i)\s+can|(?:can|may)\s+(?:we|i))\s+help(?:\s+you)?
  )(?![[:alpha:]])/ix
  WELCOME_SEGMENT_STOP = '[^\n.!?,;:—–\u{1F4CD}\u{1F552}\u{23F0}\u{1F4DE}\u{260E}\u{1F310}\u{1F3E5}\u{1FA7A}]'
  CLINIC_WELCOME_OPENER = /(?<![[:alpha:]])(?:
    (?:спасибо|благодарим)[,\s]+(?:что\s+обратились|за\s+обращение)\s+(?:в|к)\s+#{WELCOME_SEGMENT_STOP}{1,100}|
    (?:вы\s+обратились|добро\s+пожаловать)\s+в\s+#{WELCOME_SEGMENT_STOP}{1,100}|
    вас\s+приветствует\s+#{WELCOME_SEGMENT_STOP}{1,100}|
    (?:сіз|сиз)\s+#{WELCOME_SEGMENT_STOP}{1,120}(?:хабарластыңыз|хабарластыныз|жүгіндіңіз|жугиндиниз)|
    (?:қош\s+келдіңіз|кош\s+келдиниз)(?:дер)?|
    thank(?:s|\s+you)\s+for\s+contacting\s+#{WELCOME_SEGMENT_STOP}{1,100}|
    welcome\s+to\s+#{WELCOME_SEGMENT_STOP}{1,100}
  )/ix
  WELCOME_BOILERPLATE_CLAUSE = /(?:\A|\n|[📍🕒⏰📞☎️🌐🏥🩺])\s*(?:
    адрес|мекен-?жай(?:ы)?|график\s+работы|режим\s+работы|жұмыс\s+уақыты|
    тел(?:\.|ефон)?|instagram|инстаграм|2гис|2gis|сайт|наш\s+сайт
  )\s*[:\-–]?\s*(?:
    (?<![[:alpha:]])(?:ул|пр|г|д|кв|мкр|тел|көш|үй)\.|
    [^\n!?.📍🕒⏰📞☎️🌐🏥🩺]|
    \.(?![^\S\n]+(?-i:\p{Lu}))
  ){0,160}/ix
  WELCOME_TEMPLATE_BOILERPLATE = /(?<![[:alpha:]])(?:
    адрес\s*:|мекен-?жай(?:ы)?\s*:|график\s+работы\s*:|режим\s+работы\s*:|жұмыс\s+уақыты\s*:|
    тел(?:\.|ефон)?\s*:|instagram\s*:|2гис|2gis|сайт\s*:|наш\s+сайт
  )|[📍🕒⏰📞☎️🌐🏥🩺]/ix
  WELCOME_TEMPLATE_CLINICAL_FACT = /(?<![[:alpha:]])(?:
    тг|тенге|теңге|kzt|руб(?:л\p{L}*)?|стоимост\p{L}*|стоит|цен[аыуе]|оплат\p{L}*|
    бағас\p{L}*|құны|төлем\p{L}*|cost\p{L}*|price\p{L}*|fee\p{L}*|
    натощак|аш\s+қарын|тамақ\s+ішпе|подготов\p{L}*|дайындық|fast(?:ing)?|
    направлени\p{L}*|жолдама|удостоверени\p{L}*|возьмите\s+с\s+собой|
    в\s+отпуск\p{L}*|на\s+больничн\p{L}*|не\s+принимает|записи\s+нет|слот\p{L}*\s+занят\p{L}*|
    записал[аи]?|записаны|жазылды[ңн]ыз|келе\s+аласыз|жоқ|жок|
    свободн\p{L}*\s+(?:окн\p{L}*|окош\p{L}*|врем\p{L}*|слот\p{L}*)|
    есть\s+(?:окн\p{L}*|окош\p{L}*|время|место|запись)|
    бос\s+(?:уақыт|орын|слот)|
    мож(?:ем|но)\s+(?:вас\s+)?(?:записат|принят|подойти)
  )(?![[:alpha:]])|[₸₽$€]/ix
  AUTO_TEMPLATE_CONNECTOR = /(?<![[:alpha:]])(?:и|а|но|пожалуйста|және|бірақ|өтінеміз|and|but|please)(?![[:alpha:]])/ix
  AUTO_TEMPLATE_CLAUSES = [
    UNAMBIGUOUS_AUTO_GREETING,
    AUTO_ACK_OPENER,
    AUTO_DEFERRED_PROMISE,
    AUTO_HELP_PROMPT,
    AUTO_GREETING_SALUTATION,
    AUTO_TEMPLATE_CONNECTOR
  ].freeze
  SHORT_HUMAN_ACK_PHRASE = /(?:
    хорошо|отлично|ладно|понял[аи]?|я\s+вас\s+понял[аи]?|принят[оа]?|договорились|
    ок(?:ей)?|окей|пожалуйста|
    жақсы|жаксы|жарайды|түсіндім|тусиндим|қабылданды|кабылданды|келістік|келистик|
    білемін|билемин|білемн|билемн|білем|билем|
    ok(?:ay)?|got\s+it|understood|noted|alright|all\s+right|
    #{THANKS_PHRASE}
  )/ix
  SHORT_HUMAN_ACK_REPLY = /\A(?:(?:#{AUTO_GREETING_SALUTATION}[\s,!.]*)?#{SHORT_HUMAN_ACK_PHRASE})#{TRAILING_ACK}/ix

  BOOKING_DETAIL_CLAUSES = [
    BOOKING_CONFIRMATION_CORE,
    AUTO_GREETING_SALUTATION,
    BOOKING_POLITE_PHRASE,
    BOOKING_ADDRESS_CLAUSE,
    BOOKING_SPECIALIST_CLAUSE,
    BOOKING_ROOM_CLAUSE,
    BOOKING_DATE_TIME_CLAUSE,
    BOOKING_SERVICE_NOUN,
    BOOKING_FILLER_TOKENS
  ].freeze

  class << self
    def skip?(message, text = nil, clinic_text: nil)
      return true if message.nil?
      return true if sticker_message?(message)
      return false if nontrivial_attachment?(message)

      body = text.nil? ? message.content.to_s.strip : text
      return true if unconditional_skip?(message, body)
      return false if clinic_action_prompt?(clinic_text)

      contextual_trivial_text?(body)
    end

    def skip_human_reply?(message, text = nil, include_short_ack: false)
      human_reply_skip_reason(message, text, include_short_ack: include_short_ack).present?
    end

    def human_reply_skip_reason(message, text = nil, include_short_ack: false)
      body = extract_body(message, text)
      return nil if body.blank?
      return 'auto_greeting_reply' if auto_greeting_reply?(body)
      return 'booking_confirmation_reply' if booking_confirmation_reply?(body)

      'short_non_substantive_human_reply' if include_short_ack && short_non_substantive_human_reply?(body)
    end

    def extract_body(message, text)
      (text.nil? ? message&.content : text).to_s.strip
    end

    # Pure greetings, punctuation/emoji-only replies (e.g. "+", "👍"), or bare acknowledgments
    # ("Да", "Хорошо", "Я вас поняла") after consecutive-message aggregation carry no verifiable
    # clinical facts and otherwise inflate false `uncertain` verdicts. Never skips "Нет"/"Жоқ"/"No".
    def short_non_substantive_human_reply?(text)
      body = text.to_s.strip
      return false if body.blank? || body.match?(/[?？\d]/)

      short_ack_line?(body) || multiline_short_ack?(body)
    end

    def booking_confirmation_reply?(text)
      body = text.to_s.strip
      return false if body.blank? || body.match?(/[?？]/)
      return false if non_affirmative_booking_reply?(body) || body.match?(BOOKING_PRICE_OR_INSTRUCTION)
      return false unless body.match?(BOOKING_CONFIRMATION)

      pure_booking_confirmation?(body)
    end

    def auto_greeting_reply?(text)
      body = text.to_s.strip
      return false if body.blank?
      return true if clinic_welcome_template?(body)
      return false unless auto_greeting_signal?(body)

      residual = strip_auto_greeting_clauses(body)
      !residual.match?(/[\p{L}\p{N}]/)
    end

    def passive_acknowledgement?(text, clinic_text)
      !text.match?(/[?？]/) && text.match?(THANKS_ONLY) && !clinic_action_prompt?(clinic_text)
    end

    def needs_clinic_context?(text)
      body = text.to_s.strip
      contextual_trivial_text?(body) || (body.match?(THANKS_ONLY) && !body.match?(/[?？]/))
    end

    def nontrivial_attachment?(message)
      attachments = message.attachments if message.respond_to?(:attachments)
      return false if attachments.nil?
      return attachments.exists?(file_type: NONTRIVIAL_ATTACHMENT_TYPES) if unloaded_relation?(attachments)

      Array(attachments).any? { |att| nontrivial_file_type?(att) }
    end

    def clinic_action_prompt?(clinic_text)
      clinic_text.to_s.match?(CLINIC_ACTION_PROMPT)
    end

    private

    def non_affirmative_booking_reply?(body)
      body.match?(BOOKING_CONFIRMATION_NEGATION) ||
        body.match?(BOOKING_CONFIRMATION_QUESTION) ||
        body.match?(BOOKING_CONFIRMATION_CONDITIONAL)
    end

    def auto_greeting_signal?(body)
      body.match?(UNAMBIGUOUS_AUTO_GREETING) ||
        (body.match?(AUTO_ACK_OPENER) && body.match?(AUTO_DEFERRED_PROMISE)) ||
        body.match?(AUTO_HELP_PROMPT)
    end

    def clinic_welcome_template?(body)
      return false unless body.match?(CLINIC_WELCOME_OPENER)
      return false if body.match?(WELCOME_TEMPLATE_CLINICAL_FACT)
      return false unless welcome_template_companion?(body)

      residual = strip_welcome_template_clauses(body)
      !residual.match?(/[\p{L}\p{N}]/)
    end

    def welcome_template_companion?(body)
      body.match?(AUTO_DEFERRED_PROMISE) ||
        body.match?(AUTO_HELP_PROMPT) ||
        body.match?(WELCOME_TEMPLATE_BOILERPLATE)
    end

    def strip_welcome_template_clauses(body)
      stripped = body.gsub(CLINIC_WELCOME_OPENER, ' ').gsub(WELCOME_BOILERPLATE_CLAUSE, ' ')
      strip_auto_greeting_clauses(stripped)
    end

    def short_ack_line?(line)
      non_alphanumeric?(line) || line.match?(PURE_GREETING) || line.match?(SHORT_HUMAN_ACK_REPLY)
    end

    def multiline_short_ack?(body)
      lines = body.split(/\r?\n/).map(&:strip).reject(&:blank?)
      lines.size > 1 && lines.all? { |line| short_ack_line?(line) }
    end

    def pure_booking_confirmation?(body)
      body.split(/\r?\n/).all? do |line|
        trimmed = line.strip
        next true if trimmed.blank? || trimmed.match?(BOOKING_METADATA_LINE)

        residual = strip_booking_detail_clauses(trimmed)
        !residual.match?(/[\p{L}\p{N}]/)
      end
    end

    def strip_booking_detail_clauses(line)
      BOOKING_DETAIL_CLAUSES.reduce(line) { |remaining, pattern| remaining.gsub(pattern, ' ') }
    end

    def strip_auto_greeting_clauses(body)
      AUTO_TEMPLATE_CLAUSES.reduce(body) { |remaining, pattern| remaining.gsub(pattern, ' ') }
    end

    def unconditional_skip?(message, body)
      body.blank? || body.match?(MEDIA_PLACEHOLDER) || non_alphanumeric?(body) ||
        body.match?(CLOSING) || reaction_attributes?(message)
    end

    def unloaded_relation?(attachments)
      attachments.respond_to?(:loaded?) && !attachments.loaded? && attachments.respond_to?(:exists?)
    end

    def nontrivial_file_type?(attachment)
      attachment.respond_to?(:file_type) && NONTRIVIAL_ATTACHMENT_TYPES.include?(attachment.file_type.to_s)
    end

    def non_alphanumeric?(body)
      !body.match?(/[\p{L}\p{N}]/)
    end

    def contextual_trivial_text?(body)
      body.match?(PURE_GREETING) || body.match?(REACTION_TEXT)
    end

    def sticker_message?(message)
      return true if message.respond_to?(:content_type) && message.content_type.to_s == 'sticker'

      attrs = message.content_attributes if message.respond_to?(:content_attributes)
      attrs.is_a?(Hash) && (attrs['sticker'].present? || attrs[:sticker].present?)
    end

    def reaction_attributes?(message)
      attrs = message.content_attributes if message.respond_to?(:content_attributes)
      attrs.is_a?(Hash) && (attrs['reaction'].present? || attrs[:reaction].present? ||
        [true, 'true'].include?(attrs['is_reaction'] || attrs[:is_reaction]))
    end
  end
end
