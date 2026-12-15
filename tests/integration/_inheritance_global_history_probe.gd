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
	if collider.has_meta("shape_index"):
		shape = collider.get_meta("shape_index").keys()[0]
	var undo := get_undo_redo()
	var history := undo.get_history_undo_redo(EditorUndoRedoManager.GLOBAL_HISTORY)
	if action == "edit_shape" or action == "edit_shape_in_level":
		# The Inspector uses the resource's history. Some handlers pin edits to the scene.
		var context: Object = shape
		if action == "edit_shape_in_level":
			context = root
		undo.create_action("Edit shared embedded shape", UndoRedo.MERGE_DISABLE, context)
		undo.add_do_property(shape, "size", Vector2(90, 100))
		undo.add_undo_property(shape, "size", shape.size)
		undo.commit_action()
	elif action == "undo_global":
		var undone := history.undo()
		assert(undone)
	elif action == "save_all":
		EditorInterface.save_all_scenes()
	var dialogs: Array[String] = []
	for dialog in get_tree().root.find_children("*", "AcceptDialog", true, false):
		if dialog.visible:
			dialogs.append(dialog.title)
	var result := {
		"dialogs": dialogs,
		"pid": OS.get_process_id(),
		"dirty": EditorInterface.get_unsaved_scenes(),
		"shape_id": str(shape.get_instance_id()),
		"shape_path": shape.resource_path,
		"shape_size": [shape.size.x, shape.size.y],
		"cached_shape": ResourceLoader.get_cached_ref(shape.resource_path) == shape,
		"cached_base": ResourceLoader.has_cached("res://Base.tscn"),
		"uses_global_history": undo.get_object_history_id(shape) == EditorUndoRedoManager.GLOBAL_HISTORY,
		"global_has_undo": history != null and history.has_undo(),
		"global_has_redo": history != null and history.has_redo(),
	}
	# Windows can deny a concurrent read while the writer still holds the file.
	const PENDING := "res://.scene-edit-receipt.tmp"
	var receipt := FileAccess.open(PENDING, FileAccess.WRITE)
	if receipt == null:
		push_error("Could not create scene edit receipt: %s" % error_string(FileAccess.get_open_error()))
		return
	receipt.store_string(JSON.stringify(result))
	receipt.close()
	var err := DirAccess.rename_absolute(PENDING, "res://.scene-edit-receipt")
	if err != OK:
		push_error("Could not publish scene edit receipt: %s" % error_string(err))
