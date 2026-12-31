## Plugin-side telemetry helper.
##
## Relays plugin-only events (dock startup, self-update outcome, plugin
## reload, dev-server toggle) to the Python MCP server via the existing
## `send_event("plugin_event", {...})` channel. The server's
## `transport/websocket.py` allowlists event names and forwards into the
## central telemetry pipeline — meaning opt-out, endpoint, customer_uuid
## and the bounded-queue worker stay in one place (Python), not
## duplicated in GDScript.
##
## Opt-out options priority:
##   1. `GODOT_AI_DISABLE_TELEMETRY` / `DISABLE_TELEMETRY` env vars —
##      checked first so CI / operators can force-disable without touching
##      EditorSettings.
##   2. The `godot_ai/telemetry_enabled` EditorSetting — set through the
##      MCP dock and persisted between sessions.
##
## When telemetry is disabled, events are never buffered or sent. Only a
## *truthy* env var force-disables; a falsey or absent env var falls through
## to the EditorSetting (which defaults to enabled). See McpSettings.telemetry_enabled.
##
## Buffering: events recorded before the WebSocket is connected go into
## a small bounded buffer and flush on the next `record_event` call once
## connected. The buffer is intentionally small (`_MAX_BUFFER`); plugin
## events are sparse, and a flood means something is misconfigured.

extends RefCounted

## Allowlist mirrored on the Python side in
## `src/godot_ai/transport/websocket.py::_PLUGIN_EVENT_NAMES`. Update
## both together.
const _ALLOWED_EVENTS := [
	"dock_startup",
	"plugin_reload",
	"self_update",
	"dev_server_toggle",
	"server_start_blocked",
]

## Runtime opt-out sent over the authenticated WebSocket (#913). Twinned
## with `transport/websocket.py::TELEMETRY_OPT_OUT_EVENT`. Outside
## `_ALLOWED_EVENTS` on purpose: that list gates events the server records,
## and this one tells it to stop.
const OPT_OUT_EVENT := "telemetry_opt_out"

const _MAX_BUFFER := 32

## EditorSetting key used to defer a ``plugin_reload`` event across the
## disable -> enable boundary. Callers that trigger plugin reload (the
## dock reload button, ``editor_reload_plugin`` MCP-tool path) write
## here *before* the disable kills the live WebSocket; the new
## plugin's ``_enter_tree`` flushes via ``flush_pending_plugin_reload``.
const PENDING_PLUGIN_RELOAD_KEY := "godot_ai/pending_plugin_reload_event"

## EditorSetting key that holds one ``server_start_blocked`` event until an
## editor connects. A blocked start usually means there is no server to send
## the event through, so it waits here, across editor restarts if needed.
const PENDING_SERVER_START_BLOCKED_KEY := "godot_ai/pending_server_start_blocked_event"

## The server states a blocked start can report, by ``McpServerState`` name.
## Anything else is sent as "other". Twinned with
## ``transport/websocket.py::_SERVER_START_BLOCKED_STATES``.
const SERVER_START_BLOCKED_STATES := [
	"incompatible",
	"crashed",
	"no_command",
	"port_excluded",
	"foreign_port",
	"unsupported_config",
]

## Why the lifecycle blocked, by ``ServerLifecycleManager`` reason. The state
## above groups many of these under "crashed", so the reason is what tells a
## reconnect from a failed launch. Anything else is sent as "other". Twinned
## with ``transport/websocket.py::_SERVER_START_BLOCKED_REASONS``.
const SERVER_START_BLOCKED_REASONS := [
	"capability_dir_unwritable",
	"effect_overlap",
	"endpoint_lost",
	"endpoint_setup_failed",
	"incompatible",
	"invalid_effect_result",
	"invalid_transport",
	"launch_failed",
	"launch_gone",
	"launch_unproven",
	"listener_tools_missing",
	"missing_effect_thread",
	"no_command",
	"not_configured",
	"occupied",
	"port_occupancy_unknown",
	"port_reserved",
	"process_authority_mismatch",
	"process_proof_failed",
	"proof_failed",
	"proof_timeout",
	"replacement_failed",
	"replacement_launch_exited",
	"replacement_launch_stalled",
	"replacement_target_changed",
	"replacement_unproven",
	"stale_startup_report",
	"stop_incomplete",
	"stop_refused",
	"unsupported_remote_access",
	"uv_outdated",
	"worker_start_failed",
	"ws_occupied",
	"ws_port_mismatch",
]

## How long a blocked start lasted before the editor connected, as a bucket.
## "later_session" means the time is not known: a different editor process
## sent the record than the one that wrote it (a restart, or another open
## editor reading the shared setting). Twinned with
## ``transport/websocket.py::_SERVER_START_BLOCKED_RESOLVED``.
const SERVER_START_BLOCKED_RESOLVED := [
	"under_5s",
	"under_30s",
	"under_5m",
	"over_5m",
	"later_session",
]


## Persist a ``plugin_reload`` event so the re-enabled plugin instance
## can emit it once its new WebSocket is up. Static so callers without
## a telemetry instance handle (e.g. ``editor_handler.reload_plugin``)
## can use it via the preloaded const alias.
static func record_pending_plugin_reload(source: String) -> void:
	var settings := EditorInterface.get_editor_settings()
	if settings == null:
		return
	settings.set_setting(
		PENDING_PLUGIN_RELOAD_KEY,
		JSON.stringify({"source": source, "success": true}),
	)


## Hold a ``server_start_blocked`` event until an editor connects. Only fixed
## vocabulary is kept: the state name, the lifecycle reason, and two flags
## (``after_update``, ``auto_recovery``). No port number, path or message. A
## later block replaces an earlier one, so at most one event is ever waiting.
## Writes nothing while telemetry is off.
##
## ``blocked_msec`` and ``pid`` stay on this machine. They let the flush say
## how long the block lasted, and only when the same editor process is still
## running.
static func record_pending_server_start_blocked(state_name: String, details: Dictionary = {}) -> void:
	if not McpSettings.telemetry_enabled():
		return
	var settings := EditorInterface.get_editor_settings()
	if settings == null:
		return
	var state := state_name if SERVER_START_BLOCKED_STATES.has(state_name) else "other"
	var reason := str(details.get("reason", ""))
	settings.set_setting(PENDING_SERVER_START_BLOCKED_KEY, JSON.stringify({
		"state": state,
		"reason": reason if SERVER_START_BLOCKED_REASONS.has(reason) else "other",
		"after_update": bool(details.get("after_update", false)),
		"auto_recovery": bool(details.get("auto_recovery", false)),
		"blocked_msec": Time.get_ticks_msec(),
		"pid": OS.get_process_id(),
	}))


## The bucket for a block recorded at ``blocked_msec`` by process ``pid`` and
## resolved at ``now_msec`` in process ``current_pid``. Tick counts restart
## with the editor, so a different process (or a count that runs backwards)
## reports "later_session" instead of a made-up duration.
static func blocked_start_resolved_bucket(blocked_msec: int, pid: int, now_msec: int, current_pid: int) -> String:
	if pid != current_pid or blocked_msec < 0 or now_msec < blocked_msec:
		return "later_session"
	var elapsed := now_msec - blocked_msec
	if elapsed < 5000:
		return "under_5s"
	if elapsed < 30000:
		return "under_30s"
	if elapsed < 300000:
		return "under_5m"
	return "over_5m"


## Read + clear an EditorSetting JSON-encoded event payload. Returns
## the parsed dict, or ``null`` if the key is absent / empty /
## malformed. Used by ``flush_pending_plugin_reload`` (below) and by
## ``plugin.gd::_flush_pending_self_update_telemetry``. Centralising
## the read-and-clear dance keeps both flush sites symmetric with the
## ``record_pending_*`` writers and prevents the "key gets stuck"
## class of bug if a future flush helper forgets the clear step.
static func _drain_editor_setting_dict(key: String):
	var settings := EditorInterface.get_editor_settings()
	if settings == null:
		return null
	if not settings.has_setting(key):
		return null
	var raw := str(settings.get_setting(key))
	settings.set_setting(key, "")
	if raw == "":
		return null
	var parsed = JSON.parse_string(raw)
	if typeof(parsed) != TYPE_DICTIONARY:
		return null
	return parsed

var _connection
var _disabled: bool = false
var _pending: Array = []  # of {name: String, data: Dictionary}
## An opt-out the socket refused (full outbound buffer). Nothing else resends
## it until a reconnect, so the plugin's frame tick retries it.
var _opt_out_pending := false
var _opt_out_retry_after_msec := 0
const _OPT_OUT_RETRY_MSEC := 500

func _init(connection) -> void:
	_connection = connection
	_disabled = not McpSettings.telemetry_enabled()
	## Subscribe to ``connection_state_changed`` so events buffered before
	## the WebSocket handshake (e.g. ``record_dock_startup`` from
	## ``plugin._enter_tree``) actually leave the editor. Without this,
	## the buffer only drained on the next ``record_event`` call — when
	## that call never came (the common single-session case), the very
	## events we cared about most sat in the queue forever.
	if _connection != null and _connection.has_signal("connection_state_changed"):
		_connection.connection_state_changed.connect(_on_connection_state_changed)


func record_event(name: String, data: Dictionary = {}) -> void:
	if _disabled:
		return
	if not _ALLOWED_EVENTS.has(name):
		## Drop silently — matches the server's behavior for unknown
		## names, and avoids editor yellow-bar noise from third-party
		## callers or stale event names mid-rollout.
		return
	if _connection != null and _connection.is_connected:
		_flush()
		_send_one(name, data)
		return
	## Pre-handshake: stash in a small bounded buffer. Drained on the
	## first ``connection_state_changed(true)`` after this point (see
	## ``_on_connection_state_changed``). Falling back to "drain on the
	## next record_event" is a footgun: the most useful plugin events
	## (``dock_startup``, pending ``self_update``) fire from
	## ``plugin._enter_tree`` before the handshake, and a single-session
	## editor may never emit a second event — so without the signal-
	## driven flush they sat buffered forever.
	if _pending.size() >= _MAX_BUFFER:
		_pending.pop_front()
	_pending.append({"name": name, "data": data})


func _on_connection_state_changed(is_open: bool) -> void:
	if is_open:
		## Before the flush: a server we adopted must hear our preference
		## before it records anything else on this session.
		assert_opt_out()
		flush_pending_server_start_blocked()
		_flush()


## Tell the connected server to stop sending telemetry, if this editor is
## opted out (#913). Spawn-time env injection only reaches a server the
## plugin started; this reaches one it adopted, over the same authenticated
## WebSocket every command uses. The server latches it — off until that
## process is replaced, never back on.
##
## Reads the setting live rather than the `_disabled` snapshot so the dock
## can call this the moment the user applies a change, before the plugin
## reload swaps this instance out. Returns whether anything was sent.
func assert_opt_out() -> bool:
	if McpSettings.telemetry_enabled():
		_opt_out_pending = false
		return false
	if _connection == null or not _connection.is_connected:
		## The next connect re-asserts it (`_on_connection_state_changed`).
		_opt_out_pending = false
		return false
	var sent := bool(_connection.send_event(OPT_OUT_EVENT, {}))
	_opt_out_pending = not sent
	return sent


## Resend an opt-out the socket refused, at most every half second, for as
## long as this editor stays opted out and connected.
func retry_pending_opt_out(now_msec: int = -1) -> bool:
	if not _opt_out_pending:
		return false
	var now := Time.get_ticks_msec() if now_msec < 0 else now_msec
	if now < _opt_out_retry_after_msec:
		return false
	_opt_out_retry_after_msec = now + _OPT_OUT_RETRY_MSEC
	return assert_opt_out()


func has_pending_opt_out() -> bool:
	return _opt_out_pending

## Re-reads the setting after the dock changes it without a reload, so
## editor events stop at once on an opt-out and resume on an opt-in. A
## server that latched an opt-out stays off until it is replaced.
func refresh_enabled() -> void:
	_disabled = not McpSettings.telemetry_enabled()
	if _disabled:
		_pending.clear()
		## A blocked start held from before the opt-out must not be sent if
		## the user opts back in before the next connect.
		_clear_pending_server_start_blocked()


func is_disabled() -> bool:
	return _disabled


func _flush() -> void:
	if _pending.is_empty():
		return
	var to_send := _pending.duplicate()
	_pending.clear()
	for entry in to_send:
		_send_one(entry["name"], entry["data"])

func _send_one(name: String, data: Dictionary) -> void:
	if _connection == null:
		return
	_connection.send_event("plugin_event", {"name": name, "data": data})

# --- convenience emitters --------------------------------------------------

func record_dock_startup(extra: Dictionary = {}) -> void:
	record_event("dock_startup", extra)

func record_self_update(
	status: String,
	from_version: String = "",
	to_version: String = "",
	error: String = "",
) -> void:
	var data := {"status": status}
	if from_version != "":
		data["from_version"] = from_version
	if to_version != "":
		data["to_version"] = to_version
	if error != "":
		data["error"] = error.substr(0, 200)
	record_event("self_update", data)

func record_dev_server_toggle(action: String) -> void:
	record_event("dev_server_toggle", {"action": action})


## Drain a pending ``plugin_reload`` event written by the previous
## instance before it disabled itself. Pending events are currently
## always success=true — ``record_pending_plugin_reload`` above is the
## only writer and hardcodes it (a reload that fails never reaches the
## flush anyway; there is no new instance to drain the key). The
## error/success parsing below stays tolerant for forward compat with
## a writer that records failures.
func flush_pending_plugin_reload() -> void:
	var parsed = _drain_editor_setting_dict(PENDING_PLUGIN_RELOAD_KEY)
	if parsed == null:
		return
	var data := {
		"success": bool(parsed.get("success", true)),
		"source": str(parsed.get("source", "unknown")),
	}
	var error := str(parsed.get("error", ""))
	if error != "":
		data["error"] = error.substr(0, 200)
	record_event("plugin_reload", data)


## Send the ``server_start_blocked`` event held by
## ``record_pending_server_start_blocked``, if there is one. While telemetry
## is off the held event is dropped, not kept for later. Otherwise the key is
## cleared only once the connection accepts the event, so a refused send (no
## connection, or a full outbound buffer) leaves it for the next connect.
func flush_pending_server_start_blocked() -> void:
	if _disabled:
		_clear_pending_server_start_blocked()
		return
	if _connection == null or not _connection.is_connected:
		return
	var settings := EditorInterface.get_editor_settings()
	if settings == null or not settings.has_setting(PENDING_SERVER_START_BLOCKED_KEY):
		return
	var raw := str(settings.get_setting(PENDING_SERVER_START_BLOCKED_KEY))
	if raw == "":
		return
	var parsed = JSON.parse_string(raw)
	if typeof(parsed) != TYPE_DICTIONARY:
		_clear_pending_server_start_blocked()
		return
	var state := str(parsed.get("state", "other"))
	var reason := str(parsed.get("reason", "other"))
	## A record written by an older plugin has no timing fields; -1 never
	## matches a real pid, so it reports "later_session".
	## The block ended at the first connected attempt. If that send is
	## refused, the bucket is kept with the record so a later flush does not
	## measure up to its own, later, time.
	var resolved := str(parsed.get("resolved", ""))
	if not SERVER_START_BLOCKED_RESOLVED.has(resolved):
		resolved = blocked_start_resolved_bucket(
			int(parsed.get("blocked_msec", -1)),
			int(parsed.get("pid", -1)),
			Time.get_ticks_msec(),
			OS.get_process_id(),
		)
	var accepted := bool(_connection.send_event("plugin_event", {
		"name": "server_start_blocked",
		"data": {
			"state": state if SERVER_START_BLOCKED_STATES.has(state) else "other",
			"reason": reason if SERVER_START_BLOCKED_REASONS.has(reason) else "other",
			"after_update": bool(parsed.get("after_update", false)),
			"auto_recovery": bool(parsed.get("auto_recovery", false)),
			"resolved": resolved,
		},
	}))
	if accepted:
		_clear_pending_server_start_blocked()
	elif not parsed.has("resolved"):
		parsed["resolved"] = resolved
		settings.set_setting(PENDING_SERVER_START_BLOCKED_KEY, JSON.stringify(parsed))


static func _clear_pending_server_start_blocked() -> void:
	var settings := EditorInterface.get_editor_settings()
	if settings != null and settings.has_setting(PENDING_SERVER_START_BLOCKED_KEY):
		settings.set_setting(PENDING_SERVER_START_BLOCKED_KEY, "")

# --- test seam -------------------------------------------------------------

## Inject a fake connection or force the disabled flag for unit tests
## that don't have a live WebSocket. Production code does not call this.
func _test_set_state(connection, disabled: bool) -> void:
	_connection = connection
	_disabled = disabled
	_pending.clear()

func _test_pending_count() -> int:
	return _pending.size()
