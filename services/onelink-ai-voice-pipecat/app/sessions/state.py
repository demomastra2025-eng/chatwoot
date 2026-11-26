"""Per-call lifecycle state and exactly-once Rails callbacks."""

from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import time
from collections.abc import Awaitable, Callable, Coroutine
from datetime import UTC, datetime
from typing import Any

from app.callbacks.outbox import CallbackOutbox
from app.clients.onelink import Correlation, OnelinkApiError, OnelinkClient

logger = logging.getLogger(__name__)

BACKGROUND_DRAIN_TIMEOUT_SECONDS = 0.5
FINAL_TRANSCRIPT_FLUSH_TIMEOUT_SECONDS = 1.0
RECORDING_CALLBACK_FOREGROUND_TIMEOUT_SECONDS = 1.0
FINALIZE_CALLBACK_FOREGROUND_TIMEOUT_SECONDS = 2.0

SEMANTIC_MUTATION_FENCE_TOOLS = frozenset({"create_deal", "update_deal"})
READ_ONLY_INFLIGHT_FENCE_TOOLS = frozenset(
    {
        "faq_lookup",
        "find_contact",
        "find_deal",
        "get_contact",
        "get_deal",
        "knowledge_lookup",
        "list_deals",
        "search_deals",
        "search_documentation",
        "search_knowledge",
    }
)


class SessionState:
    """Own transcript sequence, tool fences and terminal callback for one call."""

    def __init__(
        self,
        *,
        client: OnelinkClient,
        correlation: Correlation,
        callback_outbox: CallbackOutbox | None = None,
        tool_action_handler: Callable[[dict[str, Any]], Awaitable[dict[str, Any] | None]]
        | None = None,
    ):
        self.client = client
        self.correlation = correlation
        self.callback_outbox = callback_outbox
        self.started_at = datetime.now(UTC)
        self.started_monotonic = time.monotonic()
        self.last_activity_monotonic = self.started_monotonic
        self.user_turn = 0
        self._transcript: list[dict[str, Any]] = []
        self._pending_transcript: list[dict[str, Any]] = []
        self._sequence = 0
        self._event_sequence = 0
        self._control_sequence = 0
        self._transcript_lock = asyncio.Lock()
        self._transcript_flush_lock = asyncio.Lock()
        self._recent_deduplicated_transcripts: dict[tuple[str, str], float] = {}
        self._finalize_lock = asyncio.Lock()
        self._tool_lock = asyncio.Lock()
        self._tool_results: dict[str, asyncio.Future[dict[str, Any]]] = {}
        self._tool_fingerprints: dict[str, str] = {}
        self._semantic_tool_results: dict[tuple[str, int], asyncio.Future[dict[str, Any]]] = {}
        self._active_tool_calls = 0
        self._background_tasks: set[asyncio.Task[Any]] = set()
        self._observability_tasks: set[asyncio.Task[Any]] = set()
        self._desired_ai_speaking_state: str | None = None
        self._reported_ai_speaking_state: str | None = None
        self._ai_speaking_task: asyncio.Task[Any] | None = None
        self._tool_action_handler = tool_action_handler
        self._pii_vault: Any = None
        self._termination_requested = False
        self._finalized = False
        self._finalize_payload: dict[str, Any] | None = None

    @property
    def duration_ms(self) -> int:
        return max(0, round((time.monotonic() - self.started_monotonic) * 1_000))

    @property
    def finalized(self) -> bool:
        return self._finalized

    @property
    def tool_in_progress(self) -> bool:
        return self._active_tool_calls > 0

    @property
    def termination_requested(self) -> bool:
        return self._termination_requested

    def request_termination(self) -> None:
        self._termination_requested = True
        self.touch()

    def touch(self) -> None:
        self.last_activity_monotonic = time.monotonic()

    def touch_user(self) -> None:
        self.user_turn += 1
        self.touch()

    def bind_tool_action_handler(
        self,
        handler: Callable[[dict[str, Any]], Awaitable[dict[str, Any] | None]],
    ) -> None:
        if self._active_tool_calls:
            raise RuntimeError("Cannot bind terminal action handler during tool execution")
        self._tool_action_handler = handler

    def bind_pii_vault(self, vault: Any) -> None:
        self._pii_vault = vault

    def spawn(self, work: Coroutine[Any, Any, Any]) -> asyncio.Task[Any]:
        return self._spawn_tracked(work, self._background_tasks)

    def spawn_observability(self, work: Coroutine[Any, Any, Any]) -> asyncio.Task[Any]:
        return self._spawn_tracked(work, self._observability_tasks)

    def _spawn_tracked(
        self,
        work: Coroutine[Any, Any, Any],
        collection: set[asyncio.Task[Any]],
    ) -> asyncio.Task[Any]:
        task = asyncio.create_task(work)
        collection.add(task)

        def completed(done: asyncio.Task[Any]) -> None:
            collection.discard(done)
            if done.cancelled():
                return
            try:
                error = done.exception()
            except asyncio.CancelledError:
                return
            if error is not None:
                logger.warning(
                    "AI Voice background task failed task=%s error_class=%s",
                    done.get_name(),
                    type(error).__name__,
                )

        task.add_done_callback(completed)
        return task

    async def drain_background(
        self, *, timeout_seconds: float = BACKGROUND_DRAIN_TIMEOUT_SECONDS
    ) -> None:
        deadline = time.monotonic() + timeout_seconds
        while self._background_tasks:
            tasks = list(self._background_tasks)
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                for task in tasks:
                    task.cancel()
                await asyncio.gather(*tasks, return_exceptions=True)
                return
            done, pending = await asyncio.wait(tasks, timeout=remaining)
            for task in done:
                if not task.cancelled():
                    task.exception()
            if pending:
                for task in pending:
                    task.cancel()
                await asyncio.gather(*pending, return_exceptions=True)
                return
            await asyncio.sleep(0)

    async def cancel_observability(self) -> None:
        tasks = list(self._observability_tasks)
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)

    def publish_ai_speaking(self, state: str) -> None:
        """Coalesce slow speaking callbacks without delaying the media path."""
        normalized = state.strip().lower()
        if normalized not in {"started", "stopped"}:
            raise ValueError("AI speaking state must be started or stopped")
        self._desired_ai_speaking_state = normalized
        if self._ai_speaking_task is None or self._ai_speaking_task.done():
            self._ai_speaking_task = self.spawn_observability(
                self._publish_latest_ai_speaking_state()
            )

    async def _publish_latest_ai_speaking_state(self) -> None:
        while not self._finalized:
            desired = self._desired_ai_speaking_state
            if desired is None or desired == self._reported_ai_speaking_state:
                return
            delivered = await self.safe_control(
                "ai_speaking",
                {"state": desired},
                fallback_event=False,
            )
            if not delivered:
                return
            self._reported_ai_speaking_state = desired
            await asyncio.sleep(0)

    async def add_transcript(
        self,
        speaker: str,
        text: str,
        *,
        final: bool,
        timestamp: str | None = None,
        deduplicate_recent: bool = False,
    ) -> None:
        normalized = text.strip()
        if not normalized:
            return
        self.touch()
        async with self._transcript_lock:
            dedupe_key = (speaker, normalized)
            recorded_at = time.monotonic()
            previous_recorded_at = self._recent_deduplicated_transcripts.get(dedupe_key)
            if (
                final
                and deduplicate_recent
                and previous_recorded_at is not None
                and recorded_at - previous_recorded_at < 2.0
            ):
                return
            self._sequence += 1
            item = {
                "speaker": speaker,
                "text": normalized,
                "final": final,
                "sequence": self._sequence,
                "at": timestamp or datetime.now(UTC).isoformat(),
            }
            self._transcript.append(item)
            self._pending_transcript.append(item)
            if final and deduplicate_recent:
                self._recent_deduplicated_transcripts[dedupe_key] = recorded_at

    async def flush_transcript(self, *, final: bool = False) -> bool:
        # Serialize HTTP flushes, but never hold the transcript state lock while
        # waiting for Rails. STT and assistant callbacks must remain realtime
        # even when the DEV API or database is temporarily slow.
        async with self._transcript_flush_lock:
            async with self._transcript_lock:
                if not self._pending_transcript:
                    return False
                items = list(self._pending_transcript)
                del self._pending_transcript[: len(items)]

            try:
                await self.client.send_transcript(
                    self.correlation,
                    items=items,
                    final=final,
                )
            except asyncio.CancelledError:
                await self._restore_pending_transcript(items)
                raise
            except Exception:
                await self._restore_pending_transcript(items)
                raise
            return True

    async def _restore_pending_transcript(self, items: list[dict[str, Any]]) -> None:
        async with self._transcript_lock:
            self._pending_transcript = items + self._pending_transcript

    async def safe_event(
        self,
        event: str,
        payload: dict[str, Any] | None = None,
        *,
        event_id: str | None = None,
    ) -> bool:
        self._event_sequence += 1
        event_id = event_id or (
            f"pipecat:{self.correlation.runtime_session_id}:{self._event_sequence}:{event}"
        )
        try:
            await self.client.send_event(
                self.correlation,
                event_type=event,
                payload=payload or {},
                event_id=event_id,
                sequence=self._event_sequence,
            )
            return True
        except (OnelinkApiError, TimeoutError):
            return False

    async def safe_heartbeat(self) -> dict[str, Any] | None:
        try:
            return await self.client.send_heartbeat(self.correlation)
        except (OnelinkApiError, TimeoutError):
            return None

    async def safe_control(
        self,
        action: str,
        payload: dict[str, Any] | None = None,
        *,
        tool_call_id: str | None = None,
        tool_name: str | None = None,
        fallback_event: bool = True,
    ) -> bool:
        self._control_sequence += 1
        event_id = (
            f"pipecat-control:{self.correlation.runtime_session_id}:"
            f"{self._control_sequence}:{action}"
        )
        control_payload = {
            **(payload or {}),
            "tool_call_id": tool_call_id,
            "tool_name": tool_name,
        }
        try:
            await self.client.send_control(
                self.correlation,
                action=action,
                event_key=event_id,
                metadata={
                    key: value for key, value in control_payload.items() if value is not None
                },
            )
            return True
        except (OnelinkApiError, TimeoutError):
            if fallback_event:
                await self.safe_event(action, control_payload, event_id=event_id)
            return False

    async def execute_tool(
        self,
        name: str,
        arguments: dict[str, Any],
        tool_call_id: str,
        *,
        timeout_ms: int,
    ) -> dict[str, Any]:
        tool_call_id = tool_call_id.strip()
        if not tool_call_id:
            return {"error": "tool_execution_failed", "code": "TOOL_IDEMPOTENCY_KEY_REQUIRED"}
        fingerprint = self._tool_fingerprint(name, arguments)
        semantic_key = self._semantic_tool_key(name, fingerprint)
        creator = False
        semantic_reused = False
        semantic_reuse_key: tuple[str, int] | None = None
        async with self._tool_lock:
            future = self._tool_results.get(tool_call_id)
            if future is None:
                semantic_lookup_key = semantic_key
                if semantic_key is not None:
                    call_scope_key = (semantic_key[0], -1)
                    if call_scope_key in self._semantic_tool_results:
                        semantic_lookup_key = call_scope_key
                semantic_future = (
                    self._semantic_tool_results.get(semantic_lookup_key)
                    if semantic_lookup_key is not None
                    else None
                )
                if (
                    semantic_lookup_key is not None
                    and semantic_future is not None
                    and not self._semantic_result_reusable(semantic_future)
                ):
                    self._semantic_tool_results.pop(semantic_lookup_key, None)
                    semantic_future = None
                future = semantic_future or asyncio.get_running_loop().create_future()
                self._tool_results[tool_call_id] = future
                self._tool_fingerprints[tool_call_id] = fingerprint
                if semantic_future is None:
                    if semantic_key:
                        self._semantic_tool_results[semantic_key] = future
                    creator = True
                else:
                    semantic_reused = True
                    semantic_reuse_key = semantic_lookup_key
            elif self._tool_fingerprints.get(tool_call_id) != fingerprint:
                return {"error": "tool_execution_failed", "code": "TOOL_IDEMPOTENCY_CONFLICT"}
        if not creator:
            if semantic_reused and semantic_reuse_key:
                self.spawn(
                    self.safe_control(
                        "tool_suppressed",
                        {
                            "dedupe_scope": self._semantic_dedupe_scope(semantic_reuse_key),
                            "duplicate": True,
                            "user_turn": self.user_turn,
                        },
                        tool_call_id=tool_call_id,
                        tool_name=name,
                    )
                )
            result = await asyncio.shield(future)
            if semantic_reused and self._is_semantic_mutation(name):
                return {**result, "_runtime_suppressed": True}
            return result

        self._active_tool_calls += 1
        self.touch()
        try:
            self.spawn(
                self.safe_control(
                    "tool_started",
                    self._tool_audit_metadata(arguments),
                    tool_call_id=tool_call_id,
                    tool_name=name,
                )
            )
            try:
                call_kwargs: dict[str, Any] = {
                    "tool_call_id": tool_call_id,
                    "timeout_seconds": timeout_ms / 1_000,
                }
                if self._pii_vault is not None:
                    token_map = self._pii_vault.token_map_snapshot()
                    if token_map:
                        call_kwargs["pii_token_map"] = token_map
                    call_kwargs["on_pii_token_map"] = self._pii_vault.register_token_map
                result = await self.client.call_tool(
                    self.correlation,
                    name,
                    arguments,
                    **call_kwargs,
                )
                if isinstance(result, dict) and "pii_token_map" in result:
                    returned_map = result.get("pii_token_map")
                    if self._pii_vault is not None and isinstance(returned_map, dict):
                        self._pii_vault.register_token_map(returned_map)
                    result = {k: v for k, v in result.items() if k != "pii_token_map"}
                terminal_action = False
                if (
                    isinstance(result, dict)
                    and result.get("action")
                    and self._tool_action_handler is not None
                ):
                    terminal_action = self._terminal_action(result)
                    if terminal_action:
                        completion_task = self.spawn(
                            self._complete_terminal_tool(
                                name=name,
                                result=result,
                                tool_call_id=tool_call_id,
                            )
                        )
                        result = await asyncio.shield(completion_task)
                    else:
                        result = await self._apply_tool_action(result)
                if not terminal_action:
                    self.spawn(
                        self.safe_control(
                            "tool_failed" if self._tool_result_failed(result) else "tool_completed",
                            self._tool_audit_metadata(result),
                            tool_call_id=tool_call_id,
                            tool_name=name,
                        )
                    )
            except (OnelinkApiError, TimeoutError) as error:
                outcome_unknown = self._is_semantic_mutation(name) and self._tool_outcome_unknown(
                    error
                )
                result = {
                    "error": (
                        "tool_execution_outcome_unknown"
                        if outcome_unknown
                        else "tool_execution_failed"
                    ),
                    "code": getattr(error, "code", "TOOL_TIMEOUT"),
                }
                if outcome_unknown:
                    result.update({"status": "outcome_unknown", "retryable": False})
                terminal_fallback = {
                    "action": "end_call",
                    "status": "accepted",
                    "reason": arguments.get("reason") or "ai_voice_end_call",
                    "callback_error": result["code"],
                }
                if name.strip().lower() in {"end_call", "hangup"} and self._tool_action_handler:
                    completion_task = self.spawn(
                        self._complete_terminal_tool(
                            name=name,
                            result=terminal_fallback,
                            tool_call_id=tool_call_id,
                        )
                    )
                    try:
                        result = await asyncio.shield(completion_task)
                    except (OnelinkApiError, TimeoutError):
                        pass
                if result.get("action") != "end_call":
                    self.spawn(
                        self.safe_control(
                            "tool_failed",
                            result,
                            tool_call_id=tool_call_id,
                            tool_name=name,
                        )
                    )
            if self._pii_vault is not None:
                result = self._pii_vault.mask_tool_result(result)
            future.set_result(result)
            if (
                semantic_key
                and self._is_semantic_mutation(name)
                and result.get("status") == "outcome_unknown"
            ):
                async with self._tool_lock:
                    self._semantic_tool_results[(semantic_key[0], -1)] = future
            elif semantic_key and (
                self._is_read_only_inflight_tool(name)
                or (self._tool_result_failed(result) and result.get("retryable") is not False)
            ):
                async with self._tool_lock:
                    self._remove_semantic_future_locked(future)
            return result
        except BaseException:
            if not future.done():
                future.cancel()
            if semantic_key:
                async with self._tool_lock:
                    self._remove_semantic_future_locked(future)
            raise
        finally:
            self._active_tool_calls -= 1
            self.touch()

    @staticmethod
    def _terminal_action(result: dict[str, Any]) -> bool:
        return str(result.get("action") or "").strip().lower() in {
            "transfer",
            "callback_handoff",
            "end_call",
            "hangup",
        }

    @staticmethod
    def _tool_fingerprint(name: str, value: Any) -> str:
        canonical = json.dumps(
            {"tool_name": name.strip(), "value": value},
            ensure_ascii=False,
            sort_keys=True,
            separators=(",", ":"),
            default=str,
        )
        return hashlib.sha256(canonical.encode()).hexdigest()

    def _semantic_tool_key(self, name: str, fingerprint: str) -> tuple[str, int] | None:
        normalized = name.strip().lower()
        if normalized in SEMANTIC_MUTATION_FENCE_TOOLS:
            return f"{normalized}:{fingerprint}", self.user_turn
        if normalized in READ_ONLY_INFLIGHT_FENCE_TOOLS:
            return f"read:{fingerprint}", -1
        return None

    @staticmethod
    def _is_semantic_mutation(name: str) -> bool:
        return name.strip().lower() in SEMANTIC_MUTATION_FENCE_TOOLS

    @staticmethod
    def _is_read_only_inflight_tool(name: str) -> bool:
        return name.strip().lower() in READ_ONLY_INFLIGHT_FENCE_TOOLS

    @staticmethod
    def _semantic_dedupe_scope(key: tuple[str, int]) -> str:
        if key[0].startswith("read:"):
            return "in_flight"
        return "call" if key[1] < 0 else "caller_turn"

    def _remove_semantic_future_locked(self, future: asyncio.Future[dict[str, Any]]) -> None:
        for key, candidate in list(self._semantic_tool_results.items()):
            if candidate is future:
                self._semantic_tool_results.pop(key, None)

    @staticmethod
    def _tool_outcome_unknown(error: OnelinkApiError | TimeoutError) -> bool:
        if isinstance(error, TimeoutError):
            return True
        if error.code in {"transport_error", "invalid_json", "invalid_contract"}:
            return True
        return error.status == 0 or error.status in {408, 429} or error.status >= 500

    @classmethod
    def _semantic_result_reusable(cls, future: asyncio.Future[dict[str, Any]]) -> bool:
        if future.cancelled():
            return False
        if not future.done():
            return True
        try:
            result = future.result()
            return not cls._tool_result_failed(result) or result.get("retryable") is False
        except BaseException:
            return False

    @staticmethod
    def _tool_result_failed(result: dict[str, Any]) -> bool:
        status = str(result.get("status") or "").lower()
        if status == "outcome_unknown":
            return False
        return bool(result.get("error")) or status in {"error", "failed"}

    @classmethod
    def _tool_audit_metadata(cls, value: Any) -> dict[str, Any]:
        keys = sorted(str(key) for key in value)[:50] if isinstance(value, dict) else []
        return {"keys": keys, "fingerprint": cls._tool_fingerprint("audit", value)}

    async def _apply_tool_action(self, result: dict[str, Any]) -> dict[str, Any]:
        if self._tool_action_handler is None:
            return result
        transport_result = await self._tool_action_handler(result)
        if not transport_result:
            return result
        if transport_result.get("continue_call") is True:
            return {
                "status": "failed",
                "action": "continue",
                "error": "transfer_failed",
                "runtime_control": transport_result,
            }
        return {**result, "runtime_control": transport_result}

    async def _complete_terminal_tool(
        self,
        *,
        name: str,
        result: dict[str, Any],
        tool_call_id: str,
    ) -> dict[str, Any]:
        completed = await self._apply_tool_action(result)
        self.spawn(
            self.safe_control(
                "tool_completed",
                self._tool_audit_metadata(completed),
                tool_call_id=tool_call_id,
                tool_name=name,
            )
        )
        return completed

    async def finalize(
        self,
        *,
        status: str,
        reason: str,
        recording: dict[str, Any] | None = None,
        error: dict[str, Any] | None = None,
        extra: dict[str, Any] | None = None,
    ) -> bool:
        async with self._finalize_lock:
            if self._finalized:
                return False
            # Speaking state is transient observability. It must never keep a
            # closed media session alive or race a terminal callback.
            await self.cancel_observability()
            await self.drain_background()
            try:
                async with asyncio.timeout(FINAL_TRANSCRIPT_FLUSH_TIMEOUT_SECONDS):
                    await self.flush_transcript(final=True)
            except (OnelinkApiError, TimeoutError):
                pass

            recording_ref = (
                recording.get("storage_key")
                if recording and recording.get("duration_sec")
                else None
            )

            final_transcript = [item for item in self._transcript if item["final"]]
            partial_transcript = [item for item in self._transcript if not item["final"]]
            if self._finalize_payload is None:
                self._event_sequence += 1
                self._finalize_payload = {
                    "event_type": "finalize",
                    "event_seq": self._event_sequence,
                    "status": status,
                    "reason": reason,
                    "started_at": self.started_at.isoformat(),
                    "ended_at": datetime.now(UTC).isoformat(),
                    "duration_ms": self.duration_ms,
                    "final_transcript": final_transcript,
                    "partial_transcript": partial_transcript,
                    "incomplete_transcript": bool(partial_transcript),
                    "provider_call_id": self.correlation.call_ref,
                    "ai_session_id": self.correlation.runtime_session_id,
                    "provider_session_id": self.correlation.runtime_session_id,
                    "recording_ref": recording_ref,
                    "recording_status": recording.get("recording_status") if recording else None,
                    "degraded": recording.get("degraded") if recording else False,
                    "missing_direction": recording.get("missing_direction") if recording else None,
                    "recording": recording,
                    "runtime_engine": "pipecat",
                    "error": error,
                    **(extra or {}),
                }
            payload = self._finalize_payload
            event_id = f"finalize:{self.correlation.runtime_session_id}:{self.correlation.call_ref}"
            if self.callback_outbox is not None:
                try:
                    await self.callback_outbox.deliver_finalize(
                        self.client,
                        self.correlation,
                        payload=payload,
                        event_id=event_id,
                        foreground_timeout_seconds=FINALIZE_CALLBACK_FOREGROUND_TIMEOUT_SECONDS,
                    )
                except (OnelinkApiError, TimeoutError):
                    # The callback was persisted before delivery. The runner's
                    # replay loop will retry the exact idempotent payload.
                    pass
            else:
                await self.client.finalize_call(
                    self.correlation,
                    payload=payload,
                    event_id=event_id,
                )
            self._finalized = True

            # Recording delivery is durable but secondary to the terminal
            # state visible in the call UI. Persist and send it only after
            # finalize, so a slow recording endpoint cannot keep the modal
            # open after the media session has ended.
            if recording and recording.get("duration_sec"):
                try:
                    recording_event_id = (
                        f"recording_stored:{self.correlation.account_id}:"
                        f"{self.correlation.call_ref}:{recording.get('sha256')}"
                    )
                    if self.callback_outbox is not None:
                        await self.callback_outbox.deliver_recording(
                            self.client,
                            self.correlation,
                            payload=recording,
                            event_id=recording_event_id,
                            foreground_timeout_seconds=(
                                RECORDING_CALLBACK_FOREGROUND_TIMEOUT_SECONDS
                            ),
                        )
                    else:
                        async with asyncio.timeout(RECORDING_CALLBACK_FOREGROUND_TIMEOUT_SECONDS):
                            await self.client.recording_stored(
                                self.correlation,
                                payload=recording,
                                event_id=recording_event_id,
                            )
                except (OnelinkApiError, TimeoutError):
                    pass
            return True
