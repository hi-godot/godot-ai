"""Contract test: every code GDScript emits must exist in Python's ErrorCode.

Plugin handlers send `{"error": {"code": "<NAME>", ...}}` over the wire;
`godot_ai.godot_client.client.GodotCommandError` forwards `error.code` verbatim. If a
GDScript handler ever emits a code Python's `ErrorCode` enum doesn't know, the
forwarded string still works at runtime but agents and tests that match on
`ErrorCode.X` silently miss it. Tracked as #297 audit finding #12.

The contract is one-way: GDScript ⊆ Python. Python carries server-only codes
(e.g. PLUGIN_DISCONNECTED, emitted by the transport on connection loss) the
plugin never emits; that asymmetry is intentional.
"""

from __future__ import annotations

import functools
import re
from pathlib import Path

from godot_ai.protocol.errors import ErrorCode

ERROR_CODES_GD = (
    Path(__file__).resolve().parents[2]
    / "plugin"
    / "addons"
    / "godot_ai"
    / "utils"
    / "error_codes.gd"
)

_CONST_RE = re.compile(r'^\s*const\s+([A-Z_]+)\s*:=\s*"([A-Z_]+)"\s*$', re.MULTILINE)


@functools.cache
def _parse_gdscript_codes() -> dict[str, str]:
    text = ERROR_CODES_GD.read_text(encoding="utf-8")
    ## `SUB_`-prefixed constants are the #651 EDITOR_NOT_READY sub-code
    ## vocabulary — they travel in `error.data.sub_code`, never as the
    ## top-level `error.code`, so they're deliberately absent from
    ## ErrorCode. Their own GDScript↔Python sync (against
    ## EditorNotReadySubCode) is enforced by
    ## test_editor_not_ready_hint_contract.py. `DISCOVERY_SUB_` constants are
    ## the #1120 FILESYSTEM_DISCOVERY_FAILED sub-codes, synced against
    ## FilesystemDiscoverySubCode by test_filesystem_discovery_sub_codes.py.
    ## `MUTATION_SUB_` constants are the #1120 filesystem_manage INVALID_PARAMS
    ## refusal sub-codes, synced against FilesystemMutationSubCode by
    ## test_filesystem_mutation_sub_codes.py. `GAME_NOT_READY_SUB_` constants
    ## are the EVAL_GAME_NOT_READY sub-codes, synced against
    ## GameNotReadySubCode by test_game_not_ready_sub_codes.py. The same
    ## test checks GAME_FAILURE_SUB_ against GameFailureSubCode.
    ## `PATCH_SUB_` and `TEST_SUB_` are INVALID_PARAMS sub-codes, synced by
    ## test_invalid_params_sub_codes.py.
    return {
        name: value
        for name, value in _CONST_RE.findall(text)
        if not name.startswith(
            (
                "SUB_",
                "DISCOVERY_SUB_",
                "MUTATION_SUB_",
                "GAME_NOT_READY_SUB_",
                "GAME_FAILURE_SUB_",
                "PATCH_SUB_",
                "TEST_SUB_",
            )
        )
    }


def test_gdscript_codes_parsed_non_empty() -> None:
    # Guard the test itself: a parser regression that returns {} would let
    # every other assertion below pass vacuously.
    codes = _parse_gdscript_codes()
    assert codes, f"No constants parsed from {ERROR_CODES_GD}; check the regex"


def test_every_gdscript_code_exists_in_python_errorcode() -> None:
    gdscript_codes = _parse_gdscript_codes()
    python_codes = {member.name: member.value for member in ErrorCode}
    missing = sorted(gdscript_codes.keys() - python_codes.keys())
    assert not missing, (
        f"GDScript emits error codes that Python's ErrorCode doesn't define: "
        f"{missing}. Add them to src/godot_ai/protocol/errors.py."
    )


def test_gdscript_and_python_string_values_match() -> None:
    gdscript_codes = _parse_gdscript_codes()
    python_codes = {member.name: member.value for member in ErrorCode}
    mismatched = {
        name: (gdscript_codes[name], python_codes[name])
        for name in gdscript_codes.keys() & python_codes.keys()
        if gdscript_codes[name] != python_codes[name]
    }
    assert not mismatched, (
        f"String-value drift between GDScript and Python error codes: "
        f"{mismatched} (format: name -> (gdscript, python))"
    )


def test_attach_bridge_codes_are_registered_in_both_languages() -> None:
    """The generic one-way contract would not catch a missing GDScript mirror."""

    required = {
        "TRANSPORT_OUTCOME_UNKNOWN",
        "NEW_CLIENT_SESSION_REQUIRED",
        "ATTACH_LOCK_TIMEOUT",
        "ATTACH_LOCK_ERROR",
        "ATTACH_RUNTIME_DIR_ERROR",
        "PORT_OCCUPIED",
        "BACKEND_START_FAILED",
        "BACKEND_START_TIMEOUT",
    }
    gdscript_codes = _parse_gdscript_codes()
    python_codes = {member.name: member.value for member in ErrorCode}
    assert required <= gdscript_codes.keys()
    assert required <= python_codes.keys()
    for code in required:
        assert gdscript_codes[code] == python_codes[code] == code
