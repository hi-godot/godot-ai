@tool
extends RefCounted

## Remembers what each open scene's file held when the editor last read or
## wrote it, so scene_save can tell that something else changed it since
## (#1427). plugin.gd feeds it the EditorPlugin scene signals, which also cover
## scenes the user opens, reloads or saves without going through a tool.

## path -> {"hash": String, "root_id": int}
var _known: Dictionary = {}


## Scenes already open when the plugin is enabled never announced themselves.
func track_open_scenes() -> void:
	for root in EditorInterface.get_open_scene_roots():
		on_scene_changed(root)


## Fires after a load, but also when an open tab is only brought to the front.
## That does not re-read the file, and keeps the same root, so the record stays.
func on_scene_changed(root: Node) -> void:
	if root == null or root.scene_file_path.is_empty():
		return
	var path := root.scene_file_path
	var root_id := root.get_instance_id()
	if _known.has(path) and _known[path].root_id == root_id:
		return
	_known[path] = {"hash": FileAccess.get_sha256(path), "root_id": root_id}


func on_scene_saved(path: String) -> void:
	var root_id: int = _known[path].root_id if _known.has(path) else 0
	var root := EditorInterface.get_edited_scene_root()
	if root != null and root.scene_file_path == path:
		root_id = root.get_instance_id()
	_known[path] = {"hash": FileAccess.get_sha256(path), "root_id": root_id}


func on_scene_closed(path: String) -> void:
	_known.erase(path)


## False without a record, and for a missing file: a save overwrites nothing.
func changed_on_disk(path: String) -> bool:
	if not _known.has(path) or not FileAccess.file_exists(path):
		return false
	return FileAccess.get_sha256(path) != _known[path].hash
