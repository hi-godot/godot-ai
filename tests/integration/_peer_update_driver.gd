@tool
extends Node

const Support := preload("res://_test_self_update_driver_support.gd")

var updating := false
var old_instance := ""
var started := Time.get_ticks_msec()


func _process(_delta: float) -> void:
	if Time.get_ticks_msec() - started > 95000:
		_finish(12, "timeout")
		return
	var plugin := Support.find_godot_ai_plugin()
	if plugin == null:
		return
	var dock: Variant = plugin.get("_dock")
	var connection: Variant = plugin.get("_connection")
	if dock == null or connection == null:
		return
	if not connection.is_connected:
		if updating and dock._crash_restart_btn.visible:
			_finish(13, "blocked on " + dock._crash_output.get_parsed_text())
		return

	if OS.get_environment("PEER_EDITOR") == "logo":
		if old_instance.is_empty():
			old_instance = str(Support.fetch_selected_status(plugin).get("instance_id", ""))
			if not old_instance.is_empty():
				_write("logo.ready", old_instance)
		if FileAccess.file_exists("res://check"):
			var status := Support.fetch_selected_status(plugin)
			if str(status.get("instance_id", "")) != old_instance:
				_finish(14, "logo backend changed")
				return
			_write("logo.checked", old_instance)
		if FileAccess.file_exists("res://stop"):
			_finish(0, "logo done")
		return

	if not updating:
		if not plugin.get("_update_manager").has_install_candidate() or dock._update_btn.disabled:
			return
		var before := Support.fetch_selected_status(plugin)
		old_instance = str(before.get("instance_id", ""))
		if old_instance.is_empty() or plugin.call("has_managed_server"):
			_finish(15, "HUD did not adopt logo server")
			return
		_write("hud.before", old_instance)
		updating = true
		dock._update_btn.pressed.emit()
		var dialog: ConfirmationDialog = dock._update_confirm
		if not dialog.visible or dialog.get_ok_button().disabled or dialog.get_ok_button().text != "Update plugin":
			_finish(16, "missing update confirmation")
			return
		print("PEER_TEST | Update -> Update plugin")
		dialog.get_ok_button().pressed.emit()
		return
	if plugin.get("_loaded_plugin_version") != OS.get_environment("TARGET_VERSION"):
		return
	if not plugin.get("_normal_start_released"):
		return
	var after := Support.fetch_selected_status(plugin)
	if after.get("server_version") != OS.get_environment("TARGET_VERSION") or after.get("instance_id") == old_instance:
		_finish(17, "new server identity missing")
		return
	if not FileAccess.file_exists("res://hud.ready"):
		var details: Button = dock.get("_update_details_btn")
		if details == null or not details.visible or dock._update_label.visible:
			_finish(18, "client details not collapsed")
			return
		if dock._update_status_label.text.contains("port") or details.text != "Update Details":
			_finish(21, "technical details leaked into the main dock")
			return
		details.button_pressed = true
		if not dock._update_label.visible or not dock._update_label.text.contains("Codex"):
			_finish(19, "missing client details")
			return
		details.button_pressed = false
		if after.get("editor_project") != "hud-studio":
			_finish(22, "authenticated status missing single project name")
			return
		if not dock._update_label.text.contains("temporary ports") or dock._update_label.visible:
			_finish(20, "wrong client guidance")
			return
		_write("hud.ready", JSON.stringify(after["_test_endpoint"]))
		print("PEER_TEST | ", dock._update_status_label.text)
	if FileAccess.file_exists("res://stop"):
		_finish(0, "HUD done")


func _write(path: String, value: String) -> void:
	var file := FileAccess.open("res://" + path, FileAccess.WRITE)
	file.store_string(value)
	file.close()


func _finish(code: int, message: String) -> void:
	print("PEER_TEST | ", message)
	set_process(false)
	get_tree().quit(code)
