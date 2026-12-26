@tool
extends RefCounted

const Errors := preload("res://addons/godot_ai/utils/error_codes.gd")
const ScriptWork := preload("res://addons/godot_ai/utils/script_work.gd")
const PLUGIN_TREE := "res://addons/godot_ai"
const SIDECARS := [".uid", ".import"]
const OWNER_EXTENSIONS := ["gd", "cs", "gdshader", "gdshaderinc", "tscn", "tres", "scn", "res"]
## Folders, owner-extension files and the mutation's own members: what the
## owner scan, the member reads and the directory census work from.
const MAX_ENTRIES := 10000
## Every entry the walk lists, including assets and their `.import`/`.uid`
## sidecars. Those are only listed and link-checked. Telemetry puts a walk of
## 10,000 entries at about 1.4 s (2.3 s at the 90th percentile) and discovery
## walks twice, so this is about what fits inside the deadline (#1120).
const MAX_WALKED_ENTRIES := 50000
## Share of the deadline the first walk may use. Revalidation walks the tree
## again, so a slower first walk cannot finish in time; refusing then, with
## what the walk found, beats running on to a bare expiry.
const WALK_BUDGET_MSEC := DEADLINE_MSEC * 2 / 5
## What a caller can do about a project that is too large to discover.
const TOO_LARGE_ADVICE := "Put an empty .gdignore file in a folder that holds no game resources (hidden folders and .gdignore folders are not scanned), or make this change in the editor's FileSystem dock"
const MAX_FILE_BYTES := 256 * 1024
const MAX_TOTAL_BYTES := 64 * 1024 * 1024
## An oversized script or text resource is streamed in pieces this large and
## searched for the targets' names, so it is never held whole (#1120).
const STREAM_CHUNK_BYTES := 64 * 1024
## A streamed owner must have been written at least this long ago. The last
## recheck before the disk effect compares size and modified time, and a
## rewrite that keeps the size is invisible to it only when it lands in the
## same modified-time unit as the file's previous write. Modified times are
## whole seconds (two on FAT), so an ordinary save of an owner older than this
## moves its modified time. A writer that restores the modified time is still
## not seen; no file is locked (docs/TOOLS.md).
const STREAM_SETTLE_SEC := 3
## Bytes whose `String.to_lower()` form is ASCII: U+212A KELVIN SIGN -> "k" and
## U+0130 -> "i". The full matcher lowercases the owner, so such a character
## could complete a name the ASCII comparison below would miss. Their UTF-8
## bytes, as the Latin-1 text the stream decodes to; either one fails closed.
## They are looked for before that text is lowercased, which would turn the
## second entry's first character into another one.
const STREAM_AMBIGUOUS := ["\u00e2\u0084\u00aa", "\u00c4\u00b0"]
const MAX_TARGETS := 256
## Container magic Godot writes for a compressed binary resource.
const COMPRESSED_MAGIC := "RSCC"
## Work allowed between frame yields: a share of how long the editor last took
## to come back, within these bounds. A fixed slice starves discovery once the
## editor is unfocused, because its low-processor mode then sleeps ~100 ms per
## frame (`interface/editor/timers/unfocused_low_processor_mode_sleep_usec`)
## and the frame count, not the work, reaches the deadline (#1120). The floor is
## what a focused editor gets; the ceiling bounds one slice on a stalled editor.
const BUDGET_MIN_USEC := 2000
const BUDGET_MAX_USEC := 50000
const BUDGET_GAP_DIVISOR := 3
const DEADLINE_MSEC := 25000
static var _busy := false

var _alive: Callable
var _deadline := 0
var _yield_at := 0
var _budget := BUDGET_MIN_USEC
var _bytes := 0
var _directories: Dictionary = {}
var _fingerprints: Dictionary = {}
var _large_owners: Dictionary = {}
## Instance copies of the two entry limits so a test can lower them.
var _entry_limit := MAX_ENTRIES
var _walk_limit := MAX_WALKED_ENTRIES
var _walk_budget_msec := WALK_BUDGET_MSEC
## The last walk's entry count and its entries per top-level folder.
var _walked := 0
## True during the first walk only; the revalidation walk has no time budget
## of its own beyond the deadline.
var _first_walk := false
var _walk_folders: Dictionary = {}
var _streamed_owners: Dictionary = {}
## Size and modified time of each affected asset over MAX_FILE_BYTES (#1359).
var _large_members: Dictionary = {}
## A deadline can expire during the first read, before an owner is recorded.
var _started_stream := false
var _stream_refusal := ""
var _stream_match := ""
var _anchors: Array[String] = []
var _fault := ""
var _fault_code := ""
var _fault_sub_code := ""
## Extra `error.data` for the recorded fault (#1120): which UID, where the
## editor has it registered, and which owner uses it.
var _fault_details: Dictionary = {}
## Why the last `_active()` check failed, so the fault reports what that check
## saw instead of re-reading the clock.
var _stop_sub_code := ""
var _io: Callable

## Dispatch stays synchronous; the retained job owns work across frame yields.
static func start(connection: McpConnection, params: Dictionary, operation: String) -> Dictionary:
	var request_id := str(params.get("_request_id", ""))
	if connection == null or request_id.is_empty():
		return _unchanged(
			"Filesystem mutations require a direct deferred command; call filesystem_manage outside batch_execute",
			Errors.MUTATION_SUB_DIRECT_CALL_REQUIRED)
	_finish(connection, request_id, params.duplicate(true), operation)
	return {"_deferred": true, "_deferred_timeout_ms": 30000}


static func _finish(connection: McpConnection, request_id: String, params: Dictionary, operation: String) -> void:
	var work := ScriptWork.begin("filesystem_" + operation)
	var tree := connection.get_tree()
	if tree == null:
		ScriptWork.finish(work)
		return
	# Register the deferred response before the job can test its ownership.
	await tree.process_frame
	var job = load("res://addons/godot_ai/handlers/filesystem_mutation.gd").new()
	var active := func() -> bool:
		return is_instance_valid(connection) and connection.dispatcher != null and connection.dispatcher.has_pending_deferred_response(request_id)
	var result: Dictionary = await job.run(params, operation, active)
	if active.call():
		connection.send_deferred_response(request_id, result)
	ScriptWork.finish(work)


## Discovery is cancellable and read-only. Once disk effects start, this owner
## finishes or reconciles them before releasing the mutation slot.
func run(params: Dictionary, operation: String, active: Callable = Callable()) -> Dictionary:
	if _busy:
		return _unchanged("Another filesystem mutation is still running", Errors.MUTATION_SUB_BUSY)
	_busy = true
	_alive = active
	_deadline = Time.get_ticks_msec() + DEADLINE_MSEC
	_yield_at = Time.get_ticks_usec()
	_budget = BUDGET_MIN_USEC
	_bytes = 0
	_directories.clear()
	_fingerprints.clear()
	_large_owners.clear()
	_streamed_owners.clear()
	_large_members.clear()
	_started_stream = false
	_stream_refusal = ""
	_stream_match = ""
	_anchors.clear()
	_fault = ""
	_fault_code = ""
	_fault_sub_code = ""
	_fault_details = {}
	_stop_sub_code = ""
	var result := await _run(params, operation)
	_busy = false
	return result


func _run(params: Dictionary, operation: String) -> Dictionary:
	var source := str(params.get("path", "")).trim_suffix("/")
	## Links are refused below by `_confined_without_links`, which keeps this
	## handler's own refusal contract (`_unchanged`, `outcome: unchanged`).
	var error = McpPathValidator.path_error(source, "path", true, false)
	if error != null:
		return error
	source = source.simplify_path()
	if source == "res:/" or source == "res://" or _reserved(source):
		return _unchanged("Cannot mutate the project root, metadata, or loaded plugin tree", Errors.MUTATION_SUB_PROTECTED_PATH)
	if _is_sidecar(source):
		return _unchanged("Mutate the resource, not its .uid or .import sidecar", Errors.MUTATION_SUB_SIDECAR_PATH)
	var directory := DirAccess.dir_exists_absolute(source)
	if not directory and not FileAccess.file_exists(source):
		return Errors.make(Errors.RESOURCE_NOT_FOUND, "File or folder not found: %s" % source)
	var destination := str(params.get("new_path", "")).trim_suffix("/")
	if operation == "rename":
		var name := str(params.get("new_name", ""))
		if name.is_empty() or "/" in name or "\\" in name or name in [".", ".."]:
			return _unchanged("new_name must be a nonempty bare name without path separators", Errors.MUTATION_SUB_INVALID_NEW_NAME)
		destination = source.get_base_dir().path_join(name)
	if operation != "remove":
		error = McpPathValidator.path_error(destination, "new_path", true, false)
		if error != null:
			return error
		destination = destination.simplify_path()
		if _reserved(destination):
			return _unchanged("Cannot move into project metadata or the loaded plugin tree", Errors.MUTATION_SUB_PROTECTED_PATH)
		if source == destination or (directory and (destination + "/").to_lower().begins_with(source.to_lower() + "/")):
			return _unchanged("Cannot move a path onto itself or into its own subtree", Errors.MUTATION_SUB_SELF_OR_SUBTREE)
		if not DirAccess.dir_exists_absolute(destination.get_base_dir()):
			return _unchanged("Destination parent must already exist: %s" % destination.get_base_dir(), Errors.MUTATION_SUB_DESTINATION_PARENT_MISSING)
	if directory and operation == "remove" and bool(params.get("permanent", false)):
		return _unchanged("Permanent directory removal is unsupported; use the default OS trash", Errors.MUTATION_SUB_PERMANENT_DIRECTORY_UNSUPPORTED)
	if not _confined_without_links(source) or (operation != "remove" and not _confined_without_links(destination)):
		return _fault_result()
	_anchors.assign([source] if operation == "remove" else [source, destination])
	var files: Array[String] = []
	_first_walk = true
	var listed := await _collect_tree("res://", files)
	_first_walk = false
	if not listed:
		return _fault_result()
	if directory and not _directories.has(source):
		return _unchanged("Source directory was excluded or has noncanonical casing; nothing changed", Errors.MUTATION_SUB_SOURCE_EXCLUDED)
	var targets := {}
	for path in files:
		if not _is_sidecar(path) and (path == source or (directory and path.begins_with(source + "/"))):
			targets[path] = {"uid": ResourceLoader.get_resource_uid(path)}
	if not directory and not targets.has(source):
		return _unchanged("Source was excluded from discovery; nothing changed", Errors.MUTATION_SUB_SOURCE_EXCLUDED)
	if targets.size() > MAX_TARGETS:
		return _unchanged("Mutation exceeds the %d-resource limit; use smaller groups" % MAX_TARGETS, Errors.MUTATION_SUB_TARGET_LIMIT)
	for path in files:
		if not _mutation_member(path, source, directory):
			continue
		if path.get_extension().to_lower() in OWNER_EXTENSIONS:
			# Owner-extension targets are read and fingerprinted by the owner
			# pass below; reading them here too would charge the byte budget twice.
			continue
		var member_length := _file_length(path)
		if member_length < 0:
			return _fault_result()
		if member_length > MAX_FILE_BYTES:
			# An image, sound or other asset is not searched for references, so
			# only a change to it matters here. Hashing it twice could spend the
			# deadline; its size and modified time are compared instead (#1359).
			_large_members[path] = {"modified": FileAccess.get_modified_time(path), "size": member_length}
			if not await _yield_if_needed():
				return _fault_result()
			continue
		if await _read_bounded(path) == null:
			return _fault_result()
	var owners := []
	for path in files:
		var extension := path.get_extension().to_lower()
		if extension not in OWNER_EXTENSIONS:
			continue
		var hits: Array[Dictionary]
		var length := _file_length(path)
		if length < 0:
			return _fault_result()
		if length > MAX_FILE_BYTES:
			# Dependency enumeration can replace a literal scan for packed binary
			# owners, but not for scripts or text resources: those can refer to a
			# target in ordinary strings the graph does not report. Fail closed.
			if extension not in ["res", "scn"]:
				# An owner that names no target cannot refer to one, so it need
				# not block the mutation (#1120). One that does is still refused.
				# A removal ignores references inside what it removes, as below.
				var removed: bool = operation == "remove" and targets.has(path)
				if not await _large_text_owner_is_unrelated(path, targets, removed):
					return _fault_result()
			else:
				hits = await _large_owner_references(path, targets)
		else:
			var content: Variant = await _read_bounded(path)
			if content == null:
				return _fault_result()
			if extension in ["res", "scn"]:
				hits = await _binary_references(path, content, targets)
			else:
				# One call per owner: _references lowercases and regex-scans the
				# whole file, so a per-target loop repeated that up to MAX_TARGETS
				# times.
				hits = await _references(path, content, targets)
		if not _fault.is_empty():
			return _fault_result()
		if not await _yield_if_needed():
			return _fault_result()
		if not hits.is_empty() and not (operation == "remove" and targets.has(path)):
			owners.append({"path": path, "references": hits})
	var editor_guard := _editor_state_guard(targets)
	if not editor_guard.is_empty():
		return editor_guard
	for owner in owners:
		for hit in owner.references:
			if operation == "remove":
				if not bool(params.get("force", false)):
					return _unchanged("Resource is still referenced; repair references or use force=true for known dangling references", Errors.MUTATION_SUB_STILL_REFERENCED, {"referenced_by": owners})
			elif hit.kind != "uid":
				# The sub-code names the first blocking reference's kind (#1120).
				return _unchanged("Move requires dependency path rewrites, which are unsupported; update references or use preserved uid:// references first", _path_rewrite_sub_code(str(hit.get("via", ""))), {"referenced_by": owners})
	var group: Array[Dictionary] = [{"from": source, "to": destination}]
	if not directory:
		for suffix in SIDECARS:
			if FileAccess.file_exists(source + suffix):
				group.append({"from": source + suffix, "to": destination + suffix})
	for item in group:
		if not _confined_without_links(item.from):
			return _fault_result()
		if operation != "remove" and not _destination_available(item.from, item.to):
			return _fault_result()
	# Re-read owner bytes and directory entry censuses after the yielding plan.
	if not await _revalidate():
		return _fault_result()
	if not _active():
		_expiry_fault("Filesystem request expired or was cancelled before mutation; nothing changed")
		return _fault_result()
	for item in group:
		if not _confined_without_links(item.from) or (operation != "remove" and not _destination_available(item.from, item.to)):
			return _fault_result()
	# Revalidation yields. Recheck mutable editor authority after the last
	# callback/yield, with no suspension between this guard and disk effects.
	editor_guard = _editor_state_guard(targets)
	if not editor_guard.is_empty():
		return editor_guard
	if operation == "remove":
		return _remove(source, directory, group, targets, owners, bool(params.get("permanent", false)))
	return _move(source, destination, directory, group, targets)


## The deadline is checked first, so a passed deadline wins over a caller that
## also stopped waiting.
func _active() -> bool:
	if Time.get_ticks_msec() >= _deadline:
		_stop_sub_code = Errors.DISCOVERY_SUB_EXPIRED
		return false
	if _alive.is_valid() and not bool(_alive.call()):
		_stop_sub_code = Errors.DISCOVERY_SUB_CANCELLED
		return false
	return true


func _yield_if_needed() -> bool:
	if not _active():
		_expiry_fault("Filesystem discovery expired or was cancelled; nothing changed")
		return false
	var paused := Time.get_ticks_usec()
	if paused - _yield_at >= _budget:
		await (Engine.get_main_loop() as SceneTree).process_frame
		_yield_at = Time.get_ticks_usec()
		_budget = _frame_budget(_yield_at - paused)
	if not _active():
		_expiry_fault("Filesystem discovery expired or was cancelled; nothing changed")
		return false
	return true


## The next slice for an editor that was away `gap_usec` between two slices.
## The frame sleep absorbs work shorter than itself, so a third of the gap is a
## quarter of a sleeping editor's frame and lengthens a busy one by a third.
static func _frame_budget(gap_usec: int) -> int:
	return clampi(gap_usec / BUDGET_GAP_DIVISOR, BUDGET_MIN_USEC, BUDGET_MAX_USEC)


func _collect_tree(root: String, files: Array[String]) -> bool:
	var pending: Array[String] = [root]
	var count := 0
	_walked = 0
	_walk_folders.clear()
	while not pending.is_empty():
		var path: String = pending.pop_back()
		var dir := DirAccess.open(path)
		if dir == null:
			_discovery_fault("Cannot inspect directory: %s" % path, Errors.DISCOVERY_SUB_DIRECTORY_UNREADABLE)
			return false
		dir.include_hidden = true
		if dir.list_dir_begin() != OK:
			_discovery_fault("Cannot list directory: %s" % path, Errors.DISCOVERY_SUB_DIRECTORY_UNREADABLE)
			return false
		var entries: Array[String] = []
		var name := dir.get_next()
		while not name.is_empty():
			if name not in [".", ".."]:
				var child := path.path_join(name)
				entries.append(name)
				# Engine metadata, VCS internals and the immutable loaded plugin
				# implementation are outside the user-resource owner scan.
				if child not in ["res://.godot", "res://.git", PLUGIN_TREE]:
					var skipped := dir.current_is_dir() and not _scanned(child, FileAccess.get_hidden_attribute(child))
					if not skipped and (not dir.has_method("is_link") or bool(dir.call("is_link", child))):
						_discovery_fault("Cannot establish ownership through a linked entry: %s" % child, Errors.DISCOVERY_SUB_LINKED_ENTRY)
						dir.list_dir_end()
						return false
					if skipped:
						pass
					elif dir.current_is_dir():
						pending.append(child)
					else:
						files.append(child)
					_walked += 1
					# A file directly under res:// belongs to the root, not to a
					# folder named after it.
					var top := name if path == "res://" and dir.current_is_dir() else path.trim_prefix("res://").get_slice("/", 0)
					_walk_folders[top] = int(_walk_folders.get(top, 0)) + 1
					# An asset or sidecar outside the mutation is listed for the
					# census and the link check but holds no owner, so it does
					# not use up the discovery limit.
					if skipped or dir.current_is_dir() or child.get_extension().to_lower() in OWNER_EXTENSIONS or _anchored(child):
						count += 1
					if count > _entry_limit or _walked > _walk_limit:
						var limit := "%d folders, scripts, scenes and resources" % _entry_limit if count > _entry_limit else "%d entries" % _walk_limit
						_discovery_fault("Project discovery exceeds %s; nothing changed. %s. %s" % [limit, _most_entries(), TOO_LARGE_ADVICE], Errors.DISCOVERY_SUB_ENTRY_LIMIT)
						dir.list_dir_end()
						return false
			if not await _yield_if_needed():
				dir.list_dir_end()
				return false
			# Checked as the walk goes, so a project too large to list in the
			# budget is refused then rather than when the listing ends.
			if _walk_over_budget():
				dir.list_dir_end()
				return false
			name = dir.get_next()
		dir.list_dir_end()
		# Also once per directory: an empty one never enters the loop above.
		if _walk_over_budget():
			return false
		entries.sort()
		_directories[path] = entries
	return true


## True for a mutation path, its sidecars and anything beneath it. Matched
## without regard to case, like `_scanned`; the looser match only counts more.
func _anchored(path: String) -> bool:
	var lowered := path.to_lower()
	for anchor: String in _anchors:
		var base := anchor.to_lower()
		if lowered == base or lowered.begins_with(base + "/"):
			return true
		for suffix: String in SIDECARS:
			if lowered == base + suffix:
				return true
	return false


## True, with the fault recorded, once the first walk has used its share of
## the deadline. The revalidation walk is bounded by the deadline alone.
func _walk_over_budget() -> bool:
	if not _first_walk or Time.get_ticks_msec() - (_deadline - DEADLINE_MSEC) <= _walk_budget_msec:
		return false
	_discovery_fault("Listing the project passed %.0f s after %d entries, too slow to list it again for verification before the %d s limit; nothing changed. %s. %s" % [_walk_budget_msec / 1000.0, _walked, DEADLINE_MSEC / 1000, _most_entries(), TOO_LARGE_ADVICE], Errors.DISCOVERY_SUB_ENTRY_LIMIT)
	return true


## Names the top-level folder holding the most entries the walk has listed.
## A walk that stopped at a limit has not seen the whole project, so this is
## the largest so far, not necessarily the largest.
func _most_entries() -> String:
	var name := ""
	for key: String in _walk_folders:
		if int(_walk_folders[key]) > int(_walk_folders.get(name, 0)):
			name = key
	return "Most entries seen so far are under res://%s" % name


## Godot's EditorFileSystem neither imports nor tracks anything inside a hidden
## folder or one holding a `.gdignore`, so neither holds owners; art sources or
## tool links kept there would otherwise exceed MAX_ENTRIES or refuse every
## mutation. Such a folder is still walked when it holds or lies inside a
## mutation path, so mutating there keeps the full census. `hidden` carries
## the platform flag (FILE_ATTRIBUTE_HIDDEN on Windows, UF_HIDDEN on macOS),
## which EditorFileSystem also skips; DirAccess.current_is_hidden() is not
## exposed to GDScript. Anchors match case-insensitively: on a case-insensitive volume
## a differently cased mutation path still lies inside the folder, and on a
## case-sensitive one the looser match only walks an extra folder.
func _scanned(directory: String, hidden: bool) -> bool:
	if not hidden and not directory.get_file().begins_with(".") and not FileAccess.file_exists(directory.path_join(".gdignore")):
		return true
	var folder := directory.to_lower() + "/"
	for anchor: String in _anchors:
		var path := anchor.to_lower() + "/"
		if path.begins_with(folder) or folder.begins_with(path):
			return true
	return false


func _read_bounded(path: String) -> Variant:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		_discovery_fault("Cannot safely read owner %s (unreadable)" % path, Errors.DISCOVERY_SUB_OWNER_UNREADABLE)
		return null
	if file.get_length() > MAX_FILE_BYTES:
		_discovery_fault("Cannot safely read owner %s (exceeds %d bytes)" % [path, MAX_FILE_BYTES], Errors.DISCOVERY_SUB_OWNER_TOO_LARGE)
		_fault_details["detail"] = "bounded_read"
		return null
	var bytes := PackedByteArray()
	var length := file.get_length()
	while file.get_position() < length:
		var part := file.get_buffer(mini(16384, length - file.get_position()))
		if part.is_empty():
			_discovery_fault("Short read while inspecting %s" % path, Errors.DISCOVERY_SUB_OWNER_UNREADABLE)
			return null
		bytes.append_array(part)
		_bytes += part.size()
		if _bytes > MAX_TOTAL_BYTES:
			_discovery_fault("Filesystem discovery exceeds its byte budget; nothing changed", Errors.DISCOVERY_SUB_BYTE_LIMIT)
			return null
		if not await _yield_if_needed():
			return null
	file.close()
	var digest := HashingContext.new()
	digest.start(HashingContext.HASH_SHA256)
	digest.update(bytes)
	_fingerprints[path] = digest.finish()
	return bytes


func _mutation_member(path: String, source: String, directory: bool) -> bool:
	if directory:
		return path == source or path.begins_with(source + "/")
	return path == source or path in [source + ".uid", source + ".import"]


func _file_length(path: String) -> int:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		_discovery_fault("Cannot inspect owner metadata: %s" % path, Errors.DISCOVERY_SUB_OWNER_UNREADABLE)
		return -1
	var length := file.get_length()
	file.close()
	return length


func _owner_dependencies(path: String) -> PackedStringArray:
	var dependencies := PackedStringArray()
	for dependency in ResourceLoader.get_dependencies(path):
		dependencies.append(str(dependency))
	return dependencies


## Lowercased `uid://` and path segments of the engine's dependency records.
func _dependency_segments(dependencies: PackedStringArray) -> Dictionary:
	var segments: Dictionary = {}
	for dependency in dependencies:
		for segment in dependency.split("::", false):
			segments[segment.to_lower()] = true
	return segments


func _large_owner_references(path: String, targets: Dictionary) -> Array[Dictionary]:
	var dependencies := _owner_dependencies(path)
	var dependency_paths := _dependency_segments(dependencies)
	_large_owners[path] = {
		"modified": FileAccess.get_modified_time(path),
		"size": _file_length(path),
		"dependencies": dependencies,
	}
	if int(_large_owners[path]["size"]) < 0:
		return []
	var hits: Array[Dictionary] = []
	for target: String in targets:
		if not await _yield_if_needed():
			return hits
		var uid: int = targets[target].uid
		var uid_text := ResourceUID.id_to_text(uid) if uid != ResourceUID.INVALID_ID else ""
		if dependency_paths.has(target.to_lower()) or (not uid_text.is_empty() and dependency_paths.has(uid_text.to_lower())):
			# A dependency path can be a UID-backed ext_resource. Without reading
			# the oversized owner we cannot prove the file reference is safe to
			# rewrite, so fail closed for moves; force-remove may still use it.
			hits.append({"path": target, "kind": "path", "via": "oversized_binary"})
	return hits


## The lowercase ASCII strings one of which every reference `_references` can
## report must contain: a target's file name (an absolute or relative path
## literal ends in it) or its `uid://` text. Empty when a name is not ASCII,
## because the stream compares bytes and cannot fold other letters' case.
## UIDs come first: a real reference usually holds both, and `name_match` should
## mean that only the looser name was found (#1359). The owner's own UID is left
## out: a scene's header holds it, and a move preserves it.
func _stream_needles(owner: String, targets: Dictionary) -> PackedStringArray:
	var uids := PackedStringArray()
	var needles: Dictionary = {}
	for target: String in targets:
		var name := target.get_file().to_lower()
		if name.is_empty() or name.to_utf8_buffer().size() != name.length():
			return PackedStringArray()
		needles[name] = true
		var uid: int = targets[target].uid
		if uid != ResourceUID.INVALID_ID and target != owner:
			uids.append(ResourceUID.id_to_text(uid).to_lower())
	uids.append_array(PackedStringArray(needles.keys()))
	return uids


## True when an owner over MAX_FILE_BYTES provably names no target, read in
## STREAM_CHUNK_BYTES pieces. False with a fault otherwise: the owner names a
## target (or might), it cannot be read, or the request stopped. An owner that
## is itself `removed` is only fingerprinted, whatever it names.
func _large_text_owner_is_unrelated(path: String, targets: Dictionary, removed: bool) -> bool:
	var too_large := "Cannot safely read owner %s (exceeds %d bytes)" % [path, MAX_FILE_BYTES]
	var may_refer := "Cannot safely read owner %s (exceeds %d bytes and may refer to the target)" % [path, MAX_FILE_BYTES]
	var needles := PackedStringArray() if removed else _stream_needles(path, targets)
	if needles.is_empty() and not removed:
		_discovery_fault(too_large, Errors.DISCOVERY_SUB_OWNER_TOO_LARGE)
		_fault_details["detail"] = "non_ascii_target" if not targets.is_empty() else "no_targets"
		return false
	var keep := 2
	for needle in needles:
		keep = maxi(keep, needle.length() - 1)
	var modified := FileAccess.get_modified_time(path)
	if Time.get_unix_time_from_system() - modified < STREAM_SETTLE_SEC:
		_discovery_fault("Owner %s was written moments ago; retry in a few seconds" % path, Errors.DISCOVERY_SUB_CHANGED)
		return false
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		_discovery_fault("Cannot safely read owner %s (unreadable)" % path, Errors.DISCOVERY_SUB_OWNER_UNREADABLE)
		return false
	var length := file.get_length()
	var digest := HashingContext.new()
	digest.start(HashingContext.HASH_SHA256)
	var cleared := await _stream_names_no_target(file, length, needles, keep, digest)
	# Close before returning on every path: the caller's continuation can run
	# before this frame is released, and Windows refuses to replace or move a
	# file that still has an open handle.
	file.close()
	if not cleared:
		if _fault.is_empty():
			_discovery_fault(may_refer, Errors.DISCOVERY_SUB_OWNER_TOO_LARGE)
			# In a folder, a match on a sibling target is not the owner's own.
			var own_match := targets.has(path) and _stream_match == path.get_file().to_lower()
			_fault_details["detail"] = "self_match" if own_match else _stream_refusal
		return false
	# Rechecked by `_large_owners_unchanged`: by content, then by size and
	# modified time once nothing can suspend before the disk effect.
	_streamed_owners[path] = {"modified": modified, "size": length, "digest": digest.finish()}
	return true


## False when a piece names a target or might, with no fault, and when the read
## fails or the request stops, with that fault recorded. With no needles the
## file is only read and digested.
func _stream_names_no_target(file: FileAccess, length: int, needles: PackedStringArray, keep: int, digest: HashingContext) -> bool:
	_started_stream = true
	# UIDs precede filenames in needles. After a loose hit only the UID
	# prefix can improve the diagnosis, even in a later chunk.
	var name_match := ""
	var has_uids := not needles.is_empty() and needles[0].begins_with("uid://")
	var tail := ""
	var raw_tail := ""
	while file.get_position() < length:
		var part := file.get_buffer(mini(STREAM_CHUNK_BYTES, length - file.get_position()))
		if part.is_empty():
			_discovery_fault("Short read while inspecting %s" % file.get_path(), Errors.DISCOVERY_SUB_OWNER_UNREADABLE)
			return false
		digest.update(part)
		if needles.is_empty():
			if not await _yield_if_needed():
				return false
			continue
		# Latin-1 keeps every ASCII byte in place, so a piece boundary inside a
		# multi-byte character cannot hide or invent an ASCII match. A NUL would
		# end the decoded text early; no script or text resource contains one.
		if part.find(0) >= 0:
			_stream_refusal = "nul_byte"
			return false
		var decoded := part.get_string_from_ascii()
		var raw := raw_tail + decoded
		for ambiguous: String in STREAM_AMBIGUOUS:
			if raw.contains(ambiguous):
				_stream_refusal = "ambiguous_character"
				return false
		raw_tail = raw.right(2)
		var text := tail + decoded.to_lower()
		var checked := 0
		for needle in needles:
			if not name_match.is_empty() and not needle.begins_with("uid://"):
				break
			if text.contains(needle):
				if needle.begins_with("uid://"):
					_stream_match = needle
					_stream_refusal = "uid_match"
					return false
				name_match = needle
				break
			checked += 1
			if checked % 32 == 0 and not await _yield_if_needed():
				return false
		if not has_uids and not name_match.is_empty():
			break
		tail = text.right(keep)
		if not await _yield_if_needed():
			return false
	if not name_match.is_empty():
		_stream_match = name_match
		_stream_refusal = "name_match"
		return false
	return true


func _binary_references(path: String, bytes: PackedByteArray, targets: Dictionary) -> Array[Dictionary]:
	var hits: Array[Dictionary] = []
	var payload: Variant = _binary_scan_bytes(path, bytes)
	if payload == null:
		return hits
	# The binary format stores an ext_resource UID as an integer, which no text
	# scan can see, so the engine's dependency records are consulted as well.
	var dependency_paths := _dependency_segments(_owner_dependencies(path))
	for target: String in targets:
		# Keep cancellation and frame progress even when a path match continues.
		if not await _yield_if_needed():
			return hits
		var uid: int = targets[target].uid
		var uid_text := ResourceUID.id_to_text(uid) if uid != ResourceUID.INVALID_ID else ""
		var uses_path: bool = (
			_bytes_contains_ci(payload, target.to_utf8_buffer())
			or dependency_paths.has(target.to_lower())
			or (not uid_text.is_empty() and dependency_paths.has(uid_text.to_lower()))
		)
		var uses_uid: bool = not uid_text.is_empty() and _bytes_contains_ci(payload, uid_text.to_utf8_buffer())
		if uses_path:
			hits.append({"path": target, "kind": "path", "via": "binary_resource"})
		elif uses_uid:
			if not ResourceUID.has_id(uid) or ResourceUID.get_id_path(uid) != target:
				_uid_fault(target, uid, path)
				return hits
			hits.append({"path": target, "kind": "uid"})
	return hits


## The bytes a literal scan can inspect. The editor saves binary resources
## compressed by default (`filesystem/on_save/compress_binary_resources`), and
## a compressed container shows none of its serialized paths, so expand it
## first. Layout: magic, mode, block size and expanded size (u32 each), one
## u32 compressed size per block, then the blocks.
##
## Returns an empty array when the expanded payload exceeds the per-file limit
## (the caller then relies on dependency records alone, like any oversized
## binary owner) and null, with a fault, for a container that cannot be read.
func _binary_scan_bytes(path: String, bytes: PackedByteArray) -> Variant:
	if bytes.size() < 4 or bytes.slice(0, 4).get_string_from_ascii() != COMPRESSED_MAGIC:
		return bytes
	var unreadable := "Cannot inspect compressed binary owner: %s" % path
	if bytes.size() < 16:
		_discovery_fault(unreadable, Errors.DISCOVERY_SUB_BINARY_UNREADABLE)
		return null
	var mode := bytes.decode_u32(4)
	var block_size := bytes.decode_u32(8)
	var total := bytes.decode_u32(12)
	if mode > FileAccess.COMPRESSION_BROTLI or block_size == 0:
		_discovery_fault(unreadable, Errors.DISCOVERY_SUB_BINARY_UNREADABLE)
		return null
	if total > MAX_FILE_BYTES:
		return PackedByteArray()
	var block_count := total / block_size + 1
	var offset := 16 + block_count * 4
	if offset > bytes.size():
		_discovery_fault(unreadable, Errors.DISCOVERY_SUB_BINARY_UNREADABLE)
		return null
	var payload := PackedByteArray()
	for index in block_count:
		var compressed_size := bytes.decode_u32(16 + index * 4)
		var expected := total % block_size if index == block_count - 1 else block_size
		if offset + compressed_size > bytes.size():
			_discovery_fault(unreadable, Errors.DISCOVERY_SUB_BINARY_UNREADABLE)
			return null
		if expected > 0:
			var block := bytes.slice(offset, offset + compressed_size).decompress(expected, mode)
			if block.size() != expected:
				_discovery_fault(unreadable, Errors.DISCOVERY_SUB_BINARY_UNREADABLE)
				return null
			payload.append_array(block)
		offset += compressed_size
	_bytes += payload.size()
	if _bytes > MAX_TOTAL_BYTES:
		_discovery_fault("Filesystem discovery exceeds its byte budget; nothing changed", Errors.DISCOVERY_SUB_BYTE_LIMIT)
		return null
	return payload


func _ascii_lower(value: int) -> int:
	if value >= 65 and value <= 90:
		return value + 32
	return value


func _bytes_contains_ci(haystack: PackedByteArray, needle: PackedByteArray) -> bool:
	if needle.is_empty() or haystack.size() < needle.size():
		return false
	var lower := _ascii_lower(needle[0])
	var upper := lower - 32 if lower >= 97 and lower <= 122 else lower
	var candidates := [lower]
	if candidates[0] != upper:
		candidates.append(upper)
	for candidate in candidates:
		var position := haystack.find(candidate)
		while position >= 0:
			if position + needle.size() <= haystack.size():
				var matches := true
				for index in needle.size():
					if _ascii_lower(haystack[position + index]) != _ascii_lower(needle[index]):
						matches = false
						break
				if matches:
					return true
			position = haystack.find(candidate, position + 1)
	return false


func _references(path: String, bytes: PackedByteArray, targets: Dictionary) -> Array[Dictionary]:
	var hits: Array[Dictionary] = []
	# Compare paths conservatively across case-insensitive project volumes.
	# A case-only false positive on a sensitive volume is a safe refusal.
	var text := bytes.get_string_from_utf8().to_lower()
	# Relative preload/load literals are path dependencies too. Never rewrite
	# source text: recognizing one causes an unchanged refusal below.
	var literals := RegEx.new()
	literals.compile("[\"']([^\"'\\n]+)[\"']")
	var relative_paths: Dictionary = {}
	for literal in literals.search_all(text):
		var value: String = literal.get_string(1)
		if not value.contains(":"):
			relative_paths[path.get_base_dir().path_join(value).simplify_path().to_lower()] = true
			# ResourceLoader.load uses the project root for bare paths.
			relative_paths["res://".path_join(value).simplify_path().to_lower()] = true
	for target: String in targets:
		# Keep cancellation and frame progress even when a path match continues.
		if not await _yield_if_needed():
			return hits
		var target_text := target.to_lower()
		var uid: int = targets[target].uid
		var uid_text := ResourceUID.id_to_text(uid) if uid != ResourceUID.INVALID_ID else ""
		var uses_uid := not uid_text.is_empty() and (("\"%s\"" % uid_text) in text or ("'%s'" % uid_text) in text)
		if relative_paths.has(target_text):
			hits.append({"path": target, "kind": "path", "via": "relative_literal"})
			continue
		var uses_path := ("\"%s\"" % target_text) in text or ("'%s'" % target_text) in text
		if uses_path:
			# A stored ext_resource fallback path is safe only with this exact
			# target's preserved UID on the same header. Other strings block.
			var only_uid_headers := path.get_extension().to_lower() in ["tscn", "tres"] and not (("'%s'" % target_text) in text)
			var header_without_uid := false
			for line in text.split("\n"):
				if ("\"%s\"" % target_text) in line:
					var header: bool = line.strip_edges().begins_with("[ext_resource ")
					var uid_header: bool = header and not uid_text.is_empty() and ("uid=\"%s\"" % uid_text) in line
					header_without_uid = header_without_uid or (header and not uid_header)
					only_uid_headers = only_uid_headers and uid_header
			if not only_uid_headers:
				hits.append({"path": target, "kind": "path", "via": _text_literal_via(path, header_without_uid)})
				continue
			uses_uid = true
		if uses_uid:
			if not ResourceUID.has_id(uid) or ResourceUID.get_id_path(uid) != target:
				_uid_fault(target, uid, path)
				return hits
			hits.append({"path": target, "kind": "uid"})
	return hits


func _editor_state_guard(targets: Dictionary) -> Dictionary:
	var settings := _settings_references(targets)
	if not settings.is_empty():
		return _unchanged("Project settings reference this resource; update those settings explicitly before mutating it", Errors.MUTATION_SUB_PROJECT_SETTING_REFERENCE, {"settings": settings})
	for scene in EditorInterface.get_open_scenes():
		if targets.has(scene):
			return _unchanged("Close affected scene tabs (scene_manage(op=\"close\")) before mutating their files", Errors.MUTATION_SUB_SCENE_OPEN, {"scene": scene})
	for target: String in targets:
		var uid: int = targets[target].uid
		if uid != ResourceUID.INVALID_ID and (not ResourceUID.has_id(uid) or ResourceUID.get_id_path(uid) != target):
			var state := _uid_state(target, uid)
			if not state.has("mapped_path"):
				return _unchanged("%s; nothing changed" % _uid_unknown_message(state), Errors.MUTATION_SUB_UID_UNKNOWN, state)
			return _unchanged("%s; nothing changed" % _uid_elsewhere_message(state), Errors.MUTATION_SUB_UID_NOT_AUTHORITATIVE, state)
	return {}


func _settings_references(targets: Dictionary) -> Array[String]:
	var settings: Array[String] = []
	for prop in ProjectSettings.get_property_list():
		var name := str(prop.name)
		var value: Variant = ProjectSettings.get_setting(name)
		if not value is String:
			continue
		var path: String = value.trim_prefix("*")
		if path.begins_with("uid://"):
			var uid := ResourceUID.text_to_id(path)
			path = ResourceUID.get_id_path(uid) if ResourceUID.has_id(uid) else path
		if targets.has(path):
			settings.append(name)
	return settings


func _revalidate() -> bool:
	var original_directories := _directories.duplicate(true)
	_directories.clear()
	var files: Array[String] = []
	if not await _collect_tree("res://", files):
		return false
	if _directories != original_directories:
		_discovery_fault("Project entries changed during discovery; retry after changes settle", Errors.DISCOVERY_SUB_CHANGED)
		return false
	var original := _fingerprints.duplicate(true)
	for path in original:
		if await _read_bounded(path) == null:
			return false
		if _fingerprints[path] != original[path]:
			_discovery_fault("Owner changed during discovery: %s" % path, Errors.DISCOVERY_SUB_CHANGED)
			return false
	return await _large_owners_unchanged()


func _large_owners_unchanged() -> bool:
	var original_large := _large_owners.duplicate(true)
	for path in original_large:
		if not await _large_owner_unchanged(path, original_large[path]):
			# Keep an expiry, cancellation or unreadable-owner fault the check
			# recorded; only an observed difference is a change.
			if _fault.is_empty():
				_discovery_fault("Owner changed during discovery: %s" % path, Errors.DISCOVERY_SUB_CHANGED)
			return false
	# No file is locked, here or for any other owner, so revalidation catches
	# most saves made while discovery runs but not all: one can land after an
	# owner's re-read, restore a modified time, or race the disk effect
	# (docs/TOOLS.md).
	# Streamed owners: compare content first, which yields, then size and
	# modified time in one pass with no suspension. A save that lands during a
	# yield above would otherwise go unseen, and nothing suspends between this
	# pass and the disk effect. Large affected assets get only this pass.
	for path: String in _streamed_owners:
		if not await _streamed_owner_content_unchanged(path, _streamed_owners[path]):
			if _fault.is_empty():
				_discovery_fault("Owner changed during discovery: %s" % path, Errors.DISCOVERY_SUB_CHANGED)
			return false
	var by_metadata := _streamed_owners.merged(_large_members)
	for path: String in by_metadata:
		var original: Dictionary = by_metadata[path]
		var size := _file_length(path) if FileAccess.file_exists(path) else -1
		if size != int(original.size) or FileAccess.get_modified_time(path) != int(original.modified):
			if _fault.is_empty():
				_discovery_fault("Owner changed during discovery: %s" % path, Errors.DISCOVERY_SUB_CHANGED)
			return false
	return true


## Reads a streamed owner again in pieces and compares its SHA-256, so a
## rewrite made between the scan and this read is seen even if it keeps the
## size and the modified second. A write to a piece this read has already
## passed is not.
func _streamed_owner_content_unchanged(path: String, original: Dictionary) -> bool:
	if not FileAccess.file_exists(path):
		return false
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return false
	var length := file.get_length()
	var digest := HashingContext.new()
	digest.start(HashingContext.HASH_SHA256)
	var read := length == int(original.size) and await _stream_names_no_target(file, length, PackedStringArray(), 2, digest)
	file.close()
	return read and digest.finish() == original.digest


func _large_owner_unchanged(path: String, original: Dictionary) -> bool:
	if not FileAccess.file_exists(path):
		return false
	if FileAccess.get_modified_time(path) != int(original.get("modified", 0)):
		return false
	if _file_length(path) != int(original.get("size", -1)):
		return false
	if str(_owner_dependencies(path)) != str(original.get("dependencies", PackedStringArray())):
		return false
	return await _yield_if_needed()


func _confined_without_links(path: String) -> bool:
	var linked := McpPathValidator.linked_segment(path)
	if linked == "res://":
		_refusal_fault("Filesystem link inspection is unavailable; refusing mutation", Errors.MUTATION_SUB_LINK_INSPECTION_UNAVAILABLE)
		return false
	if not linked.is_empty():
		_refusal_fault("Linked filesystem paths cannot be mutated: %s" % linked, Errors.MUTATION_SUB_LINKED_PATH)
		return false
	return true


func _destination_available(source: String, destination: String) -> bool:
	if not _confined_without_links(destination):
		return false
	if not FileAccess.file_exists(destination) and not DirAccess.dir_exists_absolute(destination):
		return true
	var parent := source.get_base_dir()
	if parent == destination.get_base_dir() and source.to_lower() == destination.to_lower():
		var dir := DirAccess.open(parent)
		if dir != null and dir.has_method("is_equivalent"):
			dir.include_hidden = true
			var entries := dir.get_files() + dir.get_directories()
			if entries.has(source.get_file()) and not entries.has(destination.get_file()) and bool(dir.call("is_equivalent", source, destination)):
				return true
	_refusal_fault("Destination already exists or case-only identity is ambiguous: %s" % destination, Errors.MUTATION_SUB_DESTINATION_EXISTS)
	return false


func _rename(source: String, destination: String) -> int:
	if _io.is_valid():
		return int(_io.call("rename", source, destination))
	return DirAccess.rename_absolute(source, destination)


func _move(source: String, destination: String, directory: bool, group: Array[Dictionary], targets: Dictionary) -> Dictionary:
	var applied: Array[Dictionary] = []
	for item in group:
		var code := _rename(item.from, item.to)
		if code != OK:
			var unrestored: Array[Dictionary] = []
			for index in range(applied.size() - 1, -1, -1):
				var prior := applied[index]
				if _rename(prior.to, prior.from) != OK:
					unrestored.append(prior)
			var outcome := "unchanged" if applied.is_empty() else ("rolled_back" if unrestored.is_empty() else "partial")
			if not unrestored.is_empty():
				_reconcile_move(targets, source, destination, false)
			return _failure("Move failed: %s" % error_string(code), outcome, {"applied": applied, "unrestored": unrestored})
		applied.append(item)
	_reconcile_move(targets, source, destination)
	var moved: Array[Dictionary] = []
	for old_path: String in targets:
		moved.append({"from": old_path, "to": destination + old_path.trim_prefix(source)})
	return {"data": {"path": source, "new_path": destination, "kind": "directory" if directory else "file",
		"moved": moved, "moved_count": moved.size(), "uids_updated": _uid_count(targets), "outcome": "committed", "scan_required": directory,
		"dependencies_updated": [], "project_settings_updated": [], "warnings": [], "undoable": false,
		"reason": "Filesystem moves are persistent; move the resource back explicitly to revert"}}


func _reconcile_move(targets: Dictionary, source: String, destination: String, refresh_editor: bool = true) -> void:
	var efs := EditorInterface.get_resource_filesystem()
	for old_path: String in targets:
		var new_path := destination + old_path.trim_prefix(source)
		var actual := new_path if FileAccess.file_exists(new_path) else old_path
		var uid: int = targets[old_path].uid
		if uid != ResourceUID.INVALID_ID:
			if ResourceUID.has_id(uid):
				ResourceUID.set_id(uid, actual)
			else:
				ResourceUID.add_id(uid, actual)
		if actual != old_path and ResourceLoader.has_cached(old_path):
			var cached := ResourceLoader.get_cached_ref(old_path)
			if cached != null:
				cached.take_over_path(actual)
		# Updating a missing path removes orphan UID sidecars. On partial
		# outcomes retain those bytes for explicit recovery instead.
		if efs != null and refresh_editor:
			if old_path.to_lower() != actual.to_lower():
				efs.update_file(old_path)
			efs.update_file(actual)


func _remove(source: String, directory: bool, group: Array[Dictionary], targets: Dictionary, owners: Array, permanent: bool) -> Dictionary:
	var removed: Array[String] = []
	var failure := OK
	for item in group:
		var code: int
		if _io.is_valid():
			code = int(_io.call("remove" if permanent else "trash", item.from, ""))
		else:
			code = DirAccess.remove_absolute(item.from) if permanent else OS.move_to_trash(ProjectSettings.globalize_path(item.from))
		if code != OK:
			failure = code
			break
		removed.append(item.from)
	var efs := EditorInterface.get_resource_filesystem()
	for target: String in targets:
		if FileAccess.file_exists(target):
			continue
		var uid: int = targets[target].uid
		if uid != ResourceUID.INVALID_ID and ResourceUID.has_id(uid):
			ResourceUID.remove_id(uid)
		if efs != null and failure == OK:
			efs.update_file(target)
	if failure != OK:
		var remaining: Array[String] = []
		for item in group:
			if FileAccess.file_exists(item.from) or DirAccess.dir_exists_absolute(item.from):
				remaining.append(item.from)
		return _failure("Removal failed: %s" % error_string(failure), "unchanged" if removed.is_empty() else "partial",
			{"removed": removed, "remaining": remaining, "trashed": not permanent})
	return {"data": {"path": source, "kind": "directory" if directory else "file", "removed": targets.keys(),
		"removed_count": targets.size(), "trashed": not permanent, "uids_released": _uid_count(targets),
		"project_settings_cleared": [], "referenced_by": owners, "outcome": "committed", "scan_required": directory, "warnings": [], "undoable": false,
		"reason": "Permanently deleted" if permanent else "Moved to the OS trash; restore it there to revert"}}


static func _uid_count(targets: Dictionary) -> int:
	var count := 0
	for entry in targets.values():
		if entry.uid != ResourceUID.INVALID_ID:
			count += 1
	return count


static func _is_sidecar(path: String) -> bool:
	return path.ends_with(".uid") or path.ends_with(".import")


## What the editor's UID cache holds for a target's UID. `mapped_path` is
## present only when the cache maps the UID, to a path other than the target.
static func _uid_state(target: String, uid: int) -> Dictionary:
	var state := {"target": target, "uid": ResourceUID.id_to_text(uid)}
	if ResourceUID.has_id(uid):
		state["mapped_path"] = ResourceUID.get_id_path(uid)
	return state


static func _uid_unknown_message(state: Dictionary) -> String:
	return "The editor has no record of UID %s for %s; run filesystem_manage(op=\"scan\") and retry, and restart the editor if it persists" % [state.uid, state.target]


static func _uid_elsewhere_message(state: Dictionary) -> String:
	return "UID %s of %s is registered to %s: two files share that UID, or the file was moved or renamed outside the editor" % [state.uid, state.target, state.mapped_path]


## An owner refers to a target by a UID the cache does not map to it. The
## sub-code says whether the cache has no entry or maps the UID elsewhere, and
## `error.data` carries the UID, that other path and the owner (#1120).
func _uid_fault(target: String, uid: int, owner: String) -> void:
	var state := _uid_state(target, uid)
	var unknown := not state.has("mapped_path")
	var message := _uid_unknown_message(state) if unknown else _uid_elsewhere_message(state)
	_discovery_fault("%s (referenced by %s)" % [message, owner], Errors.DISCOVERY_SUB_UID_UNKNOWN if unknown else Errors.DISCOVERY_SUB_UID_UNRESOLVED)
	_fault_details = state.merged({"owner": owner})


func _set_fault(message: String, code: String = "", sub_code: String = "") -> void:
	_fault_details = {}
	_fault = message
	_fault_code = code
	_fault_sub_code = sub_code


## Every FILESYSTEM_DISCOVERY_FAILED refusal goes through here so it carries a
## `data.sub_code` naming its refusal path (#1120). The sub-code is a fixed
## vocabulary from utils/error_codes.gd; the message keeps the path detail.
func _discovery_fault(message: String, sub_code: String) -> void:
	_set_fault(message, Errors.FILESYSTEM_DISCOVERY_FAILED, sub_code)


## `_active()` failed: report the reason that check saw. A cancelled job's
## result is never delivered (`_finish` drops it), so DISCOVERY_CANCELLED stays
## local to the job and never reaches the caller or telemetry.
func _expiry_fault(message: String) -> void:
	var cancelled := _stop_sub_code == Errors.DISCOVERY_SUB_CANCELLED
	_discovery_fault(message, Errors.DISCOVERY_SUB_CANCELLED if cancelled else Errors.DISCOVERY_SUB_EXPIRED)
	if not cancelled:
		_fault_details["detail"] = "stream_started" if _started_stream else "no_stream"


## A request refusal found by a helper: `_fault_result()` returns it through
## `_unchanged` with this MUTATION_SUB_* sub-code (#1120).
func _refusal_fault(message: String, sub_code: String) -> void:
	_set_fault(message, "", sub_code)


func _fault_result() -> Dictionary:
	if _fault_code == Errors.FILESYSTEM_DISCOVERY_FAILED:
		return _failure(_fault, "unchanged", _fault_details.merged({"sub_code": _fault_sub_code}, true), _fault_code)
	return _unchanged(_fault, _fault_sub_code)


## Every request refusal goes through here. The top-level code stays the
## generic invalid-params code so telemetry history compares across versions;
## `data.sub_code` names which refusal path fired (#1120), from the fixed
## MUTATION_SUB_* vocabulary in utils/error_codes.gd. The message keeps the
## path detail.
static func _unchanged(message: String, sub_code: String, details: Dictionary = {}) -> Dictionary:
	return _failure(message, "unchanged", details.merged({"sub_code": sub_code}, true), Errors.INVALID_PARAMS)


## Which literal-path reference blocked a move, from the hit's `via`.
static func _path_rewrite_sub_code(via: String) -> String:
	match via:
		"ext_resource":
			return Errors.MUTATION_SUB_PATH_REWRITE_EXT_RESOURCE
		"resource_string":
			return Errors.MUTATION_SUB_PATH_REWRITE_RESOURCE_STRING
		"script_literal":
			return Errors.MUTATION_SUB_PATH_REWRITE_SCRIPT_LITERAL
		"shader_literal":
			return Errors.MUTATION_SUB_PATH_REWRITE_SHADER_LITERAL
		"relative_literal":
			return Errors.MUTATION_SUB_PATH_REWRITE_RELATIVE_LITERAL
		"binary_resource":
			return Errors.MUTATION_SUB_PATH_REWRITE_BINARY_RESOURCE
		"oversized_binary":
			return Errors.MUTATION_SUB_PATH_REWRITE_OVERSIZED_BINARY
	return Errors.MUTATION_SUB_PATH_REWRITE_UNCLASSIFIED


## The kind of a quoted `res://` target path in a text owner: an ext_resource
## header without the target's preserved UID, another string in a text scene or
## resource, or a literal in shader or script source.
static func _text_literal_via(owner_path: String, header_without_uid: bool) -> String:
	match owner_path.get_extension().to_lower():
		"tscn", "tres":
			return "ext_resource" if header_without_uid else "resource_string"
		"gdshader", "gdshaderinc":
			return "shader_literal"
	return "script_literal"


static func _failure(message: String, outcome: String, details: Dictionary, code: String = Errors.INTERNAL_ERROR) -> Dictionary:
	var result := Errors.make(code, message)
	result.error["data"] = details.merged({"outcome": outcome, "retry_safe": outcome in ["unchanged", "rolled_back"]}, true)
	return result


static func _reserved(path: String) -> bool:
	var normalized := path.to_lower().trim_suffix("/")
	for reserved: String in ["res://.godot", "res://.git", PLUGIN_TREE]:
		if normalized == reserved or normalized.begins_with(reserved + "/") or reserved.begins_with(normalized + "/"):
			return true
	return false
