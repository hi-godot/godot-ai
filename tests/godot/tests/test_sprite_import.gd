@tool
extends McpTestSuite

const SpriteImportHandler := preload("res://addons/godot_ai/handlers/sprite_import_handler.gd")
const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const Dispatcher := preload("res://addons/godot_ai/dispatcher.gd")
## Beside the suites: Godot imports at once only in a folder it has scanned.
const SHEET := "res://tests/_sprite_import_run.png"
const FRAMES := "res://tests/_sprite_import_run.tres"
const JUMP := "res://tests/_sprite_import_jump.png"
const NEW_FOLDER := "res://tests/_sprite_import_new"

var _handler: SpriteImportHandler
var _undo_redo: EditorUndoRedoManager


func suite_name() -> String:
	return "sprite_import"


func suite_setup(ctx: Dictionary) -> void:
	_undo_redo = ctx.get("undo_redo")
	_handler = SpriteImportHandler.new(_undo_redo)


func setup() -> void:
	_clean()


func suite_teardown() -> void:
	_clean()


func _clean() -> void:
	var efs := EditorInterface.get_resource_filesystem()
	for path in [SHEET, FRAMES, JUMP]:
		for file in [path, path + ".import"]:
			if FileAccess.file_exists(file):
				DirAccess.remove_absolute(file)
		efs.update_file(path)
	if DirAccess.dir_exists_absolute(NEW_FOLDER):
		DirAccess.remove_absolute(NEW_FOLDER)


## Each frame gets its own red value, so a test can tell which one it sees.
static func _sheet(frames: int, side := 16) -> PackedByteArray:
	var image := Image.create_empty(frames * side, side, false, Image.FORMAT_RGBA8)
	for index in frames:
		image.fill_rect(Rect2i(index * side, 0, side, side), Color8(10 + index * 20, 0, 0))
	return image.save_png_to_buffer()


static func _params(extra := {}, frames := 4) -> Dictionary:
	return {"path": SHEET, "png_base64": Marshalls.raw_to_base64(_sheet(frames))}.merged(extra, true)


func test_still_is_saved_and_loads_as_a_texture() -> void:
	var result := _handler.import_sprite(_params({}, 1))
	assert_has_key(result, "data", str(result))
	if not result.has("data"):
		return
	assert_eq(result.data.width, 16)
	assert_eq(result.data.downloaded, true)
	assert_eq(result.data.undoable, false)
	var texture := load(SHEET) as Texture2D
	assert_true(texture != null, "the texture is ready when the call returns")
	assert_eq(texture.get_size(), Vector2(16, 16))
	assert_true(not FileAccess.file_exists(FRAMES), "a still makes no SpriteFrames")


func test_sheet_becomes_ordered_frames() -> void:
	var result := _handler.import_sprite(_params({"frames": 4, "animation": "run", "fps": 12.0}))
	assert_has_key(result, "data", str(result))
	if not result.has("data"):
		return
	assert_eq(result.data.sprite_frames_path, FRAMES)
	assert_eq(result.data.animations, ["run"], "no empty default animation is left behind")
	var frames := ResourceLoader.load(FRAMES, "", ResourceLoader.CACHE_MODE_IGNORE) as SpriteFrames
	assert_eq(frames.get_frame_count("run"), 4)
	assert_eq(frames.get_animation_speed("run"), 12.0)
	assert_eq(frames.get_animation_loop_mode("run"), SpriteFrames.LOOP_LINEAR)
	for index in 4:
		var atlas := frames.get_frame_texture("run", index) as AtlasTexture
		assert_eq(atlas.region, Rect2(index * 16, 0, 16, 16))
		assert_eq(atlas.get_image().get_pixel(3, 3).r8, 10 + index * 20)


func test_second_animation_keeps_the_first_and_held_references() -> void:
	assert_has_key(_handler.import_sprite(_params({"frames": 4, "animation": "run"})), "data")
	var held := load(FRAMES) as SpriteFrames
	var jump := _params({
		"path": JUMP, "sprite_frames_path": FRAMES,
		"frames": 2, "animation": "jump", "loop": false,
	}, 2)
	assert_has_key(_handler.import_sprite(jump), "data")
	assert_true(held == load(FRAMES), "nodes already using the resource see the new animation")
	assert_eq(held.get_frame_count("run"), 4)
	assert_eq(held.get_frame_count("jump"), 2)
	assert_eq(held.get_animation_loop_mode("jump"), SpriteFrames.LOOP_NONE)


func test_existing_png_and_animation_need_overwrite() -> void:
	assert_has_key(_handler.import_sprite(_params({"frames": 4, "animation": "run"})), "data")
	var before := FileAccess.get_sha256(SHEET)
	assert_is_error(_handler.import_sprite(_params({"frames": 2, "animation": "run"}, 2)), ErrorCodes.INVALID_PARAMS)
	assert_eq(FileAccess.get_sha256(SHEET), before)
	## The same animation name from a PNG already in the project.
	assert_is_error(_handler.import_sprite({"path": SHEET, "frames": 4, "animation": "run"}), ErrorCodes.INVALID_PARAMS)
	assert_has_key(_handler.import_sprite(_params({"frames": 2, "animation": "run", "overwrite": true}, 2)), "data")
	assert_eq((load(FRAMES) as SpriteFrames).get_frame_count("run"), 2)


func test_refusals_write_nothing() -> void:
	var html := Marshalls.raw_to_base64("<html>sign in</html>".to_utf8_buffer())
	var huge := _sheet(1)
	huge[16] = 0x7F  # width in the header: two billion pixels
	var damaged := _sheet(1).slice(0, 40)
	for bad in [
		{"png_base64": html}, {"png_base64": Marshalls.raw_to_base64(huge)},
		{"png_base64": Marshalls.raw_to_base64(damaged)}, {"frames": 3}, {"frames": 0},
		{"frames": 4, "fps": 0.0}, {"path": "res://tests/hero.gd"}, {"path": "res://../hero.png"},
		{"node_path": "/Main/DoesNotExist"},
	]:
		assert_is_error(_handler.import_sprite(_params(bad)))
		assert_true(not FileAccess.file_exists(SHEET), "nothing saved for %s" % str(bad).left(60))


func test_new_folder_asks_for_a_scan_before_writing() -> void:
	var result := _handler.import_sprite(_params({"path": NEW_FOLDER + "/hero.png"}))
	assert_is_error(result, ErrorCodes.RESOURCE_NOT_FOUND)
	assert_eq(result.error.data.reason, "folder_not_scanned")
	assert_true(DirAccess.dir_exists_absolute(NEW_FOLDER), "ready for the scan")
	assert_eq(DirAccess.get_files_at(NEW_FOLDER).size(), 0)


func test_missing_file_without_url_is_reported() -> void:
	assert_is_error(_handler.import_sprite({"path": SHEET}), ErrorCodes.RESOURCE_NOT_FOUND)


func test_node_assignment_is_sharp_and_undoable() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("needs an edited scene")
		return
	var sprite := AnimatedSprite2D.new()
	sprite.name = "_SpriteImportHero"
	scene_root.add_child(sprite)
	sprite.owner = scene_root
	var node_path := McpScenePath.from_node(sprite, scene_root)
	var result := _handler.import_sprite(_params({"frames": 4, "animation": "run", "node_path": node_path}))
	assert_has_key(result, "data", str(result))
	assert_true(sprite.sprite_frames == load(FRAMES))
	assert_eq(sprite.animation, &"run")
	assert_eq(sprite.texture_filter, CanvasItem.TEXTURE_FILTER_NEAREST)
	var did_undo := editor_undo(_undo_redo)
	assert_true(did_undo, "undo should succeed")
	assert_eq(sprite.sprite_frames, null)
	assert_eq(sprite.texture_filter, CanvasItem.TEXTURE_FILTER_PARENT_NODE)
	assert_is_error(
		_handler.import_sprite({"path": SHEET, "node_path": node_path}), ErrorCodes.PROPERTY_NOT_ON_CLASS
	)
	scene_root.remove_child(sprite)
	sprite.free()


func test_image_bytes_stay_out_of_the_log() -> void:
	var raw := {"path": SHEET, "png_base64": "A".repeat(5000)}
	var shown := Dispatcher._loggable_params(raw)
	assert_eq(shown.png_base64, "<5000 characters>")
	assert_eq(raw.png_base64.length(), 5000, "the command itself is unchanged")
