"""Opted-in writes get a finite transport allowance and a no-retry unknown outcome."""

from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from godot_ai.godot_client.client import GodotCommandError
from godot_ai.handlers import filesystem, script
from godot_ai.handlers._dependent_write import DEPENDENTS_TIMEOUT_SEC
from godot_ai.protocol.errors import ErrorCode


@pytest.mark.parametrize(("module", "handler", "command", "kwargs"), [
    (script, script.script_create, "create_script", {"content": "extends Node"}),
    (script, script.script_patch, "patch_script", {"old_text": "a", "new_text": "b"}),
    (filesystem, filesystem.filesystem_write_text, "write_file", {"content": "extends Node"}),
])
async def test_opt_in_transport_only_and_unknown_outcome(
    module, handler, command, kwargs, monkeypatch,
):
    monkeypatch.setattr(module, "require_writable_async", AsyncMock())
    runtime = SimpleNamespace(send_command=AsyncMock(return_value={"ok": True}))
    path = "res://test.gd"
    await handler(runtime, path=path, **kwargs)
    args, call_kwargs = runtime.send_command.call_args
    assert args[0] == command and "check_dependents" not in args[1] and call_kwargs == {}
    runtime.send_command.reset_mock()
    await handler(runtime, path=path, check_dependents=True, **kwargs)
    args, call_kwargs = runtime.send_command.call_args
    assert args[0] == command and args[1]["check_dependents"] is True
    assert call_kwargs == {"timeout": DEPENDENTS_TIMEOUT_SEC}
    runtime.send_command.reset_mock()
    # The flag on a non-GDScript file does not alter its transport behavior.
    await handler(runtime, path="res://test.cs", check_dependents=True, **kwargs)
    args, call_kwargs = runtime.send_command.call_args
    assert args[1]["check_dependents"] is True and call_kwargs == {}
    runtime.send_command.reset_mock()
    runtime.send_command.side_effect = TimeoutError("ordinary missing response")
    with pytest.raises(TimeoutError):
        await handler(runtime, path=path, **kwargs)
    assert runtime.send_command.await_count == 1
    runtime.send_command.reset_mock()
    runtime.send_command.side_effect = TimeoutError("synthetic missing response")
    with pytest.raises(GodotCommandError) as caught:
        await handler(runtime, path=path, check_dependents=True, **kwargs)
    assert runtime.send_command.await_count == 1
    assert caught.value.code == ErrorCode.TRANSPORT_OUTCOME_UNKNOWN
    assert caught.value.data["retryable"] is False
    assert "may already be written" in caught.value.data["hint"]
    assert "cannot recover" in caught.value.data["hint"]
