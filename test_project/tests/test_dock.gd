@tool
extends McpTestSuite

## Tests for McpDock's install-mode surfacing (see #144). Cannot mock the
## static McpClientConfigurator calls, so we just assert the text tracks
## whatever mode the current test environment is actually running in.

const McpDockScript = preload("res://addons/godot_ai/mcp_dock.gd")
const ClientJobOwnerScript = preload("res://addons/godot_ai/utils/client_job_owner.gd")
const GodotAiPlugin := preload("res://addons/godot_ai/plugin.gd")
const PortPickerPanelScript = preload("res://addons/godot_ai/dock_panels/port_picker_panel.gd")
const LogViewerScript = preload("res://addons/godot_ai/dock_panels/log_viewer.gd")

class _IntentRecorder:
	var force_restart_calls := 0
	var recover_calls := 0
	var primary_calls := 0
	var stop_calls := 0

	func on_lifecycle_action(action: int) -> void:
		if action == McpDockScript.LifecycleAction.RECOVER_INCOMPATIBLE:
			recover_calls += 1
		elif action == McpDockScript.LifecycleAction.RESTART_SERVER:
			force_restart_calls += 1

	func on_dev_server_action(action: int) -> void:
		if action == McpDockScript.DevServerAction.START_OR_RESTART:
			primary_calls += 1
		elif action == McpDockScript.DevServerAction.STOP:
			stop_calls += 1


class _RefreshCountingOwner extends ClientJobOwnerScript:
	var refresh_requests := 0

	func request_status_refresh(_ids: Array[String], _force := false) -> bool:
		refresh_requests += 1
		return false


static func _finished_thread_noop() -> void:
	pass


static func _finished_thread_payload(payload: Dictionary) -> Dictionary:
	return payload


var _dock: Node


func suite_name() -> String:
	return "dock"


func suite_setup(_ctx: Dictionary) -> void:
	_dock = McpDockScript.new()


func suite_teardown() -> void:
	if _dock != null:
		_dock.free()
		_dock = null


func test_install_mode_text_matches_environment() -> void:
	var text: String = _dock._install_mode_text()
	assert_true(text.begins_with("Version: "), "Expected prefix 'Version: ', got: %s" % text)
	if McpClientConfigurator.is_dev_checkout():
		assert_eq(text, "Version: dev (git clone)", "a label, not an instruction")
		assert_contains(_dock._install_mode_tooltip(), "git pull", "the tooltip says how to update")
	else:
		assert_contains(text, "v%s" % McpClientConfigurator.get_plugin_version())


func test_install_mode_tooltip_is_nonempty() -> void:
	var tooltip: String = _dock._install_mode_tooltip()
	assert_false(tooltip.is_empty(), "Tooltip must not be empty")


func test_install_label_mouse_filter_allows_tooltip() -> void:
	# Label.mouse_filter defaults to IGNORE, which silently swallows hover
	# events and prevents tooltip_text from ever firing. Regression guard.
	_dock._build_ui()
	assert_eq(_dock._install_label.mouse_filter, Control.MOUSE_FILTER_STOP)


func test_clients_header_and_actions_use_narrow_layout() -> void:
	## The dock's minimum width is the max of the direct VBox children. Keep
	## the Clients section split so the header/count and action buttons do not
	## add their minimum widths into one wide HBox row.
	_dock._build_ui()
	var clients_header_row := _dock._clients_summary_label.get_parent() as HBoxContainer
	assert_true(clients_header_row != null, "Clients header row should exist")
	var has_clients_header := false
	for row_child in clients_header_row.get_children():
		if row_child is Label:
			var label := row_child as Label
			if label.text == "Clients":
				has_clients_header = true
				break
	assert_true(has_clients_header, "Summary count should stay with the Clients header")
	assert_true(_dock._clients_summary_label.clip_text,
		"Summary count should ellipsize instead of expanding the dock")
	assert_eq(
		_dock._clients_summary_label.text_overrun_behavior,
		TextServer.OVERRUN_TRIM_ELLIPSIS,
		"Summary count should use ellipsis overrun")

	var body := clients_header_row.get_parent() as VBoxContainer
	assert_true(body != null,
		"Dock body should own regular rows while status/install stay pinned")
	assert_eq(body.name, "DockBody",
		"Clients header row should live inside the scrollable dock body")
	var body_scroll := body.get_parent() as ScrollContainer
	assert_true(body_scroll != null,
		"Scrollable body should keep lower dock rows from forcing minimum height")
	assert_eq(body_scroll.horizontal_scroll_mode, ScrollContainer.SCROLL_MODE_DISABLED,
		"Dock body should wrap horizontally instead of showing a sideways scrollbar")

	var header_idx := body.get_children().find(clients_header_row)
	assert_gt(header_idx, -1, "Clients header row should be a scroll-body child")
	assert_true(header_idx + 1 < body.get_child_count(),
		"Clients actions row should follow the header row")
	var clients_actions := body.get_child(header_idx + 1)
	assert_true(clients_actions is HFlowContainer,
		"Client actions should wrap in an HFlowContainer")
	var actions_flow := clients_actions as HFlowContainer
	var button_texts: Array[String] = []
	for action_child in actions_flow.get_children():
		var button := action_child as Button
		if button != null:
			button_texts.append(button.text)
	var expected: Array[String] = ["Refresh", "Clients & Tools"]
	assert_eq(button_texts, expected,
		"Client action buttons should stay compact and keep their handlers")
	assert_eq(_dock._clients_window.title, "Godot AI Settings",
		"Clients & Tools window should title the settings surface with product context")
	var tabs := _dock._clients_window.get_child(0) as TabContainer
	assert_true(tabs != null, "Clients & Tools window should contain a tab container")
	assert_eq(tabs.get_tab_title(0), "Clients")
	assert_eq(tabs.get_tab_title(1), "Tools")

func test_settings_tab_scrolls_instead_of_clipping() -> void:
	## The Settings tab stacks Vision Routing plus the Remote access
	## disclosure — content that can outgrow the window's minimum height.
	## It must scroll like the Clients and Tools tabs, never force a taller
	## window (#1090).
	_dock._build_ui()
	var tabs := _dock._clients_window.get_child(0) as TabContainer
	assert_true(tabs != null, "precondition: Clients & Tools window has tabs")
	var settings_margin := tabs.get_node_or_null("Settings") as MarginContainer
	assert_true(settings_margin != null, "precondition: Settings tab exists")
	var settings_scroll := settings_margin.get_child(0) as ScrollContainer
	assert_true(settings_scroll != null,
		"Settings content should scroll instead of forcing the window taller")
	assert_eq(settings_scroll.horizontal_scroll_mode, ScrollContainer.SCROLL_MODE_DISABLED,
		"Settings labels wrap, so the tab should never scroll sideways")
	assert_eq(settings_scroll.size_flags_vertical, Control.SIZE_EXPAND_FILL,
		"Scroll area should fill the tab so the scrollbar spans the content")
	var settings_body := settings_scroll.get_child(0) as VBoxContainer
	assert_true(settings_body != null,
		"Settings controls should stay in one vertical stack inside the scroll")
	var fold_count := 0
	for section in settings_body.get_children():
		if section is FoldableContainer:
			fold_count += 1
	assert_eq(fold_count, 1,
		"Remote access disclosure should remain part of the scrollable stack")


func test_connected_status_stays_compact_across_client_readiness() -> void:
	_dock._build_ui()
	_dock.present_transport_snapshot({"connected": true, "status": {"phase": "connected"}})
	_dock.present_client_work_snapshot({"refresh_completed": false})

	_dock._refresh_clients_summary()
	assert_eq(
		_dock._status_label.text,
		"Server connected",
		"Connected status should stay compact before the initial status sweep completes",
	)

	_dock.present_client_work_snapshot({"refresh_completed": true})
	_dock._refresh_clients_summary()
	## Only a connected client earns the green check: with none set up here
	## the server is merely running, and the dot says so in gray.
	assert_eq(
		_dock._status_label.text,
		"Server running — no AI client set up yet",
		"Connected status should say no client is set up yet",
	)
	assert_eq(_dock._status_icon.state, McpDockScript.StatusDot.State.NEUTRAL)

	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	_dock._apply_row_status(any_id, McpClient.Status.CONFIGURED)
	_dock._refresh_clients_summary()
	assert_eq(
		_dock._status_label.text,
		"Server connected",
		"Connected status should stay compact once setup has started",
	)

	var ids := McpClientConfigurator.client_ids()
	if ids.size() < 2:
		skip("Need at least two clients registered")
		return
	_dock._apply_row_status(ids[1], McpClient.Status.CONFIGURED)
	_dock._refresh_clients_summary()
	assert_eq(
		_dock._status_label.text,
		"Server connected",
		"Connected status should stay compact with multiple configured AI clients",
	)


func test_transport_status_text_distinguishes_each_reconnect_phase() -> void:
	assert_eq(
		McpDockScript._transport_status_text({"phase": "connecting", "attempt": 3}),
		"Connecting — attempt 3",
	)
	assert_eq(
		McpDockScript._transport_status_text(
			{"phase": "retrying", "attempt": 4, "retry_in_sec": 2.1}
		),
		"Retrying in 3s — attempt 4",
	)
	assert_eq(
		McpDockScript._transport_status_text({"phase": "closing", "attempt": 4}),
		"Disconnecting…",
	)
	assert_eq(
		McpDockScript._transport_status_text({"phase": "blocked", "attempt": 4}),
		"Connection blocked",
	)


func test_update_status_renders_transport_phase_and_transient_reason() -> void:
	_dock._build_ui()
	_dock.present_transport_snapshot({
		"connected": false,
		"status": {
		"phase": "connecting",
		"attempt": 2,
		"state_elapsed_sec": 10.0,
		"reason": "Server rejected the editor auth token.",
		},
	})
	_dock._startup_grace_until_msec = 0

	_dock._update_status()

	assert_eq(_dock._status_label.text, "Connecting — attempt 2")
	assert_eq(
		_dock._status_label.tooltip_text,
		"Connecting — attempt 2\nServer rejected the editor auth token.",
		"the clipped label's tooltip carries the full heading and the transient detail",
	)


func test_update_status_hides_stale_transient_reason_while_connected() -> void:
	_dock._build_ui()
	_dock.present_transport_snapshot({
		"connected": true,
		"status": {
		"phase": "connected",
		"attempt": 0,
		"state_elapsed_sec": 0.0,
		"reason": "Previous peer rejected the editor auth token.",
		},
	})
	_dock._startup_grace_until_msec = 0

	_dock._update_status()

	assert_eq(_dock._status_label.text, "Server connected")
	assert_eq(
		_dock._status_label.tooltip_text,
		"Server connected",
		"an OPEN connection must not show the previous peer's transient reason",
	)


func test_empty_client_cta_visible_only_until_a_client_is_configured() -> void:
	_dock._build_ui()
	_dock.present_client_work_snapshot({"refresh_completed": false})
	_dock._refresh_clients_summary()
	assert_false(
		_dock._client_empty_cta_btn.visible,
		"CTA should stay hidden until the initial client status sweep proves there are no configured clients",
	)

	_dock.present_client_work_snapshot({"refresh_completed": true})
	_dock._refresh_clients_summary()
	assert_true(
		_dock._client_empty_cta_btn.visible,
		"First-run dock should surface a direct configure-client CTA",
	)

	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	_dock._apply_row_status(any_id, McpClient.Status.CONFIGURED)
	_dock._refresh_clients_summary()
	assert_false(
		_dock._client_empty_cta_btn.visible,
		"CTA should collapse once at least one AI client is configured",
	)

	_dock._apply_row_status(any_id, McpClient.Status.NOT_CONFIGURED)
	_dock._refresh_clients_summary()
	assert_true(
		_dock._client_empty_cta_btn.visible,
		"CTA should reappear when the last configured AI client is removed",
	)

	_dock._apply_row_status(any_id, McpClient.Status.CONFIGURED_MISMATCH, "", null, 47999)
	_dock._refresh_clients_summary()
	assert_true(_dock._client_empty_cta_btn.visible, "a client set up for another editor is not set up here")
	assert_eq(_dock._client_empty_cta_btn.text, "Use a Client With This Editor →")
	assert_true(_dock._elsewhere_label.get_index() < _dock._client_empty_cta_btn.get_index(),
		"the gray line that explains the button sits above it")
	_dock._apply_row_status(any_id, McpClient.Status.NOT_CONFIGURED)
	_dock._refresh_clients_summary()
	assert_eq(_dock._client_empty_cta_btn.text, "Configure an AI Client →")


func test_drift_banner_hidden_when_no_mismatched_clients() -> void:
	## The amber banner should stay hidden until a sweep finds at least one
	## mismatched client — otherwise it'd flash up on every `_build_ui` call
	## and become noise. See #166.
	_dock._build_ui()
	assert_false(_dock._drift_banner.visible, "Banner must default to hidden")
	_dock._refresh_drift_banner([] as Array[String])
	assert_false(_dock._drift_banner.visible, "Empty mismatched list must keep banner hidden")


func test_drift_banner_surfaces_mismatched_client_names() -> void:
	## The banner leads with the affected client display names — that's the
	## only thing the user can act on. The active server URL is shown on
	## the WS:/HTTP: line above and doesn't need to repeat here.
	_dock._build_ui()
	_dock._refresh_drift_banner(["claude_code"] as Array[String])
	assert_true(_dock._drift_banner.visible, "Non-empty mismatched list must show banner")
	assert_contains(_dock._drift_label.text, "Claude Code",
		"Banner should list the display names of mismatched clients")
	assert_eq(_dock._drift_label.text, "Claude Code doesn't match this editor's server.",
		"Singular form states the mismatch without prescribing a rewrite")
	_dock._refresh_drift_banner(["claude_code", "codex"] as Array[String])
	assert_contains(_dock._drift_label.text, "don't match this editor's server.",
		"Plural form agrees with the client list")


func test_drift_banner_no_op_when_mismatched_set_unchanged() -> void:
	## The banner caches the last mismatched set so that focus-in sweeps
	## that find the same drift don't repaint identical text. The cache
	## also powers `_on_reconfigure_mismatched`, so verifying it's
	## populated locks the contract in. See #166.
	_dock._build_ui()
	_dock._refresh_drift_banner(["claude_code"] as Array[String])
	assert_eq(_dock._last_mismatched_ids, ["claude_code"] as Array[String],
		"Cache must reflect the most recent sweep so the Reconfigure button can iterate it")
	var first_text: String = _dock._drift_label.text

	# Mutate the label out-of-band; if the second call early-returns as it
	# should, our text edit survives. If it ignores the cache and rewrites,
	# our edit is overwritten.
	_dock._drift_label.text = "SENTINEL — should survive a no-op refresh"
	_dock._refresh_drift_banner(["claude_code"] as Array[String])
	assert_eq(_dock._drift_label.text, "SENTINEL — should survive a no-op refresh",
		"Identical mismatched set must skip repaint")

	# A different set must repaint.
	_dock._refresh_drift_banner(["codex"] as Array[String])
	assert_true(_dock._drift_label.text != "SENTINEL — should survive a no-op refresh")
	assert_true(_dock._drift_label.text != first_text, "Different set must produce different text")


func test_apply_row_status_renders_mismatch_as_amber_with_url_hint() -> void:
	## The row UI is the per-client mirror of the dock-level banner —
	## amber dot + "URL out of date" suffix on the name label so a
	## glance at the row identifies it as drift, not a fresh install.
	_dock._build_ui()
	var any_id := McpClientConfigurator.client_ids()[0]
	_dock._apply_row_status(any_id, McpClient.Status.CONFIGURED_MISMATCH)
	var row: Dictionary = _dock._client_rows[any_id]
	var dot: Control = row["dot"]
	assert_eq(dot.get("color"), McpDockScript.Palette.warning, "Mismatch must use amber dot")
	assert_contains((row["name_label"] as Label).text, "URL out of date",
		"Mismatched row must label itself so the user reads it as drift")
	assert_eq((row["configure_btn"] as Button).text, "Reconfigure",
		"Mismatched rows offer the same Reconfigure action as the banner")


func test_apply_row_status_mismatch_prefers_probe_message() -> void:
	## A `{scope}` client can drift by being registered in a scope the user
	## did not select (#872). "URL out of date" is a wrong description of
	## that, so a probe-supplied message wins the label.
	_dock._build_ui()
	var any_id := McpClientConfigurator.client_ids()[0]
	_dock._apply_row_status(
		any_id, McpClient.Status.CONFIGURED_MISMATCH, "registered at user scope, not project"
	)
	var row: Dictionary = _dock._client_rows[any_id]
	assert_eq(row["dot"].color, McpDockScript.Palette.warning,
		"a scope mismatch is still drift, so it stays amber")
	var label := (row["name_label"] as Label).text
	assert_contains(label, "registered at user scope, not project",
		"the probe's own words must reach the row")
	assert_false(label.contains("URL out of date"),
		"a scope mismatch is not a stale URL — that label would misdescribe it")


func test_client_rows_show_config_file_buttons_only_for_file_clients() -> void:
	_dock._build_ui()
	var file_id := "cursor"
	if not _dock._client_rows.has(file_id):
		skip("Cursor client not registered")
		return
	var file_row: Dictionary = _dock._client_rows[file_id]
	var file_path := McpClientConfigurator.config_path(file_id)
	assert_false(file_path.is_empty(), "Cursor should expose a config path")
	assert_eq(String(file_row.get("config_path", "")), file_path)
	assert_true((file_row["open_config_btn"] as Button).visible,
		"File-based clients must show Open config file")
	assert_true((file_row["reveal_btn"] as Button).visible,
		"File-based clients must show Reveal in folder")
	assert_contains((file_row["open_config_btn"] as Button).tooltip_text, file_path,
		"Open tooltip should carry the full path without widening the row")

	## #kimi-mcp-json: kimi_code used to be the only "pure CLI" (no JSON
	## fallback) client in the registry, so this branch hardcoded its id.
	## It moved to config_type "json" (see test_kimi_code_client_json_descriptor
	## in test_clients.gd) because Kimi Code has no `mcp` CLI subcommand.
	## Discover a pure-CLI example dynamically instead of re-pinning to a
	## specific id, so this assertion degrades to a clear skip — not a false
	## pass or an unrelated failure — if the registry currently has none.
	var cli_id := ""
	for id in McpClientConfigurator.client_ids():
		var c := McpClientRegistry.get_by_id(String(id))
		if c != null and c.config_type == "cli" and not c.has_json_fallback():
			cli_id = String(id)
			break
	if cli_id.is_empty() or not _dock._client_rows.has(cli_id):
		skip("No pure CLI client (config_type \"cli\" with no JSON fallback) currently registered")
		return
	var cli_row: Dictionary = _dock._client_rows[cli_id]
	assert_eq(String(cli_row.get("config_path", "")), "")
	assert_false((cli_row["open_config_btn"] as Button).visible,
		"Pure CLI clients should not show a dead Open config file button")
	assert_false((cli_row["reveal_btn"] as Button).visible,
		"Pure CLI clients should not show a dead Reveal in folder button")


func test_incompatible_server_does_not_paint_client_rows_error() -> void:
	## INCOMPATIBLE skips health interpretation so Configure
	## can still write pins (#916). Rows must not be painted ERROR/red with
	## the blocked-server paragraph — that made Configure unusable.
	_dock.present_lifecycle_snapshot({
		"state": McpServerState.INCOMPATIBLE,
		"message": "Port 8000 is occupied by godot-ai server v1.2.10; plugin expects v2.2.0.",
		"connection_blocked": true,
	})
	_dock._build_ui()

	var any_id := McpClientConfigurator.client_ids()[0]
	var row: Dictionary = _dock._client_rows[any_id]
	var dot: Control = row["dot"]
	var name_label := row["name_label"] as Label
	var display_name := McpClientConfigurator.client_display_name(any_id)
	_dock._refresh_all_client_statuses()
	assert_ne(dot.get("color"), McpDockScript.Palette.error, "INCOMPATIBLE must not paint client rows ERROR/red")
	assert_eq(dot.get("color"), McpDockScript.Palette.muted,
		"skipped interpretation leaves the initial muted dot")
	assert_false(
		name_label.text.contains("Port 8000 is occupied by godot-ai server v1.2.10"),
		"blocked-server message must not be stamped onto every client row"
	)
	assert_eq(name_label.text, display_name,
		"row caption stays the display name so Configure remains usable")


func test_drift_banner_clears_after_per_row_reconfigure() -> void:
	## Regression: clicking Reconfigure on a row in the Clients & Tools window
	## updates the row dot, but the dock-level drift banner used to stay stale
	## ("Claude Code needs to be reconfigured") until the next sweep. The fix
	## routes per-row mutations through `_refresh_clients_summary`, which now
	## re-derives the banner from row dots so banner, summary count, and
	## `_last_mismatched_ids` cache all stay in sync.
	_dock._build_ui()
	var any_id := McpClientConfigurator.client_ids()[0]

	# Simulate a sweep finding this client mismatched.
	_dock._apply_row_status(any_id, McpClient.Status.CONFIGURED_MISMATCH)
	_dock._refresh_clients_summary()
	assert_true(_dock._drift_banner.visible,
		"Banner must surface once a row goes amber")
	assert_eq(_dock._last_mismatched_ids, [any_id] as Array[String],
		"Reconfigure-mismatched cache must reflect the amber row")

	# Simulate the user clicking Reconfigure on that row in the full window —
	# `_on_configure_client` flips the dot to green and calls summary refresh.
	_dock._apply_row_status(any_id, McpClient.Status.CONFIGURED)
	_dock._refresh_clients_summary()
	assert_false(_dock._drift_banner.visible,
		"Banner must clear once the last amber row is reconfigured")
	assert_eq(_dock._last_mismatched_ids, [] as Array[String],
		"Cache must drop the now-green client so a follow-up Reconfigure-mismatched click is a no-op")


class _ClientActionRecordingDock extends McpDockScript:
	var configured_ids: Array[String] = []

	func _on_configure_client(client_id: String) -> void:
		configured_ids.append(client_id)


## Replaces the worker body so post-update owner tests never touch real client
## files or build a uvx environment.
class _RepinRecordingOwner extends ClientJobOwnerScript:
	var previous_policies: Array[Dictionary] = []
	var calls: Array[Dictionary] = []
	var probe_ids: Array[String] = []
	var delay_msec := 0

	func _run_post_update_repin(
		_probes: Array[Dictionary],
		_context: Dictionary,
		from_version: String,
		to_version: String,
		replace_owned_mismatches: bool,
		generation: int,
	) -> Dictionary:
		previous_policies.append(_context.get("previous_dependency_policy", {}).duplicate(true))
		if delay_msec > 0:
			OS.delay_msec(delay_msec)
		for probe in _probes:
			probe_ids.append(str(probe.get("id", "")))
		calls.append({
			"from": from_version,
			"to": to_version,
			"replace_owned_mismatches": replace_owned_mismatches,
		})
		return {
			"ok": true,
			"generation": generation,
			"configured_ids": ["claude_code"],
			"repinned_ids": ["claude_code"],
			"error": "",
			"prewarm": {"skipped": true},
		}


func test_active_startup_stays_amber_with_blocked_transport_after_grace() -> void:
	_dock._build_ui()
	_dock._startup_grace_until_msec = 0
	_dock._post_update_server_pending = false
	var manager := McpServerLifecycleManager.new()
	manager.configure({"automatic_effects": false})
	manager.start_server()
	_dock.present_lifecycle_snapshot(manager.get_status_dict())
	_dock.present_transport_snapshot({"connected": false, "status": {"phase": "blocked"}})
	_dock._update_status()
	assert_eq(_dock._status_label.text, "Starting server…")
	assert_eq(_dock._status_icon.color, McpDockScript.Palette.warning)
	assert_true(manager.is_connection_blocked(), "startup presentation grants no transport authority")
	manager._block("launch_gone", "The server exited")
	_dock.present_lifecycle_snapshot(manager.get_status_dict())
	_dock._update_status()
	assert_true(_dock._status_label.text.begins_with("Server exited"), _dock._status_label.text)
	assert_eq(_dock._status_icon.color, McpDockScript.Palette.error)


func test_post_update_window_reads_as_finishing_not_blocked() -> void:
	_dock._build_ui()
	## Restarted editor after an update: lifecycle dormant, transport blocked.
	_dock.present_lifecycle_snapshot({"state": McpServerState.UNINITIALIZED})
	_dock.present_transport_snapshot({"connected": false, "status": {"phase": "blocked"}})
	_dock.present_update_state({
		"install_in_flight": true,
		"status_text": "Migrating client configuration…",
		"banner_visible": true,
		"post_update_action": "",
	})
	_dock._update_status()
	assert_eq(_dock._status_label.text, "Finishing update — starting server…")
	_dock.present_update_state({
		"install_in_flight": false,
		"status_text": "Godot AI installed",
		"post_update_action": "",
		"outcome": "success",
	})
	_dock._update_status()
	assert_eq(_dock._status_label.text, "Finishing update — starting server…")
	## A real failure still wins over the friendly phase text.
	_dock.present_lifecycle_snapshot({
		"state": McpServerState.FOREIGN_PORT, "conflict_port": 8000, "message": "",
	})
	_dock._update_status()
	assert_eq(_dock._status_label.text, "Port 8000 held by another process")
	## Once connected the window is over and stays over.
	_dock.present_lifecycle_snapshot({"state": McpServerState.READY})
	_dock.present_transport_snapshot({"connected": true, "status": {"phase": "connected"}})
	_dock._update_status()
	assert_true(
		_dock._status_label.text in ["Server connected", "Server running — no AI client set up yet"],
		_dock._status_label.text,
	)
	_dock.present_transport_snapshot({"connected": false, "status": {"phase": "blocked"}})
	_dock._update_status()
	assert_eq(_dock._status_label.text, "Connection blocked")
	## A refused migration barrier is a real block.
	_dock._post_update_server_pending = true
	_dock.present_update_state({"post_update_action": "retry", "label_text": "blocked"})
	_dock._update_status()
	assert_eq(_dock._status_label.text, "Connection blocked")
	_dock._post_update_server_pending = false


func test_failed_update_ends_the_finishing_window() -> void:
	_dock._build_ui()
	_dock.present_lifecycle_snapshot({"state": McpServerState.UNINITIALIZED})
	_dock.present_transport_snapshot({"connected": false, "status": {"phase": "blocked"}})
	_dock.present_update_state({
		"install_in_flight": true,
		"status_text": "Verifying…",
		"banner_visible": true,
		"post_update_action": "",
	})
	_dock._update_status()
	assert_eq(_dock._status_label.text, "Finishing update — starting server…")
	## `_fail_update`: no swap happened, the previous version is live, and
	## nothing is starting, so the transport status is the truth again.
	_dock.present_update_state({
		"install_in_flight": false,
		"status_text": "Update failed — previous version restored",
		"button_disabled": false,
	})
	assert_false(_dock._post_update_server_pending)
	assert_eq(_dock._status_label.text, "Connection blocked")
	_dock._update_status()
	assert_eq(_dock._status_label.text, "Connection blocked")


## The plan fixtures pin this editor's port, so their other-editor ports
## (47999, 47998) never collide with whatever port the test editor runs on.
const FIXTURE_OUR_PORT := 18642


func _pin_fixture_port(dock: _ClientActionRecordingDock) -> void:
	dock.launch_context_lookup = func() -> Dictionary:
		return {"http_port": FIXTURE_OUR_PORT}


func _plan_fixture_dock(port_checks: Array = []) -> _ClientActionRecordingDock:
	var our_port := FIXTURE_OUR_PORT
	var dock := _ClientActionRecordingDock.new()
	_pin_fixture_port(dock)
	var ports := {"claude_code": 47999, "cursor": our_port, "codex": 0, "gemini_cli": 47998}
	dock.client_preview_lookup = func(id: String, _context: Dictionary) -> Dictionary:
		var port := int(ports.get(id, 0))
		var entries: Array = [] if port == 0 else [
			{"path": "file-for-" + id, "where": "file-for-" + id, "port": port, "removes": false}
		]
		return {"target": "file-for-" + id, "entries": entries, "inspected": true}
	dock.endpoint_ports_in_use = func(checked: Array) -> Dictionary:
		port_checks.append(checked.duplicate())
		var result := {}
		for port in checked:
			result[int(port)] = int(port) == 47999
		return result
	return dock


func _preview_stub_dock(previews: Dictionary) -> _ClientActionRecordingDock:
	var dock := _ClientActionRecordingDock.new()
	_pin_fixture_port(dock)
	dock.client_preview_lookup = func(id: String, _context: Dictionary) -> Dictionary:
		return previews.get(id, {"target": "file-for-" + id, "entries": [], "inspected": true})
	dock.endpoint_ports_in_use = func(checked: Array) -> Dictionary:
		var result := {}
		for port in checked:
			result[int(port)] = int(port) == 47999
		return result
	return dock


func test_configure_plan_flags_entries_on_another_live_server() -> void:
	## A3: the plan knows which entries now point somewhere else and which
	## of those another server is listening on.
	var dock := _plan_fixture_dock()
	var plan := dock.configure_plan(["claude_code", "cursor", "codex", "gemini_cli"])
	dock.free()
	assert_eq(plan.size(), 4)
	assert_true(plan[0].elsewhere, "port 47999 is live: probably another editor")
	assert_eq(plan[0].current_port, 47999)
	assert_false(plan[1].repoints, "already on this editor's port")
	assert_false(plan[2].repoints, "no existing entry is not a repoint")
	assert_true(plan[3].repoints and not plan[3].elsewhere, "another port, nothing listening")


func test_configure_plan_checks_listeners_once_for_every_client() -> void:
	## CodeRabbit #1370: one listener observation per plan, not one netstat
	## per repointing row, and each port is asked about once.
	var port_checks: Array = []
	var dock := _plan_fixture_dock(port_checks)
	dock.configure_plan(["claude_code", "cursor", "codex", "gemini_cli", "claude_code"])
	dock.free()
	assert_eq(port_checks.size(), 1, "a single observation serves the whole plan")
	assert_eq(port_checks[0], [47999, 47998], "each foreign port once; this editor's port never")
	var quiet: Array = []
	var quiet_dock := _plan_fixture_dock(quiet)
	quiet_dock.configure_plan(["cursor", "codex"])
	quiet_dock.free()
	assert_eq(quiet.size(), 0, "nothing to repoint needs no listener query")


func test_another_editors_client_is_shown_apart_and_not_as_drift() -> void:
	## A client set up for another running editor is not stale: the row says
	## where it is used and offers Use With This Editor, the banner leaves it
	## out, and a gray line counts it.
	_dock._build_ui()
	_dock._apply_row_status("cursor", McpClient.Status.CONFIGURED_MISMATCH, "", null, 47999)
	_dock._apply_row_status("claude_desktop", McpClient.Status.CONFIGURED_MISMATCH)
	_dock._refresh_clients_summary()
	var row: Dictionary = _dock._client_rows["cursor"]
	assert_eq((row["configure_btn"] as Button).text, "Use With This Editor")
	assert_contains((row["name_label"] as Label).text, "port 47999 is in use by another program")
	assert_eq(_dock._last_mismatched_ids, ["claude_desktop"] as Array[String], "only the stale client is offered")
	var dot: Control = row["dot"]
	assert_contains(dot.tooltip_text, "port 47999")
	assert_true(_dock._elsewhere_label.visible)
	assert_eq(_dock._elsewhere_label.text, "%s is set up for port 47999, which another program is using."
		% McpClientConfigurator.client_display_name("cursor"))
	_dock._apply_row_status("cursor", McpClient.Status.CONFIGURED)
	assert_false(dot.tooltip_text.contains("47999"), "CodeRabbit #1370: the other-server tooltip leaves with that status")
	_dock._refresh_clients_summary()
	assert_eq(int(_dock._client_rows["cursor"].get("elsewhere_port", 0)), 0, "a fixed row forgets the port")
	assert_false(_dock._elsewhere_label.visible)


func test_only_a_single_foreign_local_port_marks_an_entry_as_another_editors() -> void:
	var entry := func(port: int, host := "", known := true) -> Dictionary:
		return {"port": port, "host": host, "known": known}
	var read := func(entries: Array, inspected := true) -> int:
		return ClientJobOwnerScript._only_foreign_port({"inspected": inspected, "entries": entries}, 8000)
	assert_eq(read.call([entry.call(47999)]), 47999)
	assert_eq(read.call([entry.call(47999), entry.call(47999)]), 47999, "two entries, one server")
	assert_eq(read.call([entry.call(47999), entry.call(47998)]), 0, "two servers is not one editor")
	assert_eq(read.call([entry.call(47999), entry.call(8000)]), 0, "one entry already reaches us")
	assert_eq(read.call([entry.call(47999, "192.168.1.5")]), 0, "another machine")
	assert_eq(read.call([entry.call(0, "", false)]), 0, "an entry that names no server")
	assert_eq(read.call([entry.call(47999)], false), 0, "an unreadable file")


func test_plan_reads_the_sweeps_listeners_instead_of_checking_again() -> void:
	## CodeRabbit #1370: a click must not wait on netstat. The status sweep
	## observes listeners on its worker; Configure and Reconfigure read that.
	var dock := _plan_fixture_dock()
	dock.endpoint_ports_in_use = Callable()
	dock._client_rows["claude_code"] = {"live_ports": {47999: McpPortResolver.PortOccupancy.OCCUPIED}}
	dock._client_rows["gemini_cli"] = {"live_ports": {47998: McpPortResolver.PortOccupancy.FREE}}
	var plan := dock.configure_plan(["claude_code", "gemini_cli"])
	dock._client_rows["gemini_cli"] = {}
	var unseen := dock.configure_plan(["gemini_cli"])
	dock._client_rows["gemini_cli"] = {"live_ports": {47998: McpPortResolver.PortOccupancy.UNKNOWN}}
	var failed := dock.configure_plan(["gemini_cli"])
	dock.free()
	assert_true(plan[0].elsewhere, "the sweep saw 47999 listening")
	assert_false(plan[1].elsewhere or plan[1].unchecked, "the sweep saw nothing on 47998")
	assert_eq(McpDockScript._stronger_occupancy(McpPortResolver.PortOccupancy.FREE, McpPortResolver.PortOccupancy.UNKNOWN),
		McpPortResolver.PortOccupancy.UNKNOWN, "CodeRabbit #1370: a stale free reading never masks an unknown one")
	assert_true(unseen[0].unchecked and not unseen[0].elsewhere,
		"a port the sweep did not check is unknown, not another editor's")
	assert_true(failed[0].unchecked and not failed[0].elsewhere,
		"CodeRabbit #1370: a failed listener check is unknown, not free")
	assert_false(McpDockScript._plan_item_default_on(failed[0]), "Reconfigure leaves it for its row")


func test_sweep_lists_every_other_local_port_an_entry_names() -> void:
	var read := func(entries: Array) -> Array:
		return ClientJobOwnerScript._foreign_local_ports({"inspected": true, "entries": entries}, 8000)
	assert_eq(read.call([{"port": 47999}, {"port": 47998}, {"port": 47999}]), [47999, 47998])
	assert_eq(read.call([{"port": 8000}]), [], "this editor's port is not another's")
	assert_eq(read.call([{"port": 47999, "host": "192.168.1.5"}]), [], "another machine has no local listener")
	assert_eq(read.call([{"port": 0}]), [], "an entry that names no port")


func test_reconfigure_mismatched_leaves_another_editors_client_alone() -> void:
	var dock := _plan_fixture_dock()
	for id in ["claude_code", "gemini_cli"]:
		dock._client_rows[id] = {"status": McpClient.Status.CONFIGURED_MISMATCH}
	dock._last_mismatched_ids = ["claude_code", "gemini_cli"] as Array[String]
	var sweeps: Array = []
	dock.client_status_refresh_requested.connect(func(ids, force): sweeps.append(force))
	dock._on_reconfigure_mismatched()
	var before := dock.configured_ids.duplicate()
	dock._on_reconfigure_mismatched()
	var sweeps_before_write := sweeps.duplicate()
	dock._finish_pending_reconfigure({})
	var configured := dock.configured_ids.duplicate()
	var asked := dock._configure_confirm != null and not dock._configure_confirm_client.is_empty()
	var notice := dock._reconfigure_skip_notice.dialog_text if dock._reconfigure_skip_notice != null else ""
	dock.free()
	assert_eq(sweeps_before_write, [true], "CodeRabbit #1370: one fresh sweep before the write, not one per click")
	assert_eq(before.size(), 0, "nothing is written before that sweep reports")
	assert_eq(configured, ["gemini_cli"] as Array[String])
	assert_false(asked, "another editor's client is left as it is, not asked about")
	assert_contains(notice, "Claude Code wasn't changed", "CodeRabbit #1370: the skipped client is explained")
	assert_contains(notice, "Use With This Editor")


func test_reconfigure_writes_only_from_a_sweep_that_started_after_the_click() -> void:
	## CodeRabbit #1370: a sweep already running at the click, a busy row's
	## leftovers, or a timed-out sweep never prove a port free.
	var FREE := McpPortResolver.PortOccupancy.FREE
	var OCCUPIED := McpPortResolver.PortOccupancy.OCCUPIED
	var dock := _plan_fixture_dock()
	dock.endpoint_ports_in_use = Callable()
	for id in ["claude_code", "gemini_cli"]:
		dock._client_rows[id] = {"status": McpClient.Status.CONFIGURED_MISMATCH, "live_ports": {47999: FREE, 47998: FREE}}
	dock._last_mismatched_ids = ["claude_code", "gemini_cli"] as Array[String]
	dock._on_reconfigure_mismatched()
	var clicked := dock._reconfigure_requested_msec
	dock._accept_reconfigure_sweep({"claude_code": {"live_ports": {47999: FREE}, "sweep_started_msec": clicked - 1}})
	var after_old_sweep := dock.configured_ids.duplicate()
	var still_waiting := dock._reconfigure_after_sweep
	dock._accept_reconfigure_sweep({
		"claude_code": {"live_ports": {47999: OCCUPIED}, "sweep_started_msec": clicked},
		"gemini_cli": {"live_ports": {47998: FREE}, "sweep_started_msec": clicked},
	})
	var after_fresh_sweep := dock.configured_ids.duplicate()
	dock.configured_ids.clear()
	dock._on_reconfigure_mismatched()
	dock._accept_reconfigure_sweep({})
	var after_timeout := dock.configured_ids.duplicate()
	var notice := dock._reconfigure_skip_notice.dialog_text if dock._reconfigure_skip_notice != null else ""
	dock.free()
	assert_eq(after_old_sweep.size(), 0, "a sweep that started before the click is not the answer")
	assert_true(still_waiting)
	assert_eq(after_fresh_sweep, ["gemini_cli"] as Array[String], "the fresh sweep saw 47999 taken")
	assert_eq(after_timeout.size(), 0, "a timed-out sweep proves nothing free, whatever the rows remember")
	assert_contains(notice, "couldn't check whether port")


func test_reconfigure_names_the_port_and_skipped_clients_beside_a_question() -> void:
	## CodeRabbit #1370: the notice names the port that held a client back,
	## and a question about one client does not hide the others.
	var item := {"name": "OpenCode", "current_port": 47998, "elsewhere": true, "entries": [
		{"port": 47998}, {"port": 47999, "elsewhere": true},
	]}
	assert_contains(McpDockScript.reconfigure_skip_reason(item), "port 47999")
	var dock := _preview_stub_dock({
		"vscode": {"target": "t", "inspected": true, "entries": [
			{"path": "v", "where": "v", "port": 8000, "host": "192.168.1.5", "known": true, "removes": false},
		]},
		"cursor": {"target": "t", "inspected": true, "entries": [
			{"path": "c", "where": "c", "port": 47999, "host": "", "known": true, "removes": false},
		]},
	})
	for id in ["vscode", "cursor"]:
		dock._client_rows[id] = {"status": McpClient.Status.CONFIGURED_MISMATCH}
	dock._last_mismatched_ids = ["cursor", "vscode"] as Array[String]
	dock._reconfigure_after_sweep = true
	dock._finish_pending_reconfigure({})
	var text := dock._configure_confirm.dialog_text
	dock.free()
	assert_contains(text, "another machine")
	assert_contains(text, "Not changed:")
	assert_contains(text, "Cursor wasn't changed")


func test_use_with_this_editor_moves_the_client_at_once() -> void:
	## The row button moves a client from another running editor on one
	## click, and the note says where it was and how to move it back.
	var dock := _plan_fixture_dock()
	dock._client_rows["claude_code"] = {"status": McpClient.Status.CONFIGURED_MISMATCH}
	dock._on_client_action_button_pressed("claude_code", "configure")
	var configured := dock.configured_ids.duplicate()
	var moved: Dictionary = dock._moved_from.get("claude_code", {})
	dock.free()
	assert_eq(configured, ["claude_code"] as Array[String])
	assert_eq(int(moved.get("port", 0)), 47999)
	var note := McpDockScript.configured_note("cursor", moved)
	assert_contains(note, "Now uses this editor (was port 47999).")
	assert_contains(note, "Use With This Editor in the other editor")
	assert_eq(McpDockScript.configured_note("cursor", {"port": 47998, "elsewhere": false}),
		"Now uses this editor (was port 47998). Restart Cursor to connect.",
		"a port nothing listens on has no other editor to move back to")


func test_confirm_reads_the_entry_again_before_it_acts() -> void:
	## CodeRabbit #1370: if the entry changes while the question is open
	## (another editor configured it meanwhile), the old answer is not used.
	var previews := {"cursor": {"target": "t", "inspected": true, "entries": [
		{"path": "c", "where": "c", "port": 0, "host": "", "known": false, "removes": false},
	]}}
	var dock := _preview_stub_dock(previews)
	dock._client_rows["cursor"] = {"status": McpClient.Status.CONFIGURED_MISMATCH}
	dock._on_client_action_button_pressed("cursor", "configure")
	assert_contains(dock._configure_confirm.dialog_text, "doesn't say which server")
	previews["cursor"] = {"target": "t", "inspected": true, "entries": [
		{"path": "c", "where": "c", "port": 8000, "host": "192.168.1.5", "known": true, "removes": false},
	]}
	dock._configure_confirm.confirmed.emit()
	var changed := dock.configured_ids.duplicate()
	var asked_again := dock._configure_confirm.dialog_text
	dock._configure_confirm.confirmed.emit()
	var configured := dock.configured_ids.duplicate()
	dock.free()
	assert_eq(changed.size(), 0, "a changed entry is asked about again")
	assert_contains(asked_again, "another machine")
	assert_eq(configured, ["cursor"] as Array[String], "an answer to the current entry acts")


func test_confirm_does_not_move_an_entry_another_editor_took_meanwhile() -> void:
	## CodeRabbit #1370: the user answered about a remote entry; if it now
	## names a local port another program listens on, nothing is written.
	var previews := {"cursor": {"target": "t", "inspected": true, "entries": [
		{"path": "c", "where": "c", "port": 8000, "host": "192.168.1.5", "known": true, "removes": false},
	]}}
	var dock := _preview_stub_dock(previews)
	dock._client_rows["cursor"] = {"status": McpClient.Status.CONFIGURED_MISMATCH}
	dock._on_client_action_button_pressed("cursor", "configure")
	previews["cursor"] = {"target": "t", "inspected": true, "entries": [
		{"path": "c", "where": "c", "port": 47999, "host": "", "known": true, "removes": false},
	]}
	dock._configure_confirm.confirmed.emit()
	var configured := dock.configured_ids.duplicate()
	dock.free()
	assert_eq(configured.size(), 0)
	var a := {"entries": [{"path": "c", "port": 8000, "host": "h", "launch_key": "http://h:8000/mcp"}]}
	var b := {"entries": [{"path": "c", "port": 8000, "host": "h", "launch_key": "http://h:8000/other/mcp"}]}
	assert_ne(McpDockScript._plan_item_signature(a), McpDockScript._plan_item_signature(b),
		"a changed path on the same host and port is a changed entry")


func test_an_entry_that_could_not_be_read_asks_before_it_is_replaced() -> void:
	## CodeRabbit #1370: "could not inspect" is not "no entry", and an earlier
	## status read cannot vouch for a file this read failed on.
	var unread := {"target": "t", "entries": [], "inspected": false}
	var dock := _preview_stub_dock({"codex": unread, "grok": unread, "hermes": unread, "cursor": {
		"target": "t", "entries": [], "inspected": true,
	}})
	dock._client_rows["codex"] = {"status": McpClient.Status.CONFIGURED_MISMATCH}
	dock._client_rows["grok"] = {"status": McpClient.Status.NOT_CONFIGURED}
	dock._client_rows["hermes"] = {"status": McpClient.Status.CONFIGURED}
	dock._client_rows["cursor"] = {"status": McpClient.Status.NOT_CONFIGURED}
	var plan := dock.configure_plan(["codex", "grok", "hermes", "cursor"])
	assert_true(plan[0].unreadable and plan[1].unreadable and plan[2].unreadable,
		"the cached row status does not exempt a failed read")
	assert_false(plan[3].unreadable, "a file that is simply missing was read")
	dock._on_client_action_button_pressed("codex", "configure")
	assert_eq(dock.configured_ids.size(), 0, "nothing is replaced before the user answers")
	assert_contains(dock._configure_confirm.dialog_text, "couldn't read")
	assert_eq(dock._configure_confirm.ok_button_text, "Replace")
	dock._configure_confirm.canceled.emit()
	dock._on_client_action_button_pressed("cursor", "configure")
	dock._on_client_action_button_pressed("codex", "configure")
	dock._configure_confirm.confirmed.emit()
	dock._configure_confirm.confirmed.emit()
	var configured := dock.configured_ids.duplicate()
	dock.free()
	assert_eq(configured, ["cursor", "codex"] as Array[String], "an answer is spent once")


func test_entries_on_another_machine_or_with_no_endpoint_ask_first() -> void:
	## CodeRabbit #1370: a LAN URL on this editor's port is another server;
	## an entry that names no endpoint may still reach one.
	var our_port := FIXTURE_OUR_PORT
	var dock := _preview_stub_dock({
		"vscode": {"target": "t", "inspected": true, "entries": [
			{"path": "v", "where": "v", "port": our_port, "host": "192.168.1.5", "known": true, "removes": false},
		]},
		"cursor": {"target": "t", "inspected": true, "entries": [
			{"path": "c", "where": "c", "port": 0, "host": "", "known": false, "removes": false},
		]},
		"zed": {"target": "t", "inspected": true, "entries": [
			{"path": "z", "where": "z", "port": our_port, "host": "", "known": true, "removes": false},
		]},
	})
	for id in ["vscode", "cursor", "zed"]:
		dock._client_rows[id] = {"status": McpClient.Status.CONFIGURED_MISMATCH}
	var plan := dock.configure_plan(["vscode", "cursor", "zed"])
	assert_true(plan[0].remote and plan[0].repoints, "same port, different machine")
	assert_contains(str(McpDockScript.configure_question(plan[0]).text), "another machine (192.168.1.5:%d)" % our_port)
	assert_true(plan[1].unknown_endpoint)
	assert_contains(str(McpDockScript.configure_question(plan[1]).text), "doesn't say which server")
	assert_true(McpDockScript.configure_question(plan[2]).is_empty(), "already this editor's endpoint")
	dock._on_client_action_button_pressed("vscode", "configure")
	dock._on_client_action_button_pressed("cursor", "configure")
	dock._on_client_action_button_pressed("zed", "configure")
	var configured := dock.configured_ids.duplicate()
	dock.free()
	assert_eq(configured, ["zed"] as Array[String])


func test_configure_with_a_removal_elsewhere_acts_and_says_so() -> void:
	## Claude Code's Configure also removes godot-ai from its other scopes.
	## That happens on the click; the note afterwards names what it removed.
	var our_port := FIXTURE_OUR_PORT
	var dock := _preview_stub_dock({"claude_code": {
		"target": "user file",
		"inspected": true,
		"entries": [
			{"path": "u", "where": "u (user scope)", "port": our_port, "removes": false},
			{"path": "p/.mcp.json", "where": "p/.mcp.json (project scope)", "port": 47999, "removes": true},
		],
	}})
	dock._client_rows["claude_code"] = {"status": McpClient.Status.CONFIGURED}
	dock._on_client_action_button_pressed("claude_code", "configure")
	var configured := dock.configured_ids.duplicate()
	dock.free()
	assert_eq(configured, ["claude_code"] as Array[String])


func test_drift_banner_names_the_version_that_set_clients_up() -> void:
	## Same server, different Godot AI version: say so, so the one click on
	## Reconfigure explains itself. Any other mismatch keeps the plain line.
	_dock._build_ui()
	var ids: Array[String] = ["claude_desktop", "cursor"]
	for id in ids:
		_dock._apply_row_status(id, McpClient.Status.CONFIGURED_MISMATCH)
		_dock._client_rows[id]["other_version"] = "4.5.2"
	_dock._refresh_drift_banner(ids)
	var names := "%s, %s" % [McpClientConfigurator.client_display_name(ids[0]), McpClientConfigurator.client_display_name(ids[1])]
	assert_eq(_dock._drift_label.text, "%s were set up by a different Godot AI version (v4.5.2)." % names)
	_dock._client_rows["cursor"]["other_version"] = ""
	_dock._last_mismatched_ids.clear()
	_dock._refresh_drift_banner(ids)
	assert_eq(_dock._drift_label.text, "%s don't match this editor's server." % names)


func test_other_version_is_read_only_from_same_port_entries() -> void:
	var launch := PackedStringArray(["uvx", "--from", "godot-ai==4.5.2", "godot-ai", "attach", "--port", "8642"])
	assert_eq(McpClientConfigurator.pinned_version_from_launch(launch), "4.5.2")
	assert_eq(McpClientConfigurator.pinned_version_from_launch(PackedStringArray(["python", "-m", "godot_ai", "attach"])), "")
	var preview := {"inspected": true, "entries": [{"port": 8642, "version": "4.5.2"}]}
	assert_eq(ClientJobOwnerScript._only_other_version(preview, 8642, "4.5.3"), "4.5.2")
	assert_eq(ClientJobOwnerScript._only_other_version(preview, 8642, "4.5.2"), "", "same version is not drift by version")
	assert_eq(ClientJobOwnerScript._only_other_version(preview, 8000, "4.5.3"), "", "another port is another server")
	assert_eq(ClientJobOwnerScript._only_other_version({"inspected": false, "entries": []}, 8642, "4.5.3"), "")


func test_endpoint_names_host_default_port_and_unknowns() -> void:
	## CodeRabbit #1370: attach without --port uses the bridge default; a URL
	## keeps its host; a launch naming neither is unknown, not "port 0".
	var attach := McpClientConfigurator.endpoint_from_launch_values(PackedStringArray(["uvx", "godot-ai", "attach"]))
	assert_eq(attach, {"port": McpClientConfigurator.DEFAULT_HTTP_PORT, "host": "", "known": true})
	var lan := McpClientConfigurator.endpoint_from_launch_values(PackedStringArray(["http://192.168.1.5:8000/mcp"]))
	assert_eq(lan, {"port": 8000, "host": "192.168.1.5", "known": true})
	var local := McpClientConfigurator.endpoint_from_launch_values(PackedStringArray(["http://localhost:8001/mcp"]))
	assert_eq(local, {"port": 8001, "host": "", "known": true})
	var bare := McpClientConfigurator.endpoint_from_launch_values(PackedStringArray(["https://mcp.example.com/mcp"]))
	assert_eq(bare, {"port": 443, "host": "mcp.example.com", "known": true})
	var unknown := McpClientConfigurator.endpoint_from_launch_values(PackedStringArray(["uvx", "godot-ai"]))
	assert_false(bool(unknown.known))


func test_endpoint_reading_matches_what_actually_runs() -> void:
	## CodeRabbit #1370: each case below once read as a local endpoint on the
	## wrong port, so Configure could skip review and replace it.
	var read := func(values: Array) -> Dictionary:
		return McpClientConfigurator.endpoint_from_launch_values(PackedStringArray(values))
	## The bridge's argparse keeps the last --port.
	assert_eq(read.call(["uvx", "godot-ai", "attach", "--port", "8000", "--port", "47999"]).port, 47999)
	assert_eq(read.call(["godot-ai", "attach", "--port=8000", "--port=47999"]).port, 47999)
	assert_eq(read.call(["godot-ai", "attach", "--port", "8000", "--port=47999"]).port, 47999)
	assert_false(bool(read.call(["godot-ai", "attach", "--port", "8000", "--port", "x"]).known),
		"a last value the bridge would reject is unknown")
	assert_false(bool(read.call(["godot-ai", "attach", "--port", "x", "--port", "8000"]).known),
		"CodeRabbit #1370: any value the bridge would reject stops it, not only the last")
	## argparse accepts any unambiguous prefix of --port.
	assert_eq(read.call(["godot-ai", "attach", "--po", "47999"]).port, 47999)
	assert_eq(read.call(["godot-ai", "attach", "--p=47999"]).port, 47999)
	assert_eq(read.call(["godot-ai", "attach", "--port", "8000", "--por", "47999"]).port, 47999)
	assert_eq(read.call(["godot-ai", "attach", "--ws-port", "9600"]).port, 8000, "--ws-port is not --port")
	## Userinfo is not the host.
	var userinfo: Dictionary = read.call(["http://127.0.0.1:secret@remote.example/mcp"])
	assert_eq(userinfo.host, "remote.example")
	assert_eq(int(userinfo.port), 80)
	var with_port: Dictionary = read.call(["https://user@remote.example:9443/mcp"])
	assert_eq(with_port, {"port": 9443, "host": "remote.example", "known": true})
	assert_eq(read.call(["http://127.0.0.1:8000/mcp"]), {"port": 8000, "host": "", "known": true})
	assert_eq(read.call(["http://[::1]:8000/mcp"]), {"port": 8000, "host": "", "known": true})
	assert_false(bool(read.call(["http://localhost:abc/mcp"]).known))
	## 127/8 is loopback only as an IP literal.
	assert_eq(read.call(["http://127.0.0.2:8000/mcp"]).host, "")
	assert_eq(read.call(["http://127.example.com:8000/mcp"]).host, "127.example.com")
	assert_eq(read.call(["http://127.1:8000/mcp"]).host, "127.1", "short forms are not trusted")


func test_dsh_row_with_an_unreadable_config_is_not_inert() -> void:
	## CodeRabbit #1370: `config: # note` defeats the parser, but the launch
	## under it may still reach another editor's server. Only a row with no
	## config at all is inert.
	var dsh := preload("res://addons/godot_ai/clients/_dsh_strategy.gd")
	var lines: PackedStringArray = dsh.render_nested_entry(dsh.entry_id("godot-ai"), {
		"command": "uvx", "args": ["godot-ai", "attach", "--port", "47999"],
	}, 0)
	var noted := PackedStringArray()
	for line in lines:
		noted.append(line.replace("config:", "config: # another editor") if line.strip_edges() == "config:" else line)
	assert_ne("\n".join(noted), "\n".join(lines), "fixture has a config header to annotate")
	var client := McpClient.new()
	client.id = "dsh_fixture"
	client.display_name = "DSH"
	client.config_type = "dsh"
	var path := _preview_scratch_dir("dsh-noted").path_join("patches.yaml")
	client.path_template = {"windows": path, "unix": path}
	_write_text(path, "\n".join(noted) + "\n")
	var entries: Array[Dictionary] = []
	assert_true(McpClientConfigurator._preview_dsh_entries(client, entries))
	assert_eq(entries.size(), 1)
	assert_false(bool(entries[0].known), "an unread config stays unknown")
	var quoted := PackedStringArray()
	for line in lines:
		quoted.append(line.replace("config:", "\"config\":") if line.strip_edges() == "config:" else line)
	_write_text(path, "\n".join(quoted) + "\n")
	entries.clear()
	assert_true(McpClientConfigurator._preview_dsh_entries(client, entries))
	assert_false(bool(entries[0].known), "CodeRabbit #1370: a quoted config key is still a config")
	_write_text(path, lines[0] + "\n")
	entries.clear()
	assert_true(McpClientConfigurator._preview_dsh_entries(client, entries))
	assert_eq(entries.size(), 1)
	assert_true(bool(entries[0].known), "a bare row launches nothing")


func test_dsh_plain_row_that_configure_migrates_is_previewed() -> void:
	## CodeRabbit #1370: Configure replaces a plain `- id: mcp-godot-ai` row,
	## so the preview reads it too.
	var dsh := preload("res://addons/godot_ai/clients/_dsh_strategy.gd")
	var plain: PackedStringArray = dsh.render_nested_entry(dsh.entry_id("godot-ai"), {
		"command": "uvx", "args": ["godot-ai", "attach", "--port", "47999"],
	}, 0)
	var path := _preview_scratch_dir("dsh").path_join("patches.yaml")
	_write_text(path, "\n".join(plain) + "\n")
	var client := McpClient.new()
	client.id = "dsh_fixture"
	client.display_name = "DSH"
	client.config_type = "dsh"
	client.path_template = {"windows": path, "unix": path}
	var entries: Array[Dictionary] = []
	assert_true(McpClientConfigurator._preview_dsh_entries(client, entries))
	assert_eq(entries.size(), 1, "the plain row is an entry Configure changes")
	assert_eq(int(entries[0].port), 47999)


func test_real_uvx_launch_reads_as_this_editor() -> void:
	## Review of #1370: Configure's own uvx launch puts `--index https://…`
	## before `attach --port N`. That URL names a package index, not a
	## server, so the entry Configure writes must read as this machine.
	var context := McpClientConfigurator.capture_launch_context()
	context["allow_dev_venv"] = false
	context["http_port"] = 47123
	var launch := McpClientConfigurator.resolve_attach_launch(context, {
		"venv_python": "", "uvx_path": OS.get_executable_path(),
	})
	assert_true(bool(launch.get("ok", false)), str(launch))
	var values := PackedStringArray([str(launch.get("command", ""))])
	for arg in launch.get("args", []):
		values.append(str(arg))
	var has_url := false
	for value in values:
		has_url = has_url or value.contains("://")
	if not has_url:
		skip("this build's uv policy adds no index URL, so the case cannot arise")
		return
	assert_eq(
		McpClientConfigurator.endpoint_from_launch_values(values),
		{"port": 47123, "host": "", "known": true},
		"the attach port, never the package index"
	)
	## The same values as the JSON entry Configure writes for a client.
	var client := McpClientRegistry.get_by_id("cursor")
	var entry := McpClientConfigurator.JsonStrategy.build_entry(client, "http://127.0.0.1:47123/mcp", null, launch, false)
	assert_eq(
		McpClientConfigurator.endpoint_from_launch_values(McpClient.entry_launch_values(entry)),
		{"port": 47123, "host": "", "known": true}
	)


func test_preview_reads_the_seed_a_new_private_config_copies() -> void:
	## Review of #1370: while a wildcard package's own file does not exist,
	## Configure copies the shared seed's entry into it. The preview reads the
	## same file, so a seed entry on another live port is still caught.
	var dir := _preview_scratch_dir("seed")
	DirAccess.make_dir_recursive_absolute(dir.path_join("Pkg_abc"))
	DirAccess.make_dir_recursive_absolute(dir.path_join("shared"))
	var private_path := dir.path_join("Pkg_abc/cfg.json")
	if FileAccess.file_exists(private_path):
		DirAccess.remove_absolute(private_path)
	var seed := dir.path_join("shared/cfg.json")
	_write_text(seed, JSON.stringify({"mcpServers": {"godot-ai": {"url": "http://127.0.0.1:47999/mcp"}}}))
	var templates := [dir.path_join("Pkg_*/cfg.json"), seed]
	var client := McpClient.new()
	client.id = "seed_fixture"
	client.display_name = "Seed"
	client.config_type = "json"
	client.config_path_candidates = {"windows": templates, "linux": templates, "darwin": templates}
	client.server_key_path = PackedStringArray(["mcpServers"])
	assert_eq(str(client.resolved_config_path_details().get("seed_path", "")), seed, "fixture: a seeded private config")
	if str(client.resolved_config_path_details().get("seed_path", "")) != seed:
		return
	var entries: Array[Dictionary] = []
	assert_true(McpClientConfigurator._preview_json_entries(client, {"project_roots": PackedStringArray()}, entries))
	assert_eq(entries.size(), 1)
	assert_eq(int(entries[0].port), 47999)
	assert_contains(str(entries[0].where), "copies it into")


func test_plan_compares_with_the_port_configure_will_write() -> void:
	## Review of #1370: the worker writes the captured activation policy's
	## port, which can differ from a just-edited EditorSetting.
	var saved: Dictionary = McpClientConfigurator._endpoint_policy_snapshot.duplicate(true)
	var policy := McpClientConfigurator.capture_endpoint_policy()
	var written_port := 47555
	policy["http_port"] = written_port
	McpClientConfigurator.capture_launch_context(policy)
	var setting_port := McpClientConfigurator.http_port()
	var dock := _preview_stub_dock({
		"cursor": {"target": "t", "inspected": true, "entries": [
			{"path": "c", "where": "c", "port": setting_port, "host": "", "known": true, "removes": false},
		]},
		"zed": {"target": "t", "inspected": true, "entries": [
			{"path": "z", "where": "z", "port": written_port, "host": "", "known": true, "removes": false},
		]},
	})
	dock.launch_context_lookup = Callable()
	var plan := dock.configure_plan(["cursor", "zed"])
	dock.free()
	McpClientConfigurator.capture_launch_context(saved)
	assert_eq(int(plan[0].our_port), written_port)
	if setting_port != written_port:
		assert_true(plan[0].repoints, "the setting's port is not what Configure writes")
	assert_false(plan[1].repoints, "the port Configure writes is this editor's")


func test_banner_skips_a_same_port_entry_while_another_server_holds_the_port() -> void:
	## Review of #1370: blocked by another editor's server on this port, an
	## entry naming the port reaches that server; rewriting it is not silent.
	var our_port := FIXTURE_OUR_PORT
	var same := {"target": "t", "inspected": true, "entries": [
		{"path": "c", "where": "c", "port": our_port, "host": "", "known": true, "removes": false},
	]}
	var dock := _preview_stub_dock({"cursor": same})
	dock._client_rows["cursor"] = {"status": McpClient.Status.CONFIGURED_MISMATCH}
	var ready_plan := dock.configure_plan(["cursor"])
	assert_true(McpDockScript._plan_item_default_on(ready_plan[0]), "ours while this editor holds the port")
	dock.present_lifecycle_snapshot({"state": McpServerState.INCOMPATIBLE, "conflict_port": our_port})
	var plan := dock.configure_plan(["cursor"])
	assert_true(plan[0].held_elsewhere)
	assert_false(McpDockScript._plan_item_default_on(plan[0]), "the banner leaves it for the row")
	dock._last_mismatched_ids = ["cursor"] as Array[String]
	dock._on_reconfigure_mismatched()
	var configured := dock.configured_ids.duplicate()
	dock.free()
	assert_eq(configured.size(), 0, "not rewritten by the banner while blocked")


class _ReplaceRecordingDock extends McpDockScript:
	var actions: Array = []

	func _init() -> void:
		lifecycle_action_requested.connect(func(action) -> void: actions.append(action))


func test_stop_and_replace_acts_only_on_the_server_it_named() -> void:
	## Review of #1370: the confirmation names one server; if another took
	## the port before the click, that one is shown instead of stopped.
	var dock := _ReplaceRecordingDock.new()
	var named := {
		"state": McpServerState.INCOMPATIBLE, "conflict_port": 8310,
		"conflict_version": "4.1.0", "conflict_instance_id": "aaaa",
	}
	dock.present_lifecycle_snapshot(named)
	dock._on_restart_stale_server()
	assert_eq(dock.actions.size(), 0, "a confirmation comes first")
	var replaced := named.duplicate()
	replaced["conflict_instance_id"] = "bbbb"
	dock.present_lifecycle_snapshot(replaced)
	dock._on_replace_confirm_action(&"replace")
	assert_eq(dock.actions.size(), 0, "a different server is never stopped unseen")
	assert_contains(dock._replace_confirm.dialog_text, "changed since this was shown")
	assert_contains(dock._replace_confirm.dialog_text, "bbbb")
	dock._on_replace_confirm_action(&"replace")
	assert_eq(dock.actions, [McpDockScript.LifecycleAction.RECOVER_INCOMPATIBLE], "the shown server is replaced")
	dock.present_lifecycle_snapshot({"state": McpServerState.READY})
	dock._on_replace_confirm_action(&"replace")
	assert_eq(dock.actions.size(), 1, "nothing to replace once the port is no longer blocked")
	dock.free()


func test_replace_wording_says_when_the_blocking_server_is_this_editors() -> void:
	var foreign := McpDockScript.replace_confirm_text({"conflict_version": "4.1.0"}, "4.5.3", 8000)
	assert_contains(foreign, "This editor did not start it.")
	var own := McpDockScript.replace_confirm_text(
		{"conflict_version": "4.1.0", "can_restart_managed": true}, "4.5.3", 8000
	)
	assert_false(own.contains("did not start it"), own)
	assert_contains(own, "This editor started it")


func test_preview_lists_exactly_the_files_configure_then_writes() -> void:
	## Review of #1370: compare the preview with a real write. A layered JSON
	## client's Configure changes exactly the tiers the preview listed.
	var dir := _preview_scratch_dir("write_compare")
	var v1 := dir.path_join("opencode.json")
	var v2 := dir.path_join("opencode.jsonc")
	var untouched := dir.path_join("other.json")
	_write_text(v1, JSON.stringify({"mcp": {"godot-ai": {"type": "remote", "url": "http://127.0.0.1:47999/mcp"}}}))
	_write_text(v2, JSON.stringify({"mcp": {"servers": {"godot-ai": {"type": "remote", "url": "http://127.0.0.1:47998/mcp"}}}}))
	_write_text(untouched, "{}")
	var client := McpClient.new()
	client.id = "write_compare_fixture"
	client.display_name = "Layered"
	client.config_type = "json"
	client.path_template = {"windows": v1, "unix": v1}
	client.config_merge_path_templates = {"windows": PackedStringArray([v1, v2]), "unix": PackedStringArray([v1, v2])}
	client.server_key_path = PackedStringArray(["mcp", "servers"])
	client.server_key_path_legacy = PackedStringArray(["mcp"])
	client.server_key_path_version_min = "2.0.0"
	client.entry_extra_fields = {"type": "remote"}
	var entries: Array[Dictionary] = []
	assert_true(McpClientConfigurator._preview_json_entries(client, {"project_roots": PackedStringArray()}, entries))
	var previewed := {}
	for entry in entries:
		previewed[str(entry.path)] = true
	var before := {}
	for path in [v1, v2, untouched]:
		before[path] = FileAccess.get_file_as_string(path)
	var result := McpClientConfigurator.JsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8123/mcp")
	assert_eq(str(result.get("status", "")), "ok", str(result))
	var changed := {}
	for path in [v1, v2, untouched]:
		if FileAccess.get_file_as_string(path) != before[path]:
			changed[path] = true
	assert_eq(changed, previewed, "the preview named exactly the files Configure changed")


func test_claude_code_preview_matches_the_cli_sweep_and_the_fallback_write() -> void:
	## Review of #1370: with the CLI, the preview lists an entry for every
	## scope Configure's sweep removes from; without it, the fallback write
	## changes exactly the file the preview names.
	var client := McpClientRegistry.get_by_id("claude_code")
	var home := _preview_scratch_dir("claude_compare_home")
	var project := _preview_scratch_dir("claude_compare_project")
	var user_file := home.path_join(".claude.json")
	var project_file := project.path_join(".mcp.json")
	var attach := func(port: int) -> Dictionary:
		return {"type": "stdio", "command": "uvx", "args": ["godot-ai", "attach", "--port", str(port)]}
	_write_text(user_file, JSON.stringify({
		"mcpServers": {"godot-ai": attach.call(8000)},
		"projects": {project: {"mcpServers": {"godot-ai": attach.call(47999)}}},
	}))
	_write_text(project_file, JSON.stringify({"mcpServers": {"godot-ai": attach.call(47998)}}))
	var previous := OS.get_environment("CLAUDE_CONFIG_DIR")
	OS.set_environment("CLAUDE_CONFIG_DIR", home)
	var swept: Array[Dictionary] = []
	McpClientConfigurator.preview_cli_entries_for(client, PackedStringArray([project]), true, "user", swept)
	var listed_scopes := {}
	for entry in swept:
		for scope in McpClientConfigurator.CliStrategy._cleanup_scopes(client):
			if str(entry.where).contains("(%s scope" % scope):
				listed_scopes[scope] = true
	var fallback: Array[Dictionary] = []
	McpClientConfigurator.preview_cli_entries_for(client, PackedStringArray([project]), false, "user", fallback)
	var context := McpClientConfigurator.capture_launch_context()
	context["allow_dev_venv"] = false
	var launch := McpClientConfigurator.resolve_attach_launch(context, {
		"venv_python": "", "uvx_path": OS.get_executable_path(),
	})
	var before := {user_file: FileAccess.get_file_as_string(user_file), project_file: FileAccess.get_file_as_string(project_file)}
	var result := McpClientConfigurator.JsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	OS.set_environment("CLAUDE_CONFIG_DIR", previous)
	var sweep_scopes := McpClientConfigurator.CliStrategy._cleanup_scopes(client)
	assert_eq(listed_scopes.size(), sweep_scopes.size(), "one previewed entry per scope the sweep removes from")
	assert_eq(str(result.get("status", "")), "ok", str(result))
	var changed: Array = []
	for path in before:
		if FileAccess.get_file_as_string(path) != before[path]:
			changed.append(path)
	var previewed: Array = []
	for entry in fallback:
		previewed.append(str(entry.path))
	assert_eq(changed, previewed, "the fallback writes only the file its preview names")


func test_entry_port_is_read_from_attach_args_and_urls() -> void:
	var port := McpClientConfigurator.port_from_launch_values(PackedStringArray([
		"uvx", "godot-ai==4.5.3", "attach", "--ws-port", "9501", "--port", "8002",
	]))
	assert_eq(port, 8002, "--ws-port never counts as the HTTP port")
	assert_eq(McpClientConfigurator.port_from_launch_values(PackedStringArray(["--port=8100"])), 8100)
	assert_eq(McpClientConfigurator.port_from_launch_values(PackedStringArray(["http://127.0.0.1:8000/mcp"])), 8000)
	assert_eq(McpClientConfigurator.port_from_launch_values(PackedStringArray(["http://[::1]:8001/mcp"])), 8001)
	assert_eq(McpClientConfigurator.port_from_launch_values(PackedStringArray(["uvx", "godot-ai"])), 0)


func _preview_scratch_dir(name: String) -> String:
	var dir := ProjectSettings.globalize_path("user://configure_preview_tests").path_join(name)
	DirAccess.make_dir_recursive_absolute(dir)
	return dir


func _write_text(path: String, text: String) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(text)
	f.close()


func test_codex_toml_entry_port_is_read_for_the_preview() -> void:
	## CodeRabbit #1370: Codex keeps its entry in TOML; the preview must read
	## its port rather than treat it as having none.
	var dir := _preview_scratch_dir("codex")
	_write_text(dir.path_join("config.toml"), "\n".join([
		"[mcp_servers.other]",
		"command = [\"uvx\", \"other\", \"--port\", \"1234\"]",
		"",
		"[mcp_servers.godot-ai]",
		"# don't change this launcher",
		"command = \"uvx\"",
		"args = [\"godot-ai==4.5.3\", \"attach\", \"--ws-port\", \"48000\", \"--port\", \"47999\"]",
		"# it's used by another editor",
		"enabled = true",
		"",
	]))
	var previous := OS.get_environment("CODEX_HOME")
	OS.set_environment("CODEX_HOME", dir)
	var preview := McpClientConfigurator.configure_preview("codex")
	OS.set_environment("CODEX_HOME", previous)
	assert_true(preview.inspected)
	assert_eq(preview.entries.size(), 1)
	assert_eq(int(preview.entries[0].port), 47999, "the godot-ai section's port, not another server's")
	_write_text(dir.path_join("config.toml"), "[mcp_servers.other]\ncommand = [\"x\"]\n")
	OS.set_environment("CODEX_HOME", dir)
	preview = McpClientConfigurator.configure_preview("codex")
	OS.set_environment("CODEX_HOME", previous)
	assert_true(preview.inspected)
	assert_eq(preview.entries.size(), 0, "no godot-ai section: nothing to repoint, and that is known")


func test_a_godot_ai_value_that_is_not_an_object_is_an_unknown_entry() -> void:
	## CodeRabbit #1370: Configure replaces whatever sits under the godot-ai
	## key, so a string or list there is an entry to ask about, not "none".
	var client := McpClient.new()
	client.server_key_path = PackedStringArray(["mcpServers"])
	var entries: Array[Dictionary] = []
	McpClientConfigurator._append_json_entries(client, {"mcpServers": {"godot-ai": "uvx godot-ai"}}, "f", false, entries)
	McpClientConfigurator._append_json_entries(client, {"mcpServers": {"other": {}}}, "g", false, entries)
	assert_eq(entries.size(), 1, "only the godot-ai key is an entry")
	assert_false(bool(entries[0].known), "its endpoint is unknown")


func test_layered_client_preview_lists_every_file_it_changes() -> void:
	## CodeRabbit #1370: a version-gated layered client (OpenCode V1/V2)
	## rewrites the tier holding the current-shape entry and strips the other
	## shape's entry from the rest. Both files are in the preview.
	var dir := _preview_scratch_dir("layered")
	var v1 := dir.path_join("opencode.json")
	var v2 := dir.path_join("opencode.jsonc")
	_write_text(v1, JSON.stringify({"mcp": {"godot-ai": {"type": "local", "command": ["uvx", "godot-ai", "attach", "--port", "47999"]}}}))
	_write_text(v2, JSON.stringify({"mcp": {"servers": {"godot-ai": {"type": "local", "command": ["uvx", "godot-ai", "attach", "--port", "47998"]}}}}))
	var client := McpClient.new()
	client.id = "layered_fixture"
	client.display_name = "Layered"
	client.config_type = "json"
	client.path_template = {"windows": v1, "unix": v1}
	client.config_merge_path_templates = {"windows": PackedStringArray([v1, v2]), "unix": PackedStringArray([v1, v2])}
	client.server_key_path = PackedStringArray(["mcp", "servers"])
	client.server_key_path_legacy = PackedStringArray(["mcp"])
	client.server_key_path_version_min = "2.0.0"
	var entries: Array[Dictionary] = []
	assert_true(McpClientConfigurator._preview_json_entries(client, {"project_roots": PackedStringArray()}, entries))
	var by_path := {}
	for entry in entries:
		by_path[str(entry.path)] = entry
	assert_eq(by_path.size(), 2, "both tiers are touched")
	assert_false(bool(by_path[v2].removes), "the current-shape tier is rewritten")
	assert_eq(int(by_path[v2].port), 47998)
	assert_true(bool(by_path[v1].removes), "the other shape's entry is removed")
	assert_eq(int(by_path[v1].port), 47999)


func test_claude_code_preview_follows_the_resolved_route() -> void:
	## CodeRabbit #1370: with the CLI, Configure sweeps every scope; without
	## it the file fallback writes only the user file, whatever the setting.
	var client := McpClientRegistry.get_by_id("claude_code")
	var home := _preview_scratch_dir("claude_home")
	var project := _preview_scratch_dir("claude_project")
	_write_text(home.path_join(".claude.json"), JSON.stringify({
		"mcpServers": {"godot-ai": {"type": "stdio", "command": "uvx", "args": ["godot-ai", "attach", "--port", "8000"]}},
		"projects": {project.replace("\\", "/"): {"mcpServers": {"godot-ai": {"type": "stdio", "command": "uvx", "args": ["godot-ai", "attach", "--port", "47999"]}}}},
	}))
	_write_text(project.path_join(".mcp.json"), JSON.stringify({
		"mcpServers": {"godot-ai": {"type": "stdio", "command": "uvx", "args": ["godot-ai", "attach", "--port", "47998"]}},
	}))
	var previous := OS.get_environment("CLAUDE_CONFIG_DIR")
	OS.set_environment("CLAUDE_CONFIG_DIR", home)
	var with_cli: Array[Dictionary] = []
	var ok := McpClientConfigurator.preview_cli_entries_for(client, PackedStringArray([project]), true, "user", with_cli)
	var without_cli: Array[Dictionary] = []
	McpClientConfigurator.preview_cli_entries_for(client, PackedStringArray([project]), false, "project", without_cli)
	var fallback_summary := McpClientConfigurator.scoped_cli_target_summary(client, "project", false)
	var cli_summary := McpClientConfigurator.scoped_cli_target_summary(client, "project", true)
	OS.set_environment("CLAUDE_CONFIG_DIR", previous)
	assert_true(ok)
	var ports := {}
	for entry in with_cli:
		ports[int(entry.port)] = bool(entry.removes)
	assert_eq(ports, {8000: false, 47999: true, 47998: true},
		"user entry rewritten; local and project entries removed")
	assert_eq(without_cli.size(), 1, "the fallback touches the user file only")
	assert_false(bool(without_cli[0].removes))
	assert_contains(fallback_summary, ".claude.json")
	assert_contains(fallback_summary, "user scope")
	assert_contains(fallback_summary, "project-scope setting cannot be honored")
	assert_false(fallback_summary.contains(".mcp.json"), "never promise a project-only write it cannot make")
	assert_contains(cli_summary, "--scope project")


func test_claude_code_target_states_its_scope() -> void:
	var summary := McpClientConfigurator.configure_target_summary("claude_code")
	if McpClientConfigurator.CliStrategy.resolve_cli_path(McpClientRegistry.get_by_id("claude_code")).is_empty():
		assert_contains(summary, "user scope")
		return
	assert_contains(summary, "mcp add --scope %s" % McpSettings.client_scope())
	if McpSettings.client_scope() == "user":
		assert_contains(summary, ".claude.json")
		assert_contains(summary, "every project")


func test_post_update_repin_is_one_restricted_owned_worker() -> void:
	var owner := _RepinRecordingOwner.new()
	var completions: Array[Dictionary] = []
	owner.post_update_repin_completed.connect(func(result: Dictionary) -> void:
		completions.append(result)
	)
	var target := McpClientConfigurator.get_plugin_version()
	var started := owner.begin_post_update_repin("3.1.2", target)
	assert_true(bool(started.get("ok", false)))
	assert_false(owner._accepting_work, "ordinary client work remains closed during migration")
	assert_false(owner.request_action("claude_code", "configure"))
	assert_false(owner.request_mcp_status("blocked-mcp"))
	while owner._post_update_thread != null and owner._post_update_thread.is_alive():
		OS.delay_msec(1)
	owner._poll_post_update_repin()
	assert_eq(owner.calls, [{
		"from": "3.1.2",
		"to": target,
		"replace_owned_mismatches": false,
	}])
	assert_eq(completions.size(), 1)
	assert_eq(completions[0].repinned_ids, ["claude_code"])
	assert_false(owner.probe_ids.has("zed"),
		"manual-only JSONC clients must not enter the hard automatic M6 barrier")
	owner.free()


func test_manual_major_repin_marks_owned_mismatches_replaceable() -> void:
	var owner := _RepinRecordingOwner.new()
	var target := McpClientConfigurator.get_plugin_version()
	var started := owner.begin_post_update_repin("3.2.4", target, true)
	assert_true(bool(started.get("ok", false)))
	while owner._post_update_thread != null and owner._post_update_thread.is_alive():
		OS.delay_msec(1)
	owner._poll_post_update_repin()
	assert_eq(owner.calls, [{
		"from": "3.2.4",
		"to": target,
		"replace_owned_mismatches": true,
	}])
	owner.free()


func test_post_update_repin_rejects_a_missing_or_wrong_target() -> void:
	var owner := _RepinRecordingOwner.new()
	assert_false(bool(owner.begin_post_update_repin("3.1.2", "").get("ok", true)))
	assert_false(bool(owner.begin_post_update_repin("3.1.2", "99.0.0").get("ok", true)))
	assert_eq(owner._post_update_thread, null)
	owner.free()


## The closed-editor installer records no previous version when it installs
## into a project without an add-on; that first start still repins.
func test_fresh_install_repins_without_a_previous_version() -> void:
	var owner := _RepinRecordingOwner.new()
	var target := McpClientConfigurator.get_plugin_version()
	var started := owner.begin_post_update_repin("", target, true)
	assert_true(bool(started.get("ok", false)), str(started.get("error", "")))
	while owner._post_update_thread != null and owner._post_update_thread.is_alive():
		OS.delay_msec(1)
	owner._poll_post_update_repin()
	assert_eq(owner.calls, [{
		"from": "",
		"to": target,
		"replace_owned_mismatches": true,
	}])
	owner.free()


func test_unproven_post_update_prewarm_blocks_retry_and_quiescence() -> void:
	Engine.remove_meta(ClientJobOwnerScript.POST_UPDATE_UNPROVEN_META)
	var owner := ClientJobOwnerScript.new()
	owner._record_unproven_post_update_result({
		"termination_failed": true,
		"unsafe_client_id": "",
	})
	var retried := owner.begin_post_update_repin(
		"3.1.2", McpClientConfigurator.get_plugin_version()
	)
	assert_false(bool(retried.get("ok", true)))
	assert_contains(str(retried.get("error", "")), "explicitly remove")
	var quiesced := owner.quiesce()
	assert_false(bool(quiesced.get("ok", true)))
	assert_true(bool(quiesced.get("termination_unproven", false)))
	owner.free()
	Engine.remove_meta(ClientJobOwnerScript.POST_UPDATE_UNPROVEN_META)


func test_post_update_repin_worker_is_joined_by_quiescence() -> void:
	var owner := _RepinRecordingOwner.new()
	owner.delay_msec = 75
	var started := owner.begin_post_update_repin(
		"3.1.2", McpClientConfigurator.get_plugin_version()
	)
	assert_true(bool(started.get("ok", false)))
	var result := owner.quiesce()
	assert_true(bool(result.get("ok", false)))
	assert_eq(owner._post_update_thread, null)
	assert_true(owner._is_post_update_cancelled())
	owner.free()


func test_post_update_retry_button_emits_barrier_action_instead_of_a_second_update() -> void:
	var dock := McpDockScript.new()
	var update_calls := [0]
	var actions: Array[String] = []
	dock.update_requested.connect(func() -> void: update_calls[0] += 1)
	dock.post_update_action_requested.connect(func(action: String) -> void: actions.append(action))
	dock._post_update_action = "retry"
	dock._on_update_pressed()
	assert_eq(actions, ["retry"])
	assert_eq(update_calls[0], 0)
	dock._post_update_action = ""
	dock._on_update_pressed()
	assert_eq(update_calls[0], 1)
	dock.free()


func test_update_confirmation_preserves_editor_and_names_client_compatibility() -> void:
	var text := McpDockScript.update_confirm_text("4.1.0", "4.0.4")
	assert_eq(text, "Update to Godot AI v4.1.0? Unsaved changes are kept.\n\nRestart AI clients older than v4.0.4.")
	for versions in [["4.0.3", "4.1.0"], ["4.1.0", "5.0.0"], ["", "4.1.0"], ["4.0.4", ""]]:
		text = McpDockScript.update_confirm_text(versions[1], versions[0])
		assert_true(text.ends_with("Restart your AI client after updating."), text)
	assert_true(McpDockScript.update_confirm_text("", "4.0.4").contains("the new Godot AI"))


func test_update_dialog_defers_until_confirmation() -> void:
	var dock := McpDockScript.new()
	dock._build_ui()
	var update_calls := [0]
	dock.update_requested.connect(func() -> void: update_calls[0] += 1)
	assert_eq(dock._update_confirm.get_ok_button().text, "Update plugin")
	assert_eq(dock._update_confirm.get_cancel_button().text, "Later")
	dock._update_confirm.canceled.emit()
	assert_eq(update_calls[0], 0, "Later must leave the update unrequested")
	dock._update_confirm.confirmed.emit()
	assert_eq(update_calls[0], 1, "confirming is what requests the update")
	dock.free()


func test_teardown_preserves_native_progress_dialog_from_owned_windows() -> void:
	var root := EditorInterface.get_base_control().get_tree().root
	var dialogs := root.find_children("*", "ProgressDialog", true, false)
	assert_eq(dialogs.size(), 1, "the live editor must have one shared native progress dialog")
	if dialogs.size() != 1:
		return
	var progress: Node = dialogs[0]
	assert_true(progress.is_class("ProgressDialog"), "the fixture must borrow the native editor object")
	if bool(progress.call("is_visible")):
		skip("the editor is currently using its shared progress dialog")
		return
	var progress_id := progress.get_instance_id()
	for host_property in ["_update_confirm", "_tools_close_confirm"]:
		var dock := McpDockScript.new()
		dock.hide()
		root.add_child(dock)
		dock.set_process(false)
		var host: Window = dock.get(host_property)
		var owned_ids := [
			dock._update_confirm.get_instance_id(),
			dock._tools_close_confirm.get_instance_id(),
			dock._clients_window.get_instance_id(),
		]
		progress.reparent(host)
		var adopted := progress.get_parent() == host
		dock.release_editor_progress_dialog()
		var released := progress.get_parent() == root
		dock.release_editor_progress_dialog()
		var repeated_release := progress.get_parent() == root
		## Rescue independently of the implementation before freeing the fixture,
		## so a failed assertion cannot destroy the editor's shared native object.
		if progress.get_parent() != root:
			progress.reparent(root)
		dock.free()
		assert_true(adopted, "%s must reproduce the stranded parent" % host_property)
		assert_true(released, "%s must release progress before dock destruction" % host_property)
		assert_true(repeated_release, "releasing twice must be harmless")
		assert_true(is_instance_id_valid(progress_id), "the same native object must survive teardown")
		assert_eq(progress.get_instance_id(), progress_id)
		assert_eq(progress.get_parent(), root)
		for owned_id in owned_ids:
			assert_false(is_instance_id_valid(owned_id), "plugin-owned windows must still be destroyed")


func test_release_editor_progress_dialog_outside_tree_is_harmless() -> void:
	var dock := McpDockScript.new()
	dock._build_ui()
	var confirmation := dock._update_confirm
	dock.release_editor_progress_dialog()
	assert_eq(confirmation.get_parent(), dock, "off-tree cleanup must leave owned UI intact")
	dock.free()


func test_successful_configure_discloses_the_scope_sweep_on_the_row() -> void:
	## #877: `_show_manual_command_for` — the only thing that reveals the panel
	## listing the pre-cleanup removes — is called just once, on the Configure
	## FAILURE branch. So a successful Configure cleared `godot-ai` out of every
	## scope, including a .mcp.json in whatever directory the editor happened to
	## be launched from, and told the user nothing. The green row carries that.
	_dock._build_ui()
	assert_true(_dock._client_rows.has("claude_code"),
		"claude_code is a static registry entry and must have a row")
	if not _dock._client_rows.has("claude_code"):
		return
	var row: Dictionary = _dock._client_rows["claude_code"]
	var note := McpClientConfigurator.configure_sweep_note("claude_code")
	assert_false(note.is_empty(), "claude_code is the scope-sweeping descriptor")

	_dock._apply_row_status("claude_code", McpClient.Status.CONFIGURED, note)
	var label := (row["name_label"] as Label).text
	assert_contains(label, note,
		"a successful configure must disclose the sweep it just performed")
	assert_contains(label, "project",
		"the destructive pass is the project one — the row has to name it")
	assert_eq(row["dot"].color, McpDockScript.Palette.ok,
		"the note is a disclosure on a healthy row, not a warning state")

	## Transient by design: the next status refresh re-applies CONFIGURED with
	## no detail, so the row settles back to its plain name rather than pinning
	## a note that no longer describes anything that just happened.
	_dock._apply_row_status("claude_code", McpClient.Status.CONFIGURED)
	assert_eq(
		(row["name_label"] as Label).text,
		McpClientConfigurator.client_display_name("claude_code"),
		"the note must not survive an ordinary status refresh",
	)


func test_focus_in_auto_refresh_is_enabled_with_async_cooldown() -> void:
	## Focus-in should still refresh client status, but the refresh path must be
	## async/cooldown-protected so it does not run blocking CLI checks on the
	## editor thread during OS/window refocus.
	assert_true(_dock._should_refresh_client_statuses_on_focus_in(),
		"Editor focus-in should request the async client-status refresh")
	assert_eq(ClientJobOwnerScript.STATUS_COOLDOWN_MSEC, 15 * 1000,
		"Focus-in refresh cooldown is intentionally short and explicit")


func test_refresh_cooldown_helper_only_blocks_automatic_refreshes() -> void:
	var owner := ClientJobOwnerScript.new()
	owner._accepting_work = true
	owner._refresh_completed_msec = Time.get_ticks_msec()
	assert_false(owner.request_status_refresh(["missing"], false),
		"Recent automatic refresh should be rejected inside cooldown")
	assert_eq(owner._refresh_state, McpClientRefreshState.IDLE,
		"Cooldown rejection must not allocate a worker")
	owner.free()


func test_initial_refresh_helper_replaces_settle_timer_constant() -> void:
	## #234 shipped a `CLIENT_STATUS_REFRESH_INITIAL_DELAY_MSEC` heuristic that
	## #235 replaces with a deterministic sync gate. The constant must be gone
	## — keeping it alongside the sync helper would falsely imply a residual
	## timer-based fix.
	##
	## The full structural guard ("the helper has no Thread/await/timer") lives
	## in `tests/unit/test_editor_focus_refocus.py` because GDScript can't
	## introspect its own AST. This GDScript-side test is the script-class
	## guard for the constant itself: if a future merge adds it back (e.g.
	## resurrecting #234's stopgap on top of #235), `get_script_constant_map`
	## will catch it on the next test run.
	var script: GDScript = ClientJobOwnerScript
	var has_constant := false
	for entry in script.get_script_constant_map():
		if String(entry) == "CLIENT_STATUS_REFRESH_INITIAL_DELAY_MSEC":
			has_constant = true
			break
	assert_false(has_constant, "CLIENT_STATUS_REFRESH_INITIAL_DELAY_MSEC must be removed — #235 replaces #234's timer with a deterministic gate")


func test_quiesce_realizes_the_single_refresh_worker() -> void:
	var t := Thread.new()
	var err := t.start(func() -> int: return 42)
	assert_eq(err, OK, "Test fixture failed to start thread")
	var owner := ClientJobOwnerScript.new()
	owner._refresh_thread = t
	owner._refresh_state = McpClientRefreshState.RUNNING
	owner.quiesce()
	assert_eq(owner._refresh_thread, null,
		"quiesce must realize the sole refresh worker before script reload")
	owner.free()


func test_repeated_forced_refreshes_coalesce_behind_one_timed_out_worker() -> void:
	var owner := ClientJobOwnerScript.new()
	owner._accepting_work = true
	owner._refresh_generation = 7
	owner._refresh_state = McpClientRefreshState.RUNNING_TIMED_OUT
	var worker := Thread.new()
	var error := worker.start(func() -> Dictionary:
		OS.delay_msec(100)
		return {"results": {}, "generation": 7}
	)
	assert_eq(error, OK)
	owner._refresh_thread = worker
	for _index in range(5):
		assert_false(owner.request_status_refresh([], true))
		assert_eq(owner._refresh_thread, worker,
			"force refresh must retain the one live worker")
	assert_true(owner._refresh_pending)
	assert_true(owner._refresh_pending_force)
	while worker.is_alive():
		OS.delay_msec(1)
	owner._poll_refresh()
	assert_eq(owner._refresh_thread, null)
	assert_eq(owner._refresh_state, McpClientRefreshState.IDLE)
	assert_false(owner._refresh_pending)
	owner.free()


func test_mcp_status_requests_share_the_one_refresh_worker_and_quiesce_owner() -> void:
	var owner := ClientJobOwnerScript.new()
	owner._accepting_work = true
	owner._refresh_generation = 7
	owner._refresh_state = McpClientRefreshState.RUNNING
	var worker := Thread.new()
	var error := worker.start(func() -> Dictionary:
		OS.delay_msec(100)
		return {"results": {}, "generation": 7}
	)
	assert_eq(error, OK)
	owner._refresh_thread = worker
	for index in range(5):
		assert_true(owner.request_mcp_status("mcp-%d" % index))
		assert_eq(owner._refresh_thread, worker, "MCP requests must not allocate a second worker")
	assert_eq(owner._mcp_status_waiters.size(), 5)
	assert_true(owner._refresh_pending, "one all-client retry should be coalesced")
	owner.quiesce()
	assert_eq(owner._refresh_thread, null)
	assert_true(owner._mcp_status_waiters.is_empty())
	owner.free()


func test_mcp_status_waiters_complete_only_for_their_refresh_generation() -> void:
	var owner := ClientJobOwnerScript.new()
	var emissions: Array[Dictionary] = []
	owner.mcp_status_completed.connect(func(ids: Array[String], payload: Dictionary) -> void:
		emissions.append({"ids": ids, "payload": payload})
	)
	owner._mcp_status_waiters = {"first": 3, "later": 4}
	owner._complete_mcp_status_waiters({}, 3, "")
	assert_eq(emissions.size(), 1)
	assert_eq(emissions[0].ids, ["first"])
	assert_has_key(emissions[0].payload, "data")
	assert_true(owner._mcp_status_waiters.has("later"))
	owner._complete_mcp_status_waiters({}, 4, "probe failed")
	assert_eq(emissions.size(), 2)
	assert_has_key(emissions[1].payload, "error")
	assert_true(owner._mcp_status_waiters.is_empty())
	owner.free()


func test_self_update_in_progress_blocks_request_refresh() -> void:
	## Race B regression: while `McpUpdateManager._install_zip` is overwriting
	## plugin scripts on disk, every refresh-spawn path (focus-in, manual
	## button, cooldown timer, deferred initial refresh) must short-circuit.
	## Spawning a worker that walks into a half-overwritten script crashes
	## inside `GDScriptFunction::call` (confirmed by SIGABRT in
	## `VBoxContainer(McpDock)::_run_client_status_refresh_worker`).
	##
	## The Dock receives install state as a value; it has no manager reference.
	_dock._build_ui()
	var intents: Array = []
	_dock.client_status_refresh_requested.connect(
		func(ids: Array[String], force: bool) -> void: intents.append([ids, force])
	)
	_dock.present_update_state({"install_in_flight": true})
	var ok: bool = _dock._request_client_status_refresh(false)
	assert_false(ok, "Refresh must not emit work while self-update is in progress")
	assert_true(intents.is_empty(), "No refresh intent should escape during activation")
	_dock.present_update_state({"install_in_flight": false})


func test_update_status_text_never_replaces_the_button_action() -> void:
	## The Update button is an action, not a status line (2026-09-07 live
	## update review). Progress and failure text goes to the status label
	## and the button only enables or disables.
	_dock._build_ui()
	_dock.present_update_check({"version": "4.0.3", "label_text": "Update available: v4.0.3"})
	for status in [
		"Downloading…", "Verifying signed update…", "Staging the verified tree…",
		"Waiting for client workers…", "Update preparation failed", "Activating verified update…",
	]:
		_dock.present_update_state({
			"install_in_flight": true, "status_text": status, "button_disabled": true,
		})
		assert_eq(_dock._update_btn.text, "Update", status)
		assert_eq(_dock._update_status_label.text, status)
		assert_true(_dock._update_status_label.visible, status)
		assert_true(_dock._update_btn.disabled, status)
	_dock.present_update_state({"install_in_flight": false, "status_text": "", "button_disabled": false})
	assert_false(_dock._update_status_label.visible)
	assert_false(_dock._update_btn.disabled)
	assert_eq(_dock._update_btn.text, "Update")


func test_new_update_candidate_rearms_the_button_after_a_completed_update() -> void:
	## The restarted editor after an update shows "Godot AI installed" with the
	## button disabled. A newer release found later in that same session (the
	## fleet's 4.0.0 -> 4.0.2 morning) must be installable without another
	## editor restart.
	_dock._build_ui()
	_dock.present_update_state({
		"install_in_flight": false,
		"status_text": "Godot AI installed",
		"button_disabled": true,
		"label_text": "Restart AI clients that were connected during the update so they use v4.0.2.",
		"banner_visible": true,
		"post_update_action": "",
		"outcome": "success",
	})
	assert_true(_dock._update_btn.disabled)
	assert_true(_dock._update_label.has_theme_color_override("font_color"))
	assert_eq(_dock._update_label.get_theme_color("font_color"), McpDockScript.Palette.accent,
		"installed files do not prove clients have reconnected")
	_dock.present_update_check({"version": "4.0.3", "label_text": "Update available: v4.0.3"})
	assert_false(_dock._update_btn.disabled)
	assert_eq(_dock._update_btn.text, "Update")
	assert_eq(_dock._update_candidate_version, "4.0.3")
	assert_eq(_dock._update_label.text, "Update available: v4.0.3")
	assert_false(_dock._update_status_label.visible)
	assert_true(_dock._update_label.get_theme_color("font_color") != McpDockScript.Palette.ok)


func test_update_candidate_does_not_rearm_during_install_or_pending_action() -> void:
	_dock._build_ui()
	_dock.present_update_state({
		"install_in_flight": true, "status_text": "Downloading…", "button_disabled": true,
	})
	_dock.present_update_check({"version": "4.0.3", "label_text": "Update available: v4.0.3"})
	assert_true(_dock._update_btn.disabled, "a running install keeps the button disabled")
	assert_eq(_dock._update_status_label.text, "Downloading…")
	_dock.present_update_state({"install_in_flight": false, "button_disabled": false})
	_dock.present_update_state({
		"install_in_flight": false,
		"button_text": "Retry client migration",
		"button_disabled": false,
		"post_update_action": "retry",
	})
	_dock.present_update_check({"version": "4.0.4", "label_text": "Update available: v4.0.4"})
	assert_eq(_dock._update_btn.text, "Retry client migration",
		"a pending post-update action owns the button")
	_dock.present_update_state({"post_update_action": ""})
	assert_eq(_dock._update_btn.text, "Update")


func test_drain_helper_does_not_poison_shutdown_flag() -> void:
	## `McpUpdateManager._install_zip` calls `_drain_client_status_refresh_workers`
	## (via `_drain_dock_workers`) to clear any in-flight refresh worker
	## before extracting plugin scripts. The install can fail (e.g. zip
	## open error) — when it does, the dock stays alive and refreshes must
	## resume on the OLD instance. So unlike `_exit_tree`'s drain, the
	## install-time drain must NOT advance `_refresh_state` to SHUTTING_DOWN
	## (which is sticky and permanently disables refreshes for the dock
	## instance). The drain leaves SHUTTING_DOWN intact when `_exit_tree`
	## already set it, but otherwise resets to IDLE.
	var owner := ClientJobOwnerScript.new()
	owner.activate()
	owner.quiesce()
	owner.resume_after_quiesce()
	assert_eq(
		owner._refresh_state,
		McpClientRefreshState.IDLE,
		"a failed update handoff must restore the old owner's refresh state"
	)
	assert_true(bool(owner.snapshot().get("accepting_work", false)),
		"resume must reopen the intent gate after a failed handoff")
	owner.quiesce()
	owner.free()


## Shared fixture for the version-label tests. Inject copied values plus a
## Label + Button so the pure refresh logic can be exercised
## without depending on whether the test environment resolves as user mode
## or dev checkout (the user-mode Server row is what owns these handles in
## production — see `_refresh_setup_status`).
func _seed_server_row(server_ver: String) -> void:
	_dock._server_restart_in_progress = false
	_dock._crash_restart_btn = null
	_dock.present_transport_snapshot({"server_version": server_ver})
	_dock.present_lifecycle_snapshot({})
	_dock._setup_server_label = Label.new()
	_dock._version_restart_btn = Button.new()
	_dock._version_restart_btn.visible = false


func _cleanup_server_row() -> void:
	_dock._setup_server_label.free()
	_dock._setup_server_label = null
	_dock._version_restart_btn.free()
	_dock._version_restart_btn = null
	_dock.present_transport_snapshot({})
	_dock.present_lifecycle_snapshot({})


func test_server_version_label_muted_when_ack_not_received() -> void:
	## Pre-ack: show the expected version only as an unverified target.
	## The row must not state "godot-ai == <plugin>" as a fact until the
	## live server has reported that exact version.
	_seed_server_row("")
	_dock._refresh_server_version_label()
	var plugin_ver := McpClientConfigurator.get_plugin_version()
	assert_eq(
		_dock._setup_server_label.text,
		"checking live version (expected godot-ai == %s)" % plugin_ver
	)
	assert_false(_dock._version_restart_btn.visible, "Restart button stays hidden pre-ack")
	_cleanup_server_row()


func test_server_version_label_green_when_server_matches_plugin() -> void:
	## Post-ack + match: the happy path. Green label, no Restart button.
	var plugin_ver := McpClientConfigurator.get_plugin_version()
	_seed_server_row(plugin_ver)
	_dock._refresh_server_version_label()
	assert_eq(_dock._setup_server_label.text, "godot-ai == %s" % plugin_ver,
		"Match: label omits the '(plugin X)' suffix since there's no drift to flag")
	assert_true(_dock._setup_server_label.has_theme_color_override("font_color"))
	var color: Color = _dock._setup_server_label.get_theme_color("font_color")
	assert_true(color == McpDockScript.Palette.ok,
		"Matched version must render green, got %s" % str(color))
	assert_false(_dock._version_restart_btn.visible,
		"Restart button stays hidden when versions match")
	_cleanup_server_row()


func test_server_version_label_amber_without_restart_when_ownership_unproven() -> void:
	## The money test: the bug scenario. Plugin is v1.4.2 but connected to
	## a v1.3.3 server (common after self-update when a foreign-adopted
	## server outlives the plugin upgrade). Label must expose both versions.
	## The Restart button stays hidden without plugin-provided ownership proof
	## so the dock does not offer to kill an arbitrary foreign process.
	_seed_server_row("1.2.3-stale-for-test")
	_dock._refresh_server_version_label()
	var plugin_ver := McpClientConfigurator.get_plugin_version()
	assert_contains(_dock._setup_server_label.text, "1.2.3-stale-for-test",
		"Mismatch must show the actual server version, not the plugin's")
	assert_contains(_dock._setup_server_label.text, plugin_ver,
		"Mismatch must show the plugin version alongside so the drift is visible at a glance")
	assert_true(_dock._setup_server_label.has_theme_color_override("font_color"))
	assert_eq(
		_dock._setup_server_label.get_theme_color("font_color"),
		McpDockScript.Palette.warning,
		"Mismatch must render amber, matching the drift banner's color"
	)
	assert_false(_dock._version_restart_btn.visible, "Restart button requires ownership proof")
	_cleanup_server_row()


func test_server_version_label_repaints_color_when_state_changes_without_text_change() -> void:
	## The label text for "server vX, expected vY" is identical before and
	## after the plugin marks the server incompatible; the color must still
	## repaint from amber to red so the blocked state is visible.
	_seed_server_row("1.2.3-stale-for-test")
	_dock.present_lifecycle_snapshot({
		"state": McpServerState.READY,
		"actual_version": "1.2.3-stale-for-test",
		"expected_version": "2.2.0",
	})

	_dock._refresh_server_version_label()
	assert_eq(
		_dock._setup_server_label.get_theme_color("font_color"),
		McpDockScript.Palette.warning,
		"precondition: mismatch starts amber while not blocked"
	)

	_dock.present_lifecycle_snapshot({
		"state": McpServerState.INCOMPATIBLE,
		"actual_version": "1.2.3-stale-for-test",
		"expected_version": "2.2.0",
	})
	_dock._refresh_server_version_label()
	assert_eq(
		_dock._setup_server_label.get_theme_color("font_color"),
		McpDockScript.Palette.error,
		"same label text must repaint red when state becomes incompatible"
	)
	assert_false(_dock._version_restart_btn.visible, "incompatible state must hide Restart")

	_cleanup_server_row()


func test_server_version_label_steady_refresh_does_not_restyle() -> void:
	## #1121: `_process` re-runs this refresh every frame, and Godot's
	## `add_theme_color_override` has no same-value short-circuit — each call
	## re-sends NOTIFICATION_THEME_CHANGED and queues a redraw, so re-applying
	## an unchanged color kept the idle editor redrawing every frame. Only an
	## in-tree Control gets the notification: parent the hidden label under the
	## editor root while counting.
	_seed_server_row("1.2.3-stale-for-test")
	_dock.present_lifecycle_snapshot({
		"state": McpServerState.READY,
		"actual_version": "1.2.3-stale-for-test",
		"expected_version": "2.2.0",
	})
	var label: Label = _dock._setup_server_label
	label.hide()
	var root := EditorInterface.get_base_control().get_tree().root
	root.add_child(label)
	_dock._refresh_server_version_label()
	var restyles := [0]
	var count_restyle := func() -> void: restyles[0] += 1
	label.theme_changed.connect(count_restyle)

	for _i in 3:
		_dock._refresh_server_version_label()
	var steady_restyles: int = restyles[0]

	_dock.present_lifecycle_snapshot({
		"state": McpServerState.INCOMPATIBLE,
		"actual_version": "1.2.3-stale-for-test",
		"expected_version": "2.2.0",
	})
	for _i in 3:
		_dock._refresh_server_version_label()
	var state_change_restyles: int = restyles[0] - steady_restyles
	var repainted_color: Color = label.get_theme_color("font_color")

	label.theme_changed.disconnect(count_restyle)
	root.remove_child(label)
	_cleanup_server_row()
	assert_eq(steady_restyles, 0, "an unchanged refresh must not restyle the label (#1121)")
	assert_eq(state_change_restyles, 1, "a same-text state change must restyle exactly once")
	assert_eq(repainted_color, McpDockScript.Palette.error, "that restyle must apply the incompatible red")


func test_server_version_label_shows_restart_for_recoverable_incompatible_server() -> void:
	_seed_server_row("1.2.3-stale-for-test")
	_dock.present_lifecycle_snapshot({
		"state": McpServerState.INCOMPATIBLE,
		"actual_version": "1.2.3-stale-for-test",
		"expected_version": "2.2.0",
		"can_recover_incompatible": true,
	})

	_dock._refresh_server_version_label()
	assert_true(
		_dock._version_restart_btn.visible,
		"recoverable incompatible godot-ai server should offer the user-confirmed restart"
	)

	_cleanup_server_row()


func test_restart_on_unowned_server_asks_before_replacing() -> void:
	## A1: Replace Server… on a server this editor did not start never
	## dispatches on one click. It names the occupant and defaults to the
	## choice that leaves that server running.
	var recorder := _IntentRecorder.new()
	_dock.lifecycle_action_requested.connect(recorder.on_lifecycle_action)
	_dock.present_lifecycle_snapshot({
		"state": McpServerState.INCOMPATIBLE,
		"can_recover_incompatible": true,
		"conflict_port": 8000,
		"conflict_version": "4.4.2",
		"conflict_pids": [4242],
		"conflict_owner_type": "plugin",
		"conflict_instance_id": "0123456789abcdef0123456789abcdef",
	})

	_dock._on_restart_stale_server()
	assert_eq(recorder.recover_calls, 0, "no replacement before the user confirms")
	assert_eq(recorder.force_restart_calls, 0)
	var dialog: ConfirmationDialog = _dock._replace_confirm
	assert_true(dialog != null, "a confirmation is prepared")
	assert_eq(dialog.get_ok_button().text, "Use a Different Port", "the safe choice is the default")
	assert_contains(dialog.dialog_text, "Use a Different Port: leaves it running",
		"the explanation names each choice exactly as its button does")
	assert_contains(dialog.dialog_text, "Stop and Replace: ends that server")
	assert_contains(dialog.dialog_text, "Port 8000 is held by godot-ai v4.4.2 (PID 4242)")
	assert_contains(dialog.dialog_text, "This editor did not start it")
	assert_contains(dialog.dialog_text, "another editor may be using it")
	assert_contains(dialog.dialog_text, "0123456789ab")

	dialog.canceled.emit()
	assert_eq(recorder.recover_calls, 0, "Cancel replaces nothing")
	dialog.custom_action.emit(&"replace")
	assert_eq(recorder.recover_calls, 1, "only the explicit replace choice dispatches recovery")
	assert_eq(_dock.take_confirmed_replacement(),
		{"instance_id": "0123456789abcdef0123456789abcdef", "version": "4.4.2", "port": 8000},
		"CodeRabbit #1370: the intent carries the server the user confirmed")
	assert_eq(_dock.take_confirmed_replacement(), {}, "spent once")
	assert_eq(recorder.force_restart_calls, 0)

	_dock.lifecycle_action_requested.disconnect(recorder.on_lifecycle_action)
	_dock._server_restart_in_progress = false
	_dock.present_lifecycle_snapshot({})


func test_use_a_different_port_keeps_the_server_and_reveals_the_picker() -> void:
	var recorder := _IntentRecorder.new()
	_dock.lifecycle_action_requested.connect(recorder.on_lifecycle_action)
	_dock.present_lifecycle_snapshot({
		"state": McpServerState.INCOMPATIBLE,
		"can_recover_incompatible": true,
		"conflict_port": 8000,
		"conflict_version": "4.4.2",
	})
	_dock._on_restart_stale_server()
	_dock._replace_confirm.confirmed.emit()
	assert_eq(recorder.recover_calls, 0, "the default choice never replaces")
	assert_true(_dock._port_picker_requested, "the port picker is offered instead")
	_dock.lifecycle_action_requested.disconnect(recorder.on_lifecycle_action)
	_dock._port_picker_requested = false
	_dock.present_lifecycle_snapshot({})


func test_replace_confirmation_warns_only_about_a_newer_occupant() -> void:
	var newer := McpDockScript.replace_confirm_text(
		{"conflict_version": "4.6.0", "conflict_owner_type": "external"}, "4.5.3", 8000, [11, 12]
	)
	assert_contains(newer, "newer than this plugin (v4.5.3)")
	assert_contains(newer, "(PIDs 11, 12)")
	assert_contains(newer, "started outside Godot")
	var older := McpDockScript.replace_confirm_text({"conflict_version": "4.4.2"}, "4.5.3", 8000)
	assert_false(older.contains("newer than this plugin"))
	assert_contains(older, "Port 8000 is held by godot-ai v4.4.2. This editor did not start it.")


func test_restart_dispatches_non_incompatible_state_to_force_restart() -> void:
	var recorder := _IntentRecorder.new()
	_dock.lifecycle_action_requested.connect(recorder.on_lifecycle_action)
	_dock.present_lifecycle_snapshot({
		"state": McpServerState.READY,
		"can_restart_managed": true,
	})

	_dock._on_restart_stale_server()
	var recover_calls := recorder.recover_calls
	var restart_calls := recorder.force_restart_calls

	assert_eq(recover_calls, 0)
	assert_eq(restart_calls, 1)
	_dock.lifecycle_action_requested.disconnect(recorder.on_lifecycle_action)
	_dock.present_lifecycle_snapshot({})


func test_dev_checkout_tooltip_exposes_symlink_target() -> void:
	if not McpClientConfigurator.is_dev_checkout():
		skip("only meaningful in dev checkout")
		return
	var target: String = _dock._resolve_plugin_symlink_target()
	if target.is_empty():
		# e.g. developer without a symlink (flat checkout inside test_project);
		# tooltip must still be readable.
		var tooltip: String = _dock._install_mode_tooltip()
		assert_contains(tooltip, "Reload Plugin")
		return
	assert_true(target.is_absolute_path(), "Resolved symlink target must be absolute: %s" % target)
	assert_contains(target, "godot_ai", "Symlink should point at a godot_ai plugin tree: %s" % target)
	var tooltip: String = _dock._install_mode_tooltip()
	assert_contains(tooltip, target, "Tooltip should embed the resolved target path")


func test_crashed_body_mentions_pypi_propagation_on_uvx_tier() -> void:
	## When both spawn attempts fail on the uvx tier, the dock panel should
	## explain that PyPI propagation is the likely cause — so the user
	## doesn't assume their install is corrupt. Non-uvx tiers keep the
	## original traceback hint. See #172.
	var body := McpDockScript._crash_body_for_state(McpServerState.CRASHED)
	assert_false(body.is_empty(), "CRASHED body must not be empty")
	if McpClientConfigurator.get_server_launch_mode() == "uvx":
		assert_contains(body, "PyPI", "uvx-tier body should name PyPI as the likely cause")
		assert_contains(body, "Reload Plugin", "uvx-tier body should direct the user to the retry action")
	else:
		assert_contains(body, "output log", "Non-uvx body should still point at Godot's traceback")


func test_crashed_body_prefers_lifecycle_message() -> void:
	## #805: a specific crash diagnosis from the lifecycle (the flapping-
	## occupant latch) must render verbatim instead of the generic
	## launch-mode copy. Generic crash paths clear the message, so this
	## preference can't surface stale text.
	var message := "The spawned server keeps exiting while another godot-ai server answers on port 8000, and re-adoption was already attempted."
	var body := McpDockScript._crash_body_for_state(
		McpServerState.CRASHED, {"message": message}
	)
	assert_eq(body, message)


func test_crashed_body_without_message_keeps_launch_mode_copy() -> void:
	var body := McpDockScript._crash_body_for_state(McpServerState.CRASHED, {"message": ""})
	assert_false(body.is_empty())
	assert_false(body.contains("another godot-ai server"),
		"an empty lifecycle message must fall back to the launch-mode copy")


func test_foreign_port_body_prefers_lifecycle_message() -> void:
	## #647: when the post-crash probe diagnosed which port a foreign
	## process holds, the crash body must render that message verbatim
	## (it names the right port and Editor Setting) instead of the
	## generic HTTP-port fallback.
	var message := "WebSocket port 9500 is in use by another application. Stop it or change the port in Editor Settings (godot_ai/ws_port)."
	var body := McpDockScript._crash_body_for_state(
		McpServerState.FOREIGN_PORT, {"message": message}
	)
	assert_eq(body, message)


func test_foreign_port_body_without_message_keeps_generic_fallback() -> void:
	var body := McpDockScript._crash_body_for_state(McpServerState.FOREIGN_PORT)
	assert_contains(body, "Another process is already using port")
	assert_contains(body, "Choose free ports below", "the port picker is the first way out")


# --- Configure / Remove run off-thread (issue #239) ----------------------

func _first_client_id() -> String:
	var ids := McpClientConfigurator.client_ids()
	if ids.is_empty():
		return ""
	return ids[0]


func test_set_row_action_in_flight_disables_both_buttons_and_marks_amber() -> void:
	## Issue #239 surface: clicking Configure on a CLI client used to
	## block main on `OS.execute`. The new flow dispatches to a worker;
	## while the worker is in flight the row must look "busy" so the
	## user doesn't assume nothing happened and click again. The verb
	## lands on the button the user clicked — not the name label —
	## otherwise a long row error message would compete with the badge
	## for the same horizontal space.
	_dock._build_ui()
	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	_dock._set_row_action_in_flight(any_id, "configure")
	var row: Dictionary = _dock._client_rows[any_id]
	assert_true((row["configure_btn"] as Button).disabled,
		"Configure button must be disabled while worker is in flight")
	assert_true((row["remove_btn"] as Button).disabled,
		"Remove button must also be disabled — a click during in-flight could queue stale work")
	assert_eq(row["dot"].color, McpDockScript.Palette.warning,
		"Dot turns amber so the row reads as 'busy', not green/red")
	assert_contains((row["configure_btn"] as Button).text, "Configuring",
		"Configure-in-flight verb must land on the configure button itself")


func test_set_row_action_in_flight_uses_removing_label_for_remove_action() -> void:
	## The verb must track the action — Configuring/Removing — otherwise a
	## Remove click silently shows "Configuring…" and the user thinks they
	## hit the wrong button. We also verify the configure button's text
	## stays untouched so the two states don't overlap.
	_dock._build_ui()
	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	_dock._set_row_action_in_flight(any_id, "remove")
	var row: Dictionary = _dock._client_rows[any_id]
	assert_contains((row["remove_btn"] as Button).text, "Removing",
		"Remove action must show 'Removing…' on the remove button itself")
	assert_false(str((row["configure_btn"] as Button).text).contains("Removing"),
		"Configure button must not be tagged with the Remove verb")


func test_finalize_action_buttons_reenables_after_in_flight() -> void:
	_dock._build_ui()
	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	_dock._set_row_action_in_flight(any_id, "configure")
	_dock._finalize_action_buttons(any_id)
	var row: Dictionary = _dock._client_rows[any_id]
	assert_false((row["configure_btn"] as Button).disabled,
		"Configure button must re-enable after the worker resolves")
	assert_false((row["remove_btn"] as Button).disabled,
		"Remove button must re-enable too")


func test_timed_out_client_action_keeps_one_slot_until_result_is_inspected() -> void:
	_dock._build_ui()
	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	var owner := ClientJobOwnerScript.new()
	owner.action_timed_out.connect(_dock.present_client_action_timeout)
	owner.action_completed.connect(_dock.present_client_action_result)
	owner.snapshot_changed.connect(_dock.present_client_work_snapshot)
	_dock._set_row_action_in_flight(any_id, "configure")
	owner._action_threads[any_id] = null
	owner._action_started_msec[any_id] = 1
	owner._action_names[any_id] = "configure"
	owner._check_action_timeouts(ClientJobOwnerScript.ACTION_TIMEOUT_MSEC + 2)

	var row: Dictionary = _dock._client_rows[any_id]
	assert_true(owner._action_threads.has(any_id),
		"Timed-out action must retain its sole slot until its result is inspected")
	assert_true((row["configure_btn"] as Button).disabled,
		"Configure button must remain disabled while the timed-out slot is retained")
	assert_eq(row.get("status"), McpClient.Status.ERROR,
		"Timed-out action must explain the retained busy state")
	assert_contains((row["name_label"] as Label).text, "waiting to inspect its result",
		"Timeout copy must explain why retry remains unavailable")
	owner._finalize_action(any_id, "configure", {"status": "ok"}, {})
	assert_false(owner._action_threads.has(any_id),
		"Only inspected completion may release the client slot")
	assert_eq(row.get("status"), McpClient.Status.CONFIGURED,
		"The joined worker's real result is authoritative after timeout")
	owner.free()


func test_completed_client_action_clears_timeout_metadata() -> void:
	_dock._build_ui()
	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	var owner := ClientJobOwnerScript.new()
	owner.action_completed.connect(_dock.present_client_action_result)
	_dock._set_row_action_in_flight(any_id, "configure")
	owner._action_threads[any_id] = null
	owner._action_started_msec[any_id] = Time.get_ticks_msec() - ClientJobOwnerScript.ACTION_TIMEOUT_MSEC - 1
	owner._action_names[any_id] = "configure"
	owner._action_timeout_reported[any_id] = true
	owner._finalize_action(any_id, "configure", {"status": "ok"}, {})
	owner._check_action_timeouts()

	var row: Dictionary = _dock._client_rows[any_id]
	assert_false(owner._action_threads.has(any_id),
		"Successful completion must clear the action thread slot")
	assert_false(owner._action_started_msec.has(any_id),
		"Successful completion must clear timeout start metadata")
	assert_false(owner._action_names.has(any_id),
		"Successful completion must clear timeout action metadata")
	assert_false(owner._action_timeout_reported.has(any_id),
		"Successful completion must clear the one-shot timeout marker")
	assert_eq(row.get("status"), McpClient.Status.CONFIGURED,
		"A completed Configure must remain configured after a later watchdog tick")
	owner.free()


func test_client_action_timeout_is_independent_of_transport_snapshot() -> void:
	_dock._build_ui()
	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	var owner := ClientJobOwnerScript.new()
	owner.action_timed_out.connect(_dock.present_client_action_timeout)
	owner.snapshot_changed.connect(_dock.present_client_work_snapshot)
	_dock._set_row_action_in_flight(any_id, "configure")
	owner._action_threads[any_id] = null
	owner._action_started_msec[any_id] = 1
	owner._action_names[any_id] = "configure"
	owner._check_action_timeouts(ClientJobOwnerScript.ACTION_TIMEOUT_MSEC + 2)

	var row: Dictionary = _dock._client_rows[any_id]
	assert_true(owner._action_threads.has(any_id),
		"Action watchdog must retain the slot even without a connection")
	assert_true((row["configure_btn"] as Button).disabled,
		"The row cannot recover until the retained worker result is inspected")
	assert_contains((row["name_label"] as Label).text, "waiting to inspect its result",
		"The row should explain why it remains locked")
	owner._finalize_action(any_id, "configure", {"status": "error"}, {})
	owner.free()


func test_completed_timed_out_action_records_unproven_before_releasing_slot() -> void:
	Engine.remove_meta(ClientJobOwnerScript.MUTATION_UNPROVEN_META)
	var client_id := "timed-out-unproven"
	var thread := Thread.new()
	var payload := {
		"client_id": client_id,
		"action": "configure",
		"result": {"status": "error", "termination_failed": true},
		"prewarm": {},
	}
	var err := thread.start(Callable(self, "_finished_thread_payload").bind(payload))
	assert_eq(err, OK, "Finished timed-out fixture thread should start")
	while thread.is_alive():
		OS.delay_msec(1)
	var owner := ClientJobOwnerScript.new()
	owner._action_threads[client_id] = thread
	owner._action_names[client_id] = "configure"
	owner._action_timeout_reported[client_id] = true
	owner._poll_actions()
	assert_true(owner._mutation_termination_unproven.has(client_id),
		"The joined payload must persist safety evidence")
	assert_false(owner._action_threads.has(client_id),
		"The slot releases only after the unsafe payload was inspected")
	owner.free()
	Engine.remove_meta(ClientJobOwnerScript.MUTATION_UNPROVEN_META)


func test_dispatch_client_action_short_circuits_during_self_update() -> void:
	_dock._build_ui()
	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	var intents: Array = []
	_dock.client_action_requested.connect(
		func(client_id: String, action: String) -> void: intents.append([client_id, action])
	)
	_dock.present_update_state({"install_in_flight": true})
	_dock._dispatch_client_action(any_id, "configure")
	assert_true(intents.is_empty(), "No client intent may escape while self-update is active")
	_dock.present_update_state({"install_in_flight": false})


func test_dispatch_client_action_noop_when_slot_already_in_flight() -> void:
	_dock._build_ui()
	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	var intents: Array = []
	_dock.client_action_requested.connect(
		func(client_id: String, action: String) -> void: intents.append([client_id, action])
	)
	_dock.present_client_work_snapshot({"busy_actions": [any_id]})
	_dock._dispatch_client_action(any_id, "configure")
	assert_true(intents.is_empty(), "A busy value snapshot must suppress double-dispatch")
	_dock.present_client_work_snapshot({"busy_actions": []})


func test_completed_action_thread_is_polled_and_applied() -> void:
	_dock._build_ui()
	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	var owner := ClientJobOwnerScript.new()
	owner.action_completed.connect(_dock.present_client_action_result)
	_dock._set_row_action_in_flight(any_id, "configure")
	owner._action_started_msec[any_id] = Time.get_ticks_msec()
	owner._action_names[any_id] = "configure"
	var payload := {
		"client_id": any_id,
		"action": "configure",
		"result": {"status": "ok"},
	}
	var thread := Thread.new()
	var err := thread.start(Callable(self, "_finished_thread_payload").bind(payload))
	assert_eq(err, OK, "Completed action fixture thread should start")
	while thread.is_alive():
		OS.delay_msec(1)
	owner._action_threads[any_id] = thread
	owner._poll_actions()

	var row: Dictionary = _dock._client_rows[any_id]
	assert_false(owner._action_threads.has(any_id),
		"Polling must clear the completed action slot")
	assert_eq(row.get("status"), McpClient.Status.CONFIGURED,
		"Completed configure payload must repaint the row as configured")
	assert_contains(_dock._clients_summary_label.text, "1 configured",
		"Summary should reconcile as soon as the completed action is reaped")
	owner.free()


func test_unproven_mutation_survives_owner_restart_until_explicit_recovery() -> void:
	var client_id := "unproven-client"
	Engine.remove_meta(ClientJobOwnerScript.MUTATION_UNPROVEN_META)
	var owner := ClientJobOwnerScript.new()
	var completions: Array[Dictionary] = []
	owner.action_completed.connect(func(id: String, action: String, result: Dictionary, _prewarm: Dictionary) -> void:
		completions.append({"id": id, "action": action, "result": result})
	)
	owner.activate()
	owner._finalize_action(
		client_id,
		"configure",
		{"status": "error", "termination_failed": true},
		{},
	)
	assert_true(owner._mutation_termination_unproven.has(client_id))
	assert_false(owner.request_action(client_id, "remove"),
		"a possibly-live old mutation must block the next mutation")
	assert_eq(completions.size(), 2)
	assert_contains(str(completions[1].result.get("message", "")), "explicitly remove")

	var quiesced := owner.quiesce()
	assert_false(bool(quiesced.get("ok", true)),
		"self-update must not continue across an unproven client mutation")
	assert_true(bool(quiesced.get("termination_unproven", false)))
	owner.resume_after_quiesce()
	assert_false(owner.request_action(client_id, "configure"),
		"failed-update resume must not erase the durable safety block")
	owner.quiesce()
	owner.free()

	var replacement := ClientJobOwnerScript.new()
	replacement.activate()
	assert_true(replacement._mutation_termination_unproven.has(client_id),
		"plugin reload in the same editor process must retain the deny marker")
	assert_false(replacement.request_action(client_id, "remove"))
	replacement.quiesce()
	replacement.free()
	Engine.remove_meta(ClientJobOwnerScript.MUTATION_UNPROVEN_META)


func test_quiesce_records_unproven_prewarm_from_joined_action() -> void:
	var client_id := "unproven-prewarm"
	Engine.remove_meta(ClientJobOwnerScript.MUTATION_UNPROVEN_META)
	var owner := ClientJobOwnerScript.new()
	var payload := {
		"client_id": client_id,
		"action": "configure",
		"result": {"status": "ok"},
		"prewarm": {"termination_failed": true},
	}
	var thread := Thread.new()
	var err := thread.start(Callable(self, "_finished_thread_payload").bind(payload))
	assert_eq(err, OK)
	owner._action_threads[client_id] = thread
	var quiesced := owner.quiesce()
	assert_false(bool(quiesced.get("ok", true)),
		"a joined prewarm with possible descendants must block script swap")
	assert_true(owner._mutation_termination_unproven.has(client_id))
	owner.free()
	Engine.remove_meta(ClientJobOwnerScript.MUTATION_UNPROVEN_META)


func test_completed_status_refresh_thread_is_polled_and_applied() -> void:
	_dock._build_ui()
	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	var owner := ClientJobOwnerScript.new()
	_dock.present_client_work_snapshot({"busy_actions": []})
	owner.status_refresh_completed.connect(_dock.present_client_status_refresh_results)
	owner.snapshot_changed.connect(_dock.present_client_work_snapshot)
	owner._refresh_generation = 21
	owner._refresh_state = McpClientRefreshState.RUNNING
	var payload := {
		"generation": 21,
		"results": {
			any_id: {
				"status": McpClient.Status.CONFIGURED,
				"installed": true,
				"error_msg": "",
			},
		},
	}
	var thread := Thread.new()
	var err := thread.start(Callable(self, "_finished_thread_payload").bind(payload))
	assert_eq(err, OK, "Completed status fixture thread should start")
	while thread.is_alive():
		OS.delay_msec(1)
	owner._refresh_thread = thread
	owner._poll_refresh()

	var row: Dictionary = _dock._client_rows[any_id]
	assert_eq(owner._refresh_thread, null,
		"Polling must clear the completed status refresh thread")
	assert_eq(owner._refresh_state, McpClientRefreshState.IDLE,
		"Completed status refresh should finalize back to idle")
	assert_eq(row.get("status"), McpClient.Status.CONFIGURED,
		"Status refresh payload must repaint the row")
	assert_false(_dock._clients_summary_label.text.contains("checking"),
		"Summary must drop the checking badge after applying the payload")
	owner.free()


func test_apply_status_refresh_results_skips_rows_with_in_flight_action() -> void:
	## Race scenario: user clicks Configure (worker thread starts), then
	## focus-out/focus-in fires while the worker is still running. The
	## refresh worker returns a stale "NOT_CONFIGURED" snapshot; if we
	## let it through, the in-flight "Configuring…" badge gets clobbered.
	_dock._build_ui()
	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	_dock._set_row_action_in_flight(any_id, "configure")
	_dock.present_client_work_snapshot({
		"busy_actions": [any_id],
		"action_names": {any_id: "configure"},
	})
	var results := {
		any_id: {
			"status": McpClient.Status.NOT_CONFIGURED,
			"installed": true,
			"error_msg": "",
		}
	}
	_dock.present_client_status_refresh_results(results)
	var row: Dictionary = _dock._client_rows[any_id]
	assert_contains((row["configure_btn"] as Button).text, "Configuring",
		"In-flight Configuring badge on the button must survive a concurrent refresh result")
	assert_eq(row["dot"].color, McpDockScript.Palette.warning,
		"Dot must stay amber while the action worker hasn't completed")


func test_drain_client_action_workers_clears_the_single_slot_table() -> void:
	var owner := ClientJobOwnerScript.new()
	owner._action_threads["sentinel-id"] = null
	owner.quiesce()
	assert_true(owner._action_threads.is_empty(),
		"Quiesce must empty the action-thread map before scripts are replaced")
	assert_eq(owner._refresh_state, McpClientRefreshState.SHUTTING_DOWN,
		"Quiesce closes the owner against new work")
	owner.free()


func test_drain_cancels_all_active_action_workers_before_join() -> void:
	## A cold uvx prewarm has a deliberate 180s normal budget. Teardown must
	## signal every retained row before waiting for threads or editor close/update
	## can inherit that full delay.
	var active_id := "cancel-active"
	var second_id := "cancel-second"
	var owner := ClientJobOwnerScript.new()
	var active := Thread.new()
	var second := Thread.new()
	var active_err := active.start(func() -> void:
		var deadline := Time.get_ticks_msec() + 2000
		while not owner._is_action_cancelled(active_id) \
			and Time.get_ticks_msec() < deadline:
			OS.delay_msec(10)
	)
	var second_err := second.start(func() -> void:
		var deadline := Time.get_ticks_msec() + 2000
		while not owner._is_action_cancelled(second_id) \
			and Time.get_ticks_msec() < deadline:
			OS.delay_msec(10)
	)
	assert_eq(active_err, OK)
	assert_eq(second_err, OK)
	owner._action_threads[active_id] = active
	owner._action_threads[second_id] = second
	var started_msec := Time.get_ticks_msec()
	owner.quiesce()

	var elapsed_msec := Time.get_ticks_msec() - started_msec
	assert_true(elapsed_msec < 1000,
		"Drain must cancel both workers before joining (elapsed=%dms)" % elapsed_msec)
	assert_true(owner._action_threads.is_empty())
	assert_false(owner._is_action_cancelled(active_id),
		"Drain must clear cancellation state after every worker has joined")
	owner.free()


func test_watchdog_cancels_but_retains_live_worker_until_join() -> void:
	## A worker can cross the base budget just before setting PREWARM. It must
	## carry a cancellation request into that poll loop without releasing its
	## one mutation slot before the result has been joined and inspected.
	var client_id := "cancel-watchdog"
	var owner := ClientJobOwnerScript.new()
	owner._set_action_cancelled(client_id, false)
	var worker := Thread.new()
	var start_err := worker.start(func() -> void:
		var deadline := Time.get_ticks_msec() + 2000
		while not owner._is_action_cancelled(client_id) \
			and Time.get_ticks_msec() < deadline:
			OS.delay_msec(10)
	)
	assert_eq(start_err, OK)
	owner._action_threads[client_id] = worker
	owner._action_started_msec[client_id] = Time.get_ticks_msec() - 100
	owner._action_names[client_id] = "configure"
	owner._report_action_timeout(client_id, 100)

	assert_true(owner._is_action_cancelled(client_id),
		"A live timed-out worker must be cancelled before it can enter prewarm")
	assert_true(owner._action_threads.has(client_id),
		"Cancellation must not release the mutation slot")
	while worker.is_alive():
		OS.delay_msec(1)
	owner._poll_actions()
	assert_false(owner._action_threads.has(client_id),
		"Polling releases the slot only after joining the worker")
	assert_false(owner._is_action_cancelled(client_id))
	owner.free()


func test_drain_client_action_workers_restores_in_flight_row_buttons() -> void:
	## Issue #239 follow-up: `McpUpdateManager._install_zip` has a bail-out
	## branch (zip extract failure) that clears `_install_in_flight` on the
	## manager and leaves the dock alive. Without restoring the row UI in
	## the drain, an in-flight Configure / Remove would leave the buttons
	## disabled and the active button stuck on "Configuring…" / "Removing…"
	## forever because `_apply_client_action_result` never runs after we erase
	## the thread slot.
	_dock._build_ui()
	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	var owner := ClientJobOwnerScript.new()
	owner.snapshot_changed.connect(_dock.present_client_work_snapshot)
	owner._action_threads[any_id] = null
	owner._action_names[any_id] = "configure"
	owner._publish_snapshot()
	owner.quiesce()
	var row: Dictionary = _dock._client_rows[any_id]
	assert_false((row["configure_btn"] as Button).disabled,
		"Drain must re-enable the configure button so the user can retry")
	assert_false((row["remove_btn"] as Button).disabled,
		"Drain must re-enable the remove button too")
	assert_false(str((row["configure_btn"] as Button).text).contains("Configuring"),
		"Drain must clear the in-flight badge from the configure button")
	owner.free()


func test_incompatible_server_body_uses_actionable_message() -> void:
	var body := McpDockScript._crash_body_for_state(
		McpServerState.INCOMPATIBLE,
		{"message": "Port 8000 is occupied by godot-ai server v1.2.10; plugin expects v2.2.0. Stop the old server or change both HTTP and WS ports."},
	)
	assert_contains(body, "godot-ai server v1.2.10")
	assert_contains(body, "plugin expects v2.2.0")
	assert_contains(body, "change both HTTP and WS ports")


func test_foreign_incompatible_server_offers_both_port_picker() -> void:
	_dock._build_ui()
	_dock._update_crash_panel({
		"state": McpServerState.INCOMPATIBLE,
		"message": "Port 8000 is occupied by godot-ai server v1.2.10",
	})
	assert_true(_dock._crash_panel.visible, "diagnostic panel still shows")
	assert_true(_dock._port_picker_panel.visible, "both-port picker must offer a safe escape")
	assert_false(_dock._crash_restart_btn.visible, "unproven ownership must not offer restart")
	var spy := _SettingsApplySpy.new()
	_dock.settings_apply_requested.connect(spy.on_apply)
	_dock._port_picker_panel._spinbox.value = 23001
	_dock._port_picker_panel._ws_spinbox.value = 23002
	_dock._port_picker_panel._on_apply_pressed()
	assert_eq(spy.captured, [{"changes": {"http_port": 23001, "ws_port": 23002}, "reload": true}])
	_dock.settings_apply_requested.disconnect(spy.on_apply)


func test_foreign_incompatible_body_names_concrete_free_ports() -> void:
	## Issue #607 cheap version: the foreign-occupant crash body should hand
	## the user concrete free ports (reservation-aware on Windows) and point
	## them at the two-port picker + client reconfigure, instead of leaving
	## them to hunt for a port themselves. Names BOTH http and ws: this branch
	## also fires for an incompatible godot-ai server that commonly holds both
	## ports, so suggesting only http would leave the new server unable to
	## bind ws.
	var http_port := McpClientConfigurator.http_port()
	var free_http := McpClientConfigurator.suggest_free_port(http_port + 1)
	var free_ws := McpClientConfigurator.suggest_free_port(McpClientConfigurator.ws_port() + 1)
	var body := McpDockScript._crash_body_for_state(
		McpServerState.INCOMPATIBLE,
		{"message": "Port %d is occupied by another process." % http_port},
	)
	assert_contains(body, "%d (HTTP)" % free_http,
		"foreign-occupant body must name a concrete free HTTP port")
	assert_contains(body, "%d (WS)" % free_ws,
		"foreign-occupant body must name a concrete free WS port")
	assert_contains(body, "click Apply and Restart Server",
		"guidance must name the port picker's button exactly")
	assert_eq(_dock._port_picker_panel._apply_btn.text, "Apply and Restart Server",
		"the button the body names must exist under that name")
	assert_contains(body, "Configure", "clients need the new pair after reload")
	assert_false(body.contains("godot_ai/http_port"), "legacy keys may be shadowed by a v4 pair")


func test_recoverable_incompatible_body_keeps_restart_copy() -> void:
	## A recoverable (older godot-ai) occupant must NOT be told to flee to a
	## free port — reclaiming the port via Replace Server… is the better path,
	## so the free-port hint stays out of that branch.
	var body := McpDockScript._crash_body_for_state(
		McpServerState.INCOMPATIBLE,
		{"can_recover_incompatible": true, "expected_version": "2.8.0"},
	)
	assert_contains(body, "Replace Server… below", "recoverable body must name the button it sits above")
	assert_contains(body, "asks first", "the body says the click is not immediate")
	assert_false(body.contains("is free"), "recoverable body must not push a free-port switch")


func test_recoverable_incompatible_body_names_only_the_button_that_exists() -> void:
	## B1: the lifecycle said "choose Replace to continue" and the dock then
	## said "Click Restart Server" — two names, one of them for a button that
	## never existed. The lifecycle now states the fact and the dock names
	## its own button once.
	_dock._build_ui()
	var blocked: Dictionary = McpServerLifecycleManager._blocked_probe_result(
		"incompatible", 8000, {"name": "godot-ai", "instance_id": "a".repeat(32), "version": "4.4.2"}, true
	)
	assert_eq(str(blocked.message), "Port 8000 is in use by godot-ai v4.4.2.")
	var body := McpDockScript._crash_body_for_state(
		McpServerState.INCOMPATIBLE,
		{"can_recover_incompatible": true, "expected_version": "4.5.3", "message": blocked.message},
	)
	assert_false(body.contains("choose Replace"), "no instruction may name a missing button")
	assert_false(body.contains("Restart Server"), "the old button name is gone from the body")
	assert_contains(body, _dock._crash_restart_btn.text,
		"the body names the action button by its actual text")
	assert_eq(_dock._crash_restart_btn.text, "Replace Server…")


func test_no_command_body_points_down_at_setup_without_markup() -> void:
	## B1: Setup sits below the crash panel, and the panel is plain text, so
	## backticks used to render literally.
	var body := McpDockScript._crash_body_for_state(McpServerState.NO_COMMAND)
	assert_contains(body, "Setup section below")
	assert_false(body.contains("above"), "nothing this body refers to is above it")
	_dock._build_ui()
	_dock._update_crash_panel({"state": McpServerState.NO_COMMAND})
	var shown: String = _dock._crash_output.get_parsed_text()
	assert_false(shown.contains("`"), "command markers must not reach the screen")
	assert_contains(shown, "pip install godot-ai", "the command itself still shows")
	_dock._update_crash_panel({})


func test_marked_text_leaves_an_unpaired_backtick_alone() -> void:
	var label := RichTextLabel.new()
	McpDockScript._append_marked_text(label, "a ` b")
	assert_eq(label.get_parsed_text(), "a ` b", "a lone backtick is punctuation, not a code span")
	label.clear()
	McpDockScript._append_marked_text(label, "run `uv sync` then `uv run x`.")
	assert_eq(label.get_parsed_text(), "run uv sync then uv run x.")
	label.free()


func test_headline_and_body_name_the_diagnosed_port() -> void:
	## B1: the headline read the live port setting while the body quoted the
	## lifecycle's diagnosis, so changing the setting without reloading made
	## them name two different ports.
	var http_port := McpClientConfigurator.http_port()
	var other_port := http_port + 37
	var dock := McpDockScript.new()
	dock._build_ui()
	dock._startup_grace_until_msec = 0
	dock._post_update_server_pending = false
	dock.present_lifecycle_snapshot({
		"state": McpServerState.INCOMPATIBLE,
		"can_recover_incompatible": true,
		"conflict_port": other_port,
		"message": "Port %d is in use by godot-ai v4.4.2." % other_port,
	})
	dock._update_status()
	assert_eq(dock._status_label.text, "Incompatible server on port %d" % other_port)
	var shown: String = dock._crash_output.get_parsed_text()
	assert_contains(shown, "Port %d is in use" % other_port)
	assert_contains(shown, "port settings have changed to %d (HTTP)" % http_port,
		"a setting that no longer matches the diagnosis is called out")
	assert_true(dock._crash_reload_btn.visible,
		"reloading is what applies the changed ports, so the button is offered")

	dock.present_lifecycle_snapshot({
		"state": McpServerState.INCOMPATIBLE,
		"can_recover_incompatible": true,
		"conflict_port": http_port,
		"message": "Port %d is in use by godot-ai v4.4.2." % http_port,
	})
	dock._update_status()
	assert_eq(dock._status_label.text, "Incompatible server on port %d" % http_port)
	assert_false(dock._crash_output.get_parsed_text().contains("port settings have changed"),
		"a diagnosis about the configured port needs no such note")
	assert_false(dock._crash_reload_btn.visible)
	dock.free()


func test_clients_summary_leads_with_what_needs_attention() -> void:
	## B5: "0 / 26 configured (1 stale)" read as a contradiction.
	assert_eq(McpDockScript.clients_summary_text(0, 0), "None configured yet")
	assert_eq(McpDockScript.clients_summary_text(2, 0), "2 configured")
	assert_eq(McpDockScript.clients_summary_text(0, 1), "1 needs attention")
	assert_eq(McpDockScript.clients_summary_text(1, 2), "1 configured · 2 need attention")


func test_clients_summary_counts_mismatched_and_failed_rows() -> void:
	_dock._build_ui()
	var ids := McpClientConfigurator.client_ids()
	_dock._apply_row_status(ids[0], McpClient.Status.CONFIGURED)
	_dock._apply_row_status(ids[1], McpClient.Status.CONFIGURED_MISMATCH)
	_dock._apply_row_status(ids[2], McpClient.Status.ERROR, "could not read the config")
	_dock._refresh_clients_summary()
	assert_eq(_dock._clients_summary_label.text, "1 configured · 2 need attention")
	assert_contains(_dock._clients_summary_label.tooltip_text, "%d clients supported" % ids.size(),
		"the supported total moves to the tooltip")
	for id in [ids[0], ids[1], ids[2]]:
		_dock._apply_row_status(id, McpClient.Status.NOT_CONFIGURED)
	_dock._refresh_clients_summary()
	assert_eq(_dock._clients_summary_label.text, "None configured yet")


func test_long_tooltips_carry_their_own_line_breaks() -> void:
	## Godot draws a tooltip on one line unless it has breaks; the dock's
	## longest ones ran off the screen (audit shots 09b, 31).
	var wrapped := McpDockScript._wrap_tooltip("one two three four five six", 9)
	assert_eq(wrapped, "one two\nthree\nfour five\nsix")
	assert_eq(McpDockScript._wrap_tooltip("kept\nas is", 40), "kept\nas is")
	_dock._build_ui()
	for line in (_dock._crash_restart_btn.tooltip_text as String).split("\n"):
		assert_true(line.length() <= 64, "tooltip line too long: %s" % line)


func test_dock_buttons_use_title_case_and_one_ellipsis() -> void:
	## B11: Godot's editor uses Title Case for buttons and "…" for actions
	## that open a dialog first.
	_dock._build_ui()
	assert_eq(_dock._client_empty_cta_btn.text, "Configure an AI Client →")
	assert_eq(_dock._tools_reset_btn.text, "Reset to Defaults")
	assert_eq(_dock._reload_btn.text, "Reload Plugin")
	assert_eq(_dock._tools_apply_btn.text, _dock._allow_hosts_apply_btn.text,
		"one label for the one apply-and-restart action")


func test_foreign_incompatible_shows_docs_link_button() -> void:
	## The "How to Change the Port" docs link carries the per-client
	## reconfigure steps that don't fit inline. It belongs only to the
	## genuinely-foreign case (no recovery proof).
	_dock._build_ui()
	_dock._update_crash_panel({
		"state": McpServerState.INCOMPATIBLE,
		"message": "Port 8000 is occupied by another process.",
	})
	assert_true(_dock._crash_docs_btn.visible,
		"foreign-occupant case must surface the reconfigure docs link")


func test_port_conflict_docs_url_is_pinned_to_installed_version() -> void:
	## The docs button must open the guide as it shipped, not tip-of-main —
	## so the URL is pinned to the release tag (`v<version>`) matching the
	## installed plugin version. Guards against a regression back to a bare
	## blob/main link that drifts away from older builds' UI.
	var url := McpDockScript._port_conflict_docs_url()
	var version := McpClientConfigurator.get_plugin_version()
	assert_contains(url, "/blob/v%s/" % version,
		"docs URL must pin to the installed plugin version's release tag")
	assert_contains(url, McpDockScript.PORT_CONFLICT_DOCS_PATH,
		"docs URL must point at the port-conflict guide")
	assert_false(url.contains("/blob/main/"),
		"docs URL must not hard-link to tip-of-main")


func test_recoverable_incompatible_hides_docs_link_button() -> void:
	## A recoverable godot-ai occupant gets Replace Server…, not the
	## change-the-port docs link.
	_dock._build_ui()
	_dock._update_crash_panel({
		"state": McpServerState.INCOMPATIBLE,
		"can_recover_incompatible": true,
		"message": "Port 8000 is occupied by godot-ai server v1.2.10",
	})
	assert_false(_dock._crash_docs_btn.visible,
		"recoverable case keeps Replace Server…, not the docs link")
	assert_false(_dock._port_picker_panel.visible, "owned recovery retains its restart path")
	assert_true(_dock._crash_restart_btn.visible, "proven-owned server can be restarted")


# --- Signal-emit contracts on the audit-v2 #360 extracted subpanels ---
# These pin the new panel boundary: panels emit; dock owns side effects.

## Spies for the two panels' signals. Inner-class pattern matches the
## `_IntentRecorder` spy at the top of this file — multi-line
## lambdas with closure-captured locals don't reliably evaluate the body
## under the test runner, so a typed receiver is the safe form.
class _PortApplySpy:
	var captured: Array = []
	func on_apply(new_http_port: int, new_ws_port: int) -> void:
		captured.append([new_http_port, new_ws_port])


class _SettingsApplySpy:
	var captured: Array[Dictionary] = []
	func on_apply(changes: Dictionary, reload: bool) -> void:
		captured.append({"changes": changes.duplicate(true), "reload": reload})


func test_port_picker_panel_emits_apply_requested_for_in_range_port() -> void:
	## The panel is the gatekeeper for `EditorInterface.set_setting` — invalid
	## ports must never reach the dock's handler. In-range values must.
	## Instantiate the panel in isolation: going through the dock's wiring
	## would fire the connected `_on_port_apply_requested` handler, which
	## reloads the plugin (`set_plugin_enabled(false/true)`) and tears down
	## the test runner mid-suite.
	var panel := PortPickerPanelScript.new()
	panel.setup()
	var spy := _PortApplySpy.new()
	panel.port_apply_requested.connect(spy.on_apply)
	panel._spinbox.value = 9000
	panel._ws_spinbox.value = 9501
	panel._on_apply_pressed()
	assert_eq(spy.captured.size(), 1, "in-range ports must emit exactly once")
	assert_eq(spy.captured[0], [9000, 9501], "emitted ports must match both spinboxes")
	## Equal ports can never bind together; the panel refuses them itself.
	panel._ws_spinbox.value = 9000
	panel._on_apply_pressed()
	assert_eq(spy.captured.size(), 1, "equal HTTP and WebSocket ports must not emit")
	## B3: the refusal used to be silent, so Apply looked broken.
	assert_true(panel._error_label.visible, "the panel says why nothing happened")
	assert_eq(panel._error_label.text, "HTTP and WebSocket need different ports.")
	## Range emits value_changed only inside the tree, so a detached test
	## delivers the edit to the handler itself.
	panel._ws_spinbox.value = 9501
	panel._on_port_value_changed(9501)
	assert_false(panel._error_label.visible, "editing a port clears the message")
	panel.free()


func test_port_picker_names_its_two_boxes() -> void:
	## B3: two unlabelled number fields could only be told apart by hovering.
	var panel := PortPickerPanelScript.new()
	panel.setup()
	var row := panel.get_child(0)
	var names: Array[String] = []
	for pair in row.get_children():
		if pair is HBoxContainer:
			names.append((pair.get_child(0) as Label).text)
			assert_true(pair.get_child(1) is SpinBox)
	assert_eq(names, ["HTTP", "WebSocket"] as Array[String])
	assert_true(row is HFlowContainer, "the row wraps in a narrow dock instead of clipping")
	assert_eq(PortPickerPanelScript.validation_error(8000, 9500), "")
	assert_contains(PortPickerPanelScript.validation_error(80, 9500), "between 1024 and 65535")
	panel.free()


func test_settings_tab_offers_the_ports_with_an_inline_apply() -> void:
	## B3: the ports were editable only in Editor Settings or from the error
	## panel once a port was already taken.
	_dock._build_ui()
	var panel: PortPickerPanelScript = _dock._settings_port_panel
	assert_true(panel != null, "Settings tab carries a port section")
	var settings := (_dock._clients_window.get_child(0) as TabContainer).get_node("Settings")
	assert_true(settings.is_ancestor_of(panel), "it lives in the Settings tab")
	assert_true(panel.visible)
	assert_eq(int(panel._spinbox.value), McpClientConfigurator.http_port(), "it shows the configured HTTP port")
	assert_eq(int(panel._ws_spinbox.value), McpClientConfigurator.ws_port())
	assert_true(panel._apply_btn.disabled, "nothing to apply until a port changes")
	## Range emits value_changed only inside the tree; deliver it by hand.
	panel._spinbox.value = 23011
	panel._on_port_value_changed(23011)
	assert_false(panel._apply_btn.disabled)

	## Read the emitted intent off the panel itself: the dock's own handler
	## would ask the plugin to reload mid-suite.
	var spy := _PortApplySpy.new()
	panel.port_apply_requested.disconnect(_dock._on_port_apply_requested)
	panel.port_apply_requested.connect(spy.on_apply)
	panel._ws_spinbox.value = 23012
	panel._on_apply_pressed()
	assert_eq(spy.captured, [[23011, 23012]])
	panel.port_apply_requested.disconnect(spy.on_apply)
	panel.port_apply_requested.connect(_dock._on_port_apply_requested)
	panel.show_current_ports()
	assert_true(panel._apply_btn.disabled, "reopening the window resets the boxes to the configured ports")


func test_recoverable_incompatible_offers_a_different_port_without_the_dialog() -> void:
	## B3: with another godot-ai server on the port, the only button was the
	## one that replaces it; the port picker was reachable only from inside
	## that button's confirmation.
	var recorder := _IntentRecorder.new()
	_dock.lifecycle_action_requested.connect(recorder.on_lifecycle_action)
	_dock._build_ui()
	_dock._port_picker_requested = false
	var status := {
		"state": McpServerState.INCOMPATIBLE,
		"can_recover_incompatible": true,
		"conflict_port": McpClientConfigurator.http_port(),
		"conflict_version": "4.4.2",
		"message": "Port %d is in use by godot-ai v4.4.2." % McpClientConfigurator.http_port(),
	}
	_dock.present_lifecycle_snapshot(status)
	_dock._update_crash_panel(status)
	assert_true(_dock._crash_restart_btn.visible)
	assert_true(_dock._crash_other_port_btn.visible, "the safe route is on the panel itself")
	assert_eq(_dock._crash_other_port_btn.text, "Use a Different Port",
		"same words as the same choice in the confirmation")
	assert_false(_dock._port_picker_panel.visible)

	_dock._crash_other_port_btn.pressed.emit()
	assert_true(_dock._port_picker_panel.visible, "one click shows the ports")
	assert_false(_dock._crash_other_port_btn.visible, "the button has done its job")
	assert_eq(recorder.recover_calls + recorder.force_restart_calls, 0, "nothing was stopped")
	_dock._update_crash_panel(status)
	assert_true(_dock._port_picker_panel.visible, "a repaint keeps the picker open")

	_dock.lifecycle_action_requested.disconnect(recorder.on_lifecycle_action)
	_dock._port_picker_requested = false
	_dock.present_lifecycle_snapshot({})
	_dock._update_crash_panel({})


func test_port_picker_panel_skips_emit_for_out_of_range_port() -> void:
	## SpinBox.value is clamped by min_value/max_value at the UI layer,
	## but the panel re-validates before emitting because programmatic
	## sets (or future re-bindings) can bypass the clamp. The dock relies
	## on this guard, so pin it. Same isolation rationale as the test above.
	var panel := PortPickerPanelScript.new()
	panel.setup()
	var spy := _PortApplySpy.new()
	panel.port_apply_requested.connect(spy.on_apply)
	## Bypass the SpinBox clamp by writing the raw `value` field after
	## relaxing min_value — covers a future regression where the panel's
	## clamp is the only line of defense (e.g. someone replaces SpinBox
	## with a free-form input).
	panel._spinbox.min_value = 0
	panel._spinbox.value = 0
	panel._on_apply_pressed()
	assert_eq(spy.captured.size(), 0, "out-of-range port must not emit")
	panel.free()


func test_port_picker_seeds_only_the_contested_port() -> void:
	## The server binds HTTP and WebSocket together. Moving only the HTTP port
	## onto a free number left the launch dying on the WebSocket port the old
	## server still held; the picker now moves whichever port is contested or
	## in use and keeps the other so client entries stay valid where they can.
	var panel := PortPickerPanelScript.new()
	panel.setup()
	var http := McpClientConfigurator.http_port()
	var ws := McpClientConfigurator.ws_port()
	panel.port_in_use_probe = func(port: int) -> bool: return port == ws
	panel.seed_suggested_ports(0, {"known": true, "listeners": {ws: [42]}})
	assert_eq(int(panel._spinbox.value), http, "a free HTTP port keeps its value")
	assert_true(int(panel._ws_spinbox.value) != ws, "a held WebSocket port gets a suggestion")
	assert_true(int(panel._ws_spinbox.value) != int(panel._spinbox.value))
	panel.port_in_use_probe = func(_port: int) -> bool: return false
	panel.seed_suggested_ports(http, {"known": true, "listeners": {}})
	assert_true(int(panel._spinbox.value) != http, "the diagnosed conflict port moves")
	assert_eq(int(panel._ws_spinbox.value), ws, "a free WebSocket port keeps its value")
	panel.free()


func test_websocket_port_conflict_shows_the_picker_and_names_the_setting() -> void:
	## The lifecycle now refuses to launch onto a held WebSocket port and names
	## `godot_ai/ws_port`; the picker can move that port, so it is offered.
	_dock._build_ui()
	_dock._port_picker_panel.port_in_use_probe = func(_port: int) -> bool: return false
	var ws := McpClientConfigurator.ws_port()
	_dock._update_crash_panel({
		"state": McpServerState.FOREIGN_PORT,
		"conflict_port": ws,
		"message": "WebSocket port %d is already in use by another process. Set `godot_ai/ws_port` in Editor Settings." % ws,
	})
	assert_true(_dock._crash_panel.visible, "diagnostic panel shows")
	assert_true(_dock._port_picker_panel.visible, "the picker moves both ports, so a WS conflict offers it")
	assert_true(_dock._crash_output.get_parsed_text().contains("godot_ai/ws_port"), _dock._crash_output.get_parsed_text())


func test_dock_emits_copied_endpoint_setting_intents_without_persisting() -> void:
	var dock := McpDockScript.new()
	var spy := _SettingsApplySpy.new()
	dock.settings_apply_requested.connect(spy.on_apply)
	dock._on_port_apply_requested(23000, 23500)
	dock._tools_pending_excluded = PackedStringArray(["audio"])
	dock._on_tools_apply()
	dock._allow_hosts_edit = LineEdit.new()
	dock.add_child(dock._allow_hosts_edit)
	dock._allow_hosts_edit.text = "10.0.0.5"
	dock._on_allow_hosts_apply()
	assert_eq(spy.captured.size(), 3)
	assert_eq(spy.captured[0], {"changes": {"http_port": 23000, "ws_port": 23500}, "reload": true})
	assert_eq(str(spy.captured[1].changes.excluded_domains), "audio")
	assert_false(spy.captured[1].changes.has("telemetry_enabled"),
		"telemetry has its own switch now; applying tool domains must not rewrite it")
	assert_eq(str(spy.captured[2].changes.allow_hosts), "10.0.0.5")
	dock.free()


func test_developer_mode_switches_mcp_logging() -> void:
	## The MCP log has no switch of its own: Developer mode shows it and
	## turns request logging (and its console echo) on or off.
	_dock._build_ui()
	var seen: Array = []
	var record := func(enabled: bool) -> void: seen.append(enabled)
	_dock.mcp_logging_changed.connect(record)
	var es := EditorInterface.get_editor_settings()
	var had := es.has_setting(McpDockScript.DEV_MODE_SETTING)
	var prev: Variant = es.get_setting(McpDockScript.DEV_MODE_SETTING) if had else null
	_dock._on_dev_mode_toggled(true)
	var on_logging := McpSettings.mcp_logging_enabled()
	_dock._on_dev_mode_toggled(false)
	var off_logging := McpSettings.mcp_logging_enabled()
	_dock.mcp_logging_changed.disconnect(record)
	if had:
		es.set_setting(McpDockScript.DEV_MODE_SETTING, prev)
	else:
		es.erase(McpDockScript.DEV_MODE_SETTING)
	assert_eq(seen, [true, false])
	assert_true(on_logging and not off_logging, "logging follows Developer mode")


func test_root_routes_dock_log_toggle_to_dispatcher_only() -> void:
	## #626: the root must route the Dock intent to `dispatcher.mcp_logging`,
	## which gates [recv]/[send] lines. Lifecycle and connection lines keep
	## echoing: self-update and support logs read "MCP | plugin loaded".
	var dock := McpDockScript.new()
	var buffer := McpLogBuffer.new()
	var plugin := GodotAiPlugin.new()
	plugin._log_buffer = buffer
	plugin._dispatcher = McpDispatcher.new(buffer)
	dock.mcp_logging_changed.connect(plugin._on_dock_mcp_logging_changed)
	dock._on_log_logging_enabled_changed(false)
	assert_eq(buffer.enabled, true, "lifecycle lines keep reaching the Output panel")
	assert_eq(plugin._dispatcher.mcp_logging, false,
		"toggle off must also gate dispatcher [recv]/[send] logging")
	var prev_echo: bool = McpLogBuffer.console_echo
	McpLogBuffer.console_echo = false
	buffer.log("[event] readiness -> importing")
	McpLogBuffer.console_echo = prev_echo
	assert_eq(buffer.total_logged(), 1,
		"ring must keep recording while console echo is muted")
	dock._on_log_logging_enabled_changed(true)
	assert_eq(buffer.enabled, true)
	assert_eq(plugin._dispatcher.mcp_logging, true,
		"toggle on must restore dispatcher [recv]/[send] logging")
	dock.free()
	plugin.free()


func test_configure_phase_labels_the_package_build_instead_of_hanging_silent() -> void:
	## #851: Configure now pre-builds the pinned uv environment so the first
	## CLIENT spawn is warm. That build can run for tens of seconds on a cold
	## cache, and a motionless "Configuring…" reads as a hang — so the worker
	## reports a phase and the poll promotes the label.
	_dock._build_ui()
	var any_id := _first_client_id()
	if any_id.is_empty():
		skip("No clients registered")
		return
	_dock.present_client_work_snapshot({
		"busy_actions": [any_id],
		"action_names": {any_id: "configure"},
		"action_phases": {},
	})
	var btn := _dock._client_rows[any_id]["configure_btn"] as Button
	assert_contains(btn.text, "Configuring", "label must not move before the warm starts")
	_dock.present_client_work_snapshot({
		"busy_actions": [any_id],
		"action_names": {any_id: "configure"},
		"action_phases": {any_id: "prewarm"},
	})
	assert_eq(btn.text, "Installing…", "a cold package build must be labelled, not silent")
	_dock.present_client_work_snapshot({"busy_actions": []})
	assert_false(btn.text.contains("Installing"), "cleared owner state must restore the row")


func test_finished_but_unjoined_worker_still_blocks_an_overlapping_action() -> void:
	## is_alive() may flip false between frames. The slot itself, not liveness,
	## remains the authority until _poll_actions joins and inspects the payload.
	Engine.remove_meta(ClientJobOwnerScript.MUTATION_UNPROVEN_META)
	var owner := ClientJobOwnerScript.new()
	owner._accepting_work = true
	var finished := Thread.new()
	finished.start(func() -> Dictionary:
		return {
			"client_id": "claude_code",
			"action": "configure",
			"result": {"status": "error", "termination_failed": true},
			"prewarm": {},
		}
	)
	while finished.is_alive():
		OS.delay_msec(1)
	owner._action_threads["claude_code"] = finished
	owner._action_names["claude_code"] = "configure"
	var overlapping := owner._start_action("claude_code", "remove", "")
	assert_false(bool(overlapping.get("ok", true)),
		"a finished-but-unjoined slot must reject a second mutation")
	assert_true(owner._action_threads.has("claude_code"))
	owner._poll_actions()
	assert_false(owner._action_threads.has("claude_code"),
		"polling may release the slot after it records the payload")
	owner.free()
	Engine.remove_meta(ClientJobOwnerScript.MUTATION_UNPROVEN_META)


func test_prewarm_phase_widens_the_client_action_watchdog() -> void:
	## Regression (#894 CodeRabbit): the action watchdog abandons a worker after
	## ACTION_TIMEOUT_MSEC, sized above the complete CLI registry call. The
	## Configure pre-warm can legitimately run far longer while uv builds the
	## pinned environment — so a cold build would trip the watchdog, re-enable
	## the row, discard the worker's completion, and report a false Configure
	## timeout for exactly the slow cold start the pre-warm exists to absorb.
	var owner := ClientJobOwnerScript.new()

	assert_eq(
		owner._action_budget("claude_code"),
		ClientJobOwnerScript.ACTION_TIMEOUT_MSEC,
		"a plain config write keeps the short registry budget"
	)

	owner._set_action_phase("claude_code", "prewarm")
	var warmed := owner._action_budget("claude_code")
	assert_true(
		warmed >= McpClientConfigurator.PREWARM_TIMEOUT_MS,
		"the watchdog must outlast the pre-warm's own ceiling, not fire mid-build"
	)
	assert_true(
		warmed > ClientJobOwnerScript.ACTION_TIMEOUT_MSEC,
		"the prewarm phase must widen the budget"
	)

	## A cleared phase must fall back to the short budget, or one slow Configure
	## would leave the row's next action effectively unwatched.
	owner._clear_action_phase("claude_code")
	assert_eq(
		owner._action_budget("claude_code"),
		ClientJobOwnerScript.ACTION_TIMEOUT_MSEC,
		"a cleared phase must restore the short budget"
	)
	owner.free()


func test_configure_phase_is_ignored_for_an_unknown_row() -> void:
	## A row can be rebuilt (status refresh) while its worker is still in
	## flight; the poll must not fault on the vanished row.
	var dock := McpDockScript.new()
	dock.present_client_work_snapshot({
		"busy_actions": ["ghost"],
		"action_names": {"ghost": "configure"},
		"action_phases": {"ghost": "prewarm"},
	})
	assert_true(true, "phase handling must tolerate a missing row")
	dock.free()


func test_log_viewer_snapshot_recovers_from_buffer_clear() -> void:
	## Regression: McpLogBuffer.clear() resets the monotonic
	## `total_logged()` counter to 0, flipping the sequence backward. The
	## viewer must detect that flip and clear its display — without the
	## reset marker, the view would retain the stale pre-clear presentation.
	var buffer := McpLogBuffer.new()
	buffer.log("before clear 1")
	buffer.log("before clear 2")
	var panel := LogViewerScript.new()
	panel.setup()
	var dock := McpDockScript.new()
	dock._log_viewer = panel
	var plugin := GodotAiPlugin.new()
	plugin._dock = dock
	plugin._log_buffer = buffer
	plugin._on_dock_log_snapshot_requested(panel.sequence())
	## Display contract: at least the two pre-clear lines are visible. Use
	## get_parsed_text() because RichTextLabel.text reflects BBCode source,
	## not what add_text() renders.
	assert_contains(panel._log_display.get_parsed_text(), "before clear 1",
		"precondition: pre-clear lines must paint into the display")
	assert_contains(panel._log_display.get_parsed_text(), "before clear 2")
	assert_eq(panel._last_log_seq, 2,
		"precondition: cursor must track the root's sequence snapshot")

	## The bug: buffer is cleared while the panel is still showing the
	## pre-clear lines. The root marks the backward sequence as a reset so the
	## copied presentation cannot stay stale.
	buffer.clear()
	plugin._on_dock_log_snapshot_requested(panel.sequence())
	assert_eq(panel._log_display.get_parsed_text(), "",
		"display must clear when total_logged() drops below _last_log_seq")
	assert_eq(panel._last_log_seq, 0,
		"cursor must reset to 0 so subsequent snapshots paint from a clean slate")

	## After the recovery branch, new lines must paint normally — i.e. the
	## next round of appends through the same panel doesn't lose lines or
	## duplicate them.
	buffer.log("after clear 1")
	buffer.log("after clear 2")
	plugin._on_dock_log_snapshot_requested(panel.sequence())
	assert_contains(panel._log_display.get_parsed_text(), "after clear 1")
	assert_contains(panel._log_display.get_parsed_text(), "after clear 2")
	assert_false(panel._log_display.get_parsed_text().contains("before clear"),
		"pre-clear lines must not reappear after the recovery + re-paint")
	assert_eq(panel._last_log_seq, 2)
	plugin._dock = null
	dock._log_viewer = null
	plugin.free()
	dock.free()
	panel.free()


func test_log_viewer_snapshot_keeps_painting_after_buffer_caps_at_max_lines() -> void:
	## Regression: McpLogBuffer caps `_lines` at MAX_LINES (500) by slicing.
	## Once full, subsequent log() calls keep `_lines.size()` constant. The
	## previous viewer tracked `total_count()` as its cursor — so once the
	## buffer hit the cap, `count == _last_log_count` returned early on
	## every tick and new lines never reached the display. After ~500 MCP
	## events the dev-mode log just appeared to stop, with no error and no
	## indication that anything had filled. The fix tracks the buffer's
	## monotonic `total_logged()` instead, which keeps incrementing past
	## MAX_LINES.
	var buffer := McpLogBuffer.new()
	var cap: int = McpLogBuffer.MAX_LINES
	for i in range(cap):
		buffer.log("filler %d" % i)
	var panel := LogViewerScript.new()
	panel.setup()
	var dock := McpDockScript.new()
	dock._log_viewer = panel
	var plugin := GodotAiPlugin.new()
	plugin._dock = dock
	plugin._log_buffer = buffer
	plugin._on_dock_log_snapshot_requested(panel.sequence())
	assert_eq(buffer.total_count(), cap,
		"precondition: buffer must be at capacity after %d logs" % cap)
	assert_eq(buffer.total_logged(), cap,
		"precondition: total_logged() should equal cap on first fill")
	assert_eq(panel._last_log_seq, cap,
		"precondition: viewer cursor tracks total_logged() after the priming tick")

	## At-cap append: total_count stays pinned at cap, but total_logged advances
	## to cap+1. Before the fix the viewer's `count == _last_log_count` early-
	## return swallowed this line silently.
	buffer.log("at-cap canary")
	plugin._on_dock_log_snapshot_requested(panel.sequence())
	assert_eq(buffer.total_count(), cap, "buffer size stays pinned at cap")
	assert_eq(buffer.total_logged(), cap + 1, "monotonic counter advances past cap")
	assert_contains(panel._log_display.get_parsed_text(), "at-cap canary",
		"new line after the buffer capped must reach the display")
	assert_eq(panel._last_log_seq, cap + 1,
		"viewer cursor must advance with the monotonic counter, not the bounded size")
	plugin._dock = null
	dock._log_viewer = null
	plugin.free()
	dock.free()
	panel.free()


# --- Dev-section primary + stop buttons ---------------------------------

func test_uv_version_display_hides_trailing_build_metadata() -> void:
	var full_version := "uv-tool-uvx 0.5.9 (0652800cb 2024-12-13)"
	assert_eq(
		McpDockScript._compact_uv_version_text(full_version),
		"0.5.9",
		"Setup's uv row should hide trailing build metadata from the visible value",
	)
	## B7: the row's key already says "uv"; "uv  uvx 0.13.7" named two tools.
	assert_eq(McpDockScript._compact_uv_version_text("uvx 0.13.7 (abc 2026-01-01)"), "0.13.7")
	assert_eq(McpDockScript._compact_uv_version_text("uvx 0.5.9"), "0.5.9")
	assert_eq(McpDockScript._compact_uv_version_text("0.5.9"), "0.5.9")
	assert_eq(McpDockScript._compact_uv_version_text("something unexpected"), "something unexpected",
		"an unrecognised probe line is shown as is rather than trimmed to its last word")

	var row: HBoxContainer = _dock._make_status_row(
		"uv",
		McpDockScript._compact_uv_version_text(full_version),
		McpDockScript.Palette.ROLE_OK,
		full_version
	)
	var value := row.get_child(1) as Label
	assert_eq(value.text, "0.5.9",
		"Visible uv row value should stay compact")
	assert_eq(value.tooltip_text, full_version,
		"Full uv version details should remain available as tooltip text")
	row.free()


func test_dev_buttons_rendered_in_dev_checkout() -> void:
	## Dev checkout's Setup section gets the primary managed-server
	## button + the small "✕" stop affordance side-by-side. In a non-dev
	## checkout (release install) the branch isn't entered and neither
	## button appears; we skip rather than fake the env.
	if not McpClientConfigurator.is_dev_checkout():
		skip("only meaningful in dev checkout")
		return
	_dock._build_ui()
	_dock._refresh_setup_status()
	assert_true(_dock._dev_primary_btn != null,
		"Dev checkout must render the primary button in the Setup section")
	assert_true(_dock._dev_stop_btn != null,
		"Dev checkout must render the stop button alongside the primary")
	assert_eq(_dock._dev_stop_btn.text, "✕",
		"Stop button uses the compact ✕ glyph")


func test_dev_buttons_visibility_follows_dev_mode_toggle() -> void:
	## Buttons live inside `_setup_section`, whose visibility is driven by
	## `_apply_dev_mode_visibility`. With Developer mode off in a dev
	## checkout the section hides — taking both buttons with it.
	if not McpClientConfigurator.is_dev_checkout():
		skip("only meaningful in dev checkout")
		return
	_dock._build_ui()
	_dock._dev_mode_toggle.button_pressed = true
	_dock._apply_dev_mode_visibility()
	_dock._refresh_setup_status()
	assert_true(_dock._setup_section.visible,
		"precondition: dev toggle on must show the Setup section")
	assert_true(_dock._dev_primary_btn != null,
		"Primary button must be in the Setup section when dev toggle is on")
	assert_true(_dock._dev_stop_btn != null,
		"Stop button must be in the Setup section when dev toggle is on")

	_dock._dev_mode_toggle.button_pressed = false
	_dock._apply_dev_mode_visibility()
	assert_false(_dock._setup_section.visible,
		"dev toggle off must hide the Setup section, hiding both dev buttons")


func test_setup_section_should_show_truth_table() -> void:
	## #744: the Install-uv Setup section must not appear while the server
	## launch is still settling — only dev mode, or uv missing once the
	## launch outcome is known, shows it.
	assert_true(McpDockScript._setup_section_should_show(true, false, false),
		"Dev toggle alone must show the Setup section")
	assert_true(McpDockScript._setup_section_should_show(true, true, true),
		"Dev toggle must win even mid-launch")
	assert_true(McpDockScript._setup_section_should_show(false, true, false),
		"uv missing after the launch settled must show the section")
	assert_false(McpDockScript._setup_section_should_show(false, true, true),
		"uv missing mid-launch must NOT show the section (#744)")
	assert_false(McpDockScript._setup_section_should_show(false, false, false),
		"dev off + uv present must hide the section")


func test_server_launch_pending_tracks_state_connection_and_grace() -> void:
	_dock._last_connected = false
	_dock._startup_grace_until_msec = Time.get_ticks_msec() + 10_000

	_dock.present_lifecycle_snapshot({"state": McpServerState.SPAWNING})
	assert_true(_dock._server_launch_pending(),
		"Spawning inside the grace window is a pending launch")

	_dock.present_lifecycle_snapshot({"state": McpServerState.UNINITIALIZED})
	assert_true(_dock._server_launch_pending(),
		"Uninitialized inside the grace window is a pending launch")

	_dock.present_lifecycle_snapshot({"state": McpServerState.CRASHED})
	assert_false(_dock._server_launch_pending(),
		"A terminal diagnosis settles the launch even inside grace")

	_dock.present_lifecycle_snapshot({"state": McpServerState.NO_COMMAND})
	assert_false(_dock._server_launch_pending(),
		"NO_COMMAND settles the launch — that's exactly when Install uv helps")

	_dock.present_lifecycle_snapshot({"state": McpServerState.SPAWNING})
	_dock._last_connected = true
	assert_false(_dock._server_launch_pending(),
		"A committed connection settles the launch")

	_dock._last_connected = false
	_dock._startup_grace_until_msec = Time.get_ticks_msec() - 1
	assert_false(_dock._server_launch_pending(),
		"Grace expiry settles the launch (the status row shows Disconnected)")

	## Reset shared-suite state so later tests see the defaults.
	_dock._startup_grace_until_msec = 0
	_dock.present_lifecycle_snapshot({})


## Mirrors `_seed_server_row` / `_cleanup_server_row`: stand up just enough
## of the dock for the per-frame button helpers to run without a full
## `_build_ui` pass.
func _seed_dev_buttons(
	managed := false, external := false, normal_start_released := true
) -> void:
	_dock.present_lifecycle_snapshot({
		"server_pid": 4242 if managed else -1,
		"ready_kind": "adopted" if external else ("owned" if managed else ""),
		"state": McpServerState.READY if (managed or external) else McpServerState.STOPPED,
		"normal_start_released": normal_start_released,
	})
	_dock._dev_primary_btn = Button.new()
	_dock._dev_stop_btn = Button.new()


func _cleanup_dev_buttons() -> void:
	_dock._dev_primary_btn.free()
	_dock._dev_primary_btn = null
	_dock._dev_stop_btn.free()
	_dock._dev_stop_btn = null
	_dock.present_lifecycle_snapshot({})


func test_primary_btn_dispatches_to_force_restart_or_start() -> void:
	var recorder := _IntentRecorder.new()
	_dock.dev_server_action_requested.connect(recorder.on_dev_server_action)
	_seed_dev_buttons(true, false)

	_dock._on_dev_primary_pressed()
	var calls: int = recorder.primary_calls

	_cleanup_dev_buttons()
	assert_eq(calls, 1,
		"Click must request managed start/restart exactly once")


func test_stop_btn_dispatches_to_stop_managed_server() -> void:
	var recorder := _IntentRecorder.new()
	_dock.dev_server_action_requested.connect(recorder.on_dev_server_action)
	_seed_dev_buttons(true, false)

	_dock._on_dev_stop_pressed()
	var calls: int = recorder.stop_calls

	_cleanup_dev_buttons()
	assert_eq(calls, 1, "Stop click must request managed stop exactly once")


func test_primary_btn_label_when_nothing_running() -> void:
	## Per-frame refresh must reflect the live plugin state. With nothing
	## running, the primary button is enabled (a click spawns fresh) and
	## reads "Start Managed Server".
	_seed_dev_buttons()

	_dock._update_dev_section_buttons()
	var primary_text: String = _dock._dev_primary_btn.text
	var primary_disabled: bool = _dock._dev_primary_btn.disabled
	var stop_disabled: bool = _dock._dev_stop_btn.disabled

	_cleanup_dev_buttons()
	assert_eq(primary_text, "Start Managed Server")
	assert_false(primary_disabled,
		"Primary stays enabled even with nothing running — click spawns fresh")
	assert_true(stop_disabled,
		"Stop has no target when nothing's running — must be disabled")


func test_primary_btn_label_when_managed_running() -> void:
	_seed_dev_buttons(true, false)

	_dock._update_dev_section_buttons()
	var primary_text: String = _dock._dev_primary_btn.text
	var primary_disabled: bool = _dock._dev_primary_btn.disabled
	var stop_disabled: bool = _dock._dev_stop_btn.disabled

	_cleanup_dev_buttons()
	assert_eq(primary_text, "Restart Managed Server",
		"Managed running means click will kill+respawn — label says Restart")
	assert_false(stop_disabled,
		"Stop is enabled only because the lifecycle owns an exact process grant")


func test_primary_btn_disables_for_external_server() -> void:
	_seed_dev_buttons(false, true)

	_dock._update_dev_section_buttons()
	var primary_text: String = _dock._dev_primary_btn.text
	var primary_disabled: bool = _dock._dev_primary_btn.disabled
	var stop_disabled: bool = _dock._dev_stop_btn.disabled

	_cleanup_dev_buttons()
	assert_eq(primary_text, "External Server Running")
	assert_true(primary_disabled,
		"An adopted external server must remain the launcher's responsibility")
	assert_true(stop_disabled,
		"The plugin has no process authority for an external server")


func test_pending_migration_disables_dev_start_but_keeps_owned_stop() -> void:
	_seed_dev_buttons(true, false, false)

	_dock._update_dev_section_buttons()
	var primary_text: String = _dock._dev_primary_btn.text
	var primary_disabled: bool = _dock._dev_primary_btn.disabled
	var stop_disabled: bool = _dock._dev_stop_btn.disabled

	_cleanup_dev_buttons()
	assert_eq(primary_text, "Server Start Blocked")
	assert_true(primary_disabled,
		"Pending post-update M6 must disable every server-start control")
	assert_false(stop_disabled,
		"The exact owned server can still be stopped while M6 is pending")


func test_primary_btn_shows_restarting_state_during_dispatch() -> void:
	## The flag is set before dispatch and cleared after the lifecycle has had
	## a bounded repaint window.
	_seed_dev_buttons(true, false)
	_dock._dev_primary_btn.text = "Restart Managed Server"

	_dock._server_restart_in_progress = true
	_dock._update_dev_section_buttons()
	var mid_text: String = _dock._dev_primary_btn.text
	var mid_disabled: bool = _dock._dev_primary_btn.disabled
	var stop_disabled_during: bool = _dock._dev_stop_btn.disabled

	_dock._server_restart_in_progress = false
	_dock._update_dev_section_buttons()
	var post_text: String = _dock._dev_primary_btn.text
	var post_disabled: bool = _dock._dev_primary_btn.disabled

	_cleanup_dev_buttons()
	assert_contains(mid_text, "Restarting",
		"In-flight click must replace label with Restarting…")
	assert_true(mid_disabled, "In-flight click must disable the primary button")
	assert_true(stop_disabled_during,
		"Stop must also disable while a restart is in flight")
	assert_eq(post_text, "Restart Managed Server",
		"Once the flag clears, primary label reverts")
	assert_false(post_disabled,
		"Cleared flag with managed server still up must re-enable the primary")


func test_tool_catalog_is_excludable_domain_filters_unknown_names() -> void:
	## The startup path (ClientConfigurator.excluded_domains) drops names
	## McpToolCatalog doesn't know so a stale setting can't reach the
	## server's --exclude-domains, whose parse_exclude_list hard-fails.
	assert_true(McpToolCatalog.is_excludable_domain("audio"),
		"a real domain must be excludable")
	assert_true(McpToolCatalog.is_excludable_domain("tileset"),
		"a recently-added domain must be excludable")
	assert_false(McpToolCatalog.is_excludable_domain("session"),
		"session is core-only and never excludable")
	assert_false(McpToolCatalog.is_excludable_domain("bogus_removed_domain"),
		"a name no longer in the catalog must be rejected")
	assert_false(McpToolCatalog.is_excludable_domain(""),
		"empty is not a domain")


func test_server_ownership_tag_distinguishes_backend_flavor() -> void:
	## #838/#816 step 11: the server line names which backend flavor the
	## editor is riding. Display only — external adoption clears PID
	## authority, so this text is never kill proof (#669).
	assert_eq(McpDockScript._server_ownership_tag(McpServerState.READY, 12345), "plugin-managed backend")
	assert_eq(McpDockScript._server_ownership_tag(McpServerState.READY, -1), "externally adopted backend")
	assert_eq(McpDockScript._server_ownership_tag(McpServerState.UNINITIALIZED, 12345), "",
		"no tag before the lifecycle reaches READY")
	assert_eq(McpDockScript._server_ownership_tag(McpServerState.CRASHED, -1), "",
		"terminal diagnoses keep the plain ports label")


func test_client_transport_tag_tracks_descriptor_shape() -> void:
	## #838: the row tag must always agree with what Configure writes, so it
	## derives from descriptor command_shape — attach for every advertised client.
	assert_eq(McpDockScript._client_transport_tag("cursor"), "attach")
	assert_eq(McpDockScript._client_transport_tag("claude_code"), "attach", "CLI clients register attach too")
	assert_eq(McpDockScript._client_transport_tag("hermes"), "attach", "YAML clients included")
	assert_eq(McpDockScript._client_transport_tag("codex"), "attach",
		"TOML COMMAND_ARRAY clients tag attach too")
	assert_eq(McpDockScript._client_transport_tag("__missing_client__"), "")


func test_windows_ipv6_only_allow_hosts_cannot_apply() -> void:
	if OS.get_name() != "Windows":
		skip("Windows-only bind restriction")
		return
	_dock._build_ui()
	var spy := _SettingsApplySpy.new()
	_dock.settings_apply_requested.connect(spy.on_apply)
	_dock._allow_hosts_edit.text = "fd00::/8"
	_dock._refresh_allow_hosts_ui_state()
	assert_true(_dock._allow_hosts_apply_btn.disabled)
	assert_true(_dock._allow_hosts_hint.visible)
	assert_true(_dock._allow_hosts_hint.text.contains("IPv6-only"))
	_dock._on_allow_hosts_apply()
	assert_true(spy.captured.is_empty(), "unsupported remote access must not save or restart")


func test_unsupported_remote_access_heading_does_not_claim_server_exited() -> void:
	var dock := McpDockScript.new()
	dock._build_ui()
	var manager := McpServerLifecycleManager.new()
	manager.configure({"automatic_effects": false})
	manager._block_without_effect("unsupported_remote_access", "Use an IPv4 allowlist or disable remote access.")
	dock.present_lifecycle_snapshot(manager.get_status_dict())
	dock.present_transport_snapshot({"connected": true, "status": {"phase": "connected"}})
	dock._update_status()
	assert_eq(manager.get_status_dict().state, McpServerState.UNSUPPORTED_CONFIG)
	assert_true(dock._server_blocks_client_health())
	assert_true(dock._crash_panel.visible)
	assert_eq(dock._crash_output.get_parsed_text(), "Use an IPv4 allowlist or disable remote access.")
	assert_false(dock._port_picker_panel.visible)
	assert_false(dock._crash_restart_btn.visible)
	assert_true(dock._crash_reload_btn.visible)
	assert_eq(dock._status_label.text, "Unsupported remote access configuration")
	assert_eq(dock._status_icon.color, McpDockScript.Palette.error)
	dock.free()


func test_endpoint_loss_status_distinguishes_pending_exhausted_and_connected() -> void:
	var dock := McpDockScript.new()
	dock._build_ui()
	dock._startup_grace_until_msec = 0
	dock._post_update_server_pending = false
	var manager := McpServerLifecycleManager.new()
	manager.configure({"automatic_effects": false})
	manager.start_server()
	manager._episode["state"] = McpServerLifecycleManager.READY
	manager._endpoint_recovery_attempts = McpServerLifecycleManager.ENDPOINT_RECOVERY_DELAYS_SECONDS.size() - 1
	manager.snapshot_changed.connect(dock.present_lifecycle_snapshot)
	dock.present_transport_snapshot({"connected": false, "status": {"phase": "blocked"}})
	manager.transport_lost("Only the editor socket closed.")
	dock._update_status()
	assert_eq(dock._status_label.text, "Connection lost; reconnecting…")
	assert_eq(dock._status_icon.color, McpDockScript.Palette.warning)
	assert_contains(dock._crash_output.get_parsed_text(), "Only the editor socket closed.")
	assert_true(manager.recover_lost_endpoint(int(manager.get_status_dict().episode_id)))
	manager._episode["state"] = McpServerLifecycleManager.READY
	manager.transport_lost("Only the editor socket closed again.")
	dock._update_status()
	assert_eq(dock._status_label.text, "Connection lost; watching for the server…")
	assert_eq(dock._status_icon.color, McpDockScript.Palette.error)
	assert_contains(dock._crash_output.get_parsed_text(), "gave up after 5 attempts")
	dock.present_lifecycle_snapshot({"state": McpServerState.READY})
	dock.present_transport_snapshot({"connected": true, "status": {"phase": "connected"}})
	dock._update_status()
	assert_eq(dock._status_label.text, "Server connected")
	assert_eq(dock._status_icon.color, McpDockScript.Palette.ok)
	assert_false(dock._crash_panel.visible)
	dock.free()


func test_unproven_occupant_status_distinguishes_pending_and_final_block() -> void:
	## An occupant nobody identified is re-probed for a while: the dock shows
	## that wait in amber with the probed cause in the panel, and only the
	## spent budget turns the port conflict red.
	var dock := McpDockScript.new()
	dock._build_ui()
	dock._startup_grace_until_msec = 0
	dock._post_update_server_pending = false
	var manager := McpServerLifecycleManager.new()
	manager.configure({"automatic_effects": false, "http_port": 8000, "ws_port": 9500})
	manager.start_server()
	manager.snapshot_changed.connect(dock.present_lifecycle_snapshot)
	dock.present_transport_snapshot({"connected": false, "status": {"phase": "blocked"}})
	var unproven := {
		"outcome": "blocked", "reason": "occupied", "message": "peer slow", "transient": true,
		"target": {"instance_id": "", "version": "", "port": 8000, "replaceable": false},
	}
	assert_true(manager.complete_effect(manager.episode_snapshot().id, McpServerLifecycleManager.PROBE, unproven))
	dock._update_status()
	assert_eq(dock._status_label.text, "Port 8000 held by another process; re-probing…")
	assert_eq(dock._status_icon.color, McpDockScript.Palette.warning)
	assert_contains(dock._crash_output.get_parsed_text(), "Re-probing in 1s (attempt 1 of 5)")
	assert_false(dock._crash_restart_btn.visible, "an unproven occupant is never offered Replace")
	manager._endpoint_recovery_attempts = McpServerLifecycleManager.ENDPOINT_RECOVERY_DELAYS_SECONDS.size()
	assert_true(manager.recover_lost_endpoint(int(manager.get_status_dict().episode_id)))
	assert_true(manager.complete_effect(manager.episode_snapshot().id, McpServerLifecycleManager.PROBE, unproven))
	dock._update_status()
	assert_eq(dock._status_label.text, "Port 8000 held by another process; watching…")
	assert_eq(dock._status_icon.color, McpDockScript.Palette.error)
	assert_contains(dock._crash_output.get_parsed_text(), "gave up after 5 attempts")
	dock.free()


func test_unknown_port_discovery_status_distinguishes_pending_and_final_block() -> void:
	## Windows port discovery failure joins the same re-probe budget: show
	## "; re-probing…" in amber while recovery is pending, and drop the suffix
	## in red once the five attempts are spent.
	var dock := McpDockScript.new()
	dock._build_ui()
	dock._startup_grace_until_msec = 0
	dock._post_update_server_pending = false
	var manager := McpServerLifecycleManager.new()
	manager.configure({"automatic_effects": false, "http_port": 8000, "ws_port": 9500})
	manager.start_server()
	manager.snapshot_changed.connect(dock.present_lifecycle_snapshot)
	dock.present_transport_snapshot({"connected": false, "status": {"phase": "blocked"}})
	var unknown := {
		"outcome": "blocked",
		"reason": "port_occupancy_unknown",
		"message": "Windows could not query listening ports; retry when port discovery is available.",
		"transient": true,
		"target": {"instance_id": "", "version": "", "port": 8000, "replaceable": false},
	}
	assert_true(manager.complete_effect(manager.episode_snapshot().id, McpServerLifecycleManager.PROBE, unknown))
	dock._update_status()
	assert_eq(dock._status_label.text, "Windows port discovery unavailable; re-probing…")
	assert_eq(dock._status_icon.color, McpDockScript.Palette.warning)
	assert_contains(dock._crash_output.get_parsed_text(), "Re-probing in 1s (attempt 1 of 5)")
	manager._endpoint_recovery_attempts = McpServerLifecycleManager.ENDPOINT_RECOVERY_DELAYS_SECONDS.size()
	assert_true(manager.recover_lost_endpoint(int(manager.get_status_dict().episode_id)))
	assert_true(manager.complete_effect(manager.episode_snapshot().id, McpServerLifecycleManager.PROBE, unknown))
	dock._update_status()
	assert_eq(dock._status_label.text, "Windows port discovery unavailable; watching…")
	assert_eq(dock._status_icon.color, McpDockScript.Palette.error)
	assert_contains(dock._crash_output.get_parsed_text(), "gave up after 5 attempts")
	dock.free()


func test_observed_process_exit_retains_elapsed_diagnostic() -> void:
	var dock := McpDockScript.new()
	dock._build_ui()
	dock.present_lifecycle_snapshot({
		"state": McpServerState.CRASHED, "reason": "launch_gone", "exit_ms": 1234,
		"message": "The server process exited.",
	})
	dock._update_status()
	assert_eq(dock._status_label.text, "Server exited after 1.2s")
	assert_eq(dock._status_icon.color, McpDockScript.Palette.error)
	assert_eq(dock._crash_output.get_parsed_text(), "The server process exited.")
	dock.free()


func test_unknown_port_discovery_keeps_picker_values_and_explains_failure() -> void:
	if OS.get_name() != "Windows":
		skip("Windows occupancy query failure")
		return
	var panel := PortPickerPanelScript.new()
	panel.setup()
	panel.port_in_use_probe = func(_port: int) -> bool: return true
	var http := McpClientConfigurator.http_port()
	var ws := McpClientConfigurator.ws_port()
	panel.seed_suggested_ports(http, {"known": false, "listeners": {}})
	assert_eq(int(panel._spinbox.value), http)
	assert_eq(int(panel._ws_spinbox.value), ws)
	assert_contains(panel._spinbox.tooltip_text, "unavailable")
	assert_contains(panel._ws_spinbox.tooltip_text, "unavailable")
	panel.free()


func test_unknown_port_discovery_names_the_failure_in_status_and_panel() -> void:
	var dock := McpDockScript.new()
	dock._build_ui()
	dock.present_lifecycle_snapshot({
		"state": McpServerState.FOREIGN_PORT,
		"episode_reason": "port_occupancy_unknown",
		"message": "Windows could not query listening ports; retry when port discovery is available.",
	})
	dock._update_status()
	assert_eq(dock._status_label.text, "Windows port discovery unavailable")
	assert_true(dock._port_picker_panel.visible)
	assert_contains(dock._crash_output.get_parsed_text(), "Windows could not query listening ports")
	assert_false(dock._crash_output.get_parsed_text().contains("occupied by another process"))
	dock.free()


func test_packaged_client_record_hint_names_the_hidden_record_in_status_and_panel() -> void:
	## #1279: an MSIX-packaged AI client's private copy of the record.
	var message := (
		"Port 8000 is occupied by another process. A packaged (MSIX) AI client, "
		+ "Claude_pzs8sxrjxfjjc, keeps a private copy of the Godot AI capability record in "
		+ "C:\\Users\\u\\AppData\\Local\\Packages\\Claude_pzs8sxrjxfjjc\\LocalCache\\Local\\godot-ai, "
		+ "which an editor started outside that package cannot see."
	)
	var dock := McpDockScript.new()
	dock._build_ui()
	dock.present_lifecycle_snapshot({
		"state": McpServerState.FOREIGN_PORT,
		"episode_reason": "occupied",
		"conflict_port": 8000,
		"blocked_hint": McpServerLifecycleManager.PACKAGED_CLIENT_RECORD_HINT,
		"message": message,
	})
	dock._update_status()
	assert_eq(dock._status_label.text, "Port 8000 held (packaged client?)")
	assert_contains(dock._crash_output.get_parsed_text(), "Claude_pzs8sxrjxfjjc")
	assert_true(dock._port_picker_panel.visible, "moving the port remains an option")
	## Any other hint keeps the generic heading.
	dock.present_lifecycle_snapshot({
		"state": McpServerState.FOREIGN_PORT,
		"episode_reason": "occupied",
		"conflict_port": 8000,
		"blocked_hint": McpServerLifecycleManager.STALE_PRE_V4_HINT,
		"message": "",
	})
	dock._update_status()
	assert_eq(dock._status_label.text, "Port 8000 held by another process")
	dock.free()


func test_post_update_worker_receives_its_own_previous_policy_snapshot() -> void:
	var owner := _RepinRecordingOwner.new()
	var previous := {"known": true, "cutoff": "2025-01-02T03:04:05Z"}
	var started := owner.begin_post_update_repin("4.0.0", McpClientConfigurator.get_plugin_version(), false, previous)
	assert_true(bool(started.get("ok", false)))
	previous.cutoff = "changed-after-start"
	while owner._post_update_thread != null and owner._post_update_thread.is_alive():
		OS.delay_msec(1)
	owner._poll_post_update_repin()
	assert_eq(owner.previous_policies, [{"known": true, "cutoff": "2025-01-02T03:04:05Z"}])
	owner.free()

# --- B8: colors come from the editor theme, and state is never color alone ---

func _theme_with_editor_colors(colors: Dictionary) -> Theme:
	var theme := Theme.new()
	for name in colors:
		theme.set_color(name, "Editor", colors[name])
	return theme


func test_palette_reads_the_editor_theme_and_reports_changes() -> void:
	var palette: GDScript = McpDockScript.Palette
	var light := _theme_with_editor_colors({
		"font_readonly_color": Color(0, 0, 0, 0.65),
		"success_color": Color("4b9d53"),
		"warning_color": Color("d47d03"),
		"error_color": Color("cc3838"),
		"accent_color": Color("2e80ff"),
	})
	palette.sync(light)
	assert_eq(palette.muted, Color(0, 0, 0, 0.65), "muted text follows the theme's read-only font color")
	assert_eq(palette.ok, Color("4b9d53"))
	assert_eq(palette.warning, Color("d47d03"))
	assert_eq(palette.error, Color("cc3838"))
	assert_eq(palette.accent, Color("2e80ff"))
	assert_false(palette.sync(light), "an unchanged theme reports no change, so nothing restyles")
	assert_true(palette.sync(), "returning to the editor's own theme is a change")
	assert_eq(palette.ok, EditorInterface.get_editor_theme().get_color("success_color", "Editor"))


func test_palette_keeps_a_color_the_theme_does_not_define() -> void:
	var palette: GDScript = McpDockScript.Palette
	palette.sync()
	var before: Color = palette.warning
	palette.sync(_theme_with_editor_colors({"success_color": Color("123456")}))
	assert_eq(palette.warning, before, "a theme without the color leaves the last one in place")
	assert_eq(palette.ok, Color("123456"))
	palette.sync()


func test_theme_change_retints_existing_controls() -> void:
	## The Light preset made the muted lines unreadable because their grey
	## was fixed at build time. A palette change must reach controls that
	## already exist, in the dock and inside its settings window.
	var palette: GDScript = McpDockScript.Palette
	_dock._build_ui()
	_dock._refresh_drift_banner(["claude_code"] as Array[String])
	var any_id := McpClientConfigurator.client_ids()[0]
	_dock._apply_row_status(any_id, McpClient.Status.CONFIGURED_MISMATCH)
	var window_label: Label = _dock._clients_summary_label
	var tag: Label = _dock._client_rows[any_id]["transport_tag"]
	for tinted: Control in [_dock._install_label, window_label, tag, _dock._drift_label]:
		assert_true(tinted.has_theme_color_override("font_color"), "precondition: %s is tinted" % tinted)
	assert_eq(_dock._install_label.get_theme_color("font_color"), palette.muted)

	palette.sync(_theme_with_editor_colors({
		"font_readonly_color": Color(0, 0, 0, 0.65),
		"warning_color": Color("d47d03"),
	}))
	palette.retint(_dock)
	assert_eq(_dock._install_label.get_theme_color("font_color"), Color(0, 0, 0, 0.65))
	assert_eq(window_label.get_theme_color("font_color"), Color(0, 0, 0, 0.65))
	assert_eq(tag.get_theme_color("font_color"), Color(0, 0, 0, 0.65),
		"rows inside the settings window are reached too")
	assert_eq(_dock._drift_label.get_theme_color("font_color"), Color("d47d03"))
	assert_eq(_dock._client_rows[any_id]["dot"].color, Color("d47d03"),
		"markers read the palette when they draw, so they follow without a restyle")

	palette.sync()
	palette.retint(_dock)
	assert_eq(_dock._install_label.get_theme_color("font_color"), palette.muted)


func test_tint_writes_nothing_when_the_color_is_unchanged() -> void:
	## #1121: add_theme_color_override re-sends NOTIFICATION_THEME_CHANGED on
	## every call, so a per-frame tint must not call it for the same color.
	var palette: GDScript = McpDockScript.Palette
	var label := Label.new()
	var root := EditorInterface.get_base_control().get_tree().root
	label.hide()
	root.add_child(label)
	palette.tint(label, palette.ROLE_MUTED)
	var restyles := [0]
	var count_restyle := func() -> void: restyles[0] += 1
	label.theme_changed.connect(count_restyle)
	for _i in 3:
		palette.tint(label, palette.ROLE_MUTED)
	var steady: int = restyles[0]
	palette.tint(label, palette.ROLE_ERROR)
	var after_change: int = restyles[0]
	palette.clear_tint(label)
	var cleared := not label.has_theme_color_override("font_color")
	label.theme_changed.disconnect(count_restyle)
	root.remove_child(label)
	label.free()
	assert_eq(steady, 0, "an unchanged tint must not restyle")
	assert_eq(after_change, 1, "a role change restyles once")
	assert_true(cleared, "clearing returns the control to the theme's own color")


func test_section_headers_use_the_editor_header_style() -> void:
	## A fixed 18px near-white header was smaller than body text on a scaled
	## display and invisible on Light.
	var header: Label = McpDockScript._make_header("Clients")
	assert_eq(header.theme_type_variation, &"HeaderSmall")
	assert_false(header.has_theme_color_override("font_color"), "the theme colors the header")
	assert_false(header.has_theme_font_size_override("font_size"), "the theme sizes the header")
	header.free()


func test_status_markers_pair_each_state_with_a_shape() -> void:
	## Color alone carried the state. Each client status now selects its own
	## marker shape and says what it means on hover.
	var dot_script: GDScript = McpDockScript.StatusDot
	_dock._build_ui()
	var any_id := McpClientConfigurator.client_ids()[0]
	var dot: Control = _dock._client_rows[any_id]["dot"]
	var seen := {}
	for case in [
		[McpClient.Status.CONFIGURED, dot_script.State.OK],
		[McpClient.Status.NOT_CONFIGURED, dot_script.State.NEUTRAL],
		[McpClient.Status.CONFIGURED_MISMATCH, dot_script.State.WARNING],
		[McpClient.Status.ERROR, dot_script.State.ERROR],
	]:
		_dock._apply_row_status(any_id, case[0])
		assert_eq(dot.get("state"), case[1])
		assert_false(dot.tooltip_text.is_empty(), "every state explains itself on hover")
		seen[dot.get("state")] = true
	assert_eq(seen.size(), 4, "no two statuses share a marker")
	_dock._set_row_action_in_flight(any_id, "configure")
	assert_eq(dot.get("state"), dot_script.State.PENDING, "a running action has its own marker")
	_dock._finalize_action_buttons(any_id)
	_dock._apply_row_status(any_id, McpClient.Status.NOT_CONFIGURED)


func test_headline_marker_separates_pending_from_failed() -> void:
	var dot_script: GDScript = McpDockScript.StatusDot
	var dock := McpDockScript.new()
	dock._build_ui()
	assert_eq(dock._status_icon.state, dot_script.State.PENDING, "first paint is the starting state")
	dock._startup_grace_until_msec = 0
	dock._post_update_server_pending = false
	dock.present_lifecycle_snapshot({"state": McpServerState.NO_COMMAND})
	dock._update_status()
	assert_eq(dock._status_icon.state, dot_script.State.ERROR)
	dock.present_lifecycle_snapshot({"state": McpServerState.READY})
	dock.present_transport_snapshot({"connected": true, "status": {"phase": "connected"}})
	dock._update_status()
	assert_eq(dock._status_icon.state, dot_script.State.OK)
	dock.free()


func test_replace_button_takes_its_text_color_from_the_theme() -> void:
	## It forced white text, which is unreadable on the Light theme's button.
	_dock._build_ui()
	for name in ["font_color", "font_hover_color", "font_pressed_color"]:
		assert_false(_dock._crash_restart_btn.has_theme_color_override(name), name)

# --- B4 / B5 / B6 / B7: the dock answers what the user just did ---

class _ClientActionSpy:
	var calls: Array = []
	func on_action(client_id: String, action: String) -> void:
		calls.append([client_id, action])


func test_successful_configure_says_what_to_do_next() -> void:
	## B4: the row used to grow to five lines of "(attempted to clear godot-ai
	## from user, project, local)" and never said the client must reconnect.
	_dock._build_ui()
	var row: Dictionary = _dock._client_rows["claude_code"]
	var note: Label = row["note_label"]
	assert_false(note.visible, "no note until something happened")

	_dock.present_client_action_result("claude_code", "configure", {"status": "ok"})
	assert_true(note.visible)
	assert_true(note.text.begins_with("Configured. Restart Claude Code, or run /mcp, to connect."), note.text)
	assert_contains(note.text, McpClientConfigurator.configure_sweep_note("claude_code"),
		"the cleanup Configure ran in other scopes is still disclosed (#877)")
	assert_eq((row["name_label"] as Label).text, McpClientConfigurator.client_display_name("claude_code"),
		"the client's name stays a name")
	assert_true(note.has_theme_color_override("font_color"))
	assert_eq(note.get_theme_color("font_color"), McpDockScript.Palette.ok)

	_dock._apply_row_status("claude_code", McpClient.Status.CONFIGURED)
	assert_true(note.visible, "a refresh that confirms the status leaves the advice up")
	_dock._apply_row_status("claude_code", McpClient.Status.CONFIGURED_MISMATCH)
	assert_false(note.visible, "a different status makes the note stale")
	_dock._apply_row_status("claude_code", McpClient.Status.NOT_CONFIGURED)


func test_configure_note_only_mentions_mcp_command_where_it_exists() -> void:
	var cursor_note := McpDockScript.configured_note("cursor")
	assert_eq(cursor_note, "Configured. Restart Cursor to connect.",
		"no scope cleanup and no /mcp command for a file-configured client")


func test_new_action_and_reopening_the_window_clear_the_note() -> void:
	_dock._build_ui()
	var any_id := McpClientConfigurator.client_ids()[0]
	var note: Label = _dock._client_rows[any_id]["note_label"]
	_dock.present_client_action_result(any_id, "configure", {"status": "ok"})
	assert_true(note.visible)
	_dock._set_row_action_in_flight(any_id, "configure")
	assert_false(note.visible, "a new action replaces the old outcome")
	_dock._finalize_action_buttons(any_id)
	_dock.present_client_action_result(any_id, "remove", {"status": "ok"})
	assert_false(note.visible, "Remove adds no note: the row's status says it")


func test_remove_dispatches_at_once() -> void:
	_dock._build_ui()
	var any_id := McpClientConfigurator.client_ids()[0]
	_dock._apply_row_status(any_id, McpClient.Status.CONFIGURED)
	var spy := _ClientActionSpy.new()
	_dock.client_action_requested.connect(spy.on_action)
	_dock._on_client_action_button_pressed(any_id, "remove")
	_dock.client_action_requested.disconnect(spy.on_action)
	_dock._finalize_action_buttons(any_id)
	_dock._apply_row_status(any_id, McpClient.Status.NOT_CONFIGURED)
	assert_eq(spy.calls, [[any_id, "remove"]], "Remove asks nothing first")


func test_refresh_button_shows_that_a_check_is_running() -> void:
	## B6: Refresh gave no sign that anything happened.
	_dock._build_ui()
	var button: Button = _dock._clients_refresh_btn
	_dock.present_client_work_snapshot({"refresh_state": McpClientRefreshState.IDLE})
	_dock._refresh_feedback_until_msec = 0
	_dock._update_refresh_button(1000)
	assert_eq(button.text, "Refresh")
	assert_false(button.disabled)

	_dock._refresh_feedback_until_msec = 1600
	_dock._update_refresh_button(1000)
	assert_eq(button.text, "Checking…", "a click is acknowledged even if the check is instant")
	assert_true(button.disabled)
	_dock._update_refresh_button(1700)
	assert_eq(button.text, "Refresh", "and released after the readable minimum")

	_dock.present_client_work_snapshot({"refresh_state": McpClientRefreshState.RUNNING})
	_dock._update_refresh_button(99999)
	assert_eq(button.text, "Checking…", "a running check holds it for as long as it runs")
	_dock.present_client_work_snapshot({"refresh_state": McpClientRefreshState.RUNNING_TIMED_OUT})
	_dock._update_refresh_button(99999)
	assert_false(button.disabled, "a timed-out check must not lock the button")
	_dock.present_client_work_snapshot({"refresh_state": McpClientRefreshState.IDLE})


func test_refresh_click_starts_the_feedback_window() -> void:
	_dock._build_ui()
	_dock.present_client_work_snapshot({"refresh_state": McpClientRefreshState.IDLE})
	_dock._on_refresh_clients_pressed()
	assert_eq(_dock._clients_refresh_btn.text, "Checking…")
	assert_true(_dock._refresh_feedback_until_msec > Time.get_ticks_msec() - 1)
	_dock._refresh_feedback_until_msec = 0
	_dock._update_refresh_button()
	assert_eq(_dock._clients_refresh_btn.text, "Refresh")


func test_button_flash_swaps_the_label_and_restores_it() -> void:
	## B6: Copy gave no confirmation. The swap is time-driven from _process.
	_dock._build_ui()
	var any_id := McpClientConfigurator.client_ids()[0]
	var copy_btn: Button = _dock._client_rows[any_id]["copy_btn"]
	assert_eq(copy_btn.text, "Copy")
	_dock._flash_button(copy_btn, "Copied", "Copy", 1500)
	assert_eq(copy_btn.text, "Copied")
	_dock._expire_button_flashes(Time.get_ticks_msec() + 100)
	assert_eq(copy_btn.text, "Copied", "still inside the flash")
	_dock._expire_button_flashes(Time.get_ticks_msec() + 5000)
	assert_eq(copy_btn.text, "Copy")
	assert_true(_dock._button_flashes.is_empty(), "finished flashes are dropped")


func test_server_row_shows_the_known_version_of_an_incompatible_occupant() -> void:
	## B7: the row sat on "checking live version" for the whole INCOMPATIBLE
	## state although the headline already named the occupant's version.
	_seed_server_row("")
	_dock.present_lifecycle_snapshot({
		"state": McpServerState.INCOMPATIBLE,
		"conflict_version": "4.4.2",
		"expected_version": "4.5.3",
	})
	_dock._refresh_server_version_label()
	assert_eq(_dock._setup_server_label.text, "godot-ai == 4.4.2  (expected 4.5.3)")
	assert_true(_dock._setup_server_label.has_theme_color_override("font_color"))
	assert_eq(_dock._setup_server_label.get_theme_color("font_color"), McpDockScript.Palette.error)
	_cleanup_server_row()


func test_server_row_stops_checking_once_the_start_has_failed() -> void:
	_seed_server_row("")
	_dock.present_lifecycle_snapshot({"state": McpServerState.NO_COMMAND, "expected_version": "4.5.3"})
	_dock._refresh_server_version_label()
	assert_eq(_dock._setup_server_label.text, "not running (expected godot-ai == 4.5.3)")
	_dock.present_lifecycle_snapshot({"state": McpServerState.SPAWNING, "expected_version": "4.5.3"})
	_dock._refresh_server_version_label()
	assert_eq(_dock._setup_server_label.text, "checking live version (expected godot-ai == 4.5.3)",
		"while the server is still starting, checking is the truth")
	_cleanup_server_row()


func test_rows_carry_no_transport_or_scope_tag() -> void:
	## B5: every row carried an unexplained "attach" tag. The scope caption
	## that replaced it on CLI rows ("user scope") read as a status next to a
	## gray dot, so it went too: scope is a setting, not a row state.
	_dock._build_ui()
	for client_id in ["cursor", "claude_code"]:
		var tag: Label = _dock._client_rows[client_id]["transport_tag"]
		assert_false(tag.visible, "%s shows no tag" % client_id)
	_dock._refresh_client_config_file_buttons("claude_code")
	var scoped_tag: Label = _dock._client_rows["claude_code"]["transport_tag"]
	assert_false(scoped_tag.visible, "a config-file refresh does not bring the scope caption back")

# --- B9: Tools and Settings tabs ---

func test_tool_counts_are_singular_when_there_is_one() -> void:
	assert_eq(McpDockScript.tool_count_text(1), "1 tool")
	assert_eq(McpDockScript.tool_count_text(4), "4 tools")
	assert_eq(McpDockScript.tool_count_text(0), "0 tools")


func test_domain_rows_show_names_not_ids() -> void:
	assert_eq(McpDockScript.domain_display_name("animation"), "Animation")
	assert_eq(McpDockScript.domain_display_name("input_map"), "Input Map")
	assert_eq(McpDockScript.domain_display_name("api"), "API")
	assert_eq(McpDockScript.domain_display_name("csg"), "CSG")
	assert_eq(McpDockScript.domain_display_name("ui"), "UI")
	assert_eq(McpDockScript.domain_display_name("tilemap"), "TileMap", "as Godot writes it")
	## Every catalog domain renders, and none of them as a bare lower-case id.
	_dock._build_ui()
	for entry in McpToolCatalog.DOMAINS:
		var id := String(entry["id"])
		var chk: CheckBox = _dock._tools_domain_checkboxes[id]
		var row := chk.get_parent()
		var name_label: Label = row.get_child(1)
		var count_label: Label = row.get_child(2)
		assert_eq(name_label.text, McpDockScript.domain_display_name(id))
		assert_ne(name_label.text, name_label.text.to_lower(), "%s is capitalised" % id)
		assert_eq(count_label.text, McpDockScript.tool_count_text(int(entry["count"])))
		assert_false(count_label.text == "1 tools")


func test_telemetry_switch_lives_in_settings_and_applies_at_once() -> void:
	## It sat in the Tools tab behind "Apply and Restart Server", so a privacy
	## switch could look off while still being on.
	_dock._build_ui()
	var tabs := _dock._clients_window.get_child(0) as TabContainer
	var toggle: CheckButton = _dock._telemetry_toggle
	assert_true(toggle != null)
	assert_true(tabs.get_node("Settings").is_ancestor_of(toggle), "the switch is in the Settings tab")
	assert_false(tabs.get_node("Tools").is_ancestor_of(toggle))
	assert_eq(toggle.text, "Telemetry")

	## Drive the handler through the signal so the test also holds in an
	## editor whose environment locks the switch.
	var spy := _SettingsApplySpy.new()
	_dock.settings_apply_requested.connect(spy.on_apply)
	var was_dirty: bool = _dock._settings_are_dirty()
	var target := not toggle.button_pressed
	toggle.toggled.emit(target)
	assert_eq(spy.captured, [{"changes": {"telemetry_enabled": target}, "reload": false}] as Array[Dictionary],
		"saved right away, without restarting the server")
	assert_eq(_dock._settings_are_dirty(), was_dirty, "nothing is left waiting for an Apply button")
	assert_eq(_dock._tools_dirty_warning.visible, was_dirty)
	_dock.settings_apply_requested.disconnect(spy.on_apply)
	## The spy swallowed the intent, so nothing was persisted; put the
	## dock's own bookkeeping back.
	_dock._load_telemetry_setting()
