"""MCP tools for scene authoring.

Top-level: ``scene_get_hierarchy`` (core read), ``scene_open``, ``scene_save``.
Use ``scene_manage`` to create, inherit, instantiate, save as, close, or list open scenes.
"""

from __future__ import annotations

from fastmcp import Context, FastMCP

from godot_ai.handlers import scene as scene_handlers
from godot_ai.runtime.direct import DirectRuntime
from godot_ai.tools import DEFER_META
from godot_ai.tools._meta_tool import register_manage_tool

_DESCRIPTION = """\
Scene authoring (create, inherit, instantiate, save_as, close a scene tab, list open roots).

Resource form: ``godot://scene/current`` and ``godot://scene/hierarchy``
— prefer for active-session reads.

Ops:
  • create(path, root_type="Node3D", root_name="")
        Create the initial .tscn with the given root and open it. root_name
        defaults to filename basename when empty. This initial root is written
        immediately, but later node_create/node_set_property mutations remain
        in editor memory until scene_save or save_as is called.
  • inherit(base_path, path)
        Create a native inherited .tscn from a saved .tscn base. Save All
        first. Any edit in global undo history this session, including Inspector
        edits to external resources, blocks inherit even after undo or Save All.
        Save embedded edits to their owning scene or a separate copy and
        verify them on disk before restarting. To clear global history,
        use Save All, then restart the editor.
        The destination must be a fresh res:// .tscn in an existing directory.
        Avoid concurrent writers. A file created between the final check
        and rename can be replaced. Creating the file is not undoable.
  • instantiate(scene_path, parent_path="", name="", scene_file="", space="local",
                position?, rotation_degrees?, scale?)
        Place a linked .tscn instance under parent_path (default: edited root).
        scene_file guards the edited level. Omitted placement fields retain
        their values in the chosen space ("local" or "world"). Node2D uses
        {x,y} vectors and scalar degrees. Node3D uses {x,y,z} vectors for
        all three fields. One undo removes the instance. Call scene_save to persist.
  • save_as(path)
        Save the currently edited scene to a new file path.
  • close(path, discard_changes=False)
        Close an open scene tab, e.g. a scratch/preview scene, so its file can
        then be moved or removed. Refused when the tab has unsaved changes
        unless discard_changes=True (those edits are lost). Closing another
        tab brings the current one back to the front; previous_scene_restored
        in the result says whether that worked. Accepts res:// or uid://.
        Not undoable.
  • get_roots()
        List scenes currently open in the editor; flag the edited one.
"""


def register_scene_tools(mcp: FastMCP, *, include_non_core: bool = True) -> None:
    """Register scene-domain MCP tools and resources."""
    @mcp.tool()
    async def scene_get_hierarchy(
        ctx: Context,
        depth: int = 10,
        offset: int = 0,
        limit: int = 100,
        session_id: str = "",
    ) -> dict:
        """Get the scene tree hierarchy from the open scene.

        Returns a paginated flat list of nodes with name, type, path, and
        child count. Walks up to the specified depth.

        Resource form: ``godot://scene/hierarchy`` — prefer for active-session
        reads.

        Args:
            depth: Maximum walk depth. Default 10.
            offset: Number of nodes to skip. Default 0.
            limit: Max number of nodes to return. Default 100.
            session_id: Optional Godot session to target. Empty = active session.
        """
        runtime = DirectRuntime.from_context(ctx, session_id=session_id or None)
        return await scene_handlers.scene_get_hierarchy(
            runtime,
            depth=depth,
            offset=offset,
            limit=limit,
        )

    if not include_non_core:
        return

    @mcp.tool(meta=DEFER_META)
    async def scene_open(
        ctx: Context,
        path: str,
        force_reload: bool = False,
        session_id: str = "",
    ) -> dict:
        """Open an existing scene file (.tscn) in the editor.

        If ``path`` is already the currently edited scene this is a no-op
        — the in-memory state (including any unsaved MCP mutations) is
        preserved. Pass ``force_reload=True`` when the file on disk is the
        authority and the editor should discard the open in-memory copy and
        re-read the scene from disk.

        The reply is sent only after the editor has actually switched to the
        requested scene (``switched: true``), so follow-up writes are safe
        immediately. ``switched: false`` with ``settle: "timeout"`` means the
        switch had not landed within the wait window. In synchronous contexts
        (e.g. inside ``batch_execute``) the reply returns immediately with
        ``switched: false`` and ``settle: "not_waited"``. In both of those
        cases, re-check ``editor_state`` before issuing follow-up writes.

        Args:
            path: File path of the scene to open (e.g. "res://main.tscn").
            force_reload: Re-read the scene from disk even when it is already
                open. This discards unsaved in-memory edits to that scene.
            session_id: Optional Godot session to target. Empty = active session.
        """
        runtime = DirectRuntime.from_context(ctx, session_id=session_id or None)
        return await scene_handlers.scene_open(runtime, path=path, force_reload=force_reload)

    @mcp.tool(meta=DEFER_META)
    async def scene_save(ctx: Context, session_id: str = "") -> dict:
        """Save the currently edited scene to disk.

        Node and property mutation tools change the editor's in-memory scene;
        call this explicitly to persist those mutations to the existing path.

        If the file was changed outside the editor since the editor last loaded
        or saved it, the save still goes through and overwrites that version;
        the reply then carries ``disk_changed_since_load: true`` and a
        ``message``. After editing a scene file directly, make it the active
        scene, then call ``scene_open`` with ``force_reload=True`` before
        changing it here. ``force_reload`` does not re-read a scene that is open
        in a background tab; check ``reloaded_from_disk`` in the reply.

        Args:
            session_id: Optional Godot session to target. Empty = active session.
        """
        runtime = DirectRuntime.from_context(ctx, session_id=session_id or None)
        return await scene_handlers.scene_save(runtime)

    register_manage_tool(
        mcp,
        tool_name="scene_manage",
        description=_DESCRIPTION,
        ops={
            "create": scene_handlers.scene_create,
            "inherit": scene_handlers.scene_inherit,
            "instantiate": scene_handlers.scene_instantiate,
            "save_as": scene_handlers.scene_save_as,
            "close": scene_handlers.scene_close,
            "get_roots": scene_handlers.scene_get_roots,
        },
        read_resource_forms={
            ## get_roots lists root nodes of every open scene; the
            ## `godot://scene/current` resource only exposes the active scene
            ## tree, so it isn't a substitute. No aggregate resource fits.
            "get_roots": None,
        },
    )
