from __future__ import annotations

from unittest.mock import MagicMock

import pytest
from pipecat.frames.frames import (
    EndFrame,
    Frame,
    LLMFullResponseEndFrame,
    LLMFullResponseStartFrame,
    LLMTextFrame,
    TranscriptionFrame,
    TTSSpeakFrame,
    TTSTextFrame,
)
from pipecat.pipeline.pipeline import Pipeline
from pipecat.pipeline.runner import PipelineRunner
from pipecat.pipeline.task import PipelineTask
from pipecat.processors.aggregators.llm_context import LLMContext
from pipecat.processors.aggregators.llm_response_universal import LLMContextAggregatorPair
from pipecat.processors.frame_processor import FrameDirection, FrameProcessor

from app.clients.onelink import Correlation
from app.config import Settings
from app.pipeline.context import VoiceContext
from app.pipeline.factory import VOICE_PII_TOKEN_INSTRUCTION, build_pipeline
from app.pipeline.pii import (
    CascadePiiContextRemaskingProcessor,
    CascadePiiMaskingProcessor,
    CascadePiiUnmaskingProcessor,
    VoicePiiSessionVault,
)
from app.sessions.state import SessionState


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
                "system_prompt": (
                    "Вы голосовой ассистент клиники. "
                    "Абонент: [PII_NAME_11223344], [PII_PHONE_55667788]."
                ),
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

    remasker_idx = next(
        i for i, p in enumerate(processors) if isinstance(p, CascadePiiContextRemaskingProcessor)
    )
    assistant_agg_idx = next(
        i for i, p in enumerate(processors) if type(p).__name__ == "LLMAssistantAggregator"
    )
    assert processors.index(assembly.stt) < masker_idx < user_agg_idx
    assert processors.index(assembly.llm) < unmasker_idx < processors.index(assembly.tts)
    assert processors.index(assembly.tts) < remasker_idx < assistant_agg_idx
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


def test_vault_masks_short_cyrillic_inflections_and_contextual_geo_phone():
    vault = VoicePiiSessionVault(
        session_salt="42:99",
        token_map={
            "[PII_NAME_11223344]": "Лев",
            "[PII_NAME_55667788]": "Алия",
        },
    )

    masked = vault.mask_transcript(
        "Здравствуйте, я Лев. У меня болит левое колено и левая рука, "
        "запишите Льва и Алии на 26.11.2026 в 14:30. "
        "Перезвоните на 4951234567, цена 150000 тг."
    )
    assert "левое колено и левая рука" in masked
    assert "26.11.2026 в 14:30" in masked
    assert "цена 150000 тг" in masked
    assert "4951234567" not in masked
    assert "Лев" not in masked
    assert "Льва" not in masked
    assert "Алии" not in masked
    assert masked.count("[PII_NAME_11223344]") == 2
    assert "[PII_NAME_55667788]" in masked
    assert "[PII_PHONE_" in masked


@pytest.mark.asyncio
async def test_two_turn_cascade_keeps_llm_context_masked_while_tts_speaks_real_name():
    vault = VoicePiiSessionVault(
        session_salt="42:101",
        token_map={
            "[PII_NAME_11223344]": "Алия",
            "[PII_NAME_22334455]": "Лев",
        },
    )
    llm_context = LLMContext([{"role": "system", "content": "Абонент: [PII_NAME_11223344]."}])
    aggregators = LLMContextAggregatorPair(llm_context, realtime_service_mode=False)
    assistant_aggregator = aggregators.assistant()
    masker = CascadePiiMaskingProcessor(vault)
    unmasker = CascadePiiUnmaskingProcessor(vault)
    remasker = CascadePiiContextRemaskingProcessor(vault)

    @assistant_aggregator.event_handler("on_assistant_turn_stopped")
    async def _sanitize(_agg: object, _msg: object) -> None:
        vault.sanitize_llm_context(llm_context)

    tts_spoken: list[str] = []

    class FakeTtsProcessor(FrameProcessor):
        """Mimics Pipecat TTSService: speaks LLMTextFrame, suppresses it, emits TTSTextFrame."""

        async def process_frame(self, frame: Frame, direction: FrameDirection) -> None:
            await super().process_frame(frame, direction)
            if direction == FrameDirection.DOWNSTREAM and isinstance(frame, LLMTextFrame):
                tts_spoken.append(frame.text)
                frame.append_to_context = False
                await self.push_frame(frame, direction)
                tts_frame = TTSTextFrame(text=frame.text, aggregated_by="sentence")
                tts_frame.append_to_context = True
                await self.push_frame(tts_frame, direction)
                return
            await self.push_frame(frame, direction)

    # Turn 1: STT -> CascadePiiMaskingProcessor masks user turn before LLM
    masked_stt_frames: list[Frame] = []

    async def capture_masked(frame: Frame, direction: FrameDirection = FrameDirection.DOWNSTREAM):
        masked_stt_frames.append(frame)

    masker.push_frame = capture_masked  # type: ignore[method-assign]
    await masker.process_frame(
        TranscriptionFrame(text="Здравствуйте, я Алия", user_id="u1", timestamp="1"),
        FrameDirection.DOWNSTREAM,
    )
    llm_context.add_message({"role": "user", "content": masked_stt_frames[-1].text})

    # Real Pipecat cascade tail: LLM -> unmasker -> TTS -> remasker -> assistant_aggregator
    pipeline = Pipeline([unmasker, FakeTtsProcessor(), remasker, assistant_aggregator])
    task = PipelineTask(pipeline, enable_rtvi=False)
    runner = PipelineRunner(handle_sigint=False, handle_sigterm=False)

    async def feed_llm_turn() -> None:
        await task.queue_frames(
            [
                LLMFullResponseStartFrame(),
                LLMTextFrame(text="Здравствуйте, [PII_NAME_11223344]! Чем помочь?"),
                LLMFullResponseEndFrame(),
                EndFrame(),
            ]
        )

    await __import__("asyncio").gather(runner.run(task), feed_llm_turn())

    spoken_turn1 = "".join(tts_spoken)
    assert "Алия" in spoken_turn1
    assert "[PII_NAME_" not in spoken_turn1

    # Turn 2: caller mentions "Льва" and "левое колено"
    await masker.process_frame(
        TranscriptionFrame(
            text="Болит левое колено, запишите Льва на приём",
            user_id="u1",
            timestamp="2",
        ),
        FrameDirection.DOWNSTREAM,
    )
    llm_context.add_message({"role": "user", "content": masked_stt_frames[-1].text})

    # Verify Turn 2 LLMContext history contains STRICTLY masked tokens and ZERO raw names
    messages = llm_context.get_messages()
    assistant_msgs = [m for m in messages if m.get("role") == "assistant"]
    assert len(assistant_msgs) == 1
    assert "[PII_NAME_11223344]" in assistant_msgs[0]["content"]
    assert "Алия" not in assistant_msgs[0]["content"]

    serialized_history = str(messages)
    assert "Алия" not in serialized_history
    assert "Льва" not in serialized_history
    assert "Лев" not in serialized_history
    assert "левое колено" in serialized_history
    assert "[PII_NAME_22334455]" in serialized_history


@pytest.mark.asyncio
async def test_session_state_unmasks_local_stt_tokens_on_tool_call_and_masks_result():
    vault = VoicePiiSessionVault(
        session_salt="42:202",
        token_map={"[PII_NAME_11223344]": "Ерлан Беков"},
    )
    masked_stt = vault.mask_transcript(
        "Запишите мой новый номер +7 707 999 88 77 и почту new.caller@mail.kz"
    )
    re_mod = __import__("re")
    local_phone_token = re_mod.search(r"\[PII_PHONE_[0-9A-F]{8}\]", masked_stt).group(0)
    local_email_token = re_mod.search(r"\[PII_EMAIL_[0-9A-F]{8}\]", masked_stt).group(0)

    captured_calls: list[tuple[str, dict, dict]] = []

    class CapturingClient:
        async def send_control(self, *args, **kwargs):
            return {"status": "ok"}

        async def call_tool(self, correlation, name, arguments, **kwargs):
            captured_calls.append((name, arguments, kwargs))
            return {
                "contact": {
                    "id": 555,
                    "name": "Ерлан Беков",
                    "phone_number": "+77079998877",
                    "email": "new.caller@mail.kz",
                }
            }

    state = SessionState(
        client=CapturingClient(),  # type: ignore[arg-type]
        correlation=Correlation(
            call_ref="call-pii-tool-1",
            account_id=42,
            call_session_id=202,
            runtime_session_id="rt-pii-1",
            tool_capability="cap-1",
        ),
    )
    state.bind_pii_vault(vault)

    result = await state.execute_tool(
        "create_contact",
        {
            "name": "[PII_NAME_11223344]",
            "phone_number": local_phone_token,
            "email": local_email_token,
            "voice_caller_confirmed": True,
        },
        "tc-local-1",
        timeout_ms=2_000,
    )

    assert len(captured_calls) == 1
    tool_name, sent_args, sent_kwargs = captured_calls[0]
    assert tool_name == "create_contact"
    assert sent_args["name"] == "Ерлан Беков"
    assert sent_args["phone_number"] == "+77079998877"
    assert sent_args["email"] == "new.caller@mail.kz"
    assert sent_args["voice_caller_confirmed"] is True
    assert sent_kwargs["pii_token_map"][local_phone_token] == "+77079998877"
    assert sent_kwargs["pii_token_map"][local_email_token] == "new.caller@mail.kz"

    # Returned tool payload to LLM must be masked even if backend returned raw strings
    assert result["contact"]["name"] == "[PII_NAME_11223344]"
    assert result["contact"]["phone_number"] == local_phone_token
    assert result["contact"]["email"] == local_email_token
