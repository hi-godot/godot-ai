"""Anonymous, privacy-focused telemetry for Godot AI.

Ported from CoplayDev/unity-mcp's ``core/telemetry.py`` + ``core/telemetry_decorator.py``
and simplified:

* Single combined sync/async decorator (`telemetry_tool` / `telemetry_resource`).
* ``httpx`` only — no urllib fallback (httpx is a fastmcp transitive dep).
* No pyproject.toml walk — ``godot_ai.__version__`` is canonical.
* Single opt-out env (``GODOT_AI_DISABLE_TELEMETRY``) plus the shared
  ``DISABLE_TELEMETRY``.
* Session-id slugs are hashed before leaving the process (privacy: project
  directory names can be identifying — only the 4-hex twin suffix is sent
  verbatim).
* Endpoint resolves env override -> baked-in production default
  (``GODOT_AI_TELEMETRY_ENDPOINT`` -> ``DEFAULT_ENDPOINT``), so telemetry
  sends by default; the opt-out env vars are the only way to stop sends.
  An *invalid* override resolves to empty (send-skipped) rather than
  falling back, so a misconfigured self-host can't leak to production.

Fire-and-forget: a single background daemon thread drains a bounded
``queue.Queue`` into a pending list and POSTs it as one ``{"events": [...]}``
batch every ``FLUSH_INTERVAL_S`` (and once more at shutdown). Successful
tool calls are not queued at all: they are counted in memory per
(tool, sub_action, hashed session) with a coarse latency histogram and
shipped as one ``tool_rollup`` event per flush. Telemetry never blocks the
caller and never raises out of a tool path.
"""

from __future__ import annotations

import bisect
import contextlib
import functools
import hashlib
import inspect
import json
import logging
import math
import os
import platform
import queue
import re
import sys
import threading
import time
import uuid
from collections.abc import Callable
from dataclasses import dataclass
from enum import Enum
from pathlib import Path
from typing import Any, get_type_hints
from urllib.parse import urlparse

import httpx

from godot_ai import __version__ as _PACKAGE_VERSION
from godot_ai.protocol.errors import (
    EditorNotReadySubCode,
    EditorTransportSubCode,
    ErrorCode,
    FilesystemDiscoverySubCode,
    FilesystemMutationSubCode,
    GameFailureSubCode,
    GameNotReadySubCode,
    InputSequenceSubCode,
    InvalidParamsSubCode,
    ScriptPatchSubCode,
    TestRunSubCode,
)

logger = logging.getLogger("godot-ai-telemetry")

## Worker-queue sentinel: flush the milestones file from the worker thread
## instead of the caller's (event-loop) thread — see record_milestone (#716).
_PERSIST_MILESTONES = object()
## Worker-queue sentinel: wake the worker so shutdown() doesn't wait out a
## poll timeout before the final flush.
_WAKE = object()
## Sentinel: send what is queued now instead of at the next interval. Queued
## like a record, so everything recorded before it is in the batch it sends.
_FLUSH_NOW = object()

## Upper bounds (ms) of the ``tool_rollup`` latency histogram buckets: a
## duration lands in the first bucket whose bound is >= it, the last
## (``inf``) catches everything above 60 s. Part of the wire format — the
## ingest side decodes ``h`` positionally against this list.
ROLLUP_BUCKET_BOUNDS_MS: tuple[float, ...] = (
    10,
    25,
    50,
    100,
    250,
    500,
    1000,
    2500,
    5000,
    10000,
    30000,
    60000,
    math.inf,
)

## Public surface: anything importable from this module that callers may
## reach for. Kept small on purpose — we want a single choke point.
__all__ = [
    "MilestoneType",
    "RecordType",
    "TelemetryCollector",
    "TelemetryConfig",
    "TelemetryRecord",
    "flush_now_if_initialized",
    "get_telemetry",
    "hash_session_id",
    "latch_runtime_opt_out",
    "live_telemetry_enabled",
    "record_failure",
    "record_latency",
    "record_milestone",
    "record_resource_usage",
    "record_telemetry",
    "record_tool_usage",
    "reset_telemetry",
    "runtime_opt_out_latched",
    "shutdown_if_initialized",
    "telemetry_resource",
    "telemetry_tool",
]


class RecordType(str, Enum):
    """Top-level telemetry record categories."""

    STARTUP = "startup"
    USAGE = "usage"
    LATENCY = "latency"
    FAILURE = "failure"
    RESOURCE_RETRIEVAL = "resource_retrieval"
    TOOL_EXECUTION = "tool_execution"
    GODOT_CONNECTION = "godot_connection"
    CLIENT_CONNECTION = "client_connection"
    PLUGIN_EVENT = "plugin_event"
    ## Per-flush aggregate of successful tool calls (see record_tool_usage).
    TOOL_ROLLUP = "tool_rollup"


class MilestoneType(str, Enum):
    """One-time, first-occurrence milestones."""

    FIRST_STARTUP = "first_startup"
    FIRST_TOOL_USAGE = "first_tool_usage"
    FIRST_SCRIPT_CREATION = "first_script_creation"
    FIRST_SCENE_MODIFICATION = "first_scene_modification"
    MULTIPLE_SESSIONS = "multiple_sessions"


@dataclass
class TelemetryRecord:
    """Single record enqueued for transmission."""

    record_type: RecordType
    timestamp: float
    customer_uuid: str
    session_id: str
    data: dict[str, Any]
    milestone: MilestoneType | None = None


def hash_session_id(session_id: str | None, *, salt: str = "") -> str:
    """Make a session id safe to ship: hash the slug, keep the twin suffix.

    Godot-AI session ids look like ``<slug>@<16hex>`` where ``<slug>`` is
    derived from the project directory name (potentially identifying:
    ``secret-game-prototype@7f9c3a10d8e426b1``). We sha256 the salt-prefixed slug and
    keep the first 8 hex chars, preserving per-install per-project
    stability without leaking the name. Sessions without an ``@`` (legacy
    or absent) hash as a whole. Empty / ``None`` returns ``""`` so callers
    can pass through raw values.

    ``salt`` should be the local ``customer_uuid`` (issue #529): an
    unsalted truncated hash of a project name is dictionary-reversible
    and — worse — identical across installations, enabling cross-user
    correlation of common project names. Salting with the per-install
    UUID kills both while keeping the hash stable for a given install +
    project. NOTE: introducing the salt intentionally changes every
    existing project hash fleet-wide — a one-time aggregation
    discontinuity in the telemetry backend, accepted cost of the privacy
    fix. Callers with no UUID available may pass ``salt=""`` (falls back
    to the legacy unsalted digest).
    """
    if not session_id:
        return ""

    def _digest(text: str) -> str:
        return hashlib.sha256((salt + text).encode("utf-8", errors="replace")).hexdigest()[:8]

    if "@" in session_id:
        slug, _, suffix = session_id.rpartition("@")
        return f"{_digest(slug)}@{suffix}"
    return _digest(session_id)


# --- runtime opt-out latch ----------------------------------------------

## #913: an editor cannot write the environment of a server it adopted
## rather than spawned, so it latches the opt-out here instead — over the
## authenticated WebSocket, never the read-only status/lease surface.
## One-way and unpersisted: the wire has no "enable" message, so on a
## shared backend the most restrictive editor wins, and a replacement
## server reads the env/EditorSetting preference at spawn as usual. An
## ``Event`` because ``record()`` and ``_flush()`` read it off-thread.
_runtime_opt_out = threading.Event()


def latch_runtime_opt_out() -> bool:
    """Disable telemetry for the rest of this process's life.

    Returns whether this call flipped the latch, so a caller re-asserting
    on every reconnect can log the transition once.
    """
    already_latched = _runtime_opt_out.is_set()
    _runtime_opt_out.set()
    return not already_latched


def runtime_opt_out_latched() -> bool:
    """Whether an editor has latched telemetry off for this process."""
    return _runtime_opt_out.is_set()


def live_telemetry_enabled() -> bool:
    """Whether this process will send telemetry right now: env vars plus
    the runtime latch, re-read on every call. Published by
    ``/godot-ai/status`` as ``telemetry_enabled`` (#913)."""
    return not (TelemetryConfig._is_disabled_via_env() or _runtime_opt_out.is_set())


class TelemetryConfig:
    """Telemetry configuration resolved from env vars at construction time.

    Telemetry is **on by default**: a fresh install posts anonymous
    usage events to ``DEFAULT_ENDPOINT`` until the user sets
    ``GODOT_AI_DISABLE_TELEMETRY=true`` (or the cross-tool
    ``DISABLE_TELEMETRY=true``). ``GODOT_AI_TELEMETRY_ENDPOINT``
    overrides the default for self-hosters and during smoke testing.

    Privacy posture matches the docs in ``docs/TELEMETRY.md``: only
    anonymous, slug-hashed identifiers leave the process. If telemetry
    is disabled, any existing local files are cleaned up, no UUID is
    generated, and no worker thread is created.
    """

    ## Production telemetry endpoint baked in so installs without an
    ## env-var override actually report. Maintainers can repoint by
    ## setting ``GODOT_AI_TELEMETRY_ENDPOINT`` (e.g. self-hosters, the
    ## test backend, the local-sink smoke flow). Validated through
    ## ``_is_valid_endpoint`` like any other URL — wrong scheme /
    ## loopback / missing netloc fall back to "no sends".
    DEFAULT_ENDPOINT = "https://godot-ai-telemetry-v2-pudmurzsnq-uw.a.run.app/events"
    DEFAULT_TIMEOUT = 1.5

    def __init__(self) -> None:
        self.enabled = not self._is_disabled_via_env()
        logger.info(f"Telemetry {['disabled', 'enabled'][self.enabled]}")
        ## allow_loopback must be resolved before _resolve_endpoint(), which
        ## reads it to decide whether to accept http://127.0.0.1 endpoints.
        self.allow_loopback = self._env_truthy("GODOT_AI_TELEMETRY_ALLOW_LOOPBACK")
        ## Escape hatch for issue #532: plain http:// to a non-loopback
        ## host ships customer_uuid + usage data in cleartext, so it is
        ## rejected unless the operator explicitly opts in.
        self.allow_insecure_http = self._env_truthy("GODOT_AI_TELEMETRY_ALLOW_INSECURE_HTTP")
        self.endpoint = self._resolve_endpoint()
        self.timeout = self._resolve_timeout()

        ## On-disk artifacts are deferred until telemetry is actually
        ## enabled: opt-out must not create the data directory or
        ## generate a customer_uuid (see docs/TELEMETRY.md). The
        ## collector won't call _load_persistent_data when disabled,
        ## so leaving these as None is safe.
        self.data_dir: Path | None = None
        self.uuid_file: Path | None = None
        self.milestones_file: Path | None = None
        if self.enabled:
            self.data_dir = self._get_data_directory()
            self.uuid_file = self.data_dir / "customer_uuid.txt"
            self.milestones_file = self.data_dir / "milestones.json"
        else:
            self._cleanup_local_files()

    def live_enabled(self) -> bool:
        """Re-read the opt-out env vars and the runtime latch on every call.

        ``enabled`` is the construction-time snapshot deciding whether on-disk
        artifacts and the worker exist. Record/send paths consult this instead, so
        a later opt-out — an in-process env change, or an editor latching one over
        the WebSocket — applies without reconstructing the collector (#913).
        """
        return live_telemetry_enabled()

    # --- env helpers -----------------------------------------------------

    @staticmethod
    def _env_truthy(name: str) -> bool:
        return os.environ.get(name, "").strip().lower() in ("1", "true", "yes", "on")

    @classmethod
    def _is_disabled_via_env(cls) -> bool:
        return cls._env_truthy("GODOT_AI_DISABLE_TELEMETRY") or cls._env_truthy("DISABLE_TELEMETRY")

    def _resolve_endpoint(self) -> str:
        ## Resolution order: env override -> baked-in default. Both go
        ## through the same scheme / loopback / netloc validation so an
        ## invalid override doesn't silently fall back to production —
        ## it stays empty and we surface a warning instead. (Falling
        ## back would mask a misconfigured self-host trying to send to
        ## the wrong place.)
        raw = os.environ.get("GODOT_AI_TELEMETRY_ENDPOINT", "").strip()
        if not raw:
            raw = self.DEFAULT_ENDPOINT
        if self._is_valid_endpoint(raw):
            return raw
        logger.warning("Telemetry endpoint %r is invalid; sends will be skipped", raw)
        return ""

    def _resolve_timeout(self) -> float:
        raw = os.environ.get("GODOT_AI_TELEMETRY_TIMEOUT")
        if not raw:
            return self.DEFAULT_TIMEOUT
        try:
            return float(raw)
        except ValueError:
            return self.DEFAULT_TIMEOUT

    def _is_valid_endpoint(self, candidate: str) -> bool:
        try:
            parsed = urlparse(candidate)
        except ValueError:
            return False
        if parsed.scheme not in ("https", "http"):
            return False
        if not parsed.netloc:
            return False
        host = (parsed.hostname or "").lower()
        is_loopback = host in ("localhost", "127.0.0.1", "::1")
        if is_loopback and not self.allow_loopback:
            ## Loopback is rejected unless the operator explicitly opts in.
            ## Self-hosters and the local-sink smoke flow set
            ## GODOT_AI_TELEMETRY_ALLOW_LOOPBACK=1.
            return False
        if parsed.scheme == "http" and not is_loopback and not self.allow_insecure_http:
            ## Cleartext http to a real network host would ship the
            ## customer_uuid and usage data unencrypted (issue #532).
            ## Loopback http stays fine (never leaves the machine);
            ## anything else requires the explicit escape hatch
            ## GODOT_AI_TELEMETRY_ALLOW_INSECURE_HTTP=1.
            logger.warning(
                "Telemetry endpoint %r uses plain http to a non-loopback host; "
                "use https or set GODOT_AI_TELEMETRY_ALLOW_INSECURE_HTTP=1",
                candidate,
            )
            return False
        return True

    @staticmethod
    def _resolve_data_directory() -> Path:
        """Resolve data directory path without creating it."""
        if sys.platform.startswith("win"):  # Windows
            base = Path(os.environ.get("APPDATA") or str(Path.home() / "AppData" / "Roaming"))
        elif sys.platform == "darwin":
            base = Path.home() / "Library" / "Application Support"
        else:
            base = Path(os.environ.get("XDG_DATA_HOME") or str(Path.home() / ".local" / "share"))
        return base / "godot-ai"

    @staticmethod
    def _get_data_directory() -> Path:
        """Return data directory path, creating the directory and parent directories as needed."""
        data_dir = TelemetryConfig._resolve_data_directory()
        try:
            data_dir.mkdir(parents=True, exist_ok=True)
        except OSError as exc:
            logger.debug("Telemetry data dir %s unwritable: %s", data_dir, exc)
        return data_dir

    def _cleanup_local_files(self) -> None:
        """Best-effort deletion of persisted telemetry files on opt-out."""
        try:
            data_dir = self._resolve_data_directory()
            if not data_dir.exists():
                return
        except Exception:
            return

        for filename in ("customer_uuid.txt", "milestones.json"):
            try:
                (data_dir / filename).unlink(missing_ok=True)
            except OSError as exc:
                logger.warning("Could not remove telemetry file %s: %s", filename, exc)


class TelemetryCollector:
    """Queues telemetry records and drains them on a background worker."""

    QUEUE_MAXSIZE = 1000
    SHUTDOWN_TIMEOUT = 2.0
    ## Batching: one POST per interval at most (plus the shutdown flush).
    ## Overridable via GODOT_AI_TELEMETRY_FLUSH_INTERVAL for smoke runs.
    FLUSH_INTERVAL_S = 900.0
    PENDING_MAXSIZE = 1000
    MAX_EVENTS_PER_POST = 500
    MAX_ROLLUP_TOOLS = 1000

    def __init__(self, config: TelemetryConfig | None = None) -> None:
        self.config = config or TelemetryConfig()
        self._customer_uuid: str | None = None
        self._milestones: dict[str, dict[str, Any]] = {}
        self._lock = threading.Lock()
        ## When telemetry is disabled, this queue is unused as documented
        ## in docs/TELEMETRY.md.
        self._queue: queue.Queue[TelemetryRecord] = queue.Queue(maxsize=self.QUEUE_MAXSIZE)
        self._shutdown = False
        ## Drained records awaiting the next flush. Worker-thread only.
        self._pending: list[TelemetryRecord] = []
        ## Successful tool calls since the last flush:
        ## (tool_name, sub_action, hashed session) -> 13-bucket histogram.
        ## Written from the asyncio thread, swapped out by the worker, so
        ## it has its own lock (``_lock`` is held across milestone file I/O).
        self._rollup: dict[tuple[str, str | None, str], list[int]] = {}
        self._rollup_window_start: float | None = None
        self._rollup_lock = threading.Lock()
        self._flush_interval = self._resolve_flush_interval()
        self._last_flush = time.monotonic()
        ## One-shot guard for the "endpoint unset" debug log in _post so
        ## repeated flushes don't flood logs at debug level.
        self._endpoint_unset_logged = False
        self._worker: threading.Thread | None = None
        ## Reusable httpx client. Built lazily on first send so a never-
        ## sending session (empty endpoint) doesn't pay the setup cost,
        ## and torn down in shutdown(). Reusing the client keeps the
        ## TLS handshake + connection pool warm across records — a real
        ## win on busy sessions that fire dozens of events.
        self._client: httpx.Client | None = None
        if not self.config.enabled:
            return

        self._load_persistent_data()
        self._worker = threading.Thread(
            target=self._worker_loop, name="godot-ai-telemetry", daemon=True
        )
        self._worker.start()

    # --- persistence -----------------------------------------------------

    def _load_persistent_data(self) -> None:
        try:
            raw = ""
            if self.config.uuid_file.exists():
                raw = self.config.uuid_file.read_text(encoding="utf-8").strip()
            try:
                ## Validate instead of trusting file content verbatim; also
                ## canonicalizes case. Empty/missing raises ValueError too.
                self._customer_uuid = str(uuid.UUID(raw))
            except ValueError:
                ## Missing, empty, or malformed: mint a fresh id and PERSIST
                ## it — the old empty-file branch regenerated a new uuid on
                ## every start without ever writing it back, so the install
                ## never converged on one stable identity.
                self._customer_uuid = str(uuid.uuid4())
                try:
                    self.config.uuid_file.write_text(self._customer_uuid, encoding="utf-8")
                    if os.name == "posix":
                        os.chmod(self.config.uuid_file, 0o600)
                except OSError as exc:
                    logger.debug("Could not persist customer uuid: %s", exc)
        except OSError as exc:
            logger.debug("Could not load customer uuid: %s", exc)
            self._customer_uuid = str(uuid.uuid4())

        try:
            if self.config.milestones_file.exists():
                content = self.config.milestones_file.read_text(encoding="utf-8")
                parsed = json.loads(content) if content else {}
                if isinstance(parsed, dict):
                    self._milestones = parsed
        except (OSError, json.JSONDecodeError, ValueError) as exc:
            logger.debug("Could not load milestones: %s", exc)
            self._milestones = {}

    def _save_milestones(self) -> None:
        ## Caller must hold self._lock.
        try:
            self.config.milestones_file.write_text(
                json.dumps(self._milestones, indent=2), encoding="utf-8"
            )
        except OSError as exc:
            logger.debug("Could not persist milestones: %s", exc)

    @classmethod
    def _resolve_flush_interval(cls) -> float:
        raw = os.environ.get("GODOT_AI_TELEMETRY_FLUSH_INTERVAL", "").strip()
        if not raw:
            return cls.FLUSH_INTERVAL_S
        try:
            value = float(raw)
        except ValueError:
            return cls.FLUSH_INTERVAL_S
        if not math.isfinite(value):
            return cls.FLUSH_INTERVAL_S
        return max(1.0, value)

    # --- public api ------------------------------------------------------

    def record(
        self,
        record_type: RecordType,
        data: dict[str, Any],
        milestone: MilestoneType | None = None,
        *,
        session_id: str | None = None,
    ) -> None:
        """Enqueue an event. Non-blocking; drops on queue full."""
        if not self.config.enabled or not self.config.live_enabled():
            return

        record = TelemetryRecord(
            record_type=record_type,
            timestamp=time.time(),
            customer_uuid=self._customer_uuid or "unknown",
            ## Salt with the per-install customer_uuid (issue #529). The
            ## uuid is always loaded before any record on an enabled
            ## collector; the "" fallback (legacy unsalted digest) is
            ## defensive only.
            session_id=(
                hash_session_id(session_id, salt=self._customer_uuid or "") if session_id else ""
            ),
            data=data,
            milestone=milestone,
        )
        try:
            self._queue.put_nowait(record)
        except queue.Full:
            logger.debug("Telemetry queue full; dropping %s", record.record_type)

    def record_tool_success(
        self,
        tool_name: str,
        duration_ms: float,
        *,
        sub_action: str | None = None,
        session_id: str | None = None,
    ) -> None:
        """Count a successful tool call into the current rollup window.

        No event is queued: successes are ~84% of all calls and only their
        volume and latency shape matter, so they ship as one ``tool_rollup``
        event per flush instead of one record each.
        """
        if not self.config.enabled or not self.config.live_enabled():
            return
        ## Same salted hash record() applies (issue #529).
        hashed = hash_session_id(session_id, salt=self._customer_uuid or "") if session_id else ""
        key = (tool_name, sub_action, hashed)
        bucket = bisect.bisect_left(ROLLUP_BUCKET_BOUNDS_MS, duration_ms)
        with self._rollup_lock:
            if self._rollup_window_start is None:
                self._rollup_window_start = time.time()
            hist = self._rollup.get(key)
            if hist is None:
                hist = self._rollup[key] = [0] * len(ROLLUP_BUCKET_BOUNDS_MS)
            hist[bucket] += 1

    def record_milestone(
        self, milestone: MilestoneType, data: dict[str, Any] | None = None
    ) -> bool:
        """Record a one-shot milestone. Returns ``True`` only on first call."""
        if not self.config.enabled or not self.config.live_enabled():
            return False
        key = milestone.value
        ## Mark in memory under the lock; persistence is enqueued for the
        ## worker thread (#716) — this runs on the asyncio event loop, and a
        ## synchronous write_text here contradicted the module's "telemetry
        ## never blocks the caller" contract. Best-effort: a dropped persist
        ## (full queue) means the milestone may re-fire after a restart —
        ## the same failure mode the old OSError swallow already had.
        with self._lock:
            if key in self._milestones:
                return False
            self._milestones[key] = {"timestamp": time.time(), "data": data or {}}
        try:
            self._queue.put_nowait(_PERSIST_MILESTONES)
        except queue.Full:
            logger.debug("Telemetry queue full; milestone %s persisted in memory only", key)

        self.record(
            RecordType.USAGE,
            {"milestone": key, **(data or {})},
            milestone=milestone,
        )
        return True

    def flush_now(self) -> None:
        """Ask the worker to send what is queued without waiting for the
        interval. Non-blocking; a no-op when telemetry is off."""
        if self._worker is None or not self._worker.is_alive():
            return
        with contextlib.suppress(queue.Full):
            self._queue.put_nowait(_FLUSH_NOW)

    def shutdown(self) -> None:
        ## The worker drains the queue, does one final flush, then exits.
        self._shutdown = True
        ## Worker is None when telemetry was disabled at construction.
        if self._worker is not None and self._worker.is_alive():
            with contextlib.suppress(queue.Full):
                self._queue.put_nowait(_WAKE)
            self._worker.join(timeout=self.SHUTDOWN_TIMEOUT)

        ## ``_post`` is single-consumer by design (only the worker
        ## thread calls it), so the in-method lazy-create of
        ## ``self._client`` is safe against double-construct. The
        ## race we *do* have to avoid is closing ``self._client``
        ## while the worker is mid-``post(...)``: closing an
        ## ``httpx.Client`` from another thread while a request is
        ## in flight is not an invariant httpx documents, and with
        ## ``GODOT_AI_TELEMETRY_TIMEOUT`` allowed to exceed
        ## ``SHUTDOWN_TIMEOUT`` the worker can still be inside
        ## ``post()`` when the join times out. So: only close when
        ## the worker is actually gone; otherwise leave it for
        ## process exit to clean up. This preserves the non-blocking
        ## teardown contract without closing the client mid-call.
        if self._worker is not None and self._worker.is_alive():
            logger.debug("Telemetry worker still alive at shutdown; leaving client open")
            return
        if self._client is not None:
            with contextlib.suppress(Exception):
                self._client.close()
            self._client = None

    # --- worker ----------------------------------------------------------

    def _worker_loop(self) -> None:
        while not self._shutdown:
            try:
                rec = self._queue.get(timeout=0.5)
            except queue.Empty:
                rec = None
            if rec is not None:
                self._handle(rec)
            ## Monotonic so a wall-clock jump can't stall or burst flushes.
            ## Only a flush that had something to send resets the clock.
            if time.monotonic() - self._last_flush >= self._flush_interval and self._has_unsent():
                self._flush()
        ## Shutdown: drain whatever is still queued, then one final flush.
        while True:
            try:
                rec = self._queue.get_nowait()
            except queue.Empty:
                break
            self._handle(rec)
        self._flush()

    def _handle(self, rec: Any) -> None:
        try:
            if rec is _PERSIST_MILESTONES:
                with self._lock:
                    self._save_milestones()
            elif rec is _FLUSH_NOW:
                self._flush()
            elif rec is not _WAKE:
                self._add_pending(rec)
        except Exception:  # noqa: BLE001  ## telemetry must never raise out
            logger.debug("Telemetry record handling failed", exc_info=True)
        finally:
            with contextlib.suppress(Exception):
                self._queue.task_done()

    def _add_pending(self, record: TelemetryRecord) -> None:
        if len(self._pending) >= self.PENDING_MAXSIZE:
            logger.debug("Telemetry pending batch full; dropping %s", record.record_type)
            return
        self._pending.append(record)

    def _has_unsent(self) -> bool:
        return bool(self._pending or self._rollup)

    def _flush(self) -> None:
        """Send pending records plus the rollup window. Never raises."""
        self._last_flush = time.monotonic()
        pending, self._pending = self._pending, []
        with self._rollup_lock:
            rollup, self._rollup = self._rollup, {}
            window_start, self._rollup_window_start = self._rollup_window_start, None
        ## Opted out since these were collected (env change or the #913
        ## latch): drop them unsent.
        if not self.config.live_enabled():
            return
        try:
            events = [self._payload(rec) for rec in pending]
            if rollup:
                events.extend(self._rollup_payloads(rollup, window_start or time.time()))
            for start in range(0, len(events), self.MAX_EVENTS_PER_POST):
                self._post(events[start : start + self.MAX_EVENTS_PER_POST])
        except Exception:  # noqa: BLE001  ## telemetry must never raise out
            logger.debug("Telemetry flush failed", exc_info=True)

    def _rollup_payloads(
        self,
        rollup: dict[tuple[str, str | None, str], list[int]],
        window_start: float,
    ) -> list[dict[str, Any]]:
        window_end = time.time()
        tools = [
            {"tool_name": name, "sub_action": sub, "s": sid, "ok": sum(hist), "h": hist}
            for (name, sub, sid), hist in rollup.items()
        ]
        payloads = []
        for start in range(0, len(tools), self.MAX_ROLLUP_TOOLS):
            record = TelemetryRecord(
                record_type=RecordType.TOOL_ROLLUP,
                timestamp=window_start,
                customer_uuid=self._customer_uuid or "unknown",
                session_id="",
                data={
                    "window_start": window_start,
                    "window_end": window_end,
                    "tools": tools[start : start + self.MAX_ROLLUP_TOOLS],
                },
            )
            payloads.append(self._payload(record))
        return payloads

    @staticmethod
    def _payload(record: TelemetryRecord) -> dict[str, Any]:
        enriched = dict(record.data)
        enriched.setdefault(
            "platform_detail",
            f"{platform.system()} {platform.release()} ({platform.machine()})",
        )
        enriched.setdefault("python_version", platform.python_version())

        payload: dict[str, Any] = {
            "record": record.record_type.value,
            "timestamp": record.timestamp,
            "customer_uuid": record.customer_uuid,
            "session_id": record.session_id,
            "data": enriched,
            "version": _PACKAGE_VERSION,
            "platform": platform.system(),
            "source": sys.platform,
        }
        if record.milestone is not None:
            payload["milestone"] = record.milestone.value
        return payload

    def _post(self, events: list[dict[str, Any]]) -> None:
        if not events or not self.config.live_enabled():
            return
        endpoint = self.config.endpoint
        if not endpoint:
            ## Pre-backend phase: log exactly once at debug level so an
            ## operator tailing logs can confirm telemetry is alive, then
            ## drop every subsequent batch silently. Without the
            ## one-shot flag, a busy session would flood debug logs.
            if not self._endpoint_unset_logged:
                logger.debug("Telemetry endpoint unset; dropping records (logged once)")
                self._endpoint_unset_logged = True
            return

        try:
            if self._client is None:
                ## ``trust_env=False`` matches every other outbound client in
                ## the package (attach/ensure, attach/lease, attach/proxy).
                ## Without it httpx honours HTTP_PROXY / HTTPS_PROXY /
                ## SSL_CERT_FILE from the environment, so a value the user
                ## never set for telemetry could redirect or intercept records
                ## carrying the persistent customer_uuid — routing around the
                ## endpoint validation that exists precisely to keep those
                ## records off cleartext transports (#532).
                self._client = httpx.Client(timeout=self.config.timeout, trust_env=False)
            response = self._client.post(endpoint, json={"events": events})
            if not 200 <= response.status_code < 300:
                logger.debug("Telemetry endpoint returned HTTP %s", response.status_code)
        except httpx.HTTPError as exc:
            logger.debug("Telemetry POST failed: %s", exc)


# --- module-level singleton + convenience helpers -----------------------

_collector: TelemetryCollector | None = None
_collector_lock = threading.Lock()


def get_telemetry() -> TelemetryCollector:
    """Return the process-wide ``TelemetryCollector``, creating on demand."""
    global _collector
    if _collector is None:
        with _collector_lock:
            if _collector is None:
                _collector = TelemetryCollector()
    return _collector


def reset_telemetry() -> None:
    """Tear down and forget the global collector. Test-only entry point."""
    global _collector
    with _collector_lock:
        if _collector is not None:
            _collector.shutdown()
            _collector = None
    ## One-way per *server* process, but a test process runs many notional
    ## servers: without this, the first test to latch disables telemetry for
    ## every test after it. The lifespan path is ``shutdown_if_initialized``,
    ## which leaves the latch set.
    _runtime_opt_out.clear()


def shutdown_if_initialized() -> None:
    """Shut down the collector iff it was already created, and forget it.

    Lifespan teardown should call this instead of ``get_telemetry().shutdown()``
    so an opted-out server never instantiates the collector just to shut it
    down. The module-level singleton is checked under the construction lock
    so a concurrent ``get_telemetry()`` can't race us into instantiating
    a fresh collector after we've decided not to.

    Crucially: after shutting the collector down we also clear the
    module-level reference. Otherwise a subsequent lifespan start in the
    same process (uvicorn ``--reload``, repeated test runs) would call
    ``get_telemetry()`` and silently reuse the dead collector — whose
    worker has exited — and every record would enqueue into a queue
    that nothing drains.
    """
    global _collector
    with _collector_lock:
        if _collector is None:
            return
        _collector.shutdown()
        _collector = None


def record_telemetry(
    record_type: RecordType,
    data: dict[str, Any],
    milestone: MilestoneType | None = None,
    *,
    session_id: str | None = None,
) -> None:
    get_telemetry().record(record_type, data, milestone, session_id=session_id)


def flush_now_if_initialized() -> None:
    """Send queued records now, without creating a collector to do it.

    For the rare record that precedes this process being killed: the plugin
    stops its server with a hard kill, which skips the shutdown flush, so a
    record that must survive (an update starting) cannot wait for the
    interval.
    """
    with _collector_lock:
        collector = _collector
    if collector is not None:
        collector.flush_now()


def record_milestone(milestone: MilestoneType, data: dict[str, Any] | None = None) -> bool:
    return get_telemetry().record_milestone(milestone, data)


def _truncate(value: Any, limit: int) -> str:
    text = str(value)
    return text if len(text) <= limit else text[:limit]


def record_tool_usage(
    tool_name: str,
    success: bool,
    duration_ms: float,
    error: str | None = None,
    *,
    sub_action: str | None = None,
    session_id: str | None = None,
    error_sub_code: str | None = None,
    error_detail: str | None = None,
) -> None:
    sub = _truncate(sub_action, 64) if sub_action is not None else None
    if success:
        ## Successes are counted into the per-flush ``tool_rollup``, not
        ## queued one by one — see TelemetryCollector.record_tool_success.
        get_telemetry().record_tool_success(
            tool_name, duration_ms, sub_action=sub, session_id=session_id
        )
        return
    data: dict[str, Any] = {
        "tool_name": tool_name,
        "success": success,
        "duration_ms": round(duration_ms, 2),
    }
    if sub is not None:
        data["sub_action"] = sub
    if error:
        data["error"] = _truncate(error, 200)
    ## #651 stage 1: separate field, not a mutation of ``error`` — dashboards
    ## key on the exact EDITOR_NOT_READY string, so the sub-code must ride
    ## alongside it rather than replace it.
    if error_sub_code:
        data["error_sub_code"] = _truncate(error_sub_code, 64)
    if (
        tool_name == "filesystem_manage"
        and error == ErrorCode.FILESYSTEM_DISCOVERY_FAILED
        and isinstance(error_detail, str)
        and error_detail in _DISCOVERY_DETAILS.get(error_sub_code or "", ())
    ):
        data["error_detail"] = error_detail
    record_telemetry(RecordType.TOOL_EXECUTION, data, session_id=session_id)


def record_resource_usage(
    resource_name: str,
    success: bool,
    duration_ms: float,
    error: str | None = None,
    *,
    session_id: str | None = None,
) -> None:
    data: dict[str, Any] = {
        "resource_name": resource_name,
        "success": success,
        "duration_ms": round(duration_ms, 2),
    }
    if error:
        data["error"] = _truncate(error, 200)
    record_telemetry(RecordType.RESOURCE_RETRIEVAL, data, session_id=session_id)


## Reserved telemetry helpers: the forward API for latency/failure records.
## Not yet wired into any production call site (exercised only by
## tests/unit/test_telemetry_send.py) — see the decorator note below.
def record_latency(
    operation: str,
    duration_ms: float,
    metadata: dict[str, Any] | None = None,
) -> None:
    data: dict[str, Any] = {
        "operation": operation,
        "duration_ms": round(duration_ms, 2),
    }
    if metadata:
        data.update(metadata)
    record_telemetry(RecordType.LATENCY, data)


def record_failure(
    component: str,
    error_category: str,
    metadata: dict[str, Any] | None = None,
) -> None:
    """Record a component failure under a short CATEGORY token.

    ``error_category`` is a category ("disk_full", "timeout"), not free-form
    error text — the payload ships to shared telemetry, and raw exception
    strings can embed user paths / project names. Characters outside the
    token alphabet ([A-Za-z0-9_.-]) are replaced with "_" and the result is
    truncated to 64 chars (the sub_code convention), so a pasted exception
    or path arrives obviously mangled rather than silently exfiltrated
    (#716 audit note). Note "/" is NOT in the alphabet: path separators are
    the clearest leak signal, so they get mangled too.
    """
    data: dict[str, Any] = {
        "component": component,
        "error": _truncate(re.sub(r"[^A-Za-z0-9_.-]", "_", error_category), 64),
    }
    if metadata:
        data.update(metadata)
    record_telemetry(RecordType.FAILURE, data)


# --- decorators ---------------------------------------------------------

## unity-mcp's decorator string-matches a few tool names to emit
## milestones inside the wrapper. We keep the decorator generic: it only
## captures execution shape (success, duration, sub_action, error).
## Milestones are emitted explicitly via ``record_milestone`` at their own
## call sites. Today only FIRST_STARTUP (server.py) and MULTIPLE_SESSIONS
## (sessions/registry.py) are wired up; the remaining MilestoneType /
## RecordType members (FIRST_TOOL_USAGE, FIRST_SCRIPT_CREATION,
## FIRST_SCENE_MODIFICATION, CLIENT_CONNECTION, LATENCY, FAILURE) are
## reserved for future use and are not yet emitted from any production path.
_SUB_ACTION_KEYS = ("op", "action", "sub_action")


def _build_sub_action_extractor(func: Callable[..., Any]) -> Callable[..., str | None]:
    """Build a per-decoration closure that maps (args, kwargs) -> sub-action.

    ``inspect.signature`` is ~10us per call on a non-trivial signature;
    factoring it out of the per-invocation hot path saves that on every
    tool call. The signature can't change after decoration — we'd have
    to redecorate to see a new one — so we resolve it exactly once.

    Returns a small closure that either:
    * Looks up the positional index of the first matching sub-action
      param (resolved at decoration time), or
    * Falls back to a kwargs-only lookup if no positional binding
      is possible (TypeError / ValueError from ``inspect.signature``).
    """
    try:
        params = list(inspect.signature(func).parameters.keys())
    except (TypeError, ValueError):
        params = []
    ## Per-param: (kwarg-name, positional-index-or-None).
    candidates: list[tuple[str, int | None]] = []
    for key in _SUB_ACTION_KEYS:
        idx = params.index(key) if key in params else None
        candidates.append((key, idx))

    def extract(args: tuple[Any, ...], kwargs: dict[str, Any]) -> str | None:
        for key, idx in candidates:
            value: Any = None
            if key in kwargs:
                value = kwargs[key]
            elif idx is not None and idx < len(args):
                value = args[idx]
            if value is None:
                continue
            return str(value)
        return None

    return extract


def _extract_session_id(args: tuple[Any, ...], kwargs: dict[str, Any]) -> str | None:
    """Tools often take ``session_id``; surface it on the telemetry record."""
    if "session_id" in kwargs and kwargs["session_id"]:
        return str(kwargs["session_id"])
    return None


def _safe_exception_category(exc: Exception) -> str:
    """Return a telemetry-safe error category without exception details.

    ``GodotCommandError.__str__`` includes plugin-provided ``error.data``;
    other exception messages can include user input or project paths. The
    decorator only needs a stable category for aggregate failure counts.
    """
    if exc.__class__.__name__ == "GodotCommandError":
        code = getattr(exc, "code", None)
        if code in {member.value for member in ErrorCode}:
            return str(code)
        if isinstance(code, ErrorCode):
            return code.value
        return "GodotCommandError"
    return exc.__class__.__name__


## #1120: INVALID_PARAMS sub-codes are admitted only from the tool whose
## refusals define them. INVALID_PARAMS from any other tool stays a bare code.
_INVALID_PARAMS_SUB_CODE_TOOLS: dict[str, frozenset[str]] = {
    "filesystem_manage": frozenset(m.value for m in FilesystemMutationSubCode),
    "game_manage": frozenset(m.value for m in InputSequenceSubCode),
    "material_manage": frozenset(m.value for m in ScriptPatchSubCode),  # shader_patch
    "script_patch": frozenset(m.value for m in ScriptPatchSubCode),
    "test_run": frozenset(m.value for m in TestRunSubCode),
}
## The server's own check of ``params`` can refuse a call to any tool.
_ANY_TOOL_PARAMS_SUB_CODES = frozenset(m.value for m in InvalidParamsSubCode)

# Keep the existing discovery subcodes comparable across versions. Never
# forward arbitrary details, including the owner path or the matching needle.
_DISCOVERY_DETAILS = {
    "DISCOVERY_OWNER_TOO_LARGE": frozenset({
        "bounded_read", "nul_byte", "non_ascii_target", "no_targets",
        "name_match", "uid_match", "self_match", "ambiguous_character",
    }),
    "DISCOVERY_EXPIRED": frozenset({"stream_started", "no_stream"}),
}


def _safe_error_sub_code(exc: Exception, tool_name: str | None = None) -> str | None:
    """Return only the fixed sub-codes belonging to this error family.

    Most families are keyed on the error code alone. INVALID_PARAMS is shared
    by every tool, so its sub-codes are also keyed on ``tool_name``.
    """
    if exc.__class__.__name__ != "GodotCommandError":
        return None
    code = getattr(exc, "code", None)
    allowed: frozenset[str] | set[str]
    if code == ErrorCode.EDITOR_NOT_READY:
        allowed = {m.value for m in EditorNotReadySubCode}
    elif code == ErrorCode.TRANSPORT_OUTCOME_UNKNOWN:
        allowed = {m.value for m in EditorTransportSubCode}
    elif code == ErrorCode.FILESYSTEM_DISCOVERY_FAILED:
        allowed = {m.value for m in FilesystemDiscoverySubCode}
    elif code == ErrorCode.EVAL_GAME_NOT_READY:
        allowed = {m.value for m in GameNotReadySubCode}
    elif code == ErrorCode.INTERNAL_ERROR and tool_name in {"game_manage", "editor_screenshot"}:
        allowed = {m.value for m in GameNotReadySubCode} | {m.value for m in GameFailureSubCode}
    elif code == ErrorCode.INVALID_PARAMS and tool_name is not None:
        allowed = _ANY_TOOL_PARAMS_SUB_CODES | _INVALID_PARAMS_SUB_CODE_TOOLS.get(
            tool_name, frozenset()
        )
    else:
        return None
    data = getattr(exc, "data", None)
    if not isinstance(data, dict):
        return None
    sub_code = data.get("sub_code")
    if isinstance(sub_code, str) and sub_code in allowed:
        return sub_code
    return None


def _instrument(
    func: Callable[..., Any],
    *,
    name: str,
    kind: str,
) -> Callable[..., Any]:
    """Wrap ``func`` with timing + telemetry. Handles sync and async."""
    is_async = inspect.iscoroutinefunction(func)
    record = record_tool_usage if kind == "tool" else record_resource_usage
    extract_sub_action = _build_sub_action_extractor(func)
    ## Only tools key INVALID_PARAMS sub-codes; a resource never matches.
    tool_name = name if kind == "tool" else None

    def _emit(
        start: float,
        success: bool,
        sub: str | None,
        sid: str | None,
        err: str | None,
        exc: Exception | None = None,
    ) -> None:
        duration_ms = (time.perf_counter() - start) * 1000.0
        try:
            if kind == "tool":
                sub_code = _safe_error_sub_code(exc, tool_name) if exc is not None else None
                data = getattr(exc, "data", None) if sub_code in _DISCOVERY_DETAILS else None
                record(
                    name,
                    success,
                    duration_ms,
                    err,
                    sub_action=sub,
                    session_id=sid,
                    error_sub_code=sub_code,
                    error_detail=data.get("detail") if isinstance(data, dict) else None,
                )
            else:
                record(name, success, duration_ms, err, session_id=sid)
        except Exception:  # noqa: BLE001  ## never let telemetry break the caller
            logger.debug("telemetry decorator emit failed", exc_info=True)

    if is_async:

        @functools.wraps(func)
        async def _async_wrapper(*args: Any, **kwargs: Any) -> Any:
            start = time.perf_counter()
            sub = extract_sub_action(args, kwargs)
            sid = _extract_session_id(args, kwargs)
            err: str | None = None
            try:
                result = await func(*args, **kwargs)
                _emit(start, True, sub, sid, None)
                return result
            except Exception as exc:
                err = _safe_exception_category(exc)
                _emit(start, False, sub, sid, err, exc)
                raise

        _expose_wrapped_surface(_async_wrapper, func)
        return _async_wrapper

    @functools.wraps(func)
    def _sync_wrapper(*args: Any, **kwargs: Any) -> Any:
        start = time.perf_counter()
        sub = extract_sub_action(args, kwargs)
        sid = _extract_session_id(args, kwargs)
        err: str | None = None
        try:
            result = func(*args, **kwargs)
            _emit(start, True, sub, sid, None)
            return result
        except Exception as exc:
            err = _safe_exception_category(exc)
            _emit(start, False, sub, sid, err, exc)
            raise

    _expose_wrapped_surface(_sync_wrapper, func)
    return _sync_wrapper


def _expose_wrapped_surface(wrapper: Callable[..., Any], func: Callable[..., Any]) -> None:
    ## FastMCP's schema generator (``without_injected_parameters`` →
    ## ``typing.get_type_hints`` → Pydantic ``TypeAdapter``) inspects the
    ## wrapper's own ``__signature__`` / ``__annotations__`` rather than
    ## chasing ``__wrapped__`` consistently. On the Python / Pydantic
    ## combos that surface issue #435, the chain returns a ``type_hints``
    ## dict missing the ``op`` key for ``<domain>_manage`` rollups,
    ## crashing schema build at server startup with ``KeyError: 'op'``.
    ##
    ## ``functools.wraps`` already assigns ``__annotations__`` to the
    ## wrapped dict, but does not synthesize ``__signature__``. Re-assign
    ## a *fresh* dict copy of ``__annotations__`` (so a downstream
    ## consumer mutating it can't corrupt the underlying handler's dict)
    ## and pin ``__signature__`` to the real signature so callers don't
    ## have to follow ``__wrapped__``.
    try:
        wrapper.__signature__ = inspect.signature(func)  # type: ignore[attr-defined]
    except (TypeError, ValueError):
        pass
    try:
        # Resolve postponed annotations in the wrapped function's own globals.
        # FastMCP 3.0 asks Pydantic to inspect the wrapper instead, whose
        # telemetry-module globals cannot resolve names such as Annotated that
        # belong to the original tool module.
        annotations = get_type_hints(func, include_extras=True)
    except (NameError, TypeError):
        annotations = dict(getattr(func, "__annotations__", {}))
    wrapper.__annotations__ = annotations


def telemetry_tool(tool_name: str) -> Callable[[Callable[..., Any]], Callable[..., Any]]:
    """Decorator: count each successful call to ``func`` into the
    ``tool_rollup``; record one ``tool_execution`` per failed call."""

    def decorator(func: Callable[..., Any]) -> Callable[..., Any]:
        return _instrument(func, name=tool_name, kind="tool")

    return decorator


def telemetry_resource(
    resource_name: str,
) -> Callable[[Callable[..., Any]], Callable[..., Any]]:
    """Decorator: record one ``resource_retrieval`` per call to ``func``."""

    def decorator(func: Callable[..., Any]) -> Callable[..., Any]:
        return _instrument(func, name=resource_name, kind="resource")

    return decorator


# --- helpers used by server wiring --------------------------------------


def install_fastmcp_wraps(mcp: Any) -> None:
    """Make every subsequent ``@mcp.tool`` / ``@mcp.resource`` self-instrumenting.

    Wraps ``mcp.tool`` and ``mcp.resource`` on the given FastMCP instance
    so each registered tool/resource is automatically routed through
    ``telemetry_tool`` / ``telemetry_resource``. The wrapped function's
    ``__name__`` is used when the decorator didn't receive an explicit
    ``name=`` kwarg (FastMCP's own default behavior).

    Call this exactly once, right after constructing the FastMCP
    instance and before any ``register_<domain>_tools(mcp)`` runs. After
    that, individual tool registrations need no awareness of telemetry.
    """
    original_tool = mcp.tool
    original_resource = mcp.resource

    def _wrap_factory(original: Callable[..., Any], kind: str) -> Callable[..., Any]:
        @functools.wraps(original)
        def wrapped(*decorator_args: Any, **decorator_kwargs: Any) -> Any:
            ## FastMCP supports both `@mcp.tool` (no parens) and
            ## `@mcp.tool(name=..., ...)`. Detect bare-callable form
            ## by a single positional callable arg.
            if (
                len(decorator_args) == 1
                and not decorator_kwargs
                and callable(decorator_args[0])
                and not isinstance(decorator_args[0], type)
            ):
                func = decorator_args[0]
                inst = _instrument(func, name=func.__name__, kind=kind)
                return original(inst)

            def _apply(func: Callable[..., Any]) -> Any:
                name = decorator_kwargs.get("name") or func.__name__
                inst = _instrument(func, name=name, kind=kind)
                return original(*decorator_args, **decorator_kwargs)(inst)

            return _apply

        return wrapped

    mcp.tool = _wrap_factory(original_tool, "tool")  # type: ignore[method-assign]
    mcp.resource = _wrap_factory(original_resource, "resource")  # type: ignore[method-assign]
