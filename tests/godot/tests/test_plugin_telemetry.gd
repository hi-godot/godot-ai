@tool
extends McpTestSuite

const Telemetry := preload("res://addons/godot_ai/telemetry.gd")
const PluginScript := preload("res://addons/godot_ai/plugin.gd")

## Tests for the plugin-side telemetry helper.
##
## The helper relays plugin-only events (dock_startup, self_update, …)
## through the existing `send_event("plugin_event", …)` channel. Behavior
## that matters for this layer:
## * Honor the opt-out flag (no buffering, no forwarding).
## * Drop events not in the allowlist.
## * Buffer pre-handshake events up to a bounded count, drop the oldest
##   on overflow, flush on the next emit once connected.

class StubConnection extends RefCounted:
	signal connection_state_changed(is_open: bool)

	var is_connected := false
	var sent: Array = []
	## False stands in for a full outbound buffer: the frame is dropped.
	var accepts := true

	func send_event(event_name: String, data: Dictionary = {}) -> bool:
		if not accepts:
			return false
		sent.append({"event": event_name, "data": data})
		return true

	func flip_connected(is_open: bool) -> void:
		is_connected = is_open
		connection_state_changed.emit(is_open)


const _TENV1 := "GODOT_AI_DISABLE_TELEMETRY"
const _TENV2 := "DISABLE_TELEMETRY"

var _saved_tenv1: Variant = null
var _saved_tenv2: Variant = null
var _saved_telemetry_setting: Variant = null


func suite_name() -> String:
	return "plugin_telemetry"


func suite_setup(_ctx: Dictionary) -> void:
	_saved_tenv1 = OS.get_environment(_TENV1) if OS.has_environment(_TENV1) else null
	_saved_tenv2 = OS.get_environment(_TENV2) if OS.has_environment(_TENV2) else null
	var es := EditorInterface.get_editor_settings()
	if es.has_setting(McpSettings.SETTING_TELEMETRY_ENABLED):
		_saved_telemetry_setting = es.get_setting(McpSettings.SETTING_TELEMETRY_ENABLED)


func suite_teardown() -> void:
	_restore_tenv(_TENV1, _saved_tenv1)
	_restore_tenv(_TENV2, _saved_tenv2)
	EditorInterface.get_editor_settings().set_setting(McpSettings.SETTING_TELEMETRY_ENABLED, _saved_telemetry_setting)
	EditorInterface.get_editor_settings().set_setting(Telemetry.PENDING_SERVER_START_BLOCKED_KEY, "")


func _restore_tenv(name: String, saved: Variant) -> void:
	if saved == null:
		OS.unset_environment(name)
	else:
		OS.set_environment(name, str(saved))


func _clear_telemetry_env_vars() -> void:
	OS.unset_environment(_TENV1)
	OS.unset_environment(_TENV2)


## Frames the telemetry pipeline actually recorded, ignoring the opt-out
## control frame that rides the same connection.
func _plugin_event_count(conn) -> int:
	var count := 0
	for entry in conn.sent:
		if str(entry.get("event", "")) == "plugin_event":
			count += 1
	return count


# ----- opt-out -----

func test_disabled_when_editor_setting_is_false() -> void:
	## Regression guard for the UI opt-out / plugin-reload race:
	## _inject_telemetry_env unsets GODOT_AI_DISABLE_TELEMETRY right after
	## OS.create_process, so the new plugin instance's Telemetry constructor
	## must fall back to the persisted EditorSetting instead of re-enabling.
	_clear_telemetry_env_vars()
	EditorInterface.get_editor_settings().set_setting(
		McpSettings.SETTING_TELEMETRY_ENABLED, false
	)
	var conn := StubConnection.new()
	var t := Telemetry.new(conn)
	var is_disabled := t._disabled
	assert_true(is_disabled,
		"telemetry must be disabled when EditorSetting is false and no env var is set")


func test_enabled_when_editor_setting_is_true() -> void:
	_clear_telemetry_env_vars()
	EditorInterface.get_editor_settings().set_setting(
		McpSettings.SETTING_TELEMETRY_ENABLED, true
	)
	var conn := StubConnection.new()
	var t := Telemetry.new(conn)
	var is_disabled := t._disabled
	assert_false(is_disabled,
		"telemetry must be enabled when EditorSetting is true and no env var is set")


func test_disabled_drops_event_without_send() -> void:
	var conn := StubConnection.new()
	conn.is_connected = true
	var t := Telemetry.new(conn)
	t._test_set_state(conn, true)  # force disabled

	t.record_dock_startup()
	assert_eq(conn.sent.size(), 0, "Disabled telemetry must not call send_event")
	assert_eq(t._test_pending_count(), 0, "Disabled telemetry must not buffer")


# ----- allowlist -----

func test_unknown_event_is_dropped() -> void:
	var conn := StubConnection.new()
	conn.is_connected = true
	var t := Telemetry.new(conn)
	t._test_set_state(conn, false)

	t.record_event("not_in_allowlist", {})
	assert_eq(conn.sent.size(), 0, "Unknown event names must not reach the wire")


func test_dock_startup_forwards_when_connected() -> void:
	var conn := StubConnection.new()
	conn.is_connected = true
	var t := Telemetry.new(conn)
	t._test_set_state(conn, false)

	t.record_dock_startup({"developer_mode": true})
	assert_eq(conn.sent.size(), 1, "Should send exactly one event")
	var payload: Dictionary = conn.sent[0]
	assert_eq(payload["event"], "plugin_event")
	assert_eq(payload["data"]["name"], "dock_startup")
	assert_eq(payload["data"]["data"]["developer_mode"], true)


# ----- buffering across handshake -----

func test_buffers_when_disconnected_and_flushes_on_next_emit() -> void:
	var conn := StubConnection.new()
	conn.is_connected = false
	var t := Telemetry.new(conn)
	t._test_set_state(conn, false)

	t.record_dock_startup()
	assert_eq(conn.sent.size(), 0, "Pre-connect emits should not call send_event yet")
	assert_eq(t._test_pending_count(), 1)

	## Connect comes up; next emit flushes the queued ones plus the new one.
	conn.is_connected = true
	t.record_self_update("success")
	assert_eq(t._test_pending_count(), 0, "Buffer should drain on flush")
	assert_eq(conn.sent.size(), 2, "Buffered event plus the new one must both flush")


func test_record_dev_server_toggle_emits_event() -> void:
	## dev_server_toggle is synchronous (no plugin reload involved), so
	## it should ship straight through to the WebSocket — no buffering.
	var conn := StubConnection.new()
	conn.is_connected = true
	var t := Telemetry.new(conn)
	t._test_set_state(conn, false)

	t.record_dev_server_toggle("start")
	t.record_dev_server_toggle("stop")

	assert_eq(conn.sent.size(), 2, "Both toggles should ship")
	assert_eq(conn.sent[0]["data"]["name"], "dev_server_toggle")
	assert_eq(conn.sent[0]["data"]["data"]["action"], "start")
	assert_eq(conn.sent[1]["data"]["data"]["action"], "stop")


func test_buffered_events_flush_when_connection_signal_fires() -> void:
	## Regression: ``record_dock_startup`` runs from ``plugin._enter_tree``
	## *before* the WebSocket reaches OPEN. Without subscribing to
	## ``connection_state_changed`` the buffer would never drain in
	## single-session installs that never emit a second plugin event.
	var conn := StubConnection.new()
	conn.is_connected = false
	var t := Telemetry.new(conn)
	## NOTE: not using _test_set_state because we want the constructor
	## path (which wires up the signal subscription) to run as in prod.
	t._disabled = false  # bypass env opt-out for the test

	t.record_dock_startup()
	t.record_self_update("success")
	assert_eq(conn.sent.size(), 0, "Both events should be buffered pre-connect")
	assert_eq(t._test_pending_count(), 2)

	## Simulate the WebSocket flipping to OPEN — this is what
	## ``Connection._process`` does in production.
	conn.flip_connected(true)

	assert_eq(t._test_pending_count(), 0, "Buffer must drain on connection_state_changed(true)")
	## Count plugin_event frames rather than everything on the wire: the same
	## signal also asserts a telemetry opt-out when this editor is opted out
	## (#913), which CI always is via GODOT_AI_DISABLE_TELEMETRY. That frame
	## is not a buffered record and must not be counted as one.
	assert_eq(_plugin_event_count(conn), 2,
		"Both buffered events should ship without a third record_event call")


func test_buffer_drops_oldest_at_cap() -> void:
	var conn := StubConnection.new()
	conn.is_connected = false
	var t := Telemetry.new(conn)
	t._test_set_state(conn, false)

	## Push well past the cap; only the cap should remain.
	for i in range(Telemetry._MAX_BUFFER + 5):
		t.record_event("dock_startup", {"i": i})

	assert_eq(t._test_pending_count(), Telemetry._MAX_BUFFER,
		"Buffer must clamp at _MAX_BUFFER and silently drop overflow")


# ----- runtime opt-out to an adopted server (#913) -----

func test_opt_out_is_asserted_on_connect_when_editor_is_opted_out() -> void:
	## #913: a server this plugin adopted never saw the opt-out env var, and
	## the editor cannot write another process's environment. The handshake
	## is where we tell it, over the authenticated WebSocket.
	_clear_telemetry_env_vars()
	EditorInterface.get_editor_settings().set_setting(
		McpSettings.SETTING_TELEMETRY_ENABLED, false
	)
	var conn := StubConnection.new()
	conn.is_connected = false
	var t := Telemetry.new(conn)
	assert_true(t._disabled, "precondition: this editor is opted out")

	conn.flip_connected(true)

	assert_eq(conn.sent.size(), 1, "Opting out must reach the server on connect")
	var payload: Dictionary = conn.sent[0]
	assert_eq(payload["event"], Telemetry.OPT_OUT_EVENT)
	assert_eq(payload["data"], {},
		"The opt-out carries no payload — there is no field to re-enable with")


func test_opt_out_is_not_sent_when_telemetry_is_enabled() -> void:
	## Opt-out-only: an editor with telemetry on says nothing, so it cannot
	## re-enable a server another editor already opted out.
	_clear_telemetry_env_vars()
	EditorInterface.get_editor_settings().set_setting(
		McpSettings.SETTING_TELEMETRY_ENABLED, true
	)
	var conn := StubConnection.new()
	conn.is_connected = true
	var t := Telemetry.new(conn)

	var sent := t.assert_opt_out()

	assert_false(sent, "assert_opt_out must report that it sent nothing")
	assert_eq(conn.sent.size(), 0, "An enabled editor must put nothing on the wire")


func test_opt_out_reads_the_setting_live_not_the_disabled_snapshot() -> void:
	## The dock applies the checkbox and then asks us to push it, before the
	## reload swaps this instance out. `_disabled` still says "enabled", so
	## reading it would drop the opt-out the user just asked for.
	_clear_telemetry_env_vars()
	EditorInterface.get_editor_settings().set_setting(
		McpSettings.SETTING_TELEMETRY_ENABLED, true
	)
	var conn := StubConnection.new()
	conn.is_connected = true
	var t := Telemetry.new(conn)
	assert_false(t._disabled, "precondition: constructed while telemetry was on")

	EditorInterface.get_editor_settings().set_setting(
		McpSettings.SETTING_TELEMETRY_ENABLED, false
	)
	var sent := t.assert_opt_out()

	assert_true(sent, "the freshly applied opt-out must ship")
	assert_eq(conn.sent.size(), 1)
	assert_eq(conn.sent[0]["event"], Telemetry.OPT_OUT_EVENT)


func test_a_refused_opt_out_is_retried_until_it_ships() -> void:
	## CodeRabbit #1373: the switch applies without a reload, so no
	## reconnect re-asserts an opt-out the socket refused.
	_clear_telemetry_env_vars()
	EditorInterface.get_editor_settings().set_setting(
		McpSettings.SETTING_TELEMETRY_ENABLED, false
	)
	var conn := StubConnection.new()
	conn.is_connected = true
	conn.accepts = false
	var t := Telemetry.new(conn)

	assert_false(t.assert_opt_out(), "a full buffer drops the frame")
	assert_true(t.has_pending_opt_out())
	assert_false(t.retry_pending_opt_out(1000), "still refused")
	conn.accepts = true
	assert_false(t.retry_pending_opt_out(1200), "retries are spaced out")
	assert_true(t.retry_pending_opt_out(1500), "the retry ships once the socket accepts it")
	assert_false(t.has_pending_opt_out())
	assert_eq(conn.sent.size(), 1)
	assert_eq(conn.sent[0]["event"], Telemetry.OPT_OUT_EVENT)


func test_a_pending_opt_out_is_dropped_after_opting_back_in() -> void:
	_clear_telemetry_env_vars()
	EditorInterface.get_editor_settings().set_setting(
		McpSettings.SETTING_TELEMETRY_ENABLED, false
	)
	var conn := StubConnection.new()
	conn.is_connected = true
	conn.accepts = false
	var t := Telemetry.new(conn)
	t.assert_opt_out()
	EditorInterface.get_editor_settings().set_setting(
		McpSettings.SETTING_TELEMETRY_ENABLED, true
	)
	conn.accepts = true
	assert_false(t.retry_pending_opt_out(5000), "an opted-in editor sends no opt-out")
	assert_false(t.has_pending_opt_out())
	assert_eq(conn.sent.size(), 0)


func test_opt_out_is_not_buffered_when_disconnected() -> void:
	## Re-asserted on every connect, so buffering it would only stack
	## duplicates for a server already due to be told at handshake.
	_clear_telemetry_env_vars()
	EditorInterface.get_editor_settings().set_setting(
		McpSettings.SETTING_TELEMETRY_ENABLED, false
	)
	var conn := StubConnection.new()
	conn.is_connected = false
	var t := Telemetry.new(conn)

	var sent := t.assert_opt_out()

	assert_false(sent, "nothing to send while the socket is down")
	assert_eq(conn.sent.size(), 0)
	assert_eq(t._test_pending_count(), 0, "the opt-out must not enter the record buffer")


func test_opt_out_is_outside_the_recorded_event_allowlist() -> void:
	## It tells the server to stop recording; it is not itself a record.
	assert_eq(Telemetry.OPT_OUT_EVENT, "telemetry_opt_out")
	assert_false(Telemetry._ALLOWED_EVENTS.has(Telemetry.OPT_OUT_EVENT),
		"the opt-out must never be forwarded into the telemetry pipeline")


# --- server_start_blocked --------------------------------------------------

func _clear_pending_block() -> void:
	EditorInterface.get_editor_settings().set_setting(
		Telemetry.PENDING_SERVER_START_BLOCKED_KEY, ""
	)


func _enable_telemetry_setting() -> void:
	_clear_telemetry_env_vars()
	EditorInterface.get_editor_settings().set_setting(
		McpSettings.SETTING_TELEMETRY_ENABLED, true
	)


func test_blocked_start_waits_then_ships_on_connect() -> void:
	## A blocked start has no server to report through, so the event waits in
	## EditorSettings and leaves when a connection opens.
	_enable_telemetry_setting()
	_clear_pending_block()
	var conn := StubConnection.new()
	conn.is_connected = false
	var t := Telemetry.new(conn)
	t._test_set_state(conn, false)

	Telemetry.record_pending_server_start_blocked("foreign_port")
	assert_eq(conn.sent.size(), 0, "nothing is sent while the start is blocked")

	conn.is_connected = true
	t._on_connection_state_changed(true)

	assert_eq(conn.sent.size(), 1, "the held event ships on connect")
	assert_eq(conn.sent[0]["data"]["name"], "server_start_blocked")
	assert_eq(conn.sent[0]["data"]["data"], {
		"state": "foreign_port",
		"reason": "other",
		"after_update": false,
		"auto_recovery": false,
		"resolved": "under_5s",
	}, "only fixed vocabulary and flags are sent")
	t._on_connection_state_changed(true)
	assert_eq(conn.sent.size(), 1, "the key is cleared, so it is sent once")


func test_blocked_start_keeps_only_the_latest_state() -> void:
	_enable_telemetry_setting()
	_clear_pending_block()
	var conn := StubConnection.new()
	conn.is_connected = true
	var t := Telemetry.new(conn)
	t._test_set_state(conn, false)

	Telemetry.record_pending_server_start_blocked("crashed")
	Telemetry.record_pending_server_start_blocked("port_excluded")
	t.flush_pending_server_start_blocked()

	assert_eq(conn.sent.size(), 1, "at most one event is ever waiting")
	assert_eq(conn.sent[0]["data"]["data"]["state"], "port_excluded")


func test_blocked_start_carries_reason_and_recovery_flags() -> void:
	## #1435: "crashed" groups many causes, and an update handoff the plugin
	## resolves itself must be told apart from a block that needed the user.
	_enable_telemetry_setting()
	_clear_pending_block()
	var conn := StubConnection.new()
	conn.is_connected = true
	var t := Telemetry.new(conn)
	t._test_set_state(conn, false)

	Telemetry.record_pending_server_start_blocked("incompatible", {
		"reason": "incompatible",
		"after_update": true,
		"auto_recovery": true,
		"message": "Port 8642 is in use",
		"conflict_port": 8642,
	})
	t.flush_pending_server_start_blocked()

	assert_eq(conn.sent[0]["data"]["data"], {
		"state": "incompatible",
		"reason": "incompatible",
		"after_update": true,
		"auto_recovery": true,
		"resolved": "under_5s",
	}, "extra detail keys never reach the event")


func test_plugin_marks_an_update_handoff_as_automatic_recovery() -> void:
	## #1435: after an update the plugin replaces its own old server without a
	## click. That block is recorded as recovering on its own; the same state
	## with no recovery under way is not.
	_enable_telemetry_setting()
	_clear_pending_block()
	var plugin := PluginScript.new()
	var settings := EditorInterface.get_editor_settings()
	var blocked := {
		"episode_state": "BLOCKED", "episode_id": 7,
		"state": McpServerState.INCOMPATIBLE, "reason": "incompatible",
	}

	plugin._post_update_replaced_version = "4.6.1"
	plugin._auto_recovery_episode = 7
	plugin._report_lifecycle_block(blocked)
	var handoff: Dictionary = JSON.parse_string(str(settings.get_setting(Telemetry.PENDING_SERVER_START_BLOCKED_KEY)))
	assert_eq(handoff["state"], "incompatible")
	assert_eq(handoff["reason"], "incompatible")
	assert_true(handoff["after_update"])
	assert_true(handoff["auto_recovery"])

	## Leaving BLOCKED re-arms the report; a later block on another episode,
	## with no update and no recovery, needs the user.
	plugin._report_lifecycle_block({"episode_state": "READY"})
	plugin._post_update_replaced_version = ""
	plugin._report_lifecycle_block(blocked.merged({"episode_id": 8}, true))
	var manual: Dictionary = JSON.parse_string(str(settings.get_setting(Telemetry.PENDING_SERVER_START_BLOCKED_KEY)))
	assert_false(manual["after_update"])
	assert_false(manual["auto_recovery"])

	## A lost connection the lifecycle is re-probing is also automatic, and
	## its reason tells it apart from the other causes under "crashed".
	plugin._report_lifecycle_block({"episode_state": "READY"})
	plugin._report_lifecycle_block({
		"episode_state": "BLOCKED", "episode_id": 9, "state": McpServerState.CRASHED,
		"reason": "endpoint_lost", "recovery_pending": true,
	})
	var lost: Dictionary = JSON.parse_string(str(settings.get_setting(Telemetry.PENDING_SERVER_START_BLOCKED_KEY)))
	assert_eq(lost["state"], "crashed")
	assert_eq(lost["reason"], "endpoint_lost")
	assert_true(lost["auto_recovery"])
	plugin.free()
	_clear_pending_block()


func test_plugin_marks_a_block_before_endpoint_setup_as_after_update() -> void:
	## The replaced-version marker is set only once endpoint setup succeeds.
	## A block before that is still the first start after an update.
	_enable_telemetry_setting()
	_clear_pending_block()
	var plugin := PluginScript.new()
	var settings := EditorInterface.get_editor_settings()
	plugin._post_update_outcome = {"outcome": "success", "from_version": "4.6.1", "to_version": "4.6.2"}

	plugin._report_lifecycle_block({
		"episode_state": "BLOCKED", "episode_id": 2, "state": McpServerState.CRASHED,
		"reason": "endpoint_setup_failed",
	})
	var record: Dictionary = JSON.parse_string(str(settings.get_setting(Telemetry.PENDING_SERVER_START_BLOCKED_KEY)))

	assert_eq(record["reason"], "endpoint_setup_failed")
	assert_true(record["after_update"])
	assert_false(record["auto_recovery"])
	plugin.free()
	_clear_pending_block()


func test_blocked_start_keeps_its_bucket_when_the_first_send_is_refused() -> void:
	## The block ended when the editor first connected. A refused send must
	## not let a later flush measure up to its own time.
	_enable_telemetry_setting()
	_clear_pending_block()
	var conn := StubConnection.new()
	conn.is_connected = true
	var t := Telemetry.new(conn)
	t._test_set_state(conn, false)
	var settings := EditorInterface.get_editor_settings()
	settings.set_setting(Telemetry.PENDING_SERVER_START_BLOCKED_KEY, JSON.stringify({
		"state": "incompatible", "reason": "incompatible",
		"blocked_msec": Time.get_ticks_msec(), "pid": OS.get_process_id(),
	}))

	conn.accepts = false
	t.flush_pending_server_start_blocked()
	var held: Dictionary = JSON.parse_string(str(settings.get_setting(Telemetry.PENDING_SERVER_START_BLOCKED_KEY)))
	assert_eq(held["resolved"], "under_5s", "the bucket is kept with the held record")

	## Make the stored tick count look long past, as a later flush would see.
	held["blocked_msec"] = -1
	settings.set_setting(Telemetry.PENDING_SERVER_START_BLOCKED_KEY, JSON.stringify(held))
	conn.accepts = true
	t.flush_pending_server_start_blocked()

	assert_eq(conn.sent.size(), 1)
	assert_eq(conn.sent[0]["data"]["data"]["resolved"], "under_5s")


func test_plugin_reports_a_new_reason_under_the_same_state() -> void:
	## "crashed" covers many reasons; a change of reason is a new block.
	_enable_telemetry_setting()
	_clear_pending_block()
	var plugin := PluginScript.new()
	var settings := EditorInterface.get_editor_settings()
	var blocked := {"episode_state": "BLOCKED", "episode_id": 3, "state": McpServerState.CRASHED}

	plugin._report_lifecycle_block(blocked.merged({"reason": "launch_failed"}))
	plugin._report_lifecycle_block(blocked.merged({"reason": "launch_failed"}))
	var first: Dictionary = JSON.parse_string(str(settings.get_setting(Telemetry.PENDING_SERVER_START_BLOCKED_KEY)))
	plugin._report_lifecycle_block(blocked.merged({"reason": "proof_timeout"}))
	var second: Dictionary = JSON.parse_string(str(settings.get_setting(Telemetry.PENDING_SERVER_START_BLOCKED_KEY)))

	assert_eq(first["reason"], "launch_failed")
	assert_eq(second["reason"], "proof_timeout")
	plugin.free()
	_clear_pending_block()


func test_blocked_start_folds_unknown_reasons_into_other() -> void:
	_enable_telemetry_setting()
	_clear_pending_block()
	var conn := StubConnection.new()
	conn.is_connected = true
	var t := Telemetry.new(conn)
	t._test_set_state(conn, false)

	Telemetry.record_pending_server_start_blocked("crashed", {"reason": "C:/Users/someone"})
	t.flush_pending_server_start_blocked()

	assert_eq(conn.sent[0]["data"]["data"]["reason"], "other")


func test_blocked_start_from_an_earlier_editor_run_reports_later_session() -> void:
	## Tick counts restart with the editor, so a record written by another
	## process has no usable duration. A record from an older plugin has no
	## timing fields at all and lands in the same bucket.
	_enable_telemetry_setting()
	_clear_pending_block()
	var conn := StubConnection.new()
	conn.is_connected = true
	var t := Telemetry.new(conn)
	t._test_set_state(conn, false)
	var settings := EditorInterface.get_editor_settings()

	settings.set_setting(Telemetry.PENDING_SERVER_START_BLOCKED_KEY, JSON.stringify({
		"state": "crashed", "reason": "endpoint_lost",
		"blocked_msec": 1, "pid": OS.get_process_id() + 1,
	}))
	t.flush_pending_server_start_blocked()
	settings.set_setting(Telemetry.PENDING_SERVER_START_BLOCKED_KEY, JSON.stringify({"state": "crashed"}))
	t.flush_pending_server_start_blocked()

	assert_eq(conn.sent.size(), 2)
	assert_eq(conn.sent[0]["data"]["data"]["resolved"], "later_session")
	assert_eq(conn.sent[0]["data"]["data"]["reason"], "endpoint_lost")
	assert_eq(conn.sent[1]["data"]["data"]["resolved"], "later_session")
	assert_eq(conn.sent[1]["data"]["data"]["reason"], "other")


func test_blocked_start_resolved_buckets() -> void:
	var pid := 4242
	assert_eq(Telemetry.blocked_start_resolved_bucket(1000, pid, 1000, pid), "under_5s")
	assert_eq(Telemetry.blocked_start_resolved_bucket(1000, pid, 5999, pid), "under_5s")
	assert_eq(Telemetry.blocked_start_resolved_bucket(1000, pid, 6000, pid), "under_30s")
	assert_eq(Telemetry.blocked_start_resolved_bucket(1000, pid, 31000, pid), "under_5m")
	assert_eq(Telemetry.blocked_start_resolved_bucket(1000, pid, 301000, pid), "over_5m")
	assert_eq(Telemetry.blocked_start_resolved_bucket(1000, pid, 2000, pid + 1), "later_session",
		"another process cannot share a tick count")
	assert_eq(Telemetry.blocked_start_resolved_bucket(5000, pid, 1000, pid), "later_session",
		"a tick count that runs backwards is not a duration")
	assert_eq(Telemetry.blocked_start_resolved_bucket(-1, pid, 1000, pid), "later_session")
	for bucket in ["under_5s", "under_30s", "under_5m", "over_5m", "later_session"]:
		assert_true(Telemetry.SERVER_START_BLOCKED_RESOLVED.has(bucket))


func test_blocked_start_folds_unknown_states_into_other() -> void:
	_enable_telemetry_setting()
	_clear_pending_block()
	var conn := StubConnection.new()
	conn.is_connected = true
	var t := Telemetry.new(conn)
	t._test_set_state(conn, false)

	Telemetry.record_pending_server_start_blocked("unknown(42)")
	t.flush_pending_server_start_blocked()

	assert_eq(conn.sent[0]["data"]["data"]["state"], "other")


func test_blocked_start_is_not_held_while_opted_out() -> void:
	_clear_telemetry_env_vars()
	_clear_pending_block()
	EditorInterface.get_editor_settings().set_setting(
		McpSettings.SETTING_TELEMETRY_ENABLED, false
	)

	Telemetry.record_pending_server_start_blocked("foreign_port")

	assert_eq(
		str(EditorInterface.get_editor_settings().get_setting(
			Telemetry.PENDING_SERVER_START_BLOCKED_KEY
		)),
		"",
		"an opted-out editor writes nothing",
	)


func test_blocked_start_is_dropped_by_an_opt_out_then_opt_in() -> void:
	## Disable then re-enable before the next connect: the event recorded
	## before the opt-out must not come back.
	_enable_telemetry_setting()
	_clear_pending_block()
	Telemetry.record_pending_server_start_blocked("foreign_port")
	var conn := StubConnection.new()
	conn.is_connected = false
	var t := Telemetry.new(conn)

	EditorInterface.get_editor_settings().set_setting(
		McpSettings.SETTING_TELEMETRY_ENABLED, false
	)
	t.refresh_enabled()
	EditorInterface.get_editor_settings().set_setting(
		McpSettings.SETTING_TELEMETRY_ENABLED, true
	)
	t.refresh_enabled()
	conn.is_connected = true
	t._on_connection_state_changed(true)

	assert_eq(conn.sent.size(), 0, "the pre-opt-out event is gone")


func test_blocked_start_stays_held_until_the_socket_accepts_it() -> void:
	_enable_telemetry_setting()
	_clear_pending_block()
	Telemetry.record_pending_server_start_blocked("port_excluded")
	var conn := StubConnection.new()
	conn.is_connected = true
	conn.accepts = false  # full outbound buffer
	var t := Telemetry.new(conn)
	t._test_set_state(conn, false)

	t.flush_pending_server_start_blocked()
	assert_eq(conn.sent.size(), 0)
	assert_ne(
		str(EditorInterface.get_editor_settings().get_setting(
			Telemetry.PENDING_SERVER_START_BLOCKED_KEY
		)),
		"",
		"a refused send leaves the event for the next connect",
	)

	conn.accepts = true
	t.flush_pending_server_start_blocked()
	assert_eq(conn.sent.size(), 1)
	assert_eq(conn.sent[0]["data"]["data"]["state"], "port_excluded")


func test_blocked_start_held_before_an_opt_out_is_discarded() -> void:
	_enable_telemetry_setting()
	_clear_pending_block()
	Telemetry.record_pending_server_start_blocked("incompatible")
	var conn := StubConnection.new()
	conn.is_connected = true
	var t := Telemetry.new(conn)
	t._test_set_state(conn, true)  # opted out after the event was held

	t.flush_pending_server_start_blocked()

	assert_eq(conn.sent.size(), 0, "an opted-out editor sends nothing")
	assert_eq(
		str(EditorInterface.get_editor_settings().get_setting(
			Telemetry.PENDING_SERVER_START_BLOCKED_KEY
		)),
		"",
		"and the held event is dropped, not kept for later",
	)


func test_blocked_states_are_server_state_names() -> void:
	var names: Array = []
	for state in [
		McpServerState.INCOMPATIBLE, McpServerState.CRASHED, McpServerState.NO_COMMAND,
		McpServerState.PORT_EXCLUDED, McpServerState.FOREIGN_PORT,
		McpServerState.UNSUPPORTED_CONFIG,
	]:
		names.append(McpServerState.name_of(state))
	names.sort()
	var reported: Array = Telemetry.SERVER_START_BLOCKED_STATES.duplicate()
	reported.sort()
	assert_eq(reported, names, "every terminal diagnosis state is reported by name")
