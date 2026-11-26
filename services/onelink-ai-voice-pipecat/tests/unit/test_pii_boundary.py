from __future__ import annotations

from unittest.mock import MagicMock

import pytest
from pipecat.frames.frames import (
    Frame,
    LLMFullResponseEndFrame,
    LLMTextFrame,
    TranscriptionFrame,
    TTSSpeakFrame,
)
from pipecat.processors.frame_processor import FrameDirection

from app.config import Settings
from app.pipeline.context import VoiceContext
from app.pipeline.factory import VOICE_PII_TOKEN_INSTRUCTION, build_pipeline
from app.pipeline.pii import (
    CascadePiiMaskingProcessor,
    CascadePiiUnmaskingProcessor,
    VoicePiiSessionVault,
)


def _settings() -> Settings:
    return Settings(
        onelink_api_base_url="http://127.0.0.1:3000",
        internal_token="internal-token",
        gemini_api_key="gemini-key",
        openai_api_key="openai-key",
        openrouter_api_key="openrouter-key",
        elevenlabs_api_key="elevenlabs-key",
        cartesia_api_key="cartesia-key",
        fish_api_key="fish-key",
    )


def _cascade_context(pii_token_map: dict[str, str] | None = None) -> VoiceContext:
    return VoiceContext.model_validate(
        {
            "call_ref": "call-pii-1",
            "account_id": 42,
            "call_session_id": 77,
            "pii_token_map": pii_token_map or {},
            "ai": {
                "provider": "fish",
                "stt_provider": "elevenlabs",
                "model": "openai/gpt-5.4-mini",
                "voice": "fish-voice-ref",
                "language": "ru-KZ",
                "system_prompt": "Вы голосовой ассистент клиники. Абонент: [PII_NAME_11223344], [PII_PHONE_55667788].",
            },
            "tools": [],
        }
    )


def test_vault_masks_transcript_and_unmasks_or_strips_for_tts():
    vault = VoicePiiSessionVault(
        session_salt="42:77",
        token_map={
            "[PII_NAME_11223344]": "Алия",
            "[PII_PHONE_55667788]": "+77015551234",
        },
    )

    masked = vault.mask_transcript(
        "Здравствуйте, я Алия, мой номер +7 701 555 12 34, запасной 916 123-45-67, "
        "армянский +374 91 123456, почта aliya.test@mail.kz, ИИН 940720300129."
    )
    assert "Алия" not in masked
    assert "555 12 34" not in masked
    assert "123-45-67" not in masked
    assert "+374 91 123456" not in masked
    assert "aliya.test@mail.kz" not in masked
    assert "940720300129" not in masked
    assert "[PII_NAME_11223344]" in masked
    assert "[PII_PHONE_55667788]" in masked

    spoken = vault.unmask_for_tts(
        "Хорошо, [PII_NAME_11223344]! Чужой [PII_NAME_DEADBEEF], "
        "укороченный [IIN_TOKEN_1], метка [REDACTED]."
    )
    assert "Алия" in spoken
    assert "[PII_" not in spoken
    assert "[IIN_TOKEN" not in spoken
    assert "[REDACTED]" not in spoken
    assert "DEADBEEF" not in spoken


@pytest.mark.asyncio
async def test_cascade_pii_masking_processor_masks_transcription_frame():
    vault = VoicePiiSessionVault(
        session_salt="42:77",
        token_map={"[PII_NAME_11223344]": "Алия"},
    )
    processor = CascadePiiMaskingProcessor(vault)
    emitted: list[Frame] = []

    async def capture(frame: Frame, direction: FrameDirection = FrameDirection.DOWNSTREAM):
        emitted.append(frame)

    processor.push_frame = capture  # type: ignore[method-assign]
    await processor.process_frame(
        TranscriptionFrame(text="Меня зовут Алия, номер 89161234567", user_id="u1", timestamp="0"),
        FrameDirection.DOWNSTREAM,
    )

    assert len(emitted) == 1
    assert isinstance(emitted[0], TranscriptionFrame)
    assert "Алия" not in emitted[0].text
    assert "89161234567" not in emitted[0].text
    assert "[PII_NAME_11223344]" in emitted[0].text
    assert "[PII_PHONE_" in emitted[0].text


@pytest.mark.asyncio
async def test_cascade_pii_unmasking_processor_handles_chunked_tokens_and_tts_frames():
    vault = VoicePiiSessionVault(
        session_salt="42:77",
        token_map={"[PII_NAME_11223344]": "Алия"},
    )
    processor = CascadePiiUnmaskingProcessor(vault)
    emitted: list[Frame] = []

    async def capture(frame: Frame, direction: FrameDirection = FrameDirection.DOWNSTREAM):
        emitted.append(frame)

    processor.push_frame = capture  # type: ignore[method-assign]

    # Stream a known token and an unknown token split across LLMTextFrame chunks
    for chunk in ["Здравствуйте, [PII", "_NAME_11223344]! Код [IIN_", "TOKEN_1] готов."]:
        await processor.process_frame(LLMTextFrame(text=chunk), FrameDirection.DOWNSTREAM)
    await processor.process_frame(LLMFullResponseEndFrame(), FrameDirection.DOWNSTREAM)

    text_out = "".join(f.text for f in emitted if isinstance(f, LLMTextFrame))
    assert "Алия" in text_out
    assert "[PII_" not in text_out
    assert "[IIN_TOKEN_1]" not in text_out
    assert any(isinstance(f, LLMFullResponseEndFrame) for f in emitted)

    # Also cleans direct TTSSpeakFrame
    emitted.clear()
    await processor.process_frame(
        TTSSpeakFrame("Запись для [PII_NAME_11223344] [PII_PHONE_DEADBEEF] подтверждена."),
        FrameDirection.DOWNSTREAM,
    )
    assert len(emitted) == 1
    assert isinstance(emitted[0], TTSSpeakFrame)
    assert "Алия" in emitted[0].text
    assert "[PII_" not in emitted[0].text


def test_cascaded_pipeline_wires_pii_masking_and_unmasking_and_prompt_contract():
    assembly = build_pipeline(
        context=_cascade_context({"[PII_NAME_11223344]": "Алия"}),
        state=MagicMock(),
        recorder=None,
        runtime_stream=MagicMock(),
        settings=_settings(),
    )

    processors = assembly.worker._pipeline._processors[1]._processors
    masker_idx = next(
        i for i, p in enumerate(processors) if isinstance(p, CascadePiiMaskingProcessor)
    )
    user_agg_idx = next(
        i for i, p in enumerate(processors) if type(p).__name__ == "LLMUserAggregator"
    )
    unmasker_idx = next(
        i for i, p in enumerate(processors) if isinstance(p, CascadePiiUnmaskingProcessor)
    )

    assert processors.index(assembly.stt) < masker_idx < user_agg_idx
    assert processors.index(assembly.llm) < unmasker_idx < processors.index(assembly.tts)
    assert VOICE_PII_TOKEN_INSTRUCTION in assembly.llm._settings.system_instruction


def test_direct_audio_pipeline_adds_pii_token_instruction_when_prompt_or_map_is_masked():
    context = VoiceContext.model_validate(
        {
            "call_ref": "call-pii-live-1",
            "account_id": 42,
            "call_session_id": 88,
            "pii_token_map": {"[PII_NAME_11223344]": "Алия"},
            "ai": {
                "provider": "gemini-live",
                "model": "gemini-3.1-flash-live-preview",
                "voice": "sulafat",
                "language": "ru-KZ",
                "system_prompt": "Вы голосовой ассистент. Абонент: [PII_NAME_11223344].",
            },
            "tools": [],
        }
    )
    assembly = build_pipeline(
        context=context,
        state=MagicMock(),
        recorder=None,
        runtime_stream=MagicMock(),
        settings=_settings(),
    )
    assert VOICE_PII_TOKEN_INSTRUCTION in assembly.llm._settings.system_instruction
