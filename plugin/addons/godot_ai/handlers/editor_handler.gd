@tool
extends "res://addons/godot_ai/handlers/command_handler.gd"

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const Telemetry := preload("res://addons/godot_ai/telemetry.gd")
const PluginReload := preload("res://addons/godot_ai/utils/plugin_reload.gd")
const VisionRoutingScript := preload("res://addons/godot_ai/vision_routing.gd")
const MAX_CINEMATIC_DIMENSION := 4096
## Node3DEditorViewport::GIZMO_GRID_LAYER and GIZMO_EDIT_LAYER, the same
## render layers used by the native per-viewport View Grid and View Gizmos controls.
const _GRID_MASK := 1 << 25
const _GIZMOS_MASK := 1 << 26
const _ORTHOGRAPHIC_ANGLES := {
	"top": Vector2(90.0, 0.0),
	"bottom": Vector2(-90.0, 0.0),
	"front": Vector2(0.0, 0.0),
	"back": Vector2(0.0, 180.0),
	"left": Vector2(0.0, 270.0),
	"right": Vector2(0.0, 90.0),
}
const _ORTHOGRAPHIC_HEADINGS := {
	0.0: Vector2(0.0, 1.0),
	90.0: Vector2(1.0, 0.0),
	180.0: Vector2(0.0, -1.0),
	270.0: Vector2(-1.0, 0.0),
}

## Handles editor state, selection, log, screenshot, and performance commands.

var _log_buffer: McpLogBuffer
var _connection: McpConnection
var _debugger_plugin: McpDebuggerPlugin
var _game_log_buffer: McpGameLogBuffer
var _editor_log_buffer: McpEditorLogBuffer
var _debugger_errors_root: Node
var _surfaced_error_tracker
var _vision_routing: VisionRoutingScript = null


func _init(log_buffer: McpLogBuffer, connection: McpConnection = null, debugger_plugin: McpDebuggerPlugin = null, game_log_buffer: McpGameLogBuffer = null, editor_log_buffer: McpEditorLogBuffer = null, debugger_errors_root: Node = null, surfaced_error_tracker = null, vision_routing: VisionRoutingScript = null) -> void:
	_log_buffer = log_buffer
	_connection = connection
	_debugger_plugin = debugger_plugin
	_game_log_buffer = game_log_buffer
	_editor_log_buffer = editor_log_buffer
	_debugger_errors_root = debugger_errors_root
	_surfaced_error_tracker = surfaced_error_tracker
	_vision_routing = vision_routing
	if _surfaced_error_tracker == null:
		_surfaced_error_tracker = McpSurfacedErrorTracker.new(_editor_log_buffer, _game_log_buffer, _debugger_errors_root)


func get_editor_state(_params: Dictionary) -> Dictionary:
	var scene_root := EditorInterface.get_edited_scene_root()
	var game_status := _current_game_status()
	var data := {
		"godot_version": Engine.get_version_info().get("string", "unknown"),
		"project_name": ProjectSettings.get_setting("application/config/name", ""),
		"current_scene": scene_root.scene_file_path if scene_root else "",
		"is_playing": EditorInterface.is_playing_scene(),
		"readiness": McpConnection.get_readiness(),
		## True once the game subprocess autoload has beaconed mcp:hello;
		## false between Play→Stop cycles. Lets capture-source=game callers
		## poll for a real ready signal instead of guessing with sleep().
		"game_capture_ready": _debugger_plugin != null and _debugger_plugin.is_game_capture_ready(),
		"game_status": game_status,
		"helper_live": bool(game_status.get("helper_live", false)),
		"session_active": bool(game_status.get("session_active", false)),
	}
	return {"data": data}


func get_selection(_params: Dictionary) -> Dictionary:
	var scene_root := EditorInterface.get_edited_scene_root()
	var selected := EditorInterface.get_selection().get_selected_nodes()
	var paths: Array[String] = []
	for node in selected:
		paths.append(McpScenePath.from_node(node, scene_root))
	return {"data": {"selected_paths": paths, "count": paths.size()}}


const VALID_LOG_SOURCES := ["plugin", "game", "editor", "all"]

## Deferred budget for the `input_sequence` game op. Unlike the one-shot game
## ops (covered by game_command's 15s entry), it drives the game forward one
## frame per step, so the reply legitimately takes seconds. The game side caps
## the sequence length (GameHelper.MAX_SEQUENCE_FRAMES) well inside this; the
## budget is the backstop for a frozen game loop, mirroring take_screenshot.
const INPUT_SEQUENCE_TIMEOUT_SEC := 30.0


func get_logs(params: Dictionary) -> Dictionary:
	## Coerce defensively — MCP clients can send JSON numbers as floats or
	## stray `null` values that would otherwise fail the typed locals
	## before we ever reach the INVALID_PARAMS return below.
	var count: int = maxi(0, int(params.get("count", 50)))
	var offset: int = maxi(0, int(params.get("offset", 0)))
	var source: String = str(params.get("source", "plugin"))
	var include_details: bool = bool(params.get("include_details", false))
	var has_since_cursor := params.has("since_cursor") and params.get("since_cursor") != null
	var since_cursor: int = maxi(0, int(params.get("since_cursor", 0)))
	var since_run_id := "" if params.get("since_run_id", null) == null else str(params.get("since_run_id", ""))
	if not source in VALID_LOG_SOURCES:
		return ErrorCodes.make(
			ErrorCodes.VALUE_OUT_OF_RANGE,
			"Invalid source '%s' — use 'plugin', 'game', 'editor', or 'all'" % source,
		)

	match source:
		"plugin":
			return _get_plugin_logs(count, offset)
		"game":
			return _get_game_logs(count, offset, include_details, since_run_id)
		"editor":
			return _get_editor_logs(count, offset, include_details, has_since_cursor, since_cursor)
		"all":
			return _get_all_logs(count, offset, include_details)
	return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Unreachable")


func _current_game_status() -> Dictionary:
	if _debugger_plugin == null:
		return McpDebuggerPlugin.with_liveness_flags({
			"status": "stopped",
			"active": false,
			"ready": false,
			"helper_expected": true,
		})
	return _debugger_plugin.get_game_status()


func _get_plugin_logs(count: int, offset: int) -> Dictionary:
	var all_lines := _log_buffer.get_recent(_log_buffer.total_count())
	var page: Array[Dictionary] = []
	var stop := mini(all_lines.size(), offset + count)
	for i in range(mini(offset, all_lines.size()), stop):
		page.append({"source": "plugin", "level": "info", "text": all_lines[i]})
	return {
		"data": {
			"source": "plugin",
			"lines": page,
			"total_count": all_lines.size(),
			"returned_count": page.size(),
			"offset": offset,
		}
	}


func _get_game_logs(count: int, offset: int, include_details: bool, since_run_id: String = "") -> Dictionary:
	var game_status := _current_game_status()
	var helper_live := bool(game_status.get("helper_live", false))
	var session_active := bool(game_status.get("session_active", false))
	if _game_log_buffer == null:
		return {
			"data": {
				"source": "game",
				"lines": [],
				"total_count": 0,
				"returned_count": 0,
				"offset": offset,
				"run_id": "",
				"current_run_id": "",
				"is_running": session_active,
				"helper_live": helper_live,
				"session_active": session_active,
				"game_status": game_status,
				"dropped_count": 0,
				"stale_run_id": false,
			}
		}
	var current_run_id := _game_log_buffer.run_id()
	var target_run_id := since_run_id if not since_run_id.is_empty() else current_run_id
	var stale_run_id := not since_run_id.is_empty() and since_run_id != current_run_id
	var run_page := _game_log_buffer.get_run_page(target_run_id, offset, count)
	var page := _entries_for_response(run_page.get("entries", []), include_details)
	var data := {
		"source": "game",
		"lines": page,
		"total_count": int(run_page.get("total_count", 0)),
		"returned_count": page.size(),
		"offset": offset,
		"run_id": target_run_id,
		"current_run_id": current_run_id,
		"is_running": session_active,
		"helper_live": helper_live,
		"session_active": session_active,
		"game_status": game_status,
		"dropped_count": _game_log_buffer.dropped_count(),
		"stale_run_id": stale_run_id,
	}
	_merge_editor_errors_hint(data, game_status)
	return {"data": data}


## #641: boot-time parse errors happen while autoload scripts compile — before
## the game helper's logger attaches via OS.add_logger — so they can NEVER
## appear in the game buffer. They surface only through the editor scope
## (Errors-tab rows + editor logger). Cross-reference them here so an
## empty/clean game log is not mistaken for a clean launch.
func _merge_editor_errors_hint(data: Dictionary, game_status: Dictionary) -> void:
	if _debugger_plugin == null:
		return
	## A since_run_id read of a prior run must not carry the CURRENT run's
	## editor errors — the hint interprets the run being read.
	if bool(data.get("stale_run_id", false)):
		return
	## run_token == 0 means no tracked run ever started this session; the
	## run-start cursor would be 0 and every retained editor error would be
	## misattributed to "this run".
	if int(game_status.get("run_token", 0)) <= 0:
		return
	## One-shot read — force the scan so rows that landed after the last
	## gated scan (and before the deferred timers fire) make the FIRST
	## logs_read(source='game') response, not just a later one.
	var errors_info: Dictionary = _debugger_plugin.recent_editor_errors_since(
		int(game_status.get("editor_log_cursor", 0)), true)
	if str(errors_info.get("scope", "none")) != "run":
		return
	var errors: Array = errors_info.get("errors", [])
	if errors.is_empty():
		return
	data["editor_errors_count"] = errors.size()
	data["editor_errors_hint"] = (
		"%d editor-side error%s from this run (first: %s) missing from the game log — boot-time parse/load errors occur before the game helper's logger attaches. Read logs_read(source='editor', include_details=true)."
		% [errors.size(), "s" if errors.size() != 1 else "", _format_editor_error_summary(errors[0])]
	)


func _format_editor_error_summary(entry: Dictionary) -> String:
	return McpSurfacedErrorTracker.format_editor_error_summary(entry)


func _get_editor_logs(count: int, offset: int, include_details: bool, has_since_cursor: bool = false, since_cursor: int = 0) -> Dictionary:
	## Editor-process script errors (parse errors, @tool runtime errors,
	## EditorPlugin errors, push_error/push_warning). Captured by
	## editor_logger.gd via OS.add_logger on every v4-supported engine. During
	## partial initialization the buffer can still be null. Godot also sends GDScript reload
	## warnings/errors straight to the Debugger dock's Errors tab; those do
	## not flow through OS.add_logger, so merge the visible tree rows here.
	if has_since_cursor:
		return _get_editor_logs_since(count, since_cursor, include_details)
	var all_entries := _collect_editor_log_entries()
	var page := _entries_for_response(_slice_entries(all_entries, offset, count), include_details)
	var appended_total := _editor_log_buffer.appended_total() if _editor_log_buffer != null else 0
	return {
		"data": {
			"source": "editor",
			"lines": page,
			"total_count": all_entries.size(),
			"returned_count": page.size(),
			"offset": offset,
			"dropped_count": _editor_log_buffer.dropped_count() if _editor_log_buffer != null else 0,
			"next_cursor": appended_total,
			"appended_total": appended_total,
		}
	}


func _get_editor_logs_since(count: int, since_cursor: int, include_details: bool) -> Dictionary:
	## Cursor reads are defined over the monotonic editor logger ring only.
	## Visible Debugger Errors-tab rows are live UI state, not ring entries,
	## so regular offset reads still merge them while since_cursor polling
	## reports only Logger-backed entries.
	var captured := {
		"cursor": since_cursor,
		"oldest_cursor": 0,
		"next_cursor": 0,
		"appended_total": 0,
		"truncated": false,
		"has_more": false,
		"entries": [],
	}
	var dropped := 0
	if _editor_log_buffer != null:
		captured = _editor_log_buffer.get_since(since_cursor, count)
		dropped = _editor_log_buffer.dropped_count()
	var page := _entries_for_response(captured.get("entries", []), include_details)
	return {
		"data": {
			"source": "editor",
			"lines": page,
			"total_count": int(captured.get("appended_total", 0)),
			"returned_count": page.size(),
			"offset": 0,
			"dropped_count": dropped,
			"cursor": int(captured.get("cursor", since_cursor)),
			"oldest_cursor": int(captured.get("oldest_cursor", 0)),
			"next_cursor": int(captured.get("next_cursor", 0)),
			"appended_total": int(captured.get("appended_total", 0)),
			"truncated": bool(captured.get("truncated", false)),
			"has_more": bool(captured.get("has_more", false)),
		}
	}


func _get_all_logs(count: int, offset: int, include_details: bool) -> Dictionary:
	## Plugin lines have no timestamp, so we can't merge chronologically.
	## Concatenate plugin → editor → game and apply the offset/count window
	## over the combined list. The per-line `source` field tells callers
	## where each entry came from. Editor goes between plugin and game so
	## script errors stay grouped near the plugin recv/send traffic that
	## triggered them, with game runtime logs at the end.
	var combined: Array[Dictionary] = []
	for line in _log_buffer.get_recent(_log_buffer.total_count()):
		combined.append({"source": "plugin", "level": "info", "text": line})
	for entry in _collect_editor_log_entries():
		combined.append(entry)
	var run_id := ""
	var current_run_id := ""
	var dropped := 0
	if _game_log_buffer != null:
		run_id = _game_log_buffer.run_id()
		current_run_id = run_id
		dropped = _game_log_buffer.dropped_count()
		var run_page := _game_log_buffer.get_run_page(run_id, 0, McpGameLogBuffer.MAX_LINES)
		for entry in run_page.get("entries", []):
			combined.append(entry)
	var stop := mini(combined.size(), offset + count)
	var page: Array[Dictionary] = []
	for i in range(mini(offset, combined.size()), stop):
		page.append(combined[i])
	page = _entries_for_response(page, include_details)
	if _editor_log_buffer != null:
		dropped += _editor_log_buffer.dropped_count()
	var game_status := _current_game_status()
	return {
		"data": {
			"source": "all",
			"lines": page,
			"total_count": combined.size(),
			"returned_count": page.size(),
			"offset": offset,
			"run_id": run_id,
			"current_run_id": current_run_id,
			"is_running": bool(game_status.get("session_active", false)),
			"helper_live": bool(game_status.get("helper_live", false)),
			"session_active": bool(game_status.get("session_active", false)),
			"game_status": game_status,
			"dropped_count": dropped,
		}
	}


func _entries_for_response(entries: Array[Dictionary], include_details: bool) -> Array[Dictionary]:
	## Compact responses only drop the top-level "details" key, so a shallow
	## copy is enough; the deep copy is reserved for the opt-in details path
	## where nested dicts leave the buffer.
	var out: Array[Dictionary] = []
	for entry in entries:
		if include_details:
			out.append(entry.duplicate(true))
		else:
			var copy: Dictionary = entry.duplicate(false)
			copy.erase("details")
			out.append(copy)
	return out


func _collect_editor_log_entries() -> Array[Dictionary]:
	return _surfaced_error_tracker.collect_editor_log_entries()


static func _slice_entries(entries: Array[Dictionary], offset: int, count: int) -> Array[Dictionary]:
	var page: Array[Dictionary] = []
	var stop := mini(entries.size(), offset + count)
	for i in range(mini(offset, entries.size()), stop):
		page.append(entries[i])
	return page


## Map of human-readable monitor names to Performance.Monitor enum values.
const MONITORS := {
	"time/fps": Performance.TIME_FPS,
	"time/process": Performance.TIME_PROCESS,
	"time/physics_process": Performance.TIME_PHYSICS_PROCESS,
	"time/navigation_process": Performance.TIME_NAVIGATION_PROCESS,
	"memory/static": Performance.MEMORY_STATIC,
	"memory/static_max": Performance.MEMORY_STATIC_MAX,
	"memory/message_buffer_max": Performance.MEMORY_MESSAGE_BUFFER_MAX,
	"object/count": Performance.OBJECT_COUNT,
	"object/resource_count": Performance.OBJECT_RESOURCE_COUNT,
	"object/node_count": Performance.OBJECT_NODE_COUNT,
	"object/orphan_node_count": Performance.OBJECT_ORPHAN_NODE_COUNT,
	"render/total_objects_in_frame": Performance.RENDER_TOTAL_OBJECTS_IN_FRAME,
	"render/total_primitives_in_frame": Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME,
	"render/total_draw_calls_in_frame": Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME,
	"render/video_mem_used": Performance.RENDER_VIDEO_MEM_USED,
	"physics_2d/active_objects": Performance.PHYSICS_2D_ACTIVE_OBJECTS,
	"physics_2d/collision_pairs": Performance.PHYSICS_2D_COLLISION_PAIRS,
	"physics_2d/island_count": Performance.PHYSICS_2D_ISLAND_COUNT,
	"physics_3d/active_objects": Performance.PHYSICS_3D_ACTIVE_OBJECTS,
	"physics_3d/collision_pairs": Performance.PHYSICS_3D_COLLISION_PAIRS,
	"physics_3d/island_count": Performance.PHYSICS_3D_ISLAND_COUNT,
	"navigation/active_maps": Performance.NAVIGATION_ACTIVE_MAPS,
	"navigation/region_count": Performance.NAVIGATION_REGION_COUNT,
	"navigation/agent_count": Performance.NAVIGATION_AGENT_COUNT,
	"navigation/link_count": Performance.NAVIGATION_LINK_COUNT,
	"navigation/polygon_count": Performance.NAVIGATION_POLYGON_COUNT,
	"navigation/edge_count": Performance.NAVIGATION_EDGE_COUNT,
	"navigation/edge_merge_count": Performance.NAVIGATION_EDGE_MERGE_COUNT,
	"navigation/edge_connection_count": Performance.NAVIGATION_EDGE_CONNECTION_COUNT,
	"navigation/edge_free_count": Performance.NAVIGATION_EDGE_FREE_COUNT,
}


## Compute coverage angles from the target's AABB geometry.
## Returns an establishing perspective shot (faces the longest ground axis)
## and an orthographic top-down for spatial layout. The AI iterates from
## there with explicit elevation/azimuth/fov for closeups and detail shots.
func _compute_coverage_angles(aabb: AABB) -> Array[Dictionary]:
	var size := aabb.size
	var ground_x := maxf(size.x, 0.01)
	var ground_z := maxf(size.z, 0.01)

	## Face the longest ground axis — establishing shot shows maximum extent
	var estab_azimuth: float
	if ground_x >= ground_z:
		estab_azimuth = 0.0     # face along Z, showing X width
	else:
		estab_azimuth = 90.0    # face along X, showing Z width

	## FOV: wider for spread-out subjects, narrower for compact ones
	var ground_ratio := maxf(ground_x, ground_z) / minf(ground_x, ground_z)
	var estab_fov := clampf(40.0 + ground_ratio * 5.0, 45.0, 65.0)

	return [
		{"label": "establishing", "elevation": 25.0, "azimuth": estab_azimuth + 20.0,
			"fov": estab_fov, "ortho": false, "padding": 1.8},
		{"label": "top", "elevation": 90.0, "azimuth": 0.0,
			"fov": 0.0, "ortho": true},
	]


func take_screenshot(params: Dictionary) -> Dictionary:
	var source: Variant = params.get("source", "viewport")
	if not source is String:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "source must be a string")
	var view_target: Variant = params.get("view_target", "")
	var request_id: String = params.get("_request_id", "")
	if (source == "viewport_2d" and view_target is String
			and not view_target.is_empty() and not request_id.is_empty() and _connection != null):
		var root := EditorInterface.get_edited_scene_root()
		_capture_targeted_2d_after_redraws(params, request_id, root.get_instance_id() if root != null else 0)
		## One ledger entry covers the redraw and any optional vision worker,
		## inside the server's 15-second editor screenshot timeout.
		return {"_deferred": true, "_deferred_timeout_ms": 13000}
	return _route_screenshot(params)


func _capture_targeted_2d_after_redraws(params: Dictionary, request_id: String, scene_id: int) -> void:
	var tree := Engine.get_main_loop() as SceneTree
	var work := ScriptWork.begin("take_screenshot")
	## Idle timers run after the deferred CanvasItem redraws and transform
	## notifications. Wait before changing the viewport so its temporary
	## transform is always restored within the same frame.
	await tree.create_timer(0.0).timeout
	_finish_targeted_2d_screenshot(params, request_id, scene_id)
	ScriptWork.finish(work)


func _finish_targeted_2d_screenshot(params: Dictionary, request_id: String, scene_id: int) -> void:
	if (not is_instance_valid(_connection) or _connection.dispatcher == null
			or not _connection.dispatcher.has_pending_deferred_response(request_id)):
		return
	var root := EditorInterface.get_edited_scene_root()
	if (root.get_instance_id() if root != null else 0) != scene_id:
		_connection.send_deferred_response(request_id, ErrorCodes.make(
			ErrorCodes.EDITED_SCENE_MISMATCH, "Edited scene changed before the 2D screenshot; retry on the intended scene"))
		return
	var result := _route_screenshot(params)
	if not result.get("_deferred", false):
		_connection.send_deferred_response(request_id, result)


func _route_screenshot(params: Dictionary) -> Dictionary:
	## Vision Routing hook: when enabled, the capture is described by the
	## configured vision provider on a worker thread and the text description
	## is returned instead of the raw image (see vision_routing.gd). Off, no
	## key, or non-image results keep the original behavior. The single source
	## of truth for the `match source:` dispatch lives in _take_screenshot_impl
	## (pinned by tests/unit/test_docs_screenshot_sources.py).
	if _vision_routing != null and _vision_routing.is_routing_enabled():
		return _vision_routing.route_editor_screenshot(params, Callable(self, "_take_screenshot_impl"), _connection)
	return _take_screenshot_impl(params)


func get_viewport_overlays(_params: Dictionary) -> Dictionary:
	var overlays := _read_viewport_overlays(EditorInterface.get_editor_viewport_3d())
	return overlays if overlays.has("error") else {"data": overlays}


static func _read_viewport_overlays(viewport: SubViewport) -> Dictionary:
	var pane := _find_editor_ancestor(viewport, &"Node3DEditorViewport")
	var editor := _find_editor_ancestor(pane, &"Node3DEditor")
	var settings := EditorInterface.get_editor_settings()
	if pane == null or editor == null or settings == null:
		return _viewport_overlays_unavailable("3D viewport overlay controls are unavailable")
	## The native check items share these Shortcut resources even when their
	## labels are translated or the user has customized the key bindings.
	var overlays := _find_viewport_overlay_checks(pane, {
		"show_grid": settings.get_shortcut("spatial_editor/view_grid_lines"),
		"show_gizmos": settings.get_shortcut("spatial_editor/view_gizmos"),
	})
	overlays.merge(_find_viewport_overlay_checks(editor, {
		"global_grid_enabled": settings.get_shortcut("spatial_editor/view_grid"),
	}))
	if overlays.size() != 3:
		return _viewport_overlays_unavailable("Could not identify the native 3D viewport overlay controls")
	return overlays


static func _find_viewport_overlay_checks(root: Node, shortcuts: Dictionary) -> Dictionary:
	var checks := {}
	for node in root.find_children("*", "MenuButton", true, false):
		var popup := (node as MenuButton).get_popup()
		for index in popup.item_count:
			if not popup.is_item_checkable(index):
				continue
			var shortcut := popup.get_item_shortcut(index)
			if shortcut == null:
				continue
			for key in shortcuts:
				if shortcut == shortcuts[key]:
					if checks.has(key):
						return {}
					checks[key] = popup.is_item_checked(index)
	return checks


static func _viewport_overlays_unavailable(message: String, hint := "") -> Dictionary:
	return ErrorCodes.make_not_ready(ErrorCodes.SUB_EDITOR_VIEWPORT_UNAVAILABLE, message, false, hint)


static func _prepare_viewport_overlays(viewport: SubViewport, params: Dictionary) -> Dictionary:
	var overlays := _read_viewport_overlays(viewport)
	if overlays.has("error"):
		return overlays
	var camera := viewport.get_camera_3d()
	if camera == null or camera.get_parent() != viewport or not camera.get_camera_rid().is_valid():
		return _viewport_overlays_unavailable("No editor camera for 3D viewport overlay overrides")
	if _is_viewport_camera_preview(viewport, camera):
		return _viewport_overlays_unavailable(
			"Exit Camera Preview or Cinematic Preview in the 3D viewport before overriding screenshot overlays")
	if _viewport_overlay_mask(camera.cull_mask, overlays) != camera.cull_mask:
		return _viewport_overlays_unavailable("3D viewport overlay controls do not match the editor camera layers")
	if params.get("show_grid", false) and not overlays.global_grid_enabled:
		return _viewport_overlays_unavailable("The global 3D editor grid is disabled",
			"Enable View Grid in the main 3D editor toolbar, then retry with show_grid=true.")
	overlays.show_grid = params.get("show_grid", overlays.show_grid)
	overlays.show_gizmos = params.get("show_gizmos", overlays.show_gizmos)
	return overlays


static func _viewport_overlay_mask(saved_mask: int, overlays: Dictionary) -> int:
	return ((saved_mask & ~(_GRID_MASK | _GIZMOS_MASK))
		| (_GRID_MASK if overlays.show_grid else 0) | (_GIZMOS_MASK if overlays.show_gizmos else 0))


func _take_screenshot_impl(params: Dictionary) -> Dictionary:
	var override_overlays := params.has("show_grid") or params.has("show_gizmos")
	if override_overlays:
		for flag in ["show_grid", "show_gizmos", "coverage"]:
			if params.has(flag) and not params[flag] is bool:
				return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "%s must be a boolean" % flag)
		var requested_source: Variant = params.get("source", "viewport")
		if not requested_source is String:
			return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "source must be a string")
		if requested_source != "viewport" or params.get("coverage", false):
			return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
				"show_grid and show_gizmos require source='viewport' and coverage=false")
	var output_error := _screenshot_output_error(params)
	if not output_error.is_empty():
		return output_error
	var orthographic := _orthographic_request(params)
	if orthographic.has("error"):
		return orthographic
	var source: String = params.get("source", "viewport")
	var max_resolution: int = params.get("max_resolution", 0)
	if not params.get("view_target", "") is String:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "view_target must be a node path string")
	var view_target: String = params.get("view_target", "")
	var coverage: bool = params.get("coverage", false)
	var custom_elevation = params.get("elevation", null)
	var custom_azimuth = params.get("azimuth", null)
	var custom_fov = params.get("fov", null)
	var render_mode := ""
	if params.has("render_mode"):
		if not params.render_mode is String:
			return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "render_mode must be a string")
		render_mode = params.render_mode
		if render_mode not in ["normal", "unshaded"]:
			return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "Invalid render_mode '%s'; use 'normal' or 'unshaded'" % render_mode)
		if source != "viewport" or coverage:
			return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "render_mode requires source='viewport' and coverage=false")

	var viewport: SubViewport
	var overlays := {}
	match source:
		"viewport":
			viewport = EditorInterface.get_editor_viewport_3d()
			if viewport == null:
				return ErrorCodes.make_not_ready(
					ErrorCodes.SUB_EDITOR_VIEWPORT_UNAVAILABLE,
					"No 3D viewport available", false)
			## The 3D viewport's texture is empty when the edited scene
			## has no Node3D content (2D-only scene, or no scene open),
			## and the empty-image guard further down used to surface
			## that as INTERNAL_ERROR — leaving callers with no signal
			## that the failure was caller-side. Reject up front with a
			## structured hint so the LLM can pick a sensible next step
			## (open a 3D scene, switch to source="cinematic", etc.).
			var precheck := viewport_screenshot_precheck(EditorInterface.get_edited_scene_root())
			if precheck.has("error"):
				return precheck
			if override_overlays:
				overlays = _prepare_viewport_overlays(viewport, params)
				if overlays.has("error"):
					return overlays
		"game":
			if not EditorInterface.is_playing_scene():
				## Same editor state as game_eval/game_command's gate below —
				## same EDITOR_NOT_READY shape, not INVALID_PARAMS (the params
				## were fine; the editor just isn't in the required state).
				return ErrorCodes.make_not_ready(
					ErrorCodes.SUB_EDITOR_GAME_NOT_RUNNING,
					"Game is not running — start the project first", false,
					"Use source='viewport' for the editor viewport, or start the game with project_run and retry.")
			## The game is always a separate OS process (embedded mode just
			## reparents its window into the editor). Reach the framebuffer
			## via the debugger channel: the `_mcp_game_helper` autoload
			## inside the game process replies with a PNG, and
			## McpDebuggerPlugin pushes the response back through our
			## WebSocket with the same request_id via McpConnection.send_deferred_response.
			if _debugger_plugin == null or _connection == null:
				return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Debugger bridge unavailable — plugin may not be fully initialised")
			var request_id: String = params.get("_request_id", "")
			if request_id.is_empty():
				return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Missing request_id — cannot correlate deferred response")
			_debugger_plugin.request_game_screenshot(request_id, max_resolution, _connection)
			return McpDispatcher.DEFERRED_RESPONSE
		"cinematic":
			return _take_cinematic_screenshot(max_resolution, params)
		"viewport_2d":
			if coverage or custom_elevation != null or custom_azimuth != null or custom_fov != null:
				return ErrorCodes.make(
					ErrorCodes.INVALID_PARAMS,
					"coverage, elevation, azimuth, and fov are not supported with source='viewport_2d'"
				)
			return _take_viewport_2d_screenshot(view_target, max_resolution)
		_:
			return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "Invalid source '%s' — use 'viewport', 'viewport_2d', 'cinematic', or 'game'" % source)

	## Handle view_target: temporarily reposition the editor's own camera to
	## frame one or more target nodes, force a render, capture, then restore.
	if not view_target.is_empty() and source == "viewport":
		var _scene_check := McpNodeValidator.require_scene_or_error()
		if _scene_check.has("error"):
			return _scene_check
		var scene_root: Node = _scene_check.scene_root

		## Parse comma-separated paths, deduplicate
		var raw_paths := view_target.split(",")
		var seen := {}
		var unique_paths: Array[String] = []
		for rp in raw_paths:
			var p := rp.strip_edges()
			if not p.is_empty() and not seen.has(p):
				seen[p] = true
				unique_paths.append(p)

		## Resolve each path, collect valid Node3D targets
		var targets: Array[Node3D] = []
		var not_found: Array[String] = []
		for p in unique_paths:
			var node := McpScenePath.resolve(p, scene_root)
			if node == null:
				not_found.append(p)
			elif not node is Node3D:
				not_found.append(p)
			elif not orthographic.is_empty() and node != scene_root and not scene_root.is_ancestor_of(node):
				not_found.append(p)
			else:
				targets.append(node as Node3D)

		if targets.is_empty():
			return ErrorCodes.make(ErrorCodes.NODE_NOT_FOUND, "No valid Node3D targets found: %s" % ", ".join(not_found))

		var cam := viewport.get_camera_3d()
		if cam == null:
			return ErrorCodes.make_not_ready(
				ErrorCodes.SUB_EDITOR_VIEWPORT_UNAVAILABLE,
				"No camera in 3D viewport", false)
		if not orthographic.is_empty() and _is_viewport_camera_preview(viewport, cam):
			return ErrorCodes.make_not_ready(
				ErrorCodes.SUB_EDITOR_VIEWPORT_UNAVAILABLE,
				"Exit Camera Preview or Cinematic Preview in the 3D viewport before taking an orthographic screenshot", false)

		## Merge AABBs from all targets
		var combined_aabb := _get_visual_aabb(targets[0])
		for i in range(1, targets.size()):
			combined_aabb = combined_aabb.merge(_get_visual_aabb(targets[i]))

		var cam_rid := cam.get_camera_rid()
		var saved_xform := cam.global_transform
		var saved_fov := cam.fov
		var saved_near := cam.near
		var saved_far := cam.far

		## --- Coverage path: multi-angle sweep ---
		if coverage:
			var images: Array[Dictionary] = []
			var angles := _compute_coverage_angles(combined_aabb)
			for preset in angles:
				if preset.get("ortho", false):
					## Orthographic top-down view
					var ortho_size := combined_aabb.size.length() * 1.8
					var cam_height := maxf(combined_aabb.size.length() * 3.0, 10.0)
					var center := combined_aabb.get_center()
					var xform := Transform3D(Basis.IDENTITY, center + Vector3.UP * cam_height)
					xform = xform.looking_at(center, Vector3.FORWARD)
					RenderingServer.camera_set_orthogonal(cam_rid, ortho_size, saved_near, maxf(saved_far, cam_height * 2.0))
					RenderingServer.camera_set_transform(cam_rid, xform)
				else:
					## Perspective view — padding per preset (wide for establishing, tight for detail)
					var pad: float = preset.get("padding", 2.5)
					var xform := _frame_transform_for_aabb(combined_aabb, preset.fov, preset.elevation, preset.azimuth, pad)
					RenderingServer.camera_set_perspective(cam_rid, preset.fov, saved_near, saved_far)
					RenderingServer.camera_set_transform(cam_rid, xform)
				RenderingServer.force_draw(false)
				var img := _read_viewport_image(viewport)
				if img != null and not img.is_empty():
					var entry := _finalize_image(img, "viewport", max_resolution, false, McpScreenshotEncode.MAX_PNG_BYTES / angles.size())
					entry.data["label"] = preset.label
					entry.data["elevation"] = preset.elevation
					entry.data["azimuth"] = preset.azimuth
					entry.data["fov"] = preset.fov
					entry.data["ortho"] = preset.get("ortho", false)
					images.append(entry.data)

			_restore_coverage_camera(cam, saved_xform)

			## Consistent with single-shot path: error if no frames rendered
			## (e.g. headless mode where force_draw produces no output).
			if images.is_empty():
				return _empty_image_error(
					"viewport",
					"Coverage sweep rendered no images. The 3D viewport produced no output across any of the preset angles — typically because the editor is in headless mode (force_draw has no rendered output) or the 3D viewport has not drawn a frame yet."
				)

			var aabb_center := combined_aabb.get_center()
			var aabb_size := combined_aabb.size
			var result_data := {
				"source": "viewport",
				"view_target": view_target,
				"view_target_count": targets.size(),
				"coverage": true,
				"images": images,
				"aabb_center": [aabb_center.x, aabb_center.y, aabb_center.z],
				"aabb_size": [aabb_size.x, aabb_size.y, aabb_size.z],
				"aabb_longest_ground_axis": "x" if aabb_size.x >= aabb_size.z else "z",
			}
			if not not_found.is_empty():
				result_data["view_target_not_found"] = not_found
			return {"data": result_data}

		var use_elev: float = orthographic.get("elevation", 25.0 if custom_elevation == null else float(custom_elevation))
		var use_azim: float = orthographic.get("azimuth", 30.0 if custom_azimuth == null else float(custom_azimuth))
		var use_fov: float = saved_fov if custom_fov == null else float(custom_fov)

		var cam_xform: Transform3D
		var capture_fov: Variant = null
		var ortho_frame := {}
		if orthographic.is_empty():
			cam_xform = _frame_transform_for_aabb(combined_aabb, use_fov, use_elev, use_azim)
			if custom_fov != null or cam.projection != Camera3D.PROJECTION_PERSPECTIVE:
				capture_fov = use_fov
		else:
			var texture := viewport.get_texture()
			var texture_size := texture.get_size() if texture != null else Vector2.ZERO
			ortho_frame = _orthographic_frame(combined_aabb, texture_size, cam.keep_aspect, use_elev, use_azim, cam.near, cam.far)
			if ortho_frame.has("error"):
				return ortho_frame
			cam_xform = ortho_frame.transform

		var image := _capture_viewport_image(viewport, render_mode, cam, cam_xform, capture_fov, ortho_frame, overlays)

		if image == null or image.is_empty():
			return _empty_image_error(
				"viewport",
				"Framed viewport rendered an empty image after repositioning the camera onto the view_target. The 3D viewport produced no output — typically headless mode or the 3D viewport has not drawn a frame yet."
			)

		var result := _finalize_image(image, "viewport", max_resolution)
		if not render_mode.is_empty():
			result.data["render_mode"] = render_mode
		if override_overlays:
			result.data["viewport_overlays"] = overlays
		result.data["view_target"] = view_target
		result.data["view_target_count"] = targets.size()
		var aabb_c := combined_aabb.get_center()
		var aabb_s := combined_aabb.size
		result.data["aabb_center"] = [aabb_c.x, aabb_c.y, aabb_c.z]
		result.data["aabb_size"] = [aabb_s.x, aabb_s.y, aabb_s.z]
		result.data["aabb_longest_ground_axis"] = "x" if aabb_s.x >= aabb_s.z else "z"
		if custom_elevation != null or custom_azimuth != null:
			result.data["elevation"] = use_elev
			result.data["azimuth"] = use_azim
		if custom_fov != null:
			result.data["fov"] = use_fov
		if not orthographic.is_empty():
			result.data["orthographic_view"] = orthographic.view
			result.data["orthographic_size"] = ortho_frame.size
		if not not_found.is_empty():
			result.data["view_target_not_found"] = not_found
		return result

	var image := _capture_viewport_image(viewport, render_mode, null, Transform3D.IDENTITY, null, {}, overlays)

	if image == null or image.is_empty():
		return _empty_image_error(
			source,
			"Captured an empty image from %s. The 3D viewport produced no output — typically headless mode or the 3D viewport has not drawn a frame yet." % source
		)

	var result := _finalize_image(image, source, max_resolution)
	if not render_mode.is_empty():
		result.data["render_mode"] = render_mode
	if override_overlays:
		result.data["viewport_overlays"] = overlays
	return result


func _capture_viewport_image(viewport: SubViewport, render_mode: String, cam: Camera3D = null,
		cam_xform := Transform3D.IDENTITY, fov: Variant = null, orthographic: Dictionary = {},
		overlays: Dictionary = {}) -> Image:
	if render_mode.is_empty() and cam == null and overlays.is_empty():
		return _read_viewport_image(viewport)

	var saved_mode := viewport.debug_draw
	var saved_update_mode := viewport.render_target_update_mode
	var saved_xform := Transform3D.IDENTITY
	if cam != null:
		saved_xform = cam.get_camera_transform()
		if not orthographic.is_empty():
			RenderingServer.camera_set_orthogonal(cam.get_camera_rid(), orthographic.size, orthographic.near, orthographic.far)
		elif fov != null:
			RenderingServer.camera_set_perspective(cam.get_camera_rid(), fov, cam.near, cam.far)
		RenderingServer.camera_set_transform(cam.get_camera_rid(), cam_xform)
	if not render_mode.is_empty():
		viewport.debug_draw = Viewport.DEBUG_DRAW_UNSHADED if render_mode == "unshaded" else Viewport.DEBUG_DRAW_DISABLED
	var overlay_camera_rid := RID()
	var saved_cull_mask := 0
	if not overlays.is_empty():
		var overlay_camera := viewport.get_camera_3d()
		overlay_camera_rid = overlay_camera.get_camera_rid()
		saved_cull_mask = overlay_camera.cull_mask
		RenderingServer.camera_set_cull_mask(overlay_camera_rid, _viewport_overlay_mask(saved_cull_mask, overlays))
	# Render even if the user has another editor tab open. Neither draw swaps
	# buffers, and the second replaces the temporary frame before returning.
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	RenderingServer.force_draw(false)
	var image := _read_viewport_image(viewport)
	if cam != null:
		if fov != null or not orthographic.is_empty():
			_restore_viewport_projection(cam)
		RenderingServer.camera_set_transform(cam.get_camera_rid(), saved_xform)
	if not render_mode.is_empty():
		viewport.debug_draw = saved_mode
	if overlay_camera_rid.is_valid():
		RenderingServer.camera_set_cull_mask(overlay_camera_rid, saved_cull_mask)
	RenderingServer.force_draw(false)
	viewport.render_target_update_mode = saved_update_mode
	return image


func _read_viewport_image(viewport: Viewport) -> Image:
	return McpScreenshotEncode.read_viewport_texture(viewport.get_texture())


static func _find_editor_ancestor(node: Node, native_class: StringName) -> Node:
	while node != null and node.get_class() != native_class:
		node = node.get_parent()
	return node


static func _is_viewport_camera_preview(viewport: SubViewport, camera: Camera3D) -> bool:
	var control := _find_editor_ancestor(viewport, &"Node3DEditorViewport")
	if control == null:
		return false
	# Both native preview modes attach their scene camera directly to the
	# renderer and connect this signal, leaving get_camera_3d() unchanged.
	for connection in control.get_incoming_connections():
		var source: Signal = connection.signal
		if source.get_name() == &"property_list_changed" and source.get_object() is Camera3D and source.get_object() != camera:
			return true
	return false


## Put the viewport camera back after a coverage sweep. The sweep switches the
## camera RID between perspective and orthographic, and restoring perspective
## unconditionally left an orthographic or frustum viewport in perspective
## until the editor next pushed its camera (#1319).
func _restore_coverage_camera(cam: Camera3D, xform: Transform3D) -> void:
	_restore_viewport_projection(cam)
	RenderingServer.camera_set_transform(cam.get_camera_rid(), xform)


static func _restore_viewport_projection(cam: Camera3D) -> void:
	var rid := cam.get_camera_rid()
	match cam.projection:
		Camera3D.PROJECTION_ORTHOGONAL:
			RenderingServer.camera_set_orthogonal(rid, cam.size, cam.near, cam.far)
		Camera3D.PROJECTION_FRUSTUM:
			RenderingServer.camera_set_frustum(rid, cam.size, cam.frustum_offset, cam.near, cam.far)
		Camera3D.PROJECTION_PERSPECTIVE:
			RenderingServer.camera_set_perspective(rid, cam.fov, cam.near, cam.far)


## Render the edited scene through its active Camera3D without running the
## game. Mirrors Godot's "Cinematic Preview" display mode but via a
## throwaway SubViewport, so the output has no editor gizmos, selection
## outlines, or grid lines.
static func _screenshot_output_error(params: Dictionary) -> Dictionary:
	var sized := params.has("width") or params.has("height")
	var save_to: Variant = params.get("save_to", "")
	if not save_to is String:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "save_to must be a res:// PNG path string")
	if (sized or not save_to.is_empty()) and params.get("source", "viewport") != "cinematic":
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "width, height and save_to are supported only for source='cinematic'")
	if sized:
		for key in ["width", "height"]:
			if not params.has(key):
				return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Cinematic width and height must be supplied together; missing %s" % key)
			var value: Variant = params[key]
			if not (value is int or value is float):
				return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "%s must be a whole number from 1 to %d" % [key, MAX_CINEMATIC_DIMENSION])
			if not is_finite(float(value)) or value < 1 or value > MAX_CINEMATIC_DIMENSION or float(value) != floorf(float(value)):
				return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "%s must be a whole number from 1 to %d" % [key, MAX_CINEMATIC_DIMENSION])
	if not params.get("overwrite", false) is bool or not params.get("include_image", true) is bool:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "overwrite and include_image must be booleans")
	if save_to.is_empty():
		if params.get("overwrite", false):
			return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "overwrite requires save_to")
		return {}
	var path_error: Variant = McpPathValidator.path_error(save_to, "save_to", true)
	if path_error != null:
		return path_error
	if save_to.get_extension().to_lower() != "png":
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "save_to must end in .png")
	if FileAccess.file_exists(save_to) and not params.get("overwrite", false):
		return ErrorCodes.make(ErrorCodes.INVALID_PARAMS, "Screenshot already exists at %s; pass overwrite=true to replace it" % save_to)
	return {}


func _take_viewport_2d_screenshot(view_target: String, max_resolution: int) -> Dictionary:
	var viewport := EditorInterface.get_editor_viewport_2d()
	if viewport == null:
		return ErrorCodes.make_not_ready(
			ErrorCodes.SUB_EDITOR_VIEWPORT_UNAVAILABLE, "No 2D viewport available", false)
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		return ErrorCodes.make_not_ready(
			ErrorCodes.SUB_EDITOR_NO_SCENE, "No scene open — open a scene first", false,
			"Call scene_open with a scene path (e.g. \"res://main.tscn\") first.")

	var target_path := ""
	var image: Image
	if view_target.is_empty():
		RenderingServer.force_draw(false)
		image = _read_viewport_2d_image(viewport)
	else:
		var framed := _frame_viewport_2d_target(viewport, root, view_target)
		if framed.has("error"):
			return framed
		target_path = framed.path
		image = _capture_framed_2d_image(viewport, framed.transform)
	if image == null or image.is_empty():
		return _empty_image_error(
			"viewport_2d",
			"Captured an empty image from the 2D viewport. The 2D viewport produced no output — typically headless mode or the 2D viewport has not drawn a frame yet."
		)
	var result := _finalize_image(image, "viewport_2d", max_resolution, viewport.use_hdr_2d)
	if not target_path.is_empty():
		result.data["view_target"] = target_path
		result.data["view_target_count"] = 1
	return result


static func _frame_viewport_2d_target(viewport: SubViewport, root: Node, view_target: String) -> Dictionary:
	var path := view_target.strip_edges()
	if path.is_empty() or "," in path or ":" in path:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "view_target requires exactly one 2D node path")
	var node := McpScenePath.resolve(path, root)
	var resolved_path := McpScenePath.from_node(node, root)
	if resolved_path.is_empty():
		return ErrorCodes.make(ErrorCodes.NODE_NOT_FOUND, "view_target '%s' was not found in the edited scene" % path)
	var item := node as CanvasItem
	var rect: Rect2
	if node is Control:
		rect = Rect2(Vector2.ZERO, node.size)
	elif node is Sprite2D and node.texture != null:
		rect = node.get_rect()
	else:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "view_target '%s' must be a Control or a Sprite2D with a texture" % resolved_path)

	var canvas_viewport := item.get_viewport()
	var layer := item.get_canvas_layer_node()
	if layer != null and layer.custom_viewport is Viewport:
		canvas_viewport = layer.custom_viewport
	if canvas_viewport != viewport:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "view_target '%s' belongs to a different render viewport; choose a target rendered in the 2D editor viewport" % resolved_path)
	if not _is_visible_2d_target(item, viewport):
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "view_target '%s' is hidden in the 2D editor viewport" % resolved_path)
	var to_canvas := item.get_global_transform_with_canvas()
	var follow_scale := 1.0
	if layer != null and layer.follow_viewport_enabled and layer.follow_viewport_scale != 1.0:
		var preview: Variant = _editor_previews_2d_canvas_scale()
		if preview == null:
			return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "Cannot determine whether the editor previews the CanvasLayer follow scale for view_target '%s'; choose a target on a layer with follow_viewport_scale=1" % resolved_path)
		# Native viewport rendering applies follow scale about the physical
		# viewport center, or ignores it when Preview Canvas Scale is off.
		to_canvas = viewport.canvas_transform * layer.transform * item.get_global_transform()
		if preview:
			follow_scale = absf(layer.follow_viewport_scale)
	var texture := viewport.get_texture()
	var texture_size := texture.get_size() if texture != null else Vector2.ZERO
	var transform: Variant = _fit_viewport_2d_rect(rect, to_canvas, viewport.get_stretch_transform(), texture_size, follow_scale)
	if transform == null:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "view_target '%s' needs finite nondegenerate 2D bounds and a usable viewport texture size" % resolved_path)
	return {"path": resolved_path, "transform": transform}


static func _is_visible_2d_target(item: CanvasItem, viewport: SubViewport) -> bool:
	if not item.is_visible_in_tree():
		return false
	while item != null:
		if (item.visibility_layer & viewport.canvas_cull_mask) == 0:
			return false
		if item.top_level:
			break
		item = item.get_parent() as CanvasItem
	return true


static func _editor_previews_2d_canvas_scale() -> Variant:
	var shortcut := EditorInterface.get_editor_settings().get_shortcut("canvas_item_editor/preview_canvas_scale")
	if shortcut == null:
		return null
	# The renderer has a setter, but no getter for this editor-wide toggle.
	# Read the menu item by shortcut identity, independent of translated text.
	# Godot 4.8 main screens are docks; the deprecated main screen is not
	# their actual UI root. Base control contains the native 2D menu in both
	# 4.7 and 4.8. Refuse an ambiguous match instead of guessing its state.
	var base := EditorInterface.get_base_control()
	if base == null:
		return null
	var matched_state: Variant = null
	for button: MenuButton in base.find_children("*", "MenuButton", true, false):
		var menu := button.get_popup()
		for index in menu.item_count:
			if menu.get_item_shortcut(index) == shortcut:
				if matched_state != null:
					return null
				matched_state = menu.is_item_checked(index)
	return matched_state


## The renderer applies stretch * global_canvas_transform * canvas * item.
## Fit the rendered corners at unit editor zoom, then put the translation
## back into the global canvas transform's coordinates.
static func _fit_viewport_2d_rect(rect: Rect2, to_canvas: Transform2D, stretch: Transform2D, texture_size: Vector2, follow_scale: float = 1.0) -> Variant:
	if not rect.is_finite() or not rect.has_area() or not texture_size.is_finite() or texture_size.x <= 0.0 or texture_size.y <= 0.0 or not is_finite(follow_scale) or follow_scale <= 0.0:
		return null
	var projected := stretch * to_canvas
	var determinant := projected.determinant()
	var stretch_determinant := stretch.determinant()
	if not projected.is_finite() or not is_finite(determinant) or determinant == 0.0 or not is_finite(stretch_determinant) or stretch_determinant == 0.0:
		return null
	var first := projected * rect.position
	var bounds := Rect2(first, Vector2.ZERO)
	if not first.is_finite():
		return null
	for corner: Vector2 in [Vector2(rect.end.x, rect.position.y), Vector2(rect.position.x, rect.end.y), rect.end]:
		var point := projected * corner
		if not point.is_finite():
			return null
		bounds = bounds.expand(point)
	if not bounds.is_finite() or not bounds.has_area():
		return null
	var zoom := 0.8 * minf(texture_size.x / bounds.size.x, texture_size.y / bounds.size.y) / follow_scale
	var un_stretch := stretch.affine_inverse()
	var center := un_stretch * bounds.get_center()
	var viewport_center := un_stretch * (texture_size * 0.5)
	var framed := Transform2D(Vector2(zoom, 0.0), Vector2(0.0, zoom), viewport_center - center * zoom)
	if not framed.is_finite() or framed.x.x <= 0.0:
		return null
	return framed


func _capture_framed_2d_image(viewport: SubViewport, transform: Transform2D) -> Image:
	var saved_transform := viewport.global_canvas_transform
	var saved_update := viewport.render_target_update_mode
	viewport.global_canvas_transform = transform
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	RenderingServer.force_draw(false)
	var image := _read_viewport_2d_image(viewport)
	viewport.global_canvas_transform = saved_transform
	RenderingServer.force_draw(false)
	viewport.render_target_update_mode = saved_update
	return image


func _read_viewport_2d_image(viewport: SubViewport) -> Image:
	return McpScreenshotEncode.read_viewport_texture(viewport.get_texture())


func _take_cinematic_screenshot(max_resolution: int, params: Dictionary = {}) -> Dictionary:
	var _scene_check := McpNodeValidator.require_scene_or_error()
	if _scene_check.has("error"):
		return _scene_check
	var scene_root: Node = _scene_check.scene_root

	var scene_camera := _find_current_camera_3d(scene_root)
	if scene_camera == null:
		return ErrorCodes.make(
			ErrorCodes.NODE_NOT_FOUND,
			"No current Camera3D in scene — mark a Camera3D as `current` or add one to the scene",
		)

	## Default to a 16:9 HD capture; size is overridden by _finalize_image's
	## `max_resolution` downscale step when requested.
	var render_size := Vector2i(1920, 1080)
	var edit_vp := EditorInterface.get_editor_viewport_3d()
	if edit_vp != null:
		var vs := edit_vp.get_visible_rect().size
		if vs.x >= 1.0 and vs.y >= 1.0:
			render_size = Vector2i(int(vs.x), int(vs.y))
	if params.has("width"):
		render_size = Vector2i(int(params.width), int(params.height))

	var sub_vp := SubViewport.new()
	sub_vp.size = render_size
	sub_vp.own_world_3d = false
	sub_vp.transparent_bg = false
	sub_vp.render_target_update_mode = SubViewport.UPDATE_ONCE

	var cam := Camera3D.new()
	cam.fov = scene_camera.fov
	cam.near = scene_camera.near
	cam.far = scene_camera.far
	cam.projection = scene_camera.projection
	cam.size = scene_camera.size
	cam.frustum_offset = scene_camera.frustum_offset
	cam.h_offset = scene_camera.h_offset
	cam.v_offset = scene_camera.v_offset
	cam.keep_aspect = scene_camera.keep_aspect
	cam.cull_mask = scene_camera.cull_mask
	cam.environment = scene_camera.environment
	cam.attributes = scene_camera.attributes
	cam.current = true

	sub_vp.add_child(cam)
	scene_root.add_child(sub_vp)
	## global_transform is resolved against the ancestor Node3D chain, so it
	## must be set after parenting — otherwise the camera ends up at origin.
	cam.global_transform = scene_camera.global_transform
	## NOTIFICATION_TRANSFORM_CHANGED is delivered deferred (next frame's
	## flush_transform_notifications), but force_draw renders immediately —
	## without this flush the RenderingServer still has the identity
	## transform pushed at ENTER_WORLD and the capture shows only sky
	## instead of the camera's actual view (issue #650).
	cam.force_update_transform()

	RenderingServer.force_draw(false)
	var image := _read_viewport_image(sub_vp)

	scene_root.remove_child(sub_vp)
	sub_vp.queue_free()

	if image == null or image.is_empty():
		return _empty_image_error(
			"cinematic",
			"Cinematic render produced an empty image. The SubViewport returned no texture — typically headless mode (force_draw has no rendered output) or the scene's Camera3D is positioned so nothing visible is in frame."
		)

	var result := _finalize_cinematic_image(image, max_resolution, params)
	if result.has("data"):
		result.data["camera_path"] = McpScenePath.from_node(scene_camera, scene_root)
	return result


func _finalize_cinematic_image(image: Image, max_resolution: int, params: Dictionary) -> Dictionary:
	var saved: Dictionary = {}
	var save_to: String = params.get("save_to", "")
	if not save_to.is_empty():
		var output_error := _screenshot_output_error(params)
		if not output_error.is_empty():
			return output_error
		var directory := save_to.get_base_dir()
		var mkdir_err := DirAccess.make_dir_recursive_absolute(directory)
		if mkdir_err != OK:
			return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Cannot create screenshot directory %s: %s" % [directory, error_string(mkdir_err)])
		var temporary := save_to + ".godot-ai-%d.tmp" % Time.get_ticks_usec()
		if FileAccess.file_exists(temporary):
			return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Screenshot staging path already exists: %s" % temporary)
		var write_err := image.save_png(temporary)
		if write_err != OK:
			if FileAccess.file_exists(temporary):
				DirAccess.remove_absolute(temporary)
			return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Cannot save screenshot to %s: %s" % [save_to, error_string(write_err)])
		var file := FileAccess.open(temporary, FileAccess.READ)
		if file == null:
			var read_err := FileAccess.get_open_error()
			DirAccess.remove_absolute(temporary)
			return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Cannot read staged screenshot size; destination is unchanged: %s" % error_string(read_err))
		var byte_count := file.get_length()
		file.close()
		var publication := McpResourceIO._replace_staged_file(temporary, save_to, OS.get_name() == "Windows" and FileAccess.file_exists(save_to))
		if publication.has("error"):
			return publication
		saved = {"saved_path": save_to, "saved_width": image.get_width(), "saved_height": image.get_height(), "saved_bytes": byte_count, "undoable": false, "reason": "PNG file writes cannot be undone via editor undo"}
		saved.merge(publication)
		var filesystem := EditorInterface.get_resource_filesystem()
		if filesystem != null:
			filesystem.update_file(save_to)
	var result: Dictionary
	if not save_to.is_empty() and not params.get("include_image", true):
		result = {"data": {"source": "cinematic", "width": image.get_width(), "height": image.get_height(), "original_width": image.get_width(), "original_height": image.get_height(), "format": "png"}}
	else:
		result = _finalize_image(image, "cinematic", max_resolution)
	if not saved.is_empty() and (result.has("error") or result.get("data", {}).get("image_base64", "").is_empty()) and params.get("include_image", true):
		var preview_error: Dictionary = result.get("error", {"code": ErrorCodes.INTERNAL_ERROR, "message": "Inline PNG encoding failed; the full render was saved"})
		result = {"data": {"source": "cinematic", "width": saved.saved_width, "height": saved.saved_height, "original_width": saved.saved_width, "original_height": saved.saved_height, "format": "png", "preview_error": preview_error}}
	if result.has("data"):
		result.data.merge(saved)
	return result


## Reject a `source="viewport"` screenshot before we ever pull the
## texture if the edited scene has no Node3D content. The 3D viewport
## returns an empty (or stale) image in that case; surfacing it as
## INTERNAL_ERROR ("Failed to capture image from viewport") gave LLM
## callers no signal that the right move is to switch source or open a
## 3D scene. 152 hits / 63 uuids in 24h across plugin versions 2.5.0 ->
## 2.5.6 traced back to this. Returns `{}` on success.
##
## Caller passes `EditorInterface.get_edited_scene_root()`; the static
## form lets tests exercise the branches with a synthetic scene root
## without driving the editor.
static func viewport_screenshot_precheck(scene_root: Node) -> Dictionary:
	if scene_root == null:
		var no_scene_err := _make_viewport_not_3d_error(
			"",
			"The editor 3D viewport is empty because no scene is open. Open a scene with `scene_open` first."
		)
		## The honest state here is "no scene", not "scene lacks 3D content"
		## — relabel the sub-code so telemetry doesn't conflate the two.
		## `editor_state` stays "viewport_not_3d" for pre-#651 consumers.
		no_scene_err["error"]["data"]["sub_code"] = ErrorCodes.SUB_EDITOR_NO_SCENE
		return no_scene_err
	## A scene with any Node3D content — root or descendant — has
	## something the 3D viewport can render. Walking the tree (rather
	## than only checking the root type) avoids a false reject on the
	## common `Node` / `Node2D` root + Node3D descendant pattern.
	if _scene_has_node3d_content(scene_root):
		return {}
	var root_type := scene_root.get_class()
	var hint: String
	var is_2d_scene := scene_root is CanvasItem
	if is_2d_scene:
		hint = (
			"The 3D viewport is empty because the current scene is 2D (%s root) with no Node3D descendants. "
			+ "Options: (a) open a 3D scene, "
			+ "(b) use source=\"cinematic\" if a Camera3D exists in the scene, "
			+ "(c) use source=\"viewport_2d\" to capture the 2D editor viewport directly, "
			+ "(d) call scene_get_hierarchy first to inspect what's available."
		) % root_type
	else:
		hint = (
			"The 3D viewport is empty because the current scene (%s root) has no Node3D content anywhere in the tree. "
			+ "Options: (a) open or add a Node3D, "
			+ "(b) use source=\"cinematic\" if a Camera3D exists in the scene, "
			+ "(c) call scene_get_hierarchy first to inspect what's available."
		) % root_type
	var err := _make_viewport_not_3d_error(root_type, hint)
	if is_2d_scene:
		err["error"]["data"]["suggestion"] = "use source='viewport_2d' for 2D scenes"
	return err


## True if scene_root is itself a Node3D or owns any Node3D descendant.
## DFS short-circuits on the first hit so empty 2D scenes stay cheap.
static func _scene_has_node3d_content(scene_root: Node) -> bool:
	if scene_root is Node3D:
		return true
	var stack: Array[Node] = [scene_root]
	while not stack.is_empty():
		var node: Node = stack.pop_back()
		for child in node.get_children():
			if child is Node3D:
				return true
			stack.append(child)
	return false


static func _make_viewport_not_3d_error(scene_root_type: String, hint: String) -> Dictionary:
	## `hint` becomes `error.message`; not duplicated into `data` because
	## `GodotCommandError`'s string form already appends every `data` key
	## as a suffix on the agent-visible error.
	var err := ErrorCodes.make_not_ready(
		ErrorCodes.SUB_EDITOR_VIEWPORT_NOT_3D, hint, false)
	err["error"]["data"]["editor_state"] = "viewport_not_3d"
	err["error"]["data"]["scene_root_type"] = scene_root_type
	return err


## Reached only when the precheck passed but the texture still came
## back empty — headless rendering, a freshly opened editor whose 3D
## viewport hasn't drawn a frame, or a SubViewport that lost its target.
static func _empty_image_error(source: String, hint: String) -> Dictionary:
	## retryable=false: an empty capture is usually headless mode, where a
	## retry loops forever — the not-yet-drawn-frame case is transient but
	## indistinguishable from here, so don't invite a retry loop.
	var err := ErrorCodes.make_not_ready(
		ErrorCodes.SUB_EDITOR_VIEWPORT_EMPTY, hint, false)
	err["error"]["data"]["editor_state"] = "viewport_empty"
	err["error"]["data"]["source"] = source
	return err


## Return the Camera3D that would be active if the scene were running.
## Preference: a descendant with `current=true`, else the first Camera3D
## found in a depth-first walk.
func _find_current_camera_3d(root: Node) -> Camera3D:
	var first: Camera3D = null
	var stack: Array[Node] = [root]
	while not stack.is_empty():
		var node: Node = stack.pop_back()
		if node is Camera3D:
			if node.current:
				return node
			if first == null:
				first = node
		for child in node.get_children():
			stack.append(child)
	return first


func _finalize_image(image: Image, source: String, max_resolution: int, use_hdr_2d := false, max_png_bytes: int = McpScreenshotEncode.MAX_PNG_BYTES) -> Dictionary:
	## Shared with the game-process copy in runtime/game_helper.gd (#716).
	var encoded := McpScreenshotEncode.downscale_and_encode(image, max_resolution, use_hdr_2d, max_png_bytes)
	return {
		"data": {
			"source": source,
			"width": encoded.width,
			"height": encoded.height,
			"original_width": encoded.original_width,
			"original_height": encoded.original_height,
			"format": "png",
			"image_base64": encoded.base64,
		}
	}


## Prefer geometry bounds over light ranges and helper/effect volumes.
func _get_visual_aabb(node: Node3D) -> AABB:
	var geometry_bounds: Variant = null
	var visual_bounds: Variant = null
	var world := node.get_world_3d()
	var pending: Array[Node] = [node]
	while not pending.is_empty():
		var current: Node = pending.pop_back()
		## A nested viewport can reuse the target world even under an isolated viewport.
		if current is VisualInstance3D and current.is_visible_in_tree() and current.get_world_3d() == world:
			var local_bounds: AABB = current.get_aabb()
			if local_bounds.size != Vector3.ZERO:
				var bounds: AABB = current.global_transform * local_bounds
				if current is GeometryInstance3D and not (current is GPUParticles3D or current is CPUParticles3D):
					geometry_bounds = bounds if geometry_bounds == null else geometry_bounds.merge(bounds)
				else:
					visual_bounds = bounds if visual_bounds == null else visual_bounds.merge(bounds)
		pending.append_array(current.get_children())
	if geometry_bounds != null:
		return geometry_bounds
	if visual_bounds != null:
		return visual_bounds
	return AABB(node.global_position - Vector3(0.5, 0.5, 0.5), Vector3.ONE)


static func _orthographic_request(params: Dictionary) -> Dictionary:
	if not params.has("orthographic_view"):
		return {}
	var view: Variant = params.orthographic_view
	if not view is String:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "orthographic_view must be a string")
	if view != "custom" and not _ORTHOGRAPHIC_ANGLES.has(view):
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "Invalid orthographic_view '%s'; use top, bottom, front, back, left, right, or custom" % view)
	var coverage: Variant = params.get("coverage", false)
	if not coverage is bool:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "coverage must be a boolean")
	if params.get("source", "viewport") != "viewport" or coverage or params.has("fov"):
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "orthographic_view requires source='viewport', coverage=false, and no fov")
	var target: Variant = params.get("view_target", "")
	if not target is String:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "view_target must be a node path string")
	if target.strip_edges().is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "orthographic_view requires a non-empty view_target")

	if view != "custom":
		if params.has("elevation") or params.has("azimuth"):
			return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "Named orthographic_view directions do not accept elevation or azimuth; use custom to supply angles")
		var angles: Vector2 = _ORTHOGRAPHIC_ANGLES[view]
		return {"view": view, "elevation": angles.x, "azimuth": angles.y}

	if not params.has("elevation") or not params.has("azimuth"):
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "orthographic_view='custom' requires both elevation and azimuth")
	for field in ["elevation", "azimuth"]:
		if not (params[field] is int or params[field] is float):
			return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "%s must be a number of degrees" % field)
	var elevation := float(params.elevation)
	var azimuth := float(params.azimuth)
	if not is_finite(elevation) or not is_finite(azimuth) or elevation < -90.0 or elevation > 90.0:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "Custom orthographic angles must be finite, with elevation between -90 and 90 degrees")
	azimuth = fposmod(azimuth, 360.0)
	return {"view": view, "elevation": elevation, "azimuth": azimuth if azimuth < 360.0 else 0.0}


static func _orthographic_frame(aabb: AABB, viewport_size: Vector2, keep_aspect: Camera3D.KeepAspect,
		elevation: float, azimuth: float, near_clip: float, far_clip: float = 0.0) -> Dictionary:
	if not viewport_size.is_finite() or viewport_size.x <= 0.0 or viewport_size.y <= 0.0:
		return ErrorCodes.make_not_ready(
			ErrorCodes.SUB_EDITOR_VIEWPORT_EMPTY, "The 3D viewport has no usable texture size for orthographic framing", true)
	if not aabb.is_finite() or not aabb.end.is_finite() or aabb.size.x < 0.0 or aabb.size.y < 0.0 or aabb.size.z < 0.0:
		return _orthographic_bounds_error()

	var elev := deg_to_rad(elevation)
	var azim := deg_to_rad(azimuth)
	var heading: Vector2 = _ORTHOGRAPHIC_HEADINGS.get(azimuth, Vector2(sin(azim), cos(azim)))
	var horizontal := 0.0 if absf(elevation) == 90.0 else cos(elev)
	var back := Vector3(horizontal * heading.x, sin(elev), horizontal * heading.y)
	var right := Vector3(heading.y, 0.0, -heading.x)
	# This basis fixes roll at the poles without a collinear looking_at up vector.
	var basis := Basis(right, back.cross(right), back).orthonormalized()
	var inverse := basis.transposed()
	var center := aabb.get_center()
	var minimum := Vector3.INF
	var maximum := -Vector3.INF
	for index in 8:
		var corner := inverse * (aabb.get_endpoint(index) - center)
		if not corner.is_finite():
			return _orthographic_bounds_error()
		minimum = minimum.min(corner)
		maximum = maximum.max(corner)

	var span := maximum - minimum
	if not span.is_finite() or (span.x <= 0.0 and span.y <= 0.0):
		return _orthographic_bounds_error()

	# Use extra depth on both ends so all selected corners clear the clip
	# planes. Keep the previous far distance when it still covers more context.
	var near_depth := maxf(near_clip, 0.001)
	var padding := maxf(0.01, maxf(maxf(span.x, span.y) * 0.5, span.z * 0.1))
	var projected_center := minimum + span * 0.5
	projected_center.z = maximum.z + near_depth + padding
	var origin := center + basis * projected_center
	if not origin.is_finite():
		return _orthographic_bounds_error()
	var projected_origin := inverse * (origin - center)
	var far_depth := maxf(far_clip, projected_origin.z - minimum.z + padding)

	# At large world coordinates, rounding the camera position can move it
	# away from the projected center. Fit around its actual position.
	var extent := (minimum - projected_origin).abs().max((maximum - projected_origin).abs()) * 2.0
	var aspect := viewport_size.x / viewport_size.y
	var keep_width := keep_aspect == Camera3D.KEEP_WIDTH
	var size := maxf(extent.x, extent.y * aspect) / 0.8 if keep_width else maxf(extent.x / aspect, extent.y) / 0.8

	# RenderingServer takes float32 projection parameters even in builds with
	# double-precision transforms. Verify the matrix axes remain representable.
	var projection := PackedFloat32Array([size, near_depth, far_depth])
	for value in projection:
		if not is_finite(value) or value <= 0.0:
			return _orthographic_bounds_error()
	if projection[1] >= projected_origin.z - maximum.z or projection[2] <= projected_origin.z - minimum.z:
		return _orthographic_bounds_error()
	var projection_width := projection[0] if keep_width else projection[0] * aspect
	var projection_height := projection[0] / aspect if keep_width else projection[0]
	var dimensions := PackedFloat32Array([projection_width, projection_height, 2.0 / projection_width,
		2.0 / projection_height, projection[2] + projection[1]])
	for value in dimensions:
		if not is_finite(value) or value <= 0.0:
			return _orthographic_bounds_error()
	return {"transform": Transform3D(basis, origin), "size": projection[0], "near": projection[1], "far": projection[2]}


static func _orthographic_bounds_error() -> Dictionary:
	return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "The view_target bounds cannot be represented in this orthographic view")


## Calculate a camera Transform3D that frames the given AABB nicely.
## elevation_deg: camera elevation (0 = level, 90 = directly above). Default 25.
## azimuth_deg: camera azimuth (0 = front, 90 = right side). Default 30.
## padding: distance multiplier for breathing room (1.2 = tight, 2.5 = context). Default 1.8.
func _frame_transform_for_aabb(aabb: AABB, fov_degrees: float = 75.0, elevation_deg: float = 25.0, azimuth_deg: float = 30.0, padding: float = 1.8) -> Transform3D:
	var center := aabb.get_center()
	var radius := aabb.size.length() * 0.5
	var fov_rad := deg_to_rad(fov_degrees)
	var distance := radius / tan(fov_rad * 0.5) * padding
	## Floor with an absolute offset so unit-scale AABBs don't place the camera
	## inside or against the target. `radius * 2.0` alone scales to zero as the
	## AABB shrinks; the +1.0 guarantees a minimum of ~1 world-unit of standoff.
	distance = maxf(distance, radius * 2.0 + 1.0)
	var elev := deg_to_rad(elevation_deg)
	var azim := deg_to_rad(azimuth_deg)
	var cam_pos := center + Vector3(
		distance * cos(elev) * sin(azim),
		distance * sin(elev),
		distance * cos(elev) * cos(azim),
	)
	var xform := Transform3D(Basis.IDENTITY, cam_pos)
	## At ~90° elevation the view direction is parallel to Vector3.UP — use
	## FORWARD as the up hint so looking_at doesn't degenerate.
	var up := Vector3.FORWARD if elevation_deg > 85.0 else Vector3.UP
	return xform.looking_at(center, up)


func get_performance_monitors(params: Dictionary) -> Dictionary:
	var filter: Array = params.get("monitors", [])
	var result := {}

	if filter.is_empty():
		for key in MONITORS:
			result[key] = Performance.get_monitor(MONITORS[key])
	else:
		for key in filter:
			if MONITORS.has(key):
				result[key] = Performance.get_monitor(MONITORS[key])

	return {
		"data": {
			"monitors": result,
			"monitor_count": result.size(),
		}
	}


func clear_logs(params: Dictionary) -> Dictionary:
	var count := _log_buffer.total_count()
	_log_buffer.clear()
	var data := {"cleared_count": count}
	## The Debugger Errors panel is user-visible editor UI, not an MCP-owned
	## buffer — wiping it stays behind an explicit opt-in.
	if bool(params.get("clear_debugger_errors", false)):
		data["debugger_errors_cleared"] = _clear_debugger_error_trees()
	return {"data": data}


func _clear_debugger_error_trees() -> int:
	return _surfaced_error_tracker.clear_debugger_error_trees()


func reload_plugin(_params: Dictionary) -> Dictionary:
	var work := PluginReload.reserve_reload()
	if work == 0:
		return ErrorCodes.make(ErrorCodes.EDITOR_NOT_READY, "A plugin reload is already pending.")
	_log_buffer.log("reload_plugin requested, reloading next frame")
	## Persist a pending plugin_reload telemetry event *before* the
	## disable kills the live WebSocket. The re-enabled plugin's
	## _enter_tree flushes via `_telemetry.flush_pending_plugin_reload()`.
	Telemetry.record_pending_plugin_reload("mcp_tool")
	_do_reload_plugin.call_deferred(work)
	return {"data": {"status": "reloading", "message": "Plugin reload initiated"}}


## Force a filesystem rescan before toggling the plugin, so Godot's
## class-name registry picks up any .gd files added since the last scan
## (e.g. via git pull or an agent-driven sync). Without this, re-enable can
## fail with "Could not find type X" when new class_name scripts are on disk
## but not yet registered, leaving the plugin disabled with no recovery path
## short of killing the editor. See issue #83.
# The deferred entry captures no handler. The helper owns the bounded native
# signal handoff: is_scanning() can become false before resource reloads and
# filesystem_changed run on the main thread. No suspended GDScript frame may
# span a scan which can recompile that very frame's script.
static func _do_reload_plugin(work: int = 0) -> void:
	PluginReload.reload_after_scan(work)


func quit_editor(_params: Dictionary) -> Dictionary:
	_log_buffer.log("quit_editor requested, quitting next frame")
	## Defer the quit so the response is sent back before the editor exits.
	EditorInterface.get_base_control().get_tree().call_deferred("quit")
	return {"data": {"status": "quitting", "message": "Editor quit initiated"}}


func game_eval(params: Dictionary) -> Dictionary:
	var code: String = params.get("code", "")
	if code.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "code is required")

	if _debugger_plugin == null or _connection == null:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR,
			"Debugger bridge unavailable — plugin may not be fully initialised")

	if not EditorInterface.is_playing_scene():
		return ErrorCodes.make_not_ready(
			ErrorCodes.SUB_EDITOR_GAME_NOT_RUNNING,
			"Game is not running — start the project first", false,
			"Start the game with project_run (or wait for the user to run it), then retry.")

	var request_id: String = params.get("_request_id", "")
	if request_id.is_empty():
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR,
			"Missing request_id — cannot correlate deferred response")

	_debugger_plugin.request_game_eval(code, request_id, _connection)
	return McpDispatcher.DEFERRED_RESPONSE


func game_debug_control(params: Dictionary) -> Dictionary:
	var action := str(params.get("action", ""))
	if action not in ["suspend", "resume", "next_frame", "debug_status"]:
		return ErrorCodes.make(
			ErrorCodes.VALUE_OUT_OF_RANGE,
			"Invalid game debug action '%s' — use suspend, resume, next_frame, or debug_status" % action,
		)
	if _debugger_plugin == null or _connection == null:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR,
			"Debugger bridge unavailable — plugin may not be fully initialised")
	if not EditorInterface.is_playing_scene():
		return ErrorCodes.make_not_ready(
			ErrorCodes.SUB_EDITOR_GAME_NOT_RUNNING,
			"Game is not running — start the project first", false,
			"Start the game with project_run (or wait for the user to run it), then retry.")
	var request_id := str(params.get("_request_id", ""))
	if request_id.is_empty():
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR,
			"Missing internal _request_id — cannot correlate deferred response")
	_debugger_plugin.request_game_debug_control(action, request_id, _connection)
	return McpDispatcher.DEFERRED_RESPONSE


func game_command(params: Dictionary) -> Dictionary:
	var op: String = str(params.get("op", ""))
	if op.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "op is required")

	if _debugger_plugin == null or _connection == null:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR,
			"Debugger bridge unavailable — plugin may not be fully initialised")

	if not EditorInterface.is_playing_scene():
		return ErrorCodes.make_not_ready(
			ErrorCodes.SUB_EDITOR_GAME_NOT_RUNNING,
			"Game is not running — start the project first", false,
			"Start the game with project_run (or wait for the user to run it), then retry.")

	var request_id: String = params.get("_request_id", "")
	if request_id.is_empty():
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR,
			"Missing request_id — cannot correlate deferred response")

	var command_params: Dictionary = params.get("params", {})

	## input_sequence steps the game forward frame-by-frame in one call, so it
	## needs a far larger budget than the one-shot game ops that share the
	## `game_command` deferred entry (15s). Widen both timers only for it: the
	## debugger-side pending timer (below) and the dispatcher-side deferred
	## budget (via the sentinel's `_deferred_timeout_ms`). Every other op keeps
	## request_game_command's tight default.
	if op == "input_sequence":
		_debugger_plugin.request_game_command(
			op, command_params, request_id, _connection, INPUT_SEQUENCE_TIMEOUT_SEC
		)
		return {
			"_deferred": true,
			"_deferred_timeout_ms": int(INPUT_SEQUENCE_TIMEOUT_SEC * 1000.0),
		}

	_debugger_plugin.request_game_command(op, command_params, request_id, _connection)
	return McpDispatcher.DEFERRED_RESPONSE
