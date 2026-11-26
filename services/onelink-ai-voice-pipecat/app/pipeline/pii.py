"""Voice-pipeline PII boundary masking (STT -> LLM) and TTS unmasking/sanitization.

Cascaded voice pipelines (ElevenLabs / Cartesia / Fish + OpenRouter LLM) sit on
the same DPA masking boundary as chat pipelines:

- ``CascadePiiMaskingProcessor`` runs after STT / caller-command detection and
  before ``LLMUserAggregator`` so caller phone numbers, emails, IINs, and known
  session names are pseudonymized into ``[PII_...]`` / ``[IIN_TOKEN_...]`` before
  entering ``LLMContext`` or reaching OpenRouter.
- ``CascadePiiUnmaskingProcessor`` runs strictly after ``LLMAssistantAggregator``
  and directly before TTS so ``LLMContext`` keeps masked ``[PII_...]`` tokens
  across turns while TTS speaks real names and strips any unknown/hallucinated
  technical placeholders.
"""

from __future__ import annotations

import hashlib
import re
import unicodedata
from collections.abc import Iterable
from dataclasses import replace
from typing import Any

from pipecat.frames.frames import (
    AggregatedTextFrame,
    EagerTranscriptionFrame,
    EndFrame,
    Frame,
    InterimTranscriptionFrame,
    InterruptionFrame,
    LLMFullResponseEndFrame,
    LLMTextFrame,
    TextFrame,
    TranscriptionFrame,
    TranslationFrame,
    TTSSpeakFrame,
)
from pipecat.processors.frame_processor import FrameDirection, FrameProcessor

PII_TOKEN_PATTERN = re.compile(r"\[PII_(?:NAME|PHONE|EMAIL)_[0-9A-F]{8}\]")
IIN_TOKEN_PATTERN = re.compile(r"\[IIN_TOKEN_[0-9A-F]{10}\]")
RAW_TECHNICAL_PLACEHOLDER_PATTERN = re.compile(
    r"\[(?:REDACTED|IIN(?:_TOKEN)?(?:_[A-Z0-9_]+)?|PHONE|EMAIL|NAME|PII(?:_[A-Z0-9_]+)?)\]"
    r"|\{\{\s*(?:PII_[A-Z0-9_]+|IIN(?:_TOKEN)?(?:_[A-Z0-9_]+)?|REDACTED)\s*\}\}"
    r"|<\s*(?:PII_[A-Z0-9_]+|IIN(?:_TOKEN)?(?:_[A-Z0-9_]+)?|REDACTED)\s*>",
    re.IGNORECASE,
)
PARTIAL_TOKEN_TAIL_PATTERN = re.compile(
    r"(?:\[(?:PII|IIN|RED|PHO|EMA|NAM)?|\{\{|<\s*PII)[^\]\}>\n]{0,40}\Z",
    re.IGNORECASE,
)

_PHONE_HSEP = r"[ \t\u00A0\u202F().\u2010-\u2015-]"
_PHONE_PATTERNS = (
    re.compile(
        rf"(?<![0-9A-Za-z_])(?:\+7|8|7){_PHONE_HSEP}*[34789]\d{{2}}"
        rf"(?:{_PHONE_HSEP}*\d{{3}}{_PHONE_HSEP}*\d{{2}}{_PHONE_HSEP}*\d{{2}}"
        rf"|\d{_PHONE_HSEP}*\d{{2}}{_PHONE_HSEP}*\d{{2}}{_PHONE_HSEP}*\d{{2}})(?!\d)"
    ),
    re.compile(
        rf"(?<![0-9A-Za-z_])(?:"
        rf"\+(?:374|373|993){_PHONE_HSEP}*(?:\d{_PHONE_HSEP}*){{7}}\d|"
        rf"\+(?:995|996|998|992|994|375|380|971){_PHONE_HSEP}*(?:\d{_PHONE_HSEP}*){{8}}\d|"
        rf"\+(?:90|1|44|49){_PHONE_HSEP}*(?:\d{_PHONE_HSEP}*){{8,11}}\d"
        rf")(?!\d)"
    ),
    re.compile(
        r"(?<![0-9A-Za-z_+])\(?(?:9\d{2}|70[0-8]|747|75[01]|76[0-4]|77[15678])\)?"
        r"[ \t\u00A0\u202F.\u2010-\u2015-]*\d{3}[ \t\u00A0\u202F.\u2010-\u2015-]*\d{2}"
        r"[ \t\u00A0\u202F.\u2010-\u2015-]*\d{2}(?!\d)"
    ),
    re.compile(
        rf"(?<![0-9A-Za-z_+])(?:"
        rf"\((?:7[12]\d|[348]\d{{2}})\){_PHONE_HSEP}*|"
        rf"(?:7[12]\d|[348]\d{{2}})[ \t\u00A0\u202F.\u2010-\u2015-]+"
        rf")\d{{3}}[ \t\u00A0\u202F.\u2010-\u2015-]*\d{{2}}"
        rf"[ \t\u00A0\u202F.\u2010-\u2015-]*\d{{2}}(?!\d)"
    ),
)
_BARE_GEO_TEN_DIGIT_PHONE_PATTERN = re.compile(
    r"(?<![0-9A-Za-z_+])(?:7[12]\d|[348]\d{2})\d{7}(?!\d)"
)
_EXPLICIT_PHONE_PATTERNS = _PHONE_PATTERNS[:2]
_LOCAL_TEN_DIGIT_PHONE_PATTERNS = _PHONE_PATTERNS[2:]
_PHONE_CONTEXT_LOOKBACK_CHARS = 180
_PHONE_CONTEXT_TRAILING_COLON_NEWLINE = re.compile(r": *(?:\r?\n) *\Z")
_PHONE_CONTEXT_SAFE_PAREN_PATTERN = re.compile(
    r"\([а-яёәіңғүұқөһa-z ,./'\u2019—–-]{1,80}\)",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_CONTEXT_ABBREV_END_PATTERN = re.compile(
    r"(?:\A|[\W\d_])(?:тел|tel|no|доп|конт|моб|раб|дом|гор)\Z",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_CONTEXT_NON_PHONE_KEYWORD = re.compile(
    r"(?:\A|[\W\d_])(?:"
    r"заказ(?:а|у|ом|е|ы|ов)?|договор(?:а|у|ом|е|ы|ов)?|сч[её]т(?:а|у|ом|е|ы|ов)?|"
    r"артикул(?:а|у|ом|е|ы|ов)?|промокод(?:а|у|ом|е|ы)?|пин-?код(?:а|у|ом|е)?|штрих-?код(?:а|у|ом|е)?|"
    r"код(?:а|у|ом|е|ы|ов)?|инвойс(?:а|у|ом|е|ы)?|"
    r"талон(?:а|у|ом|е|ы)?|полис(?:а|у|ом|е|ы)?|квитанци(?:я|и|ю|ей)|накладн(?:ая|ой|ую)|"
    r"заявк(?:а|и|у|е|ой)|обращени(?:е|я|ю|ем)|карт(?:а|ы|у|е|ой)|"
    r"брон(?:ь|и|ью|ировани(?:е|я|ю|ем))|билет(?:а|у|ом|е|ы)?|чек(?:а|у|ом|е|и)?|акт(?:а|у|ом|е|ы)?|"
    r"посылк(?:а|и|у|е|ой)|отправлени(?:е|я|ю|ем)|лицевого|иин|жсн|инн|бин|снилс|"
    r"order|contract|invoice|article|sku|code|ticket|policy|tracking|receipt|promo|pin|iin|bin|"
    r"тапсырыс(?:тың|ы)?|шарт(?:тың|ы)?|шот(?:тың|ы)?|түбіртек(?:тің|і)?|өтінім(?:нің|і)?"
    r")(?:\Z|[\W\d_])",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_CONTEXT_MODIFIER_WORD = (
    r"(?!(?:и|или|а|но|либо|and|or|but|және|немесе|мен|"
    r"заказ|заказа|договор|договора|сч[её]т|сч[её]та|артикул|артикула|промокод|промокода|"
    r"пин-?код|пин-?кода|штрих-?код|штрих-?кода|код|кода|инвойс|инвойса|"
    r"талон|талона|полис|полиса|квитанция|квитанции|накладная|накладной|заявка|заявки|обращение|обращения|"
    r"карта|карты|бронь|брони|бронирования|билет|билета|чек|чека|акт|акта|посылка|посылки|отправление|отправления|"
    r"лицевого|иин|жсн|инн|бин|снилс|"
    r"order|contract|invoice|article|sku|code|ticket|policy|tracking|receipt|iin|bin|"
    r"тапсырыс|шарт|шот|түбіртек)"
    r"(?:[\s:;,—–)-]|\Z))[а-яёәіңғүұқөһa-z'\u2019-]{1,24}"
)
_PHONE_CONTEXT_MODIFIERS = (
    rf"(?:(?:\s*[:—–-])?(?:\s+{_PHONE_CONTEXT_MODIFIER_WORD}){{1,8}})?"
)
_NON_PHONE_CONTEXT_PREFIX = re.compile(
    r"(?:\A|[\W\d_])"
    r"(?:"
    r"(?:номер(?:а|у|ом)?\s+)?"
    r"(?:заказа|договора|сч[её]та|заявки|обращения|талона|полиса|карты|квитанции|артикула(?:\s+товара)?|"
    r"накладной|посылки|отправления|брони(?:рования)?|билета|чека|акта|инвойса|лицевого\s+сч[её]та|"
    r"промокода|пин-?кода|штрих-?кода|"
    r"кода(?:\s+(?:подтверждения|проверки|доступа|заказа|товара|активации|брони|записи|клиента|пациента|смс|sms))?)|"
    r"(?:заказ|договор|сч[её]т|заявка|талон|полис|карта|квитанция|накладная|посылка|бронь|билет|чек|акт|инвойс|"
    r"артикул(?:\s+товара)?|промокод|пин-?код|штрих-?код|иин|жсн|инн|бин|снилс|"
    r"код(?:\s+(?:подтверждения|проверки|доступа|заказа|товара|активации|брони|записи|клиента|пациента|смс|sms))?)"
    r"(?:\s*(?:№|#))?|"
    r"(?:order|contract|invoice|account|ticket|booking|policy|card|tracking|receipt|reference|case|claim|document|doc|article|id)"
    r"\s+(?:number|no\.?|#|id)|"
    r"(?:order|contract|invoice|ticket|booking|policy|tracking|receipt|reference|article)\s*(?:no\.?|#)|"
    r"(?:order|article|sku|iin|bin)|"
    r"(?:(?:confirmation|verification|access|order|promo|sms|pin)\s+)?code|"
    r"(?:тапсырыс|шарт|шот|өтінім|талон|полис|карта|түбіртек|бронь|билет|чек)\s+нөмір(?:і|ім|іңіз)?|"
    r"тапсырыс|"
    r"артикул(?:ы)?|"
    r"(?:(?:растау|тапсырыс)\s+)?код(?:ы)?"
    r")[\s:;,—–№#)-]{0,6}\Z",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_PURPOSE_TAIL_WORD = (
    r"(?!(?:и|или|а|но|либо|and|or|but|және|немесе|мен)"
    r"(?:[\s:;,—–-]|\Z))[а-яёәіңғүұқөһa-z](?:[а-яёәіңғүұқөһa-z'\u2019-]{0,22}[а-яёәіңғүұқөһa-z])?"
)
_PHONE_PURPOSE_CONTEXT_PREFIX = re.compile(
    r"(?:\A|[\W\d_])"
    r"(?:"
    r"телефон(?:а|у|е|ом|ы|ым|ына|ыңыз|ға)?|"
    r"(?:тел|tel)\.?|"
    r"(?:телефонн(?:ый|ого|ому)|сотов(?:ый|ого|ому)|мобильн(?:ый|ого|ому)|городск(?:ой|ого|ому)|"
    r"домашн(?:ий|его|ему)|рабоч(?:ий|его|ему)|контактн(?:ый|ого|ому)|личн(?:ый|ого|ому)|"
    r"запасн(?:ой|ого|ому)|экстренн(?:ый|ого|ому)|резервн(?:ый|ого|ому)|дополнительн(?:ый|ого|ому))"
    r"\s+номер(?:а|у|ом)?|"
    r"сотов(?:ый|ого|ому)|мобильн(?:ый|ого|ому)|"
    r"номер(?:а|у|ом)?\s+(?:телефона|сотового|мобильного|городского|домашнего|рабочего|"
    r"ватсап[ае]?|вотсап[ае]?|whatsapp)|"
    r"контакт(?:а|ы|ов|ный|ного)?|"
    r"(?:пере|по)?звон(?:ите|ить|и|ок)?(?:\s+(?:пожалуйста|мне|нам))?|"
    r"набер(?:ите|и)(?:\s+(?:пожалуйста|мне|нам))?|"
    r"ватсап[ае]?|вотсап[ае]?|whatsapp|"
    r"(?:(?:mobile|cell|contact|work|home|office|callback|emergency|personal|backup|additional)\s+)?"
    r"(?:(?:tele)?phone|contact)(?:\s+number)?|"
    r"mobile|cell|"
    r"call(?:\s+(?:me|us))?(?:\s+back)?|"
    r"(?:(?:шұғыл\s+)?байланыс(?:\s+үшін)?|ұялы|қалалық|үй|жұмыс|жеке|қосымша|менің|біздің)"
    r"\s+(?:нөмір(?:ім|і|іңіз|іне)?|телефон(?:ым|ы|ына)?)|"
    r"байланыс(?:\s+үшін)?|"
    r"қоңырау(?:\s+шал(?:ыңыз|саңыз|у))?"
    r")"
    rf"(?:\s+{_PHONE_CONTEXT_MODIFIER_WORD}){{0,3}}"
    r"(?:"
    r"\s+(?:для|по|о|об|про|насч[её]т|касательно|относительно|при|for|about|regarding|concerning|on|to)"
    rf"(?:\s+{_PHONE_PURPOSE_TAIL_WORD}){{1,8}}|"
    rf"(?:\s+{_PHONE_PURPOSE_TAIL_WORD}){{1,6}}\s+(?:бойынша|үшін|туралы)"
    r")"
    r"[\s:;,—–-]{1,6}\Z",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_CONTEXT_PREFIX = re.compile(
    r"(?:\A|[\W\d_])"
    r"(?:"
    r"(?:"
    r"(?:пере|по)?звон(?:ите|ить|и|ок)?(?:\s+(?:пожалуйста|мне|нам))?(?:\s+(?:на|по))?(?:\s+(?:номер(?:у)?|телефон(?:у)?))?|"
    r"набер(?:ите|и)(?:\s+(?:пожалуйста|мне|нам))?(?:\s+(?:на|по))?(?:\s+(?:номер(?:у)?|телефон(?:у)?))?|"
    r"call(?:\s+(?:me|us))?(?:\s+back)?(?:\s+(?:on|at|to))?(?:\s+(?:number|phone))?|"
    r"қоңырау(?:\s+шал(?:ыңыз|саңыз|у))?(?:\s+(?:нөмірі(?:не|м)?|телефон(?:ына|ға)?))?|"
    r"(?:мой|наш|ваш|по|телефонн(?:ый|ого|ому)|сотов(?:ый|ого|ому)|мобильн(?:ый|ого|ому)|городск(?:ой|ого|ому)|"
    r"домашн(?:ий|его|ему)|рабоч(?:ий|его|ему)|контактн(?:ый|ого|ому)|личн(?:ый|ого|ому)|"
    rf"запасн(?:ой|ого|ому)|экстренн(?:ый|ого|ому)|резервн(?:ый|ого|ому)|дополнительн(?:ый|ого|ому))\s+номер(?:а|у|ом)?{_PHONE_CONTEXT_MODIFIERS}|"
    r"номер(?:а|у|ом)?\s+(?:"
    rf"(?:телефона|сотового|мобильного|городского|домашнего|рабочего|ватсап[ае]?|вотсап[ае]?|whatsapp){_PHONE_CONTEXT_MODIFIERS}|"
    rf"(?:для\s+(?:(?:обратн(?:ой|ого)|экстренн(?:ой|ого))\s+)?(?:связи|звонка|записи|перезвона)|(?:обратн(?:ой|ого)|экстренн(?:ой|ого))\s+связи){_PHONE_CONTEXT_MODIFIERS}|"
    r"(?:мамы|матери|папы|отца|реб[её]нка|сына|дочери|жены|супруги|мужа|супруга|"
    rf"родственника|родителя|родителей|опекуна|представителя|абонента){_PHONE_CONTEXT_MODIFIERS}"
    r")|"
    r"(?:phone|mobile|cell|contact|telephone|callback|emergency|work|home|office|personal|backup|additional|my|our)"
    rf"\s+number{_PHONE_CONTEXT_MODIFIERS}|"
    rf"number\s+for\s+(?:(?:emergency\s+)?contact|callback|calls?|reaching){_PHONE_CONTEXT_MODIFIERS}|"
    rf"тел{_PHONE_CONTEXT_MODIFIERS}|"
    rf"телефон(?:а|у|е|ом|ы|ым|ына|ыңыз|ға)?{_PHONE_CONTEXT_MODIFIERS}|"
    r"(?:(?:шұғыл\s+)?байланыс(?:\s+үшін)?|ұялы|қалалық|үй|жұмыс|жеке|қосымша|менің|біздің)"
    rf"\s+(?:нөмір(?:ім|і|іңіз|іне)?|телефон(?:ым|ы|ына)?){_PHONE_CONTEXT_MODIFIERS}|"
    r"байланыс(?:\s+үшін)?|"
    r"нөмір(?:ім|іңіз)|"
    r"(?:сотов(?:ый|ого)|мобильн(?:ый|ого)|городск(?:ой|ого)|домашн(?:ий|его)|"
    r"рабоч(?:ий|его)|контактн(?:ый|ого)|запасн(?:ой|ого)|экстренн(?:ый|ого)|"
    r"резервн(?:ый|ого)|дополнительн(?:ый|ого))"
    r"(?:\s+телефон(?:а|у|е)?)?"
    rf"(?:\s+для\s+(?:(?:обратн(?:ой|ого)|экстренн(?:ой|ого))\s+)?(?:связи|звонка|записи|перезвона){_PHONE_CONTEXT_MODIFIERS})?|"
    rf"контакт(?:а|ы|ов|ный|ного)?{_PHONE_CONTEXT_MODIFIERS}|"
    rf"(?:ватсап[ае]?|вотсап[ае]?|whatsapp){_PHONE_CONTEXT_MODIFIERS}|wa|"
    rf"(?:(?:mobile|contact|work|home|office|callback|emergency|personal|backup)\s+)?(?:tele)?phone{_PHONE_CONTEXT_MODIFIERS}|"
    rf"(?:(?:emergency|work|home|personal|backup)\s+)?contact{_PHONE_CONTEXT_MODIFIERS}|"
    r"tel|mobile"
    r")[\s:;,—–-]{1,6}|"
    rf"(?:тел|tel)\.{_PHONE_CONTEXT_MODIFIERS}[\s:;,—–-]{{0,6}}"
    r")\Z",
    re.IGNORECASE | re.UNICODE,
)
_EMAIL_PATTERN = re.compile(
    r"(?<![A-Za-z0-9_%+-])[A-Za-z0-9_%+-][A-Za-z0-9._%+-]*@"
    r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}(?![A-Za-z0-9_%+-]|\.[A-Za-z0-9])"
)
_IIN_PATTERN = re.compile(
    r"(?<!\d)(\d{6}[ \t-]?\d{6}|\d{3}[ \t-]\d{3}[ \t-]\d{3}[ \t-]\d{3})(?!\d)"
)
_MAX_PENDING_BUFFER_CHARS = 64

_SPECIAL_SHORT_NAME_FORMS: dict[str, tuple[str, ...]] = {
    "лев": ("лев", "льва", "льву", "львом", "льве"),
    "павел": ("павел", "павла", "павлу", "павлом", "павле"),
    "петр": ("петр", "пётр", "петра", "петру", "петром", "петре"),
    "пётр": ("пётр", "петр", "петра", "петру", "петром", "петре"),
}
_MEDICAL_AND_SIDE_EXCLUSIONS: frozenset[str] = frozenset(
    {
        "левый", "левая", "левое", "левые", "левого", "левой", "левому", "левым",
        "левом", "левых", "левыми", "правый", "правая", "правое", "правые",
        "правого", "правой", "правому", "правым", "правом", "правых", "правыми",
        "верхний", "верхняя", "верхнее", "верхние", "нижний", "нижняя", "нижнее",
        "нижние", "передний", "передняя", "переднее", "задний", "задняя",
        "заднее", "внутренний", "наружный", "болит", "боль", "боли", "колено",
        "плечо", "рука", "нога", "ухо", "глаз", "спина", "живот", "грудь",
        "голова", "шея", "зуб", "сустав", "сол", "оң", "ауырады",
    }
)
_KAZAKH_CASE_SUFFIX_BODY = (
    r"дың|дің|тың|тің|ның|нің|ға|ге|қа|ке|га|ге|на|не|ны|ні|ды|ді|ты|ті|"
    r"да|де|та|те|нда|нде|дан|ден|тан|тен|нан|нен|мен|бен|пен"
)
_KAZAKH_CASE_SUFFIXES = rf"(?:|{_KAZAKH_CASE_SUFFIX_BODY})?"
_SHORT_CONSONANT_NAME_ENDINGS = rf"(?:|а|у|ом|ем|ём|е|я|ю|ым|им|{_KAZAKH_CASE_SUFFIX_BODY})?"
_SHORT_VOWEL_A_NAME_ENDINGS = r"(?:а|ы|е|у|ой|ою|я|и|ю|ей|ею|ёй|ёю)"
_SHORT_J_NAME_ENDINGS = r"(?:й|я|ю|ем|ём|е|и)"
_SOFT_SIGN_NAME_ENDINGS = r"(?:ь|я|ю|ем|ём|е|и|ью)"
_ADJECTIVAL_SURNAME_ENDINGS = (
    r"(?:ий|ый|ой|ая|ого|его|ому|ему|ым|им|ом|ем|ую|юю|ей|ою|ею|ие|ые|их|ых|ими|ыми)"
)
_LONG_CYRILLIC_NAME_ENDINGS = (
    r"(?:|а|я|у|ю|е|и|ы|о|ом|ем|ём|ой|ей|ёй|ою|ею|ов|ев|ин|ын|"
    r"ова|ева|ина|ына|ову|еву|ину|ыну|ове|еве|ине|ыне|овой|евой|иной|ыной|"
    r"овым|евым|иным|ыным|ому|ему|ого|его|ым|им|"
    + _KAZAKH_CASE_SUFFIX_BODY
    + r")?"
)
_CASE_SUFFIX_PATTERN = re.compile(
    r"(?:овой|евой|иной|ому|ему|ыми|ими|ого|его|ой|ей|ом|ем|ами|ями|ах|ях|ую|юю|"
    r"ның|нің|дың|дің|тың|тің|нда|нде|нан|нен|дан|ден|тан|тен|ға|ге|қа|ке|"
    r"ны|ні|ды|ді|ты|ті|мен|бен|пен|"
    r"у|ю|а|я|е|ы|и)\Z",
    re.IGNORECASE | re.UNICODE,
)
_NAME_WORD_PATTERN = re.compile(r"[^\W\d_]+(?:-[^\W\d_]+)*", re.UNICODE)
_ALPHA_WORD_PATTERN = re.compile(r"[^\W\d_]{2,}", re.UNICODE)
_CLAUSE_SPLIT_PATTERN = re.compile(r"[\r\n,.!?;:()\[\]{}]+")
_KAZAKH_SUFFIX_STRIP_PATTERN = re.compile(
    r"(?:дың|дің|тың|тің|ның|нің|нда|нде|нан|нен|дан|ден|тан|тен|мен|бен|пен|"
    r"ға|ге|қа|ке|га|на|не|ны|ні|ды|ді|ты|ті|да|де|та|те)\Z",
    re.IGNORECASE | re.UNICODE,
)
_RUSSIAN_SUFFIX_STRIP_PATTERN = re.compile(
    r"(?:ого|его|ому|ему|ыми|ими|ами|ями|ою|ею|ой|ей|ом|ем|ём|ым|им|ах|ях|ую|юю|"
    r"ий|ый|ая|яя|а|я|у|ю|е|ы|и|й|ь)\Z",
    re.IGNORECASE | re.UNICODE,
)
_DOCTOR_TITLE_PRE_CONTEXT_SUFFIX = re.compile(
    r"(?:\A|[\W\d_])"
    r"(?:врач[ауеоміңғ]*|доктор[а-яёәіңғүұқөһ]*|специалист[ауеом]*|профессор[а-яёәіңғүұқөһ]*|"
    r"дәрігер[а-яёәіңғүұқөһ]*|маман(?:ға|ның|ы|ының|ына|ымен|мен|дар(?:ға|дың)?)?|"
    r"doctor|dr\.?|prof\.?|physician|specialist|"
    r"[а-яёәіңғүұқөһ-]+(?:лог|певт|иатр|ург|ортопед|окулист|стоматолог|акушер|узист|массажист)"
    r"[а-яёәіңғүұқөһ]*|лор[ауеоміңғ]*)\s+\Z",
    re.IGNORECASE | re.UNICODE,
)
_DOCTOR_CLINICAL_PRE_CONTEXT_SUFFIX = re.compile(
    r"(?:\A|[\W\d_])"
    r"(?:"
    r"(?:"
    r"(?:на\s+)?(?:при[её]м[ауе]?|осмотр[ауе]?|консультаци(?:я|и|ю|ей)|обследовани(?:е|я|ю)|узи|процедур[уы])|"
    r"(?:пере)?запи(?:с(?:ь|и|ать(?:ся)?|ывать(?:ся)?|ал(?:и|а|ся|ась)?|ан[аы]?)|ш(?:ите(?:сь)?|у(?:сь)?|ем(?:ся)?))|"
    r"попасть|"
    r"(?:свободн(?:ые|ое|ых)\s+)?(?:окн[ао]|окош(?:ек|ки|ко)|слот(?:ы|ов)?|врем(?:я|ени)|расписани(?:е|я|и)|график[ае]?)|"
    r"отзыв(?:ы|ов)?|"
    r"кабинет[ае]?"
    r")"
    r"(?:\s+на\s+(?:при[её]м|осмотр|консультацию))?"
    r"\s+(?:к|у|от)|"
    r"(?:appointment|booking|consultation|visit|schedule|slots?|book|booked|reschedule|cancel(?:led)?|see)"
    r"\s+(?:with|for)|"
    r"қабылдау(?:ға|ына|ы)"
    r")\s+\Z",
    re.IGNORECASE | re.UNICODE,
)
_DOCTOR_POST_CONTEXT_PREFIX = re.compile(
    r"\A(?:\s+|\s*[—–-]\s*)"
    r"(?:дәрігер[а-яёәіңғүұқөһ]*|маман(?:ға|ның|ы|ының|ына|ымен|мен|дар(?:ға|дың)?)?|"
    r"врач[ауеоміңғ]*|доктор[а-яёәіңғүұқөһ]*|специалист[ауеом]*|профессор[а-яёәіңғүұқөһ]*|"
    r"doctor|dr\.?|prof\.?|physician|specialist|"
    r"[а-яёәіңғүұқөһ-]+(?:лог|певт|иатр|ург|ортопед|окулист|стоматолог|акушер|узист|массажист)"
    r"[а-яёәіңғүұқөһ]*|лор[ауеоміңғ]*)(?:\Z|[\W\d_])",
    re.IGNORECASE | re.UNICODE,
)
_TOOL_RESULT_SKIP_MASK_KEYS: frozenset[str] = frozenset(
    {
        "action",
        "status",
        "operator_agent_aor",
        "fallback_action",
        "code",
        "error",
        "reason",
        "id",
        "message_id",
        "conversation_id",
        "contact_id",
        "deal_id",
        "appointment_id",
    }
)
_DOCTOR_ROLE_KEYS: frozenset[str] = frozenset(
    {
        "specialist",
        "specialist_name",
        "doctor",
        "doctor_name",
        "resource_name",
        "physician",
        "physician_name",
    }
)
_PATIENT_NAME_KEYS: frozenset[str] = frozenset(
    {
        "client_name",
        "patient_name",
        "contact_name",
        "display_full_name",
        "client_first_name",
        "client_last_name",
        "client_middle_name",
        "patient_first_name",
        "patient_last_name",
        "patient_middle_name",
        "contact_first_name",
        "contact_last_name",
        "contact_middle_name",
    }
)
_PATIENT_CONTACT_CONTAINER_KEYS: frozenset[str] = frozenset(
    {"contact", "patient", "patient_contact"}
)
_PATIENT_CONTAINER_NAME_KEYS: frozenset[str] = frozenset(
    {"name", "first_name", "last_name", "middle_name", "full_name"}
)
_IGNORED_PATIENT_NAMES: frozenset[str] = frozenset(
    {
        "[удалено]",
        "удалено",
        "unresolved medelement patient",
        "unknown",
        "гость",
        "клиент",
        "пациент",
    }
)


def _normalize_word(word: str) -> str:
    return unicodedata.normalize("NFKC", word).lower()


def _stem_cyrillic_word(norm: str) -> str:
    if len(norm) < 4:
        return norm
    stemmed = _CASE_SUFFIX_PATTERN.sub("", norm)
    return stemmed if len(stemmed) >= 3 else norm


def _word_stem(norm: str) -> str:
    if len(norm) < 4:
        return norm
    stripped = _RUSSIAN_SUFFIX_STRIP_PATTERN.sub("", norm)
    return stripped if len(stripped) >= 3 else norm


def _strip_kazakh_suffix(norm: str) -> str | None:
    if len(norm) < 5:
        return None
    stripped = _KAZAKH_SUFFIX_STRIP_PATTERN.sub("", norm)
    return stripped if stripped != norm and len(stripped) >= 3 else None


def _add_word_lookup_keys(target: set[str], norm: str) -> None:
    if not norm:
        return
    target.add(norm)
    folded = norm.replace("ё", "е")
    target.add(folded)
    stem = _word_stem(folded)
    if len(stem) >= 3:
        target.add(stem)
    for form in _SPECIAL_SHORT_NAME_FORMS.get(norm, ()):
        target.add(form)


def _word_lookup_candidates(norm: str) -> tuple[str, ...]:
    if not norm:
        return ()
    folded = norm.replace("ё", "е")
    candidates: list[str] = [norm]
    if folded != norm:
        candidates.append(folded)
    ru_stem = _word_stem(folded)
    if len(ru_stem) >= 3 and ru_stem not in candidates:
        candidates.append(ru_stem)
    kz_base = _strip_kazakh_suffix(folded)
    if kz_base:
        if kz_base not in candidates:
            candidates.append(kz_base)
        kz_ru_stem = _word_stem(kz_base)
        if len(kz_ru_stem) >= 3 and kz_ru_stem not in candidates:
            candidates.append(kz_ru_stem)
    return tuple(candidates)


def _word_in_set(norm: str, word_set: set[str] | frozenset[str]) -> bool:
    if not word_set:
        return False
    return any(candidate in word_set for candidate in _word_lookup_candidates(norm))


def _adjectival_cyrillic_surname(norm: str) -> bool:
    return (
        len(norm) >= 6 and norm.endswith(("ский", "цкий", "ской", "цкой", "ская", "цкая"))
    ) or (len(norm) >= 5 and norm.endswith(("ый", "ой")))


def _inflected_cyrillic_word_pattern(norm: str) -> str | None:
    if _adjectival_cyrillic_surname(norm):
        stem = re.escape(norm[:-2])
        return f"(?:{stem}{_ADJECTIVAL_SURNAME_ENDINGS}|{re.escape(norm)}{_KAZAKH_CASE_SUFFIXES})"
    if len(norm) < 3:
        return None
    stem = re.escape(norm[:-1])
    if norm.endswith("й"):
        return f"(?:{stem}{_SHORT_J_NAME_ENDINGS}|{re.escape(norm)}{_KAZAKH_CASE_SUFFIXES})"
    if norm.endswith("ь"):
        return f"(?:{stem}{_SOFT_SIGN_NAME_ENDINGS}|{re.escape(norm)}{_KAZAKH_CASE_SUFFIXES})"
    if norm.endswith(("а", "я")):
        return f"(?:{stem}{_SHORT_VOWEL_A_NAME_ENDINGS}|{re.escape(norm)}{_KAZAKH_CASE_SUFFIXES})"
    return None


def _short_cyrillic_word_pattern(norm: str) -> str:
    if norm.endswith("и"):
        return f"{re.escape(norm)}(?:|я|ю|ем|е|{_KAZAKH_CASE_SUFFIX_BODY})?"
    if len(norm) == 2 and norm.endswith(("я", "а")):
        stem = re.escape(norm[:-1])
        return f"(?:{re.escape(norm)}{_KAZAKH_CASE_SUFFIXES}|{stem}ю|{stem}е|{stem}и)"
    return f"{re.escape(norm)}{_SHORT_CONSONANT_NAME_ENDINGS}"


def _seeded_word_pattern(word: str) -> str:
    norm = _normalize_word(word)
    if norm in _SPECIAL_SHORT_NAME_FORMS:
        forms = "|".join(re.escape(form) for form in _SPECIAL_SHORT_NAME_FORMS[norm])
        return f"(?:{forms}|{re.escape(norm)}{_KAZAKH_CASE_SUFFIXES})"
    if re.fullmatch(r"[a-z-]+", norm):
        return re.escape(norm)
    inflected = _inflected_cyrillic_word_pattern(norm)
    if inflected is not None:
        return inflected
    if len(norm) <= 4:
        return _short_cyrillic_word_pattern(norm)
    stem = _stem_cyrillic_word(norm)
    if len(stem) >= 4:
        return (
            f"(?:{re.escape(norm)}{_KAZAKH_CASE_SUFFIXES}"
            f"|{re.escape(stem)}{_LONG_CYRILLIC_NAME_ENDINGS})"
        )
    return _short_cyrillic_word_pattern(norm)


def _seeded_name_pattern(cleaned: str) -> re.Pattern[str]:
    words = _NAME_WORD_PATTERN.findall(cleaned)
    if not words:
        return re.compile(
            rf"(?<![\w\[])(?:{re.escape(cleaned)})(?![\w\]])",
            re.IGNORECASE | re.UNICODE,
        )
    flex_parts = [_seeded_word_pattern(word) for word in words]
    joined = r"[ \t\u00A0]+".join(flex_parts)
    return re.compile(rf"(?<![\w\[])(?:{joined})(?![\w\]])", re.IGNORECASE | re.UNICODE)


def _canonical_phone(raw: str) -> str | None:
    stripped = raw.strip()
    digits = re.sub(r"\D", "", stripped)
    if len(digits) == 11 and digits[0] in {"7", "8"} and digits[1] in {"3", "4", "7", "8", "9"}:
        return f"+7{digits[1:]}"
    if len(digits) == 10 and (
        digits[0] == "9"
        or digits[:3] in {"747", "750", "751", "771", "775", "776", "777", "778"}
        or digits[:2] in {"70", "76"}
        or (
            digits[0] in {"3", "4", "7", "8"}
            and re.search(r"[ \t\u00A0\u202F().\u2010-\u2015-]", stripped)
        )
    ):
        return f"+7{digits}"
    if stripped.startswith("+") and 10 <= len(digits) <= 15:
        return f"+{digits}"
    return None


def _is_birth_date_iin(raw: str) -> bool:
    digits = re.sub(r"\D", "", raw)
    if len(digits) != 12 or digits[6] not in {"3", "4", "5", "6"}:
        return False
    month = int(digits[2:4])
    day = int(digits[4:6])
    return 1 <= month <= 12 and 1 <= day <= 31


def contains_pii_tokens(text: str | None) -> bool:
    return bool(
        text
        and (
            PII_TOKEN_PATTERN.search(text)
            or IIN_TOKEN_PATTERN.search(text)
            or RAW_TECHNICAL_PLACEHOLDER_PATTERN.search(text)
        )
    )


class VoicePiiSessionVault:
    """In-memory per-call token dictionary for cascaded voice masking and TTS cleanup."""

    def __init__(
        self,
        *,
        session_salt: str,
        token_map: dict[str, str] | None = None,
        public_phones: Iterable[str] | None = None,
        public_names: Iterable[str] | None = None,
        excluded_public_phones: Iterable[str] | None = None,
    ) -> None:
        self._session_salt = session_salt
        self._token_to_value: dict[str, str] = {}
        self._phone_to_token: dict[str, str] = {}
        self._email_to_token: dict[str, str] = {}
        self._iin_to_token: dict[str, str] = {}
        self._name_patterns: list[tuple[int, re.Pattern[str], str]] = []
        self._name_pattern_keys: set[tuple[str, str]] = set()
        self._public_phones: set[str] = set()
        self._excluded_public_phones: set[str] = set()
        self._doctor_sets: list[list[frozenset[str]]] = []
        self._doctor_words: set[str] = set()
        self._doctor_display_keys: set[str] = set()
        self._patient_name_words: set[str] = set()
        self._name_to_token: dict[str, str] = {}

        self.exclude_public_phones(excluded_public_phones)
        self.register_public_phones(public_phones)
        self.register_public_names(public_names)
        self.register_token_map(token_map)

    @staticmethod
    def _normalize_allowlist_phone(raw: str) -> str | None:
        cleaned = raw.strip()
        if not cleaned:
            return None
        canonical = _canonical_phone(cleaned)
        if not canonical:
            digits = re.sub(r"\D", "", cleaned)
            if len(digits) == 10 and digits[0] in {"3", "4", "7", "8", "9"}:
                canonical = f"+7{digits}"
        return canonical

    def exclude_public_phones(self, phones: Iterable[str] | None) -> None:
        for raw in phones or ():
            if not isinstance(raw, str):
                continue
            canonical = self._normalize_allowlist_phone(raw)
            if canonical:
                self._excluded_public_phones.add(canonical)
                self._public_phones.discard(canonical)

    def register_public_phones(self, phones: Iterable[str] | None) -> None:
        for raw in phones or ():
            if not isinstance(raw, str):
                continue
            canonical = self._normalize_allowlist_phone(raw)
            if (
                canonical
                and canonical not in self._excluded_public_phones
                and canonical not in self._phone_to_token
            ):
                self._public_phones.add(canonical)

    def register_public_names(self, names: Iterable[str] | None) -> None:
        for raw in names or ():
            if not isinstance(raw, str):
                continue
            cleaned_key = " ".join(unicodedata.normalize("NFKC", raw).split()).lower()
            if cleaned_key:
                self._doctor_display_keys.add(cleaned_key)
            tokens = _ALPHA_WORD_PATTERN.findall(raw)
            if not tokens:
                continue
            term_groups: list[frozenset[str]] = []
            for token in tokens:
                norm = _normalize_word(token)
                group: set[str] = set()
                _add_word_lookup_keys(group, norm)
                term_groups.append(frozenset(group))
                if len(norm) >= 3 and norm not in _MEDICAL_AND_SIDE_EXCLUSIONS:
                    _add_word_lookup_keys(self._doctor_words, norm)
            self._doctor_sets.append(term_groups)

    def register_token_map(self, token_map: dict[str, str] | None) -> None:
        if not isinstance(token_map, dict) or not token_map:
            return
        added_name = False
        for token, original in token_map.items():
            if not isinstance(token, str) or not isinstance(original, str):
                continue
            cleaned = original.strip()
            if not cleaned:
                continue
            self._token_to_value[token] = cleaned
            if token.startswith("[PII_PHONE_"):
                canonical = _canonical_phone(cleaned)
                if canonical:
                    self._excluded_public_phones.add(canonical)
                    self._public_phones.discard(canonical)
                    self._phone_to_token[canonical] = token
            elif token.startswith("[PII_EMAIL_"):
                self._email_to_token[cleaned.lower()] = token
            elif token.startswith("[IIN_TOKEN_"):
                digits = re.sub(r"\D", "", cleaned)
                if len(digits) == 12:
                    self._iin_to_token[digits] = token
            elif token.startswith("[PII_NAME_") and len(cleaned) >= 2:
                norm = _normalize_word(cleaned)
                if norm in _MEDICAL_AND_SIDE_EXCLUSIONS:
                    continue
                self._name_to_token.setdefault(" ".join(norm.split()), token)
                for word in _ALPHA_WORD_PATTERN.findall(cleaned):
                    word_norm = _normalize_word(word)
                    if word_norm not in _MEDICAL_AND_SIDE_EXCLUSIONS:
                        _add_word_lookup_keys(self._patient_name_words, word_norm)
                key = (token, norm)
                if key not in self._name_pattern_keys:
                    self._name_pattern_keys.add(key)
                    self._name_patterns.append((len(cleaned), _seeded_name_pattern(cleaned), token))
                    added_name = True
        if added_name:
            self._name_patterns.sort(key=lambda item: -item[0])

    def token_map_snapshot(self) -> dict[str, str]:
        return dict(self._token_to_value)

    def _local_token(self, kind: str, canonical: str, hex_len: int = 8) -> str:
        raw_key = f"{self._session_salt}:{kind}:{canonical}".encode()
        digest = hashlib.sha256(raw_key).hexdigest()[:hex_len].upper()
        if kind == "IIN":
            token = f"[IIN_TOKEN_{digest}]"
        else:
            token = f"[PII_{kind}_{digest}]"
        self._token_to_value.setdefault(token, canonical)
        return token

    def mask_transcript(self, text: str) -> str:
        if not text:
            return text

        out = _IIN_PATTERN.sub(self._replace_iin, text)
        for pattern in _EXPLICIT_PHONE_PATTERNS:
            out = pattern.sub(self._replace_phone, out)
        for pattern in _LOCAL_TEN_DIGIT_PHONE_PATTERNS:
            out = pattern.sub(self._replace_local_phone, out)
        out = _BARE_GEO_TEN_DIGIT_PHONE_PATTERN.sub(self._replace_contextual_geo_phone, out)
        if "@" in out:
            out = _EMAIL_PATTERN.sub(self._replace_email, out)
        for _length, pattern, token in self._name_patterns:
            out = pattern.sub(lambda m, tok=token: self._replace_name(m, tok), out)
        return out

    def unmask_for_tts(self, text: str) -> str:
        if not text:
            return text

        out = PII_TOKEN_PATTERN.sub(lambda m: self._token_to_value.get(m.group(0), ""), text)
        out = IIN_TOKEN_PATTERN.sub(lambda m: self._token_to_value.get(m.group(0), ""), out)
        out = RAW_TECHNICAL_PLACEHOLDER_PATTERN.sub("", out)
        out = re.sub(r"[ \t]{2,}", " ", out)
        out = re.sub(r"[ \t]+([,.;:!?])", r"\1", out)
        return out

    def unmask_tool_arguments(self, value: Any) -> Any:
        """Resolve known session tokens in internal Pipecat -> Rails tool arguments."""
        if isinstance(value, str):
            if "[PII_" not in value and "[IIN_TOKEN_" not in value:
                return value
            out = PII_TOKEN_PATTERN.sub(
                lambda m: self._token_to_value.get(m.group(0), m.group(0)),
                value,
            )
            return IIN_TOKEN_PATTERN.sub(
                lambda m: self._token_to_value.get(m.group(0), m.group(0)),
                out,
            )
        if isinstance(value, list):
            return [self.unmask_tool_arguments(item) for item in value]
        if isinstance(value, dict):
            return {k: self.unmask_tool_arguments(v) for k, v in value.items()}
        return value

    def mask_tool_result(
        self,
        value: Any,
        *,
        _key: str = "",
        _patient_contact: bool = False,
        _doctor_resource: bool = False,
    ) -> Any:
        """Ensure Rails tool results returned to the LLM never expose raw PII."""
        key_lower = _key.strip().lower()
        if key_lower in _TOOL_RESULT_SKIP_MASK_KEYS:
            return value
        if isinstance(value, str):
            if (
                key_lower in _DOCTOR_ROLE_KEYS or (_doctor_resource and key_lower == "name")
            ) and self._confirmed_clinic_doctor_name(value):
                return value
            if key_lower in _PATIENT_NAME_KEYS or (
                _patient_contact and key_lower in _PATIENT_CONTAINER_NAME_KEYS
            ):
                return self._tokenize_patient_name_value(value)
            return self.mask_transcript(value)
        if isinstance(value, list):
            return [self.mask_tool_result(item) for item in value]
        if isinstance(value, dict):
            is_doctor_resource = (
                "resource_id" in value
                or "specialty" in value
                or str(value.get("kind") or "") == "resource"
            )
            result: dict[Any, Any] = {}
            for k, v in value.items():
                k_str = str(k)
                child_patient = _patient_contact or (
                    isinstance(v, dict) and k_str.strip().lower() in _PATIENT_CONTACT_CONTAINER_KEYS
                )
                result[k] = self.mask_tool_result(
                    v,
                    _key=k_str,
                    _patient_contact=child_patient,
                    _doctor_resource=is_doctor_resource,
                )
            return result
        return value

    def sanitize_llm_context(self, llm_context: Any) -> None:
        """Re-mask concatenated user/assistant/tool messages in LLMContext as defense in depth."""
        if llm_context is None or not hasattr(llm_context, "get_messages"):
            return
        for message in llm_context.get_messages():
            if not isinstance(message, dict):
                continue
            if message.get("role") not in {"assistant", "user", "tool"}:
                continue
            content = message.get("content")
            if isinstance(content, str) and content:
                masked = self.mask_transcript(content)
                if masked != content:
                    message["content"] = masked
            elif isinstance(content, list):
                for part in content:
                    text = part.get("text") if isinstance(part, dict) else None
                    if isinstance(text, str) and text:
                        masked = self.mask_transcript(text)
                        if masked != text:
                            part["text"] = masked

    def _replace_name(self, match: re.Match[str], token: str) -> str:
        matched = match.group(0)
        if _normalize_word(matched) in _MEDICAL_AND_SIDE_EXCLUSIONS:
            return matched
        pre_match = match.string[: match.start()]
        post_match = match.string[match.end() :]
        if _DOCTOR_TITLE_PRE_CONTEXT_SUFFIX.search(pre_match[-32:]):
            return matched
        if self._part_of_clinic_doctor_mention(pre_match, matched, post_match):
            return matched
        if not self._clinic_doctor_words_match(matched):
            return token
        if (
            not self._patient_name_words_overlap(matched)
            or _DOCTOR_CLINICAL_PRE_CONTEXT_SUFFIX.search(pre_match[-64:])
            or _DOCTOR_POST_CONTEXT_PREFIX.search(post_match[:48])
        ):
            return matched
        return token

    def _confirmed_clinic_doctor_name(self, value: str) -> bool:
        cleaned = " ".join(value.split())
        if (
            not cleaned
            or re.search(r"\d", cleaned)
            or "@" in cleaned
            or "[PII_" in cleaned
            or "[IIN_" in cleaned
        ):
            return False
        norm_key = " ".join(unicodedata.normalize("NFKC", cleaned).split()).lower()
        if norm_key in self._doctor_display_keys:
            return True
        words = _ALPHA_WORD_PATTERN.findall(cleaned)
        if not words:
            return False
        if len(words) == 1:
            return self._clinic_doctor_words_match(cleaned)
        return self._matches_clinic_doctor(words)

    def _tokenize_patient_name_value(self, raw_value: str) -> str:
        cleaned = " ".join(raw_value.split())
        if (
            not cleaned
            or cleaned.lower() in _IGNORED_PATIENT_NAMES
            or "[PII_" in cleaned
            or "[IIN_" in cleaned
        ):
            return raw_value
        words = _NAME_WORD_PATTERN.findall(cleaned)
        if len(words) >= 2 and re.fullmatch(
            r"[^\W\d_]+(?:-[^\W\d_]+)*(?:\s+[^\W\d_]+(?:-[^\W\d_]+)*)+",
            cleaned,
            re.UNICODE,
        ):
            tokens = [self._register_patient_name_token(w) for w in words]
            return " ".join(tokens)
        return self._register_patient_name_token(cleaned)

    def _register_patient_name_token(self, cleaned: str) -> str:
        norm = _normalize_word(cleaned)
        norm_key = " ".join(norm.split())
        token = self._name_to_token.get(norm_key)
        if token is None:
            token = self._local_token("NAME", norm_key)
            self._token_to_value[token] = cleaned
            self._name_to_token[norm_key] = token
        for word in _ALPHA_WORD_PATTERN.findall(cleaned):
            word_norm = _normalize_word(word)
            if word_norm not in _MEDICAL_AND_SIDE_EXCLUSIONS:
                _add_word_lookup_keys(self._patient_name_words, word_norm)
        key = (token, norm)
        if (
            len(cleaned) >= 2
            and norm not in _MEDICAL_AND_SIDE_EXCLUSIONS
            and key not in self._name_pattern_keys
        ):
            self._name_pattern_keys.add(key)
            self._name_patterns.append((len(cleaned), _seeded_name_pattern(cleaned), token))
            self._name_patterns.sort(key=lambda item: -item[0])
        return token

    def _matches_clinic_doctor(self, words: list[str]) -> bool:
        if not self._doctor_sets:
            return False
        norm_words = list(dict.fromkeys(_normalize_word(w) for w in words))
        if len(norm_words) < 2:
            return False
        for term_groups in self._doctor_sets:
            if len(term_groups) < 2:
                continue
            matched_groups = sum(
                1 for group in term_groups if any(_word_in_set(w, group) for w in norm_words)
            )
            if matched_groups >= 2:
                return True
        return False

    def _part_of_clinic_doctor_mention(self, pre_match: str, matched: str, post_match: str) -> bool:
        if not self._doctor_sets:
            return False
        before_chunk = _CLAUSE_SPLIT_PATTERN.split(pre_match)[-1]
        after_chunk = _CLAUSE_SPLIT_PATTERN.split(post_match)[0]
        before_words = _ALPHA_WORD_PATTERN.findall(before_chunk)[-2:]
        matched_words = _ALPHA_WORD_PATTERN.findall(matched)
        after_words = _ALPHA_WORD_PATTERN.findall(after_chunk)[:2]
        window_words = before_words + matched_words + after_words
        if not self._matches_clinic_doctor(window_words):
            return False
        doctor_matched = list(
            dict.fromkeys(
                _normalize_word(w)
                for w in window_words
                if _word_in_set(_normalize_word(w), self._doctor_words)
            )
        )
        return any(not _word_in_set(w, self._patient_name_words) for w in doctor_matched)

    def _clinic_doctor_words_match(self, text: str) -> bool:
        if not self._doctor_words:
            return False
        words = _ALPHA_WORD_PATTERN.findall(text)
        return bool(words) and all(
            _word_in_set(_normalize_word(w), self._doctor_words) for w in words
        )

    def _patient_name_words_overlap(self, text: str) -> bool:
        if not self._patient_name_words:
            return False
        words = _ALPHA_WORD_PATTERN.findall(text)
        return any(_word_in_set(_normalize_word(w), self._patient_name_words) for w in words)

    def _replace_iin(self, match: re.Match[str]) -> str:
        raw = match.group(0)
        if not _is_birth_date_iin(raw):
            return raw
        digits = re.sub(r"\D", "", raw)
        token = self._iin_to_token.get(digits)
        if token is None:
            token = self._local_token("IIN", digits, hex_len=10)
            self._iin_to_token[digits] = token
        return token

    def _replace_phone(self, match: re.Match[str]) -> str:
        raw = match.group(0)
        if not raw.lstrip().startswith("+") and _is_birth_date_iin(raw):
            return raw
        canonical = _canonical_phone(raw)
        if not canonical or canonical in self._public_phones:
            return raw
        token = self._phone_to_token.get(canonical)
        if token is None:
            token = self._local_token("PHONE", canonical)
            self._phone_to_token[canonical] = token
        return token

    def _replace_local_phone(self, match: re.Match[str]) -> str:
        raw = match.group(0)
        if not raw.lstrip().startswith("("):
            start = max(0, match.start() - _PHONE_CONTEXT_LOOKBACK_CHARS)
            if self._has_non_phone_context_prefix(match.string[start : match.start()]):
                return raw
        return self._replace_phone(match)

    @classmethod
    def _phone_context_raw_clause(cls, prefix: str) -> str:
        normalized = re.sub(r"[^\S\r\n]", " ", prefix)
        normalized = _PHONE_CONTEXT_TRAILING_COLON_NEWLINE.sub(": ", normalized)
        return re.split(r"[\r\n;!?]", normalized)[-1]

    @classmethod
    def _normalize_phone_context_clause(cls, raw_clause: str) -> str:
        collapsed = cls._collapse_safe_phone_parentheticals(raw_clause)
        return re.sub(r" {2,}", " ", cls._trim_phone_context_sentences(collapsed))

    @classmethod
    def _has_non_phone_context_prefix(cls, prefix: str) -> bool:
        raw_clause = cls._phone_context_raw_clause(prefix)
        clause = cls._normalize_phone_context_clause(raw_clause)
        if _PHONE_PURPOSE_CONTEXT_PREFIX.search(clause):
            return False
        return bool(
            _NON_PHONE_CONTEXT_PREFIX.search(raw_clause)
            or _NON_PHONE_CONTEXT_PREFIX.search(clause)
        )

    @classmethod
    def _has_phone_context_prefix(cls, prefix: str) -> bool:
        raw_clause = cls._phone_context_raw_clause(prefix)
        clause = cls._normalize_phone_context_clause(raw_clause)
        if _PHONE_PURPOSE_CONTEXT_PREFIX.search(clause):
            return True
        if _NON_PHONE_CONTEXT_PREFIX.search(raw_clause) or _NON_PHONE_CONTEXT_PREFIX.search(clause):
            return False
        return bool(_PHONE_CONTEXT_PREFIX.search(clause))

    @staticmethod
    def _collapse_safe_phone_parentheticals(text: str) -> str:
        return _PHONE_CONTEXT_SAFE_PAREN_PATTERN.sub(
            lambda m: m.group(0) if _PHONE_CONTEXT_NON_PHONE_KEYWORD.search(m.group(0)) else " ",
            text,
        )

    @staticmethod
    def _trim_phone_context_sentences(clause: str) -> str:
        if "." not in clause:
            return clause
        last_split = -1
        for m in re.finditer(r"\.", clause):
            idx = m.start()
            if not _PHONE_CONTEXT_ABBREV_END_PATTERN.search(clause[:idx]):
                last_split = idx
        return clause[last_split + 1 :] if last_split >= 0 else clause

    def _replace_contextual_geo_phone(self, match: re.Match[str]) -> str:
        raw = match.group(0)
        prefix = match.string[max(0, match.start() - _PHONE_CONTEXT_LOOKBACK_CHARS) : match.start()]
        if not self._has_phone_context_prefix(prefix):
            return raw
        canonical = f"+7{raw}"
        if canonical in self._public_phones:
            return raw
        token = self._phone_to_token.get(canonical)
        if token is None:
            token = self._local_token("PHONE", canonical)
            self._phone_to_token[canonical] = token
        return token

    def _replace_email(self, match: re.Match[str]) -> str:
        canonical = match.group(0).strip().lower()
        token = self._email_to_token.get(canonical)
        if token is None:
            token = self._local_token("EMAIL", canonical)
            self._email_to_token[canonical] = token
        return token


class CascadePiiMaskingProcessor(FrameProcessor):
    """Mask PII in cascaded STT TranscriptionFrames before user aggregation / LLM."""

    def __init__(self, vault: VoicePiiSessionVault) -> None:
        super().__init__()
        self._vault = vault

    async def process_frame(self, frame: Frame, direction: FrameDirection) -> None:
        await super().process_frame(frame, direction)
        if direction == FrameDirection.DOWNSTREAM and isinstance(frame, TranscriptionFrame):
            masked = self._vault.mask_transcript(frame.text)
            if masked != frame.text:
                frame = replace(frame, text=masked)
        await self.push_frame(frame, direction)


class CascadePiiUnmaskingProcessor(FrameProcessor):
    """Restore known session tokens and scrub unknown technical tokens before TTS."""

    def __init__(self, vault: VoicePiiSessionVault) -> None:
        super().__init__()
        self._vault = vault
        self._pending = ""

    async def process_frame(self, frame: Frame, direction: FrameDirection) -> None:
        await super().process_frame(frame, direction)
        if direction != FrameDirection.DOWNSTREAM:
            await self.push_frame(frame, direction)
            return

        if isinstance(frame, LLMTextFrame):
            combined = self._pending + frame.text
            emit, self._pending = self._split_safe_prefix(combined)
            cleaned = self._vault.unmask_for_tts(emit)
            if cleaned:
                await self.push_frame(replace(frame, text=cleaned), direction)
            return

        if isinstance(frame, TTSSpeakFrame):
            cleaned = self._vault.unmask_for_tts(frame.text)
            if cleaned != frame.text:
                frame = replace(frame, text=cleaned)
            await self.push_frame(frame, direction)
            return

        if isinstance(frame, (LLMFullResponseEndFrame, EndFrame)):
            if self._pending:
                flushed = self._vault.unmask_for_tts(self._pending)
                self._pending = ""
                if flushed:
                    await self.push_frame(LLMTextFrame(text=flushed), direction)
            await self.push_frame(frame, direction)
            return

        if isinstance(frame, InterruptionFrame):
            self._pending = ""
            await self.push_frame(frame, direction)
            return

        await self.push_frame(frame, direction)

    @staticmethod
    def _split_safe_prefix(text: str) -> tuple[str, str]:
        match = PARTIAL_TOKEN_TAIL_PATTERN.search(text)
        if match and len(match.group(0)) <= _MAX_PENDING_BUFFER_CHARS:
            return text[: match.start()], match.group(0)
        return text, ""


class CascadePiiContextRemaskingProcessor(FrameProcessor):
    """Re-mask spoken TTS/LLM text frames before LLMAssistantAggregator writes to LLMContext.

    Pipecat's ``TTSService`` emits ``TTSTextFrame`` downstream to ``transport.output()``
    and then ``LLMAssistantAggregator`` (which is a terminal sink for ``TextFrame``).
    Placing this processor immediately before ``LLMAssistantAggregator`` ensures TTS
    speaks real caller names while ``LLMContext`` stores strictly ``[PII_...]`` tokens.
    """

    def __init__(self, vault: VoicePiiSessionVault) -> None:
        super().__init__()
        self._vault = vault

    async def process_frame(self, frame: Frame, direction: FrameDirection) -> None:
        await super().process_frame(frame, direction)
        if (
            direction == FrameDirection.DOWNSTREAM
            and isinstance(frame, TextFrame)
            and not isinstance(
                frame,
                (
                    TranscriptionFrame,
                    TranslationFrame,
                    InterimTranscriptionFrame,
                    EagerTranscriptionFrame,
                ),
            )
            and frame.append_to_context
        ):
            frame = self._remask_text_frame(frame)
        await self.push_frame(frame, direction)

    def _remask_text_frame(self, frame: TextFrame) -> TextFrame:
        masked_text = self._vault.mask_transcript(frame.text)
        masked_raw: str | None = None
        raw_changed = False
        if isinstance(frame, AggregatedTextFrame) and frame.raw_text:
            masked_raw = self._vault.mask_transcript(frame.raw_text)
            raw_changed = masked_raw != frame.raw_text
        if masked_text == frame.text and not raw_changed:
            return frame

        updates: dict[str, Any] = {"text": masked_text}
        if isinstance(frame, AggregatedTextFrame) and raw_changed:
            updates["raw_text"] = masked_raw
        cloned = replace(frame, **updates)
        cloned.append_to_context = frame.append_to_context
        cloned.includes_inter_frame_spaces = frame.includes_inter_frame_spaces
        cloned.skip_tts = frame.skip_tts
        cloned.pts = frame.pts
        if isinstance(frame, AggregatedTextFrame) and isinstance(cloned, AggregatedTextFrame):
            cloned.will_be_spoken = frame.will_be_spoken
        return cloned
