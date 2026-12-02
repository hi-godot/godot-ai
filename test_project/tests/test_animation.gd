@tool
extends McpTestSuite

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")

const AnimationHandler := preload("res://addons/godot_ai/handlers/animation_handler.gd")
const AnimationValues := preload("res://addons/godot_ai/handlers/animation_values.gd")
const TypedTargetFixture := preload("res://tests/mcp_animation_typed_target.gd")
const AUDIO_SAMPLE := "res://tests/fixtures/import_settings.wav"

## Tests for AnimationHandler — AnimationPlayer authoring.
##
## NOTE: GDScript tests must not call save_scene, scene_create, scene_open,
## quit_editor, or reload_plugin (see CLAUDE.md Known Issues).

var _handler: AnimationHandler
var _undo_redo: EditorUndoRedoManager
var _second_audio_asset := ""


class ReadOnlyTrackMaterial extends StandardMaterial3D:
	var dynamic_weight: Variant = 0.25
	var step_count := 0
	var tile := Vector2i.ZERO
	var cell := Vector3i.ZERO
	var region := Vector4i.ZERO
	@export_file var source_file := ""

	func _validate_property(property: Dictionary) -> void:
		if property.name == "albedo_color":
			property.usage |= PROPERTY_USAGE_READ_ONLY


## A Node whose script variable shares a name with a Resource identity
## property; only Resource owners refuse those names.
class NodeWithResourceName extends Node3D:
	var resource_name := 0.0
	var linked: Node
	var slots := {}


func suite_name() -> String:
	return "animation"


func suite_setup(ctx: Dictionary) -> void:
	_undo_redo = ctx.get("undo_redo")
	_handler = AnimationHandler.new(_undo_redo)


func suite_teardown() -> void:
	if not _second_audio_asset.is_empty() and FileAccess.file_exists(_second_audio_asset):
		var error := DirAccess.remove_absolute(_second_audio_asset)
		if error != OK:
			push_warning("MCP animation test cleanup failed for %s: %s" % [_second_audio_asset, error_string(error)])


# ─── Helpers ──────────────────────────────────────────────────────────────────

## Add an AnimationPlayer to the scene root and return its path.
## Caller is responsible for removing the node in teardown.
##
## Adds the node directly (not via `_handler.create_player`) so the fixture
## doesn't push a setup action onto the undo stack — keeping the test's
## `editor_undo` calls focused on the one action under test. Mirrors the
## `_add_mesh_instance` pattern in `test_resource.gd`.
func _add_player(player_name: String = "TestAnimPlayer") -> String:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		return ""
	var player := AnimationPlayer.new()
	player.name = player_name
	player.add_animation_library("", AnimationLibrary.new())
	scene_root.add_child(player)
	player.set_owner(scene_root)
	return "/" + scene_root.name + "/" + player_name


func _remove_node(path: String) -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		return
	var node := McpScenePath.resolve(path, scene_root)
	if node != null:
		node.get_parent().remove_child(node)
		node.queue_free()


# ─── animation_player_create ──────────────────────────────────────────────────

func test_player_create_returns_path() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var result := _handler.create_player({
		"parent_path": "/" + scene_root.name,
		"name": "TestPlayerCreate",
	})
	assert_has_key(result, "data")
	assert_true(result.data.path.ends_with("TestPlayerCreate"))
	assert_true(result.data.undoable)
	_remove_node(result.data.path)


func test_player_create_attaches_default_library() -> void:
	var path := _add_player("TestPlayerLib")
	if path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(path, scene_root) as AnimationPlayer
	assert_true(player != null, "Node should exist")
	assert_true(player.has_animation_library(""), "Default library should be attached")
	_remove_node(path)


func test_player_create_missing_parent() -> void:
	var result := _handler.create_player({"parent_path": "/DoesNotExist"})
	assert_is_error(result)
	assert_contains(result.error.message, "not found")


func test_player_create_is_undoable() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var before_count := scene_root.get_child_count()
	var result := _handler.create_player({
		"parent_path": "/" + scene_root.name,
		"name": "TestPlayerUndo",
	})
	assert_has_key(result, "data")
	assert_eq(scene_root.get_child_count(), before_count + 1)
	assert_true(editor_undo(_undo_redo), "undo should succeed")
	assert_eq(scene_root.get_child_count(), before_count, "Undo should remove the player")


# ─── animation_create ─────────────────────────────────────────────────────────

func test_animation_create_basic() -> void:
	var player_path := _add_player("TestAnimCreate")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.create_animation({
		"player_path": player_path,
		"name": "idle",
		"length": 2.0,
	})
	assert_has_key(result, "data")
	assert_eq(result.data.name, "idle")
	assert_eq(result.data.length, 2.0)
	assert_eq(result.data.loop_mode, "none")
	assert_true(result.data.undoable)
	_remove_node(player_path)


func test_animation_create_with_loop_mode() -> void:
	var player_path := _add_player("TestAnimLoop")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.create_animation({
		"player_path": player_path,
		"name": "pulse",
		"length": 0.5,
		"loop_mode": "pingpong",
	})
	assert_has_key(result, "data")
	assert_eq(result.data.loop_mode, "pingpong")

	# Verify actual Animation resource was created with correct settings.
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	assert_true(player.has_animation("pulse"))
	var anim: Animation = player.get_animation("pulse")
	assert_eq(anim.length, 0.5)
	assert_eq(anim.loop_mode, Animation.LOOP_PINGPONG)
	_remove_node(player_path)


func test_animation_create_rejects_duplicate_name() -> void:
	var player_path := _add_player("TestAnimDup")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "walk", "length": 1.0})
	var result := _handler.create_animation({"player_path": player_path, "name": "walk", "length": 1.0})
	assert_is_error(result)
	assert_contains(result.error.message, "already exists")
	_remove_node(player_path)


func test_animation_create_rejects_invalid_loop_mode() -> void:
	var player_path := _add_player("TestAnimBadLoop")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.create_animation({
		"player_path": player_path,
		"name": "test",
		"length": 1.0,
		"loop_mode": "bogus",
	})
	assert_is_error(result, ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_contains(result.error.message, "loop_mode")
	_remove_node(player_path)


func test_animation_create_is_undoable() -> void:
	var player_path := _add_player("TestAnimUndoCreate")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer

	_handler.create_animation({"player_path": player_path, "name": "fade", "length": 0.3})
	assert_true(player.has_animation("fade"), "Animation should exist after create")
	assert_true(editor_undo(_undo_redo), "undo should succeed")
	assert_true(not player.has_animation("fade"), "Undo should remove animation")
	assert_true(editor_redo(_undo_redo), "redo should succeed")
	assert_true(player.has_animation("fade"), "Redo should restore animation")
	_remove_node(player_path)


# ─── animation_add_property_track ────────────────────────────────────────────

func test_add_property_track_basic() -> void:
	var player_path := _add_player("TestPropTrack")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "anim", "length": 1.0})

	# Scene root is Node3D — use .:position (a real Vector3 property) rather
	# than .:modulate which doesn't exist on Node3D.
	var result := _handler.add_property_track({
		"player_path": player_path,
		"animation_name": "anim",
		"track_path": ".:position",
		"keyframes": [
			{"time": 0.0, "value": {"x": 0.0, "y": 0.0, "z": 0.0}},
			{"time": 1.0, "value": {"x": 1.0, "y": 0.0, "z": 0.0}},
		],
	})
	assert_has_key(result, "data")
	assert_eq(result.data.keyframe_count, 2)
	assert_true(result.data.undoable)

	# Verify track was actually added to the Animation.
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	var anim: Animation = player.get_animation("anim")
	assert_eq(anim.get_track_count(), 1)
	_remove_node(player_path)


func test_add_property_track_requires_colon_in_path() -> void:
	var player_path := _add_player("TestPropTrackNoColon")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "anim", "length": 1.0})
	var result := _handler.add_property_track({
		"player_path": player_path,
		"animation_name": "anim",
		"track_path": "Panel",
		"keyframes": [{"time": 0.0, "value": 1.0}],
	})
	assert_is_error(result)
	assert_contains(result.error.message, "':property'")
	_remove_node(player_path)


func test_add_property_track_is_undoable() -> void:
	var player_path := _add_player("TestPropTrackUndo")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "anim", "length": 1.0})
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	var anim: Animation = player.get_animation("anim")

	# Scene root is Node3D — use .:visible (a real bool property) rather than
	# the previous .:modulate which only worked because coercion used to silently
	# fall through when the property didn't exist.
	_handler.add_property_track({
		"player_path": player_path,
		"animation_name": "anim",
		"track_path": ".:visible",
		"keyframes": [{"time": 0.0, "value": true}, {"time": 1.0, "value": false}],
	})
	assert_eq(anim.get_track_count(), 1)
	assert_true(editor_undo(_undo_redo), "undo should succeed")
	assert_eq(anim.get_track_count(), 0, "Undo should remove the track")
	_remove_node(player_path)


func test_add_property_track_rejects_missing_property() -> void:
	# Scene root is Node3D — .modulate doesn't exist. Previously coercion
	# passed through silently; now it errors.
	var player_path := _add_player("TestMissingProp")
	if player_path.is_empty():
		skip("No scene root — is a scene open?")
		return
	_handler.create_animation({"player_path": player_path, "name": "anim", "length": 1.0})
	var result := _handler.add_property_track({
		"player_path": player_path,
		"animation_name": "anim",
		"track_path": ".:modulate",
		"keyframes": [{"time": 0.0, "value": {"r": 1.0, "g": 0.0, "b": 0.0}}],
	})
	assert_is_error(result, ErrorCodes.INVALID_PARAMS)
	assert_contains(result.error.message, "not found")
	_remove_node(player_path)


func test_add_property_track_undo_survives_interleaving() -> void:
	# Stress-tests the find_track-at-undo-time pattern: if another track lands
	# between do and undo, the undo must still remove the CORRECT track — not
	# whatever happens to sit at the originally captured index.
	var player_path := _add_player("TestInterleavedUndo")
	if player_path.is_empty():
		skip("No scene root — is a scene open?")
		return
	_handler.create_animation({"player_path": player_path, "name": "anim", "length": 1.0})
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	var anim: Animation = player.get_animation("anim")

	# Add track A on .:position.
	_handler.add_property_track({
		"player_path": player_path,
		"animation_name": "anim",
		"track_path": ".:position",
		"keyframes": [{"time": 0.0, "value": {"x": 0.0, "y": 0.0, "z": 0.0}}],
	})
	assert_eq(anim.get_track_count(), 1, "After track A")

	# Add track B on .:scale (interleaves track A's history).
	_handler.add_property_track({
		"player_path": player_path,
		"animation_name": "anim",
		"track_path": ".:scale",
		"keyframes": [{"time": 0.0, "value": {"x": 1.0, "y": 1.0, "z": 1.0}}],
	})
	assert_eq(anim.get_track_count(), 2, "After track B")

	# Undo B — should remove scale, leaving position.
	assert_true(editor_undo(_undo_redo), "undo should succeed")
	assert_eq(anim.get_track_count(), 1, "Undo B leaves one track")
	assert_eq(anim.track_get_path(0), NodePath(".:position"), "Remaining track is position, not scale")

	# Undo A — should remove position.
	assert_true(editor_undo(_undo_redo), "undo should succeed")
	assert_eq(anim.get_track_count(), 0, "Undo A leaves no tracks")

	_remove_node(player_path)


func test_add_method_track_rejects_bad_args() -> void:
	# args must be an Array if provided — not a string, not a null.
	var player_path := _add_player("TestBadArgs")
	if player_path.is_empty():
		skip("No scene root — is a scene open?")
		return
	_handler.create_animation({"player_path": player_path, "name": "anim", "length": 1.0})
	var result := _handler.add_method_track({
		"player_path": player_path,
		"animation_name": "anim",
		"target_node_path": ".",
		"keyframes": [{"time": 0.0, "method": "queue_free", "args": "not an array"}],
	})
	assert_is_error(result)
	assert_contains(result.error.message, "args")
	_remove_node(player_path)


func test_add_method_track_rejects_empty_method() -> void:
	var player_path := _add_player("TestEmptyMethod")
	if player_path.is_empty():
		skip("No scene root — is a scene open?")
		return
	_handler.create_animation({"player_path": player_path, "name": "anim", "length": 1.0})
	var result := _handler.add_method_track({
		"player_path": player_path,
		"animation_name": "anim",
		"target_node_path": ".",
		"keyframes": [{"time": 0.0, "method": ""}],
	})
	assert_is_error(result)
	_remove_node(player_path)


func test_add_property_track_transition_named() -> void:
	var player_path := _add_player("TestTransNamed")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "anim", "length": 1.0})
	var result := _handler.add_property_track({
		"player_path": player_path,
		"animation_name": "anim",
		"track_path": ".:position",
		"keyframes": [
			{"time": 0.0, "value": {"x": 0.0, "y": 0.0, "z": 0.0}, "transition": "ease_out"},
			{"time": 1.0, "value": {"x": 100.0, "y": 0.0, "z": 0.0}, "transition": "ease_out"},
		],
	})
	assert_has_key(result, "data")
	# Named transition should not cause an error.
	assert_true(result.data.undoable)
	_remove_node(player_path)


func test_add_property_track_coerces_vector3_dict() -> void:
	# Exercises _coerce_value_for_track against a real Node3D property.
	# Scene root is Node3D, so `.position` is a Vector3.
	var player_path := _add_player("TestCoerceVec3")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "anim", "length": 1.0})
	_handler.add_property_track({
		"player_path": player_path,
		"animation_name": "anim",
		"track_path": ".:position",
		"keyframes": [
			{"time": 0.0, "value": {"x": 0.0, "y": 0.0, "z": 0.0}},
			{"time": 1.0, "value": {"x": 1.0, "y": 2.0, "z": 3.0}},
		],
	})
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	var anim: Animation = player.get_animation("anim")
	var k0 = anim.track_get_key_value(0, 0)
	var k1 = anim.track_get_key_value(0, 1)
	assert_true(k0 is Vector3, "keyframe 0 should be coerced to Vector3")
	assert_true(k1 is Vector3, "keyframe 1 should be coerced to Vector3")
	assert_eq(k1.x, 1.0)
	assert_eq(k1.y, 2.0)
	assert_eq(k1.z, 3.0)
	_remove_node(player_path)


func test_add_property_track_accepts_vector_subpath() -> void:
	# Godot-native NodePath subpath form (`position:y`) must resolve to the
	# `y` float component, not error as "Property 'y' not found".
	var player_path := _add_player("TestSubpathVec")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "bob", "length": 1.0})
	var result := _handler.add_property_track({
		"player_path": player_path,
		"animation_name": "bob",
		"track_path": ".:position:y",
		"keyframes": [
			{"time": 0.0, "value": 0.0},
			{"time": 1.0, "value": 2.0},
		],
	})
	assert_has_key(result, "data")
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	var anim: Animation = player.get_animation("bob")
	var k0 = anim.track_get_key_value(0, 0)
	var k1 = anim.track_get_key_value(0, 1)
	# Subpath coercion must land scalar floats in the keyframes — never a
	# Vector3 dict masquerading as a keyframe value.
	assert_true(k0 is float, "keyframe 0 should be float for position:y subpath")
	assert_true(k1 is float, "keyframe 1 should be float for position:y subpath")
	assert_eq(k1, 2.0)
	_remove_node(player_path)


func test_create_simple_accepts_color_subpath() -> void:
	# Fade-just-the-alpha flow: `modulate:a` subpath targets a Color component,
	# which must coerce to float so the animation plays an alpha ramp, not a
	# broken dict-valued track.
	var scene_root := EditorInterface.get_edited_scene_root()
	var sprite := Sprite2D.new()
	sprite.name = "SubpathAlphaSprite"
	scene_root.add_child(sprite)
	sprite.owner = scene_root

	var player_path := _add_player("TestSubpathAlpha")
	if player_path.is_empty():
		sprite.get_parent().remove_child(sprite)
		sprite.queue_free()
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.create_simple({
		"player_path": player_path,
		"name": "fade",
		"tweens": [
			{
				"target": "SubpathAlphaSprite",
				"property": "modulate:a",
				"from": 1.0,
				"to": 0.0,
				"duration": 0.5,
			},
		],
	})
	assert_has_key(result, "data")
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	var anim: Animation = player.get_animation("fade")
	var k0 = anim.track_get_key_value(0, 0)
	var k1 = anim.track_get_key_value(0, 1)
	assert_true(k0 is float, "from value should coerce to float for modulate:a")
	assert_true(k1 is float, "to value should coerce to float for modulate:a")
	assert_eq(k1, 0.0)
	_remove_node(player_path)
	sprite.get_parent().remove_child(sprite)
	sprite.queue_free()


func _resource_track_rig(root: Node, with_player: bool = true) -> Dictionary:
	var rig := Node3D.new()
	rig.name = "_McpTestResourceTrackRig"
	root.add_child(rig, true)
	rig.owner = root
	var targets := Node3D.new()
	targets.name = "Targets"
	rig.add_child(targets)
	targets.owner = root
	var mesh := MeshInstance3D.new()
	mesh.name = "Mesh"
	mesh.mesh = BoxMesh.new()
	mesh.material_override = StandardMaterial3D.new()
	mesh.material_override.next_pass = StandardMaterial3D.new()
	targets.add_child(mesh)
	mesh.owner = root
	var player: AnimationPlayer
	if with_player:
		player = AnimationPlayer.new()
		player.name = "Player"
		player.root_node = ^"../Targets"
		player.add_animation_library("", AnimationLibrary.new())
		rig.add_child(player)
		player.owner = root
	return {
		"rig": rig, "targets": targets, "mesh": mesh, "player": player,
		"player_path": "%s/Player" % McpScenePath.from_node(rig, root)
	}


func test_resource_value_tracks_play_after_scene_reload() -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		skip("Resource tracks require an edited scene")
		return
	var fixture := _resource_track_rig(root)
	var rig: Node3D = fixture.rig
	var mesh: MeshInstance3D = fixture.mesh
	var player: AnimationPlayer = fixture.player
	var first := _handler.create_animation({"player_path": fixture.player_path, "name": "pulse", "length": 1.0})
	assert_true(first.has("data"), str(first))
	var track_specs := [
		["Mesh:material_override:albedo_color", {"r": 0.0, "g": 0.2, "b": 0.4}, [1.0, 0.6, 0.0, 1.0]],
		["Mesh:material_override:next_pass:albedo_color:a", "0.2", 0.8],
		["Mesh:mesh:size:x", 1, 3.0],
	]
	for spec in track_specs:
		var result := _handler.add_property_track({
			"player_path": fixture.player_path, "animation_name": "pulse", "track_path": spec[0],
			"keyframes": [{"time": 0.0, "value": spec[1]}, {"time": 1.0, "value": spec[2]}],
		})
		assert_true(result.has("data"), str(result))
		if result.has("data"):
			assert_eq(result.data.track_path, spec[0])
			assert_true(result.data.undoable)
	if not player.has_animation("pulse") or player.get_animation("pulse").get_track_count() != 3:
		_remove_node(McpScenePath.from_node(rig, root))
		return
	var authored := player.get_animation("pulse")
	assert_true(authored.track_get_key_value(0, 0) is Color)
	assert_true(authored.track_get_key_value(1, 0) is float)
	assert_true(authored.track_get_key_value(2, 0) is float)
	assert_true(editor_undo(_undo_redo), "One undo removes the resource component track")
	assert_eq(authored.get_track_count(), 2)
	assert_true(editor_redo(_undo_redo), "Redo restores the original native path and values")
	assert_eq(authored.track_get_path(2), ^"Mesh:mesh:size:x")
	assert_eq(authored.track_get_key_value(2, 1), 3.0)
	assert_eq(mesh.material_override.albedo_color, Color.WHITE, "Authoring leaves the target resource alone")

	# Package only the disposable rig, then load it from disk ignoring caches.
	fixture.targets.owner = rig
	mesh.owner = rig
	player.owner = rig
	var packed := PackedScene.new()
	var packed_ok := packed.pack(rig)
	assert_eq(packed_ok, OK)
	var path := "user://mcp-resource-animation-%d.tscn" % Time.get_ticks_usec()
	var saved := ResourceSaver.save(packed, path)
	assert_eq(saved, OK)
	var loaded: PackedScene
	if saved == OK:
		loaded = ResourceLoader.load(path, "PackedScene", ResourceLoader.CACHE_MODE_IGNORE_DEEP) as PackedScene
		DirAccess.remove_absolute(path)
	assert_true(loaded != null, "Native scene saved and reopened")
	if loaded != null:
		var reloaded := loaded.instantiate()
		reloaded.name = rig.name
		root.add_child(reloaded, true)
		var replay := reloaded.get_node("Player") as AnimationPlayer
		var reloaded_mesh := reloaded.get_node("Targets/Mesh") as MeshInstance3D
		assert_eq(replay.root_node, ^"../Targets")
		var clip := replay.get_animation("pulse")
		assert_eq(clip.track_get_path(0), ^"Mesh:material_override:albedo_color")
		assert_true(clip.track_get_key_value(0, 0) is Color)
		replay.play("pulse")
		replay.seek(0.5, true)
		assert_true(reloaded_mesh.material_override.albedo_color.is_equal_approx(Color(0.5, 0.4, 0.2)), "Native mixer interpolates the reopened Color track")
		assert_true(is_equal_approx(reloaded_mesh.material_override.next_pass.albedo_color.a, 0.5), "Native mixer reaches a nested resource component")
		assert_true(reloaded_mesh.mesh.size.is_equal_approx(Vector3(2, 1, 1)), "Native mixer updates a non-material resource component")
		replay.stop()
		reloaded.free()
	_remove_node(McpScenePath.from_node(rig, root))


func test_resource_track_invalid_paths_and_values_are_atomic() -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		skip("Resource tracks require an edited scene")
		return
	var fixture := _resource_track_rig(root)
	var mesh: MeshInstance3D = fixture.mesh
	var player: AnimationPlayer = fixture.player
	mesh.material_override = ReadOnlyTrackMaterial.new()
	var clip := Animation.new()
	player.get_animation_library("").add_animation("idle", clip)
	var history := _undo_redo.get_history_undo_redo(_undo_redo.get_object_history_id(root))
	var initial_version := history.get_version()
	var malformed := [
		["Mesh:material_override::albedo_color", 1.0, "empty property segment"],
		["Mesh:material_override:next_pass:albedo_color", "#ffffff", "is null"],
		["Mesh:material_override:unknown_prop", 1.0, "unknown_prop"],
		["Mesh:material_override:albedo_color", "#ffffff", "read-only"],
		["Mesh:mesh:size:k", 1.0, "known scalar component"],
		["Mesh:mesh:size:x", {"x": 1.0}, "finite float"],
		["Mesh:mesh:size:x", INF, "finite float"],
		["Mesh:mesh:size", {"x": 1.0}, "Cannot coerce value to Vector3"],
		["Mesh:material_override:step_count", 1e100, "int64 range"],
		["Mesh:material_override:step_count", 1.5, "integral value"],
		["Mesh:material_override:tile:x", 2147483648, "signed 32-bit range"],
		["Mesh:material_override:cell:x", -2147483649.0, "signed 32-bit range"],
		["Mesh:material_override:cell:y", 2147483648, "signed 32-bit range"],
		["Mesh:material_override:region:w", 2147483648.0, "signed 32-bit range"],
		# Playback would set these with no undo, so tracks may not key them.
		["Mesh:material_override:resource_path", "res://other.tres", "cannot be animated"],
		["Mesh:material_override:resource_name", "renamed", "cannot be animated"],
		["Mesh:material_override:resource_local_to_scene", true, "cannot be animated"],
		["Mesh:script", 1.0, "cannot be animated"],
		["Mesh:material_override:script", 1.0, "cannot be animated"],
		["Mesh:material_override:source_file", "res://other.png", "holds a file path"],
		# Refused even when the target does not exist yet.
		["LaterMesh:script", 1.0, "cannot be animated"],
		["LaterMesh:material_override:resource_path", "res://other.tres", "cannot be animated"],
		# Refused after a hop through a Node-valued property too.
		["Mesh:owner:script", 1.0, "cannot be animated"],
		# Tracks resolve only inside the edited scene.
		["/root:process_mode", 0, "not absolute"],
		["../../..:process_mode", 0, "inside the edited scene"],
	]
	for spec in malformed:
		var result := _handler.add_property_track({
			"player_path": fixture.player_path, "animation_name": "idle", "track_path": spec[0],
			"keyframes": [{"time": 0.0, "value": spec[1]}],
		})
		assert_is_error(result, ErrorCodes.INVALID_PARAMS)
		if result.has("error"):
			assert_contains(result.error.message, spec[2])
		assert_eq(clip.get_track_count(), 0)
		assert_eq(history.get_version(), initial_version)
	var missing := _handler.add_property_track({
		"player_path": fixture.player_path, "animation_name": "idle",
		"track_path": "LaterMesh:material_override:albedo_color",
		"keyframes": [{"time": 0.0, "value": [1, 0, 0, 1]}],
	})
	assert_true(missing.has("data"), str(missing))
	if missing.has("data"):
		assert_eq(clip.get_track_count(), 1)
		assert_eq(clip.track_get_key_value(0, 0), [1, 0, 0, 1])
	var named := NodeWithResourceName.new()
	named.name = "Named"
	(fixture.targets as Node).add_child(named)
	var node_variable := _handler.add_property_track({
		"player_path": fixture.player_path, "animation_name": "idle",
		"track_path": "Named:resource_name",
		"keyframes": [{"time": 0.0, "value": 0.5}],
	})
	assert_true(node_variable.has("data"), "A Node script variable named resource_name stays animatable: %s" % str(node_variable))
	# Playback follows a Node-valued property, so every property after the hop
	# is checked on its real owner: scalars stay animatable, file paths do not.
	named.linked = mesh
	var hop_scalar := _handler.add_property_track({
		"player_path": fixture.player_path, "animation_name": "idle",
		"track_path": "Named:linked:material_override:dynamic_weight",
		"keyframes": [{"time": 0.0, "value": 0.5}],
	})
	assert_true(hop_scalar.has("data"), "A scalar after a Node hop stays animatable: %s" % str(hop_scalar))
	var tracks_before_hop := clip.get_track_count()
	var hop_file := _handler.add_property_track({
		"player_path": fixture.player_path, "animation_name": "idle",
		"track_path": "Named:linked:material_override:source_file",
		"keyframes": [{"time": 0.0, "value": "res://other.png"}],
	})
	assert_is_error(hop_file, ErrorCodes.INVALID_PARAMS)
	if hop_file.has("error"):
		assert_contains(hop_file.error.message, "holds a file path")
	assert_eq(clip.get_track_count(), tracks_before_hop)
	# A Dictionary entry keeps scalar keys animatable, but playback's indexed
	# access could reach an object through it, so that is refused.
	named.slots = {"speed": 1.0, "mat": mesh.material_override}
	var dict_scalar := _handler.add_property_track({
		"player_path": fixture.player_path, "animation_name": "idle",
		"track_path": "Named:slots:speed",
		"keyframes": [{"time": 0.0, "value": 2.0}],
	})
	assert_true(dict_scalar.has("data"), "A scalar Dictionary entry stays animatable: %s" % str(dict_scalar))
	var tracks_before_dict := clip.get_track_count()
	var dict_object := _handler.add_property_track({
		"player_path": fixture.player_path, "animation_name": "idle",
		"track_path": "Named:slots:mat:source_file",
		"keyframes": [{"time": 0.0, "value": "res://other.png"}],
	})
	assert_is_error(dict_object, ErrorCodes.INVALID_PARAMS)
	if dict_object.has("error"):
		assert_contains(dict_object.error.message, "container entry")
	assert_eq(clip.get_track_count(), tracks_before_dict)
	for spec in [
		["dynamic_weight", "0.75", 0.75],
		["cell:x", 2147483647.0, 2147483647],
		["cell:y", -2147483648, -2147483648],
		["step_count", 2147483648, 2147483648],
		["step_count", -2147483649.0, -2147483649],
	]:
		var accepted := _handler.add_property_track({
			"player_path": fixture.player_path, "animation_name": "idle",
			"track_path": "Mesh:material_override:" + spec[0],
			"keyframes": [{"time": 0.0, "value": spec[1]}],
		})
		assert_true(accepted.has("data"), str(accepted))
		if accepted.has("data"):
			var key: Variant = clip.track_get_key_value(clip.get_track_count() - 1, 0)
			assert_eq(typeof(key), typeof(spec[2]))
			assert_eq(key, spec[2])
	_remove_node(McpScenePath.from_node(fixture.rig, root))


func test_resource_track_undo_preserves_duplicate_path_neighbors() -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		skip("Resource tracks require an edited scene")
		return
	var fixture := _resource_track_rig(root)
	var player: AnimationPlayer = fixture.player
	var clip := Animation.new()
	player.get_animation_library("").add_animation("idle", clip)
	var path := ^"Mesh:mesh:size:x"
	var original := clip.add_track(Animation.TYPE_VALUE)
	clip.track_set_path(original, path)
	clip.track_insert_key(original, 0.0, 1.0)
	var request := {
		"player_path": fixture.player_path, "animation_name": "idle", "track_path": String(path),
		"keyframes": [{"time": 0.0, "value": 2.0}],
	}
	var added := _handler.add_property_track(request)
	assert_true(added.has("data"), str(added))
	if added.has("data"):
		var later := clip.add_track(Animation.TYPE_VALUE)
		clip.track_set_path(later, path)
		clip.track_insert_key(later, 0.0, 3.0)
		assert_true(editor_undo(_undo_redo))
		assert_eq(clip.get_track_count(), 2)
		assert_eq(clip.track_get_key_value(0, 0), 1.0)
		assert_eq(clip.track_get_key_value(1, 0), 3.0)
		assert_true(editor_redo(_undo_redo))
		assert_eq(clip.get_track_count(), 3)
		assert_eq(clip.track_get_key_value(2, 0), 2.0)
		var repeated := _handler.add_property_track(request)
		assert_true(repeated.has("data"), str(repeated))
		assert_eq(clip.get_track_count(), 4)
		assert_true(editor_undo(_undo_redo))
		assert_eq(clip.get_track_count(), 3)
		assert_eq(clip.track_get_key_value(2, 0), 2.0)
	_remove_node(McpScenePath.from_node(fixture.rig, root))


func test_create_simple_resource_overwrite_undo_and_failed_overwrite() -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		skip("Resource tracks require an edited scene")
		return
	var fixture := _resource_track_rig(root)
	var player: AnimationPlayer = fixture.player
	var original := Animation.new()
	player.get_animation_library("").add_animation("pulse", original)
	var tween := {"target": "Mesh", "property": "material_override:albedo_color", "from": "#000000", "to": "#ffffff", "duration": 1.0}
	var invalid := tween.duplicate()
	invalid.property = "material_override:next_pass:albedo_color"
	invalid.to = "not-a-color"
	var history := _undo_redo.get_history_undo_redo(_undo_redo.get_object_history_id(root))
	var version := history.get_version()
	var refusal := _handler.create_simple({"player_path": fixture.player_path, "name": "pulse", "overwrite": true, "tweens": [tween, invalid]})
	assert_is_error(refusal, ErrorCodes.INVALID_PARAMS)
	assert_eq(player.get_animation("pulse"), original)
	assert_eq(history.get_version(), version)
	var replacement := _handler.create_simple({"player_path": fixture.player_path, "name": "pulse", "overwrite": true, "tweens": [tween]})
	assert_true(replacement.has("data"), str(replacement))
	if replacement.has("data"):
		assert_true(replacement.data.overwritten)
		var composed := player.get_animation("pulse")
		assert_ne(composed, original)
		assert_eq(composed.track_get_key_value(0, 1), Color.WHITE)
		assert_true(editor_undo(_undo_redo))
		assert_eq(player.get_animation("pulse"), original)
		assert_true(editor_redo(_undo_redo))
		assert_eq(player.get_animation("pulse"), composed)
	_remove_node(McpScenePath.from_node(fixture.rig, root))


func test_create_simple_resource_track_on_auto_created_player() -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		skip("Resource tracks require an edited scene")
		return
	var fixture := _resource_track_rig(root, false)
	var result := _handler.create_simple({
		"player_path": fixture.player_path, "name": "grow",
		"tweens": [
			{"target": "Targets/Mesh", "property": "mesh:size", "from": {"x": 1, "y": 1, "z": 1}, "to": [3, 1, 1], "duration": 1.0},
		],
	})
	assert_true(result.has("data"), str(result))
	if result.has("data"):
		assert_true(result.data.animation_player_created)
		var player := McpScenePath.resolve(fixture.player_path, root) as AnimationPlayer
		assert_true(player != null)
		var clip := player.get_animation("grow")
		assert_eq(clip.track_get_path(0), ^"Targets/Mesh:mesh:size")
		assert_eq(clip.track_get_key_value(0, 1), Vector3(3, 1, 1))
		assert_true(editor_undo(_undo_redo))
		assert_eq(McpScenePath.resolve(fixture.player_path, root), null)
		assert_true(editor_redo(_undo_redo))
		assert_eq(McpScenePath.resolve(fixture.player_path, root), player)
		var mesh: MeshInstance3D = fixture.mesh
		player.play("grow")
		player.seek(0.5, true)
		assert_true(mesh.mesh.size.is_equal_approx(Vector3(2, 1, 1)))
		player.stop()
	_remove_node(McpScenePath.from_node(fixture.rig, root))


func test_create_simple_coerces_vector3() -> void:
	# Auto-length + coerce path in one test.
	var player_path := _add_player("TestCoerceSimple")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_simple({
		"player_path": player_path,
		"name": "slide",
		"tweens": [
			{
				"target": ".",
				"property": "position",
				"from": {"x": 0.0, "y": 0.0, "z": 0.0},
				"to": {"x": 5.0, "y": 0.0, "z": 0.0},
				"duration": 0.5,
			},
		],
	})
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	var anim: Animation = player.get_animation("slide")
	var start = anim.track_get_key_value(0, 0)
	var end = anim.track_get_key_value(0, 1)
	assert_true(start is Vector3, "from value should coerce to Vector3")
	assert_true(end is Vector3, "to value should coerce to Vector3")
	assert_eq(end.x, 5.0)
	_remove_node(player_path)


func test_add_property_track_rejects_unparseable_color() -> void:
	# When the target property exists and has a known type (here, Color on
	# Sprite2D.modulate), an unparseable string value should fail at author
	# time rather than silently ending up as raw text in the keyframe.
	var scene_root := EditorInterface.get_edited_scene_root()
	var sprite := Sprite2D.new()
	sprite.name = "ColorSprite"
	scene_root.add_child(sprite)
	sprite.owner = scene_root

	var player_path := _add_player("TestBadColor")
	if player_path.is_empty():
		sprite.get_parent().remove_child(sprite)
		sprite.queue_free()
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "anim", "length": 1.0})
	var result := _handler.add_property_track({
		"player_path": player_path,
		"animation_name": "anim",
		"track_path": "ColorSprite:modulate",
		"keyframes": [
			{"time": 0.0, "value": "not_a_color"},
		],
	})
	assert_is_error(result, "", "expected INVALID_PARAMS for unparseable color string")
	_remove_node(player_path)
	sprite.get_parent().remove_child(sprite)
	sprite.queue_free()


func test_add_property_track_transition_raw_float() -> void:
	var player_path := _add_player("TestTransFloat")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "anim", "length": 1.0})
	var result := _handler.add_property_track({
		"player_path": player_path,
		"animation_name": "anim",
		"track_path": ".:position",
		"keyframes": [
			{"time": 0.0, "value": {"x": 0.0, "y": 0.0, "z": 0.0}, "transition": 3.0},
			{"time": 1.0, "value": {"x": 100.0, "y": 0.0, "z": 0.0}, "transition": 3.0},
		],
	})
	assert_has_key(result, "data")
	# Read back the stored keyframes so a broken dict→Vector3 coercion or a
	# silently-dropped transition can't pass this test.
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	var anim: Animation = player.get_animation("anim")
	var v0 = anim.track_get_key_value(0, 0)
	var v1 = anim.track_get_key_value(0, 1)
	assert_true(v0 is Vector3, "from value must coerce to Vector3, not stay as Dict")
	assert_true(v1 is Vector3, "to value must coerce to Vector3, not stay as Dict")
	assert_eq(v0.x, 0.0)
	assert_eq(v1.x, 100.0)
	assert_true(abs(anim.track_get_key_transition(0, 0) - 3.0) < 0.0001,
		"raw-float transition should be stored on key 0")
	assert_true(abs(anim.track_get_key_transition(0, 1) - 3.0) < 0.0001,
		"raw-float transition should be stored on key 1")
	_remove_node(player_path)


# ─── animation_add_method_track ──────────────────────────────────────────────

func test_add_method_track_basic() -> void:
	var player_path := _add_player("TestMethodTrack")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "anim", "length": 2.0})
	var result := _handler.add_method_track({
		"player_path": player_path,
		"animation_name": "anim",
		"target_node_path": ".",
		"keyframes": [
			{"time": 1.0, "method": "queue_free", "args": []},
		],
	})
	assert_has_key(result, "data")
	assert_eq(result.data.keyframe_count, 1)
	assert_true(result.data.undoable)

	# Verify track was added as a method track.
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	var anim: Animation = player.get_animation("anim")
	assert_eq(anim.get_track_count(), 1)
	assert_eq(anim.track_get_type(0), Animation.TYPE_METHOD)
	_remove_node(player_path)


func test_add_method_track_rejects_colon_in_target_path() -> void:
	var player_path := _add_player("TestMethodColonPath")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "anim", "length": 1.0})
	var result := _handler.add_method_track({
		"player_path": player_path,
		"animation_name": "anim",
		"target_node_path": "Panel:queue_free",  # wrong — method goes in keyframe
		"keyframes": [{"time": 0.0, "method": "queue_free"}],
	})
	assert_is_error(result)
	assert_contains(result.error.message, "bare NodePath")
	_remove_node(player_path)


func test_add_method_track_requires_method_key() -> void:
	var player_path := _add_player("TestMethodNoMethod")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "anim", "length": 1.0})
	var result := _handler.add_method_track({
		"player_path": player_path,
		"animation_name": "anim",
		"target_node_path": ".",
		"keyframes": [{"time": 0.5}],  # Missing "method"
	})
	assert_is_error(result)
	assert_contains(result.error.message, "method")
	_remove_node(player_path)


# ─── animation_add_audio_track ────────────────────────────────────────────────

func _audio_track_fixture() -> Dictionary:
	var player_path := _add_player("_McpTestAudioAnimationPlayer")
	if player_path.is_empty():
		return {}
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	var audio_root := Node.new()
	audio_root.name = "_McpTestAudioRoot"
	scene_root.add_child(audio_root)
	audio_root.owner = scene_root
	player.root_node = player.get_path_to(audio_root)
	var targets: Array[Node] = [AudioStreamPlayer.new(), AudioStreamPlayer2D.new(), AudioStreamPlayer3D.new()]
	var names := [&"Cue", &"Cue2D", &"_McpTestCue3D"]
	for index in targets.size():
		var target := targets[index]
		target.name = names[index]
		var parent := scene_root if index == 2 else audio_root
		parent.add_child(target)
		target.owner = scene_root
	var animation := Animation.new()
	animation.length = 2.0
	var library := AnimationLibrary.new()
	library.add_animation(&"pulse", animation)
	player.add_animation_library(&"effects", library)
	return {
		"player_path": player_path,
		"root": audio_root,
		"animation": animation,
		"history": _undo_redo.get_history_undo_redo(_undo_redo.get_object_history_id(scene_root)),
	}


func _add_audio_track_for(fixture: Dictionary, target: String, keyframes: Array) -> Dictionary:
	return _handler.add_audio_track({
		"player_path": fixture.player_path,
		"animation_name": "effects/pulse",
		"target_node_path": target,
		"keyframes": keyframes,
	})


func _assert_native_audio_track(animation: Animation, path: String, first: AudioStream, second: AudioStream) -> void:
	var track_index := animation.find_track(NodePath(path), Animation.TYPE_AUDIO)
	assert_true(track_index >= 0, "The native audio track must target %s" % path)
	if track_index < 0:
		return
	assert_eq(animation.track_get_key_count(track_index), 2)
	if animation.track_get_key_count(track_index) != 2:
		return
	assert_eq(animation.track_get_key_time(track_index, 0), 0.25)
	assert_eq(animation.audio_track_get_key_stream(track_index, 0), first)
	assert_eq(animation.audio_track_get_key_start_offset(track_index, 0), 0.00390625)
	assert_eq(animation.audio_track_get_key_end_offset(track_index, 0), 0.0078125)
	assert_eq(animation.track_get_key_time(track_index, 1), 1.5)
	assert_eq(animation.audio_track_get_key_stream(track_index, 1), second)
	assert_eq(animation.audio_track_get_key_start_offset(track_index, 1), 0.0)
	assert_eq(animation.audio_track_get_key_end_offset(track_index, 1), 0.0)


func test_add_audio_track_preserves_native_streams_trims_and_scene_undo() -> void:
	var fixture := _audio_track_fixture()
	if fixture.is_empty():
		skip("No scene root — is a scene open?")
		return
	# Use a distinct saved AudioStream for the second key so copying one
	# key's asset into both slots cannot satisfy the native identity check.
	_second_audio_asset = "res://tests/_mcp_test_animation_audio_%d.tres" % Time.get_ticks_usec()
	var clip := AudioStreamWAV.new()
	clip.mix_rate = 8000
	var samples := PackedByteArray()
	samples.resize(800)
	clip.data = samples
	var save_error := ResourceSaver.save(clip, _second_audio_asset)
	assert_eq(save_error, OK, "Save the second audio fixture")
	if save_error != OK:
		return
	# add_audio_track checks the editor's scanned type before loading, so
	# register the new file the way the MCP write tools do.
	EditorInterface.get_resource_filesystem().update_file(_second_audio_asset)
	var first := ResourceLoader.load(AUDIO_SAMPLE) as AudioStream
	var second := ResourceLoader.load(_second_audio_asset) as AudioStream
	assert_true(first != null and second != null and first != second, "Load two distinct audio assets")
	if first == null or second == null:
		return
	var keys := [
		{"time": 1.5, "stream_path": _second_audio_asset},
		{"time": 0.25, "stream_path": AUDIO_SAMPLE, "start_offset": 0.00390625, "end_offset": 0.0078125},
	]
	var animation: Animation = fixture.animation
	var history: UndoRedo = fixture.history
	var global_history := _undo_redo.get_history_undo_redo(EditorUndoRedoManager.GLOBAL_HISTORY)
	var global_version := global_history.get_version()
	var version := history.get_version()
	for target in ["Cue2D", "../_McpTestCue3D", "Cue"]:
		var result := _add_audio_track_for(fixture, "./" + target, keys)
		assert_has_key(result, "data")
		if not result.has("data"):
			return
		assert_eq(result.data.animation_name, "effects/pulse")
		assert_eq(result.data.target_node_path, target)
		assert_eq(result.data.keyframe_count, 2)
		assert_true(result.data.undoable)
		_assert_native_audio_track(animation, target, first, second)
	assert_eq(history.get_version(), version + 3, "One scene action per track")
	assert_eq(global_history.get_version(), global_version)
	assert_true(history.undo(), "One undo removes the entire two-key Cue track")
	assert_eq(animation.get_track_count(), 2)
	assert_eq(animation.find_track(NodePath("Cue"), Animation.TYPE_AUDIO), -1)
	_assert_native_audio_track(animation, "Cue2D", first, second)
	_assert_native_audio_track(animation, "../_McpTestCue3D", first, second)
	assert_true(history.redo(), "One redo restores the entire two-key Cue track")
	assert_eq(animation.get_track_count(), 3)
	_assert_native_audio_track(animation, "Cue", first, second)


func test_add_audio_track_refusals_preserve_tracks_and_undo_history() -> void:
	var fixture := _audio_track_fixture()
	if fixture.is_empty():
		skip("No scene root — is a scene open?")
		return
	var animation: Animation = fixture.animation
	var history: UndoRedo = fixture.history
	var version := history.get_version()
	var valid := {"time": 0.25, "stream_path": AUDIO_SAMPLE}
	var missing := {"time": 0.75, "stream_path": "res://tests/_mcp_test_animation_audio_missing.tres"}
	var wrong_resource := {"time": 0.75, "stream_path": "res://main.tscn"}
	var nearby := {"time": 0.2500001, "stream_path": AUDIO_SAMPLE}
	var negative_trim := {"time": 0.75, "stream_path": AUDIO_SAMPLE, "start_offset": -0.01}
	var root: Node = fixture.root
	var absolute_target := McpScenePath.from_node(root.get_node("Cue"), EditorInterface.get_edited_scene_root())
	assert_is_error(_add_audio_track_for(fixture, "Cue", [valid, missing]), ErrorCodes.RESOURCE_NOT_FOUND)
	assert_is_error(_add_audio_track_for(fixture, "Cue", [valid, wrong_resource]), ErrorCodes.WRONG_TYPE)
	assert_is_error(_add_audio_track_for(fixture, "Cue", [valid, valid]), ErrorCodes.INVALID_PARAMS)
	assert_is_error(_add_audio_track_for(fixture, "Cue", [valid, nearby]), ErrorCodes.INVALID_PARAMS)
	assert_is_error(_add_audio_track_for(fixture, "Cue", [valid, negative_trim]), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_add_audio_track_for(fixture, absolute_target, [valid]), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_add_audio_track_for(fixture, ".", [valid]), ErrorCodes.WRONG_TYPE)
	assert_eq(animation.get_track_count(), 0)
	assert_eq(history.get_version(), version, "Refusals should add no undo action")
	var created := _add_audio_track_for(fixture, "Cue", [valid])
	assert_eq(created.get("data", {}).get("keyframe_count"), 1)
	version = history.get_version()
	assert_is_error(_add_audio_track_for(fixture, "./Cue", [valid]), ErrorCodes.INVALID_PARAMS)
	assert_eq(animation.get_track_count(), 1, "Equivalent paths must not create duplicate audio tracks")
	assert_eq(history.get_version(), version, "Duplicate target should add no undo action")


func test_add_audio_track_checks_the_type_before_loading() -> void:
	## Loading runs whatever the file carries, so a resource that is not an
	## AudioStream must be refused from its scanned type, without being loaded.
	var fixture := _audio_track_fixture()
	if fixture.is_empty():
		skip("No scene root — is a scene open?")
		return
	# The fixture carries a tool script that counts each load, the shape of
	# the attack: a .tres whose script runs when it is loaded.
	var asset := "res://tests/_mcp_test_animation_not_audio_%d.tres" % Time.get_ticks_usec()
	var probe := Animation.new()
	probe.set_script(load("res://tests/mcp_audio_load_probe.gd"))
	var save_error := ResourceSaver.save(probe, asset)
	probe = null
	assert_eq(save_error, OK, "Save the non-audio fixture")
	if save_error != OK:
		return
	EditorInterface.get_resource_filesystem().update_file(asset)
	var counter := &"mcp_audio_load_probe_count"
	var loads_before := int(Engine.get_meta(counter, 0))
	var result := _add_audio_track_for(fixture, "Cue", [{"time": 0.5, "stream_path": asset}])
	assert_is_error(result, ErrorCodes.WRONG_TYPE)
	if result.has("error"):
		assert_contains(result.error.message, "Animation")
	assert_eq(int(Engine.get_meta(counter, 0)), loads_before, "A refused stream must not be loaded")
	assert_eq((fixture.animation as Animation).get_track_count(), 0)
	# Control: an actual load does run the probe, so the assertion above can fail.
	var loaded := ResourceLoader.load(asset, "", ResourceLoader.CACHE_MODE_IGNORE)
	assert_true(loaded != null and int(Engine.get_meta(counter, 0)) > loads_before, "The probe must count a real load")
	loaded = null
	DirAccess.remove_absolute(ProjectSettings.globalize_path(asset))
	EditorInterface.get_resource_filesystem().update_file(asset)
	if Engine.has_meta(counter):
		Engine.remove_meta(counter)


# ─── animation_set_autoplay ──────────────────────────────────────────────────

func test_set_autoplay_basic() -> void:
	var player_path := _add_player("TestAutoplay")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "idle", "length": 1.0})
	var result := _handler.set_autoplay({
		"player_path": player_path,
		"animation_name": "idle",
	})
	assert_has_key(result, "data")
	assert_eq(result.data.animation_name, "idle")
	assert_true(result.data.undoable)

	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	assert_eq(player.autoplay, "idle")
	_remove_node(player_path)


func test_set_autoplay_validates_unknown_name() -> void:
	var player_path := _add_player("TestAutoplayBad")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.set_autoplay({
		"player_path": player_path,
		"animation_name": "nonexistent",
	})
	assert_is_error(result)
	assert_contains(result.error.message, "not found")
	_remove_node(player_path)


func test_set_autoplay_empty_clears() -> void:
	var player_path := _add_player("TestAutoplayClear")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "idle", "length": 1.0})
	_handler.set_autoplay({"player_path": player_path, "animation_name": "idle"})
	var result := _handler.set_autoplay({"player_path": player_path, "animation_name": ""})
	assert_has_key(result, "data")
	assert_true(result.data.cleared)

	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	assert_eq(player.autoplay, "")
	_remove_node(player_path)


# ─── animation_play / animation_stop ─────────────────────────────────────────

func test_play_stop_are_not_undoable() -> void:
	var player_path := _add_player("TestPlayStop")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "idle", "length": 1.0})

	var play_result := _handler.play({"player_path": player_path, "animation_name": "idle"})
	assert_has_key(play_result, "data")
	assert_eq(play_result.data.undoable, false)

	var stop_result := _handler.stop({"player_path": player_path})
	assert_has_key(stop_result, "data")
	assert_eq(stop_result.data.undoable, false)
	_remove_node(player_path)


func test_play_validates_unknown_animation() -> void:
	var player_path := _add_player("TestPlayBad")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.play({"player_path": player_path, "animation_name": "nope"})
	assert_is_error(result)
	_remove_node(player_path)


# ─── animation_list / animation_get ──────────────────────────────────────────

func test_list_returns_created_animations() -> void:
	var player_path := _add_player("TestList")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "walk", "length": 1.0})
	_handler.create_animation({"player_path": player_path, "name": "run", "length": 0.5})

	var result := _handler.list_animations({"player_path": player_path})
	assert_has_key(result, "data")
	assert_eq(result.data.count, 2)
	var names: Array[String] = []
	for a in result.data.animations:
		names.append(a.name)
	assert_true(names.has("walk"))
	assert_true(names.has("run"))
	_remove_node(player_path)


func test_get_returns_track_detail() -> void:
	var player_path := _add_player("TestGet")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "fade", "length": 1.0})
	_handler.add_property_track({
		"player_path": player_path,
		"animation_name": "fade",
		"track_path": ".:position",
		"keyframes": [
			{"time": 0.0, "value": {"x": 0.0, "y": 0.0, "z": 0.0}},
			{"time": 1.0, "value": {"x": 10.0, "y": 0.0, "z": 0.0}},
		],
	})

	var result := _handler.get_animation({"player_path": player_path, "animation_name": "fade"})
	assert_has_key(result, "data")
	assert_eq(result.data.name, "fade")
	assert_eq(result.data.track_count, 1)
	assert_eq(result.data.tracks[0].type, "value")
	assert_eq(result.data.tracks[0].key_count, 2)
	_remove_node(player_path)


# ─── animation_create_simple ──────────────────────────────────────────────────

func test_create_simple_auto_length() -> void:
	var player_path := _add_player("TestSimple")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.create_simple({
		"player_path": player_path,
		"name": "slide",
		"tweens": [
			{
				"target": ".",
				"property": "position",
				"from": {"x": -400.0, "y": 0.0, "z": 0.0},
				"to": {"x": 0.0, "y": 0.0, "z": 0.0},
				"duration": 0.4,
				"delay": 0.1,
			}
		],
	})
	assert_has_key(result, "data")
	# Auto length should be delay + duration = 0.5
	assert_eq(result.data.length, 0.5)
	assert_eq(result.data.track_count, 1)
	assert_true(result.data.undoable)
	_remove_node(player_path)


func test_create_simple_explicit_length() -> void:
	var player_path := _add_player("TestSimpleExplicit")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	# Scene root is Node3D — use .position, not .modulate (not present on Node3D).
	var result := _handler.create_simple({
		"player_path": player_path,
		"name": "fade",
		"length": 2.0,
		"tweens": [
			{
				"target": ".",
				"property": "position",
				"from": {"x": 0.0, "y": 0.0, "z": 0.0},
				"to": {"x": 1.0, "y": 0.0, "z": 0.0},
				"duration": 0.5,
			}
		],
	})
	assert_has_key(result, "data")
	assert_eq(result.data.length, 2.0)
	_remove_node(player_path)


func test_create_simple_multiple_tweens() -> void:
	var player_path := _add_player("TestSimpleMulti")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.create_simple({
		"player_path": player_path,
		"name": "combo",
		"tweens": [
			{"target": ".", "property": "scale", "from": {"x":1,"y":1,"z":1}, "to": {"x":2,"y":2,"z":2}, "duration": 0.5},
			{"target": ".", "property": "position", "from": {"x": -200.0, "y": 0.0, "z": 0.0}, "to": {"x": 0.0, "y": 0.0, "z": 0.0}, "duration": 0.3, "delay": 0.1},
		],
	})
	assert_has_key(result, "data")
	assert_eq(result.data.track_count, 2)
	_remove_node(player_path)


func test_create_simple_is_undoable() -> void:
	var player_path := _add_player("TestSimpleUndo")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer

	_handler.create_simple({
		"player_path": player_path,
		"name": "pulse",
		"loop_mode": "pingpong",
		"tweens": [
			{"target": ".", "property": "scale", "from": {"x":1,"y":1,"z":1}, "to": {"x":2,"y":2,"z":2}, "duration": 0.5},
		],
	})
	assert_true(player.has_animation("pulse"))
	assert_true(editor_undo(_undo_redo), "undo should succeed")
	assert_true(not player.has_animation("pulse"), "Undo should remove the composed animation")
	assert_true(editor_redo(_undo_redo), "redo should succeed")
	assert_true(player.has_animation("pulse"), "Redo should restore the composed animation")
	_remove_node(player_path)


func test_create_simple_rejects_duplicate_target_property() -> void:
	var player_path := _add_player("TestSimpleDup")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.create_simple({
		"player_path": player_path,
		"name": "dup",
		"tweens": [
			{"target": ".", "property": "position", "from": {"x": 0.0, "y": 0.0, "z": 0.0},
			 "to": {"x": 1.0, "y": 0.0, "z": 0.0}, "duration": 0.3},
			{"target": ".", "property": "position", "from": {"x": 1.0, "y": 0.0, "z": 0.0},
			 "to": {"x": 2.0, "y": 0.0, "z": 0.0}, "duration": 0.3},
		],
	})
	assert_is_error(result)
	assert_contains(result.error.message, "Duplicate")
	_remove_node(player_path)


# ─── Auto-create default library ─────────────────────────────────────────────

## Helper: create an AnimationPlayer WITHOUT a default library (the vanilla
## state you get from node_create or dragging one in from the inspector).
func _add_bare_player(player_name: String) -> String:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		return ""
	var player := AnimationPlayer.new()
	player.name = player_name
	scene_root.add_child(player, true)
	player.set_owner(scene_root)
	return McpScenePath.from_node(player, scene_root)


func test_create_animation_auto_attaches_default_library() -> void:
	var path := _add_bare_player("TestBarePlayer1")
	if path.is_empty():
		skip("Scene not ready — _add_bare_player returned empty path")
		return
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(path, scene_root) as AnimationPlayer
	assert_true(not player.has_animation_library(""), "precondition: no default library")

	var result := _handler.create_animation({
		"player_path": path,
		"name": "idle",
		"length": 1.0,
	})
	assert_has_key(result, "data")
	assert_true(result.data.library_created, "library_created should be true on first write")
	assert_true(player.has_animation_library(""), "default library should now exist")
	assert_true(player.has_animation("idle"))

	# Undo should remove both the animation AND the library.
	assert_true(editor_undo(_undo_redo), "undo should succeed")
	assert_true(not player.has_animation("idle"))
	assert_true(not player.has_animation_library(""),
		"undo should also remove the auto-created library")

	# Redo should restore both.
	assert_true(editor_redo(_undo_redo), "redo should succeed")
	assert_true(player.has_animation_library(""))
	assert_true(player.has_animation("idle"))

	_remove_node(path)


func test_create_simple_auto_attaches_default_library() -> void:
	var path := _add_bare_player("TestBarePlayer2")
	if path.is_empty():
		skip("Scene not ready — _add_bare_player returned empty path")
		return
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(path, scene_root) as AnimationPlayer

	var result := _handler.create_simple({
		"player_path": path,
		"name": "slide",
		"tweens": [
			{"target": ".", "property": "position",
			 "from": {"x": 0.0, "y": 0.0, "z": 0.0},
			 "to": {"x": 1.0, "y": 0.0, "z": 0.0}, "duration": 0.3},
		],
	})
	assert_has_key(result, "data")
	assert_true(result.data.library_created)
	assert_true(player.has_animation("slide"))

	assert_true(editor_undo(_undo_redo), "undo should succeed")
	assert_true(not player.has_animation_library(""))
	_remove_node(path)


func test_create_simple_auto_creates_animation_player() -> void:
	## Issue #86: agents hit "Node at /Root/Pivot is not an AnimationPlayer" or
	## "Node not found" when the player doesn't exist yet. The tool now creates
	## one at the given path (parent must exist), bundled into the same undo
	## action so Ctrl-Z rolls back player + library + animation together.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var player_path := "/" + scene_root.name + "/AutoPlayer86"
	if McpScenePath.resolve(player_path, scene_root) != null:
		skip("AutoPlayer86 already exists in scene — rerun after cleanup")
		return

	var result := _handler.create_simple({
		"player_path": player_path,
		"name": "bob",
		"tweens": [
			{"target": ".", "property": "position",
			 "from": {"x": 0.0, "y": 0.0, "z": 0.0},
			 "to": {"x": 0.0, "y": 2.0, "z": 0.0}, "duration": 1.0},
		],
	})
	assert_has_key(result, "data")
	assert_true(result.data.animation_player_created,
		"animation_player_created should be true when the player didn't exist")
	assert_true(result.data.library_created,
		"library_created should be true — fresh player has no library")
	var created := McpScenePath.resolve(player_path, scene_root)
	assert_true(created is AnimationPlayer,
		"AnimationPlayer should exist at %s after create_simple" % player_path)
	assert_true((created as AnimationPlayer).has_animation("bob"))

	# Single Ctrl-Z rolls back everything.
	assert_true(editor_undo(_undo_redo), "undo should succeed")
	assert_true(McpScenePath.resolve(player_path, scene_root) == null,
		"undo should remove the auto-created AnimationPlayer from the scene")


func test_create_simple_rejects_wrong_type_even_when_auto_create_enabled() -> void:
	## Existing error when the path points at a non-AnimationPlayer stays —
	## the caller picked a live node that happens to be a different class.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var decoy := Node.new()
	decoy.name = "Decoy86"
	scene_root.add_child(decoy)
	decoy.owner = scene_root

	var result := _handler.create_simple({
		"player_path": "/" + scene_root.name + "/Decoy86",
		"name": "x",
		"tweens": [
			{"target": ".", "property": "position",
			 "from": {"x": 0}, "to": {"x": 1}, "duration": 1.0},
		],
	})
	assert_is_error(result, ErrorCodes.WRONG_TYPE)
	assert_contains(result.error.message, "not an AnimationPlayer")
	_remove_node("/" + scene_root.name + "/Decoy86")


func test_create_simple_errors_when_parent_missing() -> void:
	## Parent path must exist, matching node_create semantics.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var result := _handler.create_simple({
		"player_path": "/" + scene_root.name + "/NoSuchParent/AutoPlayer",
		"name": "x",
		"tweens": [
			{"target": ".", "property": "position",
			 "from": {"x": 0}, "to": {"x": 1}, "duration": 1.0},
		],
	})
	assert_is_error(result)


func test_create_animation_reports_library_created_false_when_present() -> void:
	var player_path := _add_player("TestLibExists")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.create_animation({
		"player_path": player_path,
		"name": "idle",
		"length": 1.0,
	})
	assert_has_key(result, "data")
	assert_eq(result.data.library_created, false,
		"library_created should be false when the player already has one")
	assert_eq(result.data.animation_player_created, false,
		"animation_player_created should be false when the player already exists")
	_remove_node(player_path)


# ─── auto-create AnimationPlayer ─────────────────────────────────────────────

func test_create_animation_auto_creates_player_when_missing() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var player_path := "/%s/AutoCreatedAP1" % scene_root.name
	assert_true(McpScenePath.resolve(player_path, scene_root) == null,
		"precondition: player path should not resolve yet")

	var result := _handler.create_animation({
		"player_path": player_path,
		"name": "idle",
		"length": 1.0,
	})
	assert_has_key(result, "data")
	assert_eq(result.data.animation_player_created, true,
		"should signal auto-creation in the response")
	assert_eq(result.data.library_created, true,
		"library_created should also be true for a fresh player")

	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	assert_true(player != null, "AnimationPlayer should exist at the requested path")
	assert_true(player.has_animation("idle"))

	_remove_node(player_path)


func test_create_animation_auto_create_is_undoable() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var player_path := "/%s/AutoCreatedAP2" % scene_root.name
	var result := _handler.create_animation({
		"player_path": player_path,
		"name": "idle",
		"length": 1.0,
	})
	assert_eq(result.data.animation_player_created, true)

	# Undo: player AND animation should both vanish in one action.
	assert_true(editor_undo(_undo_redo), "undo should succeed")
	assert_true(McpScenePath.resolve(player_path, scene_root) == null,
		"undo should remove the auto-created player")

	# Redo: player and animation come back.
	assert_true(editor_redo(_undo_redo), "redo should succeed")
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	assert_true(player != null, "redo should restore the player")
	assert_true(player.has_animation("idle"), "redo should restore the animation")

	_remove_node(player_path)


func test_create_animation_errors_when_path_is_wrong_node_type() -> void:
	# If player_path resolves to an existing non-AnimationPlayer node, the
	# original error still fires — we don't clobber another node.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var marker := Node3D.new()
	marker.name = "NotAnAnimPlayer"
	scene_root.add_child(marker)
	marker.set_owner(scene_root)
	var marker_path := "/%s/NotAnAnimPlayer" % scene_root.name

	var result := _handler.create_animation({
		"player_path": marker_path,
		"name": "idle",
		"length": 1.0,
	})
	assert_is_error(result)
	assert_contains(result.error.message, "is not an AnimationPlayer")

	scene_root.remove_child(marker)
	marker.queue_free()


func test_create_animation_errors_when_parent_missing() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var result := _handler.create_animation({
		"player_path": "/%s/MissingParent/AP" % scene_root.name,
		"name": "idle",
		"length": 1.0,
	})
	assert_is_error(result)
	assert_contains(result.error.message, "auto-create")


func test_create_simple_auto_creates_player_and_coerces_vector_values() -> void:
	# Critical for the auto-create flow: coercion uses the would-be parent as
	# the root for resolving target paths, so {x,y,z} dicts still land as
	# Vector3 keyframe values even though the player isn't in the tree yet.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var pivot := Node3D.new()
	pivot.name = "AutoCreateHost"
	scene_root.add_child(pivot)
	pivot.set_owner(scene_root)

	var player_path := "/%s/AutoCreateHost/AP" % scene_root.name
	var result := _handler.create_simple({
		"player_path": player_path,
		"name": "slide",
		"tweens": [
			{"target": "..", "property": "position",
			 "from": {"x": 0.0, "y": 0.0, "z": 0.0},
			 "to": {"x": 1.0, "y": 2.0, "z": 3.0}, "duration": 0.5},
		],
	})
	assert_has_key(result, "data")
	assert_eq(result.data.animation_player_created, true)

	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	assert_true(player != null)
	assert_true(player.has_animation("slide"))
	var anim := player.get_animation("slide")
	# Keyframe value must be a Vector3 — if coercion fell through to pass-
	# through, this would be a Dictionary and animation playback would fail.
	assert_true(anim.track_get_key_value(0, 1) is Vector3,
		"auto-created player should still coerce vector dicts to Vector3")

	scene_root.remove_child(pivot)
	pivot.queue_free()


# ─── animation_play empty name ───────────────────────────────────────────────

func test_play_with_empty_name_delegates_to_godot() -> void:
	# Empty name is forwarded to AnimationPlayer.play("") to resume the
	# currently assigned animation, not merely any entry in the library.
	var player_path := _add_player("TestPlayEmpty")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "idle", "length": 1.0})
	# Empty play resumes the assigned animation; merely creating a library
	# entry does not assign one. Exercise a real paused animation, not Godot's
	# unassigned-player error path.
	var player := EditorInterface.get_edited_scene_root().get_node("TestPlayEmpty") as AnimationPlayer
	player.play("idle")
	player.pause()
	var result := _handler.play({"player_path": player_path, "animation_name": ""})
	assert_has_key(result, "data")
	assert_eq(result.data.undoable, false)
	assert_true(player.is_playing(), "empty-name play must actually resume")
	assert_eq(player.current_animation, "idle")
	_remove_node(player_path)


func test_create_simple_rejects_missing_tween_fields() -> void:
	var player_path := _add_player("TestSimpleMissing")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.create_simple({
		"player_path": player_path,
		"name": "bad",
		"tweens": [{"target": ".", "property": "position"}],  # Missing from/to/duration
	})
	assert_is_error(result)
	_remove_node(player_path)


# ─── Explicit invalid length rejected (not silently auto-computed) ────────────

func test_create_simple_rejects_zero_length() -> void:
	var player_path := _add_player("TestSimpleZeroLen")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.create_simple({
		"player_path": player_path,
		"name": "zerolen",
		"length": 0.0,
		"tweens": [
			{"target": ".", "property": "scale",
			 "from": {"x":1,"y":1,"z":1}, "to": {"x":2,"y":2,"z":2}, "duration": 0.5},
		],
	})
	assert_is_error(result)
	assert_contains(result.error.message, "length")
	_remove_node(player_path)


func test_create_simple_rejects_negative_length() -> void:
	var player_path := _add_player("TestSimpleNegLen")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.create_simple({
		"player_path": player_path,
		"name": "neglen",
		"length": -1.0,
		"tweens": [
			{"target": ".", "property": "scale",
			 "from": {"x":1,"y":1,"z":1}, "to": {"x":2,"y":2,"z":2}, "duration": 0.5},
		],
	})
	assert_is_error(result)
	_remove_node(player_path)


# ─── Library-qualified names round-trip through animation_get ────────────────

func test_get_accepts_library_qualified_name() -> void:
	# When a clip lives in a non-default library, list_animations reports it
	# as "libname/clip". That string should round-trip back into animation_get.
	var player_path := _add_player("TestLibQualified")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer

	# Attach a named library with a clip directly — the handler API targets the
	# default library today; this test covers the read-path robustness only.
	var lib := AnimationLibrary.new()
	var anim := Animation.new()
	anim.length = 1.0
	lib.add_animation(&"idle", anim)
	player.add_animation_library(&"moves", lib)

	var result := _handler.get_animation({
		"player_path": player_path,
		"animation_name": "moves/idle",
	})
	assert_has_key(result, "data", "Qualified name should resolve via animation_get")
	assert_eq(result.data.length, 1.0)
	_remove_node(player_path)


# ─── Track type labels — value / method are distinct, other types honest ────

func test_get_labels_value_and_method_tracks_distinctly() -> void:
	# The previous implementation labeled anything not TYPE_VALUE as "method";
	# this verifies value/method are distinct and that bezier reports honestly.
	var player_path := _add_player("TestTrackLabels")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "mixed", "length": 1.0})

	# Attach a value track and a method track via the public API.
	_handler.add_property_track({
		"player_path": player_path,
		"animation_name": "mixed",
		"track_path": ".:position",
		"keyframes": [{"time": 0.0, "value": {"x": 0.0, "y": 0.0, "z": 0.0}}],
	})
	_handler.add_method_track({
		"player_path": player_path,
		"animation_name": "mixed",
		"target_node_path": ".",
		"keyframes": [{"time": 0.5, "method": "queue_free", "args": []}],
	})

	# Attach a bezier track directly — the write API doesn't produce them, but
	# imported resources or future tools will, and get_animation must label
	# them honestly instead of reporting "method".
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	var anim: Animation = player.get_animation("mixed")
	var bezier_idx := anim.add_track(Animation.TYPE_BEZIER)
	anim.track_set_path(bezier_idx, NodePath(".:rotation"))

	var result := _handler.get_animation({"player_path": player_path, "animation_name": "mixed"})
	assert_eq(result.data.track_count, 3)
	var types: Array = []
	for t in result.data.tracks:
		types.append(t.type)
	assert_contains(types, "value")
	assert_contains(types, "method")
	assert_contains(types, "bezier")
	_remove_node(player_path)


# ============================================================================
# Friction fix: animation_delete
# ============================================================================

func test_delete_animation_basic() -> void:
	var player_path := _add_player("TestDeleteAnim")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "to_delete", "length": 1.0})

	var result := _handler.delete_animation({
		"player_path": player_path, "animation_name": "to_delete",
	})
	assert_has_key(result, "data")
	assert_true(result.data.undoable)

	# Verify it's gone.
	var list_result := _handler.list_animations({"player_path": player_path})
	for anim in list_result.data.animations:
		assert_true(anim.name != "to_delete", "Deleted anim should not appear")

	# Undo should restore it.
	assert_true(editor_undo(_undo_redo), "undo should succeed")
	var list_after := _handler.list_animations({"player_path": player_path})
	var found := false
	for anim in list_after.data.animations:
		if anim.name == "to_delete":
			found = true
	assert_true(found, "Undo should restore deleted animation")

	_remove_node(player_path)


func test_delete_animation_in_non_default_library() -> void:
	# Previously delete only worked for animations in the default library and
	# returned INTERNAL_ERROR "No default library found" for anything else.
	# Now it searches all libraries symmetrically with animation_get / animation_play.
	var player_path := _add_player("TestDeleteNonDefault")
	if player_path.is_empty():
		skip("No scene root — is a scene open?")
		return
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer

	var lib := AnimationLibrary.new()
	var anim := Animation.new()
	anim.length = 0.5
	lib.add_animation(&"idle", anim)
	player.add_animation_library(&"moves", lib)
	assert_true(player.has_animation("moves/idle"), "Setup: library-qualified animation present")

	var result := _handler.delete_animation({
		"player_path": player_path, "animation_name": "moves/idle",
	})
	assert_has_key(result, "data")
	assert_eq(result.data.library_key, "moves")
	assert_false(player.has_animation("moves/idle"), "Animation removed from non-default library")

	# Undo restores it.
	assert_true(editor_undo(_undo_redo), "undo should succeed")
	assert_true(player.has_animation("moves/idle"), "Undo restored library-qualified animation")

	_remove_node(player_path)


func test_delete_animation_not_found() -> void:
	var player_path := _add_player("TestDeleteNotFound")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.delete_animation({
		"player_path": player_path, "animation_name": "nope",
	})
	assert_is_error(result)
	_remove_node(player_path)


# ============================================================================
# Friction fix: animation overwrite
# ============================================================================

func test_create_animation_overwrite() -> void:
	var player_path := _add_player("TestOverwrite")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "overme", "length": 1.0})

	# Without overwrite, duplicate name should fail.
	var fail_result := _handler.create_animation({
		"player_path": player_path, "name": "overme", "length": 2.0,
	})
	assert_is_error(fail_result)

	# With overwrite, it should succeed.
	var result := _handler.create_animation({
		"player_path": player_path, "name": "overme", "length": 2.0, "overwrite": true,
	})
	assert_has_key(result, "data")
	assert_eq(result.data.overwritten, true)
	assert_eq(result.data.length, 2.0)

	_remove_node(player_path)


# ============================================================================
# Friction fix: animation_validate
# ============================================================================

func test_validate_animation_all_valid() -> void:
	var player_path := _add_player("TestValidateOk")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "valid_test", "length": 1.0})
	_handler.add_property_track({
		"player_path": player_path,
		"animation_name": "valid_test",
		"track_path": ".:visible",
		"keyframes": [{"time": 0.0, "value": true}],
	})
	var result := _handler.validate_animation({
		"player_path": player_path, "animation_name": "valid_test",
	})
	assert_has_key(result, "data")
	assert_eq(result.data.valid, true)
	assert_eq(result.data.broken_count, 0)
	assert_eq(result.data.valid_count, 1)
	_remove_node(player_path)


func test_validate_animation_broken_track() -> void:
	var player_path := _add_player("TestValidateBroken")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "broken_test", "length": 1.0})
	_handler.add_property_track({
		"player_path": player_path,
		"animation_name": "broken_test",
		"track_path": "NonExistentNode:visible",
		"keyframes": [{"time": 0.0, "value": true}],
	})
	var result := _handler.validate_animation({
		"player_path": player_path, "animation_name": "broken_test",
	})
	assert_has_key(result, "data")
	assert_eq(result.data.valid, false)
	assert_eq(result.data.broken_count, 1)
	assert_eq(result.data.broken_tracks[0].issue, "node_not_found")
	assert_eq(result.data.broken_tracks[0].node_path, "NonExistentNode")
	_remove_node(player_path)


func test_validate_animation_not_found() -> void:
	var player_path := _add_player("TestValidateNotFound")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	var result := _handler.validate_animation({
		"player_path": player_path, "animation_name": "nope",
	})
	assert_is_error(result)
	_remove_node(player_path)


## Regression: validate_animation must split track paths on the FIRST colon
## (node↔property boundary), not the last. For broken subpath tracks
## (target node missing), the broken_tracks[i].node_path field must be the
## bare node name — not "MissingTarget:modulate" with the property colons
## preserved — otherwise the diagnostic misleads agents debugging missing
## targets. Note: Godot's get_node_or_null strips the ":property" tail
## natively, so the rfind/find difference is only user-visible in this
## broken_tracks payload, not in the valid/broken classification itself.
func test_validate_animation_broken_subpath_reports_clean_node_path() -> void:
	var player_path := _add_player("TestValidateBrokenSubpath")
	if player_path.is_empty():
		skip("Scene not ready — _add_player returned empty path")
		return
	_handler.create_animation({"player_path": player_path, "name": "fade", "length": 0.5})
	_handler.add_property_track({
		"player_path": player_path,
		"animation_name": "fade",
		"track_path": "MissingFadeTarget:modulate:a",
		"keyframes": [
			{"time": 0.0, "value": 0.0},
			{"time": 0.5, "value": 1.0},
		],
	})
	var result := _handler.validate_animation({
		"player_path": player_path, "animation_name": "fade",
	})
	assert_has_key(result, "data")
	assert_eq(result.data.broken_count, 1)
	assert_eq(result.data.broken_tracks[0].node_path, "MissingFadeTarget",
		"broken node_path must be the bare node name — not 'MissingFadeTarget:modulate'")
	_remove_node(player_path)


# ─── animation_preset_* — shared helpers ─────────────────────────────────────

## Add a sibling node to the scene_root. The preset tools resolve target_path
## against the player's root_node (default "..") which is the scene_root when
## the player lives directly under it — so target_path is just the sibling's name.
func _add_sibling(node: Node, sibling_name: String) -> Node:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		return null
	node.name = sibling_name
	scene_root.add_child(node)
	node.owner = scene_root
	return node


func _fetch_anim(player_path: String, anim_name: String) -> Animation:
	var scene_root := EditorInterface.get_edited_scene_root()
	var player := McpScenePath.resolve(player_path, scene_root) as AnimationPlayer
	if player == null or not player.has_animation(anim_name):
		return null
	return player.get_animation(anim_name)


# ─── animation_preset_fade ────────────────────────────────────────────────────

func test_preset_fade_basic_in() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var sprite: Sprite2D = _add_sibling(Sprite2D.new(), "FadeTarget") as Sprite2D
	var player_path := _add_player("TestPresetFadeIn")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/FadeTarget")
		skip("Scene not ready")
		return
	var result := _handler.preset_fade({
		"player_path": player_path,
		"target_path": "FadeTarget",
		"mode": "in",
		"duration": 0.5,
	})
	assert_has_key(result, "data")
	assert_eq(result.data.animation_name, "fade_in")
	assert_eq(result.data.track_count, 1)
	assert_eq(result.data.length, 0.5)
	assert_true(result.data.undoable)

	# Verify the stored keyframes are floats (alpha sub-property),
	# not raw dicts — guarded against coercion regressions.
	var anim := _fetch_anim(player_path, "fade_in")
	assert_true(anim != null, "animation should exist")
	var start_v = anim.track_get_key_value(0, 0)
	var end_v = anim.track_get_key_value(0, 1)
	assert_true(start_v is float, "start alpha should be float, got %s" % typeof(start_v))
	assert_true(end_v is float, "end alpha should be float, got %s" % typeof(end_v))
	assert_eq(float(start_v), 0.0)
	assert_eq(float(end_v), 1.0)
	# Track path should include the :a sub-property so only alpha changes.
	var track_path := String(anim.track_get_path(0))
	assert_true(track_path.ends_with(":modulate:a"),
		"expected fade track to target modulate:a, got '%s'" % track_path)

	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/FadeTarget")


func test_preset_fade_out_reverses_alpha() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var sprite: Sprite2D = _add_sibling(Sprite2D.new(), "FadeOutTarget") as Sprite2D
	var player_path := _add_player("TestPresetFadeOut")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/FadeOutTarget")
		skip("Scene not ready")
		return
	_handler.preset_fade({
		"player_path": player_path,
		"target_path": "FadeOutTarget",
		"mode": "out",
	})
	var anim := _fetch_anim(player_path, "fade_out")
	assert_eq(float(anim.track_get_key_value(0, 0)), 1.0)
	assert_eq(float(anim.track_get_key_value(0, 1)), 0.0)
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/FadeOutTarget")


func test_preset_fade_rejects_target_without_modulate() -> void:
	# A plain Node3D has no modulate property — the handler must reject it
	# rather than silently building a broken track.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var n3d: Node3D = _add_sibling(Node3D.new(), "NoModulateTarget") as Node3D
	var player_path := _add_player("TestPresetFadeReject")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/NoModulateTarget")
		skip("Scene not ready")
		return
	var result := _handler.preset_fade({
		"player_path": player_path,
		"target_path": "NoModulateTarget",
		"mode": "in",
	})
	assert_is_error(result)
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/NoModulateTarget")


func test_preset_fade_invalid_mode() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var sprite: Sprite2D = _add_sibling(Sprite2D.new(), "FadeBadMode") as Sprite2D
	var player_path := _add_player("TestPresetFadeBadMode")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/FadeBadMode")
		skip("Scene not ready")
		return
	var result := _handler.preset_fade({
		"player_path": player_path,
		"target_path": "FadeBadMode",
		"mode": "wobble",
	})
	assert_is_error(result, ErrorCodes.VALUE_OUT_OF_RANGE)
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/FadeBadMode")


# ─── animation_preset_slide ───────────────────────────────────────────────────

func test_preset_slide_2d_stores_vector2() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var target: Node2D = _add_sibling(Node2D.new(), "Slide2D") as Node2D
	target.position = Vector2(100, 50)
	var player_path := _add_player("TestPresetSlide2D")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/Slide2D")
		skip("Scene not ready")
		return
	var result := _handler.preset_slide({
		"player_path": player_path,
		"target_path": "Slide2D",
		"direction": "left",
		"mode": "in",
		"distance": 200.0,
		"duration": 0.4,
	})
	assert_has_key(result, "data")
	assert_eq(result.data.animation_name, "slide_in_left")
	var anim := _fetch_anim(player_path, "slide_in_left")
	var start_v = anim.track_get_key_value(0, 0)
	var end_v = anim.track_get_key_value(0, 1)
	assert_true(start_v is Vector2, "2D slide start should be Vector2, got %s" % typeof(start_v))
	assert_true(end_v is Vector2, "2D slide end should be Vector2")
	# mode=in, direction=left: starts at current - (200, 0), ends at current.
	assert_eq((start_v as Vector2).x, -100.0)  # 100 + (-200)
	assert_eq((end_v as Vector2).x, 100.0)
	assert_eq((end_v as Vector2).y, 50.0)
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/Slide2D")


func test_preset_slide_3d_stores_vector3() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var target: Node3D = _add_sibling(Node3D.new(), "Slide3D") as Node3D
	target.position = Vector3.ZERO
	var player_path := _add_player("TestPresetSlide3D")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/Slide3D")
		skip("Scene not ready")
		return
	# direction=up, mode=out: Node3D up = +y, so end = (0, 1, 0)
	var result := _handler.preset_slide({
		"player_path": player_path,
		"target_path": "Slide3D",
		"direction": "up",
		"mode": "out",
		"distance": 1.0,
	})
	assert_has_key(result, "data")
	var anim := _fetch_anim(player_path, "slide_out_up")
	var end_v = anim.track_get_key_value(0, 1)
	assert_true(end_v is Vector3, "3D slide end should be Vector3, got %s" % typeof(end_v))
	assert_eq((end_v as Vector3).y, 1.0)
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/Slide3D")


func test_preset_slide_rejects_non_transform_node() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var target: Node = _add_sibling(Node.new(), "SlideBadTarget")
	var player_path := _add_player("TestPresetSlideBad")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/SlideBadTarget")
		skip("Scene not ready")
		return
	var result := _handler.preset_slide({
		"player_path": player_path,
		"target_path": "SlideBadTarget",
		"direction": "left",
	})
	assert_is_error(result)
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/SlideBadTarget")


func test_preset_slide_invalid_direction() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var target: Node2D = _add_sibling(Node2D.new(), "SlideDir") as Node2D
	var player_path := _add_player("TestPresetSlideDir")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/SlideDir")
		skip("Scene not ready")
		return
	var result := _handler.preset_slide({
		"player_path": player_path,
		"target_path": "SlideDir",
		"direction": "sideways",
	})
	assert_is_error(result)
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/SlideDir")


# ─── animation_preset_shake ───────────────────────────────────────────────────

func test_preset_shake_seed_is_deterministic() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var target: Node2D = _add_sibling(Node2D.new(), "Shaker") as Node2D
	target.position = Vector2(10, 20)
	var player_path := _add_player("TestPresetShake")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/Shaker")
		skip("Scene not ready")
		return

	# First run.
	var r1 := _handler.preset_shake({
		"player_path": player_path,
		"target_path": "Shaker",
		"intensity": 5.0,
		"duration": 0.2,
		"frequency": 20.0,
		"seed": 42,
		"animation_name": "shake_a",
	})
	assert_has_key(r1, "data")
	var anim_a := _fetch_anim(player_path, "shake_a")
	var vals_a: Array = []
	for i in range(anim_a.track_get_key_count(0)):
		vals_a.append(anim_a.track_get_key_value(0, i))

	# Second run, same seed, different name.
	_handler.preset_shake({
		"player_path": player_path,
		"target_path": "Shaker",
		"intensity": 5.0,
		"duration": 0.2,
		"frequency": 20.0,
		"seed": 42,
		"animation_name": "shake_b",
	})
	var anim_b := _fetch_anim(player_path, "shake_b")
	var vals_b: Array = []
	for i in range(anim_b.track_get_key_count(0)):
		vals_b.append(anim_b.track_get_key_value(0, i))

	assert_eq(vals_a.size(), vals_b.size())
	for i in range(vals_a.size()):
		assert_true(vals_a[i] is Vector2, "shake 2D keyframe should be Vector2")
		assert_eq(vals_a[i], vals_b[i],
			"same-seed shakes should produce identical keyframe %d" % i)

	# First and last keyframe are at-rest (node's current position).
	assert_eq(vals_a[0], target.position)
	assert_eq(vals_a[vals_a.size() - 1], target.position)

	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/Shaker")


func test_preset_shake_3d_stores_vector3() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var target: Node3D = _add_sibling(Node3D.new(), "Shake3D") as Node3D
	var player_path := _add_player("TestPresetShake3D")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/Shake3D")
		skip("Scene not ready")
		return
	_handler.preset_shake({
		"player_path": player_path,
		"target_path": "Shake3D",
		"seed": 7,
	})
	var anim := _fetch_anim(player_path, "shake")
	# Sample a middle keyframe (0 and last are at-rest).
	var mid = anim.track_get_key_value(0, 1)
	assert_true(mid is Vector3, "3D shake keyframe should be Vector3, got %s" % typeof(mid))
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/Shake3D")


# ─── animation_preset_pulse ───────────────────────────────────────────────────

func test_preset_pulse_2d_three_keyframes() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var target: Node2D = _add_sibling(Node2D.new(), "Pulser") as Node2D
	var player_path := _add_player("TestPresetPulse")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/Pulser")
		skip("Scene not ready")
		return
	var result := _handler.preset_pulse({
		"player_path": player_path,
		"target_path": "Pulser",
		"from_scale": 1.0,
		"to_scale": 1.2,
		"duration": 0.4,
	})
	assert_has_key(result, "data")
	var anim := _fetch_anim(player_path, "pulse")
	assert_eq(anim.track_get_key_count(0), 3)
	var k0 = anim.track_get_key_value(0, 0)
	var k1 = anim.track_get_key_value(0, 1)
	var k2 = anim.track_get_key_value(0, 2)
	assert_true(k0 is Vector2 and k1 is Vector2 and k2 is Vector2,
		"2D pulse keyframes should be Vector2")
	# Vector2 components are float32 — compare approximately.
	assert_true(is_equal_approx((k0 as Vector2).x, 1.0))
	assert_true(is_equal_approx((k1 as Vector2).x, 1.2))
	assert_true(is_equal_approx((k2 as Vector2).x, 1.0))
	# Peak sits at the midpoint.
	assert_true(is_equal_approx(anim.track_get_key_time(0, 1), 0.2))
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/Pulser")


func test_preset_pulse_3d_stores_vector3() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var target: Node3D = _add_sibling(Node3D.new(), "Pulse3D") as Node3D
	var player_path := _add_player("TestPresetPulse3D")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/Pulse3D")
		skip("Scene not ready")
		return
	_handler.preset_pulse({
		"player_path": player_path,
		"target_path": "Pulse3D",
	})
	var anim := _fetch_anim(player_path, "pulse")
	var peak = anim.track_get_key_value(0, 1)
	assert_true(peak is Vector3, "3D pulse peak should be Vector3, got %s" % typeof(peak))
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/Pulse3D")


# ─── animation_preset_* — shared behaviors ───────────────────────────────────

func test_preset_overwrite_required_for_second_call() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var sprite: Sprite2D = _add_sibling(Sprite2D.new(), "OverwriteTarget") as Sprite2D
	var player_path := _add_player("TestPresetOverwrite")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/OverwriteTarget")
		skip("Scene not ready")
		return
	var r1 := _handler.preset_fade({
		"player_path": player_path, "target_path": "OverwriteTarget", "mode": "in",
	})
	assert_has_key(r1, "data")
	# Second call with same (auto-derived) name errors without overwrite.
	var r2 := _handler.preset_fade({
		"player_path": player_path, "target_path": "OverwriteTarget", "mode": "in",
	})
	assert_is_error(r2)
	# With overwrite=true, it succeeds.
	var r3 := _handler.preset_fade({
		"player_path": player_path, "target_path": "OverwriteTarget", "mode": "in",
		"overwrite": true, "duration": 0.25,
	})
	assert_has_key(r3, "data")
	assert_eq(r3.data.overwritten, true)
	assert_eq(r3.data.length, 0.25)
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/OverwriteTarget")


func test_preset_fade_missing_target() -> void:
	var player_path := _add_player("TestPresetMissingTarget")
	if player_path.is_empty():
		skip("Scene not ready")
		return
	var result := _handler.preset_fade({
		"player_path": player_path,
		"target_path": "NoSuchNode",
		"mode": "in",
	})
	assert_is_error(result, ErrorCodes.INVALID_PARAMS)
	# Error must teach both supported path conventions so callers can pick the
	# right one without spelunking docs (issue #328).
	var msg := String(result.error.message)
	assert_true(msg.contains("root_node"), "missing root_node hint: %s" % msg)
	assert_true(msg.contains("scene-absolute") or msg.contains("/Main"),
		"missing scene-absolute path hint: %s" % msg)
	_remove_node(player_path)


func test_preset_refuses_targets_outside_the_edited_scene() -> void:
	## A preset would animate whatever it resolves, and both path spellings can
	## reach editor nodes: `..` past the scene root, and an absolute SceneTree
	## path through ScenePath's fallback.
	var scene_root := EditorInterface.get_edited_scene_root()
	var player_path := _add_player("TestPresetOutsideScene")
	if scene_root == null or player_path.is_empty():
		skip("Scene not ready")
		return
	var editor_control := EditorInterface.get_base_control()
	for target_path: String in ["..", String(editor_control.get_path())]:
		var result := _handler.preset_fade({"player_path": player_path, "target_path": target_path, "mode": "in"})
		assert_is_error(result, ErrorCodes.NODE_NOT_FOUND)
		if result.has("error"):
			assert_contains(result.error.message, "inside the edited scene")
	assert_eq(_fetch_anim(player_path, "fade_in"), null, "No animation is authored for a refused target")
	_remove_node(player_path)


# Issue #328 — preset target_path accepts scene-absolute paths and converts
# them to player-root-relative track paths. Mirrors how every other scene
# tool takes /Main/Foo paths so callers don't need to remember an animation-
# specific convention.

func test_preset_fade_accepts_scene_absolute_target() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	_add_sibling(Sprite2D.new(), "AbsFadeTarget")
	var player_path := _add_player("TestPresetFadeAbs")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/AbsFadeTarget")
		skip("Scene not ready")
		return
	var abs_target := "/" + scene_root.name + "/AbsFadeTarget"
	var result := _handler.preset_fade({
		"player_path": player_path,
		"target_path": abs_target,
		"mode": "in",
	})
	assert_has_key(result, "data")
	# Track path must end up relative to the player's root_node — bare sibling
	# name "AbsFadeTarget", NOT the absolute "/Main/AbsFadeTarget" that would
	# never resolve at playback.
	var anim := _fetch_anim(player_path, "fade_in")
	assert_true(anim != null, "animation should exist")
	var track_path := String(anim.track_get_path(0))
	assert_eq(track_path, "AbsFadeTarget:modulate:a",
		"absolute target_path must convert to root_node-relative track path, got '%s'" % track_path)
	_remove_node(player_path)
	_remove_node(abs_target)


func test_preset_pulse_accepts_scene_absolute_target() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	_add_sibling(Node2D.new(), "AbsPulser")
	var player_path := _add_player("TestPresetPulseAbs")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/AbsPulser")
		skip("Scene not ready")
		return
	var abs_target := "/" + scene_root.name + "/AbsPulser"
	var result := _handler.preset_pulse({
		"player_path": player_path,
		"target_path": abs_target,
	})
	assert_has_key(result, "data")
	var anim := _fetch_anim(player_path, "pulse")
	var track_path := String(anim.track_get_path(0))
	assert_eq(track_path, "AbsPulser:scale",
		"absolute target_path must convert to root_node-relative track path, got '%s'" % track_path)
	_remove_node(player_path)
	_remove_node(abs_target)


func test_preset_slide_accepts_scene_absolute_target() -> void:
	# Slide-specific positive coverage for the scene-absolute path shape —
	# the other presets (fade/shake/pulse) all assert the converted track
	# path explicitly; without this, a slide regression in absolute-path
	# handling would slip through.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	_add_sibling(Node2D.new(), "AbsSlider")
	var player_path := _add_player("TestPresetSlideAbs")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/AbsSlider")
		skip("Scene not ready")
		return
	var abs_target := "/" + scene_root.name + "/AbsSlider"
	var result := _handler.preset_slide({
		"player_path": player_path,
		"target_path": abs_target,
		"direction": "left",
	})
	assert_has_key(result, "data")
	var anim := _fetch_anim(player_path, "slide_in_left")
	assert_true(anim != null, "animation should exist")
	var track_path := String(anim.track_get_path(0))
	assert_eq(track_path, "AbsSlider:position",
		"absolute target_path must convert to root_node-relative track path, got '%s'" % track_path)
	_remove_node(player_path)
	_remove_node(abs_target)


func test_preset_slide_accepts_target_outside_root_node() -> void:
	# Scene-absolute paths that resolve to a node outside the player's
	# root_node subtree are permitted: get_path_to yields a `..`-prefixed
	# track path, which Godot's animation engine resolves the same way the
	# relative `../Foreign` form already does. Asymmetry between the
	# absolute and relative path shapes would surprise callers.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	# Build a sibling subtree whose AnimationPlayer's root_node only sees
	# its own children. Player at /Main/SubAnimRoot/Player; foreign target
	# at /Main/Foreign — outside SubAnimRoot.
	var sub_root := Node2D.new()
	sub_root.name = "SubAnimRoot"
	scene_root.add_child(sub_root)
	sub_root.owner = scene_root
	var player := AnimationPlayer.new()
	player.name = "PlayerAbs"
	player.add_animation_library("", AnimationLibrary.new())
	sub_root.add_child(player)
	player.set_owner(scene_root)
	_add_sibling(Node2D.new(), "ForeignTarget")

	var result := _handler.preset_slide({
		"player_path": "/" + scene_root.name + "/SubAnimRoot/PlayerAbs",
		"target_path": "/" + scene_root.name + "/ForeignTarget",
		"direction": "left",
	})
	assert_has_key(result, "data")
	var anim := player.get_animation("slide_in_left")
	assert_true(anim != null, "animation should exist")
	var track_path := String(anim.track_get_path(0))
	# get_path_to walks up out of SubAnimRoot and back down to ForeignTarget.
	assert_eq(track_path, "../ForeignTarget:position",
		"abs target outside root_node must produce a `..`-prefixed track path, got '%s'" % track_path)

	_remove_node("/" + scene_root.name + "/SubAnimRoot")
	_remove_node("/" + scene_root.name + "/ForeignTarget")


func test_preset_fade_accepts_target_equal_to_root_node() -> void:
	# Edge case: target_path resolves to the player's root_node itself.
	# Animation tracks resolve "." against root_node, so the derived track
	# path must be ".:modulate:a" — anything else (empty, leading slash) is
	# silently broken at playback.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	# Player's default root_node is its parent — the scene root. The scene
	# root in this project is a Node3D, which has no `modulate`, so use a
	# Sprite2D parented under a CanvasItem to give the player a modulate-
	# carrying root_node.
	var holder := CanvasGroup.new()
	holder.name = "FadeRootHolder"
	scene_root.add_child(holder)
	holder.owner = scene_root
	var player := AnimationPlayer.new()
	player.name = "PlayerForRoot"
	player.add_animation_library("", AnimationLibrary.new())
	holder.add_child(player)
	player.set_owner(scene_root)

	var abs_target := "/" + scene_root.name + "/FadeRootHolder"
	var result := _handler.preset_fade({
		"player_path": "/" + scene_root.name + "/FadeRootHolder/PlayerForRoot",
		"target_path": abs_target,
		"mode": "in",
	})
	assert_has_key(result, "data")
	var anim := player.get_animation("fade_in")
	assert_true(anim != null, "animation should exist")
	var track_path := String(anim.track_get_path(0))
	assert_eq(track_path, ".:modulate:a",
		"target equal to root_node must yield '.' track path, got '%s'" % track_path)

	_remove_node("/" + scene_root.name + "/FadeRootHolder")


func test_preset_shake_accepts_scene_absolute_target() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	_add_sibling(Node2D.new(), "AbsShaker")
	var player_path := _add_player("TestPresetShakeAbs")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/AbsShaker")
		skip("Scene not ready")
		return
	var abs_target := "/" + scene_root.name + "/AbsShaker"
	var result := _handler.preset_shake({
		"player_path": player_path,
		"target_path": abs_target,
		"duration": 0.2,
		"frequency": 20.0,
		"seed": 1,
	})
	assert_has_key(result, "data")
	var anim := _fetch_anim(player_path, "shake")
	var track_path := String(anim.track_get_path(0))
	assert_eq(track_path, "AbsShaker:position",
		"absolute target_path must convert to root_node-relative track path, got '%s'" % track_path)
	_remove_node(player_path)
	_remove_node(abs_target)


func test_auto_create_player_missing_parent_is_node_not_found() -> void:
	## Parity with the seven sibling parent resolutions: a missing parent
	## is NODE_NOT_FOUND, not INVALID_PARAMS.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var missing_player_path := "/%s/NoSuchParentNode/AutoPlayerProbe" % scene_root.name
	var result := _handler.create_simple({
		"player_path": missing_player_path,
		"name": "probe",
		"tweens": [
			{"target": ".", "property": "position",
			 "from": {"x": 0.0, "y": 0.0, "z": 0.0},
			 "to": {"x": 1.0, "y": 0.0, "z": 0.0}, "duration": 0.5},
		],
	})
	assert_is_error(result, ErrorCodes.NODE_NOT_FOUND)
	assert_contains(result.error.message, "Cannot auto-create AnimationPlayer")
	assert_contains(result.error.message, missing_player_path,
		"error must name the failing player_path")


# ─── Value coercion — extended types ─────────────────────────────────────────

func test_coerce_quaternion_shapes() -> void:
	var from_dict := AnimationValues.coerce_for_type(
		{"x": 0.0, "y": 0.0, "z": 0.0, "w": 1.0}, TYPE_QUATERNION, "quaternion")
	assert_false(from_dict.has("error"), "quaternion dict must coerce: %s" % str(from_dict))
	assert_true(from_dict.ok is Quaternion, "dict must coerce to Quaternion")
	assert_true((from_dict.ok as Quaternion).is_equal_approx(Quaternion.IDENTITY))
	var from_array := AnimationValues.coerce_for_type([0.0, 0.0, 0.0, 1.0], TYPE_QUATERNION, "quaternion")
	assert_true(from_array.ok is Quaternion, "array must coerce to Quaternion")
	var bad := AnimationValues.coerce_for_type({"x": 0.0, "y": 0.0, "z": 0.0}, TYPE_QUATERNION, "quaternion")
	assert_true(bad.has("error"), "a quaternion without w must be rejected")


func test_coerce_vector3i_shapes() -> void:
	var from_dict := AnimationValues.coerce_for_type({"x": 1, "y": 2, "z": 3}, TYPE_VECTOR3I, "cell")
	assert_false(from_dict.has("error"), "Vector3i dict must coerce: %s" % str(from_dict))
	assert_true(from_dict.ok is Vector3i, "dict must coerce to Vector3i")
	assert_eq(from_dict.ok, Vector3i(1, 2, 3))
	var from_array := AnimationValues.coerce_for_type([4, 5, 6], TYPE_VECTOR3I, "cell")
	assert_eq(from_array.ok, Vector3i(4, 5, 6))
	var bad := AnimationValues.coerce_for_type({"x": 1, "y": 2}, TYPE_VECTOR3I, "cell")
	assert_true(bad.has("error"), "a Vector3i without z must be rejected")


func test_coerce_basis_shapes() -> void:
	var dict_shape := AnimationValues.coerce_for_type({
		"x": {"x": 2.0, "y": 0.0, "z": 0.0},
		"y": {"x": 0.0, "y": 1.0, "z": 0.0},
		"z": {"x": 0.0, "y": 0.0, "z": 1.0},
	}, TYPE_BASIS, "basis")
	assert_false(dict_shape.has("error"), "basis dict must coerce: %s" % str(dict_shape))
	assert_true(dict_shape.ok is Basis, "dict must coerce to Basis")
	assert_true((dict_shape.ok as Basis).get_scale().is_equal_approx(Vector3(2, 1, 1)))
	var array_shape := AnimationValues.coerce_for_type(
		[[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]], TYPE_BASIS, "basis")
	assert_true(array_shape.ok is Basis, "nested array must coerce to Basis")
	var bad := AnimationValues.coerce_for_type({
		"x": {"x": 1.0, "y": 0.0, "z": 0.0},
		"y": {"x": 0.0, "y": 1.0, "z": 0.0},
	}, TYPE_BASIS, "basis")
	assert_true(bad.has("error"), "a basis without a z axis must be rejected")


func test_coerce_transform3d_shapes() -> void:
	var canonical := AnimationValues.coerce_for_type({
		"basis": {"x": {"x": 1.0, "y": 0.0, "z": 0.0},
			"y": {"x": 0.0, "y": 1.0, "z": 0.0}, "z": {"x": 0.0, "y": 0.0, "z": 1.0}},
		"origin": {"x": 1.0, "y": 2.0, "z": 3.0},
	}, TYPE_TRANSFORM3D, "transform")
	assert_false(canonical.has("error"), "canonical transform must coerce: %s" % str(canonical))
	assert_true(canonical.ok is Transform3D, "canonical shape must coerce to Transform3D")
	assert_eq((canonical.ok as Transform3D).origin, Vector3(1, 2, 3))
	var ergonomic := AnimationValues.coerce_for_type(
		{"position": [1.0, 2.0, 3.0], "rotation_degrees": [0.0, 90.0, 0.0], "scale": [2.0, 2.0, 2.0]},
		TYPE_TRANSFORM3D, "transform")
	assert_true(ergonomic.ok is Transform3D, "ergonomic shape must coerce to Transform3D")
	assert_eq((ergonomic.ok as Transform3D).origin, Vector3(1, 2, 3))
	assert_true(
		(ergonomic.ok as Transform3D).basis.get_scale().is_equal_approx(Vector3(2, 2, 2)),
		"scale must be applied to the ergonomic shape")
	var position_only := AnimationValues.coerce_for_type(
		{"position": {"x": 5.0, "y": 0.0, "z": 0.0}}, TYPE_TRANSFORM3D, "transform")
	assert_true(position_only.ok is Transform3D, "a bare position must be a valid transform")
	assert_eq((position_only.ok as Transform3D).origin, Vector3(5, 0, 0))
	## Rotation + non-uniform scale must scale in the rotated (local) axes; a
	## global-axis scale would skew the basis.
	var rotated_scaled := AnimationValues.coerce_for_type(
		{"position": [0.0, 0.0, 0.0], "rotation_degrees": [0.0, 45.0, 0.0], "scale": [2.0, 1.0, 1.0]},
		TYPE_TRANSFORM3D, "transform")
	assert_true(rotated_scaled.ok is Transform3D, "rotated non-uniform scale must coerce")
	var rotated_basis: Basis = (rotated_scaled.ok as Transform3D).basis
	var plain_basis := Basis.from_euler(Vector3(0.0, deg_to_rad(45.0), 0.0))
	assert_true(
		rotated_basis.x.normalized().is_equal_approx(plain_basis.x.normalized()),
		"local scale must keep the x axis direction, got %s vs %s" % [str(rotated_basis.x), str(plain_basis.x)]
	)
	assert_true(absf(rotated_basis.x.length() - 2.0) < 0.001, "the x axis must carry the x scale")
	assert_true(absf(rotated_basis.y.length() - 1.0) < 0.001, "the y axis must stay unscaled")
	var bad := AnimationValues.coerce_for_type(
		{"basis": {"x": {"x": 1.0, "y": 0.0, "z": 0.0}}}, TYPE_TRANSFORM3D, "transform")
	assert_true(bad.has("error"), "a basis without an origin must be rejected")


func test_coerce_rect2_and_aabb_shapes() -> void:
	var rect := AnimationValues.coerce_for_type(
		{"position": {"x": 1.0, "y": 2.0}, "size": {"x": 8.0, "y": 4.0}}, TYPE_RECT2, "region_rect")
	assert_false(rect.has("error"), "rect dict must coerce: %s" % str(rect))
	assert_true(rect.ok is Rect2, "dict must coerce to Rect2")
	assert_eq(rect.ok, Rect2(1, 2, 8, 4))
	var rect_array := AnimationValues.coerce_for_type([0.0, 0.0, 4.0, 6.0], TYPE_RECT2, "region_rect")
	assert_true(rect_array.ok is Rect2, "array must coerce to Rect2")
	assert_eq(rect_array.ok, Rect2(0, 0, 4, 6))
	var aabb := AnimationValues.coerce_for_type(
		{"position": {"x": 0.0, "y": 0.0, "z": 0.0}, "size": {"x": 1.0, "y": 2.0, "z": 3.0}},
		TYPE_AABB, "custom_aabb")
	assert_false(aabb.has("error"), "AABB dict must coerce: %s" % str(aabb))
	assert_true(aabb.ok is AABB, "dict must coerce to AABB")
	assert_eq((aabb.ok as AABB).size, Vector3(1, 2, 3))
	var aabb_array := AnimationValues.coerce_for_type(
		[0.0, 0.0, 0.0, 1.0, 1.0, 1.0], TYPE_AABB, "custom_aabb")
	assert_eq((aabb_array.ok as AABB).size, Vector3.ONE)
	var bad_rect := AnimationValues.coerce_for_type(
		{"position": {"x": 0.0, "y": 0.0}}, TYPE_RECT2, "region_rect")
	assert_true(bad_rect.has("error"), "a Rect2 without size must be rejected")


func test_coerce_node_path_and_string_name() -> void:
	var node_path := AnimationValues.coerce_for_type("Player/Camera", TYPE_NODE_PATH, "root_node")
	assert_false(node_path.has("error"), "NodePath string must coerce: %s" % str(node_path))
	assert_true(node_path.ok is NodePath, "string must coerce to NodePath")
	assert_eq(str(node_path.ok), "Player/Camera")
	var string_name := AnimationValues.coerce_for_type("idle", TYPE_STRING_NAME, "name")
	assert_true(string_name.ok is StringName, "string must coerce to StringName")
	assert_eq(str(string_name.ok), "idle")
	var bad := AnimationValues.coerce_for_type(42, TYPE_NODE_PATH, "root_node")
	assert_true(bad.has("error"), "a non-string NodePath must be rejected")


func test_add_property_track_coerces_transform3d_rect2_and_aabb() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var cube: Node3D = _add_sibling(Node3D.new(), "CoerceXform") as Node3D
	var sprite: Sprite2D = _add_sibling(Sprite2D.new(), "CoerceRect") as Sprite2D
	var mesh: MeshInstance3D = _add_sibling(MeshInstance3D.new(), "CoerceAabb") as MeshInstance3D
	var player_path := _add_player("TestCoerceExtended")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/CoerceXform")
		_remove_node("/" + scene_root.name + "/CoerceRect")
		_remove_node("/" + scene_root.name + "/CoerceAabb")
		skip("Scene not ready")
		return
	_handler.create_animation({"player_path": player_path, "name": "coerce", "length": 1.0})

	_handler.add_property_track({
		"player_path": player_path,
		"animation_name": "coerce",
		"track_path": "CoerceXform:transform",
		"keyframes": [
			{"time": 0.0, "value": {"position": [0.0, 0.0, 0.0]}},
			{"time": 1.0, "value": {"position": [1.0, 2.0, 3.0]}},
		],
	})
	_handler.add_property_track({
		"player_path": player_path,
		"animation_name": "coerce",
		"track_path": "CoerceRect:region_rect",
		"keyframes": [
			{"time": 0.0, "value": {"position": [0.0, 0.0], "size": [8.0, 4.0]}},
			{"time": 1.0, "value": [1.0, 1.0, 16.0, 8.0]},
		],
	})
	_handler.add_property_track({
		"player_path": player_path,
		"animation_name": "coerce",
		"track_path": "CoerceAabb:custom_aabb",
		"keyframes": [
			{"time": 0.0, "value": {"position": [0.0, 0.0, 0.0], "size": [1.0, 1.0, 1.0]}},
			{"time": 1.0, "value": [0.0, 0.0, 0.0, 2.0, 2.0, 2.0]},
		],
	})

	var anim := _fetch_anim(player_path, "coerce")
	assert_true(anim != null, "the coerce clip must exist")
	var xform_value = anim.track_get_key_value(0, 1)
	assert_true(xform_value is Transform3D,
		"transform key must coerce to Transform3D, got %s" % type_string(typeof(xform_value)))
	assert_eq((xform_value as Transform3D).origin, Vector3(1, 2, 3))
	var rect_value = anim.track_get_key_value(1, 1)
	assert_true(rect_value is Rect2,
		"region_rect key must coerce to Rect2, got %s" % type_string(typeof(rect_value)))
	assert_eq(rect_value, Rect2(1, 1, 16, 8))
	var aabb_value = anim.track_get_key_value(2, 1)
	assert_true(aabb_value is AABB,
		"custom_aabb key must coerce to AABB, got %s" % type_string(typeof(aabb_value)))
	assert_eq((aabb_value as AABB).size, Vector3(2, 2, 2))
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/CoerceXform")
	_remove_node("/" + scene_root.name + "/CoerceRect")
	_remove_node("/" + scene_root.name + "/CoerceAabb")


func test_add_property_track_rejects_bad_quaternion() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var cube: Node3D = _add_sibling(Node3D.new(), "CoerceBadQuat") as Node3D
	var player_path := _add_player("TestCoerceBadQuat")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/CoerceBadQuat")
		skip("Scene not ready")
		return
	_handler.create_animation({"player_path": player_path, "name": "bad", "length": 1.0})
	var result := _handler.add_property_track({
		"player_path": player_path,
		"animation_name": "bad",
		"track_path": "CoerceBadQuat:quaternion",
		"keyframes": [
			{"time": 0.0, "value": {"x": 0.0, "y": 0.0, "z": 0.0}},
			{"time": 1.0, "value": {"x": 0.0, "y": 0.0, "z": 0.0}},
		],
	})
	assert_is_error(result, ErrorCodes.INVALID_PARAMS)
	assert_contains(result.error.message, "Quaternion")
	var anim := _fetch_anim(player_path, "bad")
	assert_eq(anim.get_track_count(), 0, "a rejected track must not be added")
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/CoerceBadQuat")


# ─── typed value boundaries: Vector3i range + quaternion rotation contract ───

func test_coerce_vector3i_rejects_out_of_range_and_nonfinite() -> void:
	## GDScript's int() wraps 2147483648 to -2147483648 and zeroes 1e40, so the
	## int32 range is validated before conversion (dsarno's native probe).
	var over_max := AnimationValues.coerce_for_type([2147483648, 0, 0], TYPE_VECTOR3I, "cell")
	assert_true(over_max.has("error"), "2147483648 must be refused, got %s" % str(over_max))
	var huge := AnimationValues.coerce_for_type([1e40, 0, 0], TYPE_VECTOR3I, "cell")
	assert_true(huge.has("error"), "1e40 must be refused, got %s" % str(huge))
	var nonfinite := AnimationValues.coerce_for_type({"x": NAN, "y": 0, "z": 0}, TYPE_VECTOR3I, "cell")
	assert_true(nonfinite.has("error"), "a NaN component must be refused")
	var bounds := AnimationValues.coerce_for_type([2147483647, -2147483648, 0], TYPE_VECTOR3I, "cell")
	assert_false(bounds.has("error"), "int32 bounds must be accepted: %s" % str(bounds))
	assert_eq(bounds.ok, Vector3i(2147483647, -2147483648, 0))
	var truncated := AnimationValues.coerce_for_type([3.7, 0.0, 0.0], TYPE_VECTOR3I, "cell")
	assert_eq(truncated.ok, Vector3i(3, 0, 0), "in-range fractional truncation stays")


func test_coerce_quaternion_rotation_contract() -> void:
	## The generic parser refuses non-finite components; the animation boundary
	## refuses zero-length rotations and normalizes valid nonzero ones so
	## AnimationPlayer's slerp never sees a non-unit quaternion.
	var infinite := AnimationValues.coerce_for_type([1e40, 0.0, 0.0, 1.0], TYPE_QUATERNION, "quaternion")
	assert_true(infinite.has("error"), "an infinite quaternion must be refused, got %s" % str(infinite))
	var zero := AnimationValues.coerce_for_type([0.0, 0.0, 0.0, 0.0], TYPE_QUATERNION, "quaternion")
	assert_true(zero.has("error"), "a zero-length quaternion must be refused")
	assert_contains(zero.error, "zero-length")
	var scaled := AnimationValues.coerce_for_type([0.0, 0.0, 0.0, 2.0], TYPE_QUATERNION, "quaternion")
	assert_false(scaled.has("error"), "a nonzero quaternion must normalize: %s" % str(scaled))
	assert_true((scaled.ok as Quaternion).is_equal_approx(Quaternion.IDENTITY),
		"(0,0,0,2) must normalize to identity, got %s" % str(scaled.ok))
	## Large finite components: their float32 squared length overflows to INF,
	## so a length_squared() threshold let (0,0,0,0) through to slerp. The
	## scaled normalization must still return a usable unit rotation.
	var huge := AnimationValues.coerce_for_type([0.0, 0.0, 1e20, 1e20], TYPE_QUATERNION, "quaternion")
	assert_false(huge.has("error"), "1e20 components must normalize: %s" % str(huge))
	var huge_quat: Quaternion = huge.ok
	assert_true(absf(huge_quat.length() - 1.0) < 0.001,
		"1e20 components must normalize to unit length, got %s" % str(huge_quat))
	assert_true(huge_quat.is_equal_approx(Quaternion(0.0, 0.0, sqrt(0.5), sqrt(0.5))),
		"1e20 components must keep their rotation, got %s" % str(huge_quat))
	var huger := AnimationValues.coerce_for_type([0.0, 0.0, 1e30, 1e30], TYPE_QUATERNION, "quaternion")
	assert_false(huger.has("error"), "1e30 components must normalize: %s" % str(huger))
	assert_true(absf((huger.ok as Quaternion).length() - 1.0) < 0.001,
		"1e30 components must normalize to unit length, got %s" % str(huger.ok))
	## Tiny nonzero components are a valid rotation too: their squared length
	## underflows below any epsilon, but only exact zero is zero-length.
	var tiny := AnimationValues.coerce_for_type([0.0, 0.0, 1e-7, 1e-7], TYPE_QUATERNION, "quaternion")
	assert_false(tiny.has("error"), "a tiny nonzero quaternion must normalize: %s" % str(tiny))
	assert_true(absf((tiny.ok as Quaternion).length() - 1.0) < 0.001,
		"tiny components must normalize to unit length, got %s" % str(tiny.ok))


func test_coerce_rejects_nonfinite_components() -> void:
	## 1e40 overflows float32 to INF; an unusable value must be refused rather
	## than stored as an infinite Transform3D/Basis/Rect2/AABB.
	var xform := AnimationValues.coerce_for_type({"position": [1e40, 0.0, 0.0]}, TYPE_TRANSFORM3D, "transform")
	assert_true(xform.has("error"), "an infinite transform origin must be refused")
	var canonical := AnimationValues.coerce_for_type({
		"basis": {"x": [1e40, 0.0, 0.0], "y": [0.0, 1.0, 0.0], "z": [0.0, 0.0, 1.0]},
		"origin": [0.0, 0.0, 0.0],
	}, TYPE_TRANSFORM3D, "transform")
	assert_true(canonical.has("error"), "an infinite basis axis must be refused")
	var basis := AnimationValues.coerce_for_type({
		"x": [1e40, 0.0, 0.0], "y": [0.0, 1.0, 0.0], "z": [0.0, 0.0, 1.0],
	}, TYPE_BASIS, "basis")
	assert_true(basis.has("error"), "an infinite basis axis must be refused")
	var rect := AnimationValues.coerce_for_type({"position": [0.0, 0.0], "size": [1e40, 1.0]}, TYPE_RECT2, "rect")
	assert_true(rect.has("error"), "an infinite rect size must be refused")
	var aabb := AnimationValues.coerce_for_type({
		"position": [0.0, 0.0, 0.0], "size": [1e40, 1.0, 1.0],
	}, TYPE_AABB, "aabb")
	assert_true(aabb.has("error"), "an infinite aabb size must be refused")
	## Valid controls still pass.
	assert_false(AnimationValues.coerce_for_type({"position": [1.0, 2.0, 3.0]}, TYPE_TRANSFORM3D, "transform").has("error"))
	assert_false(AnimationValues.coerce_for_type({"position": [0.0, 0.0], "size": [4.0, 4.0]}, TYPE_RECT2, "rect").has("error"))
	assert_false(AnimationValues.coerce_for_type({
		"position": [0.0, 0.0, 0.0], "size": [1.0, 1.0, 1.0],
	}, TYPE_AABB, "aabb").has("error"))


func test_vector3i_track_interpolates_stored_values() -> void:
	## Interpolation regression: a stored Vector3i track interpolates through
	## Animation.value_track_interpolate, and an out-of-range keyframe is
	## refused before any track is added. (Interpolation rounds components
	## through float32, so the valid control uses representable values; the
	## int32 bounds themselves are covered at the coercion level.)
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root - is a scene open?")
		return
	_add_sibling(TypedTargetFixture.new(), "TypedVector3iTarget")
	var player_path := _add_player("TestVector3iBounds")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/TypedVector3iTarget")
		skip("Scene not ready")
		return
	_handler.create_animation({"player_path": player_path, "name": "cell_anim", "length": 1.0})
	var result := _handler.add_property_track({
		"player_path": player_path,
		"animation_name": "cell_anim",
		"track_path": "TypedVector3iTarget:cell",
		"keyframes": [
			{"time": 0.0, "value": [1000, -2000, 0]},
			{"time": 1.0, "value": [1, 2, 3]},
		],
	})
	assert_has_key(result, "data")
	var anim := _fetch_anim(player_path, "cell_anim")
	assert_eq(anim.get_track_count(), 1)
	var at_start: Variant = anim.value_track_interpolate(0, 0.0)
	assert_true(at_start is Vector3i, "interpolation must return Vector3i, got %s" % str(at_start))
	assert_eq(at_start, Vector3i(1000, -2000, 0))
	var refused := _handler.add_property_track({
		"player_path": player_path,
		"animation_name": "cell_anim",
		"track_path": "TypedVector3iTarget:cell",
		"keyframes": [{"time": 0.0, "value": [2147483648, 0, 0]}],
	})
	assert_is_error(refused, ErrorCodes.INVALID_PARAMS)
	assert_eq(anim.get_track_count(), 1, "a refused keyframe must not add a track")
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/TypedVector3iTarget")


func test_quaternion_track_normalizes_and_interpolates() -> void:
	## Rotation-contract regression against the actual interpolation path:
	## (0,0,0,2) is stored as a unit quaternion and slerp returns unit values;
	## zero-length and non-finite rotations are refused.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root - is a scene open?")
		return
	_add_sibling(TypedTargetFixture.new(), "TypedQuatTarget")
	var player_path := _add_player("TestQuatInterp")
	if player_path.is_empty():
		_remove_node("/" + scene_root.name + "/TypedQuatTarget")
		skip("Scene not ready")
		return
	_handler.create_animation({"player_path": player_path, "name": "quat_anim", "length": 1.0})
	var half_turn := Quaternion(Vector3.UP, PI * 0.5)
	var result := _handler.add_property_track({
		"player_path": player_path,
		"animation_name": "quat_anim",
		"track_path": "TypedQuatTarget:quat",
		"keyframes": [
			{"time": 0.0, "value": [0.0, 0.0, 0.0, 2.0]},
			{"time": 1.0, "value": {"x": half_turn.x, "y": half_turn.y, "z": half_turn.z, "w": half_turn.w}},
		],
	})
	assert_has_key(result, "data")
	var anim := _fetch_anim(player_path, "quat_anim")
	assert_eq(anim.get_track_count(), 1)
	var at_start: Variant = anim.value_track_interpolate(0, 0.0)
	assert_true(at_start is Quaternion, "interpolation must return a Quaternion, got %s" % str(at_start))
	assert_true((at_start as Quaternion).is_equal_approx(Quaternion.IDENTITY),
		"(0,0,0,2) must be stored normalized, got %s" % str(at_start))
	var mid: Variant = anim.value_track_interpolate(0, 0.5)
	assert_true(mid is Quaternion, "slerp must return a Quaternion, got %s" % str(mid))
	assert_true(absf((mid as Quaternion).length() - 1.0) < 0.001,
		"an interpolated quaternion must stay unit length, got %s" % str(mid))
	## Large finite components through the actual interpolation path: the
	## engine errors and returns identity when a stored keyframe is not a
	## usable rotation, so the interpolated value itself is the regression.
	_handler.create_animation({"player_path": player_path, "name": "quat_large_anim", "length": 1.0})
	var large_result := _handler.add_property_track({
		"player_path": player_path,
		"animation_name": "quat_large_anim",
		"track_path": "TypedQuatTarget:quat",
		"keyframes": [
			{"time": 0.0, "value": [0.0, 0.0, 1e20, 1e20]},
			{"time": 1.0, "value": [0.0, 0.0, 1e30, 1e30]},
		],
	})
	assert_has_key(large_result, "data")
	var large_anim := _fetch_anim(player_path, "quat_large_anim")
	assert_eq(large_anim.get_track_count(), 1)
	var expected_large := Quaternion(0.0, 0.0, sqrt(0.5), sqrt(0.5))
	var large_start: Variant = large_anim.value_track_interpolate(0, 0.0)
	assert_true(large_start is Quaternion, "interpolation must return a Quaternion, got %s" % str(large_start))
	assert_true((large_start as Quaternion).is_equal_approx(expected_large),
		"1e20 components must interpolate as their rotation, got %s" % str(large_start))
	var large_mid: Variant = large_anim.value_track_interpolate(0, 0.5)
	assert_true(large_mid is Quaternion, "slerp must return a Quaternion, got %s" % str(large_mid))
	assert_true(absf((large_mid as Quaternion).length() - 1.0) < 0.001,
		"a large-component slerp must stay unit length, got %s" % str(large_mid))
	var zero := _handler.add_property_track({
		"player_path": player_path,
		"animation_name": "quat_anim",
		"track_path": "TypedQuatTarget:quat",
		"keyframes": [{"time": 0.0, "value": [0.0, 0.0, 0.0, 0.0]}],
	})
	assert_is_error(zero, ErrorCodes.INVALID_PARAMS)
	assert_contains(zero.error.message, "zero-length")
	var infinite := _handler.add_property_track({
		"player_path": player_path,
		"animation_name": "quat_anim",
		"track_path": "TypedQuatTarget:quat",
		"keyframes": [{"time": 0.0, "value": [1e40, 0.0, 0.0, 1.0]}],
	})
	assert_is_error(infinite, ErrorCodes.INVALID_PARAMS)
	assert_eq(anim.get_track_count(), 1, "refused keyframes must not add tracks")
	_remove_node(player_path)
	_remove_node("/" + scene_root.name + "/TypedQuatTarget")


