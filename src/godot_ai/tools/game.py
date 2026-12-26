"""MCP tools for runtime game inspection and input."""

from __future__ import annotations

from fastmcp import FastMCP

from godot_ai.handlers import game as game_handlers
from godot_ai.tools._meta_tool import register_manage_tool

_DESCRIPTION = """\
Runtime game inspection and input simulation.

These ops target the running game process through Godot's EngineDebugger
bridge. Start the project first with project_run and poll editor_state until
game_capture_ready=true.

Ops:
  - get_scene_tree(depth=10, root_path="")
        Inspect the running scene tree. root_path accepts an absolute runtime
        path or a scene-relative path rooted at the current scene.
  - get_node_info(path, include_properties=True)
        Inspect one running node's metadata and optional property snapshot.
  - get_ui_elements(root_path="", include_hidden=False,
                    include_disabled=True, max_depth=10)
        Inspect visible runtime Control nodes for UI testing. Includes path,
        type, text where present, disabled state, and rect metadata.
  - suspend()
        Suspend the running game through Godot's native debugger path.
  - resume()
        Resume a suspended game. Idempotent when it is already running.
  - next_frame()
        Advance exactly one process tick while suspended. The response reports
        verification and any Embedded Game View focus handoff. Runtime-control
        mutations also report path="embed_signal" or "direct_session"; the
        direct fallback works without embedding but cannot synchronize the
        Game View suspend button's visual pressed state.
  - debug_status()
        Probe suspend state and the game-helper process tick counter through
        the debugger capture, including while SceneTree processing is suspended.
  - input_key(key="", pressed=True, echo=False, unicode=None)
        Send a key press/release to the running game. Pass unicode as an
        integer codepoint or single-character string to populate
        InputEventKey.unicode (required by LineEdit/TextEdit text input); key
        may be omitted when a non-zero unicode value is given.
  - type_text(text, submit=False)
        Type a string (ASCII, CJK/Unicode, newlines, tabs) into the running
        game by injecting paired press/release InputEventKey events with
        unicode codepoints populated for the currently focused Control
        (LineEdit, TextEdit, chat input, etc.). Set submit=True to press Enter
        after typing. The reply reports focus_owner so callers can confirm a
        control held GUI focus.
  - input_mouse(event, position=None, button="left", pressed=True,
                buttons=None)
        Send a mouse motion or button event. event: "motion" | "button".
        position is a {x, y} object or [x, y] array; omit it to use the
        game's current cursor position. A present but malformed position is
        rejected rather than silently falling back to the cursor.
        Buttons pressed through input_mouse stay held until released, and
        motion carries them as its button_mask with relative set from the
        previous mouse event, so press, motion..., release performs a GUI
        drag-and-drop. buttons (motion only) overrides the held set for that
        event, e.g. ["left"]; names: left, right, middle. Wheel steps are
        one-shot and never held. Button replies list the buttons held after
        the event; motion replies list the buttons that motion carried.
  - input_gamepad(device=0, control="button", index=0, pressed=True, value=0.0)
        Send a joypad button or axis event. control: "button" | "axis".
  - input_action(action, pressed=True, strength=1.0)
        Set a project action's pressed state directly in the running game.
  - input_sequence(steps, settle_frames=0)
        Apply a frame-timed action timeline in one call — the frame-accurate,
        multi-step form of input_action. Each step is
        {at_frame, action, pressed=True, strength=1.0}; the game applies each
        step's action on its scheduled frame, awaits settle_frames more, then
        replies once. Use this instead of separate input_action calls whenever
        timing matters (jump arcs, combos, walk-into-trigger): per-call network
        latency makes hitting a target frame impossible otherwise. Steps must
        be ordered by non-decreasing at_frame; frames (not ms) are the timing
        basis. Action-based input is focus-independent, so it works on a
        backgrounded game window. Cannot run inside batch_execute.
  - input_state(actions=None)
        Read current action pressed states. Empty actions = all project actions.

Performance profiling of the running game (what the editor's Profiler,
Visual Profiler and Monitors panels show). For the editor process's own
FPS/memory use editor_manage monitors_get instead. Works on any game attached
to this editor's debugger: one started with project_run, or one launched with
--remote-debug while Debug > Keep Debug Server Open is on.
  - profiler_start(profilers=["scripts", "visual", "monitors"],
                   max_functions=128, include_native=False)
        Turn on the game's built-in profilers and record their frames.
        "scripts": per-function self/total time and calls, plus frame,
        process, physics and script time. "visual": CPU and GPU time per
        render pass. "monitors": the Performance monitors (FPS, memory,
        objects, draw calls) the game sends about once a second.
        max_functions (16..512) is how many of each frame's slowest functions
        the game reports. Calling it again restarts the capture, drops frames
        still in flight from the old one and switches off profilers the new
        selection leaves out. A capture ends by itself
        (truncated=true) after 36000 frames or 3600 monitor samples.
        The game-side profilers are the ones the editor's Profiler and
        Visual Profiler panels use: start sets the panel's max-functions
        value, and stop (or a capture ending) switches the panels' profilers
        off too. Refused with EVAL_GAME_NOT_READY (sub_code
        GAME_NOT_READY_BREAK) while the game is paused at a debugger break.
  - profiler_stop()
        Turn the game-side profilers off. Captured data stays readable.
  - profiler_status()
        Whether a capture is running, its duration and frame counts, plus:
        dropped_frames (frames claiming impossible script time), truncated,
        game_exited, scripts_interrupted (something else, such as the
        editor's Profiler panel, switched the script profiler off mid-
        capture), start_marker_lost (streams whose start answer from the game
        never came, so a few frames from before the start may be included)
        and, while the game sits at a debugger break, game_paused
        {sub_code, message}: no frames arrive until it resumes.
  - profiler_get(top_n=20, sort_by="self", last_frames=0, per_frame=False,
                 per_frame_offset=0, per_frame_limit=500,
                 custom_monitors_offset=0)
        Aggregate the capture (while running or after stop), with the
        profiler_status fields: frame_times (frame/process/physics/script
        stats: count, avg, min, p50, p90, p99, max, in ms), functions (the
        top_n, max 200, script functions by "self", "total" or "calls", with
        totals, per-frame averages and medians), servers (ms per frame per
        server step), visual (render cpu_ms/gpu_ms stats and the 200 most
        expensive passes and categories), monitors and custom_monitors (stats
        plus last value; custom monitor IDs stay apart from built-in names;
        200 custom monitors per reply in name order, paged by
        custom_monitors_offset with custom_monitors_page.next_offset),
        hardware, and frame_cap (source=game for settings sampled at capture
        start, or editor fallback read at profiler_get when the game helper
        did not reply; capped=true
        when frames sat at the vsync interval; max_fps never counts in
        capped, as frame time excludes its delay). fps_limited separately
        indicates observed median FPS near max_fps (null without measured
        FPS monitors; a heuristic, not proof of the limiting cause).
        Functions, servers, render passes and monitors cover the whole
        capture; last_frames=N limits frame_times, visual times and per-frame
        rows to the newest N frames of each stream. per_frame=True adds
        rows grouped by stream, scripts first and visual second. Each
        stream has its own frame counter. A live page with requires_stop
        means more rows exist. Stop the capture, read again from offset 0,
        then follow per_frame_page.next_offset using the same last_frames
        and per_frame_limit (max 2000)."""


def register_game_tools(mcp: FastMCP) -> None:
    register_manage_tool(
        mcp,
        tool_name="game_manage",
        description=_DESCRIPTION,
        ops={
            "get_scene_tree": game_handlers.game_get_scene_tree,
            "get_node_info": game_handlers.game_get_node_info,
            "get_ui_elements": game_handlers.game_get_ui_elements,
            "suspend": game_handlers.game_suspend,
            "resume": game_handlers.game_resume,
            "next_frame": game_handlers.game_next_frame,
            "debug_status": game_handlers.game_debug_status,
            "input_key": game_handlers.game_input_key,
            "type_text": game_handlers.game_type_text,
            "input_mouse": game_handlers.game_input_mouse,
            "input_gamepad": game_handlers.game_input_gamepad,
            "input_action": game_handlers.game_input_action,
            "input_sequence": game_handlers.game_input_sequence,
            "input_state": game_handlers.game_input_state,
            "profiler_start": game_handlers.game_profiler_start,
            "profiler_stop": game_handlers.game_profiler_stop,
            "profiler_status": game_handlers.game_profiler_status,
            "profiler_get": game_handlers.game_profiler_get,
        },
        read_resource_forms={
            "get_scene_tree": None,
            "get_node_info": None,
            "get_ui_elements": None,
            "suspend": None,
            "resume": None,
            "next_frame": None,
            "debug_status": None,
            "input_key": None,
            "type_text": None,
            "input_mouse": None,
            "input_gamepad": None,
            "input_action": None,
            "input_sequence": None,
            "input_state": None,
            "profiler_start": None,
            "profiler_stop": None,
            "profiler_status": None,
            "profiler_get": None,
        },
    )
