@tool
extends EditorPlugin

## Points this editor at the ports its project names and turns automatic
## client repair on, then enables Godot AI. EditorSettings are shared by every
## editor of one user, so each editor sets its own pair as it starts.

func _enter_tree() -> void:
	var settings := EditorInterface.get_editor_settings()
	settings.set_setting("godot_ai/v4_endpoint_ports", {
		"http_port": ProjectSettings.get_setting("probe/http_port"),
		"ws_port": ProjectSettings.get_setting("probe/ws_port"),
	})
	settings.set_setting("godot_ai/auto_reconfigure_clients", true)
	_enable_mcp.call_deferred()

func _enable_mcp() -> void:
	if not EditorInterface.is_plugin_enabled("godot_ai"):
		EditorInterface.set_plugin_enabled("godot_ai", true)
