"""Shared handlers for script tools."""

from __future__ import annotations

from godot_ai.handlers._dependent_write import send_dependent_write
from godot_ai.handlers._readiness import require_writable_async
from godot_ai.runtime.direct import DirectRuntime


async def script_create(
    runtime: DirectRuntime, path: str, content: str = "", check_dependents: bool = False,
) -> dict:
    await require_writable_async(runtime)
    return await send_dependent_write(
        runtime, "create_script",
        {
            "path": path, "content": content,
            **({"check_dependents": True} if check_dependents else {}),
        },
    )


async def script_patch(
    runtime: DirectRuntime,
    path: str,
    old_text: str,
    new_text: str,
    replace_all: bool = False,
    check_dependents: bool = False,
) -> dict:
    await require_writable_async(runtime)
    return await send_dependent_write(
        runtime, "patch_script",
        {
            "path": path,
            "old_text": old_text,
            "new_text": new_text,
            "replace_all": replace_all,
            **({"check_dependents": True} if check_dependents else {}),
        },
    )


async def script_read(runtime: DirectRuntime, path: str) -> dict:
    return await runtime.send_command("read_script", {"path": path})


async def script_attach(runtime: DirectRuntime, path: str, script_path: str) -> dict:
    await require_writable_async(runtime)
    return await runtime.send_command(
        "attach_script",
        {"path": path, "script_path": script_path},
    )


async def script_detach(runtime: DirectRuntime, path: str) -> dict:
    await require_writable_async(runtime)
    return await runtime.send_command("detach_script", {"path": path})


async def script_find_symbols(runtime: DirectRuntime, path: str) -> dict:
    return await runtime.send_command("find_symbols", {"path": path})
