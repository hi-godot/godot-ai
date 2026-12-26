"""Opt-in GDScript write handling; ordinary writes retain the default timeout."""

from __future__ import annotations

from typing import Any

from godot_ai.godot_client.client import GodotCommandError
from godot_ai.protocol.errors import ErrorCode
from godot_ai.runtime.direct import DirectRuntime

# Mitigate expected native compilation delays; this is a transport budget,
# not a hard compile deadline or a guarantee of response delivery.
DEPENDENTS_TIMEOUT_SEC = 30.0


async def send_dependent_write(
    runtime: DirectRuntime, command: str, params: dict[str, Any],
) -> dict:
    if not params.get("check_dependents") or not params["path"].endswith(".gd"):
        return await runtime.send_command(command, params)
    try:
        return await runtime.send_command(command, params, timeout=DEPENDENTS_TIMEOUT_SEC)
    except TimeoutError as exc:
        raise GodotCommandError(
            code=ErrorCode.TRANSPORT_OUTCOME_UNKNOWN,
            message="The opted-in GDScript write timed out without an editor receipt; "
                    "its outcome is unknown.",
            data={
                "retryable": False,
                "hint": "The file may already be written. Inspect editor/file state before "
                        "deciding whether to retry. The original before-state comparison "
                        "may be unavailable; repeating the write cannot recover it.",
            },
        ) from exc
