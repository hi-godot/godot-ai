@tool
extends EditorPlugin

## Probe for test_filesystem_scan_reload.py: points Godot AI at the test
## backend, then reports what only the editor can see.
const HANDLER := "res://addons/godot_ai/handlers/filesystem_handler.gd"
const ScriptWork := preload("res://addons/godot_ai/utils/script_work.gd")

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
			if dispatcher != null:
				dispatcher.register("fixture_scan_reload_probe", probe)
				set_process(false)
				return
		pending.append_array(node.get_children())

## `marker` names a constant appended to the handler on disk; seeing it on
## the loaded script proves the scan reloaded the handler in place.
func probe(params: Dictionary) -> Dictionary:
	var constants: Dictionary = load(HANDLER).get_script_constant_map()
	return {"data": {
		"reloaded": constants.has(str(params.get("marker", ""))),
		"scan_work": ScriptWork.active_count("scan_filesystem"),
	}}
