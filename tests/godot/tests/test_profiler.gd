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


func suite_name() -> String:
	return "profiler"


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
func is_active() -> bool:
	return active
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

func test_functions_sorted_and_named_from_signatures() -> void:
	var capture = ProfilerHandler.Capture.new()
	capture.add_servers_frame(ProfilerHandler.decode_servers_frame(SERVERS_FRAME))
	capture.add_servers_frame(ProfilerHandler.decode_servers_frame(SERVERS_FRAME))
	var signatures := {0: "res://a.gd::12::_process", 1: "res://b.gd::4::helper"}
	var rows: Array = ProfilerHandler.summarize_functions(capture, signatures, 10, "self")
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
	var top_one: Array = ProfilerHandler.summarize_functions(capture, signatures, 1, "calls")
	assert_eq(top_one.size(), 1)
	assert_eq(top_one[0].function, "_process")


func test_capture_sums_frames_instead_of_storing_them() -> void:
	var capture = ProfilerHandler.Capture.new()
	for i in 300:
		capture.add_servers_frame(ProfilerHandler.decode_servers_frame(_servers_frame(i)))
	assert_eq(capture.script_frames(), 300)
	assert_eq(capture.timing.size(), 300 * ProfilerHandler.Capture.TIMING_STRIDE,
		"one compact timing row per frame")
	var fn: Array = capture.functions[0]
	assert_eq(fn[0], 600, "calls are summed")
	assert_eq(fn[3], 300, "frames_seen counts every frame")
	assert_eq(capture.function_samples(fn, 0).size(), ProfilerHandler.Capture.MEDIAN_SAMPLES,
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
	var kept: PackedFloat64Array = capture.function_samples(capture.functions[0], 0)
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
	assert_eq(capture.monitors.size(), ProfilerHandler.Capture.MAX_MONITOR_FRAMES)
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


func test_per_frame_page_is_one_row_per_frame_number_in_order() -> void:
	var capture = ProfilerHandler.Capture.new()
	capture.add_servers_frame(ProfilerHandler.decode_servers_frame(_servers_frame(10)))
	capture.add_servers_frame(ProfilerHandler.decode_servers_frame(_servers_frame(11)))
	capture.add_visual_frame(ProfilerHandler.decode_visual_frame(_visual_frame(9)))
	capture.add_visual_frame(ProfilerHandler.decode_visual_frame(_visual_frame(10)))
	var page: Dictionary = ProfilerHandler.per_frame_page(capture.timing, capture.render, 0, 10)
	var rows: Array = page.rows
	assert_eq(rows.map(func(r): return r.frame), [9, 10, 11])
	assert_false(rows[0].has("frame_ms"), "frame 9 has only render times")
	assert_eq(rows[1].gpu_render_ms, 4.5)
	assert_eq(rows[1].frame_ms, 16.0)
	assert_false(rows[2].has("gpu_render_ms"), "frame 11 has only script times")
	assert_eq(page.total, 3)
	assert_eq(page.next_offset, null)


func test_per_frame_page_walks_in_bounded_pages() -> void:
	var capture = ProfilerHandler.Capture.new()
	for i in 25:
		capture.add_servers_frame(ProfilerHandler.decode_servers_frame(_servers_frame(i)))
	var first: Dictionary = ProfilerHandler.per_frame_page(capture.timing, capture.render, 0, 10)
	assert_eq(first.rows.size(), 10)
	assert_eq(first.total, 25)
	assert_eq(first.next_offset, 10)
	var last: Dictionary = ProfilerHandler.per_frame_page(capture.timing, capture.render, 20, 10)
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
	assert_eq(data.per_frame[0].gpu_render_ms, 4.5)
	assert_eq(data.per_frame_page.total, 1)
	assert_false(data.per_frame_page.has("rows"), "rows travel once, under per_frame")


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
	assert_eq(session.sent, [["mcp:monitor_names", []]])
	## A sample that lands before the reply takes the names once they arrive.
	debugger.emit_signal("debug_data", "performance:profile_frame", _monitor_frame([3]))
	debugger.emit_signal("debug_data", "mcp:monitor_names_response", [["ai/agents"]])
	debugger.emit_signal("debug_data", "performance:profile_frame", _monitor_frame([7]))
	_handler.profiler_stop({})
	var agents: Dictionary = _handler.profiler_get({}).data.custom_monitors["ai/agents"]
	assert_eq(agents.count, 2)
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
	assert_eq(session.calls, [["servers", true, [64, false]], ["visual", true, []]])
	debugger.emit_signal("debug_data", "servers:profile_frame", SERVERS_FRAME)
	assert_eq(_handler.profiler_status({}).data.frames.scripts, 1)
	_handler.profiler_stop({})
	assert_eq(session.calls.slice(2), [["servers", false, []], ["visual", false, []]])
	assert_false(debugger.is_connected("debug_data", _handler._on_debug_data),
		"the handler listens only while it captures")


func test_teardown_switches_the_game_profilers_off() -> void:
	var session := _fake_session()
	var debugger := _fake_debugger()
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	_handler.profiler_start({"profilers": ["scripts"]})
	_handler.on_teardown()
	assert_eq(session.calls, [["servers", true, [128, false]], ["servers", false, []]])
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
	assert_eq(session.calls.slice(2), [["servers", false, []], ["visual", false, []]])
	assert_false(reloaded.profiler_stop({}).data.untracked_profilers_stopped,
		"a second stop finds nothing left running")
	assert_eq(session.calls.size(), 4)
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
	one_slot_left.resize((ProfilerHandler.Capture.MAX_FRAMES - 1) * ProfilerHandler.Capture.TIMING_STRIDE)
	_handler._capture.timing = one_slot_left
	debugger.emit_signal("debug_data", "servers:profile_frame", SERVERS_FRAME)
	var data: Dictionary = _handler.profiler_status({}).data
	assert_false(data.capturing, "the frame that fills the cap ends the capture")
	assert_true(data.truncated)
	assert_eq(data.frames.scripts, ProfilerHandler.Capture.MAX_FRAMES)
	assert_eq(session.calls, [["servers", true, [128, false]], ["servers", false, []]],
		"the game's profiler is switched off at the cap")
	assert_false(debugger.is_connected("debug_data", _handler._on_debug_data))


func test_stop_leaves_an_inactive_session_alone() -> void:
	var session := _fake_session()
	session.active = false
	var debugger := _fake_debugger()
	debugger.set_meta(ProfilerHandler.PROFILERS_ON_META, true)
	_handler._target_finder = func(): return {"session": session, "debugger": debugger}
	assert_false(_handler.profiler_stop({}).data.untracked_profilers_stopped)
	assert_eq(session.calls, [])
