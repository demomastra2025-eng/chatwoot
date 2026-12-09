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
  SKIP_BIRTH_DATES_KEY = :llm_pii_skip_birth_dates
  REDIS_KEY_PREFIX = 'pii_vault:v1'
  REDIS_TTL_SECONDS = 7.days.to_i
  REDIS_HYDRATE_NAMES_LIMIT = 50
  WHITELIST_TTL_SECONDS = 300
  WHITELIST_CACHE_MAX_ENTRIES = 256
  TOKEN_PATTERN = /\[PII_(NAME|PHONE|EMAIL)_([0-9A-F]{8})\]/
  REDACTED_PLACEHOLDER = '[СКРЫТО]'
  REDACTED_PHONE_PLACEHOLDER = '[ТЕЛЕФОН СКРЫТ]'
  REDACTED_EMAIL_PLACEHOLDER = '[EMAIL СКРЫТ]'
  REDACTED_BIRTH_DATE = '[ДАТА РОЖДЕНИЯ СКРЫТА]'

  BIRTH_MONTH = /(?:января|февраля|марта|апреля|мая|июня|июля|августа|сентября|октября|ноября|декабря|
                  қа[ңн]тар|а[қк]пан|наурыз|с[әа]у[іи]р|мамыр|маусым|ш[іи]лде|тамыз|[қк][ыі]рк[үу]йек|[қк]азан|[қк]араша|желто[қк]сан)/ix
  BIRTH_DAY = /(?:0?[1-9]|[12]\d|3[01])/
  BIRTH_MONTH_NUMBER = /(?:0?[1-9]|1[0-2])/
  BIRTH_YEAR = /[12]\d{3}/
  BIRTH_DATE = %r{
    #{BIRTH_YEAR}-#{BIRTH_MONTH_NUMBER}-#{BIRTH_DAY}(?:T\d\d:\d\d(?::\d\d(?:\.\d+)?)?(?:Z|[+-]\d\d:?\d\d)?)? |
    #{BIRTH_DAY}[./-]#{BIRTH_MONTH_NUMBER}[./-]#{BIRTH_YEAR} |
    #{BIRTH_DAY}[[:blank:]]+#{BIRTH_MONTH}[[:blank:]]+#{BIRTH_YEAR} |
    #{BIRTH_YEAR}[[:blank:]]+жыл[ғг]ы[[:blank:]]+#{BIRTH_DAY}[[:blank:]]+#{BIRTH_MONTH}
  }ix
  BIRTH_SHORT_DATE = %r{#{BIRTH_DAY}[./]#{BIRTH_MONTH_NUMBER}[./]\d{2}}
  BIRTH_SUFFIX = /[[:blank:]]*(?:г\.\s*р\.?|ж\.\s*т\.?|года\s+рождения|жылы\s+ту[ғг]ан)/i
  BIRTH_YEAR_MARKER = /[[:blank:]]*(?:гг?\.?|ж\.?)/i
  BIRTH_VALUE = /
    (?<![[:alnum:]_])(?:(?<date>#{BIRTH_DATE})|#{BIRTH_SHORT_DATE}|#{BIRTH_YEAR})
    (?:(?<birth_suffix>#{BIRTH_SUFFIX})|#{BIRTH_YEAR_MARKER})?(?![[:alnum:]_])
  /x
  BIRTH_LABEL = %r{(?:дата[ _]+рождения|год[ _]+рождения|д[./]?[[:blank:]]*р\.?|родил(?:ся|ась|ись)|рожд[её]н[аы]?|
                  (?:ту[ғг]ан|туыл[ғг]ан)(?:[ _]+(?:к[үу]н[іи]|жылы))?|д[үу]ниеге\s+келген|
                  (?:(?:client|patient|medelement)_)?(?:date[ _]?of[ _]?birth|birth[ _]?date|birthday|dob))}ix
  BIRTH_PREFIX = /
    (?<![[:alnum:]_])#{BIRTH_LABEL}(?:[[:blank:]]+[[:alpha:]][[:alpha:]'’-]*){0,3}["»']?\s*[:=—-]?\s*(?:["«']\s*)?\z
  /ix

  RAW_TECHNICAL_PLACEHOLDER_PATTERN = /
    \[(?:REDACTED|IIN(?:_TOKEN)?(?:_[A-Z0-9_]+)?|(?:PHONE|EMAIL|NAME|PERSON|ORG|ADDRESS)(?:_\d+)?|PII(?:_[A-Z0-9_]+)?)\] |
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
  PHONE_CONTEXT_LOOKBACK_CHARS = 260
  PHONE_CONTEXT_TRAILING_COLON_NEWLINE = /: *(?:\r?\n) *(?=(?:["'«“„‘‚‹(\[] *){0,2}\z)/
  PHONE_CONTEXT_OPEN_WRAPPER = '(?:["\'«“„‘‚‹(\[][[:space:]]*){0,2}'
  PHONE_CONTEXT_CLOSE_WRAPPER = '["\'»”’›]?'
  PHONE_CONTEXT_SAFE_PAREN_PATTERN = %r{\([а-яёәіңғүұқөһa-z0-9 ,./№\#'\u2019—–-]{1,100}\)}iu
  PHONE_CONTEXT_PURPOSE_PAREN_PATTERN = /
    \A\([[:space:]]*
    (?:
      (?:[а-яёәіңғүұқөһa-z0-9'\u2019-]+\.?(?:[[:space:]]*,[[:space:]]*|[[:space:]]+)){0,3}
      (?:для|по|о|об|про|насч[её]т|касательно|относительно|при|чтобы|на[[:space:]]+случай|
         уточнени[ея]|сверк[аи]|проверк[аи]|подтверждени[ея]|вопрос(?:ы|ов|ам)?|
         for|about|regarding|concerning|on|to|verifying|checking|confirming)[[:space:]]+.* |
      .*[[:space:]]+(?:бойынша|үшін|туралы)
    )
    [[:space:]]*\)\z
  /xiu
  PHONE_CONTEXT_TRAILING_PURPOSE_PAREN_PATTERN = /
    \A\([^)]*
    (?:[[:space:]]*[—–-][[:space:]]*|[[:space:]]+)
    (?:уточнение|сверка|проверка|вопросы|verification|check|checking)
    [[:space:]]*\)\z
  /xiu
  PHONE_CONTEXT_ABBREV_END_PATTERN = /(?:\A|[^[:alpha:]])(?:тел|tel|no|nr|num|ref|doc|ext|доп|конт|моб|раб|дом|гор)\z/iu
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
    'заказ|заказа|заказу|договор|договора|договору|сч[её]т|сч[её]та|сч[её]ту|артикул|артикула|артикулу|промокод|промокода|',
    'пин-?код|пин-?кода|штрих-?код|штрих-?кода|код|кода|коду|инвойс|инвойса|инвойсу|документ|документа|документу|',
    'талон|талона|талону|полис|полиса|полису|квитанция|квитанции|накладная|накладной|заявка|заявки|заявке|обращение|обращения|обращению|',
    'карта|карты|карте|бронь|брони|бронирования|билет|билета|билету|чек|чека|чеку|акт|акта|акту|посылка|посылки|отправление|отправления|',
    'лицевого|иин|жсн|инн|бин|снилс|',
    'order|contract|invoice|article|sku|code|ticket|policy|tracking|receipt|iin|bin|',
    'тапсырыс|шарт|шот|түбіртек)',
    "(?:[[:space:]:;,—–)-]|\\z))[а-яёәіңғүұқөһa-z'\u2019-]{1,24}\\.?"
  ].join.freeze
  PHONE_CONTEXT_SLOT_INDEX = '(?:[[:space:]]*(?:№|\#)[[:space:]]*\d{1,2})'
  PHONE_CONTEXT_MODIFIERS =
    "(?:(?:[[:space:]]*[:—–-])?(?:#{PHONE_CONTEXT_SLOT_INDEX}|[[:space:]]+#{PHONE_CONTEXT_MODIFIER_WORD}){1,8})?".freeze
  NON_PHONE_CONTEXT_PREFIX = /
    (?:\A|[^[:alpha:]])
    (?:
      номер(?:а|у|ом)?[[:space:]]+(?:записи|документа) |
      трек-?номер(?:а|у|ом)?(?:[[:space:]]*(?:№|\#|(?<![[:alpha:]])no\.))? |
      (?:номер(?:а|у|ом)?[[:space:]]+)?
      (?:заказа|договора|сч[её]та|заявки|обращения|талона|полиса|карты|квитанции|артикула(?:[[:space:]]+товара)?|
         накладной|посылки|отправления|брони(?:рования)?|билета|чека|акта|инвойса|документа|лицевого[[:space:]]+сч[её]та|
         промокода|пин-?кода|штрих-?кода|
         кода(?:[[:space:]]+(?:подтверждения|проверки|доступа|заказа|товара|активации|
            брони|записи|клиента|пациента|(?:из[[:space:]]+)?(?:смс|sms)))?) |
      (?:заказ|договор|сч[её]т|заявка|талон|полис|карта|квитанция|накладная|посылка|бронь|билет|чек|акт|инвойс|документ|
         артикул(?:[[:space:]]+товара)?|промокод|пин-?код|штрих-?код|иин|жсн|инн|бин|снилс|
         код(?:[[:space:]]+(?:подтверждения|проверки|доступа|заказа|товара|активации|брони|записи|клиента|пациента|(?:из[[:space:]]+)?(?:смс|sms)))?)
      (?:[[:space:]]*(?:№|\#|(?<![[:alpha:]])no\.))? |
      (?:заказу|договору|сч[её]ту|заявке|обращению|талону|полису|карте|квитанции|артикулу|
         накладной|посылке|отправлению|брони(?:рованию)?|билету|чеку|акту|инвойсу|коду|документу)
      [[:space:]]*(?:№|\#|(?<![[:alpha:]])no\.) |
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
    (?:[[:space:]]+(?:is|are|was|это))?
    #{PHONE_CONTEXT_CLOSE_WRAPPER}[[:space:]:;,—–№\#)-]{0,6}#{PHONE_CONTEXT_OPEN_WRAPPER}
    \z
  /xiu
  PHONE_PURPOSE_TAIL_TOKEN = [
    '(?:(?:№|\#)[0-9а-яёәіңғүұқөһa-z-]{1,20}(?:\.[0-9]{1,8})?|№|\#|no\.|',
    "[а-яёәіңғүұқөһa-z0-9](?:[а-яёәіңғүұқөһa-z0-9'\u2019-]{0,22}[а-яёәіңғүұқөһa-z0-9])?(?:\\.[0-9]{1,8})?)"
  ].join.freeze
  PHONE_PURPOSE_TAIL_SEP = '(?:[[:space:]]*[,/&()—–"«»“”„‘’‚‹›][[:space:](),/&—–"«»“”„‘’‚‹›]*|[[:space:]]+|(?=[№\#]))'
  PHONE_PURPOSE_CONTEXT_PREFIX = /
    (?:\A|[^[:alpha:]])
    (?:
      телефон(?:а|у|е|ом|ы|ым|ына|ыңыз|ға)? |
      (?:тел|tel)\.? |
      (?:моб|гор|раб|дом|конт)\.(?:[[:space:]]+(?:тел\.?|телефон[а-яёәіңғүұқөһ]*|номер[а-яёәіңғүұқөһ]*))? |
      (?:мой|наш|ваш|по|телефонн(?:ый|ого|ому)|сотов(?:ый|ого|ому)|мобильн(?:ый|ого|ому)|городск(?:ой|ого|ому)|
         стационарн(?:ый|ого|ому)|домашн(?:ий|его|ему)|рабоч(?:ий|его|ему)|контактн(?:ый|ого|ому)|личн(?:ый|ого|ому)|
         основн(?:ой|ого|ому)|прям(?:ой|ого|ому)|запасн(?:ой|ого|ому)|экстренн(?:ый|ого|ому)|резервн(?:ый|ого|ому)|
         дополнительн(?:ый|ого|ому))
         [[:space:]]+(?:номер(?:а|у|ом)?|телефон(?:а|у|е|ом|ы)?) |
      сотов(?:ый|ого|ому)|мобильн(?:ый|ого|ому)|городск(?:ой|ого|ому)|стационарн(?:ый|ого|ому)|
         домашн(?:ий|его|ему)|рабоч(?:ий|его|ему) |
      номер(?:а|у|ом)?[[:space:]]+(?:
        телефона|сотового|мобильного|городского|стационарного|домашнего|рабочего|личного|основного|прямого|
        запасного|резервного|экстренного|дополнительного|ватсап[ае]?|вотсап[ае]?|whatsapp |
        для[[:space:]]+(?:(?:обратн(?:ой|ого)|экстренн(?:ой|ого))[[:space:]]+)?(?:связи|звонка|записи|перезвона) |
        (?:обратн(?:ой|ого)|экстренн(?:ой|ого))[[:space:]]+связи |
        мамы|матери|папы|отца|реб[её]нка|сына|дочери|жены|супруги|мужа|супруга|
        родственника|родителя|родителей|опекуна|представителя|абонента|клиента|пациента
      ) |
      для[[:space:]]+(?:(?:обратн(?:ой|ого)|экстренн(?:ой|ого))[[:space:]]+)?(?:связи|звонка|записи|перезвона) |
      контакт(?:а|ы|ов|ный|ного)? |
      (?:пере|по)?звон(?:ите|ить|и|ок)?(?:[[:space:]]+(?:пожалуйста|мне|нам))? |
      набер(?:ите|и)(?:[[:space:]]+(?:пожалуйста|мне|нам))? |
      ватсап[ае]?|вотсап[ае]?|whatsapp |
      (?:(?:mobile|cell|contact|work|home|office|callback|emergency|personal|backup|additional|direct|fixed|city|local)[[:space:]]+)?
         (?:(?:tele)?phone|cellphone|landline|(?:land|fixed|direct|phone|contact)[[:space:]]+line|contact)(?:[[:space:]]+number)? |
      (?:mobile|cell|landline|contact|callback|emergency|work|home|office|personal|backup|additional|
         direct|fixed|city|local|my|our|your)[[:space:]]+number |
      number[[:space:]]+for[[:space:]]+(?:(?:emergency[[:space:]]+)?contact|callback|calls?|reaching) |
      for[[:space:]]+(?:(?:emergency[[:space:]]+)?contact|callback|calls?|reaching) |
      mobile|cell|landline|cellphone|callback |
      call(?:[[:space:]]+(?:me|us))?(?:[[:space:]]+back)? |
      reach(?:[[:space:]]+(?:me|us))? |
      (?:(?:шұғыл[[:space:]]+)?байланыс(?:[[:space:]]+үшін)?|ұялы|қалалық|стационарлық|үй|жұмыс|жеке|қосымша|
         негізгі|резервтік|тікелей|менің|біздің|сіздің)
         [[:space:]]+(?:нөмір(?:ім|і|іңіз|іне|ге)?|телефон(?:ым|ы|ына|ыңыз|ға)?) |
      байланыс(?:[[:space:]]+үшін)? |
      нөмір(?:ім|іңіз) |
      қалалық|ұялы|стационарлық |
      қоңырау(?:[[:space:]]+шал(?:ыңыз|саңыз|у))? |
      хабарлас(?:у|ыңыз)
    )
    (?:#{PHONE_CONTEXT_SLOT_INDEX}|[[:space:]]+#{PHONE_CONTEXT_MODIFIER_WORD}){0,6}
    (?:
      (?:[[:space:]]*[:,—–-][[:space:]]*|[[:space:]]+)
         (?:для(?:[[:space:]]+того,?[[:space:]]*чтобы)?|чтобы|на[[:space:]]+случай|
            по|о|об|про|насч[её]т|касательно|относительно|при|
            уточнени[ея]|сверк[аи]|проверк[аи]|подтверждени[ея]|вопрос(?:ы|ов|ам)?|
            for|about|regarding|concerning|on|to|verifying|checking|confirming|
            in[[:space:]]+case[[:space:]]+of|related[[:space:]]+to|with[[:space:]]+regard[[:space:]]+to)
         [[:space:]]+(?:[("«“„‘‚‹][[:space:]]*)?#{PHONE_PURPOSE_TAIL_TOKEN}(?:#{PHONE_PURPOSE_TAIL_SEP}#{PHONE_PURPOSE_TAIL_TOKEN}){0,29} |
      (?:[[:space:]]*[:,—–-][[:space:]]*|[[:space:]]+)
         (?:[("«“„‘‚‹][[:space:]]*)?#{PHONE_PURPOSE_TAIL_TOKEN}(?:#{PHONE_PURPOSE_TAIL_SEP}#{PHONE_PURPOSE_TAIL_TOKEN}){0,24}
         [[:space:]]*(?:[)"»”’›][[:space:]]*)?(?:бойынша|үшін|туралы|арналған|тексеруге|растауға|нақтылауға)
    )
    [[:space:]:;,—–"'»”’›)-]{1,6}#{PHONE_CONTEXT_OPEN_WRAPPER}
    \z
  /xiu
  PHONE_PURPOSE_GENERIC_CONTACT_SIBLING = /
    (?:
      для[[:space:]]+(?:(?:обратн(?:ой|ого)|экстренн(?:ой|ого))[[:space:]]+)?(?:связи|звонка|записи|перезвона) |
      for[[:space:]]+(?:(?:emergency[[:space:]]+)?contact|callback|calls?|reaching) |
      байланыс(?:[[:space:]]+үшін)?
    )
    (?:[[:space:]]*,[[:space:]]*|[[:space:]]+(?:и|а|но|либо|and|or|және|мен)[[:space:]]+)
  /xiu
  PHONE_PURPOSE_CLAUSE_SIBLING_BOUNDARY = /
    [[:space:]]*(?:,|—|–)[[:space:]]*
    (?:(?:и|а|но|затем|потом|далее|дальше|теперь|сейчас|также|дополнительно|после[[:space:]]+этого|после[[:space:]]+чего|
          and|but|then|next|now|also|after[[:space:]]+that|afterwards?|
          by[[:space:]]+the[[:space:]]+way|btw|кстати|а[[:space:]]+ещ[её]|айта[[:space:]]+кетейін|
          содан[[:space:]]+кейін|одан[[:space:]]+кейін|кейін|сосын|енді|қазір)(?:[[:space:]]*,[[:space:]]*|[[:space:]]+)){0,2}
  /xiu
  PHONE_PURPOSE_SIBLING_LEADING_PREFIX = /
    \A(?:(?:ваш|свой|наш|мой|его|е[её]|их|your|the|my|our|сіздің)[[:space:]]+|(?:№|\#)[[:space:]]*)+
  /xiu
  PHONE_PURPOSE_SIBLING_FIELD_START = /
    \A
    (?:(?:ваш|свой|наш|мой|его|е[её]|их|your|the|my|our|сіздің)[[:space:]]+)?
    (?:
      (?:номер[[:space:]]+|(?:№|\#)[[:space:]]*)(?:заказа|договора|сч[её]та|заявки|обращения|талона|полиса|карты|квитанции|артикула|
         накладной|посылки|отправления|брони(?:рования)?|билета|чека|акта|инвойса|лицевого|кода) |
      (?:заказ|договор|сч[её]т|заявка|талон|полис|карта|квитанция|накладная|посылка|бронь|билет|чек|акт|инвойс|
         артикул|промокод|пин-?код|штрих-?код|иин|жсн|инн|бин|снилс|код)(?:[[:space:]]|\z|[:;,—–№\#-]) |
      (?:order|contract|invoice|account|ticket|booking|policy|card|tracking|receipt|reference|case|claim|
         document|doc|article|sku|iin|bin|code|confirmation|verification|access|promo|sms|pin)(?:[[:space:]]|\z|[:;,—–№\#-]) |
      (?:тапсырыс|шарт|шот|өтінім|талон|полис|карта|түбіртек|бронь|билет|чек|артикул|растау|код)(?:[[:space:]]|\z|[:;,—–№\#-])
    )
  /xiu
  PHONE_PURPOSE_SEQUENCER_SHIFT = /
    (?:[[:space:]]*(?:,|—|–)[[:space:]]*|[[:space:]]+(?:и|а|но|and|but|және|мен)[[:space:]]+)
    (?:(?:и|а|но|and|but|және|мен)(?:[[:space:]]*,[[:space:]]*|[[:space:]]+))?
    (?:затем|потом|далее|дальше|теперь|сейчас|после[[:space:]]+этого|после[[:space:]]+чего|при[[:space:]]+этом|
       then|after[[:space:]]+that|afterwards?|next|now|right[[:space:]]+now|
       содан[[:space:]]+кейін|одан[[:space:]]+кейін|кейін|сосын|сонан[[:space:]]+соң|одан[[:space:]]+соң|сонымен[[:space:]]+қатар|енді|қазір)
    (?:[[:space:]]*(?:,|—|–)[[:space:]]*|[[:space:]]+)
  /xiu
  PHONE_REINTRO_KEYWORD = /
    (?:\A|[^[:alpha:]])
    (?:телефон[а-яёәіңғүұқөһ]*|(?:тел|tel)\.|phone|landline|(?:land|fixed|direct)[[:space:]]+line|
       cell(?:phone)?|mobile|звон[а-яёәіңғүұқөһ]*|набер[а-яёәіңғүұқөһ]*|
       стационарн[а-яёәіңғүұқөһ]*|городск[а-яёәіңғүұқөһ]*|сотов[а-яёәіңғүұқөһ]*|мобильн[а-яёәіңғүұқөһ]*|
       байланыс[а-яёәіңғүұқөһ]*|қоңырау|номер[[:space:]]+телефона)
  /xiu
  PHONE_PURPOSE_DIRECTIVE_SHIFT = /
    (?:[[:space:]]*(?:,|—|–)[[:space:]]*|[[:space:]]+(?:и|а|но|and|but|және|мен)[[:space:]]+)
    (?:(?:и|а|но|затем|потом|далее|дальше|теперь|сейчас|после[[:space:]]+этого|после[[:space:]]+чего|при[[:space:]]+этом|
          также|дополнительно|пожалуйста|сразу|обязательно|заранее|предварительно|сначала|
          and|then|next|now|right[[:space:]]+now|after[[:space:]]+that|afterwards?|also|please|first|finally|
          содан[[:space:]]+кейін|одан[[:space:]]+кейін|кейін|сосын|сонан[[:space:]]+соң|одан[[:space:]]+соң|
          сонымен[[:space:]]+қатар|енді|қазір)(?:[[:space:]]*,[[:space:]]*|[[:space:]]+)){0,3}
    (?:(?:оператору|менеджеру|специалисту|администратору|сотруднику|нам|мне)[[:space:]]+)?
    (?:назовите|назвать|назвав|укажите|указать|указав|сообщите|сообщить|сообщив|
       скажите|сказать|сказав|покажите|показать|прочитайте|прочитать|перечислите|найдите|
       продиктуйте|продиктовать|введите|ввести|введя|пришлите|прислать|отправьте|отправить|
       передайте|передать|напишите|написать|запишите|подготовьте|приготовьте|проверьте|сверьте|
       возьмите|используйте|используя|подтвердите|уточните|озвучьте|прикрепите|добавьте|
       впишите|вбейте|нужен|понадобится|потребуется|
       provide|give|enter|state|send|share|tell|mention|specify|confirm|check|verify|
       submit|input|type|write|use|quote|reference(?![[:space:]]+(?:(?:codes?|numbers?|ids?)\b|no\.?(?![[:alpha:]])))|
       prepare|need|include|attach|say|read(?:[[:space:]]+(?:out|back|aloud))?|
       айтыңыз|көрсетіңіз|енгізіңіз|жіберіңіз|жазыңыз|беріңіз|растаңыз|тексеріңіз|қажет|керек)
    [[:space:]]+
  /xiu
  PHONE_PURPOSE_KK_DIRECTIVE_END = /
    (?:айтыңыз|көрсетіңіз|енгізіңіз|жіберіңіз|жазыңыз|беріңіз|растаңыз|тексеріңіз)
    [[:space:]:;,—–"'»”’›)-]{0,6}#{PHONE_CONTEXT_OPEN_WRAPPER}\z
  /xiu
  PHONE_PURPOSE_TRAILING_BARE_NUMBER_SIGN =
    /(?:№|\#|(?<![[:alpha:]])no\.)[[:space:]:;,—–"'»”’›)-]{0,6}#{PHONE_CONTEXT_OPEN_WRAPPER}\z/iu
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
           стационарн(?:ый|ого|ому)|домашн(?:ий|его|ему)|рабоч(?:ий|его|ему)|контактн(?:ый|ого|ому)|личн(?:ый|ого|ому)|
           основн(?:ой|ого|ому)|прям(?:ой|ого|ому)|запасн(?:ой|ого|ому)|экстренн(?:ый|ого|ому)|резервн(?:ый|ого|ому)|
           дополнительн(?:ый|ого|ому))
           [[:space:]]+номер(?:а|у|ом)?#{PHONE_CONTEXT_MODIFIERS} |
        номер(?:а|у|ом)?[[:space:]]+(?:
          (?:телефона|сотового|мобильного|городского|стационарного|домашнего|рабочего|личного|основного|прямого|
             запасного|резервного|экстренного|дополнительного|ватсап[ае]?|вотсап[ае]?|whatsapp)
          #{PHONE_CONTEXT_MODIFIERS} |
          (?:для[[:space:]]+(?:(?:обратн(?:ой|ого)|экстренн(?:ой|ого))[[:space:]]+)?(?:связи|звонка|записи|перезвона) |
             (?:обратн(?:ой|ого)|экстренн(?:ой|ого))[[:space:]]+связи)
          #{PHONE_CONTEXT_MODIFIERS} |
          (?:мамы|матери|папы|отца|реб[её]нка|сына|дочери|жены|супруги|мужа|супруга|
             родственника|родителя|родителей|опекуна|представителя|абонента|клиента|пациента)
          #{PHONE_CONTEXT_MODIFIERS}
        ) |
        для[[:space:]]+(?:(?:обратн(?:ой|ого)|экстренн(?:ой|ого))[[:space:]]+)?(?:связи|звонка|записи|перезвона)
          #{PHONE_CONTEXT_MODIFIERS} |
        (?:phone|mobile|cell|landline|contact|telephone|callback|emergency|work|home|office|personal|backup|additional|
           direct|fixed|city|local|my|our|your)
          [[:space:]]+number#{PHONE_CONTEXT_MODIFIERS} |
        number[[:space:]]+for[[:space:]]+(?:(?:emergency[[:space:]]+)?contact|callback|calls?|reaching)
          #{PHONE_CONTEXT_MODIFIERS} |
        for[[:space:]]+(?:(?:emergency[[:space:]]+)?contact|callback|calls?|reaching)
          #{PHONE_CONTEXT_MODIFIERS} |
        тел#{PHONE_CONTEXT_MODIFIERS} |
        телефон(?:а|у|е|ом|ы|ым|ына|ыңыз|ға)?#{PHONE_CONTEXT_MODIFIERS} |
        (?:(?:шұғыл[[:space:]]+)?байланыс(?:[[:space:]]+үшін)?|ұялы|қалалық|стационарлық|үй|жұмыс|жеке|қосымша|
           негізгі|резервтік|тікелей|менің|біздің|сіздің)
          [[:space:]]+(?:нөмір(?:ім|і|іңіз|іне|ге)?|телефон(?:ым|ы|ына|ыңыз|ға)?)#{PHONE_CONTEXT_MODIFIERS} |
        байланыс(?:[[:space:]]+үшін)? |
        нөмір(?:ім|іңіз) |
        қалалық|ұялы|стационарлық |
        хабарлас(?:у|ыңыз) |
        (?:сотов(?:ый|ого)|мобильн(?:ый|ого)|городск(?:ой|ого)|стационарн(?:ый|ого)|домашн(?:ий|его)|
           рабоч(?:ий|его)|контактн(?:ый|ого)|запасн(?:ой|ого)|экстренн(?:ый|ого)|
           резервн(?:ый|ого)|дополнительн(?:ый|ого))
          (?:[[:space:]]+телефон(?:а|у|е)?)?
          (?:[[:space:]]+для[[:space:]]+(?:(?:обратн(?:ой|ого)|экстренн(?:ой|ого))[[:space:]]+)?(?:связи|звонка|записи|перезвона)
             #{PHONE_CONTEXT_MODIFIERS})? |
        контакт(?:а|ы|ов|ный|ного)?#{PHONE_CONTEXT_MODIFIERS} |
        (?:ватсап[ае]?|вотсап[ае]?|whatsapp)#{PHONE_CONTEXT_MODIFIERS} | wa |
        (?:(?:mobile|cell|contact|work|home|office|callback|emergency|personal|backup|additional|direct|fixed|city|local)[[:space:]]+)?
           (?:(?:tele)?phone|cellphone|landline|(?:land|fixed|direct|phone|contact)[[:space:]]+line)#{PHONE_CONTEXT_MODIFIERS} |
        (?:(?:emergency|work|home|personal|backup)[[:space:]]+)?contact#{PHONE_CONTEXT_MODIFIERS} |
        tel | mobile | cell | landline | cellphone | callback
      )
      #{PHONE_CONTEXT_CLOSE_WRAPPER}
      (?:
        [[:space:]]*(?:№|\#|(?<![[:alpha:]])no\.)[[:space:]:;,—–-]{0,6} |
        [[:space:]:;,—–-]{1,6}
      )
      #{PHONE_CONTEXT_OPEN_WRAPPER} |
      (?:тел|tel|моб|гор|раб|дом|конт)\.#{PHONE_CONTEXT_MODIFIERS}
      #{PHONE_CONTEXT_CLOSE_WRAPPER}
      (?:[[:space:]]*(?:№|\#|(?<![[:alpha:]])no\.))?
      [[:space:]:;,—–-]{0,6}
      #{PHONE_CONTEXT_OPEN_WRAPPER}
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
  SIP_URI_HOST_PATTERN = %r{
    (?<![A-Za-z0-9_%+-])
    (sips?:)
    (
      (?:\[PII_PHONE_[0-9A-F]{8}\]|[A-Za-z0-9_%+-][A-Za-z0-9._!~*'()&=$+,\-;?/%]*)
      @(?:
        (?:\d{1,3}\.){3}\d{1,3} |
        \[[0-9A-Fa-f:]+\] |
        [A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?)*
      )
      (?::\d{1,5})?
    )
    (?![A-Za-z0-9_%+-]|\.[A-Za-z0-9])
  }xi
  EXISTING_NAME_FIELD_TOKEN_PATTERN = /\[(?:PII_(?:NAME|PHONE|EMAIL)_[0-9A-F]{8}|IIN_TOKEN_[0-9A-F]{10}|(?:PII|IIN|NAME|PHONE|EMAIL)_[A-Z0-9_]+)\]/
  EXISTING_NAME_FIELD_TOKEN_SPLIT_PATTERN = /(#{EXISTING_NAME_FIELD_TOKEN_PATTERN})/
  EXISTING_NAME_FIELD_TOKEN_EXACT_PATTERN = /\A#{EXISTING_NAME_FIELD_TOKEN_PATTERN}\z/
  NAME_FIELD_TOKEN_ONLY_STRIP_PATTERN = %r{[\s,;:.()\-–—/]+}
  NAME_SEGMENT_EDGES_PATTERN = %r{\A([\s,;:.()\-–—/]*)(.*?)([\s,;:.()\-–—/]*)\z}m

  KAZAKH_SUFFIX_STRIP_PATTERN = /
    (?:дың|дің|тың|тің|ның|нің|нда|нде|нан|нен|дан|ден|тан|тен|мен|бен|пен|
       ға|ге|қа|ке|га|на|не|ны|ні|ды|ді|ты|ті|да|де|та|те)\z
  /xiu
  RUSSIAN_SUFFIX_STRIP_PATTERN = /
    (?:ого|его|ому|ему|ыми|ими|ами|ями|ою|ею|ой|ей|ом|ем|ём|ым|им|ах|ях|ую|юю|
       ий|ый|ая|яя|а|я|у|ю|е|ы|и|й|ь)\z
  /xiu
  DOCTOR_TITLE_PRE_CONTEXT_SUFFIX = /
    (?:\A|[^[:alpha:]])
    (?:врач[ауеоміңғ]*|доктор[а-яёәіңғүұқөһ]*|специалист[ауеом]*|профессор[а-яёәіңғүұқөһ]*|
       дәрігер[а-яёәіңғүұқөһ]*|маман(?:ға|ның|ы|ының|ына|ымен|мен|дар(?:ға|дың)?)?|
       doctor|dr\.?|prof\.?|physician|specialist|
       [а-яёәіңғүұқөһ-]+(?:лог|певт|иатр|ург|ортопед|окулист|стоматолог|акушер|узист|массажист)[а-яёәіңғүұқөһ]*|
       лор[ауеоміңғ]*)
    \s+\z
  /xiu
  DOCTOR_CLINICAL_PRE_CONTEXT_SUFFIX = /
    (?:\A|[^[:alpha:]])
    (?:
      (?:
        (?:на[[:space:]]+)?(?:при[её]м[ауе]?|осмотр[ауе]?|консультаци(?:я|и|ю|ей)|обследовани(?:е|я|ю)|узи|процедур[уы]) |
        (?:пере)?запи(?:с(?:ь|и|ать(?:ся)?|ывать(?:ся)?|ал(?:и|а|ся|ась)?|ан[аы]?)|ш(?:ите(?:сь)?|у(?:сь)?|ем(?:ся)?)) |
        попасть |
        (?:свободн(?:ые|ое|ых)[[:space:]]+)?(?:окн[ао]|окош(?:ек|ки|ко)|слот(?:ы|ов)?|врем(?:я|ени)|расписани(?:е|я|и)|график[ае]?) |
        отзыв(?:ы|ов)? |
        кабинет[ае]?
      )
      (?:[[:space:]]+на[[:space:]]+(?:при[её]м|осмотр|консультацию))?
      [[:space:]]+(?:к|у|от) |
      (?:appointment|booking|consultation|visit|schedule|slots?|book|booked|reschedule|cancel(?:led)?|see)
      [[:space:]]+(?:with|for) |
      қабылдау(?:ға|ына|ы)
    )
    [[:space:]]+\z |
    "(?:specialist|specialist_name|doctor|doctor_name|resource_name|physician|physician_name)"[[:space:]]*:[[:space:]]*"\z
  /xiu
  DOCTOR_POST_CONTEXT_PREFIX = /
    \A(?:\s+|\s*[—–-]\s*)
    (?:дәрігер[а-яёәіңғүұқөһ]*|маман(?:ға|ның|ы|ының|ына|ымен|мен|дар(?:ға|дың)?)?|
       врач[ауеоміңғ]*|доктор[а-яёәіңғүұқөһ]*|специалист[ауеом]*|профессор[а-яёәіңғүұқөһ]*|
       doctor|dr\.?|prof\.?|physician|specialist|
       [а-яёәіңғүұқөһ-]+(?:лог|певт|иатр|ург|ортопед|окулист|стоматолог|акушер|узист|массажист)[а-яёәіңғүұқөһ]*|
       лор[ауеоміңғ]*)
    (?:\z|[^[:alpha:]])
  /xiu

  NAME_HSPACE = '[ \t\u00A0\u2000-\u200A\u202F\u205F\u3000]'
  NAME_TOKEN_SEPARATOR = "(?:#{NAME_HSPACE}*,#{NAME_HSPACE}*|#{NAME_HSPACE}+)".freeze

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

  def with_scope(account_id:, scope_id:, conversation: nil, contact: nil, evidence: false, &)
    return yield if account_id.blank? || scope_id.blank?

    previous = Thread.current[THREAD_KEY]
    evidence ||= previous&.dig(:evidence) == true
    return reuse_existing_scope(previous, conversation, contact, &) if same_scope?(previous, account_id, scope_id) && previous[:evidence] == evidence

    activate_new_scope(previous, conversation, contact, account_id: account_id.to_i, scope_id: scope_id.to_s, evidence: evidence, &)
  end

  def reuse_existing_scope(scope, conversation, contact)
    seed_scope!(scope, conversation: conversation, contact: contact) if conversation || contact
    yield
  end

  def activate_new_scope(previous, conversation, contact, **scope_options)
    Thread.current[THREAD_KEY] = build_scope(conversation: conversation, contact: contact, **scope_options)
    yield
  ensure
    Thread.current[THREAD_KEY] = previous
  end

  def snapshot_scope
    scope = current_scope
    return nil if scope.blank?

    copy = {
      account_id: scope[:account_id],
      scope_id: scope[:scope_id],
      evidence: scope[:evidence],
      memory: scope[:memory].dup,
      whitelist: scope[:whitelist],
      seeded_names: scope[:seeded_names].dup,
      seeded_phones: scope[:seeded_phones].dup,
      seeded_emails: scope[:seeded_emails].dup,
      external_tokens: scope[:external_tokens].dup
    }
    SCOPE_SET_KEYS.each { |key| copy[key] = scope[key].dup }
    copy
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
    return if scope[:evidence]

    extract_canonical_phones(text).each do |phone|
      next if scope[:excluded_public_phones].include?(phone)

      scope[:clinic_phones] << phone
    end
  end

  def register_clinic_emails!(text)
    return unless active? && text.is_a?(String) && text.present?

    scope = current_scope
    return if scope[:evidence]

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
           elsif text.encoding == Encoding::UTF_8
             text.dup
           else
             text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
           end
    return utf8 if utf8.valid_encoding?

    utf8.b.gsub(/\xED[\xA0-\xBF][\x80-\xBF]/n, "\uFFFD".b).force_encoding(Encoding::UTF_8).scrub
  end

  def seed_contact!(contact)
    return unless active? && contact.present?

    scope = current_scope
    seed_contact_into_scope!(scope, contact)
    seed_contact_appointments!(scope, contact)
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

  def seed_conversation!(conversation)
    return unless active? && conversation.present?

    scope = current_scope
    seed_conversation_appointments!(scope, conversation)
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

    scope = current_scope
    map = scope[:memory].each_with_object({}) do |(compound_id, original_value), acc|
      kind, token_id = compound_id.split(':', 2)
      next if kind.blank? || token_id.blank? || original_value.blank?

      acc["[PII_#{kind}_#{token_id}]"] = original_value.to_s
    end
    append_multi_word_name_phrases_to_token_map!(scope, map)
    map
  end

  def session_public_phones
    return [] unless active?

    all_clinic_phones(current_scope).to_a.sort
  end

  def session_public_names
    return [] unless active?

    Array(current_scope.dig(:whitelist, :doctor_display_names))
  end

  def import_external_token_map!(token_map)
    return 0 unless active? && token_map.is_a?(Hash) && token_map.present?

    scope = current_scope
    s_key = scope_key(scope)
    imported = token_map.count { |raw_token, raw_value| import_single_external_token!(scope, s_key, raw_token, raw_value) }
    finalize_seeded_lists!(scope) if imported.positive?
    imported
  end

  def token_only_name_value?(raw_value)
    safe = safe_utf8_text(raw_value.to_s)
    return false unless safe.match?(EXISTING_NAME_FIELD_TOKEN_PATTERN)

    remainder = safe.gsub(EXISTING_NAME_FIELD_TOKEN_PATTERN, '').gsub(NAME_FIELD_TOKEN_ONLY_STRIP_PATTERN, '')
    remainder.empty?
  end

  def tokenize_name(raw_value)
    return raw_value unless active?

    safe = safe_utf8_text(raw_value.to_s)
    return raw_value if safe.strip.blank? || token_only_name_value?(safe)
    return tokenize_mixed_name_value(safe) if safe.match?(EXISTING_NAME_FIELD_TOKEN_PATTERN)

    tokenize_plain_name_segment(safe.squish, raw_fallback: raw_value)
  end

  def tokenize_mixed_name_value(safe)
    safe.split(EXISTING_NAME_FIELD_TOKEN_SPLIT_PATTERN).map do |part|
      next part if part.empty? || part.match?(EXISTING_NAME_FIELD_TOKEN_EXACT_PATTERN)

      tokenize_mixed_name_fragment(part)
    end.join
  end

  def tokenize_mixed_name_fragment(part)
    match = NAME_SEGMENT_EDGES_PATTERN.match(part)
    return part if match.nil? || match[2].strip.empty?

    core = match[2].squish
    "#{match[1]}#{tokenize_plain_name_segment(core, raw_fallback: core)}#{match[3]}"
  end

  def tokenize_plain_name_segment(cleaned, raw_fallback:)
    return raw_fallback if skip_name_tokenization?(cleaned)

    scope = current_scope
    words = cleaned.scan(/[[:alpha:]-]+/)
    seed_tokenized_patient_name!(scope, cleaned, words)
    return register_name_words_in_scope(scope, words, cleaned) if multi_word_alpha_name?(cleaned, words)

    register_token('NAME', normalize_name_key(cleaned), cleaned)
  end

  def skip_name_tokenization?(cleaned)
    cleaned.blank? || IGNORED_CONTACT_NAMES.include?(cleaned.downcase) || token_only_name_value?(cleaned)
  end

  def multi_word_alpha_name?(cleaned, words)
    words.size >= 2 && cleaned.match?(/\A[[:alpha:]-]+(?:\s+[[:alpha:]-]+)+\z/)
  end

  def tokenize_phone(raw_value, allow_bare_local: false)
    cleaned = safe_utf8_text(raw_value.to_s).strip
    return raw_value if !active? || cleaned.blank? || cleaned.include?('[PII_')

    canonical = canonical_phone(cleaned, allow_bare_local: allow_bare_local)
    return raw_value if canonical.blank? || clinic_phone?(current_scope, canonical)

    register_token('PHONE', canonical, canonical)
  end

  def tokenize_email(raw_value, ignore_clinic_emails: false)
    cleaned = safe_utf8_text(raw_value.to_s).strip
    return raw_value if !active? || cleaned.blank? || cleaned.include?('[PII_')

    canonical = canonical_email(cleaned)
    return raw_value if canonical.blank? || (!ignore_clinic_emails && clinic_email?(current_scope, canonical))

    register_token('EMAIL', canonical, canonical)
  end

  def mask_text(text, ignore_clinic_emails: false)
    return text unless active? && text.is_a?(String)

    safe = safe_utf8_text(text)
    return safe if safe.empty? || data_uri_base64?(safe)

    scope = current_scope
    out = mask_phones(scope[:evidence] ? redact_birth_dates(safe) : safe, scope)
    out = mask_emails(out, scope, ignore_clinic_emails: ignore_clinic_emails)
    masked = mask_seeded_names(out, scope)
    Llm::PiiShadowAuditor.record_mask_pass!(safe, masked, account_id: scope[:account_id]) if defined?(Llm::PiiShadowAuditor)
    masked
  end

  def redact_birth_dates(text)
    return text if Thread.current[SKIP_BIRTH_DATES_KEY]

    text.gsub(BIRTH_VALUE) do |value|
      match = Regexp.last_match
      historical_date = match[:date] && (1920..2015).cover?(match[:date][BIRTH_YEAR].to_i)
      explicit_birth = match[:birth_suffix] || match.pre_match.last(80).match?(BIRTH_PREFIX)
      historical_date || explicit_birth ? REDACTED_BIRTH_DATE : value
    end
  end

  def without_birth_date_redaction
    previous = Thread.current[SKIP_BIRTH_DATES_KEY]
    Thread.current[SKIP_BIRTH_DATES_KEY] = true
    yield
  ensure
    Thread.current[SKIP_BIRTH_DATES_KEY] = previous
  end

  def redact_text_stateless(text, account_id: nil, ignore_clinic_emails: false, evidence: false)
    return text unless text.is_a?(String)

    safe = safe_utf8_text(text)
    return safe if safe.empty? || data_uri_base64?(safe)

    whitelist = account_id.present? ? clinic_whitelist_for(account_id.to_i, evidence: evidence) : empty_whitelist
    out = replace_phones(safe, whitelist[:clinic_phones]) { REDACTED_PHONE_PLACEHOLDER }
    clinic_emails = ignore_clinic_emails ? Set.new : whitelist[:clinic_emails]
    replace_emails(out, clinic_emails) { REDACTED_EMAIL_PLACEHOLDER }
  end

  def unmask_text(text)
    return text unless active? && text.is_a?(String)

    safe = safe_utf8_text(text)
    return safe unless safe.include?('[PII_')

    scope = current_scope
    s_key = scope_key(scope)
    safe.gsub(TOKEN_PATTERN) do |full|
      match = Regexp.last_match
      value = resolve_token(scope, s_key, match[1], match[2])
      value && (!block_given? || yield(value, match)) ? value : full
    end
  end

  def unmask_customer_text(text, &)
    return text unless text.is_a?(String)

    safe = safe_utf8_text(text)
    unmasked = active? && safe.include?('[PII_') ? unmask_text(safe, &) : safe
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

  PURE_PHONE_VALUE_PATTERN = %r{\A[\s+\d().\u00A0\u202F\u2010-\u2015-]+[,;/]?\z}

  def phone_like_value?(value, allow_bare_local: false)
    return false unless value.is_a?(String) || value.is_a?(Integer)

    raw = value.to_s
    return false if raw.match?(/\[(?:PII|IIN)_/)

    stripped = safe_utf8_text(raw).strip
    return false if stripped.empty?

    allow_bare = allow_bare_local && (value.is_a?(Integer) || stripped.match?(PURE_PHONE_VALUE_PATTERN))
    canonical_phone(stripped, allow_bare_local: allow_bare).present?
  end

  def email_like_value?(value)
    value.is_a?(String) && canonical_email(value).present?
  end

  def clinic_phone_value?(value, account_id: nil, allow_bare_local: false)
    canonical = canonical_phone(value.to_s, allow_bare_local: allow_bare_local)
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

    whitelist = whitelist_for_lookup(account_id)
    matched = words.one? ? clinic_doctor_words_match?(value, whitelist) : matches_clinic_doctor?(words, whitelist)
    return false unless matched

    !(active? && words.all? { |w| patient_name_word?(w, current_scope) })
  end

  def confirmed_clinic_doctor_name?(value, account_id: nil)
    return compute_confirmed_clinic_doctor_name?(value, account_id: account_id) unless active? && value.is_a?(String)

    cached_confirmed_clinic_doctor_name?(value, account_id)
  end

  def cached_confirmed_clinic_doctor_name?(value, account_id)
    scope = current_scope
    cache = (scope[:confirmed_doctor_cache] ||= {})
    key = account_id.nil? || account_id == scope[:account_id] ? value : [account_id, value]
    return cache[key] if cache.key?(key)

    result = compute_confirmed_clinic_doctor_name?(value, account_id: account_id)
    cache[key] = result if cache.size < 512
    result
  end

  def compute_confirmed_clinic_doctor_name?(value, account_id: nil)
    cleaned = safe_utf8_text(value.to_s).squish
    return false if cleaned.blank? || cleaned.match?(/[\d@]|\[(?:PII|IIN)_/)

    whitelist = whitelist_for_lookup(account_id)
    return true if whitelist[:doctor_display_keys]&.include?(normalize_name_key(cleaned))

    match_doctor_whitelist_words?(cleaned, whitelist)
  end

  def match_doctor_whitelist_words?(cleaned, whitelist)
    words = cleaned.scan(/[[:alpha:]-]{2,}/)
    return false if words.empty?

    words.one? ? clinic_doctor_words_match?(cleaned, whitelist) : exact_clinic_doctor_match?(words, whitelist)
  end

  def whitelist_for_lookup(account_id)
    return current_scope[:whitelist] if active?
    return clinic_whitelist_for(account_id.to_i) if account_id.present?

    empty_whitelist
  end

  def verified_clinic_labels
    current_scope&.dig(:whitelist, :clinic_labels) || {}
  end

  LINKED_APPOINTMENTS_DISTINCT_LIMIT = 500
  APPOINTMENT_SEED_COLUMNS = %i[
    contact_id patient_contact_id client_name client_first_name client_last_name client_middle_name client_phone
  ].freeze
  SCOPE_SET_KEYS = %i[
    clinic_phones excluded_public_phones clinic_emails excluded_public_emails
    patient_name_words seeded_conversation_ids seeded_appointment_contact_ids
  ].freeze

  def restore_scope_from_snapshot(snapshot)
    restored = {
      account_id: snapshot[:account_id],
      scope_id: snapshot[:scope_id],
      evidence: snapshot[:evidence] || false,
      memory: snapshot[:memory].dup,
      whitelist: snapshot[:whitelist] || empty_whitelist,
      seeded_names: Array(snapshot[:seeded_names]).dup,
      seeded_phones: Array(snapshot[:seeded_phones]).dup,
      seeded_emails: Array(snapshot[:seeded_emails]).dup,
      external_tokens: (snapshot[:external_tokens] || {}).dup
    }
    SCOPE_SET_KEYS.each { |key| restored[key] = Set.new(snapshot[key]) }
    restored
  end

  def build_scope(account_id:, scope_id:, conversation:, contact:, evidence:)
    scope = {
      account_id: account_id, scope_id: scope_id, memory: {}, evidence: evidence,
      whitelist: clinic_whitelist_for(account_id, evidence: evidence),
      seeded_names: [], seeded_phones: [], seeded_emails: [], external_tokens: {}
    }
    SCOPE_SET_KEYS.each { |key| scope[key] = Set.new }
    seed_scope!(scope, conversation: conversation, contact: contact)
    hydrate_scope_names_from_redis!(scope)
    finalize_seeded_lists!(scope)
    scope
  end

  def seed_scope!(scope, conversation: nil, contact: nil)
    primary_contacts = [contact, conversation&.try(:contact)].compact.uniq { |item| item.try(:id) || item.object_id }
    seed_contacts_list!(scope, primary_contacts)
    primary_contacts.each { |item| seed_contact_appointments!(scope, item) }
    seed_conversation_appointments!(scope, conversation) if conversation.present?
    finalize_seeded_lists!(scope)
  rescue StandardError
    scope
  end

  def seed_contacts_list!(scope, raw_contacts)
    raw_contacts.compact.uniq { |item| item.try(:id) || item.object_id }.each { |item| seed_contact_into_scope!(scope, item) }
  end

  def finalize_seeded_lists!(scope)
    scope[:seeded_names] = scope[:seeded_names].uniq.sort_by { |n| [-n.scan(/[[:alpha:]-]+/).size, -n.length] }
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
    record_patient_name_words!(scope, parts.values)
    contact_name_variants(parts).each { |phrase| seed_name_candidate!(scope, phrase, allow_single: true, from_patient: true) }
    parts.each_value do |part|
      seed_name_candidate!(scope, part, allow_single: true, from_patient: true)
      part.scan(/[[:alpha:]-]+/).each { |word| seed_name_candidate!(scope, word, allow_single: true, from_patient: true) }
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
    return if conversation.blank? || record_account_mismatch?(scope, conversation)

    conv_id = conversation.try(:id)
    return if conv_id.present? && !scope[:seeded_conversation_ids].add?(conv_id)

    seed_conversation_appointment_records!(scope, conversation)
  end

  def seed_conversation_appointment_records!(scope, conversation)
    if conversation_record?(conversation)
      acct_id = scope[:account_id].presence || conversation.account_id
      seed_appointment_rows!(scope, acct_id, query_linked_appointment_rows(acct_id, conversation_id: conversation.id))
    elsif conversation.respond_to?(:scheduling_appointments)
      seed_loaded_appointments!(scope, fetch_stub_appointments(conversation.scheduling_appointments))
    end
  end

  def seed_contact_appointments!(scope, contact)
    return if contact.blank? || record_account_mismatch?(scope, contact) || !contact_record?(contact)

    contact_id = contact.try(:id)
    return if contact_id.blank? || scope[:seeded_appointment_contact_ids].include?(contact_id)

    scope[:seeded_appointment_contact_ids] << contact_id
    acct_id = scope[:account_id].presence || contact.account_id
    seed_appointment_rows!(scope, acct_id, query_contact_appointment_rows(acct_id, contact_id))
  end

  def record_account_mismatch?(scope, record)
    rec_account_id = record.try(:account_id)
    rec_account_id.present? && scope[:account_id].present? && rec_account_id.to_i != scope[:account_id].to_i
  end

  def conversation_record?(conversation)
    defined?(Scheduling::Appointment) && defined?(Conversation) && conversation.is_a?(Conversation)
  end

  def contact_record?(contact)
    defined?(Scheduling::Appointment) && defined?(Contact) && contact.is_a?(Contact)
  end

  def fetch_stub_appointments(relation)
    relation.respond_to?(:limit) ? relation.limit(LINKED_APPOINTMENTS_DISTINCT_LIMIT).to_a : Array(relation)
  end

  def query_linked_appointment_rows(account_id, **filter)
    return [] if account_id.blank? || filter.values.any?(&:blank?)

    Scheduling::Appointment
      .where(filter.merge(account_id: account_id.to_i))
      .distinct
      .limit(LINKED_APPOINTMENTS_DISTINCT_LIMIT)
      .pluck(*APPOINTMENT_SEED_COLUMNS)
  end

  def query_contact_appointment_rows(account_id, contact_id)
    return [] if account_id.blank? || contact_id.blank?

    base = Scheduling::Appointment.where(account_id: account_id.to_i)
    cid = contact_id.to_i
    base.where(contact_id: cid)
        .or(base.where(patient_contact_id: cid))
        .distinct
        .limit(LINKED_APPOINTMENTS_DISTINCT_LIMIT)
        .pluck(*APPOINTMENT_SEED_COLUMNS)
  end

  def seed_appointment_rows!(scope, account_id, rows)
    return if rows.empty?

    contact_ids = rows.flat_map { |row| [row[0], row[1]] }.compact.uniq
    seed_contacts_by_ids!(scope, account_id, contact_ids)
    rows.each do |row|
      seed_appointment_fields!(
        scope,
        client_name: row[2], client_first_name: row[3], client_last_name: row[4],
        client_middle_name: row[5], client_phone: row[6]
      )
    end
  end

  def seed_contacts_by_ids!(scope, account_id, contact_ids)
    return if account_id.blank? || contact_ids.empty? || !defined?(Contact)

    seed_contacts_list!(scope, Contact.where(account_id: account_id.to_i, id: contact_ids).to_a)
  end

  def seed_loaded_appointments!(scope, appointments)
    extra_contacts = []
    appointments.each do |apt|
      extra_contacts << apt.try(:contact) << apt.try(:patient_contact)
      seed_appointment_fields!(
        scope,
        client_name: apt.try(:client_name), client_first_name: apt.try(:client_first_name),
        client_last_name: apt.try(:client_last_name), client_middle_name: apt.try(:client_middle_name),
        client_phone: apt.try(:client_phone)
      )
    end
    seed_contacts_list!(scope, extra_contacts)
  end

  def seed_tokenized_patient_name!(scope, cleaned, words)
    record_patient_name_words!(scope, [cleaned])
    seed_name_candidate!(scope, cleaned, allow_single: true, from_patient: true)
    seed_name_candidate!(scope, "#{words[1]} #{words[0]}", allow_single: true, from_patient: true) if words.size == 2
    words.each { |word| seed_name_candidate!(scope, word, allow_single: true, from_patient: true) }
    finalize_seeded_lists!(scope)
  end

  def seed_appointment_fields!(scope, fields)
    exclude_public_phone_in_scope!(scope, fields[:client_phone])
    seed_phone_candidate!(scope, fields[:client_phone])
    full_name = [fields[:client_last_name], fields[:client_first_name], fields[:client_middle_name]].compact_blank.join(' ')
    short_full = [fields[:client_first_name], fields[:client_last_name]].compact_blank.join(' ')
    name_candidates = [
      fields[:client_name], full_name, short_full,
      fields[:client_first_name], fields[:client_middle_name], fields[:client_last_name]
    ]
    record_patient_name_words!(scope, name_candidates)
    name_candidates.each do |candidate|
      seed_name_candidate!(scope, candidate, allow_single: true, from_patient: true)
      candidate.to_s.scan(/[[:alpha:]-]+/).each { |word| seed_name_candidate!(scope, word, allow_single: true, from_patient: true) }
    end
  end

  def record_patient_name_words!(scope, raw_values)
    Array(raw_values).each do |raw|
      cleaned = raw.to_s.squish
      next if invalid_seeded_name_string?(cleaned)

      cleaned.scan(/[[:alpha:]-]+/).each do |word|
        norm = normalize_word(word)
        next if norm.length < 2 || MEDICAL_AND_SIDE_EXCLUSIONS.include?(norm) || stopword_or_service_word?(word, scope[:whitelist])

        add_word_lookup_keys!(scope[:patient_name_words], norm)
      end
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

  def seed_name_candidate!(scope, raw_name, allow_single: false, from_patient: false)
    cleaned = raw_name.to_s.squish
    return if invalid_seeded_name_string?(cleaned)

    words = cleaned.scan(/[[:alpha:]-]+/)
    return unless seedable_name_words?(words, scope[:whitelist], allow_single: allow_single, allow_doctor_overlap: from_patient)

    register_name_words_in_scope(scope, words, cleaned)
    scope[:seeded_names] << cleaned
    scope[:seeded_names] << "#{words[1]} #{words[0]}" if words.size == 2
  end

  def register_name_words_in_scope(scope, words, fallback_cleaned = nil, separators: nil)
    tokens = words.filter_map do |word|
      cleaned_word = word.to_s.squish
      next if cleaned_word.blank?

      register_in_scope(scope, 'NAME', normalize_name_key(cleaned_word), cleaned_word)
    end
    return join_name_tokens(tokens, separators) if tokens.any?

    cleaned = fallback_cleaned.to_s.squish
    register_in_scope(scope, 'NAME', normalize_name_key(cleaned), cleaned)
  end

  def join_name_tokens(tokens, separators)
    return tokens.join(' ') unless separators.is_a?(Array) && separators.any? && tokens.size == separators.size + 1

    out = +tokens.first.dup
    separators.each_with_index do |sep, idx|
      out << sep << tokens[idx + 1]
    end
    out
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

    add_hydrated_name_candidate!(scope, decrypted, from_patient: true)
  end

  def add_hydrated_name_candidate!(scope, raw_name, from_patient: false)
    cleaned = raw_name.to_s.squish
    return false if invalid_seeded_name_string?(cleaned)

    record_patient_name_words!(scope, [cleaned]) if from_patient
    words = cleaned.scan(/[[:alpha:]-]+/)
    allow_overlap = from_patient || (words.one? && patient_name_word?(words.first, scope))
    return false unless seedable_name_words?(words, scope[:whitelist], allow_single: true, allow_doctor_overlap: allow_overlap)

    scope[:seeded_names] << cleaned
    scope[:seeded_names] << "#{words[1]} #{words[0]}" if words.size == 2
    true
  end

  def append_multi_word_name_phrases_to_token_map!(scope, map)
    name_to_token = build_memory_name_token_lookup(scope)
    return if name_to_token.empty?

    scope[:seeded_names].each do |seeded|
      token_key = phrase_token_key(seeded, name_to_token)
      map[token_key] ||= seeded if token_key
    end
  end

  def phrase_token_key(seeded, name_to_token)
    words = seeded.scan(/[[:alpha:]-]+/)
    return nil if words.size < 2

    tokens = words.map { |word| name_to_token[normalize_name_key(word)] }
    tokens.any?(&:nil?) ? nil : tokens.join(' ')
  end

  def build_memory_name_token_lookup(scope)
    scope[:memory].each_with_object({}) do |(compound_id, original_value), acc|
      kind, token_id = compound_id.split(':', 2)
      next unless kind == 'NAME' && token_id.present? && original_value.present?

      acc[normalize_name_key(original_value)] ||= "[PII_NAME_#{token_id}]"
    end
  end

  def import_single_external_token!(scope, s_key, raw_token, raw_value)
    value = safe_utf8_text(raw_value.to_s).strip
    return false if value.blank? || value.include?('[PII_') || value.include?('[IIN_')

    token_str = raw_token.to_s
    match = token_str.match(/\A\[PII_(NAME|PHONE|EMAIL)_([0-9A-F]{8})\]\z/)
    if match
      store_imported_external_token!(scope, s_key, match[1], match[2], value)
      return true
    end
    return false unless token_str.match?(/\A\[PII_NAME_[0-9A-F]{8}\](?: \[PII_NAME_[0-9A-F]{8}\])+\z/)

    add_hydrated_name_candidate!(scope, value, from_patient: true)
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
    add_hydrated_name_candidate!(scope, value, from_patient: true)
  end

  def invalid_seeded_name_string?(cleaned)
    cleaned.length < 2 || IGNORED_CONTACT_NAMES.include?(cleaned.downcase) ||
      cleaned.match?(/\d/) || cleaned.include?('[PII_') || cleaned.include?('[IIN_')
  end

  def seedable_name_words?(words, whitelist, allow_single:, allow_doctor_overlap: false)
    return false if words.size < (allow_single ? 1 : 2)
    return seedable_single_word?(words.first, whitelist, allow_doctor_overlap: allow_doctor_overlap) if words.one?

    !words.all? { |w| stopword_or_service_word?(w, whitelist) } &&
      (allow_doctor_overlap || !matches_clinic_doctor?(words, whitelist))
  end

  def seedable_single_word?(word, whitelist, allow_doctor_overlap: false)
    norm = normalize_word(word)
    return false unless word.length >= 2 && MEDICAL_AND_SIDE_EXCLUSIONS.exclude?(norm)
    return false if stopword_or_service_word?(word, whitelist)

    allow_doctor_overlap || !whitelisted_word?(word, whitelist)
  end

  def data_uri_base64?(text)
    defined?(Scheduling::IinValidator::DATA_URI_BASE64_PREFIX) &&
      text.include?(';base64,') &&
      text.match?(Scheduling::IinValidator::DATA_URI_BASE64_PREFIX)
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
    return text if text.count('0-9') < 10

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
    clause = normalize_phone_context_clause(raw_clause)
    return true if phone_purpose_context_prefix?(clause)
    return false if raw_clause.match?(NON_PHONE_CONTEXT_PREFIX) || clause.match?(NON_PHONE_CONTEXT_PREFIX)

    clause.match?(PHONE_CONTEXT_PREFIX)
  end

  def non_phone_context_prefix?(prefix)
    raw_clause = phone_context_raw_clause(prefix)
    clause = normalize_phone_context_clause(raw_clause)
    return false if phone_purpose_context_prefix?(clause)

    raw_clause.match?(NON_PHONE_CONTEXT_PREFIX) || clause.match?(NON_PHONE_CONTEXT_PREFIX)
  end

  def phone_purpose_context_prefix?(clause)
    return false unless clause.match?(PHONE_PURPOSE_CONTEXT_PREFIX)
    return false if clause.match?(PHONE_PURPOSE_TRAILING_BARE_NUMBER_SIGN)
    return false if phone_purpose_disqualified_sibling?(clause)

    !phone_purpose_disqualified_directive?(clause)
  end

  def phone_purpose_disqualified_sibling?(clause)
    sibling_boundary_tails(clause).any? do |tail|
      next false if tail.count(')') > tail.count('(')
      next false unless tail.match?(PHONE_PURPOSE_SIBLING_FIELD_START)

      core = tail.sub(PHONE_PURPOSE_SIBLING_LEADING_PREFIX, '')
      m = core.match(NON_PHONE_CONTEXT_PREFIX)
      m&.begin(0)&.zero? || false
    end
  end

  def sibling_boundary_tails(clause)
    tails = []
    [PHONE_PURPOSE_GENERIC_CONTACT_SIBLING, PHONE_PURPOSE_CLAUSE_SIBLING_BOUNDARY].each do |pattern|
      clause.scan(pattern) { tails << clause[Regexp.last_match.end(0)..].to_s.lstrip }
    end
    tails
  end

  def phone_purpose_disqualified_directive?(clause)
    return true if directive_shift_matches_non_phone?(clause)

    kk_directive_shift_matches_non_phone?(clause)
  end

  def directive_shift_matches_non_phone?(clause)
    [PHONE_PURPOSE_DIRECTIVE_SHIFT, PHONE_PURPOSE_SEQUENCER_SHIFT].any? do |pattern|
      matched = false
      clause.scan(pattern) do
        tail = clause[Regexp.last_match.end(0)..].to_s.lstrip
        matched = true if tail.match?(NON_PHONE_CONTEXT_PREFIX) && !tail.match?(PHONE_REINTRO_KEYWORD)
      end
      matched
    end
  end

  def kk_directive_shift_matches_non_phone?(clause)
    return false unless clause.match?(PHONE_PURPOSE_KK_DIRECTIVE_END)

    sibling_boundary_tails(clause).any? do |tail|
      tail.match?(PHONE_CONTEXT_NON_PHONE_KEYWORD) && tail.match?(PHONE_PURPOSE_KK_DIRECTIVE_END)
    end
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
      if paren.match?(PHONE_CONTEXT_PURPOSE_PAREN_PATTERN)
        " #{paren[1...-1]} "
      elsif !paren.match?(PHONE_CONTEXT_TRAILING_PURPOSE_PAREN_PATTERN) &&
            paren.match?(PHONE_CONTEXT_NON_PHONE_KEYWORD)
        paren
      else
        ' '
      end
    end
  end

  def trim_phone_context_sentences(clause)
    return clause unless clause.include?('.')

    last_split = nil
    clause.scan('.') do
      idx = Regexp.last_match.begin(0)
      last_split = idx if phone_context_sentence_dot?(clause, idx)
    end
    last_split ? clause[(last_split + 1)..] : clause
  end

  def phone_context_sentence_dot?(clause, idx)
    return false if idx.positive? && clause[idx - 1].match?(/\d/) && clause[idx + 1]&.match?(/\d/)

    !clause[0...idx].match?(PHONE_CONTEXT_ABBREV_END_PATTERN)
  end

  def mask_emails(text, scope, ignore_clinic_emails: false)
    return text unless text.include?('@')

    clinic_emails = ignore_clinic_emails ? Set.new : all_clinic_emails(scope)
    replace_emails(text, clinic_emails) { |canonical| register_in_scope(scope, 'EMAIL', canonical, canonical) }
  end

  def replace_emails(text, clinic_emails, &)
    return text unless text.include?('@')

    replaced = text.gsub(EMAIL_PATTERN) do |match|
      canonical = canonical_email(match)
      next match if canonical.blank? || clinic_emails.include?(canonical)

      yield(canonical)
    end
    replace_sip_uri_hosts(replaced, clinic_emails, &)
  end

  def replace_sip_uri_hosts(text, clinic_emails)
    return text unless text.include?('@') && text.match?(/sips?:/i)

    text.gsub(SIP_URI_HOST_PATTERN) do |full|
      scheme = Regexp.last_match(1)
      target = Regexp.last_match(2).to_s.strip.downcase
      next full if target.blank? || clinic_emails.include?(target)

      "#{scheme}#{yield(target)}"
    end
  end

  def mask_seeded_names(text, scope)
    seeded_names = scope[:seeded_names]
    return text if seeded_names.empty?

    union = seeded_names_union_pattern(scope)
    return text unless text.match?(union)

    patterns = scope[:seeded_name_patterns]
    out = text.dup
    seeded_names.each do |seeded|
      pattern = patterns[seeded]
      next unless out.match?(pattern)

      out = out.gsub(pattern) do |matched|
        m = Regexp.last_match
        if excluded_name_match?(matched, m, scope)
          matched
        else
          register_name_words_in_scope(scope, seeded.scan(/[[:alpha:]-]+/), seeded, separators: m.captures)
        end
      end
    end
    out
  end

  def seeded_names_union_pattern(scope)
    seeded_names = scope[:seeded_names]
    return scope[:seeded_names_union] if scope[:seeded_names_union_size] == seeded_names.size && scope[:seeded_names_union]

    patterns = (scope[:seeded_name_patterns] ||= {})
    compiled = seeded_names.map { |seeded| patterns[seeded] ||= seeded_name_pattern(seeded) }
    scope[:seeded_names_union_size] = seeded_names.size
    scope[:seeded_names_union] = compiled.one? ? compiled.first : Regexp.union(compiled)
  end

  def excluded_name_match?(matched, match_data, scope)
    norm = normalize_word(matched)
    return true if MEDICAL_AND_SIDE_EXCLUSIONS.include?(norm) || STATIC_STOPWORDS.include?(norm)
    return true if doctor_title_pre_context?(match_data.pre_match.last(32))
    return true if part_of_clinic_doctor_mention?(match_data.pre_match, matched, match_data.post_match, scope)

    excluded_clinic_doctor_word?(matched, match_data, scope)
  end

  def excluded_clinic_doctor_word?(matched, match_data, scope)
    return false unless clinic_doctor_words_match?(matched, scope[:whitelist])

    !patient_name_words_overlap?(matched, scope) ||
      doctor_clinical_pre_context?(match_data.pre_match.last(64)) ||
      doctor_post_context?(match_data.post_match[0, 48])
  end

  def seeded_name_pattern(seeded)
    words = seeded.scan(/[[:alpha:]-]+/)
    if words.empty?
      /(?<![[:alpha:]])#{Regexp.escape(seeded)}(?![[:alpha:]])/iu
    else
      flex_parts = words.map { |w| "(?:#{seeded_word_pattern(w)})" }
      /(?<![[:alpha:]\[])#{flex_parts.join("(#{NAME_TOKEN_SEPARATOR})")}(?![[:alpha:]\]])/iu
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

  def part_of_clinic_doctor_mention?(pre_match, matched, post_match, scope)
    doctor_sets = scope.dig(:whitelist, :doctor_sets)
    return false if doctor_sets.blank?

    matched_norm = normalized_mention_words(matched.to_s.scan(/[[:alpha:]-]{2,}/))
    window_norm = normalized_mention_words(doctor_mention_window_words(pre_match, matched, post_match))
    return false if matched_norm.empty? || window_norm.size < 2

    Array(doctor_sets).any? { |doc_entry| doctor_mention_entry_match?(doc_entry, matched_norm, window_norm, scope) }
  end

  def doctor_mention_entry_match?(doc_entry, matched_norm, window_norm, scope)
    groups = doc_entry[:term_groups]
    return false unless groups.size >= 2 && matched_norm.all? { |w| word_in_doctor_groups?(w, groups) }
    return false unless doctor_groups_hit_count(groups, window_norm) >= 2

    window_norm.any? { |w| word_in_doctor_groups?(w, groups) && !patient_name_word?(w, scope) }
  end

  def normalized_mention_words(words)
    words.map { |w| normalize_word(w) }.uniq
  end

  def word_in_doctor_groups?(word, groups)
    groups.any? { |group| word_in_set?(word, group) }
  end

  def doctor_groups_hit_count(groups, words)
    groups.count { |group| words.any? { |w| word_in_set?(w, group) } }
  end

  def doctor_mention_window_words(pre_match, matched, post_match)
    before_words = pre_match.to_s.split(/[\r\n,.!?;:()\[\]{}]+/).last.to_s.scan(/[[:alpha:]-]{2,}/).last(2)
    matched_words = matched.to_s.scan(/[[:alpha:]-]{2,}/)
    after_words = post_match.to_s.split(/[\r\n,.!?;:()\[\]{}]+/).first.to_s.scan(/[[:alpha:]-]{2,}/).first(2)
    before_words + matched_words + after_words
  end

  def doctor_title_pre_context?(prefix)
    prefix.to_s.match?(DOCTOR_TITLE_PRE_CONTEXT_SUFFIX)
  end

  def doctor_clinical_pre_context?(prefix)
    prefix.to_s.match?(DOCTOR_CLINICAL_PRE_CONTEXT_SUFFIX)
  end

  def doctor_post_context?(suffix)
    suffix.to_s.match?(DOCTOR_POST_CONTEXT_PREFIX)
  end

  def clinic_doctor_words_match?(text_or_word, whitelist)
    return false unless whitelist.is_a?(Hash) && whitelist[:doctor_words].present?

    words = text_or_word.to_s.scan(/[[:alpha:]]{2,}/)
    words.present? && words.all? { |w| word_in_set?(normalize_word(w), whitelist[:doctor_words]) }
  end

  def patient_name_words_overlap?(text_or_word, scope)
    words = text_or_word.to_s.scan(/[[:alpha:]]{2,}/)
    words.any? { |w| patient_name_word?(w, scope) }
  end

  def patient_name_word?(word, scope)
    word_in_set?(normalize_word(word), scope[:patient_name_words])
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

    norm_words = words.map { |w| normalize_word(w) }.uniq
    return false if norm_words.size < 2

    Array(whitelist[:doctor_sets]).any? { |doc_entry| doctor_entry_matches_words?(doc_entry, norm_words) }
  end

  def exact_clinic_doctor_match?(words, whitelist)
    return false unless whitelist.is_a?(Hash)

    norm_words = words.map { |w| normalize_word(w) }.uniq
    return false if norm_words.size < 2

    Array(whitelist[:doctor_sets]).any? { |doc_entry| doctor_entry_exact_words?(doc_entry, norm_words) }
  end

  def doctor_entry_matches_words?(doc_entry, norm_words)
    groups = doc_entry[:term_groups]
    groups.size >= 2 && groups.count { |group| norm_words.any? { |w| word_in_set?(w, group) } } >= 2
  end

  def doctor_entry_exact_words?(doc_entry, norm_words)
    groups = doc_entry[:term_groups]
    doctor_entry_matches_words?(doc_entry, norm_words) &&
      norm_words.all? { |w| groups.any? { |group| word_in_set?(w, group) } }
  end

  def whitelisted_word?(word, whitelist)
    return false if whitelist.blank?

    norm = normalize_word(word)
    all_words = whitelist.is_a?(Hash) ? whitelist[:all_words] : whitelist
    word_in_set?(norm, all_words)
  end

  def word_in_set?(norm, set)
    return false if set.blank?

    word_lookup_candidates(norm).any? { |candidate| set.include?(candidate) }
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
      doctor_words: Set.new.freeze,
      doctor_display_names: [].freeze,
      doctor_display_keys: Set.new.freeze,
      all_words: Set.new.freeze,
      clinic_phones: Set.new.freeze,
      clinic_emails: Set.new.freeze
    }.freeze
  end

  def clinic_whitelist_for(account_id, evidence: false)
    cache_key = evidence ? [account_id, :evidence] : account_id
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    cached_data = fetch_cached_whitelist(cache_key, now)
    return cached_data if cached_data

    loader_mutex = whitelist_loader_mutex_for(cache_key)
    loader_mutex.synchronize do
      fresh_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      cached_after_wait = fetch_cached_whitelist(cache_key, fresh_now)
      return cached_after_wait if cached_after_wait

      data = load_clinic_whitelist(account_id, evidence: evidence)
      store_cached_whitelist(cache_key, data, fresh_now + WHITELIST_TTL_SECONDS)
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

  def load_clinic_whitelist(account_id, evidence: false)
    clinic = evidence ? verified_clinic_fields(account_id) : nil
    service_words = Set.new
    labels = clinic ? clinic.fetch(:names) : fetch_clinic_non_doctor_names(account_id)
    labels.each { |entry| add_whitelist_words!(service_words, entry) }
    doctor_sets, doctor_words, doctor_display_names = build_doctor_whitelist_data(account_id)
    all_words = (service_words + doctor_words).to_set
    clinic_phones, clinic_emails = extract_clinic_contacts(account_id, clinic: clinic)
    {
      service_words: service_words.freeze,
      doctor_sets: doctor_sets.freeze,
      doctor_words: doctor_words.freeze,
      doctor_display_names: doctor_display_names.freeze,
      doctor_display_keys: doctor_display_names.to_set { |dn| normalize_name_key(dn) }.freeze,
      all_words: all_words.freeze,
      clinic_labels: clinic&.slice(:names, :addresses)&.freeze,
      clinic_phones: clinic_phones.freeze,
      clinic_emails: clinic_emails.freeze
    }.freeze
  end

  def verified_clinic_fields(account_id)
    account = Account.includes(:organization).find_by(id: account_id)
    organization = account&.organization
    branches = structured_clinic_branches(account)
    services = Scheduling::Service.where(account_id: account_id).active.pluck(:name)
    {
      names: [account&.name, organization&.name, *branches.pluck('name'), *services].grep(String).compact_blank.freeze,
      addresses: [organization&.address, *branches.pluck('address')].grep(String).compact_blank.freeze,
      phones: [organization&.phone, *branches.pluck('phone')].grep(String).filter_map { |phone| normalize_allowlist_phone(phone) }
    }
  end

  def structured_clinic_branches(account)
    return [] unless account

    configured = [account.settings, account.custom_attributes, account.internal_attributes].grep(Hash).flat_map do |attributes|
      Array(attributes['branches'] || attributes['clinic_branches']).grep(Hash)
    end
    locations = Captain::Conversation::ClinicBranchDirectory.knowledge_location_branches(account.id, public_only: true)
    configured + locations.map do |location|
      { 'name' => location[:canonical], 'address' => location[:address].presence || location[:canonical], 'phone' => location[:phone] }
    end
  end

  def extract_clinic_contacts(account_id, clinic: nil)
    phones = Set.new(clinic&.fetch(:phones))
    emails = Set.new
    fetch_clinic_contact_texts(account_id, public_only: !clinic.nil?).each do |chunk|
      extract_canonical_phones(chunk).each { |p| phones << p }
      extract_canonical_emails(chunk).each { |e| emails << e }
    end
    [phones, emails]
  end

  def fetch_clinic_contact_texts(account_id, public_only: false)
    texts = []
    unless public_only
      append_account_and_assistant_texts!(texts, account_id)
      append_kb_texts!(texts, account_id)
    end
    append_channel_contact_texts!(texts, account_id, public_only: public_only)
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

  def append_channel_contact_texts!(texts, account_id, public_only:)
    append_plucked_texts!(texts, Channel::Whatsapp, account_id, :phone_number) if defined?(Channel::Whatsapp)
    append_plucked_texts!(texts, Channel::WhatsappWeb, account_id, :phone_number) if defined?(Channel::WhatsappWeb)
    if defined?(Channel::Email)
      columns = public_only ? [:email] : [:email, :forward_to_email]
      append_plucked_texts!(texts, Channel::Email, account_id, *columns)
    end
    return unless defined?(Telephony::NumberBinding)

    columns = public_only ? [:display_phone_number] : [:phone_number, :display_phone_number, :ingress_number]
    append_plucked_texts!(texts, Telephony::NumberBinding, account_id, *columns)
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

  def build_doctor_whitelist_data(account_id)
    return [[], Set.new, []] unless defined?(Scheduling::Resource)

    doctor_sets = []
    doctor_words = Set.new
    display_names = []
    fetch_clinic_doctor_names(account_id).each do |doc_name|
      display_names << doc_name
      append_doctor_entry!(doctor_sets, doctor_words, doc_name)
    end
    [doctor_sets, doctor_words, display_names.uniq]
  end

  def fetch_clinic_doctor_names(account_id)
    rows = Scheduling::Resource.where(account_id: account_id).pluck(:name, :custom_attributes)
    rows.flat_map do |name, attrs|
      hash = attrs.is_a?(Hash) ? attrs : {}
      [name, hash['public_display_name'], hash['display_name']].filter_map { |v| v.to_s.squish.presence }
    end.uniq
  end

  def append_doctor_entry!(doctor_sets, doctor_words, doc_name)
    raw_tokens = doc_name.to_s.scan(/[[:alpha:]]{2,}/)
    return if raw_tokens.empty?

    term_groups = raw_tokens.map do |token|
      group = Set.new
      add_word_lookup_keys!(group, normalize_word(token))
      group.freeze
    end
    doctor_sets << { word_count: raw_tokens.size, term_groups: term_groups.freeze }.freeze
    raw_tokens.each { |token| add_doctor_single_word!(doctor_words, token) }
  end

  def add_doctor_single_word!(doctor_words, token)
    norm = normalize_word(token)
    return if norm.length < 3 || MEDICAL_AND_SIDE_EXCLUSIONS.include?(norm)
    return if STATIC_STOPWORDS.include?(norm) || STATIC_STOPWORDS.include?(word_stem(norm))

    add_word_lookup_keys!(doctor_words, norm)
  end

  def add_whitelist_words!(words, entry)
    entry.to_s.scan(/[[:alpha:]]{2,}/).each do |word|
      add_word_lookup_keys!(words, normalize_word(word))
    end
  end

  def add_word_lookup_keys!(set, norm)
    return if norm.blank?

    set << norm
    folded = norm.tr('ё', 'е')
    set << folded
    stem = word_stem(folded)
    set << stem if stem.length >= 3
    SPECIAL_SHORT_NAME_FORMS[norm]&.each { |form| set << form }
  end

  def word_lookup_candidates(norm)
    return [] if norm.blank?

    folded = norm.tr('ё', 'е')
    candidates = [norm, folded]
    ru_stem = word_stem(folded)
    candidates << ru_stem if ru_stem.length >= 3
    kz_base = strip_kazakh_suffix(folded)
    if kz_base
      candidates << kz_base
      kz_ru_stem = word_stem(kz_base)
      candidates << kz_ru_stem if kz_ru_stem.length >= 3
    end
    candidates.uniq
  end

  def strip_kazakh_suffix(norm_word)
    return nil if norm_word.length < 5

    stripped = norm_word.sub(KAZAKH_SUFFIX_STRIP_PATTERN, '')
    stripped != norm_word && stripped.length >= 3 ? stripped : nil
  end

  def normalize_word(word)
    word.to_s.unicode_normalize(:nfkc).downcase
  end

  def word_stem(norm_word)
    return norm_word if norm_word.length < 4

    stripped = norm_word.sub(RUSSIAN_SUFFIX_STRIP_PATTERN, '')
    stripped.length >= 3 ? stripped : norm_word
  end

  def normalize_name_key(value)
    value.to_s.unicode_normalize(:nfkc).squish.downcase
  end

  def canonical_email(raw_value)
    str = raw_value.to_s.strip.downcase
    str.match?(/\A[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}\z/) ? str : nil
  end

  def canonical_phone(raw_value, allow_bare_local: false)
    str = safe_utf8_text(raw_value.to_s).strip
    return nil if str.blank?

    digits = str.gsub(/\D/, '')
    return "+7#{digits[1..]}" if kz_cis_eleven_digit_phone?(digits)
    return "+7#{digits}" if kz_ru_ten_digit_phone?(digits, str, allow_bare_local: allow_bare_local)
    return "+#{digits}" if str.start_with?('+') && digits.length.between?(10, 15)

    normalize_via_contact_phone_normalizer(str, digits)
  rescue StandardError
    nil
  end

  def kz_cis_eleven_digit_phone?(digits)
    digits.length == 11 && digits.match?(/\A[78][34789]\d{9}\z/)
  end

  def kz_ru_ten_digit_phone?(digits, raw_str = '', allow_bare_local: false)
    return false unless digits.length == 10
    return true if allow_bare_local && digits.match?(/\A[34789]\d{9}\z/)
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
                       :seed_conversation_appointments!, :seed_conversation_appointment_records!,
                       :seed_contact_appointments!, :record_account_mismatch?,
                       :conversation_record?, :contact_record?, :fetch_stub_appointments,
                       :query_linked_appointment_rows, :query_contact_appointment_rows, :seed_appointment_rows!, :seed_contacts_by_ids!,
                       :seed_loaded_appointments!, :seed_tokenized_patient_name!, :seed_appointment_fields!, :record_patient_name_words!,
                       :seed_phone_candidate!, :seed_email_candidate!,
                       :seed_name_candidate!, :register_name_words_in_scope, :join_name_tokens, :hydrate_scope_names_from_redis!,
                       :hydrate_redis_name_key!, :add_hydrated_name_candidate!, :append_multi_word_name_phrases_to_token_map!, :phrase_token_key,
                       :build_memory_name_token_lookup, :import_single_external_token!,
                       :store_imported_external_token!, :register_external_token_lookup!, :register_external_phone!,
                       :register_external_email!, :register_external_name!, :invalid_seeded_name_string?,
                       :seedable_name_words?, :seedable_single_word?, :data_uri_base64?, :mask_phones,
                       :replace_phones, :skip_phone_match?, :replace_contextual_geo_phones, :phone_context_prefix?,
                       :non_phone_context_prefix?, :phone_purpose_context_prefix?, :phone_purpose_disqualified_sibling?,
                       :sibling_boundary_tails, :phone_purpose_disqualified_directive?,
                       :directive_shift_matches_non_phone?, :kk_directive_shift_matches_non_phone?,
                       :phone_context_raw_clause, :normalize_phone_context_clause,
                       :collapse_safe_phone_parentheticals, :trim_phone_context_sentences, :phone_context_sentence_dot?,
                       :tokenize_mixed_name_value, :tokenize_mixed_name_fragment, :tokenize_plain_name_segment,
                       :mask_emails, :replace_emails, :replace_sip_uri_hosts,
                       :mask_seeded_names, :excluded_name_match?, :excluded_clinic_doctor_word?,
                       :seeded_name_pattern, :seeded_word_pattern, :special_short_name_pattern,
                       :inflected_cyrillic_word_pattern, :adjectival_cyrillic_surname?, :adjectival_surname_pattern,
                       :short_cyrillic_word_pattern, :long_cyrillic_word_pattern, :part_of_clinic_doctor_mention?,
                       :doctor_mention_entry_match?, :normalized_mention_words,
                       :word_in_doctor_groups?, :doctor_groups_hit_count, :doctor_mention_window_words,
                       :doctor_title_pre_context?, :doctor_clinical_pre_context?, :doctor_post_context?,
                       :clinic_doctor_words_match?, :patient_name_words_overlap?, :patient_name_word?,
                       :stopword_or_service_word?, :matches_clinic_doctor?, :exact_clinic_doctor_match?,
                       :doctor_entry_matches_words?, :doctor_entry_exact_words?,
                       :whitelisted_word?, :word_in_set?, :all_clinic_phones, :all_clinic_emails,
                       :clinic_phone?, :clinic_email?, :empty_whitelist, :whitelist_for_lookup, :clinic_whitelist_for,
                       :fetch_cached_whitelist, :store_cached_whitelist, :whitelist_loader_mutex_for,
                       :load_clinic_whitelist, :extract_clinic_contacts, :fetch_clinic_contact_texts,
                       :append_account_and_assistant_texts!, :append_account_clinic_texts!, :append_kb_texts!,
                       :append_channel_contact_texts!, :collect_text_leaves!, :extract_canonical_phones, :extract_pattern_canonical_phones,
                       :extract_canonical_emails, :fetch_clinic_non_doctor_names, :build_doctor_whitelist_data,
                       :fetch_clinic_doctor_names, :append_doctor_entry!, :add_doctor_single_word!,
                       :add_whitelist_words!, :add_word_lookup_keys!, :word_lookup_candidates, :strip_kazakh_suffix,
                       :normalize_word, :word_stem, :cached_confirmed_clinic_doctor_name?, :compute_confirmed_clinic_doctor_name?,
                       :seeded_names_union_pattern, :normalize_name_key, :canonical_email,
                       :kz_cis_eleven_digit_phone?, :kz_ru_ten_digit_phone?, :normalize_allowlist_phone,
                       :normalize_via_contact_phone_normalizer, :register_token, :register_in_scope, :same_scope?,
                       :scope_key, :hmac_token_id, :scope_digest, :redis_key, :secret_material, :encryptor_for,
                       :write_redis_entry, :resolve_token, :read_redis_entry
end
# rubocop:enable Metrics/ModuleLength, Metrics/CollectionLiteralLength
