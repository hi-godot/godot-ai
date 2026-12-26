@tool
extends McpTestSuite

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const ProfilerHandler := preload("res://addons/godot_ai/handlers/profiler_handler.gd")

## Raw messages in the exact layouts the engine sends (ServersDebugger
## ServersProfilerFrame / VisualProfilerFrame serialize, 4.7-stable).
const SERVERS_FRAME := [
	10, 0.016, 0.010, 0.002, 0.0166, 0.003,
	1, "physics_3d", 2, "step", 0.001,
	10, 0, 2, 0.002, 0.003, 0.0, 1, 1, 0.001, 0.001, 0.0,
]
const VISUAL_FRAME := [
	10, 15,
	"Begin", 0.0, 0.0,
	"> Render", 1.0, 1.5,
	"Pass A", 1.0, 1.5,
	"<", 3.0, 4.0,
	"End", 3.5, 4.5,
]

var _handler
var _live_debugger_plugin = null


func suite_name() -> String:
	return "profiler"


func suite_setup(ctx: Dictionary) -> void:
	## The running plugin's debugger plugin, for the editor contract test.
	var dispatcher = ctx.get("dispatcher")
	if dispatcher != null and dispatcher._lazy_handler_specs.has("profiler"):
		_live_debugger_plugin = dispatcher._lazy_handler_specs["profiler"].args[0]


func setup() -> void:
	_handler = ProfilerHandler.new(null)


func _servers_frame(frame: int, frame_time: float = 0.016) -> Array:
	var raw := SERVERS_FRAME.duplicate()
	raw[0] = frame
	raw[1] = frame_time
	return raw


func _visual_frame(frame: int) -> Array:
	var raw := VISUAL_FRAME.duplicate()
	raw[0] = frame
	return raw


func _monitor_frame(custom: Array) -> Array:
	var values := []
	values.resize(Performance.MONITOR_MAX)
	values.fill(0)
	values.append_array(custom)
	return values


## A stand-in for the attached session: what a game launched outside the editor
## (--remote-debug + Keep Debug Server Open) looks like, with no editor play.
func _fake_session() -> Object:
	var script := GDScript.new()
	script.source_code = """extends RefCounted
signal stopped
var calls: Array = []
var sent: Array = []
var active := true
var breaked := false
func is_active() -> bool:
	return active
func is_breaked() -> bool:
	return breaked
func toggle_profiler(profiler: String, enable: bool, data: Array = []) -> void:
	calls.append([profiler, enable, data])
func send_message(message: String, data: Array) -> void:
	sent.append([message, data])
"""
	script.reload()
	return script.new()


func _fake_debugger() -> Node:
	var debugger := Node.new()
	debugger.add_user_signal("debug_data")
	track(debugger)
	return debugger


# --- decoding ------------------------------------------------------------------

func test_decode_servers_frame_reads_engine_layout() -> void:
	var f: Dictionary = ProfilerHandler.decode_servers_frame(SERVERS_FRAME)
	assert_eq(f.frame, 10)
	assert_eq(f.frame_time, 0.016)
	assert_eq(f.servers["physics_3d"]["step"], 0.001)
	assert_eq(f.functions.size(), 2)
	assert_eq(f.functions[0], [0, 2, 0.002, 0.003])


func test_repeated_server_functions_in_a_frame_add_up() -> void:
	var two_steps := SERVERS_FRAME.slice(0, 7)
	two_steps.append_array(["physics_3d", 4, "step", 0.001, "step", 0.002])
	var f: Dictionary = ProfilerHandler.decode_servers_frame(two_steps)
	assert_eq(snappedf(f.servers["physics_3d"]["step"], 0.000001), 0.003)


func test_decode_visual_frame_turns_timestamps_into_durations() -> void:
	var v: Dictionary = ProfilerHandler.decode_visual_frame(VISUAL_FRAME)
	assert_eq(v.cpu_ms, 3.5)
	assert_eq(v.gpu_ms, 4.5)
	assert_has_key(v.areas, "Render/Pass A")
	assert_eq(v.areas["Render/Pass A"], [2.0, 2.5, true], "a pass is a leaf")
	assert_eq(v.areas["Render"], [2.0, 2.5, false], "a category sums the passes inside it")


func test_visual_category_includes_its_opening_interval() -> void:
	## As the editor's panel adds it up: Render opens at 1 ms, its pass runs
	## from 2 to 4 ms, so Render is 3 ms and the pass 2 ms.
	var raw := [
		10, 15,
		"Begin", 0.0, 0.0,
		"> Render", 1.0, 1.0,
		"Pass A", 2.0, 2.0,
		"<", 4.0, 4.0,
		"End", 5.0, 5.0,
	]
	var v: Dictionary = ProfilerHandler.decode_visual_frame(raw)
	assert_eq(v.areas["Render"], [3.0, 3.0, false])
	assert_eq(v.areas["Render/Pass A"], [2.0, 2.0, true])


func test_truncated_frames_decode_without_error() -> void:
	assert_eq(ProfilerHandler.decode_servers_frame([1, 2]), {})
	var partial: Dictionary = ProfilerHandler.decode_servers_frame(SERVERS_FRAME.slice(0, 12))
	assert_eq(partial.functions.size(), 0)
	## The server pair's name is present but its seconds are not.
	var cut_pair: Dictionary = ProfilerHandler.decode_servers_frame(SERVERS_FRAME.slice(0, 10))
	assert_eq(cut_pair.frame, 10)
	assert_eq(cut_pair.servers["physics_3d"], {})
	assert_eq(cut_pair.functions.size(), 0)
	assert_eq(ProfilerHandler.decode_visual_frame([1]), {})


func test_monitor_names_follow_performance_enum() -> void:
	var names: Array = ProfilerHandler.monitor_names()
	assert_eq(names.size(), Performance.MONITOR_MAX)
	assert_eq(names[Performance.TIME_FPS], "time_fps")
	assert_eq(names[Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME], "render_total_draw_calls_in_frame")


func test_worker_thread_script_time_past_frame_time_is_kept() -> void:
	var threaded := SERVERS_FRAME.duplicate()
	threaded[1] = 0.030
	threaded[5] = 0.040  # two 20 ms worker-thread calls inside a 30 ms frame
	assert_false(ProfilerHandler.is_impossible_servers_frame(threaded, 4))
	assert_true(ProfilerHandler.is_impossible_servers_frame(threaded, 1))
	threaded[5] = 33.0
	assert_true(ProfilerHandler.is_impossible_servers_frame(threaded, 64))


# --- aggregation -----------------------------------------------------------------

## A decoded frame with its function ids replaced by signatures, as the
## handler records it.
func _named_frame(raw: Array, signatures: Dictionary) -> Dictionary:
	var f: Dictionary = ProfilerHandler.decode_servers_frame(raw)
	for fn in f.functions:
		fn[0] = signatures[fn[0]]
	return f


func test_functions_sorted_and_named_from_signatures() -> void:
	var capture = ProfilerHandler.Capture.new()
	var signatures := {0: "res://a.gd::12::_process", 1: "res://b.gd::4::helper"}
	capture.add_servers_frame(_named_frame(SERVERS_FRAME, signatures))
	capture.add_servers_frame(_named_frame(SERVERS_FRAME, signatures))
	var rows: Array = ProfilerHandler.summarize_functions(capture, 10, "self")
	assert_eq(rows.size(), 2)
	assert_eq(rows[0].function, "_process")
	assert_eq(rows[0].script, "res://a.gd")
	assert_eq(rows[0].line, 12)
	assert_eq(rows[0].calls, 4)
	assert_eq(rows[0].self_ms, 4.0)
	assert_eq(rows[0].self_ms_per_frame, 2.0)
	assert_eq(rows[0].frames_seen, 2)
	assert_eq(rows[0].self_ms_median, 2.0)
	assert_eq(rows[0].total_ms_median, 3.0)
	var top_one: Array = ProfilerHandler.summarize_functions(capture, 1, "calls")
	assert_eq(top_one.size(), 1)
	assert_eq(top_one[0].function, "_process")


func test_capture_sums_frames_instead_of_storing_them() -> void:
	var capture = ProfilerHandler.Capture.new()
	for i in 300:
		capture.add_servers_frame(ProfilerHandler.decode_servers_frame(_servers_frame(i)))
	assert_eq(capture.script_frames(), 300)
	assert_eq(capture.timing_frame.size(), 300, "one frame number per frame")
	assert_eq(capture.frame_ms.size(), 300, "one value per frame in each timing column")
	assert_eq(capture.fn_calls[0], 600, "calls are summed")
	assert_eq(capture.fn_seen[0], 300, "frames_seen counts every frame")
	assert_eq(capture.function_samples(0, 0).size(), ProfilerHandler.Capture.MEDIAN_SAMPLES,
		"median samples stay bounded however long the capture runs")
	assert_eq(capture.samples.size(), 2 * 2 * ProfilerHandler.Capture.MEDIAN_SAMPLES,
		"two functions, one fixed-size sample slot each")
	assert_eq(snappedf(capture.servers["physics_3d/step"], 0.0001), 0.3)


func test_median_samples_are_replaced_past_the_reservoir() -> void:
	var capture = ProfilerHandler.Capture.new()
	capture._rng.seed = 1234
	var frames := 4 * ProfilerHandler.Capture.MEDIAN_SAMPLES
	for i in frames:
		var raw := SERVERS_FRAME.duplicate()
		raw[14] = float(i + 1)  # function 0's self seconds: 1, 2, 3, ...
		capture.add_servers_frame(ProfilerHandler.decode_servers_frame(raw))
	var kept: PackedFloat64Array = capture.function_samples(0, 0)
	assert_eq(kept.size(), ProfilerHandler.Capture.MEDIAN_SAMPLES)
	var later := 0
	for v in kept:
		if v > ProfilerHandler.Capture.MEDIAN_SAMPLES:
			later += 1
	## A uniform sample of 1..1024 keeps about three quarters from past the first 256.
	assert_true(later > ProfilerHandler.Capture.MEDIAN_SAMPLES / 2,
		"later frames replace early samples (%d of %d from past the first fill)" % [later, kept.size()])
	var median := ProfilerHandler._median(kept)
	assert_true(median > frames * 0.35 and median < frames * 0.65,
		"the sampled median tracks the true one (%.0f vs %d)" % [median, frames / 2])


func test_monitor_samples_stop_at_the_cap() -> void:
	var capture = ProfilerHandler.Capture.new()
	var raw := _monitor_frame([])
	for i in ProfilerHandler.Capture.MAX_MONITOR_FRAMES + 5:
		capture.add_monitor_frame([], raw)
	assert_eq(capture.monitor_frames, ProfilerHandler.Capture.MAX_MONITOR_FRAMES)
	assert_eq(capture.monitor_series[0].size(), ProfilerHandler.Capture.MAX_MONITOR_FRAMES)
	assert_true(capture.truncated)


func test_stats_percentiles_use_nearest_rank() -> void:
	var values := []
	for i in range(1, 101):
		values.append(float(i))
	var s: Dictionary = ProfilerHandler.stats(values)
	assert_eq(s.count, 100)
	assert_eq(s.avg, 50.5)
	assert_eq(s.p50, 50.0)
	assert_eq(s.p99, 99.0)
	assert_eq(s.max, 100.0)
	assert_eq(ProfilerHandler.stats([]), {"count": 0})


func test_per_frame_page_keeps_process_and_render_clocks_separate() -> void:
	var capture = ProfilerHandler.Capture.new()
	capture.add_servers_frame(ProfilerHandler.decode_servers_frame(_servers_frame(10)))
	capture.add_servers_frame(ProfilerHandler.decode_servers_frame(_servers_frame(11)))
	capture.add_visual_frame(ProfilerHandler.decode_visual_frame(_visual_frame(9)))
	capture.add_visual_frame(ProfilerHandler.decode_visual_frame(_visual_frame(10)))
	var page: Dictionary = ProfilerHandler.per_frame_page(capture, 0, 0, 10)
	var rows: Array = page.rows
	assert_eq(page.total, 4)
	assert_eq(rows.map(func(r): return r.frame), [10, 11, 9, 10])
	assert_eq(rows.map(func(r): return r.stream), ["scripts", "scripts", "visual", "visual"])
	assert_false(rows[0].has("gpu_render_ms"))
	assert_eq(rows[0].frame_ms, 16.0)
	assert_false(rows[3].has("frame_ms"))
	assert_eq(rows[3].gpu_render_ms, 4.5)
	assert_eq(page.next_offset, null)


func test_per_frame_page_walks_in_bounded_pages() -> void:
	var capture = ProfilerHandler.Capture.new()
	for i in 25:
		capture.add_servers_frame(ProfilerHandler.decode_servers_frame(_servers_frame(i)))
	var first: Dictionary = ProfilerHandler.per_frame_page(capture, 0, 0, 10)
	assert_eq(first.rows.size(), 10)
	assert_eq(first.total, 25)
	assert_eq(first.next_offset, 10)
	var last: Dictionary = ProfilerHandler.per_frame_page(capture, 0, 20, 10)
	assert_eq(last.rows.map(func(r): return r.frame), [20, 21, 22, 23, 24])
	assert_eq(last.next_offset, null)


func test_frame_cap_flags_a_capture_sitting_at_the_cap() -> void:
	var at_vsync: Dictionary = ProfilerHandler.frame_cap(0, DisplayServer.VSYNC_ENABLED, 144.0, 6.6)
	assert_true(at_vsync.capped)
	assert_eq(at_vsync.vsync_mode, "enabled")
	assert_false(ProfilerHandler.frame_cap(0, DisplayServer.VSYNC_ENABLED, 144.0, 50.0).capped)
	assert_false(ProfilerHandler.frame_cap(0, DisplayServer.VSYNC_DISABLED, 144.0, 6.9).capped)
	# Godot measures frame time before the max_fps delay, so a frame at the
	# max_fps interval is the game's own cost, not the cap.
	var at_max_fps: Dictionary = ProfilerHandler.frame_cap(60, DisplayServer.VSYNC_DISABLED, 144.0, 16.6)
	assert_false(at_max_fps.capped)
	assert_eq(at_max_fps.max_fps, 60)
	assert_eq(at_max_fps.cap_ms, 0.0)
	# With vsync on, the cap is the refresh interval whatever max_fps is.
	var vsync_cap_ms: float = ProfilerHandler.frame_cap(30, DisplayServer.VSYNC_ENABLED, 144.0, 6.9).cap_ms
	assert_true(absf(vsync_cap_ms - 6.944) < 0.001, "cap_ms should be the 144 Hz interval, got %s" % vsync_cap_ms)


func test_frame_cap_distinguishes_fps_limit_from_vsync_wait() -> void:
	var cap: Dictionary = ProfilerHandler.frame_cap(60, DisplayServer.VSYNC_DISABLED, 144.0, 3.0, 59.0, "game")
	assert_true(cap.fps_limited, "a 60 fps software cap is not frame cost")
	assert_false(cap.capped)
	assert_eq(cap.source, "game")
	assert_eq(cap.cap_ms, 0.0)
	var vsync: Dictionary = ProfilerHandler.frame_cap(120, DisplayServer.VSYNC_ENABLED, 60.0, 16.7, 60.0, "game")
	assert_true(vsync.capped)
	assert_false(vsync.fps_limited)
	assert_eq(ProfilerHandler.frame_cap(60, 0, 60.0, 3.0).fps_limited, null)
	assert_eq(ProfilerHandler.frame_cap(60, 0, 60.0, 3.0, 0.0).fps_limited, null)
	assert_eq(ProfilerHandler.frame_cap(0, 0, 60.0, 3.0, 59.0).fps_limited, false)


func test_per_frame_skipped_draw_is_not_joined_with_process_tick() -> void:
	var capture = ProfilerHandler.Capture.new()
	for n in [41, 42, 43]:
		capture.add_servers_frame(ProfilerHandler.decode_servers_frame(_servers_frame(n)))
	for n in [40, 40, 41]:
		capture.add_visual_frame(ProfilerHandler.decode_visual_frame(_visual_frame(n)))
	var first: Dictionary = ProfilerHandler.per_frame_page(capture, 0, 0, 3)
	assert_eq(first.total, 5, "a repeated render frame is recorded only once")
	assert_eq(first.rows.map(func(r): return r.frame), [41, 42, 43])
	assert_false(first.rows[0].has("gpu_render_ms"))
	var second: Dictionary = ProfilerHandler.per_frame_page(capture, 0, first.next_offset, 3)
	assert_eq(second.rows.map(func(r): return r.frame), [40, 41])
	assert_false(second.rows[1].has("frame_ms"), "equal counters are not evidence of the same frame")
	assert_eq(second.next_offset, null)


# --- handler -----------------------------------------------------------------------

func test_debug_data_feeds_profiler_get() -> void:
	_handler._capturing = true
	_handler._profilers.assign(["scripts", "visual", "monitors"])
	_handler._on_debug_data("servers:function_signature", ["res://a.gd::12::_process", 0])
	_handler._on_debug_data("servers:profile_frame", SERVERS_FRAME)
	_handler._on_debug_data("visual:profile_frame", VISUAL_FRAME)
	var monitors := _monitor_frame([])
	monitors[Performance.TIME_FPS] = 60
	_handler._on_debug_data("performance:profile_frame", monitors)
	_handler._on_debug_data("scene:unrelated", [1])
	_handler._capturing = false

	var result: Dictionary = _handler.profiler_get({"top_n": 5, "per_frame": true})
	assert_has_key(result, "data")
	var data: Dictionary = result.data
	assert_eq(data.frames, {"scripts": 1, "visual": 1, "monitors": 1})
	assert_eq(data.functions[0].function, "_process")
	assert_eq(data.functions[1].function, "sig_1", "an unseen signature keeps its id")
	assert_has_key(data, "frame_cap")
	assert_eq(data.dropped_frames, 0)
	var leaves: Array = data.visual.areas.filter(func(a): return a.leaf)
	assert_eq(leaves.size(), 1)
	assert_eq(leaves[0].path, "Render/Pass A")
	assert_eq(data.visual.areas_total, 2)
	assert_eq(data.frame_times.frame_ms.avg, 16.0)
	assert_eq(data.servers["physics_3d/step"], 1.0)
	assert_eq(data.visual.gpu_ms.avg, 4.5)
	assert_eq(data.monitors.time_fps.last, 60.0)
	assert_eq(data.per_frame[0].frame, 10)
	assert_eq(data.per_frame[1].gpu_render_ms, 4.5)
	assert_eq(data.per_frame_page.total, 2)
	assert_false(data.per_frame_page.has("rows"), "rows travel once, under per_frame")


func test_game_frame_cap_settings_and_fps_survive_stop() -> void:
	var session := _fake_session()
	var debugger := _fake_debugger()
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	_handler.profiler_start({"profilers": ["monitors"]})
	var id: int = session.sent[0][1][0]
	var settings := {"max_fps": 60, "vsync_mode": DisplayServer.VSYNC_DISABLED, "refresh_rate": 144.0}
	debugger.emit_signal("debug_data", "mcp:monitor_names_response", [[], 4, settings, id])
	var monitor := _monitor_frame([])
	monitor[Performance.TIME_FPS] = 59
	debugger.emit_signal("debug_data", "performance:profile_frame", monitor)
	_handler.profiler_stop({})
	var cap: Dictionary = _handler.profiler_get({}).data.frame_cap
	assert_eq(cap.source, "game")
	assert_eq(cap.max_fps, 60)
	assert_eq(cap.vsync_mode, "disabled")
	assert_eq(cap.refresh_rate, 144.0)
	assert_true(cap.fps_limited)
	assert_false(cap.capped)


func test_game_frame_cap_visual_only_has_unknown_fps() -> void:
	var session := _fake_session()
	var debugger := _fake_debugger()
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	_handler.profiler_start({"profilers": ["visual"]})
	assert_eq(session.sent.size(), 1)
	var id: int = session.sent[0][1][0]
	debugger.emit_signal("debug_data", "mcp:monitor_names_response",
		[[], 4, {"max_fps": 73, "vsync_mode": DisplayServer.VSYNC_DISABLED, "refresh_rate": -1.0}, id])
	var cap: Dictionary = _handler.profiler_get({}).data.frame_cap
	assert_eq(cap.source, "game")
	assert_eq(cap.max_fps, 73)
	assert_eq(cap.refresh_rate, -1.0)
	assert_eq(cap.fps_limited, null)
	_handler.on_teardown()


func test_game_frame_cap_stale_and_malformed_replies_do_not_change_source() -> void:
	var session := _fake_session()
	var debugger := _fake_debugger()
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	_handler.profiler_start({"profilers": ["monitors"]})
	var old_id: int = session.sent[0][1][0]
	_handler.profiler_start({"profilers": ["monitors"]})
	var new_id: int = session.sent[1][1][0]
	assert_ne(old_id, new_id)
	var settings := {"max_fps": 77, "vsync_mode": DisplayServer.VSYNC_ENABLED, "refresh_rate": 144.0}
	debugger.emit_signal("debug_data", "mcp:monitor_names_response", [["stale"], 4, settings, old_id])
	assert_eq(_handler.profiler_get({}).data.frame_cap.source, "editor")
	assert_eq(_handler._custom_monitor_names, [])
	debugger.emit_signal("debug_data", "mcp:monitor_names_response", [[], 4, {"max_fps": "77"}, new_id])
	assert_eq(_handler.profiler_get({}).data.frame_cap.source, "editor")
	var invalid_refresh := settings.duplicate()
	invalid_refresh.refresh_rate = -0.5
	debugger.emit_signal("debug_data", "mcp:monitor_names_response", [[], 4, invalid_refresh, new_id])
	assert_eq(_handler.profiler_get({}).data.frame_cap.source, "editor")
	debugger.emit_signal("debug_data", "mcp:monitor_names_response", [[], 4, settings, new_id])
	assert_eq(_handler.profiler_get({}).data.frame_cap.max_fps, 77)
	assert_eq(_handler.profiler_get({}).data.frame_cap.source, "game")
	_handler.profiler_stop({})


func test_game_frame_cap_legacy_helper_remains_editor_fallback() -> void:
	var session := _fake_session()
	var debugger := _fake_debugger()
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	_handler.profiler_start({"profilers": ["monitors"]})
	debugger.emit_signal("debug_data", "mcp:monitor_names_response", [["old/monitor"], 4])
	var data: Dictionary = _handler.profiler_get({}).data
	assert_eq(data.frame_cap.source, "editor")
	assert_eq(data.frame_cap.fps_limited, null)
	assert_eq(data.frame_cap.max_fps, ProjectSettings.get_setting("application/run/max_fps", 0))
	assert_eq(_handler._custom_monitor_names, ["old/monitor"])
	assert_eq(_handler._game_threads, 4)
	_handler.profiler_stop({})


func test_frames_ignored_while_not_capturing() -> void:
	_handler._profilers.assign(["scripts"])
	_handler._on_debug_data("servers:profile_frame", SERVERS_FRAME)
	var data: Dictionary = _handler.profiler_status({}).data
	assert_eq(data.frames.scripts, 0)
	assert_false(data.capturing)


func test_last_frames_limits_time_stats() -> void:
	_handler._capturing = true
	_handler._profilers.assign(["scripts"])
	_handler._on_debug_data("servers:profile_frame", _servers_frame(1, 0.1))
	_handler._on_debug_data("servers:profile_frame", _servers_frame(2))
	_handler._capturing = false
	var data: Dictionary = _handler.profiler_get({"last_frames": 1}).data
	assert_eq(data.frame_times.frame_ms.count, 1)
	assert_eq(data.frame_times.frame_ms.max, 16.0)
	assert_eq(data.functions[0].frames_seen, 2, "functions cover the whole capture")


func test_bad_params_are_rejected() -> void:
	assert_is_error(_handler.profiler_start({"profilers": ["gpu"]}), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.profiler_start({"profilers": "scripts"}), ErrorCodes.WRONG_TYPE)
	assert_is_error(_handler.profiler_start({"profilers": []}), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.profiler_start({"max_functions": 8}), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.profiler_get({"top_n": 0}), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.profiler_get({"top_n": ProfilerHandler.MAX_TOP_N + 1}),
		ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.profiler_get({"sort_by": "fast"}), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.profiler_get({"per_frame_offset": -1}), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.profiler_get({"per_frame_limit": 0}), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.profiler_get({"per_frame_limit": ProfilerHandler.MAX_PER_FRAME_LIMIT + 1}),
		ErrorCodes.VALUE_OUT_OF_RANGE)


func test_counts_must_be_whole_numbers() -> void:
	## batch_execute passes params through without the server's checks, so a
	## fraction must not truncate into range.
	var negative: Dictionary = _handler.profiler_get({"last_frames": -0.5})
	assert_is_error(negative, ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_contains(negative.error.message, "-0.5", "the error names the bad value")
	assert_is_error(_handler.profiler_get({"per_frame_offset": -0.5}), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.profiler_get({"top_n": 2.5}), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.profiler_get({"custom_monitors_offset": -1}), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.profiler_get({"top_n": "5"}), ErrorCodes.WRONG_TYPE)
	assert_is_error(_handler.profiler_start({"max_functions": 512.5}), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_false(_handler.profiler_get({"per_frame_limit": 500.0, "top_n": 5.0}).has("error"),
		"whole numbers sent as JSON floats are accepted")


func test_start_without_running_game_is_not_ready() -> void:
	if EditorInterface.is_playing_scene():
		skip("A game is running in this editor")
		return
	var result: Dictionary = _handler.profiler_start({})
	assert_is_error(result, ErrorCodes.EDITOR_NOT_READY)
	assert_eq(result.error.data.sub_code, ErrorCodes.SUB_EDITOR_GAME_NOT_RUNNING)


func test_stop_without_capture_or_game_is_idempotent() -> void:
	var data: Dictionary = _handler.profiler_stop({}).data
	assert_false(data.was_capturing)
	assert_false(data.capturing)
	assert_false(data.untracked_profilers_stopped)


func test_game_exit_ends_capture_and_keeps_data() -> void:
	_handler._capturing = true
	_handler._started_msec = Time.get_ticks_msec()
	_handler._profilers.assign(["scripts"])
	_handler._on_debug_data("servers:profile_frame", SERVERS_FRAME)
	_handler._on_session_stopped()
	var data: Dictionary = _handler.profiler_status({}).data
	assert_false(data.capturing)
	assert_true(data.game_exited)
	assert_eq(data.frames.scripts, 1)


func test_impossible_frames_are_dropped_and_counted() -> void:
	_handler._capturing = true
	_handler._profilers.assign(["scripts"])
	_handler._on_debug_data("mcp:monitor_names_response", [[], 4])
	var bogus := SERVERS_FRAME.duplicate()
	bogus[5] = 33.0  # 33 s of script time inside a 16 ms frame
	_handler._on_debug_data("servers:profile_frame", bogus)
	_handler._on_debug_data("servers:profile_frame", SERVERS_FRAME)
	_handler._capturing = false
	var data: Dictionary = _handler.profiler_get({}).data
	assert_eq(data.dropped_frames, 1)
	assert_eq(data.frames.scripts, 1)
	assert_eq(data.frame_times.script_ms.max, 3.0)


func test_monitor_names_stay_bound_to_their_frames() -> void:
	_handler._capturing = true
	_handler._profilers.assign(["monitors"])
	_handler._on_debug_data("performance:profile_names", [["ai/agents"], [0]])
	_handler._on_debug_data("performance:profile_frame", _monitor_frame([10]))
	_handler._on_debug_data("performance:profile_names", [["ai/jobs"], [0]])
	_handler._on_debug_data("performance:profile_frame", _monitor_frame([20]))
	_handler._capturing = false
	var monitors: Dictionary = _handler.profiler_get({}).data.custom_monitors
	assert_has_key(monitors, "ai/agents")
	assert_eq(monitors["ai/agents"].count, 1)
	assert_eq(monitors["ai/agents"].last, 10.0)
	assert_eq(monitors["ai/jobs"].count, 1)
	assert_eq(monitors["ai/jobs"].last, 20.0)


func test_start_asks_the_game_for_custom_monitor_names() -> void:
	var session := _fake_session()
	var debugger := _fake_debugger()
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	_handler.profiler_start({"profilers": ["monitors"]})
	assert_eq(session.sent.size(), 1)
	assert_eq(session.sent[0][0], "mcp:monitor_names")
	assert_true(session.sent[0][1][0] > 0)
	## A late list cannot establish the identity of earlier columns.
	debugger.emit_signal("debug_data", "performance:profile_frame", _monitor_frame([3]))
	debugger.emit_signal("debug_data", "mcp:monitor_names_response", [["ai/agents"]])
	debugger.emit_signal("debug_data", "performance:profile_frame", _monitor_frame([7]))
	_handler.profiler_stop({})
	var agents: Dictionary = _handler.profiler_get({}).data.custom_monitors["ai/agents"]
	assert_eq(agents.count, 1)
	assert_eq(_handler.profiler_get({}).data.custom_monitors.custom_0.last, 3.0)
	assert_eq(agents.last, 7.0)


func test_unnamed_custom_monitors_keep_placeholder_names() -> void:
	_handler._capturing = true
	_handler._profilers.assign(["monitors"])
	_handler._on_debug_data("performance:profile_frame", _monitor_frame([4, 5]))
	_handler._capturing = false
	var monitors: Dictionary = _handler.profiler_get({}).data.custom_monitors
	assert_eq(monitors["custom_0"].last, 4.0, "a game without the helper still reports its values")
	assert_eq(monitors["custom_1"].last, 5.0)


func test_custom_monitor_ids_stay_apart_from_built_in_names() -> void:
	## Godot only checks a custom ID against other custom IDs, so a game may
	## register one called "time_fps" next to the built-in FPS monitor.
	_handler._capturing = true
	_handler._profilers.assign(["monitors"])
	_handler._on_debug_data("performance:profile_names", [["time_fps"], [0]])
	var raw := _monitor_frame([5])
	raw[Performance.TIME_FPS] = 60
	_handler._on_debug_data("performance:profile_frame", raw)
	_handler._capturing = false
	var data: Dictionary = _handler.profiler_get({}).data
	assert_eq(data.monitors.time_fps.count, 1)
	assert_eq(data.monitors.time_fps.last, 60.0)
	assert_eq(data.custom_monitors.time_fps.last, 5.0)


func test_a_repeated_render_frame_counts_once() -> void:
	## A tick that drew nothing new resends the last render profile.
	_handler._capturing = true
	_handler._profilers.assign(["visual"])
	_handler._on_debug_data("visual:profile_frame", _visual_frame(10))
	_handler._on_debug_data("visual:profile_frame", _visual_frame(10))
	_handler._on_debug_data("visual:profile_frame", _visual_frame(11))
	_handler._capturing = false
	var data: Dictionary = _handler.profiler_get({"per_frame": true}).data
	assert_eq(data.frames.visual, 2)
	assert_eq(data.per_frame.map(func(r): return r.frame), [10, 11])
	assert_eq(data.visual.gpu_ms.count, 2)


func test_start_accepts_a_session_the_editor_did_not_launch() -> void:
	var session := _fake_session()
	var debugger := _fake_debugger()
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	var result: Dictionary = _handler.profiler_start({"max_functions": 64})
	assert_has_key(result, "data")
	assert_true(result.data.capturing)
	assert_eq(session.calls, [
		["servers", false, []], ["servers", true, [64, false]],
		["visual", false, []], ["visual", true, []],
	], "each profiler is switched off first, so the game marks where the old stream ends")
	debugger.emit_signal("debug_data", "servers:profile_total", SERVERS_FRAME)
	debugger.emit_signal("debug_data", "servers:profile_frame", SERVERS_FRAME)
	assert_eq(_handler.profiler_status({}).data.frames.scripts, 1)
	_handler.profiler_stop({})
	assert_eq(session.calls.slice(4), [["servers", false, []], ["visual", false, []]])
	assert_true(debugger.is_connected("debug_data", _handler._on_debug_data),
		"after stop the handler waits for the game to answer what it sent")
	debugger.emit_signal("debug_data", "servers:profile_total", [])  # stop's off
	for i in 3:  # start's off and on, stop's off
		debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	assert_false(debugger.is_connected("debug_data", _handler._on_debug_data),
		"then it stops listening: it listens only while it captures")


func test_teardown_switches_the_game_profilers_off() -> void:
	var session := _fake_session()
	var debugger := _fake_debugger()
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	_handler.profiler_start({"profilers": ["scripts"]})
	_handler.on_teardown()
	assert_eq(session.calls, [["servers", false, []], ["servers", true, [128, false]], ["servers", false, []]])
	assert_false(debugger.is_connected("debug_data", _handler._on_debug_data))
	assert_false(_handler.profiler_status({}).data.capturing)
	assert_eq(_handler.profiler_status({}).data.frames.scripts, 0, "teardown frees the capture")


func test_stop_after_reload_switches_off_profilers_left_running() -> void:
	## A reloaded plugin re-adopts the running game (#1260) with a fresh handler
	## that has no capture of its own; stop must still turn the game-side
	## profilers off rather than no-op while the game keeps streaming.
	var session := _fake_session()
	var debugger := _fake_debugger()
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	_handler.profiler_start({})
	var reloaded = ProfilerHandler.new(null)
	reloaded._target_finder = func(): return {"session": session, "debugger": debugger}
	var data: Dictionary = reloaded.profiler_stop({}).data
	assert_false(data.was_capturing)
	assert_true(data.untracked_profilers_stopped)
	assert_eq(session.calls.slice(4), [["servers", false, []], ["visual", false, []]])
	assert_false(reloaded.profiler_stop({}).data.untracked_profilers_stopped,
		"a second stop finds nothing left running")
	assert_eq(session.calls.size(), 6)
	_handler.on_teardown()


func test_idle_stop_leaves_the_editor_panels_profilers_alone() -> void:
	## No capture of ours ever ran against this game: profilers that are on
	## belong to the editor's own Profiler / Visual Profiler panels.
	var session := _fake_session()
	_handler._target_finder = func(): return {"session": session, "debugger": _fake_debugger()}
	assert_false(_handler.profiler_stop({}).data.untracked_profilers_stopped)
	assert_eq(session.calls, [])


func test_reaching_the_frame_cap_ends_the_capture() -> void:
	var session := _fake_session()
	var debugger := _fake_debugger()
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	_handler.profiler_start({"profilers": ["scripts"]})
	var one_slot_left := PackedFloat64Array()
	one_slot_left.resize(ProfilerHandler.Capture.MAX_FRAMES - 1)
	_handler._capture.timing_frame = one_slot_left
	debugger.emit_signal("debug_data", "servers:profile_total", [])
	debugger.emit_signal("debug_data", "servers:profile_frame", SERVERS_FRAME)
	var data: Dictionary = _handler.profiler_status({}).data
	assert_false(data.capturing, "the frame that fills the cap ends the capture")
	assert_true(data.truncated)
	assert_eq(data.frames.scripts, ProfilerHandler.Capture.MAX_FRAMES)
	assert_eq(session.calls, [["servers", false, []], ["servers", true, [128, false]], ["servers", false, []]],
		"the game's profiler is switched off at the cap")
	debugger.emit_signal("debug_data", "servers:profile_total", [])
	assert_false(debugger.is_connected("debug_data", _handler._on_debug_data))


func test_stop_leaves_an_inactive_session_alone() -> void:
	var session := _fake_session()
	session.active = false
	var debugger := _fake_debugger()
	debugger.set_meta(ProfilerHandler.PROFILERS_ON_META, true)
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	assert_false(_handler.profiler_stop({}).data.untracked_profilers_stopped)
	assert_eq(session.calls, [])


# --- restarts, breaks and the editor's own panels -------------------------------

## A servers frame whose only script function is game id `sig_id`.
func _one_function_frame(frame: int, sig_id: int) -> Array:
	var raw := SERVERS_FRAME.slice(0, 11)
	raw[0] = frame
	raw.append_array([5, sig_id, 1, 0.002, 0.003, 0.0])
	return raw


func _start_capture(profilers: Array = ["scripts", "visual"]) -> Array:
	var session := _fake_session()
	var debugger := _fake_debugger()
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	_handler.profiler_start({"profilers": profilers})
	return [session, debugger]


func test_restart_drops_frames_sent_before_the_game_switched_off() -> void:
	var started := _start_capture()
	var debugger: Node = started[1]
	## Still in flight from before the start, under the old capture's ids.
	debugger.emit_signal("debug_data", "servers:function_signature", ["res://old.gd::1::stale", 0])
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(5, 0))
	debugger.emit_signal("debug_data", "visual:profile_frame", _visual_frame(5))
	## The game's answers to "off", then to "on" (visual sends hardware_info for both).
	debugger.emit_signal("debug_data", "servers:profile_total", [])
	debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	debugger.emit_signal("debug_data", "visual:profile_frame", _visual_frame(6))
	debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	## The new capture: its ids start at 0 again.
	debugger.emit_signal("debug_data", "servers:function_signature", ["res://a.gd::12::_process", 0])
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(7, 0))
	debugger.emit_signal("debug_data", "visual:profile_frame", _visual_frame(7))
	_handler.profiler_stop({})
	var data: Dictionary = _handler.profiler_get({"per_frame": true}).data
	assert_eq(data.frames, {"scripts": 1, "visual": 1, "monitors": 0})
	assert_eq(data.functions.map(func(f): return f.function), ["_process"],
		"a stale frame must not credit its time to a new function")
	assert_eq(data.per_frame.map(func(r): return r.frame), [7, 7])
	assert_eq(data.hardware, {"cpu": "cpu", "gpu": "gpu"})
	assert_false(data.scripts_interrupted, "start's own off is not an interruption")


func test_the_editor_panel_stopping_scripts_marks_the_capture_interrupted() -> void:
	var debugger: Node = _start_capture(["scripts"])[1]
	debugger.emit_signal("debug_data", "servers:profile_total", [])
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(1, 0))
	debugger.emit_signal("debug_data", "servers:profile_total", [])
	var data: Dictionary = _handler.profiler_status({}).data
	assert_true(data.scripts_interrupted, "an unrequested profile_total means someone else switched it off")
	assert_true(data.capturing)
	assert_eq(data.frames.scripts, 1)
	_handler.on_teardown()


func test_functions_stay_apart_when_the_game_restarts_its_ids() -> void:
	## The editor's Profiler panel switching the script profiler on mid-capture
	## restarts the game's ids at 0; the signatures tell the functions apart.
	_handler._capturing = true
	_handler._profilers.assign(["scripts"])
	_handler._on_debug_data("servers:function_signature", ["res://a.gd::1::first", 0])
	_handler._on_debug_data("servers:profile_frame", _one_function_frame(1, 0))
	_handler._on_debug_data("servers:function_signature", ["res://b.gd::2::second", 0])
	_handler._on_debug_data("servers:profile_frame", _one_function_frame(2, 0))
	_handler._capturing = false
	var rows: Array = _handler.profiler_get({}).data.functions
	var names := rows.map(func(f): return f.function)
	names.sort()
	assert_eq(names, ["first", "second"])
	assert_eq(rows.map(func(f): return f.frames_seen), [1, 1])


func test_start_refuses_a_game_at_a_debugger_break() -> void:
	var started := _start_capture(["scripts"])
	var session: Object = started[0]
	session.breaked = true
	var result: Dictionary = _handler.profiler_start({"profilers": ["scripts"]})
	assert_is_error(result, ErrorCodes.EVAL_GAME_NOT_READY)
	assert_eq(result.error.data.sub_code, ErrorCodes.GAME_NOT_READY_SUB_BREAK)
	assert_eq(session.calls.size(), 2, "the refused start sends nothing to the game")
	assert_true(_handler.profiler_status({}).data.capturing, "the running capture is left alone")
	_handler.on_teardown()


func test_status_and_get_report_a_break_during_a_capture() -> void:
	var session: Object = _start_capture(["scripts"])[0]
	assert_false(_handler.profiler_status({}).data.has("game_paused"))
	session.breaked = true
	var status: Dictionary = _handler.profiler_status({}).data
	assert_eq(status.game_paused.sub_code, ErrorCodes.GAME_NOT_READY_SUB_BREAK)
	assert_true(status.capturing, "a break pauses the capture; it does not end it")
	assert_eq(_handler.profiler_get({}).data.game_paused.sub_code, ErrorCodes.GAME_NOT_READY_SUB_BREAK)
	_handler.on_teardown()


func test_stop_reports_a_game_that_exited_with_its_signal_missed() -> void:
	var session: Object = _start_capture(["scripts"])[0]
	session.active = false
	var data: Dictionary = _handler.profiler_stop({}).data
	assert_true(data.game_exited)
	assert_false(data.capturing)


# --- finding the game's debugger ------------------------------------------------

func test_pick_session_id_prefers_the_bound_game() -> void:
	var idle := _fake_session()
	idle.active = false
	var a := _fake_session()
	var b := _fake_session()
	var sessions := [idle, a, b]
	assert_eq(ProfilerHandler.pick_session_id(sessions, 2), 2, "the bound game wins")
	assert_eq(ProfilerHandler.pick_session_id(sessions, 0), 1, "an inactive bound session falls back")
	assert_eq(ProfilerHandler.pick_session_id(sessions, -1), 1, "no binding takes the first active")
	assert_eq(ProfilerHandler.pick_session_id(sessions, 9), 1, "an out-of-range binding falls back")
	assert_eq(ProfilerHandler.pick_session_id([idle], -1), -1)


func test_match_debugger_uses_the_tab_index() -> void:
	var tabs := TabContainer.new()
	track(tabs)
	var debuggers: Array[Node] = []
	for i in 3:
		var dbg := Control.new()
		dbg.add_user_signal("debug_data")
		tabs.add_child(dbg)
		debuggers.append(dbg)
	assert_eq(ProfilerHandler.match_debugger(debuggers, 1), debuggers[1])
	assert_eq(ProfilerHandler.match_debugger(debuggers, 2), debuggers[2])
	assert_eq(ProfilerHandler.match_debugger(debuggers, 5), null)
	var lone: Array[Node] = [debuggers[2]]
	assert_eq(ProfilerHandler.match_debugger(lone, 0), debuggers[2],
		"a single debugger serves whatever session id the plugin reports")


func test_editor_debugger_tabs_match_what_the_profiler_assumes() -> void:
	## The real editor: every ScriptEditorDebugger has the debug_data signal the
	## capture listens on, sits in the debugger TabContainer, and is found by
	## its own tab index.
	var debuggers: Array[Node] = []
	ProfilerHandler._collect_debuggers(EditorInterface.get_base_control(), debuggers)
	assert_true(debuggers.size() >= 1, "the editor has at least one debugger tab")
	for dbg in debuggers:
		assert_true(dbg.has_signal("debug_data"), "ScriptEditorDebugger emits debug_data")
		assert_true(dbg.get_parent() is TabContainer, "debuggers are tabs")
		var index: int = (dbg.get_parent() as TabContainer).get_tab_idx_from_control(dbg)
		assert_eq(debuggers.find(dbg), index, "debuggers are collected in tab order")
	## The plugin gets one session per debugger tab, so a session id is a tab index.
	if _live_debugger_plugin == null:
		skip("the running plugin's debugger plugin is not reachable from this run")
		return
	var sessions: Array = _live_debugger_plugin.get_sessions()
	assert_eq(sessions.size(), debuggers.size(), "one debugger session per debugger tab")
	for i in sessions.size():
		assert_eq(ProfilerHandler.match_debugger(debuggers, i), debuggers[i])


# --- profiler_get cost -----------------------------------------------------------

## Slice each clock independently, then page across the stream boundary.
func _frame_rows(capture, last_frames: int) -> Array:
	var out := []
	for frames in [capture.timing_frame, capture.render_frame]:
		for frame in frames.slice(ProfilerHandler._tail_start(frames.size(), last_frames)):
			out.append(int(frame))
	return out


func test_per_frame_page_seeks_across_streams() -> void:
	var capture = ProfilerHandler.Capture.new()
	var rng := RandomNumberGenerator.new()
	rng.seed = 42
	var t := 0
	var r := 0
	for i in 400:
		## Both streams skip frames, render trails, and some frames are in both.
		t += rng.randi_range(1, 3)
		capture.add_servers_frame(ProfilerHandler.decode_servers_frame(_servers_frame(t)))
		if rng.randf() < 0.8:
			r = maxi(r + 1, t - rng.randi_range(0, 2))
			capture.add_visual_frame(ProfilerHandler.decode_visual_frame(_visual_frame(r)))
	for last_frames in [0, 1, 37, 250, 1000]:
		var expected := _frame_rows(capture, last_frames)
		for offset in [0, 1, 99, expected.size() - 3, expected.size(), expected.size() + 5]:
			var page: Dictionary = ProfilerHandler.per_frame_page(capture, last_frames, maxi(offset, 0), 50)
			assert_eq(page.total, expected.size(), "total, last_frames=%d" % last_frames)
			assert_eq(page.rows.map(func(row): return row.frame), expected.slice(maxi(offset, 0), maxi(offset, 0) + 50),
				"rows, last_frames=%d offset=%d" % [last_frames, offset])


func test_column_stats_match_a_full_sort() -> void:
	var series = ProfilerHandler.Series.new()
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	var values := []
	for i in 500:
		var v := snappedf(rng.randf() * 40.0, 0.001)
		series.add(v)
		values.append(v)
	assert_eq(series.stats(), ProfilerHandler.stats(values), "whole column")
	assert_eq(series.stats(120), ProfilerHandler.stats(values.slice(380)), "newest 120")
	assert_eq(series.stats(9999), ProfilerHandler.stats(values), "a tail longer than the column")
	## Tails longer than half the column pick their ranks from the sorted
	## column instead of sorting the tail, with repeated values too.
	var repeats = ProfilerHandler.Series.new()
	var repeated := []
	for i in 501:
		var v := snappedf(rng.randf() * 10.0, 0.5)
		repeats.add(v)
		repeated.append(v)
	for count in [1, 250, 251, 400, 499, 500]:
		assert_eq(repeats.stats(count), ProfilerHandler.stats(repeated.slice(501 - count)), "newest %d" % count)


# --- restarts on the same game (CodeRabbit, second review) -------------------------

func test_a_narrower_restart_switches_off_the_profilers_it_leaves_out() -> void:
	var started := _start_capture(["scripts", "visual"])
	var session: Object = started[0]
	var debugger: Node = started[1]
	_handler.profiler_start({"profilers": ["monitors"]})
	assert_eq(session.calls.slice(4), [["servers", false, []], ["visual", false, []]],
		"the restart switches off what the new selection drops")
	assert_false(debugger.has_meta(ProfilerHandler.PROFILERS_ON_META),
		"a monitors-only capture switches no game profiler on, so it leaves no mark")
	_handler.profiler_stop({})
	assert_eq(session.calls.size(), 6, "stopping the monitors capture has nothing more to switch off")


func test_a_second_start_waits_for_its_own_answers() -> void:
	## Start A, then start B before any of A's answers arrive: A's answers must
	## not open B's gates, and A's frames must not land in B.
	var started := _start_capture(["scripts", "visual"])
	var debugger: Node = started[1]
	_handler.profiler_start({"profilers": ["scripts", "visual"]})
	debugger.emit_signal("debug_data", "servers:profile_total", [])  # A's off
	debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])  # A's off
	debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])  # A's on
	debugger.emit_signal("debug_data", "servers:function_signature", ["res://a.gd::1::capture_a", 0])
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(3, 0))
	debugger.emit_signal("debug_data", "visual:profile_frame", _visual_frame(3))
	debugger.emit_signal("debug_data", "servers:profile_total", [])  # B's off
	debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])  # B's off
	debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])  # B's on
	debugger.emit_signal("debug_data", "servers:function_signature", ["res://b.gd::1::capture_b", 0])
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(4, 0))
	debugger.emit_signal("debug_data", "visual:profile_frame", _visual_frame(4))
	var data: Dictionary = _handler.profiler_get({"per_frame": true}).data
	assert_eq(data.functions.map(func(f): return f.function), ["capture_b"])
	assert_eq(data.per_frame.map(func(r): return r.frame), [4, 4])
	assert_false(data.scripts_interrupted, "B's own off answer is not an interruption")
	assert_eq(data.start_marker_lost, [])
	_handler.on_teardown()


func test_a_lost_start_answer_stops_blocking_after_the_timeout() -> void:
	var debugger: Node = _start_capture(["scripts"])[1]
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(1, 0))
	assert_eq(_handler.profiler_status({}).data.frames.scripts, 0, "before the timeout the frame may be stale")
	_handler._owed_since_msec -= ProfilerHandler.START_MARKER_TIMEOUT_MSEC + 1
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(2, 0))
	var status: Dictionary = _handler.profiler_status({}).data
	assert_eq(status.frames.scripts, 1, "past the timeout the stream records again")
	assert_eq(status.start_marker_lost, ["scripts"], "and says its start boundary is uncertain")
	_handler.on_teardown()


func test_a_restart_drops_the_old_capture_s_cached_render_frame() -> void:
	var debugger: Node = _start_capture(["visual"])[1]
	debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	debugger.emit_signal("debug_data", "visual:profile_frame", _visual_frame(10))
	_handler.profiler_start({"profilers": ["visual"]})
	debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	## A tick that drew nothing new re-sends the last profile it has.
	debugger.emit_signal("debug_data", "visual:profile_frame", _visual_frame(10))
	debugger.emit_signal("debug_data", "visual:profile_frame", _visual_frame(11))
	var data: Dictionary = _handler.profiler_get({"per_frame": true}).data
	assert_eq(data.per_frame.map(func(r): return r.frame), [11])
	_handler.on_teardown()


func test_reload_stop_switches_off_only_what_the_capture_started() -> void:
	var started := _start_capture(["scripts"])
	var session: Object = started[0]
	var debugger: Node = started[1]
	assert_eq(debugger.get_meta(ProfilerHandler.PROFILERS_ON_META), ["scripts"])
	var reloaded = ProfilerHandler.new(null)
	reloaded._target_finder = func(): return {"session": session, "debugger": debugger}
	assert_true(reloaded.profiler_stop({}).data.untracked_profilers_stopped)
	assert_eq(session.calls.slice(2), [["servers", false, []]],
		"a visual profiler the editor's panel runs is left alone")
	_handler.on_teardown()


func test_custom_monitors_come_back_in_pages() -> void:
	var capture = ProfilerHandler.Capture.new()
	var names := []
	var custom := []
	for i in ProfilerHandler.MAX_CUSTOM_MONITORS + 50:
		names.append("game/m%03d" % i)
		custom.append(i)
	capture.add_monitor_frame(names, _monitor_frame(custom))
	var first: Dictionary = ProfilerHandler.summarize_monitors(capture)
	assert_eq(first.custom.size(), ProfilerHandler.MAX_CUSTOM_MONITORS)
	assert_eq(first.custom_page, {"offset": 0, "total": 250, "next_offset": 200})
	var rest: Dictionary = ProfilerHandler.summarize_monitors(capture, first.custom_page.next_offset)
	assert_eq(rest.custom.size(), 50)
	assert_true(rest.custom.has("game/m249"))
	assert_eq(rest.custom_page.next_offset, null)


# --- answers owed across stops and restarts (Fable's review) -----------------------

func test_a_stop_and_a_start_in_one_go_do_not_mix_their_answers() -> void:
	## batch_execute([profiler_stop, profiler_start]): the stop's answer reaches
	## the editor after the new start.
	var debugger: Node = _start_capture(["scripts"])[1]
	debugger.emit_signal("debug_data", "servers:profile_total", [])
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(1, 0))
	_handler.profiler_stop({})
	_handler.profiler_start({"profilers": ["scripts"]})
	debugger.emit_signal("debug_data", "servers:profile_total", [])  # the stop's off
	debugger.emit_signal("debug_data", "servers:profile_total", [])  # the start's off
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(2, 0))
	var data: Dictionary = _handler.profiler_status({}).data
	assert_eq(data.frames.scripts, 1, "only the new capture's frame")
	assert_false(data.scripts_interrupted, "the stop's answer is not an interruption")
	_handler.on_teardown()


func test_three_quick_starts_keep_the_first_capture_out_of_the_third() -> void:
	var debugger: Node = _start_capture(["scripts"])[1]
	_handler.profiler_start({"profilers": ["visual"]})  # switches the script profiler off
	_handler.profiler_start({"profilers": ["scripts"]})
	debugger.emit_signal("debug_data", "servers:profile_total", [])  # first start's off
	debugger.emit_signal("debug_data", "servers:function_signature", ["res://a.gd::1::first", 0])
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(1, 0))
	debugger.emit_signal("debug_data", "servers:profile_total", [])  # second start's off
	debugger.emit_signal("debug_data", "servers:profile_total", [])  # third start's off
	debugger.emit_signal("debug_data", "servers:function_signature", ["res://c.gd::1::third", 0])
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(2, 0))
	var data: Dictionary = _handler.profiler_get({}).data
	assert_eq(data.functions.map(func(f): return f.function), ["third"])
	assert_false(data.scripts_interrupted)
	_handler.on_teardown()


func test_listening_after_stop_ends_when_the_answer_is_lost() -> void:
	var debugger: Node = _start_capture(["scripts"])[1]
	debugger.emit_signal("debug_data", "servers:profile_total", [])
	_handler.profiler_stop({})
	assert_true(debugger.is_connected("debug_data", _handler._on_debug_data))
	_handler._owed_since_msec -= ProfilerHandler.START_MARKER_TIMEOUT_MSEC + 1
	debugger.emit_signal("debug_data", "performance:profile_frame", _monitor_frame([]))
	assert_false(debugger.is_connected("debug_data", _handler._on_debug_data),
		"the game sends monitors every second, so the listener ends soon after the timeout")


func test_only_frames_end_a_timed_out_wait() -> void:
	var debugger: Node = _start_capture(["scripts"])[1]
	_handler._owed_since_msec -= ProfilerHandler.START_MARKER_TIMEOUT_MSEC + 1
	debugger.emit_signal("debug_data", "servers:drawn", [])
	assert_eq(_handler.profiler_status({}).data.start_marker_lost, [],
		"other server messages do not open the stream")
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(1, 0))
	var status: Dictionary = _handler.profiler_status({}).data
	assert_eq(status.frames.scripts, 1)
	assert_eq(status.start_marker_lost, ["scripts"])
	_handler.on_teardown()


func test_the_game_session_ending_ends_the_listening() -> void:
	var started := _start_capture(["scripts"])
	var session: Object = started[0]
	var debugger: Node = started[1]
	_handler.profiler_stop({})
	assert_true(debugger.is_connected("debug_data", _handler._on_debug_data))
	session.emit_signal("stopped")
	assert_false(debugger.is_connected("debug_data", _handler._on_debug_data))


# --- cost at the caps -------------------------------------------------------------

## A script frame with `count` functions, ids 0..count-1.
func _wide_frame(frame: int, count: int) -> Array:
	var raw := [frame, 0.016, 0.010, 0.002, 0.0166, 0.003, 1, "physics_3d", 2, "step", 0.001, count * 5]
	for k in count:
		raw.append_array([k, 1, 0.00001 * (k + 1), 0.00002 * (k + 1), 0.0])
	return raw


## Fills a capture to the caps the fast way (columns, not the frame path).
func _full_capture(custom_monitors: int) -> Object:
	var capture = ProfilerHandler.Capture.new()
	var rng := RandomNumberGenerator.new()
	rng.seed = 3
	for i in ProfilerHandler.Capture.MAX_FRAMES:
		var f := float(i)
		capture.timing_frame.append(f)
		capture.render_frame.append(f)
		for series in [capture.frame_ms, capture.process_ms, capture.physics_ms, capture.script_ms, capture.cpu_ms, capture.gpu_ms]:
			series.add(rng.randf() * 20.0)
	for k in 512:
		capture.slot_for("res://f.gd::%d::f%d" % [k, k])
		capture.fn_self[k] = rng.randf()
		capture.fn_seen[k] = ProfilerHandler.Capture.MEDIAN_SAMPLES
	var names := []
	for c in custom_monitors:
		names.append("game/m%d" % c)
	for i in ProfilerHandler.Capture.MAX_MONITOR_FRAMES:
		var custom := []
		for c in custom_monitors:
			custom.append(rng.randf())
		capture.add_monitor_frame(names, _monitor_frame(custom))
	return capture


## Catches a return to work proportional to the whole capture, not a frame
## budget: CI runners are 5-6x slower than a laptop. The worst case, a tail of
## half the column (last_frames=18000), takes 1.5 ms on a laptop and 8-10 ms
## on CI; summing every sample again, as before, took 15-20 ms on a laptop.
const GET_BUDGET_MS := 25.0


func test_profiler_get_stays_cheap_at_the_caps() -> void:
	_handler._capture = _full_capture(20)
	for params in [{}, {"last_frames": 600}, {"last_frames": 18000}, {"last_frames": 35990},
			{"per_frame": true, "per_frame_offset": 35000}]:
		var best := INF
		for i in 3:
			var t := Time.get_ticks_usec()
			var result: Dictionary = _handler.profiler_get(params)
			best = minf(best, (Time.get_ticks_usec() - t) / 1000.0)
			assert_false(result.has("error"))
		assert_true(best < GET_BUDGET_MS, "profiler_get %s took %.1f ms" % [params, best])


func test_each_frame_costs_little_to_record() -> void:
	## The cost the editor pays on its main thread for every frame the game
	## sends: 128 functions per frame, the default max_functions.
	_handler._capturing = true
	_handler._profilers.assign(["scripts"])
	for k in 128:
		_handler._on_debug_data("servers:function_signature", ["res://f.gd::%d::f%d" % [k, k], k])
	var frames := []
	for i in 300:
		frames.append(_wide_frame(i, 128))
	var t := Time.get_ticks_usec()
	for raw in frames:
		_handler._on_debug_data("servers:profile_frame", raw)
	var per_frame_ms := (Time.get_ticks_usec() - t) / 1000.0 / frames.size()
	_handler._capturing = false
	assert_eq(_handler._capture.script_frames(), 300)
	assert_true(per_frame_ms < 0.5, "recording one 128-function frame took %.3f ms" % per_frame_ms)


func test_stop_then_start_discards_cached_frame_until_game_exit() -> void:
	var started := _start_capture(["visual"])
	var session: Object = started[0]
	var debugger: Node = started[1]
	for i in 2:
		debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	debugger.emit_signal("debug_data", "visual:profile_frame", _visual_frame(10))
	_handler.profiler_stop({})
	debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	_handler.profiler_start({"profilers": ["visual"]})
	for i in 2:
		debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	debugger.emit_signal("debug_data", "visual:profile_frame", _visual_frame(10))
	debugger.emit_signal("debug_data", "visual:profile_frame", _visual_frame(11))
	var data: Dictionary = _handler.profiler_get({"per_frame": true}).data
	assert_eq(data.per_frame.map(func(r): return r.frame), [11])
	_handler.profiler_stop({})
	debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	session.emit_signal("stopped")
	_handler.profiler_start({"profilers": ["visual"]})
	for i in 2:
		debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	debugger.emit_signal("debug_data", "visual:profile_frame", _visual_frame(1))
	assert_eq(_handler.profiler_status({}).data.frames.visual, 1)
	_handler.on_teardown()


func test_monitor_layout_changes_keep_unidentified_columns_separate() -> void:
	var capture := ProfilerHandler.Capture.new()
	capture.add_monitor_frame([], [10, 11], 0)
	capture.add_monitor_frame([], [20], 0)
	var summary := ProfilerHandler.summarize_monitors(capture)
	assert_eq(summary.custom_page.total, 3)
	assert_eq(summary.custom["custom_0"].count, 1)
	assert_eq(summary.custom["custom_0"].last, 20.0)


func test_signature_without_accepted_frame_is_excluded() -> void:
	var debugger: Node = _start_capture(["scripts"])[1]
	debugger.emit_signal("debug_data", "servers:profile_total", [])
	debugger.emit_signal("debug_data", "servers:function_signature", ["res://a.gd::1::used", 0])
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(1, 0))
	debugger.emit_signal("debug_data", "servers:function_signature", ["res://a.gd::2::unused", 1])
	var rows: Array = _handler.profiler_get({}).data.functions
	assert_eq(rows.size(), 1)
	assert_eq(rows[0].frames_seen, 1)
	_handler.on_teardown()


func test_stop_with_no_further_packets_disconnects_after_timeout() -> void:
	var debugger: Node = _start_capture(["scripts"])[1]
	debugger.emit_signal("debug_data", "servers:profile_total", [])
	_handler.profiler_stop({})
	_handler._owed_since_msec -= ProfilerHandler.START_MARKER_TIMEOUT_MSEC + 1
	_handler.profiler_status({})
	assert_false(debugger.is_connected("debug_data", _handler._on_debug_data))
	_handler.on_teardown()


func test_a_lost_answer_keeps_the_new_function_names() -> void:
	## The game announces each function id once. When its answer to a toggle
	## is lost, the signatures sent while the handler waited still name the
	## frames recorded after the timeout.
	var debugger: Node = _start_capture(["scripts"])[1]
	debugger.emit_signal("debug_data", "servers:function_signature", ["res://a.gd::1::fresh", 0])
	_handler._owed_since_msec -= ProfilerHandler.START_MARKER_TIMEOUT_MSEC + 1
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(1, 0))
	var data: Dictionary = _handler.profiler_get({}).data
	assert_eq(data.functions.map(func(f): return f.function), ["fresh"])
	assert_eq(data.start_marker_lost, ["scripts"])
	_handler.on_teardown()


func test_an_answer_drops_the_signatures_held_before_it() -> void:
	var debugger: Node = _start_capture(["scripts"])[1]
	_handler.profiler_stop({})
	_handler.profiler_start({"profilers": ["scripts"]})
	debugger.emit_signal("debug_data", "servers:function_signature", ["res://old.gd::1::stale", 0])
	debugger.emit_signal("debug_data", "servers:profile_total", [])  # the first start's off
	debugger.emit_signal("debug_data", "servers:function_signature", ["res://b.gd::1::fresh", 1])
	_handler._owed_since_msec -= ProfilerHandler.START_MARKER_TIMEOUT_MSEC + 1
	debugger.emit_signal("debug_data", "servers:profile_frame", _one_function_frame(1, 1))
	var data: Dictionary = _handler.profiler_get({}).data
	assert_eq(data.functions.map(func(f): return f.function), ["fresh"])
	assert_false(_handler._slot_by_id.has(0), "the stale signature was dropped at the answer")
	_handler.on_teardown()


func test_placeholders_follow_the_current_layout_first() -> void:
	var capture := ProfilerHandler.Capture.new()
	capture.add_monitor_frame([], [10, 11], 0)
	capture.add_monitor_frame([], [20], 0)
	var summary := ProfilerHandler.summarize_monitors(capture)
	assert_eq(summary.custom["custom_0"].last, 20.0, "the current layout's first column")
	assert_eq(summary.custom.keys(), ["custom_0", "custom_1", "custom_2"])


func test_stop_timer_disconnects_without_polling() -> void:
	var debugger: Node = _start_capture(["scripts"])[1]
	debugger.emit_signal("debug_data", "servers:profile_total", [])
	_handler.profiler_stop({})
	var timer: SceneTreeTimer = _handler._stop_timer
	assert_true(debugger.is_connected("debug_data", _handler._on_debug_data))
	timer.timeout.emit()
	assert_false(debugger.is_connected("debug_data", _handler._on_debug_data))
	_handler.on_teardown()


func test_old_stop_timer_cannot_disconnect_a_restarted_capture() -> void:
	var debugger: Node = _start_capture(["scripts"])[1]
	debugger.emit_signal("debug_data", "servers:profile_total", [])
	_handler.profiler_stop({})
	var timer: SceneTreeTimer = _handler._stop_timer
	_handler.profiler_start({"profilers": ["scripts"]})
	timer.timeout.emit()
	assert_true(debugger.is_connected("debug_data", _handler._on_debug_data))
	_handler.on_teardown()


func test_live_frame_page_never_advertises_a_moving_cursor() -> void:
	var debugger: Node = _start_capture(["scripts"])[1]
	debugger.emit_signal("debug_data", "servers:profile_total", [])
	for f in [10, 11]:
		debugger.emit_signal("debug_data", "servers:profile_frame", _servers_frame(f))
	var args := {"per_frame": true, "last_frames": 2, "per_frame_limit": 1}
	var page: Dictionary = _handler.profiler_get(args).data.per_frame_page
	assert_eq(page.next_offset, null)
	assert_true(page.requires_stop)
	debugger.emit_signal("debug_data", "servers:profile_frame", _servers_frame(12))
	args.per_frame_offset = 1
	assert_is_error(_handler.profiler_get(args), ErrorCodes.VALUE_OUT_OF_RANGE)
	_handler.profiler_stop({})
	assert_eq(_handler.profiler_get(args).data.per_frame[0].frame, 12)
	_handler.on_teardown()


func test_same_width_engine_announcement_only_names_future_samples() -> void:
	var debugger: Node = _start_capture(["monitors"])[1]
	debugger.emit_signal("debug_data", "performance:profile_frame", _monitor_frame([10]))
	debugger.emit_signal("debug_data", "performance:profile_names", [["new"]])
	debugger.emit_signal("debug_data", "performance:profile_frame", _monitor_frame([20]))
	var custom: Dictionary = _handler.profiler_get({}).data.custom_monitors
	assert_eq(custom.new.count, 1)
	assert_eq(custom.new.last, 20.0)
	assert_eq(custom.custom_0.last, 10.0)
	_handler.on_teardown()


func test_monitors_only_start_switches_off_inherited_script_stream() -> void:
	var session := _fake_session()
	var debugger := _fake_debugger()
	debugger.set_meta(ProfilerHandler.PROFILERS_ON_META, ["scripts"])
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	_handler.profiler_start({"profilers": ["monitors"]})
	assert_eq(session.calls, [["servers", false, []]])
	_handler.on_teardown()


func test_recovery_stop_reply_cannot_interrupt_the_next_capture() -> void:
	var session := _fake_session()
	var debugger := _fake_debugger()
	debugger.set_meta(ProfilerHandler.PROFILERS_ON_META, ["scripts"])
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	_handler.profiler_stop({})
	_handler.profiler_start({"profilers": ["scripts"]})
	for i in 2:
		debugger.emit_signal("debug_data", "servers:profile_total", [])
	assert_false(_handler.profiler_status({}).data.scripts_interrupted)
	_handler.on_teardown()


func test_worker_time_uses_game_cpu_count_only_when_known() -> void:
	var debugger: Node = _start_capture(["scripts"])[1]
	debugger.emit_signal("debug_data", "servers:profile_total", [])
	var frame := _servers_frame(10)
	frame[1] = 0.030
	frame[5] = 0.080
	debugger.emit_signal("debug_data", "servers:profile_frame", frame)
	debugger.emit_signal("debug_data", "mcp:monitor_names_response", [[], 4])
	frame[0] = 11
	debugger.emit_signal("debug_data", "servers:profile_frame", frame)
	frame[0] = 12
	frame[5] = 0.150
	debugger.emit_signal("debug_data", "servers:profile_frame", frame)
	assert_eq(_handler.profiler_status({}).data.frames.scripts, 2)
	assert_eq(_handler.profiler_status({}).data.dropped_frames, 1)
	_handler.on_teardown()


func test_recovery_on_next_game_keeps_its_first_render_frame() -> void:
	var old := _start_capture(["visual"])
	var debugger: Node = old[1]
	for i in 2:
		debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	debugger.emit_signal("debug_data", "visual:profile_frame", _visual_frame(10000))
	_handler.profiler_stop({})
	old[0].emit_signal("stopped")

	var fresh := _fake_session()
	debugger.set_meta(ProfilerHandler.PROFILERS_ON_META, ["visual"])
	_handler._target_finder = func(): return {"session": fresh, "debugger": debugger}
	assert_true(_handler.profiler_stop({}).data.untracked_profilers_stopped)
	debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	assert_eq(_handler.profiler_get({"per_frame": true}).data.per_frame[0].frame, 10000)
	_handler.profiler_start({"profilers": ["visual"]})
	for i in 2:
		debugger.emit_signal("debug_data", "visual:hardware_info", ["cpu", "gpu"])
	debugger.emit_signal("debug_data", "visual:profile_frame", _visual_frame(1))
	var rows: Array = _handler.profiler_get({"per_frame": true}).data.per_frame
	assert_eq(rows.map(func(row): return row.frame), [1])
	_handler.on_teardown()
