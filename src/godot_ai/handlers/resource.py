"""Shared handlers for resource tools."""

from __future__ import annotations

import base64

from godot_ai.godot_client.client import GodotCommandError
from godot_ai.handlers import filesystem as filesystem_handlers
from godot_ai.handlers._readiness import require_writable_async
from godot_ai.handlers._target import target_params
from godot_ai.runtime.direct import DirectRuntime
from godot_ai.services.image_download import download_png
from godot_ai.tools._pagination import paginate

MULTIMESH_PLUGIN_TIMEOUT_MS = 30000
MULTIMESH_TIMEOUT_SEC = MULTIMESH_PLUGIN_TIMEOUT_MS / 1000.0 + 2.0
## The editor runs a synchronous texture import before it can answer.
SPRITE_IMPORT_TIMEOUT_SEC = 30.0


async def multimesh_set_instances(
    runtime: DirectRuntime,
    path: str,
    instances: list[dict],
    mesh_path: str = "",
    mesh_node_path: str = "",
    scene_file: str = "",
) -> dict:
    await require_writable_async(runtime)
    params: dict = {"path": path, "instances": instances}
    if mesh_path != "":
        params["mesh_path"] = mesh_path
    if mesh_node_path != "":
        params["mesh_node_path"] = mesh_node_path
    if scene_file != "":
        params["scene_file"] = scene_file
    return await runtime.send_command(
        "multimesh_set_instances", params, timeout=MULTIMESH_TIMEOUT_SEC
    )


async def resource_search(
    runtime: DirectRuntime,
    type: str = "",
    path: str = "",
    offset: int = 0,
    limit: int = 100,
) -> dict:
    result = await runtime.send_command(
        "search_resources",
        {"type": type, "path": path},
    )
    return paginate(result.get("resources", []), offset, limit, key="resources")


async def resource_load(runtime: DirectRuntime, path: str) -> dict:
    return await runtime.send_command("load_resource", {"path": path})


async def resource_assign(
    runtime: DirectRuntime,
    path: str,
    property: str,
    resource_path: str,
) -> dict:
    await require_writable_async(runtime)
    return await runtime.send_command(
        "assign_resource",
        {"path": path, "property": property, "resource_path": resource_path},
    )


async def resource_get_info(runtime: DirectRuntime, type: str) -> dict:
    return await runtime.send_command("get_resource_info", {"type": type})


async def resource_create(
    runtime: DirectRuntime,
    type: str,
    properties: dict | None = None,
    path: str = "",
    property: str = "",
    resource_path: str = "",
    overwrite: bool = False,
) -> dict:
    await require_writable_async(runtime)
    params: dict = {"type": type}
    if properties:
        params["properties"] = properties
    params.update(target_params(path, property, resource_path, overwrite))
    return await runtime.send_command("create_resource", params)


async def mesh_surface_formats(
    runtime: DirectRuntime, node_path: str, scene_file: str = "", offset: int = 0, limit: int = 16
) -> dict:
    return await runtime.send_command(
        "mesh_surface_formats",
        {"node_path": node_path, "scene_file": scene_file, "offset": offset, "limit": limit},
    )


async def resource_inspect(
    runtime: DirectRuntime, node_path: str, property: str, depth: int = 2
) -> dict:
    return await runtime.send_command(
        "inspect_resource", {"node_path": node_path, "property": property, "depth": depth}
    )


async def resource_set_properties(runtime: DirectRuntime, path: str, properties: dict) -> dict:
    """Persist a native resource patch and refresh its held instance without scene undo."""
    await require_writable_async(runtime)
    return await runtime.send_command(
        "set_resource_properties", {"path": path, "properties": properties}
    )


async def sprite_frames_create(
    runtime: DirectRuntime, resource_path: str, animations: list[dict], overwrite: bool = False
) -> dict:
    await require_writable_async(runtime)
    return await runtime.send_command(
        "create_sprite_frames",
        {"resource_path": resource_path, "animations": animations, "overwrite": overwrite},
    )


async def sprite_import(
    runtime: DirectRuntime,
    path: str,
    url: str = "",
    frames: int = 1,
    animation: str = "",
    fps: float = 8.0,
    loop: bool = True,
    sprite_frames_path: str = "",
    node_path: str = "",
    overwrite: bool = False,
) -> dict:
    await require_writable_async(runtime)
    params: dict = {
        "path": path,
        "frames": frames,
        "animation": animation,
        "fps": fps,
        "loop": loop,
        "sprite_frames_path": sprite_frames_path,
        "node_path": node_path,
        "overwrite": overwrite,
    }
    if url:
        params["png_base64"] = base64.b64encode(await download_png(url)).decode("ascii")
        ## The download can outlast the readiness check above.
        await require_writable_async(runtime)
    try:
        return await runtime.send_command(
            "import_sprite", params, timeout=SPRITE_IMPORT_TIMEOUT_SEC
        )
    except GodotCommandError as exc:
        if exc.data.get("reason") != "folder_not_scanned":
            raise
    ## A new folder: the plugin created it and wrote nothing else, so the same
    ## request is safe to send again once the editor knows the folder.
    await filesystem_handlers.filesystem_scan(runtime)
    await require_writable_async(runtime)
    return await runtime.send_command("import_sprite", params, timeout=SPRITE_IMPORT_TIMEOUT_SEC)
