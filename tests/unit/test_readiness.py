"""Unit tests for readiness gating."""

from __future__ import annotations

import re

import pytest

from godot_ai.godot_client.client import GodotCommandError
from godot_ai.handlers import editor as editor_handlers
from godot_ai.handlers import project as project_handlers
from godot_ai.handlers._readiness import (
    _IMPORTING_HOLD_CAP_SECONDS,
    _IMPORTING_HOLD_PROBE_INTERVAL_SECONDS,
    require_writable_async,
)
from godot_ai.protocol.envelope import KNOWN_READINESS
from godot_ai.protocol.errors import ErrorCode
from godot_ai.runtime.direct import DirectRuntime
from godot_ai.sessions.registry import Session, SessionRegistry


def _make_session(readiness: str = "ready") -> Session:
    return Session(
        session_id="test-001",
        godot_version="4.4.1",
        project_path="/tmp/test",
        plugin_version="0.0.1",
        readiness=readiness,
    )


def test_session_readiness_in_to_dict():
    session = _make_session("importing")
    d = session.to_dict()
    assert d["readiness"] == "importing"


def test_godot_command_error_without_data_preserves_legacy_format():
    err = GodotCommandError(code=ErrorCode.EDITOR_NOT_READY, message="oops")
    assert err.data == {}
    assert str(err) == "EDITOR_NOT_READY: oops"


def test_session_readiness_defaults_to_ready():
    session = Session(
        session_id="x",
        godot_version="4.4.1",
        project_path="/tmp",
        plugin_version="0.0.1",
    )
    assert session.readiness == "ready"


# --- Shared stub: counts probe calls and can simulate plugin disconnect.
# Used by both the editor_state self-heal tests (#262) and the
# require_writable_async live-probe tests (#437). ---


class _EditorStateClient:
    """Stub plugin that handles `get_editor_state` and tracks probe traffic.

    `readiness=None` means "omit the field from the response" — older plugins
    pre-dating the readiness self-heal don't emit it.

    `raise_on_probe=True` simulates a plugin disconnect / probe timeout so
    tests can exercise the require_writable_async fallback path.
    """

    def __init__(self, readiness: str | None, raise_on_probe: bool = False):
        self._readiness = readiness
        self._raise = raise_on_probe
        self.probe_calls = 0

    async def send(
        self,
        command: str,
        params: dict | None = None,
        session_id: str | None = None,
        timeout: float = 5.0,
        hint_policy=None,
    ) -> dict:
        if command != "get_editor_state":
            raise AssertionError(f"unexpected command: {command}")
        self.probe_calls += 1
        if self._raise:
            raise ConnectionError("simulated plugin disconnect")
        payload: dict = {
            "current_scene": "res://main.tscn",
            "project_name": "p",
            "is_playing": self._readiness == "playing",
            "godot_version": "4.4.1",
        }
        if self._readiness is not None:
            payload["readiness"] = self._readiness
        return payload


def _runtime_with_stub(
    cached: str, plugin_reports: str | None, raise_on_probe: bool = False
) -> tuple[DirectRuntime, Session, _EditorStateClient]:
    session = _make_session(cached)
    registry = SessionRegistry()
    registry.register(session)
    client = _EditorStateClient(plugin_reports, raise_on_probe=raise_on_probe)
    return DirectRuntime(registry=registry, client=client), session, client


async def test_project_run_reaches_idempotent_handler_while_playing():
    class PlayingClient(_EditorStateClient):
        runs = 0

        async def send(self, command, params=None, **kwargs):
            if command == "run_project":
                self.runs += 1
                return {"was_already_running": True, "scene": "res://main.tscn"}
            return await super().send(command, params, **kwargs)

    registry = SessionRegistry()
    registry.register(_make_session("playing"))
    client = PlayingClient("playing")
    runtime = DirectRuntime(registry=registry, client=client)
    result = await project_handlers.project_run(runtime)
    assert result == {"was_already_running": True, "scene": "res://main.tscn"}
    assert client.probe_calls == 1
    assert client.runs == 1
    with pytest.raises(GodotCommandError, match="EDITOR_NOT_READY"):
        await require_writable_async(runtime)


async def test_project_run_does_not_bypass_failed_playing_probe():
    runtime, _, client = _runtime_with_stub("playing", "playing", raise_on_probe=True)
    with pytest.raises(GodotCommandError, match="EDITOR_NOT_READY"):
        await project_handlers.project_run(runtime)
    assert client.probe_calls == 1


async def test_project_run_does_not_bypass_probe_without_readiness():
    runtime, _, client = _runtime_with_stub("playing", None)
    with pytest.raises(GodotCommandError, match="EDITOR_NOT_READY"):
        await project_handlers.project_run(runtime)
    assert client.probe_calls == 1


async def test_project_run_noop_exception_does_not_bypass_importing():
    runtime, _, client = _runtime_with_stub("playing", "importing")
    ticks = iter([0.0, _IMPORTING_HOLD_CAP_SECONDS + 1.0])
    with pytest.raises(GodotCommandError, match="EDITOR_NOT_READY"):
        await require_writable_async(runtime, allow_playing_noop=True, clock=lambda: next(ticks))
    assert client.probe_calls == 1


# --- editor_state self-heal — issue #262 ---


async def test_editor_state_overwrites_stale_playing_cache():
    runtime, session, _ = _runtime_with_stub(cached="playing", plugin_reports="ready")

    result = await editor_handlers.editor_state(runtime)

    assert result["readiness"] == "ready"
    assert runtime.get_session(session.session_id).readiness == "ready"
    # Followup require_writable_async now sees the refreshed cache and lets
    # the caller through. This is the critical end-to-end invariant —
    # without it, editor_state -> scene_save still fails with the stale
    # cache.
    await require_writable_async(runtime)


async def test_editor_state_syncs_playing_when_truly_playing():
    """Self-heal is bidirectional — a stale 'ready' cache must also reconcile
    so the next write correctly blocks instead of slipping through."""
    runtime, session, _ = _runtime_with_stub(cached="ready", plugin_reports="playing")

    await editor_handlers.editor_state(runtime)

    assert runtime.get_session(session.session_id).readiness == "playing"
    with pytest.raises(GodotCommandError):
        await require_writable_async(runtime)


async def test_editor_state_ignores_missing_readiness_field():
    """Older plugins that omit readiness must not blank the cache."""
    runtime, session, _ = _runtime_with_stub(cached="ready", plugin_reports=None)

    await editor_handlers.editor_state(runtime)

    assert runtime.get_session(session.session_id).readiness == "ready"


async def test_editor_state_ignores_unknown_readiness_field():
    """Pinning this case lets a future plugin add new readiness values
    without a forward-compat refactor; the server keeps the prior value
    until the Python KNOWN_READINESS set is widened to match."""
    runtime, session, _ = _runtime_with_stub(cached="ready", plugin_reports="bogus_state")

    await editor_handlers.editor_state(runtime)

    assert runtime.get_session(session.session_id).readiness == "ready"


async def test_editor_state_no_session_is_no_op():
    runtime = DirectRuntime(registry=SessionRegistry(), client=_EditorStateClient("ready"))

    result = await editor_handlers.editor_state(runtime)

    assert result["readiness"] == "ready"


def test_known_readiness_covers_all_states_handlers_emit():
    """Lock the canonical readiness set so contributors don't drift the
    plugin and server states out of sync. The plugin's get_readiness emits
    exactly these values today (see connection.gd::get_readiness)."""
    assert KNOWN_READINESS == frozenset({"ready", "importing", "playing", "no_scene"})


# --- require_writable_async fast/slow path —
# the case the envelope-level sync alone can't cover: the FIRST tool call
# after a stale state IS the write itself, so there's no prior response
# envelope to refresh the cache. ---


async def test_require_writable_async_passes_when_ready_no_probe():
    """Cache says writable -> no network, no probe. Critical for the
    common case so the gate adds zero latency."""
    runtime, _, client = _runtime_with_stub(cached="ready", plugin_reports="ready")
    await require_writable_async(runtime)
    assert client.probe_calls == 0


async def test_require_writable_async_passes_when_no_scene_no_probe():
    runtime, _, client = _runtime_with_stub(cached="no_scene", plugin_reports="ready")
    await require_writable_async(runtime)
    assert client.probe_calls == 0


async def test_require_writable_async_no_session_is_no_op():
    runtime = DirectRuntime(registry=SessionRegistry(), client=_EditorStateClient("ready"))
    await require_writable_async(runtime)


async def test_require_writable_async_probe_heals_stale_playing_cache():
    """The case the envelope sync alone can't catch — the first call after
    a stale 'playing' state is the write itself. The async gate must
    probe before rejecting and let the call through if the editor is
    actually ready."""
    runtime, session, client = _runtime_with_stub(cached="playing", plugin_reports="ready")
    await require_writable_async(runtime)
    assert client.probe_calls == 1
    assert runtime.get_session(session.session_id).readiness == "ready", (
        "probe must heal the cache before letting the call through"
    )


# --- #651 stage 2: bounded hold on live-confirmed importing.
# All hold tests fake the clock AND the sleep — the suite must never
# actually wait out the ~8s cap. ---


class _FakeHoldClock:
    """Monotonic fake advanced only by the gate's own sleep calls."""

    def __init__(self):
        self.now = 0.0
        self.sleeps: list[float] = []

    def monotonic(self) -> float:
        return self.now

    async def sleep(self, seconds: float) -> None:
        self.sleeps.append(seconds)
        self.now += seconds


class _SequencedStateClient:
    """Stub plugin whose successive ``get_editor_state`` probes walk a fixed
    readiness sequence; the last value repeats once exhausted. An exception
    instance in the sequence is raised instead, simulating a mid-hold
    disconnect / probe timeout."""

    def __init__(self, sequence: list[str | Exception]):
        self._sequence = sequence
        self.probe_calls = 0

    async def send(
        self,
        command: str,
        params: dict | None = None,
        session_id: str | None = None,
        timeout: float = 5.0,
        hint_policy=None,
    ) -> dict:
        if command != "get_editor_state":
            raise AssertionError(f"unexpected command: {command}")
        step = self._sequence[min(self.probe_calls, len(self._sequence) - 1)]
        self.probe_calls += 1
        if isinstance(step, Exception):
            raise step
        return {
            "current_scene": "res://main.tscn",
            "project_name": "p",
            "is_playing": step == "playing",
            "godot_version": "4.4.1",
            "readiness": step,
        }


def _hold_runtime(
    sequence: list[str | Exception], cached: str = "importing"
) -> tuple[DirectRuntime, Session, _SequencedStateClient, _FakeHoldClock]:
    session = _make_session(cached)
    registry = SessionRegistry()
    registry.register(session)
    client = _SequencedStateClient(sequence)
    return DirectRuntime(registry=registry, client=client), session, client, _FakeHoldClock()


def test_importing_hold_tuning_constants():
    """Pin the telemetry-derived tuning (14d retry-gap analysis, N=733:
    still-importing 59% <1s → 29% 1-3s → 18% 3-5s → 9% 5-10s → ~12-15%
    plateau). Retuning is legitimate but needs fresh telemetry — update
    the source comment in _readiness.py together with this test."""
    assert _IMPORTING_HOLD_CAP_SECONDS == 8.0
    assert _IMPORTING_HOLD_PROBE_INTERVAL_SECONDS == 0.5


async def test_require_writable_async_importing_hold_clears_early():
    """An import that finishes on an early re-probe lets the write proceed
    with no error — and the hold exits promptly, not after the full cap."""
    runtime, session, client, fake = _hold_runtime(["importing", "importing", "ready"])

    await require_writable_async(runtime, clock=fake.monotonic, sleep=fake.sleep)

    # Initial confirm + two hold re-probes; the second re-probe saw "ready".
    assert client.probe_calls == 3
    assert runtime.get_session(session.session_id).readiness == "ready"
    assert fake.sleeps == [_IMPORTING_HOLD_PROBE_INTERVAL_SECONDS] * 2
    assert fake.now < _IMPORTING_HOLD_CAP_SECONDS, "must exit as soon as importing clears"


async def test_require_writable_async_rejects_importing_after_hold_cap():
    """An import that outlives the cap raises exactly the pre-hold error:
    same sub-code, same retryable flag, same hint text."""
    runtime, session, client, fake = _hold_runtime(["importing"])
    with pytest.raises(GodotCommandError) as exc_info:
        await require_writable_async(runtime, clock=fake.monotonic, sleep=fake.sleep)
    assert exc_info.value.code == ErrorCode.EDITOR_NOT_READY
    data = exc_info.value.data
    # #651 stage 1: the sub-code names the blocking state so telemetry can
    # attribute the formerly opaque bucket. Top-level code stays frozen.
    assert data["sub_code"] == "EDITOR_IMPORTING"
    assert data["editor_state"] == "importing"
    assert data["retryable"] is True
    assert data["next_call"] == {
        "tool": "editor_state",
        "arguments": {"session_id": session.session_id},
        "reason": "Recheck live editor readiness before deciding how to recover.",
    }
    # The hint must be an explicit, action-oriented instruction so AI callers
    # don't loop the failing write. See F-EDITOR-NOT-READY-LOOP fix.
    assert "Wait" in data["hint"] or "wait" in data["hint"]
    assert "importing" in data["hint"].lower()
    # Structured hints are also embedded in the serialized form so MCP
    # clients that only see str(exc) can still distinguish retryable cases.
    assert "retryable=True" in str(exc_info.value)
    assert "editor_state=importing" in str(exc_info.value)
    assert "sub_code=EDITOR_IMPORTING" in str(exc_info.value)
    # Initial confirm + one re-probe per interval until the cap ran out —
    # and the fake clock proves the hold stopped at the cap, not beyond.
    expected_probes = int(_IMPORTING_HOLD_CAP_SECONDS / _IMPORTING_HOLD_PROBE_INTERVAL_SECONDS)
    assert client.probe_calls == 1 + expected_probes
    assert fake.now == pytest.approx(_IMPORTING_HOLD_CAP_SECONDS)


async def test_require_writable_async_hold_never_overshoots_cap(monkeypatch):
    """When the cap isn't an exact multiple of the interval, the final
    sleep is clamped so the hold ends exactly at the cap — never up to a
    full interval past it (Copilot on #789)."""
    from godot_ai.handlers import _readiness as readiness_gate

    monkeypatch.setattr(readiness_gate, "_IMPORTING_HOLD_CAP_SECONDS", 0.8)
    monkeypatch.setattr(readiness_gate, "_IMPORTING_HOLD_PROBE_INTERVAL_SECONDS", 0.5)
    runtime, session, client, fake = _hold_runtime(["importing"])
    with pytest.raises(GodotCommandError) as exc_info:
        await require_writable_async(runtime, clock=fake.monotonic, sleep=fake.sleep)
    assert exc_info.value.data["sub_code"] == "EDITOR_IMPORTING"
    assert fake.sleeps == [0.5, pytest.approx(0.3)]
    assert fake.now == pytest.approx(0.8), "hold must stop at the cap, not one interval past it"


async def test_require_writable_async_hold_fails_fast_when_importing_turns_playing():
    """A state change mid-hold exits the loop immediately, and a
    non-importing blocking state raises without any further waiting —
    the hold never converts a playing rejection into a delay."""
    runtime, session, client, fake = _hold_runtime(["importing", "playing"])
    with pytest.raises(GodotCommandError) as exc_info:
        await require_writable_async(runtime, clock=fake.monotonic, sleep=fake.sleep)
    assert exc_info.value.data["sub_code"] == "EDITOR_PLAYING"
    assert client.probe_calls == 2
    assert fake.sleeps == [_IMPORTING_HOLD_PROBE_INTERVAL_SECONDS]


async def test_require_writable_async_no_hold_when_initial_probe_fails():
    """A failed initial probe (plugin unreachable) skips the hold — waiting
    can't fix a dead link, so the cached importing state rejects at once."""
    runtime, session, client, fake = _hold_runtime([ConnectionError("plugin gone")])
    with pytest.raises(GodotCommandError) as exc_info:
        await require_writable_async(runtime, clock=fake.monotonic, sleep=fake.sleep)
    assert exc_info.value.data["sub_code"] == "EDITOR_IMPORTING"
    assert client.probe_calls == 1
    assert fake.sleeps == []


async def test_require_writable_async_hold_stops_on_mid_hold_probe_failure():
    """A probe failure inside the hold stops the loop and enforces against
    the cached value — same disconnect rationale as the initial probe."""
    runtime, session, client, fake = _hold_runtime(
        ["importing", ConnectionError("plugin gone mid-hold")]
    )
    with pytest.raises(GodotCommandError) as exc_info:
        await require_writable_async(runtime, clock=fake.monotonic, sleep=fake.sleep)
    assert exc_info.value.data["sub_code"] == "EDITOR_IMPORTING"
    assert client.probe_calls == 2
    assert fake.sleeps == [_IMPORTING_HOLD_PROBE_INTERVAL_SECONDS]


async def test_require_writable_async_rejects_playing_after_probe_confirms():
    runtime, session, client = _runtime_with_stub(cached="playing", plugin_reports="playing")
    ## Fake clock/sleep so this test also PROVES playing gets no #651
    ## stage-2 hold: rejection must be immediate, zero sleeps.
    fake = _FakeHoldClock()
    with pytest.raises(GodotCommandError) as exc_info:
        await require_writable_async(runtime, clock=fake.monotonic, sleep=fake.sleep)
    assert fake.sleeps == [], "playing must fail fast — the bounded hold is importing-only"
    assert exc_info.value.code == ErrorCode.EDITOR_NOT_READY
    assert "play mode" in exc_info.value.message
    # The message names the recovery tool (the rolled-up form) so MCP
    # clients don't have to infer "how do I unstick this" from the state
    # string alone.
    assert 'project_manage(op="stop")' in exc_info.value.message
    data = exc_info.value.data
    assert data["sub_code"] == "EDITOR_PLAYING"
    assert data["editor_state"] == "playing"
    assert data["retryable"] is False
    assert data["next_call"]["tool"] == "editor_state"
    assert data["next_call"]["arguments"] == {"session_id": session.session_id}
    # Hint must name the exact recovery call — this is the F-EDITOR-NOT-READY-
    # LOOP fix: cure the 89%-of-EDITOR_NOT_READYs-from-2-users retry pattern
    # by telling the LLM exactly which tool stops the stall.
    assert 'project_manage(op="stop")' in data["hint"]
    assert "retryable=False" in str(exc_info.value)
    assert "editor_state=playing" in str(exc_info.value)
    assert client.probe_calls == 1


async def test_require_writable_async_probe_failure_falls_back_to_cached_value():
    """If the probe itself fails (timeout, disconnect, plugin error), we
    can't trust the network — raise the gating error against the cached
    value rather than escalating to a connection error. The actual write
    would have failed too, so this keeps the failure mode coherent."""
    runtime, session, client = _runtime_with_stub(
        cached="playing", plugin_reports="ready", raise_on_probe=True
    )
    with pytest.raises(GodotCommandError) as exc_info:
        await require_writable_async(runtime)
    assert exc_info.value.code == ErrorCode.EDITOR_NOT_READY
    data = exc_info.value.data
    assert data["sub_code"] == "EDITOR_PLAYING"
    assert data["editor_state"] == "playing"
    assert data["retryable"] is False
    assert 'project_manage(op="stop")' in data["hint"]
    assert client.probe_calls == 1


async def test_require_writable_async_probe_handles_unknown_state_gracefully():
    """Forward-compat: if the probe returns a state the server doesn't
    know yet, the table transition is a no-op and we enforce
    against the prior cached value. A future plugin's new state name
    can't accidentally let a write slip through or get blocked."""
    runtime, session, client = _runtime_with_stub(
        cached="playing", plugin_reports="bogus_future_state"
    )
    with pytest.raises(GodotCommandError):
        await require_writable_async(runtime)
    assert client.probe_calls == 1
    assert runtime.get_session(session.session_id).readiness == "playing"


def test_known_readiness_matches_plugin_get_readiness_source():
    """Cross-language parity: KNOWN_READINESS must mirror the actual
    return literals of connection.gd::get_readiness — not another Python
    constant. The previous docstring cited get_readiness as the source of
    truth but never read it (audit backlog: Python-vs-Python tautology)."""
    from pathlib import Path

    from tests.unit._gdscript_text import get_func_block

    connection_gd = (
        Path(__file__).resolve().parents[2] / "plugin" / "addons" / "godot_ai" / "connection.gd"
    )
    source = connection_gd.read_text(encoding="utf-8")
    block = get_func_block(source, "static func get_readiness() -> String:")
    emitted = set(re.findall(r'return "(\w+)"', block))
    assert emitted, "no return literals parsed from get_readiness — check the block extraction"
    assert emitted == set(KNOWN_READINESS), (
        f"connection.gd::get_readiness and Python KNOWN_READINESS drifted: "
        f"gd-only={sorted(emitted - set(KNOWN_READINESS))}, "
        f"py-only={sorted(set(KNOWN_READINESS) - emitted)}"
    )


async def test_require_writable_async_pins_session_across_slow_path():
    """#911: an unpinned write must not retarget if session_activate
    flips the global active session while the live readiness probe is
    in flight.
    """
    session_a = Session(
        session_id="sess-a",
        godot_version="4.4.1",
        project_path="/tmp/a",
        plugin_version="0.0.1",
        readiness="importing",
    )
    session_b = Session(
        session_id="sess-b",
        godot_version="4.4.1",
        project_path="/tmp/b",
        plugin_version="0.0.1",
        readiness="playing",
    )
    registry = SessionRegistry()
    registry.register(session_a)
    registry.register(session_b)
    registry.set_active("sess-a")

    class _FlipOnProbe:
        def __init__(self) -> None:
            self.calls: list[str | None] = []

        async def send(
            self,
            command: str,
            params: dict | None = None,
            session_id: str | None = None,
            timeout: float = 5.0,
            hint_policy=None,
        ) -> dict:
            self.calls.append(session_id)
            registry.set_active("sess-b")
            return {
                "current_scene": "res://main.tscn",
                "project_name": "p",
                "is_playing": False,
                "godot_version": "4.4.1",
                "readiness": "ready",
            }

    client = _FlipOnProbe()
    runtime = DirectRuntime(registry=registry, client=client)
    await require_writable_async(runtime)
    assert client.calls == ["sess-a"]
    assert runtime.active_session_id == "sess-a"
    assert registry.active_session_id == "sess-b"
    assert registry.get("sess-a").readiness == "ready"


@pytest.mark.parametrize(
    "game_status",
    [{"started_by": "editor", "elapsed_s": 12.5, "last_input_age_s": 4.0}, None, "invalid"],
)
async def test_playing_refusal_carries_only_fresh_game_status(game_status):
    class MetadataClient(_EditorStateClient):
        async def send(self, *args, **kwargs):
            result = await super().send(*args, **kwargs)
            result["game_status"] = game_status
            return result

    registry = SessionRegistry()
    registry.register(_make_session("playing"))
    client = MetadataClient("playing")
    runtime = DirectRuntime(registry=registry, client=client)
    with pytest.raises(GodotCommandError) as exc_info:
        await require_writable_async(runtime)
    assert exc_info.value.data["sub_code"] == "EDITOR_PLAYING"
    if isinstance(game_status, dict):
        assert exc_info.value.data["game_status"] == game_status
    else:
        assert "game_status" not in exc_info.value.data
    client._raise = True
    with pytest.raises(GodotCommandError) as disconnected:
        await require_writable_async(runtime)
    assert "game_status" not in disconnected.value.data
    assert "next_call" not in disconnected.value.data


@pytest.mark.parametrize("readiness", ["importing", "playing"])
def test_next_call_requires_known_session_and_live_confirmation(readiness):
    from godot_ai.handlers._readiness import _enforce_blocking_state

    unidentified = Session(
        session_id="",
        godot_version="4.7.2",
        project_path="/tmp/test",
        plugin_version="4.6.1",
        readiness=readiness,
    )
    with pytest.raises(GodotCommandError) as missing:
        _enforce_blocking_state(unidentified, live_confirmed=True)
    assert missing.value.code == ErrorCode.EDITOR_NOT_READY
    assert "next_call" not in missing.value.data

    with pytest.raises(GodotCommandError) as unconfirmed:
        _enforce_blocking_state(_make_session(readiness), live_confirmed=False)
    assert "next_call" not in unconfirmed.value.data
