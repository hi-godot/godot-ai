@tool
extends McpTestSuite

## Tests that the telemetry CheckButton in McpDock reflects env-var state.
## We instantiate McpDock directly (without adding it to the scene tree, so
## _ready() never fires) and inject a bare CheckButton into _telemetry_toggle
## before calling _load_telemetry_setting(), which is the method that drives
## the toggle's disabled state.

func suite_name() -> String:
	return "telemetry_toggle"


const GodotAiPlugin := preload("res://addons/godot_ai/plugin.gd")
const TelemetryScript := preload("res://addons/godot_ai/telemetry.gd")
const _ENV1 := "GODOT_AI_DISABLE_TELEMETRY"
const _ENV2 := "DISABLE_TELEMETRY"

var _saved_env1: Variant = null
var _saved_env2: Variant = null
var _saved_setting: Variant = null


func suite_setup(_ctx: Dictionary) -> void:
	_saved_env1 = OS.get_environment(_ENV1) if OS.has_environment(_ENV1) else null
	_saved_env2 = OS.get_environment(_ENV2) if OS.has_environment(_ENV2) else null
	var es := EditorInterface.get_editor_settings()
	if es.has_setting(McpSettings.SETTING_TELEMETRY_ENABLED):
		_saved_setting = es.get_setting(McpSettings.SETTING_TELEMETRY_ENABLED)


func suite_teardown() -> void:
	_restore_env(_ENV1, _saved_env1)
	_restore_env(_ENV2, _saved_env2)
	EditorInterface.get_editor_settings().set_setting(McpSettings.SETTING_TELEMETRY_ENABLED, _saved_setting)


func _restore_env(name: String, saved: Variant) -> void:
	if saved == null:
		OS.unset_environment(name)
	else:
		OS.set_environment(name, str(saved))


func _clear_env_vars() -> void:
	OS.unset_environment(_ENV1)
	OS.unset_environment(_ENV2)


## Returns [dock, toggle] with the toggle already wired in.
## Caller must free both after the test.
func _make_dock_with_toggle() -> Array:
	var dock := McpDock.new()
	var toggle := CheckButton.new()
	dock._telemetry_toggle = toggle
	return [dock, toggle]


func test_turning_telemetry_off_reaches_the_launch_policy_without_a_reload() -> void:
	## CodeRabbit #1373: the switch applies at once, so the next Configure
	## must write `--disable-telemetry`; the resolved endpoints are kept.
	var saved_policy: Dictionary = McpClientConfigurator._endpoint_policy_snapshot.duplicate(true)
	var saved_context: Dictionary = McpClientConfigurator._launch_context_snapshot.duplicate(true)
	var saved_ws_port: int = GodotAiPlugin._resolved_ws_port
	var plugin := GodotAiPlugin.new()
	plugin._endpoint_policy = {
		"http_port": 18642, "ws_port": 19542, "excluded_domains": "", "allow_hosts": "",
		"keep_alive": false, "telemetry_enabled": true,
	}
	plugin._on_dock_settings_apply_requested({"telemetry_enabled": false}, false)
	var policy: Dictionary = plugin._endpoint_policy.duplicate(true)
	var context: Dictionary = McpClientConfigurator._launch_context_snapshot.duplicate(true)
	plugin.free()
	McpClientConfigurator._endpoint_policy_snapshot = saved_policy
	McpClientConfigurator._launch_context_snapshot = saved_context
	GodotAiPlugin._resolved_ws_port = saved_ws_port
	assert_false(bool(policy.get("telemetry_enabled", true)))
	assert_eq(int(policy.get("http_port", 0)), 18642, "the resolved endpoint is kept")
	assert_eq(int(policy.get("ws_port", 0)), 19542)
	assert_false(bool(context.get("telemetry_enabled", true)), "Configure's launch context carries the opt-out")


func test_server_started_after_an_opt_out_gets_the_opt_out() -> void:
	## The lifecycle plan is captured once. A start that was waiting for uv, or
	## a Restart, must not bring back the telemetry value from before the switch.
	var saved_policy: Dictionary = McpClientConfigurator._endpoint_policy_snapshot.duplicate(true)
	var saved_context: Dictionary = McpClientConfigurator._launch_context_snapshot.duplicate(true)
	var saved_ws_port: int = GodotAiPlugin._resolved_ws_port
	var plugin := GodotAiPlugin.new()
	plugin._endpoint_policy = {
		"http_port": 18642, "ws_port": 19542, "excluded_domains": "", "allow_hosts": "",
		"keep_alive": false, "telemetry_enabled": true,
	}
	var lifecycle: McpServerLifecycleManager = plugin._lifecycle
	lifecycle.configure({
		"http_port": 18642, "ws_port": 19542, "expected_version": "4.0.0",
		"automatic_effects": false, "defer_effects": false,
		"server_command": [], "disable_telemetry": false,
	})
	lifecycle.start_server()
	lifecycle.complete_effect(lifecycle.episode_snapshot().id, McpServerLifecycleManager.PROBE, {
		"outcome": "blocked", "reason": "no_command", "message": "blocked by the test",
	})
	plugin._on_dock_settings_apply_requested({"telemetry_enabled": false}, false)
	var launches: Array[Dictionary] = []
	lifecycle.effect_requested.connect(func(_id: int, kind: String, payload: Dictionary) -> void:
		if kind == McpServerLifecycleManager.LAUNCH:
			launches.append(payload)
	)
	var resumed := lifecycle.start_with_found_command(["uvx"] as Array[String])
	lifecycle.complete_effect(
		lifecycle.episode_snapshot().id, McpServerLifecycleManager.PROBE, {"outcome": "free"}
	)
	plugin._lifecycle = null
	plugin.free()
	McpClientConfigurator._endpoint_policy_snapshot = saved_policy
	McpClientConfigurator._launch_context_snapshot = saved_context
	GodotAiPlugin._resolved_ws_port = saved_ws_port
	assert_true(resumed)
	assert_eq(launches.size(), 1)
	if launches.size() == 1:
		assert_eq(launches[0].server_command, ["uvx"])
		assert_true(bool(launches[0].disable_telemetry), "the opt-out reaches the server process")


func test_editor_events_follow_the_switch_without_a_reload() -> void:
	## CodeRabbit #1373: the helper read the setting once at startup, so an
	## opt-in in Settings left editor events suppressed until a reload.
	OS.unset_environment(_ENV1)
	OS.unset_environment(_ENV2)
	var es := EditorInterface.get_editor_settings()
	var helper = TelemetryScript.new(null)
	var plugin := GodotAiPlugin.new()
	plugin._telemetry = helper
	es.set_setting(McpSettings.SETTING_TELEMETRY_ENABLED, false)
	helper.refresh_enabled()
	var off_at_start: bool = helper.is_disabled()
	plugin._on_dock_settings_apply_requested({"telemetry_enabled": true}, false)
	var after_opt_in: bool = helper.is_disabled()
	plugin._on_dock_settings_apply_requested({"telemetry_enabled": false}, false)
	var after_opt_out: bool = helper.is_disabled()
	plugin._telemetry = null
	plugin.free()
	_restore_env(_ENV1, _saved_env1)
	_restore_env(_ENV2, _saved_env2)
	es.set_setting(McpSettings.SETTING_TELEMETRY_ENABLED, _saved_setting)
	assert_true(off_at_start)
	assert_false(after_opt_in, "an opt-in resumes editor events at once")
	assert_true(after_opt_out, "an opt-out stops them at once")


func test_toggle_disabled_when_godot_ai_disable_telemetry_set() -> void:
	_clear_env_vars()
	OS.set_environment(_ENV1, "true")
	var pair := _make_dock_with_toggle()
	var dock: McpDock = pair[0]
	var toggle: CheckButton = pair[1]
	dock._load_telemetry_setting()
	var disabled := toggle.disabled
	toggle.free()
	dock.free()
	assert_true(disabled, "toggle must be disabled when GODOT_AI_DISABLE_TELEMETRY=true")


func test_locked_toggle_says_why_in_plain_sight() -> void:
	## A greyed switch whose reason lives only in a tooltip looks broken.
	_clear_env_vars()
	OS.set_environment(_ENV1, "true")
	var pair := _make_dock_with_toggle()
	var dock: McpDock = pair[0]
	var toggle: CheckButton = pair[1]
	var hint := Label.new()
	dock._telemetry_hint = hint
	dock._load_telemetry_setting()
	var locked_text := hint.text
	_clear_env_vars()
	dock._load_telemetry_setting()
	var free_text := hint.text
	hint.free()
	toggle.free()
	dock.free()
	assert_contains(locked_text, "environment variable")
	assert_contains(free_text, "Turning it off applies right away")


func test_toggle_disabled_when_disable_telemetry_set() -> void:
	_clear_env_vars()
	OS.set_environment(_ENV2, "1")
	var pair := _make_dock_with_toggle()
	var dock: McpDock = pair[0]
	var toggle: CheckButton = pair[1]
	dock._load_telemetry_setting()
	var disabled := toggle.disabled
	toggle.free()
	dock.free()
	assert_true(disabled, "toggle must be disabled when DISABLE_TELEMETRY=1")


func test_toggle_enabled_when_no_env_var() -> void:
	_clear_env_vars()
	var pair := _make_dock_with_toggle()
	var dock: McpDock = pair[0]
	var toggle: CheckButton = pair[1]
	dock._load_telemetry_setting()
	var disabled := toggle.disabled
	toggle.free()
	dock.free()
	assert_false(disabled, "toggle must not be disabled when no env var is set")
