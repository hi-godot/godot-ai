"""Contract test: the plugin-event allowlist twins must stay identical.

`plugin/addons/godot_ai/telemetry.gd::_ALLOWED_EVENTS` (plugin side) and
`godot_ai.transport.websocket._PLUGIN_EVENT_NAMES` (server side) both carry
"update both together" comments, but until this test nothing enforced it.
Both sides drop unknown names silently (telemetry.gd drops before sending,
websocket.py drops at ingest with a debug log), so one-sided drift loses the
new event's telemetry without failing anything: the exact event a change
shipped to measure never arrives, and CI stays green.

Modeled on test_error_code_parity.py. Unlike the error-code contract this
one is two-way set equality: an event name on either side without its twin
is dead weight at best and silent data loss at worst.
"""

from __future__ import annotations

import re
from pathlib import Path

from godot_ai.transport.websocket import (
    _PLUGIN_EVENT_NAMES,
    _SERVER_START_BLOCKED_REASONS,
    _SERVER_START_BLOCKED_RESOLVED,
    _SERVER_START_BLOCKED_STATES,
    TELEMETRY_OPT_OUT_EVENT,
)

TELEMETRY_GD = (
    Path(__file__).resolve().parents[2]
    / "plugin"
    / "addons"
    / "godot_ai"
    / "telemetry.gd"
)

_ALLOWLIST_BLOCK_RE = re.compile(
    r"const\s+_ALLOWED_EVENTS\s*:=\s*\[(?P<body>.*?)\]", re.DOTALL
)
_NAME_RE = re.compile(r'"([a-z0-9_]+)"')
_OPT_OUT_CONST_RE = re.compile(r'const\s+OPT_OUT_EVENT\s*:=\s*"([a-z0-9_]+)"')


def _parse_gdscript_allowlist() -> frozenset[str]:
    text = TELEMETRY_GD.read_text(encoding="utf-8")
    match = _ALLOWLIST_BLOCK_RE.search(text)
    assert match is not None, (
        "Could not find `const _ALLOWED_EVENTS := [...]` in telemetry.gd — "
        "if the declaration moved or was renamed, update this test's regex "
        "so the allowlist contract stays enforced."
    )
    names = frozenset(_NAME_RE.findall(match.group("body")))
    # Vacuity guard: an empty parse would make the equality below
    # trivially comparable against a bug, not against the real list.
    assert names, "Parsed an empty _ALLOWED_EVENTS block — regex drift?"
    return names


def test_plugin_event_allowlists_match() -> None:
    gd_names = _parse_gdscript_allowlist()
    assert gd_names == _PLUGIN_EVENT_NAMES, (
        "telemetry.gd _ALLOWED_EVENTS and websocket.py _PLUGIN_EVENT_NAMES "
        "have drifted. Only GDScript: %s. Only Python: %s. Update both "
        "together (see the comments on each declaration)."
        % (
            sorted(gd_names - _PLUGIN_EVENT_NAMES),
            sorted(_PLUGIN_EVENT_NAMES - gd_names),
        )
    )


def test_dev_transport_env_twin_matches_asgi() -> None:
    """Reload and reaper paths consume the shared protocol env-var name."""
    from godot_ai import asgi, orphan_reaper

    assert orphan_reaper.DEV_TRANSPORT_ENV == asgi.DEV_TRANSPORT_ENV


def test_runtime_opt_out_event_name_twins_match() -> None:
    """#913: the opt-out event name is a twin like the allowlist above.

    Both sides drop unknown event names silently, so a rename on one side
    alone would stop delivering opt-outs to adopted servers with nothing
    failing — the exact silent-privacy-regression shape this contract test
    exists to prevent.
    """
    text = TELEMETRY_GD.read_text(encoding="utf-8")
    match = _OPT_OUT_CONST_RE.search(text)
    assert match is not None, (
        "Could not find `const OPT_OUT_EVENT := \"...\"` in telemetry.gd — "
        "if the declaration moved or was renamed, update this regex so the "
        "opt-out contract stays enforced."
    )
    assert match.group(1) == TELEMETRY_OPT_OUT_EVENT, (
        "telemetry.gd OPT_OUT_EVENT (%s) and websocket.py "
        "TELEMETRY_OPT_OUT_EVENT (%s) have drifted. Update both together."
        % (match.group(1), TELEMETRY_OPT_OUT_EVENT)
    )


def test_opt_out_event_is_not_in_the_recorded_event_allowlist() -> None:
    """The opt-out tells the server to stop recording; it is not itself a
    record. Leaking it into either allowlist would both break the two-way
    set equality above and turn a privacy signal into a telemetry event."""
    assert TELEMETRY_OPT_OUT_EVENT not in _PLUGIN_EVENT_NAMES
    assert TELEMETRY_OPT_OUT_EVENT not in _parse_gdscript_allowlist()


_BLOCKED_STATES_BLOCK_RE = re.compile(
    r"const\s+SERVER_START_BLOCKED_STATES\s*:=\s*\[(?P<body>.*?)\]", re.DOTALL
)
SERVER_STATE_GD = TELEMETRY_GD.parent / "utils" / "mcp_server_state.gd"


def _parse_blocked_states() -> frozenset[str]:
    match = _BLOCKED_STATES_BLOCK_RE.search(TELEMETRY_GD.read_text(encoding="utf-8"))
    assert match is not None, "Could not find SERVER_START_BLOCKED_STATES in telemetry.gd"
    names = frozenset(_NAME_RE.findall(match.group("body")))
    assert names, "Parsed an empty SERVER_START_BLOCKED_STATES block — regex drift?"
    return names


def test_server_start_blocked_states_match() -> None:
    """Both sides replace an unknown state with "other", so one-sided drift
    would silently fold a real state into that bucket."""
    assert _parse_blocked_states() == _SERVER_START_BLOCKED_STATES


def test_server_start_blocked_states_are_real_server_states() -> None:
    """Every reported state is a name `McpServerState.name_of` can return."""
    state_names = set(re.findall(r':\s*"([a-z_]+)",', SERVER_STATE_GD.read_text(encoding="utf-8")))
    assert state_names, "Parsed no state names from mcp_server_state.gd"
    assert _SERVER_START_BLOCKED_STATES <= state_names


LIFECYCLE_GD = TELEMETRY_GD.parent / "utils" / "server_lifecycle.gd"


def _parse_gd_list(name: str) -> frozenset[str]:
    match = re.search(
        rf"const\s+{name}\s*:=\s*\[(?P<body>.*?)\]",
        TELEMETRY_GD.read_text(encoding="utf-8"),
        re.DOTALL,
    )
    assert match is not None, f"Could not find {name} in telemetry.gd"
    names = frozenset(_NAME_RE.findall(match.group("body")))
    assert names, f"Parsed an empty {name} block — regex drift?"
    return names


def test_server_start_blocked_reasons_match() -> None:
    """Both sides fold an unknown reason into "other" (#1435)."""
    assert _parse_gd_list("SERVER_START_BLOCKED_REASONS") == _SERVER_START_BLOCKED_REASONS


def test_server_start_blocked_resolved_buckets_match() -> None:
    assert _parse_gd_list("SERVER_START_BLOCKED_RESOLVED") == _SERVER_START_BLOCKED_RESOLVED


def test_every_lifecycle_block_reason_is_reportable() -> None:
    """A reason the lifecycle can block with but telemetry does not list would
    be reported as "other", hiding exactly the cause the field exists to show.
    The lifecycle spells its reasons three ways: a `_block("x", ...)` call, a
    `"reason": "x"` entry in an effect result, and the fallback of a
    `get("reason", "x")` read."""
    source = LIFECYCLE_GD.read_text(encoding="utf-8")
    reasons = set(re.findall(r'_block(?:_without_effect|_and_reprobe)?\(\s*"([a-z_]+)"', source))
    reasons |= set(re.findall(r'"reason":\s*"([a-z_]+)"', source))
    reasons |= set(re.findall(r'get\("reason",\s*"([a-z_]+)"\)', source))
    reasons |= set(
        _NAME_RE.findall(
            re.search(r"TRANSIENT_PROBE_REASONS[^=]*=\s*\[(.*?)\]", source, re.DOTALL).group(1)
        )
    )
    ## The plugin blocks the lifecycle directly for one more cause.
    plugin_reasons = set(
        re.findall(
            r'_block_without_effect\(\s*"([a-z_]+)"',
            (TELEMETRY_GD.parent / "plugin.gd").read_text(encoding="utf-8"),
        )
    )
    assert plugin_reasons, "Parsed no block reasons from plugin.gd — regex drift?"
    reasons |= plugin_reasons
    assert len(reasons) > 20, "Parsed too few lifecycle reasons — regex drift?"
    ## Effect-plumbing reasons that never become a block's reason.
    reasons -= {"unknown", "unknown_effect"}
    assert reasons <= _SERVER_START_BLOCKED_REASONS, sorted(reasons - _SERVER_START_BLOCKED_REASONS)
