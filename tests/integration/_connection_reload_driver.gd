@tool
extends EditorPlugin

var connection

func _enter_tree() -> void:
	EditorInterface.get_editor_settings().set_setting("godot_ai/v4_endpoint_ports", {
		"http_port": ProjectSettings.get_setting("probe/http_port"),
		"ws_port": ProjectSettings.get_setting("probe/ws_port"),
	})
	_enable_mcp.call_deferred()

func _enable_mcp() -> void:
	EditorInterface.set_plugin_enabled("godot_ai", true)

func _process(_delta: float) -> void:
	var pending: Array[Node] = [get_tree().root]
	while not pending.is_empty():
		var node := pending.pop_back() as Node
		var script: Script = node.get_script()
		if script != null and script.resource_path == "res://addons/godot_ai/plugin.gd":
			var dispatcher = node.get("_dispatcher")
			connection = node.get("_connection")
			if dispatcher != null and connection != null:
				dispatcher.register("fixture_reload_connection", reload_connection)
				set_process(false)
				return
		pending.append_array(node.get_children())

func reload_connection(params: Dictionary) -> Dictionary:
	var old_id: int = connection.get_instance_id()
	var error: int = connection.get_script().reload(true)
	return {"data": {
		"reload_error": error,
		"same_instance": connection.get_instance_id() == old_id,
		"nonce": params.get("nonce"),
	}}
