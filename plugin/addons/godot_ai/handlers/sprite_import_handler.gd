@tool
extends RefCounted

## `import_sprite`: one call from PNG to something a 2D node can show.
##
## Works with a sprite from any source. The Python server downloads a remote
## PNG (see services/image_download.py) and sends its bytes; otherwise the file
## is already at `path`. This handler owns every project write: it validates
## the bytes, saves the PNG, runs the texture import, builds or extends the
## SpriteFrames, and assigns the result to a node.
##
## All checks that can fail without touching disk run first, so a refused
## request leaves the project as it was.

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const Builders := preload("res://addons/godot_ai/utils/resource_builders.gd")

const MAX_PNG_BYTES := 2 * 1024 * 1024
## Checked in the PNG header before decoding, so a small file cannot expand
## into gigabytes of pixels.
const MAX_SIDE := 8192
const MAX_PIXELS := 16 * 1024 * 1024
const MAX_FRAMES := 256
const PNG_SIGNATURE: Array[int] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
const DEFAULT_ANIMATION := "default"

var _undo_redo: EditorUndoRedoManager
var _connection: McpConnection


func _init(undo_redo: EditorUndoRedoManager, connection: McpConnection = null) -> void:
	_undo_redo = undo_redo
	_connection = connection


func import_sprite(params: Dictionary) -> Dictionary:
	var path: String = params.get("path", "")
	var overwrite: bool = params.get("overwrite", false)
	var path_err: Variant = McpPathValidator.path_error(path, "path", true)
	if path_err != null:
		return path_err
	if path.get_extension().to_lower() != "png":
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "path must end in .png, got: %s" % path)

	var efs := EditorInterface.get_resource_filesystem()
	if efs == null:
		return ErrorCodes.make_not_ready(ErrorCodes.SUB_EDITOR_UNAVAILABLE, "EditorFileSystem is unavailable", false)
	if efs.is_importing() or efs.is_scanning():
		return ErrorCodes.make_not_ready(ErrorCodes.SUB_EDITOR_IMPORTING, "Wait for the current import or scan before importing a sprite", true)

	var has_bytes := params.has("png_base64")
	var existed := FileAccess.file_exists(path)
	if has_bytes and existed and not overwrite:
		return ErrorCodes.make(ErrorCodes.INVALID_PARAMS, "%s already exists (pass overwrite=true to replace)" % path)
	if not has_bytes and not existed:
		return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "No PNG at %s. Pass url, or save the file there first." % path)
	var bytes := Marshalls.base64_to_raw(str(params.png_base64)) if has_bytes else _read_bounded(path)
	var size := _png_size(bytes)
	if size == Vector2i.ZERO:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "%s is not a PNG of at most %d bytes and %d pixels per side" % ["The download" if has_bytes else path, MAX_PNG_BYTES, MAX_SIDE])

	var plan := _animation_plan(params, path, size, overwrite)
	if plan.has("error"):
		return plan
	var target := _node_plan(str(params.get("node_path", "")), plan.animated)
	if target.has("error"):
		return target

	## Godot can import a new file at once only in a folder it has scanned. Make
	## the folder and say so; the server scans and sends the same request again.
	var folder := path.get_base_dir()
	if efs.get_filesystem_path(folder) == null:
		var mkdir_err := DirAccess.make_dir_recursive_absolute(folder)
		if mkdir_err != OK and mkdir_err != ERR_ALREADY_EXISTS:
			return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to create directory %s: %s" % [folder, error_string(mkdir_err)])
		var unknown := ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "The editor has not scanned %s. Run filesystem_manage(op=\"scan\") and retry; if this repeats, the folder is hidden from Godot, for example by a .gdignore file." % folder)
		unknown.error["data"] = {"reason": "folder_not_scanned", "disk_committed": false}
		return unknown

	if has_bytes:
		var image := Image.new()
		var decode_err := image.load_png_from_buffer(bytes)
		if decode_err != OK:
			return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "The download is a damaged PNG: %s" % error_string(decode_err))
		var write_err: Variant = _write_png(path, bytes)
		if write_err != null:
			return write_err

	var texture := _import_texture(efs, path)
	if texture == null:
		var failed := ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "%s was saved, but Godot could not import it as a texture. Check logs_read(source=\"editor\")." % path)
		failed.error["data"] = {"path": path, "disk_committed": has_bytes}
		return failed

	var data := {
		"path": path, "width": size.x, "height": size.y, "downloaded": has_bytes,
		"undoable": false, "reason": "Saved files persist; only the node assignment can be undone",
	}
	var resource: Resource = texture
	if plan.animated:
		var saved := _save_animation(plan, texture)
		if saved.has("error"):
			return saved
		resource = saved.resource
		data.merge({
			"sprite_frames_path": plan.frames_path, "animation": plan.animation,
			"frame_count": plan.frames, "frame_width": size.x / plan.frames, "frame_height": size.y,
			"animations": Array((resource as SpriteFrames).get_animation_names()),
		})
	if target.has("node"):
		_assign(target, resource, plan)
		data.merge({
			"node_path": params.node_path, "property": target.property,
			"assignment_undoable": true, "texture_filter": "nearest" if target.sets_filter else "unchanged",
		})
	McpResourceIO.attach_cleanup_hint(data, existed, [path])
	return {"data": data}


static func _read_bounded(path: String) -> PackedByteArray:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null or file.get_length() > MAX_PNG_BYTES:
		return PackedByteArray()
	return file.get_buffer(file.get_length())


## Width and height from the IHDR chunk, or ZERO when `bytes` is not a PNG
## within the limits.
static func _png_size(bytes: PackedByteArray) -> Vector2i:
	if bytes.size() < 24 or bytes.size() > MAX_PNG_BYTES or Array(bytes.slice(0, 8)) != PNG_SIGNATURE:
		return Vector2i.ZERO
	var width := (bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19]
	var height := (bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23]
	if width < 1 or height < 1 or width > MAX_SIDE or height > MAX_SIDE or width * height > MAX_PIXELS:
		return Vector2i.ZERO
	return Vector2i(width, height)


static func _animation_plan(params: Dictionary, path: String, size: Vector2i, overwrite: bool) -> Dictionary:
	var frames: int = params.get("frames", 1)
	var animation: String = params.get("animation", "")
	var frames_path: String = params.get("sprite_frames_path", "")
	var fps: float = params.get("fps", 8.0)
	var animated := frames > 1 or not animation.is_empty() or not frames_path.is_empty()
	if frames < 1 or frames > MAX_FRAMES:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "frames must be 1 to %d, got %d" % [MAX_FRAMES, frames])
	if size.x % frames != 0:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "frames=%d does not divide the %d px wide sheet into equal frames" % [frames, size.x])
	if not is_finite(fps) or fps <= 0.0 or fps > 120.0:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "fps must be above 0 and at most 120, got %s" % fps)
	if not animated:
		return {"animated": false}
	if animation.is_empty():
		animation = DEFAULT_ANIMATION
	if frames_path.is_empty():
		frames_path = path.get_basename() + ".tres"
	var exists := FileAccess.file_exists(frames_path)
	var output_err: Variant = Builders.output_error(frames_path, true)
	if output_err != null:
		return output_err
	var existing: SpriteFrames = null
	if exists:
		existing = ResourceLoader.load(frames_path) as SpriteFrames
		if existing == null:
			return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "%s exists and is not SpriteFrames; pass another sprite_frames_path" % frames_path)
		if existing.has_animation(animation) and existing.get_frame_count(animation) > 0 and not overwrite:
			return ErrorCodes.make(ErrorCodes.INVALID_PARAMS, "%s already has an animation named '%s' (pass overwrite=true to replace it)" % [frames_path, animation])
	return {
		"animated": true, "frames": frames, "animation": animation, "fps": fps,
		"loop": bool(params.get("loop", true)), "frames_path": frames_path, "existing": existing,
		"frame_size": Vector2i(size.x / frames, size.y),
	}


## Resolve the target before any write. Empty path means no assignment.
static func _node_plan(node_path: String, animated: bool) -> Dictionary:
	if node_path.is_empty():
		return {}
	var resolved := McpNodeValidator.resolve_or_error(node_path, "node_path", "", true)
	if resolved.has("error"):
		return resolved
	var node: Node = resolved.node
	var property := "sprite_frames" if animated else "texture"
	if property not in node:
		var wanted := "an AnimatedSprite2D" if animated else "a Sprite2D"
		return ErrorCodes.make(ErrorCodes.PROPERTY_NOT_ON_CLASS, "%s (%s) has no %s property; use %s" % [node_path, node.get_class(), property, wanted])
	return {"node": node, "property": property, "sets_filter": node is CanvasItem}


static func _write_png(path: String, bytes: PackedByteArray) -> Variant:
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to write %s: %s" % [path, error_string(FileAccess.get_open_error())])
	file.store_buffer(bytes)
	var store_err := file.get_error()
	file.close()
	if store_err != OK:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to write %s: %s" % [path, error_string(store_err)])
	return null


## Register and import in one step, so the texture loads before the reply.
## Reimport is synchronous but pumps frames, hence the paired pause.
func _import_texture(efs: EditorFileSystem, path: String) -> Texture2D:
	if _connection != null:
		_connection.pause()
	efs.update_file(path)
	efs.reimport_files(PackedStringArray([path]))
	if _connection != null:
		_connection.resume()
	if not ResourceLoader.exists(path):
		return null
	return ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_REPLACE) as Texture2D


## Copy the other animations of an existing resource, then add this one.
## Saving over the path refreshes held references and keeps the UID.
func _save_animation(plan: Dictionary, texture: Texture2D) -> Dictionary:
	var built := SpriteFrames.new()
	if plan.existing != null:
		built = (plan.existing as SpriteFrames).duplicate() as SpriteFrames
	if built.has_animation(DEFAULT_ANIMATION) and built.get_frame_count(DEFAULT_ANIMATION) == 0:
		built.remove_animation(DEFAULT_ANIMATION)
	if built.has_animation(plan.animation):
		built.remove_animation(plan.animation)
	built.add_animation(plan.animation)
	built.set_animation_speed(plan.animation, plan.fps)
	built.set_animation_loop_mode(plan.animation, SpriteFrames.LOOP_LINEAR if plan.loop else SpriteFrames.LOOP_NONE)
	var frame_size: Vector2i = plan.frame_size
	for index in int(plan.frames):
		var atlas := AtlasTexture.new()
		atlas.atlas = texture
		atlas.region = Rect2(index * frame_size.x, 0, frame_size.x, frame_size.y)
		built.add_frame(plan.animation, atlas)
	var saved := McpResourceIO.save_to_disk(built, plan.frames_path, true, "SpriteFrames", {}, _connection, true, true)
	if saved.has("error"):
		return saved
	## For a new file, undo history can still hold a deleted resource from the
	## same path; replace it instead of handing back the old one.
	var mode := ResourceLoader.CACHE_MODE_REUSE if plan.existing != null else ResourceLoader.CACHE_MODE_REPLACE
	return {"resource": ResourceLoader.load(plan.frames_path, "", mode)}


func _assign(target: Dictionary, resource: Resource, plan: Dictionary) -> void:
	var node: Node = target.node
	_undo_redo.create_action("MCP: Import sprite to %s" % node.name)
	_undo_redo.add_do_property(node, target.property, resource)
	_undo_redo.add_undo_property(node, target.property, node.get(target.property))
	if plan.animated and "animation" in node:
		_undo_redo.add_do_property(node, "animation", StringName(plan.animation))
		_undo_redo.add_undo_property(node, "animation", node.get("animation"))
	if target.sets_filter:
		_undo_redo.add_do_property(node, "texture_filter", CanvasItem.TEXTURE_FILTER_NEAREST)
		_undo_redo.add_undo_property(node, "texture_filter", node.get("texture_filter"))
	_undo_redo.commit_action()
