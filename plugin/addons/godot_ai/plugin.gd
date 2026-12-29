@tool
extends EditorPlugin

const GAME_HELPER_AUTOLOAD_NAME := "_mcp_game_helper"
const GAME_HELPER_AUTOLOAD_PATH := "res://addons/godot_ai/runtime/game_helper.gd"

## Editor-process Logger subclass — captures parse errors, @tool runtime
## errors, and push_error/push_warning so the LLM can read them via
## `logs_read(source="editor")`.
const EditorLogger := preload("res://addons/godot_ai/runtime/editor_logger.gd")

const PluginReload := preload("res://addons/godot_ai/utils/plugin_reload.gd")
const ReleaseVerifier := preload("res://addons/godot_ai/utils/release_verifier.gd")
const UpdateInstaller := preload("res://addons/godot_ai/utils/update_installer.gd")
const LIVE_ADDON_ROOT := "res://addons/godot_ai"
const PLUGIN_CFG := "res://addons/godot_ai/plugin.cfg"
const MIN_GODOT_MAJOR := 4
const MIN_GODOT_MINOR := 7
const UNSUPPORTED_GODOT_MESSAGE := \
	"Godot AI v4 requires Godot 4.7 or newer in the 4.x line; plugin remains inactive."

## The lifecycle manager owns the serialized server episode and process
## authority. This root only captures its immutable launch plan and routes
## copied snapshots/results to the connection and Dock.
const ServerLifecycleManager := preload("res://addons/godot_ai/utils/server_lifecycle.gd")
const PortResolver := preload("res://addons/godot_ai/utils/port_resolver.gd")
const ServerStateScript := preload("res://addons/godot_ai/utils/mcp_server_state.gd")
const TransportCapability := preload("res://addons/godot_ai/utils/transport_capability.gd")

## Plugin-class scripts used by this file. The script-local preload aliases
## are ordinary dependency shorthand and keep construction sites compact.
## They are not the self-update safety boundary. Whole-tree namespace swaps
## happen inside the editor; the live tree is renamed, never overlaid, and the
## only disable/scan/enable; no script mutates the tree that contains itself.
const Connection := preload("res://addons/godot_ai/connection.gd")
const Dispatcher := preload("res://addons/godot_ai/dispatcher.gd")
const Telemetry := preload("res://addons/godot_ai/telemetry.gd")
const LogBuffer := preload("res://addons/godot_ai/utils/log_buffer.gd")
const GameLogBuffer := preload("res://addons/godot_ai/utils/game_log_buffer.gd")
const EditorLogBuffer := preload("res://addons/godot_ai/utils/editor_log_buffer.gd")
const SurfacedErrorTracker := preload("res://addons/godot_ai/utils/surfaced_error_tracker.gd")
const SceneDiskState := preload("res://addons/godot_ai/utils/scene_disk_state.gd")
const Dock := preload("res://addons/godot_ai/mcp_dock.gd")
const DebuggerPlugin := preload("res://addons/godot_ai/debugger/mcp_debugger_plugin.gd")
const VisionRoutingScript := preload("res://addons/godot_ai/vision_routing.gd")
const ExportPlugin := preload("res://addons/godot_ai/export/mcp_export_plugin.gd")
const ClientConfigurator := preload("res://addons/godot_ai/client_configurator.gd")
const CliExec := preload("res://addons/godot_ai/clients/_cli_exec.gd")
const ClientJobOwner := preload("res://addons/godot_ai/utils/client_job_owner.gd")
const UpdateManager := preload("res://addons/godot_ai/utils/update_manager.gd")
const UvInstaller := preload("res://addons/godot_ai/utils/uv_installer.gd")
const WindowsPortReservation := preload("res://addons/godot_ai/utils/windows_port_reservation.gd")
const McpToolRegistry := preload("res://addons/godot_ai/custom_tools/mcp_tool_registry.gd")
const McpServiceLocator := preload("res://addons/godot_ai/custom_tools/mcp_service_locator.gd")

## Handlers are intentionally NOT preloaded here (#736). The old
## `const X := preload("res://addons/godot_ai/handlers/...")` block pulled
## every handler — and everything handlers preload — into plugin.gd's
## compile closure, so Godot parsed/compiled ~119 addon scripts before the
## first instruction of _enter_tree ran. GDScript has no cross-restart
## compile cache, so that stalled "Initializing plugins" on every editor
## boot and every plugin re-enable. Handlers are now registered by script
## path via McpDispatcher.register_lazy_handler / register_lazy and are
## load()ed at the first dispatch of one of their commands.
##
## Handlers remain preload-style scripts with no `class_name` so they don't
## pollute the project-wide global scope (#253): a user project that happens
## to define its own `InputHandler`, `SceneHandler`, etc. would otherwise
## hard-error on plugin enable.
const HANDLERS_DIR := "res://addons/godot_ai/handlers/"

const STARTUP_TRACE_COUNTER_NAMES := [
	"powershell",
	"netstat",
	"netsh",
	"lsof",
	"http_status_probe",
	"server_command_discovery",
]

## Untyped on purpose — see policy below. Type fences move to handler `_init`
## sites that take typed parameters.
##
## Self-update field and load-surface policy: plugin entry-load fields that
## survive reload stay untyped. Typed fields against plugin-defined classes
## were the #242 / #244 crash class: Godot can reparse a long-lived script
## while its old field storage and the new type shape disagree. Static-var
## initializers are the most dangerous form because they execute at
## script-load; a top-level typed Dictionary/Array storage change can fail
## before `_enter_tree` runs.
##
## The mitigation is two-part:
##   (1) Field declarations are untyped (this block).
##   (2) Construction and static access use local names declared at the top
##       of the file (e.g. `Connection`, `Dispatcher`, `LogBuffer`,
##       `ClientConfigurator`, `WindowsPortReservation`, ...), which keeps
##       this entry script's load surface explicit and reviewable.
##
## Constructors, constants, and static methods on `Mcp*` classes are not the
## self-update safety metric. The installer swaps one exact, re-hashed tree
## before the resource scan, so the root never observes an extracted-over-live
## mixture. In short: preload aliases are not the self-update safety metric.
##
var _connection
var _dispatcher
var _telemetry
var _log_buffer
var _game_log_buffer
var _editor_log_buffer
var _surfaced_error_tracker
var _scene_disk_state
var _editor_logger: Logger
var _dock
var _debugger_plugin
var _vision_routing
var _export_plugin
var _custom_tool_registry
var _custom_tool_service_locator
## Plugin-lifetime owners. The Dock only emits intents and receives copied
## snapshots/outcomes, so replacing the view cannot abandon a live Thread or
## a self-update.
var _client_jobs
var _update_manager
var _uv_installer
## Process identity continuity and the immutable terminal outcome cross only
## as values. The coordinator retains neither this plugin nor its objects.
var _post_update_outcome: Dictionary = {}
var _update_port_thread: Thread
var _update_port_checked := false
var _update_port_notice := ""
## The version an update just replaced. An AI client attached through the
## update may spawn a backend of that version into the restart window; the
## restarted editor replaces it once instead of asking the user to.
var _post_update_replaced_version := ""
## Instance id of the server this editor owned when it started the update
## (from the update marker). The only editor-launched server the reloaded
## plugin may replace without the user's click.
var _post_update_owned_instance_id := ""
var _pre_update_owned_instance_id := ""
var _post_update_refusal_logged := ""
## Clients the post-update migration left unchanged (`{id, reason}`), named
## in the dock's completion banner so the user knows to click Configure.
## Untyped on purpose: a typed collection field is the hot-reload crash
## class (#245) the self-update smoke injects to prove the swap survives it.
var _post_update_deferred := []
## The post-update completion banner is on screen. It is withdrawn once no
## client is left to configure and the server is ready, after a short minimum
## so the reconnect advice can be read; until then it tracks Configure.
var _post_update_banner_active := false
## -1 until the user has seen the banner: the readable minimum starts on the
## first editor focus, so someone away during the restart still sees it.
var _post_update_banner_since_msec := -1
var _post_update_banner_recheck_pending := false
var banner_timer_factory: Callable = Callable()
## Tests inject this; returns whether the editor window has focus now.
var banner_focus_probe: Callable = Callable()
## Tests inject this so banner ages never depend on the engine's uptime.
var banner_clock: Callable = Callable()
## `_fan_post_update_outcome` clears the outcome right after the banner is
## first shown; later refreshes (a deferred client configured) reuse these.
var _post_update_banner_versions := {}
const POST_UPDATE_BANNER_MIN_MSEC := 20000
var _last_logged_block := ""
var _last_reported_block_state := ""
## The blocked episode the plugin is already recovering without a click: a
## replacement, or a re-probe after an update. Telemetry reads it so a handoff
## that resolves itself is not counted as one that needed the user.
var _auto_recovery_episode := 0
## Bounded re-probes while that backend is still binding its port: a port
## that is bound but not yet answering status reads as merely occupied.
const POST_UPDATE_REPROBE_LIMIT := 10
var _post_update_reprobes_left := POST_UPDATE_REPROBE_LIMIT
var _post_update_retry_episode := 0
## A pre-v4 server left on the port by a still-running v3 attach bridge
## outlives the fast budget above: its lease lasts 30 s after that client
## quits and its idle backstop another 120 s. Poll slowly across that
## window so the editor comes up green once the user has relaunched the
## client, without any replacement authority over a server we cannot
## authenticate.
const POST_UPDATE_STALE_REPROBE_SECONDS := 10.0
const POST_UPDATE_STALE_REPROBE_LIMIT := 21
var _post_update_stale_reprobes_left := POST_UPDATE_STALE_REPROBE_LIMIT
## An old bridge spawns again as soon as the port frees, so one replacement
## may not be the last; a few are allowed before the dock takes over. Starts
## that follow no update share this budget.
const POST_UPDATE_REPLACEMENT_LIMIT := 3
var _post_update_replacements_left := POST_UPDATE_REPLACEMENT_LIMIT
## Set once the live tree has been renamed; the lock then belongs to the restart.
var _update_swapped := false
var _post_update_action := ""
var _normal_start_released := false
var _update_barrier_blocked := false
## Serialized lifecycle episode owner. Construction is inert; `_enter_tree`
## supplies a copied plan and starts it only after composition completes.
var _lifecycle
static var _resolved_ws_port := ClientConfigurator.DEFAULT_WS_PORT
var _endpoint_policy: Dictionary = {}
var _headless_disabled := false
var _startup_trace_enabled := false
var _startup_trace_start_ms := 0
var _startup_trace_last_ms := 0
var _startup_trace_counters: Dictionary = {}
## Startup-path probes can now run on a worker thread (#678); the trace
## counters they bump are shared with the main thread, so serialize.
var _startup_trace_mutex := Mutex.new()
var _startup_trace_netsh_start_count := 0
var _unsupported_engine := false
var _loaded_plugin_version := ""


func _init() -> void:
	_unsupported_engine = not _supports_godot_version(Engine.get_version_info())
	if _unsupported_engine:
		return
	_lifecycle = ServerLifecycleManager.new()


func _enter_tree() -> void:
	if _unsupported_engine:
		push_error(UNSUPPORTED_GODOT_MESSAGE + _pending_swap_hint())
		return
	_startup_trace_begin()

	## Keep main-thread result polling off until the vision worker owner exists.
	## Unsupported/headless/barrier-blocked startup therefore has no process
	## callback and constructs no worker-capable object.
	set_process(false)

	_loaded_plugin_version = get_plugin_version()
	## An installed tree that was just swapped in by the updater (or by the
	## v3 migration capsule) proves itself before anything else is built: the
	## live tree must hash to exactly what the signed manifest promised. A
	## mismatch restores the retained backup; a missing backup keeps the plugin
	## inactive with the exact paths. Dev checkouts never self-update.
	if not ClientConfigurator.is_dev_checkout():
		var was_swapped := str(UpdateInstaller.read_pending().get("status", "")) == "swapped"
		var outcome: Dictionary = UpdateInstaller.verify_after_restart(LIVE_ADDON_ROOT)
		if was_swapped and not outcome.is_empty():
			_warn_if_verified_elsewhere(outcome)
		if not outcome.is_empty():
			_post_update_outcome = outcome.duplicate(true)
			_post_update_outcome["outcome"] = str(outcome.get("status", ""))
			var status := str(outcome.get("status", ""))
			if status == "repair_required":
				_block_update_startup(str(outcome.get("error", "")))
				return
			if status == "rolled_back" and was_swapped:
				## The backup was just restored on disk while this process still
				## runs the rejected tree. Restart into the restored tree; the next
				## start presents the failure from the marker.
				push_error("MCP | update to %s failed and the previous version was restored: %s" % [
					str(outcome.get("to_version", "")), str(outcome.get("error", ""))
				])
				UpdateInstaller.persist_next_start_enabled(PLUGIN_CFG)
				UpdateInstaller.request_restart.call_deferred()
				return

	_continue_enter_tree_after_update_barrier()


## An update swapped in under one Godot and restarted into another (seen on
## macOS, where the relaunch goes through LaunchServices by bundle). Say which
## editor is waiting to verify it instead of refusing blindly.
static func _pending_swap_hint() -> String:
	var pending := UpdateInstaller.read_pending()
	if str(pending.get("status", "")) != "swapped":
		return ""
	return (
		" An update to %s was swapped in under Godot %s and is waiting to be verified;"
		+ " reopen the project in that Godot."
	) % [str(pending.get("to_version", "")), str(pending.get("godot_version", "unknown"))]


static func _warn_if_verified_elsewhere(outcome: Dictionary) -> void:
	var swapped_in := str(outcome.get("godot_version", ""))
	var running := str(Engine.get_version_info().get("string", ""))
	if swapped_in.is_empty() or swapped_in == running:
		return
	push_warning(
		"MCP | update to %s was swapped in under Godot %s; this editor is Godot %s"
		% [str(outcome.get("to_version", "")), swapped_in, running]
	)


func _continue_enter_tree_after_update_barrier() -> void:

	## Register only after the update barrier, but before the headless guard:
	## `godot --headless --export-*` still needs to strip the game-helper
	## autoload from exported packs. The export plugin is otherwise inert.
	_export_plugin = ExportPlugin.new()
	add_export_plugin(_export_plugin)

	if _mcp_disabled_for_headless_launch():
		_headless_disabled = true
		print("MCP | plugin disabled in headless mode")
		return

	## Register port overrides before spawn so `http_port()` / `ws_port()`
	## return the user's configured values (if any) when `_start_server`
	## builds the CLI args.
	ClientConfigurator.ensure_settings_registered()
	_startup_trace_phase("settings_registered")

	_log_buffer = LogBuffer.new()
	## Lifecycle lines ("plugin loaded", "started server", connection state)
	## always reach the Output panel. Developer mode adds the bracketed detail
	## lines, including the dispatcher's per-request [recv]/[send] (#626). The
	## ring records every line either way, so the log panel and get_logs keep
	## the history from before Developer mode was turned on.
	_log_buffer.detail_echo = McpSettings.mcp_logging_enabled()

	## Capture desired endpoint settings without probing the OS. WS reservation
	## is an activation effect on Windows (`netsh`), so it runs only after every
	## owner and the Dock have been constructed and wired below.
	_endpoint_policy = ClientConfigurator.capture_endpoint_policy()
	_resolved_ws_port = int(_endpoint_policy.ws_port)

	## Construct plugin-lifetime work owners before attaching the replaceable
	## Dock. Constructors are inert; activate() is the single normal-start seam
	## that Phase 6's durable activation barrier will guard.
	_client_jobs = ClientJobOwner.new()
	_client_jobs.snapshot_changed.connect(_on_client_work_snapshot_changed)
	_client_jobs.status_refresh_completed.connect(_on_client_status_refresh_completed)
	_client_jobs.mcp_status_completed.connect(_on_mcp_client_status_completed)
	_client_jobs.mcp_action_completed.connect(_on_mcp_client_action_completed)
	_client_jobs.post_update_repin_completed.connect(_on_post_update_repin_completed)
	_client_jobs.action_completed.connect(_on_client_action_completed)
	_client_jobs.action_timed_out.connect(_on_client_action_timed_out)
	add_child(_client_jobs)
	_update_manager = UpdateManager.new()
	_update_manager.update_check_completed.connect(_on_update_check_completed)
	_update_manager.install_state_changed.connect(_on_update_install_state_changed)
	_update_manager.activation_requested.connect(_on_update_activation_requested)
	add_child(_update_manager)
	_uv_installer = UvInstaller.new()
	_uv_installer.state_changed.connect(_on_uv_install_state_changed)
	add_child(_uv_installer)

	_lifecycle.snapshot_changed.connect(_on_lifecycle_snapshot_changed)
	_lifecycle.transport_ready.connect(_on_lifecycle_transport_ready)
	_lifecycle.transport_cleared.connect(_on_lifecycle_transport_cleared)
	_lifecycle.startup_finished.connect(_startup_trace_finish)

	_game_log_buffer = GameLogBuffer.new()
	_editor_log_buffer = EditorLogBuffer.new()
	_surfaced_error_tracker = SurfacedErrorTracker.new(_editor_log_buffer, _game_log_buffer)
	_attach_editor_logger()
	_dispatcher = Dispatcher.new(_log_buffer, _surfaced_error_tracker)
	_startup_trace_phase("core_objects")

	_connection = Connection.new()
	_connection.log_buffer = _log_buffer
	_connection.surfaced_error_tracker = _surfaced_error_tracker
	_connection.ws_port = _resolved_ws_port
	_connection.auth_token = ""
	## Pause-depth restore boundary (#712): the dispatcher rebalances any
	## pause_processing level a crashed handler leaked.
	_dispatcher.pause_target = _connection
	_connection.connect_blocked = _lifecycle.is_connection_blocked()
	_connection.connect_block_reason = _lifecycle.get_status_dict().get("message", "")
	## Replay the custom-tool catalog on (re)connect so tools registered
	## before the initial connection or during a disconnect window reach
	## the server — send_event silently drops while _connected is false.
	_connection.connection_state_changed.connect(_on_connection_state_changed)

	_telemetry = Telemetry.new(_connection)

	_debugger_plugin = DebuggerPlugin.new(_log_buffer, _game_log_buffer, _editor_log_buffer, _surfaced_error_tracker)
	_vision_routing = VisionRoutingScript.new()
	_vision_routing.log_buffer = _log_buffer
	set_process(true)
	_debugger_plugin.vision_routing = _vision_routing
	add_debugger_plugin(_debugger_plugin)
	_connection.debugger_plugin = _debugger_plugin
	_ensure_game_helper_autoload()

	## Lazy handler registration (#736): declare each handler's script path
	## and constructor args, then map every command to (handler_key, method).
	## The dispatcher load()s + constructs a handler at the first dispatch of
	## one of its commands and caches the instance, so this block is the
	## authoritative command list without pulling any handler script into the
	## boot-time compile closure. Constructor args are captured now (they are
	## all plugin-lifetime objects) and released by _dispatcher.clear() in
	## _exit_tree.
	var undo := get_undo_redo()
	_scene_disk_state = SceneDiskState.new()
	scene_changed.connect(_scene_disk_state.on_scene_changed)
	scene_saved.connect(_scene_disk_state.on_scene_saved)
	scene_closed.connect(_scene_disk_state.on_scene_closed)
	_scene_disk_state.track_open_scenes()
	_dispatcher.register_lazy_handler("editor", HANDLERS_DIR + "editor_handler.gd", [_log_buffer, _connection, _debugger_plugin, _game_log_buffer, _editor_log_buffer, null, _surfaced_error_tracker, _vision_routing])
	_dispatcher.register_lazy_handler("scene", HANDLERS_DIR + "scene_handler.gd", [_connection, undo, _scene_disk_state])
	_dispatcher.register_lazy_handler("node", HANDLERS_DIR + "node_handler.gd", [undo])
	_dispatcher.register_lazy_handler("project", HANDLERS_DIR + "project_handler.gd", [_connection, _debugger_plugin, _editor_log_buffer])
	_dispatcher.register_lazy_handler(
		"client",
		HANDLERS_DIR + "client_handler.gd",
		[_client_jobs],
	)
	_dispatcher.register_lazy_handler("script", HANDLERS_DIR + "script_handler.gd", [undo, _connection])
	_dispatcher.register_lazy_handler("resource", HANDLERS_DIR + "resource_handler.gd", [undo, _connection])
	_dispatcher.register_lazy_handler("api", HANDLERS_DIR + "api_handler.gd", [])
	_dispatcher.register_lazy_handler("filesystem", HANDLERS_DIR + "filesystem_handler.gd", [_connection])
	_dispatcher.register_lazy_handler("signal", HANDLERS_DIR + "signal_handler.gd", [undo])
	_dispatcher.register_lazy_handler("autoload", HANDLERS_DIR + "autoload_handler.gd", [self])
	_dispatcher.register_lazy_handler("input", HANDLERS_DIR + "input_handler.gd", [])
	_dispatcher.register_lazy_handler("test", HANDLERS_DIR + "test_handler.gd", [undo, _log_buffer, _dispatcher, _connection])
	_dispatcher.register_lazy_handler("batch", HANDLERS_DIR + "batch_handler.gd", [_dispatcher, undo])
	_dispatcher.register_lazy_handler("ui", HANDLERS_DIR + "ui_handler.gd", [undo])
	_dispatcher.register_lazy_handler("theme", HANDLERS_DIR + "theme_handler.gd", [undo, _connection])
	_dispatcher.register_lazy_handler("animation_tree", HANDLERS_DIR + "animation_tree_handler.gd", [undo])
	_dispatcher.register_lazy_handler("animation", HANDLERS_DIR + "animation_handler.gd", [undo])
	_dispatcher.register_lazy_handler("material", HANDLERS_DIR + "material_handler.gd", [undo, _connection])
	_dispatcher.register_lazy_handler("shader", HANDLERS_DIR + "shader_handler.gd", [])
	_dispatcher.register_lazy_handler("visual_shader", HANDLERS_DIR + "visual_shader_handler.gd", [])
	_dispatcher.register_lazy_handler("particle", HANDLERS_DIR + "particle_handler.gd", [undo])
	_dispatcher.register_lazy_handler("camera", HANDLERS_DIR + "camera_handler.gd", [undo])
	_dispatcher.register_lazy_handler("audio_bus", HANDLERS_DIR + "audio_bus_handler.gd", [undo, _connection])
	_dispatcher.register_lazy_handler("audio", HANDLERS_DIR + "audio_handler.gd", [undo, _connection])
	_dispatcher.register_lazy_handler(
		"physics_shape", HANDLERS_DIR + "physics_shape_handler.gd", [undo, _connection]
	)
	_dispatcher.register_lazy_handler("multimesh", HANDLERS_DIR + "multimesh_handler.gd", [undo, _connection])
	_dispatcher.register_lazy_handler("environment", HANDLERS_DIR + "environment_handler.gd", [undo, _connection])
	_dispatcher.register_lazy_handler("texture", HANDLERS_DIR + "texture_handler.gd", [undo, _connection])
	_dispatcher.register_lazy_handler("curve", HANDLERS_DIR + "curve_handler.gd", [undo, _connection])
	_dispatcher.register_lazy_handler("control_draw_recipe", HANDLERS_DIR + "control_draw_recipe_handler.gd", [undo])
	_dispatcher.register_lazy_handler("tilemap", HANDLERS_DIR + "tilemap_handler.gd", [undo])
	_dispatcher.register_lazy_handler("tileset", HANDLERS_DIR + "tileset_handler.gd", [_connection])
	_dispatcher.register_lazy_handler("gridmap", HANDLERS_DIR + "gridmap_handler.gd", [undo])
	_dispatcher.register_lazy_handler("navigation", HANDLERS_DIR + "navigation_handler.gd", [undo, _connection])
	_dispatcher.register_lazy_handler("csg", HANDLERS_DIR + "csg_handler.gd", [undo, _connection])
	_dispatcher.register_lazy_handler("profiler", HANDLERS_DIR + "profiler_handler.gd", [_debugger_plugin])

	_dispatcher.register_lazy("get_editor_state", "editor", &"get_editor_state")
	_dispatcher.register_lazy("get_scene_tree", "scene", &"get_scene_tree")
	_dispatcher.register_lazy("get_open_scenes", "scene", &"get_open_scenes")
	_dispatcher.register_lazy("find_nodes", "scene", &"find_nodes")
	_dispatcher.register_lazy("create_scene", "scene", &"create_scene")
	_dispatcher.register_lazy("inherit_scene", "scene", &"inherit_scene")
	_dispatcher.register_lazy("open_scene", "scene", &"open_scene")
	_dispatcher.register_lazy("save_scene", "scene", &"save_scene")
	_dispatcher.register_lazy("save_scene_as", "scene", &"save_scene_as")
	_dispatcher.register_lazy("close_scene", "scene", &"close_scene")
	_dispatcher.register_lazy("get_selection", "editor", &"get_selection")
	_dispatcher.register_lazy("create_node", "node", &"create_node")
	_dispatcher.register_lazy("instantiate_scene", "node", &"instantiate_scene")
	_dispatcher.register_lazy("delete_node", "node", &"delete_node")
	_dispatcher.register_lazy("reparent_node", "node", &"reparent_node")
	_dispatcher.register_lazy("set_property", "node", &"set_property")
	_dispatcher.register_lazy("set_editable_children", "node", &"set_editable_children")
	_dispatcher.register_lazy("rename_node", "node", &"rename_node")
	_dispatcher.register_lazy("duplicate_node", "node", &"duplicate_node")
	_dispatcher.register_lazy("move_node", "node", &"move_node")
	_dispatcher.register_lazy("add_to_group", "node", &"add_to_group")
	_dispatcher.register_lazy("remove_from_group", "node", &"remove_from_group")
	_dispatcher.register_lazy("set_selection", "node", &"set_selection")
	_dispatcher.register_lazy("get_node_properties", "node", &"get_node_properties")
	_dispatcher.register_lazy("get_children", "node", &"get_children")
	_dispatcher.register_lazy("get_groups", "node", &"get_groups")
	_dispatcher.register_lazy("get_logs", "editor", &"get_logs")
	_dispatcher.register_lazy("clear_logs", "editor", &"clear_logs")
	_dispatcher.register_lazy("take_screenshot", "editor", &"take_screenshot")
	_dispatcher.register_lazy("get_viewport_overlays", "editor", &"get_viewport_overlays")
	_dispatcher.register_lazy("get_performance_monitors", "editor", &"get_performance_monitors")
	_dispatcher.register_lazy("reload_plugin", "editor", &"reload_plugin")
	_dispatcher.register_lazy("quit_editor", "editor", &"quit_editor")
	_dispatcher.register_lazy("game_eval", "editor", &"game_eval")
	_dispatcher.register_lazy("game_command", "editor", &"game_command")
	_dispatcher.register_lazy("game_debug_control", "editor", &"game_debug_control")
	_dispatcher.register_lazy("profiler_start", "profiler", &"profiler_start")
	_dispatcher.register_lazy("profiler_stop", "profiler", &"profiler_stop")
	_dispatcher.register_lazy("profiler_status", "profiler", &"profiler_status")
	_dispatcher.register_lazy("profiler_get", "profiler", &"profiler_get")
	_dispatcher.register_lazy("get_project_setting", "project", &"get_project_setting")
	_dispatcher.register_lazy("set_project_setting", "project", &"set_project_setting")
	_dispatcher.register_lazy("set_main_scene", "project", &"set_main_scene")
	_dispatcher.register_lazy("run_project", "project", &"run_project")
	_dispatcher.register_lazy("stop_project", "project", &"stop_project")
	_dispatcher.register_lazy("search_filesystem", "project", &"search_filesystem")
	_dispatcher.register_lazy("configure_client", "client", &"configure_client")
	_dispatcher.register_lazy("remove_client", "client", &"remove_client")
	_dispatcher.register_lazy("check_client_status", "client", &"check_client_status")
	_dispatcher.register_lazy("create_script", "script", &"create_script")
	_dispatcher.register_lazy("patch_script", "script", &"patch_script")
	_dispatcher.register_lazy("read_script", "script", &"read_script")
	_dispatcher.register_lazy("attach_script", "script", &"attach_script")
	_dispatcher.register_lazy("detach_script", "script", &"detach_script")
	_dispatcher.register_lazy("find_symbols", "script", &"find_symbols")
	_dispatcher.register_lazy("search_resources", "resource", &"search_resources")
	_dispatcher.register_lazy("load_resource", "resource", &"load_resource")
	_dispatcher.register_lazy("inspect_resource", "resource", &"inspect_resource")
	_dispatcher.register_lazy("assign_resource", "resource", &"assign_resource")
	_dispatcher.register_lazy("create_resource", "resource", &"create_resource")
	_dispatcher.register_lazy("create_sprite_frames", "resource", &"create_sprite_frames")
	_dispatcher.register_lazy("set_resource_properties", "resource", &"set_resource_properties")
	_dispatcher.register_lazy("mesh_surface_formats", "resource", &"mesh_surface_formats")
	_dispatcher.register_lazy("get_resource_info", "resource", &"get_resource_info")
	_dispatcher.register_lazy("get_class_info", "api", &"get_class_info")
	_dispatcher.register_lazy("read_file", "filesystem", &"read_file")
	_dispatcher.register_lazy("write_file", "filesystem", &"write_file")
	_dispatcher.register_lazy("import_get", "filesystem", &"import_get")
	_dispatcher.register_lazy("import_set", "filesystem", &"import_set")
	_dispatcher.register_lazy("reimport", "filesystem", &"reimport")
	_dispatcher.register_lazy("scan_filesystem", "filesystem", &"scan_filesystem")
	_dispatcher.register_lazy("move_file", "filesystem", &"move_file")
	_dispatcher.register_lazy("rename_file", "filesystem", &"rename_file")
	_dispatcher.register_lazy("remove_file", "filesystem", &"remove_file")
	_dispatcher.register_lazy("list_signals", "signal", &"list_signals")
	_dispatcher.register_lazy("connect_signal", "signal", &"connect_signal")
	_dispatcher.register_lazy("disconnect_signal", "signal", &"disconnect_signal")
	_dispatcher.register_lazy("list_autoloads", "autoload", &"list_autoloads")
	_dispatcher.register_lazy("add_autoload", "autoload", &"add_autoload")
	_dispatcher.register_lazy("remove_autoload", "autoload", &"remove_autoload")
	_dispatcher.register_lazy("list_actions", "input", &"list_actions")
	_dispatcher.register_lazy("add_action", "input", &"add_action")
	_dispatcher.register_lazy("ensure_action", "input", &"ensure_action")
	_dispatcher.register_lazy("remove_action", "input", &"remove_action")
	_dispatcher.register_lazy("bind_event", "input", &"bind_event")
	_dispatcher.register_lazy("ensure_binding", "input", &"ensure_binding")
	_dispatcher.register_lazy("run_tests", "test", &"run_tests")
	_dispatcher.register_lazy("get_test_results", "test", &"get_test_results")
	_dispatcher.register_lazy("batch_execute", "batch", &"batch_execute")
	_dispatcher.register_lazy("set_anchor_preset", "ui", &"set_anchor_preset")
	_dispatcher.register_lazy("set_text", "ui", &"set_text")
	_dispatcher.register_lazy("set_richtext", "ui", &"set_richtext")
	_dispatcher.register_lazy("build_layout", "ui", &"build_layout")
	_dispatcher.register_lazy("create_theme", "theme", &"create_theme")
	_dispatcher.register_lazy("theme_set_color", "theme", &"set_color")
	_dispatcher.register_lazy("theme_set_constant", "theme", &"set_constant")
	_dispatcher.register_lazy("theme_set_font_size", "theme", &"set_font_size")
	_dispatcher.register_lazy("theme_set_stylebox_flat", "theme", &"set_stylebox_flat")
	_dispatcher.register_lazy("theme_set_stylebox_texture", "theme", &"set_stylebox_texture")
	_dispatcher.register_lazy("theme_set_font", "theme", &"set_font")
	_dispatcher.register_lazy("theme_set_icon", "theme", &"set_icon")
	_dispatcher.register_lazy("theme_stylebox_override", "theme", &"stylebox_override")
	_dispatcher.register_lazy("apply_theme", "theme", &"apply_theme")
	_dispatcher.register_lazy("animation_player_create", "animation", &"create_player")
	_dispatcher.register_lazy("animation_tree_point_add", "animation_tree", &"tree_point_add")
	_dispatcher.register_lazy("animation_tree_point_remove", "animation_tree", &"tree_point_remove")
	_dispatcher.register_lazy("animation_tree_point_set", "animation_tree", &"tree_point_set")
	_dispatcher.register_lazy("animation_tree_create", "animation_tree", &"tree_create")
	_dispatcher.register_lazy("animation_tree_get", "animation_tree", &"tree_get")
	_dispatcher.register_lazy("animation_tree_node_add", "animation_tree", &"tree_node_add")
	_dispatcher.register_lazy("animation_tree_node_remove", "animation_tree", &"tree_node_remove")
	_dispatcher.register_lazy("animation_tree_node_set", "animation_tree", &"tree_node_set")
	_dispatcher.register_lazy("animation_tree_connect", "animation_tree", &"tree_connect")
	_dispatcher.register_lazy("animation_tree_disconnect", "animation_tree", &"tree_disconnect")
	_dispatcher.register_lazy("animation_tree_transition_add", "animation_tree", &"tree_transition_add")
	_dispatcher.register_lazy("animation_tree_transition_remove", "animation_tree", &"tree_transition_remove")
	_dispatcher.register_lazy("animation_tree_transition_set", "animation_tree", &"tree_transition_set")
	_dispatcher.register_lazy("animation_library_add", "animation", &"library_add")
	_dispatcher.register_lazy("animation_library_remove", "animation", &"library_remove")
	_dispatcher.register_lazy("animation_library_list", "animation", &"library_list")
	_dispatcher.register_lazy("animation_create", "animation", &"create_animation")
	_dispatcher.register_lazy("animation_add_property_track", "animation", &"add_property_track")
	_dispatcher.register_lazy("animation_add_bezier_track", "animation", &"add_bezier_track")
	_dispatcher.register_lazy("animation_add_method_track", "animation", &"add_method_track")
	_dispatcher.register_lazy("animation_add_audio_track", "animation", &"add_audio_track")
	_dispatcher.register_lazy("animation_set_autoplay", "animation", &"set_autoplay")
	_dispatcher.register_lazy("animation_play", "animation", &"play")
	_dispatcher.register_lazy("animation_stop", "animation", &"stop")
	_dispatcher.register_lazy("animation_list", "animation", &"list_animations")
	_dispatcher.register_lazy("animation_get", "animation", &"get_animation")
	_dispatcher.register_lazy("animation_create_simple", "animation", &"create_simple")
	_dispatcher.register_lazy("animation_delete", "animation", &"delete_animation")
	_dispatcher.register_lazy("animation_validate", "animation", &"validate_animation")
	_dispatcher.register_lazy("animation_preset_fade", "animation", &"preset_fade")
	_dispatcher.register_lazy("animation_preset_slide", "animation", &"preset_slide")
	_dispatcher.register_lazy("animation_preset_shake", "animation", &"preset_shake")
	_dispatcher.register_lazy("animation_preset_pulse", "animation", &"preset_pulse")
	_dispatcher.register_lazy("material_create", "material", &"create_material")
	_dispatcher.register_lazy("visual_shader_create_graph", "visual_shader", &"create_graph")
	_dispatcher.register_lazy("visual_shader_get", "visual_shader", &"get_graph")
	_dispatcher.register_lazy("visual_shader_node_catalog", "visual_shader", &"node_catalog")
	_dispatcher.register_lazy("visual_shader_edit", "visual_shader", &"edit_graph")
	_dispatcher.register_lazy("material_set_param", "material", &"set_param")
	_dispatcher.register_lazy("material_set_shader_param", "material", &"set_shader_param")
	_dispatcher.register_lazy("material_get", "material", &"get_material")
	_dispatcher.register_lazy("material_inspect_surfaces", "material", &"inspect_surfaces")
	_dispatcher.register_lazy("material_list", "material", &"list_materials")
	_dispatcher.register_lazy("material_assign", "material", &"assign_material")
	_dispatcher.register_lazy("material_apply_to_node", "material", &"apply_to_node")
	_dispatcher.register_lazy("material_apply_preset", "material", &"apply_preset")
	_dispatcher.register_lazy("shader_create", "shader", &"create_shader")
	_dispatcher.register_lazy("shader_get", "shader", &"get_shader")
	_dispatcher.register_lazy("shader_validate", "shader", &"validate_shader")
	_dispatcher.register_lazy("shader_patch", "shader", &"patch_shader")
	_dispatcher.register_lazy("particle_create", "particle", &"create_particle")
	_dispatcher.register_lazy("particle_set_main", "particle", &"set_main")
	_dispatcher.register_lazy("particle_set_process", "particle", &"set_process")
	_dispatcher.register_lazy("particle_set_draw_pass", "particle", &"set_draw_pass")
	_dispatcher.register_lazy("particle_restart", "particle", &"restart_particle")
	_dispatcher.register_lazy("particle_get", "particle", &"get_particle")
	_dispatcher.register_lazy("particle_apply_preset", "particle", &"apply_preset")
	_dispatcher.register_lazy("camera_create", "camera", &"create_camera")
	_dispatcher.register_lazy("camera_configure", "camera", &"configure")
	_dispatcher.register_lazy("camera_set_limits_2d", "camera", &"set_limits_2d")
	_dispatcher.register_lazy("camera_set_damping_2d", "camera", &"set_damping_2d")
	_dispatcher.register_lazy("camera_follow_2d", "camera", &"follow_2d")
	_dispatcher.register_lazy("camera_get", "camera", &"get_camera")
	_dispatcher.register_lazy("camera_list", "camera", &"list_cameras")
	_dispatcher.register_lazy("camera_check_framing", "camera", &"check_framing")
	_dispatcher.register_lazy("camera_apply_preset", "camera", &"apply_preset")
	_dispatcher.register_lazy("audio_player_create", "audio", &"create_player")
	_dispatcher.register_lazy("audio_player_set_stream", "audio", &"set_stream")
	_dispatcher.register_lazy("audio_player_set_playback", "audio", &"set_playback")
	_dispatcher.register_lazy("audio_play", "audio", &"play")
	_dispatcher.register_lazy("audio_stop", "audio", &"stop")
	_dispatcher.register_lazy("audio_list", "audio", &"list_streams")
	_dispatcher.register_lazy("audio_interactive_create", "audio", &"interactive_create")
	_dispatcher.register_lazy("audio_interactive_get", "audio", &"interactive_get")
	_dispatcher.register_lazy("audio_interactive_switch", "audio", &"interactive_switch")
	_dispatcher.register_lazy("audio_bus_list", "audio_bus", &"bus_list")
	_dispatcher.register_lazy("audio_bus_add", "audio_bus", &"bus_add")
	_dispatcher.register_lazy("audio_bus_remove", "audio_bus", &"bus_remove")
	_dispatcher.register_lazy("audio_bus_set", "audio_bus", &"bus_set")
	_dispatcher.register_lazy("audio_bus_effect_add", "audio_bus", &"bus_effect_add")
	_dispatcher.register_lazy("audio_bus_effect_set", "audio_bus", &"bus_effect_set")
	_dispatcher.register_lazy("audio_bus_effect_remove", "audio_bus", &"bus_effect_remove")
	_dispatcher.register_lazy("audio_bus_layout_save", "audio_bus", &"bus_layout_save")

	_dispatcher.register_lazy("physics_shape_autofit", "physics_shape", &"autofit")
	_dispatcher.register_lazy("physics_shape_generate", "physics_shape", &"generate")
	_dispatcher.register_lazy("multimesh_set_instances", "multimesh", &"set_instances")
	_dispatcher.register_lazy("environment_create", "environment", &"create_environment")
	_dispatcher.register_lazy("gradient_texture_create", "texture", &"create_gradient_texture")
	_dispatcher.register_lazy("noise_texture_create", "texture", &"create_noise_texture")
	_dispatcher.register_lazy("curve_set_points", "curve", &"set_points")
	_dispatcher.register_lazy("control_draw_recipe", "control_draw_recipe", &"control_draw_recipe")
	_dispatcher.register_lazy("tilemap_set_cell", "tilemap", &"set_cell")
	_dispatcher.register_lazy("tilemap_set_cells_rect", "tilemap", &"set_cells_rect")
	_dispatcher.register_lazy("tilemap_clear", "tilemap", &"clear_layer")
	_dispatcher.register_lazy("tilemap_get_cells", "tilemap", &"get_used_cells")
	_dispatcher.register_lazy("tileset_create_atlas", "tileset", &"create_atlas")
	_dispatcher.register_lazy("tileset_get_atlas_tiles", "tileset", &"get_atlas_tiles")
	_dispatcher.register_lazy("tileset_get_atlas_image", "tileset", &"get_atlas_image")
	_dispatcher.register_lazy("gridmap_set_item", "gridmap", &"set_item")
	_dispatcher.register_lazy("gridmap_fill", "gridmap", &"fill")
	_dispatcher.register_lazy("gridmap_clear", "gridmap", &"clear_layer")
	_dispatcher.register_lazy("gridmap_get_used_cells", "gridmap", &"get_used_cells")
	_dispatcher.register_lazy("gridmap_list_library_items", "gridmap", &"list_library_items")
	_dispatcher.register_lazy("navigation_bake", "navigation", &"bake")
	_dispatcher.register_lazy("navigation_path_get", "navigation", &"path_get")
	_dispatcher.register_lazy("csg_create", "csg", &"create")
	_dispatcher.register_lazy("csg_set_operation", "csg", &"set_operation")
	_dispatcher.register_lazy("csg_bake_mesh", "csg", &"bake_mesh")

	_connection.dispatcher = _dispatcher
	add_child(_connection)
	_connection.start_scan_tracking()
	_startup_trace_phase("handlers_registered")

	# Custom tool registry
	_custom_tool_service_locator = McpServiceLocator.new()
	_custom_tool_service_locator.setup(_connection, _log_buffer)
	_custom_tool_registry = McpToolRegistry.new()
	_custom_tool_registry.setup(_dispatcher, _custom_tool_service_locator)
	_custom_tool_registry.tools_changed.connect(_on_custom_tools_changed)
	_custom_tool_registry.mark_ready()
	_startup_trace_phase("custom_tools_ready")

	# Dock panel
	_dock = Dock.new()
	_dock.vision_routing = _vision_routing
	_dock.name = "Godot AI"
	_dock.update_requested.connect(_on_dock_update_requested)
	_dock.client_action_requested.connect(_on_dock_client_action_requested)
	_dock.client_action_cancel_requested.connect(_on_dock_client_action_cancel_requested)
	_dock.client_status_refresh_requested.connect(_on_dock_client_status_refresh_requested)
	_dock.status_snapshot_requested.connect(_on_dock_status_snapshot_requested)
	_dock.live_server_probe_requested.connect(_on_dock_live_server_probe_requested)
	_dock.lifecycle_action_requested.connect(_on_dock_lifecycle_action_requested)
	_dock.uv_install_requested.connect(_on_dock_uv_install_requested)
	_dock.dev_server_action_requested.connect(_on_dock_dev_server_action_requested)
	_dock.mcp_logging_changed.connect(_on_dock_mcp_logging_changed)
	_dock.log_snapshot_requested.connect(_on_dock_log_snapshot_requested)
	_dock.plugin_reload_requested.connect(_on_dock_plugin_reload_requested)
	_dock.settings_apply_requested.connect(_on_dock_settings_apply_requested)
	_dock.post_update_action_requested.connect(_on_dock_post_update_action_requested)
	_client_jobs.set_client_health_blocked(_client_health_is_blocked())
	_publish_dock_status_snapshots()
	add_control_to_dock(DOCK_SLOT_RIGHT_BL, _dock)
	_dock.present_client_work_snapshot(_client_jobs.snapshot())
	_startup_trace_phase("dock_attached")
	## Activation barrier: no process, socket, or probe effect begins until all
	## owners and the replaceable Dock have been constructed and wired.
	_activate_startup_endpoints()


## Endpoint selection is retryable before the immutable launch policy or any
## client migration worker exists. An old bridge keeps its own ports.
func _activate_startup_endpoints() -> void:
	if _update_port_thread != null:
		return
	if str(_post_update_outcome.get("outcome", "")) == "success":
		var prepare_started := _startup_trace_call_begin("prepare_upgrade_endpoints")
		var prepared := ClientConfigurator.prepare_major_upgrade_endpoints(
			str(_post_update_outcome.get("from_version", "")),
			str(_post_update_outcome.get("to_version", "")),
		)
		_startup_trace_call_end("prepare_upgrade_endpoints", prepare_started)
		if not bool(prepared.get("ok", false)):
			_present_endpoint_setup_failure(str(prepared.get("error", "Endpoint selection failed.")))
			return
	var override_started := _startup_trace_call_begin("endpoint_override")
	var override := ClientConfigurator.v4_endpoint_ports_status()
	_startup_trace_call_end("endpoint_override", override_started)
	if not bool(override.get("ok", false)):
		_present_endpoint_setup_failure(str(override.get("error", "Invalid endpoint override.")))
		return
	var policy_started := _startup_trace_call_begin("endpoint_policy")
	var resolved_policy := ClientConfigurator.capture_endpoint_policy()
	_startup_trace_call_end("endpoint_policy", policy_started)
	var http_port := int(resolved_policy.http_port)
	var configured_ws := int(resolved_policy.ws_port)
	if (
		http_port < ClientConfigurator.MIN_PORT or http_port > ClientConfigurator.MAX_PORT
		or configured_ws < ClientConfigurator.MIN_PORT or configured_ws > ClientConfigurator.MAX_PORT
		or http_port == configured_ws
	):
		_present_endpoint_setup_failure("Choose distinct HTTP and WebSocket ports between %d and %d in Godot AI settings." % [ClientConfigurator.MIN_PORT, ClientConfigurator.MAX_PORT])
		return
	## Check before freezing the launch policy or rewriting any client pins.
	if not _update_port_checked and _begin_update_port_check(resolved_policy):
		return
	var ws_started := _startup_trace_call_begin("resolve_ws_port")
	var resolved_ws := _resolve_ws_port(configured_ws)
	_startup_trace_call_end("resolve_ws_port", ws_started)
	if (
		resolved_ws < ClientConfigurator.MIN_PORT or resolved_ws > ClientConfigurator.MAX_PORT
		or resolved_ws == http_port
		or (bool(override.present) and resolved_ws != configured_ws)
	):
		_present_endpoint_setup_failure("The configured WebSocket port is unavailable. Choose another endpoint pair in Godot AI settings, then retry.")
		return
	resolved_policy["ws_port"] = resolved_ws
	var capability_started := _startup_trace_call_begin("capability_path")
	resolved_policy["capability_path"] = TransportCapability.path_for_http_port(http_port)
	_startup_trace_call_end("capability_path", capability_started)
	_set_endpoint_policy(resolved_policy)
	if _connection != null:
		_connection.ws_port = resolved_ws
	if _post_update_action == "retry_endpoints":
		_post_update_action = ""
		_post_update_banner_active = false
		if _dock != null:
			_dock.present_update_state({"post_update_action": "", "status_text": "", "label_text": "", "banner_visible": false})
	## #691: publish every environment/setting value before the first worker.
	var warm_started := _startup_trace_call_begin("warm_env_snapshot")
	ClientConfigurator.warm_env_snapshot(_endpoint_policy)
	_startup_trace_call_end("warm_env_snapshot", warm_started)
	var plan := _capture_lifecycle_plan()
	var configure_started := _startup_trace_call_begin("lifecycle_configure")
	_lifecycle.configure(plan)
	_startup_trace_call_end("lifecycle_configure", configure_started)
	var release_started := _startup_trace_call_begin("startup_release")
	_begin_startup_release()
	_startup_trace_call_end("startup_release", release_started)


func _begin_update_port_check(policy: Dictionary) -> bool:
	var outcome := _post_update_outcome
	var previous := str(outcome.get("from_version", ""))
	if (
		outcome.get("outcome") != "success" or not is_inside_tree()
		or outcome.get("to_version") != _loaded_plugin_version
		or not McpServerVersionCheck.is_older_same_major(previous, _loaded_plugin_version)
		or bool(outcome.get("manual_migration", false))
		or bool(outcome.get("replace_owned_mismatches", false))
		or not str(outcome.get("owned_server_instance_id", "")).is_empty()
		or not str(policy.allow_hosts).is_empty()
	):
		return false
	var path := TransportCapability.path_for_http_port(policy.http_port)
	if not FileAccess.file_exists(path):
		return false
	_update_port_thread = Thread.new()
	if _update_port_thread.start(_find_update_ports.bind(policy, path, previous)) != OK:
		_update_port_thread = null
		return false
	return true


static func _find_update_ports(policy: Dictionary, path: String, previous: String) -> Dictionary:
	var peer := ServerLifecycleManager.probe_update_peer(policy.http_port, policy.ws_port, path, previous)
	if peer.is_empty():
		return {}
	var occupancy := PortResolver.windows_listener_snapshot() if OS.get_name() == "Windows" else {}
	return _select_peer_ports(policy, peer, previous, occupancy, ClientConfigurator.suggest_free_port)


static func _select_peer_ports(policy: Dictionary, peer: Dictionary, previous: String, occupancy: Dictionary, suggest: Callable) -> Dictionary:
	# A verified peer still owns the original ports even if no alternative is free.
	var result := {
		"policy": policy, "ports": {},
		"project": str(peer.get("editor_project", "")), "version": previous,
	}
	# Leave space for both searches. Otherwise suggest_free_port can clamp
	# both starting points to the same port near the top of the range.
	const SPAN := 1024
	var start := mini(maxi(policy.http_port, policy.ws_port) + 1, ClientConfigurator.MAX_PORT - 2 * SPAN + 1)
	var http := int(suggest.call(start, SPAN, occupancy))
	if http == 0 or http in [policy.http_port, policy.ws_port]:
		return result
	var ws := int(suggest.call(http + 1, SPAN, occupancy))
	if ws == 0 or ws in [http, policy.http_port, policy.ws_port]:
		return result
	result.ports = {"http_port": http, "ws_port": ws}
	return result


func _finish_update_port_check() -> void:
	var result: Dictionary = _update_port_thread.wait_to_finish()
	_update_port_thread = null
	_apply_update_port_check(result)


func _apply_update_port_check(result: Dictionary) -> void:
	if not result.is_empty():
		if result.policy != ClientConfigurator.capture_endpoint_policy():
			_activate_startup_endpoints()
			return
		if result.ports.is_empty():
			_present_endpoint_setup_failure(
				"Another editor is still running. Your AI apps kept their settings. Close an unused editor and try again."
			)
			return
		ClientConfigurator.session_ports = result.ports
		var peer := "Another editor" if str(result.project).is_empty() else str(result.project)
		_update_port_notice = "Updated. %s is still running." % peer
		print("MCP | Peer v%s kept port %d. This session uses port %d." % [
			result.version, result.policy.http_port, result.ports.http_port,
		])
	_update_port_checked = true
	_activate_startup_endpoints()


func _present_endpoint_setup_failure(error: String) -> void:
	_post_update_action = "retry_endpoints"
	_post_update_banner_active = false
	_lifecycle._block_without_effect("endpoint_setup_failed", error)
	if _dock != null:
		_dock.present_update_state({
			"install_in_flight": false,
			"button_text": "Retry endpoint setup",
			"status_text": "Client endpoint setup failed",
			"button_disabled": false,
			"label_text": error,
			"banner_visible": true,
			"post_update_action": "retry_endpoints",
		})


func _client_health_is_blocked() -> bool:
	return ServerStateScript.blocks_client_health(
		int(_lifecycle.get_status_dict().get("state", ServerStateScript.UNINITIALIZED))
	)


func _on_dock_client_action_requested(client_id: String, action: String) -> void:
	if _client_jobs == null:
		return
	if not _client_jobs.request_action(client_id, action) and _dock != null:
		_dock.present_client_work_snapshot(_client_jobs.snapshot())


func _on_dock_client_action_cancel_requested(client_id: String) -> void:
	if _client_jobs == null:
		return
	_client_jobs.cancel_pending_action(client_id)
	if _dock != null:
		_dock.present_client_work_snapshot(_client_jobs.snapshot())


func _on_dock_client_status_refresh_requested(client_ids: Array[String], force: bool) -> void:
	if _client_jobs == null:
		return
	_client_jobs.set_client_health_blocked(_client_health_is_blocked())
	_client_jobs.request_status_refresh(client_ids, force)


func _on_client_work_snapshot_changed(snapshot: Dictionary) -> void:
	if _dock != null:
		_dock.present_client_work_snapshot(snapshot)


func _on_client_status_refresh_completed(results: Dictionary) -> void:
	if _dock != null:
		_dock.present_client_status_refresh_results(results)
	## A deferred client the user fixed or removed by hand reads as
	## configured or absent; either way the update's note no longer applies.
	for client_id in results:
		var result: Variant = results[client_id]
		if not (result is Dictionary):
			continue
		var status := int((result as Dictionary).get("status", McpClient.Status.ERROR))
		if status == McpClient.Status.CONFIGURED or status == McpClient.Status.NOT_CONFIGURED:
			_drop_post_update_deferred(str(client_id))


func _on_mcp_client_status_completed(
	request_ids: Array[String], payload: Dictionary
) -> void:
	if _connection == null:
		return
	for request_id in request_ids:
		_connection.send_deferred_response(request_id, payload)


func _on_mcp_client_action_completed(request_id: String, payload: Dictionary) -> void:
	if _connection != null:
		_connection.send_deferred_response(request_id, payload)


func _on_client_action_completed(
	client_id: String, action: String, result: Dictionary, prewarm: Dictionary
) -> void:
	if _dock != null:
		_dock.present_client_action_result(client_id, action, result, prewarm)
	## Configure settles the entry; Remove takes it away, so nothing is left
	## for the update to have migrated.
	if action in ["configure", "remove"] and str(result.get("status", "")) == "ok":
		_drop_post_update_deferred(client_id)


## A client the update could not migrate is settled once the user's Configure
## succeeds; the banner stops naming it (and its "client setup needed" line).
func _drop_post_update_deferred(client_id: String) -> void:
	var kept := []
	for entry in _post_update_deferred:
		if not (entry is Dictionary and str(entry.get("id", "")) == client_id):
			kept.append(entry)
	if kept.size() == _post_update_deferred.size():
		return
	_post_update_deferred = kept
	if not _post_update_banner_active:
		return
	_present_post_update_complete(true)
	_refresh_post_update_banner()


## Returns an object with a `timeout` signal, or null outside the tree.
## Tests inject `banner_timer_factory` to drive the recheck.
func _schedule_banner_recheck(seconds: float) -> Variant:
	if banner_timer_factory.is_valid():
		return banner_timer_factory.call(seconds)
	if is_inside_tree():
		return get_tree().create_timer(seconds)
	return null


func _banner_now_msec() -> int:
	if banner_clock.is_valid():
		return int(banner_clock.call())
	return Time.get_ticks_msec()


func _editor_has_focus() -> bool:
	if banner_focus_probe.is_valid():
		return bool(banner_focus_probe.call())
	return DisplayServer.window_is_focused()


func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_FOCUS_IN:
		_on_editor_focus_in()


## The first focus after the banner appeared starts its readable minimum.
func _on_editor_focus_in() -> void:
	if not _post_update_banner_active or _post_update_banner_since_msec >= 0:
		return
	_post_update_banner_since_msec = _banner_now_msec()
	_refresh_post_update_banner()


func _recheck_post_update_banner() -> void:
	_post_update_banner_recheck_pending = false
	_refresh_post_update_banner()


## Withdraw the completion banner once nothing is left for the user to do:
## no deferred client, and the server is ready. A banner younger than the
## minimum is re-checked when that minimum has passed.
func _refresh_post_update_banner(snapshot: Dictionary = {}) -> void:
	if not _post_update_banner_active or _post_update_deferred.any(
		func(entry: Dictionary) -> bool: return not bool(entry.get("preserved", false))
	):
		return
	var blocked: bool = (
		bool(snapshot.get("connection_blocked", true))
		if not snapshot.is_empty()
		else (_lifecycle == null or _lifecycle.is_connection_blocked())
	)
	if blocked:
		return
	if _post_update_banner_since_msec < 0:
		return
	var age := _banner_now_msec() - _post_update_banner_since_msec
	if age < POST_UPDATE_BANNER_MIN_MSEC:
		if not _post_update_banner_recheck_pending:
			var timer: Variant = _schedule_banner_recheck(float(POST_UPDATE_BANNER_MIN_MSEC - age) / 1000.0)
			if timer != null:
				_post_update_banner_recheck_pending = true
				timer.timeout.connect(_recheck_post_update_banner, CONNECT_ONE_SHOT)
		return
	_post_update_banner_active = false
	if _dock != null:
		_dock.present_update_state({
			"status_text": "",
			"label_text": "",
			"banner_visible": false,
		})


func _on_client_action_timed_out(client_id: String, action: String, detail: String) -> void:
	if _dock != null:
		_dock.present_client_action_timeout(client_id, action, detail)


func _transport_snapshot_for_dock() -> Dictionary:
	if _connection == null:
		return {"connected": false, "server_version": "", "status": {}}
	return {
		"connected": _connection.is_connected,
		"server_version": _connection.server_version,
		"status": _connection.get_transport_status(),
	}


func _lifecycle_snapshot_for_dock() -> Dictionary:
	if _lifecycle == null:
		return {
			"state": ServerStateScript.UNINITIALIZED,
			"server_pid": -1,
			"resolved_ws_port": _resolved_ws_port,
			"can_restart_managed": false,
			"can_recover_incompatible": false,
			"normal_start_released": _normal_start_released,
		}
	var snapshot: Dictionary = _lifecycle.get_status_dict().duplicate(true)
	snapshot["server_pid"] = _lifecycle.get_server_pid()
	snapshot["resolved_ws_port"] = _resolved_ws_port
	snapshot["can_restart_managed"] = (
		_normal_start_released and _lifecycle.can_restart_managed_server()
	)
	snapshot["can_recover_incompatible"] = (
		_normal_start_released and bool(snapshot.get("can_recover_incompatible", false))
	)
	snapshot["normal_start_released"] = _normal_start_released
	if _post_update_retry_episode > 0 and int(snapshot.get("episode_id", 0)) == _post_update_retry_episode:
		var episode: Dictionary = _lifecycle.episode_snapshot()
		if str(episode.get("state", "")) == "BLOCKED" and str(episode.get("reason", "")) == "launch_gone" and str(episode.get("proof_pending_reason", "")) == "capability_pair":
			## Only the presentation changes; transport remains blocked until proof.
			snapshot["state"] = ServerStateScript.SPAWNING
			snapshot["handoff_retry_pending"] = true
	return snapshot


func _publish_dock_status_snapshots() -> void:
	if _dock == null:
		return
	_dock.present_transport_snapshot(_transport_snapshot_for_dock())
	_dock.present_lifecycle_snapshot(_lifecycle_snapshot_for_dock())


func _on_dock_status_snapshot_requested() -> void:
	_publish_dock_status_snapshots()


func _on_dock_live_server_probe_requested(port: int) -> void:
	if _dock != null:
		_dock.present_live_server_probe_result(
			ServerLifecycleManager.probe_live_server_status(
				port, ServerLifecycleManager.DEFAULT_PROBE_TIMEOUT_MS,
				str(_endpoint_policy.get("capability_path", ""))
			)
		)


func _on_dock_lifecycle_action_requested(action: int) -> void:
	if not _normal_start_released:
		if _dock != null:
			_dock.present_lifecycle_action_result(false)
		_publish_dock_status_snapshots()
		return
	var accepted := false
	match action:
		Dock.LifecycleAction.RECOVER_INCOMPATIBLE:
			var confirmed: Dictionary = (
				_dock.take_confirmed_replacement()
				if _dock != null and _dock.has_method("take_confirmed_replacement") else {}
			)
			accepted = bool(await recover_incompatible_server(true, "", confirmed))
		Dock.LifecycleAction.RESTART_SERVER:
			accepted = force_restart_server()
		Dock.LifecycleAction.START_WITH_FOUND_COMMAND:
			accepted = _lifecycle.start_with_found_command(ClientConfigurator.get_server_command())
	if _dock != null:
		_dock.present_lifecycle_action_result(accepted)
	_publish_dock_status_snapshots()


func _on_dock_uv_install_requested(install: bool) -> void:
	if _uv_installer == null:
		return
	if install:
		_uv_installer.start()
	else:
		_uv_installer.cancel(true)


func _on_uv_install_state_changed(state: Dictionary) -> void:
	if _dock != null:
		_dock.present_uv_install_state(state)


func _on_dock_dev_server_action_requested(action: int) -> void:
	if action != Dock.DevServerAction.STOP and not _normal_start_released:
		_publish_dock_status_snapshots()
		return
	match action:
		Dock.DevServerAction.START_OR_RESTART:
			if _telemetry != null:
				_telemetry.record_dev_server_toggle("start")
			restart_or_start_managed_server()
		Dock.DevServerAction.STOP:
			if _telemetry != null:
				_telemetry.record_dev_server_toggle("stop")
			stop_managed_server()
	_publish_dock_status_snapshots()


func _on_dock_mcp_logging_changed(enabled: bool) -> void:
	if _log_buffer != null:
		_log_buffer.detail_echo = enabled


func _on_dock_log_snapshot_requested(after_sequence: int) -> void:
	if _dock == null or _log_buffer == null:
		return
	var sequence: int = _log_buffer.total_logged()
	var reset: bool = sequence < after_sequence
	var count: int = sequence if reset else maxi(0, sequence - after_sequence)
	_dock.present_log_snapshot({
		"sequence": sequence,
		"reset": reset,
		"lines": _log_buffer.get_recent(count),
	})


func _on_dock_plugin_reload_requested(reason: String) -> void:
	Telemetry.record_pending_plugin_reload(reason)
	## The reload frees this plugin, so it must not run on one of this
	## instance's own frames: defer the static call itself, never a method of
	## this instance. A deferred method that reloads synchronously returns into
	## a freed script and takes the editor down (SIGBUS/SIGABRT after
	## "Bad address index").
	PluginReload.reload_enabled_plugin.call_deferred()


func _on_dock_settings_apply_requested(changes: Dictionary, reload: bool) -> void:
	if changes.get("auto_reconfigure_clients") == false and _client_jobs != null:
		_client_jobs.set_repair_allowed(false)
	var applied := ClientConfigurator.apply_endpoint_settings(changes.duplicate(true))
	if not bool(applied.get("ok", false)):
		push_error("MCP | refused settings change: %s" % str(applied.get("error", "invalid settings")))
		return
	## #913: the setting is persisted, so push any opt-out to the live server —
	## the reload below replaces this plugin, not a server it merely adopted.
	## Best-effort: the reload may cut the socket first, and the reconnect
	## re-asserts it from `Telemetry._on_connection_state_changed` anyway.
	if _telemetry != null:
		if changes.has("telemetry_enabled"):
			_telemetry.refresh_enabled()
		_telemetry.assert_opt_out()
	## Telemetry applies without a reload, so the launch policy Configure
	## writes from must carry the new value: the opt-out rides the attach
	## argv (`--disable-telemetry`). The resolved endpoints stay as they are.
	if changes.has("telemetry_enabled") and not reload and not _endpoint_policy.is_empty():
		var policy := _endpoint_policy.duplicate(true)
		policy["telemetry_enabled"] = McpSettings.telemetry_enabled()
		_set_endpoint_policy(policy)
		if _lifecycle != null:
			_lifecycle.set_telemetry_enabled(McpSettings.telemetry_enabled())
	if reload:
		_on_dock_plugin_reload_requested("endpoint_settings")


func _on_dock_update_requested() -> void:
	if _update_manager != null and _update_manager.has_install_candidate():
		var to_version: String = _update_manager.candidate_version()
		_update_manager.start_install(_preflight_update())
		if _update_manager.is_install_in_flight():
			_record_update_started(to_version)


## Count an update attempt while the connection is still up. The outcome is
## recorded after the restart, and an update that leaves the editor unable
## to connect never reports one; attempts minus outcomes is that gap.
func _record_update_started(to_version: String) -> void:
	if _telemetry != null:
		_telemetry.record_self_update(
			"started", ClientConfigurator.get_plugin_version(), to_version, ""
		)


func _on_update_check_completed(result: Dictionary) -> void:
	## A newer release owns the banner from here; never withdraw its offer.
	if not str(result.get("version", "")).is_empty():
		_post_update_banner_active = false
	if _dock != null:
		_dock.present_update_check(result)


func _on_update_install_state_changed(state: Dictionary) -> void:
	if not bool(state.get("install_in_flight", true)) and _client_jobs != null:
		_client_jobs.resume_after_quiesce()
	if not bool(state.get("install_in_flight", true)) and not _update_swapped:
		UpdateInstaller.release_lock()
	## Another install's banner owns the slot now; never withdraw it.
	_post_update_banner_active = false
	if _dock != null:
		_dock.present_update_state(state)


func _on_update_activation_requested(package: Dictionary) -> void:
	install_downloaded_update(package)


## Hold successful activation behind the client-migration barrier. Rollback
## resumes normally after recording its terminal outcome.
func _begin_startup_release() -> void:
	if str(_post_update_outcome.get("outcome", "")) != "success":
		if not _post_update_outcome.is_empty():
			_present_post_update_failure()
			UpdateInstaller.clear_pending()
		_fan_post_update_outcome()
		_release_normal_startup()
		return
	var started: Dictionary = _client_jobs.begin_post_update_repin(
		str(_post_update_outcome.get("from_version", "")),
		str(_post_update_outcome.get("to_version", "")),
		bool(_post_update_outcome.get(
			"replace_owned_mismatches",
			_post_update_outcome.get("manual_migration", false),
		)),
		preload("res://addons/godot_ai/utils/uv_resolution_policy.gd").previous_policy(_post_update_outcome),
	)
	if not bool(started.get("ok", false)):
		_present_post_update_barrier_failure(str(started.get("error", "Client migration could not start.")))
		return
	_post_update_action = ""
	_post_update_banner_active = false
	if _dock != null:
		_dock.present_update_state({
			"install_in_flight": true,
			"status_text": "Migrating client configuration…",
			"button_disabled": true,
			"label_text": "The server remains stopped until configured clients are repinned.",
			"banner_visible": true,
			"post_update_action": "",
		})


func _on_post_update_repin_completed(result: Dictionary) -> void:
	if str(_post_update_outcome.get("outcome", "")) != "success":
		return
	if not bool(result.get("ok", false)):
		_present_post_update_barrier_failure(str(result.get("error", "Client migration failed.")))
		return
	for client_id in result.get("foreign_ids", []):
		push_warning(
			"MCP | the %s entry named godot-ai launches something else; it was left unchanged. Use Configure in the dock to replace it."
			% str(client_id)
		)
	_post_update_deferred = []
	var on_other_port: Array[String] = []
	for entry in result.get("deferred", []):
		if entry is Dictionary:
			_post_update_deferred.append((entry as Dictionary).duplicate(true))
			if entry.has("other_port"):
				on_other_port.append("%s (%d)" % [str(entry.get("id", "")), int(entry.other_port)])
			if bool(entry.get("preserved", false)):
				continue
			push_warning(
				"MCP | %s was not migrated automatically because %s; it was left unchanged. Use Configure in the dock."
				% [str(entry.get("id", "")), str(entry.get("reason", ""))]
			)
	if not on_other_port.is_empty():
		print("MCP | left clients set to another port alone: %s; this editor uses port %d" % [
			", ".join(on_other_port), ClientConfigurator.http_port(),
		])
	## A click cannot prove that an external client restarted. The enforceable
	## boundary is the one we own: repin its configuration, mark the update
	## complete, then start and authenticate that server. A major upgrade can
	## select independent ports; old clients must reload the migrated config,
	## but cannot hold the new editor endpoint behind their existing leases.
	_finish_post_update()


func _present_post_update_barrier_failure(error: String) -> void:
	_post_update_action = "retry"
	_post_update_banner_active = false
	push_error("MCP | post-update client migration blocked startup: %s" % error)
	if _dock != null:
		_dock.present_update_state({
			"install_in_flight": false,
			"button_text": "Retry client migration",
			"status_text": "Installed — client migration failed",
			"button_disabled": false,
			"label_text": "Server startup is blocked: %s" % error,
			"banner_visible": true,
			"post_update_action": "retry",
		})


func _on_dock_post_update_action_requested(action: String) -> void:
	if action != _post_update_action:
		return
	if action == "retry_endpoints":
		_activate_startup_endpoints()
	elif action == "retry":
		_begin_startup_release()


func _finish_post_update() -> void:
	print("MCP | client migration completed")
	## The success marker stays as the durable record of the last update; the
	## next swap overwrites it and preflight only refuses swapped/repair states.
	## Recording the migration keeps later starts from repeating it.
	var recorded := UpdateInstaller.record_clients_migrated()
	if recorded != OK:
		push_warning("MCP | could not record client migration in the update marker: %s" % error_string(recorded))
	## In-editor updates retain old script graphs for undo. Keep their backing
	## files until a fresh editor process can safely prune older generations.
	if not get_tree().root.has_meta("godot_ai_retained_update_scripts"):
		UpdateInstaller.prune_backups(str(_post_update_outcome.get("from_version", "")))
	_adopt_post_update_identity(_post_update_outcome)
	_post_update_reprobes_left = POST_UPDATE_REPROBE_LIMIT
	_post_update_stale_reprobes_left = POST_UPDATE_STALE_REPROBE_LIMIT
	_post_update_replacements_left = POST_UPDATE_REPLACEMENT_LIMIT
	var to_version := str(_post_update_outcome.get("to_version", ""))
	if not _update_port_notice.is_empty():
		print("MCP | ", _update_port_notice)
	elif McpServerVersionCheck.attached_bridges_follow(_post_update_replaced_version, to_version):
		print("MCP | AI clients using v%s can reconnect to v%s; relaunch clients still using older versions" % [_post_update_replaced_version, to_version])
	else:
		print(
			"MCP | Refresh the Godot AI MCP connection and reload its configuration once to use v%s; relaunch the AI app if it cannot reload the configuration"
			% to_version
		)
	_present_post_update_complete()
	_fan_post_update_outcome()
	_release_normal_startup()


## What the update record says about the server this editor owned before
## the update: "" when it owned none, or when the record is from a plugin
## before 4.6.0, which did not say.
func _adopt_post_update_identity(outcome: Dictionary) -> void:
	_post_update_replaced_version = str(outcome.get("from_version", ""))
	_post_update_owned_instance_id = str(outcome.get("owned_server_instance_id", ""))


func _present_post_update_failure() -> void:
	var error := str(_post_update_outcome.get("error", ""))
	var to_version := str(_post_update_outcome.get("to_version", ""))
	push_error("MCP | update to %s failed; the previous version is live: %s" % [to_version, error])
	_post_update_banner_active = false
	if _dock != null:
		_dock.present_update_state({
			"install_in_flight": false,
			"status_text": "Update failed — previous version restored",
			"button_disabled": false,
			"label_text": error,
			"banner_visible": true,
			"post_update_action": "",
		})


## `refresh` re-renders the same banner (a deferred client was settled). It
## omits the install keys, which would re-arm or end the dock's
## "Finishing update" state that only the server's own progress decides.
func _present_post_update_complete(refresh := false) -> void:
	_post_update_action = ""
	if not _post_update_banner_active:
		_post_update_banner_active = true
		_post_update_banner_since_msec = _banner_now_msec() if _editor_has_focus() else -1
	if not _post_update_outcome.is_empty():
		_post_update_banner_versions = {
			"from_version": str(_post_update_outcome.get("from_version", "")),
			"to_version": str(_post_update_outcome.get("to_version", "")),
		}
	if _dock != null:
		var setup_needed := _post_update_deferred.any(
			func(entry: Dictionary) -> bool: return not bool(entry.get("preserved", false))
		)
		var state := {
			"status_text": "Installed — client setup needed" if setup_needed else "Godot AI installed",
			"button_disabled": true,
			"label_text": _post_update_complete_label(),
			"banner_visible": true,
			"post_update_action": "",
		}
		state["deferred_count"] = _post_update_deferred.size()
		if not setup_needed and not _post_update_deferred.is_empty():
			state["preserved_clients"] = true
		if not _update_port_notice.is_empty():
			state["status_text"] = _update_port_notice
			state["preserved_clients"] = true
		if not refresh:
			state["install_in_flight"] = false
			state["outcome"] = "success"
		_dock.present_update_state(state)


func _post_update_complete_label() -> String:
	var versions := _post_update_outcome if not _post_update_outcome.is_empty() else _post_update_banner_versions
	var to_version := str(versions.get("to_version", ""))
	var from_version := str(versions.get("from_version", ""))
	var text := (
		"AI clients already using v%s can reconnect to v%s without restarting. Refresh older MCP connections and reload their configuration; relaunch the AI app if needed." % [from_version, to_version]
		if McpServerVersionCheck.attached_bridges_follow(from_version, to_version)
		else "Refresh the Godot AI MCP connection and reload its configuration once to use v%s. If the AI app cannot reload its configuration, quit and relaunch it."
		% to_version
	)
	if not _update_port_notice.is_empty():
		text = "Your AI apps kept their settings. To switch one, open Clients & Tools and choose Use With This Editor."
	if _post_update_deferred.is_empty():
		return text
	## Clients sharing a reason are named together and the reason is said once:
	## an update that defers every client must not repeat one sentence per client.
	var reasons: Array[String] = []
	var other_port_reasons := {}
	var names_by_reason := {}
	for entry in _post_update_deferred:
		var client_id := str(entry.get("id", ""))
		var client := McpClientRegistry.get_by_id(client_id)
		var name: String = client.display_name if client != null else client_id
		var reason := str(entry.get("reason", "not migrated"))
		if not names_by_reason.has(reason):
			reasons.append(reason)
			names_by_reason[reason] = []
			if entry.has("other_port"):
				other_port_reasons[reason] = true
		names_by_reason[reason].append(name)
	var named: Array[String] = []
	var elsewhere: Array[String] = []
	for reason in reasons:
		var names: Array = names_by_reason[reason]
		## "its ..." describes one client; several share the reason without it.
		var shown := reason if names.size() == 1 else reason.trim_prefix("its ")
		(elsewhere if other_port_reasons.has(reason) else named).append("%s (%s)" % [", ".join(names), shown])
	if not _update_port_notice.is_empty():
		return text + " Unchanged: %s." % "; ".join(named)
	if not elsewhere.is_empty():
		text += " Left unchanged: %s. To use one with this editor, use the button on its row in Clients & Tools." % "; ".join(elsewhere)
	if named.is_empty():
		return text
	return text + " Not migrated: %s. Use Configure to replace them." % "; ".join(named)


## Sole release point for ordinary work and the server lifecycle. Keeping
## these effects together makes the post-update legal ordering reviewable.
func _release_normal_startup() -> void:
	if _normal_start_released:
		return
	_normal_start_released = true
	_client_jobs.set_client_health_blocked(_client_health_is_blocked())
	_client_jobs.activate()
	_update_manager.check_for_updates.call_deferred()
	_start_server()
	_startup_trace_phase("server_start")
	_log_buffer.log("plugin loaded")
	if _telemetry != null:
		_telemetry.record_dock_startup()
		_telemetry.flush_pending_plugin_reload()


## Fan one immutable terminal update outcome. It is held only in this
## instance's memory, never EditorSettings, and is cleared exactly once.
func _fan_post_update_outcome() -> void:
	if _post_update_outcome.is_empty():
		return
	var outcome := str(_post_update_outcome.get("outcome", ""))
	var status := "unknown"
	match outcome:
		"success":
			status = "success"
		"rolled_back":
			status = "failed_clean"
		"repair_required", "quarantined":
			status = "failed_mixed"
	var error := "" if outcome == "success" else str(_post_update_outcome.get("error", outcome.replace("_", " ")))
	var from_version := str(_post_update_outcome.get("from_version", ""))
	var to_version := str(_post_update_outcome.get("to_version", ""))
	if _telemetry != null and not bool(_post_update_outcome.get("manual_migration", false)):
		_telemetry.record_self_update(status, from_version, to_version, error)
	_post_update_outcome.clear()


func _block_update_startup(reason: String) -> void:
	_update_barrier_blocked = true
	push_error("MCP | update recovery blocked plugin startup: %s" % reason)
	_disable_after_update_barrier.call_deferred()


func _disable_after_update_barrier() -> void:
	## A live tree that neither matches its manifest nor has a backup to
	## restore must not run. Disable the shell so nothing is built from it;
	## the marker keeps the exact paths for manual recovery.
	if _update_barrier_blocked:
		print("MCP | disabling plugin after update barrier refusal")
		EditorInterface.set_plugin_enabled("res://addons/godot_ai/plugin.cfg", false)


func _exit_tree() -> void:
	if _unsupported_engine:
		return
	set_process(false)
	if _update_port_thread != null:
		_update_port_thread.wait_to_finish()
		_update_port_thread = null
	## Registered before the headless guard in _enter_tree, so it must be
	## removed before the headless early-return here too.
	if _export_plugin != null:
		remove_export_plugin(_export_plugin)
		_export_plugin = null

	if _headless_disabled:
		_headless_disabled = false
		## Ported from upstream PR #936 at
		## 537a490c865837bedb96042d10ee0fc74673cd99: `_lifecycle` is built in
		## _init(), before the headless guard in _enter_tree() runs, so it exists
		## even on this path — null it here too (full teardown below is skipped).
		_lifecycle = null
		return

	if _update_barrier_blocked:
		_update_barrier_blocked = false
		_lifecycle = null
		return

	if _uv_installer != null:
		_uv_installer.cancel()
		_uv_installer.queue_free()
		_uv_installer = null

	## Client work has plugin lifetime, independent of the Dock. Realize every
	## thread before either owner script can be reloaded or freed.
	if _client_jobs != null:
		_client_jobs.quiesce()

	if _custom_tool_registry != null:
		_custom_tool_registry.clear()
		_custom_tool_registry = null

	_custom_tool_service_locator = null

	## Outer-to-inner teardown. Dispatcher Callables hold RefCounted handlers
	## alive past the point where Godot reloads their class_name scripts — the
	## first post-reload call into a typed-array-holding handler (e.g.
	## McpGameLogBuffer._storage) then SIGSEGVs against a stale class descriptor.
	## See issue #46.

	# Stop inbound work first so _process can't enqueue new commands or
	# null-deref log_buffer on the next tick mid-teardown.
	if _connection:
		# A planned close emits the same signal as a lost socket. Keep the
		# lifecycle's authenticated transport for the attach lease check below.
		if _connection.connection_state_changed.is_connected(_on_connection_state_changed):
			_connection.connection_state_changed.disconnect(_on_connection_state_changed)
		_connection.teardown()

	if _vision_routing:
		_vision_routing.shutdown()
		_vision_routing = null
	# Transport is stopped and both worker owners have joined. Release the
	# ordinary plugin-lifetime graph; this is not the stronger hot script-swap
	# authorization (prepare_for_update_reload still requires clear()).
	if _dispatcher:
		_dispatcher.release_after_teardown()

	if _dock:
		_dock.release_editor_progress_dialog()
		remove_control_from_docks(_dock)
		_dock.queue_free()
		_dock = null
	if _update_manager:
		_update_manager.cancel_install()
		_update_manager.queue_free()
		_update_manager = null
	if _client_jobs:
		_client_jobs.queue_free()
		_client_jobs = null
	if _connection:
		_connection.queue_free()
		_connection = null
	if _debugger_plugin:
		remove_debugger_plugin(_debugger_plugin)
		_debugger_plugin = null

	## Detach the editor logger BEFORE nulling the buffer. After remove_logger
	## returns, Godot guarantees no further virtual calls — so the logger's
	## next access to `_buffer` (if any in flight) lands on a still-live
	## ref-counted buffer, not a freed one.
	_detach_editor_logger()

	if _scene_disk_state != null:
		scene_changed.disconnect(_scene_disk_state.on_scene_changed)
		scene_saved.disconnect(_scene_disk_state.on_scene_saved)
		scene_closed.disconnect(_scene_disk_state.on_scene_closed)
		_scene_disk_state = null

	_dispatcher = null
	_log_buffer = null
	_game_log_buffer = null
	_editor_log_buffer = null
	_surfaced_error_tracker = null

	## Teardown follows the immutable launch plan: keep-on-exit or an active
	## lease detaches; otherwise the exact owned-process grant is stopped.
	_lifecycle.teardown_for_editor_exit()
	_lifecycle = null
	print("MCP | plugin unloaded")


func _process(_delta: float) -> void:
	if _update_port_thread != null and not _update_port_thread.is_alive():
		_finish_update_port_check()
	if _client_jobs != null:
		_client_jobs.set_repair_allowed(
			_normal_start_released and _connection != null and _connection.is_connected
			and ClientConfigurator.session_ports.is_empty() and ClientConfigurator.auto_repair_enabled()
		)
	if _vision_routing != null:
		_vision_routing.poll_completed()
	if _telemetry != null:
		_telemetry.retry_pending_opt_out()


## Attach editor_logger.gd as a Godot logger so editor-process script
## errors (parse errors, @tool runtime errors, EditorPlugin errors,
## push_error/push_warning) flow into _editor_log_buffer for
## logs_read(source="editor").
##
## Limitation called out in the issue: parse errors fired *before* the
## plugin's _enter_tree (e.g. during the editor's initial filesystem
## scan, or for scripts that fail on first project open) happen before
## add_logger is called and are not captured. There's no public API to
## drain the editor's already-emitted error history; rescanning the
## file would re-emit them but at the cost of disrupting the user's
## editing state, so we accept the gap.
func _attach_editor_logger() -> void:
	_editor_logger = EditorLogger.new(_editor_log_buffer)
	OS.add_logger(_editor_logger)


func _detach_editor_logger() -> void:
	if _editor_logger != null:
		OS.remove_logger(_editor_logger)
	_editor_logger = null


## Register the game-side autoload on plugin enable. Runs the helper inside
## the game process so the editor-side debugger plugin can request
## framebuffer captures over EngineDebugger messages. Removed on
## _disable_plugin so disabling the plugin leaves project.godot clean.
func _enable_plugin() -> void:
	if _mcp_disabled_for_headless_launch():
		return
	_ensure_game_helper_autoload()


static func _mcp_disabled_for_headless_launch() -> bool:
	return _mcp_disabled_for_headless(
		OS.get_cmdline_args(),
		DisplayServer.get_name(),
		OS.get_environment("GODOT_AI_ALLOW_HEADLESS")
	)


static func _mcp_disabled_for_headless(args: PackedStringArray, display_name: String, allow_value: String) -> bool:
	if McpSettings.truthy(allow_value):
		return false
	return _args_request_headless(args) or display_name.to_lower() == "headless"


static func _args_request_headless(args: PackedStringArray) -> bool:
	for i in range(args.size()):
		var arg := args[i]
		if arg == "--headless":
			return true
		if arg == "--display-driver" and i + 1 < args.size() and args[i + 1] == "headless":
			return true
		if arg.begins_with("--display-driver=") and arg.get_slice("=", 1) == "headless":
			return true
	return false




func _disable_plugin() -> void:
	var key := "autoload/" + GAME_HELPER_AUTOLOAD_NAME
	if not ProjectSettings.has_setting(key):
		return
	ProjectSettings.clear(key)
	ProjectSettings.save()


func _ensure_game_helper_autoload() -> void:
	## Write the autoload directly to ProjectSettings and save immediately.
	## EditorPlugin.add_autoload_singleton only mutates in-memory settings —
	## the on-disk project.godot is only persisted when the editor saves
	## (e.g. on quit). CI spawns the game subprocess before any save fires,
	## so the child process never sees the autoload and the capture times
	## out. Mirror AutoloadHandler's pattern: set_setting + save().
	var key := "autoload/" + GAME_HELPER_AUTOLOAD_NAME
	var value := "*" + GAME_HELPER_AUTOLOAD_PATH  # "*" prefix = singleton
	if ProjectSettings.get_setting(key, "") == value:
		return  ## already registered with the right target
	ProjectSettings.set_setting(key, value)
	ProjectSettings.set_initial_value(key, "")
	ProjectSettings.set_as_basic(key, true)
	var err := ProjectSettings.save()
	if err != OK:
		push_warning("MCP: failed to save project.godot after registering %s autoload (error %d)"
			% [GAME_HELPER_AUTOLOAD_NAME, err])


func _startup_trace_begin() -> void:
	_startup_trace_enabled = ClientConfigurator.startup_trace_enabled()
	if not _startup_trace_enabled:
		return
	_startup_trace_start_ms = Time.get_ticks_msec()
	_startup_trace_last_ms = _startup_trace_start_ms
	_startup_trace_netsh_start_count = WindowsPortReservation.netsh_query_count()
	_startup_trace_counters.clear()
	for counter in STARTUP_TRACE_COUNTER_NAMES:
		_startup_trace_counters[counter] = 0
	print(
		"MCP startup trace | begin platform=%s http_port=%d ws_port=%d"
		% [
			OS.get_name(),
			ClientConfigurator.http_port(),
			ClientConfigurator.ws_port(),
		]
	)


func _startup_trace_count(counter: String, amount: int = 1) -> void:
	if not _startup_trace_enabled:
		return
	_startup_trace_mutex.lock()
	_startup_trace_counters[counter] = int(_startup_trace_counters.get(counter, 0)) + amount
	_startup_trace_mutex.unlock()


func _startup_trace_phase(name: String) -> void:
	if not _startup_trace_enabled:
		return
	var now := Time.get_ticks_msec()
	print(
		"MCP startup trace | phase=%s delta_ms=%d total_ms=%d"
		% [name, now - _startup_trace_last_ms, now - _startup_trace_start_ms]
	)
	_startup_trace_last_ms = now


## Call timings leave the coarse phase clock unchanged. A begin without an end
## identifies an unfinished synchronous call, not its underlying cause.
func _startup_trace_call_begin(name: String) -> int:
	if not _startup_trace_enabled:
		return 0
	var now := Time.get_ticks_msec()
	print("MCP startup trace | call=%s begin total_ms=%d" % [name, now - _startup_trace_start_ms])
	return now


func _startup_trace_call_end(name: String, started_ms: int) -> void:
	if not _startup_trace_enabled:
		return
	var now := Time.get_ticks_msec()
	print(
		"MCP startup trace | call=%s end elapsed_ms=%d total_ms=%d"
		% [name, now - started_ms, now - _startup_trace_start_ms]
	)


func _startup_trace_lookup(record: Dictionary) -> void:
	if _startup_trace_enabled:
		print("MCP startup trace | lookup=%s" % JSON.stringify(record))


func _startup_trace_finish(path: String) -> void:
	if not _startup_trace_enabled:
		return
	var now := Time.get_ticks_msec()
	## Same lock as _startup_trace_count — a worker probe may still be
	## bumping counters while this reads/writes the shared dictionary.
	_startup_trace_mutex.lock()
	_startup_trace_counters["netsh"] = (
		WindowsPortReservation.netsh_query_count() - _startup_trace_netsh_start_count
	)
	var counters_snapshot: Dictionary = _startup_trace_counters.duplicate()
	_startup_trace_mutex.unlock()
	print(
		"MCP startup trace | done path=%s total_ms=%d counters=%s"
		% [path, now - _startup_trace_start_ms, str(counters_snapshot)]
	)


func _start_server() -> void:
	if not _normal_start_released:
		push_error("MCP | server start refused before normal startup release")
		return
	_lifecycle.start_server()


func _capture_lifecycle_plan() -> Dictionary:
	var policy := _endpoint_policy.duplicate(true)
	var http_port := int(policy.get("http_port", ClientConfigurator.DEFAULT_HTTP_PORT))
	var worktree_src := ""
	var worktree_started := _startup_trace_call_begin("worktree_source")
	if ClientConfigurator.is_dev_checkout():
		worktree_src = ClientConfigurator.find_worktree_src_dir(
			ProjectSettings.globalize_path("res://")
		)
	_startup_trace_call_end("worktree_source", worktree_started)
	var expected_version := ClientConfigurator.get_plugin_version()
	var command_started := _startup_trace_call_begin("server_command")
	var lookup_trace := _startup_trace_lookup if _startup_trace_enabled else Callable()
	var server_command := ClientConfigurator.get_server_command(lookup_trace)
	_startup_trace_call_end("server_command", command_started)
	var pid_file := ProjectSettings.globalize_path(PortResolver.SERVER_PID_FILE)
	var startup_report := ProjectSettings.globalize_path(PortResolver.SERVER_STARTUP_REPORT)
	var reservation_started := _startup_trace_call_begin("http_port_reservation")
	var http_port_reserved := WindowsPortReservation.is_port_excluded(http_port)
	_startup_trace_call_end("http_port_reservation", reservation_started)
	return {
		"http_port": http_port,
		"capability_path": str(policy.get("capability_path", "")),
		"ws_port": int(policy.get("ws_port", ClientConfigurator.DEFAULT_WS_PORT)),
		"expected_version": expected_version,
		"server_command": server_command,
		"pid_file": pid_file,
		"startup_report": startup_report,
		"http_port_reserved": http_port_reserved,
		"excluded_domains": str(policy.get("excluded_domains", "")),
		"allow_hosts": str(policy.get("allow_hosts", "")),
		"keep_alive": bool(policy.get("keep_alive", false)),
		"worktree_src": worktree_src,
		"ambient_pythonpath": OS.get_environment("PYTHONPATH"),
		"disable_telemetry": not bool(policy.get("telemetry_enabled", true)),
		"automatic_effects": true,
		"defer_effects": true,
	}


static func _supports_godot_version(version_info: Dictionary) -> bool:
	var major := int(version_info.get("major", 0))
	var minor := int(version_info.get("minor", 0))
	return major == MIN_GODOT_MAJOR and minor >= MIN_GODOT_MINOR


func _on_lifecycle_snapshot_changed(snapshot: Dictionary) -> void:
	if int(snapshot.get("episode_id", 0)) != _post_update_retry_episode or str(snapshot.get("episode_state", "")) != "BLOCKED":
		_post_update_retry_episode = 0
	if _connection != null and bool(snapshot.get("connection_blocked", true)):
		_connection.connect_blocked = true
		_connection.connect_block_reason = str(snapshot.get("message", ""))
	_replace_leftover_server(snapshot)
	_refresh_post_update_banner(snapshot)
	_log_lifecycle_block(snapshot)
	_report_lifecycle_block(snapshot)
	if _client_jobs != null:
		_client_jobs.set_client_health_blocked(
			ServerStateScript.blocks_client_health(
				int(snapshot.get("state", ServerStateScript.UNINITIALIZED))
			)
		)
	_publish_dock_status_snapshots()


## Count a blocked server start in telemetry, once per distinct state and
## reason. Only fixed vocabulary leaves the editor: the state, the lifecycle
## reason, whether this is the start right after an update, and whether the
## plugin is already recovering on its own (replacing the server the update
## left behind, or re-probing a lost endpoint). The event waits in
## EditorSettings until an editor connects, because a blocked start usually
## has no server to send it through.
func _report_lifecycle_block(snapshot: Dictionary) -> void:
	if str(snapshot.get("episode_state", "")) != "BLOCKED":
		_last_reported_block_state = ""
		return
	var state_name := ServerStateScript.name_of(
		int(snapshot.get("state", ServerStateScript.UNINITIALIZED))
	)
	var reason := str(snapshot.get("reason", ""))
	var block_key := "%s/%s" % [state_name, reason]
	if block_key == _last_reported_block_state:
		return
	_last_reported_block_state = block_key
	var episode_id := int(snapshot.get("episode_id", 0))
	Telemetry.record_pending_server_start_blocked(state_name, {
		"reason": reason,
		## `_post_update_replaced_version` is set only once endpoint setup
		## succeeds; the outcome record covers a block before that.
		"after_update": (
			not _post_update_replaced_version.is_empty()
			or str(_post_update_outcome.get("outcome", "")) == "success"
		),
		"auto_recovery": (
			(episode_id > 0 and episode_id == _auto_recovery_episode)
			or bool(snapshot.get("recovery_pending", false))
		),
	})


## The dock shows why a server start blocked; the editor log should too, once
## per distinct reason, so a report from the field carries it.
func _log_lifecycle_block(snapshot: Dictionary) -> void:
	if str(snapshot.get("episode_state", "")) != "BLOCKED":
		_last_logged_block = ""
		return
	var message := str(snapshot.get("message", ""))
	if message.is_empty() or message == _last_logged_block:
		return
	_last_logged_block = message
	var retry_pending := bool(_lifecycle_snapshot_for_dock().get("handoff_retry_pending", false))
	print("MCP | %s: %s" % ["server handoff retry pending" if retry_pending else "server start blocked", message])


## An older godot-ai server left on our port (this editor's own pre-update
## server, one an editor left running for an attached AI client, or a backend
## an attach bridge spawned) is replaced instead of asking the user to. Any
## start may do this, not only the first one after an update: Godot can close
## before that start finishes, and an update installed by hand has none
## (#1467). `_update_may_replace` decides; any other conflict, including
## another editor's server, keeps the dock's explicit Restart Server authority.
func _replace_leftover_server(snapshot: Dictionary) -> void:
	if not bool(snapshot.get("connection_blocked", true)):
		## The update is over, and so is its proof of which server was ours:
		## from here on a server is replaced only if no other editor uses it.
		_post_update_replaced_version = ""
		_post_update_owned_instance_id = ""
		return
	if not bool(snapshot.get("can_recover_incompatible", false)):
		if _post_update_replaced_version.is_empty():
			return
		## Any other block right after an update is the bridge's backend in
		## flight: bound but not answering yet, or bound between our probe and
		## our launch so our server exited on bind. Probe again shortly, a
		## bounded number of times; the re-probe finds that backend answering
		## and takes the replacement path. Then the dock's Restart Server is
		## the remaining path.
		if str(snapshot.get("episode_state", "")) != "BLOCKED":
			return
		var episode_id := int(snapshot.get("episode_id", 0))
		if episode_id <= 0 or episode_id == _post_update_retry_episode:
			return
		if str(snapshot.get("blocked_hint", "")) == ServerLifecycleManager.STALE_PRE_V4_HINT:
			if _post_update_stale_reprobes_left <= 0:
				_auto_recovery_episode = 0
				return
			if _post_update_stale_reprobes_left == POST_UPDATE_STALE_REPROBE_LIMIT:
				print(
					"MCP | a pre-v4 godot-ai server holds port %d; waiting for it to exit once its AI client is relaunched"
					% int(snapshot.get("conflict_port", 0))
				)
			_post_update_stale_reprobes_left -= 1
			_post_update_retry_episode = episode_id
			_auto_recovery_episode = episode_id
			get_tree().create_timer(POST_UPDATE_STALE_REPROBE_SECONDS).timeout.connect(
				_reprobe_after_update.bind(episode_id), CONNECT_ONE_SHOT
			)
			return
		if _post_update_reprobes_left > 0:
			_post_update_reprobes_left -= 1
			_post_update_retry_episode = episode_id
			_auto_recovery_episode = episode_id
			get_tree().create_timer(1.0).timeout.connect(_reprobe_after_update.bind(episode_id), CONNECT_ONE_SHOT)
		else:
			_auto_recovery_episode = 0
		return
	var version := str(snapshot.get("conflict_version", ""))
	if not _update_may_replace(snapshot):
		## An episode can outlive a change of target: the server now on the
		## port is one the plugin will not replace, so it is no longer
		## recovering on its own.
		_auto_recovery_episode = 0
		var refusal := "%s:%s" % [version, str(snapshot.get("conflict_instance_id", ""))]
		if refusal != _post_update_refusal_logged:
			_post_update_refusal_logged = refusal
			print(
				"MCP | the v%s server on port %d %s; leaving it running (use Replace Server… in the dock, or another port)"
				% [
					version, int(snapshot.get("conflict_port", 0)),
					"may be serving another editor" if bool(snapshot.get("conflict_shared", false))
					else "was not started by this editor",
				]
			)
		return
	if _post_update_replacements_left <= 0:
		_auto_recovery_episode = 0
		return
	_post_update_replacements_left -= 1
	_auto_recovery_episode = int(snapshot.get("episode_id", 0))
	print(
		"MCP | replacing the v%s server left on port %d"
		% [version, int(snapshot.get("conflict_port", 0))]
	)
	## Name the server just judged, so the lifecycle replaces exactly that one.
	var judged := {
		"instance_id": str(snapshot.get("conflict_instance_id", "")),
		"version": version,
		"port": int(snapshot.get("conflict_port", 0)),
	}
	## Unless the record shows this editor owned the server on its port, the
	## server goes only if no other editor uses it. A record from a plugin
	## before 4.6.0 has no such field, which proves no ownership either.
	var only_if_unshared := _post_update_owned_instance_id.is_empty()
	if not _lifecycle.request_replacement(judged, only_if_unshared):
		push_warning(
			"MCP | could not replace the v%s server automatically; use Replace Server… in the dock"
			% version
		)


## The owned server's instance id if its process is still alive, is the same
## process, and still holds the port; "" otherwise, so a server that started
## on the port after the owned one died is never recorded as this editor's.
## The check runs on a worker; the editor keeps drawing while it waits.
func _proven_owned_instance_id() -> String:
	if _lifecycle == null or not _lifecycle.has_method("owned_identity_evidence"):
		return ""
	var evidence: Dictionary = _lifecycle.owned_identity_evidence()
	if evidence.is_empty():
		return ""
	var proven := [false]
	var task := WorkerThreadPool.add_task(func() -> void:
		proven[0] = ServerLifecycleManager.owned_identity_still_proven(evidence)
	)
	while is_inside_tree() and not WorkerThreadPool.is_task_completed(task):
		await get_tree().process_frame
	WorkerThreadPool.wait_for_task_completion(task)
	return str(evidence.get("instance_id", "")) if bool(proven[0]) else ""


## Only these servers are ours to replace without a click:
## - the exact server this editor owned when it started the update (its
##   instance id is in the update marker), whatever its owner_type says;
## - a backend an AI client's attach bridge started (owner_type "attach"), at
##   the version the update superseded or an older one of our major (a client
##   pinned further back). Unless the record shows this editor owned a server
##   before the update, that backend goes only when it reports no other editor
##   connected;
## - when this editor owned no server before the update, one an editor started
##   (owner_type "plugin"), under the same version and no-other-editor rules.
##   An editor that closes or reloads while an AI client is attached leaves
##   its server running and no longer owns it.
## On a start that follows no update the last two apply, to older servers only,
## with this editor's WebSocket port and tool exclusions.
## Another editor's server when this editor had its own, a hand-started one
## ("external"), one that does not say, and any newer server stay put: the
## dock's Restart Server, with its confirmation, decides there.
## owner_type is self-reported, so it only ever narrows this rule.
func _update_may_replace(snapshot: Dictionary) -> bool:
	if not ClientConfigurator.session_ports.is_empty():
		return false
	var conflict_version := str(snapshot.get("conflict_version", ""))
	if conflict_version.is_empty():
		return false
	var instance_id := str(snapshot.get("conflict_instance_id", ""))
	if not _post_update_owned_instance_id.is_empty() and instance_id == _post_update_owned_instance_id:
		return true
	var owner_type := str(snapshot.get("conflict_owner_type", ""))
	var left_running := (
		owner_type == "plugin" and _post_update_owned_instance_id.is_empty() and not instance_id.is_empty()
	)
	if owner_type != "attach" and not left_running:
		return false
	## An AI client's bridge or an editor started this backend. When this
	## editor only adopted it before the update, it may still serve other
	## editors, so the replacement worker asks it first (#1449). A refusal
	## comes back as a shared conflict and leaves the choice to the user.
	if bool(snapshot.get("conflict_shared", false)):
		return false
	if conflict_version == _post_update_replaced_version:
		return true
	## A leftover server is usually alive because a bridge uses it, whoever
	## started it, and a bridge accepts only a server with its own WebSocket
	## port and tool exclusions. If ours differ it would be cut off; with no
	## update to finish, the server can stay.
	if _post_update_replaced_version.is_empty() and (
		int(snapshot.get("conflict_ws_port", 0)) != _resolved_ws_port
		or snapshot.get("conflict_excluded_domains") != str(_endpoint_policy.get("excluded_domains", ""))
	):
		return false
	return McpServerVersionCheck.is_older_same_major(
		conflict_version, ClientConfigurator.get_plugin_version()
	)


func _reprobe_after_update(episode_id: int) -> void:
	if episode_id != _post_update_retry_episode:
		return
	_post_update_retry_episode = 0
	if _post_update_replaced_version.is_empty() or _lifecycle == null or not _normal_start_released:
		_publish_dock_status_snapshots()
		return
	var snapshot: Dictionary = _lifecycle.get_status_dict()
	if int(snapshot.get("episode_id", 0)) != episode_id or str(snapshot.get("episode_state", "")) != "BLOCKED":
		_publish_dock_status_snapshots()
		return
	_lifecycle.start_server()


func _on_lifecycle_transport_ready(ws_port: int, ws_capability: String) -> void:
	_set_resolved_ws_port(ws_port)
	if _client_jobs != null:
		_client_jobs.set_client_health_blocked(false)
		_client_jobs.request_status_refresh(ClientConfigurator.client_ids(), true)
	if _connection != null:
		_connection.authorize_transport(ws_port, ws_capability)
	_publish_dock_status_snapshots()


func _on_lifecycle_transport_cleared(reason: String) -> void:
	if _connection != null:
		_connection.revoke_transport(reason)
	_publish_dock_status_snapshots()


## Snapshot of the server-spawn outcome for the dock.
##
## `state` is one of the `McpServerState.*` int constants; the dock owns
## the UI copy per state via its own `_crash_body_for_state`. `exit_ms`
## is only meaningful for `CRASHED`.
func get_server_status() -> Dictionary:
	return _lifecycle.get_status_dict()


## Diagnostic accessor for the Dock. Positive means this lifecycle owns an
## exact process grant; adoption always reports -1 and cannot authorize stop.
func get_server_pid() -> int:
	return _lifecycle.get_server_pid()


func get_resolved_ws_port() -> int:
	return _resolved_ws_port


func _set_resolved_ws_port(port: int) -> void:
	var policy := _endpoint_policy.duplicate(true)
	if policy.is_empty():
		policy = ClientConfigurator.capture_endpoint_policy(port)
	policy["ws_port"] = port
	_set_endpoint_policy(policy)
	if _connection != null:
		_connection.ws_port = port


func _set_endpoint_policy(policy: Dictionary) -> void:
	_endpoint_policy = policy.duplicate(true)
	_resolved_ws_port = int(_endpoint_policy.get(
		"ws_port", ClientConfigurator.DEFAULT_WS_PORT
	))
	ClientConfigurator.capture_launch_context(_endpoint_policy)


func _resolve_ws_port(configured_port: int) -> int:
	return PortResolver.resolve_ws_port(
		configured_port,
		ClientConfigurator.MAX_PORT,
		_log_buffer,
	)


func prepare_for_update_reload() -> Dictionary:
	## Refuse while frame-yielding work is still live, before stopping any
	## owner. These probes are non-mutating; retry after the work completes.
	if _dispatcher != null:
		var handlers_ready: Dictionary = _dispatcher.quiesce_for_script_swap()
		if not bool(handlers_ready.get("ok", false)):
			return handlers_ready
	if _debugger_plugin != null:
		var debugger_ready: Dictionary = _debugger_plugin.quiesce_for_script_swap()
		if not bool(debugger_ready.get("ok", false)):
			return debugger_ready
	if _uv_installer != null:
		_uv_installer.cancel()
	## Stop the exact managed process only after the non-mutating probes.
	var lifecycle_quiesced: Dictionary = _lifecycle.prepare_for_update_reload()
	if not bool(lifecycle_quiesced.get("ok", false)):
		return lifecycle_quiesced
	if _vision_routing != null:
		_vision_routing.shutdown()
	if _dispatcher != null:
		var quiesced: Dictionary = _dispatcher.quiesce_for_script_swap()
		if not bool(quiesced.get("ok", false)):
			quiesced["reload_required"] = true
			return quiesced
		var cleared: Dictionary = _dispatcher.clear()
		if not bool(cleared.get("ok", false)):
			cleared["reload_required"] = true
			return cleared
	return {"ok": true}


## Refuse to start a download while an earlier update is unresolved or another
## live editor holds this project's update lock. The lock is taken here, before
## the download, and released by every failure path before the swap.
func _preflight_update() -> Dictionary:
	var pending: Dictionary = UpdateInstaller.read_pending()
	var status := str(pending.get("status", ""))
	if status == "swapped" or status == "repair_required":
		return {"ok": false, "error": "an earlier update is unresolved (%s)" % status, "download_root": ""}
	var pid := OS.get_process_id()
	var lock: Dictionary = UpdateInstaller.acquire_lock(pid, McpPortResolver.process_fingerprint(pid))
	if not bool(lock.get("ok", false)):
		return {"ok": false, "error": str(lock.get("error", "")), "download_root": ""}
	var download_root := ProjectSettings.globalize_path("user://godot_ai_update/download").trim_suffix("/")
	if DirAccess.dir_exists_absolute(download_root):
		_remove_tree(download_root)
	if DirAccess.make_dir_recursive_absolute(download_root) != OK:
		UpdateInstaller.release_lock()
		return {"ok": false, "error": "could not create the download directory", "download_root": ""}
	return {"ok": true, "error": "", "download_root": download_root}


static func _remove_tree(path: String) -> void:
	var dir := DirAccess.open(path)
	if dir == null:
		return
	dir.include_hidden = true
	for name in dir.get_directories():
		_remove_tree(path.path_join(name))
	for name in dir.get_files():
		DirAccess.remove_absolute(path.path_join(name))
	DirAccess.remove_absolute(path)


## Verify, stage, quiesce, then hand activation to an independent runner. Every check runs in this editor
## against the downloaded bytes; nothing outside the editor is executed. The
## live tree is touched only by the two renames inside `swap`, and only after
## the staged tree has been re-hashed against the signed manifest.
## Activation runs on the main thread: verification hashes the archive,
## staging extracts it, and the worker quiescence waits for threads. Each
## phase names itself in the dock and yields one frame first so the label
## repaints; without that the dock sat on "Downloading…" for seconds after
## the download had finished, looking frozen.
func install_downloaded_update(package: Dictionary) -> void:
	await _present_install_phase("Verifying signed update…")
	var manifest_bytes := FileAccess.get_file_as_bytes(str(package.get("manifest", "")))
	var signature := FileAccess.get_file_as_bytes(str(package.get("signature", "")))
	var verified: Dictionary = ReleaseVerifier.verify_manifest(
		manifest_bytes,
		signature,
		{
			"repository": str(package.get("repository", "")),
			"channel": str(package.get("channel", "")),
			"version": str(package.get("version", "")),
			"current_version": ClientConfigurator.get_plugin_version(),
		},
		UpdateManager.RELEASE_SIGNING_PUBLIC_KEY_PEM,
	)
	var manifest: Dictionary = verified.get("manifest", {})
	var checked: Dictionary = verified
	if bool(verified.get("ok", false)):
		checked = ReleaseVerifier.verify_archive(str(package.get("archive", "")), manifest)
	if not bool(checked.get("ok", false)):
		_fail_update("Update verification failed", "signed update refused: %s" % str(checked.get("error", "")))
		return
	await _present_install_phase("Staging the verified tree…")
	var staged: Dictionary = UpdateInstaller.stage(str(package.get("archive", "")), manifest)
	if not bool(staged.get("ok", false)):
		_fail_update("Update staging failed", "update staging refused: %s" % str(staged.get("error", "")))
		return
	if _update_manager != null:
		_update_manager.discard_downloads()
	await _present_install_phase("Waiting for client workers…")
	if _client_jobs != null:
		var jobs_quiesced: Dictionary = _client_jobs.quiesce(
			Time.get_ticks_msec() + ClientConfigurator.PREWARM_TIMEOUT_MS
		)
		if not bool(jobs_quiesced.get("ok", false)):
			UpdateInstaller.discard_stage()
			_fail_update("Update cancelled safely", "client workers refused update quiescence")
			return
	## Remember which server this editor owns before quiescing stops or
	## detaches it; the reloaded plugin replaces only that exact instance.
	## The id is recorded only if the process still proves it now.
	_pre_update_owned_instance_id = await _proven_owned_instance_id()
	var script_quiesced := prepare_for_update_reload()
	if not bool(script_quiesced.get("ok", false)):
		UpdateInstaller.discard_stage()
		_fail_update("Update cancelled safely", "command workers refused update quiescence")
		if bool(script_quiesced.get("reload_required", false)):
			_reload_plugin_after_failed_update()
		return
	_on_update_install_state_changed({
		"install_in_flight": true,
		"status_text": "Activating verified update…",
		"button_disabled": true,
	})
	var to_version := str(manifest.get("version", ""))
	var record := {
		"owned_server_instance_id": _pre_update_owned_instance_id,
		"from_version": ClientConfigurator.get_plugin_version(),
		"to_version": to_version,
		"manifest_sha256": ReleaseVerifier.sha256_bytes(manifest_bytes),
		"expected_tree_sha256": str(staged.get("tree_sha256", "")),
		"editor_nonce": Crypto.new().generate_random_bytes(16).hex_encode(),
		"replace_owned_mismatches": false,
	}
	## Compile an independent script with no resource path. Loading this as a
	## normal Script would let the filesystem scan replace our live runner.
	var runner_script := GDScript.new()
	runner_script.source_code = FileAccess.get_file_as_string(
		"res://addons/godot_ai/utils/update_activation_runner.gd"
	)
	if runner_script.source_code.is_empty() or runner_script.reload() != OK:
		UpdateInstaller.discard_stage()
		_fail_update("Update cancelled safely", "could not compile the independent activation runner")
		_reload_plugin_after_failed_update()
		return
	var runner = runner_script.new()
	get_tree().root.add_child(runner)
	if not runner.start({"stage_root": str(staged.get("stage_root", "")), "record": record}):
		var refusal_reason := str(runner.refusal_reason)
		runner.queue_free()
		UpdateInstaller.discard_stage()
		_fail_update("Update cancelled safely", refusal_reason)
		_reload_plugin_after_failed_update()
		return
	## The runner now owns the lock. Teardown's cancellation signal must not
	## release it before the deferred disable/drain/swap sequence completes.
	_update_swapped = true
	## Return: no frame of this plugin may be suspended across source replacement.



## Name the activation phase in the dock and let it repaint before the
## phase's main-thread work begins.
func _present_install_phase(status_text: String) -> void:
	_on_update_install_state_changed({
		"install_in_flight": true,
		"status_text": status_text,
		"button_disabled": true,
	})
	var tree := get_tree()
	if tree != null:
		await tree.process_frame


func _fail_update(status_text: String, error: String) -> void:
	if _update_manager != null:
		_update_manager.discard_downloads()
	push_error("MCP | %s" % error)
	_on_update_install_state_changed({
		"install_in_flight": false,
		"status_text": status_text,
		"button_disabled": false,
	})


func _reload_plugin_after_failed_update() -> void:
	## The signed prepared tree was aborted before mutation. Reconstruct the
	## unchanged old composition if any later quiescence step had already
	## stopped vision or released handler references. The reload frees this
	## plugin, so it must not run on one of this plugin's own frames: defer
	## the static call itself, not a method of this instance.
	PluginReload.reload_enabled_plugin.call_deferred()


func can_recover_incompatible_server() -> bool:
	return _normal_start_released and _lifecycle.can_recover_incompatible_server()


func recover_incompatible_server(
	_user_initiated: bool = true, _stale_version: String = "", confirmed := {}
) -> bool:
	## The Dock click is the sole source of replacement authority. The manager
	## binds, spends, and discards one authorization for this exact target,
	## and only if it is the server the user confirmed.
	if not _normal_start_released:
		return false
	return _lifecycle.request_replacement(confirmed)


## Managed restart uses the exact owned grant. An unowned incompatible server
## can only reach replacement through the separate explicit Dock intent.
func force_restart_server() -> bool:
	if not _normal_start_released:
		return false
	return _lifecycle.force_restart_server()


## Developer controls use the same lifecycle owner as ordinary startup. The
## plugin may restart only its exact process grant; a compatible external
## server is adopted for transport but remains the launcher's responsibility.
func restart_or_start_managed_server() -> bool:
	if not _normal_start_released:
		return false
	if has_managed_server():
		_lifecycle.force_restart_server()
		return true
	var port := ClientConfigurator.http_port()
	var occupied: bool
	if OS.get_name() == "Windows":
		var occupancy := PortResolver.windows_port_occupancy(port)
		if occupancy == PortResolver.PortOccupancy.UNKNOWN:
			_lifecycle.start_server()
			return true
		occupied = occupancy == PortResolver.PortOccupancy.OCCUPIED
	else:
		occupied = PortResolver.is_port_in_use(port)
	if occupied:
		push_warning(
			"MCP | refusing to restart the unowned server on port %d; stop it from its launcher"
			% port
		)
		return false
	_lifecycle.start_server()
	return true


func stop_managed_server() -> void:
	if has_managed_server():
		_lifecycle.stop_server()


func has_managed_server() -> bool:
	## Returns true if the plugin is currently managing a server process it spawned.
	return _lifecycle.has_managed_server()


func can_restart_managed_server() -> bool:
	## Restart needs an owned grant or a currently replaceable blocked target.
	return _normal_start_released and _lifecycle.can_restart_managed_server()


func _on_custom_tools_changed() -> void:
	if _connection == null:
		push_warning("MCP | connection isn't established")
		return
	var tool_list: Array[Dictionary] = []
	## Send all definitions plus their state: the server hides disabled tools
	## from fresh tools/list responses but retains a callable tombstone so a
	## client using a cached promoted name receives CUSTOM_TOOL_DISABLED.
	for spec in _custom_tool_registry.all():
		tool_list.append({
			"name": spec.name,
			"description": spec.description,
			"params_schema": spec.params_schema,
			"source": spec.source,
			"deferred": spec.deferred,
			"timeout_ms": spec.timeout_ms,
			"requires_writable": spec.requires_writable,
			"undoable": spec.undoable,
			"promoted": spec.promoted,
			"enabled": _custom_tool_registry.is_tool_enabled(spec.name)
		})
	_connection.send_event("custom_tools_changed", {"tools": tool_list})


## On (re)connect, replay the current custom-tool catalog so tools
## registered before the initial connection or during a disconnect
## window reach the server. send_event silently drops while
## _connected is false (connection.gd::_send_json), so without this
## replay those tools only surface on the next registry mutation.
func _on_connection_state_changed(is_open: bool) -> void:
	if not is_open and _client_jobs != null:
		_client_jobs.set_repair_allowed(false)
	if is_open:
		_lifecycle.transport_authenticated(_connection.server_version)
		if _custom_tool_registry != null:
			_on_custom_tools_changed()
	else:
		_lifecycle.transport_lost()
