@tool
extends McpTestSuite

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")

const DiagnosticsCapture := preload("res://addons/godot_ai/utils/diagnostics_capture.gd")
const EditorHandler := preload("res://addons/godot_ai/handlers/editor_handler.gd")
const StubBacktrace := preload("res://tests/stub_backtrace.gd")
const StubSessionPlugin := preload("res://tests/stub_debugger_session_plugin.gd")

## Tests for EditorHandler — editor state, selection, and logs.

var _handler: EditorHandler


func suite_name() -> String:
	return "editor"


func suite_setup(ctx: Dictionary) -> void:
	var log_buffer: McpLogBuffer = ctx.get("log_buffer")
	if log_buffer == null:
		log_buffer = McpLogBuffer.new()
	_handler = EditorHandler.new(log_buffer)


# ----- get_editor_state -----

func test_editor_state_has_version() -> void:
	var result := _handler.get_editor_state({})
	assert_has_key(result, "data")
	assert_has_key(result.data, "godot_version")
	assert_ne(result.data.godot_version, "", "Version should not be empty")


func test_editor_state_has_project_name() -> void:
	var result := _handler.get_editor_state({})
	assert_has_key(result.data, "project_name")


func test_editor_state_has_scene() -> void:
	var result := _handler.get_editor_state({})
	assert_has_key(result.data, "current_scene")
	assert_contains(result.data.current_scene, "main.tscn", "Should have main.tscn open")


func test_editor_state_has_play_status() -> void:
	var result := _handler.get_editor_state({})
	assert_has_key(result.data, "is_playing")


func test_editor_state_game_capture_ready_false_without_debugger_plugin() -> void:
	## Default _handler has no debugger plugin injected — field must still be
	## present and false so callers can poll unconditionally.
	var result := _handler.get_editor_state({})
	assert_has_key(result.data, "game_capture_ready")
	assert_eq(result.data.game_capture_ready, false)
	assert_has_key(result.data, "game_status")
	assert_eq(result.data.game_status.status, "stopped")
	assert_eq(result.data.game_status.helper_live, false)
	assert_eq(result.data.game_status.session_active, false)
	assert_eq(result.data.helper_live, false)
	assert_eq(result.data.session_active, false)


func test_editor_state_game_capture_ready_tracks_debugger_plugin_flag() -> void:
	var plugin := StubSessionPlugin.new()
	var handler := EditorHandler.new(McpLogBuffer.new(), null, plugin)
	var result := handler.get_editor_state({})
	assert_eq(result.data.game_capture_ready, false, "starts false before mcp:hello")
	plugin.begin_game_run()
	plugin._setup_session(101)
	assert_eq(plugin.stopped_connections, [101])
	assert_eq(plugin.break_connections, [101])
	plugin._capture("mcp:hello", [], 101)
	result = handler.get_editor_state({})
	assert_eq(result.data.game_capture_ready, true, "flips true once beacon arrives")
	plugin.begin_game_run()
	result = handler.get_editor_state({})
	assert_eq(result.data.game_capture_ready, false, "new project_run clears stale readiness immediately")


func test_editor_state_game_status_tracks_debugger_plugin_lifecycle() -> void:
	var plugin := McpDebuggerPlugin.new()
	var handler := EditorHandler.new(McpLogBuffer.new(), null, plugin)

	var result := handler.get_editor_state({})
	assert_eq(result.data.game_status.status, "stopped")
	assert_eq(result.data.game_status.helper_live, false)
	assert_eq(result.data.game_status.session_active, false)
	assert_eq(result.data.helper_live, false)
	assert_eq(result.data.session_active, false)

	plugin.begin_game_run(13, true)
	result = handler.get_editor_state({})
	assert_eq(result.data.game_status.status, "launching")
	assert_eq(result.data.game_status.editor_log_cursor, 13)
	assert_eq(result.data.game_status.helper_live, false)
	assert_eq(result.data.game_status.session_active, true)
	assert_eq(result.data.helper_live, false)
	assert_eq(result.data.session_active, true)

	plugin._capture("mcp:hello", [], -1)
	result = handler.get_editor_state({})
	assert_eq(result.data.game_status.status, "live")
	assert_eq(result.data.game_capture_ready, true)
	assert_eq(result.data.game_status.helper_live, true)
	assert_eq(result.data.game_status.session_active, true)
	assert_eq(result.data.helper_live, true)
	assert_eq(result.data.session_active, true)


# ----- get_selection -----

func test_selection_returns_data() -> void:
	var result := _handler.get_selection({})
	assert_has_key(result, "data")
	assert_has_key(result.data, "selected_paths")
	assert_has_key(result.data, "count")
	assert_true(result.data.selected_paths is Array, "selected_paths should be Array")


# ----- get_logs -----

func test_logs_returns_lines() -> void:
	var result := _handler.get_logs({"count": 10})
	assert_has_key(result, "data")
	assert_has_key(result.data, "lines")
	assert_has_key(result.data, "total_count")
	assert_has_key(result.data, "returned_count")


func test_logs_respects_count() -> void:
	var result := _handler.get_logs({"count": 1})
	assert_true(result.data.returned_count <= 1, "Should return at most 1 line")


# ----- clear_logs -----

func test_clear_logs_returns_count() -> void:
	var result := _handler.clear_logs({})
	assert_has_key(result, "data")
	assert_has_key(result.data, "cleared_count")


func test_clear_logs_empties_buffer() -> void:
	## Log some lines, clear, then verify empty
	var buf := McpLogBuffer.new()
	buf.log("test line 1")
	buf.log("test line 2")
	var handler := EditorHandler.new(buf)
	var result := handler.clear_logs({})
	assert_eq(result.data.cleared_count, 2)
	assert_eq(buf.total_count(), 0)


func test_clear_logs_leaves_debugger_errors_tree_by_default() -> void:
	var tree := _make_debugger_errors_tree()
	var handler := EditorHandler.new(McpLogBuffer.new(), null, McpDebuggerPlugin.new(), null, null, tree)
	var result := handler.clear_logs({})
	assert_eq(result.data.cleared_count, 0)
	assert_false(result.data.has("debugger_errors_cleared"), "Errors-tab clear is opt-in")
	var logs := handler.get_logs({"source": "editor", "count": 10})
	assert_eq(logs.data.total_count, 2, "Visible Errors rows must survive a default clear_logs")
	tree.free()


func test_clear_logs_clears_debugger_errors_tree_on_opt_in() -> void:
	var tree := _make_debugger_errors_tree()
	var handler := EditorHandler.new(McpLogBuffer.new(), null, McpDebuggerPlugin.new(), null, null, tree)
	var result := handler.clear_logs({"clear_debugger_errors": true})
	assert_eq(result.data.cleared_count, 0)
	assert_eq(result.data.debugger_errors_cleared, 2)
	var logs := handler.get_logs({"source": "editor", "count": 10})
	assert_eq(logs.data.total_count, 0)
	tree.free()


class DebuggerClearStub:
	extends RefCounted
	var tree: Tree
	var pressed_count := 0

	func _clear_errors_list() -> void:
		pressed_count += 1
		tree.clear()


func test_clear_logs_routes_through_debugger_clear_button() -> void:
	## The real Errors panel must be cleared via its own Clear button so the
	## engine resets error_count/warning_count, the tab badge, and button
	## states — model the panel as button + tree under one container and
	## assert the button's pressed path ran instead of a raw Tree.clear().
	var panel := VBoxContainer.new()
	var toolbar := HBoxContainer.new()
	panel.add_child(toolbar)
	var clear_button := Button.new()
	toolbar.add_child(clear_button)
	var tree := _make_debugger_errors_tree()
	panel.add_child(tree)
	var stub := DebuggerClearStub.new()
	stub.tree = tree
	clear_button.pressed.connect(stub._clear_errors_list)

	var handler := EditorHandler.new(McpLogBuffer.new(), null, McpDebuggerPlugin.new(), null, null, panel)
	var result := handler.clear_logs({"clear_debugger_errors": true})
	assert_eq(result.data.debugger_errors_cleared, 2)
	assert_eq(stub.pressed_count, 1, "Clear must go through the panel's own Clear button")
	assert_true(tree.get_root() == null, "Button handler should have emptied the tree")
	panel.free()


# ----- get_performance_monitors -----

# ----- take_screenshot -----

func test_screenshot_invalid_source() -> void:
	var result := _handler.take_screenshot({"source": "invalid"})
	assert_is_error(result, ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_contains(result.error.message, "viewport_2d")


func test_screenshot_render_mode_requires_a_single_3d_viewport_image() -> void:
	var invalid_mode := _handler.take_screenshot({"render_mode": "wireframe"})
	assert_is_error(invalid_mode, ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_contains(invalid_mode.error.message, "normal")
	assert_is_error(_handler.take_screenshot({"render_mode": false}), ErrorCodes.WRONG_TYPE)
	for source: String in ["viewport_2d", "game", "cinematic"]:
		var invalid_source := _handler.take_screenshot({"source": source, "render_mode": "normal"})
		assert_is_error(invalid_source, ErrorCodes.VALUE_OUT_OF_RANGE)
		assert_contains(invalid_source.error.message, "source='viewport'")
	var invalid_coverage := _handler.take_screenshot({"render_mode": "unshaded", "coverage": true})
	assert_is_error(invalid_coverage, ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_contains(invalid_coverage.error.message, "coverage=false")


class ViewportReadbackStub extends EditorHandler:
	var image: Image
	var modes: Array[Viewport.DebugDraw] = []
	var update_modes: Array[SubViewport.UpdateMode] = []

	func _read_viewport_image(viewport: Viewport) -> Image:
		modes.append(viewport.debug_draw)
		update_modes.append((viewport as SubViewport).render_target_update_mode)
		return image


func test_screenshot_render_mode_restores_previous_state_on_success_and_empty_readback() -> void:
	var viewport := EditorInterface.get_editor_viewport_3d()
	var root := EditorInterface.get_edited_scene_root()
	if viewport == null or viewport.get_camera_3d() == null or root == null:
		skip("No edited scene or 3D viewport camera")
		return
	var target := Node3D.new()
	track(target)
	root.add_child(target, true)
	var target_path := McpScenePath.from_node(target, root)
	var handler := ViewportReadbackStub.new(McpLogBuffer.new())
	handler.image = Image.create_empty(4, 2, false, Image.FORMAT_RGB8)
	var initial_mode := viewport.debug_draw
	var initial_update_mode := viewport.render_target_update_mode
	viewport.debug_draw = Viewport.DEBUG_DRAW_WIREFRAME
	viewport.render_target_update_mode = SubViewport.UPDATE_WHEN_VISIBLE
	var omitted := handler.take_screenshot({})
	var normal := handler.take_screenshot({"render_mode": "normal"})
	var unshaded := handler.take_screenshot({"render_mode": "unshaded", "view_target": target_path,
		"elevation": 35.0, "azimuth": 70.0, "fov": 45.0})
	handler.image = null
	var empty := handler.take_screenshot({"render_mode": "unshaded", "view_target": target_path, "fov": 45.0})
	var restored_mode := viewport.debug_draw
	var restored_update_mode := viewport.render_target_update_mode
	viewport.debug_draw = initial_mode
	viewport.render_target_update_mode = initial_update_mode
	RenderingServer.force_draw(false)

	assert_eq(handler.modes, [Viewport.DEBUG_DRAW_WIREFRAME, Viewport.DEBUG_DRAW_DISABLED,
		Viewport.DEBUG_DRAW_UNSHADED, Viewport.DEBUG_DRAW_UNSHADED])
	assert_eq(handler.update_modes, [SubViewport.UPDATE_WHEN_VISIBLE, SubViewport.UPDATE_ALWAYS,
		SubViewport.UPDATE_ALWAYS, SubViewport.UPDATE_ALWAYS])
	assert_false(omitted.get("data", {}).has("render_mode"))
	assert_eq(omitted.get("data", {}).get("width"), 4)
	assert_eq(normal.get("data", {}).get("render_mode"), "normal")
	var data: Dictionary = unshaded.get("data", {})
	assert_eq(data.get("render_mode"), "unshaded")
	assert_eq(data.get("view_target"), target_path)
	assert_eq(data.get("elevation"), 35.0)
	assert_eq(data.get("azimuth"), 70.0)
	assert_eq(data.get("fov"), 45.0)
	assert_is_error(empty, ErrorCodes.EDITOR_NOT_READY)
	assert_eq(empty.error.data.sub_code, ErrorCodes.SUB_EDITOR_VIEWPORT_EMPTY)
	assert_eq(restored_mode, Viewport.DEBUG_DRAW_WIREFRAME)
	assert_eq(restored_update_mode, SubViewport.UPDATE_WHEN_VISIBLE)


func test_screenshot_orthographic_frame_fits_every_corner_across_aspects() -> void:
	var viewport := SubViewport.new()
	track(viewport)
	var camera := Camera3D.new()
	viewport.add_child(camera)
	EditorInterface.get_base_control().add_child(viewport)
	var bounds := AABB(Vector3(130, -90, 700), Vector3(13, 29, 6200))
	for resolution: Vector2i in [Vector2i(1321, 619), Vector2i(379, 857)]:
		viewport.size = resolution
		for axis: Camera3D.KeepAspect in [Camera3D.KEEP_WIDTH, Camera3D.KEEP_HEIGHT]:
			camera.keep_aspect = axis
			var frame := EditorHandler._orthographic_frame(bounds, Vector2(resolution), axis, 19.0, 23.0, 0.25)
			assert_false(frame.has("error"), str(frame))
			if frame.has("error"):
				continue
			camera.set_orthogonal(frame.size, frame.near, frame.far)
			camera.global_transform = frame.transform
			assert_gt(camera.far, 4000.0, "The temporary far plane must extend past a deep target")
			var tightest_axis := 0.0
			for corner_index in range(8):
				var corner := bounds.get_endpoint(corner_index)
				var unit_pixel := camera.unproject_position(corner) / Vector2(resolution)
				var deviation := (unit_pixel - Vector2(0.5, 0.5)).abs()
				tightest_axis = maxf(tightest_axis, maxf(deviation.x, deviation.y))
				assert_true(deviation.x <= 0.4001 and deviation.y <= 0.4001,
					"Corner %d at %s exceeds the central 80%% for %s / %s" % [corner_index, unit_pixel, resolution, axis])
				assert_true(camera.is_position_in_frustum(corner), "Corner %d was clipped" % corner_index)
			assert_true(is_equal_approx(tightest_axis, 0.4), "Use the available framing space on the limiting axis")


func test_screenshot_orthographic_frame_uses_the_representable_camera_origin() -> void:
	var bounds := AABB(Vector3.ONE * 1.0e9, Vector3.ONE * 128.0)
	var resolution := Vector2(1321, 619)
	var frame := EditorHandler._orthographic_frame(bounds, resolution, Camera3D.KEEP_HEIGHT, 19.0, 23.0, 0.25)
	assert_false(frame.has("error"), str(frame))
	if frame.has("error"):
		return
	var camera: Transform3D = frame.transform
	var half_width: float = frame.size * resolution.aspect() * 0.5
	var half_height: float = frame.size * 0.5
	var limit := 0.0
	for index in range(8):
		var offset := bounds.get_endpoint(index) - camera.origin
		limit = maxf(limit, absf(camera.basis.x.dot(offset)) / half_width)
		limit = maxf(limit, absf(camera.basis.y.dot(offset)) / half_height)
	assert_true(is_equal_approx(limit, 0.8), "The stored camera origin still fits the central 80%%, got %s" % limit)


class FramingStub extends ViewportReadbackStub:
	var frame: Dictionary = {}
	var capture_fov: Variant

	func _capture_viewport_image(_viewport: SubViewport, _render_mode: String, _cam: Camera3D = null,
			cam_xform := Transform3D.IDENTITY, fov: Variant = null, orthographic: Dictionary = {},
			_overlays: Dictionary = {}) -> Image:
		frame = orthographic.merged({"transform": cam_xform})
		capture_fov = fov
		return image


func test_screenshot_perspective_framing_from_orthographic_viewport() -> void:
	var viewport := EditorInterface.get_editor_viewport_3d()
	var root := EditorInterface.get_edited_scene_root()
	if viewport == null or viewport.get_camera_3d() == null or root == null:
		skip("No edited scene or 3D viewport camera")
		return
	var target := Node3D.new()
	track(target)
	root.add_child(target, true)
	var params := {"view_target": McpScenePath.from_node(target, root)}
	var cam := viewport.get_camera_3d()
	var original_projection := cam.projection
	cam.projection = Camera3D.PROJECTION_ORTHOGONAL
	var default_fov := cam.fov
	var handler := FramingStub.new(McpLogBuffer.new())
	handler.image = Image.create_empty(4, 2, false, Image.FORMAT_RGB8)
	var from_ortho := handler.take_screenshot(params)
	var ortho_capture_fov: Variant = handler.capture_fov
	cam.projection = Camera3D.PROJECTION_PERSPECTIVE
	var from_perspective := handler.take_screenshot(params)
	var perspective_capture_fov: Variant = handler.capture_fov
	cam.projection = original_projection
	assert_eq(from_ortho.get("data", {}).get("view_target"), params.view_target, str(from_ortho))
	assert_eq(ortho_capture_fov, default_fov)
	assert_false(from_ortho.get("data", {}).has("fov"))
	assert_eq(from_perspective.get("data", {}).get("view_target"), params.view_target, str(from_perspective))
	assert_eq(perspective_capture_fov, null)


func test_screenshot_orthographic_views_match_editor_axes_and_custom_poles() -> void:
	var root := EditorInterface.get_edited_scene_root()
	var viewport := EditorInterface.get_editor_viewport_3d()
	if root == null or viewport == null or viewport.get_camera_3d() == null:
		skip("No edited scene or 3D viewport camera")
		return
	var target := Node3D.new()
	track(target)
	root.add_child(target, true)
	var target_path := McpScenePath.from_node(target, root)
	var handler := FramingStub.new(McpLogBuffer.new())
	handler.image = Image.create_empty(4, 2, false, Image.FORMAT_RGB8)
	var views := {
		"front": [Vector3.BACK, Vector3.UP],
		"back": [Vector3.FORWARD, Vector3.UP],
		"left": [Vector3.LEFT, Vector3.UP],
		"right": [Vector3.RIGHT, Vector3.UP],
		"top": [Vector3.UP, Vector3.FORWARD],
		"bottom": [Vector3.DOWN, Vector3.BACK],
	}
	for view: String in views:
		var result := handler.take_screenshot({"view_target": target_path, "orthographic_view": view})
		assert_has_key(result, "data", str(result))
		if not result.has("data"):
			continue
		var camera_transform: Transform3D = handler.frame.get("transform", Transform3D.IDENTITY)
		var basis := camera_transform.basis
		assert_true(basis.z.is_equal_approx(views[view][0]), "%s camera side is %s" % [view, basis.z])
		assert_true(basis.y.is_equal_approx(views[view][1]), "%s screen up is %s" % [view, basis.y])
		assert_eq(result.data.get("orthographic_view"), view)
		assert_gt(result.data.get("orthographic_size", 0.0), 0.0)
		assert_eq(result.data.get("orthographic_size"), handler.frame.get("size"))
		assert_false(result.data.has("azimuth"))
		assert_false(result.data.has("elevation"))
	for elevation: float in [-90.0, 89.99, 90.0]:
		var result := handler.take_screenshot({"view_target": target_path, "orthographic_view": "custom",
			"elevation": elevation, "azimuth": 397.0})
		assert_has_key(result, "data", str(result))
		if not result.has("data"):
			continue
		var camera_transform: Transform3D = handler.frame.get("transform", Transform3D.IDENTITY)
		var basis := camera_transform.basis
		var expected := Basis(Vector3.UP, deg_to_rad(37.0)) * Basis(Vector3.RIGHT, -deg_to_rad(elevation))
		assert_true(basis.is_equal_approx(expected), "Roll should follow azimuth at elevation %s" % elevation)
		assert_eq(result.data.get("orthographic_view"), "custom")
		assert_gt(result.data.get("orthographic_size", 0.0), 0.0)
		assert_eq(result.data.get("orthographic_size"), handler.frame.get("size"))
		assert_eq(result.data.get("elevation"), elevation)
		assert_eq(result.data.get("azimuth"), 37.0)


func test_screenshot_orthographic_refuses_conflicting_and_invalid_options() -> void:
	var valid := {"orthographic_view": "top", "view_target": "/Main/Target"}
	var invalid := [
		[{"orthographic_view": 5}, ErrorCodes.WRONG_TYPE, "orthographic_view"],
		[{"orthographic_view": "iso"}, ErrorCodes.VALUE_OUT_OF_RANGE, "orthographic_view"],
		[{"view_target": "  "}, ErrorCodes.MISSING_REQUIRED_PARAM, "view_target"],
		[{"source": "viewport_2d"}, ErrorCodes.VALUE_OUT_OF_RANGE, "viewport"],
		[{"source": "cinematic"}, ErrorCodes.VALUE_OUT_OF_RANGE, "viewport"],
		[{"source": "game"}, ErrorCodes.VALUE_OUT_OF_RANGE, "viewport"],
		[{"coverage": true}, ErrorCodes.VALUE_OUT_OF_RANGE, "coverage"],
		[{"fov": 45.0}, ErrorCodes.VALUE_OUT_OF_RANGE, "fov"],
		[{"elevation": 30.0}, ErrorCodes.VALUE_OUT_OF_RANGE, "elevation"],
		[{"orthographic_view": "custom", "azimuth": 12}, ErrorCodes.MISSING_REQUIRED_PARAM, "elevation"],
		[{"orthographic_view": "custom", "elevation": 30, "azimuth": "45"}, ErrorCodes.WRONG_TYPE, "azimuth"],
		[{"orthographic_view": "custom", "elevation": 91, "azimuth": 0}, ErrorCodes.VALUE_OUT_OF_RANGE, "elevation"],
		[{"orthographic_view": "custom", "elevation": 0, "azimuth": INF}, ErrorCodes.VALUE_OUT_OF_RANGE, "finite"],
	]
	for entry: Array in invalid:
		var result := _handler.take_screenshot(valid.merged(entry[0], true))
		assert_is_error(result, entry[1], "%s returned %s" % [entry[0], result])
		assert_contains(result.get("error", {}).get("message", ""), entry[2])


func _viewport_screenshot_state(viewport: SubViewport) -> Array:
	var cam := viewport.get_camera_3d()
	return [viewport.debug_draw, viewport.render_target_update_mode, cam, cam.get_camera_transform(),
		cam.projection, cam.keep_aspect, cam.size, cam.frustum_offset, cam.fov, cam.near, cam.far]


func test_screenshot_orthographic_camera_preview_needs_user_action() -> void:
	var root := EditorInterface.get_edited_scene_root()
	var viewport := EditorInterface.get_editor_viewport_3d()
	if root == null or viewport == null or viewport.get_camera_3d() == null:
		skip("No edited scene or 3D viewport camera")
		return
	var control := viewport.get_parent()
	while control != null and control.get_class() != &"Node3DEditorViewport":
		control = control.get_parent()
	assert_true(control != null, "The viewport must have its native editor control")
	if control == null:
		return
	var preview := Camera3D.new()
	track(preview)
	root.add_child(preview, true)
	# Register the signal both native preview modes use on this viewport.
	var observer := Callable(control, &"get_class")
	var connected := preview.property_list_changed.connect(observer)
	assert_eq(connected, OK)
	if connected != OK:
		return
	var handler := ViewportReadbackStub.new(McpLogBuffer.new())
	var result := handler.take_screenshot({"orthographic_view": "front",
		"view_target": McpScenePath.from_node(preview, root)})
	preview.property_list_changed.disconnect(observer)
	assert_is_error(result, ErrorCodes.EDITOR_NOT_READY)
	assert_contains(result.get("error", {}).get("message", ""), "Exit Camera Preview or Cinematic Preview")
	var readiness: Dictionary = result.get("error", {}).get("data", {})
	assert_eq(readiness.get("sub_code"), ErrorCodes.SUB_EDITOR_VIEWPORT_UNAVAILABLE)
	assert_eq(readiness.get("retryable"), false)
	assert_eq(handler.modes, [], "Preview refusal must happen before any capture")


func test_screenshot_orthographic_keeps_editor_state_after_capture_and_empty_readback() -> void:
	var viewport := EditorInterface.get_editor_viewport_3d()
	var root := EditorInterface.get_edited_scene_root()
	if viewport == null or viewport.get_camera_3d() == null or root == null:
		skip("No edited scene or 3D viewport camera")
		return
	var target := Node3D.new()
	track(target)
	root.add_child(target, true)
	var params := {"view_target": McpScenePath.from_node(target, root),
		"orthographic_view": "back", "render_mode": "unshaded"}
	var initial := _viewport_screenshot_state(viewport)
	var handler := ViewportReadbackStub.new(McpLogBuffer.new())
	handler.image = Image.create_empty(4, 2, false, Image.FORMAT_RGB8)
	var invalid := handler.take_screenshot(params.merged({"fov": 42.0}, true))
	assert_is_error(invalid, ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_eq(handler.modes, [], "Invalid requests must not reach frame readback")
	assert_eq(_viewport_screenshot_state(viewport), initial)
	var success := handler.take_screenshot(params)
	assert_eq(success.get("data", {}).get("orthographic_view"), "back", str(success))
	assert_eq(success.get("data", {}).get("render_mode"), "unshaded")
	assert_eq(_viewport_screenshot_state(viewport), initial)
	var ordinary := handler.take_screenshot({})
	assert_eq(ordinary.get("data", {}).get("width"), 4)
	assert_false(ordinary.get("data", {}).has("orthographic_view"))
	assert_false(ordinary.get("data", {}).has("orthographic_size"))
	handler.image = null
	var empty := handler.take_screenshot(params)
	assert_is_error(empty, ErrorCodes.EDITOR_NOT_READY)
	assert_eq(empty.get("error", {}).get("data", {}).get("sub_code"), ErrorCodes.SUB_EDITOR_VIEWPORT_EMPTY)
	assert_eq(handler.modes, [Viewport.DEBUG_DRAW_UNSHADED, initial[0], Viewport.DEBUG_DRAW_UNSHADED])
	assert_eq(handler.update_modes, [SubViewport.UPDATE_ALWAYS, initial[1], SubViewport.UPDATE_ALWAYS])
	assert_eq(_viewport_screenshot_state(viewport), initial)


const VIEWPORT_GRID_LAYER := 1 << 25
const VIEWPORT_GIZMO_LAYER := 1 << 26


class OverlayReadbackStub extends ViewportReadbackStub:
	var captures: Array[Dictionary] = []
	var camera_masks: Array[int] = []

	func _capture_viewport_image(viewport: SubViewport, render_mode: String, cam: Camera3D = null,
			cam_xform := Transform3D.IDENTITY, fov: Variant = null, orthographic: Dictionary = {},
			overlays: Dictionary = {}) -> Image:
		captures.append(overlays.duplicate())
		return super._capture_viewport_image(viewport, render_mode, cam, cam_xform, fov, orthographic, overlays)

	func _read_viewport_image(viewport: Viewport) -> Image:
		camera_masks.append(viewport.get_camera_3d().cull_mask)
		return super._read_viewport_image(viewport)


func _viewport_overlay_menu(root: Node, shortcut_name: String) -> Array:
	var settings := EditorInterface.get_editor_settings()
	if settings == null:
		return []
	var shortcut := settings.get_shortcut(shortcut_name)
	if shortcut == null:
		return []
	for menu: MenuButton in root.find_children("*", "MenuButton", true, false):
		var popup := menu.get_popup()
		for index in range(popup.item_count):
			if popup.get_item_shortcut(index) == shortcut and popup.is_item_checkable(index):
				return [popup, index]
	return []


func _overlay_menu_checked(item: Array) -> bool:
	return item[0].is_item_checked(item[1])


func _set_overlay_menu_checked(item: Array, checked: bool) -> void:
	var popup: PopupMenu = item[0]
	if popup.is_item_checked(item[1]) != checked:
		popup.id_pressed.emit(popup.get_item_id(item[1]))


func test_screenshot_viewport_overlays_refuse_invalid_direct_parameters() -> void:
	var handler := OverlayReadbackStub.new(McpLogBuffer.new())
	for field in ["show_grid", "show_gizmos"]:
		for value in [1, "false", null]:
			var invalid := handler.take_screenshot({field: value})
			assert_is_error(invalid, ErrorCodes.WRONG_TYPE)
			assert_contains(invalid.get("error", {}).get("message", ""), field)
	for source in ["viewport_2d", "game", "cinematic"]:
		var invalid := handler.take_screenshot({"source": source, "show_grid": false})
		assert_is_error(invalid, ErrorCodes.VALUE_OUT_OF_RANGE)
		assert_contains(invalid.get("error", {}).get("message", ""), "viewport")
	var coverage := handler.take_screenshot({"coverage": true, "show_gizmos": false})
	assert_is_error(coverage, ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_contains(coverage.get("error", {}).get("message", ""), "coverage")
	var invalid_coverage := handler.take_screenshot({"coverage": [], "show_grid": false})
	assert_is_error(invalid_coverage, ErrorCodes.WRONG_TYPE)
	var invalid_source := handler.take_screenshot({"source": [], "show_gizmos": true})
	assert_is_error(invalid_source, ErrorCodes.WRONG_TYPE)
	assert_eq(handler.captures, [])
	var unavailable := EditorHandler._read_viewport_overlays(null)
	assert_is_error(unavailable, ErrorCodes.EDITOR_NOT_READY)
	var readiness: Dictionary = unavailable.get("error", {}).get("data", {})
	assert_eq(readiness.get("sub_code"), ErrorCodes.SUB_EDITOR_VIEWPORT_UNAVAILABLE)
	assert_eq(readiness.get("retryable"), false)


func test_screenshot_viewport_overlays_mask_preserves_unrelated_layers() -> void:
	# Include scene cull layers and unrelated editor tool layers.
	var other_layers := (1 << 19) | (1 << 24) | (1 << 27) | 1
	var mask := other_layers | VIEWPORT_GRID_LAYER
	for grid: bool in [false, true]:
		for gizmos: bool in [false, true]:
			var actual := EditorHandler._viewport_overlay_mask(mask, {"show_grid": grid, "show_gizmos": gizmos})
			var expected := other_layers | (VIEWPORT_GRID_LAYER if grid else 0) | (VIEWPORT_GIZMO_LAYER if gizmos else 0)
			assert_eq(actual, expected)


func test_screenshot_viewport_overlays_reuse_native_pane_state_and_restore_after_readback() -> void:
	var viewport := EditorInterface.get_editor_viewport_3d()
	var root := EditorInterface.get_edited_scene_root()
	if viewport == null or viewport.get_camera_3d() == null or root == null:
		skip("No edited scene or 3D viewport camera")
		return
	var pane := viewport.get_parent()
	while pane != null and pane.get_class() != &"Node3DEditorViewport":
		pane = pane.get_parent()
	if pane == null:
		skip("No native 3D viewport menu")
		return
	var grid_item := _viewport_overlay_menu(pane, "spatial_editor/view_grid_lines")
	var gizmos_item := _viewport_overlay_menu(pane, "spatial_editor/view_gizmos")
	var global_item := _viewport_overlay_menu(EditorInterface.get_base_control(), "spatial_editor/view_grid")
	if grid_item.is_empty() or gizmos_item.is_empty() or global_item.is_empty():
		skip("No native grid or gizmo controls")
		return
	var target := Node3D.new()
	track(target)
	root.add_child(target, true)
	var target_path := McpScenePath.from_node(target, root)
	var cam := viewport.get_camera_3d()
	var original_mask := cam.cull_mask
	var original_checks := [_overlay_menu_checked(grid_item), _overlay_menu_checked(gizmos_item)]
	_set_overlay_menu_checked(grid_item, true)
	_set_overlay_menu_checked(gizmos_item, false)
	var native_mask := cam.cull_mask
	var global_grid := _overlay_menu_checked(global_item)
	var initial := _viewport_screenshot_state(viewport)
	var handler := OverlayReadbackStub.new(McpLogBuffer.new())
	handler.image = Image.create_empty(4, 2, false, Image.FORMAT_RGB8)
	var native := handler.get_viewport_overlays({})
	var ordinary := handler.take_screenshot({})
	var hidden_grid := handler.take_screenshot({"show_grid": false})
	var shown_gizmos := handler.take_screenshot({"show_gizmos": true, "view_target": target_path,
		"orthographic_view": "front", "render_mode": "unshaded"})
	var after_success := _viewport_screenshot_state(viewport)
	var after_success_mask := cam.cull_mask
	handler.image = null
	var empty := handler.take_screenshot({"show_grid": false, "show_gizmos": true, "view_target": target_path, "fov": 40.0})
	var after_error := _viewport_screenshot_state(viewport)
	var after_error_mask := cam.cull_mask
	var after_error_checks := [_overlay_menu_checked(grid_item), _overlay_menu_checked(gizmos_item), _overlay_menu_checked(global_item)]
	_set_overlay_menu_checked(grid_item, original_checks[0])
	_set_overlay_menu_checked(gizmos_item, original_checks[1])
	cam.cull_mask = original_mask
	RenderingServer.force_draw(false)
	var expected_grid_hidden := {"show_grid": false, "show_gizmos": false, "global_grid_enabled": global_grid}
	var expected_gizmos_shown := {"show_grid": true, "show_gizmos": true, "global_grid_enabled": global_grid}
	assert_eq(native.get("data", {}), {"show_grid": true, "show_gizmos": false, "global_grid_enabled": global_grid})
	assert_eq(native_mask & (VIEWPORT_GRID_LAYER | VIEWPORT_GIZMO_LAYER), VIEWPORT_GRID_LAYER)
	assert_false(ordinary.get("data", {}).has("viewport_overlays"))
	assert_eq(ordinary.get("data", {}).get("width"), 4)
	assert_eq(hidden_grid.get("data", {}).get("viewport_overlays"), expected_grid_hidden, str(hidden_grid))
	assert_eq(shown_gizmos.get("data", {}).get("viewport_overlays"), expected_gizmos_shown, str(shown_gizmos))
	assert_eq(shown_gizmos.get("data", {}).get("orthographic_view"), "front")
	assert_eq(shown_gizmos.get("data", {}).get("render_mode"), "unshaded")
	assert_is_error(empty, ErrorCodes.EDITOR_NOT_READY)
	assert_eq(empty.get("error", {}).get("data", {}).get("sub_code"), ErrorCodes.SUB_EDITOR_VIEWPORT_EMPTY)
	assert_eq(handler.captures, [{}, expected_grid_hidden, expected_gizmos_shown,
		{"show_grid": false, "show_gizmos": true, "global_grid_enabled": global_grid}])
	assert_eq(handler.camera_masks, [native_mask, native_mask, native_mask, native_mask], "Capture must leave the camera object untouched")
	assert_eq(handler.update_modes, [initial[1], SubViewport.UPDATE_ALWAYS, SubViewport.UPDATE_ALWAYS, SubViewport.UPDATE_ALWAYS])
	assert_eq(after_success, initial)
	assert_eq(after_error, initial)
	assert_eq(after_success_mask, native_mask)
	assert_eq(after_error_mask, native_mask)
	assert_eq(after_error_checks, [true, false, global_grid])


func test_screenshot_viewport_overlays_refuse_to_enable_a_globally_disabled_grid() -> void:
	var viewport := EditorInterface.get_editor_viewport_3d()
	var root := EditorInterface.get_edited_scene_root()
	if viewport == null or viewport.get_camera_3d() == null or EditorHandler.viewport_screenshot_precheck(root).has("error"):
		skip("No edited 3D scene or viewport camera")
		return
	var global_item := _viewport_overlay_menu(EditorInterface.get_base_control(), "spatial_editor/view_grid")
	if global_item.is_empty():
		skip("No native global grid control")
		return
	var original := _overlay_menu_checked(global_item)
	_set_overlay_menu_checked(global_item, false)
	var handler := OverlayReadbackStub.new(McpLogBuffer.new())
	var initial := _viewport_screenshot_state(viewport)
	var initial_mask := viewport.get_camera_3d().cull_mask
	var result := handler.take_screenshot({"show_grid": true})
	var after := _viewport_screenshot_state(viewport)
	var after_mask := viewport.get_camera_3d().cull_mask
	var grid_after := _overlay_menu_checked(global_item)
	_set_overlay_menu_checked(global_item, original)
	assert_is_error(result, ErrorCodes.EDITOR_NOT_READY)
	var readiness: Dictionary = result.get("error", {}).get("data", {})
	assert_eq(readiness.get("sub_code"), ErrorCodes.SUB_EDITOR_VIEWPORT_UNAVAILABLE)
	assert_eq(readiness.get("retryable"), false)
	assert_contains(readiness.get("hint", ""), "View Grid")
	assert_eq(handler.captures, [])
	assert_eq(after, initial)
	assert_eq(after_mask, initial_mask)
	assert_false(grid_after)


func test_screenshot_game_not_playing() -> void:
	var result := _handler.take_screenshot({"source": "game"})
	## Same shape as game_eval/game_command's gate: EDITOR_NOT_READY with
	## the GAME_NOT_RUNNING sub-code, not INVALID_PARAMS — the params were
	## fine, the editor just isn't in the required state.
	assert_is_error(result, ErrorCodes.EDITOR_NOT_READY)
	assert_eq(result.error.data.sub_code, ErrorCodes.SUB_EDITOR_GAME_NOT_RUNNING)


# ----- game debug control (#939) -----

func test_game_debug_verification_requires_exact_tick() -> void:
	var before := {"process_ticks": 10, "suspended": true}
	var pending := McpDebuggerPlugin.game_debug_verification(
		"next_frame", before, {"process_ticks": 10, "suspended": true})
	assert_eq(pending.status, "pending")
	assert_eq(pending.ticks_advanced, 0)
	var exact := McpDebuggerPlugin.game_debug_verification(
		"next_frame", before, {"process_ticks": 11, "suspended": true})
	assert_eq(exact.status, "verified")
	assert_eq(exact.ticks_advanced, 1)
	var not_resuspended := McpDebuggerPlugin.game_debug_verification(
		"next_frame", before, {"process_ticks": 11, "suspended": false})
	assert_eq(not_resuspended.status, "pending")
	var too_many := McpDebuggerPlugin.game_debug_verification(
		"next_frame", before, {"process_ticks": 12, "suspended": true})
	assert_eq(too_many.status, "failed")
	assert_eq(too_many.reason, "multiple_process_ticks")


func test_game_debug_verification_suspend_resume_state() -> void:
	var before := {"process_ticks": 3, "suspended": false}
	var suspended := McpDebuggerPlugin.game_debug_verification(
		"suspend", before, {"process_ticks": 3, "suspended": true})
	assert_eq(suspended.status, "verified")
	var resumed := McpDebuggerPlugin.game_debug_verification(
		"resume", {"process_ticks": 3, "suspended": true},
		{"process_ticks": 3, "suspended": false})
	assert_eq(resumed.status, "verified")
	var still_suspended := McpDebuggerPlugin.game_debug_verification(
		"resume", {"process_ticks": 3, "suspended": true},
		{"process_ticks": 3, "suspended": true})
	assert_eq(still_suspended.status, "pending")


# ----- game_command -----

func test_game_command_missing_op() -> void:
	var result := _handler.game_command({})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)


func test_game_command_not_playing() -> void:
	var plugin := McpDebuggerPlugin.new()
	var handler := EditorHandler.new(McpLogBuffer.new(), track(McpConnection.new()), plugin)
	var result := handler.game_command({"op": "get_scene_tree"})
	assert_is_error(result, ErrorCodes.EDITOR_NOT_READY)
	## #651 stage 1: attribute the block to its concrete state.
	assert_eq(result.error.data.sub_code, ErrorCodes.SUB_EDITOR_GAME_NOT_RUNNING)
	assert_eq(result.error.data.retryable, false)
	assert_contains(result.error.data.hint, "project_run")


func test_game_eval_not_playing_carries_sub_code() -> void:
	## Same gate as game_command — the harness editor is never playing
	## while the suite runs, so this exercises the real branch.
	var plugin := McpDebuggerPlugin.new()
	var handler := EditorHandler.new(McpLogBuffer.new(), track(McpConnection.new()), plugin)
	var result := handler.game_eval({"code": "return 1"})
	assert_is_error(result, ErrorCodes.EDITOR_NOT_READY)
	assert_eq(result.error.data.sub_code, ErrorCodes.SUB_EDITOR_GAME_NOT_RUNNING)
	assert_eq(result.error.data.retryable, false)


func test_debugger_plugin_game_command_response_unknown_request() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin._on_game_command_response(["unknown-id", "{\"ok\":true}"])
	assert_true(true, "Unknown responses should be ignored without crashing")


# ----- viewport_screenshot_precheck (#456: stop returning INTERNAL_ERROR on 2D) -----

func test_viewport_precheck_passes_for_node3d_root() -> void:
	## Happy path: scene_root is Node3D, precheck returns empty dict so
	## take_screenshot falls through to its normal capture path.
	var root := Node3D.new()
	var result := EditorHandler.viewport_screenshot_precheck(root)
	root.free()
	assert_eq(result, {}, "Node3D root should return {} (no error)")


func test_viewport_precheck_rejects_node2d_root() -> void:
	var root := Node2D.new()
	var result := EditorHandler.viewport_screenshot_precheck(root)
	root.free()
	assert_is_error(result, ErrorCodes.EDITOR_NOT_READY)
	assert_has_key(result.error, "data")
	## #651 stage 1: sub-code names the state; editor_state stays for
	## pre-#651 consumers.
	assert_eq(result.error.data.sub_code, ErrorCodes.SUB_EDITOR_VIEWPORT_NOT_3D)
	assert_eq(result.error.data.retryable, false)
	assert_eq(result.error.data.editor_state, "viewport_not_3d")
	assert_eq(result.error.data.scene_root_type, "Node2D")
	## The message must mention the 2D nature, cinematic alternative, and
	## scene_get_hierarchy so the LLM can actually act on it.
	assert_contains(result.error.message, "Node2D")
	assert_contains(result.error.message, "cinematic")
	assert_contains(result.error.message, "viewport_2d")
	assert_contains(result.error.message, "scene_get_hierarchy")
	assert_eq(result.error.data.suggestion, "use source='viewport_2d' for 2D scenes")


func test_viewport_precheck_rejects_control_root() -> void:
	var root := Control.new()
	var result := EditorHandler.viewport_screenshot_precheck(root)
	root.free()
	assert_is_error(result, ErrorCodes.EDITOR_NOT_READY)
	assert_eq(result.error.data.editor_state, "viewport_not_3d")
	assert_eq(result.error.data.scene_root_type, "Control")


func test_viewport_precheck_rejects_plain_node_root_with_no_3d_descendants() -> void:
	## A scene rooted at a plain Node with no Node3D anywhere in the tree
	## leaves the 3D viewport empty — reject with the generic non-3D hint.
	var root := Node.new()
	var result := EditorHandler.viewport_screenshot_precheck(root)
	root.free()
	assert_is_error(result, ErrorCodes.EDITOR_NOT_READY)
	assert_eq(result.error.data.editor_state, "viewport_not_3d")
	assert_eq(result.error.data.scene_root_type, "Node")
	assert_contains(result.error.message, "no Node3D content")


func test_viewport_precheck_passes_for_plain_node_root_with_3d_descendant() -> void:
	## Common pattern: scene root is a plain Node (or scene-organizing
	## wrapper) with a Node3D child. The 3D viewport CAN render the
	## descendant, so don't reject.
	var root := Node.new()
	var child := Node3D.new()
	root.add_child(child)
	var result := EditorHandler.viewport_screenshot_precheck(root)
	root.free()
	assert_eq(result, {}, "plain Node root with Node3D descendant should pass")


func test_viewport_precheck_passes_for_node2d_root_with_3d_descendant() -> void:
	## Less common but valid: a Node2D root containing a Node3D descendant
	## (e.g. a UI scene that embeds a 3D preview). The 3D viewport has
	## content to render — don't reject on root type alone.
	var root := Node2D.new()
	var child := Node3D.new()
	root.add_child(child)
	var result := EditorHandler.viewport_screenshot_precheck(root)
	root.free()
	assert_eq(result, {}, "Node2D root with Node3D descendant should pass")


func test_viewport_precheck_rejects_node2d_root_with_only_2d_descendants() -> void:
	## A Node2D scene with only Node2D / Control descendants still has
	## no 3D content. Must reject (the original 2D-scene problem).
	var root := Node2D.new()
	var child := Sprite2D.new()
	root.add_child(child)
	var result := EditorHandler.viewport_screenshot_precheck(root)
	root.free()
	assert_is_error(result, ErrorCodes.EDITOR_NOT_READY)
	assert_eq(result.error.data.editor_state, "viewport_not_3d")
	assert_eq(result.error.data.scene_root_type, "Node2D")


func test_viewport_precheck_walks_deep_descendants() -> void:
	## DFS must reach Node3D content nested multiple levels deep, not
	## just direct children.
	var root := Node.new()
	var mid := Node.new()
	var deep := Node3D.new()
	root.add_child(mid)
	mid.add_child(deep)
	var result := EditorHandler.viewport_screenshot_precheck(root)
	root.free()
	assert_eq(result, {}, "deeply-nested Node3D should be discovered")


func test_viewport_precheck_rejects_null_scene() -> void:
	var result := EditorHandler.viewport_screenshot_precheck(null)
	assert_is_error(result, ErrorCodes.EDITOR_NOT_READY)
	## #651 stage 1: the honest state for a null root is "no scene", not
	## "scene lacks 3D content" — the sub-code is relabeled while
	## editor_state keeps the pre-#651 value for existing consumers.
	assert_eq(result.error.data.sub_code, ErrorCodes.SUB_EDITOR_NO_SCENE)
	assert_eq(result.error.data.editor_state, "viewport_not_3d")
	assert_eq(result.error.data.scene_root_type, "")
	assert_contains(result.error.message, "no scene is open")


func test_viewport_precheck_passes_for_node3d_subclass() -> void:
	## Camera3D extends Node3D — a scene rooted at any Node3D subclass
	## should pass the precheck (the 3D viewport will render it).
	var root := Camera3D.new()
	var result := EditorHandler.viewport_screenshot_precheck(root)
	root.free()
	assert_eq(result, {}, "Node3D subclass root should pass")


func test_debugger_plugin_capture_prefix() -> void:
	var plugin := McpDebuggerPlugin.new()
	assert_true(plugin._has_capture("mcp"), "Should accept 'mcp' prefix")
	assert_true(not plugin._has_capture("foo"), "Should reject other prefixes")


func test_debugger_plugin_ignores_unknown_messages() -> void:
	var plugin := McpDebuggerPlugin.new()
	assert_true(not plugin._capture("mcp:not_a_real_message", [], 0), "Unknown mcp message returns false")


func test_debugger_plugin_claims_the_profiler_monitor_names_reply() -> void:
	## The profiler reads the reply from ScriptEditorDebugger.debug_data; the
	## plugin claims it so the editor does not warn about an unknown message.
	var plugin := McpDebuggerPlugin.new()
	assert_true(plugin._capture("mcp:monitor_names_response", [["ai/agents"]], 0))


func test_debugger_plugin_screenshot_error_unknown_request() -> void:
	## _on_screenshot_error for an unknown request_id must silently drop
	## (the request already timed out or was reaped) without crashing.
	var plugin := McpDebuggerPlugin.new()
	plugin._on_screenshot_error(["unknown-id", "whatever"])
	assert_true(true, "No crash when replying to unknown request_id")


func test_debugger_plugin_clear_pending_disconnects_timer() -> void:
	## Audit blind spot from #297: on screenshot success, _clear_pending used
	## to only erase the dict entry, leaving the SceneTreeTimer + bound
	## timeout lambda alive until the timer naturally fired (up to 8s).
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null:
		skip("No SceneTree available")
		return
	var plugin := McpDebuggerPlugin.new()
	var rid := "rid-clear-pending"
	var cb := func() -> void: pass
	var timer := tree.create_timer(60.0)
	timer.timeout.connect(cb)
	plugin._pending[rid] = {
		"connection": null,
		"timer": timer,
		"timeout_callable": cb,
	}
	assert_true(timer.timeout.is_connected(cb), "precondition: timer connected before clear")
	plugin._clear_pending(rid)
	assert_false(plugin._pending.has(rid), "_clear_pending should erase the request entry")
	assert_false(timer.timeout.is_connected(cb), "_clear_pending should disconnect timeout signal")


# ----- #777: game screenshot stale-frame plumbing + honest timeout -----

## Records send_deferred_response payloads instead of touching a real socket.
class _StubConnection:
	extends McpConnection
	var captured: Array = []

	func send_deferred_response(request_id: String, payload: Dictionary) -> void:
		captured.append({"request_id": request_id, "payload": payload})


func test_game_debug_direct_session_message_mapping() -> void:
	var suspend := McpDebuggerPlugin.direct_game_debug_message("suspend", true)
	assert_eq(suspend.message, "scene:suspend_changed")
	assert_eq(suspend.data, [true])
	var resume := McpDebuggerPlugin.direct_game_debug_message("resume", false)
	assert_eq(resume.message, "scene:suspend_changed")
	assert_eq(resume.data, [false])
	var step := McpDebuggerPlugin.direct_game_debug_message("next_frame", false)
	assert_eq(step.message, "scene:next_frame")
	assert_eq(step.data, [])
	assert_true(McpDebuggerPlugin.direct_game_debug_message("bad", false).is_empty())


func test_game_debug_control_rejects_overlapping_mutation() -> void:
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	_mark_game_live(plugin)
	plugin._pending["rid-active-suspend"] = {
		"kind": "game_debug_control",
		"action": "suspend",
	}
	plugin._begin_game_debug_control("resume", "rid-overlap", conn, 5.0)
	assert_eq(conn.captured.size(), 1, "overlapping mutation must fail before another native toggle")
	assert_eq(conn.captured[0].payload.error.code, ErrorCodes.EDITOR_NOT_READY)
	assert_eq(conn.captured[0].payload.error.data.active_action, "suspend")
	assert_eq(conn.captured[0].payload.error.data.action, "resume")
	assert_true(conn.captured[0].payload.error.data.retryable)
	plugin._pending.erase("rid-active-suspend")
	conn.free()


func test_game_debug_control_guard_starts_after_dispatch_registration() -> void:
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null:
		skip("No SceneTree available")
		return
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	plugin.request_game_debug_control("not_an_action", "rid-debug-guard", conn)
	assert_eq(conn.captured.size(), 0, "guard reply must not race the dispatcher registration")
	plugin._begin_game_debug_control("not_an_action", "rid-debug-guard", conn, 5.0)
	assert_eq(conn.captured.size(), 1, "the deferred completion entry must return the guard error")
	assert_eq(conn.captured[0].request_id, "rid-debug-guard")
	assert_eq(conn.captured[0].payload.error.code, ErrorCodes.VALUE_OUT_OF_RANGE)
	conn.free()


## Records the positive liveness transition without requiring a real debugger
## session. The production method is still covered end-to-end by live smoke.
class _RecordingEvalPlugin:
	extends McpDebuggerPlugin
	var dispatched: Dictionary = {}

	func _send_eval(
		tree: SceneTree,
		code: String,
		request_id: String,
		connection: McpConnection,
		timeout_sec: float,
	) -> void:
		dispatched = {
			"tree": tree,
			"code": code,
			"request_id": request_id,
			"connection": connection,
			"timeout_sec": timeout_sec,
		}


## Flip a bare plugin's flags so get_game_status() reports "live", the state
## the timeout's GAME_HELPER_TIMEOUT branch requires.
func _mark_game_live(plugin: McpDebuggerPlugin) -> void:
	plugin._game_run_active = true
	plugin._game_ready = true
	plugin._ready_run_token = plugin._game_run_token


# ----- #859: game_eval liveness gate + session-close fast failure -----

func test_eval_liveness_positive_response_dispatches_eval() -> void:
	var plugin := _RecordingEvalPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-eval-live"
	_mark_game_live(plugin)
	plugin._pending[rid] = {
		"kind": "eval_liveness",
		"connection": conn,
		"code": "return 42",
		"eval_timeout_sec": 7.5,
		"run_token": plugin._game_run_token,
	}
	assert_true(plugin._capture("mcp:eval_liveness_response", [rid, true], 0),
		"the editor should capture positive helper liveness replies")
	assert_false(plugin._pending.has(rid), "the liveness reply clears the probe")
	assert_eq(plugin.dispatched.code, "return 42")
	assert_eq(plugin.dispatched.request_id, rid)
	assert_eq(plugin.dispatched.connection, conn)
	assert_eq(plugin.dispatched.timeout_sec, 7.5)
	assert_eq(conn.captured.size(), 0, "a live probe should not emit an error")
	conn.free()


func test_eval_probe_without_active_debugger_session_fails_fast() -> void:
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null:
		skip("No SceneTree available")
		return
	var plugin := _RecordingEvalPlugin.new()
	_mark_game_live(plugin)
	if plugin._game_session() != null:
		skip("an active debugger session is present; no-session branch not exercised")
		return
	var conn := _StubConnection.new()
	var rid := "rid-probe-no-session"

	plugin._probe_then_eval(
		tree, "return 42", rid, conn, 10.0, plugin._game_run_token
	)

	assert_true(plugin.dispatched.is_empty(), "the eval must not be dispatched")
	assert_false(plugin._pending.has(rid), "the guard must not leave pending state")
	assert_eq(conn.captured.size(), 1, "one deferred failure reply")
	assert_eq(conn.captured[0].payload.error.code, ErrorCodes.EVAL_GAME_NOT_READY)
	assert_contains(conn.captured[0].payload.error.message, "debugger session")
	assert_eq(conn.captured[0].payload.error.data.sub_code,
		ErrorCodes.GAME_NOT_READY_SUB_SESSION_GONE)
	conn.free()


func test_eval_liveness_negative_response_fails_fast() -> void:
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-eval-not-live"
	_mark_game_live(plugin)
	plugin._pending[rid] = {
		"kind": "eval_liveness",
		"connection": conn,
		"code": "return 1",
		"eval_timeout_sec": 10.0,
		"run_token": plugin._game_run_token,
	}
	assert_true(plugin._capture("mcp:eval_liveness_response", [rid, false], 0),
		"the editor should capture helper liveness replies")
	assert_false(plugin._pending.has(rid), "the liveness reply clears the probe")
	assert_eq(conn.captured.size(), 1, "one deferred failure reply")
	var error: Dictionary = conn.captured[0].payload.error
	assert_eq(error.code, ErrorCodes.EVAL_GAME_NOT_READY)
	assert_contains(error.message, "backgrounded",
		"the fast failure should preserve the existing recovery hint")
	assert_eq(error.data.sub_code, ErrorCodes.GAME_NOT_READY_SUB_LOOP_STALLED)
	conn.free()


func test_eval_liveness_timeout_fails_fast() -> void:
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-eval-probe-timeout"
	plugin._pending[rid] = {"kind": "eval_liveness", "connection": conn}
	plugin._on_eval_liveness_timeout(rid)
	assert_false(plugin._pending.has(rid), "the timeout clears the probe")
	assert_eq(conn.captured.size(), 1, "one deferred failure reply")
	var error: Dictionary = conn.captured[0].payload.error
	assert_eq(error.code, ErrorCodes.EVAL_GAME_NOT_READY)
	assert_contains(error.message, "250ms", "the message states the fast budget")
	assert_eq(error.data.sub_code, ErrorCodes.GAME_NOT_READY_SUB_LIVENESS_TIMEOUT)
	conn.free()


func test_eval_liveness_timeout_names_break_when_parked() -> void:
	## A game parked at a debugger break can't answer the liveness probe; the
	## timeout must attribute the break (with its reason) instead of the
	## generic backgrounded/frozen hint that sends the caller chasing the
	## wrong fix.
	var plugin := McpDebuggerPlugin.new()
	_mark_game_live(plugin)
	plugin.note_debug_break(false, "Invalid call. Nonexistent function 'foo' in base 'Nil'.")
	var conn := _StubConnection.new()
	var rid := "rid-eval-probe-timeout-break"
	plugin._pending[rid] = {"kind": "eval_liveness", "connection": conn}
	plugin._on_eval_liveness_timeout(rid)
	assert_false(plugin._pending.has(rid), "the timeout clears the probe")
	assert_eq(conn.captured.size(), 1, "one deferred failure reply")
	var error: Dictionary = conn.captured[0].payload.error
	assert_eq(error.code, ErrorCodes.EVAL_GAME_NOT_READY)
	assert_contains(error.message, "debugger break",
		"the break state is named in the message")
	assert_eq(error.data.sub_code, ErrorCodes.GAME_NOT_READY_SUB_BREAK)
	conn.free()


func test_eval_liveness_response_names_break_when_parked() -> void:
	## A parked game that does answer the probe reports its loop as not
	## advancing; the reply must attribute the break (with its reason) instead
	## of the generic backgrounded/frozen hint.
	var plugin := _RecordingEvalPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-eval-live-break"
	_mark_game_live(plugin)
	plugin.note_debug_break(false, "Invalid call. Nonexistent function 'foo' in base 'Nil'.")
	plugin._pending[rid] = {
		"kind": "eval_liveness",
		"connection": conn,
		"code": "return 42",
		"eval_timeout_sec": 10.0,
		"run_token": plugin._game_run_token,
	}
	plugin._on_eval_liveness_response([rid, false])
	assert_true(plugin.dispatched.is_empty(), "a parked game's eval is not dispatched")
	assert_false(plugin._pending.has(rid), "the liveness reply clears the probe")
	assert_eq(conn.captured.size(), 1, "one deferred failure reply")
	var error: Dictionary = conn.captured[0].payload.error
	assert_eq(error.code, ErrorCodes.EVAL_GAME_NOT_READY)
	assert_contains(error.message, "debugger break",
		"the break state is named in the message")
	assert_eq(error.data.sub_code, ErrorCodes.GAME_NOT_READY_SUB_BREAK)
	conn.free()


func test_eval_liveness_timeout_from_prior_run_ignores_the_new_runs_break() -> void:
	## A probe left pending by a replaced run must not be labelled with the
	## replacement run's break state.
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-eval-probe-prior-run"
	_mark_game_live(plugin)
	plugin._pending[rid] = {
		"kind": "eval_liveness", "connection": conn, "run_token": plugin._game_run_token,
	}
	plugin.begin_game_run()
	plugin.note_debug_break(false, "Invalid call. Nonexistent function 'foo' in base 'Nil'.")
	plugin._on_eval_liveness_timeout(rid)
	assert_eq(conn.captured.size(), 1, "one deferred failure reply")
	var error: Dictionary = conn.captured[0].payload.error
	assert_eq(error.code, ErrorCodes.EVAL_GAME_NOT_READY)
	assert_contains(error.message, "game run changed")
	assert_eq(error.data.sub_code, ErrorCodes.GAME_NOT_READY_SUB_RUN_CHANGED)
	conn.free()


func test_eval_with_no_tracked_run_names_the_missing_run() -> void:
	## The editor can report a playing scene while the plugin tracks no run.
	## That reply is told apart from a run that ended while the eval waited.
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null:
		skip("No SceneTree available")
		return
	var plugin := _RecordingEvalPlugin.new()
	var conn := _StubConnection.new()
	plugin._eval_ready_frame_waiter = func() -> void: pass

	await plugin._wait_then_eval(
		tree, "return 42", "rid-no-run", conn, 10.0, plugin._game_run_token
	)
	plugin._eval_ready_frame_waiter = Callable()

	assert_true(plugin.dispatched.is_empty(), "nothing is dispatched without a run")
	assert_eq(conn.captured.size(), 1, "one deferred failure reply")
	var error: Dictionary = conn.captured[0].payload.error
	assert_eq(error.code, ErrorCodes.EVAL_GAME_NOT_READY)
	assert_eq(error.data.sub_code, ErrorCodes.GAME_NOT_READY_SUB_NO_RUN)
	conn.free()


func test_game_failures_keep_their_code_and_report_the_cause() -> void:
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	plugin._send_game_command(null, "get_ui_elements", {}, "gone", conn, 1.0)
	plugin._send_take_screenshot(null, "shot", 128, conn, 1.0)
	for rid in ["command", "capture"]:
		plugin._pending[rid] = {"connection": conn}
	plugin._on_game_command_error(["command", "bad target"])
	plugin._on_screenshot_error(["capture", "no frame"])
	assert_eq(conn.captured.size(), 4)
	for i in conn.captured.size():
		var err: Dictionary = conn.captured[i].payload.error
		assert_eq(err.code, ErrorCodes.INTERNAL_ERROR)
		assert_eq(err.data.sub_code, "GAME_NOT_READY_SESSION_GONE" if i < 2 else "GAME_REPORTED_ERROR")
	assert_eq(conn.captured[2].payload.error.message, "bad target")
	conn.free()


## Returns a registered but inactive session, so the send paths arm their
## timeouts without a running game.
class _IdleSessionPlugin:
	extends McpDebuggerPlugin

	## Stands in for the break state of a session that no game is attached to.
	var parked := false

	func _game_session() -> EditorDebuggerSession:
		return get_session(0)

	func _bound_game_is_parked() -> bool:
		return parked or super._bound_game_is_parked()


func test_command_and_control_timeouts_report_their_own_causes() -> void:
	var host := EditorPlugin.new()
	var plugin := _IdleSessionPlugin.new()
	host.add_debugger_plugin(plugin)
	var conn := _StubConnection.new()
	_mark_game_live(plugin)
	plugin._send_game_command(Engine.get_main_loop(), "get_ui_elements", {}, "command", conn, 60.0)
	plugin._begin_game_debug_control("suspend", "control", conn, 60.0)
	for rid in ["command", "control"]:
		assert_has_key(plugin._pending, rid)
		var pending: Dictionary = plugin._pending.get(rid, {})
		if pending.is_empty():
			continue
		pending.timer.timeout.disconnect(pending.timeout_callable)
		pending.timeout_callable.call()
		assert_false(plugin._pending.has(rid), rid)
	host.remove_debugger_plugin(plugin)
	host.free()
	assert_eq(conn.captured.size(), 2)
	if conn.captured.size() == 2:
		var command: Dictionary = conn.captured[0].payload.error
		assert_eq(command.code, ErrorCodes.INTERNAL_ERROR)
		assert_eq(command.data.sub_code, "GAME_COMMAND_TIMEOUT")
		var control: Dictionary = conn.captured[1].payload.error
		assert_eq(control.code, ErrorCodes.INTERNAL_ERROR)
		assert_eq(control.data.sub_code, "GAME_CONTROL_TIMEOUT")
		assert_eq(control.data.action, "suspend")
	conn.free()


## #1358: a game that is gone, or parked at a debugger break, cannot finish a
## request it had started. Each must be answered then, not at its own timeout.
func test_pending_game_requests_are_answered_when_the_run_ends() -> void:
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	_mark_game_live(plugin)
	plugin._pending["shot"] = {"kind": "screenshot", "connection": conn}
	plugin._pending["command"] = {"kind": "game_command", "op": "input_key", "connection": conn}
	plugin.end_game_run()
	assert_true(plugin._pending.is_empty())
	assert_eq(conn.captured.size(), 2)
	for reply in conn.captured:
		assert_eq(reply.payload.error.code, ErrorCodes.INTERNAL_ERROR)
		assert_eq(reply.payload.error.data.sub_code, ErrorCodes.GAME_NOT_READY_SUB_RUN_ENDED)
	assert_contains(conn.captured[1].payload.error.message, "input_key")
	conn.free()


func test_ready_waits_stop_when_the_run_ends() -> void:
	var tree := Engine.get_main_loop() as SceneTree
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var frames := [0]
	plugin._eval_ready_frame_waiter = func() -> void:
		frames[0] += 1
		if frames[0] == 3:
			plugin.end_game_run()
	for wait: Callable in [
		func() -> void: await plugin._settle_capture_ready(tree, "shot", 0, conn, 1.0),
		func() -> void: await plugin._settle_game_command_ready(tree, "input_key", {}, "command", conn, 1.0),
	]:
		frames[0] = 0
		plugin.begin_game_run()
		await wait.call()
		assert_eq(frames[0], 3, "a launching game is waited for until its run ends")
	plugin._eval_ready_frame_waiter = Callable()
	assert_eq(conn.captured.size(), 2)
	for reply in conn.captured:
		assert_eq(reply.payload.error.data.sub_code, ErrorCodes.GAME_NOT_READY_SUB_RUN_ENDED)
	conn.free()


func test_ready_wait_ignores_another_games_break() -> void:
	var host := EditorPlugin.new()
	var plugin := _IdleSessionPlugin.new()
	host.add_debugger_plugin(plugin)
	var conn := _StubConnection.new()
	plugin.begin_game_run()
	var frames := [0]
	plugin._eval_ready_frame_waiter = func() -> void:
		frames[0] += 1
		if frames[0] == 1:
			plugin.note_debug_break(false, "Invalid call.")
		elif frames[0] == 3:
			plugin.parked = true
	await plugin._settle_capture_ready(Engine.get_main_loop(), "shot", 0, conn, 1.0)
	plugin._eval_ready_frame_waiter = Callable()
	host.remove_debugger_plugin(plugin)
	host.free()
	assert_eq(frames[0], 3, "only a break in the game that was asked ends the wait")
	assert_eq(conn.captured.size(), 1)
	conn.free()


func test_ready_waits_refuse_a_replacement_run() -> void:
	var tree := Engine.get_main_loop() as SceneTree
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	plugin.begin_game_run()
	plugin._eval_ready_frame_waiter = func() -> void:
		plugin.end_game_run()
		plugin.begin_game_run()
		_mark_game_live(plugin)
	await plugin._settle_game_command_ready(tree, "input_key", {}, "command", conn, 1.0)
	plugin._eval_ready_frame_waiter = Callable()
	assert_eq(conn.captured.size(), 1)
	assert_eq(conn.captured[0].payload.error.data.sub_code, ErrorCodes.GAME_NOT_READY_SUB_RUN_CHANGED)
	conn.free()


func test_break_answers_only_the_command_it_caught() -> void:
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	_mark_game_live(plugin)
	plugin.note_debug_break(false, "Invalid call.")
	var started: int = plugin._break_started_msec
	var session: int = plugin._game_session_id
	plugin._pending["caught"] = {"kind": "game_command", "op": "input_key", "connection": conn, "session_id": session, "sent_msec": started - 5}
	plugin._pending["later"] = {"kind": "game_command", "op": "get_scene_tree", "connection": conn, "session_id": session, "sent_msec": started + 5}
	plugin._pending["eval"] = {"kind": "eval", "connection": conn}
	plugin._settle_requests_caught_by_break(plugin._game_run_token, started)
	assert_true(conn.captured.is_empty(), "a break with an eval pending may be the eval's own")
	plugin._pending.erase("eval")
	plugin._settle_requests_caught_by_break(plugin._game_run_token, started - 1)
	assert_true(conn.captured.is_empty(), "an earlier break's timer settles nothing")
	plugin._settle_requests_caught_by_break(plugin._game_run_token, started)
	assert_false(plugin._pending.has("caught"))
	assert_has_key(plugin._pending, "later", "a parked game still answers new commands")
	assert_eq(conn.captured.size(), 1)
	var error: Dictionary = conn.captured[0].payload.error
	assert_eq(error.data.sub_code, ErrorCodes.GAME_NOT_READY_SUB_BREAK)
	assert_contains(error.message, "input_key")
	assert_contains(error.message, "Invalid call")
	plugin._pending.clear()
	conn.free()


func test_screenshot_at_a_break_names_the_break() -> void:
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	_mark_game_live(plugin)
	plugin.note_debug_break(false, "Invalid call.")
	for rid in ["frame", "no-frame"]:
		plugin._pending[rid] = {"kind": "screenshot", "connection": conn, "at_break": true}
	plugin._on_screenshot_response(["frame", "", 1, 1, 1, 1, 7, true])
	plugin._on_screenshot_error(["no-frame", "The game paused before it drew its first frame"])
	assert_eq(conn.captured.size(), 2)
	var data: Dictionary = conn.captured[0].payload.data
	assert_true(data.stale_frame)
	assert_contains(data.note, "last frame")
	assert_contains(data.note, "debugger break")
	assert_eq(conn.captured[1].payload.error.data.sub_code, ErrorCodes.GAME_NOT_READY_SUB_BREAK)
	conn.free()


func test_actions_that_need_frames_are_refused_at_a_break() -> void:
	var tree := Engine.get_main_loop() as SceneTree
	var host := EditorPlugin.new()
	var plugin := _IdleSessionPlugin.new()
	host.add_debugger_plugin(plugin)
	var conn := _StubConnection.new()
	_mark_game_live(plugin)
	plugin.note_debug_break(false, "Invalid call.")
	assert_false(plugin._bound_game_is_parked(), "another game's break does not park this one")
	plugin.parked = true
	plugin._send_game_command(tree, "input_sequence", {"steps": [{"action": "ui_accept", "at_frame": 5}]}, "sequence", conn, 60.0)
	assert_true(conn.captured.is_empty(), "the dispatcher drops a reply sent before the handler returns")
	plugin._begin_game_debug_control("next_frame", "step", conn, 60.0)
	assert_true(plugin._pending.is_empty(), "neither is sent to the game")
	host.remove_debugger_plugin(plugin)
	host.free()
	assert_eq(conn.captured.size(), 1)
	assert_eq(conn.captured[0].payload.error.data.sub_code, ErrorCodes.GAME_NOT_READY_SUB_BREAK)
	assert_false(McpDebuggerPlugin._sequence_spans_frames({"steps": [{"action": "ui_accept"}]}))
	assert_true(McpDebuggerPlugin._sequence_spans_frames({"steps": [{"action": "ui_accept"}], "settle_frames": 2}))
	## The refused sequence's own reply is still queued.
	conn.free.call_deferred()


func test_control_failures_report_their_own_causes() -> void:
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	_mark_game_live(plugin)
	plugin._game_session_id = -1
	plugin._begin_game_debug_control("suspend", "gone", conn, 1.0)
	plugin._handle_game_debug_before(
		"unavailable", {"action": "suspend", "connection": conn}, {"suspended": false})
	plugin._handle_game_debug_verify("verify", {
		"action": "next_frame", "connection": conn, "state_before": {"process_ticks": 1},
	}, {"process_ticks": 3, "suspended": true})
	assert_eq(conn.captured.size(), 3)
	var expected := [
		["GAME_NOT_READY_SESSION_GONE", null],
		["GAME_CONTROL_UNAVAILABLE", "no_active_debugger_session"],
		["GAME_CONTROL_VERIFICATION_FAILED", "multiple_process_ticks"],
	]
	for i in mini(conn.captured.size(), expected.size()):
		var err: Dictionary = conn.captured[i].payload.error
		assert_eq(err.code, ErrorCodes.INTERNAL_ERROR)
		assert_eq(err.data.sub_code, expected[i][0])
		assert_eq(err.data.get("reason"), expected[i][1])
	conn.free()


func test_explain_not_live_names_each_state_for_eval_and_game_tools() -> void:
	var plugin := McpDebuggerPlugin.new()
	var expected := {
		"not_live": ErrorCodes.GAME_NOT_READY_SUB_NOT_LIVE,
		"break": ErrorCodes.GAME_NOT_READY_SUB_BREAK,
		"no_helper": ErrorCodes.GAME_NOT_READY_SUB_NO_HELPER,
		"launching": ErrorCodes.GAME_NOT_READY_SUB_LAUNCHING,
		"stopped": ErrorCodes.GAME_NOT_READY_SUB_RUN_ENDED,
	}
	for state in expected:
		var err := plugin._explain_not_live({"status": state}, ErrorCodes.EVAL_GAME_NOT_READY)
		assert_eq(err.error.data.sub_code, expected[state], state)
		var other := plugin._explain_not_live({"status": state}, ErrorCodes.INTERNAL_ERROR)
		assert_eq(other.error.code, ErrorCodes.INTERNAL_ERROR)
		assert_eq(other.error.data.sub_code, expected[state], state)
	var unknown := plugin._explain_not_live({"status": "live"}, ErrorCodes.EVAL_GAME_NOT_READY)
	assert_false(unknown.error.data.has("sub_code"), "an unmapped state stays a bare code")


func test_eval_readiness_wait_stop_then_restart_does_not_cross_runs() -> void:
	## The test runner does not pump process_frame while a test is active, so a
	## synchronous waiter drives the exact coroutine path without suspending it.
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null:
		skip("No SceneTree available")
		return
	var plugin := _RecordingEvalPlugin.new()
	var conn := _StubConnection.new()
	plugin.begin_game_run()
	var original_run_token := plugin._game_run_token
	plugin._eval_ready_frame_waiter = func() -> void:
		plugin.end_game_run()
		plugin.begin_game_run()
		plugin._game_ready = true
		plugin._ready_run_token = plugin._game_run_token

	await plugin._wait_then_eval(
		tree, "return 42", "rid-ready-restart", conn, 10.0, original_run_token
	)
	plugin._eval_ready_frame_waiter = Callable()

	assert_ne(plugin._game_run_token, original_run_token,
		"the replacement game must have a distinct run token")
	assert_true(plugin.is_game_capture_ready(),
		"the replacement run is ready, so the old implementation would dispatch")
	assert_true(plugin.dispatched.is_empty(),
		"an eval created for the stopped run must never reach the replacement run")
	assert_false(plugin._pending.has("rid-ready-restart"),
		"ending the original run clears the tracked readiness wait")
	assert_eq(conn.captured.size(), 1, "the stopped request receives one failure")
	assert_eq(conn.captured[0].payload.error.code, ErrorCodes.EVAL_GAME_NOT_READY)
	assert_eq(conn.captured[0].payload.error.data.sub_code,
		ErrorCodes.GAME_NOT_READY_SUB_RUN_ENDED)
	conn.free()


func test_eval_liveness_response_from_prior_run_is_not_dispatched() -> void:
	var plugin := _RecordingEvalPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-liveness-prior-run"
	_mark_game_live(plugin)
	var original_run_token := plugin._game_run_token
	plugin._pending[rid] = {
		"kind": "eval_liveness",
		"connection": conn,
		"code": "return 42",
		"eval_timeout_sec": 10.0,
		"run_token": original_run_token,
	}
	## Model a replacement run being tracked before the old session's late
	## response arrives; the token check is the fallback if stop cleanup missed.
	plugin.begin_game_run()
	plugin._game_ready = true
	plugin._ready_run_token = plugin._game_run_token

	plugin._on_eval_liveness_response([rid, true])

	assert_true(plugin.dispatched.is_empty(),
		"a liveness response from the prior run must not dispatch into the new run")
	assert_false(plugin._pending.has(rid), "the stale liveness response is consumed")
	assert_eq(conn.captured.size(), 1, "the stale request receives one failure")
	assert_eq(conn.captured[0].payload.error.code, ErrorCodes.EVAL_GAME_NOT_READY)
	assert_eq(conn.captured[0].payload.error.data.sub_code,
		ErrorCodes.GAME_NOT_READY_SUB_RUN_CHANGED)
	conn.free()


func test_debugger_session_stop_fails_only_pending_evals() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin._game_run_active = true
	plugin._game_session_id = 31
	var eval_conn := _StubConnection.new()
	var liveness_conn := _StubConnection.new()
	var readiness_conn := _StubConnection.new()
	var shot_conn := _StubConnection.new()
	plugin._pending["rid-eval"] = {"kind": "eval", "connection": eval_conn}
	plugin._pending["rid-eval-liveness"] = {
		"kind": "eval_liveness", "connection": liveness_conn
	}
	plugin._pending["rid-eval-readiness"] = {
		"kind": "eval_ready_wait", "connection": readiness_conn
	}
	plugin._pending["rid-shot"] = {"connection": shot_conn}

	plugin._on_debugger_session_stopped(31)

	assert_false(plugin._pending.has("rid-eval"),
		"session close should immediately clear pending evals")
	assert_false(plugin._pending.has("rid-eval-liveness"),
		"session close should immediately clear pending liveness probes")
	assert_false(plugin._pending.has("rid-eval-readiness"),
		"session close should immediately clear pending readiness waits")
	assert_true(plugin._pending.has("rid-shot"),
		"session close should not steal another request kind's timeout ownership")
	assert_eq(eval_conn.captured.size(), 1, "the eval receives one immediate failure")
	assert_eq(eval_conn.captured[0].payload.error.code, ErrorCodes.EVAL_GAME_NOT_READY)
	assert_eq(liveness_conn.captured.size(), 1,
		"the liveness probe receives one immediate failure")
	assert_eq(liveness_conn.captured[0].payload.error.code,
		ErrorCodes.EVAL_GAME_NOT_READY)
	assert_eq(readiness_conn.captured.size(), 1,
		"the readiness wait receives one immediate failure")
	assert_eq(readiness_conn.captured[0].payload.error.code,
		ErrorCodes.EVAL_GAME_NOT_READY)
	assert_eq(plugin.get_game_status().status, "stopped")

	plugin._clear_pending("rid-shot")
	eval_conn.free()
	liveness_conn.free()
	readiness_conn.free()
	shot_conn.free()


func test_screenshot_response_plumbs_stale_metadata() -> void:
	## #777: a frozen-main-loop capture arrives with frames_drawn + stale
	## appended; the tool response must surface stale_frame, frames_drawn,
	## and an explanatory note alongside the image.
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-stale-meta"
	plugin._pending[rid] = {"connection": conn}
	plugin._on_screenshot_response([rid, "aGk=", 320, 180, 640, 360, 42, true])
	assert_false(plugin._pending.has(rid), "the response clears the pending entry")
	assert_eq(conn.captured.size(), 1, "one deferred reply")
	var data: Dictionary = conn.captured[0]["payload"]["data"]
	assert_eq(data.get("stale_frame"), true, "the game's stale flag rides into the tool response")
	assert_eq(int(data.get("frames_drawn", 0)), 42, "frames_drawn rides into the tool response")
	assert_contains(str(data.get("note")), "backgrounded", "the note explains the stale frame")
	assert_eq(data.get("image_base64"), "aGk=", "image payload is unchanged")
	conn.free()


func test_screenshot_response_fresh_frame_not_flagged() -> void:
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-fresh-meta"
	plugin._pending[rid] = {"connection": conn}
	plugin._on_screenshot_response([rid, "aGk=", 320, 180, 640, 360, 42, false])
	var data: Dictionary = conn.captured[0]["payload"]["data"]
	assert_eq(data.get("stale_frame"), false, "fresh captures carry an explicit false")
	assert_false(data.has("note"), "no explanatory note on a fresh capture")
	conn.free()


func test_screenshot_response_legacy_payload_has_no_stale_keys() -> void:
	## An older game helper (self-update window) sends six fields; the editor
	## must not fabricate staleness metadata it wasn't given.
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-legacy-meta"
	plugin._pending[rid] = {"connection": conn}
	plugin._on_screenshot_response([rid, "aGk=", 320, 180, 640, 360])
	var data: Dictionary = conn.captured[0]["payload"]["data"]
	assert_false(data.has("stale_frame"), "six-field legacy payload carries no stale_frame")
	assert_false(data.has("frames_drawn"), "six-field legacy payload carries no frames_drawn")
	assert_eq(data.get("image_base64"), "aGk=", "legacy image payload still flows through")
	conn.free()


func test_screenshot_timeout_live_game_replies_game_helper_timeout() -> void:
	## #777: the 8s reply timer on a live game replies GAME_HELPER_TIMEOUT
	## with an actionable hint — never the opaque INTERNAL_ERROR that was
	## the largest opaque failure bucket fleet-wide.
	var plugin := McpDebuggerPlugin.new()
	_mark_game_live(plugin)
	var conn := _StubConnection.new()
	var rid := "rid-shot-timeout-live"
	plugin._pending[rid] = {"connection": conn}
	plugin._on_timeout(rid)
	assert_false(plugin._pending.has(rid), "the timeout clears the pending entry")
	assert_eq(conn.captured.size(), 1, "one deferred reply")
	var payload: Dictionary = conn.captured[0]["payload"]
	assert_has_key(payload, "error")
	assert_eq(payload["error"]["code"], ErrorCodes.GAME_HELPER_TIMEOUT,
		"a live-game screenshot timeout replies GAME_HELPER_TIMEOUT")
	assert_contains(payload["error"]["message"], "focus the game window",
		"the message names the recovery action")
	assert_contains(payload["error"]["message"], "game_command",
		"the message names the liveness-check tool")
	conn.free()


func test_screenshot_timeout_not_live_keeps_attributed_shape() -> void:
	## A game that is no longer live rides the existing _explain_not_live
	## path (INTERNAL_ERROR top-level with the attributed game_status data),
	## not the new GAME_HELPER_TIMEOUT.
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-shot-timeout-dead"
	plugin._pending[rid] = {"connection": conn}
	plugin._on_timeout(rid)
	assert_eq(conn.captured.size(), 1, "one deferred reply")
	var payload: Dictionary = conn.captured[0]["payload"]
	assert_eq(payload["error"]["code"], ErrorCodes.INTERNAL_ERROR,
		"the not-live path keeps the existing attributed shape")
	assert_has_key(payload["error"], "data")
	assert_has_key(payload["error"]["data"], "game_status",
		"the not-live payload attributes the game state")
	conn.free()


func test_screenshot_timeout_unknown_request_no_crash() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin._on_timeout("unknown-id")
	assert_true(true, "a timeout for an already-resolved request is a no-op")


func test_screenshot_view_target_not_found() -> void:
	var result := _handler.take_screenshot({"source": "viewport", "view_target": "/Main/NonExistent"})
	assert_is_error(result, ErrorCodes.NODE_NOT_FOUND)


func test_screenshot_view_target_all_invalid_comma() -> void:
	var result := _handler.take_screenshot({"source": "viewport", "view_target": "/Main/X,/Main/Y"})
	assert_is_error(result)


func _assert_headless_capture_error(result: Dictionary, source: String) -> void:
	assert_eq(DisplayServer.get_name(), "headless", "Expected a rendered %s image: %s" % [source, result])
	assert_is_error(result, ErrorCodes.EDITOR_NOT_READY)
	var data: Dictionary = result.get("error", {}).get("data", {})
	assert_eq(data.get("sub_code"), ErrorCodes.SUB_EDITOR_VIEWPORT_EMPTY)
	assert_eq(data.get("source"), source)
	assert_eq(data.get("retryable"), false)


class _ReadbackErrors extends Logger:
	var errors: Array[String] = []

	func _log_error(
		function: String, _file: String, _line: int, code: String, rationale: String,
		_editor_notify: bool, error_type: int, _script_backtraces: Array,
	) -> void:
		if error_type == Logger.ERROR_TYPE_ERROR:
			errors.append("%s: %s %s" % [function, code, rationale])


func test_screenshot_headless_readback_returns_an_error_without_engine_errors() -> void:
	if DisplayServer.get_name() != "headless":
		skip("Requires the headless renderer")
		return
	var logger := _ReadbackErrors.new()
	OS.add_logger(logger)
	var result := _handler.take_screenshot({"source": "viewport_2d"})
	OS.remove_logger(logger)
	_assert_headless_capture_error(result, "viewport_2d")
	assert_eq(logger.errors, [], "Headless readback logged engine errors: %s" % [logger.errors])


func test_screenshot_view_target_duplicates() -> void:
	## Duplicate paths should be deduplicated — only one target resolved.
	## We can't easily assert view_target_count without a real Node3D in the
	## scene, so verify the dedup path doesn't error on a valid single node.
	## Use a known node from main.tscn.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	## Find the first Node3D child to use as a test target
	var target_path := ""
	for child in scene_root.get_children():
		if child is Node3D:
			target_path = McpScenePath.from_node(child, scene_root)
			break
	if target_path.is_empty():
		skip("No Node3D target found in scene")
		return
	var dupe_target := target_path + "," + target_path
	var result := _handler.take_screenshot({"source": "viewport", "view_target": dupe_target})
	if result.has("data"):
		assert_eq(result.data.view_target_count, 1, "Duplicate paths should resolve to 1 target")
	else:
		_assert_headless_capture_error(result, "viewport")


func test_screenshot_view_target_single_path_unchanged() -> void:
	## Single-path input should still work as before.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var target_path := ""
	for child in scene_root.get_children():
		if child is Node3D:
			target_path = McpScenePath.from_node(child, scene_root)
			break
	if target_path.is_empty():
		skip("No Node3D target found in scene")
		return
	var result := _handler.take_screenshot({"source": "viewport", "view_target": target_path})
	if result.has("data"):
		assert_has_key(result.data, "view_target")
		assert_has_key(result.data, "view_target_count")
		assert_eq(result.data.view_target_count, 1)
	else:
		_assert_headless_capture_error(result, "viewport")


func test_screenshot_viewport_returns_image() -> void:
	var result := _handler.take_screenshot({"source": "viewport"})
	## This should succeed if a 3D viewport is available in the editor
	if result.has("data"):
		assert_has_key(result.data, "image_base64")
		assert_has_key(result.data, "width")
		assert_has_key(result.data, "height")
		assert_has_key(result.data, "source")
		assert_eq(result.data.source, "viewport")
		assert_eq(result.data.format, "png")
		assert_gt(result.data.width, 0, "Width should be positive")
		assert_gt(result.data.height, 0, "Height should be positive")
	else:
		_assert_headless_capture_error(result, "viewport")


func test_screenshot_with_max_resolution() -> void:
	var result := _handler.take_screenshot({"source": "viewport", "max_resolution": 64})
	if result.has("data"):
		assert_true(result.data.width <= 64, "Width should be <= max_resolution")
		assert_true(result.data.height <= 64, "Height should be <= max_resolution")
	else:
		_assert_headless_capture_error(result, "viewport")


func test_screenshot_coverage_without_view_target() -> void:
	## coverage=true but no view_target → normal single-shot, no 'images' key
	var result := _handler.take_screenshot({"source": "viewport", "coverage": true})
	if result.has("data"):
		assert_true(not result.data.has("images"), "Should not have images array without view_target")
		assert_has_key(result.data, "image_base64")
	else:
		_assert_headless_capture_error(result, "viewport")


func test_screenshot_coverage_with_view_target() -> void:
	## coverage=true with a valid target → images array + AABB metadata.
	## Prefer a Node3D with visible geometry so the ortho shot has content;
	## fall back to any Node3D if no preferred target is present.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var target_path := ""
	var preferred := scene_root.get_node_or_null("SnowGroup")
	if preferred != null and preferred is Node3D:
		target_path = McpScenePath.from_node(preferred, scene_root)
	else:
		for child in scene_root.get_children():
			if child is Node3D:
				target_path = McpScenePath.from_node(child, scene_root)
				break
	if target_path.is_empty():
		skip("No Node3D target found in scene")
		return
	var result := _handler.take_screenshot({"source": "viewport", "view_target": target_path, "coverage": true})
	if result.has("data"):
		assert_eq(result.data.coverage, true, "Should have coverage=true")
		assert_has_key(result.data, "images")
		assert_eq(result.data.images.size(), 2, "Should have 2 coverage images")
		## Verify geometry-informed labels
		assert_eq(result.data.images[0].label, "establishing")
		assert_eq(result.data.images[1].label, "top")
		for img in result.data.images:
			assert_has_key(img, "elevation")
			assert_has_key(img, "azimuth")
			assert_has_key(img, "fov")
			assert_has_key(img, "image_base64")
		## Verify AABB metadata
		assert_has_key(result.data, "aabb_center")
		assert_has_key(result.data, "aabb_size")
		assert_has_key(result.data, "aabb_longest_ground_axis")
	else:
		_assert_headless_capture_error(result, "viewport")


class CoverageRestoreStub extends EditorHandler:
	var restored_projections: Array = []

	func _restore_coverage_camera(cam: Camera3D, xform: Transform3D) -> void:
		restored_projections.append(cam.projection)
		super(cam, xform)


func test_screenshot_coverage_restores_the_viewport_projection() -> void:
	## #1319: the sweep always restored the camera RID to perspective, so an
	## orthographic viewport rendered in perspective until the editor next
	## pushed its camera. The restore now goes through the projection-aware
	## helper, once, while the camera is still orthographic.
	var viewport := EditorInterface.get_editor_viewport_3d()
	var root := EditorInterface.get_edited_scene_root()
	if viewport == null or viewport.get_camera_3d() == null or root == null:
		skip("No edited scene or 3D viewport camera")
		return
	var target := Node3D.new()
	track(target)
	root.add_child(target, true)
	var cam := viewport.get_camera_3d()
	var original_projection := cam.projection
	cam.projection = Camera3D.PROJECTION_ORTHOGONAL
	var handler := CoverageRestoreStub.new(McpLogBuffer.new())
	handler.take_screenshot({"source": "viewport", "view_target": McpScenePath.from_node(target, root), "coverage": true})
	var restored: Array = handler.restored_projections.duplicate()
	cam.projection = original_projection
	RenderingServer.force_draw(false)
	assert_eq(restored, [Camera3D.PROJECTION_ORTHOGONAL],
		"the coverage sweep must restore the orthographic camera through _restore_viewport_projection")


func test_screenshot_view_target_has_aabb_metadata() -> void:
	## Any view_target screenshot should include AABB geometry metadata
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var target_path := ""
	for child in scene_root.get_children():
		if child is Node3D:
			target_path = McpScenePath.from_node(child, scene_root)
			break
	if target_path.is_empty():
		skip("No Node3D target found in scene")
		return
	var result := _handler.take_screenshot({"source": "viewport", "view_target": target_path})
	if result.has("data"):
		assert_has_key(result.data, "aabb_center")
		assert_has_key(result.data, "aabb_size")
		assert_has_key(result.data, "aabb_longest_ground_axis")
	else:
		_assert_headless_capture_error(result, "viewport")


func test_screenshot_custom_angles() -> void:
	## Explicit elevation/azimuth with valid target → single image with those angles
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var target_path := ""
	for child in scene_root.get_children():
		if child is Node3D:
			target_path = McpScenePath.from_node(child, scene_root)
			break
	if target_path.is_empty():
		skip("No Node3D target found in scene")
		return
	var result := _handler.take_screenshot({"source": "viewport", "view_target": target_path, "elevation": 45.0, "azimuth": 90.0})
	if result.has("data"):
		assert_has_key(result.data, "elevation")
		assert_has_key(result.data, "azimuth")
		assert_eq(result.data.elevation, 45.0, "Elevation should match requested")
		assert_eq(result.data.azimuth, 90.0, "Azimuth should match requested")
		assert_has_key(result.data, "image_base64")
	else:
		_assert_headless_capture_error(result, "viewport")


func test_screenshot_custom_fov() -> void:
	## Explicit fov with valid target → single image with fov in response
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var target_path := ""
	for child in scene_root.get_children():
		if child is Node3D:
			target_path = McpScenePath.from_node(child, scene_root)
			break
	if target_path.is_empty():
		skip("No Node3D target found in scene")
		return
	var result := _handler.take_screenshot({"source": "viewport", "view_target": target_path, "fov": 30.0})
	if result.has("data"):
		assert_has_key(result.data, "fov")
		assert_eq(result.data.fov, 30.0, "FOV should match requested")
		assert_has_key(result.data, "image_base64")
	else:
		_assert_headless_capture_error(result, "viewport")


# ----- get_performance_monitors -----

func test_performance_monitors_returns_all() -> void:
	var result := _handler.get_performance_monitors({})
	assert_has_key(result, "data")
	assert_has_key(result.data, "monitors")
	assert_has_key(result.data, "monitor_count")
	assert_gt(result.data.monitor_count, 0, "Should return at least one monitor")
	assert_has_key(result.data.monitors, "time/fps")


func test_performance_monitors_filtered() -> void:
	var result := _handler.get_performance_monitors({"monitors": ["time/fps", "object/count"]})
	assert_has_key(result, "data")
	assert_eq(result.data.monitor_count, 2)
	assert_has_key(result.data.monitors, "time/fps")
	assert_has_key(result.data.monitors, "object/count")


func test_performance_monitors_unknown_filtered_out() -> void:
	var result := _handler.get_performance_monitors({"monitors": ["time/fps", "fake/monitor"]})
	assert_eq(result.data.monitor_count, 1)
	assert_has_key(result.data.monitors, "time/fps")


# ----- Friction fix: screenshot source="game" -----

func test_screenshot_game_not_running_returns_error() -> void:
	# When the game is not running, source="game" should return an error.
	if EditorInterface.is_playing_scene():
		return  # Can't test this path while game is running.
	var result := _handler.take_screenshot({"source": "game"})
	assert_is_error(result)
	assert_contains(result.error.message, "not running")


func test_screenshot_bogus_source() -> void:
	var result := _handler.take_screenshot({"source": "bogus"})
	assert_is_error(result)
	assert_contains(result.error.message, "Invalid source")


# ----- source="cinematic" (issue #143) -----

func test_issue1170_geometry_bounds_exclude_helper_volumes_and_empty_children() -> void:
	var root := Node3D.new()
	EditorInterface.get_base_control().get_tree().root.add_child(root)
	root.position = Vector3(10, 0, 0)
	var group := Node3D.new()
	root.add_child(group)
	group.position = Vector3(3, 0, 0)
	var mesh := MeshInstance3D.new()
	mesh.mesh = BoxMesh.new()
	mesh.mesh.size = Vector3(2, 2, 2)
	group.add_child(mesh)
	var light := OmniLight3D.new()
	light.omni_range = 50
	root.add_child(light)
	var marker := Marker3D.new()
	marker.position = Vector3(1000, 0, 0)
	group.add_child(marker)
	var particles := GPUParticles3D.new()
	particles.emitting = false
	particles.visibility_aabb = AABB(Vector3(-100, -100, -100), Vector3(200, 200, 200))
	root.add_child(particles)
	var bounds := _handler._get_visual_aabb(root)
	root.free()
	assert_eq(bounds.position, Vector3(12, -1, -1))
	assert_eq(bounds.size, Vector3(2, 2, 2))


func test_geometry_bounds_follow_mixed_node_descendants() -> void:
	var root := Node3D.new()
	EditorInterface.get_base_control().get_tree().root.add_child(root)
	root.position = Vector3(10, 0, 0)
	var direct_mesh := MeshInstance3D.new()
	direct_mesh.mesh = BoxMesh.new()
	direct_mesh.mesh.size = Vector3(2, 2, 2)
	root.add_child(direct_mesh)
	var group := Node.new()
	root.add_child(group)
	var group_2d := Node2D.new()
	group.add_child(group_2d)
	var group_3d := Node3D.new()
	group_3d.position = Vector3(3, 4, 5)
	group_2d.add_child(group_3d)
	var nested_mesh := MeshInstance3D.new()
	nested_mesh.mesh = BoxMesh.new()
	nested_mesh.mesh.size = Vector3(2, 4, 6)
	nested_mesh.position = Vector3(1, 2, 3)
	group_3d.add_child(nested_mesh)
	var bounds := _handler._get_visual_aabb(root)
	root.free()
	assert_eq(bounds.position, Vector3(3, -1, -1))
	assert_eq(bounds.size, Vector3(8, 9, 12))


func test_geometry_bounds_follow_effective_viewport_world() -> void:
	var root := Node3D.new()
	EditorInterface.get_base_control().get_tree().root.add_child(root)
	var world := root.get_world_3d()
	var shared_viewport := SubViewport.new()
	root.add_child(shared_viewport)
	var shared_mesh := MeshInstance3D.new()
	shared_mesh.mesh = BoxMesh.new()
	shared_mesh.mesh.size = Vector3(2, 2, 2)
	shared_mesh.position = Vector3(4, 2, 6)
	shared_viewport.add_child(shared_mesh)
	var isolated_viewport := SubViewport.new()
	isolated_viewport.own_world_3d = true
	root.add_child(isolated_viewport)
	var isolated_mesh := MeshInstance3D.new()
	isolated_mesh.mesh = BoxMesh.new()
	isolated_mesh.position = Vector3(1000, 0, 0)
	isolated_viewport.add_child(isolated_mesh)
	var rejoined_viewport := SubViewport.new()
	rejoined_viewport.world_3d = world
	isolated_viewport.add_child(rejoined_viewport)
	var rejoined_mesh := MeshInstance3D.new()
	rejoined_mesh.mesh = shared_mesh.mesh
	rejoined_mesh.position = Vector3(-2, 6, 1)
	rejoined_viewport.add_child(rejoined_mesh)
	assert_eq(shared_mesh.get_world_3d(), world, "Default SubViewport inherits the target world")
	assert_ne(isolated_mesh.get_world_3d(), world, "Own-world SubViewport isolates its geometry")
	assert_eq(rejoined_mesh.get_world_3d(), world, "Nested viewport can explicitly reuse the target world")
	var bounds := _handler._get_visual_aabb(root)
	root.free()
	assert_eq(bounds.position, Vector3(-3, 1, 0))
	assert_eq(bounds.size, Vector3(8, 6, 7))


func test_issue1170_helper_only_target_keeps_its_visual_bounds() -> void:
	var light := OmniLight3D.new()
	light.omni_range = 10
	EditorInterface.get_base_control().get_tree().root.add_child(light)
	light.position = Vector3(3, 0, 0)
	var bounds := _handler._get_visual_aabb(light)
	light.free()
	assert_eq(bounds.position, Vector3(-7, -10, -10))
	assert_eq(bounds.size, Vector3(20, 20, 20))


func test_hidden_geometry_does_not_override_visible_helper_bounds() -> void:
	var root := Node3D.new()
	EditorInterface.get_base_control().get_tree().root.add_child(root)
	var mesh := MeshInstance3D.new()
	mesh.mesh = BoxMesh.new()
	root.add_child(mesh)
	mesh.position = Vector3(1000, 0, 0)
	mesh.visible = false
	var light := OmniLight3D.new()
	light.omni_range = 3
	root.add_child(light)
	light.position = Vector3(3, 4, 5)
	var bounds := _handler._get_visual_aabb(root)
	root.free()
	assert_eq(bounds.position, Vector3(0, 1, 2))
	assert_eq(bounds.size, Vector3(6, 6, 6))


func test_hidden_mesh_does_not_expand_visible_mesh_bounds() -> void:
	var root := Node3D.new()
	EditorInterface.get_base_control().get_tree().root.add_child(root)
	for visible_mesh in [true, false]:
		var mesh := MeshInstance3D.new()
		mesh.mesh = BoxMesh.new()
		mesh.mesh.size = Vector3(2, 4, 6)
		root.add_child(mesh)
		mesh.position = Vector3(3, 4, 5) if visible_mesh else Vector3(1000, 0, 0)
		mesh.visible = visible_mesh
	var bounds := _handler._get_visual_aabb(root)
	root.free()
	assert_eq(bounds.position, Vector3(2, 2, 2))
	assert_eq(bounds.size, Vector3(2, 4, 6))


func test_hidden_ancestor_excludes_geometry_and_helper_bounds() -> void:
	var root := Node3D.new()
	EditorInterface.get_base_control().get_tree().root.add_child(root)
	root.position = Vector3(10, 0, 0)
	var hidden := Node3D.new()
	root.add_child(hidden)
	hidden.visible = false
	var mesh := MeshInstance3D.new()
	mesh.mesh = BoxMesh.new()
	hidden.add_child(mesh)
	mesh.position = Vector3(1000, 0, 0)
	var light := OmniLight3D.new()
	light.omni_range = 100
	hidden.add_child(light)
	assert_true(mesh.visible)
	assert_false(mesh.is_visible_in_tree())
	var bounds := _handler._get_visual_aabb(root)
	root.free()
	assert_eq(bounds.position, Vector3(9.5, -0.5, -0.5))
	assert_eq(bounds.size, Vector3.ONE)


func test_issue1170_empty_subtree_gets_one_fallback_at_target_root() -> void:
	var root := Node3D.new()
	EditorInterface.get_base_control().get_tree().root.add_child(root)
	root.position = Vector3(10, 0, 0)
	var marker := Marker3D.new()
	marker.position = Vector3(1000, 0, 0)
	root.add_child(marker)
	var bounds := _handler._get_visual_aabb(root)
	root.free()
	assert_eq(bounds.position, Vector3(9.5, -0.5, -0.5))
	assert_eq(bounds.size, Vector3.ONE)


func _issue1170_red_centroid(result: Dictionary) -> Vector2:
	assert_has_key(result, "data", "cinematic fixture capture must succeed: %s" % result)
	if not result.has("data"):
		return Vector2(-1, -1)
	var image := Image.new()
	var err := image.load_png_from_buffer(Marshalls.base64_to_raw(result.data.image_base64))
	assert_eq(err, OK)
	var count := 0
	var total := Vector2.ZERO
	for y in image.get_height():
		for x in image.get_width():
			var pixel := image.get_pixel(x, y)
			if pixel.r > 0.7 and pixel.g < 0.25 and pixel.b < 0.25:
				total += Vector2(x, y)
				count += 1
	assert_gt(count, 20, "capture must contain the red projection fixture")
	return total / count if count > 0 else Vector2(-1, -1)


func test_issue1170_cinematic_projection_offsets_move_rendered_geometry() -> void:
	if DisplayServer.get_name() == "headless":
		skip("Projection pixels require a rendering editor")
		return
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No edited scene")
		return
	var prior_current: Array[Camera3D] = []
	for existing in _collect_cameras(scene_root):
		if existing.current:
			prior_current.append(existing)
			existing.current = false
	var fixture := Node3D.new()
	scene_root.add_child(fixture)
	fixture.global_position = Vector3(10000, 10000, 10000)
	var mesh := MeshInstance3D.new()
	mesh.mesh = BoxMesh.new()
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.albedo_color = Color.RED
	mesh.material_override = material
	fixture.add_child(mesh)
	mesh.force_update_transform()
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_FRUSTUM
	camera.size = 2
	camera.near = 1
	camera.far = 20
	camera.position = Vector3(0, 0, 5)
	camera.environment = Environment.new()
	camera.environment.background_mode = Environment.BG_COLOR
	camera.environment.background_color = Color.BLACK
	fixture.add_child(camera)
	camera.current = true
	camera.force_update_transform()
	_handler.take_screenshot({"source": "cinematic", "max_resolution": 256})
	var baseline := _handler.take_screenshot({"source": "cinematic", "max_resolution": 256})
	camera.frustum_offset = Vector2(0.25, 0.25)
	var frustum := _handler.take_screenshot({"source": "cinematic", "max_resolution": 256})
	camera.frustum_offset = Vector2.ZERO
	camera.h_offset = 1
	var horizontal := _handler.take_screenshot({"source": "cinematic", "max_resolution": 256})
	camera.h_offset = 0
	camera.v_offset = 1
	var vertical := _handler.take_screenshot({"source": "cinematic", "max_resolution": 256})
	fixture.free()
	for existing in prior_current:
		existing.current = true
	var centered := _issue1170_red_centroid(baseline)
	var shifted_frustum := _issue1170_red_centroid(frustum)
	var shifted_horizontal := _issue1170_red_centroid(horizontal)
	var shifted_vertical := _issue1170_red_centroid(vertical)
	assert_gt(absf(shifted_frustum.x - centered.x), 3.0, "frustum offset must shift the rendered object horizontally")
	assert_gt(absf(shifted_frustum.y - centered.y), 3.0, "frustum offset must shift the rendered object vertically")
	assert_gt(absf(shifted_horizontal.x - centered.x), 3.0, "h_offset must shift the rendered object")
	assert_gt(absf(shifted_vertical.y - centered.y), 3.0, "v_offset must shift the rendered object")


func test_screenshot_cinematic_no_camera_returns_error() -> void:
	## Main scene has a camera in most configurations; this path only runs
	## when a cameraless scene happens to be open. Acceptance: INVALID_PARAMS
	## with a descriptive message, not a silent fallback.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene open")
		return
	var cameras := _collect_cameras(scene_root)
	if cameras.is_empty():
		## Scene already has no cameras — exercise directly.
		var result := _handler.take_screenshot({"source": "cinematic"})
		assert_is_error(result)
		assert_contains(result.error.message, "No current Camera3D")
		return
	skip("Scene has cameras — no-camera branch covered only in cameraless scenes")


func test_screenshot_cinematic_returns_image() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene open")
		return
	var cameras := _collect_cameras(scene_root)
	if cameras.is_empty():
		skip("No Camera3D in scene to render from")
		return
	var result := _handler.take_screenshot({"source": "cinematic"})
	if not result.has("data"):
		_assert_headless_capture_error(result, "cinematic")
		return
	assert_eq(result.data.source, "cinematic")
	assert_eq(result.data.format, "png")
	assert_gt(result.data.width, 0, "Width should be positive")
	assert_gt(result.data.height, 0, "Height should be positive")
	assert_has_key(result.data, "image_base64")
	assert_gt(result.data.image_base64.length(), 0, "PNG payload should be non-empty")
	assert_has_key(result.data, "camera_path")
	assert_true(result.data.camera_path.begins_with("/"), "camera_path should be scene-rooted")


func test_screenshot_cinematic_prefers_current_camera() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene open")
		return
	var cameras := _collect_cameras(scene_root)
	if cameras.size() < 2:
		skip("Need ≥2 Camera3Ds to verify `current` preference")
		return
	## Temporarily mark the last camera as current and verify it wins over
	## the first (which would be returned by the fallback order).
	var prior_current: Camera3D = null
	for cam in cameras:
		if cam.current:
			prior_current = cam
			cam.current = false
	var chosen: Camera3D = cameras[cameras.size() - 1]
	chosen.current = true
	var result := _handler.take_screenshot({"source": "cinematic"})
	chosen.current = false
	if prior_current != null:
		prior_current.current = true
	if not result.has("data"):
		_assert_headless_capture_error(result, "cinematic")
		return
	var expected := McpScenePath.from_node(chosen, scene_root)
	assert_eq(result.data.camera_path, expected)


func test_screenshot_cinematic_respects_max_resolution() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene open")
		return
	if _collect_cameras(scene_root).is_empty():
		skip("No Camera3D in scene to render from")
		return
	var result := _handler.take_screenshot({"source": "cinematic", "max_resolution": 64})
	if not result.has("data"):
		_assert_headless_capture_error(result, "cinematic")
		return
	assert_true(result.data.width <= 64, "Width should be <= max_resolution")
	assert_true(result.data.height <= 64, "Height should be <= max_resolution")


func _collect_cameras(root: Node) -> Array[Camera3D]:
	var out: Array[Camera3D] = []
	var stack: Array[Node] = [root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is Camera3D:
			out.append(n)
		for c in n.get_children():
			stack.append(c)
	return out


# ----- McpGameLogBuffer (issue #73) -----

func test_game_log_buffer_append_and_get_range() -> void:
	var buf := McpGameLogBuffer.new()
	buf.append("info", "hello")
	buf.append("warn", "almost out of fuel")
	buf.append("error", "boom")
	var entries := buf.get_range(0, 10)
	assert_eq(entries.size(), 3)
	assert_eq(entries[0].source, "game")
	assert_eq(entries[0].level, "info")
	assert_eq(entries[0].text, "hello")
	assert_eq(entries[1].level, "warn")
	assert_eq(entries[2].level, "error")
	assert_eq(buf.total_count(), 3)


func test_game_log_buffer_get_range_offset_and_count() -> void:
	var buf := McpGameLogBuffer.new()
	for i in range(5):
		buf.append("info", "line %d" % i)
	var page := buf.get_range(2, 2)
	assert_eq(page.size(), 2)
	assert_eq(page[0].text, "line 2")
	assert_eq(page[1].text, "line 3")


func test_game_log_buffer_unknown_level_coerces_to_info() -> void:
	var buf := McpGameLogBuffer.new()
	buf.append("not-a-level", "weird")
	var entries := buf.get_range(0, 10)
	assert_eq(entries[0].level, "info", "Unknown level should coerce to info")


func test_game_log_buffer_error_warn_total_ignores_info_and_resets_per_run() -> void:
	var buf := McpGameLogBuffer.new()
	buf.append("info", "ready")
	buf.append("warn", "careful")
	buf.append("error", "boom")
	assert_eq(buf.error_warn_total(), 2)
	assert_eq(buf.error_total(), 1)
	assert_eq(buf.warn_total(), 1, "warn_total is the warn-only slice of error_warn_total")
	buf.clear_for_new_run()
	assert_eq(buf.error_warn_total(), 0, "new game runs start a fresh error watermark")
	assert_eq(buf.error_total(), 0, "new game runs start a fresh error-only watermark")
	assert_eq(buf.warn_total(), 0, "new game runs start a fresh warn watermark")
	buf.append("info", "chatty print")
	buf.append("warn", "new run warning")
	buf.append("error", "new run boom")
	assert_eq(buf.error_warn_total(), 2)
	assert_eq(buf.error_total(), 1)
	assert_eq(buf.warn_total(), 1)


func test_game_log_buffer_preserves_details() -> void:
	var buf := McpGameLogBuffer.new()
	buf.append("error", "boom", {
		"code": "boom",
		"frames": [{"path": "res://player.gd", "line": 8, "function": "_ready"}],
	})
	var entries := buf.get_range(0, 10)
	assert_has_key(entries[0], "details")
	assert_eq(entries[0].details.code, "boom")
	assert_eq(entries[0].details.frames[0].path, "res://player.gd")


func test_game_log_buffer_ring_evicts_and_tracks_dropped() -> void:
	var buf := McpGameLogBuffer.new()
	var cap := McpGameLogBuffer.MAX_LINES
	for i in range(cap + 5):
		buf.append("info", "n %d" % i)
	assert_eq(buf.total_count(), cap, "Buffer should cap at MAX_LINES")
	assert_eq(buf.dropped_count(), 5, "Should record 5 evictions")
	## Oldest 5 dropped: first remaining entry should be index 5.
	var first := buf.get_range(0, 1)
	assert_eq(first[0].text, "n 5")


func test_game_log_buffer_clear_for_new_run_rotates_run_id_without_dropping_lines() -> void:
	var buf := McpGameLogBuffer.new()
	buf.append("info", "before")
	## Run ids include a sequence so fast back-to-back rotations differ.
	var first_id := buf.clear_for_new_run()
	assert_ne(first_id, "", "Initial clear should return a non-empty run id")
	assert_eq(buf.total_count(), 1, "Rotating should preserve prior lines")
	assert_eq(buf.get_range(0, 1)[0].run_id, "", "Pre-run lines keep their original empty run id")
	buf.append("info", "after")
	var second_id := buf.clear_for_new_run()
	assert_ne(first_id, second_id, "Each clear should rotate the run id")
	assert_eq(buf.total_count(), 2, "Second rotation should still preserve history")
	assert_eq(buf.get_run_range(first_id, 0, 10).size(), 1)
	assert_eq(buf.get_run_range(first_id, 0, 10)[0].text, "after")
	assert_eq(buf.get_run_range(second_id, 0, 10).size(), 0)


func test_game_log_buffer_preserves_order_after_multiple_wraps() -> void:
	## Post O(1)-circular-buffer rewrite: verify that two full wraps still
	## leave entries in correct logical order, and that get_range across the
	## wrap boundary doesn't return the physical-slot order by mistake.
	var buf := McpGameLogBuffer.new()
	var cap := McpGameLogBuffer.MAX_LINES
	## Fill cap, then wrap 1.5 times: total 2.5 * cap writes.
	var total := cap * 5 / 2
	for i in range(total):
		buf.append("info", "n %d" % i)
	assert_eq(buf.total_count(), cap, "Buffer caps at MAX_LINES after many wraps")
	assert_eq(buf.dropped_count(), total - cap, "dropped_count tracks every eviction")
	## Oldest retained entry should be the first one that survived the drop.
	var oldest := buf.get_range(0, 1)
	assert_eq(oldest[0].text, "n %d" % (total - cap), "Oldest is first post-drop entry")
	## Newest retained entry should be the last append.
	var newest := buf.get_range(cap - 1, 1)
	assert_eq(newest[0].text, "n %d" % (total - 1), "Newest is last append")
	## Sanity — logical ordering is contiguous across the physical wrap.
	var page := buf.get_range(0, cap)
	for i in range(cap):
		var expected := total - cap + i
		assert_eq(page[i].text, "n %d" % expected, "Entry %d should be 'n %d'" % [i, expected])


func test_game_log_buffer_get_recent_works_after_wrap() -> void:
	var buf := McpGameLogBuffer.new()
	var cap := McpGameLogBuffer.MAX_LINES
	for i in range(cap + 10):
		buf.append("info", "w %d" % i)
	var tail := buf.get_recent(3)
	assert_eq(tail.size(), 3)
	assert_eq(tail[0].text, "w %d" % (cap + 10 - 3))
	assert_eq(tail[1].text, "w %d" % (cap + 10 - 2))
	assert_eq(tail[2].text, "w %d" % (cap + 10 - 1))


# ----- get_logs source routing -----

func test_get_logs_source_invalid_returns_error() -> void:
	var result := _handler.get_logs({"source": "bogus"})
	assert_is_error(result)
	assert_contains(result.error.message, "Invalid source")


func test_get_logs_coerces_float_count_and_offset() -> void:
	## JSON numbers decode to float in Godot — make sure typed locals
	## don't blow up before the validator can report INVALID_PARAMS.
	var plugin_buf := McpLogBuffer.new()
	plugin_buf.log("a")
	plugin_buf.log("b")
	plugin_buf.log("c")
	var handler := EditorHandler.new(plugin_buf)
	var result := handler.get_logs({"count": 2.0, "offset": 1.0, "source": "plugin"})
	assert_has_key(result, "data")
	assert_eq(result.data.lines.size(), 2)
	assert_contains(result.data.lines[0].text, "b")


func test_get_logs_negative_count_floored_to_zero() -> void:
	## maxi(0, ...) on count means a negative/garbage count returns an
	## empty page instead of crashing or returning negative-index junk.
	var plugin_buf := McpLogBuffer.new()
	plugin_buf.log("only line")
	var handler := EditorHandler.new(plugin_buf)
	var result := handler.get_logs({"count": -5, "source": "plugin"})
	assert_has_key(result, "data")
	assert_eq(result.data.lines.size(), 0, "Negative count yields empty page")


func test_get_logs_null_source_falls_through_to_invalid() -> void:
	## Explicit null source after coercion becomes the string "<null>",
	## which fails the VALID_LOG_SOURCES check — user gets INVALID_PARAMS
	## rather than a GDScript type error.
	var handler := EditorHandler.new(McpLogBuffer.new())
	var result := handler.get_logs({"source": null})
	assert_is_error(result)
	assert_contains(result.error.message, "Invalid source")


func test_get_logs_source_plugin_returns_structured_lines() -> void:
	var plugin_buf := McpLogBuffer.new()
	plugin_buf.log("first")
	plugin_buf.log("second")
	var handler := EditorHandler.new(plugin_buf)
	var result := handler.get_logs({"source": "plugin", "count": 10})
	assert_has_key(result, "data")
	assert_eq(result.data.source, "plugin")
	assert_eq(result.data.lines.size(), 2)
	assert_eq(result.data.lines[0].source, "plugin")
	assert_eq(result.data.lines[0].level, "info")
	assert_contains(result.data.lines[0].text, "first")


func test_get_logs_source_game_empty_when_no_buffer() -> void:
	var handler := EditorHandler.new(McpLogBuffer.new())
	var result := handler.get_logs({"source": "game", "count": 10})
	assert_has_key(result, "data")
	assert_eq(result.data.source, "game")
	assert_eq(result.data.lines.size(), 0)
	assert_eq(result.data.run_id, "")
	assert_has_key(result.data, "is_running")
	assert_has_key(result.data, "dropped_count")


func test_get_logs_source_game_returns_buffered_entries() -> void:
	var game_buf := McpGameLogBuffer.new()
	game_buf.clear_for_new_run()
	game_buf.append("info", "spawned 12 blocks", {"code": "spawned"})
	game_buf.append("error", "null deref")
	var handler := EditorHandler.new(McpLogBuffer.new(), null, null, game_buf)
	var result := handler.get_logs({"source": "game", "count": 10})
	assert_eq(result.data.source, "game")
	assert_eq(result.data.lines.size(), 2)
	assert_eq(result.data.lines[0].text, "spawned 12 blocks")
	assert_false(result.data.lines[0].has("details"), "Details are opt-in")
	assert_eq(result.data.lines[1].level, "error")
	assert_ne(result.data.run_id, "", "run_id should be set after clear_for_new_run")


func test_get_logs_source_game_defaults_to_current_run_only() -> void:
	var game_buf := McpGameLogBuffer.new()
	var first_id := game_buf.clear_for_new_run()
	game_buf.append("info", "first run")
	var second_id := game_buf.clear_for_new_run()
	game_buf.append("info", "second run")
	var handler := EditorHandler.new(McpLogBuffer.new(), null, null, game_buf)

	var result := handler.get_logs({"source": "game", "count": 10})

	assert_eq(result.data.run_id, second_id)
	assert_eq(result.data.current_run_id, second_id)
	assert_eq(result.data.total_count, 1)
	assert_eq(result.data.lines.size(), 1)
	assert_eq(result.data.lines[0].text, "second run")
	assert_eq(result.data.lines[0].run_id, second_id)
	assert_false(result.data.stale_run_id)
	assert_eq(game_buf.get_run_range(first_id, 0, 10).size(), 1, "prior run remains retrievable")


func test_get_logs_source_game_since_run_id_reads_prior_run() -> void:
	var game_buf := McpGameLogBuffer.new()
	var first_id := game_buf.clear_for_new_run()
	game_buf.append("info", "first run")
	var second_id := game_buf.clear_for_new_run()
	game_buf.append("info", "second run")
	var handler := EditorHandler.new(McpLogBuffer.new(), null, null, game_buf)

	var result := handler.get_logs({"source": "game", "since_run_id": first_id, "count": 10})

	assert_eq(result.data.run_id, first_id)
	assert_eq(result.data.current_run_id, second_id)
	assert_eq(result.data.lines.size(), 1)
	assert_eq(result.data.lines[0].text, "first run")
	assert_true(result.data.stale_run_id)


func test_get_logs_source_game_no_hello_run_reports_not_live_without_stale_lines() -> void:
	var game_buf := McpGameLogBuffer.new()
	var previous_id := game_buf.clear_for_new_run()
	game_buf.append("info", "previous run")
	var plugin := McpDebuggerPlugin.new(null, game_buf)
	plugin.begin_game_run(0, true)
	var current_id := game_buf.run_id()
	plugin._game_run_started_msec -= int(McpDebuggerPlugin.GAME_READY_WAIT_SEC * 1000.0) + 1
	var handler := EditorHandler.new(McpLogBuffer.new(), null, plugin, game_buf)

	var current := handler.get_logs({"source": "game", "count": 10})
	var previous := handler.get_logs({"source": "game", "since_run_id": previous_id, "count": 10})

	assert_eq(current.data.run_id, current_id)
	assert_eq(current.data.lines.size(), 0, "current no-hello run must not inherit prior lines")
	assert_eq(current.data.total_count, 0)
	assert_eq(current.data.game_status.status, "not_live")
	assert_eq(current.data.game_status.helper_live, false)
	assert_eq(current.data.game_status.session_active, false)
	assert_eq(current.data.is_running, false)
	assert_eq(current.data.helper_live, false)
	assert_eq(current.data.session_active, false)
	assert_eq(previous.data.lines.size(), 1, "previous run is still retrievable explicitly")
	assert_eq(previous.data.lines[0].text, "previous run")
	assert_true(previous.data.stale_run_id)


func test_get_logs_source_game_no_helper_counts_as_running() -> void:
	var game_buf := McpGameLogBuffer.new()
	var plugin := McpDebuggerPlugin.new(null, game_buf)
	plugin.begin_game_run(0, false)
	plugin._game_run_started_msec -= int(McpDebuggerPlugin.GAME_READY_WAIT_SEC * 1000.0) + 1
	var handler := EditorHandler.new(McpLogBuffer.new(), null, plugin, game_buf)

	var result := handler.get_logs({"source": "game", "count": 10})

	assert_eq(result.data.game_status.status, "no_helper")
	assert_eq(result.data.game_status.helper_live, false)
	assert_eq(result.data.game_status.session_active, true)
	assert_eq(result.data.is_running, true)
	assert_eq(result.data.helper_live, false)
	assert_eq(result.data.session_active, true)


func test_get_logs_source_game_live_run_counts_as_running() -> void:
	var game_buf := McpGameLogBuffer.new()
	var plugin := McpDebuggerPlugin.new(null, game_buf)
	plugin.begin_game_run(0, true)
	var current_id := game_buf.run_id()
	plugin._capture("mcp:hello", [], -1)
	game_buf.append("info", "ready")
	var handler := EditorHandler.new(McpLogBuffer.new(), null, plugin, game_buf)

	var result := handler.get_logs({"source": "game", "count": 10})

	assert_eq(result.data.game_status.status, "live")
	assert_eq(result.data.game_status.helper_live, true)
	assert_eq(result.data.game_status.session_active, true)
	assert_eq(result.data.is_running, true)
	assert_eq(result.data.helper_live, true)
	assert_eq(result.data.session_active, true)
	assert_eq(result.data.lines.size(), 1)
	assert_eq(result.data.lines[0].run_id, current_id)


func test_get_logs_source_game_cross_references_run_scoped_editor_errors() -> void:
	## #641: boot parse errors fire before the game helper's logger attaches,
	## so they can never be in the game buffer. A game-scope read must point
	## at the editor scope instead of presenting a clean-looking log.
	var game_buf := McpGameLogBuffer.new()
	var editor_buf := McpEditorLogBuffer.new()
	var empty_tree := Tree.new()
	empty_tree.create_item()
	var tracker := McpSurfacedErrorTracker.new(editor_buf, game_buf, empty_tree)
	var plugin := McpDebuggerPlugin.new(null, game_buf, editor_buf, tracker)
	plugin.begin_game_run(editor_buf.appended_total(), true)
	editor_buf.append("error", "Parse Error: Expected expression", "res://broken.gd", 4, "GDScript::reload")
	plugin._capture("mcp:hello", [], -1)
	var handler := EditorHandler.new(McpLogBuffer.new(), null, plugin, game_buf, editor_buf, null, tracker)

	var result := handler.get_logs({"source": "game", "count": 10})

	assert_eq(result.data.lines.size(), 0, "the boot error must NOT be in the game buffer")
	assert_eq(result.data.editor_errors_count, 1)
	assert_contains(result.data.editor_errors_hint, "res://broken.gd:4")
	assert_contains(result.data.editor_errors_hint, "logs_read(source='editor'")
	empty_tree.free()


func test_get_logs_source_game_no_editor_errors_hint_without_tracked_run() -> void:
	var game_buf := McpGameLogBuffer.new()
	var editor_buf := McpEditorLogBuffer.new()
	editor_buf.append("error", "Parse Error: Old", "res://old.gd", 2, "")
	var empty_tree := Tree.new()
	empty_tree.create_item()
	var tracker := McpSurfacedErrorTracker.new(editor_buf, game_buf, empty_tree)
	var plugin := McpDebuggerPlugin.new(null, game_buf, editor_buf, tracker)
	var handler := EditorHandler.new(McpLogBuffer.new(), null, plugin, game_buf, editor_buf, null, tracker)

	var result := handler.get_logs({"source": "game", "count": 10})

	assert_false(result.data.has("editor_errors_hint"), "no run ever started — retained errors must not be attributed to a run")
	assert_false(result.data.has("editor_errors_count"))
	empty_tree.free()


func test_get_logs_source_game_no_editor_errors_hint_for_stale_run_reads() -> void:
	## A since_run_id read of a PRIOR run must not carry the current run's
	## editor errors — the hint interprets the run being read.
	var game_buf := McpGameLogBuffer.new()
	var previous_id := game_buf.clear_for_new_run()
	game_buf.append("info", "previous run line")
	var editor_buf := McpEditorLogBuffer.new()
	var empty_tree := Tree.new()
	empty_tree.create_item()
	var tracker := McpSurfacedErrorTracker.new(editor_buf, game_buf, empty_tree)
	var plugin := McpDebuggerPlugin.new(null, game_buf, editor_buf, tracker)
	plugin.begin_game_run(editor_buf.appended_total(), true)
	editor_buf.append("error", "Parse Error: Expected expression", "res://broken.gd", 4, "GDScript::reload")
	plugin._capture("mcp:hello", [], -1)
	var handler := EditorHandler.new(McpLogBuffer.new(), null, plugin, game_buf, editor_buf, null, tracker)

	var current := handler.get_logs({"source": "game", "count": 10})
	var previous := handler.get_logs({"source": "game", "since_run_id": previous_id, "count": 10})

	assert_eq(current.data.editor_errors_count, 1, "current-run read keeps the hint")
	assert_true(previous.data.stale_run_id)
	assert_false(previous.data.has("editor_errors_hint"), "prior-run read must not carry the current run's errors")
	assert_false(previous.data.has("editor_errors_count"))
	empty_tree.free()


func test_get_logs_source_game_no_editor_errors_hint_for_pre_run_errors() -> void:
	var game_buf := McpGameLogBuffer.new()
	var editor_buf := McpEditorLogBuffer.new()
	editor_buf.append("error", "Parse Error: Old", "res://old.gd", 2, "")
	var empty_tree := Tree.new()
	empty_tree.create_item()
	var tracker := McpSurfacedErrorTracker.new(editor_buf, game_buf, empty_tree)
	var plugin := McpDebuggerPlugin.new(null, game_buf, editor_buf, tracker)
	plugin.begin_game_run(editor_buf.appended_total(), true)
	plugin._capture("mcp:hello", [], -1)
	var handler := EditorHandler.new(McpLogBuffer.new(), null, plugin, game_buf, editor_buf, null, tracker)

	var result := handler.get_logs({"source": "game", "count": 10})

	assert_false(result.data.has("editor_errors_hint"), "errors from before the run must not be pinned on this run")
	empty_tree.free()


func test_get_logs_include_details_returns_buffered_metadata() -> void:
	var game_buf := McpGameLogBuffer.new()
	game_buf.append("error", "game boom", {
		"code": "ERR_GAME",
		"frames": [{"path": "res://game.gd", "line": 5, "function": "_tick"}],
	})
	var ed_buf := McpEditorLogBuffer.new()
	ed_buf.append("error", "editor boom", "res://tool.gd", 9, "_run", {
		"code": "ERR_EDITOR",
		"frames": [{"path": "res://tool.gd", "line": 9, "function": "_run"}],
	})
	var handler := EditorHandler.new(McpLogBuffer.new(), null, null, game_buf, ed_buf)

	var compact := handler.get_logs({"source": "all", "count": 10})
	assert_false(compact.data.lines[0].has("details"), "Compact all-source logs strip details")
	assert_false(compact.data.lines[1].has("details"), "Compact all-source logs strip details")

	var detailed := handler.get_logs({"source": "all", "count": 10, "include_details": true})
	assert_eq(detailed.data.lines[0].details.code, "ERR_EDITOR")
	assert_eq(detailed.data.lines[0].details.frames[0].path, "res://tool.gd")
	assert_eq(detailed.data.lines[1].details.code, "ERR_GAME")
	assert_eq(detailed.data.lines[1].details.frames[0].function, "_tick")


func test_get_logs_source_game_offset_applies() -> void:
	var game_buf := McpGameLogBuffer.new()
	for i in range(5):
		game_buf.append("info", "g %d" % i)
	var handler := EditorHandler.new(McpLogBuffer.new(), null, null, game_buf)
	var result := handler.get_logs({"source": "game", "count": 2, "offset": 2})
	assert_eq(result.data.returned_count, 2)
	assert_eq(result.data.lines[0].text, "g 2")
	assert_eq(result.data.lines[1].text, "g 3")
	assert_eq(result.data.offset, 2)
	assert_eq(result.data.total_count, 5)


func test_get_logs_source_all_includes_both_streams() -> void:
	var plugin_buf := McpLogBuffer.new()
	plugin_buf.log("plugin-a")
	plugin_buf.log("plugin-b")
	var game_buf := McpGameLogBuffer.new()
	game_buf.append("warn", "game-c")
	var handler := EditorHandler.new(plugin_buf, null, null, game_buf)
	var result := handler.get_logs({"source": "all", "count": 10})
	assert_eq(result.data.source, "all")
	assert_eq(result.data.lines.size(), 3)
	## Plugin lines come first, then game.
	assert_eq(result.data.lines[0].source, "plugin")
	assert_eq(result.data.lines[1].source, "plugin")
	assert_eq(result.data.lines[2].source, "game")
	assert_eq(result.data.lines[2].level, "warn")
	assert_eq(result.data.lines[2].text, "game-c")


func test_get_logs_source_all_scopes_game_entries_to_current_run() -> void:
	var plugin_buf := McpLogBuffer.new()
	plugin_buf.log("plugin")
	var game_buf := McpGameLogBuffer.new()
	game_buf.clear_for_new_run()
	game_buf.append("info", "old game")
	var current_id := game_buf.clear_for_new_run()
	game_buf.append("info", "current game")
	var handler := EditorHandler.new(plugin_buf, null, null, game_buf)

	var result := handler.get_logs({"source": "all", "count": 10})

	assert_eq(result.data.run_id, current_id)
	assert_eq(result.data.lines.size(), 2)
	assert_contains(result.data.lines[0].text, "plugin")
	assert_eq(result.data.lines[1].text, "current game")
	assert_eq(result.data.lines[1].run_id, current_id)


# ----- McpEditorLogBuffer (issue #231) -----

func test_editor_log_buffer_append_and_get_range() -> void:
	var buf := McpEditorLogBuffer.new()
	buf.append("error", "Parse Error", "res://broken.gd", 12, "")
	buf.append("warn", "deprecation", "res://foo.gd", 4, "_ready")
	var entries := buf.get_range(0, 10)
	assert_eq(entries.size(), 2)
	assert_eq(entries[0].source, "editor")
	assert_eq(entries[0].level, "error")
	assert_eq(entries[0].text, "Parse Error")
	assert_eq(entries[0].path, "res://broken.gd")
	assert_eq(entries[0].line, 12)
	assert_eq(entries[1].level, "warn")
	assert_eq(entries[1].function, "_ready")
	assert_eq(buf.total_count(), 2)
	assert_eq(buf.appended_total(), 2)
	assert_eq(buf.error_appended_total(), 1)
	assert_eq(buf.warn_appended_total(), 1)


func test_editor_log_buffer_unknown_level_coerces_to_info() -> void:
	var buf := McpEditorLogBuffer.new()
	buf.append("fatal", "huh")
	assert_eq(buf.get_range(0, 1)[0].level, "info", "Unknown level should coerce to info")


func test_editor_log_buffer_missing_fields_default_to_empty() -> void:
	## A logger that omits structured fields (e.g. printerr without script
	## context) should still produce a well-formed entry — callers iterating
	## response shape never KeyError.
	var buf := McpEditorLogBuffer.new()
	buf.append("error", "bare")
	var e := buf.get_range(0, 1)[0]
	assert_eq(e.path, "")
	assert_eq(e.line, 0)
	assert_eq(e.function, "")


func test_editor_log_buffer_preserves_details() -> void:
	var buf := McpEditorLogBuffer.new()
	buf.append("error", "Parse Error", "res://broken.gd", 12, "", {
		"code": "Parse Error",
		"frames": [{"path": "res://broken.gd", "line": 12, "function": ""}],
	})
	var e := buf.get_range(0, 1)[0]
	assert_has_key(e, "details")
	assert_eq(e.details.code, "Parse Error")
	assert_eq(e.details.frames[0].line, 12)


func test_editor_log_buffer_ring_evicts_and_tracks_dropped() -> void:
	var buf := McpEditorLogBuffer.new()
	var cap := McpEditorLogBuffer.MAX_LINES
	for i in range(cap + 7):
		buf.append("error", "n %d" % i, "res://x.gd", i)
	assert_eq(buf.total_count(), cap, "Buffer should cap at MAX_LINES")
	assert_eq(buf.dropped_count(), 7, "Should record 7 evictions")
	assert_eq(buf.appended_total(), cap + 7, "Cursor should advance for every append")
	## Oldest 7 dropped: first remaining entry should be index 7.
	var first := buf.get_range(0, 1)
	assert_eq(first[0].text, "n 7")


func test_editor_log_buffer_get_since_returns_entries_after_cursor() -> void:
	var buf := McpEditorLogBuffer.new()
	buf.append("error", "before-a", "res://a.gd", 1)
	buf.append("error", "before-b", "res://b.gd", 2)
	var cursor := buf.appended_total()
	buf.append("error", "after-a", "res://a.gd", 3)
	buf.append("warn", "after-b", "res://b.gd", 4)

	var result := buf.get_since(cursor)
	assert_eq(result.cursor, cursor)
	assert_eq(result.entries.size(), 2)
	assert_eq(result.entries[0].text, "after-a")
	assert_eq(result.entries[1].text, "after-b")
	assert_eq(result.next_cursor, buf.appended_total())
	assert_false(result.truncated)
	assert_false(result.has_more)


func test_editor_log_buffer_get_since_reports_overflow_truncation() -> void:
	var buf := McpEditorLogBuffer.new()
	var cap := McpEditorLogBuffer.MAX_LINES
	var cursor := buf.appended_total()
	for i in range(cap + 3):
		buf.append("error", "storm %d" % i, "res://storm.gd", i)

	var result := buf.get_since(cursor)
	assert_true(result.truncated, "Overflow after the cursor must be visible")
	assert_eq(result.entries.size(), cap)
	assert_eq(result.entries[0].text, "storm 3")
	assert_eq(result.entries[cap - 1].text, "storm %d" % (cap + 2))
	assert_eq(result.oldest_cursor, 3)
	assert_eq(result.next_cursor, buf.appended_total())


func test_editor_log_buffer_get_since_limit_paginates_without_losing_cursor() -> void:
	var buf := McpEditorLogBuffer.new()
	for i in range(5):
		buf.append("error", "page %d" % i)

	var first := buf.get_since(0, 2)
	assert_eq(first.entries.size(), 2)
	assert_eq(first.entries[0].text, "page 0")
	assert_eq(first.next_cursor, 2)
	assert_true(first.has_more)

	var second := buf.get_since(first.next_cursor, 10)
	assert_eq(second.entries.size(), 3)
	assert_eq(second.entries[0].text, "page 2")
	assert_eq(second.next_cursor, 5)
	assert_false(second.has_more)


func test_editor_log_buffer_get_since_future_cursor_clamps_to_tail() -> void:
	var buf := McpEditorLogBuffer.new()
	for i in range(3):
		buf.append("error", "future %d" % i)

	var result := buf.get_since(99)
	assert_false(result.truncated)
	assert_eq(result.entries.size(), 0)
	assert_eq(result.next_cursor, buf.appended_total())
	assert_false(result.has_more)


func test_editor_log_buffer_clear_resets_retained_counts_but_preserves_cursor() -> void:
	var buf := McpEditorLogBuffer.new()
	for i in range(5):
		buf.append("error", "n %d" % i)
	buf.append("warn", "a warning")
	var cursor := buf.appended_total()
	assert_eq(buf.warn_appended_total(), 1)
	var cleared := buf.clear()
	assert_eq(cleared, 6, "clear() should report cleared count")
	assert_eq(buf.total_count(), 0)
	assert_eq(buf.dropped_count(), 0)
	assert_eq(buf.appended_total(), cursor, "clear() must not reset the cursor")
	assert_eq(buf.error_appended_total(), 0, "clear() resets the retained error watermark")
	assert_eq(buf.warn_appended_total(), 0, "clear() resets the retained warn watermark")


func test_editor_log_buffer_get_since_reports_clear_truncation() -> void:
	var buf := McpEditorLogBuffer.new()
	for i in range(5):
		buf.append("error", "before-clear %d" % i)
	var stale_cursor := 2
	buf.clear()
	buf.append("error", "after-clear", "res://after.gd", 9)

	var result := buf.get_since(stale_cursor)
	assert_true(result.truncated, "Clear after the cursor should degrade the window")
	assert_eq(result.entries.size(), 1)
	assert_eq(result.entries[0].text, "after-clear")
	assert_eq(result.oldest_cursor, 5)
	assert_eq(result.next_cursor, 6)


# ----- Diagnostics capture -----

func test_diagnostics_capture_uses_details_source_for_target_match() -> void:
	var buf := McpEditorLogBuffer.new()
	var target := "res://scripts/player.gd"
	var result := DiagnosticsCapture.capture_this_file(buf, target, func() -> Dictionary:
		buf.append("error", "Parse Error: Expected statement", "res://addons/godot_ai/handlers/script_handler.gd", 55, "_validate", {
			"source": {"path": target, "line": 7, "function": "GDScript::reload"},
			"resolved": {"path": "res://addons/godot_ai/handlers/script_handler.gd", "line": 55, "function": "_validate"},
		})
		return {"ok": false, "error_code": ERR_PARSE_ERROR}
	)

	assert_eq(result.diagnostics_scope, "this_file")
	assert_eq(result.diagnostics_status, "checked")
	assert_eq(result.diagnostics_detail, "log_capture")
	assert_eq(result.diagnostics.size(), 1)
	assert_eq(result.diagnostics[0].path, target)
	assert_eq(result.diagnostics[0].line, 7)
	assert_eq(result.diagnostics[0].function, "GDScript::reload")
	assert_eq(result.diagnostics[0].details.source.path, target)
	assert_eq(result.diagnostics[0].details.resolved.path, "res://addons/godot_ai/handlers/script_handler.gd")


func test_diagnostics_capture_excludes_load_wrapper_and_keeps_multiple_parse_errors() -> void:
	var buf := McpEditorLogBuffer.new()
	var target := "res://scripts/player.gd"
	var result := DiagnosticsCapture.capture_this_file(buf, target, func() -> Dictionary:
		buf.append("error", "Parse Error: first", "res://addons/godot_ai/handlers/script_handler.gd", 40, "_validate", {
			"source": {"path": target, "line": 4, "function": "GDScript::reload"},
		})
		buf.append("error", "Failed to load script \"res://scripts/player.gd\" with error \"Parse error\".", "res://addons/godot_ai/handlers/script_handler.gd", 40, "_validate", {
			"source": {"path": "modules/gdscript/gdscript.cpp", "line": 2907, "function": "load"},
		})
		buf.append("error", "Parse Error: second", "res://addons/godot_ai/handlers/script_handler.gd", 40, "_validate", {
			"source": {"path": target, "line": 8, "function": "GDScript::reload"},
		})
		return {"ok": false, "error_code": ERR_PARSE_ERROR}
	)

	assert_eq(result.diagnostics_detail, "log_capture")
	assert_eq(result.diagnostics.size(), 2)
	assert_eq(result.diagnostics[0].text, "Parse Error: first")
	assert_eq(result.diagnostics[0].line, 4)
	assert_eq(result.diagnostics[1].text, "Parse Error: second")
	assert_eq(result.diagnostics[1].line, 8)


func test_diagnostics_capture_rejects_pathless_entries_for_other_files() -> void:
	var buf := McpEditorLogBuffer.new()
	var target := "res://scripts/player.gd"
	var result := DiagnosticsCapture.capture_this_file(buf, target, func() -> Dictionary:
		buf.append("error", "unrelated parse error", "", 0, "", {
			"source": {"path": "res://scripts/other.gd", "line": 12},
			"frames": [{"path": "res://scripts/other.gd", "line": 12, "function": "_ready"}],
		})
		return {"ok": false, "error_code": ERR_PARSE_ERROR}
	)

	assert_eq(result.diagnostics_detail, "none")
	assert_eq(result.diagnostics, [])


func test_diagnostics_capture_reports_partial_when_window_overflows() -> void:
	var buf := McpEditorLogBuffer.new()
	var cap := McpEditorLogBuffer.MAX_LINES
	var target := "res://scripts/storm.gd"
	var result := DiagnosticsCapture.capture_this_file(buf, target, func() -> Dictionary:
		for i in range(cap + 2):
			buf.append("error", "storm %d" % i, "res://addons/godot_ai/handlers/script_handler.gd", i, "_validate", {
				"source": {"path": target, "line": i, "function": "GDScript::reload"},
			})
		return {"ok": false, "error_code": ERR_PARSE_ERROR}
	)

	assert_eq(result.diagnostics_status, "partial")
	assert_eq(result.diagnostics_detail, "log_capture")
	assert_eq(result.diagnostics_scope, "this_file")
	assert_eq(result.diagnostics.size(), cap)
	assert_eq(result.diagnostics[0].text, "storm 2")


# ----- get_logs source="editor" routing (issue #231) -----

func test_get_logs_source_editor_empty_when_no_buffer() -> void:
	## Plugin started without an editor buffer (e.g. Godot 4.4 where the
	## logger never attached) should still answer the source — empty page,
	## no crash — so `logs_read(source="editor")` is unconditionally safe
	## to call.
	var handler := EditorHandler.new(McpLogBuffer.new())
	var result := handler.get_logs({"source": "editor", "count": 10})
	assert_has_key(result, "data")
	assert_eq(result.data.source, "editor")
	assert_eq(result.data.lines.size(), 0)
	assert_eq(result.data.total_count, 0)
	assert_eq(result.data.dropped_count, 0)


func test_get_logs_source_editor_returns_buffered_entries() -> void:
	var ed_buf := McpEditorLogBuffer.new()
	ed_buf.append("error", "Parse Error: Expected statement", "res://broken.gd", 17, "")
	ed_buf.append("warn", "Integer division", "res://math.gd", 3, "_compute")
	var handler := EditorHandler.new(McpLogBuffer.new(), null, null, null, ed_buf)
	var result := handler.get_logs({"source": "editor", "count": 10})
	assert_eq(result.data.source, "editor")
	assert_eq(result.data.lines.size(), 2)
	assert_eq(result.data.lines[0].text, "Parse Error: Expected statement")
	assert_eq(result.data.lines[0].path, "res://broken.gd")
	assert_eq(result.data.lines[0].line, 17)
	assert_eq(result.data.lines[1].level, "warn")
	assert_eq(result.data.lines[1].function, "_compute")


func test_get_logs_source_editor_reads_debugger_errors_tree() -> void:
	var tree := _make_debugger_errors_tree()
	var handler := EditorHandler.new(McpLogBuffer.new(), null, McpDebuggerPlugin.new(), null, null, tree)
	var result := handler.get_logs({"source": "editor", "count": 10})
	assert_eq(result.data.source, "editor")
	assert_eq(result.data.total_count, 2)
	assert_eq(result.data.lines[0].level, "warn")
	assert_eq(result.data.lines[0].text, "GDScript::reload: The variable \"hash\" has the same name as a built-in function.")
	assert_eq(result.data.lines[0].path, "res://scripts/player.gd")
	assert_eq(result.data.lines[0].line, 21)
	assert_eq(result.data.lines[0].function, "GDScript::reload")
	assert_eq(result.data.lines[1].level, "error")
	assert_eq(result.data.lines[1].path, "res://scripts/broken.gd")


func test_surfaced_error_tracker_promotes_debugger_rows_into_watermark() -> void:
	var tree := _make_debugger_errors_tree()
	var tracker := McpSurfacedErrorTracker.new(null, null, tree)
	var cached := tracker.watermark()
	assert_eq(cached.debugger_promoted, 0, "Inactive dispatch watermarks must be cheap cached reads")
	var watermark := tracker.watermark(true)
	assert_eq(watermark.editor_ring, 0)
	assert_eq(watermark.debugger_promoted, 1)
	assert_eq(watermark.game_error_warn, 0)
	var second := tracker.watermark(true)
	assert_eq(second.debugger_promoted, 1, "same visible rows must not double-count")
	tree.free()


func test_surfaced_error_tracker_editor_entries_since_includes_debugger_only_rows() -> void:
	var tree := _make_debugger_errors_tree()
	var tracker := McpSurfacedErrorTracker.new(null, null, tree)
	var baseline := 0
	var captured := tracker.editor_entries_since(0, baseline)
	assert_eq(captured.entries.size(), 1)
	assert_eq(captured.entries[0].text, "Parse Error: Expected statement")
	baseline = tracker.debugger_promoted_total()
	var after_baseline := tracker.editor_entries_since(0, baseline)
	assert_eq(after_baseline.entries.size(), 0)
	tree.free()


func test_surfaced_error_tracker_run_start_repromotes_recurring_debugger_error() -> void:
	var tree := _make_debugger_errors_tree()
	var tracker := McpSurfacedErrorTracker.new(null, null, tree)
	var first := tracker.watermark(true)
	assert_eq(first.run_seq, 0)
	assert_eq(first.debugger_promoted, 1)
	tracker.note_game_run_started(false)
	assert_eq(McpSurfacedErrorTracker.entries_from_debugger_error_tree(tree).size(), 2)
	var unchanged := tracker.watermark(true)
	assert_eq(unchanged.run_seq, 1)
	assert_eq(unchanged.debugger_promoted, 1, "unchanged visible rows must not re-promote across a run boundary")
	_append_duplicate_parse_error(tree.get_root())
	var second := tracker.watermark(true)
	assert_eq(second.run_seq, 1)
	assert_eq(second.debugger_promoted, 2, "a new identical row should promote as a recurrence")
	tree.free()


func test_surfaced_error_tracker_repromotes_row_reobserved_across_unscanned_clear() -> void:
	## #635: Godot clears the Errors tab at run start; when the new run
	## re-fires an error identical to a pre-run row and no scan observes the
	## tab empty in between, the per-key count never dips. The per-row time
	## signature must still earn the row a fresh sequence so the new run's
	## cursor classifies it as run-scoped instead of retained_recent.
	var tree := _make_debugger_errors_tree()
	var tracker := McpSurfacedErrorTracker.new(null, null, tree)
	assert_eq(tracker.watermark(true).debugger_promoted, 1)
	tracker.note_game_run_started(true)
	var cursor := tracker.debugger_promoted_total()
	## Clear + identical repopulate (new row time) with no intermediate scan.
	tree.clear()
	var root := tree.create_item()
	_append_duplicate_parse_error(root)
	assert_eq(tracker.watermark(true).debugger_promoted, 2, "a re-observed row must promote with a fresh sequence")
	var captured := tracker.editor_entries_since(0, cursor)
	assert_eq(captured.entries.size(), 1, "the re-observed row must be visible past the run-start cursor")
	assert_eq(captured.entries[0].text, "Parse Error: Expected statement")
	assert_eq(tracker.watermark(true).debugger_promoted, 2, "an unchanged repopulated row must not double-count")
	tree.free()


func test_debugger_plugin_in_run_error_after_unscanned_clear_is_run_scoped() -> void:
	## #635 end-to-end: a push_error early in a fresh run whose Errors-tab row
	## matches a pre-run row (tab cleared and repopulated between scans) must
	## come back as scope "run" / current_run_errors, not retained_recent.
	var tree := _make_debugger_errors_tree()
	var tracker := McpSurfacedErrorTracker.new(null, null, tree)
	assert_eq(tracker.watermark(true).debugger_promoted, 1)
	var plugin := McpDebuggerPlugin.new(null, null, null, tracker)
	plugin.begin_game_run(0, true)
	tree.clear()
	var root := tree.create_item()
	_append_duplicate_parse_error(root)
	var errors_info: Dictionary = plugin.recent_editor_errors_since(0, true)
	assert_eq(errors_info.scope, "run", "an in-run re-observed error must be run-scoped")
	assert_eq(errors_info.errors.size(), 1)
	assert_eq(errors_info.errors[0].text, "Parse Error: Expected statement")
	var split := McpDebuggerPlugin.split_errors_by_scope(errors_info.errors, errors_info.scope)
	assert_eq(split.current_run_errors.size(), 1, "run-scoped errors must land in current_run_errors")
	assert_eq(split.retained_errors.size(), 0)
	tree.free()


func test_surfaced_error_tracker_user_clear_then_recurrence_promotes() -> void:
	var tree := _make_debugger_errors_tree()
	var tracker := McpSurfacedErrorTracker.new(null, null, tree)
	assert_eq(tracker.watermark(true).debugger_promoted, 1)
	tree.clear()
	tracker.watermark(true)
	var root := tree.create_item()
	_append_duplicate_parse_error(root)
	assert_eq(tracker.watermark(true).debugger_promoted, 2)
	tree.free()


func test_surfaced_error_tracker_watermark_separates_errors_and_warnings() -> void:
	var editor_buf := McpEditorLogBuffer.new()
	editor_buf.append("warn", "save warning", "res://warn.gd", 2)
	editor_buf.append("error", "parse error", "res://broken.gd", 4)
	var game_buf := McpGameLogBuffer.new()
	game_buf.clear_for_new_run()
	game_buf.append("warn", "runtime warning")
	game_buf.append("error", "runtime error")
	var tree := _make_debugger_errors_tree()
	var tracker := McpSurfacedErrorTracker.new(editor_buf, game_buf, tree)
	var watermark := tracker.watermark(true)
	## Error components count errors only (game_error_warn is a historical
	## misnomer — it carries errors, not warnings).
	assert_eq(watermark.editor_ring, 1)
	assert_eq(watermark.game_error_warn, 1)
	assert_eq(watermark.debugger_promoted, 1)
	## Warnings now surface in their own components instead of being dropped —
	## previously a warning-only run reported as clean.
	assert_eq(watermark.editor_ring_warn, 1)
	assert_eq(watermark.game_warn, 1)
	tree.free()


func test_surfaced_error_tracker_watermark_components_never_decrease() -> void:
	## #767 producer side: released servers diff consecutive stamps
	## (websocket.py::_sync_error_watermark_for_session) and treat a decrease
	## as a counter reset, counting the FULL current value as new — so the
	## plugin must never stamp a session-scoped component lower than the last
	## stamp, and per-run game components may reset only when run_seq
	## increments. Drive a representative session and check monotonicity
	## between every consecutive pair of stamps.
	var editor_buf := McpEditorLogBuffer.new()
	var game_buf := McpGameLogBuffer.new()
	var tree := _make_debugger_errors_tree()
	var tracker := McpSurfacedErrorTracker.new(editor_buf, game_buf, tree)
	var previous: Dictionary = tracker.watermark(true)

	editor_buf.append("error", "parse error", "res://broken.gd", 4)
	previous = _assert_watermark_monotonic(tracker, previous, "editor ring error")
	editor_buf.append("warn", "builtin shadowed", "res://player.gd", 21)
	previous = _assert_watermark_monotonic(tracker, previous, "editor ring warning")

	## Run boundary as begin_game_run drives it: run_seq increments and the
	## game buffer's per-run counters rotate together.
	tracker.note_game_run_started(true)
	game_buf.clear_for_new_run()
	previous = _assert_watermark_monotonic(tracker, previous, "run 1 start")
	assert_eq(previous.run_seq, 1)

	game_buf.append("error", "runtime error")
	previous = _assert_watermark_monotonic(tracker, previous, "game error in run 1")
	game_buf.append("warn", "runtime warning")
	previous = _assert_watermark_monotonic(tracker, previous, "game warning in run 1")

	_append_duplicate_parse_error(tree.get_root())
	previous = _assert_watermark_monotonic(tracker, previous, "recurring debugger row")
	tracker.record_synthetic_error({
		"source": "editor",
		"level": "error",
		"text": "Parse Error: boot break",
		"path": "res://boot.gd",
		"line": 3,
	})
	previous = _assert_watermark_monotonic(tracker, previous, "synthetic promotion")

	tracker.note_game_run_stopped()
	previous = _assert_watermark_monotonic(tracker, previous, "run 1 stop")

	## User clears the Errors tab and an identical row repopulates: the
	## promoted total must hold — already-promoted rows never subtract.
	tree.clear()
	_append_duplicate_parse_error(tree.create_item())
	previous = _assert_watermark_monotonic(tracker, previous, "errors tab clear + repopulate")

	var before_run_2: Dictionary = previous
	tracker.note_game_run_started(false)
	game_buf.clear_for_new_run()
	previous = _assert_watermark_monotonic(tracker, previous, "run 2 start")
	## The per-run reset is real (run 1 banked a game error) and rode a
	## run_seq increment — the only sanctioned way a component may go down.
	assert_eq(previous.run_seq, 2)
	assert_eq(int(before_run_2.game_error_warn), 1, "run 1 must bank a game error so the run-2 reset is not vacuous")
	assert_eq(previous.game_error_warn, 0, "per-run error count must reset with the run_seq increment")
	assert_eq(previous.game_warn, 0, "per-run warn count must reset with the run_seq increment")

	game_buf.append("error", "second-run error")
	previous = _assert_watermark_monotonic(tracker, previous, "game error in run 2")

	## The walk exercised every component — a stamp that never moved would
	## make the monotonicity checks above vacuous.
	assert_eq(previous.editor_ring, 1)
	assert_eq(previous.editor_ring_warn, 1)
	assert_eq(previous.debugger_promoted, 3)
	assert_eq(previous.game_error_warn, 1)
	assert_eq(previous.game_warn, 0)
	tree.free()


## #767: component-wise monotonicity between consecutive watermark stamps.
## Session-scoped components must never decrease; per-run game components may
## reset only when run_seq increments in the same stamp.
func _assert_watermark_monotonic(tracker: McpSurfacedErrorTracker, previous: Dictionary, label: String) -> Dictionary:
	var current: Dictionary = tracker.watermark(true)
	assert_true(int(current.run_seq) >= int(previous.run_seq), "run_seq went backwards after %s" % label)
	for key in ["editor_ring", "debugger_promoted", "editor_ring_warn"]:
		assert_true(
			int(current[key]) >= int(previous[key]),
			"session-scoped %s decreased %d -> %d after %s — old servers read a decrease as a reset and re-count the full value as new" % [key, int(previous[key]), int(current[key]), label],
		)
	var run_advanced := int(current.run_seq) > int(previous.run_seq)
	for key in ["game_error_warn", "game_warn"]:
		if not run_advanced:
			assert_true(
				int(current[key]) >= int(previous[key]),
				"per-run %s decreased %d -> %d after %s without a run_seq increment" % [key, int(previous[key]), int(current[key]), label],
			)
	return current


func test_surfaced_error_tracker_caps_promoted_debugger_entries() -> void:
	var tree := _make_debugger_errors_tree()
	var root := tree.get_root()
	for i in range(McpSurfacedErrorTracker.MAX_PROMOTED_DEBUGGER_ENTRIES + 5):
		_append_debugger_error(root, i)
	var tracker := McpSurfacedErrorTracker.new(null, null, tree)
	assert_eq(tracker.watermark(true).debugger_promoted, McpSurfacedErrorTracker.MAX_PROMOTED_DEBUGGER_ENTRIES + 6)
	var captured := tracker.editor_entries_since(0, 0)
	assert_true(captured.truncated, "Trimmed debugger entries should be reported as truncated")
	assert_eq(captured.entries.size(), McpSurfacedErrorTracker.MAX_PROMOTED_DEBUGGER_ENTRIES)
	assert_eq(captured.entries[0].text, "Synthetic Error 5")
	assert_eq(
		tracker.watermark(true).debugger_promoted,
		McpSurfacedErrorTracker.MAX_PROMOTED_DEBUGGER_ENTRIES + 6,
		"Trimmed but still-visible debugger rows must not be promoted again",
	)
	tree.free()


func test_surfaced_error_tracker_deferred_scan_promotes_with_gate_closed() -> void:
	## #641: a fresh tracker's scan gate is closed (no active run, stop window
	## expired), so gated watermark stamps must not promote — but the
	## timer-driven forced scan must, so the next stamped response carries the
	## count without any tool call having landed inside the gate window.
	var tree := _make_debugger_errors_tree()
	var tracker := McpSurfacedErrorTracker.new(null, null, tree)
	assert_eq(tracker.watermark().debugger_promoted, 0, "gated stamp must stay a cheap cached read")
	tracker._on_deferred_scan_timeout()
	assert_eq(tracker.watermark().debugger_promoted, 1, "deferred scan must promote visible rows past the gate")
	tree.free()


func test_surfaced_error_tracker_run_stop_schedules_deferred_scans() -> void:
	var tree := _make_debugger_errors_tree()
	var tracker := McpSurfacedErrorTracker.new(null, null, tree)
	assert_eq(tracker.deferred_scans_scheduled_total(), 0)
	tracker.note_game_run_stopped()
	assert_eq(
		tracker.deferred_scans_scheduled_total(),
		McpSurfacedErrorTracker.DEFERRED_SCAN_DELAYS_SEC.size(),
		"run stop must arm one forced scan per configured delay",
	)
	tree.free()


func test_surfaced_error_tracker_deferred_scan_survives_freed_root() -> void:
	## Deferred-scan timers can outlive an injected debugger root. A freed
	## root must scan as "nothing visible" — not crash, and not fall through
	## to the live editor UI.
	var tree := _make_debugger_errors_tree()
	var tracker := McpSurfacedErrorTracker.new(null, null, tree)
	assert_eq(tracker.watermark(true).debugger_promoted, 1)
	tree.free()
	tracker._on_deferred_scan_timeout()
	assert_eq(tracker.watermark().debugger_promoted, 1, "freed root must not change promoted counts")
	assert_eq(tracker.read_debugger_error_entries().size(), 0)


func test_debugger_plugin_hello_schedules_deferred_scans() -> void:
	var game_buf := McpGameLogBuffer.new()
	var tree := _make_debugger_errors_tree()
	var tracker := McpSurfacedErrorTracker.new(null, game_buf, tree)
	var plugin := McpDebuggerPlugin.new(null, game_buf, null, tracker)
	plugin.begin_game_run(0, true)
	var scheduled_before := tracker.deferred_scans_scheduled_total()
	plugin._capture("mcp:hello", [], -1)
	assert_eq(
		tracker.deferred_scans_scheduled_total() - scheduled_before,
		McpSurfacedErrorTracker.DEFERRED_SCAN_DELAYS_SEC.size(),
		"hello must arm forced scans for boot errors racing the beacon",
	)
	tree.free()


func test_get_logs_source_editor_details_include_debugger_errors_children() -> void:
	var tree := _make_debugger_errors_tree()
	var handler := EditorHandler.new(McpLogBuffer.new(), null, McpDebuggerPlugin.new(), null, null, tree)
	var result := handler.get_logs({"source": "editor", "count": 1, "include_details": true})
	var details: Dictionary = result.data.lines[0].details
	assert_eq(details.debugger_tab, "Errors")
	assert_eq(details.time, "0:00:00:776")
	assert_eq(details.source.path, "res://scripts/player.gd")
	assert_eq(details.children[0].label, "<GDScript Error>")
	assert_eq(details.children[1].label, "<GDScript Source>")
	assert_eq(details.frames.size(), 2, "Every stack row must land in frames, not just the labeled first one")
	assert_eq(details.frames[0].path, "res://scripts/player.gd")
	assert_eq(details.frames[0].function, "_ready")
	assert_eq(details.frames[1].path, "res://scripts/main.gd")
	assert_eq(details.frames[1].line, 12)
	assert_eq(details.frames[1].function, "_start")
	tree.free()


func test_get_logs_details_frames_survive_translated_stack_trace_label() -> void:
	## The "<Stack Trace>" label is TTR-translated, so frame detection must
	## not depend on the English text: frames past the first are the only
	## rows with an empty label and a real location, and the row before the
	## first of those is the labeled first frame.
	var tree := Tree.new()
	tree.set_columns(2)
	tree.set_hide_root(true)
	var root := tree.create_item()
	var error := tree.create_item(root)
	error.set_meta("_is_error", true)
	error.set_text(0, "0:00:01:002")
	error.set_text(1, "_ready: boom")
	error.set_metadata(0, ["res://scripts/player.gd", 8])
	var source := tree.create_item(error)
	source.set_text(0, "<GDScript-Quelle>")
	source.set_text(1, "player.gd:8 @ _ready()")
	source.set_metadata(0, ["res://scripts/player.gd", 8])
	var frame_0 := tree.create_item(error)
	frame_0.set_text(0, "<Stapelverfolgung>")
	frame_0.set_text(1, "player.gd:8 @ _ready()")
	frame_0.set_metadata(0, ["res://scripts/player.gd", 8])
	var frame_1 := tree.create_item(error)
	frame_1.set_text(1, "main.gd:3 @ _init()")
	frame_1.set_metadata(0, ["res://scripts/main.gd", 3])

	var handler := EditorHandler.new(McpLogBuffer.new(), null, McpDebuggerPlugin.new(), null, null, tree)
	var result := handler.get_logs({"source": "editor", "count": 1, "include_details": true})
	var frames: Array = result.data.lines[0].details.frames
	assert_eq(frames.size(), 2)
	assert_eq(frames[0].function, "_ready")
	assert_eq(frames[1].function, "_init")
	tree.free()


func test_get_logs_source_editor_dedupes_debugger_errors_tree() -> void:
	var ed_buf := McpEditorLogBuffer.new()
	ed_buf.append(
		"warn",
		"GDScript::reload: The variable \"hash\" has the same name as a built-in function.",
		"res://scripts/player.gd",
		21,
		"GDScript::reload",
	)
	var tree := _make_debugger_errors_tree()
	var handler := EditorHandler.new(McpLogBuffer.new(), null, McpDebuggerPlugin.new(), null, ed_buf, tree)
	var result := handler.get_logs({"source": "editor", "count": 10})
	assert_eq(result.data.total_count, 2, "duplicate debugger row should not repeat the buffered warning")
	assert_eq(result.data.lines[0].text, "GDScript::reload: The variable \"hash\" has the same name as a built-in function.")
	assert_eq(result.data.lines[1].text, "Parse Error: Expected statement")


func test_get_logs_source_editor_offset_applies() -> void:
	var ed_buf := McpEditorLogBuffer.new()
	for i in range(5):
		ed_buf.append("error", "e %d" % i, "res://x.gd", i)
	var handler := EditorHandler.new(McpLogBuffer.new(), null, null, null, ed_buf)
	var result := handler.get_logs({"source": "editor", "count": 2, "offset": 2})
	assert_eq(result.data.returned_count, 2)
	assert_eq(result.data.lines[0].text, "e 2")
	assert_eq(result.data.lines[1].text, "e 3")
	assert_eq(result.data.offset, 2)
	assert_eq(result.data.total_count, 5)


func test_get_logs_source_editor_regular_read_returns_next_cursor() -> void:
	var ed_buf := McpEditorLogBuffer.new()
	ed_buf.append("error", "before", "res://x.gd", 1)
	var handler := EditorHandler.new(McpLogBuffer.new(), null, null, null, ed_buf)
	var result := handler.get_logs({"source": "editor", "count": 10})
	assert_eq(result.data.lines.size(), 1)
	assert_eq(result.data.next_cursor, ed_buf.appended_total())
	assert_eq(result.data.appended_total, ed_buf.appended_total())


func test_get_logs_source_editor_since_cursor_returns_incremental_entries() -> void:
	var ed_buf := McpEditorLogBuffer.new()
	ed_buf.append("error", "before-a", "res://before.gd", 1)
	ed_buf.append("error", "before-b", "res://before.gd", 2)
	var cursor := ed_buf.appended_total()
	ed_buf.append("error", "after-a", "res://after.gd", 3)
	ed_buf.append("warn", "after-b", "res://after.gd", 4)
	var handler := EditorHandler.new(McpLogBuffer.new(), null, null, null, ed_buf)
	var result := handler.get_logs({"source": "editor", "since_cursor": cursor, "count": 1})
	assert_eq(result.data.lines.size(), 1)
	assert_eq(result.data.lines[0].text, "after-a")
	assert_eq(result.data.cursor, cursor)
	assert_eq(result.data.next_cursor, cursor + 1)
	assert_eq(result.data.appended_total, ed_buf.appended_total())
	assert_true(result.data.has_more)
	assert_false(result.data.truncated)


func test_get_logs_source_editor_since_cursor_reports_truncation() -> void:
	var ed_buf := McpEditorLogBuffer.new()
	var cap := McpEditorLogBuffer.MAX_LINES
	for i in range(cap + 2):
		ed_buf.append("error", "storm %d" % i, "res://storm.gd", i)
	var handler := EditorHandler.new(McpLogBuffer.new(), null, null, null, ed_buf)
	var result := handler.get_logs({"source": "editor", "since_cursor": 0, "count": 10})
	assert_true(result.data.truncated)
	assert_eq(result.data.oldest_cursor, 2)
	assert_eq(result.data.lines[0].text, "storm 2")
	assert_eq(result.data.next_cursor, 12)
	assert_true(result.data.has_more)


func test_get_logs_source_editor_since_cursor_excludes_debugger_errors_tree() -> void:
	var ed_buf := McpEditorLogBuffer.new()
	var cursor := ed_buf.appended_total()
	var tree := _make_debugger_errors_tree()
	var handler := EditorHandler.new(McpLogBuffer.new(), null, McpDebuggerPlugin.new(), null, ed_buf, tree)
	var result := handler.get_logs({"source": "editor", "since_cursor": cursor, "count": 10})
	assert_eq(result.data.lines.size(), 0, "Cursor mode is scoped to Logger-backed editor entries")
	assert_eq(result.data.next_cursor, cursor)
	assert_false(result.data.has_more)
	tree.free()


func test_get_logs_source_all_includes_editor_between_plugin_and_game() -> void:
	var plugin_buf := McpLogBuffer.new()
	plugin_buf.log("plugin-a")
	var ed_buf := McpEditorLogBuffer.new()
	ed_buf.append("error", "parse err", "res://x.gd", 1, "")
	var game_buf := McpGameLogBuffer.new()
	game_buf.append("info", "game-runtime")
	var handler := EditorHandler.new(plugin_buf, null, null, game_buf, ed_buf)
	var result := handler.get_logs({"source": "all", "count": 10})
	assert_eq(result.data.lines.size(), 3)
	## Order: plugin → editor → game.
	assert_eq(result.data.lines[0].source, "plugin")
	assert_eq(result.data.lines[1].source, "editor")
	assert_eq(result.data.lines[1].text, "parse err")
	assert_eq(result.data.lines[2].source, "game")


func test_get_logs_source_all_dropped_count_includes_editor() -> void:
	## The dropped_count surfaced by source="all" should aggregate across
	## both ring buffers so a caller polling for "are we losing entries"
	## doesn't have to read each source separately.
	var ed_buf := McpEditorLogBuffer.new()
	for i in range(McpEditorLogBuffer.MAX_LINES + 3):
		ed_buf.append("error", "x %d" % i)
	var game_buf := McpGameLogBuffer.new()
	for i in range(McpGameLogBuffer.MAX_LINES + 4):
		game_buf.append("info", "g %d" % i)
	var handler := EditorHandler.new(McpLogBuffer.new(), null, null, game_buf, ed_buf)
	var result := handler.get_logs({"source": "all", "count": 1})
	assert_eq(result.data.dropped_count, 7, "Editor (3) + game (4) drops should sum")


func test_get_logs_source_invalid_message_lists_editor() -> void:
	## After adding the new source, the validator's error message should
	## list it so users see a complete option set in their typo correction.
	var handler := EditorHandler.new(McpLogBuffer.new())
	var result := handler.get_logs({"source": "bogus"})
	assert_is_error(result)
	assert_contains(result.error.message, "editor")


## Mirrors ScriptEditorDebugger's real Errors-tab layout (verified against
## script_editor_debugger.cpp on 4.3 and 4.6): children of an error item are
## flat — optional "<X Error>" row, one "<X Source>" row, then one row per
## stack frame. Only frame 0 carries the "<Stack Trace>" label; later frames
## have an empty label. Frame text uses the file *name*, not the res:// path.
func _make_debugger_errors_tree() -> Tree:
	var tree := Tree.new()
	track(tree)
	tree.set_columns(2)
	tree.set_hide_root(true)
	var root := tree.create_item()

	var warning := tree.create_item(root)
	warning.set_meta("_is_warning", true)
	warning.set_text(0, "0:00:00:776")
	warning.set_text(1, "GDScript::reload: The variable \"hash\" has the same name as a built-in function.")
	warning.set_metadata(0, ["res://scripts/player.gd", 21])
	var warning_condition := tree.create_item(warning)
	warning_condition.set_text(0, "<GDScript Error>")
	warning_condition.set_text(1, "BUILTIN_SHADOWED")
	warning_condition.set_metadata(0, ["res://scripts/player.gd", 21])
	var warning_source := tree.create_item(warning)
	warning_source.set_text(0, "<GDScript Source>")
	warning_source.set_text(1, "player.gd:21 @ GDScript::reload()")
	warning_source.set_metadata(0, ["res://scripts/player.gd", 21])
	var warning_frame := tree.create_item(warning)
	warning_frame.set_text(0, "<Stack Trace>")
	warning_frame.set_text(1, "player.gd:21 @ _ready()")
	warning_frame.set_metadata(0, ["res://scripts/player.gd", 21])
	var warning_frame_2 := tree.create_item(warning)
	warning_frame_2.set_text(1, "main.gd:12 @ _start()")
	warning_frame_2.set_metadata(0, ["res://scripts/main.gd", 12])

	var error := tree.create_item(root)
	error.set_meta("_is_error", true)
	error.set_text(0, "0:00:00:790")
	error.set_text(1, "Parse Error: Expected statement")
	error.set_metadata(0, ["res://scripts/broken.gd", 12])
	return tree


func _append_debugger_error(root: TreeItem, index: int) -> void:
	var error := root.get_tree().create_item(root)
	error.set_meta("_is_error", true)
	error.set_text(0, "0:00:01:%03d" % index)
	error.set_text(1, "Synthetic Error %d" % index)
	error.set_metadata(0, ["res://scripts/generated_%d.gd" % index, index + 1])


func _append_duplicate_parse_error(root: TreeItem) -> void:
	var error := root.get_tree().create_item(root)
	error.set_meta("_is_error", true)
	error.set_text(0, "0:00:01:000")
	error.set_text(1, "Parse Error: Expected statement")
	error.set_metadata(0, ["res://scripts/broken.gd", 12])


func test_log_backtrace_resolve_error_preserves_all_frames() -> void:
	var bt := StubBacktrace.new("", 0, "", [
		{"path": "res://player.gd", "line": 44, "function": "_take_damage"},
		{"path": "res://main.gd", "line": 12, "function": "_ready"},
	])
	var resolved := McpLogBacktrace.resolve_error(
		"push_error",
		"core/variant/variant_utility.cpp",
		1000,
		"hp went negative",
		"",
		2,
		[bt],
	)
	assert_eq(resolved.path, "res://player.gd")
	assert_eq(resolved.details.error_type_name, "script")
	assert_eq(resolved.details.source.path, "core/variant/variant_utility.cpp")
	assert_eq(resolved.details.frames.size(), 2)
	assert_eq(resolved.details.frames[1].function, "_ready")


# ----- EditorLogger filtering (issue #231) -----

const EditorLogger := preload("res://addons/godot_ai/runtime/editor_logger.gd")
const GameLogger := preload("res://addons/godot_ai/runtime/game_logger.gd")


func test_editor_logger_captures_user_script_parse_error() -> void:
	## Simulate Godot's parser firing _log_error with the offending .gd
	## file as `file`. The buffer should receive a structured entry with
	## the path/line/level so the LLM can navigate straight to the bug.
	var ed_buf := McpEditorLogBuffer.new()
	var logger = EditorLogger.new(ed_buf)
	logger._log_error(
		"_parse",
		"res://broken.gd",
		42,
		"Parse Error: Expected statement, got 'EOF' instead.",
		"",
		false,
		2,  ## SCRIPT
		[],
	)
	var entries := ed_buf.get_range(0, 10)
	assert_eq(entries.size(), 1, "User script parse error should be captured")
	assert_eq(entries[0].level, "error")
	assert_eq(entries[0].path, "res://broken.gd")
	assert_eq(entries[0].line, 42)
	assert_contains(entries[0].text, "Parse Error")


func test_editor_logger_warn_error_type_maps_to_warn_level() -> void:
	var ed_buf := McpEditorLogBuffer.new()
	var logger = EditorLogger.new(ed_buf)
	logger._log_error("_run", "res://x.gd", 3, "deprecated", "", false, 1, [])
	var entries := ed_buf.get_range(0, 10)
	assert_eq(entries.size(), 1)
	assert_eq(entries[0].level, "warn")


func test_editor_logger_drops_internal_godot_cpp_noise() -> void:
	## Errors that originate in Godot's C++ code with no script backtrace
	## (e.g. "scene/main/scene_tree.cpp" warnings) should be filtered —
	## otherwise the editor's normal startup chatter buries the parse
	## errors callers actually want.
	var ed_buf := McpEditorLogBuffer.new()
	var logger = EditorLogger.new(ed_buf)
	logger._log_error("foo", "scene/main/scene_tree.cpp", 1234, "noise", "", false, 0, [])
	assert_eq(ed_buf.total_count(), 0, "C++-source errors with no script backtrace should be filtered")


func test_editor_logger_captures_engine_resource_error_with_res_path() -> void:
	## ResourceLoader failures can be emitted by engine C++ with no
	## ScriptBacktrace even when the message names a project resource.
	## Those red editor/terminal lines should still be visible through
	## logs_read(source="editor").
	var ed_buf := McpEditorLogBuffer.new()
	var logger = EditorLogger.new(ed_buf)
	logger._log_error(
		"_load",
		"core/io/resource_loader.cpp",
		222,
		"Failed loading resource: res://does/not/exist.tres.",
		"",
		false,
		0,
		[],
	)
	var entries := ed_buf.get_range(0, 10)
	assert_eq(entries.size(), 1, "Engine resource errors naming res:// paths should be captured")
	assert_eq(entries[0].path, "res://does/not/exist.tres")
	assert_eq(entries[0].line, 0, "Engine resource errors have no recoverable script line")
	assert_eq(entries[0].function, "_load")
	assert_contains(entries[0].text, "Failed loading resource")


func test_editor_logger_drops_engine_resource_error_for_godot_ai_addon() -> void:
	var ed_buf := McpEditorLogBuffer.new()
	var logger = EditorLogger.new(ed_buf)
	logger._log_error(
		"_load",
		"core/io/resource_loader.cpp",
		222,
		"Failed loading resource: res://addons/godot_ai/missing.tres.",
		"",
		false,
		0,
		[],
	)
	assert_eq(ed_buf.total_count(), 0, "Engine resource errors inside addons/godot_ai/ should be filtered")


func test_editor_logger_drops_godot_ai_addon_to_avoid_feedback_loop() -> void:
	## We push_warning ourselves from plugin.gd. Capturing those would
	## amplify on every reload and pollute the buffer the dock reads.
	var ed_buf := McpEditorLogBuffer.new()
	var logger = EditorLogger.new(ed_buf)
	logger._log_error("_start_server", "res://addons/godot_ai/plugin.gd", 100, "self-noise", "", false, 1, [])
	assert_eq(ed_buf.total_count(), 0, "addons/godot_ai/ paths should be filtered")


func test_editor_logger_uses_script_backtrace_for_push_error() -> void:
	## push_error/push_warning fire with file=core/variant/variant_utility.cpp;
	## the actual user location lives in the first script_backtrace frame.
	## Without this remapping, every push_error from user code would be
	## filtered as C++ noise.
	var ed_buf := McpEditorLogBuffer.new()
	var logger = EditorLogger.new(ed_buf)

	## Build a stub backtrace object with the same getter shape Godot
	## passes via _log_error. ScriptBacktrace can't be constructed in
	## tests, so a minimal duck-typed stub stands in.
	var bt := StubBacktrace.new("res://user_tool.gd", 17, "_handle_event")
	logger._log_error(
		"push_error",
		"core/variant/variant_utility.cpp",
		1000,
		"user-flagged-bug",
		"",
		false,
		0,
		[bt],
	)
	var entries := ed_buf.get_range(0, 10)
	assert_eq(entries.size(), 1, "push_error from user code should be captured via backtrace")
	assert_eq(entries[0].path, "res://user_tool.gd")
	assert_eq(entries[0].line, 17)
	assert_eq(entries[0].function, "_handle_event")
	assert_contains(entries[0].text, "user-flagged-bug")
	assert_eq(entries[0].details.error_type_name, "error")
	assert_eq(entries[0].details.source.path, "core/variant/variant_utility.cpp")
	assert_eq(entries[0].details.resolved.path, "res://user_tool.gd")
	assert_eq(entries[0].details.frames[0].function, "_handle_event")


func test_editor_logger_drops_push_error_from_plugin_via_backtrace() -> void:
	## A push_warning called from inside addons/godot_ai/ should be filtered
	## even though file points at variant_utility.cpp — the backtrace gives
	## us the real source path, and that's the path we filter on.
	var ed_buf := McpEditorLogBuffer.new()
	var logger = EditorLogger.new(ed_buf)
	var bt := StubBacktrace.new("res://addons/godot_ai/plugin.gd", 50, "_attach_editor_logger")
	logger._log_error(
		"push_warning",
		"core/variant/variant_utility.cpp",
		1000,
		"internal noise",
		"",
		false,
		1,
		[bt],
	)
	assert_eq(ed_buf.total_count(), 0, "Backtrace inside godot_ai addon should still filter")


func test_editor_logger_no_op_when_buffer_unset() -> void:
	## Defensive: instantiated without a buffer (the default), the logger
	## must silently no-op rather than crash. Covers the brief window
	## during plugin shutdown after `_detach_editor_logger` has run but a
	## stray Logger virtual is still in flight.
	var logger = EditorLogger.new()
	logger._log_error("f", "res://x.gd", 1, "msg", "", false, 0, [])
	assert_true(true, "No crash when buffer is null")


func test_editor_logger_is_user_script_predicate() -> void:
	## Static helper on the normal preloaded editor logger script.
	var script = EditorLogger
	assert_true(script._is_user_script("res://foo.gd"))
	assert_true(script._is_user_script("res://Bar.cs"))
	assert_true(script._is_user_script("/abs/path/foo.gd"))
	assert_true(script._is_user_script("foo.GD"), "Case-insensitive .gd match")
	assert_false(script._is_user_script(""))
	assert_false(script._is_user_script("scene/main/scene_tree.cpp"))
	assert_false(script._is_user_script("res://image.png"))


func test_editor_logger_extract_user_res_path_predicate() -> void:
	var script = EditorLogger
	assert_eq(
		script._extract_user_res_path("Cannot open file 'res://does/not/exist.tres'."),
		"res://does/not/exist.tres",
	)
	assert_eq(
		script._extract_user_res_path("Failed loading resource: res://folder/with spaces/file.tres."),
		"res://folder/with spaces/file.tres",
	)
	assert_eq(script._extract_user_res_path("Failed loading resource: res://addons/godot_ai/x.tres."), "")
	assert_eq(script._extract_user_res_path("scene/main/scene_tree.cpp noise"), "")


func test_editor_logger_is_in_godot_ai_addon_predicate() -> void:
	var script = EditorLogger
	assert_true(script._is_in_godot_ai_addon("res://addons/godot_ai/plugin.gd"))
	assert_true(script._is_in_godot_ai_addon("/abs/project/addons/godot_ai/handler.gd"))
	assert_false(script._is_in_godot_ai_addon("res://user_script.gd"))
	assert_false(script._is_in_godot_ai_addon("res://addons/other_plugin/foo.gd"))


# ----- McpDebuggerPlugin: log batch capture (issue #73) -----

func test_debugger_plugin_log_batch_appends_to_buffer() -> void:
	var game_buf := McpGameLogBuffer.new()
	var plugin := McpDebuggerPlugin.new(null, game_buf)
	plugin._capture("mcp:log_batch", [[
		["info", "alpha"],
		["error", "beta"],
	]], 0)
	assert_eq(game_buf.total_count(), 2)
	var entries := game_buf.get_range(0, 10)
	assert_eq(entries[0].text, "alpha")
	assert_eq(entries[1].level, "error")


func test_debugger_plugin_log_batch_preserves_details() -> void:
	var game_buf := McpGameLogBuffer.new()
	var plugin := McpDebuggerPlugin.new(null, game_buf)
	plugin._capture("mcp:log_batch", [[
		["error", "boom", {
			"code": "ERR",
			"frames": [{"path": "res://game.gd", "line": 21, "function": "_ready"}],
		}],
		{"level": "warn", "text": "dict-entry", "details": {"code": "WARN"}},
	]], 0)
	var entries := game_buf.get_range(0, 10)
	assert_eq(entries.size(), 2)
	assert_eq(entries[0].details.frames[0].path, "res://game.gd")
	assert_eq(entries[1].level, "warn")
	assert_eq(entries[1].details.code, "WARN")


# ----- McpDebuggerPlugin: the mcp channel follows the bound session (#1318) -----

func test_debugger_plugin_second_attach_keeps_the_live_game() -> void:
	var game_buf := McpGameLogBuffer.new()
	var plugin := StubSessionPlugin.new(null, game_buf)
	plugin.begin_game_run()
	plugin.active_sessions.append(11)
	plugin._setup_session(11)
	plugin._capture("mcp:hello", [], 11)
	assert_eq(plugin.get_game_status().status, "live")

	plugin._setup_session(22)
	plugin.active_sessions.append(22)
	assert_eq(plugin.get_game_status().status, "live", "another attach must not interrupt readiness")
	plugin._capture("mcp:hello", [], 22)
	plugin._capture("mcp:log_batch", [[["info", "second game"]]], 22)
	plugin._capture("mcp:log_batch", [[["info", "original game"]]], 11)
	var entries := game_buf.get_range(0, 10)
	assert_eq(entries.size(), 1)
	if entries.size() == 1:
		assert_eq(entries[0].text, "original game")


func test_debugger_plugin_stop_play_binds_the_new_game() -> void:
	var game_buf := McpGameLogBuffer.new()
	var plugin := StubSessionPlugin.new(null, game_buf)
	plugin.active_sessions.append(11)
	plugin._setup_session(11)
	plugin.note_editor_play_started()
	plugin._capture("mcp:hello", [], 11)
	assert_eq(plugin.get_game_status().status, "live")

	plugin.active_sessions.erase(11)
	plugin._on_debugger_session_stopped(11)
	assert_eq(plugin.get_game_status().status, "stopped")

	plugin._setup_session(22)
	plugin.active_sessions.append(22)
	plugin.note_editor_play_started()
	plugin._capture("mcp:hello", [], 11)
	assert_eq(plugin.get_game_status().status, "launching", "the old game cannot ready the new run")
	plugin._capture("mcp:hello", [], 22)
	assert_eq(plugin.get_game_status().status, "live")
	plugin._capture("mcp:log_batch", [[["info", "new game"]]], 22)
	var entries := game_buf.get_range(0, 10)
	assert_eq(entries.size(), 1)
	if entries.size() == 1:
		assert_eq(entries[0].text, "new game")


func test_debugger_plugin_drops_log_batch_from_a_foreign_session() -> void:
	var game_buf := McpGameLogBuffer.new()
	var plugin := McpDebuggerPlugin.new(null, game_buf)
	plugin._game_session_id = 3
	assert_true(plugin._capture("mcp:log_batch", [[["info", "from another game"]]], 4),
		"a foreign log batch is still consumed off the debugger wire")
	assert_eq(game_buf.total_count(), 0,
		"a log batch from another debugger session must not reach the game log")
	plugin._capture("mcp:log_batch", [[["info", "from the bound game"]]], 3)
	assert_eq(game_buf.total_count(), 1, "the bound game's log batch is kept")
	assert_eq(game_buf.get_range(0, 10)[0].text, "from the bound game")


func test_debugger_plugin_foreign_session_cannot_settle_a_pending_reply() -> void:
	var log_buf := McpLogBuffer.new()
	var plugin := McpDebuggerPlugin.new(log_buf)
	_mark_game_live(plugin)
	plugin._game_session_id = 3
	var conn := _StubConnection.new()
	var replies := {
		"rid-eval": ["mcp:eval_response", ["rid-eval", "42"]],
		"rid-eval-err": ["mcp:eval_error", ["rid-eval-err", "boom"]],
		"rid-shot": ["mcp:screenshot_response", ["rid-shot", "AAAA", 1, 1, 1, 1]],
		"rid-shot-err": ["mcp:screenshot_error", ["rid-shot-err", "boom"]],
	}
	for rid: String in replies:
		plugin._pending[rid] = {"kind": "eval" if rid.begins_with("rid-eval") else "", "connection": conn}
	for rid: String in replies:
		var reply: Array = replies[rid]
		assert_true(plugin._capture(reply[0], reply[1], 4), "%s from a foreign session is consumed" % reply[0])
		assert_true(plugin._pending.has(rid), "%s from a foreign session must not settle %s" % [reply[0], rid])
	assert_eq(conn.captured.size(), 0, "no reply may reach the client from a foreign session")
	assert_contains(str(log_buf.get_recent(10)), "ignored mcp:eval_response from debugger session 4 (bound 3)")

	for rid: String in replies:
		var reply: Array = replies[rid]
		plugin._capture(reply[0], reply[1], 3)
		assert_false(plugin._pending.has(rid), "%s from the bound session settles %s" % [reply[0], rid])
	assert_eq(conn.captured.size(), replies.size(), "each request gets the bound game's reply")
	assert_eq(conn.captured[0].payload.data.result, 42)
	conn.free()


func test_debugger_plugin_reply_settles_from_the_session_it_was_sent_to() -> void:
	## #1318 review: a request records the session it was sent to. When a
	## second debugger session attaches and takes the binding, the in-flight
	## request still settles from its own session, and the new session cannot
	## settle it.
	var plugin := McpDebuggerPlugin.new(McpLogBuffer.new())
	_mark_game_live(plugin)
	var conn := _StubConnection.new()
	plugin._pending["rid-moved"] = {"kind": "eval", "connection": conn, "session_id": 3}
	plugin._game_session_id = 5
	assert_true(plugin._capture("mcp:eval_response", ["rid-moved", "1"], 5))
	assert_true(plugin._pending.has("rid-moved"), "the newly bound session cannot settle another session's request")
	plugin._capture("mcp:eval_response", ["rid-moved", "7"], 3)
	assert_false(plugin._pending.has("rid-moved"), "the request settles from the session it was sent to")
	assert_eq(conn.captured.size(), 1)
	if conn.captured.size() == 1:
		assert_eq(conn.captured[0].payload.data.result, 7)
	conn.free()


func test_debugger_plugin_unbound_run_still_accepts_any_session() -> void:
	## Before a game is bound there is nothing to compare against: the first
	## attach and held beacons (#891) depend on accepting the first session.
	var game_buf := McpGameLogBuffer.new()
	var plugin := StubSessionPlugin.new(null, game_buf)
	plugin.begin_game_run()
	assert_eq(plugin._game_session_id, -1, "precondition: a spawned run starts unbound")
	plugin._capture("mcp:log_batch", [[["info", "boot"]]], 2)
	assert_eq(game_buf.total_count(), 1, "an unbound run keeps the first game's output")
	plugin._capture("mcp:hello", [], 2)
	assert_true(plugin.is_game_capture_ready(), "the first hello still binds and readies the run")
	assert_eq(plugin._game_session_id, 2)


func test_debugger_plugin_requests_target_only_the_bound_session() -> void:
	## Requests go to get_session(_game_session_id), never to whichever
	## session happens to be active first. With the bound session gone the
	## request fails instead of reaching another game.
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null:
		skip("No SceneTree available")
		return
	var plugin := McpDebuggerPlugin.new()
	_mark_game_live(plugin)
	assert_eq(plugin._game_session(), null, "an unbound plugin has no game session")
	plugin._game_session_id = 4096
	assert_eq(plugin._game_session(), null, "a bound id with no debugger session resolves to nothing")
	var conn := _StubConnection.new()
	plugin._send_eval(tree, "return 1", "rid-bound-gone", conn, 10.0)
	assert_false(plugin._pending.has("rid-bound-gone"), "no request is armed without the bound session")
	assert_eq(conn.captured.size(), 1, "exactly one deferred reply")
	assert_eq(conn.captured[0].payload.error.code, ErrorCodes.EVAL_GAME_NOT_READY)
	plugin._send_take_screenshot(tree, "rid-shot-gone", 640, conn, 8.0)
	assert_false(plugin._pending.has("rid-shot-gone"), "no screenshot is armed without the bound session")
	assert_eq(conn.captured.size(), 2)
	assert_contains(conn.captured[1].payload.error.message, "No active debugger session")
	conn.free()


func test_debugger_plugin_begin_game_run_rotates_run_id() -> void:
	var game_buf := McpGameLogBuffer.new()
	game_buf.append("info", "stale from previous run")
	var plugin := McpDebuggerPlugin.new(null, game_buf)
	plugin.begin_game_run()
	var run_id := game_buf.run_id()
	assert_ne(run_id, "", "begin_game_run should set a run_id")
	assert_eq(game_buf.total_count(), 1, "begin_game_run should preserve prior lines")
	plugin._capture("mcp:hello", [], 0)
	assert_eq(game_buf.run_id(), run_id, "hello should confirm liveness without rotating run identity")


func test_debugger_plugin_readiness_is_scoped_to_current_run() -> void:
	var plugin := StubSessionPlugin.new()
	plugin.begin_game_run()
	plugin._setup_session(11)
	plugin._capture("mcp:hello", [], 11)
	assert_true(plugin.is_game_capture_ready(), "hello for active run should mark capture ready")

	plugin.begin_game_run()
	assert_false(plugin.is_game_capture_ready(), "starting the next run must clear stale readiness")
	plugin._game_ready = true
	assert_false(plugin.is_game_capture_ready(), "raw ready flag without current run token is stale")
	plugin._capture("mcp:hello", [], -1)
	assert_true(plugin.is_game_capture_ready(), "hello without a session still readies active direct-test run")
	plugin.end_game_run()
	assert_false(plugin.is_game_capture_ready(), "stopping the run clears capture readiness")
	plugin._capture("mcp:hello", [], -1)
	assert_false(plugin.is_game_capture_ready(), "late hello after stop must not restore readiness")


func test_debugger_plugin_game_status_tracks_run_lifecycle() -> void:
	var plugin := McpDebuggerPlugin.new()
	var status := plugin.get_game_status()
	assert_eq(status.status, "stopped")
	assert_eq(status.active, false)
	assert_eq(status.ready, false)

	plugin.begin_game_run(42, true)
	status = plugin.get_game_status(plugin._game_run_started_msec)
	assert_eq(status.status, "launching")
	assert_eq(status.run_token, 1)
	assert_eq(status.active, true)
	assert_eq(status.ready, false)
	assert_eq(status.helper_expected, true)
	assert_eq(status.editor_log_cursor, 42)

	plugin._capture("mcp:hello", [], -1)
	status = plugin.get_game_status()
	assert_eq(status.status, "live")
	assert_eq(status.ready, true)

	plugin.begin_game_run(99, true)
	status = plugin.get_game_status(plugin._game_run_started_msec)
	assert_eq(status.status, "launching")
	plugin._game_ready = true
	status = plugin.get_game_status(plugin._game_run_started_msec)
	assert_eq(status.status, "launching", "raw ready flag without the current token is stale")

	var after_window := plugin._game_run_started_msec + int(McpDebuggerPlugin.GAME_READY_WAIT_SEC * 1000.0)
	status = plugin.get_game_status(after_window - 1)
	assert_eq(status.status, "launching", "run stays launching until the wait window is exhausted")
	status = plugin.get_game_status(after_window)
	assert_eq(status.status, "not_live", "wait window boundary is inclusive")
	assert_eq(status.editor_log_cursor, 99)

	plugin.end_game_run()
	status = plugin.get_game_status()
	assert_eq(status.status, "stopped")
	assert_eq(status.active, false)
	assert_eq(status.ready, false)


func test_debugger_plugin_game_status_reports_no_helper_when_not_expected() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin.begin_game_run(7, false)
	var after_window := plugin._game_run_started_msec + int(McpDebuggerPlugin.GAME_READY_WAIT_SEC * 1000.0)
	var status := plugin.get_game_status(after_window)
	assert_eq(status.status, "no_helper")
	assert_eq(status.helper_expected, false)
	assert_eq(status.editor_log_cursor, 7)


func test_debugger_plugin_explain_not_live_includes_run_scoped_editor_errors() -> void:
	var editor_buf := McpEditorLogBuffer.new()
	var cursor := editor_buf.appended_total()
	editor_buf.append("error", "Parse Error: Expected expression", "res://broken.gd", 5, "")
	var plugin := McpDebuggerPlugin.new(null, null, editor_buf)
	plugin.begin_game_run(cursor, true)
	var after_window := plugin._game_run_started_msec + int(McpDebuggerPlugin.EVAL_READY_WAIT_SEC * 1000.0)
	var status := plugin.get_game_status(after_window, McpDebuggerPlugin.EVAL_READY_WAIT_SEC)

	var err := plugin._explain_not_live(status, ErrorCodes.EVAL_GAME_NOT_READY)

	assert_eq(err.error.code, ErrorCodes.EVAL_GAME_NOT_READY)
	assert_contains(err.error.message, "failed to load or crashed")
	assert_contains(err.error.message, "Parse Error: Expected expression")
	assert_contains(err.error.message, "res://broken.gd:5")
	assert_contains(err.error.message, "logs_read(source='editor'")
	assert_eq(err.error.data.recent_errors.size(), 1)
	assert_eq(err.error.data.recent_errors[0].path, "res://broken.gd")
	assert_eq(err.error.data.recent_errors[0].line, 5)
	assert_eq(err.error.data.recent_errors_scope, "run")
	assert_eq(err.error.data.recent_errors_may_predate_run, false)
	assert_eq(err.error.data.game_status.status, "not_live")


func test_debugger_plugin_explain_not_live_without_error_stays_soft() -> void:
	var editor_buf := McpEditorLogBuffer.new()
	var plugin := McpDebuggerPlugin.new(null, null, editor_buf)
	plugin.begin_game_run(editor_buf.appended_total(), true)
	var after_window := plugin._game_run_started_msec + int(McpDebuggerPlugin.GAME_READY_WAIT_SEC * 1000.0)
	var status := plugin.get_game_status(after_window, McpDebuggerPlugin.GAME_READY_WAIT_SEC)

	var err := plugin._explain_not_live(status, ErrorCodes.INTERNAL_ERROR)

	assert_contains(err.error.message, "not responding")
	assert_contains(err.error.message, "reported no load errors")
	assert_false(err.error.message.contains("crashed"), "no correlated error must not claim a crash")
	assert_eq(err.error.data.recent_errors.size(), 0)
	assert_eq(err.error.data.recent_errors_scope, "none")


func test_debugger_plugin_explain_not_live_surfaces_retained_editor_error_softly() -> void:
	var editor_buf := McpEditorLogBuffer.new()
	editor_buf.append("error", "Parse Error: Expected expression", "res://broken_before_run.gd", 9, "")
	var plugin := McpDebuggerPlugin.new(null, null, editor_buf)
	plugin.begin_game_run(editor_buf.appended_total(), true)
	var after_window := plugin._game_run_started_msec + int(McpDebuggerPlugin.GAME_READY_WAIT_SEC * 1000.0)
	var status := plugin.get_game_status(after_window, McpDebuggerPlugin.GAME_READY_WAIT_SEC)

	var err := plugin._explain_not_live(status, ErrorCodes.INTERNAL_ERROR)

	assert_contains(err.error.message, "not responding")
	assert_contains(err.error.message, "may be related")
	assert_contains(err.error.message, "may predate this run")
	assert_contains(err.error.message, "res://broken_before_run.gd:9")
	assert_false(err.error.message.contains("failed to load or crashed"), "retained errors must not claim run causation")
	assert_eq(err.error.data.recent_errors.size(), 1)
	assert_eq(err.error.data.recent_errors[0].path, "res://broken_before_run.gd")
	assert_eq(err.error.data.recent_errors_scope, "retained_recent")
	assert_eq(err.error.data.recent_errors_may_predate_run, true)


func test_debugger_plugin_explain_not_live_ignores_retained_test_errors() -> void:
	var editor_buf := McpEditorLogBuffer.new()
	editor_buf.append("error", "Parse Error: Expected conditional expression", "res://tests/test_runner.gd", 86, "")
	var plugin := McpDebuggerPlugin.new(null, null, editor_buf)
	plugin.begin_game_run(editor_buf.appended_total(), true)
	var after_window := plugin._game_run_started_msec + int(McpDebuggerPlugin.GAME_READY_WAIT_SEC * 1000.0)
	var status := plugin.get_game_status(after_window, McpDebuggerPlugin.GAME_READY_WAIT_SEC)

	var err := plugin._explain_not_live(status, ErrorCodes.INTERNAL_ERROR)

	assert_contains(err.error.message, "reported no load errors")
	assert_eq(err.error.data.recent_errors.size(), 0)
	assert_eq(err.error.data.recent_errors_scope, "none")


func test_debugger_plugin_explain_not_live_preserves_no_helper_guidance() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin.begin_game_run(0, false)
	var after_window := plugin._game_run_started_msec + int(McpDebuggerPlugin.GAME_READY_WAIT_SEC * 1000.0)
	var status := plugin.get_game_status(after_window, McpDebuggerPlugin.GAME_READY_WAIT_SEC)

	var err := plugin._explain_not_live(status, ErrorCodes.INTERNAL_ERROR)

	assert_contains(err.error.message, "_mcp_game_helper")
	assert_contains(err.error.message, "source='viewport'")
	assert_false(err.error.message.contains("failed to load"), "no-helper projects must not be framed as load failures")
	assert_eq(err.error.data.game_status.status, "no_helper")


func test_debugger_plugin_explain_not_live_launching_asks_to_retry() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin.begin_game_run(0, true)
	var status := plugin.get_game_status(plugin._game_run_started_msec, McpDebuggerPlugin.GAME_READY_WAIT_SEC)

	var err := plugin._explain_not_live(status, ErrorCodes.INTERNAL_ERROR)

	assert_contains(err.error.message, "still starting")
	assert_contains(err.error.message, "Retry shortly")
	assert_eq(err.error.data.game_status.status, "launching")


func test_debugger_plugin_explain_not_live_marks_truncated_editor_errors() -> void:
	var editor_buf := McpEditorLogBuffer.new()
	var cursor := 0
	for i in range(McpEditorLogBuffer.MAX_LINES + 2):
		editor_buf.append("error", "Parse Error %d" % i, "res://broken_%d.gd" % i, i + 1, "")
	var plugin := McpDebuggerPlugin.new(null, null, editor_buf)
	plugin.begin_game_run(cursor, true)
	var after_window := plugin._game_run_started_msec + int(McpDebuggerPlugin.GAME_READY_WAIT_SEC * 1000.0)
	var status := plugin.get_game_status(after_window, McpDebuggerPlugin.GAME_READY_WAIT_SEC)

	var err := plugin._explain_not_live(status, ErrorCodes.INTERNAL_ERROR)

	assert_eq(err.error.data.recent_errors_truncated, true)
	assert_contains(err.error.message, "may be truncated")
	assert_eq(err.error.data.recent_errors.size(), 5, "recent errors are capped")


# ----- boot-time debugger breaks (issue #645) -----

func test_debugger_plugin_break_pre_live_reports_status_break() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin.begin_game_run(0, true)
	plugin.note_debug_break(false, "Parser Error: Expected parameter name.")
	var status := plugin.get_game_status(plugin._game_run_started_msec)
	assert_eq(status.status, "break")
	assert_eq(status.helper_live, false)
	assert_eq(status.session_active, true, "a parked game still holds an attached debugger session")
	assert_eq(status["break"].reason, "Parser Error: Expected parameter name.")
	assert_eq(status["break"].pre_live, true)
	assert_eq(status["break"].can_debug, false)


func test_debugger_plugin_break_takes_precedence_over_live() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin.begin_game_run(0, true)
	plugin._capture("mcp:hello", [], -1)
	assert_eq(plugin.get_game_status().status, "live")
	plugin.note_debug_break(true, "Breakpoint")
	var status := plugin.get_game_status()
	assert_eq(status.status, "break", "a frozen game cannot service game tools even after the helper registered")
	assert_eq(status["break"].pre_live, false)
	assert_eq(status["break"].can_debug, true)


func test_debugger_plugin_break_signal_notices_merge_reason() -> void:
	## The session-level breaked signal lands first with no reason text; the
	## ScriptEditorDebugger signal follows with the reason. Both notices must
	## merge into one break instead of the later one resetting state.
	var plugin := McpDebuggerPlugin.new()
	plugin.begin_game_run(0, true)
	plugin.note_debug_break(false, "")
	assert_eq(plugin.get_game_status(plugin._game_run_started_msec).status, "break")
	plugin.note_debug_break(false, "Parser Error: Expected parameter name.")
	var status := plugin.get_game_status(plugin._game_run_started_msec)
	assert_eq(status["break"].reason, "Parser Error: Expected parameter name.")
	assert_eq(status["break"].pre_live, true, "the merged notice must keep the first notice's pre-live scope")


func test_debugger_plugin_break_synthesizes_run_scoped_record() -> void:
	var empty_tree := Tree.new()
	empty_tree.create_item()
	var tracker := McpSurfacedErrorTracker.new(null, null, empty_tree)
	var plugin := McpDebuggerPlugin.new(null, null, null, tracker)
	plugin.begin_game_run(0, true)
	plugin.note_debug_break(false, "Parser Error: Expected parameter name.")
	var frames: Array[Dictionary] = [{"path": "res://smoke_broken.gd", "line": 2, "function": ""}]
	plugin.synthesize_break_error_record(frames)

	var errors_info: Dictionary = plugin.recent_editor_errors_since(0)
	assert_eq(errors_info.scope, "run", "the synthesized break record must be run-scoped")
	assert_eq(errors_info.errors.size(), 1)
	assert_eq(errors_info.errors[0].text, "Parser Error: Expected parameter name.")
	assert_eq(errors_info.errors[0].path, "res://smoke_broken.gd")
	assert_eq(errors_info.errors[0].line, 2)
	assert_eq(errors_info.errors[0].details.frames.size(), 1)

	plugin.synthesize_break_error_record(frames)
	assert_eq(plugin.recent_editor_errors_since(0).errors.size(), 1, "a break synthesizes at most one record")
	empty_tree.free()


func test_debugger_plugin_break_record_without_frames_keeps_reason() -> void:
	var empty_tree := Tree.new()
	empty_tree.create_item()
	var tracker := McpSurfacedErrorTracker.new(null, null, empty_tree)
	var plugin := McpDebuggerPlugin.new(null, null, null, tracker)
	plugin.begin_game_run(0, true)
	plugin.note_debug_break(false, "Parser Error: Expected parameter name.")
	plugin.synthesize_break_error_record([] as Array[Dictionary])
	var errors_info: Dictionary = plugin.recent_editor_errors_since(0)
	assert_eq(errors_info.errors.size(), 1, "a failed stack scrape must still record the break reason")
	assert_eq(errors_info.errors[0].text, "Parser Error: Expected parameter name.")
	assert_eq(errors_info.errors[0].path, "")
	empty_tree.free()


func test_debugger_plugin_post_live_break_does_not_arm_synthesis() -> void:
	var empty_tree := Tree.new()
	empty_tree.create_item()
	var tracker := McpSurfacedErrorTracker.new(null, null, empty_tree)
	var plugin := McpDebuggerPlugin.new(null, null, null, tracker)
	plugin.begin_game_run(0, true)
	plugin._capture("mcp:hello", [], -1)
	plugin.note_debug_break(true, "Breakpoint")
	assert_eq(plugin._break_pre_live, false)
	assert_eq(plugin.recent_editor_errors_since(0).errors.size(), 0, "a resumable post-live break is not a boot failure record")
	empty_tree.free()


func test_debugger_plugin_break_cleared_on_run_end_and_continue() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin.begin_game_run(0, true)
	plugin.note_debug_break(false, "Parser Error: X")
	assert_eq(plugin.get_game_status(plugin._game_run_started_msec).status, "break")
	plugin._on_debugger_session_continued(0)
	assert_eq(plugin.get_game_status(plugin._game_run_started_msec).status, "launching", "continue must clear the break state")

	plugin.note_debug_break(false, "Parser Error: X")
	plugin.end_game_run()
	assert_eq(plugin.get_game_status().status, "stopped")
	assert_eq(plugin._break_active, false)

	plugin.note_debug_break(false, "stale break with no run")
	plugin.begin_game_run(0, true)
	assert_eq(plugin.get_game_status(plugin._game_run_started_msec).status, "launching", "a new run must not inherit stale break state")


func test_debugger_plugin_script_debugger_breaked_relay() -> void:
	## reallydid=false is Godot's "left the break" notification (debug_exit).
	var plugin := McpDebuggerPlugin.new()
	plugin.begin_game_run(0, true)
	plugin._on_script_debugger_breaked(true, false, "Parser Error: Expected parameter name.", true)
	var status := plugin.get_game_status(plugin._game_run_started_msec)
	assert_eq(status.status, "break")
	assert_eq(status["break"].reason, "Parser Error: Expected parameter name.")
	plugin._on_script_debugger_breaked(false, false, "", false)
	assert_eq(plugin.get_game_status(plugin._game_run_started_msec).status, "launching")


func test_debugger_plugin_explain_not_live_break_instructs_stop() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin.begin_game_run(0, true)
	plugin.note_debug_break(false, "Parser Error: Expected parameter name.")
	var status := plugin.get_game_status(plugin._game_run_started_msec)

	var err := plugin._explain_not_live(status, ErrorCodes.INTERNAL_ERROR)

	assert_contains(err.error.message, "frozen at a debugger break")
	assert_contains(err.error.message, "Parser Error: Expected parameter name.")
	assert_contains(err.error.message, "project_manage(op='stop')")
	assert_eq(err.error.data.game_status.status, "break")


func test_debugger_plugin_explain_not_live_post_live_break_suggests_resume() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin.begin_game_run(0, true)
	plugin._capture("mcp:hello", [], -1)
	plugin.note_debug_break(true, "Breakpoint")
	var status := plugin.get_game_status()

	var err := plugin._explain_not_live(status, ErrorCodes.INTERNAL_ERROR)

	assert_contains(err.error.message, "paused at a debugger break")
	assert_contains(err.error.message, "Resume")
	assert_false(err.error.message.contains("cannot become live"), "post-live breaks are resumable, not boot failures")


func test_get_logs_source_editor_includes_synthetic_break_record() -> void:
	## #645: run/game responses point at logs_read(source="editor") for the
	## break record — it must actually be there despite having no Errors-tab
	## row or Logger entry behind it.
	var empty_tree := Tree.new()
	empty_tree.create_item()
	var tracker := McpSurfacedErrorTracker.new(null, null, empty_tree)
	var plugin := McpDebuggerPlugin.new(null, null, null, tracker)
	plugin.begin_game_run(0, true)
	plugin.note_debug_break(false, "Parser Error: Expected parameter name.")
	var frames: Array[Dictionary] = [{"path": "res://smoke_broken.gd", "line": 2, "function": ""}]
	plugin.synthesize_break_error_record(frames)
	var handler := EditorHandler.new(McpLogBuffer.new(), null, plugin, null, null, null, tracker)

	var result := handler.get_logs({"source": "editor", "count": 10, "include_details": true})

	assert_eq(result.data.lines.size(), 1)
	assert_eq(result.data.lines[0].text, "Parser Error: Expected parameter name.")
	assert_eq(result.data.lines[0].path, "res://smoke_broken.gd")
	assert_eq(result.data.lines[0].line, 2)
	assert_eq(result.data.lines[0].details.frames.size(), 1)
	assert_false(result.data.lines[0].has("_debugger_key"), "promotion bookkeeping must not leak into responses")
	assert_false(result.data.lines[0].has("_debugger_synthetic"), "promotion bookkeeping must not leak into responses")
	empty_tree.free()


func test_surfaced_error_tracker_record_synthetic_error_promotes_and_repromotes() -> void:
	var empty_tree := Tree.new()
	empty_tree.create_item()
	var tracker := McpSurfacedErrorTracker.new(null, null, empty_tree)
	var entry := {
		"source": "editor",
		"level": "error",
		"text": "Parser Error: Expected parameter name.",
		"path": "res://smoke_broken.gd",
		"line": 2,
		"function": "",
	}
	tracker.record_synthetic_error(entry)
	assert_eq(tracker.watermark(true).debugger_promoted, 1)
	var captured := tracker.editor_entries_since(0, 0)
	assert_eq(captured.entries.size(), 1)
	assert_eq(captured.entries[0].text, "Parser Error: Expected parameter name.")

	## A forced scan reconciles against the (empty) live tab; the synthetic
	## record must survive it without eviction or double-counting.
	tracker.refresh_debugger_errors(true)
	assert_eq(tracker.watermark(true).debugger_promoted, 1)
	assert_eq(tracker.editor_entries_since(0, 0).entries.size(), 1)

	## The same failure on a later run re-promotes with a fresh sequence, so
	## the new run's cursor still sees it as run-scoped.
	tracker.note_game_run_started(true)
	var cursor := tracker.debugger_promoted_total()
	tracker.record_synthetic_error(entry)
	assert_eq(tracker.watermark(true).debugger_promoted, 2)
	var second_run := tracker.editor_entries_since(0, cursor)
	assert_eq(second_run.entries.size(), 1, "re-recorded break must be visible past the prior run's cursor")
	empty_tree.free()


func test_debugger_plugin_ignores_hello_from_stale_session() -> void:
	var game_buf := McpGameLogBuffer.new()
	var plugin := StubSessionPlugin.new(null, game_buf)
	plugin.begin_game_run()
	var run_id := game_buf.run_id()
	plugin._setup_session(22)
	plugin._capture("mcp:hello", [], 21)
	assert_false(plugin.is_game_capture_ready(), "hello from an old debugger session must not ready current run")
	assert_eq(game_buf.run_id(), run_id, "stale hello must not rotate logs for current run")

	plugin._capture("mcp:hello", [], 22)
	assert_true(plugin.is_game_capture_ready(), "hello from current session should ready capture")
	assert_eq(game_buf.run_id(), run_id, "current hello confirms the existing run identity")


func test_debugger_plugin_manual_run_stop_rearms_next_session() -> void:
	var log_buf := McpLogBuffer.new()
	var tracker := McpSurfacedErrorTracker.new()
	var plugin := McpDebuggerPlugin.new(log_buf, McpGameLogBuffer.new(), McpEditorLogBuffer.new(), tracker)
	plugin._begin_game_run_tracking(10, true, true, true, true, true)
	plugin._game_session_id = 11
	assert_eq(plugin.get_game_status().active, true)
	assert_eq(plugin.get_game_status().run_token, 1)
	assert_eq(log_buf.total_count(), 0, "manual _setup_session arming must stay quiet for reload tests")
	assert_eq(tracker._debugger_scan_active, true, "manual runs should use sticky scanning until stopped")

	plugin._on_debugger_session_stopped(12)
	assert_eq(plugin.get_game_status().active, true, "stale session stop must not end the active run")
	plugin._on_debugger_session_stopped(11)
	assert_eq(plugin.get_game_status().status, "stopped")
	assert_eq(tracker._debugger_scan_active, false)

	plugin._begin_game_run_tracking(20, true, true, true, true, true)
	plugin._game_session_id = 22
	assert_eq(plugin.get_game_status().active, true)
	assert_eq(plugin.get_game_status().run_token, 2)
	assert_eq(plugin.get_game_status().editor_log_cursor, 20)
	assert_eq(tracker._debugger_scan_active, true)


func test_debugger_plugin_mcp_run_self_quit_ends_run() -> void:
	## #642 live smoke: an MCP-started game that exits on its own
	## (get_tree().quit(), crash) emits only the debugger session's stopped
	## signal — no stop op performs the bookkeeping, and game_status stayed
	## "live" until the next run rewrote it.
	var tracker := McpSurfacedErrorTracker.new()
	var plugin := StubSessionPlugin.new(
		McpLogBuffer.new(), McpGameLogBuffer.new(), McpEditorLogBuffer.new(), tracker)
	plugin.begin_game_run(0, true)
	plugin._setup_session(31)
	plugin._capture("mcp:hello", [], 31)
	assert_eq(plugin.get_game_status().active, true)

	plugin._on_debugger_session_stopped(30)
	assert_eq(plugin.get_game_status().active, true,
		"foreign session stop must not end the MCP run")
	plugin._on_debugger_session_stopped(31)
	assert_eq(plugin.get_game_status().status, "stopped",
		"self-quit must end MCP run bookkeeping")
	assert_eq(tracker._debugger_scan_active, false)

	## Pre-attach window: no game session yet, so a foreign session's stop
	## must not cancel a launching MCP run.
	plugin.begin_game_run(0, true)
	assert_eq(plugin.get_game_status().active, true)
	plugin._on_debugger_session_stopped(31)
	assert_eq(plugin.get_game_status().active, true,
		"stop signal before the game session attaches must be ignored for MCP runs")


func test_debugger_plugin_note_editor_play_stopped_ends_run() -> void:
	## Fallback for self-quit when the session stopped signal never fires:
	## the connection's play-state poll reports the playing→stopped edge.
	var plugin := StubSessionPlugin.new(
		McpLogBuffer.new(), McpGameLogBuffer.new(), McpEditorLogBuffer.new(),
		McpSurfacedErrorTracker.new())
	plugin.begin_game_run(0, true)
	plugin._setup_session(51)
	plugin._capture("mcp:hello", [], 51)
	assert_eq(plugin.get_game_status().status, "live")

	plugin.note_editor_play_stopped()
	assert_eq(plugin.get_game_status().status, "stopped",
		"play-state edge must end run bookkeeping for self-quit games")

	plugin.note_editor_play_stopped()
	assert_eq(plugin.get_game_status().status, "stopped",
		"repeat edge with no active run is a no-op")


func test_debugger_plugin_log_batch_no_buffer_is_safe() -> void:
	## Plugin started without a game buffer should silently no-op on
	## log batches rather than crash — defensive for partial init.
	var plugin := McpDebuggerPlugin.new(null, null)
	plugin._capture("mcp:log_batch", [[["info", "x"]]], 0)
	assert_true(true, "No crash when no game buffer is wired")


# ----- GameLogger._log_error arg routing (PR #78 smoke bug) -----

# game_logger is a normal preloaded Logger script on every v4-supported engine.


func test_game_logger_single_arg_push_warning_preserves_user_message() -> void:
	## push_warning("warn-game") → code="warn-game", rationale="". The user's
	## message must survive; before the fix, rationale was the only source and
	## the text was discarded.
	var logger = GameLogger.new()
	logger._log_error("push_warning", "core/variant/variant_utility.cpp", 1034, "warn-game", "", false, 1, [])
	var pending: Array = logger.drain()
	assert_eq(pending.size(), 1)
	assert_eq(pending[0][0], "warn")
	assert_contains(pending[0][1], "warn-game", "User's message text must survive single-arg push_warning")


func test_game_logger_single_arg_push_error_preserves_user_message() -> void:
	var logger = GameLogger.new()
	logger._log_error("push_error", "core/variant/variant_utility.cpp", 1000, "err-game", "", false, 0, [])
	var pending: Array = logger.drain()
	assert_eq(pending.size(), 1)
	assert_eq(pending[0][0], "error")
	assert_contains(pending[0][1], "err-game", "User's message text must survive single-arg push_error")


func test_game_logger_two_arg_push_error_prefers_rationale() -> void:
	## push_error(code, rationale) — rationale wins, code is not surfaced.
	var logger = GameLogger.new()
	logger._log_error("my_func", "res://foo.gd", 42, "ERR_CODE", "detailed reason", false, 0, [])
	var pending: Array = logger.drain()
	assert_eq(pending.size(), 1)
	assert_eq(pending[0][0], "error")
	assert_contains(pending[0][1], "detailed reason", "Rationale should be used when present")
	assert_true(not pending[0][1].contains("ERR_CODE"), "Code should not appear when rationale is present")


func test_game_logger_printerr_routes_to_error_level() -> void:
	## _log_message is the print/printerr channel — sanity-check it still works.
	var logger = GameLogger.new()
	logger._log_message("oops", true)
	logger._log_message("hi", false)
	var pending: Array = logger.drain()
	assert_eq(pending.size(), 2)
	assert_eq(pending[0][0], "error")
	assert_eq(pending[0][1], "oops")
	assert_eq(pending[1][0], "info")
	assert_eq(pending[1][1], "hi")


func test_game_logger_uses_script_backtrace_for_push_error() -> void:
	## push_error from game-side .gd lands with file=variant_utility.cpp;
	## the queued text must report the user's GDScript location (from the
	## first backtrace frame), not the C++ wrapper. Mirrors the
	## editor_logger backtrace-remap test — game_logger went uncovered
	## until the McpLogBacktrace.resolve_error extraction.
	var logger = GameLogger.new()
	var bt := StubBacktrace.new("res://player.gd", 88, "_take_damage")
	logger._log_error(
		"push_error",
		"core/variant/variant_utility.cpp",
		1000,
		"hp went negative",
		"",
		false,
		0,
		[bt],
	)
	var pending: Array = logger.drain()
	assert_eq(pending.size(), 1)
	assert_eq(pending[0][0], "error")
	assert_contains(pending[0][1], "hp went negative")
	assert_contains(pending[0][1], "res://player.gd:88", "Backtrace path:line should land in the formatted text")
	assert_contains(pending[0][1], "_take_damage", "Backtrace function should land in the formatted text")
	assert_true(not pending[0][1].contains("variant_utility.cpp"), "C++ wrapper path should be replaced by the backtrace")
	assert_eq(pending[0].size(), 3, "Runtime log batches carry optional details")
	assert_eq(pending[0][2].source.path, "core/variant/variant_utility.cpp")
	assert_eq(pending[0][2].resolved.path, "res://player.gd")
	assert_eq(pending[0][2].frames[0].line, 88)


func test_game_logger_falls_back_to_original_file_when_no_backtrace() -> void:
	## A two-arg push_error from a real .gd file (rationale-form) reports
	## file=res://foo.gd directly with no backtrace; the formatted loc
	## suffix should still appear so users can navigate to the source.
	var logger = GameLogger.new()
	logger._log_error("my_func", "res://foo.gd", 42, "ERR_CODE", "detailed reason", false, 0, [])
	var pending: Array = logger.drain()
	assert_eq(pending.size(), 1)
	assert_contains(pending[0][1], "res://foo.gd:42", "Fallback path:line should appear when no backtrace is present")


# ----- game_eval -----

func test_game_eval_missing_code_returns_error() -> void:
	var result := _handler.game_eval({})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)


func test_game_eval_without_debugger_plugin_returns_error() -> void:
	## _handler is constructed without a debugger plugin in suite_setup,
	## so game_eval should return INTERNAL_ERROR.
	var result := _handler.game_eval({"code": "return 42"})
	assert_is_error(result, ErrorCodes.INTERNAL_ERROR)


func test_game_eval_silently_drops_unknown_eval_response() -> void:
	## _on_eval_response for an unknown request_id must silently drop
	## without crashing (same pattern as screenshot_error_unknown_request).
	var plugin := McpDebuggerPlugin.new()
	plugin._on_eval_response(["unknown-id", "42"])
	assert_true(true, "No crash when replying to unknown eval request_id")


func test_game_eval_silently_drops_unknown_eval_error() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin._on_eval_error(["unknown-id", "some error"])
	assert_true(true, "No crash when replying to unknown eval request_id")


class Viewport2DReadbackStub extends EditorHandler:
	var next_image: Image
	var transforms: Array[Transform2D] = []
	var update_modes: Array[SubViewport.UpdateMode] = []

	func _read_viewport_2d_image(viewport: SubViewport) -> Image:
		transforms.append(viewport.global_canvas_transform)
		update_modes.append(viewport.render_target_update_mode)
		return next_image


func test_screenshot_viewport_2d_fits_all_four_corners_in_physical_pixels() -> void:
	var rect := Rect2(-19, 7, 45, 120)
	var to_canvas := Transform2D(0.7, Vector2(-1.8, 0.65), -0.2, Vector2(2400, -650))
	var stretch := Transform2D(Vector2(1.85, 0), Vector2(0, 0.75), Vector2(14, -27))
	var texture_size := Vector2(1072, 630)
	for follow_scale: float in [1.0, 1.75]:
		var fitted: Variant = EditorHandler._fit_viewport_2d_rect(rect, to_canvas, stretch, texture_size, follow_scale)
		assert_true(fitted is Transform2D, "Finite rotated/skewed/reflected bounds can be framed")
		if not fitted is Transform2D:
			continue
		var canvas_to_pixels: Transform2D = stretch * fitted * to_canvas
		var viewport_center := texture_size / 2.0
		var corners := PackedVector2Array([
			rect.position, Vector2(rect.end.x, rect.position.y),
			Vector2(rect.position.x, rect.end.y), rect.end,
		])
		var minimum := Vector2.INF
		var maximum := -Vector2.INF
		for corner in corners:
			var physical := viewport_center + (canvas_to_pixels * corner - viewport_center) * follow_scale
			minimum = minimum.min(physical)
			maximum = maximum.max(physical)
		assert_true(((minimum + maximum) / 2.0).is_equal_approx(viewport_center), "Physical bounds center in both axes")
		var fraction := (maximum - minimum) / texture_size
		assert_true(is_equal_approx(maxf(fraction.x, fraction.y), 0.8), "The limiting physical axis fills 80%")
		assert_true(is_equal_approx(fitted.x.x, fitted.y.y), "Framing keeps uniform canvas zoom")
	var singular := Transform2D(Vector2(1, 1), Vector2(2, 2), Vector2.ZERO)
	assert_eq(EditorHandler._fit_viewport_2d_rect(rect, singular, stretch, texture_size), null)
	assert_eq(EditorHandler._fit_viewport_2d_rect(Rect2(), to_canvas, stretch, texture_size), null)
	assert_eq(EditorHandler._fit_viewport_2d_rect(rect, to_canvas, stretch, Vector2.ZERO), null)
	assert_eq(EditorHandler._fit_viewport_2d_rect(rect, Transform2D(0.0, Vector2.INF), stretch, texture_size), null)


func test_screenshot_viewport_2d_restores_canvas_and_redraws_on_empty_image() -> void:
	var root := EditorInterface.get_edited_scene_root()
	var viewport := EditorInterface.get_editor_viewport_2d()
	assert_true(root != null and viewport != null and root.get_viewport() == viewport)
	if root == null or viewport == null or root.get_viewport() != viewport:
		return
	var layer := CanvasLayer.new()
	layer.name = "Screenshot2DLayer"
	layer.transform = Transform2D(0.4, Vector2(1.2, 1.7), 0.0, Vector2(4000, -3600))
	root.add_child(layer, true)
	track(layer)
	var rect := ColorRect.new()
	rect.name = "Target"
	rect.size = Vector2(128, 76)
	rect.position = Vector2(42, 18)
	rect.rotation = -0.6
	layer.add_child(rect)
	var expected_path := McpScenePath.from_node(rect, root)
	var shorthand_path := String(root.get_path_to(rect))
	var handler := Viewport2DReadbackStub.new(McpLogBuffer.new())
	handler.next_image = Image.create_empty(8, 4, false, Image.FORMAT_RGBA8)

	var original_transform := viewport.global_canvas_transform
	var original_update := viewport.render_target_update_mode
	var before := Transform2D(0.25, Vector2(0.23, 0.56), 0.1, Vector2(24, 61))
	viewport.global_canvas_transform = before
	viewport.render_target_update_mode = SubViewport.UPDATE_DISABLED
	var draws: Array[Transform2D] = []
	var observe_draw := func() -> void: draws.append(viewport.global_canvas_transform)
	RenderingServer.frame_pre_draw.connect(observe_draw)

	var current := handler.take_screenshot({"source": "viewport_2d"})
	var framed := handler.take_screenshot({"source": "viewport_2d", "view_target": shorthand_path})
	var after_success := viewport.global_canvas_transform
	var success_update := viewport.render_target_update_mode
	handler.next_image = null
	var missing := handler.take_screenshot({"source": "viewport_2d", "view_target": expected_path})
	var after_null := viewport.global_canvas_transform
	var null_update := viewport.render_target_update_mode
	handler.next_image = Image.new()
	var empty := handler.take_screenshot({"source": "viewport_2d", "view_target": expected_path})
	var after_empty := viewport.global_canvas_transform
	var empty_update := viewport.render_target_update_mode

	RenderingServer.frame_pre_draw.disconnect(observe_draw)
	viewport.global_canvas_transform = original_transform
	viewport.render_target_update_mode = original_update
	RenderingServer.force_draw(false)

	assert_eq(current.get("data", {}).get("width"), 8)
	assert_false(current.get("data", {}).has("view_target"))
	assert_eq(framed.get("data", {}).get("view_target"), expected_path)
	assert_eq(framed.get("data", {}).get("view_target_count"), 1)
	assert_is_error(missing, ErrorCodes.EDITOR_NOT_READY)
	assert_is_error(empty, ErrorCodes.EDITOR_NOT_READY)
	if missing.has("error") and empty.has("error"):
		assert_eq(missing.error.data.sub_code, ErrorCodes.SUB_EDITOR_VIEWPORT_EMPTY)
		assert_eq(empty.error.data.sub_code, ErrorCodes.SUB_EDITOR_VIEWPORT_EMPTY)
	assert_eq(after_success, before)
	assert_eq(after_null, before)
	assert_eq(after_empty, before)
	assert_eq(success_update, SubViewport.UPDATE_DISABLED)
	assert_eq(null_update, SubViewport.UPDATE_DISABLED)
	assert_eq(empty_update, SubViewport.UPDATE_DISABLED)
	assert_eq(handler.update_modes, [SubViewport.UPDATE_DISABLED, SubViewport.UPDATE_ALWAYS,
		SubViewport.UPDATE_ALWAYS, SubViewport.UPDATE_ALWAYS])
	assert_eq(handler.transforms.size(), 4)
	if handler.transforms.size() == 4:
		assert_ne(handler.transforms[1], before)
		assert_eq(draws, [before, handler.transforms[1], before, handler.transforms[2], before, handler.transforms[3], before],
			"Every framed draw restores the prior view with a second draw")


func test_screenshot_viewport_2d_refuses_invalid_targets_without_drawing() -> void:
	var root := EditorInterface.get_edited_scene_root()
	assert_true(root != null)
	if root == null:
		return
	var fixture := Node.new()
	fixture.name = "Screenshot2DRefusals"
	root.add_child(fixture, true)
	track(fixture)
	var nested := SubViewport.new()
	nested.name = "Nested"
	fixture.add_child(nested)
	var nested_rect := ColorRect.new()
	nested_rect.size = Vector2(32, 32)
	nested.add_child(nested_rect, true)
	var layer := CanvasLayer.new()
	layer.name = "Redirected"
	layer.custom_viewport = nested
	fixture.add_child(layer)
	var redirected_rect := ColorRect.new()
	redirected_rect.size = Vector2(32, 32)
	layer.add_child(redirected_rect, true)
	var hidden := ColorRect.new()
	hidden.hide()
	hidden.size = Vector2(32, 32)
	fixture.add_child(hidden, true)
	var empty := ColorRect.new()
	fixture.add_child(empty, true)
	var sprite := Sprite2D.new()
	fixture.add_child(sprite, true)

	var handler := Viewport2DReadbackStub.new(McpLogBuffer.new())
	var cases := [
		["bad,other", ErrorCodes.VALUE_OUT_OF_RANGE, "exactly one"],
		["..", ErrorCodes.NODE_NOT_FOUND, "edited scene"],
		["/Invalid/Target", ErrorCodes.NODE_NOT_FOUND, "not found"],
		[McpScenePath.from_node(fixture, root), ErrorCodes.WRONG_TYPE, "must be a Control"],
		[McpScenePath.from_node(sprite, root), ErrorCodes.WRONG_TYPE, "with a texture"],
		[McpScenePath.from_node(hidden, root), ErrorCodes.VALUE_OUT_OF_RANGE, "hidden"],
		[McpScenePath.from_node(empty, root), ErrorCodes.VALUE_OUT_OF_RANGE, "finite nondegenerate"],
		[McpScenePath.from_node(nested_rect, root), ErrorCodes.VALUE_OUT_OF_RANGE, "different render viewport"],
		[McpScenePath.from_node(redirected_rect, root), ErrorCodes.VALUE_OUT_OF_RANGE, "different render viewport"],
	]
	for spec in cases:
		var result := handler.take_screenshot({"source": "viewport_2d", "view_target": spec[0]})
		assert_is_error(result, spec[1])
		if result.has("error"):
			assert_contains(result.error.message, spec[2])
	for field in ["coverage", "elevation", "azimuth", "fov"]:
		var invalid := handler.take_screenshot({"source": "viewport_2d", field: true if field == "coverage" else 20.0})
		assert_is_error(invalid, ErrorCodes.INVALID_PARAMS)
	assert_eq(handler.transforms.size(), 0)
