@tool
extends McpTestSuite

const Plugin := preload("res://addons/godot_ai/plugin.gd")
const Dock := preload("res://addons/godot_ai/mcp_dock.gd")
const Lifecycle := preload("res://addons/godot_ai/utils/server_lifecycle.gd")
const Authority := preload("res://addons/godot_ai/utils/server_authority.gd")

const VERSION := "4.0.0"
const HTTP := "hhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhh"
const WS := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const INSTANCE := "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"


class FakeConnection:
	extends Node
	var ws_port := 0
	var auth_token := ""
	var connect_blocked := true
	var connect_block_reason := ""
	var server_version := ""
	var revoked_reasons: Array[String] = []
	var authorize_calls := 0

	func authorize_transport(p_ws_port: int, p_auth_token: String) -> void:
		authorize_calls += 1
		ws_port = p_ws_port
		auth_token = p_auth_token
		connect_blocked = false
		connect_block_reason = ""
		server_version = ""

	func revoke_transport(reason: String) -> void:
		revoked_reasons.append(reason)
		auth_token = ""
		connect_blocked = true
		connect_block_reason = reason


class FakeClientJobs:
	extends Node
	var blocked := false
	var repin_versions: Array[Dictionary] = []
	var refresh_requests := 0
	var previous_policy := {}

	func set_client_health_blocked(value: bool) -> void:
		blocked = value

	func begin_post_update_repin(
		from_version: String, to_version: String, replace_owned_mismatches := false,
		_previous_dependency_policy: Dictionary = {},
	) -> Dictionary:
		previous_policy = _previous_dependency_policy.duplicate(true)
		repin_versions.append({
			"from": from_version,
			"to": to_version,
			"replace_owned_mismatches": replace_owned_mismatches,
		})
		return {"ok": true}

	func request_status_refresh(_ids: Array[String], _force := false) -> bool:
		refresh_requests += 1
		return true


class FakeTelemetry:
	var updates: Array[Dictionary] = []

	func record_self_update(status: String, from_version: String, to_version: String, error: String) -> void:
		updates.append({
			"status": status,
			"from": from_version,
			"to": to_version,
			"error": error,
		})


class FakeLifecycleActions:
	extends RefCounted
	var start_calls := 0
	var restart_calls := 0
	var recover_calls := 0
	var stop_calls := 0
	var found_commands: Array = []
	var replacement_expected: Array = []
	var replacement_only_if_unshared: Array[bool] = []

	func start_server() -> void:
		start_calls += 1

	func force_restart_server() -> bool:
		restart_calls += 1
		return true

	func request_replacement(expected := {}, only_if_unshared := false) -> bool:
		recover_calls += 1
		replacement_only_if_unshared.append(only_if_unshared)
		replacement_expected.append(expected.duplicate())
		return true

	func start_with_found_command(server_command: Array[String]) -> bool:
		found_commands.append(server_command)
		return true

	func has_managed_server() -> bool:
		return true

	func stop_server(_force_inline := false) -> void:
		stop_calls += 1

	func can_restart_managed_server() -> bool:
		return true

	func can_recover_incompatible_server() -> bool:
		return true


class EndpointActivationPlugin extends Plugin:
	var resolved_ports: Array[int] = []
	var forced_ws := -1
	var configured_policies: Array[Dictionary] = []
	var normal_starts := 0

	func _resolve_ws_port(configured_port: int) -> int:
		resolved_ports.append(configured_port)
		return configured_port if forced_ws < 0 else forced_ws

	func _capture_lifecycle_plan() -> Dictionary:
		configured_policies.append(_endpoint_policy.duplicate(true))
		return _endpoint_policy.merged({"automatic_effects": false})

	func _release_normal_startup() -> void:
		normal_starts += 1


class EndpointJobs extends FakeClientJobs:
	var lifecycle
	var activation_seen := {}

	func begin_post_update_repin(from_version: String, to_version: String, replace_owned_mismatches := false, previous_dependency_policy: Dictionary = {}) -> Dictionary:
		activation_seen = {
			"context": McpClientConfigurator.capture_launch_context(),
			"plan": lifecycle._plan.duplicate(true),
		}
		return super.begin_post_update_repin(from_version, to_version, replace_owned_mismatches, previous_dependency_policy)


class EndpointDock:
	var states: Array[Dictionary] = []

	func present_update_state(state: Dictionary) -> void:
		states.append(state.duplicate(true))


var _endpoint_test_settings := {}
var _endpoint_test_context := {}


func suite_setup(_ctx: Dictionary) -> void:
	var settings := EditorInterface.get_editor_settings()
	for key in [McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS, McpSettings.SETTING_HTTP_PORT, McpClientConfigurator.SETTING_WS_PORT]:
		_endpoint_test_settings[key] = {"present": settings.has_setting(key), "value": settings.get_setting(key) if settings.has_setting(key) else null}
	_endpoint_test_context = McpClientConfigurator.capture_launch_context()


func suite_teardown() -> void:
	_restore_endpoint_test_settings()


func _restore_endpoint_test_settings() -> void:
	var settings := EditorInterface.get_editor_settings()
	for key in _endpoint_test_settings:
		var saved: Dictionary = _endpoint_test_settings[key]
		if bool(saved.present):
			settings.set_setting(key, saved.value)
		else:
			settings.erase(key)
	McpClientConfigurator.capture_launch_context(_endpoint_test_context)


func suite_name() -> String:
	return "plugin_lifecycle"


func _manual_lifecycle() -> McpServerLifecycleManager:
	var manager := Lifecycle.new()
	manager.configure({
		"http_port": 8000,
		"ws_port": 9500,
		"expected_version": VERSION,
		"automatic_effects": false,
		"defer_effects": false,
	})
	return manager


func _ready_adopted(manager: McpServerLifecycleManager) -> void:
	manager.start_server()
	var episode := manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.PROBE, {
		"outcome": "compatible",
		"version": VERSION,
		"transport": Authority.TransportAuthority.new(
			8000, 9500, INSTANCE, HTTP, WS
		),
	})


func test_plugin_construction_is_inert_and_has_no_host_cycle() -> void:
	var plugin := Plugin.new()
	assert_true(plugin._lifecycle is McpServerLifecycleManager)
	assert_eq(plugin._lifecycle.episode_snapshot().state, Lifecycle.DORMANT)
	var properties: Array[String] = []
	for property in plugin._lifecycle.get_property_list():
		properties.append(str(property.name))
	assert_false(properties.has("_host"))
	plugin._lifecycle = null
	plugin.free()


func test_update_busy_probe_does_not_stop_the_live_composition() -> void:
	var plugin := Plugin.new()
	var lifecycle := _manual_lifecycle()
	_ready_adopted(lifecycle)
	plugin._lifecycle = lifecycle
	var dispatcher := McpDispatcher.new(McpLogBuffer.new())
	plugin._dispatcher = dispatcher
	dispatcher._pending_deferred["still-running"] = {"command": "run_project"}
	var before := lifecycle.episode_snapshot()
	var result := plugin.prepare_for_update_reload()
	assert_false(result.ok)
	assert_false(result.get("reload_required", false))
	assert_eq(lifecycle.episode_snapshot(), before)
	assert_true(dispatcher._pending_deferred.has("still-running"))
	dispatcher.release_after_teardown()
	plugin._dispatcher = null
	plugin._lifecycle = null
	plugin.free()


func test_root_applies_transport_values_without_retaining_connection_in_manager() -> void:
	var plugin := Plugin.new()
	var connection := FakeConnection.new()
	plugin._endpoint_policy = {"http_port": 8000, "ws_port": 9501}
	plugin._connection = connection
	plugin._on_lifecycle_transport_ready(9555, WS)
	assert_eq(connection.ws_port, 9555)
	assert_eq(connection.auth_token, WS)
	assert_false(connection.connect_blocked)
	assert_eq(connection.authorize_calls, 1)
	assert_eq(plugin.get_resolved_ws_port(), 9555)
	assert_eq(plugin._endpoint_policy.ws_port, 9555)
	assert_eq(McpClientConfigurator.capture_launch_context().ws_port, 9555,
		"the proven lifecycle transport must republish the one client launch policy")
	assert_false(plugin._lifecycle.authority_snapshot().has("connection"))
	plugin._connection = null
	connection.free()
	plugin._lifecycle = null
	plugin.free()


func test_root_blocks_connection_from_copied_lifecycle_result() -> void:
	var plugin := Plugin.new()
	var connection := FakeConnection.new()
	plugin._connection = connection
	plugin._on_lifecycle_transport_cleared("endpoint lost")
	assert_true(connection.connect_blocked)
	assert_eq(connection.connect_block_reason, "endpoint lost")
	assert_eq(connection.auth_token, "")
	assert_eq(connection.revoked_reasons, ["endpoint lost"] as Array[String])
	plugin._connection = null
	connection.free()
	plugin._lifecycle = null
	plugin.free()


func test_snapshot_route_updates_client_health_from_value_only() -> void:
	var plugin := Plugin.new()
	var jobs := FakeClientJobs.new()
	plugin._client_jobs = jobs
	plugin._on_lifecycle_snapshot_changed({
		"state": McpServerState.INCOMPATIBLE,
		"connection_blocked": true,
		"message": "version mismatch",
	})
	assert_true(jobs.blocked)
	plugin._client_jobs = null
	jobs.free()
	plugin._lifecycle = null
	plugin.free()


func test_successful_update_begins_repin_before_normal_start_or_telemetry() -> void:
	var plugin := Plugin.new()
	var jobs := FakeClientJobs.new()
	plugin._client_jobs = jobs
	plugin._post_update_outcome = {
		"outcome": "success",
		"from_version": "3.2.4",
		"to_version": VERSION,
	}
	plugin._begin_startup_release()
	assert_eq(jobs.repin_versions, [{
		"from": "3.2.4",
		"to": VERSION,
		"replace_owned_mismatches": false,
	}])
	assert_false(plugin._normal_start_released)
	assert_false(plugin._post_update_outcome.is_empty(), "success is not declared before restart")
	plugin._client_jobs = null
	jobs.free()
	plugin._lifecycle = null
	plugin.free()


func test_pending_m6_denies_every_start_authority_but_keeps_stop_available() -> void:
	var plugin := Plugin.new()
	var lifecycle := FakeLifecycleActions.new()
	plugin._lifecycle = lifecycle
	plugin._normal_start_released = false

	plugin._on_dock_dev_server_action_requested(Dock.DevServerAction.START_OR_RESTART)
	plugin._on_dock_lifecycle_action_requested(Dock.LifecycleAction.RESTART_SERVER)
	plugin._on_dock_lifecycle_action_requested(Dock.LifecycleAction.RECOVER_INCOMPATIBLE)
	plugin._on_dock_lifecycle_action_requested(Dock.LifecycleAction.START_WITH_FOUND_COMMAND)
	assert_false(plugin.restart_or_start_managed_server())
	assert_false(plugin.force_restart_server())
	assert_false(plugin.recover_incompatible_server())
	assert_false(plugin.can_restart_managed_server())
	assert_false(plugin.can_recover_incompatible_server())
	assert_eq(lifecycle.start_calls, 0)
	assert_eq(lifecycle.restart_calls, 0)
	assert_eq(lifecycle.recover_calls, 0)
	assert_eq(lifecycle.found_commands, [])

	plugin._on_dock_dev_server_action_requested(Dock.DevServerAction.STOP)
	assert_eq(lifecycle.stop_calls, 1,
		"Pending migration blocks process creation/replacement, not safe shutdown")
	plugin._lifecycle = null
	plugin.free()


func test_manual_major_migration_allows_replacing_owned_mismatches() -> void:
	var plugin := Plugin.new()
	var jobs := FakeClientJobs.new()
	plugin._client_jobs = jobs
	plugin._post_update_outcome = {
		"outcome": "success",
		"from_version": "3.2.4",
		"to_version": VERSION,
		"manual_migration": true,
	}
	plugin._begin_startup_release()
	assert_eq(jobs.repin_versions, [{
		"from": "3.2.4",
		"to": VERSION,
		"replace_owned_mismatches": true,
	}])
	plugin._client_jobs = null
	jobs.free()
	plugin._lifecycle = null
	plugin.free()


func test_transactional_major_bridge_replaces_mismatches_without_manual_completion() -> void:
	var plugin := Plugin.new()
	var jobs := FakeClientJobs.new()
	plugin._client_jobs = jobs
	plugin._post_update_outcome = {
		"outcome": "success",
		"from_version": "3.2.4",
		"to_version": VERSION,
		"replace_owned_mismatches": true,
	}
	plugin._begin_startup_release()
	assert_eq(jobs.repin_versions, [{
		"from": "3.2.4",
		"to": VERSION,
		"replace_owned_mismatches": true,
	}])
	plugin._client_jobs = null
	jobs.free()
	plugin._lifecycle = null
	plugin.free()


func test_rollback_telemetry_uses_the_supported_clean_failure_vocabulary() -> void:
	var plugin := Plugin.new()
	var telemetry := FakeTelemetry.new()
	plugin._telemetry = telemetry
	plugin._post_update_outcome = {
		"outcome": "rolled_back",
		"from_version": "4.0.0",
		"to_version": "4.0.1",
	}
	plugin._fan_post_update_outcome()
	assert_eq(telemetry.updates[0].status, "failed_clean")
	assert_true(plugin._post_update_outcome.is_empty())
	plugin._telemetry = null
	plugin._lifecycle = null
	plugin.free()


func test_update_start_is_counted_before_the_download() -> void:
	## The outcome is only recorded after the restart, so an update that
	## leaves the editor unable to connect reports nothing. The attempt is
	## counted here, while the connection is still up.
	var plugin := Plugin.new()
	var telemetry := FakeTelemetry.new()
	plugin._telemetry = telemetry
	plugin._record_update_started("9.9.9")
	assert_eq(telemetry.updates.size(), 1)
	assert_eq(telemetry.updates[0].status, "started")
	assert_eq(telemetry.updates[0].to, "9.9.9")
	assert_eq(telemetry.updates[0].from, McpClientConfigurator.get_plugin_version())
	assert_eq(telemetry.updates[0].error, "")
	plugin._telemetry = null
	plugin._lifecycle = null
	plugin.free()


func test_manual_migration_does_not_masquerade_as_hot_update_telemetry() -> void:
	var plugin := Plugin.new()
	var telemetry := FakeTelemetry.new()
	plugin._telemetry = telemetry
	plugin._post_update_outcome = {
		"outcome": "success",
		"from_version": "3.2.4",
		"to_version": VERSION,
		"manual_migration": true,
	}
	plugin._fan_post_update_outcome()
	assert_true(telemetry.updates.is_empty())
	plugin._telemetry = null
	plugin._lifecycle = null
	plugin.free()


func test_authenticated_connection_reports_version_to_episode_owner() -> void:
	var plugin := Plugin.new()
	var manager := _manual_lifecycle()
	_ready_adopted(manager)
	var connection := FakeConnection.new()
	connection.server_version = VERSION
	plugin._lifecycle = manager
	plugin._connection = connection
	plugin._on_connection_state_changed(true)
	assert_eq(manager.get_status_dict().actual_version, VERSION)
	plugin._connection = null
	plugin._lifecycle = null
	connection.free()
	plugin.free()


func test_planned_plugin_exit_does_not_report_endpoint_loss() -> void:
	var plugin := Plugin.new()
	var manager := _manual_lifecycle()
	_ready_adopted(manager)
	var cleared: Array[String] = []
	manager.transport_cleared.connect(func(reason: String) -> void: cleared.append(reason))
	var connection := McpConnection.new()
	connection._handshake_complete = true
	connection.connection_state_changed.connect(plugin._on_connection_state_changed)
	plugin._lifecycle = manager
	plugin._connection = connection
	plugin._exit_tree()
	assert_false(connection._handshake_complete, "Plugin still closes the authenticated socket")
	assert_eq(cleared, ["adopted server left running"], "Only the exit policy clears transport")
	assert_eq(manager.episode_snapshot().state, Lifecycle.DORMANT)
	plugin.free()


func test_authenticated_disconnect_becomes_blocked_episode() -> void:
	var plugin := Plugin.new()
	var manager := _manual_lifecycle()
	_ready_adopted(manager)
	var connection := FakeConnection.new()
	plugin._lifecycle = manager
	plugin._connection = connection
	plugin._on_connection_state_changed(false)
	assert_eq(manager.episode_snapshot().state, Lifecycle.BLOCKED)
	assert_eq(manager.episode_snapshot().reason, "endpoint_lost")
	plugin._connection = null
	plugin._lifecycle = null
	connection.free()
	plugin.free()


func test_status_projection_keeps_instance_binding_and_drops_unknowns() -> void:
	var projected := Lifecycle.project_status_payload({
		"name": "godot-ai",
		"server_version": VERSION,
		"ws_port": 9500,
		"instance_id": INSTANCE,
		"active_lease_count": 1.0,
		"not_public": "drop",
	})
	assert_eq(projected.instance_id, INSTANCE)
	assert_eq(projected.active_lease_count, 1)
	assert_false(projected.has("not_public"))


func test_blocked_target_carries_owner_type_and_instance_to_the_status() -> void:
	## The post-update rule and the Restart confirmation need to know whose
	## server blocks the port; the status dict exposes it, the target keeps it.
	var live := Lifecycle.project_status_payload({
		"name": "godot-ai", "server_version": "4.0.2", "ws_port": 9500,
		"instance_id": INSTANCE, "owner_type": "plugin", "exclude_domains": ["ui", "audio"],
	})
	assert_eq(live.owner_type, "plugin")
	var blocked := Lifecycle._blocked_probe_result("incompatible", 8000, live, true)
	assert_eq(blocked.target.owner_type, "plugin")
	assert_eq(blocked.target.instance_id, INSTANCE)
	var manager := _manual_lifecycle()
	manager.start_server()
	manager._block("incompatible", "fixture", blocked.target)
	var status := manager.get_status_dict()
	assert_eq(status.conflict_instance_id, INSTANCE)
	assert_eq(status.conflict_owner_type, "plugin")
	assert_eq(status.conflict_ws_port, 9500)
	assert_eq(status.conflict_excluded_domains, "audio,ui", "sorted like the editor's own setting")
	assert_eq(status.conflict_version, "4.0.2")
	assert_eq(manager.owned_server_instance_id(), "", "a blocked editor owns no server")


func test_owned_identity_survives_a_transport_loss_but_not_the_grant() -> void:
	## CodeRabbit #1370: an update that starts during a brief transport loss
	## must still know which server this editor owns.
	var manager := _manual_lifecycle()
	manager.start_server()
	manager._process_grant = Authority.OwnedProcessGrant.new(424242, "fixture-fingerprint", 1)
	var episode := manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.PROBE, {
		"outcome": "compatible",
		"owned_disposition": "owned",
		"version": VERSION,
		"transport": Authority.TransportAuthority.new(8000, 9500, INSTANCE, HTTP, WS),
	})
	assert_eq(manager.owned_server_instance_id(), INSTANCE)
	manager.transport_lost()
	assert_eq(manager.owned_server_instance_id(), INSTANCE, "a lost transport keeps the owned identity")
	manager._process_grant = Authority.OwnedProcessGrant.new(434343, "other-fingerprint", 1)
	assert_eq(manager.owned_server_instance_id(), "", "a new grant has proven nothing yet")
	manager._process_grant = null
	assert_eq(manager.owned_server_instance_id(), "", "no grant, no owned server")


func test_a_blocked_probe_that_finds_the_owned_process_gone_retires_its_identity() -> void:
	## CodeRabbit #1370: if the owned server died and an older one took the
	## port, the update must not record the dead server as this editor's.
	var manager := _manual_lifecycle()
	manager.start_server()
	var grant := Authority.OwnedProcessGrant.new(424242, "fixture-fingerprint", 1)
	manager._process_grant = grant
	var episode := manager.episode_snapshot()
	manager.complete_effect(episode.id, Lifecycle.PROBE, {
		"outcome": "compatible",
		"owned_disposition": "owned",
		"version": VERSION,
		"transport": Authority.TransportAuthority.new(8000, 9500, INSTANCE, HTTP, WS),
	})
	manager.transport_lost()
	var blocked := {"outcome": "blocked", "reason": "incompatible", "message": "older server", "target": {}}
	manager._complete_probe(blocked.merged({"owned_disposition": "owned"}))
	manager._process_grant = grant
	assert_eq(manager.owned_server_instance_id(), INSTANCE, "a block alone proves nothing about the owned process")
	manager._complete_probe(blocked.merged({"owned_disposition": "gone"}))
	manager._process_grant = grant
	assert_eq(manager.owned_server_instance_id(), "", "the owned process is gone: its identity goes with it")


func test_an_adoption_watch_probe_that_finds_the_owned_process_gone_retires_its_identity() -> void:
	## CodeRabbit #1370: the adoption watch's probes bypass the start probe's
	## handling; a gone result there must clear the identity too.
	var manager := _manual_lifecycle()
	manager.start_server()
	var grant := Authority.OwnedProcessGrant.new(424242, "fixture-fingerprint", 1)
	manager._process_grant = grant
	manager.complete_effect(manager.episode_snapshot().id, Lifecycle.PROBE, {
		"outcome": "compatible",
		"owned_disposition": "owned",
		"version": VERSION,
		"transport": Authority.TransportAuthority.new(8000, 9500, INSTANCE, HTTP, WS),
	})
	manager.transport_lost()
	manager._complete_adoption_watch_probe({"outcome": "blocked", "owned_disposition": "gone"})
	manager._process_grant = grant
	assert_eq(manager.owned_server_instance_id(), "")


func test_an_update_records_ownership_only_while_the_process_proves_it() -> void:
	## CodeRabbit #1370: a cached id is not proof. A dead process, or a live
	## one that no longer holds the port, records no ownership.
	assert_false(Lifecycle.owned_identity_still_proven({}))
	var dead := Authority.OwnedProcessGrant.new(999999, "fixture-fingerprint", 1)
	assert_false(Lifecycle.owned_identity_still_proven({"instance_id": INSTANCE, "grant": dead, "port": 8000}))
	var pid := OS.get_process_id()
	var fingerprint := McpPortResolver.process_fingerprint(pid)
	if fingerprint.is_empty():
		return
	var live := Authority.OwnedProcessGrant.new(pid, fingerprint, 1)
	assert_false(Lifecycle.owned_identity_still_proven({"instance_id": INSTANCE, "grant": live, "port": 1}),
		"alive and the same process, but not listening on the port")


func test_capability_pair_is_distinct_for_dev_and_managed_spawns() -> void:
	var pair := Lifecycle.generate_capability_pair()
	assert_eq(str(pair.http).length(), 64)
	assert_eq(str(pair.websocket).length(), 64)
	assert_ne(pair.http, pair.websocket)


func test_post_update_replaces_only_older_attach_backends_of_our_major() -> void:
	## A backend an attach bridge spawned into the restart window, at the
	## version the update replaced or older within our major, is ours to
	## replace. A newer server, another major, or an unnamed one never is.
	var plugin := Plugin.new()
	var lifecycle := FakeLifecycleActions.new()
	plugin._lifecycle = lifecycle
	plugin._post_update_replaced_version = "4.0.2"
	plugin._post_update_replacements_left = 3
	var blocked := {
		"connection_blocked": true, "can_recover_incompatible": true,
		"episode_state": "BLOCKED", "conflict_port": 8000,
		"conflict_owner_type": "attach", "conflict_instance_id": "b".repeat(32),
	}
	plugin._replace_leftover_server(blocked.merged({"conflict_version": "4.0.2", "episode_id": 41}))
	assert_eq(lifecycle.recover_calls, 1, "the version the update replaced")
	assert_eq(plugin._auto_recovery_episode, 41,
		"the replaced episode is marked as recovering without a click (#1435)")
	plugin._replace_leftover_server(blocked.merged({"conflict_version": "4.0.0", "episode_id": 41}))
	assert_eq(lifecycle.recover_calls, 2, "an older server of our major")
	assert_eq(plugin._auto_recovery_episode, 41, "still recovering on its own before the refusal")
	plugin._replace_leftover_server(blocked.merged({"conflict_version": "9.9.9", "episode_id": 41}))
	assert_eq(plugin._auto_recovery_episode, 0,
		"a refused target on the same episode is no longer recovering on its own")
	plugin._replace_leftover_server(blocked.merged({"conflict_version": "3.2.5"}))
	plugin._replace_leftover_server(blocked.merged({"conflict_version": ""}))
	assert_eq(lifecycle.recover_calls, 2, "never a newer server, another major, or an unnamed one")
	plugin._replace_leftover_server(blocked.merged({"conflict_version": "4.0.1"}))
	plugin._replace_leftover_server(blocked.merged({"conflict_version": "4.0.1"}))
	assert_eq(lifecycle.recover_calls, 3, "bounded by the replacement limit")
	plugin._lifecycle = null
	plugin.free()


func test_post_update_never_replaces_another_editors_server() -> void:
	## The audit's case: this editor updates while another editor's older
	## server of our major holds the port. Only the exact server this editor
	## owned before the update may go without a click; any other editor's
	## (owner_type "plugin"), a hand-started one, or one that does not say
	## stays until the user chooses Replace Server….
	var plugin := Plugin.new()
	var lifecycle := FakeLifecycleActions.new()
	plugin._lifecycle = lifecycle
	plugin._post_update_replaced_version = "4.0.2"
	plugin._post_update_owned_instance_id = "a".repeat(32)
	plugin._post_update_replacements_left = 3
	var blocked := {
		"connection_blocked": true, "can_recover_incompatible": true,
		"episode_state": "BLOCKED", "conflict_port": 8000, "conflict_version": "4.0.2",
	}
	for other in [
		{"conflict_owner_type": "plugin", "conflict_instance_id": "c".repeat(32)},
		{"conflict_owner_type": "external", "conflict_instance_id": "c".repeat(32)},
		{"conflict_owner_type": "", "conflict_instance_id": "c".repeat(32)},
		{"conflict_owner_type": "plugin", "conflict_instance_id": ""},
		{"conflict_owner_type": "plugin", "conflict_version": "4.0.0", "conflict_instance_id": "d".repeat(32)},
	]:
		plugin._replace_leftover_server(blocked.merged(other, true))
	assert_eq(lifecycle.recover_calls, 0, "another editor's or an unidentified server is never replaced")
	assert_eq(plugin._post_update_replacements_left, 3, "a refusal spends no replacement")
	plugin._replace_leftover_server(blocked.merged(
		{"conflict_owner_type": "plugin", "conflict_instance_id": "a".repeat(32)}, true
	))
	assert_eq(lifecycle.recover_calls, 1, "the exact server this editor owned before the update")
	assert_eq(
		lifecycle.replacement_expected,
		[{"instance_id": "a".repeat(32), "version": "4.0.2", "port": 8000}],
		"dsarno on #1380: the lifecycle is told which server was judged",
	)
	plugin._lifecycle = null
	plugin.free()


func test_post_update_without_a_recorded_instance_replaces_no_editor_server() -> void:
	## An update started by an older plugin carries no owned instance id; an
	## empty id must never match a server that does not report one.
	var plugin := Plugin.new()
	var lifecycle := FakeLifecycleActions.new()
	plugin._lifecycle = lifecycle
	plugin._post_update_replaced_version = "4.0.2"
	plugin._post_update_replacements_left = 3
	plugin._replace_leftover_server({
		"connection_blocked": true, "can_recover_incompatible": true,
		"episode_state": "BLOCKED", "conflict_port": 8000, "conflict_version": "4.0.2",
		"conflict_owner_type": "plugin", "conflict_instance_id": "",
	})
	assert_eq(lifecycle.recover_calls, 0)
	plugin._lifecycle = null
	plugin.free()


func test_post_update_owned_instance_round_trips_through_the_update_record() -> void:
	## The record the installer swaps is copied by the activation runner and
	## read back by the reloaded plugin: the owned id must survive both steps.
	var Runner := preload("res://addons/godot_ai/utils/update_activation_runner.gd")
	var record := {
		"from_version": "4.1.0", "to_version": "4.1.1",
		"manifest_sha256": "0".repeat(64), "expected_tree_sha256": "0".repeat(64),
		"editor_nonce": "n", "replace_owned_mismatches": false,
		"owned_server_instance_id": "inst-owned", "unrelated": "dropped",
	}
	var copied: Dictionary = Runner.copy_record(record)
	assert_eq(str(copied.get("owned_server_instance_id", "")), "inst-owned")
	assert_false(copied.has("unrelated"), "only the swap record's own fields travel")
	var plugin := Plugin.new()
	var outcome := copied.duplicate()
	outcome["outcome"] = "success"
	plugin._adopt_post_update_identity(outcome)
	assert_eq(plugin._post_update_owned_instance_id, "inst-owned")
	assert_eq(plugin._post_update_replaced_version, "4.1.0")
	record["owned_server_instance_id"] = ""
	plugin._adopt_post_update_identity(Runner.copy_record(record))
	assert_eq(plugin._post_update_owned_instance_id, "", "this editor owned none")
	record.erase("owned_server_instance_id")
	plugin._adopt_post_update_identity(Runner.copy_record(record))
	assert_eq(plugin._post_update_owned_instance_id, "", "an older plugin's record proves no ownership")
	plugin._lifecycle = null
	plugin.free()


func test_post_update_replaces_an_adopted_attach_backend_only_if_unshared() -> void:
	## Review of #1370: editors A and B both adopted a bridge backend. A
	## updates owning no server; the backend that still serves B is left for
	## the Replace confirmation. #1449: with no editor B there is nobody to
	## protect, so the worker asks the backend before deciding.
	var plugin := Plugin.new()
	var lifecycle := FakeLifecycleActions.new()
	plugin._lifecycle = lifecycle
	var attach := {
		"connection_blocked": true, "can_recover_incompatible": true,
		"episode_state": "BLOCKED", "episode_id": 7, "conflict_port": 8000,
		"conflict_version": "4.1.0", "conflict_owner_type": "attach", "conflict_instance_id": "shared",
	}
	for record in [
		[{"from_version": "4.1.0", "owned_server_instance_id": ""}, true],
		[{"from_version": "4.1.0", "owned_server_instance_id": "mine"}, false],
		[{"from_version": "4.1.0"}, true],
	]:
		plugin._adopt_post_update_identity(record[0])
		plugin._post_update_replacements_left = 1
		plugin._replace_leftover_server(attach)
		assert_eq(lifecycle.replacement_only_if_unshared.pop_back(), record[1], str(record[0]))
	assert_eq(lifecycle.recover_calls, 3)
	plugin._adopt_post_update_identity({"from_version": "4.1.0", "owned_server_instance_id": ""})
	plugin._post_update_replacements_left = 1
	plugin._replace_leftover_server(attach.merged({"conflict_shared": true}))
	assert_eq(lifecycle.recover_calls, 3, "a backend found to be shared waits for the user")
	assert_eq(plugin._auto_recovery_episode, 0, "and is no longer recovering on its own")
	plugin._lifecycle = null
	plugin.free()


func test_post_update_replaces_a_server_an_editor_left_running_only_if_unshared() -> void:
	## An editor that reloads or closes while an AI client is attached leaves
	## its server running and then only adopts it. The server still says
	## "plugin", so the worker has to ask it whether another editor uses it.
	var plugin := Plugin.new()
	var lifecycle := FakeLifecycleActions.new()
	plugin._lifecycle = lifecycle
	var left := {
		"connection_blocked": true, "can_recover_incompatible": true,
		"episode_state": "BLOCKED", "episode_id": 7, "conflict_port": 8000,
		"conflict_version": "4.1.0", "conflict_owner_type": "plugin", "conflict_instance_id": "left",
	}
	plugin._adopt_post_update_identity({"from_version": "4.1.0", "owned_server_instance_id": ""})
	plugin._post_update_replacements_left = 3
	plugin._replace_leftover_server(left)
	assert_eq(lifecycle.recover_calls, 1)
	assert_eq(lifecycle.replacement_only_if_unshared, [true], "never without asking the server")
	for refused in [{"conflict_shared": true}, {"conflict_version": "9.9.9"}, {"conflict_owner_type": "external"}]:
		plugin._replace_leftover_server(left.merged(refused, true))
	assert_eq(lifecycle.recover_calls, 1, "a shared, newer or hand-started server waits for the user")
	plugin._lifecycle = null
	plugin.free()


func test_any_start_replaces_an_older_leftover_server_only_if_unshared() -> void:
	## #1467: Godot closed before the first start after an update finished, or
	## the update was installed by hand. No update is being finished, so the
	## rule is the narrow one: older, same major, left by an editor or a
	## bridge, and the worker asks the server whether another editor uses it.
	var plugin := Plugin.new()
	var lifecycle := FakeLifecycleActions.new()
	plugin._lifecycle = lifecycle
	var current := McpClientConfigurator.get_plugin_version()
	var major := current.get_slice(".", 0)
	## What the replacement launches with, not a setting edited since.
	var excluded := "audio,ui"
	plugin._endpoint_policy = {"excluded_domains": excluded}
	var left := {
		"connection_blocked": true, "can_recover_incompatible": true,
		"episode_state": "BLOCKED", "episode_id": 7, "conflict_port": 8000,
		"conflict_version": major + ".0.0", "conflict_owner_type": "plugin", "conflict_instance_id": "left",
		"conflict_ws_port": Plugin._resolved_ws_port, "conflict_excluded_domains": excluded,
	}
	for refused in [
		## A bridge using the server would refuse ours if these differ.
		{"conflict_ws_port": Plugin._resolved_ws_port + 1}, {"conflict_ws_port": 0},
		{"conflict_excluded_domains": "not_" + excluded}, {"conflict_excluded_domains": null},
		{"conflict_shared": true}, {"conflict_owner_type": "external"}, {"conflict_owner_type": ""},
		{"conflict_instance_id": ""}, {"conflict_version": current}, {"conflict_version": major + ".999.0"},
		{"conflict_version": "3.2.5"}, {"conflict_version": ""}, {"can_recover_incompatible": false},
	]:
		for owner in ["plugin", "attach"]:
			if refused.get("conflict_instance_id") == "" and owner == "attach":
				continue
			plugin._replace_leftover_server(left.merged({"conflict_owner_type": owner}, true).merged(refused, true))
			assert_eq(lifecycle.recover_calls, 0, "%s %s" % [owner, refused])
			assert_eq(plugin._auto_recovery_episode, 0, "%s %s" % [owner, refused])
	plugin._replace_leftover_server(left)
	assert_eq(plugin._auto_recovery_episode, 7, "recovering without a click")
	plugin._replace_leftover_server(left.merged({"conflict_owner_type": "attach"}, true))
	assert_eq(lifecycle.recover_calls, 2)
	assert_eq(lifecycle.replacement_only_if_unshared, [true, true], "never without asking the server")
	plugin._lifecycle = null
	plugin.free()


func test_a_connected_start_ends_the_updates_ownership_proof() -> void:
	## The id of the server this editor owned before an update lets it skip the
	## sharing question. Once connected, a later block has to ask again.
	var plugin := Plugin.new()
	var lifecycle := FakeLifecycleActions.new()
	plugin._lifecycle = lifecycle
	plugin._adopt_post_update_identity({"from_version": "4.1.0", "owned_server_instance_id": "mine"})
	plugin._replace_leftover_server({"connection_blocked": false})
	assert_eq(plugin._post_update_replaced_version, "")
	plugin._replace_leftover_server({
		"connection_blocked": true, "can_recover_incompatible": true,
		"episode_state": "BLOCKED", "episode_id": 8, "conflict_port": 8000,
		"conflict_version": "4.1.0", "conflict_owner_type": "attach", "conflict_instance_id": "bridge",
		"conflict_ws_port": Plugin._resolved_ws_port,
		"conflict_excluded_domains": "",
	})
	assert_eq(lifecycle.replacement_only_if_unshared, [true])
	plugin._lifecycle = null
	plugin.free()


func _assert_post_update_retry_presentation(reason: String, pending_proof: String, scheduled: bool, amber: bool) -> void:
	var plugin := Plugin.new()
	var manager := _manual_lifecycle()
	plugin._lifecycle = manager
	plugin._normal_start_released = true
	manager.start_server()
	manager._episode["proof_pending_reason"] = pending_proof
	manager._block(reason, "handoff presentation fixture")
	if scheduled:
		plugin._post_update_retry_episode = int(manager.episode_snapshot().id)
	var dock := Dock.new()
	dock._build_ui()
	dock.present_lifecycle_snapshot(plugin._lifecycle_snapshot_for_dock())
	dock._update_status()
	assert_eq(bool(dock._lifecycle_snapshot.get("handoff_retry_pending", false)), amber)
	assert_eq(dock._status_icon.color, Dock.Palette.warning if amber else Dock.Palette.error)
	if amber:
		assert_eq(dock._status_label.text, "Recovering after update…")
	assert_true(manager.is_connection_blocked(), "presentation cannot authorize transport")
	assert_eq(manager.get_status_dict().episode_state, "BLOCKED")
	assert_eq(manager.authority_snapshot().transport, {})
	dock.free()
	plugin._lifecycle = null
	plugin.free()


func test_post_update_scheduled_capability_handoff_is_amber() -> void:
	_assert_post_update_retry_presentation("launch_gone", "capability_pair", true, true)


func test_post_update_handoff_without_scheduled_retry_is_red() -> void:
	_assert_post_update_retry_presentation("launch_gone", "capability_pair", false, false)


func test_post_update_unproven_launch_stays_red_during_scheduled_retry() -> void:
	_assert_post_update_retry_presentation("launch_unproven", "", true, false)


func test_post_update_missing_listener_tools_stays_red_during_scheduled_retry() -> void:
	_assert_post_update_retry_presentation("listener_tools_missing", "", true, false)


func test_post_update_banner_depends_on_whether_bridges_can_follow() -> void:
	var plugin := Plugin.new()
	plugin._post_update_outcome = {"outcome": "success", "from_version": "4.0.3", "to_version": "4.1.0"}
	var label := plugin._post_update_complete_label()
	assert_true(label.begins_with("Refresh the Godot AI MCP connection and reload its configuration once"), label)
	plugin._post_update_outcome = {"outcome": "success", "from_version": "4.1.0", "to_version": "4.1.1"}
	label = plugin._post_update_complete_label()
	assert_true(label.begins_with("AI clients already using v4.1.0 can reconnect to v4.1.1 without restarting."), label)
	assert_true(label.contains("Refresh older MCP connections and reload their configuration"), label)
	assert_true(McpServerVersionCheck.attached_bridges_follow("4.1.0", "4.2.0"))
	assert_true(McpServerVersionCheck.attached_bridges_follow("4.1.0", "4.1.0"))
	assert_true(McpServerVersionCheck.attached_bridges_follow("4.0.4", "4.0.5"), "the tolerant bridge shipped in 4.0.4")
	assert_false(McpServerVersionCheck.attached_bridges_follow("4.1.0", "5.0.0"), "a major change needs new bridges")
	assert_false(McpServerVersionCheck.attached_bridges_follow("4.0.3", "4.1.0"), "an older bridge refuses the new server")
	assert_false(McpServerVersionCheck.attached_bridges_follow("3.2.5", "4.1.0"))
	assert_false(McpServerVersionCheck.attached_bridges_follow("", "4.1.0"))
	plugin._lifecycle = null
	plugin.free()


func test_normal_and_post_update_starts_share_the_status_probe_window() -> void:
	## A healthy delayed status must get the same three-second window during
	## ordinary startup as after an update, before any launch decision.
	var plugin := Plugin.new()
	for outcome in [{}, {"outcome": "success"}, {"outcome": "failed"}]:
		plugin._post_update_outcome = outcome
		var plan: Dictionary = plugin._capture_lifecycle_plan()
		plan["automatic_effects"] = false
		var manager := Lifecycle.new()
		manager.configure(plan)
		var effects: Array[Dictionary] = []
		manager.effect_requested.connect(func(_id: int, kind: String, payload: Dictionary):
			effects.append({"kind": kind, "payload": payload})
		)
		manager.start_server()
		assert_eq(effects.size(), 1)
		assert_eq(effects[0].kind, Lifecycle.PROBE)
		assert_eq(int(effects[0].payload.timeout_ms), 3000)
	plugin._lifecycle = null
	plugin.free()


class _DeferralRecordingPlugin extends Plugin:
	var finished := 0

	func _finish_post_update() -> void:
		finished += 1


func test_deferred_clients_do_not_block_startup_and_are_named_for_configure() -> void:
	var plugin := _DeferralRecordingPlugin.new()
	plugin._post_update_outcome = {
		"outcome": "success",
		"from_version": "3.2.4",
		"to_version": VERSION,
	}
	plugin._on_post_update_repin_completed({
		"ok": true,
		"configured_ids": ["codex"],
		"repinned_ids": ["codex"],
		"foreign_ids": [],
		"deferred": [
			{"id": "pi", "reason": "its godot-ai entry differs from what Configure wrote before the update"},
			{"id": "cursor", "reason": "its configuration could not be read: unexpected token"},
		],
	})
	assert_eq(plugin.finished, 1, "a deferred client must not turn success into a barrier failure")
	assert_eq(plugin._post_update_deferred.size(), 2)
	var label := plugin._post_update_complete_label()
	assert_true(label.begins_with("Refresh the Godot AI MCP connection and reload its configuration once"), label)
	## Each client carries its own reason: an unreadable file is not drift.
	assert_true(
		label.contains("Pi Agent (its godot-ai entry differs from what Configure wrote before the update)"),
		label
	)
	assert_true(label.contains("Cursor (its configuration could not be read: unexpected token)"), label)
	assert_true(label.contains("Configure"), label)
	## Clients that share a reason are named together and the reason is said
	## once: a banner that defers every client must stay one sentence long.
	var drift := "its godot-ai entry differs from what Configure wrote before the update"
	plugin._post_update_deferred = [
		{"id": "pi", "reason": drift},
		{"id": "cursor", "reason": "its configuration could not be read: unexpected token"},
		{"id": "codex", "reason": drift},
	]
	var grouped := plugin._post_update_complete_label()
	assert_true(
		grouped.ends_with(
			" Not migrated: Pi Agent, Codex (godot-ai entry differs from what Configure wrote before the update);"
			+ " Cursor (its configuration could not be read: unexpected token). Use Configure to replace them."
		),
		grouped
	)
	assert_eq(grouped.count("differs from what Configure wrote"), 1, grouped)
	plugin._post_update_deferred = [
		{"id": "pi", "reason": drift},
		{"id": "cursor", "reason": "its configuration could not be read: unexpected token"},
	]
	var dock := Dock.new()
	dock._build_ui()
	plugin._dock = dock
	plugin._present_post_update_complete()
	assert_eq(dock._update_status_label.text, "Installed — client setup needed")
	assert_eq(dock._update_label.text, label, "the client-specific failure remains visible")
	assert_true(dock._update_label.has_theme_color_override("font_color"))
	assert_eq(dock._update_label.get_theme_color("font_color"), Dock.Palette.accent,
		"deferred migrations must not display green success")
	## Clients on another port are not a setup step: they are named with the
	## port, and only the others ask for Configure.
	var port_entry := {
		"id": "cursor", "reason": "set to port 8001; this editor uses port 8005",
		"preserved": true, "other_port": 8001,
	}
	plugin._post_update_deferred = [port_entry]
	plugin._present_post_update_complete()
	assert_eq(dock._update_status_label.text, "Godot AI installed")
	assert_contains(dock._update_label.text,
		"Left unchanged: Cursor (set to port 8001; this editor uses port 8005).")
	assert_false(dock._update_label.text.contains("Not migrated"))
	assert_eq(dock._update_details_btn.text, "Update Details")
	plugin._post_update_deferred = [port_entry, {"id": "pi", "reason": drift}]
	plugin._present_post_update_complete()
	assert_eq(dock._update_status_label.text, "Installed — client setup needed")
	assert_contains(dock._update_label.text, "Left unchanged: Cursor (set to port 8001")
	assert_contains(dock._update_label.text, "Not migrated: Pi Agent (")
	plugin._post_update_deferred = []
	assert_false(plugin._post_update_complete_label().contains("Not migrated"))
	plugin._present_post_update_complete()
	assert_eq(dock._update_status_label.text, "Godot AI installed",
		"installation alone does not claim the server or clients are ready")
	plugin._dock = null
	dock.free()
	plugin._lifecycle = null
	plugin.free()


## A fixed banner clock, well past the readable minimum, so banner ages never
## depend on how long the engine has been running (CodeRabbit #1381).
const BANNER_NOW_MSEC := 1000000


class _ReadyLifecycle:
	extends RefCounted
	var blocked := false

	func is_connection_blocked() -> bool:
		return blocked


class _BlockingLifecycle:
	extends RefCounted

	func _block_without_effect(_reason: String, _message: String) -> void:
		pass


func _post_update_banner_fixture(deferred_ids: Array) -> Dictionary:
	var plugin := Plugin.new()
	plugin._post_update_outcome = {"outcome": "success", "from_version": "4.3.1", "to_version": "4.5.3"}
	plugin._post_update_deferred = []
	for id in deferred_ids:
		plugin._post_update_deferred.append({"id": id, "reason": "its godot-ai entry differs from what Configure wrote before the update"})
	var lifecycle := _ReadyLifecycle.new()
	plugin._lifecycle = lifecycle
	var dock := Dock.new()
	dock._build_ui()
	plugin._dock = dock
	plugin.banner_focus_probe = func() -> bool: return true
	plugin.banner_clock = func() -> int: return BANNER_NOW_MSEC
	plugin._present_post_update_complete()
	return {"plugin": plugin, "dock": dock, "lifecycle": lifecycle}


func _free_post_update_banner_fixture(fixture: Dictionary) -> void:
	fixture.plugin._dock = null
	fixture.dock.free()
	fixture.plugin._lifecycle = null
	fixture.plugin.free()


func test_configuring_a_deferred_client_drops_it_from_the_post_update_banner() -> void:
	## The audit's stale banner: Claude Desktop was configured from the dock
	## after the update, yet "Not migrated: Claude Desktop" stayed up.
	var fixture := _post_update_banner_fixture(["claude_desktop", "cursor"])
	var plugin = fixture.plugin
	var dock = fixture.dock
	fixture.lifecycle.blocked = true
	assert_eq(dock._update_status_label.text, "Installed — client setup needed")
	plugin._on_client_action_completed("claude_desktop", "configure", {"status": "ok"}, {})
	assert_false(dock._update_label.text.contains("Claude Desktop"), dock._update_label.text)
	assert_true(dock._update_label.text.contains("Cursor"), "the client still to configure stays named")
	assert_eq(dock._update_status_label.text, "Installed — client setup needed")
	## Negative outcomes route without the dock (no manual-command fallback).
	plugin._dock = null
	plugin._on_client_action_completed("cursor", "configure", {"status": "error", "message": "x"}, {})
	plugin._on_client_action_completed("cursor", "remove", {"status": "error", "message": "x"}, {})
	plugin._dock = dock
	assert_eq(plugin._post_update_deferred.size(), 1, "a failed action settles nothing")
	plugin._on_client_action_completed("cursor", "configure", {"status": "ok"}, {})
	assert_false(dock._update_label.text.contains("Not migrated"), dock._update_label.text)
	assert_eq(dock._update_status_label.text, "Godot AI installed", "the grey line follows the list")
	assert_true(dock._update_banner.visible, "the server is not ready yet, so the banner stays")
	_free_post_update_banner_fixture(fixture)


func test_post_update_banner_keeps_its_versions_after_the_outcome_is_fanned_out() -> void:
	## CodeRabbit #1370: `_fan_post_update_outcome` clears the outcome right
	## after the banner is first shown; a later Configure must not rebuild the
	## text from that empty dictionary ("use v.").
	var fixture := _post_update_banner_fixture(["claude_desktop", "cursor"])
	var plugin = fixture.plugin
	var dock = fixture.dock
	fixture.lifecycle.blocked = true
	plugin._post_update_outcome = {}
	plugin._on_client_action_completed("claude_desktop", "configure", {"status": "ok"}, {})
	var text: String = dock._update_label.text
	assert_true(text.begins_with("AI clients already using v4.3.1 can reconnect to v4.5.3"), text)
	assert_false(text.contains("v."), text)
	assert_true(text.contains("Cursor"), text)
	_free_post_update_banner_fixture(fixture)


func test_post_update_banner_withdraws_once_nothing_is_left_and_the_server_is_ready() -> void:
	var fixture := _post_update_banner_fixture(["claude_desktop"])
	var plugin = fixture.plugin
	var dock = fixture.dock
	var ready := {"connection_blocked": false}
	plugin._post_update_banner_since_msec = BANNER_NOW_MSEC - Plugin.POST_UPDATE_BANNER_MIN_MSEC - 1
	plugin._refresh_post_update_banner(ready)
	assert_true(dock._update_banner.visible, "a client is still to configure")
	plugin._drop_post_update_deferred("claude_desktop")
	assert_false(dock._update_banner.visible, "nothing left and the server is ready")
	assert_false(dock._update_status_label.visible, "the grey status line goes with it")
	assert_false(plugin._post_update_banner_active)
	_free_post_update_banner_fixture(fixture)


func test_post_update_banner_waits_for_a_ready_server_and_a_readable_moment() -> void:
	var fixture := _post_update_banner_fixture([])
	var plugin = fixture.plugin
	var dock = fixture.dock
	plugin._refresh_post_update_banner({"connection_blocked": true})
	assert_true(dock._update_banner.visible, "a blocked server keeps the banner")
	plugin._refresh_post_update_banner({"connection_blocked": false})
	assert_true(dock._update_banner.visible, "the reconnect advice stays readable for a moment")
	plugin._post_update_banner_since_msec = BANNER_NOW_MSEC - Plugin.POST_UPDATE_BANNER_MIN_MSEC - 1
	plugin._refresh_post_update_banner({"connection_blocked": false})
	assert_false(dock._update_banner.visible)
	_free_post_update_banner_fixture(fixture)


class _FakeTimer:
	extends RefCounted
	signal timeout


func test_post_update_banner_withdraws_when_its_readable_minimum_ends() -> void:
	## The young banner schedules one recheck for the rest of the minimum;
	## when that fires with the server ready and nothing left, it withdraws.
	var fixture := _post_update_banner_fixture([])
	var plugin = fixture.plugin
	var dock = fixture.dock
	var scheduled: Array = []
	var timer := _FakeTimer.new()
	plugin.banner_timer_factory = func(seconds: float) -> Variant:
		scheduled.append(seconds)
		return timer
	plugin._refresh_post_update_banner({"connection_blocked": false})
	plugin._refresh_post_update_banner({"connection_blocked": false})
	assert_eq(scheduled.size(), 1, "one pending recheck, not one per snapshot")
	assert_true(float(scheduled[0]) > 0.0 and float(scheduled[0]) <= Plugin.POST_UPDATE_BANNER_MIN_MSEC / 1000.0)
	assert_true(dock._update_banner.visible)
	plugin._post_update_banner_since_msec = BANNER_NOW_MSEC - Plugin.POST_UPDATE_BANNER_MIN_MSEC - 1
	timer.timeout.emit()
	assert_false(dock._update_banner.visible, "the recheck withdraws the banner")
	assert_false(plugin._post_update_banner_recheck_pending)
	_free_post_update_banner_fixture(fixture)


func test_refreshing_the_banner_does_not_restart_the_update_progress() -> void:
	## Review of #1370: re-rendering the banner for a settled client must not
	## re-arm "Finishing update — starting server…".
	var fixture := _post_update_banner_fixture(["claude_desktop", "cursor"])
	var plugin = fixture.plugin
	var dock = fixture.dock
	fixture.lifecycle.blocked = true
	dock._post_update_server_pending = false
	plugin._on_client_action_completed("claude_desktop", "configure", {"status": "ok"}, {})
	assert_false(dock._post_update_server_pending, "the server's own progress decides that line")
	assert_false(dock._update_label.text.contains("Claude Desktop"))
	_free_post_update_banner_fixture(fixture)


func test_deferred_clients_settle_on_remove_and_on_a_status_read() -> void:
	## Review of #1370: Remove leaves nothing to migrate, and a client the
	## user fixed or removed by hand reads as configured or absent.
	var fixture := _post_update_banner_fixture(["claude_desktop", "cursor", "codex", "zed"])
	var plugin = fixture.plugin
	fixture.lifecycle.blocked = true
	plugin._dock = null
	plugin._on_client_action_completed("claude_desktop", "remove", {"status": "ok"}, {})
	plugin._on_client_status_refresh_completed({
		"cursor": {"status": McpClient.Status.CONFIGURED},
		"codex": {"status": McpClient.Status.NOT_CONFIGURED},
		"zed": {"status": McpClient.Status.CONFIGURED_MISMATCH},
	})
	plugin._dock = fixture.dock
	var left: Array = []
	for entry in plugin._post_update_deferred:
		left.append(str(entry.id))
	assert_eq(left, ["zed"], "only the client still drifting stays named")
	_free_post_update_banner_fixture(fixture)


func test_post_update_banner_never_withdraws_a_newer_update_offer() -> void:
	var fixture := _post_update_banner_fixture([])
	var plugin = fixture.plugin
	var dock = fixture.dock
	plugin._on_update_check_completed({"version": "4.6.0", "label_text": "Update available: v4.6.0"})
	plugin._post_update_banner_since_msec = BANNER_NOW_MSEC - Plugin.POST_UPDATE_BANNER_MIN_MSEC - 1
	plugin._refresh_post_update_banner({"connection_blocked": false})
	assert_true(dock._update_banner.visible)
	assert_eq(dock._update_label.text, "Update available: v4.6.0")
	_free_post_update_banner_fixture(fixture)


func test_post_update_banner_minimum_starts_on_first_editor_focus() -> void:
	## dsarno on #1381: the 20 seconds start when the user can see the banner,
	## not when the editor relaunched while they were away.
	var plugin := Plugin.new()
	plugin._post_update_outcome = {"outcome": "success", "from_version": "4.3.1", "to_version": "4.5.3"}
	plugin._lifecycle = _ReadyLifecycle.new()
	var dock := Dock.new()
	dock._build_ui()
	plugin._dock = dock
	var focused := [false]
	plugin.banner_focus_probe = func() -> bool: return focused[0]
	plugin.banner_clock = func() -> int: return BANNER_NOW_MSEC
	var timer := _FakeTimer.new()
	var scheduled: Array = []
	plugin.banner_timer_factory = func(seconds: float) -> Variant:
		scheduled.append(seconds)
		return timer
	plugin._present_post_update_complete()
	assert_eq(plugin._post_update_banner_since_msec, -1, "not seen yet")
	plugin._refresh_post_update_banner({"connection_blocked": false})
	assert_true(dock._update_banner.visible, "an unseen banner stays")
	assert_eq(scheduled.size(), 0, "no clock runs before the user is back")
	plugin._on_editor_focus_in()
	assert_true(plugin._post_update_banner_since_msec >= 0, "focus starts the minimum")
	assert_eq(scheduled.size(), 1, "the recheck is scheduled from that moment")
	assert_true(dock._update_banner.visible)
	var started: int = plugin._post_update_banner_since_msec
	plugin._on_editor_focus_in()
	assert_eq(plugin._post_update_banner_since_msec, started, "later focus does not restart it")
	plugin._dock = null
	dock.free()
	plugin._lifecycle = null
	plugin.free()


func test_another_banner_shown_meanwhile_is_never_withdrawn() -> void:
	## dsarno on #1381: once a different banner (here Retry endpoint setup)
	## replaces the completion banner, a later ready snapshot must not hide it.
	var fixture := _post_update_banner_fixture([])
	var plugin = fixture.plugin
	var dock = fixture.dock
	plugin._lifecycle = _BlockingLifecycle.new()
	plugin._present_endpoint_setup_failure("could not publish the endpoint pair")
	plugin._lifecycle = fixture.lifecycle
	assert_false(plugin._post_update_banner_active)
	plugin._post_update_banner_since_msec = BANNER_NOW_MSEC - Plugin.POST_UPDATE_BANNER_MIN_MSEC - 1
	plugin._refresh_post_update_banner({"connection_blocked": false})
	assert_true(dock._update_banner.visible)
	assert_contains(dock._update_label.text, "could not publish the endpoint pair")
	_free_post_update_banner_fixture(fixture)


func test_major_endpoint_activation_publishes_one_pair_before_repin() -> void:
	var settings := EditorInterface.get_editor_settings()
	var pair := {"http_port": 28111, "ws_port": 28112}
	settings.set_setting(McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS, pair)
	var plugin := EndpointActivationPlugin.new()
	var jobs := EndpointJobs.new()
	jobs.lifecycle = plugin._lifecycle
	var connection := FakeConnection.new()
	plugin._client_jobs = jobs
	plugin._connection = connection
	plugin._post_update_outcome = {"outcome": "success", "from_version": "3.2.5", "to_version": "4.0.5"}
	plugin._activate_startup_endpoints()
	assert_eq(plugin.resolved_ports, [28112] as Array[int])
	assert_eq(plugin.configured_policies.size(), 1)
	assert_eq(plugin._lifecycle._plan.http_port, 28111)
	assert_eq(plugin._lifecycle._plan.ws_port, 28112)
	assert_eq(plugin._lifecycle._plan.capability_path, McpTransportCapability.path_for_http_port(28111))
	assert_eq(connection.ws_port, 28112)
	var context := McpClientConfigurator.capture_launch_context()
	assert_eq(context.http_port, 28111)
	assert_eq(context.ws_port, 28112)
	assert_eq(jobs.repin_versions.size(), 1)
	assert_eq(jobs.activation_seen.context.http_port, 28111, "repin sees only the published new endpoint")
	assert_eq(jobs.activation_seen.context.ws_port, 28112)
	assert_eq(jobs.activation_seen.plan.capability_path, McpTransportCapability.path_for_http_port(28111), "lifecycle is frozen before the first migration worker")
	assert_eq(jobs.repin_versions[0].from, "3.2.5")
	assert_eq(settings.get_setting(McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS), pair)
	assert_false(plugin._normal_start_released)
	assert_eq(plugin.normal_starts, 0)
	plugin._connection = null
	plugin._client_jobs = null
	connection.free()
	jobs.free()
	plugin._lifecycle = null
	plugin.free()
	_restore_endpoint_test_settings()


func test_high_update_ports_leave_room_for_two_searches() -> void:
	var policy := {"http_port": 64667, "ws_port": 64668}
	# Simulate a search that only succeeds on the last port of each span.
	var last_free := func(start: int, span: int, _occupancy: Dictionary) -> int:
		return mini(start + span - 1, McpClientConfigurator.MAX_PORT)
	var result := Plugin._select_peer_ports(policy, {}, "4.3.1", {}, last_free)
	assert_eq(result.ports, {"http_port": 64511, "ws_port": 65535})


func test_no_free_ports_after_update_blocks_before_repin() -> void:
	var policy := McpClientConfigurator.capture_endpoint_policy()
	for first in [0, 28117]:
		var plugin := EndpointActivationPlugin.new()
		var jobs := FakeClientJobs.new()
		var dock := EndpointDock.new()
		plugin._client_jobs = jobs
		plugin._dock = dock
		plugin._post_update_outcome = {"outcome": "success", "from_version": "4.5.3", "to_version": "4.6.1"}
		var choices := [first, 0]
		var suggest := func(_start, _span, _occupancy): return choices.pop_front()
		var result := Plugin._select_peer_ports(policy, {}, "4.5.3", {}, suggest)
		plugin._apply_update_port_check(result)
		assert_eq(plugin._post_update_action, "retry_endpoints")
		assert_false(plugin._update_port_checked, "retry must probe again")
		assert_true(jobs.repin_versions.is_empty())
		assert_true(plugin.configured_policies.is_empty())
		assert_eq(plugin.normal_starts, 0)
		assert_eq(McpClientConfigurator.capture_endpoint_policy(), policy)
		plugin._dock = null
		plugin._client_jobs = null
		jobs.free()
		plugin._lifecycle = null
		plugin.free()


func test_invalid_endpoint_pair_blocks_before_effects_and_retry_precedes_repin() -> void:
	var settings := EditorInterface.get_editor_settings()
	settings.set_setting(McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS, {})
	var previous := McpClientConfigurator.capture_launch_context()
	var plugin := EndpointActivationPlugin.new()
	var jobs := FakeClientJobs.new()
	var dock := EndpointDock.new()
	plugin._client_jobs = jobs
	plugin._dock = dock
	plugin._post_update_outcome = {"outcome": "success", "from_version": "3.2.5", "to_version": "4.0.5"}
	plugin._activate_startup_endpoints()
	assert_true(plugin.resolved_ports.is_empty(), "malformed override is rejected before port reservation")
	assert_true(plugin.configured_policies.is_empty())
	assert_true(plugin._lifecycle._plan.is_empty(), "retry must not encounter an already frozen wrong plan")
	assert_true(jobs.repin_versions.is_empty())
	assert_eq(McpClientConfigurator.capture_launch_context(), previous)
	assert_eq(plugin._lifecycle.episode_snapshot().reason, "endpoint_setup_failed")
	assert_eq(dock.states.back().post_update_action, "retry_endpoints")
	assert_eq(dock.states.back().button_text, "Retry endpoint setup")
	assert_contains(str(dock.states.back().label_text), McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS)
	assert_false(plugin._update_barrier_blocked, "a settings error does not disable the plugin")
	plugin._on_dock_post_update_action_requested("retry")
	assert_true(jobs.repin_versions.is_empty(), "client migration retry cannot bypass endpoint selection")
	settings.set_setting(McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS, {"http_port": 28113, "ws_port": 28114})
	plugin._on_dock_post_update_action_requested("retry_endpoints")
	assert_eq(plugin._lifecycle._plan.http_port, 28113)
	assert_eq(plugin._lifecycle._plan.ws_port, 28114)
	assert_eq(jobs.repin_versions.size(), 1)
	assert_eq(plugin._post_update_action, "")
	assert_eq(plugin.normal_starts, 0)
	plugin._dock = null
	plugin._client_jobs = null
	jobs.free()
	plugin._lifecycle = null
	plugin.free()
	_restore_endpoint_test_settings()


func test_persisted_endpoint_pair_cannot_silently_change_during_ws_resolution() -> void:
	var settings := EditorInterface.get_editor_settings()
	var pair := {"http_port": 28115, "ws_port": 28116}
	settings.set_setting(McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS, pair)
	var plugin := EndpointActivationPlugin.new()
	plugin.forced_ws = 28117
	plugin._activate_startup_endpoints()
	assert_eq(plugin.resolved_ports, [28116] as Array[int])
	assert_true(plugin.configured_policies.is_empty())
	assert_true(plugin._lifecycle._plan.is_empty())
	assert_eq(plugin._lifecycle.episode_snapshot().reason, "endpoint_setup_failed")
	assert_eq(plugin.normal_starts, 0)
	assert_eq(settings.get_setting(McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS), pair)
	plugin._lifecycle = null
	plugin.free()
	_restore_endpoint_test_settings()


func test_non_major_activation_without_override_keeps_legacy_custom_ports() -> void:
	var settings := EditorInterface.get_editor_settings()
	settings.erase(McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS)
	settings.set_setting(McpSettings.SETTING_HTTP_PORT, 28118)
	settings.set_setting(McpClientConfigurator.SETTING_WS_PORT, 28119)
	var plugin := EndpointActivationPlugin.new()
	var jobs := FakeClientJobs.new()
	plugin._client_jobs = jobs
	plugin._post_update_outcome = {"outcome": "success", "from_version": "4.0.4", "to_version": "4.0.5"}
	plugin._activate_startup_endpoints()
	assert_false(settings.has_setting(McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS))
	assert_eq(plugin._lifecycle._plan.http_port, 28118)
	assert_eq(plugin._lifecycle._plan.ws_port, 28119)
	assert_eq(jobs.repin_versions.size(), 1)
	assert_eq(jobs.repin_versions[0].from, "4.0.4")
	plugin._client_jobs = null
	jobs.free()
	plugin._lifecycle = null
	plugin.free()
	_restore_endpoint_test_settings()


func test_successful_update_passes_retained_previous_cutoff_to_repin() -> void:
	var version := "0.0.0-cutoff-plugin-fixture"
	var root := "res://addons/.godot_ai_update/backup/" + version
	var path := root.path_join("plugin.cfg")
	assert_false(FileAccess.file_exists(path))
	if FileAccess.file_exists(path):
		return
	assert_eq(DirAccess.make_dir_recursive_absolute(root), OK)
	var config := ConfigFile.new()
	config.set_value("plugin", "version", version)
	config.set_value("plugin", "dependency_cutoff", "2025-01-02T03:04:05Z")
	assert_eq(config.save(path), OK)
	var plugin := Plugin.new()
	var jobs := FakeClientJobs.new()
	plugin._client_jobs = jobs
	plugin._post_update_outcome = {"outcome": "success", "from_version": version, "to_version": VERSION, "backup_root": root}
	plugin._begin_startup_release()
	assert_eq(jobs.previous_policy, {"known": true, "cutoff": "2025-01-02T03:04:05Z", "python": ""})
	assert_false(plugin._normal_start_released)
	plugin._client_jobs = null
	jobs.free()
	plugin._lifecycle = null
	plugin.free()
	assert_eq(DirAccess.remove_absolute(path), OK)
	assert_eq(DirAccess.remove_absolute(root), OK)
