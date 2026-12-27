@tool
extends Node

const Support := preload("res://_test_self_update_driver_support.gd")

var updating := false
var old_instance := ""
var started := Time.get_ticks_msec()
var project_deadline := 0
var reloading_id := 0
var selected_endpoint := {}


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
	if OS.get_environment("PEER_EDITOR") == "reopened":
		## An ordinary start with a newer plugin, while logo uses the server.
		var status: Dictionary = plugin.get("_lifecycle").get_status_dict()
		if connection.is_connected:
			_finish(25, "the reopened editor connected instead of leaving logo's server")
		elif bool(status.get("conflict_shared", false)) and dock._crash_restart_btn.visible:
			if not FileAccess.file_exists("res://hud.reopened"):
				_write("hud.reopened", str(status.get("conflict_instance_id", "")))
			elif FileAccess.file_exists("res://stop"):
				_finish(0, "reopened done")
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
		if FileAccess.file_exists("res://check") and not FileAccess.file_exists("res://logo.checked"):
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
	if reloading_id != 0:
		if plugin.get_instance_id() == reloading_id:
			return
		if after["_test_endpoint"] != selected_endpoint:
			_finish(24, "reload lost temporary endpoints")
			return
		if not FileAccess.file_exists("res://hud.ready"):
			_write("hud.ready", JSON.stringify(selected_endpoint))
			print("PEER_TEST | reload preserved both ports")
		if FileAccess.file_exists("res://stop"):
			_finish(0, "HUD done")
		return
	# The server publishes the session just after sending the handshake ACK.
	if project_deadline == 0:
		project_deadline = Time.get_ticks_msec() + 5000
	if not after.has("editor_project") and Time.get_ticks_msec() < project_deadline:
		return
	if after.get("editor_project") != "hud-studio":
		_finish(22, "authenticated status missing single project name")
		return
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
	if not dock._update_label.text.contains("temporary ports") or dock._update_label.visible:
		_finish(20, "wrong client guidance")
		return
	print("PEER_TEST | reloading after ", dock._update_status_label.text)
	selected_endpoint = after["_test_endpoint"]
	reloading_id = plugin.get_instance_id()
	plugin.call("_on_dock_plugin_reload_requested", "endpoint_settings")


func _write(path: String, value: String) -> void:
	var temp := "res://" + path + ".tmp"
	var file := FileAccess.open(temp, FileAccess.WRITE)
	file.store_string(value)
	file.close()
	if DirAccess.rename_absolute(temp, "res://" + path) != OK:
		_finish(23, "could not publish " + path)


func _finish(code: int, message: String) -> void:
	print("PEER_TEST | ", message)
	set_process(false)
	get_tree().quit(code)
