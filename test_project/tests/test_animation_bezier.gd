@tool
extends McpTestSuite

const AnimationHandler := preload("res://addons/godot_ai/handlers/animation_handler.gd")
const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const DOOR_PATH := "Door:rotation_degrees:y"

var _handler: AnimationHandler
var _undo_redo: EditorUndoRedoManager
var _scene_root: Node
var _player: AnimationPlayer
var _player_path: String
var _door: MeshInstance3D
var _clip: Animation
var _named_clip: Animation


func suite_name() -> String:
	return "animation_bezier"


func suite_setup(ctx: Dictionary) -> void:
	_scene_root = EditorInterface.get_edited_scene_root()
	if _scene_root == null:
		skip_suite("Open an edited scene to run Bézier track tests")
		return
	_undo_redo = ctx.get("undo_redo")
	_handler = AnimationHandler.new(_undo_redo)


func setup() -> void:
	var fixture := Node3D.new()
	fixture.name = "BezierTestFixture"
	track(fixture)
	_scene_root.add_child(fixture, true)
	fixture.owner = _scene_root
	var rig := Node3D.new()
	rig.name = "Rig"
	fixture.add_child(rig)
	rig.owner = _scene_root
	_door = MeshInstance3D.new()
	_door.name = "Door"
	_door.material_override = StandardMaterial3D.new()
	rig.add_child(_door)
	_door.owner = _scene_root
	_player = AnimationPlayer.new()
	_player.name = "Animator"
	fixture.add_child(_player)
	_player.owner = _scene_root
	_player.root_node = NodePath("../Rig")
	_player_path = McpScenePath.from_node(_player, _scene_root)
	_clip = _add_clip("")
	_named_clip = _add_clip("doors")


func _add_clip(library_name: String) -> Animation:
	var lib := AnimationLibrary.new()
	var clip := Animation.new()
	clip.length = 1.0
	lib.add_animation("Swing", clip)
	_player.add_animation_library(library_name, lib)
	return clip


func _params(keyframes: Variant, path: String = DOOR_PATH, name: String = "Swing") -> Dictionary:
	return {"player_path": _player_path, "animation_name": name, "track_path": path, "keyframes": keyframes}


func test_named_library_and_live_door_easing_with_native_readback() -> void:
	var keys := [
		{"time": 1, "value": 90, "in_handle": [-1.0 / 3, 0]},
		{"time": 0, "value": 0, "out_handle": [1.0 / 3, 0]},
	]
	var params := _params(keys, DOOR_PATH, "doors/Swing")
	var result := _handler.add_bezier_track(params)
	assert_has_key(result, "data")
	if not result.has("data"):
		return
	assert_eq(result.data.track_type, "bezier")
	assert_eq(result.data.keyframe_count, 2)
	assert_true(result.data.undoable)
	assert_eq(_clip.get_track_count(), 0)
	assert_eq(_named_clip.track_get_type(0), Animation.TYPE_BEZIER)
	assert_eq(_named_clip.track_get_path(0), NodePath(DOOR_PATH))
	assert_true(absf(_named_clip.bezier_track_interpolate(0, 0.25) - 14.0625) < 0.04)
	assert_true(absf(_named_clip.bezier_track_interpolate(0, 0.75) - 75.9375) < 0.04)
	_player.play("doors/Swing")
	_player.seek(0.25, true)
	assert_true(absf(_door.rotation_degrees.y - 14.0625) < 0.04)
	_player.seek(0.75, true)
	assert_true(absf(_door.rotation_degrees.y - 75.9375) < 0.04)
	_player.stop()

	var inspected := _handler.get_animation({"player_path": _player_path, "animation_name": "doors/Swing"})
	assert_has_key(inspected, "data")
	if inspected.has("data"):
		var key: Dictionary = inspected.data.tracks[0].keys[0]
		assert_eq(key.scalar_value, 0.0)
		assert_eq(key.transition, 1.0)
		assert_eq(key.in_handle, [0.0, 0.0])
		assert_eq(key.value, [0.0, 0.0, 0.0, key.out_handle[0], 0.0])
		assert_true(absf(key.out_handle[0] - 1.0 / 3) < 0.00001)


func test_accepts_nested_and_dynamic_writable_scalar_properties() -> void:
	var nested := _handler.add_bezier_track(_params(
		[{"time": 2.0, "value": 0.33}], "Door:material_override:roughness"
	))
	assert_has_key(nested, "data")
	if nested.has("data"):
		assert_eq(nested.data.track_path, "Door:material_override:roughness")
		assert_eq(_clip.track_get_key_time(0, 0), 2.0)
		assert_eq(_clip.bezier_track_get_key_in_handle(0, 0), Vector2.ZERO)
		assert_eq(_clip.bezier_track_get_key_out_handle(0, 0), Vector2.ZERO)
		assert_eq(_clip.length, 1.0)
	_door.set_meta("amount", 0.25)
	var dynamic_property := _handler.add_bezier_track(_params(
		[{"time": 0.0, "value": 0.5}], "Door:metadata/amount"
	))
	assert_has_key(dynamic_property, "data")
	if dynamic_property.has("data"):
		assert_eq(_clip.track_get_path(1), NodePath("Door:metadata/amount"))


func test_nested_node_property_requires_a_writable_leaf() -> void:
	var timer := Timer.new()
	timer.name = "OwnerTimer"
	_door.get_parent().add_child(timer)
	timer.owner = _scene_root
	var child := Node.new()
	child.name = "Target"
	timer.add_child(child)
	child.owner = timer
	var keys := [{"time": 0.0, "value": 1.0}, {"time": 1.0, "value": 3.0}]
	var path_prefix := "OwnerTimer/Target:owner:"

	var read_only := _handler.add_bezier_track(_params(keys, path_prefix + "time_left"))
	assert_is_error(read_only, ErrorCodes.VALUE_OUT_OF_RANGE)
	if read_only.has("error"):
		assert_contains(read_only.error.message, "read-only property 'time_left' on Timer")
	assert_eq(_clip.get_track_count(), 0)

	var writable := _handler.add_bezier_track(_params(keys, path_prefix + "wait_time"))
	assert_has_key(writable, "data")
	if not writable.has("data"):
		return
	assert_eq(writable.data.track_path, path_prefix + "wait_time")
	var alias := _handler.add_bezier_track(_params(keys, "OwnerTimer:wait_time"))
	assert_is_error(alias, ErrorCodes.INVALID_PARAMS)
	assert_eq(_clip.get_track_count(), 1)
	_player.play("Swing")
	_player.seek(0.5, true)
	assert_true(absf(timer.wait_time - 2.0) < 0.01, "the native mixer should update the indirect Timer")
	assert_eq(child.owner, timer)
	_player.stop()


func test_refuses_read_only_writeback_and_indirect_offscene_nodes() -> void:
	var timer := Timer.new()
	_door.add_child(timer)
	timer.owner = _scene_root
	var links := {"timer": timer}
	links.make_read_only()
	_door.set_meta("links", links)
	var keys := [{"time": 0.0, "value": 2.0}]
	var read_only := _handler.add_bezier_track(_params(keys, "Door:metadata/links:timer:wait_time"))
	assert_is_error(read_only, ErrorCodes.VALUE_OUT_OF_RANGE)
	if read_only.has("error"):
		assert_contains(read_only.error.message, "container entry")
	assert_eq(timer.wait_time, 1.0)

	var outside := Timer.new()
	track(outside)
	_door.set_meta("outside", outside)
	var offscene := _handler.add_bezier_track(_params(keys, "Door:metadata/outside:wait_time"))
	assert_is_error(offscene, ErrorCodes.VALUE_OUT_OF_RANGE)
	if offscene.has("error"):
		assert_contains(offscene.error.message, "outside the edited scene")
	assert_eq(_clip.get_track_count(), 0)


func test_refuses_non_scalar_unresolved_absolute_and_read_only_targets() -> void:
	var keyframes := [{"time": 0, "value": 1.0}]
	for path in [
		"Missing:rotation_degrees:y", "Door:rotation_degrees", "Door:rotation_degrees:w",
		"Door:visible", "Door:", "Door::rotation_degrees:y", "/root/Outside:foo",
	]:
		assert_is_error(_handler.add_bezier_track(_params(keyframes, path)), "", path)
	var read_only := _handler.add_bezier_track(_params(keyframes, "../Animator:current_animation_position"))
	assert_is_error(read_only, ErrorCodes.VALUE_OUT_OF_RANGE)
	if read_only.has("error"):
		assert_contains(read_only.error.message, "read-only")
	_player.root_node = NodePath("../UnknownRoot")
	assert_is_error(_handler.add_bezier_track(_params(keyframes)), ErrorCodes.NODE_NOT_FOUND)
	assert_eq(_clip.get_track_count(), 0)


func test_refuses_invalid_numeric_keys_handles_and_native_time_collisions() -> void:
	var invalid_keys := [
		{"time": -1.0, "value": 1.0},
		{"time": true, "value": 1.0},
		{"time": INF, "value": 1.0},
		{"time": 0.0, "value": "1"},
		{"time": 0.0, "value": NAN},
		{"time": 0.0, "value": 1.0, "in_handle": [0.1, 0.0]},
		{"time": 0.0, "value": 1.0, "out_handle": [-0.1, 0.0]},
		{"time": 0.0, "value": 1.0, "out_handle": [0.0]},
		{"time": 0.0, "value": 1.0, "out_handle": "0,0"},
		{"time": 0.0, "value": 1.0, "transition": 1},
	]
	if not OS.has_feature("double"):
		invalid_keys.append_array([
			{"time": 1e40, "value": 1.0},
			{"time": 0.0, "value": 1e40},
			{"time": 0.0, "value": 1.0, "in_handle": [0.0, 1e40]},
		])
	for key in invalid_keys:
		assert_is_error(_handler.add_bezier_track(_params([key])), ErrorCodes.VALUE_OUT_OF_RANGE, str(key))
	assert_is_error(_handler.add_bezier_track(_params([{"time": 0}])), ErrorCodes.MISSING_REQUIRED_PARAM)
	assert_is_error(_handler.add_bezier_track(_params([])), ErrorCodes.WRONG_TYPE)
	for conflicting_time in [1.0, 1.000001]:
		var result := _handler.add_bezier_track(_params(
			[{"time": conflicting_time, "value": 2}, {"time": 1.0, "value": 1}]
		))
		assert_is_error(result, ErrorCodes.VALUE_OUT_OF_RANGE)
		if result.has("error"):
			assert_contains(result.error.message, "conflicts")
	assert_eq(_clip.get_track_count(), 0)


func test_refuses_control_points_that_overflow_native_segments() -> void:
	var large := 1e308 if OS.has_feature("double") else 3e38
	for keys in [
		[{"time": 0, "value": large, "out_handle": [0.3, large]}, {"time": 1, "value": 0.0}],
		[{"time": 0, "value": 0.0}, {"time": 1, "value": -large, "in_handle": [-0.3, -large]}],
	]:
		var result := _handler.add_bezier_track(_params(keys))
		assert_is_error(result, ErrorCodes.VALUE_OUT_OF_RANGE)
		if result.has("error"):
			assert_contains(result.error.message, "plus the key value")
	assert_eq(_clip.get_track_count(), 0)


func test_duplicate_target_is_refused_for_a_distinct_curve_or_node_alias() -> void:
	var params := _params([{"time": 0.0, "value": 10.0}])
	params["_dispatcher_metadata"] = true
	assert_has_key(_handler.add_bezier_track(params), "data")
	params.track_path = "./" + DOOR_PATH
	params.keyframes = [{"time": 0.0, "value": -5.0}]
	assert_is_error(_handler.add_bezier_track(params), ErrorCodes.INVALID_PARAMS)
	assert_eq(_clip.get_track_count(), 1)
	assert_eq(_clip.bezier_track_get_key_value(0, 0), 10.0)


func test_undo_preserves_manual_curve_and_redo_skips_occupied_target() -> void:
	var params := _params([{"time": 0.0, "value": 10.0}])
	assert_has_key(_handler.add_bezier_track(params), "data")
	var later := _clip.add_track(Animation.TYPE_BEZIER, 0)
	_clip.track_set_path(later, NodePath(DOOR_PATH))
	_clip.bezier_track_insert_key(later, 0.0, -10.0)
	var history := _undo_redo.get_history_undo_redo(_undo_redo.get_object_history_id(_scene_root))
	assert_true(history.undo())
	assert_eq(_clip.get_track_count(), 1)
	assert_eq(_clip.bezier_track_get_key_value(0, 0), -10.0)
	assert_true(history.redo())
	assert_eq(_clip.get_track_count(), 1)
	assert_eq(_clip.bezier_track_get_key_value(0, 0), -10.0)
