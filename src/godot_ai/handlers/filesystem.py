"""Shared handlers for filesystem tools."""

from __future__ import annotations

import asyncio
import weakref
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager

from godot_ai.godot_client.client import GodotCommandError
from godot_ai.handlers._dependent_write import send_dependent_write
from godot_ai.handlers._readiness import require_writable_async
from godot_ai.protocol.errors import ErrorCode
from godot_ai.runtime.direct import DirectRuntime
from godot_ai.tools._pagination import paginate


async def filesystem_read_text(runtime: DirectRuntime, path: str) -> dict:
    return await runtime.send_command("read_file", {"path": path})


async def filesystem_write_text(
    runtime: DirectRuntime, path: str, content: str = "", check_dependents: bool = False,
) -> dict:
    await require_writable_async(runtime)
    return await send_dependent_write(
        runtime, "write_file",
        {
            "path": path, "content": content,
            **({"check_dependents": True} if check_dependents else {}),
        },
    )


# Native imports are synchronous; a timeout cannot cancel them. Read current
# settings/import status before retrying an interrupted write.
_IMPORT_TIMEOUT = 120.0


async def filesystem_import_get(runtime: DirectRuntime, path: str) -> dict:
    return await runtime.send_command("import_get", {"path": path})


async def filesystem_import_set(
    runtime: DirectRuntime,
    path: str,
    options: dict,
    reimport: bool = True,
    expected_revision: str = "",
) -> dict:
    await require_writable_async(runtime)
    return await runtime.send_command(
        "import_set",
        {
            "path": path,
            "options": options,
            "reimport": reimport,
            "expected_revision": expected_revision,
        },
        timeout=_IMPORT_TIMEOUT,
    )


async def filesystem_reimport(runtime: DirectRuntime, paths: list[str]) -> dict:
    await require_writable_async(runtime)
    return await runtime.send_command("reimport", {"paths": paths}, timeout=_IMPORT_TIMEOUT)


async def filesystem_scan(runtime: DirectRuntime) -> dict:
    """Force a full editor filesystem scan and wait for it to settle.

    Registers ``class_name`` scripts added since the last scan into the global
    class table — the headless equivalent of the editor regaining window focus.

    Deliberately not ``require_writable``-gated: a scan is a refresh and must
    run even while the editor reports ``"importing"`` (a scan already in
    flight). Concurrent callers share one operation. An external or ambiguous
    scan start may need up to two native full-scan root replacements to prove
    that a scan began after the request. Completion describes that scan, not
    perpetual editor idleness if another listener starts later work.
    A full scan can exceed the default command timeout on large projects,
    and the plugin caps its own wait at 28s, so a 35s command timeout leaves
    headroom.
    """
    return await runtime.send_command("scan_filesystem", {}, timeout=35.0)


# Deferred discovery has a 25-second budget; leave response headroom.
_REORGANIZE_TIMEOUT = 35.0

# The plugin runs one move, rename or remove at a time and refuses a second
# with MUTATION_BUSY. Agents send several removals at once, so those calls
# wait their turn here instead (#1439). The wait is bounded: a call that
# cannot get its turn in time is sent anyway and the plugin answers for it.
_REORGANIZE_QUEUE_SECONDS = 60.0
# Waiting calls hold HTTP request slots that every editor shares, so only a
# few may wait, per editor and in all. A call past a limit is sent at once.
_REORGANIZE_QUEUE_LIMIT = 8
_REORGANIZE_QUEUE_TOTAL = 24
_reorganize_waiting: dict[str, int] = {}
# One lock per editor session, alive only while a call holds or awaits it.
_reorganize_locks: weakref.WeakValueDictionary[str, asyncio.Lock] = weakref.WeakValueDictionary()


@asynccontextmanager
async def _reorganize_turn(runtime: DirectRuntime) -> AsyncIterator[None]:
    session = runtime.get_active_session()
    if session is None:
        # No editor is selected, or the selected one is not connected, so
        # there is no queue to join. Waiting here would delay the refusal
        # and give an editor time to connect and receive this call.
        yield
        return
    key = session.session_id
    connection = runtime.connection_token(key)
    lock = _reorganize_locks.get(key)
    if lock is None:
        lock = _reorganize_locks[key] = asyncio.Lock()
    # Counted, not `lock.locked()`: the lock reads free while a turn is
    # being handed to a waiter, and new calls would still queue behind it.
    if (
        _reorganize_waiting.get(key, 0) >= _REORGANIZE_QUEUE_LIMIT
        or sum(_reorganize_waiting.values()) >= _REORGANIZE_QUEUE_TOTAL
    ):
        yield
        return
    queued = False
    try:
        _reorganize_waiting[key] = _reorganize_waiting.get(key, 0) + 1
        try:
            # Not `wait_for`: on Python 3.11 it can swallow a cancellation
            # that arrives as the lock is granted, and the call would run.
            async with asyncio.timeout(_REORGANIZE_QUEUE_SECONDS):
                await lock.acquire()
                queued = True
        except TimeoutError:
            pass
        finally:
            waiting = _reorganize_waiting[key] - 1
            if waiting:
                _reorganize_waiting[key] = waiting
            else:
                del _reorganize_waiting[key]
        if runtime.connection_token(key) is not connection:
            # The editor dropped while this call waited. A call in flight
            # fails on disconnect; a waiting one must not outlive it and
            # run on a later connection.
            raise GodotCommandError(
                code=ErrorCode.PLUGIN_DISCONNECTED,
                message=(
                    f"Session '{key}' disconnected while this call waited its turn; "
                    "the call was not sent."
                ),
                data={
                    "connected": False,
                    "retryable": True,
                    "reason": "disconnected_while_queued",
                    "session_id": key,
                    "hint": (
                        "Nothing was changed. Run session_manage(op='list') to see "
                        "live sessions, then send the call again."
                    ),
                },
            )
        yield
    finally:
        if queued:
            lock.release()


# Each handler checks readiness inside its turn: the call ahead may have
# started an import.


async def filesystem_move(runtime: DirectRuntime, path: str, new_path: str) -> dict:
    """Move a resource group without unsupported dependency rewrites.

    Sidecars and proven UID references are preserved. Literal path owners,
    project-setting references, links and incomplete discovery are refused.
    """
    async with _reorganize_turn(runtime):
        await require_writable_async(runtime)
        return await runtime.send_command(
            "move_file",
            {"path": path, "new_path": new_path},
            timeout=_REORGANIZE_TIMEOUT,
        )


async def filesystem_rename(runtime: DirectRuntime, path: str, new_name: str) -> dict:
    """Rename a file or directory in place (``new_name`` is a bare name)."""
    async with _reorganize_turn(runtime):
        await require_writable_async(runtime)
        return await runtime.send_command(
            "rename_file",
            {"path": path, "new_name": new_name},
            timeout=_REORGANIZE_TIMEOUT,
        )


async def filesystem_remove(
    runtime: DirectRuntime,
    path: str,
    force: bool = False,
    permanent: bool = False,
) -> dict:
    """Remove a file or directory, refusing referenced targets unless forced.

    Defaults to the OS trash (what the editor's own Delete does) so a mistaken
    removal is recoverable; ``permanent=True`` deletes files only. Permanent
    directory removal is refused.
    """
    async with _reorganize_turn(runtime):
        await require_writable_async(runtime)
        return await runtime.send_command(
            "remove_file",
            {"path": path, "force": force, "permanent": permanent},
            timeout=_REORGANIZE_TIMEOUT,
        )


async def filesystem_search(
    runtime: DirectRuntime,
    name: str = "",
    type: str = "",
    path: str = "",
    offset: int = 0,
    limit: int = 100,
) -> dict:
    params: dict[str, str] = {}
    if name:
        params["name"] = name
    if type:
        params["type"] = type
    if path:
        params["path"] = path
    result = await runtime.send_command("search_filesystem", params)
    return paginate(result.get("files", []), offset, limit, key="files")
