@tool
extends McpTestSuite

## Tests for the #739 fix: a `uvx --version` probe that fails once at
## editor startup must not pin "uv: not found" for the whole session.
## Covers the new ClientConfigurator helpers (uv_probe_negative /
## invalidate_uv_detection) and the dock's _reprobe_uv_if_negative wiring
## (server-connect transition + manual Refresh click).
##
## The configurator caches are session-global statics shared with the
## live editor session running these tests, so every test snapshots and
## restores them — including McpCliFinder's per-exe entries for the uvx
## binary names.

const McpDockScript = preload("res://addons/godot_ai/mcp_dock.gd")

const UVX_NAMES := ["uvx", "uvx.exe"]

var _orig_version_cache: String
var _orig_version_searched: bool
var _orig_finder_cache := {}
var _orig_finder_searched := {}


func suite_name() -> String:
	return "uv_detection_retry"


func setup() -> void:
	_orig_version_cache = McpClientConfigurator._uv_version_cache
	_orig_version_searched = McpClientConfigurator._uv_version_searched
	_orig_finder_cache.clear()
	_orig_finder_searched.clear()
	for name in UVX_NAMES:
		if McpCliFinder._cache.has(name):
			_orig_finder_cache[name] = McpCliFinder._cache[name]
		if McpCliFinder._searched.has(name):
			_orig_finder_searched[name] = McpCliFinder._searched[name]


func teardown() -> void:
	McpClientConfigurator._uv_version_cache = _orig_version_cache
	McpClientConfigurator._uv_version_searched = _orig_version_searched
	for name in UVX_NAMES:
		if _orig_finder_cache.has(name):
			McpCliFinder._cache[name] = _orig_finder_cache[name]
		else:
			McpCliFinder._cache.erase(name)
		if _orig_finder_searched.has(name):
			McpCliFinder._searched[name] = _orig_finder_searched[name]
		else:
			McpCliFinder._searched.erase(name)


func _seed_negative_probe() -> void:
	McpClientConfigurator._uv_version_searched = true
	McpClientConfigurator._uv_version_cache = ""
	## Seed only the names this platform actually resolves ("uvx.exe" on
	## Windows, "uvx" everywhere else) — invalidation deliberately targets
	## the platform-specific cache keys, so foreign-platform entries would
	## survive and fail the assertions below without ever mattering live.
	for name in McpClientConfigurator._uvx_cli_names():
		McpCliFinder._cache[name] = ""
		McpCliFinder._searched[name] = true


func _seed_positive_probe() -> void:
	McpClientConfigurator._uv_version_searched = true
	McpClientConfigurator._uv_version_cache = "uv 9.9.9"


# ----- ClientConfigurator helpers -----

func test_probe_negative_false_before_any_probe() -> void:
	McpClientConfigurator._uv_version_searched = false
	McpClientConfigurator._uv_version_cache = ""
	assert_false(McpClientConfigurator.uv_probe_negative())


func test_probe_negative_false_when_uv_found() -> void:
	_seed_positive_probe()
	assert_false(McpClientConfigurator.uv_probe_negative())


func test_probe_negative_true_after_failed_probe() -> void:
	_seed_negative_probe()
	assert_true(McpClientConfigurator.uv_probe_negative())


func test_invalidate_uv_detection_clears_both_caches() -> void:
	_seed_negative_probe()

	McpClientConfigurator.invalidate_uv_detection()

	assert_false(
		McpClientConfigurator._uv_version_searched,
		"version cache must be re-probed on next check"
	)
	for name in McpClientConfigurator._uvx_cli_names():
		assert_false(
			McpCliFinder._searched.has(name),
			"CliFinder entry for %s must be dropped so the path is re-resolved" % name
		)


# ----- dock reprobe helper -----

class _UiSpyDock extends McpDockScript:
	var setup_refreshes := 0
	var visibility_applies := 0

	func _refresh_setup_status() -> void:
		setup_refreshes += 1

	func _apply_dev_mode_visibility() -> void:
		visibility_applies += 1


func test_reprobe_noop_when_uv_already_found() -> void:
	_seed_positive_probe()
	var dock := _UiSpyDock.new()

	dock._reprobe_uv_if_negative()

	assert_true(
		McpClientConfigurator._uv_version_searched,
		"positive probe result must stay cached — no re-probe"
	)
	assert_eq(dock.setup_refreshes, 0, "no UI rebuild when nothing changed")
	dock.free()


func test_reprobe_invalidates_and_rerenders_when_negative() -> void:
	_seed_negative_probe()
	var dock := _UiSpyDock.new()

	dock._reprobe_uv_if_negative()

	assert_false(
		McpClientConfigurator._uv_version_searched,
		"negative probe result must be dropped for re-detection"
	)
	assert_eq(dock.setup_refreshes, 1, "setup section must re-render")
	assert_eq(dock.visibility_applies, 1, "section visibility must be recomputed")
	dock.free()


# ----- dock wiring: connect transition + Refresh click -----

## Spies on _schedule_uv_reprobe (the deferred-dispatch seam) rather than
## _reprobe_uv_if_negative: production defers the probe so paint-sensitive
## callers never block on it, and a real call_deferred queued here would
## fire after the test frees the dock — landing on a freed object and
## polluting the runner's script-error capture.
class _ReprobeSpyDock extends McpDockScript:
	var reprobe_schedules := 0
	var client_refresh_calls := 0

	func _schedule_uv_reprobe() -> void:
		reprobe_schedules += 1

	func _request_client_status_refresh(_force: bool = false) -> bool:
		client_refresh_calls += 1
		return true


func test_update_status_reprobes_only_on_connect_transition() -> void:
	var dock := _ReprobeSpyDock.new()
	dock._build_ui()
	dock.present_transport_snapshot({"connected": true, "server_version": "", "status": {}})

	dock._update_status()
	assert_eq(dock.reprobe_schedules, 1, "disconnected -> connected must schedule a reprobe")

	dock._update_status()
	assert_eq(dock.reprobe_schedules, 1, "steady connected state must not reprobe")

	dock.present_transport_snapshot({"connected": false, "server_version": "", "status": {}})
	dock._update_status()
	assert_eq(dock.reprobe_schedules, 1, "disconnect must not reprobe")

	dock.present_transport_snapshot({"connected": true, "server_version": "", "status": {}})
	dock._update_status()
	assert_eq(dock.reprobe_schedules, 2, "reconnect must schedule a reprobe again")
	dock.free()


func test_refresh_click_reprobes_uv() -> void:
	var dock := _ReprobeSpyDock.new()

	dock._on_refresh_clients_pressed()

	assert_eq(dock.reprobe_schedules, 1, "manual Refresh must give uv another chance")
	assert_eq(dock.client_refresh_calls, 1, "client sweep must still run")
	dock.free()


# ----- starting once uv is there (#1472) -----

class _ActionSpyDock extends _UiSpyDock:
	var actions: Array[int] = []

	func _init() -> void:
		lifecycle_action_requested.connect(func(action: int) -> void: actions.append(action))


func test_blocked_start_resumes_once_uv_is_found() -> void:
	_seed_positive_probe()
	var dock := _ActionSpyDock.new()
	dock._lifecycle_snapshot = {"state": McpServerState.NO_COMMAND}
	dock._start_if_launcher_found()
	assert_eq(dock.actions, [McpDockScript.LifecycleAction.START_WITH_FOUND_COMMAND])
	dock.free()


func test_blocked_start_waits_while_uv_is_missing_or_too_old() -> void:
	var dock := _ActionSpyDock.new()
	dock._lifecycle_snapshot = {"state": McpServerState.NO_COMMAND}
	_seed_negative_probe()
	dock._start_if_launcher_found()
	McpClientConfigurator._uv_version_cache = "uvx 0.9.24"
	dock._start_if_launcher_found()
	assert_eq(dock.actions, [], "neither a missing nor a too old uv can start the server")
	dock.free()


func test_finding_uv_starts_nothing_unless_it_blocked_the_server() -> void:
	_seed_positive_probe()
	var dock := _ActionSpyDock.new()
	for state in [McpServerState.READY, McpServerState.SPAWNING, McpServerState.CRASHED, McpServerState.STOPPED]:
		dock._lifecycle_snapshot = {"state": state}
		dock._start_if_launcher_found()
	assert_eq(dock.actions, [])
	dock.free()


func test_focus_in_after_the_install_button_reprobes_although_the_cache_was_dropped() -> void:
	## The button drops the cached "not found", so the cache cannot gate this.
	McpClientConfigurator._uv_version_searched = false
	McpClientConfigurator._uv_version_cache = ""
	var dock := _UiSpyDock.new()
	dock._reprobe_uv_if_negative()
	assert_eq(dock.setup_refreshes, 0, "no failed probe is cached, so the retry path does nothing")
	dock._reprobe_uv()
	assert_eq(dock.setup_refreshes, 1)
	dock.free()


func test_missing_uv_rows_show_the_command_for_this_system() -> void:
	var dock := McpDockScript.new()
	dock._setup_container = VBoxContainer.new()
	dock._add_uv_setup_rows()
	var commands := dock._setup_container.find_children("*", "LineEdit", true, false)
	assert_eq(commands.size(), 1)
	if commands.size() == 1:
		assert_eq((commands[0] as LineEdit).text, McpDockScript.uv_install_command())
		assert_false((commands[0] as LineEdit).editable)
	dock._setup_container.free()
	dock.free()
	assert_contains(McpDockScript.uv_install_command("Windows"), "install.ps1")
	assert_contains(McpDockScript.uv_install_command("macOS"), "install.sh")
	assert_contains(McpDockScript.uv_install_command("Linux"), "install.sh")


func test_outdated_uv_rows_offer_both_the_private_copy_and_an_update() -> void:
	## #1477
	var dock := McpDockScript.new()
	dock._setup_container = VBoxContainer.new()
	dock._add_uv_setup_rows("uv-tool-uvx 0.5.29 (ca73c4754 2025-02-05)")
	var labels := dock._setup_container.find_children("*", "Label", true, false).map(
		func(label: Label) -> String: return label.text
	)
	assert_true(labels.has("0.5.29 — needs 0.9.25+"), str(labels))
	var buttons := dock._setup_container.find_children("*", "Button", true, false).map(
		func(button: Button) -> String: return button.text
	)
	assert_eq(buttons.has("Set Up for Me"), not McpDockScript.UvInstaller.build_for().is_empty())
	assert_true(buttons.has("How to Update uv"))
	var commands := dock._setup_container.find_children("*", "LineEdit", true, false)
	assert_eq((commands[0] as LineEdit).text, "uv self update")
	var text := "\n".join(labels)
	assert_contains(text, "standalone installs only", "any other uv refuses to update itself")
	assert_contains(text, "package manager? Update it there")
	dock._setup_container.free()
	dock.free()


func test_focus_in_rebuilds_setup_only_when_the_uv_changed() -> void:
	## A rebuild would swallow the click that returned the focus.
	var dock := _UiSpyDock.new()
	dock._lifecycle_snapshot = {"state": McpServerState.NO_COMMAND}
	_seed_negative_probe()
	McpClientConfigurator._uv_version_cache = "uvx 0.9.24"
	dock._reprobe_uv_if_changed()
	assert_eq(dock.setup_refreshes, 1, "the uv found now is not the one shown")
	McpClientConfigurator._uv_version_searched = false
	McpClientConfigurator._uv_version_cache = ""
	if McpClientConfigurator.check_uv_version().is_empty():
		skip("no uv here to stay unchanged")
	else:
		dock._reprobe_uv_if_changed()
		assert_eq(dock.setup_refreshes, 1, "the same uv changes nothing")
	dock.free()


func test_windows_package_manager_dirs_come_from_the_environment() -> void:
	var base := OS.get_cache_dir().path_join("godot-ai-dirs-test-%d" % OS.get_process_id())
	var saved := {}
	for name in ["LOCALAPPDATA", "ProgramFiles", "USERPROFILE", "ProgramData", "SCOOP", "SCOOP_GLOBAL"]:
		saved[name] = OS.get_environment(name) if OS.has_environment(name) else null
		OS.set_environment(name, base.path_join(name))
	var package := base.path_join("ProgramFiles/WinGet/Packages/astral-sh.uv_AnySource")
	DirAccess.make_dir_recursive_absolute(package)
	var custom := McpClientConfigurator._uvx_package_manager_dirs("Windows")
	OS.set_environment("SCOOP", "")
	OS.set_environment("SCOOP_GLOBAL", "")
	var default := McpClientConfigurator._uvx_package_manager_dirs("Windows")
	for name: String in saved:
		if saved[name] == null:
			OS.unset_environment(name)
		else:
			OS.set_environment(name, saved[name])
	McpPathTemplate.warm_env_snapshot()
	for path in ["WinGet/Packages/astral-sh.uv_AnySource", "WinGet/Packages", "WinGet", ""]:
		DirAccess.remove_absolute(base.path_join("ProgramFiles").path_join(path))
	DirAccess.remove_absolute(base)
	assert_eq(custom, [
		base + "/LOCALAPPDATA/Microsoft/WinGet/Links",
		base + "/ProgramFiles/WinGet/Links",
		package,
		base + "/SCOOP/shims",
		base + "/SCOOP_GLOBAL/shims",
	] as Array[String])
	assert_eq(default.slice(-2), [
		base + "/USERPROFILE/scoop/shims", base + "/ProgramData/scoop/shims",
	] as Array[String])
	assert_eq(McpClientConfigurator._uvx_package_manager_dirs("Linux"), [] as Array[String])


func test_file_check_covers_folders_that_are_only_on_path() -> void:
	var directory := OS.get_cache_dir().path_join("godot-ai path test %d" % OS.get_process_id())
	DirAccess.make_dir_recursive_absolute(directory)
	var file := directory.path_join("godot-ai-test-launcher")
	FileAccess.open(file, FileAccess.WRITE).store_string("x")
	var names: Array[String] = ["godot-ai-test-launcher"]
	var path := OS.get_environment("PATH")
	var before := McpCliFinder.find_file(names)
	OS.set_environment("PATH", path + (";" if OS.get_name() == "Windows" else ":") + directory)
	var after := McpCliFinder.find_file(names)
	OS.set_environment("PATH", path)
	McpPathTemplate.env_lookup("PATH")
	DirAccess.remove_absolute(file)
	DirAccess.remove_absolute(directory)
	assert_eq(before, "")
	assert_eq(after, file)
