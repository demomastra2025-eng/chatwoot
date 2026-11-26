"""Voice-pipeline PII boundary masking (STT -> LLM) and TTS unmasking/sanitization.

Cascaded mode contract (STT -> OpenRouter LLM -> TTS):
- Rails ContextBuilder delivers a pre-masked system_prompt plus an internal
  ``pii_token_map`` for the active call session.
- ``CascadePiiMaskingProcessor`` runs after STT / caller-command detection and
  before ``LLMUserAggregator`` so spoken phones, emails, 12-digit IINs, and known
  caller names are replaced with session tokens before leaving OneLink to the
  external LLM.
- ``CascadePiiUnmaskingProcessor`` runs between ``ModelLifecycleProcessor`` and
  TTS, buffering partial bracketed tokens across streamed ``LLMTextFrame`` chunks
  so known session tokens are restored cleanly and unknown/hallucinated tokens
  (``[PII_...]``, ``[IIN_TOKEN_...]``, ``[REDACTED]``, etc.) are stripped and
  never spoken aloud on the phone line.

Direct-audio mode contract (Gemini Live / OpenAI Live / OpenAI Realtime):
- Caller audio streams directly to the multimodal provider under the provider
  DPA/ZDR contract, while all text boundaries entering the provider
  (``system_prompt`` from Rails ``ContextBuilder`` and tool outputs from Rails
  ``ToolExecutionService``) carry only masked tokens. ``VOICE_PII_TOKEN_INSTRUCTION``
  forbids pronouncing technical tokens aloud.
"""

from __future__ import annotations

import hashlib
import re
from dataclasses import replace

from pipecat.frames.frames import (
    EndFrame,
    Frame,
    InterruptionFrame,
    LLMFullResponseEndFrame,
    LLMTextFrame,
    TranscriptionFrame,
    TTSSpeakFrame,
)
from pipecat.processors.frame_processor import FrameDirection, FrameProcessor

PII_TOKEN_PATTERN = re.compile(r"\[PII_(NAME|PHONE|EMAIL)_([0-9A-F]{8})\]")
IIN_TOKEN_PATTERN = re.compile(r"\[IIN_TOKEN_([0-9A-F]{10})\]")
RAW_TECHNICAL_PLACEHOLDER_PATTERN = re.compile(
    r"\[(?:REDACTED|СКРЫТО|ИИН\s+СКРЫТ|ТЕЛЕФОН\s+СКРЫТ|EMAIL\s+СКРЫТ|"
    r"IIN(?:_TOKEN)?(?:_[A-Z0-9_]+)?|PHONE|EMAIL|NAME|PII(?:_[A-Z0-9_]+)?)\]|"
    r"\{\{\s*(?:PII_[A-Z0-9_]+|IIN(?:_TOKEN)?(?:_[A-Z0-9_]+)?|REDACTED)\s*\}\}|"
    r"<\s*(?:PII_[A-Z0-9_]+|IIN(?:_TOKEN)?(?:_[A-Z0-9_]+)?|REDACTED)\s*>",
    re.IGNORECASE,
)
PARTIAL_TOKEN_TAIL_PATTERN = re.compile(
    r"(?:\[(?:P(?:I(?:I(?:_[A-Z0-9_]*)?)?)?|I(?:I(?:N(?:_[A-Z0-9_]*)?)?)?|"
    r"R(?:E(?:D(?:A(?:C(?:T(?:E(?:D)?)?)?)?)?)?)?|"
    r"С(?:К(?:Р(?:Ы(?:Т(?:О)?)?)?)?)?|"
    r"И(?:И(?:Н(?:\s+[А-ЯЁ]*)?)?)?|"
    r"Т(?:Е(?:Л(?:Е(?:Ф(?:О(?:Н(?:\s+[А-ЯЁ]*)?)?)?)?)?)?)?|"
    r"E(?:M(?:A(?:I(?:L(?:\s+[А-ЯЁ]*)?)?)?)?)?)?|"
    r"\{\{[A-Z0-9_\s]*|"
    r"<(?:P(?:I(?:I(?:_[A-Z0-9_]*)?)?)?|I(?:I(?:N(?:_[A-Z0-9_]*)?)?)?|R(?:E(?:D(?:A(?:C(?:T(?:E(?:D)?)?)?)?)?)?)?)?)$",
    re.IGNORECASE,
)

_PHONE_HSEP = r"[ \t\u00A0().\u2010-\u2015-]"
_PHONE_PATTERNS = (
    re.compile(
        rf"(?<![0-9A-Za-z_])(?:\+7|8|7){_PHONE_HSEP}*[34789]\d{{2}}"
        rf"(?:{_PHONE_HSEP}*\d{{3}}{_PHONE_HSEP}*\d{{2}}{_PHONE_HSEP}*\d{{2}}|"
        rf"\d{_PHONE_HSEP}*\d{{2}}{_PHONE_HSEP}*\d{{2}}{_PHONE_HSEP}*\d{{2}})(?!\d)"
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
        r"[ \t\u00A0.\u2010-\u2015-]*\d{3}[ \t\u00A0.\u2010-\u2015-]*\d{2}"
        r"[ \t\u00A0.\u2010-\u2015-]*\d{2}(?!\d)"
    ),
    re.compile(
        rf"(?<![0-9A-Za-z_+])(?:"
        rf"\((?:7[12]\d|[348]\d{{2}})\){_PHONE_HSEP}*|"
        rf"(?:7[12]\d|[348]\d{{2}})[ \t\u00A0.\u2010-\u2015-]+"
        rf")\d{{3}}[ \t\u00A0.\u2010-\u2015-]*\d{{2}}[ \t\u00A0.\u2010-\u2015-]*\d{{2}}(?!\d)"
    ),
)
_EMAIL_PATTERN = re.compile(
    r"(?<![A-Za-z0-9_%+-])[A-Za-z0-9_%+-][A-Za-z0-9._%+-]*@"
    r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}(?![A-Za-z0-9_%+-]|\.[A-Za-z0-9])"
)
_IIN_PATTERN = re.compile(r"(?<!\d)(\d{6}[ \t-]?\d{6}|\d{3}[ \t-]\d{3}[ \t-]\d{3}[ \t-]\d{3})(?!\d)")
_MAX_PENDING_BUFFER_CHARS = 64


def _canonical_phone(raw: str) -> str | None:
    stripped = raw.strip()
    digits = re.sub(r"\D", "", stripped)
    if len(digits) == 11 and digits[0] in {"7", "8"} and digits[1] in {"3", "4", "7", "8", "9"}:
        return f"+7{digits[1:]}"
    if len(digits) == 10 and (
        digits[0] == "9"
        or digits[:3] in {"747", "750", "751", "771", "775", "776", "777", "778"}
        or digits[:2] in {"70", "76"}
        or (digits[0] in {"3", "4", "7", "8"} and re.search(r"[ \t\u00A0().\u2010-\u2015-]", stripped))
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
    return bool(text and (PII_TOKEN_PATTERN.search(text) or IIN_TOKEN_PATTERN.search(text) or RAW_TECHNICAL_PLACEHOLDER_PATTERN.search(text)))


class VoicePiiSessionVault:
    """In-memory per-call token dictionary for cascaded voice masking and TTS cleanup."""

    def __init__(self, *, session_salt: str, token_map: dict[str, str] | None = None) -> None:
        self._session_salt = session_salt
        self._token_to_value: dict[str, str] = {}
        self._phone_to_token: dict[str, str] = {}
        self._email_to_token: dict[str, str] = {}
        self._iin_to_token: dict[str, str] = {}
        self._name_patterns: list[tuple[re.Pattern[str], str]] = []

        for token, original in (token_map or {}).items():
            if not isinstance(token, str) or not isinstance(original, str):
                continue
            cleaned = original.strip()
            if not cleaned:
                continue
            self._token_to_value[token] = cleaned
            if token.startswith("[PII_PHONE_"):
                canonical = _canonical_phone(cleaned)
                if canonical:
                    self._phone_to_token[canonical] = token
            elif token.startswith("[PII_EMAIL_"):
                self._email_to_token[cleaned.lower()] = token
            elif token.startswith("[IIN_TOKEN_"):
                digits = re.sub(r"\D", "", cleaned)
                if len(digits) == 12:
                    self._iin_to_token[digits] = token
            elif token.startswith("[PII_NAME_") and len(cleaned) >= 2:
                escaped = re.escape(cleaned)
                self._name_patterns.append(
                    (re.compile(rf"(?<![\w\[])(?:{escaped})(?![\w\]])", re.IGNORECASE | re.UNICODE), token)
                )
        self._name_patterns.sort(key=lambda item: -len(item[0].pattern))

    def _local_token(self, kind: str, canonical: str, hex_len: int = 8) -> str:
        digest = hashlib.sha256(f"{self._session_salt}:{kind}:{canonical}".encode()).hexdigest()[:hex_len].upper()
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
        for pattern in _PHONE_PATTERNS:
            out = pattern.sub(self._replace_phone, out)
        if "@" in out:
            out = _EMAIL_PATTERN.sub(self._replace_email, out)
        for pattern, token in self._name_patterns:
            out = pattern.sub(token, out)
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
        if not canonical:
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
