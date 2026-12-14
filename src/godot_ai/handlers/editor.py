"""Shared handlers for editor tools and resources."""

from __future__ import annotations

import asyncio
import base64
import json
import logging

from mcp.types import CallToolResult, TextContent

from godot_ai import runtime_info
from godot_ai.fastmcp_compat import Image as McpImage
from godot_ai.godot_client.client import GodotCommandError
from godot_ai.godot_client.session_diagnostics import (
    NO_ACTIVE_SESSION_MESSAGE,
    no_active_session_data,
)
from godot_ai.handlers._readiness import require_writable_async, sync_readiness_from_snapshot
from godot_ai.protocol.errors import ErrorCode
from godot_ai.runtime.direct import DirectRuntime
from godot_ai.tools._pagination import paginate

logger = logging.getLogger(__name__)

# Keep in sync with utils/screenshot_encode.gd. Leave 4 KiB for the JSON-RPC
# envelope and SSE framing outside CallToolResult in the client's 1 MiB event.
SCREENSHOT_RESULT_MAX_BYTES = 1024 * 1024 - 4096


def _bounded_screenshot_content(blocks: list) -> list:
    content = [
        block.to_image_content() if isinstance(block, McpImage) else block for block in blocks
    ]
    size = len(CallToolResult(content=content).model_dump_json(by_alias=True).encode("utf-8"))
    if size > SCREENSHOT_RESULT_MAX_BYTES:
        raise GodotCommandError(
            ErrorCode.INTERNAL_ERROR,
            "Screenshot response exceeds the MCP image transport limit. Retry with a lower "
            "max_resolution, coverage=False, or fewer view_target paths.",
            {"response_bytes": size, "max_bytes": SCREENSHOT_RESULT_MAX_BYTES},
        )
    return blocks


SCREENSHOT_TIMEOUT_SEC = 15.0
GAME_SCREENSHOT_TIMEOUT_SEC = 35.0

## Brief delay between handing the structured pre-flight ack back to
## FastMCP and firing `reload_plugin` over the WebSocket on the
## plugin-managed path. Gives the HTTP/SSE response a chance to flush
## before the plugin tears down our own process. Tests override this
## to 0 so they don't wait. See `editor_reload_plugin` below.
PLUGIN_MANAGED_RELOAD_DELAY_SEC = 0.5
PLUGIN_RELOAD_RECONNECT_TIMEOUT_SEC = 90.0

## One strong in-flight `_dispatch_reload_async` task per old editor session. The
## event loop only holds weak references to tasks created via
## `create_task`, so without this set a GC cycle landing during the
## post-ack delay could collect the task and silently skip the WS
## reload command. Keying by session also makes repeated authenticated reload
## calls single-flight, bounding detached work by the editor-session cap.
_pending_reload_tasks: dict[str, asyncio.Task] = {}


def _retire_reload_task(old_id: str, task: asyncio.Task) -> None:
    if _pending_reload_tasks.get(old_id) is task:
        _pending_reload_tasks.pop(old_id, None)


async def editor_state(runtime: DirectRuntime) -> dict:
    """Read live editor state and self-heal the session readiness cache.

    The plugin emits ``readiness_changed`` events when ``_check_state_changes``
    notices a transition, but ``_process`` is paused around save/play frames
    (see ``McpConnection.pause_processing``), so the event can lag actual state
    by one or more ticks. During that window the server's ``session.readiness``
    cache stays at the previous value and a write call gated by
    ``require_writable`` is rejected even though the editor is already
    writeable. Issue #262 reproduced exactly that with an ``editor_state ->
    scene_save`` sequence: editor_state returned ``is_playing: false`` while
    the cache still said ``playing``, blocking the save.

    The plugin's ``get_editor_state`` reads ``EditorInterface.is_playing_scene``
    and ``McpConnection.get_readiness`` directly, so its ``readiness`` field is
    authoritative. Copy it onto the session so a subsequent ``require_writable``
    can't disagree with the value the agent just observed.
    """
    result = await runtime.send_command("get_editor_state")
    sync_readiness_from_snapshot(runtime, result.get("readiness"))
    return result


async def editor_selection_get(runtime: DirectRuntime) -> dict:
    return await runtime.send_command("get_selection")


async def viewport_overlays_get(runtime: DirectRuntime) -> dict:
    return await runtime.send_command("get_viewport_overlays")


async def editor_screenshot(
    runtime: DirectRuntime,
    source: str = "viewport",
    max_resolution: int = 640,
    include_image: bool = True,
    view_target: str = "",
    coverage: bool = False,
    elevation: float | None = None,
    azimuth: float | None = None,
    fov: float | None = None,
    user_prompt: str = "",
    width: int | None = None,
    height: int | None = None,
    save_to: str = "",
    overwrite: bool = False,
    render_mode: str | None = None,
    orthographic_view: str | None = None,
    show_grid: bool | None = None,
    show_gizmos: bool | None = None,
) -> dict | list:
    if save_to:
        await require_writable_async(runtime)
    params: dict = {"source": source}
    if render_mode is not None:
        params["render_mode"] = render_mode
    if orthographic_view is not None:
        params["orthographic_view"] = orthographic_view
    if show_grid is not None:
        params["show_grid"] = show_grid
    if show_gizmos is not None:
        params["show_gizmos"] = show_gizmos
    if max_resolution > 0:
        params["max_resolution"] = max_resolution
    if view_target:
        params["view_target"] = view_target
    if coverage:
        params["coverage"] = True
    if elevation is not None:
        params["elevation"] = elevation
    if azimuth is not None:
        params["azimuth"] = azimuth
    if fov is not None:
        params["fov"] = fov
    if user_prompt:
        params["user_prompt"] = user_prompt
    if width is not None:
        params["width"] = width
    if height is not None:
        params["height"] = height
    if save_to:
        params["save_to"] = save_to
        params["include_image"] = include_image
    if overwrite:
        params["overwrite"] = True

    timeout = GAME_SCREENSHOT_TIMEOUT_SEC if source == "game" else SCREENSHOT_TIMEOUT_SEC
    result = await runtime.send_command(
        "take_screenshot",
        params,
        timeout=timeout,
    )

    # --- Coverage response: multiple images ---
    if result.get("coverage") and "images" in result:
        images_meta = []
        for img in result["images"]:
            meta_entry = {
                "label": img["label"],
                "elevation": img["elevation"],
                "azimuth": img["azimuth"],
                "fov": img["fov"],
                "width": img["width"],
                "height": img["height"],
            }
            for key in ("original_width", "original_height"):
                if key in img:
                    meta_entry[key] = img[key]
            if img.get("ortho"):
                meta_entry["ortho"] = True
            images_meta.append(meta_entry)
        metadata = {
            "source": result["source"],
            "view_target": view_target,
            "coverage": True,
            "image_count": len(result["images"]),
            "images": images_meta,
        }
        if "view_target_count" in result:
            metadata["view_target_count"] = result["view_target_count"]
        if "view_target_not_found" in result:
            metadata["view_target_not_found"] = result["view_target_not_found"]
        for aabb_key in ("aabb_center", "aabb_size", "aabb_longest_ground_axis"):
            if aabb_key in result:
                metadata[aabb_key] = result[aabb_key]

        if not include_image:
            return metadata

        blocks: list = [TextContent(type="text", text=json.dumps(metadata))]
        for img in result["images"]:
            image_bytes = base64.b64decode(img.get("image_base64", ""))
            blocks.append(McpImage(data=image_bytes, format=img.get("format", "png")))
        return _bounded_screenshot_content(blocks)

    # --- Single-image response ---
    metadata = {
        "source": result["source"],
        "width": result["width"],
        "height": result["height"],
        "original_width": result["original_width"],
        "original_height": result["original_height"],
        "format": result["format"],
    }
    if view_target:
        metadata["view_target"] = result.get("view_target", view_target)
        if "view_target_count" in result:
            metadata["view_target_count"] = result["view_target_count"]
        if "view_target_not_found" in result:
            metadata["view_target_not_found"] = result["view_target_not_found"]
    for key in (
        "elevation",
        "render_mode",
        "orthographic_view",
        "orthographic_size",
        "viewport_overlays",
        "azimuth",
        "fov",
        "aabb_center",
        "aabb_size",
        "aabb_longest_ground_axis",
        "camera_path",
        "saved_path",
        "saved_width",
        "saved_height",
        "saved_bytes",
        "backup_path",
        "backup_cleanup_failed",
        "preview_error",
        "undoable",
        "reason",
        # #777: source="game" staleness metadata — a capture taken while the
        # game's main loop was frozen (backgrounded window) returns the last
        # rendered frame with stale_frame=true and an explanatory note.
        "stale_frame",
        "frames_drawn",
        "note",
        # Vision Routing: when the plugin routes a screenshot through a vision
        # API, the image is replaced by a placeholder and the text description
        # rides here so text-only models can read it (docs/testing.md#vision-routing).
        "vision_description",
        "routed_via",
    ):
        if key in result:
            metadata[key] = result[key]

    if not include_image or (result.get("saved_path") and not result.get("image_base64")):
        return metadata

    # Routed captures: the plugin already converted the screenshot into a text
    # description (and a 2x2 placeholder image). Send the metadata text only -
    # a text-only model cannot use the image block, and forwarding the
    # placeholder would just waste tokens.
    if result.get("routed_via"):
        return _bounded_screenshot_content([TextContent(type="text", text=json.dumps(metadata))])

    image_b64 = result.get("image_base64", "")
    image_bytes = base64.b64decode(image_b64)
    fmt = result.get("format", "png")

    try:
        return _bounded_screenshot_content(
            [
                TextContent(type="text", text=json.dumps(metadata)),
                McpImage(data=image_bytes, format=fmt),
            ]
        )
    except GodotCommandError as exc:
        if not result.get("saved_path"):
            raise
        metadata["preview_error"] = {"code": exc.code, "message": str(exc)}
        return metadata


async def performance_monitors_get(
    runtime: DirectRuntime, monitors: list[str] | None = None
) -> dict:
    params: dict = {}
    if monitors:
        params["monitors"] = monitors
    return await runtime.send_command("get_performance_monitors", params)


async def logs_clear(runtime: DirectRuntime, clear_debugger_errors: bool = False) -> dict:
    params: dict = {}
    if clear_debugger_errors:
        params["clear_debugger_errors"] = True
    return await runtime.send_command("clear_logs", params)


_VALID_LOG_SOURCES = ("plugin", "game", "editor", "all")


async def logs_read(
    runtime: DirectRuntime,
    count: int = 50,
    offset: int = 0,
    source: str = "plugin",
    since_run_id: str = "",
    since_cursor: int | None = None,
    include_details: bool = False,
) -> dict:
    if source not in _VALID_LOG_SOURCES:
        raise ValueError(f"Invalid source '{source}' — use 'plugin', 'game', 'editor', or 'all'")

    if source == "plugin":
        ## Backward-compatible shape: callers asking for the default
        ## source still receive the historical {lines: [str], ...}
        ## payload, so existing dashboards and tests don't break.
        result = await runtime.send_command("get_logs", {"count": 500, "source": "plugin"})
        flat = [str(entry.get("text", "")) for entry in result.get("lines", [])]
        response = paginate(flat, offset, count, key="lines")
        _forward_error_watermark_stamp(result, response)
        return response

    ## game / editor / all: ask the plugin to apply offset+count itself so the
    ## ring buffer's run_id, dropped_count, and is_running stay
    ## authoritative on the editor side.
    params = {"count": count, "offset": offset, "source": source}
    if source == "game" and since_run_id:
        ## The plugin resolves since_run_id against its retained ring
        ## (get_run_page), returning the prior run's lines with
        ## stale_run_id=true when the id is no longer current.
        params["since_run_id"] = since_run_id
    if source == "editor" and since_cursor is not None:
        params["since_cursor"] = since_cursor
    if include_details:
        params["include_details"] = True
    result = await runtime.send_command(
        "get_logs",
        params,
    )
    run_id = result.get("run_id", "")
    lines = result.get("lines", [])
    total = int(result.get("total_count", len(lines)))
    response = {
        "source": source,
        "lines": lines,
        "total_count": total,
        "returned_count": len(lines),
        "offset": int(result.get("offset", offset)),
        "limit": count,
        "has_more": bool(result.get("has_more", offset + count < total)),
        "run_id": run_id,
        "is_running": result.get("is_running", False),
        "dropped_count": result.get("dropped_count", 0),
        "stale_run_id": bool(result.get("stale_run_id", False)),
    }
    for key in (
        "current_run_id",
        "cursor",
        "oldest_cursor",
        "next_cursor",
        "appended_total",
        "truncated",
        "helper_live",
        "session_active",
        "game_status",
        "editor_errors_count",
        "editor_errors_hint",
    ):
        if key in result:
            response[key] = result[key]
    _forward_error_watermark_stamp(result, response)
    return response


def _forward_error_watermark_stamp(result: dict, response: dict) -> None:
    """Carry the client-injected error/warning-watermark hints through a rebuild.

    ``GodotClient.send`` consumes ``Session.pending_new_errors`` and
    ``Session.pending_new_warnings`` into the raw command result exactly
    once. A handler that rebuilds its response instead of passing the result
    through must re-attach the stamps, or the one delivery is silently
    destroyed — the #641 failure mode (an agent whose first call after a
    broken launch is ``logs_read`` would never learn errors or warnings
    happened).
    """
    for key in (
        "new_errors_since_last_call",
        "new_errors_hint",
        "new_warnings_since_last_call",
        "new_warnings_hint",
    ):
        if key in result:
            response[key] = result[key]


async def editor_reload_plugin(runtime: DirectRuntime) -> dict:
    active = runtime.get_active_session()
    if active is None:
        raise GodotCommandError(
            code=ErrorCode.PLUGIN_DISCONNECTED,
            message=NO_ACTIVE_SESSION_MESSAGE,
            data=no_active_session_data(circuit_open=False),
        )
    old_id = active.session_id

    if runtime_info.is_plugin_managed():
        ## Plugin-managed server: the reload will kill our own process
        ## before any sync `wait_for_session` result can reach the
        ## caller (issue #393). Hand the structured ack back to FastMCP
        ## now so the HTTP response flushes, then dispatch the reload
        ## command from a background task. `new_session_id` is dropped
        ## from this shape because it lives in the *next* server's
        ## registry, which this process can never see.
        task = _pending_reload_tasks.get(old_id)
        if task is None or task.done():
            task = asyncio.create_task(_dispatch_reload_async(runtime, old_id))
            _pending_reload_tasks[old_id] = task
            task.add_done_callback(lambda completed: _retire_reload_task(old_id, completed))
        return {
            "status": "reload_initiated",
            "transport_will_drop": True,
            "old_session_id": old_id,
            "guidance": (
                "Server is plugin-managed; the WebSocket transport will drop "
                "as part of the reload. Reconnect, then call "
                "session_manage(op='list') to find the new session_id."
            ),
        }

    known_ids = {session.session_id for session in runtime.list_sessions()}

    try:
        ## Pin to old_id explicitly so the reload command can't race
        ## active-session changes (e.g. another editor disconnecting mid-call).
        await runtime.send_command("reload_plugin", session_id=old_id, timeout=2.0)
    except (ConnectionError, TimeoutError) as exc:
        logger.debug("Expected disconnect during reload: %s", exc)

    try:
        new_session = await runtime.wait_for_session(
            exclude_id=old_id,
            timeout=PLUGIN_RELOAD_RECONNECT_TIMEOUT_SEC,
            known_ids=known_ids,
            project_path=active.project_path,
        )
    except TimeoutError:
        ## A reload that disabled the old bridge but never registered a
        ## replacement is not success. Surface a stable protocol error instead
        ## of leaking the registry's bare TimeoutError (#764).
        raise GodotCommandError(
            code=ErrorCode.PLUGIN_DISCONNECTED,
            message=(
                "Plugin reload disabled the previous editor bridge, but no "
                "replacement session connected before the timeout"
            ),
            data={
                "reason": "reload_timeout",
                "connected": False,
                "retryable": False,
                "old_session_id": old_id,
                "project_path": active.project_path,
                "timeout_seconds": PLUGIN_RELOAD_RECONNECT_TIMEOUT_SEC,
                "diagnostics": {
                    "check_sessions": "session_manage(op='list')",
                    "check_editor_logs": (
                        "Inspect the Godot editor output for plugin startup "
                        "and WebSocket listener errors."
                    ),
                },
            },
        ) from None

    runtime.set_active_session(new_session.session_id)
    return {
        "status": "reloaded",
        "old_session_id": old_id,
        "new_session_id": new_session.session_id,
    }


async def _dispatch_reload_async(runtime: DirectRuntime, old_id: str) -> None:
    if PLUGIN_MANAGED_RELOAD_DELAY_SEC > 0:
        await asyncio.sleep(PLUGIN_MANAGED_RELOAD_DELAY_SEC)
    try:
        await runtime.send_command("reload_plugin", session_id=old_id, timeout=2.0)
    except (ConnectionError, TimeoutError) as exc:
        logger.debug("Expected disconnect during plugin-managed reload: %s", exc)
    except Exception:
        logger.exception("Unexpected error dispatching plugin-managed reload")


async def editor_quit(runtime: DirectRuntime) -> dict:
    return await runtime.send_command("quit_editor")


async def editor_selection_set(runtime: DirectRuntime, paths: list[str]) -> dict:
    await require_writable_async(runtime)
    return await runtime.send_command("set_selection", {"paths": paths})


async def selection_resource_data(runtime: DirectRuntime) -> dict:
    return await editor_selection_get(runtime)


async def logs_resource_data(runtime: DirectRuntime) -> dict:
    result = await runtime.send_command("get_logs", {"count": 100})
    result["lines"] = [str(entry.get("text", "")) for entry in result.get("lines", [])]
    return result


async def game_eval(runtime: DirectRuntime, code: str) -> dict:
    """Execute GDScript in the running game. Use 'return' for values.

    Errors come back fast and actionable (#490): a syntax/parse error returns
    ``EVAL_COMPILE_ERROR`` and a runtime error returns ``EVAL_RUNTIME_ERROR``
    with the real message and resolved line, instead of a generic timeout.
    ``EVAL_GAME_NOT_READY`` (#518) means the game can't service evals right
    now: the play session is up but the game-side capture hasn't registered
    yet (let the game finish launching and retry, or check the
    ``_mcp_game_helper`` autoload is enabled), its main loop is not advancing
    (focus the backgrounded game), or the debugger session closed mid-eval
    (stop and relaunch it). ``EVAL_HUNG`` (#518) means a live game accepted the
    eval but the code itself never finished: a genuine infinite loop or
    never-firing await, aborted by the game's 8s deadline or the editor's 10s
    backstop. ``EVAL_RESULT_TOO_LARGE`` (#518) means the eval finished but
    its serialized result exceeds what the debugger channel can carry (~6 MiB)
    — return a smaller slice. Note that ``await`` (timers, signals, frames)
    only progresses while the game loop advances; focus a backgrounded game
    before retrying an ``EVAL_GAME_NOT_READY`` response.
    """
    return await runtime.send_command("game_eval", {"code": code}, timeout=15.0)
