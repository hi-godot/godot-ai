@tool
extends Node

## A first run without uv: reports that the start is blocked, waits until the
## test has installed uv, returns focus to the editor as a user would, and
## reports how the plugin comes up. Nothing here reloads the plugin.

const Support := preload("res://_test_self_update_driver_support.gd")
const ServerState := preload("res://addons/godot_ai/utils/mcp_server_state.gd")

var focused := false
var started := Time.get_ticks_msec()


func _process(_delta: float) -> void:
	if Time.get_ticks_msec() - started > 95000:
		_finish(12, "timeout")
		return
	var plugin := Support.find_godot_ai_plugin()
	if plugin == null or FileAccess.file_exists("res://started.json"):
		if FileAccess.file_exists("res://stop"):
			_finish(0, "done")
		return
	var dock: Variant = plugin.get("_dock")
	var connection: Variant = plugin.get("_connection")
	if dock == null or connection == null:
		return
	if not FileAccess.file_exists("res://blocked.json"):
		if connection.is_connected:
			_finish(15, "the server started without uv")
		elif int(dock._lifecycle_snapshot.get("state", 0)) == ServerState.NO_COMMAND:
			## Returning focus while uv is still missing must change nothing.
			dock.notification(NOTIFICATION_APPLICATION_FOCUS_IN)
			var commands: Array = dock._setup_container.find_children("*", "LineEdit", true, false)
			_write("blocked.json", {
				"plugin": plugin.get_instance_id(),
				"setup_visible": dock._setup_section.visible,
				"command": commands[0].text if not commands.is_empty() else "",
			})
		return
	if not FileAccess.file_exists("res://installed"):
		return
	if not focused:
		focused = true
		dock.notification(NOTIFICATION_APPLICATION_FOCUS_IN)
	if connection.is_connected:
		_write("started.json", {
			"plugin": plugin.get_instance_id(),
			"managed": plugin.call("has_managed_server"),
			"setup_visible": dock._setup_section.visible,
		})


func _write(path: String, value: Dictionary) -> void:
	var temp := "res://" + path + ".tmp"
	var file := FileAccess.open(temp, FileAccess.WRITE)
	file.store_string(JSON.stringify(value))
	file.close()
	if DirAccess.rename_absolute(temp, "res://" + path) != OK:
		_finish(23, "could not publish " + path)


func _finish(code: int, message: String) -> void:
	print("UV_SETUP_TEST | ", message)
	set_process(false)
	get_tree().quit(code)
