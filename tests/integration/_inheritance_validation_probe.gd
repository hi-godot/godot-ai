@tool
extends Node2D

var _redirected := false


@export_storage var pack_probe: int:
	get:
		_redirect_base_during_pack()
		return 0


func _redirect_base_during_pack() -> void:
	if _redirected or not is_inside_tree() or not scene_file_path.is_empty():
		return
	# Native inheritance shares the loaded base SceneState with the new root.
	# Move its cached PackedScene to make the packed link fail validation.
	var base := ResourceLoader.get_cached_ref("res://%s.tscn" % name) as PackedScene
	if base == null:
		return
	_redirected = true
	base.take_over_path("res://Redirected%s.tscn" % name)
	if name == &"EditedBase":
		var undo := EditorInterface.get_editor_undo_redo()
		undo.create_action("Edit inherited scene", UndoRedo.MERGE_DISABLE, self)
		undo.add_do_property(self, "rotation", 0.25)
		undo.add_undo_property(self, "rotation", rotation)
		undo.commit_action()
