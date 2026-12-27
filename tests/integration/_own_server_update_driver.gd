@tool
extends Node

## Starts this editor's own server, waits until an AI client's bridge uses it,
## then gives up ownership (a plugin reload, or closing and reopening the
## editor) and clicks Update. Reports which server the updated plugin uses.
## "interrupted" closes the editor as soon as the update is installed, before
## the updated plugin connects, and reports what the next start does.

const Support := preload("res://_test_self_update_driver_support.gd")

var updating := false
var reloading_id := 0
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
	if FileAccess.file_exists("res://updated.json"):
		if FileAccess.file_exists("res://stop"):
			_finish(0, "done")
		return
	var reopened := OS.get_environment("PEER_EDITOR") == "reopened"
	if reopened and OS.get_environment("LEAVE_BY") == "interrupted":
		updating = true
	if not updating:
		if not connection.is_connected:
			return
		if not reopened and reloading_id == 0:
			if not FileAccess.file_exists("res://owned.json"):
				if not plugin.call("has_managed_server"):
					_finish(15, "the editor did not start its own server")
					return
				var own := Support.fetch_selected_status(plugin)
				if not own.is_empty():
					_write("owned.json", {"instance": own.get("instance_id")})
				return
			if not FileAccess.file_exists("res://bridge.ready"):
				return
			if OS.get_environment("LEAVE_BY") == "reopen":
				_finish(0, "closing")
				return
			reloading_id = plugin.get_instance_id()
			plugin.call("_on_dock_plugin_reload_requested", "test")
			return
		if plugin.get_instance_id() == reloading_id:
			return
		if not plugin.get("_update_manager").has_install_candidate() or dock._update_btn.disabled:
			return
		## The server must be the one this editor started and no longer owns. A
		## backend the bridge started instead would take another path.
		var left := Support.fetch_selected_status(plugin)
		if left.is_empty():
			return
		var owned: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://owned.json"))
		if (
			plugin.call("has_managed_server") or left.get("owner_type") != "plugin"
			or left.get("instance_id") != owned.instance
		):
			_finish(16, "the editor did not adopt the server it left running")
			return
		updating = true
		dock._update_btn.pressed.emit()
		dock._update_confirm.get_ok_button().pressed.emit()
		return
	if plugin.get("_loaded_plugin_version") != OS.get_environment("TARGET_VERSION"):
		return
	var interrupted := OS.get_environment("LEAVE_BY") == "interrupted" and not reopened
	if interrupted:
		## Closing waits for a replacement already running, which would leave
		## the next start nothing to do.
		plugin.set("_post_update_replacements_left", 0)
	if not plugin.get("_normal_start_released"):
		return
	if interrupted:
		_finish(0, "closing before the updated plugin connects")
		return
	if connection.is_connected:
		var after := Support.fetch_selected_status(plugin)
		if after.is_empty():
			return
		_write("updated.json", {
			"outcome": "connected", "instance": after.get("instance_id"),
			"version": after.get("server_version"), "endpoint": after.get("_test_endpoint"),
			"dock": dock._update_status_label.text,
		})
	elif dock._crash_restart_btn.visible:
		_write("updated.json", {"outcome": "blocked", "dock": dock._crash_output.get_parsed_text()})


func _write(path: String, value: Dictionary) -> void:
	var temp := "res://" + path + ".tmp"
	var file := FileAccess.open(temp, FileAccess.WRITE)
	file.store_string(JSON.stringify(value))
	file.close()
	if DirAccess.rename_absolute(temp, "res://" + path) != OK:
		_finish(23, "could not publish " + path)


func _finish(code: int, message: String) -> void:
	print("OWN_SERVER_TEST | ", message)
	set_process(false)
	get_tree().quit(code)
