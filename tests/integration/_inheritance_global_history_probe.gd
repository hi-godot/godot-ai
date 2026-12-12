@tool
extends "res://addons/test_ports/ports.gd"


func _process(_delta: float) -> void:
	const REQUEST := "res://.scene-edit-request"
	if not FileAccess.file_exists(REQUEST):
		return
	var action := FileAccess.get_file_as_string(REQUEST)
	DirAccess.remove_absolute(REQUEST)
	var root := EditorInterface.get_edited_scene_root()
	var collider := root.get_node("DoorBase/Body/Shape") as CollisionShape2D
	var shape := collider.shape as RectangleShape2D
	var undo := get_undo_redo()
	if action == "edit_shape":
		# Like the Inspector, let Godot choose the history from the edited resource.
		undo.create_action("Edit shared embedded shape", UndoRedo.MERGE_DISABLE, shape)
		undo.add_do_property(shape, "size", Vector2(90, 100))
		undo.add_undo_property(shape, "size", shape.size)
		undo.commit_action()
	elif action == "save_all":
		EditorInterface.save_all_scenes()
	var history := undo.get_history_undo_redo(EditorUndoRedoManager.GLOBAL_HISTORY)
	var result := {
		"pid": OS.get_process_id(),
		"dirty": EditorInterface.get_unsaved_scenes(),
		"shape_id": str(shape.get_instance_id()),
		"shape_path": shape.resource_path,
		"shape_size": [shape.size.x, shape.size.y],
		"cached_shape": ResourceLoader.get_cached_ref(shape.resource_path) == shape,
		"cached_base": ResourceLoader.has_cached("res://Base.tscn"),
		"uses_global_history": undo.get_object_history_id(shape) == EditorUndoRedoManager.GLOBAL_HISTORY,
		"global_has_undo": history != null and history.has_undo(),
	}
	var receipt := FileAccess.open("res://.scene-edit-receipt", FileAccess.WRITE)
	receipt.store_string(JSON.stringify(result))
	receipt.close()
