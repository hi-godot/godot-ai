"""INVALID_PARAMS replies name their cause, and telemetry records only that name."""

from __future__ import annotations

import re
from pathlib import Path

import pytest

from godot_ai.godot_client.client import GodotCommandError
from godot_ai.handlers.game import (
    MAX_SEQUENCE_FRAMES,
    MAX_SEQUENCE_STEPS,
    _validate_input_sequence,
)
from godot_ai.protocol.errors import (
    InputSequenceSubCode,
    InvalidParamsSubCode,
    ScriptPatchSubCode,
    TestRunSubCode,
)
from godot_ai.telemetry import _safe_error_sub_code
from godot_ai.tools._meta_tool import dispatch_manage_op

ERROR_CODES_GD = Path(__file__).resolve().parents[2] / "plugin/addons/godot_ai/utils/error_codes.gd"


@pytest.mark.parametrize(
    ("prefix", "enum"), [("PATCH_SUB_", ScriptPatchSubCode), ("TEST_SUB_", TestRunSubCode)]
)
def test_gdscript_constants_match_python_enum(prefix: str, enum) -> None:
    text = ERROR_CODES_GD.read_text(encoding="utf-8")
    gd = set(re.findall(rf'^const {prefix}\w+ := "(\w+)"$', text, re.MULTILINE))
    assert gd == {member.value for member in enum}


async def _op(runtime, count: int, tags: list[str] | None = None, label: str = "") -> dict:
    return {}


def _failing_op(runtime) -> dict:
    raise TypeError("raised inside the op")


@pytest.mark.parametrize(
    ("op", "params", "expected"),
    [
        ("nope", {}, "PARAMS_UNKNOWN_OP"),
        ("run", [], "PARAMS_NOT_OBJECT"),
        ("run", {"count": 1, "tags": "[1,"}, "PARAMS_BAD_JSON"),
        ("run", {"count": 1, "tags": '{"a": 1}'}, "PARAMS_WRONG_TYPE"),
        ("run", {"count": "x"}, "PARAMS_WRONG_TYPE"),
        ("run", {"count": 1, "extra": 2}, "PARAMS_UNEXPECTED"),
        ("run", {}, "PARAMS_MISSING"),
        ("fail", {}, "PARAMS_REJECTED"),
    ],
)
async def test_refused_params_name_the_reason(op: str, params, expected: str) -> None:
    with pytest.raises(GodotCommandError) as caught:
        await dispatch_manage_op(
            ops={"run": _op, "fail": _failing_op},
            tool_name="demo_manage",
            runtime=None,
            op=op,
            params=params,
        )
    assert caught.value.data["sub_code"] == expected
    ## The server's own check can refuse any tool, so any tool may report it.
    assert _safe_error_sub_code(caught.value, "demo_manage") == expected
    assert _safe_error_sub_code(caught.value) is None


@pytest.mark.parametrize(
    ("steps", "settle", "expected"),
    [
        ([], 0, "SEQUENCE_EMPTY"),
        ([{"action": "a"}] * (MAX_SEQUENCE_STEPS + 1), 0, "SEQUENCE_LIMIT"),
        ([{"action": "a", "at_frame": MAX_SEQUENCE_FRAMES}], 1, "SEQUENCE_LIMIT"),
        ([{"key": "W"}], 0, "SEQUENCE_ACTION_MISSING"),
        ([{"action": "a", "at_frame": 2}, {"action": "a", "at_frame": 1}], 0, "SEQUENCE_ORDER"),
        ([{"action": "a", "pressed": "no"}], 0, "SEQUENCE_VALUE"),
        ([{"action": "a"}], -1, "SEQUENCE_VALUE"),
    ],
)
def test_refused_sequence_names_the_rule(steps, settle: int, expected: str) -> None:
    with pytest.raises(GodotCommandError) as caught:
        _validate_input_sequence(steps, settle)
    assert caught.value.data == {"sub_code": expected}
    assert _safe_error_sub_code(caught.value, "game_manage") == expected


def test_op_sub_codes_are_recorded_for_their_own_tool_only() -> None:
    owners = {
        "game_manage": InputSequenceSubCode,
        "material_manage": ScriptPatchSubCode,
        "script_patch": ScriptPatchSubCode,
        "test_run": TestRunSubCode,
    }
    for owner, enum in owners.items():
        for member in enum:
            exc = GodotCommandError(
                code="INVALID_PARAMS", message="x", data={"sub_code": member.value}
            )
            for tool in owners:
                expected = member.value if member in owners[tool] else None
                assert _safe_error_sub_code(exc, tool) == expected
    free_text = GodotCommandError(
        code="INVALID_PARAMS", message="x", data={"sub_code": "res://secret.gd"}
    )
    assert _safe_error_sub_code(free_text, "script_patch") is None
    assert InvalidParamsSubCode.PARAMS_NON_FINITE.value == "PARAMS_NON_FINITE"
