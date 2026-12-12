@tool
extends "res://addons/godot_ai/handlers/command_handler.gd"

## Captures what the editor's Profiler, Visual Profiler and Monitors panels
## show for the running game, and aggregates it into JSON. Exposed as the
## game_manage profiler_* ops.
##
## Route: the game's built-in profilers are switched on through the public
## EditorDebuggerSession.toggle_profiler(), exactly as the panels' Start
## buttons do. Their frames ("servers:profile_frame", "visual:profile_frame",
## "performance:profile_frame", ...) are parsed by ScriptEditorDebugger's own
## handlers and never reach EditorDebuggerPlugin._capture, so this handler
## listens to ScriptEditorDebugger's bound `debug_data` signal, which
## _parse_message emits for every message before routing it (the signal
## Godot's own Debug Adapter uses). The node is found the same way
## McpDebuggerPlugin finds it for its `breaked` signal: by walking the editor
## UI, since EditorDebuggerSession does not expose it. The handler is
## connected only while a capture runs.

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")

const VALID_PROFILERS: Array[String] = ["scripts", "visual", "monitors"]
const VALID_SORT_KEYS: Array[String] = ["self", "total", "calls"]
## The editor clamps its own "max functions per frame" setting to this range.
const MIN_FUNCTIONS := 16
const MAX_FUNCTIONS := 512
const DEFAULT_FUNCTIONS := 128
## Reply bounds: the server refuses messages over its outbound size limit.
const MAX_TOP_N := 200
const MAX_AREAS := 200
const DEFAULT_PER_FRAME_LIMIT := 500
const MAX_PER_FRAME_LIMIT := 2000
## A capture whose median frame sits within this band of the vsync interval is
## reported as capped: its frame time measures the wait, not the game's cost.
const CAP_BAND_LOW := 0.9
const CAP_BAND_HIGH := 1.1
## Set on the game's ScriptEditorDebugger node while a capture of this plugin
## has the game's profilers on. The node outlives a plugin reload.
const PROFILERS_ON_META := &"_godot_ai_profilers_on"


## Everything one capture has recorded. Script functions, server steps and
## render passes are summed as frames arrive; only compact per-frame timing
## rows are stored, so memory does not grow with the capture's frame count
## beyond those rows and get() never re-decodes the capture. Every store is a
## packed float array: about 4 MB at the caps, plus 4 KB of median samples per
## distinct script function.
class Capture extends RefCounted:
	## Timing rows kept per stream (10 minutes at 60 fps). The frame that fills
	## a cap ends the capture (the handler switches the profilers off) with
	## truncated=true.
	const MAX_FRAMES := 36000
	## Monitor samples arrive about once a second: one hour.
	const MAX_MONITOR_FRAMES := 3600
	## Per-function samples kept for the medians (reservoir sampling).
	const MEDIAN_SAMPLES := 256
	## [frame, frame_ms, process_ms, physics_ms, script_ms] per script frame.
	const TIMING_STRIDE := 5
	## [frame, cpu_ms, gpu_ms] per render frame.
	const RENDER_STRIDE := 3

	var timing := PackedFloat64Array()
	var render := PackedFloat64Array()
	## sig_id -> [calls, self_s, total_s, frames_seen, sample_slot]
	var functions := {}
	## Median samples: slot k holds MEDIAN_SAMPLES self times, then
	## MEDIAN_SAMPLES total times, from index k * 2 * MEDIAN_SAMPLES.
	var samples := PackedFloat64Array()
	## "server/function" -> seconds summed over the script frames.
	var servers := {}
	## Visual Profiler path -> [cpu_ms_sum, gpu_ms_sum, leaf]
	var areas := {}
	## [custom_monitor_names, values: PackedFloat64Array] per monitor sample;
	## a non-numeric value is stored as NAN and skipped.
	var monitors: Array = []
	var truncated := false
	var _rng := RandomNumberGenerator.new()

	func script_frames() -> int:
		return int(timing.size() / float(TIMING_STRIDE))

	func render_frames() -> int:
		return int(render.size() / float(RENDER_STRIDE))

	## `f` is decode_servers_frame()'s result.
	func add_servers_frame(f: Dictionary) -> void:
		if script_frames() >= MAX_FRAMES:
			truncated = true
			return
		timing.append(float(f.frame))
		timing.append(f.frame_time * 1000.0)
		timing.append(f.process_time * 1000.0)
		timing.append(f.physics_time * 1000.0)
		timing.append(f.script_time * 1000.0)
		if script_frames() >= MAX_FRAMES:
			truncated = true
		for server in f.servers:
			var funcs: Dictionary = f.servers[server]
			for fn in funcs:
				var key := "%s/%s" % [server, fn]
				servers[key] = servers.get(key, 0.0) + funcs[fn]
		for fn in f.functions:
			var t: Array = functions.get(fn[0], [])
			if t.is_empty():
				t = [0, 0.0, 0.0, 0, functions.size()]
				functions[fn[0]] = t
				samples.resize(functions.size() * 2 * MEDIAN_SAMPLES)
			t[0] += fn[1]
			t[1] += fn[2]
			t[2] += fn[3]
			t[3] += 1
			_sample(t[4], t[3], fn[2], fn[3])

	## `v` is decode_visual_frame()'s result.
	func add_visual_frame(v: Dictionary) -> void:
		## The game sends the RenderingServer's last profile every tick, so a
		## tick that drew nothing new (low-processor mode, an unchanged scene)
		## repeats the previous frame number. Count each render once.
		if not render.is_empty() and float(v.frame) <= render[render.size() - RENDER_STRIDE]:
			return
		if render_frames() >= MAX_FRAMES:
			truncated = true
			return
		render.append(float(v.frame))
		render.append(v.cpu_ms)
		render.append(v.gpu_ms)
		if render_frames() >= MAX_FRAMES:
			truncated = true
		for path in v.areas:
			var area: Array = v.areas[path]
			var acc: Array = areas.get(path, [])
			if acc.is_empty():
				acc = [0.0, 0.0, area[2]]
				areas[path] = acc
			acc[0] += area[0]
			acc[1] += area[1]

	func add_monitor_frame(names: Array, raw: Array) -> void:
		if monitors.size() >= MAX_MONITOR_FRAMES:
			truncated = true
			return
		var values := PackedFloat64Array()
		values.resize(raw.size())
		for i in raw.size():
			values[i] = float(raw[i]) if (raw[i] is int or raw[i] is float) else NAN
		monitors.append([names, values])
		if monitors.size() >= MAX_MONITOR_FRAMES:
			truncated = true

	## Reservoir sampling: keeps a uniform sample of every frame the function
	## ran in. `seen` counts frames including this one.
	func _sample(slot: int, seen: int, self_s: float, total_s: float) -> void:
		var i := seen - 1
		if i >= MEDIAN_SAMPLES:
			i = _rng.randi_range(0, seen - 1)
			if i >= MEDIAN_SAMPLES:
				return
		var base := slot * 2 * MEDIAN_SAMPLES
		samples[base + i] = self_s
		samples[base + MEDIAN_SAMPLES + i] = total_s

	## The stored self (which=0) or total (which=1) samples of one function.
	func function_samples(t: Array, which: int) -> PackedFloat64Array:
		var base: int = int(t[4]) * 2 * MEDIAN_SAMPLES + which * MEDIAN_SAMPLES
		return samples.slice(base, base + mini(int(t[3]), MEDIAN_SAMPLES))


var _debugger_plugin: EditorDebuggerPlugin
## Testing seam: returns {session, debugger} for the game to profile, or {}.
var _target_finder: Callable
var _debugger: Object = null
var _session: Object = null
var _capturing := false
var _profilers: Array[String] = []
var _started_msec := 0
var _stopped_msec := 0
var _game_exited := false
var _dropped_frames := 0

var _capture := Capture.new()
var _signatures := {}
var _custom_monitor_names: Array = []
var _hardware := {}


func _init(debugger_plugin: EditorDebuggerPlugin = null) -> void:
	_debugger_plugin = debugger_plugin
	_target_finder = _find_game_debugger


func profiler_start(params: Dictionary) -> Dictionary:
	var requested: Variant = params.get("profilers", VALID_PROFILERS)
	if not requested is Array:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE,
			"profilers must be an array of %s" % [VALID_PROFILERS])
	var profilers: Array[String] = []
	for p in requested:
		if str(p) not in VALID_PROFILERS:
			return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
				"Unknown profiler '%s' — use any of %s" % [p, VALID_PROFILERS])
		if str(p) not in profilers:
			profilers.append(str(p))
	if profilers.is_empty():
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
			"profilers must name at least one of %s" % [VALID_PROFILERS])
	var max_functions := int(params.get("max_functions", DEFAULT_FUNCTIONS))
	if max_functions < MIN_FUNCTIONS or max_functions > MAX_FUNCTIONS:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
			"max_functions must be %d..%d (got %d)" % [MIN_FUNCTIONS, MAX_FUNCTIONS, max_functions])
	var include_native := bool(params.get("include_native", false))

	## Gate on an attached debugger session, not EditorInterface.is_playing_scene():
	## a game launched outside the editor (--remote-debug with Keep Debug Server
	## Open) has an active session while is_playing_scene() is false.
	var target: Dictionary = _target_finder.call()
	if target.is_empty():
		return _not_running()

	var restarted := _capturing
	if _capturing:
		_toggle(false)
	_disconnect()
	_reset()
	_session = target.session
	_debugger = target.debugger
	_debugger.connect("debug_data", _on_debug_data)
	if _session.has_signal("stopped"):
		_session.stopped.connect(_on_session_stopped)
	_profilers = profilers
	_capturing = true
	_started_msec = Time.get_ticks_msec()
	_toggle(true, [max_functions, include_native])
	if "monitors" in _profilers:
		_request_monitor_names()
	return {"data": _status_data().merged({"restarted": restarted})}


func profiler_stop(_params: Dictionary) -> Dictionary:
	var was_capturing := _capturing
	var untracked_stopped := false
	if _capturing:
		_toggle(false)
		_finish()
	else:
		untracked_stopped = _stop_untracked_profilers()
	return {"data": _status_data().merged({
		"was_capturing": was_capturing,
		"untracked_profilers_stopped": untracked_stopped,
	})}


func profiler_status(_params: Dictionary) -> Dictionary:
	_check_session()
	return {"data": _status_data()}


func profiler_get(params: Dictionary) -> Dictionary:
	var top_n := int(params.get("top_n", 20))
	var sort_by := str(params.get("sort_by", "self"))
	var last_frames := int(params.get("last_frames", 0))
	var per_frame := bool(params.get("per_frame", false))
	var page_offset := int(params.get("per_frame_offset", 0))
	var page_limit := int(params.get("per_frame_limit", DEFAULT_PER_FRAME_LIMIT))
	if top_n < 1 or top_n > MAX_TOP_N:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
			"top_n must be 1..%d (got %d)" % [MAX_TOP_N, top_n])
	if sort_by not in VALID_SORT_KEYS:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
			"Invalid sort_by '%s' — use one of %s" % [sort_by, VALID_SORT_KEYS])
	if last_frames < 0:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "last_frames must be >= 0")
	if page_offset < 0:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "per_frame_offset must be >= 0")
	if page_limit < 1 or page_limit > MAX_PER_FRAME_LIMIT:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
			"per_frame_limit must be 1..%d (got %d)" % [MAX_PER_FRAME_LIMIT, page_limit])
	_check_session()
	var timing := tail_rows(_capture.timing, Capture.TIMING_STRIDE, last_frames)
	var render := tail_rows(_capture.render, Capture.RENDER_STRIDE, last_frames)
	var data := _status_data()
	data["frame_times"] = summarize_timing(timing)
	data["frame_cap"] = frame_cap(
		ProjectSettings.get_setting("application/run/max_fps", 0),
		ProjectSettings.get_setting("display/window/vsync/vsync_mode", DisplayServer.VSYNC_ENABLED),
		DisplayServer.screen_get_refresh_rate(),
		data.frame_times.frame_ms.get("p50", 0.0))
	data["functions"] = summarize_functions(_capture, _signatures, top_n, sort_by)
	data["servers"] = summarize_servers(_capture.servers, _capture.script_frames())
	data["visual"] = summarize_visual(render, _capture.areas, _capture.render_frames())
	var monitors := summarize_monitors(_capture.monitors, _custom_monitor_names)
	data["monitors"] = monitors.builtin
	data["custom_monitors"] = monitors.custom
	data["hardware"] = _hardware
	if per_frame:
		var page := per_frame_page(timing, render, page_offset, page_limit)
		data["per_frame"] = page.rows
		page.erase("rows")
		data["per_frame_page"] = page
	return {"data": data}


## Called by the dispatcher before it releases this handler: editor exit,
## plugin disable and hot-update reload. Without it a capture would leave the
## game's profilers streaming frames to an editor nobody is listening on.
func on_teardown() -> void:
	if _capturing:
		_toggle(false)
		_finish()
	_disconnect()
	_session = null
	_capture = Capture.new()


# --- capture -----------------------------------------------------------------

func _on_debug_data(msg: String, data: Array) -> void:
	if not _capturing:
		return
	match msg:
		"servers:function_signature":
			if data.size() == 2:
				_signatures[int(data[1])] = str(data[0])
		"servers:profile_frame":
			if "scripts" in _profilers:
				if is_impossible_servers_frame(data):
					_dropped_frames += 1
				else:
					var f := decode_servers_frame(data)
					if not f.is_empty():
						_capture.add_servers_frame(f)
		"visual:profile_frame":
			if "visual" in _profilers:
				var v := decode_visual_frame(data)
				if not v.is_empty():
					_capture.add_visual_frame(v)
		"visual:hardware_info":
			if data.size() == 2:
				_hardware = {"cpu": str(data[0]), "gpu": str(data[1])}
		"performance:profile_names", "mcp:monitor_names_response":
			if data.size() >= 1 and data[0] is Array:
				_custom_monitor_names = (data[0] as Array).map(func(n): return str(n))
		"performance:profile_frame":
			if "monitors" in _profilers:
				## Names travel with the frame: the custom set can change mid-capture.
				## The array is replaced on each announcement, never mutated.
				_capture.add_monitor_frame(_custom_monitor_names, data)
	## A stream at its cap ends the capture, so the game stops paying for
	## profilers nobody records and the handler stops listening.
	if _capture.truncated and _capturing:
		_toggle(false)
		_finish()


## Mirrors the panels' Start/Stop buttons (ScriptEditorDebugger::_profiler_activate):
## "servers" carries [max_functions, include_native]; "visual" takes no options.
## Performance monitors are always on in a debug game, so they need no toggle.
func _toggle(enable: bool, servers_opts: Array = []) -> void:
	_mark_profilers_on(_debugger, enable)
	if _session == null or not is_instance_valid(_session) or not _session.is_active():
		return
	if "scripts" in _profilers:
		_session.toggle_profiler("servers", enable, servers_opts if enable else [])
	if "visual" in _profilers:
		_session.toggle_profiler("visual", enable)


## The engine announces custom monitor names only when the set changes, usually
## once at boot, before any capture. The game helper re-sends them on request;
## a game without the helper keeps placeholder names (custom_0, ...).
func _request_monitor_names() -> void:
	if _session != null and _session.has_method("send_message"):
		_session.send_message("mcp:monitor_names", [])


## stop() with no capture of this handler's own: a previous plugin instance
## (before a reload, which re-adopts the running game) may have left the
## game-side profilers on. Switch them off so the game stops streaming, but
## only when a capture of ours left its mark on the game's debugger node,
## which outlives the plugin: profilers the editor's own panels started are
## left alone.
func _stop_untracked_profilers() -> bool:
	var target: Dictionary = _target_finder.call()
	if target.is_empty():
		return false
	var debugger: Object = target.debugger
	if debugger == null or not debugger.has_meta(PROFILERS_ON_META):
		return false
	_mark_profilers_on(debugger, false)
	var session: Object = target.session
	if session == null or not session.is_active():
		return false
	session.toggle_profiler("servers", false, [])
	session.toggle_profiler("visual", false)
	return true


## Marks the game's debugger node while a capture of ours has its profilers on.
static func _mark_profilers_on(debugger: Object, on: bool) -> void:
	if debugger == null or not is_instance_valid(debugger):
		return
	if on:
		debugger.set_meta(PROFILERS_ON_META, true)
	elif debugger.has_meta(PROFILERS_ON_META):
		debugger.remove_meta(PROFILERS_ON_META)


func _finish() -> void:
	_capturing = false
	_stopped_msec = Time.get_ticks_msec()
	_mark_profilers_on(_debugger, false)
	_disconnect()


func _disconnect() -> void:
	if _debugger != null and is_instance_valid(_debugger) and _debugger.is_connected("debug_data", _on_debug_data):
		_debugger.disconnect("debug_data", _on_debug_data)
	_debugger = null
	if _session != null and is_instance_valid(_session) and _session.has_signal("stopped") \
			and _session.stopped.is_connected(_on_session_stopped):
		_session.stopped.disconnect(_on_session_stopped)


func _reset() -> void:
	_capture = Capture.new()
	_signatures = {}
	_custom_monitor_names = []
	_hardware = {}
	_game_exited = false
	_dropped_frames = 0
	_stopped_msec = 0


## The game exiting mid-capture closes the session: end the capture there and
## keep the data, so a later profiler_get still reads it. The session's
## `stopped` signal ends it on time; the poll covers a missed signal.
func _check_session() -> void:
	if _capturing and (_session == null or not is_instance_valid(_session) or not _session.is_active()):
		_on_session_stopped()


func _on_session_stopped() -> void:
	if _capturing:
		_game_exited = true
		_finish()


func _status_data() -> Dictionary:
	var end_msec := Time.get_ticks_msec() if _capturing else _stopped_msec
	return {
		"capturing": _capturing,
		"profilers": _profilers,
		"duration_s": snappedf(maxf(0.0, (end_msec - _started_msec) / 1000.0), 0.001) if _started_msec > 0 else 0.0,
		"frames": {
			"scripts": _capture.script_frames(),
			"visual": _capture.render_frames(),
			"monitors": _capture.monitors.size(),
		},
		"dropped_frames": _dropped_frames,
		"truncated": _capture.truncated,
		"game_exited": _game_exited,
	}


func _not_running() -> Dictionary:
	return ErrorCodes.make_not_ready(
		ErrorCodes.SUB_EDITOR_GAME_NOT_RUNNING,
		"No game is attached to this editor's debugger — start the project first", false,
		"Start the game with project_run, or launch it with --remote-debug to this editor while Debug > Keep Debug Server Open is on, then retry.")


## Find the game session and the ScriptEditorDebugger behind it: the game the
## debugger plugin has bound (#1318), else the first active session. The
## session id is the debugger's tab index (EditorDebuggerNode::plugins_capture).
func _find_game_debugger() -> Dictionary:
	if _debugger_plugin == null:
		return {}
	var sessions := _debugger_plugin.get_sessions()
	var session_id := -1
	if _debugger_plugin.has_method("bound_game_session_id"):
		var bound := int(_debugger_plugin.call("bound_game_session_id"))
		if bound >= 0 and bound < sessions.size() and sessions[bound] != null and sessions[bound].is_active():
			session_id = bound
	if session_id == -1:
		for i in sessions.size():
			if sessions[i] != null and sessions[i].is_active():
				session_id = i
				break
	if session_id == -1:
		return {}
	var debuggers: Array[Node] = []
	_collect_debuggers(EditorInterface.get_base_control(), debuggers)
	for dbg in debuggers:
		var parent := dbg.get_parent()
		var index := (parent as TabContainer).get_tab_idx_from_control(dbg) if parent is TabContainer else dbg.get_index()
		if index == session_id or debuggers.size() == 1:
			if dbg.has_signal("debug_data"):
				return {"session": sessions[session_id], "debugger": dbg}
	return {}


static func _collect_debuggers(node: Node, out: Array[Node]) -> void:
	if node == null:
		return
	if node.get_class() == "ScriptEditorDebugger":
		out.append(node)
		return
	for child in node.get_children():
		_collect_debuggers(child, out)


## The newest `count` rows of a flat row buffer (all of it when count is 0).
static func tail_rows(rows: PackedFloat64Array, stride: int, count: int) -> PackedFloat64Array:
	if count <= 0 or count * stride >= rows.size():
		return rows
	return rows.slice(rows.size() - count * stride)


# --- decoding + aggregation (static: pure functions of the recorded data) ----

## Performance.Monitor names by index, as the engine orders the values in
## "performance:profile_frame" (RemoteDebugger::PerformanceProfiler::tick).
static func monitor_names() -> Array:
	var names := []
	names.resize(Performance.MONITOR_MAX)
	for constant in ClassDB.class_get_enum_constants("Performance", "Monitor"):
		var index := ClassDB.class_get_integer_constant("Performance", constant)
		if index >= 0 and index < Performance.MONITOR_MAX:
			names[index] = str(constant).to_lower()
	return names


## Script time sums GDScript self time across every thread, so worker threads
## can legitimately push it past the frame time; it cannot pass frame time
## times the threads able to run at once. Seen on a real project: one frame
## claiming 33 s of script time inside a ~50 ms frame, which skewed every
## average. The core count is the editor's: a remote game on a bigger machine
## gets a slightly tighter bound.
static func is_impossible_servers_frame(raw: Array, threads: int = OS.get_processor_count()) -> bool:
	return raw.size() >= 7 and float(raw[5]) > float(raw[1]) * maxi(threads, 1)


## ServersDebugger::ServersProfilerFrame::serialize layout: six scalars,
## then a counted list of servers (name, 2*n [function, seconds]), then
## 5*m script functions [sig_id, calls, self_s, total_s, internal_s].
## A truncated frame decodes to the part that is present.
static func decode_servers_frame(raw: Array) -> Dictionary:
	if raw.size() < 7:
		return {}
	var frame := {
		"frame": int(raw[0]),
		"frame_time": float(raw[1]),
		"process_time": float(raw[2]),
		"physics_time": float(raw[3]),
		"script_time": float(raw[5]),
		"servers": {},
		"functions": [],
	}
	var idx := 7
	for _s in int(raw[6]):
		if idx + 2 > raw.size():
			return frame
		var server := str(raw[idx])
		var size := int(raw[idx + 1])
		idx += 2
		var funcs := {}
		## The engine appends repeats (one "step" per physics tick) unmerged.
		for j in int(size / 2.0):
			if idx + 2 > raw.size():
				frame.servers[server] = funcs
				return frame
			funcs[str(raw[idx])] = funcs.get(str(raw[idx]), 0.0) + float(raw[idx + 1])
			idx += 2
		frame.servers[server] = funcs
	if idx >= raw.size():
		return frame
	var func_size := int(raw[idx])
	idx += 1
	for _f in int(func_size / 5.0):
		if idx + 5 > raw.size():
			break
		frame.functions.append([int(raw[idx]), int(raw[idx + 1]), float(raw[idx + 2]), float(raw[idx + 3])])
		idx += 5
	return frame


## VisualProfilerFrame layout: frame, 3*n, then [name, cpu_ms, gpu_ms]. The
## times are timestamps: an area lasts until the next one starts, the first
## and last areas bound the frame, ">name" opens a category and "<" closes it
## (EditorVisualProfiler::_update_frame). Each area maps to [cpu, gpu, leaf].
static func decode_visual_frame(raw: Array) -> Dictionary:
	if raw.size() < 2:
		return {}
	var areas := []
	var count := int(int(raw[1]) / 3.0)
	for i in count:
		var at := 2 + i * 3
		if at + 3 > raw.size():
			break
		areas.append([str(raw[at]), float(raw[at + 1]), float(raw[at + 2])])
	var result := {"frame": int(raw[0]), "cpu_ms": 0.0, "gpu_ms": 0.0, "areas": {}}
	if areas.size() < 2:
		return result
	result.cpu_ms = areas[-1][1] - areas[0][1]
	result.gpu_ms = areas[-1][2] - areas[0][2]
	var stack: Array[String] = []
	for i in range(1, areas.size() - 1):
		var name: String = areas[i][0]
		if name.begins_with("<"):
			stack.pop_back()
			continue
		var cpu: float = areas[i + 1][1] - areas[i][1]
		var gpu: float = areas[i + 1][2] - areas[i][2]
		if name.begins_with(">"):
			## As in the editor's Visual Profiler: a category starts with the
			## interval from its opening mark to the next one, then sums the
			## passes inside it. The enclosing categories don't get that interval.
			stack.append(name.substr(1).strip_edges())
			_add_area(result.areas, "/".join(PackedStringArray(stack)), cpu, gpu, false)
			continue
		name = name.strip_edges()
		var path := ""
		for category in stack:
			path += category
			_add_area(result.areas, path, cpu, gpu, false)
			path += "/"
		_add_area(result.areas, path + name, cpu, gpu, true)
	return result


static func _add_area(areas: Dictionary, path: String, cpu: float, gpu: float, leaf: bool) -> void:
	var entry: Array = areas.get(path, [0.0, 0.0, leaf])
	entry[0] += cpu
	entry[1] += gpu
	areas[path] = entry


## Stats over timing rows [frame, frame_ms, process_ms, physics_ms, script_ms].
static func summarize_timing(timing: PackedFloat64Array) -> Dictionary:
	var keys := ["frame_ms", "process_ms", "physics_ms", "script_ms"]
	var series := [[], [], [], []]
	var stride := Capture.TIMING_STRIDE
	for at in range(0, timing.size() - stride + 1, stride):
		for k in 4:
			series[k].append(timing[at + 1 + k])
	var out := {}
	for k in 4:
		out[keys[k]] = stats(series[k])
	return out


## Whether frame time is measuring the vsync wait rather than the game. With
## vsync on (enabled or adaptive) the frame waits for the screen inside the
## timed part of the main loop, so frame time sits at the refresh interval.
## max_fps is reported but not part of the cap: Godot adds its delay after
## measuring frame time, so frame time stays the game's own cost under it.
## The settings and refresh rate are the editor's view of the project.
static func frame_cap(max_fps: int, vsync_mode: int, refresh_rate: float, frame_ms_p50: float) -> Dictionary:
	var cap_ms := 0.0
	var vsync_caps := vsync_mode == DisplayServer.VSYNC_ENABLED or vsync_mode == DisplayServer.VSYNC_ADAPTIVE
	if vsync_caps and refresh_rate > 0.0:
		cap_ms = 1000.0 / refresh_rate
	var capped := cap_ms > 0.0 and frame_ms_p50 >= cap_ms * CAP_BAND_LOW and frame_ms_p50 <= cap_ms * CAP_BAND_HIGH
	return {
		"max_fps": max_fps,
		"vsync_mode": ["disabled", "enabled", "adaptive", "mailbox"][clampi(vsync_mode, 0, 3)],
		"refresh_rate": snappedf(refresh_rate, 0.01),
		"cap_ms": snappedf(cap_ms, 0.001),
		"capped": capped,
	}


## Per-function totals over the capture. Averages divide by every script
## frame, so a function absent from a frame counts as zero there; the medians
## are over (a uniform sample of) the frames the function ran in. Only the
## top_n rows are described and get medians.
static func summarize_functions(capture: Capture, signatures: Dictionary,
		top_n: int, sort_by: String) -> Array:
	var frame_count := capture.script_frames()
	if frame_count == 0:
		return []
	var index: int = {"self": 1, "total": 2, "calls": 0}[sort_by]
	var fns: Dictionary = capture.functions
	var ids: Array = fns.keys()
	ids.sort_custom(func(a, b): return fns[a][index] > fns[b][index])
	var rows := []
	for sig_id in ids.slice(0, top_n):
		var t: Array = capture.functions[sig_id]
		var row := _describe_signature(str(signatures.get(sig_id, "")), int(sig_id))
		row["calls"] = t[0]
		row["self_ms"] = snappedf(t[1] * 1000.0, 0.0001)
		row["total_ms"] = snappedf(t[2] * 1000.0, 0.0001)
		row["self_ms_per_frame"] = snappedf(t[1] * 1000.0 / frame_count, 0.0001)
		row["total_ms_per_frame"] = snappedf(t[2] * 1000.0 / frame_count, 0.0001)
		row["self_ms_median"] = snappedf(_median(capture.function_samples(t, 0)) * 1000.0, 0.0001)
		row["total_ms_median"] = snappedf(_median(capture.function_samples(t, 1)) * 1000.0, 0.0001)
		row["calls_per_frame"] = snappedf(float(t[0]) / frame_count, 0.01)
		row["frames_seen"] = t[3]
		rows.append(row)
	return rows


static func _median(values: PackedFloat64Array) -> float:
	if values.is_empty():
		return 0.0
	var sorted := values.duplicate()
	sorted.sort()
	return sorted[clampi(ceili(0.5 * sorted.size()) - 1, 0, sorted.size() - 1)]


## Signatures read "script::line::function"; built-in scripts carry an extra
## "::" in their path (ScriptEditorDebugger::_msg_servers_profile_common).
static func _describe_signature(signature: String, sig_id: int) -> Dictionary:
	var parts := signature.split("::")
	if parts.size() == 3:
		return {"function": parts[2], "script": parts[0], "line": parts[1].to_int()}
	if parts.size() == 4:
		return {"function": parts[3], "script": parts[0] + "::" + parts[1], "line": parts[2].to_int()}
	if signature.is_empty():
		return {"function": "sig_%d" % sig_id, "script": "", "line": 0}
	return {"function": signature, "script": "", "line": 0}


## Average ms per frame for each server function (physics, navigation, ...).
static func summarize_servers(sums: Dictionary, frame_count: int) -> Dictionary:
	var out := {}
	if frame_count == 0:
		return out
	for key in sums:
		out[key] = snappedf(sums[key] * 1000.0 / frame_count, 0.0001)
	return out


## Render CPU/GPU stats over the render rows [frame, cpu_ms, gpu_ms], and the
## most expensive passes and categories averaged over the whole capture.
static func summarize_visual(render: PackedFloat64Array, area_sums: Dictionary, frame_count: int) -> Dictionary:
	var cpu := []
	var gpu := []
	var stride := Capture.RENDER_STRIDE
	for at in range(0, render.size() - stride + 1, stride):
		cpu.append(render[at + 1])
		gpu.append(render[at + 2])
	var areas := []
	if frame_count > 0:
		for path in area_sums:
			var acc: Array = area_sums[path]
			areas.append({
				"path": path,
				"leaf": acc[2],
				"cpu_ms": snappedf(acc[0] / frame_count, 0.0001),
				"gpu_ms": snappedf(acc[1] / frame_count, 0.0001),
			})
	areas.sort_custom(func(a, b): return a.gpu_ms + a.cpu_ms > b.gpu_ms + b.cpu_ms)
	return {
		"cpu_ms": stats(cpu),
		"gpu_ms": stats(gpu),
		"areas": areas.slice(0, MAX_AREAS),
		"areas_total": areas.size(),
	}


## Each frame is [custom_names, raw]: the built-in monitors, then the custom
## ones in the order the game announced them. A frame recorded before its
## names arrived takes the latest names when their count matches, otherwise
## placeholders (custom_0, ...), so no value is silently dropped.
## Returns {"builtin": {name: stats}, "custom": {id: stats}}: custom monitor
## IDs are kept apart from the built-in names, as the editor's own Monitors
## panel does, since a game may register a custom ID such as "time_fps".
static func summarize_monitors(frames: Array, latest_custom_names: Array = []) -> Dictionary:
	var builtin := monitor_names()
	var series := [{}, {}]  # built-in, custom
	for frame in frames:
		var custom: Array = frame[0]
		var raw: PackedFloat64Array = frame[1]
		var extra := raw.size() - builtin.size()
		if extra > 0 and custom.size() != extra:
			if latest_custom_names.size() == extra:
				custom = latest_custom_names
			else:
				custom = []
				for i in extra:
					custom.append("custom_%d" % i)
		for i in raw.size():
			var is_custom := i >= builtin.size()
			var name: Variant = custom[i - builtin.size()] if is_custom else builtin[i]
			if name == null or is_nan(raw[i]):
				continue
			var bucket: Dictionary = series[1 if is_custom else 0]
			if not bucket.has(name):
				bucket[name] = []
			bucket[name].append(raw[i])
	var out := {"builtin": {}, "custom": {}}
	for k in 2:
		var target: Dictionary = out["custom" if k == 1 else "builtin"]
		for key in series[k]:
			var values: Array = series[k][key]
			var s := stats(values)
			s["last"] = values[-1]
			target[key] = s
	return out


## One page of per-frame rows, one row per frame number, ascending. Both
## streams arrive in frame order, so a merge walk finds the page without
## building every row. Render times are keyed by the RenderingServer's profile
## frame, which can trail the process frame, so a frame number may carry only
## script times or only render times.
static func per_frame_page(timing: PackedFloat64Array, render: PackedFloat64Array,
		offset: int, limit: int) -> Dictionary:
	var ts := Capture.TIMING_STRIDE
	var rs := Capture.RENDER_STRIDE
	var ti := 0
	var ri := 0
	var index := 0
	var rows := []
	while ti < timing.size() or ri < render.size():
		var t_frame := int(timing[ti]) if ti < timing.size() else -1
		var r_frame := int(render[ri]) if ri < render.size() else -1
		var take_t := ti < timing.size() and (ri >= render.size() or t_frame <= r_frame)
		var take_r := ri < render.size() and (ti >= timing.size() or r_frame <= t_frame)
		var in_page := index >= offset and rows.size() < limit
		if in_page:
			var row := {"frame": t_frame if take_t else r_frame}
			if take_t:
				row["frame_ms"] = snappedf(timing[ti + 1], 0.001)
				row["process_ms"] = snappedf(timing[ti + 2], 0.001)
				row["physics_ms"] = snappedf(timing[ti + 3], 0.001)
				row["script_ms"] = snappedf(timing[ti + 4], 0.001)
			if take_r:
				row["cpu_render_ms"] = snappedf(render[ri + 1], 0.001)
				row["gpu_render_ms"] = snappedf(render[ri + 2], 0.001)
			rows.append(row)
		if take_t:
			ti += ts
		if take_r:
			ri += rs
		index += 1
	var next: Variant = null
	if offset + rows.size() < index:
		next = offset + rows.size()
	return {"rows": rows, "offset": offset, "limit": limit, "total": index, "next_offset": next}


## avg / min / max and nearest-rank percentiles.
static func stats(values: Array) -> Dictionary:
	if values.is_empty():
		return {"count": 0}
	var sorted := values.duplicate()
	sorted.sort()
	var total := 0.0
	for v in sorted:
		total += v
	var pick := func(p: float) -> float:
		return sorted[clampi(ceili(p * sorted.size()) - 1, 0, sorted.size() - 1)]
	return {
		"count": sorted.size(),
		"avg": snappedf(total / sorted.size(), 0.0001),
		"min": snappedf(sorted[0], 0.0001),
		"p50": snappedf(pick.call(0.5), 0.0001),
		"p90": snappedf(pick.call(0.9), 0.0001),
		"p99": snappedf(pick.call(0.99), 0.0001),
		"max": snappedf(sorted[-1], 0.0001),
	}
