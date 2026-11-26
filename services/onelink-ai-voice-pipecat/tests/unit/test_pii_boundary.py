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
async def test_session_state_keeps_tool_arguments_masked_and_syncs_returned_pii_token_map():
    vault = VoicePiiSessionVault(
        session_salt="42:202",
        token_map={"[PII_NAME_11223344]": "Ерлан Беков"},
    )
    masked_stt = vault.mask_transcript(
        "Запишите мой новый номер +7 707 999 88 77, почту new.caller@mail.kz и ИИН 940720300129"
    )
    re_mod = __import__("re")
    local_phone_token = re_mod.search(r"\[PII_PHONE_[0-9A-F]{8}\]", masked_stt).group(0)
    local_email_token = re_mod.search(r"\[PII_EMAIL_[0-9A-F]{8}\]", masked_stt).group(0)
    local_iin_token = re_mod.search(r"\[IIN_TOKEN_[0-9A-F]{10}\]", masked_stt).group(0)

    captured_calls: list[tuple[str, dict, dict]] = []

    class CapturingClient:
        async def send_control(self, *args, **kwargs):
            return {"status": "ok"}

        async def call_tool(self, correlation, name, arguments, **kwargs):
            captured_calls.append((name, arguments, kwargs))
            on_map = kwargs.get("on_pii_token_map")
            if on_map is not None:
                on_map({"[PII_NAME_AABBCCDD]": "Гульнара"})
            return {
                "contact": {
                    "id": 555,
                    "name": "[PII_NAME_AABBCCDD]",
                    "phone_number": local_phone_token,
                    "email": local_email_token,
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
            "iin": local_iin_token,
            "voice_caller_confirmed": True,
        },
        "tc-local-1",
        timeout_ms=2_000,
    )

    assert len(captured_calls) == 1
    tool_name, sent_args, sent_kwargs = captured_calls[0]
    assert tool_name == "create_contact"
    # Pipecat must NOT pre-unmask arguments before Rails tool allowlist checks
    assert sent_args["name"] == "[PII_NAME_11223344]"
    assert sent_args["phone_number"] == local_phone_token
    assert sent_args["email"] == local_email_token
    assert sent_args["iin"] == local_iin_token
    assert sent_args["voice_caller_confirmed"] is True
    assert sent_kwargs["pii_token_map"][local_phone_token] == "+77079998877"
    assert sent_kwargs["pii_token_map"][local_email_token] == "new.caller@mail.kz"
    assert sent_kwargs["pii_token_map"][local_iin_token] == "940720300129"

    # Returned tool payload to LLM stays strictly masked without pii_token_map
    assert "pii_token_map" not in result
    assert result["contact"]["name"] == "[PII_NAME_AABBCCDD]"
    assert result["contact"]["phone_number"] == local_phone_token
    assert result["contact"]["email"] == local_email_token

    # Newly Rails-minted name token is registered in vault so TTS speaks the real name
    assert vault.unmask_for_tts("Нашла карточку для [PII_NAME_AABBCCDD].") == (
        "Нашла карточку для Гульнара."
    )
    assert "[PII_NAME_AABBCCDD]" in vault.mask_transcript("Запишите Гульнару на завтра")


@pytest.mark.asyncio
async def test_vault_masks_russian_and_kazakh_name_declensions_while_preserving_exclusions():
    vault = VoicePiiSessionVault(
        session_salt="42:303",
        token_map={
            "[PII_NAME_10000001]": "Дмитрий",
            "[PII_NAME_10000002]": "Игорь",
            "[PII_NAME_10000003]": "Алексей",
            "[PII_NAME_10000004]": "Сергей",
            "[PII_NAME_10000005]": "Николай",
            "[PII_NAME_10000006]": "Наиль",
            "[PII_NAME_10000007]": "Шамиль",
            "[PII_NAME_10000008]": "Иван",
            "[PII_NAME_10000009]": "Александр",
            "[PII_NAME_1000000A]": "Анна",
            "[PII_NAME_1000000B]": "Мария",
            "[PII_NAME_1000000C]": "Алия",
            "[PII_NAME_1000000D]": "Иванов",
            "[PII_NAME_1000000E]": "Петровский",
            "[PII_NAME_1000000F]": "Лев",
        },
    )

    cases = [
        ("Дмитрия Дмитрию Дмитрием Дмитрии Дмитрийге Дмитрийдің", "[PII_NAME_10000001]"),
        ("Игоря Игорю Игорем Игоре Игорьдің", "[PII_NAME_10000002]"),
        ("Алексея Алексею Алексеем Алексее", "[PII_NAME_10000003]"),
        ("Сергея Сергею Сергеем Сергее", "[PII_NAME_10000004]"),
        ("Николая Николаю Николаем Николае", "[PII_NAME_10000005]"),
        ("Наиля Наилю Наилем Наиле", "[PII_NAME_10000006]"),
        ("Шамиля Шамилю Шамилем Шамиле", "[PII_NAME_10000007]"),
        ("Ивана Ивану Иваном Иване Иванға", "[PII_NAME_10000008]"),
        ("Александра Александру Александром Александре", "[PII_NAME_10000009]"),
        ("Анны Анне Анну Анной Аннаға", "[PII_NAME_1000000A]"),
        ("Марии Марию Марией Марияға", "[PII_NAME_1000000B]"),
        ("Алии Алию Алией Алияға Алияның", "[PII_NAME_1000000C]"),
        ("Иванова Иванову Ивановым Ивановой", "[PII_NAME_1000000D]"),
        ("Петровского Петровскому Петровским Петровской Петровскую", "[PII_NAME_1000000E]"),
        ("Лев Льва Льву Львом Льве", "[PII_NAME_1000000F]"),
    ]
    for sample, expected_token in cases:
        masked = vault.mask_transcript(sample)
        tokens = masked.split()
        assert tokens == [expected_token] * len(sample.split()), (
            f"Expected {expected_token} for all words in {sample!r}, got {masked!r}"
        )

    # Through CascadePiiMaskingProcessor STT frame, medical/side words stay intact
    processor = CascadePiiMaskingProcessor(vault)
    emitted: list[Frame] = []

    async def capture(frame: Frame, direction: FrameDirection = FrameDirection.DOWNSTREAM):
        emitted.append(frame)

    processor.push_frame = capture  # type: ignore[method-assign]
    await processor.process_frame(
        TranscriptionFrame(
            text="Запишите Дмитрия и Игоря, болит левое колено и левая рука, у Льва температура",
            user_id="u1",
            timestamp="0",
        ),
        FrameDirection.DOWNSTREAM,
    )
    out_text = emitted[0].text
    assert "Дмитрия" not in out_text
    assert "Игоря" not in out_text
    assert "Льва" not in out_text
    assert "[PII_NAME_10000001]" in out_text
    assert "[PII_NAME_10000002]" in out_text
    assert "[PII_NAME_1000000F]" in out_text
    assert "левое колено" in out_text
    assert "левая рука" in out_text


def test_vault_bare_geo_phone_context_parity_and_clinic_public_phones():
    vault = VoicePiiSessionVault(
        session_salt="42:404",
        public_phones=["+77272509988"],
    )

    # All explicit RU/KK/EN phone contexts mask 10-digit bare landlines
    for phrase in [
        "Тел. 7272501234",
        "Тел: 7272501234",
        "Телефон: 4951234567",
        "Телефон нөмірім 7272501234",
        "Нөмірім 7272501234",
        "Байланыс нөмірі: 7272501234",
        "Позвоните на 4951234567",
        "Перезвоните на 4951234567",
        "Наберите 4951234567",
        "Звоните 4951234567",
        "Номер телефона: 4951234567",
        "Сотовый: 4951234567",
        "Мобильный: 4951234567",
        "Phone: 4951234567",
        "Call 4951234567",
    ]:
        masked = vault.mask_transcript(phrase)
        assert "7272501234" not in masked and "4951234567" not in masked, (
            f"Expected bare phone to be masked in {phrase!r}, got {masked!r}"
        )
        assert "[PII_PHONE_" in masked

    # Non-phone numbers, dates, times, prices remain untouched
    for safe_phrase in [
        "Номер заказа 4951234567",
        "Заказ № 4951234567",
        "Договор № 4951234567",
        "Счёт № 4951234567",
        "Номер договора 4951234567",
        "Номер счета 4951234567",
        "Тапсырыс нөмірі 7272501234",
        "Дата 26.11.2026 в 14:30, цена 150000 тг",
    ]:
        assert vault.mask_transcript(safe_phrase) == safe_phrase

    # Clinic public reception phone is NEVER masked, even after "Телефон:" or with +7
    assert vault.mask_transcript("Телефон: 7272509988") == "Телефон: 7272509988"
    assert vault.mask_transcript("Телефон: +7 (727) 250-99-88") == "Телефон: +7 (727) 250-99-88"

    # VoiceContext propagates public_phones into build_pipeline's VoicePiiSessionVault
    ctx = VoiceContext.model_validate(
        {
            "call_ref": "call-public-phone-1",
            "account_id": 42,
            "call_session_id": 99,
            "public_phones": ["+77272509988"],
            "ai": {
                "provider": "fish",
                "stt_provider": "elevenlabs",
                "model": "openai/gpt-5.4-mini",
                "voice": "fish-voice-ref",
                "language": "ru-KZ",
                "system_prompt": "Вы голосовой ассистент клиники.",
            },
            "tools": [],
        }
    )
    assembly = build_pipeline(
        context=ctx,
        state=MagicMock(),
        recorder=None,
        runtime_stream=MagicMock(),
        settings=_settings(),
    )
    assert assembly.pii_vault is not None
    assert assembly.pii_vault.mask_transcript("Телефон: 7272509988") == "Телефон: 7272509988"
    assert "[PII_PHONE_" in assembly.pii_vault.mask_transcript("Телефон: 7272501234")


def test_vault_multiword_phone_context_prefixes_and_exclusions():
    vault = VoicePiiSessionVault(
        session_salt="42:405",
        public_phones=["+77272509988"],
    )

    for phrase in [
        "Телефон для связи: 7272123456",
        "Телефон для обратной связи: 7272123456",
        "Тел. для связи: 7272123456",
        "Тел для связи: 7272123456",
        "Номер для связи: 7272123456",
        "Номер телефона для связи: 7272123456",
        "Контактный телефон для связи: 7272123456",
        "Контактный номер для связи: 7272123456",
        "Рабочий телефон: 7272123456",
        "Городской телефон: 7272123456",
        "Байланыс телефоны: 7272123456",
        "Байланыс нөмірі: 7272123456",
        "Байланыс үшін телефон: 7272123456",
        "Phone number: 7272123456",
        "Contact phone: 7272123456",
        "Phone for callback: 7272123456",
    ]:
        masked = vault.mask_transcript(phrase)
        assert "7272123456" not in masked, f"Expected masked phone in {phrase!r}, got {masked!r}"
        assert "[PII_PHONE_" in masked

    for safe_phrase in [
        "Номер заказа: 7272123456",
        "Order number: 7272123456",
        "Тапсырыс нөмірі: 7272123456",
    ]:
        assert vault.mask_transcript(safe_phrase) == safe_phrase

    assert vault.mask_transcript("Телефон для связи: 7272509988") == "Телефон для связи: 7272509988"


def test_outbound_call_defensively_excludes_patient_phone_from_public_allowlist():
    patient_phone = "+77015554321"
    clinic_phone = "+77272509988"

    # Even if a polluted allowlist contains the patient's phone alongside token_map,
    # patient phone must ALWAYS be masked to its token while clinic phone stays public.
    vault = VoicePiiSessionVault(
        session_salt="42:406",
        token_map={"[PII_PHONE_DEADBEEF]": patient_phone},
        public_phones=[clinic_phone, patient_phone],
    )
    assert vault.mask_transcript(f"Мой номер {patient_phone}") == "Мой номер [PII_PHONE_DEADBEEF]"
    assert vault.mask_transcript(f"Клиника {clinic_phone}") == f"Клиника {clinic_phone}"

    # Outbound VoiceContext excludes the callee (to_number / ingress_number) even without token_map
    ctx = VoiceContext.model_validate(
        {
            "call_ref": "call-outbound-pii-1",
            "account_id": 42,
            "call_session_id": 100,
            "direction": "outbound",
            "caller_number": clinic_phone,
            "ingress_number": patient_phone,
            "public_phones": [clinic_phone, patient_phone],
            "ai": {
                "provider": "fish",
                "stt_provider": "elevenlabs",
                "model": "openai/gpt-5.4-mini",
                "voice": "fish-voice-ref",
                "language": "ru-KZ",
                "system_prompt": "Вы голосовой ассистент клиники.",
            },
            "tools": [],
        }
    )
    assembly = build_pipeline(
        context=ctx,
        state=MagicMock(),
        recorder=None,
        runtime_stream=MagicMock(),
        settings=_settings(),
    )
    assert assembly.pii_vault is not None
    masked_patient = assembly.pii_vault.mask_transcript(f"Перезвоните на {patient_phone}")
    assert "7015554321" not in masked_patient
    assert "[PII_PHONE_" in masked_patient
    assert (
        assembly.pii_vault.mask_transcript(f"Регистратура {clinic_phone}")
        == f"Регистратура {clinic_phone}"
    )


def test_vault_nbsp_and_order_number_after_phone_keyword_parity():
    vault = VoicePiiSessionVault(session_salt="42:407", public_phones=["+77272509988"])

    for phrase in [
        "Телефон для связи:\u00A07272123456",
        "Contact phone:\u202F7272123456",
        "Телефон\u00A0для\u202Fсвязи:\u00A07272123456",
        "Телефон клиента:\u00A07272123456",
    ]:
        masked = vault.mask_transcript(phrase)
        assert "7272123456" not in masked, f"Expected masked phone in {phrase!r}, got {masked!r}"
        assert "[PII_PHONE_" in masked

    for safe_phrase in [
        "Для проверки нужны телефон и номер заказа: 1234567890",
        "Для проверки нужны телефон и номер заказа: 7272123456",
        "Для проверки нужны телефон и номер заказа: 4951234567",
        "Нужны телефон для связи и номер заказа: 7272123456",
        "Contact phone and order number: 7272123456",
        "Телефон мен тапсырыс нөмірі: 7272123456",
    ]:
        assert vault.mask_transcript(safe_phrase) == safe_phrase

    assert (
        vault.mask_transcript("Телефон для связи:\u00A07272509988")
        == "Телефон для связи:\u00A07272509988"
    )


@pytest.mark.asyncio
async def test_vault_and_cascade_mask_geo_phones_after_natural_modifiers_parity():
    vault = VoicePiiSessionVault(session_salt="42:408", public_phones=["+77272509988"])

    for phrase in [
        "Телефон ребёнка: 7272123456",
        "Телефон для экстренной связи: 7272123456",
        "Телефон мамы 7272123456",
        "Телефон супруга: 7272123456",
        "Городской телефон: 7272123456",
        "Рабочий телефон дома: 7272123456",
        "Телефон доверенного лица: 7272123456",
        "Emergency contact phone: 7272123456",
        "Child's phone: 7272123456",
        "Phone for emergency contact: 7272123456",
        "Баланың телефоны: 7272123456",
        "Телефон\u00A0ребёнка:\u202F7272123456",
    ]:
        masked = vault.mask_transcript(phrase)
        assert "7272123456" not in masked, f"Expected masked phone in {phrase!r}, got {masked!r}"
        assert "[PII_PHONE_" in masked

    for safe_phrase in [
        "Для проверки нужны телефон и номер заказа: 1234567890",
        "Для проверки нужны телефон и номер заказа: 7272123456",
        "Phone and order number: 7272123456",
        "Телефон және тапсырыс нөмірі: 7272123456",
        "Телефон и артикул: 7272123456",
        "Телефон и код подтверждения: 7272123456",
        "Телефон для экстренной связи: 7272509988",
    ]:
        assert vault.mask_transcript(safe_phrase) == safe_phrase

    # Verify CascadePiiMaskingProcessor masks natural modifier utterances before LLM
    emitted: list[Frame] = []

    class _Collector(FrameProcessor):
        async def process_frame(self, frame: Frame, direction: FrameDirection) -> None:
            await super().process_frame(frame, direction)
            emitted.append(frame)
            await self.push_frame(frame, direction)

    pipeline = Pipeline([CascadePiiMaskingProcessor(vault), _Collector()])
    task = PipelineTask(pipeline, enable_rtvi=False)
    for utterance in [
        "Телефон ребёнка: 7272123456",
        "Телефон для экстренной связи: 7272123456",
    ]:
        await task.queue_frame(TranscriptionFrame(text=utterance, user_id="u1", timestamp="0"))
    await task.queue_frame(EndFrame())
    await PipelineRunner(handle_sigint=False).run(task)

    transcripts = [f.text for f in emitted if isinstance(f, TranscriptionFrame)]
    assert len(transcripts) == 2
    for text in transcripts:
        assert "7272123456" not in text
        assert "[PII_PHONE_" in text


@pytest.mark.asyncio
async def test_vault_and_cascade_mask_geo_phones_after_extended_natural_phrases_r7_parity():
    vault = VoicePiiSessionVault(session_salt="42:409", public_phones=["+77272509988"])

    for phrase in [
        "Телефон для связи с мамой: 7272123456",
        "Контактный номер мамы: 7272123456",
        "Телефон для экстренной связи ребёнка: 7272123456",
        "Телефон для экстренной связи с мамой: 7272123456",
        "Контактный номер для экстренной связи с представителем: 7272123456",
        "Дополнительный номер телефона для экстренной связи с представителем: 7272123456",
        "Рабочий номер мужа: 7272123456",
        "Домашний номер ребёнка: 7272123456",
        "Личный номер пациента: 7272123456",
        "Запасной номер для связи с папой: 7272123456",
        "Экстренный номер представителя: 7272123456",
        "Номер телефона для связи с мамой: 7272123456",
        "Номер для связи с мамой: 7272123456",
        "Номер экстренной связи с мамой: 7272123456",
        "Контакт для связи с мамой: 7272123456",
        "Ватсап мамы: 7272123456",
        "Телефон (мама): 7272123456",
        "Контактный номер (мама): 7272123456",
        "Contact number of mom: 7272123456",
        "Emergency contact number for child: 7272123456",
        "Байланыс нөмірі анасының: 7272123456",
        "Телефон\u00A0для\u00A0связи\u00A0с\u00A0мамой:\u202F7272123456",
        "Контактный\u00A0номер\u202Fмамы:\u00A07272123456",
    ]:
        masked = vault.mask_transcript(phrase)
        assert "7272123456" not in masked, f"Expected masked phone in {phrase!r}, got {masked!r}"
        assert "[PII_PHONE_" in masked

    for safe_phrase in [
        "Контактный номер и номер заказа: 7272123456",
        "Контактный номер и артикул товара: 7272123456",
        "Контактный номер и код подтверждения: 7272123456",
        "Телефон и промокод: 7272123456",
        "Телефон (артикул): 7272123456",
        "Мой номер заказа: 7272123456",
        "Contact number and order number: 7272123456",
        "Байланыс нөмірі және тапсырыс нөмірі: 7272123456",
        "Телефон для связи с мамой: 7272509988",
        "Контактный номер мамы: 7272509988",
        "Телефон для экстренной связи ребёнка: 7272509988",
    ]:
        assert vault.mask_transcript(safe_phrase) == safe_phrase

    emitted: list[Frame] = []

    class _Collector(FrameProcessor):
        async def process_frame(self, frame: Frame, direction: FrameDirection) -> None:
            await super().process_frame(frame, direction)
            emitted.append(frame)
            await self.push_frame(frame, direction)

    pipeline = Pipeline([CascadePiiMaskingProcessor(vault), _Collector()])
    task = PipelineTask(pipeline, enable_rtvi=False)
    for utterance in [
        "Телефон для связи с мамой: 7272123456",
        "Контактный номер мамы: 7272123456",
        "Телефон для экстренной связи ребёнка: 7272123456",
    ]:
        await task.queue_frame(TranscriptionFrame(text=utterance, user_id="u1", timestamp="0"))
    await task.queue_frame(EndFrame())
    await PipelineRunner(handle_sigint=False).run(task)

    transcripts = [f.text for f in emitted if isinstance(f, TranscriptionFrame)]
    assert len(transcripts) == 3
    for text in transcripts:
        assert "7272123456" not in text
        assert "[PII_PHONE_" in text


@pytest.mark.asyncio
async def test_vault_and_cascade_mask_geo_phones_across_parenthetical_and_long_clauses_r8_parity():
    vault = VoicePiiSessionVault(session_salt="42:410", public_phones=["+77272509988"])

    r8_phrases = [
        "Телефон (резервный) для экстренной связи 7272123456",
        "Контактный номер для связи (мамы или папы) 7272123456",
        (
            "Дополнительный номер для экстренной связи с законным представителем "
            "(сотрудник социального учреждения) 7272123456"
        ),
        "Телефон: (мама) 7272123456",
        "Телефон(мама) 7272123456",
        "Номер родителя (мама) 7272123456",
        "Номер для экстренной связи (мама) 7272123456",
    ]

    for phrase in [
        *r8_phrases,
        "Телефон: (резервный) для экстренной связи: 7272123456",
        "Тел.(мама) 7272123456",
        "Заказ оформлен. Тел. (мама) 7272123456",
        (
            "Дополнительный\u00A0номер\u202Fдля\u00A0экстренной\u00A0связи\u00A0с\u00A0"
            "законным\u00A0представителем\u00A0(сотрудник\u00A0социального\u00A0учреждения)\u00A07272123456"
        ),
        "Contact number for emergency contact (mother or father): 7272123456",
        "Байланыс нөмірі (анасы немесе әкесі): 7272123456",
    ]:
        masked = vault.mask_transcript(phrase)
        assert "7272123456" not in masked, f"Expected masked phone in {phrase!r}, got {masked!r}"
        assert "[PII_PHONE_" in masked

    for safe_phrase in [
        "Телефон (артикул): 7272123456",
        "Телефон: (артикул) 7272123456",
        "Телефон(артикул) 7272123456",
        "Телефон (код): 7272123456",
        "Телефон (код доступа и активации): 7272123456",
        "Телефон (номер заказа): 7272123456",
        "Контактный номер и номер заказа (срочный): 7272123456",
        "Номер заказа (мама): 7272123456",
        "Phone (SKU): 7272123456",
        "Телефон (тапсырыс нөмірі): 7272123456",
        "У меня новый телефон. (Комментарий) 7272123456",
        "Телефон мамы.\n7272123456",
        "Телефон (резервный) для экстренной связи 7272509988",
        (
            "Дополнительный номер для экстренной связи с законным представителем "
            "(сотрудник социального учреждения) 7272509988"
        ),
        "Телефон: (мама) 7272509988",
        "Телефон(мама) 7272509988",
        "Номер родителя (мама) 7272509988",
    ]:
        assert vault.mask_transcript(safe_phrase) == safe_phrase

    emitted: list[Frame] = []

    class _Collector(FrameProcessor):
        async def process_frame(self, frame: Frame, direction: FrameDirection) -> None:
            await super().process_frame(frame, direction)
            emitted.append(frame)
            await self.push_frame(frame, direction)

    pipeline = Pipeline([CascadePiiMaskingProcessor(vault), _Collector()])
    task = PipelineTask(pipeline, enable_rtvi=False)
    for utterance in r8_phrases:
        await task.queue_frame(TranscriptionFrame(text=utterance, user_id="u1", timestamp="0"))
    await task.queue_frame(EndFrame())
    await PipelineRunner(handle_sigint=False).run(task)

    transcripts = [f.text for f in emitted if isinstance(f, TranscriptionFrame)]
    assert len(transcripts) == len(r8_phrases)
    for text in transcripts:
        assert "7272123456" not in text
        assert "[PII_PHONE_" in text


@pytest.mark.asyncio
async def test_vault_and_cascade_mask_geo_phones_colon_newlines_r9_parity():
    vault = VoicePiiSessionVault(session_salt="42:411", public_phones=["+77272509988"])

    r9_newline_phrases = [
        "Телефон:\n7272123456",
        "Телефон:\r\n7272123456",
        "Телефон:\n  7272123456",
        "Phone:\n7272123456",
        "Phone:\r\n  7272123456",
    ]

    for phrase in [
        *r9_newline_phrases,
        "Телефон: \n\t7272123456",
        "Телефон (мамы):\n  7272123456",
        "Тел.:\n7272123456",
        "Байланыс нөмірі:\n7272123456",
        "Телефон нөмірі:\r\n  7272123456",
        "Телефон: 727-212-34-56",
        "Заказ 123, звоните 727-212-34-56",
    ]:
        masked = vault.mask_transcript(phrase)
        assert "7272123456" not in masked, f"Expected masked phone in {phrase!r}, got {masked!r}"
        assert "727-212-34-56" not in masked, f"Expected masked phone in {phrase!r}, got {masked!r}"
        assert "[PII_PHONE_" in masked

    for safe_phrase in [
        "Телефон:\nНомер заказа: 7272123456",
        "Телефон клиента записан.\nНомер заказа: 7272123456",
        "Заказ:\n7272123456",
        "Номер заказа:\r\n  7272123456",
        "Код:\n7272123456",
        "Order:\r\n  7272123456",
        "Телефон (артикул):\n7272123456",
        "Телефон:\n7272509988",
        "Телефон мамы.\n7272123456",
        "Номер заказа: 727-212-34-56",
        "Order number: 495-123-45-67",
        "Заказ: 701-234-56-78",
        "Номер заказа:\n727-212-34-56",
    ]:
        assert vault.mask_transcript(safe_phrase) == safe_phrase

    assert "[PII_PHONE_" in vault.mask_transcript("Номер заказа: +7 701 234-56-78")

    emitted: list[Frame] = []

    class _Collector(FrameProcessor):
        async def process_frame(self, frame: Frame, direction: FrameDirection) -> None:
            await super().process_frame(frame, direction)
            emitted.append(frame)
            await self.push_frame(frame, direction)

    pipeline = Pipeline([CascadePiiMaskingProcessor(vault), _Collector()])
    task = PipelineTask(pipeline, enable_rtvi=False)
    for utterance in r9_newline_phrases:
        await task.queue_frame(TranscriptionFrame(text=utterance, user_id="u1", timestamp="0"))
    await task.queue_frame(EndFrame())
    await PipelineRunner(handle_sigint=False).run(task)

    transcripts = [f.text for f in emitted if isinstance(f, TranscriptionFrame)]
    assert len(transcripts) == len(r9_newline_phrases)
    for text in transcripts:
        assert "7272123456" not in text
        assert "[PII_PHONE_" in text


@pytest.mark.asyncio
async def test_vault_and_cascade_mask_order_clarification_phones_r10_parity() -> None:
    """QA R10 P1 #1: phone labels mentioning order clarification/confirmation must mask."""
    vault = VoicePiiSessionVault(
        session_salt="acc:r10-phone-order",
        public_phones=["+77272509988"],
    )

    must_mask = [
        "Телефон для уточнения заказа: 727-212-34-56",
        "Phone for questions about the order: 727-212-34-56",
        "Телефон для подтверждения заказа:\n727-212-34-56",
        "Телефон для уточнения заказа: 7272123456",
        "Телефон по заказу: 727-212-34-56",
        "Байланыс нөмірі тапсырыс бойынша: 727-212-34-56",
    ]
    for phrase in must_mask:
        masked = vault.mask_transcript(phrase)
        assert "[PII_PHONE_" in masked, f"Expected masked phone in {phrase!r}, got {masked!r}"
        assert "727-212-34-56" not in masked
        assert "7272123456" not in masked

    must_stay_open = [
        "Номер заказа: 727-212-34-56",
        "Order #: 727-212-34-56",
        "Order ID: 727-212-34-56",
        "Заказ №: 727-212-34-56",
        "Артикул: 727-212-34-56",
        "Код: 727-212-34-56",
        "Телефон:\nНомер заказа: 727-212-34-56",
        "Заказ:\n727-212-34-56",
        "Телефон (номер заказа): 727-212-34-56",
        "Phone (SKU): 727-212-34-56",
        "Телефон для уточнения заказа: 727-250-99-88",
    ]
    for safe_phrase in must_stay_open:
        assert vault.mask_transcript(safe_phrase) == safe_phrase

    emitted: list[Frame] = []

    class _Collector(FrameProcessor):
        async def process_frame(self, frame: Frame, direction: FrameDirection) -> None:
            await super().process_frame(frame, direction)
            emitted.append(frame)
            await self.push_frame(frame, direction)

    pipeline = Pipeline([CascadePiiMaskingProcessor(vault), _Collector()])
    task = PipelineTask(pipeline, enable_rtvi=False)
    for utterance in must_mask + must_stay_open:
        await task.queue_frame(TranscriptionFrame(text=utterance, user_id="u1", timestamp="0"))
    await task.queue_frame(EndFrame())
    await PipelineRunner(handle_sigint=False).run(task)

    transcripts = [f.text for f in emitted if isinstance(f, TranscriptionFrame)]
    expected = [vault.mask_transcript(u) for u in must_mask + must_stay_open]
    assert transcripts == expected


def test_vault_public_names_protects_clinic_doctors_and_keeps_namesake_patient_masked() -> None:
    """Clinic doctor whitelist protects RU/KK inflections without weakening namesake patient PII."""
    vault = VoicePiiSessionVault(
        session_salt="acc:r10-doctors",
        public_names=["Сарсенов Ерлан", "Мирзоев Бахтияр", "Иванова Анна"],
        token_map={
            "[PII_NAME_11111111]": "Сарсенов Алмас",
            "[PII_NAME_22222222]": "Сарсенов",
            "[PII_NAME_33333333]": "Алмас",
            "[PII_NAME_44444444]": "Лев",
        },
    )

    # Clinic doctor mentions (RU prepositions/cases and KK postpositions) stay open
    assert "Сарсенову Ерлану" in vault.mask_transcript("Запишите к Сарсенову Ерлану")
    assert "врачу Сарсенову" in vault.mask_transcript("Подойдите к врачу Сарсенову")
    assert "к Сарсенову" in vault.mask_transcript("Запись к Сарсенову на 10:00")
    assert "Сарсенов дәрігерінің" in vault.mask_transcript("Сарсенов дәрігерінің қабылдауы")
    assert "Мирзоев дәрігерінің" in vault.mask_transcript("Мирзоев дәрігерінің кестесі")
    assert "Ивановқа" in vault.mask_transcript("Ивановқа жазыламын")

    # Namesake patient stays strictly masked outside doctor context
    patient_masked = vault.mask_transcript("Пациент Сарсенов Алмас подтвердил визит")
    assert "[PII_NAME_11111111]" in patient_masked
    assert "Сарсенов" not in patient_masked
    assert "Алмас" not in patient_masked

    surname_only = vault.mask_transcript("Пациент Сарсенов опаздывает на 5 минут")
    assert "[PII_NAME_22222222]" in surname_only
    assert "Сарсенов" not in surname_only

    # Non-doctor patient after preposition "у " must STILL be masked
    assert vault.mask_transcript("у Льва температура") == "у [PII_NAME_44444444] температура"


@pytest.mark.asyncio
async def test_vault_and_cascade_mask_phone_purpose_with_order_number_or_code_r11_parity() -> None:
    """QA R11 P1 #1: phone-purpose labels mentioning order number/code/SKU must mask."""
    vault = VoicePiiSessionVault(
        session_salt="acc:r11-phone-purpose",
        public_phones=["+77272509988"],
    )

    must_mask = [
        "Телефон для уточнения номера заказа: 727-212-34-56",
        "Телефон для уточнения номера заказа: 7272123456",
        "Телефон для сверки кода подтверждения заказа: 727-212-34-56",
        "Телефон для сверки кода подтверждения заказа: 7272123456",
        "Phone for questions about the order number: 727-212-34-56",
        "Phone for questions about the order number: 7272123456",
        "Номер телефона для уточнения номера заказа: 727-212-34-56",
        "Контактный телефон для проверки кода заказа: 7272123456",
        "Мобильный для уточнения номера договора: 727-212-34-56",
        "Тел. для уточнения артикула товара: 7272123456",
        "Phone for verifying the order confirmation code: 727-212-34-56",
        "Contact phone for checking order code: 7272123456",
        "Байланыс нөмірі тапсырыс нөмірін нақтылау үшін: 727-212-34-56",
        "Телефон для сверки кода подтверждения заказа:\n727-212-34-56",
    ]
    for phrase in must_mask:
        masked = vault.mask_transcript(phrase)
        assert "[PII_PHONE_" in masked, f"Expected masked phone in {phrase!r}, got {masked!r}"
        assert "727-212-34-56" not in masked
        assert "7272123456" not in masked

    must_stay_open = [
        "Номер заказа: 727-212-34-56",
        "Артикул: 727-212-34-56",
        "Код подтверждения: 727-212-34-56",
        "Order number: 727-212-34-56",
        "Телефон для связи и номер заказа: 727-212-34-56",
        "Телефон для связи, номер заказа: 727-212-34-56",
        "Телефон (номер заказа): 727-212-34-56",
        "Телефон для уточнения номера заказа: 727-250-99-88",
    ]
    for safe_phrase in must_stay_open:
        assert vault.mask_transcript(safe_phrase) == safe_phrase

    emitted: list[Frame] = []

    class _Collector(FrameProcessor):
        async def process_frame(self, frame: Frame, direction: FrameDirection) -> None:
            await super().process_frame(frame, direction)
            emitted.append(frame)
            await self.push_frame(frame, direction)

    pipeline = Pipeline([CascadePiiMaskingProcessor(vault), _Collector()])
    task = PipelineTask(pipeline, enable_rtvi=False)
    for utterance in must_mask + must_stay_open:
        await task.queue_frame(TranscriptionFrame(text=utterance, user_id="u1", timestamp="0"))
    await task.queue_frame(EndFrame())
    await PipelineRunner(handle_sigint=False).run(task)

    transcripts = [f.text for f in emitted if isinstance(f, TranscriptionFrame)]
    expected = [vault.mask_transcript(u) for u in must_mask + must_stay_open]
    assert transcripts == expected


def test_vault_namesake_bare_prepositions_and_structured_role_priority_r11() -> None:
    """QA R11 P1 #3: bare prepositions mask namesake patients; field role wins on collisions."""
    vault = VoicePiiSessionVault(
        session_salt="acc:r11-doc-collision",
        public_names=["Сарсенов Ерлан", "Сарсенов", "Мирзоев Бахтияр"],
        token_map={
            "[PII_NAME_11111111]": "Сарсенов",
            "[PII_NAME_22222222]": "Алмас",
        },
    )

    assert vault.mask_transcript("У Сарсенова температура") == "У [PII_NAME_11111111] температура"
    assert (
        vault.mask_transcript("Поднимитесь к Сарсенову домой")
        == "Поднимитесь к [PII_NAME_11111111] домой"
    )
    assert vault.mask_transcript("Запись к Сарсенову на 10:00") == "Запись к Сарсенову на 10:00"
    assert vault.mask_transcript("Приём у Сарсенова в 14:00") == "Приём у Сарсенова в 14:00"
    assert vault.mask_transcript("Врач Сарсенов принимает") == "Врач Сарсенов принимает"

    masked_tool = vault.mask_tool_result(
        {
            "client_last_name": "Мирзоев",
            "specialist": "Сарсенов",
            "resource_name": "Сарсенов",
        }
    )
    assert masked_tool["client_last_name"].startswith("[PII_NAME_")
    assert masked_tool["specialist"] == "Сарсенов"
    assert masked_tool["resource_name"] == "Сарсенов"
    assert vault.mask_transcript("У Мирзоева температура") == (
        f"У {masked_tool['client_last_name']} температура"
    )

    injected = vault.mask_tool_result({"specialist": "Алмас"})
    assert injected["specialist"] == "[PII_NAME_22222222]"


@pytest.mark.asyncio
async def test_vault_and_cascade_mask_extended_phone_captions_r12_p1_1_parity() -> None:
    """QA R12 P1 #1: extended captions with conjunctions, №/#, and long clauses mask phones."""
    vault = VoicePiiSessionVault(
        session_salt="acc:r12-phone-extended",
        public_phones=["+77272509988"],
    )

    extended_phone_captions = [
        "Телефон для сверки номера или кода заказа: 7272123456",
        "Телефон для сверки номера или кода заказа: 727-212-34-56",
        "Телефон для уточнения номера и кода заказа: 7272123456",
        "Телефон для проверки номера или кода подтверждения заказа: 727-212-34-56",
        "Телефон для сверки № заказа: 7272123456",
        "Телефон для сверки № или кода заказа: 727-212-34-56",
        "Телефон для уточнения № заказа или кода подтверждения: 7272123456",
        "Телефон для проверки заказа № 12345 или кода подтверждения: 7272123456",
        "Телефон для сверки номера, кода или артикула заказа: 727-212-34-56",
        "Телефон для уточнения номера/кода заказа: 7272123456",
        "Телефон для сверки номера заказа и/или кода подтверждения: 727-212-34-56",
        (
            "Контактный телефон клиента для уточнения и сверки номера, кода подтверждения "
            "или артикула оформленного заказа: 7272123456"
        ),
        (
            "Рабочий телефон менеджера для обратной связи по вопросам уточнения номера "
            "или кода договора и заказа: 727-212-34-56"
        ),
        "Номер телефона для связи и уточнения номера или кода заказа: 7272123456",
        "Номер для обратной связи по вопросам сверки номера или кода заказа: 7272123456",
        "Телефон (для сверки номера или кода заказа): 7272123456",
        "Телефон (рабочий) для сверки номера или кода заказа: 727-212-34-56",
        "Телефон (уточнение номера или кода заказа): 7272123456",
        "Телефон, чтобы уточнить номер или код заказа: 7272123456",
        "Телефон для того, чтобы сверить № или код заказа: 727-212-34-56",
        "Телефон, по которому можно уточнить номер или код заказа: 7272123456",
        "Тел. для сверки № или кода заказа: 7272123456",
        "Телефон — для сверки номера или кода заказа: 727-212-34-56",
        "Телефон для сверки номера или кода заказа:\n7272123456",
        "Phone to verify the order number or confirmation code: 727-212-34-56",
        "Phone for checking order # or confirmation code: 7272123456",
        (
            "Contact phone number for questions about the order number, contract # "
            "or confirmation code: 727-212-34-56"
        ),
        "Phone for verifying order no. or confirmation code: 7272123456",
        "Байланыс нөмірі тапсырыс нөмірі немесе растау коды бойынша: 7272123456",
        "Байланыс телефоны тапсырыс № мен кодын нақтылау үшін: 727-212-34-56",
    ]
    assert len(extended_phone_captions) == 30
    for phrase in extended_phone_captions:
        masked = vault.mask_transcript(phrase)
        assert "[PII_PHONE_" in masked, f"Expected masked phone in {phrase!r}, got {masked!r}"
        assert "7272123456" not in masked
        assert "727-212-34-56" not in masked

    service_number_controls = [
        "Номер заказа: 727-212-34-56",
        "Номер заказа: 7272123456",
        "Заказ №: 727-212-34-56",
        "Заказ № 7272123456",
        "Заказ: 727-212-34-56",
        "Номер договора: 727-212-34-56",
        "Договор №: 7272123456",
        "Счёт: 727-212-34-56",
        "Лицевой счёт: 7272123456",
        "Артикул: 727-212-34-56",
        "Артикул товара: 7272123456",
        "Код: 727-212-34-56",
        "Код подтверждения: 727-212-34-56",
        "Код заказа: 7272123456",
        "Промокод: 727-212-34-56",
        "Полис: 727-212-34-56",
        "Талон: 7272123456",
        "Номер или код заказа: 727-212-34-56",
        "Order number: 495-123-45-67",
        "Order #: 727-212-34-56",
        "Order ID: 727-212-34-56",
        "SKU: 727-212-34-56",
        "Confirmation code: 727-212-34-56",
        "Телефон для связи и номер заказа: 727-212-34-56",
        "Телефон для связи, номер заказа: 727-212-34-56",
        "Phone for contact and order number: 727-212-34-56",
        "Телефон (номер заказа): 727-212-34-56",
        "Phone (SKU): 727-212-34-56",
        "Телефон:\nНомер заказа: 727-212-34-56",
        "Позвоните по телефону и назовите номер заказа: 727-212-34-56",
    ]
    assert len(service_number_controls) == 30
    for safe_phrase in service_number_controls:
        assert vault.mask_transcript(safe_phrase) == safe_phrase

    public_phone_controls = [
        "Телефон клиники: +7 727 250-99-88",
        "Регистратура: 8 (727) 250-99-88",
        "Колл-центр: 727-250-99-88",
        "Телефон: 7272509988",
        "Телефон для сверки номера или кода заказа: 7272509988",
        "Телефон для сверки номера или кода заказа: 727-250-99-88",
        "Телефон для уточнения № заказа или кода подтверждения: 7272509988",
        "Phone to verify the order number or confirmation code: 727-250-99-88",
        "Байланыс нөмірі тапсырыс нөмірі немесе коды бойынша: 7272509988",
        "Телефон (для сверки номера или кода заказа): 7272509988",
        "Тел. для сверки № или кода заказа: 727-250-99-88",
        "Телефон:\n7272509988",
        "Звоните 7272509988",
        "Call us on +77272509988",
        "Наш контактный телефон: +7 (727) 250 99 88",
    ]
    assert len(public_phone_controls) == 15
    for pub_phrase in public_phone_controls:
        assert vault.mask_transcript(pub_phrase) == pub_phrase

    emitted: list[Frame] = []

    class _Collector(FrameProcessor):
        async def process_frame(self, frame: Frame, direction: FrameDirection) -> None:
            await super().process_frame(frame, direction)
            emitted.append(frame)
            await self.push_frame(frame, direction)

    pipeline = Pipeline([CascadePiiMaskingProcessor(vault), _Collector()])
    task = PipelineTask(pipeline, enable_rtvi=False)
    for phrase in extended_phone_captions[:5]:
        await task.queue_frame(TranscriptionFrame(text=phrase, user_id="u1", timestamp="0"))
    await task.queue_frame(EndFrame())
    await PipelineRunner(handle_sigint=False).run(task)
    transcripts = [f.text for f in emitted if isinstance(f, TranscriptionFrame)]
    assert len(transcripts) == 5
    for text in transcripts:
        assert "[PII_PHONE_" in text
        assert "7272123456" not in text
        assert "727-212-34-56" not in text


def test_patient_role_priority_and_exact_doctor_name_matching_r12_p1_2() -> None:
    """QA R12 P1 #2: patient fields never inherit doctor exemption and extra words stay masked."""
    vault = VoicePiiSessionVault(
        session_salt="acc:r12-doc-priority",
        public_names=["Сарсенов Ерлан", "Сарсенов"],
        token_map={
            "[PII_NAME_11111111]": "Сарсенов",
            "[PII_NAME_22222222]": "Алмас",
            "[PII_NAME_22222222] [PII_NAME_11111111]": "Алмас Сарсенов",
            "[PII_NAME_11111111] [PII_NAME_22222222]": "Сарсенов Алмас",
        },
    )

    patient_with_doc_ref = vault.mask_tool_result(
        {"patient": {"name": "Сарсенов", "resource_id": 12, "doctor": "Сарсенов"}}
    )
    assert patient_with_doc_ref["patient"]["name"] == "[PII_NAME_11111111]"
    assert patient_with_doc_ref["patient"]["doctor"] == "Сарсенов"

    contact_with_specialty = vault.mask_tool_result(
        {"contact": {"name": "Сарсенов", "specialty": "Кардиология"}}
    )
    assert contact_with_specialty["contact"]["name"] == "[PII_NAME_11111111]"

    flat_contact_card = vault.mask_tool_result(
        {"contact_id": 7, "name": "Сарсенов", "specialty": "Кардиология"}
    )
    assert flat_contact_card["name"] == "[PII_NAME_11111111]"

    bare_specialty_card = vault.mask_tool_result(
        {"id": 99, "name": "Сарсенов", "specialty": "Кардиология"}
    )
    assert bare_specialty_card["name"] == "[PII_NAME_11111111]"

    extra_word = vault.mask_tool_result({"specialist": "Сарсенов Ерлан Алмас"})
    assert extra_word["specialist"] == "Сарсенов Ерлан [PII_NAME_22222222]"
    assert vault.mask_transcript("Сарсенов Ерлан Алмас") == "Сарсенов Ерлан [PII_NAME_22222222]"

    verified = vault.mask_tool_result(
        {
            "resources": [{"id": 1, "name": "Сарсенов", "specialty": "Кардиология"}],
            "catalog": [
                {"ref": "resource:1", "data": {"name": "Сарсенов", "specialty": "Кардиология"}}
            ],
            "specialist": "Сарсенов",
        }
    )
    assert verified["resources"][0]["name"] == "Сарсенов"
    assert verified["catalog"][0]["data"]["name"] == "Сарсенов"
    assert verified["specialist"] == "Сарсенов"


def test_sanitize_llm_context_preserves_single_word_doctor_role_in_json_history_r12_p1_3() -> None:
    """QA R12 P1 #3: history reprocessing preserves confirmed single-word doctor roles in JSON."""
    vault = VoicePiiSessionVault(
        session_salt="acc:r12-history-json",
        public_names=["Сарсенов"],
        token_map={
            "[PII_NAME_11111111]": "Сарсенов",
            "[PII_NAME_22222222]": "Алмас",
        },
    )

    tool_payload = vault.mask_tool_result(
        {
            "specialist": "Сарсенов",
            "resources": [{"id": 1, "name": "Сарсенов", "specialty": "Кардиология"}],
            "patient": {"name": "Сарсенов", "first_name": "Алмас"},
        }
    )
    assert tool_payload["specialist"] == "Сарсенов"
    assert tool_payload["resources"][0]["name"] == "Сарсенов"
    assert tool_payload["patient"]["name"] == "[PII_NAME_11111111]"

    import json as _json

    serialized_tool = _json.dumps(tool_payload, ensure_ascii=False)
    llm_context = LLMContext(
        [
            {"role": "user", "content": "У Сарсенова температура, хочу к врачу Сарсенову"},
            {"role": "tool", "content": serialized_tool},
            {
                "role": "tool",
                "content": [
                    {
                        "type": "text",
                        "text": _json.dumps(
                            {
                                "specialist": "Сарсенов",
                                "patient_name": "Алмас Сарсенов",
                            },
                            ensure_ascii=False,
                        ),
                    }
                ],
            },
        ]
    )

    vault.sanitize_llm_context(llm_context)
    messages = llm_context.get_messages()
    assert messages[0]["content"] == "У [PII_NAME_11111111] температура, хочу к врачу Сарсенову"
    reprocessed_tool = _json.loads(messages[1]["content"])
    assert reprocessed_tool["specialist"] == "Сарсенов"
    assert reprocessed_tool["resources"][0]["name"] == "Сарсенов"
    assert reprocessed_tool["patient"]["name"] == "[PII_NAME_11111111]"
    reprocessed_part = _json.loads(messages[2]["content"][0]["text"])
    assert reprocessed_part["specialist"] == "Сарсенов"
    assert reprocessed_part["patient_name"] == "[PII_NAME_22222222] [PII_NAME_11111111]"


def test_full_name_takes_priority_over_opposite_gender_surname_in_both_orders_r12_p1_4() -> None:
    """QA R12 P1 #4: declined full name picks exact male/female token in both word orders."""
    vault = VoicePiiSessionVault(
        session_salt="acc:r12-gender-surname",
        token_map={
            "[PII_NAME_11111111]": "Марат",
            "[PII_NAME_22222222]": "Ахметов",
            "[PII_NAME_33333333]": "Айгерим",
            "[PII_NAME_44444444]": "Ахметова",
            "[PII_NAME_11111111] [PII_NAME_22222222]": "Марат Ахметов",
            "[PII_NAME_22222222] [PII_NAME_11111111]": "Ахметов Марат",
            "[PII_NAME_33333333] [PII_NAME_44444444]": "Айгерим Ахметова",
            "[PII_NAME_44444444] [PII_NAME_33333333]": "Ахметова Айгерим",
        },
    )

    forward = vault.mask_transcript("Запишите Марата Ахметова на завтра")
    reversed_order = vault.mask_transcript("Запишите Ахметова Марата на завтра")
    assert forward == "Запишите [PII_NAME_11111111] [PII_NAME_22222222] на завтра"
    assert reversed_order == "Запишите [PII_NAME_22222222] [PII_NAME_11111111] на завтра"
    assert vault.unmask_for_tts(forward) == "Запишите Марат Ахметов на завтра"
    assert vault.unmask_for_tts(reversed_order) == "Запишите Ахметов Марат на завтра"

    female_forward = vault.mask_transcript("Запишите Айгерим Ахметову на завтра")
    female_reversed = vault.mask_transcript("Запишите Ахметовой Айгерим на завтра")
    assert female_forward == "Запишите [PII_NAME_33333333] [PII_NAME_44444444] на завтра"
    assert female_reversed == "Запишите [PII_NAME_44444444] [PII_NAME_33333333] на завтра"


def test_r13_p1_1_phone_captions_parentheticals_and_directive_shifts() -> None:
    """QA R13 P1 #1: mask parenthetical/# phone captions and keep comma-shifted controls."""
    vault = VoicePiiSessionVault(
        session_salt="acc:r13-p1-1",
        public_phones=["+77273123456"],
    )
    phone_probes = [
        "Телефон для сверки номера заказа (или кода подтверждения): 7270000137",
        "Телефон для сверки заказа (код, номер договора): 7270000137",
        "Телефон №1 (основной, по заказу №45): 7270000137",
        "Телефон № 7270000137",
        "Phone #: 7270000137",
        "Callback number regarding order number (or verification code): 7270000137",
        "Байланыс телефоны тапсырыс нөмірі (немесе растау коды) бойынша: 7270000137",
    ]
    for probe in phone_probes:
        masked = vault.mask_transcript(probe)
        assert "7270000137" not in masked, f"Phone leaked: {probe} -> {masked}"
        assert "[PII_PHONE_" in masked

    service_controls = [
        "Позвоните для проверки записи, затем назовите номер заказа: 7270000137",
        "Позвоните для проверки записи, а затем скажите оператору код из смс: 7270000137",
        "Позвоните для проверки записи, при этом укажите номер счёта: 7270000137",
        "Телефон по заказу № 7270000137",
        "Телефон для сверки по заказу № 7270000137",
        "Call to check your appointment, then provide order number: 7270000137",
        "Тексеру үшін қоңырау шалыңыз, содан кейін тапсырыс нөмірін айтыңыз: 7270000137",
    ]
    for control in service_controls:
        assert vault.mask_transcript(control) == control

    public_probe = "Телефон клиники для сверки номера заказа (или кода подтверждения): 7273123456"
    assert vault.mask_transcript(public_probe) == public_probe


def test_r13_p1_2_unseeded_new_contact_name_in_contact_containers() -> None:
    """QA R13 P1 #2: pseudonymize unseeded contact names in contact dicts, lists, and JSON."""
    import json as _json

    vault = VoicePiiSessionVault(
        session_salt="acc:r13-p1-2",
        public_names=["Сарсенов"],
    )
    flat = vault.mask_tool_result(
        {"contact_id": 123, "name": "Нурлан Садыков", "resource_id": 7, "specialty": "Кардиолог"}
    )
    assert "Нурлан" not in flat["name"] and "Садыков" not in flat["name"]
    assert flat["name"].count("[PII_NAME_") == 2

    contacts_list = vault.mask_tool_result({"contacts": [{"name": "Нурлан Садыков"}]})
    assert contacts_list["contacts"][0]["name"] == flat["name"]

    nested = vault.mask_tool_result(
        {
            "patient": _json.dumps(
                {"name": "Нурлан Садыков", "specialty": "Кардиолог"}, ensure_ascii=False
            )
        }
    )
    assert _json.loads(nested["patient"])["name"] == flat["name"]


def test_r13_p1_3_confirmed_doctor_preserved_in_nested_json_and_delayed_tool_text() -> None:
    """QA R13 P1 #3: keep confirmed doctor in nested resources JSON and late tool results."""
    import json as _json

    from app.pipeline.tool_dialogue import _deferred_result_instruction, _late_result_instruction

    vault = VoicePiiSessionVault(
        session_salt="acc:r13-p1-3",
        token_map={
            "[PII_NAME_11111111]": "Сарсенов",
            "[PII_NAME_22222222]": "Алмас",
            "[PII_NAME_22222222] [PII_NAME_11111111]": "Алмас Сарсенов",
        },
        public_names=["Сарсенов Ерлан", "Сарсенов"],
    )
    nested = vault.mask_tool_result(
        {
            "resources": _json.dumps(
                [{"name": "Сарсенов", "specialty": "Кардиолог"}], ensure_ascii=False
            )
        }
    )
    assert _json.loads(nested["resources"])[0]["name"] == "Сарсенов"

    late_msg = _late_result_instruction(
        "scheduling_get_slots",
        {"ok": True, "resource_name": "Сарсенов", "patient_name": "Алмас Сарсенов"},
    )
    deferred_msg = _deferred_result_instruction(
        "scheduling_get_slots",
        {"ok": True, "resource_name": "Сарсенов", "patient_name": "Алмас Сарсенов"},
    )
    truncated_msg = (
        'Фоновая операция завершилась. Её результат: {"ok": true, "resource_name": "Сарсенов", '
        '"patient_name": "Алмас Сарсенов"…'
    )
    llm_context = LLMContext(
        [
            {"role": "user", "content": late_msg},
            {"role": "user", "content": deferred_msg},
            {"role": "user", "content": truncated_msg},
        ]
    )
    vault.sanitize_llm_context(llm_context)
    msgs = llm_context.get_messages()
    for msg in msgs[:2]:
        assert '"resource_name":"Сарсенов"' in msg["content"]
        assert '"patient_name":"[PII_NAME_22222222] [PII_NAME_11111111]"' in msg["content"]
    assert '"resource_name": "Сарсенов"' in msgs[2]["content"]
    assert '"patient_name": "[PII_NAME_22222222] [PII_NAME_11111111]"' in msgs[2]["content"]


def test_r13_p1_4_comma_and_narrow_nbsp_in_reversed_names() -> None:
    """QA R13 P1 #4: comma and narrow NBSP separators preserve full-name match and round-trip."""
    vault = VoicePiiSessionVault(
        session_salt="acc:r13-p1-4",
        token_map={
            "[PII_NAME_11111111]": "Марат",
            "[PII_NAME_22222222]": "Ахметов",
            "[PII_NAME_33333333]": "Айгерим",
            "[PII_NAME_44444444]": "Ахметова",
            "[PII_NAME_11111111] [PII_NAME_22222222]": "Марат Ахметов",
            "[PII_NAME_22222222] [PII_NAME_11111111]": "Ахметов Марат",
            "[PII_NAME_33333333] [PII_NAME_44444444]": "Айгерим Ахметова",
            "[PII_NAME_44444444] [PII_NAME_33333333]": "Ахметова Айгерим",
        },
    )
    comma_masked = vault.mask_transcript("Ахметова, Марата")
    nbsp_masked = vault.mask_transcript("Ахметова\u202fМарата")
    assert comma_masked == "[PII_NAME_22222222], [PII_NAME_11111111]"
    assert nbsp_masked == "[PII_NAME_22222222]\u202f[PII_NAME_11111111]"
    assert vault.unmask_for_tts(comma_masked) == "Ахметов, Марат"
    assert vault.unmask_for_tts(nbsp_masked) == "Ахметов\u202fМарат"


def test_r13_p1_6_protocol_named_keys_in_json_utterances_and_compact_json_p2_3() -> None:
    """QA R13 P1 #6 & P2 #3: mask PII in status/error/id JSON utterances as compact JSON."""
    import json as _json

    vault = VoicePiiSessionVault(
        session_salt="acc:r13-p1-6",
        token_map={
            "[PII_NAME_11111111]": "Алмас",
            "[PII_NAME_22222222]": "Сарсенов",
            "[PII_PHONE_33333333]": "+77270000137",
        },
    )
    utterance = _json.dumps(
        {
            "status": "Перезвоните +77270000137, Алмас Сарсенов",
            "error": "Перезвоните +77270000137, Алмас Сарсенов",
            "id": "Перезвоните +77270000137, Алмас Сарсенов",
        },
        ensure_ascii=False,
    )
    llm_context = LLMContext([{"role": "user", "content": utterance}])
    vault.sanitize_llm_context(llm_context)
    out = llm_context.get_messages()[0]["content"]
    assert "77270000137" not in out and "Алмас" not in out and "Сарсенов" not in out
    assert '":"' in out and '","' in out  # compact JSON parity with Ruby JSON.generate

    top = vault.mask_tool_result(
        {"status": "ok", "tool_call_id": "call_123", "operator_agent_aor": "sip:101@clinic.kz"}
    )
    assert top == {
        "status": "ok",
        "tool_call_id": "call_123",
        "operator_agent_aor": "sip:101@clinic.kz",
    }


def test_r14_p1_1_tight_number_signs_call_for_parens_and_directive_shifts() -> None:
    """QA R14 P1 #1: tight №/#/No., EN Call-for parens, and directive-shifted service IDs."""
    vault = VoicePiiSessionVault(
        session_salt="acc:r14-p1-1",
        public_phones=["+77272509988"],
    )
    must_mask = [
        "Телефон №7270000137",
        "Phone #7270000137",
        "Phone No.7270000137",
        "Phone No. 7270000137",
        "Тел. №7270000137",
        "Call for appointment confirmation (order number, verification code): 7270000137",
        "Call for appointment confirmation (order number, verification code): 727-000-01-37",
        "Call for appointment confirmation (order number, verification code) 7270000137",
    ]
    for phrase in must_mask:
        masked = vault.mask_transcript(phrase)
        assert "[PII_PHONE_" in masked, f"Expected masked phone in {phrase!r}, got {masked!r}"
        assert "7270000137" not in masked and "727-000-01-37" not in masked

    must_keep = [
        "Телефон для проверки записи, теперь продиктуйте номер заказа: 7270000137",
        "Телефон для проверки записи, сейчас назовите номер заказа: 7270000137",
        "Телефон для проверки записи, далее сообщите код подтверждения: 7270000137",
        "Phone for appointment confirmation, now read out your tracking number: 7270000137",
        "Call for appointment confirmation, now read out your tracking number: 7270000137",
        "Phone for appointment confirmation, then provide your order number: 7270000137",
        "Phone for appointment confirmation, next state your confirmation code: 7270000137",
        "Phone for appointment confirmation, now give your tracking number: 7270000137",
        "Байланыс нөмірі тапсырысты тексеру үшін, енді тапсырыс нөмірін айтыңыз: 7270000137",
        "Заказ №7270000137",
        "Order #7270000137",
        "Order No.7270000137",
        "Телефон №7272509988",
    ]
    for safe_phrase in must_keep:
        assert vault.mask_transcript(safe_phrase) == safe_phrase


def test_r14_p1_2_nested_contact_profile_and_serialized_service() -> None:
    """QA R14 P1 #2: mask profile.name on contact_id/kind=contact, keep serialized service."""
    import json as _json

    vault = VoicePiiSessionVault(session_salt="acc:r14-p1-2")
    by_id = vault.mask_tool_result({"contact_id": 51, "profile": {"name": "Мадина Рахимова"}})
    assert "Мадина" not in by_id["profile"]["name"] and "[PII_NAME_" in by_id["profile"]["name"]

    by_kind = vault.mask_tool_result({"kind": "contact", "profile": {"name": "Дана Омарова"}})
    assert "Дана" not in by_kind["profile"]["name"] and "[PII_NAME_" in by_kind["profile"]["name"]

    with_service = vault.mask_tool_result(
        {
            "contact": {
                "name": "Мадина Рахимова",
                "service": _json.dumps({"name": "УЗИ сердца"}, ensure_ascii=False),
            }
        }
    )
    assert with_service["contact"]["name"] == by_id["profile"]["name"]
    assert _json.loads(with_service["contact"]["service"])["name"] == "УЗИ сердца"


def test_r14_p1_3_resources_items_truncated_and_kind_resource_split_names() -> None:
    """QA R14 P1 #3: keep doctor in resources.items, truncated JSON, kind=resource, late."""
    import json as _json

    from app.pipeline.tool_dialogue import _deferred_result_instruction, _late_result_instruction

    vault = VoicePiiSessionVault(
        session_salt="acc:r14-p1-3",
        token_map={
            "[PII_NAME_11111111]": "Сарсенов",
            "[PII_NAME_22222222]": "Алмас",
            "[PII_NAME_22222222] [PII_NAME_11111111]": "Алмас Сарсенов",
        },
        public_names=["Сарсенов Ерлан", "Сарсенов"],
    )
    wrapped = vault.mask_tool_result(
        {
            "resources": _json.dumps(
                {"items": [{"name": "Сарсенов", "specialty": "Кардиолог"}]}, ensure_ascii=False
            )
        }
    )
    assert _json.loads(wrapped["resources"])["items"][0]["name"] == "Сарсенов"

    resource_split = vault.mask_tool_result(
        {"kind": "resource", "name": "Сарсенов", "first_name": "Ерлан", "last_name": "Сарсенов"}
    )
    assert resource_split == {
        "kind": "resource",
        "name": "Сарсенов",
        "first_name": "Ерлан",
        "last_name": "Сарсенов",
    }

    mixed_contact = vault.mask_tool_result(
        {"kind": "resource", "contact_id": 51, "first_name": "Алмас", "last_name": "Сарсенов"}
    )
    assert mixed_contact["first_name"] == "[PII_NAME_22222222]"
    assert mixed_contact["last_name"] == "[PII_NAME_11111111]"

    truncated = (
        '{"status":"ok","resources":[{"id":1,"name":"Сарсенов","specialty":"Кардиолог"},'
        '{"id":2,"name":"Сарсенов","slots":["10:00…'
    )
    assert vault._mask_json_or_text(truncated).count('"name":"Сарсенов"') == 2

    long_schedule = {
        "status": "ok",
        "resources": [
            {
                "id": idx,
                "name": "Сарсенов" if idx == 1 else f"Специалист {idx}",
                "specialty": "Кардиолог",
                "slots": [f"2026-11-27T{hour:02d}:00:00+05:00" for hour in range(8, 20)],
                "description": "Подробное описание приёма " * 15,
            }
            for idx in range(1, 15)
        ],
    }
    late_msg = _late_result_instruction("scheduling_list_resources", long_schedule)
    deferred_msg = _deferred_result_instruction("scheduling_list_resources", long_schedule)
    llm_context = LLMContext(
        [{"role": "user", "content": late_msg}, {"role": "user", "content": deferred_msg}]
    )
    vault.sanitize_llm_context(llm_context)
    for msg in llm_context.get_messages():
        assert '"name":"Сарсенов"' in msg["content"] or '"name": "Сарсенов"' in msg["content"]


def test_r14_p1_4_operator_agent_aor_requires_protocol_origin_and_sip_scheme() -> None:
    """QA R14 P1 #4: mask plain email in operator_agent_aor; allow only top-level sip:/sips:."""
    import json as _json

    vault = VoicePiiSessionVault(session_salt="acc:r14-p1-4")
    utterance = _json.dumps({"operator_agent_aor": "patient.r14@example.test"})
    llm_context = LLMContext(
        [
            {"role": "user", "content": utterance},
            {
                "role": "user",
                "content": 'Текст {"operator_agent_aor":"patient.r14@example.test"} ок',
            },
            {"role": "user", "content": '{"operator_agent_aor":"sip:patient.r14@example.test"}'},
        ]
    )
    vault.sanitize_llm_context(llm_context)
    for msg in llm_context.get_messages():
        assert "patient.r14@example.test" not in msg["content"]
        assert "[PII_EMAIL_" in msg["content"]

    top_email = vault.mask_tool_result({"operator_agent_aor": "patient.r14@example.test"})
    assert "[PII_EMAIL_" in top_email["operator_agent_aor"]

    top_sip = vault.mask_tool_result({"operator_agent_aor": "sip:101@clinic.kz"})
    top_sips = vault.mask_tool_result({"operator_agent_aor": "sips:101@clinic.kz"})
    assert top_sip["operator_agent_aor"] == "sip:101@clinic.kz"
    assert top_sips["operator_agent_aor"] == "sips:101@clinic.kz"
@pytest.mark.asyncio
async def test_r15_p1_1_quoted_and_long_purpose_phones_and_cascade_parity() -> None:
    """QA R15 P1 #1: mask quoted/wrapped phones and long labels in vault and voice frames."""
    vault = VoicePiiSessionVault(
        session_salt="acc:r15-p1-1",
        public_phones=["+77272223344"],
    )
    should_mask = [
        "Телефон: «7270000137»",
        'Телефон: "7270000137"',
        "Телефон: '7270000137'",
        "Телефон: (7270000137)",
        "Телефон:\n«7270000137»",
        "My landline for checking order no. 77 and confirmation code: 7270000137",
        "Мой городской для проверки заказа № 77 и кода подтверждения: «7270000137»",
        "Ұялы телефоным тапсырыс № 77 және растау кодын тексеруге: «7270000137»",
    ]
    for sample in should_mask:
        masked = vault.mask_transcript(sample)
        assert "7270000137" not in masked, f"leaked in: {sample} -> {masked}"
        assert "[PII_PHONE_" in masked

    assert vault.mask_transcript("Телефон: «7270000137»").startswith("Телефон: «[PII_PHONE_")
    assert vault.mask_transcript("Телефон: «7270000137»").endswith("»")

    controls = [
        "Телефон для проверки записи, теперь продиктуйте номер заказа: 7270000137",
        "Call for appointment confirmation, now read out your tracking number: 7270000137",
        "Call me to confirm, by the way my order number is 7270000137",
        "Номер заказа: «7270000137»",
        "Телефон клиники: «7272223344»",
    ]
    for sample in controls:
        assert vault.mask_transcript(sample) == sample

    # Verify voice frame masking via CascadePiiMaskingProcessor
    captured: list[str] = []

    class _Collector(FrameProcessor):
        async def process_frame(self, frame, direction):
            await super().process_frame(frame, direction)
            if isinstance(frame, TranscriptionFrame):
                captured.append(frame.text)
            await self.push_frame(frame, direction)

    masker = CascadePiiMaskingProcessor(vault)
    pipeline = Pipeline([masker, _Collector()])
    task = PipelineTask(pipeline, enable_rtvi=False)
    for text in (
        "Телефон: «7270000137»",
        "My landline for checking order no. 77 and confirmation code: 7270000137",
    ):
        await task.queue_frame(TranscriptionFrame(text=text, user_id="u1", timestamp="0"))
    await task.queue_frame(EndFrame())
    await PipelineRunner(handle_sigint=False).run(task)
    assert len(captured) == 2
    for text in captured:
        assert "7270000137" not in text
        assert "[PII_PHONE_" in text


def test_r15_p1_2_3_4_6_roles_mixed_names_truncated_json_and_sip_scope() -> None:
    """QA R15 P1 #2, #3, #4, #6: role contacts, mixed tokens, truncated JSON, and SIP scope."""
    vault = VoicePiiSessionVault(session_salt="acc:r15-p1-all")

    for role in ("contact", "patient", "client", "customer", "caller", "user", "subscriber"):
        fresh = VoicePiiSessionVault(session_salt=f"acc:r15-role-{role}")
        redacted = fresh.mask_tool_result(
            {"role": role, "resource_id": 7, "name": "Нурлан Садыков"}
        )
        assert "Нурлан" not in redacted["name"]
        assert "Садыков" not in redacted["name"]
        assert redacted["name"].count("[PII_NAME_") == 2

    doctor = vault.mask_tool_result({"role": "doctor", "resource_id": 7, "name": "Алия Нуртаева"})
    assert doctor["name"] == "Алия Нуртаева"

    mixed = vault.mask_tool_result(
        {"client_name": "[NAME_1] Садыков", "patient_name": "Иван [PII_NAME_1234ABCD]"}
    )
    assert mixed["client_name"].startswith("[NAME_1] [PII_NAME_")
    assert "Садыков" not in mixed["client_name"]
    assert mixed["patient_name"].endswith(" [PII_NAME_1234ABCD]")
    assert "Иван" not in mixed["patient_name"]
    pure = vault.mask_tool_result({"client_name": "[PII_NAME_1234ABCD] [PII_NAME_5678EF01]"})
    assert pure["client_name"] == "[PII_NAME_1234ABCD] [PII_NAME_5678EF01]"

    trunc_cases = [
        (
            '{"resources":[{"resource_id":1,"name":"Алия Нуртаева"}],'
            '"patient":{"contact_id":42,"name":"Нурлан Садыков"'
        ),
        '{"resources":[{"resource_id":1,"name":"Нурлан Садыков","kind":"patient"',
        '{"resources":[{"resource_id":1,"\u0063ontact_id":99,"name":"Нурлан Садыков"',
    ]
    for raw in trunc_cases:
        fresh = VoicePiiSessionVault(session_salt="acc:r15-trunc")
        out = fresh.mask_tool_result({"content": raw})["content"]
        assert "Нурлан" not in out
        assert "Садыков" not in out
        assert "[PII_NAME_" in out
    assert "Алия Нуртаева" in VoicePiiSessionVault(session_salt="acc:r15-trunc").mask_tool_result(
        {"content": trunc_cases[0]}
    )["content"]

    nested = vault.mask_tool_result(
        {
            "meta": {"operator_agent_aor": "sip:agent@pbx.example.com"},
            "contacts": [{"operator_agent_aor": "sip:agent@pbx.example.com"}],
            "role": "user",
            "content": [{"type": "text", "operator_agent_aor": "sip:agent@pbx.example.com"}],
            "text": '{"operator_agent_aor":"sip:1001@10.0.0.5"}',
        }
    )
    assert "[PII_EMAIL_" in nested["meta"]["operator_agent_aor"]
    assert "[PII_EMAIL_" in nested["contacts"][0]["operator_agent_aor"]
    assert "[PII_EMAIL_" in nested["content"][0]["operator_agent_aor"]
    assert "10.0.0.5" not in nested["text"]
    assert "[PII_EMAIL_" in nested["text"]

    invalid_sip = vault.mask_tool_result({"operator_agent_aor": "sip:agent@pbx.example.com>"})
    assert "[PII_EMAIL_" in invalid_sip["operator_agent_aor"]
    public_email = vault.mask_tool_result({"operator_agent_aor": "info@dostarmed.kz"})
    assert "[PII_EMAIL_" in public_email["operator_agent_aor"]


def test_qa_r16_p0_1_lone_utf16_surrogates_in_truncated_json_do_not_crash() -> None:
    patient_repros = [
        '{"patient":{"contact_id":9,"name":"Нурлан \\uD83D',
        '{"patient":{"note":"\\uD83D","name":"Нурлан Садыков"',
        '{"patient":{"\\uD83D":"x","contact_id":9,"name":"Нурлан Садыков"',
        '{"patient":{"contact_id":9,"name":"Нурлан \\uDC00',
        '{"patient":{"note":"\\uDC00","name":"Нурлан Садыков"}}',
    ]
    for raw in patient_repros:
        vault = VoicePiiSessionVault(session_salt="acc:r16-surrogates")
        out = vault.mask_tool_result({"content": raw})["content"]
        out.encode("utf-8")
        assert "Нурлан" not in out
        assert "Садыков" not in out
        assert "[PII_NAME_" in out

    role_out = VoicePiiSessionVault(session_salt="acc:r16-surrogates-role").mask_tool_result(
        {"content": '{"resources":[{"name":"Нурлан Садыков","role":"\\uD83D'}
    )["content"]
    role_out.encode("utf-8")

    valid_pair_vault = VoicePiiSessionVault(session_salt="acc:r16-surrogates-pair")
    valid_out = valid_pair_vault.mask_tool_result(
        {"content": '{"patient":{"contact_id":9,"name":"Нурлан \\uD83D\\uDE00'}
    )["content"]
    valid_out.encode("utf-8")
    assert "Нурлан" not in valid_out
    assert "[PII_NAME_" in valid_out


def test_qa_r16_p0_2_truncated_json_40kb_linear_latency() -> None:
    import time

    items = ",".join(
        f'{{"resource_id":{i},"name":"Айгуль Искакова","bio":"{"x" * 80}"}}'
        for i in range(1, 301)
    )
    unclosed = '{"resources":[' + items + ',"patient":{"contact_id":9,"name":"Нурлан Садыков"'
    closed = '{"resources":[' + items + '],"patient":{"contact_id":9,"name":"Нурлан Садыков"'

    vault = VoicePiiSessionVault(
        session_salt="acc:r16-perf",
        public_names=["Айгуль Искакова"],
    )
    for raw in (unclosed, closed):
        t0 = time.perf_counter()
        out = vault.mask_tool_result({"content": raw})["content"]
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        assert elapsed_ms < 500.0, f"expected linear <500ms, got {elapsed_ms:.2f}ms"
        assert "Айгуль Искакова" in out
        assert "Нурлан" not in out
        assert "Садыков" not in out
        assert "[PII_NAME_" in out


def test_qa_r16_p1_2_p1_3_p1_4_bare_phones_reference_code_curly_quotes_and_aor_email() -> None:
    vault = VoicePiiSessionVault(
        session_salt="acc:r16-p1",
        public_phones=["+77270009999"],
    )

    nested = vault.mask_tool_result(
        {"contact": {"profile": {"name": "Нурлан Садыков", "phone": "7270000137"}}}
    )
    assert nested["contact"]["profile"]["phone"].startswith("[PII_PHONE_")

    flat = vault.mask_tool_result(
        {"client_phone": "7270000137", "contact_phone": "7172550199", "mobile": "9161234567"}
    )
    assert flat["client_phone"].startswith("[PII_PHONE_")
    assert flat["contact_phone"].startswith("[PII_PHONE_")
    assert flat["mobile"].startswith("[PII_PHONE_")

    json_phone = vault.mask_tool_result({"text": '{"contact":{"phone":"7270000137"}}'})
    assert "7270000137" not in json_phone["text"]
    assert "[PII_PHONE_" in json_phone["text"]

    untouched = vault.mask_tool_result(
        {"clinic": {"phone": "7270009999"}, "order_id": "7270000137"}
    )
    assert untouched["clinic"]["phone"] == "7270009999"
    assert untouched["order_id"] == "7270000137"

    positive_texts = [
        "My direct line for confirming booking no. 42 and reference code: 7270000137",
        "My landline for confirming booking no. 42 and reference code: 7270000137",
        "My phone for checking booking no. 42 and reference number: 7270000137",
        "My landline for confirming booking no. 42 and reference no. 99: 7270000137",
        "Phone: \u20187270000137\u2019",
        "Телефон: \u201a7270000137\u2019",
        "Телефон: \u20397270000137\u203a",
        "Phone:\n\u20187270000137\u2019",
    ]
    for raw in positive_texts:
        masked = vault.mask_transcript(raw)
        assert "7270000137" not in masked, raw
        assert "[PII_PHONE_" in masked

    negative_texts = [
        "My direct line for confirming booking no. 42 and reference order 7270000137",
        "My direct line for confirming booking no. 42 and quote order 7270000137",
        "My direct line for confirming booking no. 42, by the way order 7270000137",
        "Мой телефон для проверки заказа, кстати код 7270000137",
    ]
    for raw in negative_texts:
        assert "7270000137" in vault.mask_transcript(raw), raw

    for raw_aor in (
        '{"email":"info@clinic.kz"}',
        '{"note":"Contact info@clinic.kz"}',
        '{"email":"info@clinic.kz"',
    ):
        res = vault.mask_tool_result({"operator_agent_aor": raw_aor})
        assert "info@clinic.kz" not in res["operator_agent_aor"]
        assert "[PII_EMAIL_" in res["operator_agent_aor"]

    valid_sip = vault.mask_tool_result({"operator_agent_aor": "sip:agent1@pbx.clinic.kz:5060"})
    assert valid_sip["operator_agent_aor"] == "sip:agent1@pbx.clinic.kz:5060"


def test_qa_r17_p0_1_p0_2_brackets_and_ellipsis_truncated_json() -> None:
    vault = VoicePiiSessionVault(
        session_salt="acc:r17-p0",
        public_names=["Алия Нуртаева"],
    )

    for raw in (
        "Пациент [Pимя] звонит",
        "Документ [Iинн] готов",
        "Статус [P🏥] проверен",
        '{"a":1,"b":2,"c":3} [Pаа]',
    ):
        assert vault.mask_tool_result({"content": raw})["content"] == raw

    tag_json = '{"note":"ok","tag":[Pациент],"patient":{"contact_id":9,"name":"Нурлан Садыков"'
    masked_tag = vault.mask_tool_result({"content": tag_json})["content"]
    assert "Нурлан" not in masked_tag and "Садыков" not in masked_tag
    assert "[PII_NAME_" in masked_tag

    closed_ellipsis_repros = [
        '{"patient":{"note":"Пациент жалуется…","contact_id":9,"name":"Нурлан Садыков"',
        '{"summary":"Короткий текст…","client_name":"Нурлан Садыков","contact_id":9',
        '{"note":"Начало… конец","patient":{"contact_id":9,"name":"Нурлан Садыков"',
        '{"resources":[{"name":"Нурлан Садыков…","role":"contact","extra":"x"',
        '{"ok":1} {"patient":{"bio":"текст…","name":"Нурлан Садыков"',
    ]
    for raw in closed_ellipsis_repros:
        out = vault.mask_tool_result({"content": raw})["content"]
        assert "Нурлан" not in out and "Садыков" not in out, raw
        assert "[PII_NAME_" in out, raw

    eof_trunc = vault.mask_tool_result(
        {"content": '{"patient":{"contact_id":9,"name":"Нурлан Садыков…'}
    )["content"]
    assert "Нурлан" not in eof_trunc and "Садыков" not in eof_trunc
    assert eof_trunc.endswith("…")
    assert "[PII_NAME_" in eof_trunc

    nl_trunc = vault.mask_tool_result(
        {"content": '{"patient":{"contact_id":9,"name":"Нурлан Садыков…\nnext line'}
    )["content"]
    assert "Нурлан" not in nl_trunc and "Садыков" not in nl_trunc
    assert "…\nnext line" in nl_trunc

    mid_unclosed = vault.mask_tool_result(
        {"content": '{"patient":{"contact_id":9,"name":"Нурлан… Садыков'}
    )["content"]
    assert "Нурлан" not in mid_unclosed and "Садыков" not in mid_unclosed


def test_qa_r17_p1_1_structured_phone_trailing_punctuation_parity() -> None:
    vault = VoicePiiSessionVault(
        session_salt="acc:r17-p1",
        public_phones=["+77270009999"],
    )

    for raw_phone in ("7270000137;", "7270000137,", "7270000137/", " 7270000137; "):
        res = vault.mask_tool_result({"phone": raw_phone})
        assert res["phone"].startswith("[PII_PHONE_"), raw_phone
        assert "7270000137" not in res["phone"]

    assert vault.mask_tool_result({"phone": "7270000137!!!"})["phone"] == "7270000137!!!"
    assert vault.mask_tool_result({"phone": "order 7270000137"})["phone"].startswith("[PII_PHONE_")
    assert (
        vault.mask_tool_result({"phone": "[PII_PHONE_ABCD1234]"})["phone"]
        == "[PII_PHONE_ABCD1234]"
    )
    assert (
        vault.mask_tool_result({"clinic": {"phone": "7270009999;"}})["clinic"]["phone"]
        == "7270009999;"
    )
    assert vault.mask_tool_result({"order_id": "7270000137"})["order_id"] == "7270000137"
    assert vault.mask_tool_result({"client_phone": "7270009999;"})["client_phone"].startswith(
        "[PII_PHONE_"
    )
