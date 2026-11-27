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
import json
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
_PHONE_CONTEXT_LOOKBACK_CHARS = 260
_PHONE_CONTEXT_TRAILING_COLON_NEWLINE = re.compile(
    r': *(?:\r?\n) *(?=(?:["\x27«“„‘‚‹(\[] *){0,2}\Z)'
)
_PHONE_CONTEXT_OPEN_WRAPPER = r'(?:["\x27«“„‘‚‹(\[]\s*){0,2}'
_PHONE_CONTEXT_CLOSE_WRAPPER = r'["\x27»”’›]?'
_PHONE_CONTEXT_SAFE_PAREN_PATTERN = re.compile(
    r"\([а-яёәіңғүұқөһa-z0-9 ,./№#'\u2019—–-]{1,100}\)",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_CONTEXT_PURPOSE_PAREN_PATTERN = re.compile(
    r"\A\(\s*(?:"
    r"(?:[а-яёәіңғүұқөһa-z0-9'\u2019-]+\.?(?:\s*,\s*|\s+)){0,3}"
    r"(?:для|по|о|об|про|насч[её]т|касательно|относительно|при|чтобы|на\s+случай|"
    r"уточнени[ея]|сверк[аи]|проверк[аи]|подтверждени[ея]|вопрос(?:ы|ов|ам)?|"
    r"for|about|regarding|concerning|on|to|verifying|checking|confirming)\s+.*|"
    r".*\s+(?:бойынша|үшін|туралы)"
    r")\s*\)\Z",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_CONTEXT_TRAILING_PURPOSE_PAREN_PATTERN = re.compile(
    r"\A\([^)]*(?:\s*[—–-]\s*|\s+)"
    r"(?:уточнение|сверка|проверка|вопросы|verification|check|checking)\s*\)\Z",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_CONTEXT_ABBREV_END_PATTERN = re.compile(
    r"(?:\A|[\W\d_])(?:тел|tel|no|nr|num|ref|doc|ext|доп|конт|моб|раб|дом|гор)\Z",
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
    r"заказ|заказа|заказу|договор|договора|договору|сч[её]т|сч[её]та|сч[её]ту|артикул|артикула|артикулу|промокод|промокода|"
    r"пин-?код|пин-?кода|штрих-?код|штрих-?кода|код|кода|коду|инвойс|инвойса|инвойсу|документ|документа|документу|"
    r"талон|талона|талону|полис|полиса|полису|квитанция|квитанции|накладная|накладной|заявка|заявки|заявке|обращение|обращения|обращению|"
    r"карта|карты|карте|бронь|брони|бронирования|билет|билета|билету|чек|чека|чеку|акт|акта|акту|посылка|посылки|отправление|отправления|"
    r"лицевого|иин|жсн|инн|бин|снилс|"
    r"order|contract|invoice|article|sku|code|ticket|policy|tracking|receipt|iin|bin|"
    r"тапсырыс|шарт|шот|түбіртек)"
    r"(?:[\s:;,—–)-]|\Z))[а-яёәіңғүұқөһa-z'\u2019-]{1,24}\.?"
)
_PHONE_CONTEXT_SLOT_INDEX = r"(?:\s*(?:№|#)\s*\d{1,2})"
_PHONE_CONTEXT_MODIFIERS = (
    rf"(?:(?:\s*[:—–-])?(?:{_PHONE_CONTEXT_SLOT_INDEX}|\s+{_PHONE_CONTEXT_MODIFIER_WORD}){{1,8}})?"
)
_NON_PHONE_CONTEXT_PREFIX = re.compile(
    r"(?:\A|[\W\d_])"
    r"(?:"
    r"номер(?:а|у|ом)?\s+(?:записи|документа)|"
    r"трек-?номер(?:а|у|ом)?(?:\s*(?:№|#|(?<![^\W\d_])no\.))?|"
    r"(?:номер(?:а|у|ом)?\s+)?"
    r"(?:заказа|договора|сч[её]та|заявки|обращения|талона|полиса|карты|квитанции|артикула(?:\s+товара)?|"
    r"накладной|посылки|отправления|брони(?:рования)?|билета|чека|акта|инвойса|документа|лицевого\s+сч[её]та|"
    r"промокода|пин-?кода|штрих-?кода|"
    r"кода(?:\s+(?:подтверждения|проверки|доступа|заказа|товара|активации|брони|записи|клиента|пациента|(?:из\s+)?(?:смс|sms)))?)|"
    r"(?:заказ|договор|сч[её]т|заявка|талон|полис|карта|квитанция|накладная|посылка|бронь|билет|чек|акт|инвойс|документ|"
    r"артикул(?:\s+товара)?|промокод|пин-?код|штрих-?код|иин|жсн|инн|бин|снилс|"
    r"код(?:\s+(?:подтверждения|проверки|доступа|заказа|товара|активации|брони|записи|клиента|пациента|(?:из\s+)?(?:смс|sms)))?)"
    r"(?:\s*(?:№|#|(?<![^\W\d_])no\.))?|"
    r"(?:заказу|договору|сч[её]ту|заявке|обращению|талону|полису|карте|квитанции|артикулу|"
    r"накладной|посылке|отправлению|брони(?:рованию)?|билету|чеку|акту|инвойсу|коду|документу)"
    r"\s*(?:№|#|(?<![^\W\d_])no\.)|"
    r"(?:order|contract|invoice|account|ticket|booking|policy|card|tracking|receipt|reference|case|claim|document|doc|article|id)"
    r"\s+(?:number|no\.?|#|id)|"
    r"(?:order|contract|invoice|ticket|booking|policy|tracking|receipt|reference|article)\s*(?:no\.?|#)|"
    r"(?:order|article|sku|iin|bin)|"
    r"(?:(?:confirmation|verification|access|order|promo|sms|pin)\s+)?code|"
    r"(?:тапсырыс|шарт|шот|өтінім|талон|полис|карта|түбіртек|бронь|билет|чек)\s+нөмір(?:і|ім|іңіз)?|"
    r"тапсырыс|"
    r"артикул(?:ы)?|"
    r"(?:(?:растау|тапсырыс)\s+)?код(?:ы)?"
    r")(?:\s+(?:is|are|was|это))?"
    rf"{_PHONE_CONTEXT_CLOSE_WRAPPER}[\s:;,—–№#)-]{{0,6}}{_PHONE_CONTEXT_OPEN_WRAPPER}\Z",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_PURPOSE_TAIL_TOKEN = (
    r"(?:(?:№|#)[0-9а-яёәіңғүұқөһa-z-]{1,20}(?:\.[0-9]{1,8})?|№|#|no\.|"
    r"[а-яёәіңғүұқөһa-z0-9](?:[а-яёәіңғүұқөһa-z0-9'\u2019-]{0,22}[а-яёәіңғүұқөһa-z0-9])?(?:\.[0-9]{1,8})?)"
)
_PHONE_PURPOSE_TAIL_SEP = r"(?:\s*[,/&()—–\"«»“”„‘’‚‹›][\s(),/&—–\"«»“”„‘’‚‹›]*|\s+|(?=[№#]))"
_PHONE_PURPOSE_CONTEXT_PREFIX = re.compile(
    r"(?:\A|[\W\d_])"
    r"(?:"
    r"телефон(?:а|у|е|ом|ы|ым|ына|ыңыз|ға)?|"
    r"(?:тел|tel)\.?|"
    r"(?:моб|гор|раб|дом|конт)\.(?:\s+(?:тел\.?|телефон[а-яёәіңғүұқөһ]*|номер[а-яёәіңғүұқөһ]*))?|"
    r"(?:мой|наш|ваш|по|телефонн(?:ый|ого|ому)|сотов(?:ый|ого|ому)|мобильн(?:ый|ого|ому)|городск(?:ой|ого|ому)|"
    r"стационарн(?:ый|ого|ому)|домашн(?:ий|его|ему)|рабоч(?:ий|его|ему)|контактн(?:ый|ого|ому)|личн(?:ый|ого|ому)|"
    r"основн(?:ой|ого|ому)|прям(?:ой|ого|ому)|запасн(?:ой|ого|ому)|экстренн(?:ый|ого|ому)|резервн(?:ый|ого|ому)|"
    r"дополнительн(?:ый|ого|ому))"
    r"\s+(?:номер(?:а|у|ом)?|телефон(?:а|у|е|ом|ы)?)|"
    r"сотов(?:ый|ого|ому)|мобильн(?:ый|ого|ому)|городск(?:ой|ого|ому)|стационарн(?:ый|ого|ому)|"
    r"домашн(?:ий|его|ему)|рабоч(?:ий|его|ему)|"
    r"номер(?:а|у|ом)?\s+(?:телефона|сотового|мобильного|городского|стационарного|домашнего|рабочего|личного|"
    r"основного|прямого|запасного|резервного|экстренного|дополнительного|ватсап[ае]?|вотсап[ае]?|whatsapp|"
    r"для\s+(?:(?:обратн(?:ой|ого)|экстренн(?:ой|ого))\s+)?(?:связи|звонка|записи|перезвона)|"
    r"(?:обратн(?:ой|ого)|экстренн(?:ой|ого))\s+связи|"
    r"мамы|матери|папы|отца|реб[её]нка|сына|дочери|жены|супруги|мужа|супруга|"
    r"родственника|родителя|родителей|опекуна|представителя|абонента|клиента|пациента)|"
    r"для\s+(?:(?:обратн(?:ой|ого)|экстренн(?:ой|ого))\s+)?(?:связи|звонка|записи|перезвона)|"
    r"контакт(?:а|ы|ов|ный|ного)?|"
    r"(?:пере|по)?звон(?:ите|ить|и|ок)?(?:\s+(?:пожалуйста|мне|нам))?|"
    r"набер(?:ите|и)(?:\s+(?:пожалуйста|мне|нам))?|"
    r"ватсап[ае]?|вотсап[ае]?|whatsapp|"
    r"(?:(?:mobile|cell|contact|work|home|office|callback|emergency|personal|backup|additional|direct|fixed|city|local)\s+)?"
    r"(?:(?:tele)?phone|cellphone|landline|(?:land|fixed|direct|phone|contact)\s+line|contact)(?:\s+number)?|"
    r"(?:mobile|cell|landline|contact|callback|emergency|work|home|office|personal|backup|additional|"
    r"direct|fixed|city|local|my|our|your)\s+number|"
    r"number\s+for\s+(?:(?:emergency\s+)?contact|callback|calls?|reaching)|"
    r"for\s+(?:(?:emergency\s+)?contact|callback|calls?|reaching)|"
    r"mobile|cell|landline|cellphone|callback|"
    r"call(?:\s+(?:me|us))?(?:\s+back)?|"
    r"reach(?:\s+(?:me|us))?|"
    r"(?:(?:шұғыл\s+)?байланыс(?:\s+үшін)?|ұялы|қалалық|стационарлық|үй|жұмыс|жеке|қосымша|"
    r"негізгі|резервтік|тікелей|менің|біздің|сіздің)"
    r"\s+(?:нөмір(?:ім|і|іңіз|іне|ге)?|телефон(?:ым|ы|ына|ыңыз|ға)?)|"
    r"байланыс(?:\s+үшін)?|"
    r"нөмір(?:ім|іңіз)|"
    r"қалалық|ұялы|стационарлық|"
    r"қоңырау(?:\s+шал(?:ыңыз|саңыз|у))?|"
    r"хабарлас(?:у|ыңыз)"
    r")"
    rf"(?:{_PHONE_CONTEXT_SLOT_INDEX}|\s+{_PHONE_CONTEXT_MODIFIER_WORD}){{0,6}}"
    r"(?:"
    r"(?:\s*[:,—–-]\s*|\s+)"
    r"(?:для(?:\s+того,?\s*чтобы)?|чтобы|на\s+случай|"
    r"по|о|об|про|насч[её]т|касательно|относительно|при|"
    r"уточнени[ея]|сверк[аи]|проверк[аи]|подтверждени[ея]|вопрос(?:ы|ов|ам)?|"
    r"for|about|regarding|concerning|on|to|verifying|checking|confirming|"
    r"in\s+case\s+of|related\s+to|with\s+regard\s+to)"
    rf"\s+(?:[(\"«“„‘‚‹]\s*)?{_PHONE_PURPOSE_TAIL_TOKEN}(?:{_PHONE_PURPOSE_TAIL_SEP}{_PHONE_PURPOSE_TAIL_TOKEN}){{0,29}}|"
    r"(?:\s*[:,—–-]\s*|\s+)"
    rf"(?:[(\"«“„‘‚‹]\s*)?{_PHONE_PURPOSE_TAIL_TOKEN}(?:{_PHONE_PURPOSE_TAIL_SEP}{_PHONE_PURPOSE_TAIL_TOKEN}){{0,24}}"
    r"\s*(?:[)\"»”’›]\s*)?(?:бойынша|үшін|туралы|арналған|тексеруге|растауға|нақтылауға)"
    r")"
    rf"[\s:;,—–\"'»”’›)-]{{1,6}}{_PHONE_CONTEXT_OPEN_WRAPPER}\Z",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_PURPOSE_GENERIC_CONTACT_SIBLING = re.compile(
    r"(?:"
    r"для\s+(?:(?:обратн(?:ой|ого)|экстренн(?:ой|ого))\s+)?(?:связи|звонка|записи|перезвона)|"
    r"for\s+(?:(?:emergency\s+)?contact|callback|calls?|reaching)|"
    r"байланыс(?:\s+үшін)?"
    r")"
    r"(?:\s*,\s*|\s+(?:и|а|но|либо|and|or|және|мен)\s+)",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_PURPOSE_CLAUSE_SIBLING_BOUNDARY = re.compile(
    r"\s*(?:,|—|–)\s*"
    r"(?:(?:и|а|но|затем|потом|далее|дальше|теперь|сейчас|также|дополнительно|после\s+этого|после\s+чего|"
    r"and|but|then|next|now|also|after\s+that|afterwards?|"
    r"by\s+the\s+way|btw|кстати|а\s+ещ[её]|айта\s+кетейін|"
    r"содан\s+кейін|одан\s+кейін|кейін|сосын|енді|қазір)(?:\s*,\s*|\s+)){0,2}",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_PURPOSE_SIBLING_LEADING_PREFIX = re.compile(
    r"\A(?:(?:ваш|свой|наш|мой|его|е[её]|их|your|the|my|our|сіздің)\s+|(?:№|#)\s*)+",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_PURPOSE_SIBLING_FIELD_START = re.compile(
    r"\A"
    r"(?:(?:ваш|свой|наш|мой|его|е[её]|их|your|the|my|our|сіздің)\s+)?"
    r"(?:"
    r"(?:номер\s+|(?:№|#)\s*)(?:заказа|договора|сч[её]та|заявки|обращения|талона|полиса|карты|квитанции|артикула|"
    r"накладной|посылки|отправления|брони(?:рования)?|билета|чека|акта|инвойса|лицевого|кода)|"
    r"(?:заказ|договор|сч[её]т|заявка|талон|полис|карта|квитанция|накладная|посылка|бронь|билет|чек|акт|инвойс|"
    r"артикул|промокод|пин-?код|штрих-?код|иин|жсн|инн|бин|снилс|код)(?:\s|\Z|[:;,—–№#-])|"
    r"(?:order|contract|invoice|account|ticket|booking|policy|card|tracking|receipt|reference|case|claim|"
    r"document|doc|article|sku|iin|bin|code|confirmation|verification|access|promo|sms|pin)(?:\s|\Z|[:;,—–№#-])|"
    r"(?:тапсырыс|шарт|шот|өтінім|талон|полис|карта|түбіртек|бронь|билет|чек|артикул|растау|код)(?:\s|\Z|[:;,—–№#-])"
    r")",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_PURPOSE_SEQUENCER_SHIFT = re.compile(
    r"(?:\s*(?:,|—|–)\s*|\s+(?:и|а|но|and|but|және|мен)\s+)"
    r"(?:(?:и|а|но|and|but|және|мен)(?:\s*,\s*|\s+))?"
    r"(?:затем|потом|далее|дальше|теперь|сейчас|после\s+этого|после\s+чего|при\s+этом|"
    r"then|after\s+that|afterwards?|next|now|right\s+now|"
    r"содан\s+кейін|одан\s+кейін|кейін|сосын|сонан\s+соң|одан\s+соң|сонымен\s+қатар|енді|қазір)"
    r"(?:\s*(?:,|—|–)\s*|\s+)",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_REINTRO_KEYWORD = re.compile(
    r"(?:\A|[\W\d_])"
    r"(?:телефон[а-яёәіңғүұқөһ]*|(?:тел|tel)\.|phone|landline|(?:land|fixed|direct)\s+line|"
    r"cell(?:phone)?|mobile|звон[а-яёәіңғүұқөһ]*|набер[а-яёәіңғүұқөһ]*|"
    r"стационарн[а-яёәіңғүұқөһ]*|городск[а-яёәіңғүұқөһ]*|сотов[а-яёәіңғүұқөһ]*|мобильн[а-яёәіңғүұқөһ]*|"
    r"байланыс[а-яёәіңғүұқөһ]*|қоңырау|номер\s+телефона)",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_PURPOSE_DIRECTIVE_SHIFT = re.compile(
    r"(?:\s*(?:,|—|–)\s*|\s+(?:и|а|но|and|but|және|мен)\s+)"
    r"(?:(?:и|а|но|затем|потом|далее|дальше|теперь|сейчас|после\s+этого|после\s+чего|при\s+этом|"
    r"также|дополнительно|пожалуйста|сразу|обязательно|заранее|предварительно|сначала|"
    r"and|then|next|now|right\s+now|after\s+that|afterwards?|also|please|first|finally|"
    r"содан\s+кейін|одан\s+кейін|кейін|сосын|сонан\s+соң|одан\s+соң|"
    r"сонымен\s+қатар|енді|қазір)(?:\s*,\s*|\s+)){0,3}"
    r"(?:(?:оператору|менеджеру|специалисту|администратору|сотруднику|нам|мне)\s+)?"
    r"(?:назовите|назвать|назвав|укажите|указать|указав|сообщите|сообщить|сообщив|"
    r"скажите|сказать|сказав|покажите|показать|прочитайте|прочитать|перечислите|найдите|"
    r"продиктуйте|продиктовать|введите|ввести|введя|пришлите|прислать|отправьте|отправить|"
    r"передайте|передать|напишите|написать|запишите|подготовьте|приготовьте|проверьте|сверьте|"
    r"возьмите|используйте|используя|подтвердите|уточните|озвучьте|прикрепите|добавьте|"
    r"впишите|вбейте|нужен|понадобится|потребуется|"
    r"provide|give|enter|state|send|share|tell|mention|specify|confirm|check|verify|"
    r"submit|input|type|write|use|quote|reference(?!\s+(?:(?:codes?|numbers?|ids?)\b|no\.?(?![^\W\d_])))|"
    r"prepare|need|include|attach|say|read(?:\s+(?:out|back|aloud))?|"
    r"айтыңыз|көрсетіңіз|енгізіңіз|жіберіңіз|жазыңыз|беріңіз|растаңыз|тексеріңіз|қажет|керек)\s+",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_PURPOSE_KK_DIRECTIVE_END = re.compile(
    r"(?:айтыңыз|көрсетіңіз|енгізіңіз|жіберіңіз|жазыңыз|беріңіз|растаңыз|тексеріңіз)"
    rf"[\s:;,—–\"'»”’›)-]{{0,6}}{_PHONE_CONTEXT_OPEN_WRAPPER}\Z",
    re.IGNORECASE | re.UNICODE,
)
_PHONE_PURPOSE_TRAILING_BARE_NUMBER_SIGN = re.compile(
    rf"(?:№|#|(?<![^\W\d_])no\.)[\s:;,—–\"'»”’›)-]{{0,6}}{_PHONE_CONTEXT_OPEN_WRAPPER}\Z",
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
    r"стационарн(?:ый|ого|ому)|домашн(?:ий|его|ему)|рабоч(?:ий|его|ему)|контактн(?:ый|ого|ому)|личн(?:ый|ого|ому)|"
    r"основн(?:ой|ого|ому)|прям(?:ой|ого|ому)|запасн(?:ой|ого|ому)|экстренн(?:ый|ого|ому)|резервн(?:ый|ого|ому)|"
    rf"дополнительн(?:ый|ого|ому))\s+номер(?:а|у|ом)?{_PHONE_CONTEXT_MODIFIERS}|"
    r"номер(?:а|у|ом)?\s+(?:"
    r"(?:телефона|сотового|мобильного|городского|стационарного|домашнего|рабочего|личного|основного|прямого|"
    rf"запасного|резервного|экстренного|дополнительного|ватсап[ае]?|вотсап[ае]?|whatsapp){_PHONE_CONTEXT_MODIFIERS}|"
    rf"(?:для\s+(?:(?:обратн(?:ой|ого)|экстренн(?:ой|ого))\s+)?(?:связи|звонка|записи|перезвона)|(?:обратн(?:ой|ого)|экстренн(?:ой|ого))\s+связи){_PHONE_CONTEXT_MODIFIERS}|"
    r"(?:мамы|матери|папы|отца|реб[её]нка|сына|дочери|жены|супруги|мужа|супруга|"
    rf"родственника|родителя|родителей|опекуна|представителя|абонента|клиента|пациента){_PHONE_CONTEXT_MODIFIERS}"
    r")|"
    rf"для\s+(?:(?:обратн(?:ой|ого)|экстренн(?:ой|ого))\s+)?(?:связи|звонка|записи|перезвона){_PHONE_CONTEXT_MODIFIERS}|"
    r"(?:phone|mobile|cell|landline|contact|telephone|callback|emergency|work|home|office|personal|backup|additional|"
    r"direct|fixed|city|local|my|our|your)"
    rf"\s+number{_PHONE_CONTEXT_MODIFIERS}|"
    rf"number\s+for\s+(?:(?:emergency\s+)?contact|callback|calls?|reaching){_PHONE_CONTEXT_MODIFIERS}|"
    rf"for\s+(?:(?:emergency\s+)?contact|callback|calls?|reaching){_PHONE_CONTEXT_MODIFIERS}|"
    rf"тел{_PHONE_CONTEXT_MODIFIERS}|"
    rf"телефон(?:а|у|е|ом|ы|ым|ына|ыңыз|ға)?{_PHONE_CONTEXT_MODIFIERS}|"
    r"(?:(?:шұғыл\s+)?байланыс(?:\s+үшін)?|ұялы|қалалық|стационарлық|үй|жұмыс|жеке|қосымша|"
    r"негізгі|резервтік|тікелей|менің|біздің|сіздің)"
    rf"\s+(?:нөмір(?:ім|і|іңіз|іне|ге)?|телефон(?:ым|ы|ына|ыңыз|ға)?){_PHONE_CONTEXT_MODIFIERS}|"
    r"байланыс(?:\s+үшін)?|"
    r"нөмір(?:ім|іңіз)|"
    r"қалалық|ұялы|стационарлық|"
    r"хабарлас(?:у|ыңыз)|"
    r"(?:сотов(?:ый|ого)|мобильн(?:ый|ого)|городск(?:ой|ого)|стационарн(?:ый|ого)|домашн(?:ий|его)|"
    r"рабоч(?:ий|его)|контактн(?:ый|ого)|запасн(?:ой|ого)|экстренн(?:ый|ого)|"
    r"резервн(?:ый|ого)|дополнительн(?:ый|ого))"
    r"(?:\s+телефон(?:а|у|е)?)?"
    rf"(?:\s+для\s+(?:(?:обратн(?:ой|ого)|экстренн(?:ой|ого))\s+)?(?:связи|звонка|записи|перезвона){_PHONE_CONTEXT_MODIFIERS})?|"
    rf"контакт(?:а|ы|ов|ный|ного)?{_PHONE_CONTEXT_MODIFIERS}|"
    rf"(?:ватсап[ае]?|вотсап[ае]?|whatsapp){_PHONE_CONTEXT_MODIFIERS}|wa|"
    r"(?:(?:mobile|cell|contact|work|home|office|callback|emergency|personal|backup|additional|direct|fixed|city|local)\s+)?"
    rf"(?:(?:tele)?phone|cellphone|landline|(?:land|fixed|direct|phone|contact)\s+line){_PHONE_CONTEXT_MODIFIERS}|"
    rf"(?:(?:emergency|work|home|personal|backup)\s+)?contact{_PHONE_CONTEXT_MODIFIERS}|"
    r"tel|mobile|cell|landline|cellphone|callback"
    rf"){_PHONE_CONTEXT_CLOSE_WRAPPER}(?:\s*(?:№|#|(?<![^\W\d_])no\.)[\s:;,—–-]{{0,6}}|[\s:;,—–-]{{1,6}}){_PHONE_CONTEXT_OPEN_WRAPPER}|"
    rf"(?:тел|tel|моб|гор|раб|дом|конт)\.{_PHONE_CONTEXT_MODIFIERS}{_PHONE_CONTEXT_CLOSE_WRAPPER}"
    rf"(?:\s*(?:№|#|(?<![^\W\d_])no\.))?[\s:;,—–-]{{0,6}}{_PHONE_CONTEXT_OPEN_WRAPPER}"
    r")\Z",
    re.IGNORECASE | re.UNICODE,
)
_EMAIL_PATTERN = re.compile(
    r"(?<![A-Za-z0-9_%+-])[A-Za-z0-9_%+-][A-Za-z0-9._%+-]*@"
    r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}(?![A-Za-z0-9_%+-]|\.[A-Za-z0-9])"
)
_SIP_URI_HOST_PATTERN = re.compile(
    r"(?<![A-Za-z0-9_%+-])(sips?:)("
    r"(?:\[PII_PHONE_[0-9A-F]{8}\]|[A-Za-z0-9_%+-][A-Za-z0-9._!~*'()&=$+,\-;?/%]*)"
    r"@(?:"
    r"(?:\d{1,3}\.){3}\d{1,3}|"
    r"\[[0-9A-Fa-f:]+\]|"
    r"[A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?)*"
    r")(?::\d{1,5})?)"
    r"(?![A-Za-z0-9_%+-]|\.[A-Za-z0-9])",
    re.IGNORECASE,
)
_SIP_SCHEME_CHECK = re.compile(r"sips?:", re.IGNORECASE)
_EXISTING_NAME_FIELD_TOKEN_PATTERN = re.compile(
    r"\[(?:PII_(?:NAME|PHONE|EMAIL)_[0-9A-F]{8}|IIN_TOKEN_[0-9A-F]{10}|(?:PII|IIN|NAME|PHONE|EMAIL)_[A-Z0-9_]+)\]"
)
_EXISTING_NAME_FIELD_TOKEN_SPLIT_PATTERN = re.compile(
    r"(\[(?:PII_(?:NAME|PHONE|EMAIL)_[0-9A-F]{8}|IIN_TOKEN_[0-9A-F]{10}|(?:PII|IIN|NAME|PHONE|EMAIL)_[A-Z0-9_]+)\])"
)
_NAME_FIELD_TOKEN_ONLY_STRIP_PATTERN = re.compile(r"[\s,;:.()\-–—/]+")
_NAME_SEGMENT_EDGES_PATTERN = re.compile(
    r"\A([\s,;:.()\-–—/]*)(.*?)([\s,;:.()\-–—/]*)\Z",
    re.DOTALL,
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
    r")\s+\Z|"
    r'"(?:specialist|specialist_name|doctor|doctor_name|resource_name|physician|physician_name)"\s*:\s*"\Z',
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
        "id",
        "message_id",
        "conversation_id",
        "contact_id",
        "deal_id",
        "appointment_id",
    }
)
_SIP_AOR_VALUE_PATTERN = re.compile(
    r"\Asips?:[A-Za-z0-9._!~*'()&=$+,\-;?/%]+@"
    r"(?:[A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?)*"
    r"|\[[0-9A-Fa-f:]+\])(?::\d{1,5})?\Z",
    re.IGNORECASE,
)
_CHAT_MESSAGE_ROLES: frozenset[str] = frozenset({"user", "assistant", "system", "tool"})
_ENTITY_CLASSIFIER_KEYS: tuple[str, ...] = ("kind", "type", "entity_type", "role")
_NAME_HSPACE = r"[ \t\u00A0\u2000-\u200A\u202F\u205F\u3000]"
_NAME_TOKEN_SEPARATOR = rf"(?:{_NAME_HSPACE}*,{_NAME_HSPACE}*|{_NAME_HSPACE}+)"
_MAX_EMBEDDED_JSON_SCAN_ATTEMPTS = 64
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
        "customer_name",
        "display_full_name",
        "client_first_name",
        "client_last_name",
        "client_middle_name",
        "client_patronymic",
        "patient_first_name",
        "patient_last_name",
        "patient_middle_name",
        "patient_patronymic",
        "contact_first_name",
        "contact_last_name",
        "contact_middle_name",
        "contact_patronymic",
    }
)
_PATIENT_CONTACT_CONTAINER_KEYS: frozenset[str] = frozenset(
    {
        "contact",
        "contacts",
        "patient",
        "patients",
        "patient_contact",
        "patient_contacts",
        "client",
        "clients",
        "customer",
        "customers",
    }
)
_PATIENT_CONTAINER_NESTED_DATA_KEYS: frozenset[str] = frozenset(
    {"data", "profile", "attributes", "details", "info", "person", "metadata"}
)
_PATIENT_REF_PREFIXES: tuple[str, ...] = ("contact:", "patient:", "client:", "customer:")
_PATIENT_CONTAINER_NAME_KEYS: frozenset[str] = frozenset(
    {"name", "first_name", "last_name", "middle_name", "patronymic", "full_name"}
)
_SENSITIVE_PHONE_KEYS: frozenset[str] = frozenset(
    {
        "phone",
        "phone_number",
        "client_phone",
        "patient_phone",
        "contact_phone",
        "customer_phone",
        "client_phone_number",
        "patient_phone_number",
        "contact_phone_number",
        "customer_phone_number",
        "caller_number",
        "from_number",
        "to_number",
        "mobile",
        "mobile_phone",
        "mobile_number",
        "cell",
        "cell_phone",
        "tel",
        "telephone",
        "telephone_number",
        "whatsapp",
        "whatsapp_phone",
        "whatsapp_number",
    }
)
_PATIENT_SCOPED_PHONE_KEYS: frozenset[str] = frozenset(
    {
        "client_phone",
        "patient_phone",
        "contact_phone",
        "customer_phone",
        "client_phone_number",
        "patient_phone_number",
        "contact_phone_number",
        "customer_phone_number",
        "caller_number",
    }
)
_JSON_STRING_ESCAPE_PATTERN = re.compile(
    r'\\(?:u([dD][89aAbB][0-9a-fA-F]{2})\\u([dD][c-fC-F][0-9a-fA-F]{2})'
    r'|u([0-9a-fA-F]{4})|(["\\/bfnrt]))'
)
_JSON_UNESCAPE_MAP = {"b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
_SURROGATE_CHAR_PATTERN = re.compile(r"[\ud800-\udfff]")
_JSON_CTX_OPEN_RE = re.compile(r"[{[]")
_JSON_CTX_TOKEN_RE = re.compile(r'["{}\[\],]')
_TRUNCATED_VAL_STOP_RE = re.compile(r'["\\\r\n]')
_TRUNCATED_ROLES_TOKEN_RE = re.compile(r'["{}\[\]]')
_PURE_PHONE_VALUE_RE = re.compile(r"^[\s+\d().\u00A0\u202F\u2010-\u2015-]+[,;/]?$")


def _sanitize_surrogates(text: str) -> str:
    if not text or text.isascii():
        return text
    return _SURROGATE_CHAR_PATTERN.sub("\ufffd", text)


def _contains_surrogate(value: Any) -> bool:
    if isinstance(value, str):
        return not value.isascii() and bool(_SURROGATE_CHAR_PATTERN.search(value))
    if isinstance(value, list):
        return any(_contains_surrogate(item) for item in value)
    if isinstance(value, dict):
        return any(_contains_surrogate(k) or _contains_surrogate(v) for k, v in value.items())
    return False
_PATIENT_CONTACT_ENTITY_INDICATOR_KEYS: frozenset[str] = frozenset(
    {
        "contact_id",
        "patient_id",
        "patient_contact_id",
        "client_id",
        "customer_id",
        "lead_id",
        "subscriber_id",
        "phone_number",
        "client_phone",
        "patient_phone",
        "contact_phone",
        "caller_number",
        "client_email",
        "patient_email",
        "contact_email",
        "iin",
        "medelement_iin",
        "client_identifier",
        "birth_date",
        "date_of_birth",
        "dob",
        "first_name",
        "last_name",
        "middle_name",
        "patronymic",
        "full_name",
        "client_name",
        "patient_name",
        "contact_name",
        "display_full_name",
        "customer_name",
    }
)
_GENERIC_PERSON_NAME_INDICATOR_KEYS: frozenset[str] = frozenset(
    {"first_name", "last_name", "middle_name", "patronymic", "full_name"}
)
_STRICT_PATIENT_CONTACT_INDICATOR_KEYS: frozenset[str] = (
    _PATIENT_CONTACT_ENTITY_INDICATOR_KEYS - _GENERIC_PERSON_NAME_INDICATOR_KEYS
)
_TRUNCATED_JSON_NAME_FIELD_PATTERN = re.compile(
    r'"(name|first_name|last_name|middle_name|patronymic|full_name)"\s*:\s*"([^"\\…\r\n]{2,120})(["…])?',
    re.IGNORECASE,
)
_DOCTOR_RESOURCE_CONTAINER_KEYS: frozenset[str] = frozenset(
    {
        "resource",
        "resources",
        "specialist",
        "specialists",
        "doctor",
        "doctors",
        "physician",
        "physicians",
    }
)
_DOCTOR_RESOURCE_NESTED_WRAPPER_KEYS: frozenset[str] = frozenset(
    {
        "items",
        "data",
        "results",
        "list",
        "records",
        "entries",
        "rows",
        "nodes",
        "values",
        "resource",
        "resources",
        "specialist",
        "specialists",
        "doctor",
        "doctors",
        "physician",
        "physicians",
    }
)
_PATIENT_ENTITY_KIND_VALUES: frozenset[str] = frozenset(
    {"contact", "patient", "client", "customer", "caller", "user", "subscriber"}
)
_NON_RESOURCE_KIND_VALUES: frozenset[str] = frozenset(
    {
        "contact", "patient", "client", "customer",
        "caller", "user", "subscriber", "appointment", "lead",
    }
)
_DOCTOR_ENTITY_KIND_VALUES: frozenset[str] = frozenset(
    {"resource", "doctor", "specialist", "physician"}
)
_PATIENT_OR_CONTACT_INDICATOR_KEYS: frozenset[str] = frozenset(
    {
        "contact_id",
        "patient_id",
        "patient_contact_id",
        "client_id",
        "customer_id",
        "lead_id",
        "subscriber_id",
        "appointment_id",
        "conversation_id",
        "phone",
        "phone_number",
        "client_phone",
        "patient_phone",
        "contact_phone",
        "caller_number",
        "email",
        "client_email",
        "patient_email",
        "contact_email",
        "iin",
        "medelement_iin",
        "client_identifier",
        "birth_date",
        "date_of_birth",
        "dob",
        "first_name",
        "last_name",
        "middle_name",
        "full_name",
        "client_name",
        "patient_name",
        "contact_name",
        "display_full_name",
        "customer_name",
        "contact",
        "patient",
        "patient_contact",
        "starts_at",
        "ends_at",
        "scheduled_at",
    }
)
_STRICT_PATIENT_OR_CONTACT_INDICATOR_KEYS: frozenset[str] = (
    _PATIENT_OR_CONTACT_INDICATOR_KEYS - _GENERIC_PERSON_NAME_INDICATOR_KEYS
)
_SINGLE_NAME_TOKEN_PATTERN = re.compile(r"\A\[PII_NAME_[0-9A-F]{8}\]\Z")
_COMPOSITE_NAME_TOKEN_PATTERN = re.compile(
    r"\A\[PII_NAME_[0-9A-F]{8}\](?: \[PII_NAME_[0-9A-F]{8}\])+\Z"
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
    flex_parts = [f"(?:{_seeded_word_pattern(word)})" for word in words]
    joined = f"({_NAME_TOKEN_SEPARATOR})".join(flex_parts)
    return re.compile(rf"(?<![\w\[])(?:{joined})(?![\w\]])", re.IGNORECASE | re.UNICODE)


def _canonical_phone(raw: str, *, allow_bare_local: bool = False) -> str | None:
    stripped = raw.strip()
    digits = re.sub(r"\D", "", stripped)
    if len(digits) == 11 and digits[0] in {"7", "8"} and digits[1] in {"3", "4", "7", "8", "9"}:
        return f"+7{digits[1:]}"
    if len(digits) == 10 and (
        (allow_bare_local and digits[0] in {"3", "4", "7", "8", "9"})
        or digits[0] == "9"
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
        self._name_patterns: list[tuple[int, int, re.Pattern[str], str]] = []
        self._name_pattern_keys: set[tuple[str, str]] = set()
        self._name_union_pattern: re.Pattern[str] | None = None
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
            if _COMPOSITE_NAME_TOKEN_PATTERN.match(token):
                added_name = self._register_name_phrase_pattern(cleaned, token) or added_name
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
            elif _SINGLE_NAME_TOKEN_PATTERN.match(token) and len(cleaned) >= 2:
                added_name = self._register_single_name_token_entry(cleaned, token) or added_name
        if added_name:
            self._sort_name_patterns()

    def _register_single_name_token_entry(self, cleaned: str, token: str) -> bool:
        norm = _normalize_word(cleaned)
        if norm in _MEDICAL_AND_SIDE_EXCLUSIONS:
            return False
        self._name_to_token.setdefault(" ".join(norm.split()), token)
        self._record_patient_name_words(cleaned)
        added = self._add_name_pattern(cleaned, token)
        words = _NAME_WORD_PATTERN.findall(cleaned)
        if len(words) == 2:
            added = self._add_name_pattern(f"{words[1]} {words[0]}", token) or added
        return added

    def _register_name_phrase_pattern(self, cleaned: str, token_phrase: str) -> bool:
        words = _NAME_WORD_PATTERN.findall(cleaned)
        if len(words) < 2:
            return False
        self._record_patient_name_words(cleaned)
        added = self._add_name_pattern(cleaned, token_phrase)
        token_parts = token_phrase.split()
        if len(words) == 2 and len(token_parts) == 2:
            rev_phrase = f"{words[1]} {words[0]}"
            rev_tokens = f"{token_parts[1]} {token_parts[0]}"
            added = self._add_name_pattern(rev_phrase, rev_tokens) or added
        return added

    def _record_patient_name_words(self, text: str) -> None:
        for word in _ALPHA_WORD_PATTERN.findall(text):
            word_norm = _normalize_word(word)
            if word_norm not in _MEDICAL_AND_SIDE_EXCLUSIONS:
                _add_word_lookup_keys(self._patient_name_words, word_norm)

    def _add_name_pattern(self, cleaned: str, token: str) -> bool:
        norm = _normalize_word(cleaned)
        if len(cleaned) < 2 or norm in _MEDICAL_AND_SIDE_EXCLUSIONS:
            return False
        key = (token, norm)
        if key in self._name_pattern_keys:
            return False
        self._name_pattern_keys.add(key)
        word_count = max(1, len(_NAME_WORD_PATTERN.findall(cleaned)))
        self._name_patterns.append((word_count, len(cleaned), _seeded_name_pattern(cleaned), token))
        return True

    def _sort_name_patterns(self) -> None:
        self._name_patterns.sort(key=lambda item: (-item[0], -item[1]))
        if not self._name_patterns:
            self._name_union_pattern = None
        elif len(self._name_patterns) == 1:
            self._name_union_pattern = self._name_patterns[0][2]
        else:
            joined = "|".join(f"(?:{item[2].pattern})" for item in self._name_patterns)
            self._name_union_pattern = re.compile(joined, re.IGNORECASE | re.UNICODE)

    def token_map_snapshot(self) -> dict[str, str]:
        return dict(self._token_to_value)

    def _local_token(self, kind: str, canonical: str, hex_len: int = 8) -> str:
        safe_canonical = _sanitize_surrogates(canonical)
        raw_key = f"{self._session_salt}:{kind}:{safe_canonical}".encode()
        digest = hashlib.sha256(raw_key).hexdigest()[:hex_len].upper()
        if kind == "IIN":
            token = f"[IIN_TOKEN_{digest}]"
        else:
            token = f"[PII_{kind}_{digest}]"
        self._token_to_value.setdefault(token, safe_canonical)
        return token

    def mask_transcript(self, text: str) -> str:
        if not text:
            return text

        out = _sanitize_surrogates(text)
        if sum(ch.isdigit() for ch in out) >= 10:
            out = _IIN_PATTERN.sub(self._replace_iin, out)
            for pattern in _EXPLICIT_PHONE_PATTERNS:
                out = pattern.sub(self._replace_phone, out)
            for pattern in _LOCAL_TEN_DIGIT_PHONE_PATTERNS:
                out = pattern.sub(self._replace_local_phone, out)
            out = _BARE_GEO_TEN_DIGIT_PHONE_PATTERN.sub(self._replace_contextual_geo_phone, out)
        if "@" in out:
            out = _EMAIL_PATTERN.sub(self._replace_email, out)
            if "@" in out and _SIP_SCHEME_CHECK.search(out):
                out = _SIP_URI_HOST_PATTERN.sub(self._replace_sip_uri_host, out)
        if self._name_union_pattern is not None and self._name_union_pattern.search(out):
            for _word_count, _length, pattern, token in self._name_patterns:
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

    @staticmethod
    def _is_protocol_skip_entry(
        key_lower: str,
        value: Any,
        *,
        depth: int = 0,
        is_patient_contact: bool = False,
        is_chat_message: bool = False,
    ) -> bool:
        if (
            depth == 0
            and not is_patient_contact
            and not is_chat_message
            and key_lower == "operator_agent_aor"
            and isinstance(value, str)
            and bool(_SIP_AOR_VALUE_PATTERN.match(value))
        ):
            return True
        return not isinstance(value, (dict, list)) and key_lower in _TOOL_RESULT_SKIP_MASK_KEYS

    def mask_tool_result(
        self,
        value: Any,
        *,
        _key: str = "",
        _patient_contact: bool = False,
        _doctor_resource: bool = False,
        _protocol_skips: bool = True,
        _depth: int = 0,
    ) -> Any:
        """Ensure Rails tool results returned to the LLM never expose raw PII."""
        key_lower = _key.strip().lower()
        if _protocol_skips and self._is_protocol_skip_entry(
            key_lower,
            value,
            depth=_depth,
            is_patient_contact=_patient_contact,
        ):
            return value
        if (
            key_lower in _SENSITIVE_PHONE_KEYS
            and isinstance(value, (str, int))
            and not isinstance(value, bool)
        ):
            masked_phone = self._mask_sensitive_phone_value(
                value,
                force_patient=_patient_contact or key_lower in _PATIENT_SCOPED_PHONE_KEYS,
            )
            if masked_phone is not None:
                return masked_phone
        if isinstance(value, str):
            safe_value = _sanitize_surrogates(value)
            if key_lower in _PATIENT_NAME_KEYS or (
                _patient_contact and key_lower in _PATIENT_CONTAINER_NAME_KEYS
            ):
                return self._tokenize_patient_name_value(safe_value)
            if (
                key_lower in _DOCTOR_ROLE_KEYS
                or (_doctor_resource and key_lower in _PATIENT_CONTAINER_NAME_KEYS)
            ) and self._confirmed_clinic_doctor_name(safe_value):
                return safe_value
            return self._mask_json_or_text(
                safe_value,
                _patient_contact=_patient_contact,
                _doctor_resource=_doctor_resource,
            )
        if isinstance(value, list):
            return [
                self.mask_tool_result(
                    item,
                    _patient_contact=_patient_contact,
                    _doctor_resource=_doctor_resource,
                    _protocol_skips=_protocol_skips,
                    _depth=_depth + 1,
                )
                for item in value
            ]
        if isinstance(value, dict):
            explicit_resource = self._is_doctor_resource_dict(value, inherited=_doctor_resource)
            is_patient_contact = (
                _patient_contact
                or self._is_explicit_patient_entity_dict(value)
                or self._is_strict_patient_contact_entity_dict(value)
                or (not explicit_resource and self._is_generic_person_name_dict(value))
            )
            is_doctor_resource = not is_patient_contact and explicit_resource
            is_chat_message = str(value.get("role") or "").strip().lower() in _CHAT_MESSAGE_ROLES
            ref_lower = str(value.get("ref") or "").strip().lower()
            is_resource_ref = ref_lower.startswith("resource:")
            is_patient_ref = ref_lower.startswith(_PATIENT_REF_PREFIXES)
            result: dict[Any, Any] = {}
            for k, v in value.items():
                k_str = str(k)
                k_lower = k_str.strip().lower()
                if _protocol_skips and self._is_protocol_skip_entry(
                    k_lower,
                    v,
                    depth=_depth,
                    is_patient_contact=is_patient_contact,
                    is_chat_message=is_chat_message,
                ):
                    result[k] = v
                    continue
                if (
                    k_lower in _SENSITIVE_PHONE_KEYS
                    and isinstance(v, (str, int))
                    and not isinstance(v, bool)
                ):
                    masked_phone = self._mask_sensitive_phone_value(
                        v,
                        force_patient=is_patient_contact or k_lower in _PATIENT_SCOPED_PHONE_KEYS,
                    )
                    if masked_phone is not None:
                        result[k] = masked_phone
                        continue
                if isinstance(v, str):
                    safe_v = _sanitize_surrogates(v)
                    if k_lower in _PATIENT_NAME_KEYS or (
                        is_patient_contact and k_lower in _PATIENT_CONTAINER_NAME_KEYS
                    ):
                        result[k] = self._tokenize_patient_name_value(safe_v)
                        continue
                    if (
                        k_lower in _DOCTOR_ROLE_KEYS
                        or (is_doctor_resource and k_lower in _PATIENT_CONTAINER_NAME_KEYS)
                    ) and self._confirmed_clinic_doctor_name(safe_v):
                        result[k] = safe_v
                        continue
                child_patient = (
                    k_lower in _PATIENT_CONTACT_CONTAINER_KEYS
                    or (is_patient_ref and k_lower == "data")
                    or (is_patient_contact and k_lower in _PATIENT_CONTAINER_NESTED_DATA_KEYS)
                )
                child_doctor = not child_patient and (
                    k_lower in _DOCTOR_RESOURCE_CONTAINER_KEYS
                    or (is_resource_ref and k_lower == "data")
                    or (is_doctor_resource and k_lower in _DOCTOR_RESOURCE_NESTED_WRAPPER_KEYS)
                )
                result[k] = self.mask_tool_result(
                    v,
                    _patient_contact=child_patient,
                    _doctor_resource=child_doctor,
                    _protocol_skips=_protocol_skips,
                    _depth=_depth + 1,
                )
            return result
        return value

    def _mask_json_or_text(
        self,
        text: str,
        *,
        _patient_contact: bool = False,
        _doctor_resource: bool = False,
    ) -> str:
        stripped = text.strip()
        if (stripped.startswith("{") and stripped.endswith("}")) or (
            stripped.startswith("[") and stripped.endswith("]")
        ):
            try:
                parsed = json.loads(stripped)
            except (json.JSONDecodeError, ValueError):
                parsed = None
            if isinstance(parsed, (dict, list)) and not _contains_surrogate(parsed):
                redacted = self.mask_tool_result(
                    parsed,
                    _patient_contact=_patient_contact,
                    _doctor_resource=_doctor_resource,
                    _protocol_skips=False,
                    _depth=1,
                )
                if redacted == parsed:
                    return text
                return json.dumps(redacted, ensure_ascii=False, separators=(",", ":"))
        if "{" in text or "[" in text:
            return self._mask_embedded_json_text(text)
        return self.mask_transcript(text)

    def _mask_sensitive_phone_value(
        self, value: str | int, *, force_patient: bool
    ) -> str | int | None:
        if isinstance(value, str):
            if "[PII_" in value or "[IIN_" in value:
                return None
            raw_str = value.strip()
            allow_bare = bool(_PURE_PHONE_VALUE_RE.match(raw_str))
        else:
            raw_str = str(value).strip()
            allow_bare = True
        if not raw_str:
            return None
        canonical = _canonical_phone(raw_str, allow_bare_local=allow_bare)
        if not canonical:
            return None
        if force_patient:
            self._excluded_public_phones.add(canonical)
            self._public_phones.discard(canonical)
        elif canonical in self._public_phones:
            return value
        token = self._phone_to_token.get(canonical)
        if token is None:
            token = self._local_token("PHONE", canonical)
            self._phone_to_token[canonical] = token
        return token

    def _mask_embedded_json_text(self, text: str) -> str:
        decoder = json.JSONDecoder()
        parts: list[str] = []
        pos = 0
        cursor = 0
        attempts = 0
        found = False
        length = len(text)
        seg_ctx = self._new_json_context_cursor()
        slice_ctx = self._new_json_context_cursor()
        while cursor < length and attempts < _MAX_EMBEDDED_JSON_SCAN_ATTEMPTS:
            idx = self._next_json_start_index(text, cursor)
            if idx < 0:
                break
            attempts += 1
            try:
                parsed, end_idx = decoder.raw_decode(text, idx)
            except (json.JSONDecodeError, ValueError):
                cursor = idx + 1
                continue
            if isinstance(parsed, (dict, list)) and not _contains_surrogate(parsed):
                if idx > pos:
                    parts.append(
                        self._mask_text_with_truncated_json_context(text, pos, idx, slice_ctx)
                    )
                self._skip_balanced_json_in_cursor(text, slice_ctx, idx, end_idx)
                patient_ctx, doctor_ctx = self._advance_json_context_to(text, seg_ctx, idx)
                self._skip_balanced_json_in_cursor(text, seg_ctx, idx, end_idx)
                redacted = self.mask_tool_result(
                    parsed,
                    _patient_contact=patient_ctx,
                    _doctor_resource=doctor_ctx,
                    _protocol_skips=False,
                    _depth=1,
                )
                if redacted == parsed:
                    parts.append(text[idx:end_idx])
                else:
                    parts.append(json.dumps(redacted, ensure_ascii=False, separators=(",", ":")))
                pos = end_idx
                cursor = end_idx
                found = True
            else:
                cursor = idx + 1
        if not found:
            return self._mask_text_with_truncated_json_context(text, 0, length, slice_ctx)
        if pos < length:
            parts.append(self._mask_text_with_truncated_json_context(text, pos, length, slice_ctx))
        return "".join(parts)

    @classmethod
    def _decode_json_string_literal(cls, raw_with_quotes: str) -> str:
        return cls._decode_json_string_content(raw_with_quotes[1:-1])

    @staticmethod
    def _decode_json_string_content(raw_content: str) -> str:
        if "\\" not in raw_content:
            return _sanitize_surrogates(raw_content)

        def _replace(match: re.Match[str]) -> str:
            hi_hex = match.group(1)
            if hi_hex is not None:
                hi = int(hi_hex, 16)
                lo = int(match.group(2), 16)
                return chr(0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00))
            hex4 = match.group(3)
            if hex4 is not None:
                cp = int(hex4, 16)
                return "\ufffd" if 0xD800 <= cp <= 0xDFFF else chr(cp)
            ch = match.group(4)
            return _JSON_UNESCAPE_MAP.get(ch, ch)

        return _sanitize_surrogates(_JSON_STRING_ESCAPE_PATTERN.sub(_replace, raw_content))

    @classmethod
    def _scan_truncated_json_value_bounds(cls, text_slice: str, quote_idx: int) -> tuple[int, int]:
        i = quote_idx + 1
        length = len(text_slice)
        while i < length:
            m = _TRUNCATED_VAL_STOP_RE.search(text_slice, i)
            if m is None:
                return cls._truncated_unclosed_value_bounds(text_slice, quote_idx, length)
            hit = m.start()
            ch = text_slice[hit]
            if ch == '"':
                return (hit, hit + 1)
            if ch in {"\n", "\r"}:
                return cls._truncated_unclosed_value_bounds(text_slice, quote_idx, hit)
            i = hit + 2
        return cls._truncated_unclosed_value_bounds(text_slice, quote_idx, length)

    @staticmethod
    def _truncated_unclosed_value_bounds(
        text_slice: str, quote_idx: int, end_idx: int
    ) -> tuple[int, int]:
        ell_idx = end_idx - 1
        if ell_idx >= quote_idx + 1 and text_slice[ell_idx] == "…":
            bs = 0
            j = ell_idx - 1
            while j > quote_idx and text_slice[j] == "\\":
                bs += 1
                j -= 1
            if not (bs & 1):
                return (ell_idx, end_idx)
        return (end_idx, end_idx)

    @classmethod
    def _next_truncated_json_string_pair(
        cls, text_slice: str, start: int
    ) -> tuple[int, int, int, int, int] | None:
        length = len(text_slice)
        idx = text_slice.find('"', start)
        while idx >= 0:
            key_end = cls._advance_past_json_string(text_slice, idx)
            if key_end is None:
                return None
            colon_idx = key_end
            while colon_idx < length and text_slice[colon_idx] in " \t\r\n":
                colon_idx += 1
            if colon_idx < length and text_slice[colon_idx] == ":":
                val_start = colon_idx + 1
                while val_start < length and text_slice[val_start] in " \t\r\n":
                    val_start += 1
                if val_start < length and text_slice[val_start] == '"':
                    val_content_end, val_full_end = cls._scan_truncated_json_value_bounds(
                        text_slice, val_start
                    )
                    return (idx, key_end, val_start + 1, val_content_end, val_full_end)
            idx = text_slice.find('"', key_end)
        return None

    def _mask_text_with_truncated_json_context(
        self,
        full_text: str,
        slice_start: int,
        slice_end: int,
        ctx: dict[str, Any] | None = None,
    ) -> str:
        text_slice = full_text[slice_start:slice_end]
        if '"' not in text_slice:
            return self.mask_transcript(text_slice)
        if ctx is None:
            ctx = self._new_json_context_cursor()
        actions: list[tuple[int, int, str]] = []
        pos = 0
        while True:
            pair = self._next_truncated_json_string_pair(text_slice, pos)
            if pair is None:
                break
            key_start, key_end, val_content_start, val_content_end, val_full_end = pair
            pos = val_full_end
            key_norm = self._decode_json_string_literal(
                text_slice[key_start:key_end]
            ).strip().lower()
            if (
                key_norm not in _PATIENT_NAME_KEYS
                and key_norm not in _PATIENT_CONTAINER_NAME_KEYS
                and key_norm not in _DOCTOR_ROLE_KEYS
            ):
                continue
            decoded_val = self._decode_json_string_content(
                text_slice[val_content_start:val_content_end]
            )
            if not decoded_val.strip():
                continue
            patient_ctx, doctor_ctx = self._advance_json_context_to(
                full_text, ctx, slice_start + key_start
            )
            patient_after, non_doctor_after, doctor_after = self._truncated_object_roles_after(
                full_text, slice_start + val_full_end
            )
            any_doctor = doctor_ctx or doctor_after
            effective_patient = (
                patient_ctx
                or patient_after
                or (key_norm in _GENERIC_PERSON_NAME_INDICATOR_KEYS and not any_doctor)
            )
            effective_doctor = not effective_patient and not non_doctor_after and any_doctor
            if (
                key_norm in _PATIENT_NAME_KEYS
                or (effective_patient and key_norm in _PATIENT_CONTAINER_NAME_KEYS)
            ) and not self._is_token_only_name_value(decoded_val):
                masked = self._tokenize_patient_name_value(decoded_val)
                escaped = json.dumps(masked, ensure_ascii=False)[1:-1]
                replacement = (
                    text_slice[key_start:val_content_start]
                    + escaped
                    + text_slice[val_content_end:val_full_end]
                )
                actions.append((key_start, val_full_end, replacement))
            elif (
                key_norm in _DOCTOR_ROLE_KEYS
                or (effective_doctor and key_norm in _PATIENT_CONTAINER_NAME_KEYS)
            ) and self._confirmed_clinic_doctor_name(decoded_val):
                actions.append((key_start, val_full_end, text_slice[key_start:val_full_end]))
        if not actions:
            return self.mask_transcript(text_slice)
        parts: list[str] = []
        cursor = 0
        for s_start, s_end, replacement in actions:
            if s_start > cursor:
                parts.append(self.mask_transcript(text_slice[cursor:s_start]))
            parts.append(replacement)
            cursor = s_end
        if cursor < len(text_slice):
            parts.append(self.mask_transcript(text_slice[cursor:]))
        return "".join(parts)

    @classmethod
    def _advance_past_json_string(cls, text: str, quote_idx: int) -> int | None:
        i = quote_idx + 1
        while True:
            hit = text.find('"', i)
            if hit < 0:
                return None
            if hit > quote_idx + 1 and text[hit - 1] == "\\":
                bs = 0
                j = hit - 1
                while j > quote_idx and text[j] == "\\":
                    bs += 1
                    j -= 1
                if bs & 1:
                    i = hit + 1
                    continue
            return hit + 1

    @staticmethod
    def _new_json_context_cursor() -> dict[str, Any]:
        return {"stack": [], "pos": 0}

    @classmethod
    def _skip_balanced_json_in_cursor(
        cls, text: str, ctx: dict[str, Any], start_idx: int, end_idx: int
    ) -> None:
        if ctx["pos"] < start_idx:
            cls._advance_json_context_to(text, ctx, start_idx)
        if ctx["pos"] != start_idx:
            return
        if ctx["stack"]:
            ctx["stack"][-1]["expect_value"] = False
        ctx["pos"] = end_idx

    @classmethod
    def _advance_json_context_to(
        cls, text: str, ctx: dict[str, Any], target_idx: int
    ) -> tuple[bool, bool]:
        stack: list[dict[str, Any]] = ctx["stack"]
        i: int = ctx["pos"]
        while i < target_idx:
            pattern = _JSON_CTX_TOKEN_RE if stack else _JSON_CTX_OPEN_RE
            m = pattern.search(text, i, target_idx)
            if m is None:
                i = target_idx
                break
            hit = m.start()
            ch = text[hit]
            if ch == '"' and stack:
                end_idx = cls._advance_past_json_string(text, hit)
                if end_idx is None or end_idx > target_idx:
                    i = hit
                    break
                next_idx = end_idx
                while next_idx < target_idx and text[next_idx] in " \t\r\n":
                    next_idx += 1
                is_key = next_idx < target_idx and text[next_idx] == ":"
                frame = stack[-1]
                if frame["open"] == "{":
                    if is_key or (
                        frame["expect_value"]
                        and (frame["key"] in _ENTITY_CLASSIFIER_KEYS or frame["key"] == "ref")
                    ):
                        decoded_tok = cls._decode_json_string_content(text[hit + 1 : end_idx - 1])
                        cls._apply_json_context_token(frame, decoded_tok, is_key)
                    elif frame["expect_value"]:
                        frame["expect_value"] = False
                i = next_idx + 1 if is_key else end_idx
                continue
            if ch in "{[":
                if ch == "[" and text[hit : hit + 5] in {"[PII_", "[IIN_"}:
                    i = hit + 1
                    continue
                child_patient, child_doctor = cls._resolve_json_stack_roles(stack)
                stack.append(
                    {
                        "open": ch,
                        "patient": child_patient,
                        "doctor": child_doctor,
                        "key": None,
                        "expect_value": False,
                        "resource_ref": False,
                        "patient_ref": False,
                    }
                )
                i = hit + 1
                continue
            if stack:
                if ch in "}]":
                    if (ch == "}" and stack[-1]["open"] == "{") or (
                        ch == "]" and stack[-1]["open"] == "["
                    ):
                        stack.pop()
                    if stack:
                        stack[-1]["expect_value"] = False
                elif ch == "," and stack[-1]["open"] == "{":
                    stack[-1]["key"] = None
                    stack[-1]["expect_value"] = False
            i = hit + 1
        ctx["pos"] = i
        return cls._resolve_json_stack_roles(stack)

    @staticmethod
    def _apply_json_context_token(frame: dict[str, Any], raw: str, is_key: bool) -> None:
        norm = raw.strip().lower()
        if is_key:
            frame["key"] = norm
            frame["expect_value"] = True
            if norm in _STRICT_PATIENT_CONTACT_INDICATOR_KEYS:
                frame["patient"] = True
                frame["doctor"] = False
            elif norm in _STRICT_PATIENT_OR_CONTACT_INDICATOR_KEYS:
                frame["doctor"] = False
            elif norm == "resource_id" and not frame["patient"]:
                frame["doctor"] = True
            return
        if not frame["expect_value"]:
            return
        key = frame["key"]
        if key in _ENTITY_CLASSIFIER_KEYS:
            if norm in _DOCTOR_ENTITY_KIND_VALUES and not frame["patient"]:
                frame["doctor"] = True
            elif norm in _PATIENT_ENTITY_KIND_VALUES:
                frame["patient"] = True
                frame["doctor"] = False
            elif norm in _NON_RESOURCE_KIND_VALUES:
                frame["doctor"] = False
        elif key == "ref":
            if norm.startswith("resource:"):
                frame["resource_ref"] = True
            if norm.startswith(_PATIENT_REF_PREFIXES):
                frame["patient_ref"] = True
        frame["expect_value"] = False

    @staticmethod
    def _resolve_json_stack_roles(stack: list[dict[str, Any]]) -> tuple[bool, bool]:
        if not stack:
            return (False, False)
        top = stack[-1]
        if not (top["open"] == "{" and top["expect_value"] and top["key"]):
            return (bool(top["patient"]), bool(top["doctor"]))
        key = top["key"]
        child_patient = (
            key in _PATIENT_CONTACT_CONTAINER_KEYS
            or (top["patient_ref"] and key == "data")
            or (top["patient"] and key in _PATIENT_CONTAINER_NESTED_DATA_KEYS)
        )
        child_doctor = not child_patient and (
            key in _DOCTOR_RESOURCE_CONTAINER_KEYS
            or (top["resource_ref"] and key == "data")
            or (top["doctor"] and key in _DOCTOR_RESOURCE_NESTED_WRAPPER_KEYS)
        )
        return (child_patient, child_doctor)

    @classmethod
    def _truncated_object_roles_after(cls, text: str, start_idx: int) -> tuple[bool, bool, bool]:
        patient = False
        non_doctor = False
        doctor = False
        depth = 0
        i = start_idx
        length = len(text)
        while i < length:
            m = _TRUNCATED_ROLES_TOKEN_RE.search(text, i)
            if m is None:
                break
            hit = m.start()
            ch = text[hit]
            if ch == '"':
                end_idx = cls._advance_past_json_string(text, hit)
                if end_idx is None:
                    break
                if depth == 0:
                    colon_idx = end_idx
                    while colon_idx < length and text[colon_idx] in " \t\r\n":
                        colon_idx += 1
                    if colon_idx < length and text[colon_idx] == ":":
                        key = cls._decode_json_string_literal(text[hit:end_idx]).strip().lower()
                        if key in _STRICT_PATIENT_CONTACT_INDICATOR_KEYS:
                            patient = True
                            non_doctor = True
                        elif key in _STRICT_PATIENT_OR_CONTACT_INDICATOR_KEYS:
                            non_doctor = True
                        elif key == "resource_id":
                            doctor = True
                        val_start = colon_idx + 1
                        while val_start < length and text[val_start] in " \t\r\n":
                            val_start += 1
                        if val_start < length and text[val_start] == '"':
                            if key not in _ENTITY_CLASSIFIER_KEYS and key != "ref":
                                end_val = cls._advance_past_json_string(text, val_start)
                                i = end_val if end_val is not None else length
                                continue
                            val_content_end, val_full_end = cls._scan_truncated_json_value_bounds(
                                text, val_start
                            )
                            val = cls._decode_json_string_content(
                                text[val_start + 1 : val_content_end]
                            ).strip().lower()
                            if key in _ENTITY_CLASSIFIER_KEYS:
                                if val in _PATIENT_ENTITY_KIND_VALUES:
                                    patient = True
                                    non_doctor = True
                                elif val in _NON_RESOURCE_KIND_VALUES:
                                    non_doctor = True
                                elif val in _DOCTOR_ENTITY_KIND_VALUES:
                                    doctor = True
                            elif key == "ref" and val.startswith(_PATIENT_REF_PREFIXES):
                                patient = True
                                non_doctor = True
                            i = val_full_end
                            continue
                i = end_idx
                continue
            if ch in "{[":
                depth += 1
            elif ch in "}]":
                depth -= 1
                if depth < 0:
                    break
            i = hit + 1
        return (patient, non_doctor, doctor)

    @staticmethod
    def _next_json_start_index(text: str, start: int) -> int:
        length = len(text)
        idx = start
        while idx < length:
            brace = text.find("{", idx)
            bracket = text.find("[", idx)
            if brace < 0 and bracket < 0:
                return -1
            if brace < 0:
                cand = bracket
            elif bracket < 0:
                cand = brace
            else:
                cand = min(brace, bracket)
            if text[cand : cand + 5] in {"[PII_", "[IIN_"}:
                idx = cand + 1
                continue
            return cand
        return -1

    @staticmethod
    def _is_explicit_patient_entity_dict(value: dict[Any, Any]) -> bool:
        return any(
            str(value.get(k) or "").strip().lower() in _PATIENT_ENTITY_KIND_VALUES
            for k in _ENTITY_CLASSIFIER_KEYS
        )

    @staticmethod
    def _is_strict_patient_contact_entity_dict(value: dict[Any, Any]) -> bool:
        return any(
            str(k).strip().lower() in _STRICT_PATIENT_CONTACT_INDICATOR_KEYS for k in value
        )

    @staticmethod
    def _is_generic_person_name_dict(value: dict[Any, Any]) -> bool:
        return any(str(k).strip().lower() in _GENERIC_PERSON_NAME_INDICATOR_KEYS for k in value)

    @staticmethod
    def _is_strict_patient_or_contact_dict(value: dict[Any, Any]) -> bool:
        if any(
            str(value.get(k) or "").strip().lower() in _NON_RESOURCE_KIND_VALUES
            for k in _ENTITY_CLASSIFIER_KEYS
        ):
            return True
        return any(
            str(k).strip().lower() in _STRICT_PATIENT_OR_CONTACT_INDICATOR_KEYS for k in value
        )

    @classmethod
    def _is_doctor_resource_dict(cls, value: dict[Any, Any], *, inherited: bool = False) -> bool:
        if cls._is_strict_patient_or_contact_dict(value):
            return False
        if inherited:
            return True
        if any(
            str(value.get(k) or "").strip().lower() in _DOCTOR_ENTITY_KIND_VALUES
            for k in _ENTITY_CLASSIFIER_KEYS
        ):
            return True
        return any(str(k).strip().lower() == "resource_id" for k in value)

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
                masked = self._mask_json_or_text(content)
                if masked != content:
                    message["content"] = masked
            elif isinstance(content, dict):
                masked_dict = self.mask_tool_result(content, _protocol_skips=False, _depth=1)
                if masked_dict != content:
                    message["content"] = masked_dict
            elif isinstance(content, list):
                masked_list = self.mask_tool_result(content, _protocol_skips=False, _depth=1)
                if masked_list != content:
                    message["content"] = masked_list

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
        replacement = self._join_name_token_with_separators(token, match.groups())
        if not self._clinic_doctor_words_match(matched):
            return replacement
        if (
            not self._patient_name_words_overlap(matched)
            or _DOCTOR_CLINICAL_PRE_CONTEXT_SUFFIX.search(pre_match[-64:])
            or _DOCTOR_POST_CONTEXT_PREFIX.search(post_match[:48])
        ):
            return matched
        return replacement

    @staticmethod
    def _join_name_token_with_separators(token: str, separators: tuple[Any, ...]) -> str:
        if not separators:
            return token
        token_parts = token.split(" ")
        if len(token_parts) != len(separators) + 1:
            return token
        out = [token_parts[0]]
        for sep, tok in zip(separators, token_parts[1:], strict=True):
            out.append(str(sep))
            out.append(tok)
        return "".join(out)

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
        return self._exact_clinic_doctor_match(words)

    @staticmethod
    def _is_token_only_name_value(raw_value: str) -> bool:
        if not _EXISTING_NAME_FIELD_TOKEN_PATTERN.search(raw_value):
            return False
        stripped = _EXISTING_NAME_FIELD_TOKEN_PATTERN.sub("", raw_value)
        remainder = _NAME_FIELD_TOKEN_ONLY_STRIP_PATTERN.sub("", stripped)
        return remainder == ""

    def _tokenize_patient_name_value(self, raw_value: str) -> str:
        if not raw_value.strip() or self._is_token_only_name_value(raw_value):
            return raw_value
        if _EXISTING_NAME_FIELD_TOKEN_PATTERN.search(raw_value):
            return self._tokenize_mixed_name_value(raw_value)
        cleaned = " ".join(raw_value.split())
        return self._tokenize_plain_name_segment(cleaned, raw_fallback=raw_value)

    def _tokenize_mixed_name_value(self, raw_value: str) -> str:
        parts = _EXISTING_NAME_FIELD_TOKEN_SPLIT_PATTERN.split(raw_value)
        out: list[str] = []
        for part in parts:
            if not part or _EXISTING_NAME_FIELD_TOKEN_PATTERN.fullmatch(part):
                out.append(part)
                continue
            edge_match = _NAME_SEGMENT_EDGES_PATTERN.match(part)
            if edge_match is None or not edge_match.group(2).strip():
                out.append(part)
                continue
            core = " ".join(edge_match.group(2).split())
            tokenized = self._tokenize_plain_name_segment(core, raw_fallback=core)
            out.append(f"{edge_match.group(1)}{tokenized}{edge_match.group(3)}")
        return "".join(out)

    def _tokenize_plain_name_segment(self, cleaned: str, *, raw_fallback: str) -> str:
        if (
            not cleaned
            or cleaned.lower() in _IGNORED_PATIENT_NAMES
            or self._is_token_only_name_value(cleaned)
        ):
            return raw_fallback
        words = _NAME_WORD_PATTERN.findall(cleaned)
        if len(words) >= 2 and re.fullmatch(
            r"[^\W\d_]+(?:-[^\W\d_]+)*(?:\s+[^\W\d_]+(?:-[^\W\d_]+)*)+",
            cleaned,
            re.UNICODE,
        ):
            tokens = [self._register_patient_name_token(w) for w in words]
            token_phrase = " ".join(tokens)
            if self._register_name_phrase_pattern(" ".join(words), token_phrase):
                self._sort_name_patterns()
            return token_phrase
        return self._register_patient_name_token(cleaned)

    def _register_patient_name_token(self, cleaned: str) -> str:
        norm = _normalize_word(cleaned)
        norm_key = " ".join(norm.split())
        token = self._name_to_token.get(norm_key)
        if token is None:
            token = self._local_token("NAME", norm_key)
            self._token_to_value[token] = cleaned
            self._name_to_token[norm_key] = token
        self._record_patient_name_words(cleaned)
        if self._add_name_pattern(cleaned, token):
            self._sort_name_patterns()
        return token

    def _exact_clinic_doctor_match(self, words: list[str]) -> bool:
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
            if matched_groups >= 2 and all(
                any(_word_in_set(w, group) for group in term_groups) for w in norm_words
            ):
                return True
        return False

    def _part_of_clinic_doctor_mention(self, pre_match: str, matched: str, post_match: str) -> bool:
        if not self._doctor_sets:
            return False
        matched_norm = list(
            dict.fromkeys(_normalize_word(w) for w in _ALPHA_WORD_PATTERN.findall(matched))
        )
        if not matched_norm:
            return False
        before_chunk = _CLAUSE_SPLIT_PATTERN.split(pre_match)[-1]
        after_chunk = _CLAUSE_SPLIT_PATTERN.split(post_match)[0]
        before_words = _ALPHA_WORD_PATTERN.findall(before_chunk)[-2:]
        matched_words = _ALPHA_WORD_PATTERN.findall(matched)
        after_words = _ALPHA_WORD_PATTERN.findall(after_chunk)[:2]
        window_norm = list(
            dict.fromkeys(_normalize_word(w) for w in (before_words + matched_words + after_words))
        )
        if len(window_norm) < 2:
            return False
        for term_groups in self._doctor_sets:
            if len(term_groups) < 2:
                continue
            if not all(any(_word_in_set(w, group) for group in term_groups) for w in matched_norm):
                continue
            matched_groups = sum(
                1 for group in term_groups if any(_word_in_set(w, group) for w in window_norm)
            )
            if matched_groups < 2:
                continue
            if any(
                any(_word_in_set(w, group) for group in term_groups)
                and not _word_in_set(w, self._patient_name_words)
                for w in window_norm
            ):
                return True
        return False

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
    def _sibling_boundary_tails(cls, clause: str) -> list[str]:
        tails: list[str] = []
        for pattern in (
            _PHONE_PURPOSE_GENERIC_CONTACT_SIBLING,
            _PHONE_PURPOSE_CLAUSE_SIBLING_BOUNDARY,
        ):
            for match in pattern.finditer(clause):
                tails.append(clause[match.end() :].lstrip())
        return tails

    @classmethod
    def _has_phone_purpose_context_prefix(cls, clause: str) -> bool:
        if not _PHONE_PURPOSE_CONTEXT_PREFIX.search(clause):
            return False
        if _PHONE_PURPOSE_TRAILING_BARE_NUMBER_SIGN.search(clause):
            return False
        tails = cls._sibling_boundary_tails(clause)
        for tail in tails:
            if tail.count(")") > tail.count("("):
                continue
            if not _PHONE_PURPOSE_SIBLING_FIELD_START.search(tail):
                continue
            core = _PHONE_PURPOSE_SIBLING_LEADING_PREFIX.sub("", tail)
            non_phone_match = _NON_PHONE_CONTEXT_PREFIX.search(core)
            if non_phone_match and non_phone_match.start() == 0:
                return False
        for shift_pattern in (_PHONE_PURPOSE_DIRECTIVE_SHIFT, _PHONE_PURPOSE_SEQUENCER_SHIFT):
            for directive_match in shift_pattern.finditer(clause):
                tail = clause[directive_match.end() :].lstrip()
                if _NON_PHONE_CONTEXT_PREFIX.search(tail) and not _PHONE_REINTRO_KEYWORD.search(
                    tail
                ):
                    return False
        if _PHONE_PURPOSE_KK_DIRECTIVE_END.search(clause):
            for tail in tails:
                if _PHONE_CONTEXT_NON_PHONE_KEYWORD.search(
                    tail
                ) and _PHONE_PURPOSE_KK_DIRECTIVE_END.search(tail):
                    return False
        return True

    @classmethod
    def _has_non_phone_context_prefix(cls, prefix: str) -> bool:
        raw_clause = cls._phone_context_raw_clause(prefix)
        clause = cls._normalize_phone_context_clause(raw_clause)
        if cls._has_phone_purpose_context_prefix(clause):
            return False
        return bool(
            _NON_PHONE_CONTEXT_PREFIX.search(raw_clause)
            or _NON_PHONE_CONTEXT_PREFIX.search(clause)
        )

    @classmethod
    def _has_phone_context_prefix(cls, prefix: str) -> bool:
        raw_clause = cls._phone_context_raw_clause(prefix)
        clause = cls._normalize_phone_context_clause(raw_clause)
        if cls._has_phone_purpose_context_prefix(clause):
            return True
        if _NON_PHONE_CONTEXT_PREFIX.search(raw_clause) or _NON_PHONE_CONTEXT_PREFIX.search(clause):
            return False
        return bool(_PHONE_CONTEXT_PREFIX.search(clause))

    @staticmethod
    def _collapse_safe_phone_parentheticals(text: str) -> str:
        def _replace(m: re.Match[str]) -> str:
            paren = m.group(0)
            if _PHONE_CONTEXT_PURPOSE_PAREN_PATTERN.search(paren):
                return f" {paren[1:-1]} "
            if _PHONE_CONTEXT_TRAILING_PURPOSE_PAREN_PATTERN.search(paren):
                return " "
            if _PHONE_CONTEXT_NON_PHONE_KEYWORD.search(paren):
                return paren
            return " "

        return _PHONE_CONTEXT_SAFE_PAREN_PATTERN.sub(_replace, text)

    @staticmethod
    def _trim_phone_context_sentences(clause: str) -> str:
        if "." not in clause:
            return clause
        last_split = -1
        for m in re.finditer(r"\.", clause):
            idx = m.start()
            if (
                idx > 0
                and idx + 1 < len(clause)
                and clause[idx - 1].isdigit()
                and clause[idx + 1].isdigit()
            ):
                continue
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

    def _replace_sip_uri_host(self, match: re.Match[str]) -> str:
        scheme = match.group(1)
        canonical = match.group(2).strip().lower()
        if not canonical:
            return match.group(0)
        token = self._email_to_token.get(canonical)
        if token is None:
            token = self._local_token("EMAIL", canonical)
            self._email_to_token[canonical] = token
        return f"{scheme}{token}"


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
