@tool
extends McpTestSuite

## Lifecycle coverage for `ClientJobOwner`'s processing gate.
##
## `_process` is the only place a finished worker Thread is ever joined:
## `_poll_refresh` is the sole exit from RUNNING, `_poll_actions` the sole exit
## from an in-flight client action, and `_check_action_timeouts` the sole
## watchdog. If processing is off while a worker is alive, that worker runs to
## completion and is never realised — the status sweep stays RUNNING forever
## and a Configure row keeps its last
## published phase label. Nothing recovers short of an editor restart, which
## lands in the same state.
##
## The ordering that matters is not obvious: the composition root adds this
## node, wires it, and calls `activate()` all inside the plugin's
## `_enter_tree`, and Godot defers a child's `_ready` until the parent's tree
## entry returns. `_ready` therefore runs LAST, after activation — so a
## `_ready` that recomputes the gate from in-flight work alone silently
## cancels the activation that already happened.

const ClientJobOwner := preload("res://addons/godot_ai/utils/client_job_owner.gd")


func suite_name() -> String:
	return "client_job_owner"


## Reproduce the real startup order: the owner is parented while the parent is
## still outside the tree (so `_ready` is deferred exactly as it is inside
## `EditorPlugin._enter_tree`), activated, and only then does the tree entry
## complete and fire `_ready`.
func _enter_tree_like_the_plugin(activate_before_ready: bool) -> Dictionary:
	var parent := Node.new()
	var owner: Node = ClientJobOwner.new()
	## Parent is out of tree, so this does NOT fire `_ready` yet.
	parent.add_child(owner)
	if activate_before_ready:
		owner.activate()
	var root := (Engine.get_main_loop() as SceneTree).root
	## Tree entry completes here; `_ready` fires during this call.
	root.add_child(parent)
	return {"parent": parent, "owner": owner, "root": root}


func _tear_down(context: Dictionary) -> void:
	var parent: Node = context["parent"]
	(context["root"] as Node).remove_child(parent)
	parent.free()


func test_ready_after_activate_keeps_processing() -> void:
	## Regression: `_ready` used to recompute the gate from in-flight work only,
	## so an owner activated during `_enter_tree` had processing switched back
	## off the moment its deferred `_ready` ran. Every later refresh and client
	## action then completed on its worker and was never joined.
	var context := _enter_tree_like_the_plugin(true)
	var owner: Node = context["owner"]
	assert_true(
		owner.is_processing(),
		"activate() ran before the deferred _ready(); _ready must not cancel the poll loop"
	)
	_tear_down(context)


func test_ready_without_activation_stays_inert() -> void:
	## The other half of the contract: construction is inert. A script that
	## defines `_process` is processing by default, so an owner that was never
	## activated and has no work in flight still has to switch it off.
	var context := _enter_tree_like_the_plugin(false)
	var owner: Node = context["owner"]
	assert_false(
		owner.is_processing(),
		"An unactivated owner with no work in flight must not poll"
	)
	_tear_down(context)


func test_ready_with_work_in_flight_keeps_processing() -> void:
	## The post-update migration path: `begin_post_update_repin` starts its
	## worker before this node is ready, so `_ready` must not cancel the poll
	## for a thread that is already running. This case was already correct and
	## is why the bug only reproduced on ordinary starts.
	var parent := Node.new()
	var owner: Node = ClientJobOwner.new()
	parent.add_child(owner)
	## Stand in for a live action slot without spawning a real Thread —
	## `_has_work_in_flight()` only asks whether the slot table is populated.
	owner._action_threads["claude_code"] = null
	var root := (Engine.get_main_loop() as SceneTree).root
	root.add_child(parent)
	assert_true(
		owner.is_processing(),
		"_ready() must keep polling for work that was admitted before it ran"
	)
	owner._action_threads.clear()
	root.remove_child(parent)
	parent.free()


func test_deferred_entry_names_another_port_and_does_not_wait_for_the_user() -> void:
	var context := {"http_port": 8005}
	var values := PackedStringArray(["uvx", "--from", "godot-ai==4.6.2", "godot-ai", "attach", "--port", "8001"])
	assert_eq(ClientJobOwner._deferred_entry("cursor", {"owned": true, "launch_values": values}, context), {
		"id": "cursor", "reason": "set to port 8001; this editor uses port 8005",
		"preserved": true, "other_port": 8001,
	})
	var same_port := values.duplicate()
	same_port[6] = "8005"
	var no_such_port := values.duplicate()
	no_such_port[6] = "65536"
	for details in [
		{"owned": true, "launch_values": no_such_port},
		{"owned": true, "launch_values": same_port},
		{"owned": false, "launch_values": values},
		{"owned": true, "launch_values": PackedStringArray(["http://192.0.2.1:8001/mcp"])},
		{"owned": true, "launch_values": PackedStringArray(["godot-ai", "attach"])},
		{},
	]:
		var entry: Dictionary = ClientJobOwner._deferred_entry("cursor", details, context)
		assert_false(entry.has("other_port"), str(details))
		assert_false(entry.preserved, "an entry this editor cannot place still needs the user: %s" % details)
		assert_contains(entry.reason, "differs from what Configure wrote")
	context["temporary_ports"] = true
	assert_eq(
		ClientJobOwner._deferred_entry("cursor", {"owned": true, "launch_values": values}, context).reason,
		"this editor is using temporary ports"
	)


func test_activate_is_inert_after_shutdown() -> void:
	## `quiesce()` makes SHUTTING_DOWN sticky; a late activate() must not
	## reopen the owner or restart its poll loop behind a drained worker pool.
	var owner: Node = ClientJobOwner.new()
	owner.quiesce()
	owner.activate()
	assert_false(
		owner.is_processing(),
		"activate() must stay inert once the owner has been quiesced"
	)
	assert_false(owner.snapshot().get("accepting_work", true))
	owner.free()


class ControlledOwner:
	extends "res://addons/godot_ai/utils/client_job_owner.gd"
	var release := Semaphore.new()
	var outcome := {"status": "ok"}
	var started: Array[String] = []
	func _begin_action(client_id: String, action: String, request_id: String) -> Dictionary:
		var result := super._begin_action(client_id, action, request_id)
		if result.ok:
			started.append(client_id)
		return result
	func _run_action(client_id: String, action: String, _url: String, _context: Dictionary, _prewarm: bool) -> Dictionary:
		release.wait()
		return {"client_id": client_id, "action": action, "result": outcome.duplicate(true), "prewarm": {}}


func _wait_for_completions(owner: Node, results: Array, count: int) -> void:
	var deadline := Time.get_ticks_msec() + 2000
	while results.size() < count and Time.get_ticks_msec() < deadline:
		owner._process(0.0)
		OS.delay_usec(100)


func test_ui_actions_queue_and_mcp_busy_never_joins_the_queue() -> void:
	if McpClientMutationLock.is_locked():
		skip("a real client mutation safety claim already exists")
		return
	var owner := ControlledOwner.new()
	var results: Array = []
	owner.action_completed.connect(func(id: String, action: String, result: Dictionary, _prewarm: Dictionary) -> void:
		results.append({"id": id, "action": action, "result": result})
	)
	(Engine.get_main_loop() as SceneTree).root.add_child(owner)
	owner.activate()
	assert_true(owner.request_action("codex", "configure"), "first action must be admitted: " + str(owner.snapshot()))
	assert_true(owner.request_action("cursor", "remove"), "second action must be queued: " + str(owner.snapshot()))
	assert_false(owner.request_action("cursor", "configure"), "duplicate queued client is refused")
	assert_eq(owner._action_threads.size(), 1)
	assert_eq(owner.snapshot().action_phases.get("cursor"), "queued")
	var busy := owner.request_mcp_action("not-admitted", "grok", "configure")
	assert_false(busy.ok)
	assert_contains(str(busy.error), "Retry")
	assert_false(busy.has("deferred_timeout_ms"))
	owner._report_action_timeout("codex", 75000)
	assert_eq(owner._action_threads.size(), 1, "timeout cannot release an unjoined worker")
	assert_eq(owner.snapshot().action_phases.get("cursor"), "queued")
	owner.release.post()
	_wait_for_completions(owner, results, 1)
	owner.release.post()
	_wait_for_completions(owner, results, 2)
	owner.quiesce()
	owner.free()
	assert_eq(results.size(), 2)
	if results.size() == 2:
		assert_eq(results[0].id, "codex")
		assert_eq(results[1].id, "cursor")
		assert_eq(results[1].action, "remove")
		assert_eq(results[1].result.status, "ok")


func test_cancel_queued_configure_preserves_other_actions() -> void:
	_assert_queued_cancellation("configure")


func test_cancel_queued_remove_preserves_other_actions() -> void:
	_assert_queued_cancellation("remove")


func _assert_queued_cancellation(action: String) -> void:
	if McpClientMutationLock.is_locked():
		skip("a real client mutation safety claim already exists")
		return
	var owner := ControlledOwner.new()
	var results: Array = []
	owner.action_completed.connect(func(id: String, completed_action: String, result: Dictionary, _prewarm: Dictionary) -> void:
		results.append({"id": id, "action": completed_action, "result": result})
	)
	(Engine.get_main_loop() as SceneTree).root.add_child(owner)
	owner.activate()
	assert_true(owner.request_mcp_action("running-mcp", "codex", "configure").ok)
	assert_true(owner.request_action("cursor", action))
	assert_true(owner.request_action("grok", "configure"))
	assert_false(owner.cancel_pending_action("codex"), "running MCP worker cannot be cancelled as pending")
	assert_true(owner.cancel_pending_action("cursor"))
	assert_false(owner.cancel_pending_action("cursor"), "stale cancel is a no-op")
	assert_false(owner.cancel_pending_action("unknown-client"))
	assert_false(owner.request_mcp_action("cancel-through-mcp", "grok", "cancel").ok)
	assert_eq(owner.snapshot().action_phases.get("grok"), "queued")
	assert_eq(results.size(), 1)
	if results.size() == 1:
		assert_eq(results[0].id, "cursor")
		assert_eq(results[0].action, action)
		assert_eq(results[0].result.status, "cancelled")
	owner.release.post()
	_wait_for_completions(owner, results, 2)
	owner.release.post()
	_wait_for_completions(owner, results, 3)
	assert_eq(owner.started, ["codex", "grok"], "cancelled entry never starts; survivor order is preserved")
	assert_eq(results.size(), 3)
	if results.size() == 3:
		assert_eq(results[1].id, "codex")
		assert_eq(results[2].id, "grok")
	owner.release.post()
	owner.release.post()
	assert_true(owner.quiesce().ok)
	owner.free()


func test_quiesce_discards_queued_actions_without_running_them_after_resume() -> void:
	if McpClientMutationLock.is_locked():
		skip("a real client mutation safety claim already exists")
		return
	var owner := ControlledOwner.new()
	var results: Array = []
	owner.action_completed.connect(func(id: String, _action: String, result: Dictionary, _prewarm: Dictionary) -> void:
		results.append({"id": id, "result": result})
	)
	(Engine.get_main_loop() as SceneTree).root.add_child(owner)
	owner.activate()
	assert_true(owner.request_action("codex", "configure"), "first action must be admitted: " + str(owner.snapshot()))
	assert_true(owner.request_action("cursor", "remove"), "second action must be queued: " + str(owner.snapshot()))
	owner.release.post()
	var drained := owner.quiesce()
	assert_true(drained.ok, "controlled worker must drain safely: " + str(drained))
	assert_eq(owner.snapshot().busy_actions, [])
	owner.resume_after_quiesce()
	owner._process(0.0)
	assert_eq(owner.snapshot().busy_actions, [])
	owner.quiesce()
	owner.free()
	assert_eq(results.size(), 0, "quiesce suppresses pending and running completion callbacks")


func test_unproven_worker_blocks_queued_and_other_client_mutations() -> void:
	_assert_unsafe_result_blocks_queue("termination_failed")


func test_failed_lock_release_blocks_queued_and_other_client_mutations() -> void:
	_assert_unsafe_result_blocks_queue("mutation_lock_release_failed")


func _assert_unsafe_result_blocks_queue(unsafe_flag: String) -> void:
	if McpClientMutationLock.is_locked():
		skip("a real client mutation safety claim already exists")
		return
	var previous: Variant = Engine.get_meta(ClientJobOwner.MUTATION_UNPROVEN_META, {})
	var owner := ControlledOwner.new()
	var results: Array = []
	owner.outcome = {"status": "error", unsafe_flag: true, "message": "unsafe worker"}
	owner.action_completed.connect(func(id: String, _action: String, result: Dictionary, _prewarm: Dictionary) -> void:
		results.append({"id": id, "result": result})
	)
	(Engine.get_main_loop() as SceneTree).root.add_child(owner)
	owner.activate()
	assert_true(owner.request_action("codex", "configure"), "first action must be admitted: " + str(owner.snapshot()))
	assert_true(owner.request_action("cursor", "remove"), "second action must be queued: " + str(owner.snapshot()))
	owner.release.post()
	_wait_for_completions(owner, results, 2)
	var blocked := owner.request_mcp_action("also-blocked", "grok", "configure")
	owner.release.post()
	var drained := owner.quiesce()
	owner.free()
	Engine.set_meta(ClientJobOwner.MUTATION_UNPROVEN_META, previous)
	assert_false(blocked.ok)
	assert_true(bool(blocked.get("termination_failed", false)))
	assert_false(drained.ok)
	assert_eq(results.size(), 2)
	if results.size() == 2:
		assert_eq(results[0].id, "codex")
		assert_eq(results[1].id, "cursor")
		assert_eq(results[1].result.status, "error")
		assert_contains(str(results[1].result.message), "safety-locked")


func test_a_stale_row_that_names_no_endpoint_is_held() -> void:
	## CodeRabbit #1370: an OpenCode entry can read stale without launch
	## values (an old entry left in another tier); it must not be bulk-moved.
	var mismatch := McpClient.Status.CONFIGURED_MISMATCH
	var results := {
		"opencode": {"status": mismatch, "error_msg": ""},
		"cursor": {"status": mismatch, "error_msg": ""},
		"zed": {"status": McpClient.Status.CONFIGURED, "error_msg": ""},
	}
	var endpoints := {}
	ClientJobOwner._note_endpoint(results, endpoints, "opencode", {})
	ClientJobOwner._note_endpoint(results, endpoints, "cursor", {
		"launch_values": PackedStringArray(["godot-ai", "attach", "--port", "8000"]),
	})
	ClientJobOwner._note_endpoint(results, endpoints, "zed", {})
	assert_eq(results.opencode.get("hold"), {"reason": "unknown"})
	assert_false(results.cursor.has("hold"), "a named endpoint is placed by the listener check")
	assert_eq(endpoints.cursor, {"port": 8000, "host": "", "known": true})
	assert_false(results.zed.has("hold"), "only stale rows are held")


func test_sweep_marks_entries_served_elsewhere_or_not_placeable() -> void:
	var listener := TCPServer.new()
	var busy := 0
	for candidate in range(47610, 47640):
		if listener.listen(candidate, "127.0.0.1") == OK:
			busy = candidate
			break
	assert_true(busy > 0, "a local port to listen on")
	## CodeRabbit #1370: find a port that is actually free, not busy + 1.
	var free_port := 0
	for candidate in range(47640, 47700):
		var probe := TCPServer.new()
		if probe.listen(candidate, "127.0.0.1") == OK:
			probe.stop()
			free_port = candidate
			break
	assert_true(free_port > 0, "a free local port")
	var mismatch := McpClient.Status.CONFIGURED_MISMATCH
	var results := {
		"busy": {"status": mismatch, "error_msg": ""},
		"stale": {"status": mismatch, "error_msg": ""},
		"ours": {"status": mismatch, "error_msg": ""},
		"remote": {"status": mismatch, "error_msg": ""},
		"unknown": {"status": mismatch, "error_msg": ""},
		"explained": {"status": mismatch, "error_msg": "registered at user scope, not local"},
		"current": {"status": McpClient.Status.CONFIGURED, "error_msg": ""},
	}
	var local := func(port: int) -> Dictionary: return {"port": port, "host": "", "known": true}
	var endpoints := {
		"busy": local.call(busy),
		"stale": local.call(free_port),
		"ours": local.call(8000),
		"remote": {"port": 8443, "host": "studio.example.com", "known": true},
		"unknown": {"port": 0, "host": "", "known": false},
		"explained": local.call(busy),
		"current": local.call(busy),
	}
	ClientJobOwner._mark_other_endpoints(results, endpoints, 8000)
	listener.stop()
	assert_eq(int(results.busy.get("elsewhere_port", 0)), busy, "a listener on its port: another program's")
	assert_false(results.busy.has("hold"))
	assert_false(results.stale.has("elsewhere_port"), "nothing listening: plain drift")
	if results.stale.has("hold"):
		## Only where the listener check itself cannot answer.
		assert_eq(results.stale.hold, {"reason": "unchecked", "port": free_port})
	assert_false(results.ours.has("elsewhere_port") or results.ours.has("hold"), "our own port is plain drift")
	assert_eq(results.remote.get("hold"), {"reason": "remote", "host": "studio.example.com", "port": 8443})
	assert_eq(results.unknown.get("hold"), {"reason": "unknown"})
	assert_false(results.explained.has("elsewhere_port"), "a row the probe explains keeps its own words")
	## dsarno on #1370: it is still held, so auto-repair and Reconfigure
	## leave another program's port alone.
	assert_eq(results.explained.get("hold"), {"reason": "elsewhere", "port": busy})
	assert_false(results.current.has("elsewhere_port"), "only stale entries are marked")
