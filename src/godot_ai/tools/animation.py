"""MCP tools for AnimationPlayer authoring.

`animation_create` stays as a top-level named tool (high-traffic verb).
Everything else (player creation, tracks, autoplay, presets, playback,
introspection) collapses into ``animation_manage``.
"""

from __future__ import annotations

from fastmcp import Context, FastMCP

from godot_ai.handlers import animation as animation_handlers
from godot_ai.runtime.direct import DirectRuntime
from godot_ai.tools import DEFER_META
from godot_ai.tools._meta_tool import register_manage_tool

_DESCRIPTION = """\
Animation authoring (players, libraries, tracks and AnimationTree graphs).

Ops:
  • tree_create(parent_path, player_path, name="AnimationTree", root_type="state_machine")
        Create an inactive AnimationTree linked to the player.
        root_type: state_machine|blend_tree|blend_space_1d|blend_space_2d.
  • tree_get(tree_path, graph_path="")
        Read graph nodes/points, properties, edges, triangles and tree parameters.
  • tree_node_add(tree_path, name, node_type="AnimationNodeAnimation", properties=None,
                  position=None, graph_path="")
        Add a native node. position: {x,y}. State machines accept AnimationRootNodes.
  • tree_node_remove(tree_path, name, graph_path="")
        Remove a node and its edges. Undo restores identities, edges and parameters.
  • tree_node_set(tree_path, properties, graph_path="")
        Set editable properties of the selected graph node, e.g. animation or fadein_time.
        Configure variable input counts (0 to 256) at creation.
        This op preserves existing input topology.
  • tree_connect(tree_path, input_node, input_index, output_node, graph_path="")
        Connect a blend-tree input port. Occupied ports/outputs and cycles are refused.
  • tree_disconnect(tree_path, input_node, input_index, graph_path="")
        Disconnect a blend-tree input port.
  • tree_point_add(tree_path, name, position, node_type="AnimationNodeAnimation",
                   properties=None, at_index=-1, graph_path="")
        Add a named blend-space point (native limit: 64). Names cannot contain '.' or '/'.
        position: number for 1D, {x,y} for 2D. at_index=-1 appends.
  • tree_point_set(tree_path, name, position, graph_path="")
        Move a blend-space point. Use tree_node_set at graph_path="Space/Point" for its properties.
  • tree_point_remove(tree_path, name, graph_path="")
        Remove a point. Undo restores its resource, name, index and manual triangles.
  • tree_transition_add(tree_path, from_state, to_state, graph_path="", properties=None)
  • tree_transition_set(tree_path, from_state, to_state, graph_path="", properties=None)
  • tree_transition_remove(tree_path, from_state, to_state, graph_path="")
        State-machine transitions. Properties include xfade_time, switch_mode, advance_mode,
        advance_condition and advance_expression. Start/End follow native restrictions.

Blend-space node properties include min_space, max_space, snap, labels, blend_mode,
sync_mode and cyclic_length. 2D triangulation is automatic; a subsequent tree_get
reads generated triangles after the editor updates them.
Graph paths select nested resource names, e.g. "Locomotion/Blend"; empty selects tree_root.
Graph writes are undoable and preserve shared resource identity. Enable a completed tree or
set parameters with node_set_property (e.g. property="parameters/Blend/blend_amount").

  • player_create(parent_path, name="AnimationPlayer")
        Create an AnimationPlayer with empty default library.
  • library_add(player_path, resource_path, library_name="")
        Attach a saved AnimationLibrary to an AnimationPlayer or AnimationTree. Undoable.
        Empty library_name selects the default library. Existing names/resources are refused.
  • library_remove(player_path, library_name="")
        Detach a library; clears autoplay if it points into that library. Undoable.
  • library_list(player_path)
        List library names, resource paths and clip names. Includes autoplay for AnimationPlayer.
  • delete(player_path, animation_name)
        Delete an animation clip from the default library. Undoable.
  • validate(player_path, animation_name)
        Check all track paths resolve. Returns broken_count + per-track issues.
  • add_property_track(player_path, animation_name, track_path, keyframes,
                        interpolation="linear")
        Add a property track. track_path: "NodeName:property". keyframes:
        [{time, value, transition?}, ...]. interpolation: linear|nearest|cubic.
        Assigned resources support nested paths such as "Indicator:material_override:albedo_color"
        for color keys or "Indicator:material_override:albedo_color:a" for opacity.
  • add_bezier_track(player_path, animation_name, track_path, keyframes)
        Add an undoable Bézier curve for a scalar property or component relative to root_node.
        Use [{time, value, in_handle?, out_handle?}]. Handles are [time_offset, value_offset].
  • add_method_track(player_path, animation_name, target_node_path, keyframes)
        Add a method track. keyframes: [{time, method, args?}, ...].
  • add_audio_track(player_path, animation_name, target_node_path, keyframes)
        Add an undoable audio playback track. target_node_path is relative to
        the AnimationPlayer's root_node and must resolve to an AudioStreamPlayer,
        AudioStreamPlayer2D, or AudioStreamPlayer3D in the edited scene.
        Pass a nonempty list [{time, stream_path, start_offset?, end_offset?}, ...]
        with saved res:// AudioStream paths. Times and offsets are finite
        nonnegative seconds. Times must be distinct at Godot's track precision
        and offsets default to zero. An existing audio track for the same target
        is refused.
  • set_autoplay(player_path, animation_name="")
        Set autoplay. Empty animation_name clears.
  • play(player_path, animation_name="")
        Editor preview. Not saved with scene.
  • stop(player_path)
        Stop editor preview. Not saved with scene.
  • list(player_path)
        List animations with length, loop_mode, track_count, plus libraries and autoplay.
  • get(player_path, animation_name)
        Inspect a clip's tracks and keyframes, including scalar_value and handles for Bézier keys.
  • create_simple(player_path, name, tweens, length=None, loop_mode="none",
                   overwrite=False)
        High-level: build a multi-track clip from tween specs in one call.
        tweens: [{target, property, from, to, duration, delay?, transition?}].
        Use property="material_override:albedo_color" on a mesh with an assigned material.
  • preset_fade(player_path, target_path, mode="in", duration=0.5,
                 animation_name="", overwrite=False)
        One-call fade-in/out (modulate.a).
  • preset_slide(player_path, target_path, direction="left", mode="in",
                  distance=None, duration=0.4, animation_name="", overwrite=False)
        One-call slide-in/out (position).
  • preset_shake(player_path, target_path, intensity=None, duration=0.3,
                  frequency=30.0, seed=0, animation_name="", overwrite=False)
        One-call shake (jittered position).
  • preset_pulse(player_path, target_path, from_scale=1.0, to_scale=1.1,
                  duration=0.4, animation_name="", overwrite=False)
        One-call pulse / hover-bounce (3-keyframe scale ping-pong).

Preset target_path: accepts either a scene-absolute path (e.g. "/Main/World/Cube",
matching every other scene tool) or a path relative to the AnimationPlayer's
root_node (e.g. "World/Cube", matching how Animation tracks store node paths).
Scene-absolute targets outside the player's root_node subtree are converted to
a `..`-prefixed track path via root_node.get_path_to(target), the same shape
the relative form already accepts.
"""


def register_animation_tools(mcp: FastMCP) -> None:
    @mcp.tool(meta=DEFER_META)
    async def animation_create(
        ctx: Context,
        player_path: str,
        name: str,
        length: float,
        loop_mode: str = "none",
        overwrite: bool = False,
        session_id: str = "",
    ) -> dict:
        """Create a new Animation clip inside an AnimationPlayer's default library.

        After creating the clip, add tracks via ``animation_manage`` ops
        ``add_property_track``, ``add_bezier_track``, ``add_method_track``, or ``add_audio_track``.
        ``create_simple`` builds an animation directly from tween specs.
        Track node paths are stored relative to the AnimationPlayer's
        ``root_node`` (default: its parent), not to the scene root — see
        ``animation_manage`` preset ops for a forgiving target_path that
        accepts either form.
        If ``player_path`` doesn't resolve, an AnimationPlayer is auto-created
        at that path (parent must exist).

        Args:
            player_path: Scene path to the AnimationPlayer node.
            name: Animation clip name (e.g. "idle", "pulse").
            length: Duration in seconds.
            loop_mode: "none" (default) | "linear" | "pingpong".
            overwrite: Replace an existing animation with the same name.
            session_id: Optional Godot session to target. Empty = active session.
        """
        runtime = DirectRuntime.from_context(ctx, session_id=session_id or None)
        return await animation_handlers.animation_create(
            runtime,
            player_path=player_path,
            name=name,
            length=length,
            loop_mode=loop_mode,
            overwrite=overwrite,
        )

    register_manage_tool(
        mcp,
        tool_name="animation_manage",
        description=_DESCRIPTION,
        ops={
            "player_create": animation_handlers.animation_player_create,
            "tree_point_add": animation_handlers.animation_tree_point_add,
            "tree_point_remove": animation_handlers.animation_tree_point_remove,
            "tree_point_set": animation_handlers.animation_tree_point_set,
            "tree_create": animation_handlers.animation_tree_create,
            "tree_get": animation_handlers.animation_tree_get,
            "tree_node_add": animation_handlers.animation_tree_node_add,
            "tree_node_remove": animation_handlers.animation_tree_node_remove,
            "tree_node_set": animation_handlers.animation_tree_node_set,
            "tree_connect": animation_handlers.animation_tree_connect,
            "tree_disconnect": animation_handlers.animation_tree_disconnect,
            "tree_transition_add": animation_handlers.animation_tree_transition_add,
            "tree_transition_remove": animation_handlers.animation_tree_transition_remove,
            "tree_transition_set": animation_handlers.animation_tree_transition_set,
            "library_add": animation_handlers.animation_library_add,
            "library_remove": animation_handlers.animation_library_remove,
            "library_list": animation_handlers.animation_library_list,
            "delete": animation_handlers.animation_delete,
            "validate": animation_handlers.animation_validate,
            "add_property_track": animation_handlers.animation_add_property_track,
            "add_bezier_track": animation_handlers.animation_add_bezier_track,
            "add_method_track": animation_handlers.animation_add_method_track,
            "add_audio_track": animation_handlers.animation_add_audio_track,
            "set_autoplay": animation_handlers.animation_set_autoplay,
            "play": animation_handlers.animation_play,
            "stop": animation_handlers.animation_stop,
            "list": animation_handlers.animation_list,
            "get": animation_handlers.animation_get,
            "create_simple": animation_handlers.animation_create_simple,
            "preset_fade": animation_handlers.animation_preset_fade,
            "preset_slide": animation_handlers.animation_preset_slide,
            "preset_shake": animation_handlers.animation_preset_shake,
            "preset_pulse": animation_handlers.animation_preset_pulse,
        },
        read_resource_forms={
            ## No `godot://animations` resource exists. Animation reads are
            ## stateful (per-player, per-clip) and don't fit the single-URL
            ## resource shape; agents fetch via the rollup ops.
            "tree_get": None,
            "library_list": None,
            "validate": None,
            "play": None,
            "stop": None,
            "list": None,
            "get": None,
        },
    )
