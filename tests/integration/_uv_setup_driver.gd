@tool
extends Node

## A first run without a usable uv: reports that the start is blocked, then either waits
## until the test has installed uv and returns focus to the editor as a user
## would, or clicks Set Up for Me. Reports how the plugin comes up. Nothing
## here reloads the plugin.

const Support := preload("res://_test_self_update_driver_support.gd")
const ServerState := preload("res://addons/godot_ai/utils/mcp_server_state.gd")
const Configurator := preload("res://addons/godot_ai/client_configurator.gd")

var acted := false
var texts: Array[String] = []
var started := Time.get_ticks_msec()


func _process(_delta: float) -> void:
	if Time.get_ticks_msec() - started > int(OS.get_environment("UV_SETUP_SECONDS")) * 1000:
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
				"reason": str(dock._lifecycle_snapshot.get("episode_reason", "")),
				"setup_visible": dock._setup_section.visible,
				"command": commands[0].text if not commands.is_empty() else "",
			})
		return
	if not FileAccess.file_exists("res://installed"):
		return
	var click := OS.get_environment("UV_SETUP_BY") == "click"
	if not acted:
		acted = true
		if click:
			_button(dock, "Set Up for Me").pressed.emit()
		else:
			dock.notification(NOTIFICATION_APPLICATION_FOCUS_IN)
	if dock._uv_progress_label != null and dock._uv_progress_label.text not in texts:
		texts.append(dock._uv_progress_label.text)
	var state := int(dock._lifecycle_snapshot.get("state", 0))
	var failed := str(dock._uv_install_state.get("message", ""))
	if not failed.is_empty() or (acted and connection.is_connected) or (
		click and state == ServerState.CRASHED
	):
		_write("started.json", {
			"connected": connection.is_connected,
			"failed": failed,
			"progress": texts,
			"uvx": Configurator.find_uvx(),
			"plugin": plugin.get_instance_id(),
			"managed": plugin.call("has_managed_server"),
			"setup_visible": dock._setup_section.visible,
		})


func _button(dock: Control, text: String) -> Button:
	for button: Button in dock._setup_container.find_children("*", "Button", true, false):
		if button.text == text:
			return button
	return null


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
