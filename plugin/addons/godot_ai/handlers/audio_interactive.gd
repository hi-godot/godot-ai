@tool
extends RefCounted

## Native AudioStreamInteractive resource construction and inspection.

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const MAX_CLIPS := 63 # AudioStreamInteractive's native clip limit.


static func create(params: Dictionary, connection: McpConnection) -> Dictionary:
	var error: Variant = _fields_error(
		params, ["path", "clips", "initial_clip", "_request_id"], "interactive_create"
	)
	if error != null:
		return error
	var path: Variant = params.get("path", "")
	if not path is String:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "path must be a string")
	error = McpPathValidator.path_error(path, "path", true)
	if error != null:
		return error
	if path.get_extension() != "tres" or path.contains("::"):
		return _invalid("path", "expected a new .tres file beneath res://, got '%s'" % path)
	if not DirAccess.dir_exists_absolute(path.get_base_dir()):
		return _invalid("path", "parent directory must already exist: %s" % path.get_base_dir())
	if (
		FileAccess.file_exists(path)
		or DirAccess.dir_exists_absolute(path)
		or FileAccess.file_exists(path + ".import")
	):
		return _invalid("path", "choose a fresh destination; '%s' is already in use" % path)

	var clips: Variant = params.get("clips", [])
	if not clips is Array or clips.is_empty() or clips.size() > MAX_CLIPS:
		return _invalid("clips", "provide an ordered array of 1–%d named clips" % MAX_CLIPS)
	var interactive := AudioStreamInteractive.new()
	interactive.clip_count = clips.size()
	var indices := {}
	var loaded_streams := {}
	for i in clips.size():
		var location := "clips[%d]" % i
		var entry: Variant = clips[i]
		error = _fields_error(entry, ["name", "stream_path"], location)
		if error != null:
			return error
		var name: Variant = entry.get("name")
		if not name is String or not _valid_clip_name(name):
			return _invalid(location + ".name", "use a nonempty clip name without commas, control characters, or surrounding whitespace")
		if indices.has(name):
			return _invalid(location + ".name", "duplicate clip name '%s'" % name)
		var stream_path: Variant = entry.get("stream_path", "")
		if not loaded_streams.has(stream_path):
			var loaded := _load_audio(stream_path, location + ".stream_path", ResourceLoader.CACHE_MODE_IGNORE)
			if loaded.has("error"):
				return loaded
			loaded_streams[stream_path] = loaded.stream
		indices[name] = i
		interactive.set_clip_name(i, name)
		interactive.set_clip_stream(i, loaded_streams[stream_path])

	var initial: Variant = params.get("initial_clip", interactive.get_clip_name(0))
	if not (initial is String or initial is StringName) or not indices.has(String(initial)):
		return _invalid("initial_clip", "unknown clip '%s'" % [initial])
	interactive.initial_clip = indices[String(initial)]

	# Stage through the shared resource saver, which also embeds a fresh UID,
	# registers the file with the editor and protects against save re-entry.
	return McpResourceIO.save_to_disk(
		interactive, path, false, "AudioStreamInteractive", _describe(interactive, path),
		connection, false, true
	)


static func inspect(params: Dictionary) -> Dictionary:
	var path: Variant = params.get("path", "")
	var loaded := _load_audio(path, "path", ResourceLoader.CACHE_MODE_IGNORE_DEEP)
	if loaded.has("error"):
		return loaded
	var interactive := loaded.stream as AudioStreamInteractive
	if interactive == null:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "%s is not an AudioStreamInteractive (got %s)" % [path, loaded.stream.get_class()])
	return {"data": _describe(interactive, path)}


static func _valid_clip_name(name: String) -> bool:
	if name.is_empty() or name != name.strip_edges() or name.contains(","):
		return false
	for i in name.length():
		var codepoint := name.unicode_at(i)
		if codepoint < 32 or codepoint == 127:
			return false
	return true


static func _fields_error(entry: Variant, allowed: Array, location: String) -> Variant:
	if not entry is Dictionary:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "%s must be an object" % location)
	for key in entry:
		if key not in allowed:
			return _invalid(location, "unknown field '%s'" % [key])
	return null


static func _load_audio(path: Variant, location: String, cache_mode: ResourceLoader.CacheMode) -> Dictionary:
	if not path is String:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "%s must be a string" % location)
	var error: Variant = McpPathValidator.read_error(path, location)
	if error != null:
		return error
	if path.contains("::"):
		return _invalid(location, "expected an external project AudioStream file, got '%s'" % path)
	if not FileAccess.file_exists(path) or not ResourceLoader.exists(path):
		return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "%s: no imported AudioStream at %s" % [location, path])
	var resource := ResourceLoader.load(path, "", cache_mode)
	if not resource is AudioStream:
		var found := resource.get_class() if resource != null else "unloadable resource"
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "%s: expected AudioStream at %s, got %s" % [location, path, found])
	return {"stream": resource}


static func _describe(interactive: AudioStreamInteractive, path: String) -> Dictionary:
	var clips: Array[Dictionary] = []
	for i in interactive.clip_count:
		var stream := interactive.get_clip_stream(i)
		clips.append({
			"name": String(interactive.get_clip_name(i)),
			"stream_path": stream.resource_path if stream != null else null,
		})
	return {
		"path": path, "type": "AudioStreamInteractive",
		"initial_clip": clip_name(interactive, interactive.initial_clip), "clips": clips,
	}


static func clip_name(interactive: AudioStreamInteractive, index: int) -> Variant:
	if index < 0 or index >= interactive.clip_count:
		return null
	return String(interactive.get_clip_name(index))


static func _invalid(location: String, message: String) -> Dictionary:
	return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "%s: %s" % [location, message])
