"""Every EVAL_GAME_NOT_READY reply names the game state that caused it.

EVAL_GAME_NOT_READY is raised from many places in the debugger plugin: a game
parked at a debugger break, a run that ended or was replaced, a helper that
never registered, a liveness probe that went unanswered. Telemetry saw them
all as one code. Each reply now carries ``error.data.sub_code`` from a fixed
vocabulary. These source checks keep that true: a new reply that sets the
top-level code without a sub-code, or a sub-code added on one side only,
fails here. Behavior is covered by tests/godot/tests in a real editor.
"""

from __future__ import annotations

import re
from pathlib import Path

from godot_ai.protocol.errors import GameFailureSubCode, GameNotReadySubCode

PLUGIN = Path(__file__).resolve().parents[2] / "plugin" / "addons" / "godot_ai"
ERROR_CODES_GD = PLUGIN / "utils" / "error_codes.gd"
DEBUGGER_GD = PLUGIN / "debugger" / "mcp_debugger_plugin.gd"

_CONST_RE = re.compile(r'^\s*const\s+(GAME_NOT_READY_SUB_\w+)\s*:=\s*"(\w+)"\s*$', re.MULTILINE)


def _gd_constants() -> dict[str, str]:
    return dict(_CONST_RE.findall(ERROR_CODES_GD.read_text(encoding="utf-8")))


def test_gdscript_constants_match_python_enum() -> None:
    gd = set(_gd_constants().values())
    py = {member.value for member in GameNotReadySubCode}
    assert gd, f"No GAME_NOT_READY_SUB_* constants parsed from {ERROR_CODES_GD}"
    assert gd == py, (
        "GAME_NOT_READY_SUB_* constants and GameNotReadySubCode drifted: "
        f"gd-only={sorted(gd - py)}, py-only={sorted(py - gd)}"
    )


def test_constant_names_follow_their_values() -> None:
    for name, value in _gd_constants().items():
        assert name == "GAME_NOT_READY_SUB_" + value.removeprefix("GAME_NOT_READY_"), (name, value)


def test_sub_codes_fit_the_telemetry_field() -> None:
    assert all(len(member.value) <= 64 for member in GameNotReadySubCode)


def test_top_level_code_is_only_set_through_sub_code_paths() -> None:
    """The plugin names EVAL_GAME_NOT_READY only where `_explain_not_live`
    maps the game status to a sub-code; every other reply goes through
    `_send_game_not_ready`, which requires one."""
    text = DEBUGGER_GD.read_text(encoding="utf-8")
    code = "ErrorCodes.EVAL_GAME_NOT_READY"
    lines = [line.strip() for line in text.splitlines() if code in line]
    assert lines, "expected the debugger plugin to reply EVAL_GAME_NOT_READY"
    for line in lines:
        assert line.startswith("_explain_not_live("), line
    assert "ErrorCodes.make(EVAL_GAME_NOT_READY" not in text


def test_game_failures_have_matching_fixed_codes() -> None:
    text = ERROR_CODES_GD.read_text(encoding="utf-8")
    constants = dict(re.findall(r'const (GAME_FAILURE_SUB_\w+) := "(\w+)"', text))
    assert set(constants.values()) == {m.value for m in GameFailureSubCode}
    source = DEBUGGER_GD.read_text(encoding="utf-8")
    assert set(re.findall(r"ErrorCodes\.(GAME_FAILURE_SUB_\w+)", source)) == set(constants)
    # The only bare sends left here are faults in the editor itself.
    for line in re.findall(r"_send_error\([^\n]+ErrorCodes.INTERNAL_ERROR,\s*([^\n]+)", source):
        assert line.startswith(('"Editor main loop', '"Invalid game debug control phase')), line


def test_every_sub_code_is_emitted_and_every_emission_is_known() -> None:
    text = DEBUGGER_GD.read_text(encoding="utf-8")
    used = set(re.findall(r"ErrorCodes\.(GAME_NOT_READY_SUB_\w+)", text))
    known = set(_gd_constants())
    assert used <= known, f"unknown sub-code constants: {sorted(used - known)}"
    assert used == known, f"sub-codes never emitted: {sorted(known - used)}"


def test_status_map_covers_every_not_live_state() -> None:
    """`_explain_not_live` handles these states by name; each needs a sub-code
    or the reply falls back to a bare EVAL_GAME_NOT_READY."""
    text = DEBUGGER_GD.read_text(encoding="utf-8")
    block = text.split("const NOT_LIVE_SUB_CODES := {", 1)[1].split("}", 1)[0]
    mapped = set(re.findall(r'"(\w+)":', block))
    assert mapped == {"not_live", "break", "no_helper", "launching", "stopped"}
