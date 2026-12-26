@tool
extends "res://addons/godot_ai/handlers/command_handler.gd"

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const ScenePlacement := preload("res://addons/godot_ai/handlers/scene_instance_placement.gd")
const SceneDiskState := preload("res://addons/godot_ai/utils/scene_disk_state.gd")

## Handles scene tree reading and node search.

var _connection: McpConnection
var _undo_redo: EditorUndoRedoManager
var _disk_state: SceneDiskState
var _save_scene_callable: Callable = Callable()
var _save_scene_as_callable: Callable = Callable()
var _scene_tabs: SceneTabs = SceneTabs.new()


## The editor state used by the close and inherit guards. Tests swap in a
## subclass so they do not depend on the test runner's tabs or undo history.
class SceneTabs:
	extends RefCounted

	func open_scenes() -> PackedStringArray:
		return EditorInterface.get_open_scenes()

	func unsaved_scenes() -> PackedStringArray:
		return EditorInterface.get_unsaved_scenes()

	func global_history_may_be_unsaved() -> bool:
		var undo_redo := EditorInterface.get_editor_undo_redo()
		if undo_redo.is_committing_action():
			return true
		var history := undo_redo.get_history_undo_redo(EditorUndoRedoManager.GLOBAL_HISTORY)
		# Godot 4.7 keeps the global saved marker internal. Count redo entries
		# too, and reject a history cleared after its initial version of 1.
		return history == null or history.get_version() != 1 or history.get_history_count() != 0

	func current_path() -> String:
		var root := EditorInterface.get_edited_scene_root()
		return root.scene_file_path if root else ""

	## Switching to an already-open tab is synchronous; it is a silent no-op
	## while the editor is mid scene change, so callers re-check current_path().
	func switch_to(path: String) -> void:
		EditorInterface.open_scene_from_path(path)

	## Closes the current tab and drops its unsaved edits without prompting.
	func close_current() -> int:
		return EditorInterface.close_scene()


func _init(
	connection: McpConnection = null,
	undo_redo: EditorUndoRedoManager = null,
	disk_state: SceneDiskState = null,
) -> void:
	_connection = connection
	_undo_redo = undo_redo
	_disk_state = disk_state


func get_scene_tree(params: Dictionary) -> Dictionary:
	var max_depth: int = params.get("depth", 10)
	var offset: int = maxi(0, int(params.get("offset", 0)))
	# limit <= 0 means "no limit" (the hierarchy resource reads the whole tree);
	# the scene_get_hierarchy tool passes an explicit positive limit. Paginating
	# here — rather than walking + serializing the full tree and slicing on the
	# Python side — means only the requested window builds node dicts and clean
	# scene paths, and only the window crosses the WebSocket.
	var limit: int = int(params.get("limit", 0))
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		return {"data": {
			"nodes": [],
			"total_count": 0,
			"offset": offset,
			"limit": limit,
			"has_more": false,
			"message": "No scene open",
		}}

	var nodes: Array[Dictionary] = []
	# index_ref[0] is the running DFS index shared across the recursion (Arrays
	# pass by reference in GDScript). The walk still visits every node to get an
	# accurate total_count, but only materializes those inside the window.
	var index_ref: Array[int] = [0]
	# _walk_tree self-seeds the root's path for full reads; pass "" explicitly.
	_walk_tree(scene_root, nodes, 0, max_depth, scene_root, offset, limit, index_ref, "")
	var total: int = index_ref[0]
	return {"data": {
		"nodes": nodes,
		"total_count": total,
		"offset": offset,
		"limit": limit,
		"has_more": limit > 0 and offset + limit < total,
	}}


func get_open_scenes(_params: Dictionary) -> Dictionary:
	var scene_paths := EditorInterface.get_open_scenes()
	var scene_root := EditorInterface.get_edited_scene_root()
	var current := scene_root.scene_file_path if scene_root else ""
	return {
		"data": {
			"scenes": scene_paths,
			"current_scene": current,
			"count": scene_paths.size(),
		}
	}


func find_nodes(params: Dictionary) -> Dictionary:
	var name_filter: String = params.get("name", "")
	var type_filter: String = params.get("type", "")
	var group_filter: String = params.get("group", "")

	if name_filter.is_empty() and type_filter.is_empty() and group_filter.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "At least one filter (name, type, group) is required")

	var _scene_check := McpNodeValidator.require_scene_or_error()
	if _scene_check.has("error"):
		return _scene_check
	var scene_root: Node = _scene_check.scene_root

	var results: Array[Dictionary] = []
	_find_recursive(scene_root, scene_root, name_filter, type_filter, group_filter, results)
	return {"data": {"nodes": results, "count": results.size()}}


func _find_recursive(node: Node, scene_root: Node, name_filter: String, type_filter: String, group_filter: String, out: Array[Dictionary]) -> void:
	var matches := true

	if not name_filter.is_empty():
		if node.name.to_lower().find(name_filter.to_lower()) == -1:
			matches = false

	if matches and not type_filter.is_empty():
		if node.get_class() != type_filter:
			matches = false

	if matches and not group_filter.is_empty():
		if not node.is_in_group(group_filter):
			matches = false

	if matches:
		out.append({
			"name": node.name,
			"type": node.get_class(),
			"path": McpScenePath.from_node(node, scene_root),
		})

	for child in node.get_children():
		_find_recursive(child, scene_root, name_filter, type_filter, group_filter, out)


## Create a new scene with the given root node type, save to disk, and open it.
func create_scene(params: Dictionary) -> Dictionary:
	var root_type: String = params.get("root_type", "Node3D")
	var path: String = params.get("path", "")

	if path.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: path")

	var path_err = McpPathValidator.path_error(path, "path", true)
	if path_err != null:
		return path_err

	## Validate again after adding the extension, so the path that is written
	## is checked too (#1305: `res://x` passed while `res://x.tscn` was a link).
	## The first check still refuses names like `res://project.godot`.
	if not path.ends_with(".tscn") and not path.ends_with(".scn"):
		path += ".tscn"
		path_err = McpPathValidator.path_error(path, "path", true)
		if path_err != null:
			return path_err

	if not ClassDB.class_exists(root_type):
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "Unknown node type: %s" % root_type)
	if not ClassDB.is_parent_class(root_type, "Node"):
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "%s is not a Node type" % root_type)

	# Ensure parent directory exists
	var dir_path := path.get_base_dir()
	if not DirAccess.dir_exists_absolute(dir_path):
		var err := DirAccess.make_dir_recursive_absolute(dir_path)
		if err != OK:
			return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to create directory: %s" % dir_path)

	var root: Node = ClassDB.instantiate(root_type)
	if root == null:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to instantiate %s" % root_type)

	var root_name: String = params.get("root_name", "")
	if root_name.is_empty():
		root_name = path.get_file().get_basename()
	root.name = root_name

	if _connection:
		_connection.pause_processing = true
	var err := _pack_and_save_with_uid(root, path)
	if err == OK:
		EditorInterface.open_scene_from_path(path)
	if _connection:
		_connection.pause_processing = false

	if err != OK:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to save scene: %s" % error_string(err))

	return {
		"data": {
			"path": path,
			"root_type": root_type,
			"root_name": root_name,
			"undoable": false,
			"reason": "Scene creation involves file system operations",
		}
	}


## Pack `root` and save it to `path`, embedding a fresh uid or preserving the
## one `path` already had — the exact save sequence `create_scene` runs,
## minus the `pause_processing` guard (the caller owns that, since it also
## needs to bracket `open_scene_from_path`) and minus opening the scene
## (switching the editor's active scene isn't safe inside the shared test
## runner, so tests call this directly instead of going through
## `create_scene` end-to-end). Frees `root`. Returns `OK`, or the first
## `Error` encountered.
func _pack_and_save_with_uid(root: Node, path: String) -> Error:
	var packed := PackedScene.new()
	packed.pack(root)
	root.free()

	# Captured BEFORE the save below overwrites the file — see
	# McpResourceIO.ensure_uid's doc comment.
	var prior_uid := ResourceLoader.get_resource_uid(path) if FileAccess.file_exists(path) else ResourceUID.INVALID_ID

	var err := ResourceSaver.save(packed, path)
	if err == OK:
		err = McpResourceIO.ensure_uid(path, prior_uid)
	return err


const _INHERIT_WORK := "inherit_scene"
const _INHERIT_TIMEOUT_MSEC := 10000
const _INHERIT_SETTLE_MSEC := 3000


## Create and open a saved scene with a native, immediate inheritance link.
func inherit_scene(params: Dictionary) -> Dictionary:
	var base = params.get("base_path", "")
	var destination = params.get("path", "")
	if not base is String or not destination is String:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "base_path and path must be strings")
	var path_err = McpPathValidator.path_error(base, "base_path")
	if path_err != null:
		return path_err
	path_err = McpPathValidator.path_error(destination, "path", true)
	if path_err != null:
		return path_err
	var base_path: String = base.replace("\\", "/").simplify_path()
	var path: String = destination.replace("\\", "/").simplify_path()
	if not base_path.ends_with(".tscn") or not path.ends_with(".tscn"):
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "base_path and path must end in .tscn")
	var preflight := _inherit_preflight(base_path, path, _scene_tabs)
	if not preflight.is_empty():
		return preflight
	base_path = _base_file_spelling(base_path)

	var request_id: String = params.get("_request_id", "")
	if request_id.is_empty() or not is_instance_valid(_connection) or not _connection.is_inside_tree() or _connection.dispatcher == null or _undo_redo == null:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Inherited scene creation requires an active editor request")
	if ScriptWork.active_count(_INHERIT_WORK) > 0:
		var busy := ErrorCodes.make(ErrorCodes.EDITOR_NOT_READY, "Another inherited scene operation is running. Retry shortly.")
		busy.error["data"] = {"retryable": true}
		return busy

	_finish_inherit(_connection, _undo_redo, request_id, base_path, path, _edited_root_id(), _scene_tabs.current_path())
	return {"_deferred": true, "_deferred_timeout_ms": _INHERIT_TIMEOUT_MSEC + 1000}


## Godot keys its cache by path spelling. Match the saved file on
## case-insensitive volumes so both the guard and the new link use that key.
static func _base_file_spelling(path: String) -> String:
	var current := "res://"
	for part in path.trim_prefix("res://").split("/"):
		var dir := DirAccess.open(current)
		if dir != null and not dir.is_case_sensitive(current):
			dir.include_hidden = true
			var entries := dir.get_files() if dir.file_exists(part) else dir.get_directories()
			for entry in entries:
				if entry.nocasecmp_to(part) == 0 and dir.is_equivalent(current.path_join(part), current.path_join(entry)):
					part = entry
					break
		current = current.path_join(part)
	return current


static func _inherit_preflight(base_path: String, path: String, tabs: SceneTabs, allow_owned_untitled: bool = false) -> Dictionary:
	if not FileAccess.file_exists(base_path):
		return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "Saved base scene not found: %s" % base_path)
	if not DirAccess.dir_exists_absolute(path.get_base_dir()):
		return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "Destination directory does not exist: %s" % path.get_base_dir())
	var path_err = McpPathValidator.path_error(path, "path", true)
	if path_err != null:
		return path_err
	if tabs.open_scenes().has(path) or FileAccess.file_exists(path) or DirAccess.dir_exists_absolute(path):
		return _inherit_destination_exists(path)
	match McpConnection.get_readiness():
		"playing":
			return ErrorCodes.make_not_ready(ErrorCodes.SUB_EDITOR_PLAYING, "Stop the game before creating an inherited scene", false)
		"importing":
			return ErrorCodes.make_not_ready(ErrorCodes.SUB_EDITOR_IMPORTING, "Wait for the editor import before creating an inherited scene", true)
	# Native inherited-open replaces cached embedded resources in place, even
	# when the base is closed and the edit lives in another tab or global history.
	var unsaved := tabs.unsaved_scenes()
	if allow_owned_untitled and unsaved.has(""):
		# The native API identifies unsaved untitled tabs by empty paths. Only
		# exclude an entry when the verified operation tab is the sole candidate.
		var untitled_roots := 0
		for root in EditorInterface.get_open_scene_roots():
			if root.scene_file_path.is_empty():
				untitled_roots += 1
		if untitled_roots == 1:
			unsaved.remove_at(unsaved.find(""))
	if not unsaved.is_empty():
		var tab := unsaved[0] if not unsaved[0].is_empty() else "untitled scene"
		return _inherit_unsaved_error("The editor has unsaved scene changes (%s). Use Save All first." % tab)
	if tabs.global_history_may_be_unsaved():
		return _inherit_unsaved_error("Any edit in global undo history this session, including Inspector edits to external resources, blocks inherit until the editor restarts. Save embedded edits to their owning scene or a separate copy and verify them on disk. Save All, then restart the editor.")
	return {}


static func _inherit_unsaved_error(message: String) -> Dictionary:
	var dirty := ErrorCodes.make(ErrorCodes.INVALID_PARAMS, message)
	dirty.error["data"] = {"reason": "editor_unsaved"}
	return dirty


static func _inherit_destination_exists(path: String, details: Dictionary = {}) -> Dictionary:
	var exists := ErrorCodes.make(ErrorCodes.INVALID_PARAMS, "Destination already exists: %s. Choose a new path that no other process is writing. A file created between the final check and rename can be replaced." % path)
	exists.error["data"] = details.merged({"reason": "destination_exists"}, true)
	return exists


static func _edited_root_id() -> int:
	var root := EditorInterface.get_edited_scene_root()
	return root.get_instance_id() if is_instance_valid(root) else 0


static func _inherit_pending(connection: McpConnection, request_id: String) -> bool:
	return (is_instance_valid(connection) and connection.is_inside_tree() and connection.dispatcher != null
		and connection.dispatcher.has_pending_deferred_response(request_id))


static func _immediate_base(packed: PackedScene) -> String:
	var state := packed.get_state().get_base_scene_state() if packed != null else null
	return state.get_path() if state != null else ""


static func _stored_properties(resource: Resource) -> Dictionary:
	var values := {}
	for prop in resource.get_property_list():
		if prop.usage & PROPERTY_USAGE_STORAGE:
			values[prop.name] = resource.get(prop.name)
	return values


## Walk saved values even when their parent is uncached. A closed scene can
## still have a live embedded resource in a different scene's undo history.
static func _changed_embedded(disk: Variant, live: Variant, owner: String, seen: Dictionary) -> String:
	if typeof(disk) != typeof(live):
		return owner
	if disk is Resource:
		if not live is Resource or disk.resource_path != live.resource_path:
			return owner
		if not disk.is_built_in() or seen.has(disk):
			return ""
		seen[disk] = true
		var path: String = disk.resource_path
		if not path.is_empty():
			var cached := ResourceLoader.get_cached_ref(path)
			if cached != null:
				live = cached
				owner = path
		if disk.get_class() != live.get_class():
			return owner
		var saved := _stored_properties(disk)
		var current := saved if disk == live else _stored_properties(live)
		return _changed_embedded(saved, current, owner, seen)
	if disk is Dictionary or disk is Array:
		if disk.size() != live.size():
			return owner
		for key in (disk.keys() if disk is Dictionary else range(disk.size())):
			var live_key: Variant = key
			if disk is Dictionary:
				# The disk copy and cache use distinct Resource objects for the same key.
				if key is Resource and not live.has(key) and not key.resource_path.is_empty():
					live_key = ResourceLoader.get_cached_ref(key.resource_path)
				if not live.has(live_key):
					return owner
				var key_change := _changed_embedded(key, live_key, owner, seen)
				if not key_change.is_empty():
					return key_change
			var changed := _changed_embedded(disk[key], live[live_key], owner, seen)
			if not changed.is_empty():
				return changed
		return ""
	if disk is float and is_nan(disk) and is_nan(live):
		return ""
	return "" if disk == live else owner


static func _inherit_base_error(base_path: String) -> Dictionary:
	# The editor tolerates missing dependencies on load, then shows a modal
	# dialog on native open. Check the dependency graph and read fresh scenes.
	var loaded := ScenePlacement.load_checked(base_path, "", ResourceLoader.CACHE_MODE_IGNORE)
	if loaded.has("error") or not loaded.scene.can_instantiate():
		var detail: String = loaded.error.message if loaded.has("error") else "No scene root"
		var failed := ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "Failed to load base scene %s. %s" % [base_path, detail])
		failed.error["data"] = {"reason": "base_load_failed", "base_path": base_path}
		return failed

	var seen := {}
	var path := base_path
	while loaded.scenes.has(path):
		var packed: PackedScene = loaded.scenes[path]
		loaded.scenes.erase(path)
		var state := packed.get_state()
		for node in state.get_node_count():
			for index in state.get_node_property_count(node):
				var value: Variant = state.get_node_property_value(node, index)
				var changed := _changed_embedded(value, value, path, seen)
				if not changed.is_empty():
					return _inherit_unsaved_error("Embedded resource %s differs from disk. Preserve its changes before retrying. Save All may only save the scene that uses it." % changed)
		path = _immediate_base(packed)
	return {}


static func _finish_inherit(
	connection: McpConnection, undo_redo: EditorUndoRedoManager, request_id: String,
	base_path: String, path: String, previous_id: int, previous_path: String,
) -> void:
	var work := ScriptWork.begin(_INHERIT_WORK)
	var deadline := Time.get_ticks_msec() + _INHERIT_TIMEOUT_MSEC
	# Defer the editor mutation and let the dispatcher register the request.
	var frame := connection.get_tree().process_frame
	await frame
	if _inherit_pending(connection, request_id):
		var result := await _inherit_in_editor(connection, undo_redo, request_id, base_path, path, previous_id, previous_path, deadline, frame)
		if _inherit_pending(connection, request_id):
			connection.send_deferred_response(request_id, result)
	ScriptWork.finish(work)


static func _inherit_in_editor(
	connection: McpConnection, undo_redo: EditorUndoRedoManager, request_id: String,
	base_path: String, path: String, previous_id: int, previous_path: String,
	deadline: int, frame: Signal,
) -> Dictionary:
	# Loading a scene and reading stored properties can run tool scripts.
	# Recheck the request and editor state afterwards, just before opening.
	var base_error := _inherit_base_error(base_path)
	if not base_error.is_empty():
		return base_error
	if not _inherit_pending(connection, request_id):
		return {}
	if Time.get_ticks_msec() >= deadline:
		return ErrorCodes.make(ErrorCodes.DEFERRED_TIMEOUT, "Expired before opening the base of %s" % path)
	var tabs := SceneTabs.new()
	if _edited_root_id() != previous_id or tabs.current_path() != previous_path:
		return ErrorCodes.make(ErrorCodes.EDITED_SCENE_MISMATCH, "The edited scene changed before opening the base of %s" % path)
	var preflight := _inherit_preflight(base_path, path, tabs)
	if not preflight.is_empty():
		return preflight

	var previous_roots: Array[int] = []
	for open_root in EditorInterface.get_open_scene_roots():
		previous_roots.append(open_root.get_instance_id())
	connection.pause()
	EditorInterface.open_scene_from_path(base_path, true)
	var opened_root_id := _edited_root_id()
	if is_instance_valid(connection):
		connection.resume()
	# The native call normally selects its new root immediately. Give the
	# editor bounded time to settle, accepting only a new untitled root.
	var settle_until := mini(deadline, Time.get_ticks_msec() + _INHERIT_SETTLE_MSEC)
	while _edited_root_id() == previous_id and Time.get_ticks_msec() < settle_until:
		if not _inherit_pending(connection, request_id):
			return {}
		await frame
	var pending := _inherit_pending(connection, request_id)
	var expired := Time.get_ticks_msec() >= settle_until
	var root := EditorInterface.get_edited_scene_root()
	if root == null or not root.scene_file_path.is_empty() or previous_roots.has(root.get_instance_id()):
		if not pending:
			return {}
		return ErrorCodes.make(ErrorCodes.EDITED_SCENE_MISMATCH, "The editor did not open a new inherited tab for %s" % base_path)
	var root_id := root.get_instance_id()
	# Native open selects its tab before returning. A root first seen after
	# yielding could be the user's, even if it inherits the same base.
	var owned := opened_root_id == root_id
	if not owned:
		if not pending:
			return {}
		return ErrorCodes.make(ErrorCodes.EDITED_SCENE_MISMATCH, "Could not identify the editor tab created for %s" % base_path)
	var same_root := func() -> bool:
		return (_edited_root_id() == root_id and is_instance_valid(root)
			and root.scene_file_path.is_empty() and not root.is_queued_for_deletion())
	var history_id := undo_redo.get_object_history_id(root)
	var history := undo_redo.get_history_undo_redo(history_id) if history_id > 0 else null
	if history == null:
		# Native open just selected this tab without yielding. There is no
		# scene history to preserve when direct ownership still holds.
		_close_inherit_tab(connection, same_root)
		if not pending:
			return {}
		return ErrorCodes.make(ErrorCodes.EDITED_SCENE_MISMATCH, "Could not identify the inherited tab's undo history for %s" % base_path)
	var version := history.get_version()
	var same_tab := func() -> bool:
		return (same_root.call() and is_instance_valid(history)
			and history.get_version() == version and history.get_history_count() == 0)
	if not pending or expired:
		_close_inherit_tab(connection, same_tab)
		if not pending:
			return {}
		return ErrorCodes.make(ErrorCodes.DEFERRED_TIMEOUT, "Expired before validating the inherited tab for %s" % path)
	if not same_tab.call():
		return ErrorCodes.make(ErrorCodes.EDITED_SCENE_MISMATCH, "The inherited tab was edited before creating %s" % path)
	var packed := PackedScene.new()
	if packed.pack(root) != OK or _immediate_base(packed) != base_path:
		_close_inherit_tab(connection, same_tab)
		return ErrorCodes.make(ErrorCodes.EDITED_SCENE_MISMATCH, "The new tab does not inherit directly from %s" % base_path)

	var authorize_commit := func() -> Dictionary:
		if not _inherit_pending(connection, request_id) or Time.get_ticks_msec() >= deadline:
			return ErrorCodes.make(ErrorCodes.DEFERRED_TIMEOUT, "Expired before saving inherited scene %s" % path)
		if not same_tab.call():
			return ErrorCodes.make(ErrorCodes.EDITED_SCENE_MISMATCH, "The inherited tab changed while creating %s" % path)
		return _inherit_preflight(base_path, path, tabs, true)
	var approved: Dictionary = authorize_commit.call()
	if not approved.is_empty():
		_close_inherit_tab(connection, same_tab)
		return approved
	var saved := McpResourceIO.save_to_disk(packed, path, false, "Inherited scene", {},
		connection, false, true, authorize_commit)
	if saved.has("error"):
		_close_inherit_tab(connection, same_tab)
		var details: Dictionary = saved.error.get("data", {})
		if details.get("reason") == "destination_exists":
			return _inherit_destination_exists(path, details)
		return saved

	# Bypass the destination cache so this verifies what the saver committed.
	var persisted := ResourceLoader.load(path, "PackedScene", ResourceLoader.CACHE_MODE_IGNORE) as PackedScene
	if _immediate_base(persisted) != base_path:
		_close_inherit_tab(connection, same_tab)
		return _inherit_committed_error(ErrorCodes.INTERNAL_ERROR, "Could not verify the immediate base of %s on disk" % path, path)
	if not _inherit_pending(connection, request_id) or not same_tab.call():
		return _inherit_committed_error(ErrorCodes.EDITED_SCENE_MISMATCH, "The inherited tab changed before the editor could open %s" % path, path)
	connection.pause()
	var closed := EditorInterface.close_scene()
	if closed == OK and _inherit_pending(connection, request_id):
		EditorInterface.open_scene_from_path(path)
	if is_instance_valid(connection):
		connection.resume()
	if closed != OK or EditorInterface.get_edited_scene_root() == null or tabs.current_path() != path:
		return _inherit_committed_error(ErrorCodes.EDITED_SCENE_MISMATCH, "The editor could not open %s" % path, path)
	return {"data": {
		"path": path,
		"base_path": base_path,
		"undoable": false,
		"reason": "Creating a scene file cannot be undone via editor undo",
	}}


static func _close_inherit_tab(connection: McpConnection, same_tab: Callable) -> void:
	if is_instance_valid(connection) and connection.is_inside_tree() and same_tab.call():
		connection.pause()
		EditorInterface.close_scene()
		if is_instance_valid(connection):
			connection.resume()


static func _inherit_committed_error(code: String, message: String, path: String) -> Dictionary:
	var result := ErrorCodes.make(code, message)
	result.error["data"] = {"disk_committed": true, "path": path}
	return result


## How long open_scene waits for the editor to actually switch to the
## requested scene before replying switched=false. Tab switches normally land
## within a few frames; keep this under the dispatcher's 4500 ms deferred
## default so the coroutine always answers before DEFERRED_TIMEOUT fires.
const _OPEN_SETTLE_MAX_MSEC := 3000


## Open an existing scene by file path.
func open_scene(params: Dictionary) -> Dictionary:
	var path: String = params.get("path", "")
	var force_reload: bool = params.get("force_reload", false)
	if path.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: path")

	var path_err = McpPathValidator.loadable_error(path, "path")
	if path_err != null:
		return path_err

	if not ResourceLoader.exists(path):
		return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "Scene not found: %s" % path)

	var scene_root := EditorInterface.get_edited_scene_root()
	var current_path := scene_root.scene_file_path if scene_root else ""
	## Instance id of the root at call time. A completed open OR reload always
	## replaces the edited-scene root with a NEW instance, so this is the
	## reliable completion signal — unlike scene_file_path, which is unchanged
	## across a force_reload of the already-open scene (#633 review).
	var prev_root_id := scene_root.get_instance_id() if scene_root else 0
	var payload := {
		"path": path,
		"force_reload": force_reload,
		"reloaded_from_disk": false,
		"previous_scene_path": current_path,
		"undoable": false,
		"reason": "Scene navigation cannot be undone via editor undo",
	}

	if current_path == path and not force_reload:
		## Already the edited scene — nothing switches, reply immediately.
		payload["switched"] = true
		payload["settle"] = "already_current"
		return {"data": payload}

	if force_reload and current_path == path:
		EditorInterface.reload_scene_from_path(path)
		payload["reloaded_from_disk"] = true
	else:
		EditorInterface.open_scene_from_path(path)

	## The tab switch completes asynchronously; replying now lets an immediate
	## follow-up write land on the PREVIOUS scene (#633 — a scene_save issued
	## right after open_scene saved the old scene). Defer the reply until the
	## edited scene actually is `path` AND its root is a fresh instance, so
	## success means "the editor is now editing the (re)loaded scene".
	var request_id: String = params.get("_request_id", "")
	if _connection != null and not request_id.is_empty():
		_finish_open_scene_deferred(_connection, request_id, path, prev_root_id, payload)
		return McpDispatcher.DEFERRED_RESPONSE

	## Synchronous fallback (batch_execute and unit-test contexts can't await):
	## preserve the old reply-immediately behavior, flagged as not waited on.
	payload["switched"] = false
	payload["settle"] = "not_waited"
	return {"data": payload}


## `static` is load-bearing (same reason as FilesystemHandler's deferred scan
## finish): the coroutine must outlive this RefCounted handler, which can be
## freed mid-await by an editor_reload_plugin. Parameterise everything;
## reference no instance state.
static func _finish_open_scene_deferred(
	connection: McpConnection,
	request_id: String,
	path: String,
	prev_root_id: int,
	payload: Dictionary,
) -> void:
	var work := ScriptWork.begin("open_scene")
	await _settle_open_scene(connection, request_id, path, prev_root_id, payload)
	ScriptWork.finish(work)


static func _settle_open_scene(
	connection: McpConnection, request_id: String, path: String,
	prev_root_id: int, payload: Dictionary,
) -> void:
	if not is_instance_valid(connection):
		return
	var tree := connection.get_tree()
	if tree == null:
		return
	# Hand back a frame so _dispatch() registers this request as deferred
	# before the coroutine can push a reply.
	await tree.process_frame
	var deadline_ms := Time.get_ticks_msec() + _OPEN_SETTLE_MAX_MSEC
	while Time.get_ticks_msec() < deadline_ms:
		var root := EditorInterface.get_edited_scene_root()
		# Require BOTH the target path AND a fresh root instance: a
		# force_reload keeps scene_file_path == path across the reload, so the
		# instance swap is what proves the (re)load actually completed rather
		# than the coroutine settling on the stale pre-reload root.
		if root != null and root.scene_file_path == path and root.get_instance_id() != prev_root_id:
			if not is_instance_valid(connection):
				return
			payload["switched"] = true
			payload["settle"] = "settled"
			connection.send_deferred_response(request_id, {"data": payload})
			return
		await tree.process_frame
	if not is_instance_valid(connection):
		return
	payload["switched"] = false
	payload["settle"] = "timeout"
	connection.send_deferred_response(request_id, {"data": payload})


## Save the currently edited scene.
## Pauses WebSocket processing during save to prevent re-entrant _process()
## calls during EditorNode::_save_scene_with_preview's thumbnail render.
func save_scene(_params: Dictionary) -> Dictionary:
	var _scene_check := McpNodeValidator.require_scene_or_error()
	if _scene_check.has("error"):
		return _scene_check
	var scene_root: Node = _scene_check.scene_root

	var path := scene_root.scene_file_path
	if path.is_empty():
		return ErrorCodes.make(
			ErrorCodes.INVALID_PARAMS,
			"Current scene has never been saved; call scene_manage(op='save_as') with a res://... path ending in .tscn or .scn."
		)
	## The open scene's own path was never validated as a write target, and a
	## scene opened through a link would save outside the project (#1305).
	var link_err = McpPathValidator.link_error(path)
	if link_err != null:
		return link_err
	var external_err: Variant = linked_external_resource_error(scene_root)
	if external_err != null:
		return external_err

	## Compare before the save: it rewrites the file and refreshes the record.
	var disk_changed := _disk_state != null and _disk_state.changed_on_disk(path)
	if _connection:
		_connection.pause_processing = true
	var err := _save_current_scene()
	if _connection:
		_connection.pause_processing = false

	if err != OK:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to save scene: %s" % error_string(err))

	var data := {
		"path": path,
		"undoable": false,
		"reason": "File save cannot be undone via editor undo",
	}
	if disk_changed:
		data["disk_changed_since_load"] = true
		data["message"] = (
			"%s was changed outside the editor since it was last loaded or saved here, and this save overwrote that version. Redo the outside edit if it is still needed. To pick up outside edits before changing a scene, make it the active scene, then call scene_open(path=\"%s\", force_reload=true); it discards unsaved editor changes. A scene in a background tab is only brought to the front, not re-read."
			% [path, path]
		)
	return {"data": data}


## Save the currently edited scene to a new file path.
func save_scene_as(params: Dictionary) -> Dictionary:
	var path: String = params.get("path", "")
	if path.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: path")

	var path_err = McpPathValidator.path_error(path, "path", true)
	if path_err != null:
		return path_err

	## Validate again after adding the extension, so the path that is written
	## is checked too (#1305: `res://x` passed while `res://x.tscn` was a link).
	## The first check still refuses names like `res://project.godot`.
	if not path.ends_with(".tscn") and not path.ends_with(".scn"):
		path += ".tscn"
		path_err = McpPathValidator.path_error(path, "path", true)
		if path_err != null:
			return path_err

	var _scene_check := McpNodeValidator.require_scene_or_error()
	if _scene_check.has("error"):
		return _scene_check
	var scene_root: Node = _scene_check.scene_root
	var external_err: Variant = linked_external_resource_error(scene_root)
	if external_err != null:
		return external_err

	# Ensure parent directory exists
	var dir_path := path.get_base_dir()
	if not DirAccess.dir_exists_absolute(dir_path):
		var err := DirAccess.make_dir_recursive_absolute(dir_path)
		if err != OK:
			return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to create directory: %s" % dir_path)

	if _connection:
		_connection.pause_processing = true
	_save_current_scene_as(path)
	if _connection:
		_connection.pause_processing = false

	return {
		"data": {
			"path": path,
			"undoable": false,
			"reason": "File save cannot be undone via editor undo",
		}
	}


## Close an open scene tab (#1171). Godot's close drops unsaved edits without
## asking, so a tab with unsaved changes is refused unless discard_changes is
## set. A tab that is not the edited one is switched to, closed, and the
## caller's previous tab is brought back to the front; that is refused when
## the edited tab is untitled, since it has no path to switch back to.
func close_scene(params: Dictionary) -> Dictionary:
	var path: String = params.get("path", "")
	var discard_changes: bool = params.get("discard_changes", false)
	if path.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: path")

	var open_scenes := _scene_tabs.open_scenes()
	## Open tabs are keyed by res:// path. Match a uid:// against each tab's file
	## header: a just-created scratch scene is not in the UID cache yet.
	if path.begins_with("uid://"):
		var uid := ResourceUID.text_to_id(path)
		for open_path in open_scenes:
			if uid != ResourceUID.INVALID_ID and ResourceLoader.get_resource_uid(open_path) == uid:
				path = open_path
				break
		if path.begins_with("uid://"):
			return ErrorCodes.make(
				ErrorCodes.RESOURCE_NOT_FOUND,
				"No open scene has uid %s (open: %s)" % [path, ", ".join(open_scenes)]
			)

	var path_err = McpPathValidator.path_error(path, "path")
	if path_err != null:
		return path_err
	## Tabs hold the canonical spelling; `res://./a.tscn` must still match.
	path = path.simplify_path()

	if not open_scenes.has(path):
		return ErrorCodes.make(
			ErrorCodes.RESOURCE_NOT_FOUND,
			"Scene is not open in the editor: %s (open: %s)" % [path, ", ".join(open_scenes)]
		)

	var had_unsaved_changes := _scene_tabs.unsaved_scenes().has(path)
	if had_unsaved_changes and not discard_changes:
		return ErrorCodes.make(
			ErrorCodes.INVALID_PARAMS,
			"Scene has unsaved changes: %s. Save them first (scene_open, then scene_save), or pass discard_changes=true to drop them." % path
		)

	var previous_path := _scene_tabs.current_path()
	## An untitled tab has no path to switch back to, so closing another tab
	## would leave the editor on whichever scene Godot selects next.
	if previous_path.is_empty():
		return ErrorCodes.make(
			ErrorCodes.EDITED_SCENE_MISMATCH,
			"The edited tab is an untitled scene, which cannot be brought back to the front after closing %s; nothing was closed. Save the untitled scene first, or switch to %s (scene_open) and close it from there." % [path, path]
		)
	if previous_path != path:
		_scene_tabs.switch_to(path)
		if _scene_tabs.current_path() != path:
			return ErrorCodes.make(
				ErrorCodes.EDITED_SCENE_MISMATCH,
				"Editor did not switch to %s before closing it (current: %s); nothing was closed. Retry once the editor has settled." % [path, _scene_tabs.current_path()]
			)

	var err := _scene_tabs.close_current()
	if err != OK:
		if previous_path != path and _scene_tabs.open_scenes().has(previous_path):
			_scene_tabs.switch_to(previous_path)
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to close scene %s: %s" % [path, error_string(err)])

	## The close already happened and cannot be undone, so a switch back that
	## the editor ignored is reported in the result rather than as an error.
	var previous_scene_restored := false
	if previous_path != path and _scene_tabs.open_scenes().has(previous_path):
		_scene_tabs.switch_to(previous_path)
		previous_scene_restored = _scene_tabs.current_path() == previous_path

	return {
		"data": {
			"path": path,
			"discarded_changes": had_unsaved_changes,
			"current_scene": _scene_tabs.current_path(),
			"previous_scene_restored": previous_scene_restored,
			"open_scenes": _scene_tabs.open_scenes(),
			"undoable": false,
			"reason": "Closing a scene tab cannot be undone via editor undo",
		}
	}


## Refuse a scene save that could write an external resource through a link
## (#1320), as a ready error dict or null. `EditorNode::_save_scene` ends with
## `_save_external_resources()`, which writes back every cached `res://`
## resource whose edited flag is set (UndoRedo sets it on each property or
## method change), PackedScenes excepted. That flag is not exposed to scripts,
## so every external resource the scene references that ResourceSaver could
## write back to its own path counts as possibly modified, and one behind a
## link refuses the save. Mirrors the engine's walk: Object properties, Array
## elements and Dictionary values, through nested resources.
static func linked_external_resource_error(scene_root: Node) -> Variant:
	var pending: Array[Object] = []
	var nodes: Array[Node] = [scene_root]
	while not nodes.is_empty():
		var node: Node = nodes.pop_back()
		pending.append(node)
		nodes.append_array(node.get_children())
	var visited := {}
	var checked := {}
	while not pending.is_empty():
		var holder: Object = pending.pop_back()
		for prop: Dictionary in holder.get_property_list():
			if not (int(prop.get("usage", 0)) & PROPERTY_USAGE_STORAGE):
				continue
			## Walk nested Arrays and Dictionary values too (metadata such as
			## {"items": [material]}), each container once by identity.
			var candidates: Array = []
			var containers: Array = [holder.get(prop.name)]
			var seen_containers: Array = []
			while not containers.is_empty():
				var value: Variant = containers.pop_back()
				match typeof(value):
					TYPE_OBJECT:
						candidates.append(value)
					TYPE_ARRAY, TYPE_DICTIONARY:
						if seen_containers.any(func(seen: Variant) -> bool: return is_same(seen, value)):
							continue
						seen_containers.append(value)
						containers.append_array(value if value is Array else (value as Dictionary).values())
			for candidate: Variant in candidates:
				if typeof(candidate) != TYPE_OBJECT or not is_instance_valid(candidate) or not (candidate is Resource):
					continue
				var resource: Resource = candidate
				if visited.has(resource.get_instance_id()):
					continue
				visited[resource.get_instance_id()] = true
				var err: Variant = _external_resource_link_error(resource, checked)
				if err != null:
					return err
				pending.append(resource)
	return null


## The link refusal for the file `resource` is saved in, or null. Built-in
## sub-resources belong to the file before `::`. Only files the editor would
## actually write are checked: cached, not a PackedScene, and of a type
## ResourceSaver can save under that extension (an imported `.png` cannot be).
static func _external_resource_link_error(resource: Resource, checked: Dictionary) -> Variant:
	var file := resource.resource_path.get_slice("::", 0)
	if not file.begins_with("res://") or checked.has(file):
		return null
	checked[file] = true
	var saved: Resource = ResourceLoader.get_cached_ref(file)
	## MCP never edits a Script in memory (script tools write files, which
	## carry their own link checks), so a script from a linked addon folder
	## cannot be the modified resource this guards against.
	if saved == null or saved is PackedScene or saved is Script:
		return null
	if not ResourceSaver.get_recognized_extensions(saved).has(file.get_extension().to_lower()):
		return null
	var err: Variant = McpPathValidator.link_error(file, "external resource %s" % file)
	if err == null:
		return null
	err.error.message += ". Saving the scene also saves its modified external resources, so this save could write through that link; save from the editor if that is intended"
	return err


func _save_current_scene() -> int:
	if _save_scene_callable.is_valid():
		return int(_save_scene_callable.call())
	return EditorInterface.save_scene()


func _save_current_scene_as(path: String) -> void:
	if _save_scene_as_callable.is_valid():
		_save_scene_as_callable.call(path)
		return
	EditorInterface.save_scene_as(path)


func _walk_tree(node: Node, out: Array[Dictionary], depth: int, max_depth: int, scene_root: Node, offset: int, limit: int, index_ref: Array[int], node_path: String) -> void:
	if depth > max_depth:
		return
	var idx: int = index_ref[0]
	index_ref[0] = idx + 1
	# Materialize only nodes inside the [offset, offset+limit) window. Outside
	# it we still recurse (to count total_count) but skip the per-node dict.
	#
	# Path build strategy depends on the read shape (identical output either way):
	#   * A whole-tree read (offset == 0 and limit <= 0 — the resource-style read
	#     backing godot://scene/hierarchy) threads the parent's clean path down the
	#     DFS: each node's path is one O(1) concat reusing the descent, instead of
	#     McpScenePath.from_node's two native walks back up (is_ancestor_of +
	#     get_path_to). Benchmarked ~1.8x faster on a ~1.5k-node tree, up to ~5x on
	#     deep chains.
	#   * Any windowed read (limit > 0, or an offset > 0 skip) keeps from_node for
	#     just the emitted nodes: threading would concatenate a path for every node
	#     visited for total_count, which benchmarks ~20% slower for a small window.
	#
	# `node_path` is self-seeded at the scene root below, so a caller cannot leave
	# a full read unseeded (it has no default — pass "" for windowed reads).
	var incremental := limit <= 0 and offset == 0
	if incremental and node == scene_root:
		node_path = "/" + String(scene_root.name)
	var in_window := idx >= offset and (limit <= 0 or idx < offset + limit)
	if in_window:
		out.append({
			"name": node.name,
			"type": node.get_class(),
			"path": node_path if incremental else McpScenePath.from_node(node, scene_root),
			"children_count": node.get_child_count(),
		})
	for child in node.get_children():
		var child_path := (node_path + "/" + String(child.name)) if incremental else ""
		_walk_tree(child, out, depth + 1, max_depth, scene_root, offset, limit, index_ref, child_path)
