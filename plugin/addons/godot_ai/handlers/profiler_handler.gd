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
const MAX_CUSTOM_MONITORS := 200
const DEFAULT_PER_FRAME_LIMIT := 500
const MAX_PER_FRAME_LIMIT := 2000
## A capture whose median frame sits within this band of the vsync interval is
## reported as capped: its frame time measures the wait, not the game's cost.
const CAP_BAND_LOW := 0.9
const CAP_BAND_HIGH := 1.1
## Set on the game's ScriptEditorDebugger node while a capture of this plugin
## has the game's profilers on. The node outlives a plugin reload.
const PROFILERS_ON_META := &"_godot_ai_profilers_on"
## The game answers a toggle within a frame or two. A reply that has not come
## after this long was dropped (the game's outgoing queue was full), and the
## stream's frames are recorded anyway rather than never.
const START_MARKER_TIMEOUT_MSEC := 2000
## The game-side profilers a capture switches on; monitors need no toggle.
const NATIVE_STREAMS := {"scripts": "servers", "visual": "visual"}
## Upper bound for counts with no natural limit, such as a page offset.
const MAX_COUNT := 2147483647


## One column of numbers with running sums, so stats over the whole column or
## its newest rows cost a native slice and sort, never a script loop over the
## capture: profiler_get must stay within the editor's frame budget at the caps.
class Series extends RefCounted:
	var values := PackedFloat64Array()
	## sums[i] is values[0] + ... + values[i].
	var sums := PackedFloat64Array()
	## The same values kept in order: one native binary-search insert per
	## frame, so whole-capture percentiles are reads instead of a sort.
	var ordered := PackedFloat64Array()

	func add(v: float) -> void:
		values.append(v)
		sums.append(v if sums.is_empty() else sums[sums.size() - 1] + v)
		ordered.insert(ordered.bsearch(v), v)

	func size() -> int:
		return values.size()

	func last() -> float:
		return values[values.size() - 1]

	## Stats over the newest `count` values, or all of them when count is 0.
	## The whole column is already sorted. A tail no longer than the rest is
	## sliced and sorted natively; a longer one sorts the shorter head instead
	## and picks the tail's ranks out of `ordered` by binary search, so no
	## call sorts more than half the column.
	func stats(count: int = 0) -> Dictionary:
		var n := values.size()
		var start := 0 if count <= 0 or count >= n else n - count
		if start >= n:
			return {"count": 0}
		var total := sums[n - 1] - (sums[start - 1] if start > 0 else 0.0)
		if start == 0:
			return sorted_stats(ordered, total, true)
		var m := n - start
		if m <= start:
			return sorted_stats(values.slice(start), total)
		var head := values.slice(0, start)
		head.sort()
		return {
			"count": m,
			"avg": snappedf(total / m, 0.0001),
			"min": snappedf(_tail_at(head, 0), 0.0001),
			"p50": snappedf(_tail_at(head, _rank(0.5, m)), 0.0001),
			"p90": snappedf(_tail_at(head, _rank(0.9, m)), 0.0001),
			"p99": snappedf(_tail_at(head, _rank(0.99, m)), 0.0001),
			"max": snappedf(_tail_at(head, m - 1), 0.0001),
		}

	## The `r`-th smallest (from 0) of the values not in `head`, a sorted copy
	## of the column's first values: the first `ordered` entry with more than
	## `r` tail values at or below it.
	func _tail_at(head: PackedFloat64Array, r: int) -> float:
		var lo := 0
		var hi := ordered.size() - 1
		while lo < hi:
			var mid := (lo + hi) / 2
			var v := ordered[mid]
			if ordered.bsearch(v, false) - head.bsearch(v, false) > r:
				hi = mid
			else:
				lo = mid + 1
		return ordered[lo]

	## avg / min / max and nearest-rank percentiles of `values`, whose sum is
	## `total`. `values` is sorted here unless the caller says it already is.
	static func sorted_stats(values: PackedFloat64Array, total: float, is_sorted := false) -> Dictionary:
		var n := values.size()
		if n == 0:
			return {"count": 0}
		if not is_sorted:
			values.sort()
		return {
			"count": n,
			"avg": snappedf(total / n, 0.0001),
			"min": snappedf(values[0], 0.0001),
			"p50": snappedf(values[_rank(0.5, n)], 0.0001),
			"p90": snappedf(values[_rank(0.9, n)], 0.0001),
			"p99": snappedf(values[_rank(0.99, n)], 0.0001),
			"max": snappedf(values[n - 1], 0.0001),
		}

	static func _rank(p: float, n: int) -> int:
		return clampi(ceili(p * n) - 1, 0, n - 1)


## Everything one capture has recorded. Script functions, server steps and
## render passes are summed as frames arrive; per-frame timing and monitors
## are kept as packed columns, so memory does not grow with the capture
## beyond those columns and get() never re-decodes the capture: about 6 MB at
## the caps, plus 4 KB of median samples per distinct script function.
class Capture extends RefCounted:
	## Rows kept per stream (10 minutes at 60 fps). The frame that fills a cap
	## ends the capture (the handler switches the profilers off) with
	## truncated=true.
	const MAX_FRAMES := 36000
	## Monitor samples arrive about once a second: one hour.
	const MAX_MONITOR_FRAMES := 3600
	## Per-function samples kept for the medians (reservoir sampling).
	const MEDIAN_SAMPLES := 256

	## Script frames: the game's process frame numbers, ascending, and one
	## column per time.
	var timing_frame := PackedFloat64Array()
	var frame_ms := Series.new()
	var process_ms := Series.new()
	var physics_ms := Series.new()
	var script_ms := Series.new()
	## Render frames: the RenderingServer's profile frame numbers, ascending.
	var render_frame := PackedFloat64Array()
	var cpu_ms := Series.new()
	var gpu_ms := Series.new()
	## Script functions, one slot each in first-seen order, keyed by signature
	## ("script::line::function", or "sig_<id>" when the game never announced
	## it), not by the game's id: the game restarts its ids whenever its
	## script profiler is switched on, including from the editor's own
	## Profiler panel mid-capture. The totals are packed columns by slot.
	var function_slot := {}
	var fn_signature := PackedStringArray()
	var fn_calls := PackedInt64Array()
	var fn_self := PackedFloat64Array()
	var fn_total := PackedFloat64Array()
	var fn_seen := PackedInt64Array()
	## Median samples: slot k holds MEDIAN_SAMPLES self times, then
	## MEDIAN_SAMPLES total times, from index k * 2 * MEDIAN_SAMPLES.
	var samples := PackedFloat64Array()
	## "server/function" -> seconds summed over the script frames.
	var servers := {}
	## Visual Profiler path -> [cpu_ms_sum, gpu_ms_sum, leaf]
	var areas := {}
	## Built-in monitor index -> Series of its numeric samples.
	var monitor_series := {}
	## Custom monitor name -> Series, named as each sample arrives (the names
	## travel with the sample: the custom set can change mid-capture).
	var custom_series := {}
	## Names announced later may describe a different layout of the same width.
	var custom_unnamed := {}
	var _unnamed_width := 0
	var unresolved: Array[Series] = []
	var monitor_frames := 0
	var truncated := false
	var _rng := RandomNumberGenerator.new()

	func script_frames() -> int:
		return timing_frame.size()

	func render_frames() -> int:
		return render_frame.size()

	## The slot of a function signature, created on first sight.
	func slot_for(signature: String) -> int:
		var slot: int = function_slot.get(signature, -1)
		if slot < 0:
			slot = fn_signature.size()
			function_slot[signature] = slot
			fn_signature.append(signature)
			fn_calls.append(0)
			fn_self.append(0.0)
			fn_total.append(0.0)
			fn_seen.append(0)
			samples.resize((slot + 1) * 2 * MEDIAN_SAMPLES)
		return slot

	## One script frame's times, in seconds. False once the stream is full.
	func _add_timing(frame: float, frame_s: float, process_s: float, physics_s: float, script_s: float) -> bool:
		if script_frames() >= MAX_FRAMES:
			truncated = true
			return false
		timing_frame.append(frame)
		frame_ms.add(frame_s * 1000.0)
		process_ms.add(process_s * 1000.0)
		physics_ms.add(physics_s * 1000.0)
		script_ms.add(script_s * 1000.0)
		if script_frames() >= MAX_FRAMES:
			truncated = true
		return true

	## The handler's path, run for every frame on the editor's main thread:
	## reads the engine's ServersProfilerFrame layout (decode_servers_frame()
	## documents it) straight into the columns, with each game function id
	## mapped to its slot through `slot_by_id`, and no per-frame dictionaries.
	func add_servers_raw(raw: Array, slot_by_id: Dictionary) -> void:
		if raw.size() < 7:
			return
		if not _add_timing(float(raw[0]), float(raw[1]), float(raw[2]), float(raw[3]), float(raw[5])):
			return
		var n := raw.size()
		var idx := 7
		for _s in int(raw[6]):
			if idx + 2 > n:
				return
			var server := str(raw[idx]) + "/"
			var size := int(raw[idx + 1])
			idx += 2
			## The engine appends repeats (one "step" per physics tick) unmerged.
			for _j in int(size / 2.0):
				if idx + 2 > n:
					return
				var key := server + str(raw[idx])
				servers[key] = servers.get(key, 0.0) + float(raw[idx + 1])
				idx += 2
		if idx >= n:
			return
		var func_size := int(raw[idx])
		idx += 1
		for _f in int(func_size / 5.0):
			if idx + 5 > n:
				return
			var id := int(raw[idx])
			var slot: int = slot_by_id.get(id, -1)
			if slot < 0:
				slot = slot_for("sig_%d" % id)
				slot_by_id[id] = slot
			## _add_function(), inlined: this loop runs up to max_functions
			## times per frame.
			var self_s := float(raw[idx + 2])
			var total_s := float(raw[idx + 3])
			fn_calls[slot] += int(raw[idx + 1])
			fn_self[slot] += self_s
			fn_total[slot] += total_s
			var seen: int = fn_seen[slot] + 1
			fn_seen[slot] = seen
			var i := seen - 1
			if i >= MEDIAN_SAMPLES:
				i = _rng.randi_range(0, i)
			if i < MEDIAN_SAMPLES:
				var base := slot * 2 * MEDIAN_SAMPLES
				samples[base + i] = self_s
				samples[base + MEDIAN_SAMPLES + i] = total_s
			idx += 5

	## `f` is decode_servers_frame()'s result, with each function's id
	## replaced by its signature.
	func add_servers_frame(f: Dictionary) -> void:
		if not _add_timing(float(f.frame), f.frame_time, f.process_time, f.physics_time, f.script_time):
			return
		for server in f.servers:
			var funcs: Dictionary = f.servers[server]
			for fn in funcs:
				var key := "%s/%s" % [server, fn]
				servers[key] = servers.get(key, 0.0) + funcs[fn]
		for fn in f.functions:
			_add_function(slot_for(str(fn[0])), int(fn[1]), float(fn[2]), float(fn[3]))

	func _add_function(slot: int, calls: int, self_s: float, total_s: float) -> void:
		fn_calls[slot] += calls
		fn_self[slot] += self_s
		fn_total[slot] += total_s
		fn_seen[slot] += 1
		_sample(slot, fn_seen[slot], self_s, total_s)

	func function_count() -> int:
		return fn_signature.size()

	## `v` is decode_visual_frame()'s result.
	func add_visual_frame(v: Dictionary) -> void:
		## The game sends the RenderingServer's last profile every tick, so a
		## tick that drew nothing new (low-processor mode, an unchanged scene)
		## repeats the previous frame number. Count each render once.
		var frame := float(v.frame)
		if not render_frame.is_empty() and frame <= render_frame[render_frame.size() - 1]:
			return
		if render_frames() >= MAX_FRAMES:
			truncated = true
			return
		render_frame.append(frame)
		cpu_ms.add(v.cpu_ms)
		gpu_ms.add(v.gpu_ms)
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

	## `raw` holds the built-in monitors in Performance.Monitor order, then the
	## custom ones in the order `names` lists them.
	func add_monitor_frame(names: Array, raw: Array, builtin_count: int = Performance.MONITOR_MAX) -> void:
		if monitor_frames >= MAX_MONITOR_FRAMES:
			truncated = true
			return
		monitor_frames += 1
		for i in mini(raw.size(), builtin_count):
			if raw[i] is int or raw[i] is float:
				var series: Series = monitor_series.get(i)
				if series == null:
					series = Series.new()
					monitor_series[i] = series
				series.add(float(raw[i]))
		var count := raw.size() - builtin_count
		var named := names.size() == count
		# Once the layout changes, later names cannot identify those columns.
		if not custom_unnamed.is_empty() and count != _unnamed_width:
			finish_unnamed_layout()
		if count > 0 and not named:
			_unnamed_width = count
		for i in maxi(count, 0):
			var value: Variant = raw[builtin_count + i]
			if not (value is int or value is float):
				continue
			var columns: Dictionary = custom_series if named else custom_unnamed
			var key: Variant = str(names[i]) if named else i
			var series: Series = columns.get(key)
			if series == null:
				series = Series.new()
				columns[key] = series
			series.add(float(value))
		if monitor_frames >= MAX_MONITOR_FRAMES:
			truncated = true

	## Retain unidentified columns under placeholders across layout changes.
	func finish_unnamed_layout() -> void:
		for series in custom_unnamed.values():
			unresolved.append(series)
		custom_unnamed.clear()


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
	func function_samples(slot: int, which: int) -> PackedFloat64Array:
		var base: int = slot * 2 * MEDIAN_SAMPLES + which * MEDIAN_SAMPLES
		return samples.slice(base, base + mini(fn_seen[slot], MEDIAN_SAMPLES))


var _debugger_plugin: EditorDebuggerPlugin
## Testing seam: returns {session, debugger} for the game to profile, or {}.
var _target_finder: Callable
var _debugger: Object = null
var _session: Object = null
var _capturing := false
var _profilers: Array[String] = []
var _started_msec := 0
var _stopped_msec := 0
var _stop_timer: SceneTreeTimer
var _game_exited := false
var _dropped_frames := 0
## The game answers every toggle, in order on the one stream it sends
## everything on: "servers:profile_total" for each script profiler "off",
## "visual:hardware_info" for each visual toggle, on or off. These count the
## answers _owed_session still owes for every toggle this handler sent it
## (start, stop, a narrower restart, the cap), not just the latest start's:
## until they arrive, frames on that stream were sent before the latest
## toggle and are dropped. After a stop the handler keeps listening only
## until the game has answered (or START_MARKER_TIMEOUT_MSEC passes), so a
## stop's answers cannot open a following start's gates.
var _owed_session: Object = null
var _owed_totals := 0
var _owed_infos := 0
var _owed_since_msec := 0
## Streams whose answer never came (START_MARKER_TIMEOUT_MSEC): recorded
## anyway, so a few frames from before the start may be included.
var _start_marker_lost: Array[String] = []
## The newest render frame number from before this start. After a restart
## the game can re-send the old capture's last cached render profile (a tick
## that drew nothing new), and anything at or below this is that.
var _render_floor := -1.0
## Something else (the editor's Profiler panel) switched the game's script
## profiler off mid-capture: an unrequested "servers:profile_total" arrived.
var _scripts_interrupted := false

var _capture := Capture.new()
## The game's function id -> its slot in _capture, from the signatures the
## game announces before the first frame that uses each id.
var _slot_by_id := {}
## Signatures that arrived while the script stream waited for an answer
## (id -> signature), since the last answer. The game announces each id once,
## so if that answer was lost they name the capture's functions; see _gate.
var _held_signatures := {}
var _custom_monitor_names: Array = []
var _game_threads := 0
## The helper snapshots the running game's settings at capture start. Match
## the request id so a reply from an interrupted/restarted capture cannot
## replace the new capture's metadata.
var _monitor_request_id := 0
var _game_frame_cap := {}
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
	var max_functions: Variant = _int_param(params, "max_functions", DEFAULT_FUNCTIONS, MIN_FUNCTIONS, MAX_FUNCTIONS)
	if max_functions is Dictionary:
		return max_functions
	var include_native := bool(params.get("include_native", false))

	## Gate on an attached debugger session, not EditorInterface.is_playing_scene():
	## a game launched outside the editor (--remote-debug with Keep Debug Server
	## Open) has an active session while is_playing_scene() is false.
	var target: Dictionary = _target_finder.call()
	if target.is_empty():
		return _not_running()
	## Refused before a running capture is touched: a game parked at a
	## debugger break runs no frames, so it would record nothing.
	if _is_breaked(target.session):
		return _paused_error()

	var restarted := _capturing
	if _capturing and target.session != _session:
		_toggle(false)
	_disconnect()
	_reset()
	_connect_target(target)
	# A previous plugin may have left streams running. The new start
	# already sends an off request for every stream in its selection.
	_stop_marked_streams(profilers)
	_profilers = profilers
	_capturing = true
	_started_msec = Time.get_ticks_msec()
	_toggle(true, [max_functions, include_native])
	_request_monitor_names()
	return {"data": _status_data().merged({"restarted": restarted})}


func profiler_stop(_params: Dictionary) -> Dictionary:
	## A game that exited with its `stopped` signal missed is reported as exited.
	_check_session()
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
	var ints := {}
	for spec in [
		["top_n", 20, 1, MAX_TOP_N],
		["last_frames", 0, 0, MAX_COUNT],
		["per_frame_offset", 0, 0, MAX_COUNT],
		["per_frame_limit", DEFAULT_PER_FRAME_LIMIT, 1, MAX_PER_FRAME_LIMIT],
		["custom_monitors_offset", 0, 0, MAX_COUNT],
	]:
		var value: Variant = _int_param(params, spec[0], spec[1], spec[2], spec[3])
		if value is Dictionary:
			return value
		ints[spec[0]] = value
	var top_n: int = ints.top_n
	var last_frames: int = ints.last_frames
	var page_offset: int = ints.per_frame_offset
	var page_limit: int = ints.per_frame_limit
	var sort_by := str(params.get("sort_by", "self"))
	var per_frame := bool(params.get("per_frame", false))
	if sort_by not in VALID_SORT_KEYS:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
			"Invalid sort_by '%s' — use one of %s" % [sort_by, VALID_SORT_KEYS])
	_check_session()
	if _capturing and per_frame and page_offset > 0:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "per_frame_offset must be 0 during capture. Stop and read from offset 0 for stable pagination.")
	var data := _status_data()
	data["frame_times"] = summarize_timing(_capture, last_frames)
	data["functions"] = summarize_functions(_capture, top_n, sort_by)
	data["servers"] = summarize_servers(_capture.servers, _capture.script_frames())
	data["visual"] = summarize_visual(_capture, last_frames)
	var monitors := summarize_monitors(_capture, ints.custom_monitors_offset)
	var fps: Variant = monitors.builtin.get("time_fps", {}).get("p50")
	if _game_frame_cap.is_empty():
		data["frame_cap"] = frame_cap(
			ProjectSettings.get_setting("application/run/max_fps", 0),
			ProjectSettings.get_setting("display/window/vsync/vsync_mode", DisplayServer.VSYNC_ENABLED),
			DisplayServer.screen_get_refresh_rate(),
			data.frame_times.frame_ms.get("p50", 0.0), fps, "editor")
	else:
		data["frame_cap"] = frame_cap(
			_game_frame_cap.max_fps, _game_frame_cap.vsync_mode, _game_frame_cap.refresh_rate,
			data.frame_times.frame_ms.get("p50", 0.0), fps, "game")
	data["monitors"] = monitors.builtin
	data["custom_monitors"] = monitors.custom
	data["custom_monitors_page"] = monitors.custom_page
	data["hardware"] = _hardware
	if per_frame:
		var page := per_frame_page(_capture, last_frames, page_offset, page_limit)
		page["requires_stop"] = _capturing and page.next_offset != null
		if _capturing:
			page.next_offset = null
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
	_owed_totals = 0
	_owed_infos = 0
	_disconnect()
	_session = null
	_capture = Capture.new()


# --- capture -----------------------------------------------------------------

func _on_debug_data(msg: String, data: Array) -> void:
	if _gate(msg, data) or not _capturing:
		return
	match msg:
		"servers:function_signature":
			## The game announces each id before the first frame that uses it,
			## so the current table names each frame's functions.
			if data.size() == 2:
				_slot_by_id[int(data[1])] = _capture.slot_for(str(data[0]))
		"servers:profile_frame":
			if "scripts" in _profilers:
				if is_impossible_servers_frame(data, _game_threads):
					_dropped_frames += 1
				else:
					_capture.add_servers_raw(data, _slot_by_id)
		"servers:profile_total":
			if "scripts" in _profilers:
				_scripts_interrupted = true
		"visual:profile_frame":
			if "visual" in _profilers:
				var v := decode_visual_frame(data)
				if not v.is_empty() and float(v.frame) > _render_floor:
					_capture.add_visual_frame(v)
					_render_floor = maxf(_render_floor, float(v.frame))
		"visual:hardware_info":
			_set_hardware(data)
		"performance:profile_names", "mcp:monitor_names_response":
			if msg == "mcp:monitor_names_response" and data.size() > 2:
				# Old helpers reply with names and (optionally) thread count only.
				# New replies must match the request made for this capture.
				if data.size() != 4 or not data[3] is int \
						or _monitor_request_id <= 0 or data[3] != _monitor_request_id:
					return
				if _game_frame_cap.is_empty():
					_game_frame_cap = validate_frame_cap_settings(data[2])
			if data.size() >= 1 and data[0] is Array:
				_capture.finish_unnamed_layout()
				_custom_monitor_names = (data[0] as Array).map(func(n): return str(n))
				if msg == "mcp:monitor_names_response" and data.size() > 1 and data[1] is int:
					_game_threads = data[1]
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


## Before the game's answers to the toggles sent to it: everything on that
## stream was sent before the latest toggle, under old signature ids. Returns
## true when `msg` is used up here. After a stop, ends the listening once the
## game has answered.
func _gate(msg: String, data: Array) -> bool:
	var used := false
	if _owed_totals > 0 and msg.begins_with("servers:"):
		if msg == "servers:profile_total":
			_owed_totals -= 1
			## Signatures before an answer belong to the stream it ends.
			_held_signatures.clear()
			used = true
		elif _answer_overdue("scripts", msg == "servers:profile_frame" or msg == "servers:function_signature"):
			_owed_totals = 0
			## The answer was lost: the signatures held since the last answer
			## include the new stream's, sent once each and newest last.
			for id in _held_signatures:
				_slot_by_id[id] = _capture.slot_for(_held_signatures[id])
			_held_signatures.clear()
		else:
			if msg == "servers:function_signature" and data.size() == 2:
				_held_signatures[int(data[1])] = str(data[0])
			used = true
	elif _owed_infos > 0 and msg.begins_with("visual:"):
		if msg == "visual:hardware_info":
			_owed_infos -= 1
			_set_hardware(data)
			used = true
		elif _answer_overdue("visual", msg == "visual:profile_frame"):
			_owed_infos = 0
		else:
			if msg == "visual:profile_frame" and data.size() > 0:
				_render_floor = maxf(_render_floor, float(data[0]))
			used = true
	if not _capturing:
		if _owed_totals + _owed_infos == 0 or _overdue():
			_end_drain()
		return true
	return used


## A stream frame while the stream still waits for an answer: past the
## timeout the answer was lost, so the stream records from here on and the
## capture says its start boundary is uncertain.
func _answer_overdue(stream: String, is_frame: bool) -> bool:
	if not is_frame or not _capturing or not _overdue():
		return false
	if stream in _profilers and stream not in _start_marker_lost:
		_start_marker_lost.append(stream)
	return true


func _overdue() -> bool:
	return Time.get_ticks_msec() - _owed_since_msec >= START_MARKER_TIMEOUT_MSEC


func _set_hardware(data: Array) -> void:
	if data.size() == 2:
		_hardware = {"cpu": str(data[0]), "gpu": str(data[1])}


## Mirrors the panels' Start/Stop buttons (ScriptEditorDebugger::_profiler_activate):
## "servers" carries [max_functions, include_native]; "visual" takes no options.
## Performance monitors are always on in a debug game, so they need no toggle.
## Switching on sends "off" first, even to a profiler that is already off:
## the game answers every "off" (Godot's ServersProfiler and VisualProfiler
## toggles), which marks where the old stream ends; see _on_debug_data.
func _toggle(enable: bool, servers_opts: Array = []) -> void:
	_mark_profilers_on(_debugger, enable, _profilers)
	if _session == null or not is_instance_valid(_session) or not _session.is_active():
		return
	if "scripts" in _profilers:
		_send("servers", false)
		if enable:
			_send("servers", true, servers_opts)
	if "visual" in _profilers:
		_send("visual", false)
		if enable:
			_send("visual", true)


## Sends one toggle to the game and counts the answer it owes for it.
func _send(profiler: String, enable: bool, opts: Array = []) -> void:
	if _owed_session != _session:
		_owed_session = _session
		_owed_totals = 0
		_owed_infos = 0
	if profiler == "servers" and not enable:
		_owed_totals += 1
	elif profiler == "visual":
		_owed_infos += 1
	_owed_since_msec = Time.get_ticks_msec()
	_session.toggle_profiler(profiler, enable, opts)


## The engine announces custom monitor names only when the set changes, usually
## once at boot, before any capture. The game helper re-sends them on request;
## a game without the helper keeps placeholder names (custom_0, ...) and
## editor-sourced frame-cap metadata. A visual-only capture needs cap metadata
## too. The timestamp also distinguishes requests across plugin reloads.
func _request_monitor_names() -> void:
	if _session != null and _session.has_method("send_message"):
		_monitor_request_id = maxi(Time.get_ticks_usec(), _monitor_request_id + 1)
		_session.send_message("mcp:monitor_names", [_monitor_request_id])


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
	if target.session == null or not target.session.is_active():
		_mark_profilers_on(debugger, false)
		return false
	_disconnect()
	_connect_target(target)
	_stop_marked_streams([])
	_drain_replies()
	return true


func _connect_target(target: Dictionary) -> void:
	# The renderer counter belongs to the running game. A recovery stop
	# can attach to a new game while the old capture is still readable.
	if target.session != _session:
		_render_floor = -1.0
	_session = target.session
	_debugger = target.debugger
	_debugger.connect("debug_data", _on_debug_data)
	if _session.has_signal("stopped"):
		_session.stopped.connect(_on_session_stopped)


func _stop_marked_streams(restarting: Array) -> void:
	if not _debugger.has_meta(PROFILERS_ON_META):
		return
	var streams: Variant = _debugger.get_meta(PROFILERS_ON_META)
	if not streams is Array:
		streams = NATIVE_STREAMS.keys()
	_mark_profilers_on(_debugger, false)
	for stream in streams:
		if NATIVE_STREAMS.has(stream) and stream not in restarting:
			_send(NATIVE_STREAMS[stream], false)


## Marks the game's debugger node with the game-side profilers a capture of
## ours switched on; a monitors-only capture switches none on and leaves none.
static func _mark_profilers_on(debugger: Object, on: bool, profilers: Array = []) -> void:
	if debugger == null or not is_instance_valid(debugger):
		return
	var streams := []
	for p in profilers:
		if NATIVE_STREAMS.has(p):
			streams.append(p)
	if on and not streams.is_empty():
		debugger.set_meta(PROFILERS_ON_META, streams)
	elif debugger.has_meta(PROFILERS_ON_META):
		debugger.remove_meta(PROFILERS_ON_META)


## Ends the capture. The listener stays only while the game still owes
## answers to toggles sent to it (see _gate), so they cannot reach the next
## capture.
func _finish() -> void:
	_capturing = false
	_stopped_msec = Time.get_ticks_msec()
	_mark_profilers_on(_debugger, false)
	_drain_replies()


func _drain_replies() -> void:
	if _owed_totals + _owed_infos == 0 or _owed_session != _session:
		_end_drain()
	else:
		# A game at a debugger break might never send another packet.
		_stop_timer = (Engine.get_main_loop() as SceneTree).create_timer(START_MARKER_TIMEOUT_MSEC / 1000.0)
		_stop_timer.timeout.connect(_end_drain)


func _end_drain() -> void:
	_owed_totals = 0
	_owed_infos = 0
	_disconnect_stream()


func _disconnect_stream() -> void:
	if _stop_timer != null and _stop_timer.timeout.is_connected(_end_drain):
		_stop_timer.timeout.disconnect(_end_drain)
	_stop_timer = null
	if _debugger != null and is_instance_valid(_debugger) and _debugger.is_connected("debug_data", _on_debug_data):
		_debugger.disconnect("debug_data", _on_debug_data)
	_debugger = null


# Keep the stopped signal until the game exits, even between captures.
# Godot can reuse the debugger tab for a new game with frame numbers from zero.
func _disconnect() -> void:
	_disconnect_stream()
	if _session != null and is_instance_valid(_session) and _session.has_signal("stopped") \
			and _session.stopped.is_connected(_on_session_stopped):
		_session.stopped.disconnect(_on_session_stopped)


func _reset() -> void:
	_capture = Capture.new()
	_custom_monitor_names = []
	_game_threads = 0
	_game_frame_cap = {}
	_hardware = {}
	_game_exited = false
	_dropped_frames = 0
	_stopped_msec = 0
	_slot_by_id = {}
	_held_signatures = {}
	_start_marker_lost = []
	_scripts_interrupted = false


## The game exiting mid-capture closes the session: end the capture there and
## keep the data, so a later profiler_get still reads it. The session's
## `stopped` signal ends it on time; the poll covers a missed signal.
func _check_session() -> void:
	if not _capturing and _stop_timer != null and _overdue():
		_end_drain()
	if _capturing and (_session == null or not is_instance_valid(_session) or not _session.is_active()):
		_on_session_stopped()


func _on_session_stopped() -> void:
	if _capturing:
		_game_exited = true
		_finish()
	## A game that is gone owes nothing.
	_owed_totals = 0
	_owed_infos = 0
	_disconnect()
	_session = null
	_owed_session = null


func _status_data() -> Dictionary:
	var end_msec := Time.get_ticks_msec() if _capturing else _stopped_msec
	var out := {
		"capturing": _capturing,
		"profilers": _profilers,
		"duration_s": snappedf(maxf(0.0, (end_msec - _started_msec) / 1000.0), 0.001) if _started_msec > 0 else 0.0,
		"frames": {
			"scripts": _capture.script_frames(),
			"visual": _capture.render_frames(),
			"monitors": _capture.monitor_frames,
		},
		"dropped_frames": _dropped_frames,
		"truncated": _capture.truncated,
		"game_exited": _game_exited,
		"scripts_interrupted": _scripts_interrupted,
		"start_marker_lost": _start_marker_lost,
	}
	## A capture that is running while the game sits at a break records
	## nothing until it resumes; say so instead of returning flat counts.
	if _capturing and _is_breaked(_session):
		var paused: Dictionary = _paused_error().error
		out["game_paused"] = {"sub_code": paused.data.sub_code, "message": paused.message}
	return out


## batch_execute hands params to the plugin without the server's checks, so
## each count is checked here: a whole number (JSON can send 500.0) in range.
static func _int_param(params: Dictionary, key: String, default: int, low: int, high: int) -> Variant:
	var value: Variant = params.get(key, default)
	if typeof(value) != TYPE_INT and typeof(value) != TYPE_FLOAT:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "%s must be a whole number (got %s)" % [key, value])
	if typeof(value) == TYPE_FLOAT and (not is_finite(value) or value != floor(value)):
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "%s must be a whole number (got %s)" % [key, value])
	if value < low or value > high:
		var limit := "%d..%d" % [low, high] if high < MAX_COUNT else ">= %d" % low
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "%s must be %s (got %s)" % [key, limit, value])
	return int(value)


static func _is_breaked(session: Object) -> bool:
	return session != null and is_instance_valid(session) and session.has_method("is_breaked") \
		and session.is_active() and session.is_breaked()


## EVAL_GAME_NOT_READY with the GAME_NOT_READY_BREAK sub-code (#1354). The
## debugger plugin's explanation adds the break reason and recent errors when
## it tracks the run; a game launched outside the editor gets the plain form.
func _paused_error() -> Dictionary:
	if _debugger_plugin != null and _debugger_plugin.has_method("get_game_status"):
		var status: Dictionary = _debugger_plugin.call("get_game_status")
		if str(status.get("status", "")) == "break":
			return _debugger_plugin.call("_explain_not_live", status, ErrorCodes.EVAL_GAME_NOT_READY)
	return ErrorCodes.make_game_not_ready(ErrorCodes.GAME_NOT_READY_SUB_BREAK,
		"The game is paused at a debugger break, so it runs no frames to profile. Resume it from the editor's Debugger panel, then retry.")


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
	var bound := int(_debugger_plugin.call("bound_game_session_id")) \
		if _debugger_plugin.has_method("bound_game_session_id") else -1
	var session_id := pick_session_id(sessions, bound)
	if session_id == -1:
		return {}
	var debuggers: Array[Node] = []
	_collect_debuggers(EditorInterface.get_base_control(), debuggers)
	var debugger := match_debugger(debuggers, session_id)
	if debugger == null:
		return {}
	return {"session": sessions[session_id], "debugger": debugger}


## The bound game's session when it is active, else the first active one, else -1.
static func pick_session_id(sessions: Array, bound: int) -> int:
	if bound >= 0 and bound < sessions.size() and sessions[bound] != null and sessions[bound].is_active():
		return bound
	for i in sessions.size():
		if sessions[i] != null and sessions[i].is_active():
			return i
	return -1


## The ScriptEditorDebugger in the debugger tab `session_id`: the editor adds
## a tab and a session together and never removes either, so the tab index
## is the session id (EditorDebuggerNode::_add_debugger, plugins_capture).
static func match_debugger(debuggers: Array[Node], session_id: int) -> Node:
	for dbg in debuggers:
		var parent := dbg.get_parent()
		var index := (parent as TabContainer).get_tab_idx_from_control(dbg) if parent is TabContainer else dbg.get_index()
		if (index == session_id or debuggers.size() == 1) and dbg.has_signal("debug_data"):
			return dbg
	return null


static func _collect_debuggers(node: Node, out: Array[Node]) -> void:
	if node == null:
		return
	if node.get_class() == "ScriptEditorDebugger":
		out.append(node)
		return
	for child in node.get_children():
		_collect_debuggers(child, out)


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
## average. Without a reply from the game, we cannot infer its CPU count.
static func is_impossible_servers_frame(raw: Array, threads: int) -> bool:
	return threads > 0 and raw.size() >= 7 and float(raw[5]) > float(raw[1]) * threads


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


## Frame time stats over the newest `last_frames` script frames (all at 0).
static func summarize_timing(capture: Capture, last_frames: int = 0) -> Dictionary:
	return {
		"frame_ms": capture.frame_ms.stats(last_frames),
		"process_ms": capture.process_ms.stats(last_frames),
		"physics_ms": capture.physics_ms.stats(last_frames),
		"script_ms": capture.script_ms.stats(last_frames),
	}


## Whether frame time is measuring the vsync wait rather than the game. With
## vsync on (enabled or adaptive) the frame waits for the screen inside the
## timed part of the main loop, so frame time sits at the refresh interval.
## max_fps is reported but not part of the cap: Godot adds its delay after
## measuring frame time, so frame time stays the game's own cost under it.
## The source is the game's capture-start snapshot, or the editor fallback.
## fps_limited is a separate, approximate indication from the FPS monitor;
## it is unknown without a positive measured FPS sample.
static func frame_cap(max_fps: int, vsync_mode: int, refresh_rate: float, frame_ms_p50: float,
		fps_p50: Variant = null, source := "editor") -> Dictionary:
	var cap_ms := 0.0
	var vsync_caps := vsync_mode == DisplayServer.VSYNC_ENABLED or vsync_mode == DisplayServer.VSYNC_ADAPTIVE
	if vsync_caps and refresh_rate > 0.0:
		cap_ms = 1000.0 / refresh_rate
	var capped := cap_ms > 0.0 and frame_ms_p50 >= cap_ms * CAP_BAND_LOW and frame_ms_p50 <= cap_ms * CAP_BAND_HIGH
	var fps_limited: Variant = null
	if (fps_p50 is int or fps_p50 is float) and is_finite(float(fps_p50)) and fps_p50 > 0:
		fps_limited = max_fps > 0 and fps_p50 >= max_fps * CAP_BAND_LOW and fps_p50 <= max_fps * CAP_BAND_HIGH
	return {
		"max_fps": max_fps,
		"vsync_mode": ["disabled", "enabled", "adaptive", "mailbox"][clampi(vsync_mode, 0, 3)],
		"refresh_rate": snappedf(refresh_rate, 0.01),
		"cap_ms": snappedf(cap_ms, 0.001),
		"capped": capped,
		"source": source,
		"fps_limited": fps_limited,
	}


## A partial/malformed helper reply is not evidence of game settings. An
## unknown refresh rate (-1) is valid (e.g. a headless game).
static func validate_frame_cap_settings(value: Variant) -> Dictionary:
	if not value is Dictionary:
		return {}
	var max_fps: Variant = value.get("max_fps")
	var vsync: Variant = value.get("vsync_mode")
	var refresh: Variant = value.get("refresh_rate")
	if not max_fps is int or max_fps < 0 or not vsync is int or vsync < 0 or vsync > 3:
		return {}
	if not (refresh is int or refresh is float) or not is_finite(float(refresh)):
		return {}
	if refresh < 0.0 and refresh != -1.0:
		return {}
	return {"max_fps": max_fps, "vsync_mode": vsync, "refresh_rate": float(refresh)}


## Per-function totals over the capture. Averages divide by every script
## frame, so a function absent from a frame counts as zero there; the medians
## are over (a uniform sample of) the frames the function ran in. Only the
## top_n rows are described and get medians.
## The top_n functions by `sort_by`. The cut-off value comes from a native
## sort of the column; only the functions at or above it are sorted in script.
static func summarize_functions(capture: Capture, top_n: int, sort_by: String) -> Array:
	var frame_count := capture.script_frames()
	var count := capture.function_count()
	if frame_count == 0 or count == 0:
		return []
	var column: Variant = {"self": capture.fn_self, "total": capture.fn_total, "calls": capture.fn_calls}[sort_by]
	var sorted: Variant = column.duplicate()
	sorted.sort()
	var cutoff: Variant = sorted[maxi(count - top_n, 0)]
	var slots := []
	for slot in count:
		if capture.fn_seen[slot] > 0 and column[slot] >= cutoff:
			slots.append(slot)
	slots.sort_custom(func(a, b): return column[a] > column[b] or (column[a] == column[b] and a < b))
	var rows := []
	for slot in slots.slice(0, top_n):
		var self_s: float = capture.fn_self[slot]
		var total_s: float = capture.fn_total[slot]
		var calls: int = capture.fn_calls[slot]
		var row := _describe_signature(capture.fn_signature[slot])
		row["calls"] = calls
		row["self_ms"] = snappedf(self_s * 1000.0, 0.0001)
		row["total_ms"] = snappedf(total_s * 1000.0, 0.0001)
		row["self_ms_per_frame"] = snappedf(self_s * 1000.0 / frame_count, 0.0001)
		row["total_ms_per_frame"] = snappedf(total_s * 1000.0 / frame_count, 0.0001)
		row["self_ms_median"] = snappedf(_median(capture.function_samples(slot, 0)) * 1000.0, 0.0001)
		row["total_ms_median"] = snappedf(_median(capture.function_samples(slot, 1)) * 1000.0, 0.0001)
		row["calls_per_frame"] = snappedf(float(calls) / frame_count, 0.01)
		row["frames_seen"] = capture.fn_seen[slot]
		rows.append(row)
	return rows


static func _median(values: PackedFloat64Array) -> float:
	if values.is_empty():
		return 0.0
	var sorted := values.duplicate()
	sorted.sort()
	return sorted[clampi(ceili(0.5 * sorted.size()) - 1, 0, sorted.size() - 1)]


## Signatures read "script::line::function"; built-in scripts carry an extra
## "::" in their path (ScriptEditorDebugger::_msg_servers_profile_common). A
## function the game never announced arrives as "sig_<id>" and stays so.
static func _describe_signature(signature: String) -> Dictionary:
	var parts := signature.split("::")
	if parts.size() == 3:
		return {"function": parts[2], "script": parts[0], "line": parts[1].to_int()}
	if parts.size() == 4:
		return {"function": parts[3], "script": parts[0] + "::" + parts[1], "line": parts[2].to_int()}
	return {"function": signature, "script": "", "line": 0}


## Average ms per frame for each server function (physics, navigation, ...).
static func summarize_servers(sums: Dictionary, frame_count: int) -> Dictionary:
	var out := {}
	if frame_count == 0:
		return out
	for key in sums:
		out[key] = snappedf(sums[key] * 1000.0 / frame_count, 0.0001)
	return out


## Render CPU/GPU stats over the newest `last_frames` render frames (all at
## 0), and the most expensive passes and categories averaged over the whole
## capture.
static func summarize_visual(capture: Capture, last_frames: int = 0) -> Dictionary:
	var frame_count := capture.render_frames()
	var areas := []
	if frame_count > 0:
		for path in capture.areas:
			var acc: Array = capture.areas[path]
			areas.append({
				"path": path,
				"leaf": acc[2],
				"cpu_ms": snappedf(acc[0] / frame_count, 0.0001),
				"gpu_ms": snappedf(acc[1] / frame_count, 0.0001),
			})
	areas.sort_custom(func(a, b): return a.gpu_ms + a.cpu_ms > b.gpu_ms + b.cpu_ms)
	return {
		"cpu_ms": capture.cpu_ms.stats(last_frames),
		"gpu_ms": capture.gpu_ms.stats(last_frames),
		"areas": areas.slice(0, MAX_AREAS),
		"areas_total": areas.size(),
	}


## Built-in monitors come from their per-index columns. Each custom sample is
## [custom_names, values] in the order the game announced the names; a sample
## recorded before its names arrived takes the latest names when their count
## matches, otherwise placeholders (custom_0, ...), so no value is silently
## dropped. Returns {"builtin": {name: stats}, "custom": {id: stats}}: custom
## monitor IDs are kept apart from the built-in names, as the editor's own
## Monitors panel does, since a game may register a custom ID such as "time_fps".
## Custom monitors come back in name order, MAX_CUSTOM_MONITORS at a time from
## `custom_offset`: a game that keeps adding monitor IDs could otherwise grow
## the reply past the editor's outbound limit. Values that never got names
## (a game without the helper) are reported as custom_0, custom_1, ...
static func summarize_monitors(capture: Capture, custom_offset: int = 0) -> Dictionary:
	var builtin_names := monitor_names()
	var out := {"builtin": {}, "custom": {}}
	for index in capture.monitor_series:
		var series: Series = capture.monitor_series[index]
		if index >= builtin_names.size() or builtin_names[index] == null:
			continue
		var s := series.stats()
		s["last"] = series.last()
		out.builtin[builtin_names[index]] = s
	## Placeholders keep the game's monitor order for the current layout;
	## columns from an earlier layout take the free names after them.
	var custom: Dictionary = capture.custom_series.duplicate()
	var leftovers: Array = capture.unresolved.duplicate()
	for i in capture.custom_unnamed:
		if custom.has("custom_%d" % i):
			leftovers.push_front(capture.custom_unnamed[i])
		else:
			custom["custom_%d" % i] = capture.custom_unnamed[i]
	var next_id := 0
	for series in leftovers:
		while custom.has("custom_%d" % next_id):
			next_id += 1
		custom["custom_%d" % next_id] = series
		next_id += 1
	var names_sorted := custom.keys()
	names_sorted.sort()
	var page := names_sorted.slice(custom_offset, custom_offset + MAX_CUSTOM_MONITORS)
	for name in page:
		var series: Series = custom[name]
		var s := series.stats()
		s["last"] = series.last()
		out.custom[name] = s
	var next := custom_offset + page.size()
	out["custom_page"] = {
		"offset": custom_offset,
		"total": names_sorted.size(),
		"next_offset": next if next < names_sorted.size() else null,
	}
	return out


## The engine counts process ticks and rendered frames independently. List
## the selected script rows first, then visual rows, preserving both clocks.
static func per_frame_page(capture: Capture, last_frames: int, offset: int, limit: int) -> Dictionary:
	var ts := _tail_start(capture.script_frames(), last_frames)
	var rs := _tail_start(capture.render_frames(), last_frames)
	var scripts := capture.script_frames() - ts
	var total := scripts + capture.render_frames() - rs
	var rows := []
	for pos in range(offset, mini(offset + limit, total)):
		if pos < scripts:
			var i := ts + pos
			rows.append({
				"stream": "scripts", "frame": int(capture.timing_frame[i]),
				"frame_ms": snappedf(capture.frame_ms.values[i], 0.001),
				"process_ms": snappedf(capture.process_ms.values[i], 0.001),
				"physics_ms": snappedf(capture.physics_ms.values[i], 0.001),
				"script_ms": snappedf(capture.script_ms.values[i], 0.001),
			})
		else:
			var i := rs + pos - scripts
			rows.append({
				"stream": "visual", "frame": int(capture.render_frame[i]),
				"cpu_render_ms": snappedf(capture.cpu_ms.values[i], 0.001),
				"gpu_render_ms": snappedf(capture.gpu_ms.values[i], 0.001),
			})
	var next := offset + rows.size()
	return {"rows": rows, "offset": offset, "limit": limit, "total": total, "next_offset": next if next < total else null}


static func _tail_start(size: int, count: int) -> int:
	return 0 if count <= 0 or count >= size else size - count


## avg / min / max and nearest-rank percentiles.
static func stats(values: Array) -> Dictionary:
	var total := 0.0
	for v in values:
		total += v
	return Series.sorted_stats(PackedFloat64Array(values), total)
