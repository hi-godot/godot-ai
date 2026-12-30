@tool
extends McpTestSuite

const Lifecycle := preload("res://addons/godot_ai/utils/server_lifecycle.gd")
const Authority := preload("res://addons/godot_ai/utils/server_authority.gd")
const EditorQuery := preload("res://addons/godot_ai/utils/server_editor_query.gd")

const VERSION := "4.0.0"
const HTTP := "hhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhh"
const WS := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const INSTANCE := "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"


class _StaleCapabilityLifecycle extends Lifecycle:
	func _read_capability(_port: int) -> Dictionary:
		return {"http": HTTP, "websocket": WS, "instance_nonce": INSTANCE}


## #1279: points the packaged-client diagnostic at a fake `%LOCALAPPDATA%`
## tree so it runs on every OS, and controls whether the shared record reads.
class _PackagedClientLifecycle extends Lifecycle:
	var local_app_data := ""
	var record: Dictionary = {}

	func _read_capability(_port: int) -> Dictionary:
		return record

	func _packaged_client_local_app_data() -> String:
		return local_app_data


class _NoRecordLifecycle extends Lifecycle:
	func _read_capability(_port: int) -> Dictionary:
		return {}


class _PortWaitWarnings extends Logger:
	var waits: Array[String] = []

	func _log_error(_function: String, _file: String, _line: int, code: String, rationale: String, _editor_notify: bool, error_type: int, _script_backtraces: Array) -> void:
		if error_type == ERROR_TYPE_WARNING and (code + rationale).contains("still in use after"):
			waits.append(code + rationale)


func suite_name() -> String:
	return "server_lifecycle"


func _manager(overrides: Dictionary = {}) -> McpServerLifecycleManager:
	var manager := Lifecycle.new()
	var plan := {
		"http_port": 8000,
		"ws_port": 9500,
		"expected_version": VERSION,
		"automatic_effects": false,
		"defer_effects": false,
		"keep_alive": false,
	}
	plan.merge(overrides, true)
	manager.configure(plan)
	return manager


func _transport(instance_id := INSTANCE):
	return Authority.TransportAuthority.new(8000, 9500, instance_id, HTTP, WS)


func _complete_adoption(manager: McpServerLifecycleManager) -> void:
	manager.start_server()
	var episode := manager.episode_snapshot()
	assert_true(manager.complete_effect(episode.id, Lifecycle.PROBE, {
		"outcome": "compatible",
		"version": VERSION,
		"transport": _transport(),
	}))


func _complete_owned_start(manager: McpServerLifecycleManager) -> void:
	manager.start_server()
	var episode := manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.PROBE, {
		"outcome": "free", "baseline_instance_id": "",
	})
	episode = manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.LAUNCH, {
		"ok": true,
		"pid": 4242,
		"fingerprint": "process-start-fingerprint",
		"http_capability": HTTP,
		"ws_capability": WS,
		"baseline_instance_id": "",
	})
	episode = manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.PROVE, {
		"ok": true,
		"pid": 4242,
		"fingerprint": "process-start-fingerprint",
		"version": VERSION,
		"transport": _transport(),
	})


func _block_replaceable(manager: McpServerLifecycleManager) -> void:
	manager.start_server()
	var episode := manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.PROBE, {
		"outcome": "blocked",
		"reason": "incompatible",
		"message": "stale server",
		"target": {
			"instance_id": INSTANCE,
			"version": "4.0.1",
			"port": 8000,
			"replaceable": true,
		},
	})


func test_construction_and_configuration_are_inert() -> void:
	var manager := Lifecycle.new()
	assert_eq(manager.episode_snapshot().state, Lifecycle.DORMANT)
	manager.configure({"automatic_effects": false, "keep_alive": false})
	manager.configure({"automatic_effects": true, "keep_alive": true})
	assert_eq(manager.episode_snapshot().state, Lifecycle.DORMANT)
	assert_eq(manager.episode_snapshot().effect, "")
	assert_false(manager.get_status_dict().keep_alive)


func test_compatible_endpoint_is_adopted_without_process_grant() -> void:
	var manager := _manager()
	_complete_adoption(manager)
	var snapshot := manager.get_status_dict()
	assert_eq(snapshot.episode_state, Lifecycle.READY)
	assert_eq(snapshot.ready_kind, "adopted")
	assert_false(manager.has_managed_server())
	assert_eq(manager.get_server_pid(), -1)


func test_owned_launch_prove_and_stop_use_one_exact_grant() -> void:
	var manager := _manager()
	var effects: Array[Dictionary] = []
	manager.effect_requested.connect(func(id: int, kind: String, payload: Dictionary):
		effects.append({"id": id, "kind": kind, "payload": payload})
	)
	_complete_owned_start(manager)
	assert_eq(manager.get_status_dict().ready_kind, "owned")
	assert_true(manager.has_managed_server())
	assert_eq(manager.get_server_pid(), 4242)
	manager.stop_server()
	var stop_effect: Dictionary = effects[effects.size() - 1]
	assert_eq(stop_effect.kind, Lifecycle.STOP)
	var grant = stop_effect.payload.grant
	assert_true(grant.matches(4242, "process-start-fingerprint"))
	assert_false(grant.matches(4242, "different-process"))
	assert_true(manager.complete_effect(stop_effect.id, Lifecycle.STOP, {"ok": true}))
	assert_eq(manager.episode_snapshot().state, Lifecycle.DORMANT)
	assert_false(manager.has_managed_server())


func test_episode_snapshot_never_exposes_transport_capabilities() -> void:
	var manager := _manager()
	manager.start_server()
	var episode := manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.PROBE, {"outcome": "free"})
	episode = manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.LAUNCH, {
		"ok": true, "pid": 4242, "fingerprint": "fingerprint",
		"http_capability": HTTP, "ws_capability": WS,
	})
	var launch: Dictionary = manager.episode_snapshot().launch
	assert_false(launch.has("http_capability"))
	assert_false(launch.has("ws_capability"))


func test_authenticated_endpoint_loss_blocks_then_schedules_a_bounded_reprobe() -> void:
	var manager := _manager()
	_complete_adoption(manager)
	manager.transport_lost("endpoint vanished")
	var snapshot := manager.get_status_dict()
	assert_eq(snapshot.episode_state, Lifecycle.BLOCKED)
	assert_eq(manager.episode_snapshot().reason, "endpoint_lost")
	assert_true(snapshot.connection_blocked, "the connection is revoked until the server re-proves itself")
	assert_false(snapshot.can_recover_incompatible)
	assert_eq(int(snapshot.recovery_attempt), 1)
	assert_contains(str(snapshot.message), "attempt 1 of 5")
	## The scheduled attempt runs the ordinary start path: probe first.
	var episode_id := int(manager.episode_snapshot().id)
	assert_true(manager.recover_lost_endpoint(episode_id))
	var episode := manager.episode_snapshot()
	assert_eq(episode.state, Lifecycle.STARTING)
	assert_eq(episode.phase, Lifecycle.PROBE)
	## A stale timer (older episode) never disturbs a newer start.
	assert_false(manager.recover_lost_endpoint(episode_id))


func test_endpoint_reprobe_preserves_the_healthy_owned_server_and_stop_grant() -> void:
	var manager := _manager()
	_complete_owned_start(manager)
	var grant = manager._process_grant
	var effects: Array[Dictionary] = []
	manager.effect_requested.connect(func(id: int, kind: String, payload: Dictionary):
		effects.append({"id": id, "kind": kind, "payload": payload})
	)
	manager.transport_lost("socket closed")
	assert_true(manager.recover_lost_endpoint(int(manager.episode_snapshot().id)))
	var episode := manager.episode_snapshot()
	assert_eq(episode.state, Lifecycle.STARTING)
	assert_eq(episode.phase, Lifecycle.PROBE)
	assert_eq(effects.size(), 1)
	assert_eq(effects[0].kind, Lifecycle.PROBE)
	assert_true(effects[0].payload.grant == grant)
	assert_true(manager.complete_effect(episode.id, Lifecycle.PROBE, {
		"outcome": "compatible", "version": VERSION, "transport": _transport(),
		"owned_disposition": "owned",
	}))
	assert_eq(manager.get_status_dict().ready_kind, "owned")
	assert_true(manager._process_grant == grant, "recovery preserves the original exact grant")
	assert_eq(manager.get_server_pid(), 4242)
	assert_eq(effects.size(), 1, "healthy recovery neither stops nor launches a backend")
	manager.stop_server()
	assert_eq(effects[1].kind, Lifecycle.STOP)
	assert_true(effects[1].payload.grant == grant, "explicit teardown keeps its original authority")
	assert_true(manager.complete_effect(effects[1].id, Lifecycle.STOP, {"ok": true}))
	assert_false(manager.has_managed_server())


func test_endpoint_reprobe_of_dead_or_reused_owned_pid_launches_without_killing() -> void:
	for disposition in ["gone", "replaced"]:
		var manager := _manager()
		_complete_owned_start(manager)
		var effects: Array[String] = []
		manager.effect_requested.connect(func(_id: int, kind: String, _payload: Dictionary):
			effects.append(kind)
		)
		manager.transport_lost("backend disappeared")
		assert_true(manager.recover_lost_endpoint(int(manager.episode_snapshot().id)))
		assert_true(manager.complete_effect(manager.episode_snapshot().id, Lifecycle.PROBE, {
			"outcome": "free", "owned_disposition": disposition,
		}))
		assert_eq(manager.episode_snapshot().phase, Lifecycle.LAUNCH)
		assert_false(manager.has_managed_server(), "the dead or reused PID loses its old grant")
		assert_eq(effects, [Lifecycle.PROBE, Lifecycle.LAUNCH], "no STOP is needed for a gone process")


func test_endpoint_reprobe_adopts_replacement_without_transferring_old_grant() -> void:
	var manager := _manager()
	_complete_owned_start(manager)
	manager.transport_lost("backend replaced")
	assert_true(manager.recover_lost_endpoint(int(manager.episode_snapshot().id)))
	assert_true(manager.complete_effect(manager.episode_snapshot().id, Lifecycle.PROBE, {
		"outcome": "compatible", "version": VERSION,
		"transport": _transport("cccccccccccccccccccccccccccccccc"),
		"owned_disposition": "gone",
	}))
	assert_eq(manager.get_status_dict().ready_kind, "adopted")
	assert_false(manager.has_managed_server(), "authenticated replacement does not inherit kill authority")
	assert_eq(manager.get_server_pid(), -1)


func test_endpoint_reprobe_failure_keeps_grant_without_stopping_or_launching() -> void:
	for result in [
		{"outcome": "blocked", "reason": "occupied", "message": "probe timed out"},
		{"outcome": "blocked", "reason": "process_authority_mismatch", "message": "identity unproven"},
		{"outcome": "free", "owned_disposition": "owned"},
		{"outcome": "compatible", "version": VERSION, "transport": _transport()},
	]:
		var manager := _manager()
		_complete_owned_start(manager)
		var grant = manager._process_grant
		var effects: Array[String] = []
		manager.effect_requested.connect(func(_id: int, kind: String, _payload: Dictionary):
			effects.append(kind)
		)
		manager.transport_lost("endpoint lost")
		assert_true(manager.recover_lost_endpoint(int(manager.episode_snapshot().id)))
		assert_true(manager.complete_effect(manager.episode_snapshot().id, Lifecycle.PROBE, result))
		assert_eq(manager.episode_snapshot().state, Lifecycle.BLOCKED)
		assert_true(manager._process_grant == grant)
		assert_eq(effects, [Lifecycle.PROBE], "inconclusive probes never kill or duplicate a live backend")


func test_endpoint_reprobe_gives_up_after_its_budget() -> void:
	var manager := _manager()
	manager._endpoint_recovery_attempts = Lifecycle.ENDPOINT_RECOVERY_DELAYS_SECONDS.size()
	_complete_adoption(manager)
	## Lost again well inside the stability minute: the budget carries over.
	manager.transport_lost("endpoint vanished")
	var snapshot := manager.get_status_dict()
	assert_eq(snapshot.episode_state, Lifecycle.BLOCKED)
	assert_contains(str(snapshot.message), "gave up after 5 attempts")
	assert_eq(int(snapshot.recovery_attempt), 5)
	assert_false(manager.recover_lost_endpoint(int(manager.episode_snapshot().id)),
		"no attempt is left; the dock's Restart is the route")
	assert_eq(manager.episode_snapshot().state, Lifecycle.BLOCKED)


## #1294: after the budget, a read-only watch keeps looking for a provable
## server to adopt, without launching or leaving BLOCKED.
func _exhaust_reprobe_budget(manager: McpServerLifecycleManager) -> void:
	manager._endpoint_recovery_attempts = Lifecycle.ENDPOINT_RECOVERY_DELAYS_SECONDS.size()
	_complete_adoption(manager)
	manager.transport_lost("endpoint vanished")


func test_adoption_watch_adopts_a_server_that_comes_back() -> void:
	var manager := _manager()
	_exhaust_reprobe_budget(manager)
	var status := manager.get_status_dict()
	assert_true(bool(status.adoption_watch), "the watch is armed once the budget is spent")
	assert_contains(str(status.message), "Still checking every 60s")
	var effects: Array[String] = []
	manager.effect_requested.connect(func(_id: int, kind: String, _payload: Dictionary):
		effects.append(kind)
	)
	var episode_id := int(manager.episode_snapshot().id)
	assert_true(manager.adoption_watch_tick(episode_id))
	assert_eq(manager.episode_snapshot().state, Lifecycle.BLOCKED, "a watch probe does not leave BLOCKED")
	assert_true(manager.complete_effect(episode_id, Lifecycle.PROBE,
		{"outcome": "compatible", "version": VERSION, "transport": _transport()}))
	assert_eq(manager.episode_snapshot().state, Lifecycle.READY)
	assert_eq(manager.episode_snapshot().ready_kind, "adopted")
	assert_false(bool(manager.get_status_dict().adoption_watch))
	assert_eq(effects, [Lifecycle.PROBE])


func test_adoption_watch_never_launches_or_changes_the_block() -> void:
	for result in [
		{"outcome": "free", "baseline_instance_id": ""},
		{"outcome": "blocked", "reason": "occupied", "message": "still nothing"},
		{"outcome": "compatible", "version": VERSION, "transport": null},
	]:
		var manager := _manager()
		_exhaust_reprobe_budget(manager)
		var before := manager.episode_snapshot()
		var effects: Array[String] = []
		manager.effect_requested.connect(func(_id: int, kind: String, _payload: Dictionary):
			effects.append(kind)
		)
		var episode_id := int(before.id)
		assert_true(manager.adoption_watch_tick(episode_id))
		assert_true(manager.complete_effect(episode_id, Lifecycle.PROBE, result))
		var after := manager.episode_snapshot()
		assert_eq(after.state, Lifecycle.BLOCKED, "%s keeps the block" % result.outcome)
		assert_eq(after.reason, before.reason)
		assert_eq(after.message, before.message)
		assert_eq(effects, [Lifecycle.PROBE], "the watch never launches, stops or replaces")
		assert_true(bool(manager.get_status_dict().adoption_watch), "the watch stays armed")
		assert_true(manager.adoption_watch_tick(episode_id), "the next check still runs")


func test_adoption_watch_is_superseded_and_limited_to_reprobe_blocks() -> void:
	var manager := _manager()
	_exhaust_reprobe_budget(manager)
	var old_episode := int(manager.episode_snapshot().id)
	manager.start_server()
	assert_false(manager.adoption_watch_tick(old_episode), "a Restart supersedes the watch")
	assert_false(bool(manager.get_status_dict().adoption_watch))

	var other := _manager()
	other.start_server()
	other._block("incompatible", "Server version mismatch.")
	assert_false(bool(other.get_status_dict().adoption_watch), "only spent re-probe budgets arm the watch")
	assert_false(other.adoption_watch_tick(int(other.episode_snapshot().id)))


func test_endpoint_reprobe_budget_resets_once_the_server_holds() -> void:
	var manager := _manager()
	manager._endpoint_recovery_attempts = 3
	_complete_adoption(manager)
	assert_eq(int(manager.get_status_dict().recovery_attempt), 3, "reaching READY alone keeps the spent budget")
	## The server then holds for the stability minute before the next loss.
	manager._ready_since_msec = Time.get_ticks_msec() - Lifecycle.ENDPOINT_RECOVERY_STABLE_MS
	manager.transport_lost("endpoint vanished")
	assert_eq(int(manager.get_status_dict().recovery_attempt), 1, "a server that held for a minute earns a fresh budget")


func test_owned_endpoint_loss_stops_exact_grant_before_new_start() -> void:
	var manager := _manager()
	_complete_owned_start(manager)
	manager.transport_lost("endpoint vanished")
	manager.start_server()
	var snapshot := manager.episode_snapshot()
	assert_eq(snapshot.state, Lifecycle.STOPPING)
	assert_eq(snapshot.after_stop, "start")


func test_dead_owned_child_retires_grant_and_restart_continues() -> void:
	var manager := _manager()
	var effects: Array[Dictionary] = []
	manager.effect_requested.connect(func(id: int, kind: String, payload: Dictionary):
		effects.append({"id": id, "kind": kind, "payload": payload})
	)
	_complete_owned_start(manager)
	manager.transport_lost("child exited")
	manager.start_server()
	var stop: Dictionary = effects[effects.size() - 1]
	assert_eq(
		Lifecycle._owned_process_disposition(stop.payload.grant, false, ""),
		"gone",
	)
	assert_true(manager.complete_effect(stop.id, Lifecycle.STOP, {"ok": true, "already_gone": true}))
	assert_eq(manager.episode_snapshot().state, Lifecycle.STARTING)
	assert_eq(manager.episode_snapshot().phase, Lifecycle.PROBE)
	assert_false(manager.has_managed_server())


func test_reused_pid_retires_grant_without_authorizing_a_kill() -> void:
	var grant = Authority.OwnedProcessGrant.new(4242, "original-start", 1)
	assert_eq(
		Lifecycle._owned_process_disposition(grant, true, "different-process-start"),
		"replaced",
	)
	assert_eq(Lifecycle._owned_process_disposition(grant, true, ""), "unproven")
	assert_eq(Lifecycle._owned_process_disposition(grant, true, "original-start"), "owned")


func test_result_from_stopped_episode_is_ignored() -> void:
	var manager := _manager()
	manager.start_server()
	var stale := manager.episode_snapshot()
	manager.stop_server()
	assert_eq(manager.episode_snapshot().state, Lifecycle.DORMANT)
	assert_false(manager.complete_effect(stale.id, Lifecycle.PROBE, {
		"outcome": "compatible", "version": VERSION, "transport": _transport(),
	}))
	assert_eq(manager.episode_snapshot().state, Lifecycle.DORMANT)


func test_replacement_authorization_expires_and_requires_fresh_action() -> void:
	var manager := _manager()
	_block_replaceable(manager)
	assert_true(manager.authorize_replacement(100, 10))
	assert_false(manager.replace_authorized(111))
	assert_false(manager.replace_authorized(111))
	assert_true(manager.authorize_replacement(200, 10))
	assert_true(manager.replace_authorized(200))
	assert_false(manager.replace_authorized(200))
	assert_eq(manager.episode_snapshot().state, Lifecycle.RECOVERING)


func test_status_dict_names_the_conflicting_server_version() -> void:
	var manager := _manager()
	_block_replaceable(manager)
	var target: Dictionary = manager.episode_snapshot().blocked_target
	var status := manager.get_status_dict()
	assert_true(bool(status.can_recover_incompatible))
	assert_eq(str(status.conflict_version), str(target.version), "the plugin's post-update arm compares this")
	assert_false(str(status.conflict_version).is_empty())
	assert_eq(int(status.conflict_port), int(target.port))
	manager.stop_server()
	assert_eq(str(manager.get_status_dict().conflict_version), "", "cleared with the blocked target")


func test_generic_restart_never_escalates_to_unowned_replacement() -> void:
	var manager := _manager()
	var effects: Array[String] = []
	manager.effect_requested.connect(func(_id: int, kind: String, _payload: Dictionary):
		effects.append(kind)
	)
	_block_replaceable(manager)
	var before := manager.episode_snapshot()
	assert_false(manager.can_restart_managed_server())
	assert_false(manager.force_restart_server())
	assert_eq(manager.episode_snapshot(), before)
	assert_false(effects.has(Lifecycle.REPLACE))
	assert_true(manager.request_replacement())
	assert_eq(effects.count(Lifecycle.REPLACE), 1)
	assert_false(manager.request_replacement(), "explicit replacement authority is spend-once")


func test_replacement_refuses_a_server_the_user_did_not_confirm() -> void:
	## CodeRabbit #1370: the confirmation names one server; if another
	## replaceable server took the port before the intent arrived, the
	## lifecycle refuses it instead of stopping a server nobody saw.
	var manager := _manager()
	var effects: Array[String] = []
	manager.effect_requested.connect(func(_id: int, kind: String, _payload: Dictionary):
		effects.append(kind)
	)
	_block_replaceable(manager)
	var other := {"instance_id": "another-instance", "version": "4.0.1", "port": 8000}
	assert_false(manager.request_replacement(other))
	assert_false(effects.has(Lifecycle.REPLACE))
	assert_true(manager.request_replacement({"instance_id": INSTANCE, "version": "4.0.1", "port": 8000}))
	assert_eq(effects.count(Lifecycle.REPLACE), 1)


func test_successful_replacement_continues_same_episode_lineage() -> void:
	var manager := _manager()
	_block_replaceable(manager)
	var episode_id := int(manager.episode_snapshot().id)
	assert_true(manager.authorize_replacement(100, 10))
	assert_true(manager.replace_authorized(100))
	assert_true(manager.complete_effect(episode_id, Lifecycle.REPLACE, {"ok": true}))
	assert_eq(manager.episode_snapshot().id, episode_id)
	assert_eq(manager.episode_snapshot().state, Lifecycle.STARTING)
	assert_eq(manager.episode_snapshot().phase, Lifecycle.PROBE)


func test_replacement_refused_for_a_changed_server_probes_again_not_crashes() -> void:
	## CodeRabbit on #1380: another server took the port after the approval.
	## The refusal stands, and the status must name that server, so probe again
	## in the same episode instead of blocking as a crash.
	var manager := _manager()
	_block_replaceable(manager)
	var episode_id := int(manager.episode_snapshot().id)
	assert_true(manager.request_replacement())
	assert_true(manager.complete_effect(episode_id, Lifecycle.REPLACE, {
		"ok": false, "reason": "replacement_target_changed",
		"message": "The authorized server changed before replacement.",
	}))
	assert_eq(manager.episode_snapshot().id, episode_id)
	assert_eq(manager.episode_snapshot().state, Lifecycle.STARTING)
	assert_eq(manager.episode_snapshot().phase, Lifecycle.PROBE)


func test_other_replacement_failures_still_block() -> void:
	var manager := _manager()
	_block_replaceable(manager)
	var episode_id := int(manager.episode_snapshot().id)
	assert_true(manager.request_replacement())
	assert_true(manager.complete_effect(episode_id, Lifecycle.REPLACE, {
		"ok": false, "reason": "replacement_unproven", "message": "Could not be proven.",
	}))
	assert_eq(manager.episode_snapshot().state, Lifecycle.BLOCKED)
	assert_eq(str(manager.episode_snapshot().reason), "replacement_unproven")


func test_a_shared_server_is_kept_and_still_offered_for_replacement() -> void:
	## #1449: the worker found another editor on the server. The block comes
	## back marked shared, and the user can still choose Replace Server….
	var manager := _manager()
	var payloads: Array[Dictionary] = []
	manager.effect_requested.connect(func(_id: int, kind: String, payload: Dictionary) -> void:
		if kind == Lifecycle.REPLACE:
			payloads.append(payload)
	)
	_block_replaceable(manager)
	assert_false(bool(manager.get_status_dict().conflict_shared))
	var episode_id := int(manager.episode_snapshot().id)
	assert_true(manager.request_replacement({}, true))
	assert_true(bool(payloads[0].only_if_unshared))
	assert_true(manager.complete_effect(
		episode_id, Lifecycle.REPLACE, Lifecycle._shared_target_result(payloads[0].target)
	))
	var status := manager.get_status_dict()
	assert_eq(str(status.episode_reason), "incompatible")
	assert_true(bool(status.conflict_shared))
	assert_true(bool(status.can_recover_incompatible))
	assert_true(manager.request_replacement())
	assert_false(bool(payloads[1].only_if_unshared), "the user's own choice asks nothing")


func test_a_server_that_does_not_list_its_editors_counts_as_shared() -> void:
	assert_true(Lifecycle._may_serve_another_editor(1, {"http": HTTP}, 200), "no answer")
	assert_true(Lifecycle._may_serve_another_editor(1, {}, 200), "no capability to ask with")


func test_editor_query_reads_process_ids_from_either_reply_framing() -> void:
	var text := JSON.stringify({"sessions": [{"editor_pid": 41}, {"name": "no pid"}], "count": 2})
	var reply := JSON.stringify({"jsonrpc": "2.0", "id": 2, "result": {"contents": [{"text": text}]}})
	var note := JSON.stringify({"jsonrpc": "2.0", "method": "notifications/message", "params": {}})
	for body in [reply, "event: message\r\ndata: %s\r\n\r\nevent: message\r\ndata: %s\r\n\r\n" % [note, reply]]:
		var answer := EditorQuery.pids_from_result(EditorQuery.result_from_body(body.to_utf8_buffer(), 2))
		assert_true(answer.ok)
		assert_eq(answer.pids, [41, 0] as Array[int], "an editor without a process id still counts")
	assert_eq(EditorQuery.result_from_body(reply.to_utf8_buffer(), 3), null, "another request's reply")
	assert_eq(EditorQuery.result_from_body(reply.left(40).to_utf8_buffer(), 2), null, "an incomplete reply")
	for unusable in [null, {}, {"contents": []}, {"contents": [{"text": "x"}]}, {"contents": [{"text": "{}"}]}]:
		assert_false(EditorQuery.pids_from_result(unusable).ok, str(unusable))


func test_replacement_effect_carries_a_launch_plan_that_waits_for_the_port() -> void:
	var manager := _manager()
	var payloads: Array[Dictionary] = []
	manager.effect_requested.connect(func(_id: int, kind: String, payload: Dictionary) -> void:
		if kind == Lifecycle.REPLACE:
			payloads.append(payload)
	)
	_block_replaceable(manager)
	assert_true(manager.request_replacement())
	assert_eq(payloads.size(), 1)
	var launch: Dictionary = payloads[0].get("launch", {})
	assert_eq(int(launch.get("wait_for_port_ms", 0)), Lifecycle.REPLACEMENT_WAIT_FOR_PORT_MS)
	assert_eq(str(launch.get("expected_version", "")), VERSION)


func test_replacement_that_launched_first_continues_at_the_proof() -> void:
	var manager := _manager()
	var effects: Array[String] = []
	manager.effect_requested.connect(func(_id: int, kind: String, _payload: Dictionary) -> void:
		effects.append(kind)
	)
	_block_replaceable(manager)
	var episode_id := int(manager.episode_snapshot().id)
	assert_true(manager.request_replacement())
	assert_true(manager.complete_effect(episode_id, Lifecycle.REPLACE, {
		"ok": true,
		"launch": {
			"ok": true,
			"pid": 4242,
			"fingerprint": "process-start-fingerprint",
			"http_capability": HTTP,
			"ws_capability": WS,
			"baseline_instance_id": "old-record",
		},
	}))
	assert_eq(manager.episode_snapshot().id, episode_id)
	assert_eq(manager.episode_snapshot().state, Lifecycle.STARTING)
	assert_eq(manager.episode_snapshot().phase, Lifecycle.PROVE, "no probe: our server is taking the port")
	assert_false(effects.slice(effects.find(Lifecycle.REPLACE) + 1).has(Lifecycle.PROBE))
	assert_true(effects.has(Lifecycle.PROVE))
	assert_eq(str(manager.episode_snapshot().launch.get("baseline_instance_id", "")), "old-record")


func test_foreign_occupant_never_mints_replacement_authority() -> void:
	var manager := _manager()
	manager.start_server()
	var episode := manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.PROBE, {
		"outcome": "blocked",
		"reason": "occupied",
		"message": "foreign process",
		"target": {"instance_id": "", "version": "", "port": 8000, "replaceable": false},
	})
	assert_false(manager.authorize_replacement(100, 10))
	assert_false(manager.can_recover_incompatible_server())


func test_unbound_status_identity_never_mints_replacement_authority() -> void:
	var result := Lifecycle._blocked_probe_result("occupied", 8000, {
		"name": "godot-ai", "instance_id": INSTANCE, "version": "4.0.1",
	})
	assert_false(result.target.replaceable)


func test_stop_during_probe_invalidates_probe_result() -> void:
	var manager := _manager()
	manager.start_server()
	var stale := manager.episode_snapshot()
	manager.stop_server()
	assert_eq(manager.episode_snapshot().state, Lifecycle.DORMANT)
	assert_false(manager.complete_effect(stale.id, Lifecycle.PROBE, {"outcome": "free"}))


func test_stop_during_launch_invalidates_launch_result() -> void:
	var manager := _manager()
	manager.start_server()
	var episode := manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.PROBE, {"outcome": "free"})
	var stale := manager.episode_snapshot()
	manager.stop_server()
	assert_eq(manager.episode_snapshot().state, Lifecycle.DORMANT)
	assert_false(manager.complete_effect(stale.id, Lifecycle.LAUNCH, {"ok": true}))


func _install_held_launch_result(manager: McpServerLifecycleManager) -> Thread:
	manager.start_server()
	var episode := manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.PROBE, {"outcome": "free"})
	var worker := Thread.new()
	assert_eq(worker.start(func() -> Dictionary:
		OS.delay_msec(100)
		return {
			"ok": true,
			"pid": 4242,
			"fingerprint": "late-launch-fingerprint",
			"http_capability": HTTP,
			"ws_capability": WS,
			"baseline_instance_id": "",
		}
	), OK)
	manager._effect = {
		"thread": worker,
		"episode_id": int(manager.episode_snapshot().id),
		"kind": Lifecycle.LAUNCH,
	}
	return worker


func test_stop_joins_inflight_launch_and_stops_its_exact_grant() -> void:
	var manager := _manager()
	var effects: Array[Dictionary] = []
	manager.effect_requested.connect(func(id: int, kind: String, payload: Dictionary):
		effects.append({"id": id, "kind": kind, "payload": payload})
	)
	var worker := _install_held_launch_result(manager)
	manager.stop_server()
	assert_false(worker.is_alive())
	assert_eq(manager.episode_snapshot().state, Lifecycle.STOPPING)
	var stop: Dictionary = effects[effects.size() - 1]
	assert_eq(stop.kind, Lifecycle.STOP)
	assert_true(stop.payload.grant.matches(4242, "late-launch-fingerprint"))
	assert_true(manager.complete_effect(stop.id, Lifecycle.STOP, {"ok": true}))
	assert_eq(manager.episode_snapshot().state, Lifecycle.DORMANT)


func test_editor_exit_joins_inflight_launch_and_stops_its_exact_grant() -> void:
	var manager := _manager()
	var effects: Array[Dictionary] = []
	manager.effect_requested.connect(func(id: int, kind: String, payload: Dictionary):
		effects.append({"id": id, "kind": kind, "payload": payload})
	)
	var worker := _install_held_launch_result(manager)
	manager.teardown_for_editor_exit({"name": "godot-ai", "active_lease_count": 0})
	assert_false(worker.is_alive())
	assert_eq(manager.episode_snapshot().state, Lifecycle.STOPPING)
	var stop: Dictionary = effects[effects.size() - 1]
	assert_eq(stop.kind, Lifecycle.STOP)
	assert_true(stop.payload.grant.matches(4242, "late-launch-fingerprint"))


func test_stop_during_prove_uses_launch_grant_and_rejects_proof_result() -> void:
	var manager := _manager()
	var effects: Array[Dictionary] = []
	manager.effect_requested.connect(func(id: int, kind: String, payload: Dictionary):
		effects.append({"id": id, "kind": kind, "payload": payload})
	)
	manager.start_server()
	var episode := manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.PROBE, {"outcome": "free"})
	episode = manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.LAUNCH, {
		"ok": true, "pid": 4242, "fingerprint": "fingerprint",
		"http_capability": HTTP,
		"ws_capability": WS, "baseline_instance_id": "",
	})
	var stale := manager.episode_snapshot()
	manager.stop_server()
	var stopping := manager.episode_snapshot()
	assert_eq(stopping.state, Lifecycle.STOPPING)
	var stop: Dictionary = effects[effects.size() - 1]
	assert_eq(stop.kind, Lifecycle.STOP)
	assert_eq(str(stop.payload.launch.http_capability), HTTP)
	assert_eq(str(stop.payload.launch.ws_capability), WS)
	assert_false(manager.complete_effect(stale.id, Lifecycle.PROVE, {"ok": true}))
	assert_true(manager.complete_effect(stopping.id, Lifecycle.STOP, {"ok": true}))
	assert_eq(manager.episode_snapshot().state, Lifecycle.DORMANT)


func test_update_quiescence_reports_unfinished_owned_stop() -> void:
	var manager := _manager()
	_complete_owned_start(manager)
	var result := manager.prepare_for_update_reload()
	assert_false(bool(result.get("ok", false)))
	assert_eq(manager.episode_snapshot().state, Lifecycle.STOPPING)


func test_stop_of_a_gone_process_succeeds_even_while_a_foreign_listener_remains() -> void:
	## Nothing of ours is left to kill, so whoever holds the port now is not
	## ours to prove stopped: the next start's probe deals with that occupant
	## (an attach bridge's backend, after an update). Refusing here left the
	## lifecycle looping between a failed stop and a block.
	var holder := TCPServer.new()
	var port := 51261
	if holder.listen(port, "127.0.0.1") != OK:
		skip("could not seize port for stop postcondition")
		return
	var gone_pid := OS.create_process(OS.get_executable_path(), ["--headless", "--version"])
	assert_true(gone_pid > 1, "create our short-lived child")
	var deadline := Time.get_ticks_msec() + 5000
	while gone_pid > 1 and OS.is_process_running(gone_pid) and Time.get_ticks_msec() < deadline:
		OS.delay_msec(50)
	assert_false(OS.is_process_running(gone_pid), "our child must have exited before stop")
	var gone_grant = Authority.OwnedProcessGrant.new(gone_pid, "gone", 1)
	var warnings := _PortWaitWarnings.new()
	OS.add_logger(warnings)
	var result := Lifecycle.new()._effect_stop({
		"grant": gone_grant,
		"http_port": port,
		"launch": {},
	})
	OS.remove_logger(warnings)
	assert_eq(warnings.waits, [], "do not wait for an unrelated listener to exit")
	assert_true(holder.is_listening(), "the unrelated listener survives")
	var client := StreamPeerTCP.new()
	assert_eq(client.connect_to_host("127.0.0.1", port), OK)
	client.poll()
	assert_true(client.get_status() in [StreamPeerTCP.STATUS_CONNECTING, StreamPeerTCP.STATUS_CONNECTED])
	client.disconnect_from_host()
	holder.stop()
	assert_true(bool(result.get("ok", false)), str(result))
	assert_false(bool(result.get("already_gone", true)), "the port was not free, so nothing is 'already gone'")
	assert_eq(str(result.get("reason", "")), "")


func test_adopted_server_and_keep_alive_owned_server_detach_on_exit() -> void:
	var adopted := _manager()
	_complete_adoption(adopted)
	adopted.teardown_for_editor_exit()
	assert_eq(adopted.episode_snapshot().state, Lifecycle.DORMANT)

	var kept := _manager({"keep_alive": true})
	_complete_owned_start(kept)
	kept.teardown_for_editor_exit()
	assert_eq(kept.episode_snapshot().state, Lifecycle.DORMANT)
	assert_false(kept.has_managed_server())


func test_active_lease_detaches_owned_server_on_exit() -> void:
	var manager := _manager()
	_complete_owned_start(manager)
	manager.teardown_for_editor_exit({"name": "godot-ai", "active_lease_count": 2})
	assert_eq(manager.episode_snapshot().state, Lifecycle.DORMANT)
	assert_true(manager.get_status_dict().message.contains("lease"))


func test_no_lease_requests_owned_stop_on_exit() -> void:
	var manager := _manager()
	_complete_owned_start(manager)
	manager.teardown_for_editor_exit({"name": "godot-ai", "active_lease_count": 0})
	assert_eq(manager.episode_snapshot().state, Lifecycle.STOPPING)


func test_capability_pair_is_distinct_and_valid_for_managed_bootstrap() -> void:
	var pair := Lifecycle.generate_capability_pair()
	assert_eq(str(pair.http).length(), 64)
	assert_eq(str(pair.websocket).length(), 64)
	assert_ne(pair.http, pair.websocket)
	assert_eq(str(pair.websocket), str(pair.websocket).to_lower())


func test_update_peer_needs_matching_authenticated_plugin_server() -> void:
	var record := {"instance_nonce": INSTANCE}
	var live := Lifecycle.project_status_payload({
		"name": "godot-ai", "server_version": VERSION, "instance_id": INSTANCE,
		"owner_type": "plugin", "ws_port": 9500, "editor_project": "Logo",
	})
	assert_true(Lifecycle.is_update_peer(live, record, 9500, VERSION))
	assert_eq(live.editor_project, "Logo")
	assert_false(Lifecycle.project_status_payload({"editor_project": "/home/user/Logo"}).has("editor_project"))
	assert_false(Lifecycle.is_update_peer(live, {}, 9500, VERSION))
	assert_false(Lifecycle.is_update_peer(live, record, 9501, VERSION))
	assert_false(Lifecycle.is_update_peer(live, record, 9500, "4.1.0"))
	for patch in [{"reachable": false}, {"instance_id": "wrong"}, {"name": "other"},
			{"owner_type": "attach"}, {"owner_type": "external"}, {"owner_type": ""}]:
		assert_false(Lifecycle.is_update_peer(live.merged(patch, true), record, 9500, VERSION))


func test_status_projection_keeps_instance_and_whitelisted_values() -> void:
	var projected := Lifecycle.project_status_payload({
		"name": "godot-ai",
		"server_version": VERSION,
		"ws_port": 9500,
		"instance_id": INSTANCE,
		"active_lease_count": 2.0,
		"secret": "drop-me",
	})
	assert_eq(projected.instance_id, INSTANCE)
	assert_eq(projected.active_lease_count, 2)
	assert_false(projected.has("secret"))


func test_status_projection_surfaces_telemetry_enabled() -> void:
	## #913: the tooltip reads the live server's state from this projection,
	## never from EditorSettings — that is what stops the two disagreeing.
	var off := Lifecycle.project_status_payload({
		"name": "godot-ai", "telemetry_enabled": false,
	})
	assert_true(off.has("telemetry_enabled"))
	assert_eq(off.get("telemetry_enabled"), false)
	var on := Lifecycle.project_status_payload({
		"name": "godot-ai", "telemetry_enabled": true,
	})
	assert_eq(on.get("telemetry_enabled"), true)


func test_status_projection_leaves_telemetry_enabled_absent_on_old_backend() -> void:
	## Same absent-stays-absent rule the lease count follows: "too old to
	## publish it" must stay distinguishable from an explicit false, so the
	## dock shows nothing rather than a state it cannot know.
	var projected := Lifecycle.project_status_payload({
		"name": "godot-ai", "server_version": "3.0.6",
	})
	assert_false(projected.has("telemetry_enabled"))


func test_status_projection_rejects_a_non_bool_telemetry_value() -> void:
	## A garbled backend must not push a truthy string into the field the
	## dock renders a privacy claim from.
	var projected := Lifecycle.project_status_payload({
		"name": "godot-ai", "telemetry_enabled": "true",
	})
	assert_false(projected.has("telemetry_enabled"))


func test_replacement_target_match_is_instance_and_version_bound() -> void:
	var target := {"instance_id": INSTANCE, "version": "4.0.1"}
	var live := {
		"reachable": true, "name": "godot-ai", "instance_id": INSTANCE,
		"version": "4.0.1",
	}
	var record := {"instance_nonce": INSTANCE}
	assert_true(Lifecycle._replacement_target_matches(target, live, record))
	live.instance_id = "c".repeat(32)
	assert_false(Lifecycle._replacement_target_matches(target, live, record))


func test_unwritable_capability_directory_blocks_the_launch_with_its_repair() -> void:
	var manager := _manager()
	manager.start_server()
	var episode := manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.PROBE, {"outcome": "free", "baseline_instance_id": ""})
	episode = manager.episode_snapshot()
	var repair := "Godot AI cannot use its private directory C:/x; run Remove-Item"
	assert_true(manager.complete_effect(episode.id, Lifecycle.LAUNCH, {
		"ok": false, "reason": "capability_dir_unwritable", "message": repair,
	}))
	var snapshot := manager.episode_snapshot()
	assert_eq(snapshot.state, Lifecycle.BLOCKED)
	assert_eq(snapshot.reason, "capability_dir_unwritable")
	assert_eq(snapshot.message, repair)
	assert_eq(manager.get_server_pid(), -1, "nothing was spawned")


func test_server_flags_carry_the_startup_report_path() -> void:
	var flags := Lifecycle._server_flags({
		"http_port": 8000, "ws_port": 9500, "pid_file": "/tmp/p.pid", "startup_report": "/tmp/r.json",
	})
	var index := flags.find("--startup-report")
	assert_true(index >= 0, "flag present: %s" % str(flags))
	assert_eq(flags[index + 1], "/tmp/r.json")
	var without := Lifecycle._server_flags({"http_port": 8000, "ws_port": 9500, "pid_file": "/tmp/p.pid"})
	assert_false(without.has("--startup-report"))


func test_launch_failure_carries_the_startup_report() -> void:
	## A server that refused to start dies before its identity is captured;
	## the launch-unproven block must still quote why (the WebSocket port
	## conflict behind two 4.0.3 reports showed only "identity could not be
	## captured" while the report on disk named the port).
	var path := OS.get_user_data_dir().path_join("lifecycle_launch_report_test.json")
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(JSON.stringify({
		"pid": 1, "error": "OSError",
		"message": "WebSocket port 9500 is already in use by another process.", "hint": "",
	}))
	file.close()
	var manager := _manager({"startup_report": path})
	manager.start_server()
	var episode := manager.episode_snapshot()
	assert_true(manager.complete_effect(episode.id, Lifecycle.PROBE, {"outcome": "free", "baseline_instance_id": ""}))
	episode = manager.episode_snapshot()
	assert_true(manager.complete_effect(episode.id, Lifecycle.LAUNCH, {
		"ok": false, "reason": "launch_unproven",
		"message": "The launched process identity could not be captured in 58 attempts over 15.0 s.",
	}))
	var message := str(manager.get_status_dict().message)
	assert_true(message.contains("could not be captured"), message)
	assert_true(message.contains("Server reported: OSError: WebSocket port 9500"), message)
	DirAccess.remove_absolute(path)


## A stand-in for a uvx launcher that refuses to start (#1165). Windows runs
## the .cmd through McpCliExec's cmd.exe wrap; POSIX runs it with /bin/sh.
## Returns the server command a launch plan would carry.
func _fake_launcher(name: String, windows_body: String, posix_body: String) -> Array:
	var windows := OS.get_name() == "Windows"
	var path := OS.get_user_data_dir().path_join(name + (".cmd" if windows else ".sh"))
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(("@echo off\r\n" + windows_body) if windows else posix_body)
	file.close()
	return [path] if windows else ["/bin/sh", path]


func _remove_fake_launcher(command: Array) -> void:
	DirAccess.remove_absolute(str(command[command.size() - 1]))


## The PID of a child of this editor that has already exited, as the launch
## sees a launcher that died at once.
func _exited_child_pid() -> int:
	var pid := OS.create_process(OS.get_executable_path(), ["--headless", "--version"])
	var deadline := Time.get_ticks_msec() + 5000
	while pid > 1 and OS.is_process_running(pid) and Time.get_ticks_msec() < deadline:
		OS.delay_msec(50)
	return pid


func test_first_meaningful_launcher_line_prefers_uv_s_error() -> void:
	var uv := (
		"\n   \nUsing CPython 3.14.0 interpreter at: C:\\Python314\\python.exe\n"
		+ "Resolved 41 packages in 812ms\r\n"
		+ "warning: `VIRTUAL_ENV` does not match the project environment\n"
		+ "\u001b[31merror\u001b[0m: Failed to build `pyyaml==6.0.3`\n"
		+ "  Caused by: The build backend returned an error\n"
	)
	assert_eq(
		Lifecycle.first_meaningful_launcher_line(uv),
		"error: Failed to build `pyyaml==6.0.3`",
	)
	var bounded := Lifecycle.first_meaningful_launcher_line("error: " + "x".repeat(2000), 40)
	assert_eq(bounded.length(), 40, bounded)
	assert_true(bounded.ends_with("…"), bounded)
	assert_eq(Lifecycle.first_meaningful_launcher_line(""), "")
	assert_eq(
		Lifecycle.first_meaningful_launcher_line("Resolved 3 packages in 1ms\n + pyyaml==6.0.3\n"),
		"",
		"progress alone explains nothing",
	)


func test_first_meaningful_launcher_line_carries_the_cause_of_a_resolution_failure() -> void:
	var no_solution := (
		"  × No solution found when resolving tool dependencies:\n"
		+ "  ╰─▶ Because pyyaml==6.0.3 has no usable wheels and building from source is disabled, "
		+ "we can conclude that pyyaml==6.0.3 cannot be used.\n"
	)
	var line := Lifecycle.first_meaningful_launcher_line(no_solution)
	assert_true(line.begins_with("No solution found when resolving tool dependencies: Because pyyaml"), line)
	assert_false(line.contains("\n"), "single line")
	var traceback := (
		"Traceback (most recent call last):\n  File \"x.py\", line 1, in <module>\n"
		+ "ModuleNotFoundError: No module named 'yaml'\n"
	)
	assert_eq(
		Lifecycle.first_meaningful_launcher_line(traceback),
		"ModuleNotFoundError: No module named 'yaml'",
	)
	assert_eq(
		Lifecycle.first_meaningful_launcher_line("Resolved 3 packages\nwarning: cache is read-only\n"),
		"warning: cache is read-only",
		"a warning is quoted only when nothing better was written",
	)


func test_launcher_failure_suffix_quotes_a_launcher_that_refuses_to_start() -> void:
	## The re-check passes `--version`, never the server's flags, so it can
	## neither start a server nor take a port. The fake echoes its arguments
	## into its error line to prove that.
	var command := _fake_launcher(
		"lifecycle_fake_launcher_refuses",
		"echo Resolved 41 packages in 812ms 1>&2\r\necho error: no interpreter for args %* 1>&2\r\nexit /b 1\r\n",
		"printf 'Resolved 41 packages in 812ms\\n' >&2\nprintf 'error: no interpreter for args %s\\n' \"$*\" >&2\nexit 1\n",
	)
	var pid := _exited_child_pid()
	assert_false(OS.is_process_running(pid), "the launch being explained has exited")
	var suffix := Lifecycle.launcher_failure_suffix(command, "", pid)
	_remove_fake_launcher(command)
	assert_eq(suffix, " Launcher reported: error: no interpreter for args --version")


func test_launcher_recheck_uses_the_launch_source_environment() -> void:
	## A dev launch from a worktree prepends its src to PYTHONPATH; the
	## re-check must import the same tree, and the editor's own environment
	## must be restored afterwards.
	var payload := {"worktree_src": "C:/wt/src" if OS.get_name() == "Windows" else "/wt/src", "ambient_pythonpath": ""}
	var environment := Lifecycle.source_environment(payload)
	assert_eq(environment, {"PYTHONPATH": str(payload.worktree_src)})
	payload["ambient_pythonpath"] = "old"
	var separator := ";" if OS.get_name() == "Windows" else ":"
	assert_eq(Lifecycle.source_environment(payload), {"PYTHONPATH": str(payload.worktree_src) + separator + "old"})
	assert_eq(Lifecycle.source_environment({}), {}, "a production launch adds nothing")

	var command := _fake_launcher(
		"lifecycle_fake_launcher_pythonpath",
		"echo error: path %PYTHONPATH% 1>&2\r\nexit /b 1\r\n",
		"printf 'error: path %s\\n' \"$PYTHONPATH\" >&2\nexit 1\n",
	)
	var had_pythonpath := OS.has_environment("PYTHONPATH")
	var before := OS.get_environment("PYTHONPATH")
	var pid := _exited_child_pid()
	var suffix := Lifecycle.launcher_failure_suffix(command, "", pid, {"PYTHONPATH": "mcp_recheck_src"})
	_remove_fake_launcher(command)
	assert_eq(suffix, " Launcher reported: error: path mcp_recheck_src")
	assert_eq(OS.has_environment("PYTHONPATH"), had_pythonpath, "the editor environment is restored")
	assert_eq(OS.get_environment("PYTHONPATH"), before, "the editor environment is restored")


func test_launcher_failure_suffix_stays_silent_when_it_has_nothing_to_explain() -> void:
	var healthy := _fake_launcher(
		"lifecycle_fake_launcher_healthy",
		"echo godot-ai 4.0.0\r\necho Installed 41 packages in 90ms 1>&2\r\nexit /b 0\r\n",
		"printf 'godot-ai 4.0.0\\n'\nprintf 'Installed 41 packages in 90ms\\n' >&2\nexit 0\n",
	)
	var refusing := _fake_launcher(
		"lifecycle_fake_launcher_refuses_again",
		"echo error: refused 1>&2\r\nexit /b 1\r\n",
		"printf 'error: refused\\n' >&2\nexit 1\n",
	)
	var pid := _exited_child_pid()
	assert_eq(
		Lifecycle.launcher_failure_suffix(healthy, "", pid),
		"",
		"a launcher that now works says nothing about why the launch died",
	)
	## The server wrote a startup report, so uv got it running and the
	## report (quoted by startup_report_summary) is the explanation.
	var report := OS.get_user_data_dir().path_join("lifecycle_launcher_report_test.json")
	var file := FileAccess.open(report, FileAccess.WRITE)
	file.store_string('{"pid": 1, "error": "OSError", "message": "port in use", "hint": ""}')
	file.close()
	assert_eq(Lifecycle.launcher_failure_suffix(refusing, report, pid), "")
	DirAccess.remove_absolute(report)
	assert_eq(Lifecycle.launcher_failure_suffix([], "", pid), "", "no command, nothing to re-run")
	assert_eq(Lifecycle.launcher_failure_suffix(refusing, "", 0), "", "no launched process")
	_remove_fake_launcher(healthy)
	_remove_fake_launcher(refusing)


func test_launch_unproven_block_carries_the_launcher_line_to_the_dock() -> void:
	var manager := _manager({"startup_report": OS.get_user_data_dir().path_join("lifecycle_absent_report.json")})
	manager.start_server()
	var episode := manager.episode_snapshot()
	assert_true(manager.complete_effect(episode.id, Lifecycle.PROBE, {"outcome": "free", "baseline_instance_id": ""}))
	episode = manager.episode_snapshot()
	assert_true(manager.complete_effect(episode.id, Lifecycle.LAUNCH, {
		"ok": false, "reason": "launch_unproven",
		"message": (
			"The launched process identity could not be captured in 12 attempts over 15.8 s "
			+ "(pid 3544, creation_identity=unavailable, now alive=no, refusals: not_alive×12)."
			+ " Launcher reported: error: Failed to build `pyyaml==6.0.3`"
		),
	}))
	var status := manager.get_status_dict()
	assert_eq(manager.episode_snapshot().state, Lifecycle.BLOCKED)
	var message := str(status.message)
	assert_true(message.contains("not_alive×12"), message)
	assert_true(message.ends_with("Launcher reported: error: Failed to build `pyyaml==6.0.3`"), message)
	assert_false(message.contains("Server reported"), "no report was written")


func test_prove_payload_carries_the_server_command_for_the_launcher_re_check() -> void:
	var command := ["uvx", "--from", "godot-ai==4.0.0", "godot-ai"]
	var manager := _manager({"server_command": command})
	assert_eq(manager._prove_payload().get("server_command", []), command)


func test_windows_unbound_status_probe_retains_missing_capability_priority() -> void:
	if OS.get_name() != "Windows":
		skip("Windows positive-bind shortcut")
		return
	var port := McpClientConfigurator.suggest_free_port(41000)
	var listener := TCPServer.new()
	var bound := listener.listen(port, "127.0.0.1")
	listener.stop()
	assert_eq(bound, OK, "the test owns and releases an actual loopback port")
	if bound != OK:
		return
	var missing := Lifecycle._probe_with_capability(port, {}, 3000)
	assert_eq(str(missing.error), "missing_capability")
	var result := Lifecycle._probe_with_capability(port, {
		"http": HTTP, "websocket": WS, "instance_nonce": INSTANCE,
	}, 3000)
	assert_false(bool(result.reachable))
	assert_eq(str(result.error), "port_unbound")
	assert_eq(str(result.instance_id), "", "free-port evidence cannot authenticate an instance")
	assert_eq(int(result.status_code), 0, "no HTTP response was claimed")


func test_probe_blocks_on_a_held_websocket_port_before_launch() -> void:
	## Both ports bind together; a held WebSocket port would kill the launch at
	## the server's preflight. The probe names it and the setting instead.
	var ws_port := McpClientConfigurator.suggest_free_port(41000)
	var listener := TCPServer.new()
	assert_eq(listener.listen(ws_port, "127.0.0.1"), OK)
	var http_port := McpClientConfigurator.suggest_free_port(ws_port + 1)
	## A stale record must exercise the HTTP probe rather than bypass it for
	## missing credentials. The held socket remains the real refusal boundary.
	var manager := _StaleCapabilityLifecycle.new()
	manager.configure({"automatic_effects": false})
	var result := manager._effect_probe({
		"http_port": http_port, "expected_version": VERSION,
		"expected_ws_port": ws_port, "timeout_ms": 200,
	})
	listener.stop()
	assert_eq(str(result.outcome), "blocked")
	assert_eq(str(result.reason), "ws_occupied")
	assert_true(str(result.message).contains("WebSocket port %d" % ws_port), result.message)
	assert_true(str(result.message).contains("godot_ai/ws_port"), result.message)
	assert_eq(int(result.target.port), ws_port)
	assert_false(bool(result.target.replaceable))
	assert_false(result.has("transport"), "a held WS port grants no transport")
	## With the WebSocket port free again the same probe reports free.
	var free_result := manager._effect_probe({
		"http_port": http_port, "expected_version": VERSION,
		"expected_ws_port": ws_port, "timeout_ms": 200,
	})
	assert_eq(str(free_result.outcome), "free")
	assert_false(free_result.has("transport"))


func test_status_proof_matches_the_server_side_vectors() -> void:
	## Same vectors as tests/unit/test_status_proof.py: the editor and the
	## Python server must compute identical proofs or no probe ever succeeds.
	var capability := "h".repeat(32)
	var challenge := "0123456789abcdef0123456789abcdef"
	var body := '{"name":"godot-ai"}'.to_utf8_buffer()
	var response := "c803aa2312cd7d3724ba6d36cadb1d669f89c278cb77ad4b12c6384beb9380f3"
	assert_eq(
		Lifecycle.status_request_proof(capability, challenge),
		"c76b6329dc4d16ed09315a4b59bc0a81c91c97a57a924e8822d9a6ba30e23084"
	)
	assert_eq(Lifecycle.status_response_proof(capability, challenge, body), response)
	assert_eq(
		Lifecycle.status_response_proof(capability, challenge, PackedByteArray()),
		"9b4abd9c42686899f3e965986f8c63bfbab0a4beef061c8368b0793d2de43812"
	)
	assert_eq(Lifecycle.status_request_proof("", challenge), "", "no capability, no proof")


func test_status_response_is_believed_only_with_its_proof() -> void:
	## #1339: a 200 with a perfect body proves nothing. Only the holder of
	## the record's capability can bind that body to this probe's challenge.
	var capability := "h".repeat(32)
	var challenge := "0123456789abcdef0123456789abcdef"
	var body := '{"name":"godot-ai"}'.to_utf8_buffer()
	var proof := Lifecycle.status_response_proof(capability, challenge, body)
	assert_true(Lifecycle.status_response_proves(capability, challenge, body, {"X-Godot-AI-Status-Proof": proof}), "header names are case-insensitive")
	assert_false(Lifecycle.status_response_proves(capability, challenge, body, {}), "no proof")
	assert_false(Lifecycle.status_response_proves(capability, challenge, body, {"x-godot-ai-status-proof": ""}))
	assert_false(Lifecycle.status_response_proves(capability, challenge, body, {"x-godot-ai-status-proof": proof.to_upper()}))
	assert_false(Lifecycle.status_response_proves("x".repeat(32), challenge, body, {"x-godot-ai-status-proof": proof}), "another capability")
	assert_false(Lifecycle.status_response_proves(capability, "f".repeat(32), body, {"x-godot-ai-status-proof": proof}), "a replayed reply")
	assert_false(Lifecycle.status_response_proves(capability, challenge, '{"name":"godot-ai" }'.to_utf8_buffer(), {"x-godot-ai-status-proof": proof}), "an altered body")


func test_pre_proof_refusal_is_wording_only_and_needs_the_servers_own_code() -> void:
	var refusal := '{"error":{"code":"TRANSPORT_AUTH_REQUIRED","message":"x"}}'.to_utf8_buffer()
	assert_true(Lifecycle.is_pre_proof_refusal(401, {"Content-Type": "application/json"}, refusal))
	assert_false(Lifecycle.is_pre_proof_refusal(401, {"X-Godot-AI-Status-Proof-Version": "1"}, refusal), "a current server refusing a stale record")
	assert_false(Lifecycle.is_pre_proof_refusal(403, {}, refusal))
	assert_false(Lifecycle.is_pre_proof_refusal(401, {}, "nope".to_utf8_buffer()))
	assert_false(Lifecycle.is_pre_proof_refusal(401, {}, '{"error":"TRANSPORT_AUTH_REQUIRED"}'.to_utf8_buffer()))
	var record := {"http": "token", "websocket": "ws", "instance_nonce": "abc"}
	var detail := Lifecycle._record_probe_failure_detail(
		record, {"reachable": false, "error": "http_401", "pre_proof_server": true}
	)
	assert_true(detail.begins_with("an older Godot AI server holds this port and cannot prove its identity"), detail)
	assert_true(detail.ends_with("then click Restart"), detail)
	assert_eq(
		Lifecycle._record_probe_failure_detail(record, {"reachable": false, "error": "unproven_listener"}),
		"a godot-ai record for this port exists, but the listener could not prove it holds that record's credential"
	)
	## An owned older server that refused the bearer keeps the older-server
	## guidance, without claiming no credential was sent.
	var refused := Lifecycle._record_probe_failure_detail(
		record, {"reachable": false, "error": "http_401", "pre_proof_server": true, "legacy_bearer": true}
	)
	assert_true(refused.begins_with("an older Godot AI server holds this port, but it did not accept this port's record (http_401)"), refused)
	assert_false(refused.contains("will not send"), refused)
	assert_true(refused.ends_with("then click Restart"), refused)
	## The refusal's shape alone never makes the occupant adoptable or
	## replaceable; only an authenticated status does.
	var blocked := Lifecycle._blocked_probe_result("occupied", 8000, {"error": "http_401", "pre_proof_server": true}, false, detail)
	assert_false(bool(blocked.target.replaceable))
	assert_true(Lifecycle._occupant_identity_unproven(record, {"reachable": false, "pre_proof_server": true}))


func test_occupied_block_names_why_the_record_did_not_authenticate() -> void:
	## "Held by another process" hid the interesting fact: a godot-ai record
	## existed for the port and its authenticated probe failed. Say why.
	var record := {"http": "token", "websocket": "ws", "instance_nonce": "abc"}
	assert_eq(
		Lifecycle._record_probe_failure_detail(record, {"reachable": false, "error": "connect_timeout"}),
		"a godot-ai record for this port exists, but its status probe failed: connect_timeout"
	)
	assert_eq(
		Lifecycle._record_probe_failure_detail(record, {"reachable": true, "name": "godot-ai", "instance_id": "other", "error": ""}),
		"a godot-ai record for this port exists, but it belongs to a different server instance"
	)
	assert_eq(Lifecycle._record_probe_failure_detail({}, {"error": "connect_timeout"}), "", "no record, nothing to explain")
	var result := Lifecycle._blocked_probe_result(
		"occupied", 8000, {"error": "connect_timeout"}, false,
		"a godot-ai record for this port exists, but its status probe failed: connect_timeout"
	)
	assert_true(str(result.message).begins_with("Port 8000 is occupied by another process (a godot-ai record"), result.message)
	assert_false(bool(result.target.replaceable))
	var plain := Lifecycle._blocked_probe_result("occupied", 8000, {})
	assert_eq(str(plain.message), "Port 8000 is occupied by another process.")


func test_unproven_occupant_is_a_record_plus_a_failed_probe() -> void:
	## Only "a record names the port and the probe through it did not complete"
	## leaves the occupant unproven. No record, or a listener that answered as
	## something else, is a definitive answer.
	var record := {"http": "token", "websocket": "ws", "instance_nonce": "abc"}
	assert_true(Lifecycle._occupant_identity_unproven(record, {"reachable": false, "error": "response_timeout"}))
	assert_false(Lifecycle._occupant_identity_unproven({}, {"reachable": false, "error": "connect_timeout"}))
	assert_false(Lifecycle._occupant_identity_unproven(record, {"reachable": true, "name": "other", "instance_id": ""}))
	assert_false(Lifecycle._occupant_identity_unproven(record, {"reachable": true, "name": "godot-ai", "instance_id": "other"}))


func test_probe_marks_a_record_backed_silent_listener_unproven() -> void:
	## A listener that accepts the connection but never answers is the
	## half-dead shape: the record names the port, the probe through it fails.
	## The probe says so and grants nothing.
	var port := McpClientConfigurator.suggest_free_port(41000)
	var listener := TCPServer.new()
	assert_eq(listener.listen(port, "127.0.0.1"), OK)
	var manager := _StaleCapabilityLifecycle.new()
	manager.configure({"automatic_effects": false})
	var result := manager._effect_probe({
		"http_port": port, "expected_version": VERSION, "expected_ws_port": 9500, "timeout_ms": 200,
	})
	listener.stop()
	assert_eq(str(result.outcome), "blocked")
	assert_eq(str(result.reason), "occupied")
	assert_true(bool(result.get("transient", false)), result.message)
	assert_true(str(result.message).contains("its status probe failed"), result.message)
	assert_false(bool(result.target.replaceable))
	assert_eq(int(result.target.port), port)
	## Without a record the same silence says nothing about who holds the
	## port, so the block stays final.
	var bare_port := McpClientConfigurator.suggest_free_port(port + 1)
	listener = TCPServer.new()
	assert_eq(listener.listen(bare_port, "127.0.0.1"), OK)
	var bare := _NoRecordLifecycle.new()
	bare.configure({"automatic_effects": false})
	var unrecorded := bare._effect_probe({
		"http_port": bare_port, "expected_version": VERSION, "expected_ws_port": 9500, "timeout_ms": 200,
	})
	listener.stop()
	assert_eq(str(unrecorded.outcome), "blocked")
	assert_false(bool(unrecorded.get("transient", false)), "no record, nothing to re-probe on")
	assert_false(bool(unrecorded.target.replaceable))


func test_startup_report_summary_quotes_the_server_failure() -> void:
	var path := OS.get_user_data_dir().path_join("lifecycle_startup_report_test.json")
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(
		'{"pid": 1, "error": "PermissionError", "message": "denied\\nsecond", "hint": "run Remove-Item"}'
	)
	file.close()
	assert_eq(
		Lifecycle.startup_report_summary(path),
		" Server reported: PermissionError: denied second run Remove-Item"
	)
	assert_true(Lifecycle.startup_report_summary(path, 30).length() <= 30, "bounded")
	file = FileAccess.open(path, FileAccess.WRITE)
	file.store_string("not json")
	file.close()
	assert_eq(Lifecycle.startup_report_summary(path), "")
	DirAccess.remove_absolute(path)
	assert_eq(Lifecycle.startup_report_summary(path), "")
	assert_eq(Lifecycle.startup_report_summary(""), "")


func test_launch_unproven_message_summarises_the_refusals() -> void:
	var manager := Lifecycle.new()
	var message := manager._launch_unproven_message(
		2147480000, ["not_alive", "not_alive", "unbranded"], 15200
	)
	assert_true(message.contains("3 attempts over 15.2 s"), message)
	assert_true(message.contains("pid 2147480000"), message)
	assert_true(message.contains("now alive=no"), message)
	assert_true(message.contains("not_alive×2, unbranded×1"), message)
	assert_false(message.contains("command:"), "raw command lines must not enter diagnostics")
	var empty := manager._launch_unproven_message(2147480000, [], 0)
	assert_true(empty.contains("none recorded"), empty)


func test_snapshot_evidence_covers_each_capture_stage_and_fixed_category() -> void:
	var rows := [
		{"pid": 4242, "parent_pid": 0, "identity": "creation|private command", "commandline": "private command"},
	]
	var snapshot := McpPortResolver.parse_process_snapshot(JSON.stringify(rows), 4242)
	for stage in Lifecycle.IDENTITY_CAPTURE_STAGES:
		var success := Lifecycle._snapshot_evidence(stage, 4242, snapshot, [], 2, 17)
		assert_eq(success.stage, stage)
		assert_eq(success.category, "", "successful captures carry no failure category")
		assert_eq(success.detail, "", "successful captures carry no collector detail")
		assert_eq(success.creation_identity, "creation")
		assert_eq(success.attempt, 2)
		assert_eq(success.elapsed_ms, 17)
	var cases := [
		["shell_exit", -1, "process_query"],
		["snapshot_json", -1, "json_shape"],
		["row_identity", 1, "ancestor_capture"],
	]
	for item in cases:
		var diagnostics: Array = [{
			"category": item[0], "stage": "single", "depth": item[1],
			"elapsed_ms": 1, "count": 1,
		}]
		var failure := Lifecycle._snapshot_evidence("final_server", 4242, snapshot, diagnostics, 3, 19)
		assert_eq(failure.stage, "final_server")
		assert_eq(failure.category, item[2])
		assert_eq(failure.detail, item[0], "the collector's own refusal is retained")
		assert_eq(failure.depth, item[1])
		assert_false(JSON.stringify(failure).contains("private command"))
	var unknown := Lifecycle._snapshot_evidence(
		"launch", 4242, {"capture_error": true},
		[{"category": "private-canary", "stage": "single", "depth": -1, "elapsed_ms": 1, "count": 1}],
		1, 0,
	)
	assert_eq(unknown.category, "unknown", "an unrecognized refusal is not given a known category")
	assert_eq(unknown.detail, "unknown")
	assert_false(JSON.stringify(unknown).contains("private-canary"))
	var mismatch := Lifecycle._snapshot_evidence(
		"first_server", 4242, snapshot, [], 1, 0, "identity_mismatch"
	)
	assert_eq(mismatch.category, "identity_mismatch")


func test_proof_timeout_message_names_stage_category_identity_and_attempt() -> void:
	var manager := Lifecycle.new()
	manager._episode["snapshot_diagnostic"] = {
		"stage": "first_server", "category": "json_shape", "pid": 4242,
		"creation_identity": "creation|private command", "attempt": 3, "elapsed_ms": 19,
	}
	var message := manager._snapshot_diagnostic_sentence()
	assert_true(message.contains("stage=first_server"), message)
	assert_true(message.contains("category=json_shape"), message)
	assert_true(message.contains("pid=4242"), message)
	assert_true(message.contains("creation_identity=creation"), message)
	assert_true(message.contains("attempt=3"), message)
	assert_true(message.contains("elapsed_ms=19"), message)
	assert_false(message.contains("private command"), message)
	assert_false(message.contains("detail="), "no collector detail was recorded")
	manager._episode["snapshot_diagnostic"]["category"] = "ancestor_capture"
	manager._episode["snapshot_diagnostic"]["detail"] = "row_identity"
	manager._episode["snapshot_diagnostic"]["depth"] = 2
	message = manager._snapshot_diagnostic_sentence()
	assert_true(message.contains("category=ancestor_capture detail=row_identity depth=2"), message)
	manager._episode["snapshot_diagnostic"]["detail"] = "private-canary"
	message = manager._snapshot_diagnostic_sentence()
	assert_true(message.contains("detail=unknown"), message)
	assert_false(message.contains("private-canary"), message)


func test_reused_ancestor_capture_is_retargeted_to_the_launcher() -> void:
	var rows := [
		{"pid": 4242, "parent_pid": 4241, "identity": "worker-creation|worker", "commandline": "worker"},
		{"pid": 4241, "parent_pid": 0, "identity": "launcher-creation|launcher", "commandline": "launcher"},
	]
	var snapshot := McpPortResolver.parse_process_snapshot(JSON.stringify(rows), 4242)
	var worker_capture := {
		"snapshot": snapshot,
		"diagnostic": {
			"stage": "launch", "category": "", "pid": 4242,
			"creation_identity": "worker-creation", "attempt": 4, "elapsed_ms": 23,
		},
	}
	var launcher_capture := Lifecycle._retarget_snapshot_capture(worker_capture, "launch", 4241)
	assert_eq(launcher_capture.diagnostic.pid, 4241)
	assert_eq(launcher_capture.diagnostic.creation_identity, "launcher-creation")
	assert_eq(launcher_capture.diagnostic.attempt, 4)
	assert_eq(launcher_capture.diagnostic.elapsed_ms, 23)
func test_pre_v4_version_is_read_only_from_a_godot_ai_3x_claim() -> void:
	assert_eq(Lifecycle.pre_v4_version_from_status({"name": "godot-ai", "server_version": "3.2.4"}), "3.2.4")
	assert_eq(Lifecycle.pre_v4_version_from_status({"name": "godot-ai", "server_version": "4.0.2"}), "")
	assert_eq(Lifecycle.pre_v4_version_from_status({"name": "other", "server_version": "3.2.4"}), "")
	assert_eq(Lifecycle.pre_v4_version_from_status({"name": "godot-ai", "server_version": "3.2.4 <b>x</b>"}), "")
	for malformed in ["3.", "3..2", "3.2.", "3.2.4.", "3.-1", "3"]:
		assert_eq(
			Lifecycle.pre_v4_version_from_status({"name": "godot-ai", "server_version": malformed}),
			"",
			"malformed version must not be trusted: %s" % malformed
		)
	assert_eq(Lifecycle.pre_v4_version_from_status({"name": "godot-ai", "server_version": "3.10.12"}), "3.10.12")
	assert_eq(Lifecycle.pre_v4_version_from_status({"name": "godot-ai"}), "")
	assert_eq(Lifecycle.pre_v4_version_from_status("not a dictionary"), "")
	assert_eq(Lifecycle.pre_v4_version_from_status(null), "")


func test_stale_pre_v4_block_is_worded_but_never_replaceable() -> void:
	var manager := _manager()
	manager.start_server()
	var episode := manager.episode_snapshot()
	var message := Lifecycle.stale_pre_v4_message(8000, "3.2.4")
	assert_true(message.contains("Godot AI 3.2.4 server"), message)
	assert_true(message.contains("Quit and relaunch"), message)
	assert_true(message.contains("click Reload Plugin"), "names the button this non-replaceable state shows")
	assert_true(manager.complete_effect(episode.id, Lifecycle.PROBE, {
		"outcome": "blocked",
		"reason": "occupied",
		"message": message,
		"target": {
			"instance_id": "",
			"version": "",
			"port": 8000,
			"replaceable": false,
			"hint": Lifecycle.STALE_PRE_V4_HINT,
		},
	}))
	var status := manager.get_status_dict()
	assert_eq(status.state, McpServerState.FOREIGN_PORT)
	assert_eq(status.blocked_hint, Lifecycle.STALE_PRE_V4_HINT)
	assert_eq(status.message, message)
	assert_false(bool(status.can_recover_incompatible), "an unauthenticated occupant is never recoverable")
	assert_false(manager.request_replacement(), "the untrusted peek must never mint replacement authority")
	assert_eq(manager.get_status_dict().blocked_hint, Lifecycle.STALE_PRE_V4_HINT)


const PACKAGE := "Claude_pzs8sxrjxfjjc"
const PACKAGED_SUBPATH := "LocalCache/Local/godot-ai/capabilities"


## A fresh fake `%LOCALAPPDATA%` with an empty `Packages` directory.
func _packaged_root(label: String) -> String:
	var root := OS.get_user_data_dir().path_join("lifecycle_packaged_client_%s" % label)
	_remove_tree(root)
	DirAccess.make_dir_recursive_absolute(root.path_join("Packages"))
	return root


## Creates `Packages/<package>/LocalCache/Local/godot-ai/capabilities`.
func _redirected_capabilities(root: String, package_name: String) -> String:
	var capabilities := root.path_join("Packages").path_join(package_name).path_join(PACKAGED_SUBPATH)
	DirAccess.make_dir_recursive_absolute(capabilities)
	return capabilities


## Not a record: bytes no reader would accept (oversize, not JSON), so the
## diagnostic can only report it by never reading it.
func _write_unreadable_record(path: String) -> void:
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string("not a capability record ".repeat(64))
	file.close()
	if OS.get_name() != "Windows":
		FileAccess.set_unix_permissions(path, 0)


## Removes a fixture tree without following any link inside it.
func _remove_tree(path: String) -> void:
	var dir := DirAccess.open(path)
	if dir == null:
		return
	dir.include_hidden = true
	for file_name in dir.get_files():
		DirAccess.remove_absolute(path.path_join(file_name))
	for dir_name in dir.get_directories():
		var child := path.path_join(dir_name)
		if dir.is_link(child):
			if DirAccess.remove_absolute(child) != OK and OS.get_name() == "Windows":
				OS.execute("cmd", ["/c", "rmdir", child.replace("/", "\\")])
		else:
			_remove_tree(child)
	DirAccess.remove_absolute(path)


func test_packaged_client_record_folder_finds_a_redirected_record_without_reading_it() -> void:
	var root := _packaged_root("found")
	## Decoys: a package with no godot-ai folder, and one whose redirected
	## folder holds only another port's record.
	DirAccess.make_dir_recursive_absolute(root.path_join("Packages/Microsoft.Decoy_8wekyb3d8bbwe/LocalCache/Local"))
	var other := _redirected_capabilities(root, "Other.Client_abc123")
	_write_unreadable_record(other.path_join("http-9000.json"))
	var capabilities := _redirected_capabilities(root, PACKAGE)
	var record := capabilities.path_join("http-8000.json")
	_write_unreadable_record(record)
	var expected := root.simplify_path().path_join("Packages").path_join(PACKAGE).path_join("LocalCache/Local/godot-ai")
	assert_eq(McpTransportCapability.packaged_client_record_folder(8000, root), expected)
	assert_eq(
		McpTransportCapability.packaged_client_record_folder(9000, root),
		root.simplify_path().path_join("Packages/Other.Client_abc123/LocalCache/Local/godot-ai"),
	)
	assert_eq(McpTransportCapability.packaged_client_record_folder(8001, root), "", "no record for this port")
	assert_true(
		DirAccess.get_files_at(capabilities).has(record.get_file()),
		"the diagnostic never removes or moves the record",
	)
	_remove_tree(root)


func test_packaged_client_record_folder_requires_the_exact_shape() -> void:
	assert_eq(McpTransportCapability.packaged_client_record_folder(8000, ""), "")
	assert_eq(McpTransportCapability.packaged_client_record_folder(8000, "relative/root"), "")
	var root := _packaged_root("shape")
	assert_eq(McpTransportCapability.packaged_client_record_folder(8000, root), "", "empty Packages")
	assert_eq(McpTransportCapability.packaged_client_record_folder(0, root), "")
	assert_eq(McpTransportCapability.packaged_client_record_folder(65536, root), "")
	## Roaming is not where %LOCALAPPDATA% writes are redirected.
	var roaming := root.path_join("Packages/Roaming.Client_x/LocalCache/Roaming/godot-ai/capabilities")
	DirAccess.make_dir_recursive_absolute(roaming)
	_write_unreadable_record(roaming.path_join("http-8000.json"))
	assert_eq(McpTransportCapability.packaged_client_record_folder(8000, root), "")
	## A directory named like the record is not a record.
	DirAccess.make_dir_recursive_absolute(_redirected_capabilities(root, PACKAGE).path_join("http-8000.json"))
	assert_eq(McpTransportCapability.packaged_client_record_folder(8000, root), "")
	_remove_tree(root)
	assert_eq(McpTransportCapability.packaged_client_record_folder(8000, root), "", "no LOCALAPPDATA tree")


## A directory junction on Windows (no admin rights needed), `ln -s` elsewhere.
## "Created" is decided without `is_link`, which the walk relies on, so a
## broken `is_link` fails the test instead of skipping it.
func _make_dir_link(target: String, link: String) -> bool:
	var rc := -1
	if OS.get_name() == "Windows":
		rc = OS.execute("cmd", ["/c", "mklink", "/J", link.replace("/", "\\"), target.replace("/", "\\")])
	else:
		rc = OS.execute("ln", ["-s", target, link])
	return rc == 0 and DirAccess.dir_exists_absolute(link)


func test_packaged_client_record_folder_never_follows_a_link() -> void:
	var root := _packaged_root("links")
	var elsewhere := OS.get_user_data_dir().path_join("lifecycle_packaged_client_elsewhere")
	_remove_tree(elsewhere)
	var real_capabilities := elsewhere.path_join(PACKAGE).path_join(PACKAGED_SUBPATH)
	DirAccess.make_dir_recursive_absolute(real_capabilities)
	_write_unreadable_record(real_capabilities.path_join("http-8000.json"))
	## A linked package folder, then a linked `godot-ai` below a real package.
	if not _make_dir_link(elsewhere.path_join(PACKAGE), root.path_join("Packages/Linked.Package_x")):
		_remove_tree(root)
		_remove_tree(elsewhere)
		skip("could not create a symlink or junction on this platform")
		return
	assert_eq(McpTransportCapability.packaged_client_record_folder(8000, root), "", "linked package folder")
	var local := root.path_join("Packages/Linked.GodotAi_y/LocalCache/Local")
	DirAccess.make_dir_recursive_absolute(local)
	assert_true(_make_dir_link(
		elsewhere.path_join(PACKAGE).path_join("LocalCache/Local/godot-ai"), local.path_join("godot-ai")
	), "second link fixture")
	assert_eq(McpTransportCapability.packaged_client_record_folder(8000, root), "", "linked godot-ai folder")
	_remove_tree(root)
	_remove_tree(elsewhere)


func test_occupied_probe_without_a_record_names_the_packaged_client_copy() -> void:
	var http_port := McpClientConfigurator.suggest_free_port(41000)
	var listener := TCPServer.new()
	assert_eq(listener.listen(http_port, "127.0.0.1"), OK)
	var root := _packaged_root("probe")
	_write_unreadable_record(_redirected_capabilities(root, PACKAGE).path_join("http-%d.json" % http_port))
	var manager := _PackagedClientLifecycle.new()
	manager.configure({"automatic_effects": false})
	manager.local_app_data = root
	var payload := {
		"http_port": http_port, "expected_version": VERSION,
		"expected_ws_port": 0, "timeout_ms": 200,
	}
	var result := manager._effect_probe(payload)
	assert_eq(str(result.outcome), "blocked")
	assert_eq(str(result.reason), "occupied")
	assert_eq(str(result.target.get("hint", "")), Lifecycle.PACKAGED_CLIENT_RECORD_HINT)
	var message := str(result.message)
	assert_true(message.begins_with("Port %d is occupied by another process." % http_port), message)
	assert_true(message.contains(PACKAGE), message)
	assert_true(message.contains("LocalCache"), message)
	assert_true(message.contains("Reload Plugin"), message)
	assert_true(message.contains("check which process holds the port"), "the copy is a clue, not proof")
	assert_true(message.contains("wait until the port is free"), message)
	assert_false(bool(result.target.replaceable), "a hidden record grants no replacement authority")
	assert_false(result.has("transport"), "a hidden record grants no transport")
	## A readable shared record means the record is not hidden: no hint.
	manager.record = {"http": HTTP, "websocket": WS, "instance_nonce": INSTANCE}
	var with_record := manager._effect_probe(payload)
	assert_eq(str(with_record.outcome), "blocked")
	assert_false(with_record.target.has("hint"), str(with_record.target))
	## No redirected copy: the plain message, unchanged.
	manager.record = {}
	_remove_tree(root)
	var plain := manager._effect_probe(payload)
	listener.stop()
	assert_eq(str(plain.outcome), "blocked")
	assert_false(plain.target.has("hint"), str(plain.target))
	assert_eq(str(plain.message), "Port %d is occupied by another process." % http_port)


func test_packaged_client_hint_reaches_the_status_snapshot_without_authority() -> void:
	var root := _packaged_root("status")
	_write_unreadable_record(_redirected_capabilities(root, PACKAGE).path_join("http-8000.json"))
	var blocked := Lifecycle._blocked_probe_result("occupied", 8000, {})
	Lifecycle.apply_packaged_client_record_hint(blocked, 8000, root)
	_remove_tree(root)
	assert_eq(str(blocked.target.get("hint", "")), Lifecycle.PACKAGED_CLIENT_RECORD_HINT)
	var manager := _manager()
	manager.start_server()
	var episode := manager.episode_snapshot()
	assert_true(manager.complete_effect(episode.id, Lifecycle.PROBE, blocked))
	var status := manager.get_status_dict()
	assert_eq(status.state, McpServerState.FOREIGN_PORT)
	assert_eq(status.blocked_hint, Lifecycle.PACKAGED_CLIENT_RECORD_HINT)
	assert_true(str(status.message).contains(PACKAGE), status.message)
	assert_false(bool(status.can_recover_incompatible))
	assert_false(manager.request_replacement(), "an existence check must never mint replacement authority")


func test_packaged_client_diagnostic_is_windows_only_in_production() -> void:
	var manager := Lifecycle.new()
	if OS.get_name() == "Windows":
		assert_eq(
			manager._packaged_client_local_app_data(),
			OS.get_environment("LOCALAPPDATA").strip_edges(),
		)
	else:
		assert_eq(manager._packaged_client_local_app_data(), "", "no packaged-client lookup off Windows")
	var blocked := Lifecycle._blocked_probe_result("occupied", 8000, {})
	var before := blocked.duplicate(true)
	Lifecycle.apply_packaged_client_record_hint(blocked, 8000, "")
	assert_eq(blocked, before, "an empty root leaves the block untouched")


func test_launch_reached_port_wait_reads_only_this_launch_s_wait_phase() -> void:
	var path := OS.get_user_data_dir().path_join("lifecycle_port_wait_phase_test.json")
	assert_false(Lifecycle.launch_reached_port_wait(path, "launch-1"), "no report yet")
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string('{"pid": 4242, "phase": "waiting_for_port", "port": 8000, "label": "HTTP", "launch_id": "launch-1"}')
	file.close()
	assert_true(Lifecycle.launch_reached_port_wait(path, "launch-1"))
	assert_false(
		Lifecycle.launch_reached_port_wait(path, "launch-2"),
		"a stale report from an earlier launch must never pass for this one"
	)
	assert_false(Lifecycle.launch_reached_port_wait(path, ""), "an unnamed launch matches nothing")
	assert_eq(Lifecycle.startup_report_summary(path), "", "a phase is not a failure to quote")
	file = FileAccess.open(path, FileAccess.WRITE)
	file.store_string('{"pid": 4242, "phase": "waiting_for_port", "port": 8000}')
	file.close()
	assert_false(Lifecycle.launch_reached_port_wait(path, "launch-1"), "a report without a launch id")
	file = FileAccess.open(path, FileAccess.WRITE)
	file.store_string('{"pid": 4242, "error": "OSError", "message": "port 8000 is already in use", "launch_id": "launch-1"}')
	file.close()
	assert_false(Lifecycle.launch_reached_port_wait(path, "launch-1"), "the failure that replaced the phase")
	assert_true(Lifecycle.startup_report_summary(path).contains("already in use"))
	file = FileAccess.open(path, FileAccess.WRITE)
	file.store_string("not json")
	file.close()
	assert_false(Lifecycle.launch_reached_port_wait(path, "launch-1"))
	DirAccess.remove_absolute(path)
	assert_false(Lifecycle.launch_reached_port_wait("", "launch-1"))


func test_windows_ipv6_only_plan_blocks_before_effects() -> void:
	if OS.get_name() != "Windows":
		skip("Windows-only bind restriction")
		return
	var manager := _manager({"allow_hosts": "fd00::/8"})
	var effects: Array = []
	var finished: Array = []
	manager.startup_finished.connect(func(path): finished.append(path))
	manager.effect_requested.connect(func(_id, kind, _payload): effects.append(kind))
	manager.start_server()
	var episode := manager.episode_snapshot()
	assert_eq(episode.state, Lifecycle.BLOCKED)
	assert_eq(episode.reason, "unsupported_remote_access")
	assert_true(str(episode.message).contains("clear Allow remote hosts"))
	assert_true(effects.is_empty(), "unsupported endpoint must not probe or spawn")
	assert_eq(finished, ["blocked:unsupported_remote_access"])


func test_unsupported_restart_clears_prior_authority_before_refusal() -> void:
	if OS.get_name() != "Windows":
		skip("Windows-only bind restriction")
		return
	var manager := _manager()
	_complete_adoption(manager)
	manager._replacement_authorization = Authority.ReplacementAuthorization.new(
		INSTANCE, VERSION, 8000, Time.get_ticks_msec() + 60000)
	assert_false(manager.authority_snapshot().transport.is_empty())
	assert_true(manager.authority_snapshot().replacement_available)
	manager._plan["allow_hosts"] = "fd00::/8"
	var effects: Array = []
	manager.effect_requested.connect(func(_id, kind, _payload): effects.append(kind))
	manager.start_server()
	assert_eq(manager.authority_snapshot().transport, {})
	assert_false(manager.authority_snapshot().replacement_available)
	assert_eq(manager._probe_current_transport(), {})
	assert_true(manager.is_connection_blocked())
	assert_eq(manager.get_status_dict().state, McpServerState.UNSUPPORTED_CONFIG)
	assert_true(effects.is_empty(), "unsupported restart must not probe or spawn")


func test_endpoint_recovery_snapshot_is_coherent_at_publication() -> void:
	var manager := _manager()
	_complete_adoption(manager)
	manager._endpoint_recovery_attempts = Lifecycle.ENDPOINT_RECOVERY_DELAYS_SECONDS.size() - 1
	var snapshots: Array[Dictionary] = []
	manager.snapshot_changed.connect(func(snapshot: Dictionary): snapshots.append(snapshot))
	manager.transport_lost("socket closed")
	assert_eq(snapshots.size(), 1)
	assert_eq(snapshots[0].reason, "endpoint_lost")
	assert_true(snapshots[0].recovery_pending, "the final scheduled retry is still pending")
	assert_eq(int(snapshots[0].recovery_attempt), 5)
	assert_true(manager.recover_lost_endpoint(int(snapshots[0].episode_id)))
	assert_false(manager.get_status_dict().recovery_pending)
	assert_true(manager.complete_effect(manager.episode_snapshot().id, Lifecycle.PROBE, {
		"outcome": "compatible", "version": VERSION, "transport": _transport(),
	}))
	assert_eq(manager.get_status_dict().reason, "")
	snapshots.clear()
	manager.transport_lost("socket closed again")
	assert_eq(snapshots.size(), 1)
	assert_eq(snapshots[0].reason, "endpoint_lost")
	assert_false(snapshots[0].recovery_pending, "exhaustion must not advertise a sixth retry")
	assert_false(manager.recover_lost_endpoint(int(snapshots[0].episode_id)))


func test_superseded_endpoint_recovery_snapshot_is_not_pending() -> void:
	var manager := _manager()
	_complete_adoption(manager)
	manager.transport_lost("socket closed")
	var old_episode := int(manager.get_status_dict().episode_id)
	manager.detach_server()
	assert_false(manager.get_status_dict().recovery_pending)
	assert_false(manager.recover_lost_endpoint(old_episode))
	assert_eq(manager.get_status_dict().episode_state, Lifecycle.DORMANT)


func _unproven_occupant(message := "peer slow") -> Dictionary:
	return {
		"outcome": "blocked", "reason": "occupied", "message": message, "transient": true,
		"target": {"instance_id": "", "version": "", "port": 8000, "replaceable": false},
	}


func test_unproven_occupant_is_reprobed_on_the_endpoint_budget_then_stays_blocked() -> void:
	## A record plus a failed probe identifies nobody. The block is re-probed
	## on the same five attempts as a lost endpoint (#962), never longer, and
	## never grants replacement authority.
	var manager := _manager()
	manager.start_server()
	assert_true(manager.complete_effect(manager.episode_snapshot().id, Lifecycle.PROBE, _unproven_occupant()))
	var snapshot := manager.get_status_dict()
	assert_eq(snapshot.episode_state, Lifecycle.BLOCKED)
	assert_eq(snapshot.reason, "occupied", "the block keeps the probed cause")
	assert_eq(snapshot.state, McpServerState.FOREIGN_PORT)
	assert_true(snapshot.recovery_pending, "an unproven occupant is re-probed")
	assert_eq(int(snapshot.recovery_attempt), 1)
	assert_contains(str(snapshot.message), "attempt 1 of 5")
	assert_false(manager.authorize_replacement(100, 10))
	assert_false(manager.can_recover_incompatible_server())
	var limit := Lifecycle.ENDPOINT_RECOVERY_DELAYS_SECONDS.size()
	## Attempts two to five each re-probe exactly as a start does.
	for attempt in range(2, limit + 1):
		assert_true(manager.recover_lost_endpoint(int(manager.episode_snapshot().id)))
		assert_eq(manager.episode_snapshot().phase, Lifecycle.PROBE)
		assert_true(manager.complete_effect(manager.episode_snapshot().id, Lifecycle.PROBE, _unproven_occupant()))
		assert_eq(int(manager.get_status_dict().recovery_attempt), attempt)
		assert_true(manager.get_status_dict().recovery_pending)
	## The next unproven result spends the budget: the block stays for the user.
	assert_true(manager.recover_lost_endpoint(int(manager.episode_snapshot().id)))
	assert_true(manager.complete_effect(manager.episode_snapshot().id, Lifecycle.PROBE, _unproven_occupant()))
	snapshot = manager.get_status_dict()
	assert_eq(snapshot.episode_state, Lifecycle.BLOCKED)
	assert_eq(snapshot.reason, "occupied")
	assert_false(snapshot.recovery_pending, "no attempt past the budget is scheduled")
	assert_eq(int(snapshot.recovery_attempt), limit)
	assert_contains(str(snapshot.message), "gave up after 5 attempts")
	assert_contains(str(snapshot.message), "once the port is free or its server answers")
	assert_false(manager.recover_lost_endpoint(int(manager.episode_snapshot().id)))
	assert_false(manager.authorize_replacement(100, 10), "an exhausted re-probe still mints no authority")
	assert_false(manager.can_recover_incompatible_server())


func test_unproven_occupant_reprobe_ends_once_the_occupant_answers() -> void:
	var manager := _manager()
	manager.start_server()
	assert_true(manager.complete_effect(manager.episode_snapshot().id, Lifecycle.PROBE, _unproven_occupant()))
	assert_true(manager.get_status_dict().recovery_pending)
	assert_true(manager.recover_lost_endpoint(int(manager.episode_snapshot().id)))
	## The next probe gets a definitive answer: a foreign process stays blocked.
	assert_true(manager.complete_effect(manager.episode_snapshot().id, Lifecycle.PROBE, {
		"outcome": "blocked", "reason": "occupied", "message": "foreign process",
		"target": {"instance_id": "", "version": "", "port": 8000, "replaceable": false},
	}))
	assert_false(manager.get_status_dict().recovery_pending, "a foreign occupant waits for Restart")
	assert_eq(int(manager.get_status_dict().recovery_attempt), 1, "a definitive answer spends no attempt")
	assert_eq(str(manager.get_status_dict().message), "foreign process")
	assert_false(manager.recover_lost_endpoint(int(manager.episode_snapshot().id)))
	assert_false(manager.authorize_replacement(100, 10))
	assert_false(manager.can_recover_incompatible_server())


func test_transient_probe_result_never_carries_replacement_authority() -> void:
	## Whatever a transient result claims about its occupant, an unproven
	## identity grants nothing: the block records it as not replaceable.
	var manager := _manager()
	manager.start_server()
	assert_true(manager.complete_effect(manager.episode_snapshot().id, Lifecycle.PROBE, {
		"outcome": "blocked", "reason": "occupied", "message": "record present, probe failed",
		"transient": true,
		"target": {"instance_id": INSTANCE, "version": "4.0.1", "port": 8000, "replaceable": true},
	}))
	assert_false(bool(manager.episode_snapshot().blocked_target.replaceable))
	assert_false(manager.authorize_replacement(100, 10))
	assert_false(manager.request_replacement())
	assert_false(manager.can_recover_incompatible_server())


func test_unproven_occupant_reprobe_keeps_the_owned_grant_and_its_identity_checks() -> void:
	## An owned backend that lost its endpoint keeps its grant through the
	## re-probe: an unproven occupant on the port does not stop the attempts,
	## and the probe's own identity checks still gate every outcome.
	var manager := _manager()
	var effects: Array[Dictionary] = []
	manager.effect_requested.connect(func(id: int, kind: String, payload: Dictionary):
		effects.append({"id": id, "kind": kind, "payload": payload})
	)
	_complete_owned_start(manager)
	var grant = manager._process_grant
	var before_loss := effects.size()
	manager.transport_lost("backend disappeared")
	assert_true(manager.recover_lost_endpoint(int(manager.episode_snapshot().id)))
	assert_eq(effects.size(), before_loss + 1, "a re-probe is one probe: no stop and no launch")
	assert_true(effects[before_loss].payload.grant == grant, "the first re-probe carries the grant")
	assert_true(manager.complete_effect(manager.episode_snapshot().id, Lifecycle.PROBE, _unproven_occupant()))
	assert_eq(manager.episode_snapshot().state, Lifecycle.BLOCKED)
	assert_true(manager.get_status_dict().recovery_pending, "the owned endpoint keeps re-probing")
	assert_true(manager._process_grant == grant, "the grant is retained, not spent")
	assert_eq(effects.size(), before_loss + 1, "an unproven occupant neither stops nor launches anything")
	assert_eq(int(manager.get_status_dict().recovery_attempt), 2, "endpoint loss and unproven occupant share one budget")
	assert_true(manager.recover_lost_endpoint(int(manager.episode_snapshot().id)))
	assert_eq(effects.size(), before_loss + 2)
	assert_eq(effects[before_loss + 1].kind, Lifecycle.PROBE)
	assert_true(effects[before_loss + 1].payload.grant == grant, "the next probe re-checks the same identity")
	## A live owned process without a proven endpoint is not bypassed.
	assert_true(manager.complete_effect(manager.episode_snapshot().id, Lifecycle.PROBE, {
		"outcome": "free", "owned_disposition": "owned",
	}))
	assert_eq(manager.episode_snapshot().state, Lifecycle.BLOCKED)
	assert_eq(manager.episode_snapshot().reason, "process_authority_mismatch")
	assert_false(manager.get_status_dict().recovery_pending)
	assert_eq(effects.size(), before_loss + 2, "nothing is launched or killed")


func test_gave_up_next_step_names_what_the_user_can_do() -> void:
	assert_eq(Lifecycle._gave_up_next_step("endpoint_lost"), "click Restart.")
	assert_eq(
		Lifecycle._gave_up_next_step("occupied"),
		"click Restart once the port is free or its server answers.",
	)
	assert_eq(Lifecycle._is_reprobe_reason("endpoint_lost"), true)
	assert_eq(Lifecycle._is_reprobe_reason("port_occupancy_unknown"), true)
	## The budget never opens a block that is final on arrival.
	for reason in ["incompatible", "process_authority_mismatch", "launch_gone", "ws_occupied"]:
		assert_eq(Lifecycle._is_reprobe_reason(reason), false, reason)


func _blocked_by(reason: String) -> McpServerLifecycleManager:
	var manager := _manager({"server_command": []})
	manager.start_server()
	var episode := manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.PROBE, {
		"outcome": "blocked", "reason": reason, "message": "blocked by the test",
	})
	assert_eq(manager.episode_snapshot().state, Lifecycle.BLOCKED)
	assert_eq(manager.episode_snapshot().reason, reason)
	return manager


func test_found_command_restarts_a_start_blocked_for_want_of_one() -> void:
	## #1472: uv was installed while the editor was open.
	var manager := _blocked_by("no_command")
	var command: Array[String] = ["/home/me/.local/bin/uvx", "godot-ai"]
	assert_false(manager.start_with_found_command([] as Array[String]))
	assert_eq(manager.episode_snapshot().state, Lifecycle.BLOCKED)
	assert_true(manager.start_with_found_command(command))
	assert_eq(manager.episode_snapshot().state, Lifecycle.STARTING)
	assert_eq(manager._plan.get("server_command"), command)
	assert_false(manager.start_with_found_command(command), "a start under way is left alone")


func test_outdated_uv_blocks_the_start_before_anything_is_launched() -> void:
	## #1477: it used to surface as a process that could not be identified.
	var manager := _manager()
	var uvx := "/nonexistent/uvx"
	var command: Array = [uvx]
	command.append_array(Lifecycle.UvResolution.args())
	command.append_array(["--from", "godot-ai==4.6.8", "godot-ai"])
	if not Lifecycle.UvResolution.is_production_command(command):
		skip("a qualification index is configured")
		return
	McpClientConfigurator._uvx_versions[uvx] = "uv-tool-uvx 0.5.29 (ca73c4754 2025-02-05)"
	var result := manager._effect_launch({"http_port": 8000, "ws_port": 9500, "server_command": command})
	McpClientConfigurator._uvx_versions.erase(uvx)
	assert_eq(result.reason, "uv_outdated")
	assert_false(result.ok)
	assert_false(result.has("pid"))
	assert_contains(result.message, "0.5.29")
	assert_contains(result.message, "0.9.25")


func test_updating_an_outdated_uv_resumes_the_start() -> void:
	var manager := _blocked_by("uv_outdated")
	assert_eq(manager.get_status_dict().state, McpServerState.NO_COMMAND, "Setup holds the way out")
	assert_true(manager.start_with_found_command(["/new/uvx", "godot-ai"] as Array[String]))
	assert_eq(manager.episode_snapshot().state, Lifecycle.STARTING)
	assert_eq(manager._plan.get("server_command"), ["/new/uvx", "godot-ai"])


func test_found_command_cannot_restart_any_other_block() -> void:
	for reason in ["occupied", "incompatible", "launch_gone", "proof_timeout"]:
		var manager := _blocked_by(reason)
		assert_false(manager.start_with_found_command(["uvx"] as Array[String]), reason)
		assert_eq(manager.episode_snapshot().state, Lifecycle.BLOCKED, reason)
		assert_eq(manager._plan.get("server_command"), [], reason)
