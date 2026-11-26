# frozen_string_literal: true

require 'openssl'
require_relative 'pii_name_lexicon'
require_relative 'pii_shadow_auditor'

module Llm; end

# Reversible, tenant- and conversation-scoped server-side PII pseudonymization vault.
# Masks contact card full names (FIO), emails, and free-text/structured phone numbers into deterministic
# session tokens ([PII_NAME_XXXXXXXX], [PII_PHONE_XXXXXXXX], [PII_EMAIL_XXXXXXXX]) before prompts/payloads
# leave OneLink, while preserving clinic doctors, services, clinic KB phones/emails, prices, dates, times,
# and detokenizing back strictly inside the same (account_id, scope_id) for built-in tools and customer replies.
# rubocop:disable Metrics/ModuleLength, Metrics/CollectionLiteralLength
module Llm::PiiSessionPseudonymizer
  THREAD_KEY = :llm_pii_session_pseudonymizer_scope
  REDIS_KEY_PREFIX = 'pii_vault:v1'
  REDIS_TTL_SECONDS = 7.days.to_i
  REDIS_HYDRATE_NAMES_LIMIT = 50
  WHITELIST_TTL_SECONDS = 300
  WHITELIST_CACHE_MAX_ENTRIES = 256
  TOKEN_PATTERN = /\[PII_(NAME|PHONE|EMAIL)_([0-9A-F]{8})\]/
  REDACTED_PLACEHOLDER = '[СКРЫТО]'
  REDACTED_PHONE_PLACEHOLDER = '[ТЕЛЕФОН СКРЫТ]'
  REDACTED_EMAIL_PLACEHOLDER = '[EMAIL СКРЫТ]'

  RAW_TECHNICAL_PLACEHOLDER_PATTERN = /
    \[(?:REDACTED|IIN(?:_TOKEN)?(?:_[A-Z0-9_]+)?|PHONE|EMAIL|NAME|PII(?:_[A-Z0-9_]+)?)\] |
    \{\{\s*(?:PII_[A-Z0-9_]+|IIN(?:_TOKEN)?(?:_[A-Z0-9_]+)?|REDACTED)\s*\}\} |
    <\s*(?:PII_[A-Z0-9_]+|IIN(?:_TOKEN)?(?:_[A-Z0-9_]+)?|REDACTED)\s*>
  /xi

  PHONE_HSEP = "[ \t\u00A0\u202F().\u2010-\u2015-]"
  KZ_CIS_PHONE_PATTERN = /
    (?<![0-9A-Za-z_])
    (?:\+7|8|7)#{PHONE_HSEP}*[34789]\d{2}
    (?:
      #{PHONE_HSEP}*\d{3}#{PHONE_HSEP}*\d{2}#{PHONE_HSEP}*\d{2} |
      \d#{PHONE_HSEP}*\d{2}#{PHONE_HSEP}*\d{2}#{PHONE_HSEP}*\d{2}
    )
    (?!\d)
  /x
  LOCAL_MOBILE_TEN_DIGIT_PHONE_PATTERN = /
    (?<![0-9A-Za-z_+])
    \(?(?:9\d{2}|70[0-8]|747|75[01]|76[0-4]|77[15678])\)?
    [ \t\u00A0\u202F.\u2010-\u2015-]*\d{3}
    [ \t\u00A0\u202F.\u2010-\u2015-]*\d{2}
    [ \t\u00A0\u202F.\u2010-\u2015-]*\d{2}
    (?!\d)
  /x
  LOCAL_GEO_TEN_DIGIT_PHONE_PATTERN = /
    (?<![0-9A-Za-z_+])
    (?:
      \((?:7[12]\d|[348]\d{2})\)#{PHONE_HSEP}* |
      (?:7[12]\d|[348]\d{2})[ \t\u00A0\u202F.\u2010-\u2015-]+
    )
    \d{3}[ \t\u00A0\u202F.\u2010-\u2015-]*\d{2}[ \t\u00A0\u202F.\u2010-\u2015-]*\d{2}
    (?!\d)
  /x
  INTL_PHONE_PATTERN = /
    (?<![0-9A-Za-z_])
    (?:
      \+(?:374|373|993)#{PHONE_HSEP}*(?:\d#{PHONE_HSEP}*){7}\d |
      \+(?:995|996|998|992|994|375|380|971)#{PHONE_HSEP}*(?:\d#{PHONE_HSEP}*){8}\d |
      \+(?:90|1|44|49)#{PHONE_HSEP}*(?:\d#{PHONE_HSEP}*){8,11}\d
    )
    (?!\d)
  /x
  BARE_GEO_TEN_DIGIT_PHONE_PATTERN = /(?<![0-9A-Za-z_+])(?:7[12]\d|[348]\d{2})\d{7}(?!\d)/
  PHONE_CONTEXT_LOOKBACK_CHARS = 180
  PHONE_CONTEXT_TRAILING_COLON_NEWLINE = /: *(?:\r?\n) *\z/
  PHONE_CONTEXT_SAFE_PAREN_PATTERN = %r{\([а-яёәіңғүұқөһa-z ,./'\u2019—–-]{1,80}\)}iu
  PHONE_CONTEXT_ABBREV_END_PATTERN = /(?:\A|[^[:alpha:]])(?:тел|tel|no|доп|конт|моб|раб|дом|гор)\z/iu
  PHONE_CONTEXT_NON_PHONE_KEYWORD = /
    (?:\A|[^[:alpha:]])
    (?:
      заказ(?:а|у|ом|е|ы|ов)?|договор(?:а|у|ом|е|ы|ов)?|сч[её]т(?:а|у|ом|е|ы|ов)?|
      артикул(?:а|у|ом|е|ы|ов)?|промокод(?:а|у|ом|е|ы)?|пин-?код(?:а|у|ом|е)?|штрих-?код(?:а|у|ом|е)?|
      код(?:а|у|ом|е|ы|ов)?|инвойс(?:а|у|ом|е|ы)?|
      талон(?:а|у|ом|е|ы)?|полис(?:а|у|ом|е|ы)?|квитанци(?:я|и|ю|ей)|накладн(?:ая|ой|ую)|
      заявк(?:а|и|у|е|ой)|обращени(?:е|я|ю|ем)|карт(?:а|ы|у|е|ой)|
      брон(?:ь|и|ью|ировани(?:е|я|ю|ем))|билет(?:а|у|ом|е|ы)?|чек(?:а|у|ом|е|и)?|акт(?:а|у|ом|е|ы)?|
      посылк(?:а|и|у|е|ой)|отправлени(?:е|я|ю|ем)|лицевого|иин|жсн|инн|бин|снилс|
      order|contract|invoice|article|sku|code|ticket|policy|tracking|receipt|promo|pin|iin|bin|
      тапсырыс(?:тың|ы)?|шарт(?:тың|ы)?|шот(?:тың|ы)?|түбіртек(?:тің|і)?|өтінім(?:нің|і)?
    )
    (?:\z|[^[:alpha:]])
  /xiu
  PHONE_CONTEXT_MODIFIER_WORD = [
    '(?!(?:и|или|а|но|либо|and|or|but|және|немесе|мен|',
    'заказ|заказа|договор|договора|сч[её]т|сч[её]та|артикул|артикула|промокод|промокода|',
    'пин-?код|пин-?кода|штрих-?код|штрих-?кода|код|кода|инвойс|инвойса|',
    'талон|талона|полис|полиса|квитанция|квитанции|накладная|накладной|заявка|заявки|обращение|обращения|',
    'карта|карты|бронь|брони|бронирования|билет|билета|чек|чека|акт|акта|посылка|посылки|отправление|отправления|',
    'лицевого|иин|жсн|инн|бин|снилс|',
    'order|contract|invoice|article|sku|code|ticket|policy|tracking|receipt|iin|bin|',
    'тапсырыс|шарт|шот|түбіртек)',
    "(?:[[:space:]:;,—–)-]|\\z))[а-яёәіңғүұқөһa-z'\u2019-]{1,24}"
  ].join.freeze
  PHONE_CONTEXT_MODIFIERS =
    "(?:(?:[[:space:]]*[:—–-])?(?:[[:space:]]+#{PHONE_CONTEXT_MODIFIER_WORD}){1,8})?".freeze
  NON_PHONE_CONTEXT_PREFIX = /
    (?:\A|[^[:alpha:]])
    (?:
      (?:номер(?:а|у|ом)?[[:space:]]+)?
      (?:заказа|договора|сч[её]та|заявки|обращения|талона|полиса|карты|квитанции|артикула(?:[[:space:]]+товара)?|
         накладной|посылки|отправления|брони(?:рования)?|билета|чека|акта|инвойса|лицевого[[:space:]]+сч[её]та|
         промокода|пин-?кода|штрих-?кода|
         кода(?:[[:space:]]+(?:подтверждения|проверки|доступа|заказа|товара|активации|брони|записи|клиента|пациента|смс|sms))?) |
      (?:заказ|договор|сч[её]т|заявка|талон|полис|карта|квитанция|накладная|посылка|бронь|билет|чек|акт|инвойс|
         артикул(?:[[:space:]]+товара)?|промокод|пин-?код|штрих-?код|иин|жсн|инн|бин|снилс|
         код(?:[[:space:]]+(?:подтверждения|проверки|доступа|заказа|товара|активации|брони|записи|клиента|пациента|смс|sms))?)
      (?:[[:space:]]*(?:№|\#))? |
      (?:order|contract|invoice|account|ticket|booking|policy|card|tracking|receipt|reference|case|claim|document|doc|article|id)
      [[:space:]]+(?:number|no\.?|\#|id) |
      (?:order|contract|invoice|ticket|booking|policy|tracking|receipt|reference|article)[[:space:]]*(?:no\.?|\#) |
      (?:order|article|sku|iin|bin) |
      (?:(?:confirmation|verification|access|order|promo|sms|pin)[[:space:]]+)?code |
      (?:тапсырыс|шарт|шот|өтінім|талон|полис|карта|түбіртек|бронь|билет|чек)[[:space:]]+нөмір(?:і|ім|іңіз)? |
      тапсырыс |
      артикул(?:ы)? |
      (?:(?:растау|тапсырыс)[[:space:]]+)?код(?:ы)?
    )
    [[:space:]:;,—–№\#)-]{0,6}
    \z
  /xiu
  PHONE_CONTEXT_PREFIX = /
    (?:\A|[^[:alpha:]])
    (?:
      (?:
        (?:пере|по)?звон(?:ите|ить|и|ок)?(?:[[:space:]]+(?:пожалуйста|мне|нам))?
           (?:[[:space:]]+(?:на|по))?(?:[[:space:]]+(?:номер(?:у)?|телефон(?:у)?))? |
        набер(?:ите|и)(?:[[:space:]]+(?:пожалуйста|мне|нам))?(?:[[:space:]]+(?:на|по))?(?:[[:space:]]+(?:номер(?:у)?|телефон(?:у)?))? |
        call(?:[[:space:]]+(?:me|us))?(?:[[:space:]]+back)?(?:[[:space:]]+(?:on|at|to))?(?:[[:space:]]+(?:number|phone))? |
        қоңырау(?:[[:space:]]+шал(?:ыңыз|саңыз|у))?(?:[[:space:]]+(?:нөмірі(?:не|м)?|телефон(?:ына|ға)?))? |
        (?:мой|наш|ваш|по|телефонн(?:ый|ого|ому)|сотов(?:ый|ого|ому)|мобильн(?:ый|ого|ому)|городск(?:ой|ого|ому)|
           домашн(?:ий|его|ему)|рабоч(?:ий|его|ему)|контактн(?:ый|ого|ому)|личн(?:ый|ого|ому)|
           запасн(?:ой|ого|ому)|экстренн(?:ый|ого|ому)|резервн(?:ый|ого|ому)|дополнительн(?:ый|ого|ому))
           [[:space:]]+номер(?:а|у|ом)?#{PHONE_CONTEXT_MODIFIERS} |
        номер(?:а|у|ом)?[[:space:]]+(?:
          (?:телефона|сотового|мобильного|городского|домашнего|рабочего|ватсап[ае]?|вотсап[ае]?|whatsapp)
          #{PHONE_CONTEXT_MODIFIERS} |
          (?:для[[:space:]]+(?:(?:обратной|экстренной)[[:space:]]+)?(?:связи|звонка|записи|перезвона) |
             (?:обратной|экстренной)[[:space:]]+связи)
          #{PHONE_CONTEXT_MODIFIERS} |
          (?:мамы|матери|папы|отца|реб[её]нка|сына|дочери|жены|супруги|мужа|супруга|
             родственника|родителя|родителей|опекуна|представителя|абонента)
          #{PHONE_CONTEXT_MODIFIERS}
        ) |
        (?:phone|mobile|cell|contact|telephone|callback|emergency|work|home|office|personal|backup|additional|my|our)
          [[:space:]]+number#{PHONE_CONTEXT_MODIFIERS} |
        number[[:space:]]+for[[:space:]]+(?:(?:emergency[[:space:]]+)?contact|callback|calls?|reaching)
          #{PHONE_CONTEXT_MODIFIERS} |
        тел#{PHONE_CONTEXT_MODIFIERS} |
        телефон(?:а|у|е|ом|ы|ым|ына|ыңыз|ға)?#{PHONE_CONTEXT_MODIFIERS} |
        (?:(?:шұғыл[[:space:]]+)?байланыс(?:[[:space:]]+үшін)?|ұялы|қалалық|үй|жұмыс|жеке|қосымша|менің|біздің)
          [[:space:]]+(?:нөмір(?:ім|і|іңіз|іне)?|телефон(?:ым|ы|ына)?)#{PHONE_CONTEXT_MODIFIERS} |
        байланыс(?:[[:space:]]+үшін)? |
        нөмір(?:ім|іңіз) |
        (?:сотов(?:ый|ого)|мобильн(?:ый|ого)|городск(?:ой|ого)|домашн(?:ий|его)|
           рабоч(?:ий|его)|контактн(?:ый|ого)|запасн(?:ой|ого)|экстренн(?:ый|ого)|
           резервн(?:ый|ого)|дополнительн(?:ый|ого))
          (?:[[:space:]]+телефон(?:а|у|е)?)?
          (?:[[:space:]]+для[[:space:]]+(?:(?:обратной|экстренной)[[:space:]]+)?(?:связи|звонка|записи|перезвона)
             #{PHONE_CONTEXT_MODIFIERS})? |
        контакт(?:а|ы|ов|ный|ного)?#{PHONE_CONTEXT_MODIFIERS} |
        (?:ватсап[ае]?|вотсап[ае]?|whatsapp)#{PHONE_CONTEXT_MODIFIERS} | wa |
        (?:(?:mobile|contact|work|home|office|callback|emergency|personal|backup)[[:space:]]+)?
           (?:tele)?phone#{PHONE_CONTEXT_MODIFIERS} |
        (?:(?:emergency|work|home|personal|backup)[[:space:]]+)?contact#{PHONE_CONTEXT_MODIFIERS} |
        tel | mobile
      )
      [[:space:]:;,—–-]{1,6} |
      (?:тел|tel)\.#{PHONE_CONTEXT_MODIFIERS}
      [[:space:]:;,—–-]{0,6}
    )
    \z
  /xiu
  EXPLICIT_PHONE_PATTERNS = [KZ_CIS_PHONE_PATTERN, INTL_PHONE_PATTERN].freeze
  LOCAL_TEN_DIGIT_PHONE_PATTERNS = [LOCAL_MOBILE_TEN_DIGIT_PHONE_PATTERN, LOCAL_GEO_TEN_DIGIT_PHONE_PATTERN].freeze
  ALL_PHONE_PATTERNS = (EXPLICIT_PHONE_PATTERNS + LOCAL_TEN_DIGIT_PHONE_PATTERNS).freeze

  SPECIAL_SHORT_NAME_FORMS = {
    'лев' => %w[лев льва льву львом льве],
    'павел' => %w[павел павла павлу павлом павле],
    'петр' => %w[петр пётр петра петру петром петре],
    'пётр' => %w[пётр петр петра петру петром петре]
  }.freeze

  MEDICAL_AND_SIDE_EXCLUSIONS = %w[
    левый левая левое левые левого левой левому левым левом левых левыми
    правый правая правое правые правого правой правому правым правом правых правыми
    верхний верхняя верхнее верхние нижний нижняя нижнее нижние
    передний передняя переднее задний задняя заднее внутренний наружный
    болит боль боли колено плечо рука нога ухо глаз спина живот грудь голова шея зуб сустав
    сол оң ауырады
  ].to_set.freeze

  KAZAKH_CASE_SUFFIX_BODY = [
    'дың|дің|тың|тің|ның|нің|ға|ге|қа|ке|га|ге|на|не|ны|ні|ды|ді|ты|ті|',
    'да|де|та|те|нда|нде|дан|ден|тан|тен|нан|нен|мен|бен|пен'
  ].join.freeze
  KAZAKH_CASE_SUFFIXES = "(?:|#{KAZAKH_CASE_SUFFIX_BODY})?".freeze
  SHORT_CONSONANT_NAME_ENDINGS = "(?:|а|у|ом|ем|ём|е|я|ю|ым|им|#{KAZAKH_CASE_SUFFIX_BODY})?".freeze
  SHORT_VOWEL_A_NAME_ENDINGS = '(?:а|ы|е|у|ой|ою|я|и|ю|ей|ею|ёй|ёю)'
  SHORT_J_NAME_ENDINGS = '(?:й|я|ю|ем|ём|е|и)'
  SOFT_SIGN_NAME_ENDINGS = '(?:ь|я|ю|ем|ём|е|и|ью)'
  ADJECTIVAL_SURNAME_ENDINGS = '(?:ий|ый|ой|ая|ого|его|ому|ему|ым|им|ом|ем|ую|юю|ей|ою|ею|ие|ые|их|ых|ими|ыми)'
  LONG_CYRILLIC_NAME_ENDINGS = [
    '(?:|а|я|у|ю|е|и|ы|о|ом|ем|ём|ой|ей|ёй|ою|ею|ов|ев|ин|ын|',
    'ова|ева|ина|ына|ову|еву|ину|ыну|ове|еве|ине|ыне|овой|евой|иной|ыной|',
    'овым|евым|иным|ыным|ому|ему|ого|его|ым|им|',
    KAZAKH_CASE_SUFFIX_BODY,
    ')?'
  ].join.freeze
  EMAIL_PATTERN = /
    (?<![A-Za-z0-9_%+-])
    [A-Za-z0-9_%+-][A-Za-z0-9._%+-]*
    @[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}
    (?![A-Za-z0-9_%+-]|\.[A-Za-z0-9])
  /x

  DOCTOR_CONTEXT_SUFFIX = /
    (?:\A|[^[:alpha:]])
    (?:к|у|врач[ауеом]*|доктор[ауеом]*|специалист[ауеом]*|профессор[ауеом]*|дәрігер[гедің]*|маман[ғадр]*|
       doctor|dr\.?|prof\.?|physician|specialist|
       [а-яёәіңғүұқөһ-]+(?:лог|певт|иатр|ург|ортопед|окулист|стоматолог|акушер|узист|массажист)[ауеом]*|лор[уаом]*)
    \s+\z
  /xiu

  STATIC_STOPWORDS = %w[
    узи мрт кт экг эхо ээг фгдс лор оак оам пцр ифа осмс гобмп иин жсн фио
    алматы астана шымкент караганда актобе тараз павлодар семей атырау костанай
    кызылорда уральск актау туркестан кокшетау талдыкорган петропавловск экибастуз
    темиртау рудный жанаозен казахстан республика область город улица проспект микрорайон
    здравствуйте добрый доброе доброго день вечер утро ночи привет салеметсиз сәлеметсіз
    қайырлы күн кеш таң спасибо рахмет пожалуйста подскажите скажите запишите запись
    клиника центр медицинский медцентр больница поликлиника отделение кабинет филиал
    доктор врач специалист терапевт педиатр гинеколог уролог невролог кардиолог хирург
    эндокринолог дерматолог офтальмолог окулист стоматолог ортопед травматолог
    гастроэнтеролог аллерголог онколог маммолог проктолог психиатр психолог логопед
    массажист медсестра администратор оператор менеджер консультант ассистент
    прием приём первичный повторный консультация осмотр анализ анализы кровь крови
    брюшной полости щитовидной железы малого таза молочных желез почек печени сердца
    каспи kaspi whatsapp telegram instagram medelement onelink google apple
    понедельник вторник среда четверг пятница суббота воскресенье
    январь февраль март апрель май июнь июль август сентябрь октябрь ноябрь декабрь
    января февраля марта апреля мая июня июля августа сентября октября ноября декабря
    сегодня завтра послезавтра вчера утром днем вечером срочно цена стоимость оплата
    good morning afternoon evening hello clinic doctor dr prof physician specialist can see me appointment thank thanks
    contact patient client guest user
    дәрігер дәрігерге дәрігердің дәрігері маман маманға мамандар емхана клиникаға
    жазылу жазылайын жазыңызшы ертең ертеңге бүгін кешке таңертең сәлем салем қалайсыз
    бала баланы балаға баламды қызымды ұлымды мен менің маған біз бізге сіз сізге
    болады қашан қанша теңге бағасы адрес мекенжай
    это можно нужно хочу хотела хотел прошу помогите записаться отмена отменить
    перенести перенесите проверьте ребенок ребёнок ребенка ребёнка муж мужа жена жены
    мама маму папа папу сын сына дочь дочку пациент пациента клиент клиента
    имя фамилия отчество аты тегі жөні на в к по за до от из со и а но
    я ты он мы вы да не ни бы же ли ну ох ах то та те ту др кв ул
  ].to_set.freeze

  IGNORED_CONTACT_NAMES = [
    '[удалено]', 'удалено', 'unresolved medelement patient', 'unknown', 'гость', 'клиент', 'пациент'
  ].to_set.freeze

  @whitelist_cache = {}
  @whitelist_mutex = Mutex.new
  @whitelist_loader_mutexes = {}
  @seeded_pattern_cache = {}.freeze

  module_function

  def current_scope = Thread.current[THREAD_KEY]
  def active? = current_scope.present?
  def redaction_enabled? = true

  def clear_whitelist_cache!
    @whitelist_mutex.synchronize do
      @whitelist_cache.clear
      @whitelist_loader_mutexes.clear
    end
  end

  def with_session_scope(account_id:, scope_id:, conversation: nil, contact: nil, &)
    return yield if account_id.blank? || scope_id.blank?

    Llm::IinTokenVault.with_scope(account_id: account_id, scope_id: scope_id) do
      with_scope(account_id: account_id, scope_id: scope_id, conversation: conversation, contact: contact, &)
    end
  end

  def with_scope(account_id:, scope_id:, conversation: nil, contact: nil, &)
    return yield if account_id.blank? || scope_id.blank?

    previous = Thread.current[THREAD_KEY]
    return reuse_existing_scope(previous, conversation, contact, &) if same_scope?(previous, account_id, scope_id)

    activate_new_scope(previous, account_id, scope_id, conversation, contact, &)
  end

  def reuse_existing_scope(scope, conversation, contact)
    seed_scope!(scope, conversation: conversation, contact: contact) if conversation || contact
    yield
  end

  def activate_new_scope(previous, account_id, scope_id, conversation, contact)
    Thread.current[THREAD_KEY] = build_scope(
      account_id: account_id.to_i, scope_id: scope_id.to_s, conversation: conversation, contact: contact
    )
    yield
  ensure
    Thread.current[THREAD_KEY] = previous
  end

  def snapshot_scope
    scope = current_scope
    return nil if scope.blank?

    {
      account_id: scope[:account_id],
      scope_id: scope[:scope_id],
      memory: scope[:memory].dup,
      whitelist: scope[:whitelist],
      seeded_names: scope[:seeded_names].dup,
      seeded_phones: scope[:seeded_phones].dup,
      seeded_emails: scope[:seeded_emails].dup,
      clinic_phones: scope[:clinic_phones].dup,
      excluded_public_phones: scope[:excluded_public_phones].dup,
      clinic_emails: scope[:clinic_emails].dup,
      excluded_public_emails: scope[:excluded_public_emails].dup,
      external_tokens: scope[:external_tokens].dup
    }
  end

  def adopt_scope(snapshot)
    return yield if snapshot.blank?

    previous = Thread.current[THREAD_KEY]
    Thread.current[THREAD_KEY] = restore_scope_from_snapshot(snapshot)
    yield
  ensure
    Thread.current[THREAD_KEY] = previous if snapshot.present?
  end

  def exclude_public_phones!(*phones)
    return unless active?

    scope = current_scope
    Array(phones).flatten.each { |raw| exclude_public_phone_in_scope!(scope, raw) }
  end

  def exclude_public_emails!(*emails)
    return unless active?

    scope = current_scope
    Array(emails).flatten.each { |raw| exclude_public_email_in_scope!(scope, raw) }
  end

  def register_clinic_phones!(text)
    return unless active? && text.is_a?(String) && text.present?

    scope = current_scope
    extract_canonical_phones(text).each do |phone|
      next if scope[:excluded_public_phones].include?(phone)

      scope[:clinic_phones] << phone
    end
  end

  def register_clinic_emails!(text)
    return unless active? && text.is_a?(String) && text.present?

    scope = current_scope
    extract_canonical_emails(text).each do |email|
      next if scope[:excluded_public_emails].include?(email)

      scope[:clinic_emails] << email
    end
  end

  def register_clinic_contacts!(text)
    register_clinic_phones!(text)
    register_clinic_emails!(text)
  end

  def safe_utf8_text(text)
    return text unless text.is_a?(String)
    return text if text.encoding == Encoding::UTF_8 && text.valid_encoding?

    utf8 = if text.encoding == Encoding::ASCII_8BIT
             text.dup.force_encoding(Encoding::UTF_8)
           else
             text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
           end
    utf8.valid_encoding? ? utf8 : utf8.scrub
  end

  def seed_contact!(contact)
    return unless active? && contact.present?

    scope = current_scope
    seed_contact_into_scope!(scope, contact)
    finalize_seeded_lists!(scope)
  rescue StandardError
    nil
  end

  def seed_contacts!(contacts)
    return unless active?

    scope = current_scope
    seed_contacts_list!(scope, Array(contacts))
    finalize_seeded_lists!(scope)
  rescue StandardError
    nil
  end

  def seed_appointment!(appointment)
    return unless active? && appointment.present?

    scope = current_scope
    seed_contacts_list!(scope, [appointment.try(:patient_contact), appointment.try(:contact)])
    seed_appointment_fields!(
      scope,
      client_name: appointment.try(:client_name),
      client_first_name: appointment.try(:client_first_name),
      client_last_name: appointment.try(:client_last_name),
      client_middle_name: appointment.try(:client_middle_name),
      client_phone: appointment.try(:client_phone)
    )
    finalize_seeded_lists!(scope)
  rescue StandardError
    nil
  end

  def session_token_map
    return {} unless active?

    current_scope[:memory].each_with_object({}) do |(compound_id, original_value), map|
      kind, token_id = compound_id.split(':', 2)
      next if kind.blank? || token_id.blank? || original_value.blank?

      map["[PII_#{kind}_#{token_id}]"] = original_value.to_s
    end
  end

  def session_public_phones
    return [] unless active?

    all_clinic_phones(current_scope).to_a.sort
  end

  def import_external_token_map!(token_map)
    return 0 unless active? && token_map.is_a?(Hash) && token_map.present?

    scope = current_scope
    s_key = scope_key(scope)
    imported = token_map.count { |raw_token, raw_value| import_single_external_token!(scope, s_key, raw_token, raw_value) }
    finalize_seeded_lists!(scope) if imported.positive?
    imported
  end

  def tokenize_name(raw_value)
    cleaned = safe_utf8_text(raw_value.to_s).squish
    return raw_value if !active? || cleaned.blank? || IGNORED_CONTACT_NAMES.include?(cleaned.downcase)
    return raw_value if cleaned.include?('[PII_') || cleaned.include?('[IIN_')

    register_token('NAME', normalize_name_key(cleaned), cleaned)
  end

  def tokenize_phone(raw_value)
    cleaned = safe_utf8_text(raw_value.to_s).strip
    return raw_value if !active? || cleaned.blank? || cleaned.include?('[PII_')

    canonical = canonical_phone(cleaned)
    return raw_value if canonical.blank? || clinic_phone?(current_scope, canonical)

    register_token('PHONE', canonical, canonical)
  end

  def tokenize_email(raw_value)
    cleaned = safe_utf8_text(raw_value.to_s).strip
    return raw_value if !active? || cleaned.blank? || cleaned.include?('[PII_')

    canonical = canonical_email(cleaned)
    return raw_value if canonical.blank? || clinic_email?(current_scope, canonical)

    register_token('EMAIL', canonical, canonical)
  end

  def mask_text(text)
    return text unless active? && text.is_a?(String)

    safe = safe_utf8_text(text)
    return safe if safe.empty? || data_uri_base64?(safe)

    scope = current_scope
    out = mask_phones(safe, scope)
    out = mask_emails(out, scope)
    masked = mask_seeded_names(out, scope)
    Llm::PiiShadowAuditor.record_mask_pass!(safe, masked, account_id: scope[:account_id]) if defined?(Llm::PiiShadowAuditor)
    masked
  end

  def redact_text_stateless(text, account_id: nil)
    return text unless text.is_a?(String)

    safe = safe_utf8_text(text)
    return safe if safe.empty? || data_uri_base64?(safe)

    whitelist = account_id.present? ? clinic_whitelist_for(account_id.to_i) : empty_whitelist
    out = replace_phones(safe, whitelist[:clinic_phones]) { REDACTED_PHONE_PLACEHOLDER }
    replace_emails(out, whitelist[:clinic_emails]) { REDACTED_EMAIL_PLACEHOLDER }
  end

  def unmask_text(text)
    return text unless active? && text.is_a?(String)

    safe = safe_utf8_text(text)
    return safe unless safe.include?('[PII_')

    scope = current_scope
    s_key = scope_key(scope)
    safe.gsub(TOKEN_PATTERN) do |full|
      kind = Regexp.last_match(1)
      token_id = Regexp.last_match(2)
      resolve_token(scope, s_key, kind, token_id) || full
    end
  end

  def unmask_customer_text(text)
    return text unless text.is_a?(String)

    safe = safe_utf8_text(text)
    unmasked = active? && safe.include?('[PII_') ? unmask_text(safe) : safe
    stripped = strip_tokens(unmasked, REDACTED_PLACEHOLDER)
    scrub_technical_placeholders(stripped)
  end

  def scrub_technical_placeholders(text)
    return text unless text.is_a?(String)

    safe = safe_utf8_text(text)
    return safe unless safe.match?(RAW_TECHNICAL_PLACEHOLDER_PATTERN)

    safe.gsub(RAW_TECHNICAL_PLACEHOLDER_PATTERN, '')
        .gsub(/[ \t]{2,}/, ' ')
        .gsub(/[ \t]+([,.;:!?])/, '\1')
        .strip
  end

  def unmask_deep(value)
    return value unless active?

    case value
    when String then unmask_text(value)
    when Array then value.map { |item| unmask_deep(item) }
    when Hash then value.transform_values { |item| unmask_deep(item) }
    else value
    end
  end

  def strip_tokens(text, replacement = REDACTED_PLACEHOLDER)
    text.is_a?(String) && text.include?('[PII_') ? text.gsub(TOKEN_PATTERN, replacement) : text
  end

  def purge_scope!(account_id:, scope_id:)
    return 0 if account_id.blank? || scope_id.blank? || !defined?(Redis::Alfred)

    pattern = "#{REDIS_KEY_PREFIX}:#{scope_digest("acct:#{account_id.to_i}:#{scope_id}")}:*"
    keys = []
    Redis::Alfred.scan_each(match: pattern) { |key| keys << key }
    keys.sum { |key| Redis::Alfred.delete(key).to_i }
  rescue StandardError
    0
  end

  def phone_like_value?(value)
    return false unless value.is_a?(String) || value.is_a?(Integer)

    canonical_phone(value.to_s).present?
  end

  def email_like_value?(value)
    value.is_a?(String) && canonical_email(value).present?
  end

  def clinic_phone_value?(value, account_id: nil)
    canonical = canonical_phone(value.to_s)
    return false if canonical.blank?
    return clinic_phone?(current_scope, canonical) if active?

    account_id.present? && clinic_whitelist_for(account_id.to_i)[:clinic_phones].include?(canonical)
  end

  def clinic_email_value?(value, account_id: nil)
    canonical = canonical_email(value.to_s)
    return false if canonical.blank?
    return clinic_email?(current_scope, canonical) if active?

    account_id.present? && clinic_whitelist_for(account_id.to_i)[:clinic_emails].include?(canonical)
  end

  def clinic_doctor_name?(value, account_id: nil)
    words = value.to_s.scan(/[[:alpha:]-]{2,}/)
    return false if words.empty?

    whitelist = if active?
                  current_scope[:whitelist]
                elsif account_id.present?
                  clinic_whitelist_for(account_id.to_i)
                else
                  empty_whitelist
                end
    matches_clinic_doctor?(words, whitelist)
  end

  def restore_scope_from_snapshot(snapshot)
    {
      account_id: snapshot[:account_id],
      scope_id: snapshot[:scope_id],
      memory: snapshot[:memory].dup,
      whitelist: snapshot[:whitelist] || empty_whitelist,
      seeded_names: Array(snapshot[:seeded_names]).dup,
      seeded_phones: Array(snapshot[:seeded_phones]).dup,
      seeded_emails: Array(snapshot[:seeded_emails]).dup,
      clinic_phones: Set.new(snapshot[:clinic_phones]),
      excluded_public_phones: Set.new(snapshot[:excluded_public_phones]),
      clinic_emails: Set.new(snapshot[:clinic_emails]),
      excluded_public_emails: Set.new(snapshot[:excluded_public_emails]),
      external_tokens: (snapshot[:external_tokens] || {}).dup
    }
  end

  def build_scope(account_id:, scope_id:, conversation:, contact:)
    scope = {
      account_id: account_id,
      scope_id: scope_id,
      memory: {},
      whitelist: clinic_whitelist_for(account_id),
      seeded_names: [],
      seeded_phones: [],
      seeded_emails: [],
      clinic_phones: Set.new,
      excluded_public_phones: Set.new,
      clinic_emails: Set.new,
      excluded_public_emails: Set.new,
      external_tokens: {}
    }
    seed_scope!(scope, conversation: conversation, contact: contact)
    hydrate_scope_names_from_redis!(scope)
    finalize_seeded_lists!(scope)
    scope
  end

  def seed_scope!(scope, conversation: nil, contact: nil)
    seed_contacts_list!(scope, [contact, conversation&.try(:contact)])
    seed_conversation_appointments!(scope, conversation) if conversation.respond_to?(:scheduling_appointments)
    finalize_seeded_lists!(scope)
  rescue StandardError
    scope
  end

  def seed_contacts_list!(scope, raw_contacts)
    raw_contacts.compact.uniq { |item| item.try(:id) || item.object_id }.each { |item| seed_contact_into_scope!(scope, item) }
  end

  def finalize_seeded_lists!(scope)
    scope[:seeded_names] = scope[:seeded_names].uniq.sort_by { |n| -n.length }
    scope[:seeded_phones] = scope[:seeded_phones].uniq.sort_by { |p| -p.length }
    scope[:seeded_emails] = scope[:seeded_emails].uniq.sort_by { |e| -e.length }
  end

  def seed_contact_into_scope!(scope, contact)
    seed_contact_phones!(scope, contact)
    seed_contact_emails!(scope, contact)
    seed_contact_names!(scope, contact)
  end

  def seed_contact_phones!(scope, contact)
    phones = [contact.try(:phone_number), *Array(contact.try(:custom_attributes).to_h['secondary_phones'])]
    phones.concat(ContactPhone.where(contact_id: contact.id).pluck(:phone_number)) if defined?(ContactPhone) && contact.try(:id).present?
    phones.each do |phone|
      exclude_public_phone_in_scope!(scope, phone)
      seed_phone_candidate!(scope, phone)
    end
  end

  def seed_contact_emails!(scope, contact)
    email = contact.try(:email)
    exclude_public_email_in_scope!(scope, email)
    seed_email_candidate!(scope, email)
  end

  def exclude_public_phone_in_scope!(scope, raw)
    canonical = normalize_allowlist_phone(raw)
    return if canonical.blank?

    scope[:excluded_public_phones] << canonical
    scope[:clinic_phones].delete(canonical)
  end

  def exclude_public_email_in_scope!(scope, raw)
    canonical = canonical_email(raw)
    return if canonical.blank?

    scope[:excluded_public_emails] << canonical
    scope[:clinic_emails].delete(canonical)
  end

  def seed_contact_names!(scope, contact)
    parts = extract_contact_name_parts(contact)
    contact_name_variants(parts).each { |phrase| seed_name_candidate!(scope, phrase, allow_single: true) }
    parts.each_value do |part|
      seed_name_candidate!(scope, part, allow_single: true)
      part.scan(/[[:alpha:]-]+/).each { |word| seed_name_candidate!(scope, word, allow_single: true) }
    end
  end

  def extract_contact_name_parts(contact)
    attrs = contact.try(:custom_attributes).to_h
    {
      first: contact.try(:name).to_s.squish,
      last: contact.try(:last_name).to_s.squish,
      middle: contact.try(:middle_name).to_s.squish,
      med_first: attrs['medelement_first_name'].to_s.squish,
      med_middle: attrs['medelement_middle_name'].to_s.squish,
      med_last: attrs['medelement_last_name'].to_s.squish
    }
  end

  CONTACT_NAME_VARIANT_KEYS = [
    %i[last first middle], %i[first middle last], %i[first last middle],
    %i[first last], %i[last first],
    %i[med_last med_first med_middle], %i[med_first med_middle med_last],
    %i[med_last med_first], %i[med_first med_last]
  ].freeze

  def contact_name_variants(parts)
    CONTACT_NAME_VARIANT_KEYS.map { |keys| parts.values_at(*keys).compact_blank.join(' ') }
  end

  def seed_conversation_appointments!(scope, conversation)
    conversation.scheduling_appointments.limit(10).pluck(
      :client_name, :client_first_name, :client_last_name, :client_middle_name, :client_phone
    ).each do |c_name, c_first, c_last, c_mid, c_phone|
      seed_appointment_fields!(
        scope,
        client_name: c_name, client_first_name: c_first, client_last_name: c_last,
        client_middle_name: c_mid, client_phone: c_phone
      )
    end
  end

  def seed_appointment_fields!(scope, fields)
    seed_phone_candidate!(scope, fields[:client_phone])
    full_name = [fields[:client_last_name], fields[:client_first_name], fields[:client_middle_name]].compact_blank.join(' ')
    [fields[:client_name], full_name, fields[:client_first_name], fields[:client_middle_name], fields[:client_last_name]].each do |candidate|
      seed_name_candidate!(scope, candidate, allow_single: true)
      candidate.to_s.scan(/[[:alpha:]-]+/).each { |word| seed_name_candidate!(scope, word, allow_single: true) }
    end
  end

  def seed_phone_candidate!(scope, raw_phone)
    canonical = canonical_phone(raw_phone)
    return if canonical.blank? || clinic_phone?(scope, canonical)

    register_in_scope(scope, 'PHONE', canonical, canonical)
    scope[:seeded_phones] << canonical
    raw_clean = raw_phone.to_s.strip
    scope[:seeded_phones] << raw_clean if raw_clean.length >= 10
  end

  def seed_email_candidate!(scope, raw_email)
    canonical = canonical_email(raw_email)
    return if canonical.blank? || clinic_email?(scope, canonical)

    register_in_scope(scope, 'EMAIL', canonical, canonical)
    scope[:seeded_emails] << canonical
  end

  def seed_name_candidate!(scope, raw_name, allow_single: false)
    cleaned = raw_name.to_s.squish
    return if invalid_seeded_name_string?(cleaned)

    words = cleaned.scan(/[[:alpha:]-]+/)
    return unless seedable_name_words?(words, scope[:whitelist], allow_single: allow_single)

    register_name_words_in_scope(scope, words, cleaned)
    scope[:seeded_names] << cleaned
  end

  def register_name_words_in_scope(scope, words, fallback_cleaned = nil)
    tokens = words.filter_map do |word|
      cleaned_word = word.to_s.squish
      next if cleaned_word.blank?

      register_in_scope(scope, 'NAME', normalize_name_key(cleaned_word), cleaned_word)
    end
    return tokens.join(' ') if tokens.any?

    cleaned = fallback_cleaned.to_s.squish
    register_in_scope(scope, 'NAME', normalize_name_key(cleaned), cleaned)
  end

  def hydrate_scope_names_from_redis!(scope)
    return unless defined?(Redis::Alfred) && Redis::Alfred.respond_to?(:scan_each)

    s_key = scope_key(scope)
    prefix = "#{REDIS_KEY_PREFIX}:#{scope_digest(s_key)}:NAME:"
    loaded = 0
    Redis::Alfred.scan_each(match: "#{prefix}*") do |key|
      break if loaded >= REDIS_HYDRATE_NAMES_LIMIT

      loaded += 1 if hydrate_redis_name_key!(scope, s_key, prefix, key)
    end
  rescue StandardError
    nil
  end

  def hydrate_redis_name_key!(scope, s_key, prefix, key)
    token_id = key.delete_prefix(prefix)
    return false unless token_id.match?(/\A[0-9A-F]{8}\z/)

    decrypted = read_redis_entry(scope, s_key, 'NAME', token_id)
    return false if decrypted.blank?

    add_hydrated_name_candidate!(scope, decrypted)
  end

  def add_hydrated_name_candidate!(scope, raw_name)
    cleaned = raw_name.to_s.squish
    return false if invalid_seeded_name_string?(cleaned)

    words = cleaned.scan(/[[:alpha:]-]+/)
    return false unless seedable_name_words?(words, scope[:whitelist], allow_single: true)

    scope[:seeded_names] << cleaned
    true
  end

  def import_single_external_token!(scope, s_key, raw_token, raw_value)
    match = raw_token.to_s.match(/\A\[PII_(NAME|PHONE|EMAIL)_([0-9A-F]{8})\]\z/)
    return false unless match

    value = safe_utf8_text(raw_value.to_s).strip
    return false if value.blank? || value.include?('[PII_') || value.include?('[IIN_')

    store_imported_external_token!(scope, s_key, match[1], match[2], value)
    true
  end

  def store_imported_external_token!(scope, s_key, kind, token_id, value)
    compound_id = "#{kind}:#{token_id}"
    unless scope[:memory].key?(compound_id)
      scope[:memory][compound_id] = value
      write_redis_entry(s_key, kind, token_id, value)
    end
    register_external_token_lookup!(scope, kind, token_id, value)
  end

  def register_external_token_lookup!(scope, kind, token_id, value)
    case kind
    when 'PHONE' then register_external_phone!(scope, token_id, value)
    when 'EMAIL' then register_external_email!(scope, token_id, value)
    when 'NAME' then register_external_name!(scope, token_id, value)
    end
  end

  def register_external_phone!(scope, token_id, value)
    canonical = normalize_allowlist_phone(value) || value
    return if canonical.blank?

    scope[:excluded_public_phones] << canonical
    scope[:clinic_phones].delete(canonical)
    scope[:external_tokens]["PHONE:#{canonical}"] = token_id
    scope[:seeded_phones] << canonical
    scope[:seeded_phones] << value if value.length >= 10
  end

  def register_external_email!(scope, token_id, value)
    canonical = canonical_email(value) || value.downcase
    return if canonical.blank?

    scope[:excluded_public_emails] << canonical
    scope[:clinic_emails].delete(canonical)
    scope[:external_tokens]["EMAIL:#{canonical}"] = token_id
    scope[:seeded_emails] << canonical
  end

  def register_external_name!(scope, token_id, value)
    scope[:external_tokens]["NAME:#{normalize_name_key(value)}"] = token_id
    add_hydrated_name_candidate!(scope, value)
  end

  def invalid_seeded_name_string?(cleaned)
    cleaned.length < 2 || IGNORED_CONTACT_NAMES.include?(cleaned.downcase) ||
      cleaned.match?(/\d/) || cleaned.include?('[PII_') || cleaned.include?('[IIN_')
  end

  def seedable_name_words?(words, whitelist, allow_single:)
    return false if words.size < (allow_single ? 1 : 2)
    return seedable_single_word?(words.first, whitelist) if words.one?

    !words.all? { |w| stopword_or_service_word?(w, whitelist) } && !matches_clinic_doctor?(words, whitelist)
  end

  def seedable_single_word?(word, whitelist)
    norm = normalize_word(word)
    word.length >= 2 && MEDICAL_AND_SIDE_EXCLUSIONS.exclude?(norm) &&
      !stopword_or_service_word?(word, whitelist) && !whitelisted_word?(word, whitelist)
  end

  def data_uri_base64?(text)
    defined?(Scheduling::IinValidator::DATA_URI_BASE64_PREFIX) && text.match?(Scheduling::IinValidator::DATA_URI_BASE64_PREFIX)
  end

  def mask_phones(text, scope)
    out = text.dup
    scope[:seeded_phones].each do |seeded_phone|
      next unless out.include?(seeded_phone)

      canonical = canonical_phone(seeded_phone)
      next if canonical.blank? || clinic_phone?(scope, canonical)

      token = register_in_scope(scope, 'PHONE', canonical, canonical)
      out.gsub!(/(?<!\d)#{Regexp.escape(seeded_phone)}(?!\d)/, token)
    end
    replace_phones(out, all_clinic_phones(scope)) { |canonical| register_in_scope(scope, 'PHONE', canonical, canonical) }
  end

  def replace_phones(text, clinic_phones, &)
    replaced = ALL_PHONE_PATTERNS.reduce(text) do |acc, pattern|
      acc.gsub(pattern) do |match|
        next match if skip_phone_match?(pattern, match, Regexp.last_match.pre_match)

        canonical = canonical_phone(match)
        next match if canonical.blank? || clinic_phones.include?(canonical)

        yield(canonical)
      end
    end
    replace_contextual_geo_phones(replaced, clinic_phones, &)
  end

  def skip_phone_match?(pattern, match, pre_match)
    return true if !match.lstrip.start_with?('+') && defined?(Scheduling::IinValidator) &&
                   Scheduling::IinValidator.birth_date_iin_candidate?(match)

    LOCAL_TEN_DIGIT_PHONE_PATTERNS.include?(pattern) &&
      !match.lstrip.start_with?('(') &&
      non_phone_context_prefix?(pre_match.last(PHONE_CONTEXT_LOOKBACK_CHARS))
  end

  def replace_contextual_geo_phones(text, clinic_phones)
    text.gsub(BARE_GEO_TEN_DIGIT_PHONE_PATTERN) do |match|
      next match unless phone_context_prefix?(Regexp.last_match.pre_match.last(PHONE_CONTEXT_LOOKBACK_CHARS))
      next match if defined?(Scheduling::IinValidator) && Scheduling::IinValidator.birth_date_iin_candidate?(match)

      canonical = "+7#{match}"
      next match if clinic_phones.include?(canonical)

      yield(canonical)
    end
  end

  def phone_context_prefix?(prefix)
    raw_clause = phone_context_raw_clause(prefix)
    return false if raw_clause.match?(NON_PHONE_CONTEXT_PREFIX)

    clause = normalize_phone_context_clause(raw_clause)
    return false if clause.match?(NON_PHONE_CONTEXT_PREFIX)

    clause.match?(PHONE_CONTEXT_PREFIX)
  end

  def non_phone_context_prefix?(prefix)
    raw_clause = phone_context_raw_clause(prefix)
    return true if raw_clause.match?(NON_PHONE_CONTEXT_PREFIX)

    normalize_phone_context_clause(raw_clause).match?(NON_PHONE_CONTEXT_PREFIX)
  end

  def phone_context_raw_clause(prefix)
    normalized = prefix.to_s.gsub(/[[:space:]&&[^\r\n]]/, ' ')
    normalized = normalized.sub(PHONE_CONTEXT_TRAILING_COLON_NEWLINE, ': ')
    normalized.split(/[\r\n;!?]/, -1).last.to_s
  end

  def normalize_phone_context_clause(raw_clause)
    collapsed = collapse_safe_phone_parentheticals(raw_clause)
    trim_phone_context_sentences(collapsed).gsub(/ {2,}/, ' ')
  end

  def collapse_safe_phone_parentheticals(text)
    text.gsub(PHONE_CONTEXT_SAFE_PAREN_PATTERN) do |paren|
      paren.match?(PHONE_CONTEXT_NON_PHONE_KEYWORD) ? paren : ' '
    end
  end

  def trim_phone_context_sentences(clause)
    return clause unless clause.include?('.')

    last_split = nil
    clause.scan('.') do
      idx = Regexp.last_match.begin(0)
      last_split = idx unless clause[0...idx].match?(PHONE_CONTEXT_ABBREV_END_PATTERN)
    end
    last_split ? clause[(last_split + 1)..] : clause
  end

  def mask_emails(text, scope)
    replace_emails(text, all_clinic_emails(scope)) { |canonical| register_in_scope(scope, 'EMAIL', canonical, canonical) }
  end

  def replace_emails(text, clinic_emails)
    return text unless text.include?('@')

    text.gsub(EMAIL_PATTERN) do |match|
      canonical = canonical_email(match)
      next match if canonical.blank? || clinic_emails.include?(canonical)

      yield(canonical)
    end
  end

  def mask_seeded_names(text, scope)
    return text if scope[:seeded_names].empty?

    out = text.dup
    scope[:seeded_names].each do |seeded|
      pattern = seeded_name_pattern(seeded)
      next unless out.match?(pattern)

      out = out.gsub(pattern) do |matched|
        m = Regexp.last_match
        if excluded_name_match?(matched, m, scope[:whitelist])
          matched
        else
          register_name_words_in_scope(scope, seeded.scan(/[[:alpha:]-]+/), seeded)
        end
      end
    end
    out
  end

  def excluded_name_match?(matched, match_data, whitelist)
    norm = normalize_word(matched)
    return true if MEDICAL_AND_SIDE_EXCLUSIONS.include?(norm) || STATIC_STOPWORDS.include?(norm)

    doctor_context?(match_data.pre_match.last(32)) ||
      part_of_clinic_doctor_mention?(match_data.pre_match, matched, match_data.post_match, whitelist)
  end

  def seeded_name_pattern(seeded)
    words = seeded.scan(/[[:alpha:]-]+/)
    if words.empty?
      /(?<![[:alpha:]])#{Regexp.escape(seeded)}(?![[:alpha:]])/iu
    else
      flex_parts = words.map { |w| seeded_word_pattern(w) }
      /(?<![[:alpha:]\[])#{flex_parts.join('[ \t\u00A0]+')}(?![[:alpha:]\]])/iu
    end
  end

  def seeded_word_pattern(word)
    norm = normalize_word(word)
    return special_short_name_pattern(norm) if SPECIAL_SHORT_NAME_FORMS.key?(norm)
    return Regexp.escape(norm) if norm.match?(/\A[a-z-]+\z/)

    inflected_cyrillic_word_pattern(norm) || (norm.length <= 4 ? short_cyrillic_word_pattern(norm) : long_cyrillic_word_pattern(norm))
  end

  def special_short_name_pattern(norm)
    forms = SPECIAL_SHORT_NAME_FORMS[norm].map { |f| Regexp.escape(f) }.join('|')
    "(?:#{forms}|#{Regexp.escape(norm)}#{KAZAKH_CASE_SUFFIXES})"
  end

  def inflected_cyrillic_word_pattern(norm)
    return adjectival_surname_pattern(norm) if adjectival_cyrillic_surname?(norm)
    return nil if norm.length < 3

    stem = Regexp.escape(norm[0..-2])
    return "(?:#{stem}#{SHORT_J_NAME_ENDINGS}|#{Regexp.escape(norm)}#{KAZAKH_CASE_SUFFIXES})" if norm.end_with?('й')
    return "(?:#{stem}#{SOFT_SIGN_NAME_ENDINGS}|#{Regexp.escape(norm)}#{KAZAKH_CASE_SUFFIXES})" if norm.end_with?('ь')
    return "(?:#{stem}#{SHORT_VOWEL_A_NAME_ENDINGS}|#{Regexp.escape(norm)}#{KAZAKH_CASE_SUFFIXES})" if norm.end_with?('а', 'я')

    nil
  end

  def adjectival_cyrillic_surname?(norm)
    (norm.length >= 6 && norm.end_with?('ский', 'цкий', 'ской', 'цкой', 'ская', 'цкая')) ||
      (norm.length >= 5 && norm.end_with?('ый', 'ой'))
  end

  def adjectival_surname_pattern(norm)
    stem = Regexp.escape(norm[0..-3])
    "(?:#{stem}#{ADJECTIVAL_SURNAME_ENDINGS}|#{Regexp.escape(norm)}#{KAZAKH_CASE_SUFFIXES})"
  end

  def short_cyrillic_word_pattern(norm)
    return "#{Regexp.escape(norm)}(?:|я|ю|ем|е|#{KAZAKH_CASE_SUFFIX_BODY})?" if norm.end_with?('и')

    if norm.length == 2 && norm.end_with?('я', 'а')
      stem = Regexp.escape(norm[0..-2])
      return "(?:#{Regexp.escape(norm)}#{KAZAKH_CASE_SUFFIXES}|#{stem}ю|#{stem}е|#{stem}и)"
    end

    "#{Regexp.escape(norm)}#{SHORT_CONSONANT_NAME_ENDINGS}"
  end

  def long_cyrillic_word_pattern(norm)
    stem = Llm::PiiNameLexicon.stem_word(norm)
    return short_cyrillic_word_pattern(norm) if stem.length < 4

    "(?:#{Regexp.escape(norm)}#{KAZAKH_CASE_SUFFIXES}|#{Regexp.escape(stem)}#{LONG_CYRILLIC_NAME_ENDINGS})"
  end

  def part_of_clinic_doctor_mention?(pre_match, matched, post_match, whitelist)
    return false unless whitelist.is_a?(Hash) && whitelist[:doctor_sets].present?

    before_words = pre_match.to_s.split(/[\r\n,.!?;:()\[\]{}]+/).last.to_s.scan(/[[:alpha:]-]{2,}/).last(2)
    matched_words = matched.to_s.scan(/[[:alpha:]-]{2,}/)
    after_words = post_match.to_s.split(/[\r\n,.!?;:()\[\]{}]+/).first.to_s.scan(/[[:alpha:]-]{2,}/).first(2)
    matches_clinic_doctor?(before_words + matched_words + after_words, whitelist)
  end

  def doctor_context?(prefix)
    prefix.to_s.match?(DOCTOR_CONTEXT_SUFFIX)
  end

  def stopword_or_service_word?(word, whitelist)
    norm = normalize_word(word)
    return true if norm.length < 2
    return true if STATIC_STOPWORDS.include?(norm) || STATIC_STOPWORDS.include?(word_stem(norm))

    service_words = whitelist.is_a?(Hash) ? whitelist[:service_words] : whitelist
    word_in_set?(norm, service_words)
  end

  def matches_clinic_doctor?(words, whitelist)
    return false unless whitelist.is_a?(Hash)

    Array(whitelist[:doctor_sets]).any? do |doc_entry|
      required = [doc_entry[:word_count], 2].min
      required.positive? && words.count { |w| word_in_set?(normalize_word(w), doc_entry[:terms]) } >= required
    end
  end

  def whitelisted_word?(word, whitelist)
    return false if whitelist.blank?

    norm = normalize_word(word)
    all_words = whitelist.is_a?(Hash) ? whitelist[:all_words] : whitelist
    word_in_set?(norm, all_words)
  end

  def word_in_set?(norm, set)
    set.present? && (set.include?(norm) || set.include?(word_stem(norm)))
  end

  def all_clinic_phones(scope)
    base = scope[:whitelist][:clinic_phones]
    combined = scope[:clinic_phones].empty? ? base : (base | scope[:clinic_phones])
    excluded = scope[:excluded_public_phones]
    excluded.empty? ? combined : (combined - excluded)
  end

  def all_clinic_emails(scope)
    base = scope[:whitelist][:clinic_emails]
    combined = scope[:clinic_emails].empty? ? base : (base | scope[:clinic_emails])
    excluded = scope[:excluded_public_emails]
    excluded.empty? ? combined : (combined - excluded)
  end

  def clinic_phone?(scope, canonical)
    return false if scope[:excluded_public_phones].include?(canonical)

    scope[:clinic_phones].include?(canonical) || scope[:whitelist][:clinic_phones].include?(canonical)
  end

  def clinic_email?(scope, canonical)
    return false if scope[:excluded_public_emails].include?(canonical)

    scope[:clinic_emails].include?(canonical) || scope[:whitelist][:clinic_emails].include?(canonical)
  end

  def empty_whitelist
    {
      service_words: Set.new.freeze,
      doctor_sets: [].freeze,
      all_words: Set.new.freeze,
      clinic_phones: Set.new.freeze,
      clinic_emails: Set.new.freeze
    }.freeze
  end

  def clinic_whitelist_for(account_id)
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    cached_data = fetch_cached_whitelist(account_id, now)
    return cached_data if cached_data

    loader_mutex = whitelist_loader_mutex_for(account_id)
    loader_mutex.synchronize do
      fresh_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      cached_after_wait = fetch_cached_whitelist(account_id, fresh_now)
      return cached_after_wait if cached_after_wait

      data = load_clinic_whitelist(account_id)
      store_cached_whitelist(account_id, data, fresh_now + WHITELIST_TTL_SECONDS)
      data
    end
  rescue StandardError
    empty_whitelist
  end

  def fetch_cached_whitelist(account_id, now)
    @whitelist_mutex.synchronize do
      cached = @whitelist_cache[account_id]
      return nil unless cached && cached[:expires_at] > now

      @whitelist_cache.delete(account_id)
      @whitelist_cache[account_id] = cached
      cached[:data]
    end
  end

  def store_cached_whitelist(account_id, data, expires_at)
    @whitelist_mutex.synchronize do
      @whitelist_cache.delete(account_id)
      @whitelist_cache[account_id] = { data: data, expires_at: expires_at }
      while @whitelist_cache.size > WHITELIST_CACHE_MAX_ENTRIES
        evicted_id, = @whitelist_cache.shift
        @whitelist_loader_mutexes.delete(evicted_id)
      end
    end
  end

  def whitelist_loader_mutex_for(account_id)
    @whitelist_mutex.synchronize do
      @whitelist_loader_mutexes[account_id] ||= Mutex.new
    end
  end

  def load_clinic_whitelist(account_id)
    service_words = Set.new
    fetch_clinic_non_doctor_names(account_id).each { |entry| add_whitelist_words!(service_words, entry) }
    doctor_sets = build_doctor_whitelist_sets(account_id)
    all_words = (service_words + doctor_sets.flat_map { |d| d[:terms].to_a }).to_set
    clinic_phones, clinic_emails = extract_clinic_contacts(account_id)
    {
      service_words: service_words.freeze,
      doctor_sets: doctor_sets.freeze,
      all_words: all_words.freeze,
      clinic_phones: clinic_phones.freeze,
      clinic_emails: clinic_emails.freeze
    }.freeze
  end

  def extract_clinic_contacts(account_id)
    phones = Set.new
    emails = Set.new
    fetch_clinic_contact_texts(account_id).each do |chunk|
      extract_canonical_phones(chunk).each { |p| phones << p }
      extract_canonical_emails(chunk).each { |e| emails << e }
    end
    [phones, emails]
  end

  def fetch_clinic_contact_texts(account_id)
    texts = []
    append_account_and_assistant_texts!(texts, account_id)
    append_kb_texts!(texts, account_id)
    append_channel_contact_texts!(texts, account_id)
    texts
  end

  def append_account_and_assistant_texts!(texts, account_id)
    append_account_clinic_texts!(texts, account_id)
    return unless defined?(Captain::Assistant)

    Captain::Assistant.where(account_id: account_id).pluck(:description, :config, :response_guidelines, :guardrails).each do |row|
      row.each { |item| collect_text_leaves!(texts, item) }
    end
  end

  def append_account_clinic_texts!(texts, account_id)
    return unless defined?(Account)

    account = Account.find_by(id: account_id)
    return unless account

    clinic_ctx = account.try(:captain_clinic_context)
    texts << clinic_ctx.to_s if clinic_ctx.present?
    texts << account.support_email.to_s if account.try(:support_email).present?
    custom_ctx = account.custom_attributes.is_a?(Hash) ? account.custom_attributes['captain_clinic_context'] : nil
    texts << custom_ctx.to_s if custom_ctx.present?
  end

  def append_kb_texts!(texts, account_id)
    return unless defined?(Captain::AssistantResponse)

    scope = Captain::AssistantResponse.where(account_id: account_id).approved
    scope = scope.generally_visible if scope.respond_to?(:generally_visible)
    scope = scope.where(restricted_to_assistants: false) if Captain::AssistantResponse.column_names.include?('restricted_to_assistants')
    scope.limit(200).pluck(:answer).each { |a| texts << a.to_s if a.present? }
  end

  def append_channel_contact_texts!(texts, account_id)
    append_plucked_texts!(texts, Channel::Whatsapp, account_id, :phone_number) if defined?(Channel::Whatsapp)
    append_plucked_texts!(texts, Channel::WhatsappWeb, account_id, :phone_number) if defined?(Channel::WhatsappWeb)
    append_plucked_texts!(texts, Channel::Email, account_id, :email, :forward_to_email) if defined?(Channel::Email)
    return unless defined?(Telephony::NumberBinding)

    append_plucked_texts!(texts, Telephony::NumberBinding, account_id, :phone_number, :display_phone_number, :ingress_number)
  end

  def append_plucked_texts!(texts, model_class, account_id, *columns)
    model_class.where(account_id: account_id).pluck(*columns).flatten.each do |value|
      texts << value.to_s if value.present?
    end
  end

  def collect_text_leaves!(texts, value)
    case value
    when String then texts << value if value.present?
    when Array then value.each { |item| collect_text_leaves!(texts, item) }
    when Hash then value.each_value { |item| collect_text_leaves!(texts, item) }
    end
  end

  def extract_canonical_phones(text)
    return [] unless text.is_a?(String) && text.present?

    found = extract_pattern_canonical_phones(text)
    text.gsub(BARE_GEO_TEN_DIGIT_PHONE_PATTERN) do |match|
      found << "+7#{match}" if phone_context_prefix?(Regexp.last_match.pre_match.last(PHONE_CONTEXT_LOOKBACK_CHARS))
      match
    end
    found.uniq
  end

  def extract_pattern_canonical_phones(text)
    found = []
    ALL_PHONE_PATTERNS.each do |pat|
      text.gsub(pat) do |raw|
        unless skip_phone_match?(pat, raw, Regexp.last_match.pre_match)
          canonical = canonical_phone(raw)
          found << canonical if canonical.present?
        end
        raw
      end
    end
    found
  end

  def extract_canonical_emails(text)
    return [] unless text.is_a?(String) && text.include?('@')

    text.scan(EMAIL_PATTERN).filter_map { |raw| canonical_email(raw) }.uniq
  end

  def fetch_clinic_non_doctor_names(account_id)
    names = []
    names << Account.where(id: account_id).pick(:name) if defined?(Account)
    names.concat(Scheduling::Service.where(account_id: account_id).pluck(:name)) if defined?(Scheduling::Service)
    names.concat(Captain::Assistant.where(account_id: account_id).pluck(:name)) if defined?(Captain::Assistant)
    names.compact_blank
  end

  def build_doctor_whitelist_sets(account_id)
    return [] unless defined?(Scheduling::Resource)

    Scheduling::Resource.where(account_id: account_id).pluck(:name).compact_blank.filter_map do |doc_name|
      raw_tokens = doc_name.to_s.scan(/[[:alpha:]]{2,}/)
      next if raw_tokens.empty?

      terms = Set.new
      add_whitelist_words!(terms, doc_name)
      { word_count: raw_tokens.size, terms: terms.freeze }.freeze
    end
  end

  def add_whitelist_words!(words, entry)
    entry.to_s.scan(/[[:alpha:]]{2,}/).each do |word|
      norm = normalize_word(word)
      words << norm
      stem = word_stem(norm)
      words << stem if stem.length >= 4
    end
  end

  def normalize_word(word)
    word.to_s.unicode_normalize(:nfkc).downcase
  end

  def word_stem(norm_word)
    return norm_word if norm_word.length < 5

    norm_word.sub(/(?:овой|евой|иной|ому|ему|ой|ей|ом|ем|ами|ями|ах|ях|у|ю|а|я|е|ы|и)\z/u, '')
  end

  def normalize_name_key(value)
    value.to_s.unicode_normalize(:nfkc).squish.downcase
  end

  def canonical_email(raw_value)
    str = raw_value.to_s.strip.downcase
    str.match?(/\A[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}\z/) ? str : nil
  end

  def canonical_phone(raw_value)
    str = safe_utf8_text(raw_value.to_s).strip
    return nil if str.blank?

    digits = str.gsub(/\D/, '')
    return "+7#{digits[1..]}" if kz_cis_eleven_digit_phone?(digits)
    return "+7#{digits}" if kz_ru_ten_digit_phone?(digits, str)
    return "+#{digits}" if str.start_with?('+') && digits.length.between?(10, 15)

    normalize_via_contact_phone_normalizer(str, digits)
  rescue StandardError
    nil
  end

  def kz_cis_eleven_digit_phone?(digits)
    digits.length == 11 && digits.match?(/\A[78][34789]\d{9}\z/)
  end

  def kz_ru_ten_digit_phone?(digits, raw_str = '')
    return false unless digits.length == 10
    return true if digits.match?(/\A(?:9\d{2}|70[0-8]|747|75[01]|76[0-4]|77[15678])\d{7}\z/)

    digits.match?(/\A(?:7[12]\d|[348]\d{2})\d{7}\z/) && raw_str.match?(/[ \t\u00A0\u202F().\u2010-\u2015-]/)
  end

  def normalize_allowlist_phone(raw)
    cleaned = safe_utf8_text(raw.to_s).strip
    return nil if cleaned.blank?

    canonical = canonical_phone(cleaned)
    return canonical if canonical.present?

    digits = cleaned.gsub(/\D/, '')
    "+7#{digits}" if digits.length == 10 && digits.match?(/\A[34789]\d{9}\z/)
  end

  def normalize_via_contact_phone_normalizer(str, digits)
    return nil unless defined?(Contacts::PhoneNumberNormalizer) && digits.length.between?(10, 15)

    normalized = Contacts::PhoneNumberNormalizer.normalize(str)
    normalized if normalized.present? && normalized.start_with?('+')
  end

  def register_token(kind, canonical_key, original_value)
    register_in_scope(current_scope, kind, canonical_key, original_value)
  end

  def register_in_scope(scope, kind, canonical_key, original_value)
    s_key = scope_key(scope)
    token_id = scope.dig(:external_tokens, "#{kind}:#{canonical_key}") || hmac_token_id(s_key, kind, canonical_key)
    compound_id = "#{kind}:#{token_id}"
    unless scope[:memory].key?(compound_id)
      scope[:memory][compound_id] = original_value
      write_redis_entry(s_key, kind, token_id, original_value)
    end
    "[PII_#{kind}_#{token_id}]"
  end

  def same_scope?(previous, account_id, scope_id)
    previous.present? && previous[:account_id] == account_id.to_i && previous[:scope_id] == scope_id.to_s
  end

  def scope_key(scope) = "acct:#{scope[:account_id]}:#{scope[:scope_id]}"

  def hmac_token_id(s_key, kind, canonical_key)
    OpenSSL::HMAC.hexdigest('SHA256', secret_material, "pii_token:v1:#{s_key}:#{kind}:#{canonical_key}")[0, 8].upcase
  end

  def scope_digest(s_key)
    OpenSSL::HMAC.hexdigest('SHA256', secret_material, "pii_scope:v1:#{s_key}")[0, 24]
  end

  def redis_key(s_key, kind, token_id)
    "#{REDIS_KEY_PREFIX}:#{scope_digest(s_key)}:#{kind}:#{token_id}"
  end

  def secret_material
    key = Rails.application.secret_key_base.to_s
    return key if key.present?
    raise 'Rails.application.secret_key_base is required for Llm::PiiSessionPseudonymizer' if Rails.env.production?

    'onelink-nonprod-pii-session-pseudonymizer-key'
  end

  def encryptor_for(s_key)
    key = OpenSSL::HMAC.digest('SHA256', secret_material, "pii_vault_enc:v1:#{s_key}")
    ActiveSupport::MessageEncryptor.new(key, cipher: 'aes-256-gcm')
  end

  def write_redis_entry(s_key, kind, token_id, value)
    return unless defined?(Redis::Alfred)

    encrypted = encryptor_for(s_key).encrypt_and_sign(value.to_s, purpose: "#{s_key}:#{kind}:#{token_id}")
    Redis::Alfred.set(redis_key(s_key, kind, token_id), encrypted, ex: REDIS_TTL_SECONDS)
  rescue StandardError
    nil
  end

  def resolve_token(scope, s_key, kind, token_id)
    compound_id = "#{kind}:#{token_id}"
    scope[:memory][compound_id] || read_redis_entry(scope, s_key, kind, token_id)
  end

  def read_redis_entry(scope, s_key, kind, token_id)
    return nil unless defined?(Redis::Alfred)

    encrypted = Redis::Alfred.get(redis_key(s_key, kind, token_id))
    return nil if encrypted.blank?

    decrypted = encryptor_for(s_key).decrypt_and_verify(encrypted, purpose: "#{s_key}:#{kind}:#{token_id}")
    decrypted.is_a?(String) && decrypted.present? ? (scope[:memory]["#{kind}:#{token_id}"] = decrypted) : nil
  rescue StandardError
    nil
  end

  private_class_method :restore_scope_from_snapshot, :build_scope, :seed_scope!, :seed_contacts_list!,
                       :finalize_seeded_lists!, :seed_contact_into_scope!, :seed_contact_phones!, :seed_contact_emails!,
                       :exclude_public_phone_in_scope!, :exclude_public_email_in_scope!,
                       :seed_contact_names!, :extract_contact_name_parts, :contact_name_variants,
                       :seed_conversation_appointments!, :seed_appointment_fields!, :seed_phone_candidate!, :seed_email_candidate!,
                       :seed_name_candidate!, :register_name_words_in_scope, :hydrate_scope_names_from_redis!,
                       :hydrate_redis_name_key!, :add_hydrated_name_candidate!, :import_single_external_token!,
                       :store_imported_external_token!, :register_external_token_lookup!, :register_external_phone!,
                       :register_external_email!, :register_external_name!, :invalid_seeded_name_string?,
                       :seedable_name_words?, :seedable_single_word?, :data_uri_base64?, :mask_phones,
                       :replace_phones, :skip_phone_match?, :replace_contextual_geo_phones, :phone_context_prefix?,
                       :non_phone_context_prefix?, :phone_context_raw_clause, :normalize_phone_context_clause,
                       :collapse_safe_phone_parentheticals, :trim_phone_context_sentences, :mask_emails, :replace_emails,
                       :mask_seeded_names, :excluded_name_match?, :seeded_name_pattern, :seeded_word_pattern, :special_short_name_pattern,
                       :inflected_cyrillic_word_pattern, :adjectival_cyrillic_surname?, :adjectival_surname_pattern,
                       :short_cyrillic_word_pattern, :long_cyrillic_word_pattern, :part_of_clinic_doctor_mention?,
                       :doctor_context?, :stopword_or_service_word?, :matches_clinic_doctor?,
                       :whitelisted_word?, :word_in_set?, :all_clinic_phones, :all_clinic_emails,
                       :clinic_phone?, :clinic_email?, :empty_whitelist, :clinic_whitelist_for,
                       :fetch_cached_whitelist, :store_cached_whitelist, :whitelist_loader_mutex_for,
                       :load_clinic_whitelist, :extract_clinic_contacts, :fetch_clinic_contact_texts,
                       :append_account_and_assistant_texts!, :append_account_clinic_texts!, :append_kb_texts!,
                       :append_channel_contact_texts!, :collect_text_leaves!, :extract_canonical_phones, :extract_pattern_canonical_phones,
                       :extract_canonical_emails, :fetch_clinic_non_doctor_names, :build_doctor_whitelist_sets,
                       :add_whitelist_words!, :normalize_word, :word_stem, :normalize_name_key, :canonical_email,
                       :kz_cis_eleven_digit_phone?, :kz_ru_ten_digit_phone?, :normalize_allowlist_phone,
                       :normalize_via_contact_phone_normalizer, :register_token, :register_in_scope, :same_scope?,
                       :scope_key, :hmac_token_id, :scope_digest, :redis_key, :secret_material, :encryptor_for,
                       :write_redis_entry, :resolve_token, :read_redis_entry
end
# rubocop:enable Metrics/ModuleLength, Metrics/CollectionLiteralLength
