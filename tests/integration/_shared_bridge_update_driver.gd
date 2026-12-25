@tool
extends Node

## Clicks Update in an editor that adopted a server an AI client's bridge
## started, then reports what the updated plugin did about that server.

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
	if FileAccess.file_exists("res://updated.json"):
		if FileAccess.file_exists("res://stop"):
			_finish(0, "done")
		return
	if not updating:
		if not connection.is_connected:
			return
		if not plugin.get("_update_manager").has_install_candidate() or dock._update_btn.disabled:
			return
		var before := Support.fetch_selected_status(plugin)
		old_instance = str(before.get("instance_id", ""))
		if old_instance.is_empty() or plugin.call("has_managed_server"):
			_finish(15, "the editor did not adopt the bridge's server")
			return
		updating = true
		dock._update_btn.pressed.emit()
		dock._update_confirm.get_ok_button().pressed.emit()
		return
	if plugin.get("_loaded_plugin_version") != OS.get_environment("TARGET_VERSION"):
		return
	if not plugin.get("_normal_start_released"):
		return
	var status: Dictionary = plugin.get("_lifecycle").get_status_dict()
	if connection.is_connected:
		var after := Support.fetch_selected_status(plugin)
		if after.is_empty():
			return
		_write({
			"outcome": "connected", "old": old_instance,
			"instance": after.get("instance_id"), "version": after.get("server_version"),
		})
	elif bool(status.get("conflict_shared", false)):
		_write({
			"outcome": "kept", "old": old_instance,
			"instance": status.get("conflict_instance_id"), "version": status.get("conflict_version"),
			"can_replace": status.get("can_recover_incompatible"),
			"button_visible": dock._crash_restart_btn.visible,
		})


func _write(result: Dictionary) -> void:
	var file := FileAccess.open("res://updated.json.tmp", FileAccess.WRITE)
	file.store_string(JSON.stringify(result))
	file.close()
	if DirAccess.rename_absolute("res://updated.json.tmp", "res://updated.json") != OK:
		_finish(23, "could not publish the result")


func _finish(code: int, message: String) -> void:
	print("BRIDGE_UPDATE_TEST | ", message)
	set_process(false)
	get_tree().quit(code)
