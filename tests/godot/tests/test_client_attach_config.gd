@tool
extends McpTestSuite

## #816 rollout steps 5-6: launch discovery plus Codex's TOML command shape.

var _scratch_dir: String
var _had_client_scope_setting := false
var _saved_client_scope: Variant = null


func suite_name() -> String:
	return "client_attach_config"


func suite_setup(_ctx: Dictionary) -> void:
	_scratch_dir = OS.get_user_data_dir().path_join("mcp_attach_client_tests")
	DirAccess.make_dir_recursive_absolute(_scratch_dir)
	## #876: `_claude_cli_clone` copies the real descriptor's
	## `cli_register_template`, which carries `{scope}` since #872 — so this
	## suite's fixtures report `uses_scope_token() == true` and become
	## sensitive to `godot_ai/mcp_client_scope`, a setting it never opts into.
	## At `project`/`local` that flips `_scope_diverges_from_json_fallback`,
	## skipping the JSON read these tests exist to prove is authoritative.
	## Pin the default for the run so the suite is hermetic against whatever
	## the developer has selected, and restore their value in teardown.
	##
	## Presence is tracked separately from value, following test_allow_hosts.gd
	## and test_dock.gd's Developer mode test: writing the default
	## back into a key that was absent would leave the suite having *created*
	## an EditorSetting. `plugin.gd._enter_tree` calls
	## `ClientConfigurator.ensure_settings_registered()`, so in a live editor
	## the key always exists by the time tests run and the absent branch is
	## unreachable — but a restore helper that only round-trips in the state it
	## happens to meet is the kind that breaks silently when that changes.
	var es := EditorInterface.get_editor_settings()
	if es != null:
		_had_client_scope_setting = es.has_setting(McpSettings.SETTING_CLIENT_SCOPE)
		if _had_client_scope_setting:
			_saved_client_scope = es.get_setting(McpSettings.SETTING_CLIENT_SCOPE)
		es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, McpSettings.DEFAULT_CLIENT_SCOPE)


func suite_teardown() -> void:
	for file_name in DirAccess.get_files_at(_scratch_dir):
		DirAccess.remove_absolute(_scratch_dir.path_join(file_name))
	var es := EditorInterface.get_editor_settings()
	if es == null:
		return
	if _had_client_scope_setting:
		es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, _saved_client_scope)
	elif es.has_setting(McpSettings.SETTING_CLIENT_SCOPE):
		es.erase(McpSettings.SETTING_CLIENT_SCOPE)


func teardown() -> void:
	## `_opencode_clone` pins the version gate globally for its test.
	McpClientVersionGate.clear_version_for_test()


func test_codex_descriptor_declares_attach_shape_and_timeouts() -> void:
	var client := McpClientRegistry.get_by_id("codex")
	assert_true(client != null, "Codex descriptor must be registered")
	assert_eq(client.command_shape, McpClient.CommandShape.COMMAND_ARRAY)
	assert_true(client.command_legacy_keys.find("url") >= 0, "Codex migration must remove the legacy url key")
	assert_eq(client.command_initial_fields.get("enabled"), true)
	assert_eq(client.command_initial_fields.get("startup_timeout_sec"), 60)
	assert_eq(client.command_initial_fields.get("tool_timeout_sec"), 360)


func test_launch_resolver_dev_venv_shape() -> void:
	var launch := McpClientConfigurator.resolve_attach_launch(
		_context("audio"),
		{
			"venv_python": "C:/repo/.venv/Scripts/python.exe",
			"uvx_path": "",
			"system_path": "",
			"consoleless_python": "C:/repo/.venv/Scripts/pythonw.exe",
		},
	)
	assert_true(bool(launch.get("ok", false)))
	assert_eq(launch.get("tier"), "dev_venv")
	assert_eq(launch.get("command"), "C:/repo/.venv/Scripts/pythonw.exe")
	assert_eq(
		launch.get("args"),
		["-m", "godot_ai", "attach", "--port", "8123", "--ws-port", "9623", "--exclude-domains", "audio"],
	)


func test_disabled_telemetry_renders_flag_and_participates_in_drift() -> void:
	## The editor's env-injection opt-out path never runs for a client-spawned
	## bridge/backend, so the preference must ride the attach argv (#838 smoke).
	var overrides := {
		"venv_python": "C:/repo/.venv/Scripts/python.exe",
		"uvx_path": "",
		"system_path": "",
		"consoleless_python": "C:/repo/.venv/Scripts/pythonw.exe",
	}
	var context := _context()
	context["telemetry_enabled"] = false
	var launch := McpClientConfigurator.resolve_attach_launch(context, overrides)
	assert_true(bool(launch.get("ok", false)))
	assert_eq(
		launch.get("args"),
		["-m", "godot_ai", "attach", "--port", "8123", "--ws-port", "9623", "--disable-telemetry"],
	)

	## Enabled AND absent (hand-built contexts, stale pre-upgrade snapshots)
	## must both render without the flag — send-by-default matches the server.
	var enabled_context := _context()
	enabled_context["telemetry_enabled"] = true
	for ctx in [enabled_context, _context()]:
		var clean := McpClientConfigurator.resolve_attach_launch(ctx, overrides)
		assert_eq(
			clean.get("args"),
			["-m", "godot_ai", "attach", "--port", "8123", "--ws-port", "9623"],
			"telemetry on (or unspecified) must not add the flag",
		)

	## A toggle is launch drift: distinct cache keys, so a stale resolution
	## cannot serve an argv rendered under the old preference.
	assert_ne(
		McpClientConfigurator._attach_launch_cache_key(context),
		McpClientConfigurator._attach_launch_cache_key(enabled_context),
		"telemetry preference must key the launch cache",
	)


func test_windows_dev_resolver_discovers_sibling_pythonw() -> void:
	var python := _scratch_dir.path_join("python.exe")
	var pythonw := _scratch_dir.path_join("pythonw.exe")
	_write(python, "")
	_write(pythonw, "")
	var launch := McpClientConfigurator.resolve_attach_launch(
		_context(), {"venv_python": python, "uvx_path": "", "system_path": ""}
	)
	assert_true(bool(launch.get("ok", false)))
	assert_eq(launch.get("tier"), "dev_venv")
	assert_eq(launch.get("command"), pythonw)


func test_launch_resolver_uvx_is_strict_and_pinned() -> void:
	var launch := _uvx_launch("audio,particle")
	var cutoff_index: int = launch.get("args", []).find("--exclude-newer")
	assert_true(cutoff_index >= 0, "attach carries the release dependency cutoff")
	if cutoff_index >= 0:
		assert_eq(launch.args[cutoff_index + 1], preload("res://addons/godot_ai/utils/uv_resolution_policy.gd").dependency_cutoff())
	assert_true(bool(launch.get("ok", false)))
	assert_eq(launch.get("tier"), "uvx")
	assert_eq(launch.get("command"), "C:/Python313/pythonw.exe")
	assert_eq(launch.get("args", [])[0], "-c")
	assert_contains(str(launch.get("args", [])[1]), "creationflags=0x08000000")
	assert_eq(launch.get("args", [])[2], "C:/Tools/uv/uvx.exe")
	assert_eq(
		launch.get("args", []).slice(3),
		[
			"--isolated",
			"--no-config",
			"--no-env-file",
			"--no-sources",
			"--no-build",
			"--index-strategy", "first-index",
			"--keyring-provider", "disabled",
			"--exclude-newer", preload("res://addons/godot_ai/utils/uv_resolution_policy.gd").dependency_cutoff(),
			"--exclude-newer-package", "godot-ai=false",
			"--python", ">=3.11,<3.15",
			"--index", "https://pypi.org/simple",
			"--default-index", "https://pypi.org/simple",
			"--find-links", "https://pypi.org/simple/godot-ai/",
			"--link-mode", "copy",
			"--from", "godot-ai==3.0.6",
			"godot-ai", "attach",
			"--port", "8123",
			"--ws-port", "9623",
			"--exclude-domains", "audio,particle",
		],
	)


func test_launch_resolver_system_requires_exact_parseable_version() -> void:
	var compatible := McpClientConfigurator.resolve_attach_launch(
		_context(),
		{
			"venv_python": "",
			"uvx_path": "",
			"system_path": "C:/Tools/godot-ai.exe",
			"consoleless_python": "C:/Python313/pythonw.exe",
			"system_version_result": _probe("godot-ai 3.0.6\n"),
		},
	)
	assert_true(bool(compatible.get("ok", false)))
	assert_eq(compatible.get("tier"), "system")
	assert_eq(compatible.get("command"), "C:/Python313/pythonw.exe")
	assert_eq(compatible.get("args", [])[2], "C:/Tools/godot-ai.exe")
	assert_eq(
		compatible.get("args", []).slice(3),
		["attach", "--port", "8123", "--ws-port", "9623"],
	)

	for bad_probe in [
		_probe("godot-ai 3.0.5\n"),
		_probe("unexpected output\n"),
		{"exit_code": -1, "stdout": "", "timed_out": true},
	]:
		var failed := McpClientConfigurator.resolve_attach_launch(
			_context(),
			{
				"venv_python": "",
				"uvx_path": "",
				"system_path": "C:/Tools/godot-ai.exe",
				"consoleless_python": "C:/Python313/pythonw.exe",
				"system_version_result": bad_probe,
			},
		)
		assert_false(bool(failed.get("ok", true)), "bad system probe must not configure: %s" % str(bad_probe))
		assert_false(str(failed.get("error", "")).is_empty())


func test_launch_resolver_no_tier_never_returns_bare_uvx() -> void:
	var launch := McpClientConfigurator.resolve_attach_launch(
		_context(), {"venv_python": "", "uvx_path": "", "system_path": ""}
	)
	assert_false(bool(launch.get("ok", true)))
	assert_false(launch.has("command"), "failed discovery must not write a bare uvx command")
	assert_contains(str(launch.get("error", "")), "Install uv")


func test_windows_launch_requires_consoleless_python_without_writing_a_console_command() -> void:
	var launch := McpClientConfigurator.resolve_attach_launch(
		_context(),
		{
			"venv_python": "C:/repo/.venv/Scripts/python.exe",
			"uvx_path": "",
			"system_path": "",
			"consoleless_python": "",
		},
	)
	assert_false(bool(launch.get("ok", true)))
	assert_false(launch.has("command"))
	assert_contains(str(launch.get("error", "")), "pythonw.exe")


func test_non_windows_launch_shape_stays_direct() -> void:
	var context := _context()
	context["platform"] = "Linux"
	var launch := McpClientConfigurator.resolve_attach_launch(
		context,
		{
			"venv_python": "",
			"uvx_path": "/home/agent/.local/bin/uvx",
			"system_path": "",
		},
	)
	assert_true(bool(launch.get("ok", false)))
	assert_eq(launch.get("command"), "/home/agent/.local/bin/uvx")
	var args: Array = launch.get("args", [])
	assert_eq(args[0], "--isolated")
	assert_eq(args[args.find("--link-mode") + 1], "copy")


func test_launch_for_client_unwraps_pythonw_for_opted_out_clients() -> void:
	## #863: Antigravity hangs stdio tool calls behind a GUI-subsystem
	## pythonw.exe, so its descriptor opts out of the consoleless launcher and
	## must receive the plain console command on Windows.
	var antigravity := McpClientRegistry.get_by_id("antigravity")
	assert_false(
		antigravity.needs_consoleless_launcher,
		"antigravity must opt out of the pythonw launcher (#863)",
	)
	var launch := _uvx_launch("audio")
	assert_eq(launch.get("command"), "C:/Python313/pythonw.exe")
	var console := McpClientConfigurator.launch_for_client(antigravity, launch)
	assert_eq(console.get("command"), "C:/Tools/uv/uvx.exe")
	var args: Array = console.get("args", [])
	assert_eq(args[0], "--isolated")
	assert_eq(args[args.find("--link-mode") + 1], "copy")
	assert_false(
		str(console.get("args", [])).contains("creationflags"),
		"console launch must not carry the pythonw bootstrap",
	)
	assert_false(console.has("console_command"), "console keys are internal-only")
	assert_eq(
		McpClientConfigurator.launch_for_client(antigravity, console),
		console,
		"launch_for_client must be idempotent",
	)


func test_launch_for_client_dev_venv_returns_console_python() -> void:
	var antigravity := McpClientRegistry.get_by_id("antigravity")
	var launch := McpClientConfigurator.resolve_attach_launch(
		_context(),
		{
			"venv_python": "C:/repo/.venv/Scripts/python.exe",
			"uvx_path": "",
			"system_path": "",
			"consoleless_python": "C:/repo/.venv/Scripts/pythonw.exe",
		},
	)
	var console := McpClientConfigurator.launch_for_client(antigravity, launch)
	assert_eq(console.get("command"), "C:/repo/.venv/Scripts/python.exe")
	assert_eq(console.get("args"), launch.get("args"), "dev tier args are shared verbatim")


func test_launch_for_client_keeps_pythonw_for_default_clients() -> void:
	var codex := McpClientRegistry.get_by_id("codex")
	assert_true(
		codex.needs_consoleless_launcher,
		"codex needs the pythonw launcher — its terminal problem is why it exists (#827)",
	)
	var launch := _uvx_launch()
	var kept := McpClientConfigurator.launch_for_client(codex, launch)
	assert_eq(kept.get("command"), "C:/Python313/pythonw.exe")
	assert_eq(kept.get("args"), launch.get("args"))


func test_launch_for_client_non_windows_launch_is_untouched() -> void:
	var antigravity := McpClientRegistry.get_by_id("antigravity")
	var context := _context()
	context["platform"] = "Linux"
	var launch := McpClientConfigurator.resolve_attach_launch(
		context,
		{"venv_python": "", "uvx_path": "/home/agent/.local/bin/uvx", "system_path": ""},
	)
	assert_false(launch.has("console_command"), "non-Windows launches carry no console shape")
	assert_eq(McpClientConfigurator.launch_for_client(antigravity, launch), launch)


func test_launch_context_values_are_worker_safe_and_exclusions_are_canonical() -> void:
	var canonical_domains := McpClientConfigurator._canonicalize_excluded_domains(
		" particle, audio,particle,unknown "
	)
	assert_eq(canonical_domains, "audio,particle")
	var thread := Thread.new()
	var err := thread.start(
		Callable(self, "_resolve_on_worker").bind(
			_context(canonical_domains),
			{
				"venv_python": "",
				"uvx_path": "C:/Tools/uv/uvx.exe",
				"system_path": "",
				"consoleless_python": "C:/Python313/pythonw.exe",
			},
		)
	)
	assert_eq(err, OK, "launch resolver worker should start")
	var launch: Dictionary = thread.wait_to_finish()
	assert_true(bool(launch.get("ok", false)))
	assert_contains(launch.get("args", []), "audio,particle")


func test_attach_launch_session_cache_is_keyed_copied_and_invalidated() -> void:
	var context := _context("audio")
	var cache_key := McpClientConfigurator._attach_launch_cache_key(context)
	var changed := context.duplicate(true)
	changed["http_port"] = 8999
	assert_ne(
		cache_key,
		McpClientConfigurator._attach_launch_cache_key(changed),
		"settings that alter attach argv must produce a distinct cache key",
	)

	McpClientConfigurator.invalidate_uv_detection()
	McpClientConfigurator._attach_launch_cache_mutex.lock()
	McpClientConfigurator._attach_launch_cache[cache_key] = {
		"ok": true, "tier": "cached", "command": "cached-command", "args": ["attach"],
	}
	McpClientConfigurator._attach_launch_cache_mutex.unlock()
	var first := McpClientConfigurator.resolve_attach_launch(context)
	assert_eq(first.get("tier"), "cached", "production resolution must reuse the session cache")
	first["tier"] = "mutated-by-caller"
	first["args"][0] = "mutated-nested-arg"
	var second := McpClientConfigurator.resolve_attach_launch(context)
	assert_eq(second.get("tier"), "cached", "callers must receive an isolated cache copy")
	assert_eq(
		second.get("args", [])[0],
		"attach",
		"nested values returned from the cache must also be isolated copies",
	)
	McpClientConfigurator.invalidate_uv_detection()
	McpClientConfigurator._attach_launch_cache_mutex.lock()
	var still_cached := McpClientConfigurator._attach_launch_cache.has(cache_key)
	McpClientConfigurator._attach_launch_cache_mutex.unlock()
	assert_false(still_cached, "uv detection invalidation must also clear attach launch discovery")


func test_toml_encoder_matches_tomllib_fixture() -> void:
	var launch := McpClientConfigurator.resolve_attach_launch(
		_context("audio,particle"),
		{
			"venv_python": "",
			"uvx_path": 'C:\\Users\\Agent "quoted"\\bin\\uvx.exe',
			"system_path": "",
			"consoleless_python": "C:/Python313/pythonw.exe",
		},
	)
	var command := str(launch.get("command", ""))
	var args: Array = launch.get("args", [])
	var rendered: Array[String] = [
		"[samples.uvx]",
		"command = %s" % McpTomlStrategy.encode_basic_string(command),
	]
	var encoded_args := McpTomlStrategy.encode_string_array(args)
	encoded_args[0] = "args = %s" % encoded_args[0]
	rendered.append_array(encoded_args)
	var fixture := FileAccess.open("res://tests/fixtures/attach_toml_samples.toml", FileAccess.READ)
	assert_true(fixture != null, "cross-language TOML fixture must be readable")
	## Git may check this fixture out with CRLF on Windows while the renderer
	## deliberately joins logical TOML lines with LF. Compare normalized text.
	var expected := fixture.get_as_text().replace("{{DEPENDENCY_CUTOFF}}", preload("res://addons/godot_ai/utils/uv_resolution_policy.gd").dependency_cutoff()).replace("\r\n", "\n").strip_edges()
	fixture.close()
	assert_eq("\n".join(rendered), expected)


func test_codex_render_for_all_discovery_tiers() -> void:
	var launches := [
		McpClientConfigurator.resolve_attach_launch(
			_context(),
			{
				"venv_python": "C:/repo/.venv/Scripts/python.exe",
				"uvx_path": "",
				"system_path": "",
				"consoleless_python": "C:/repo/.venv/Scripts/pythonw.exe",
			}
		),
		_uvx_launch(),
		McpClientConfigurator.resolve_attach_launch(
			_context(),
			{
				"venv_python": "", "uvx_path": "", "system_path": "C:/Tools/godot-ai.exe",
				"consoleless_python": "C:/Python313/pythonw.exe",
				"system_version_result": _probe("godot-ai 3.0.6\n"),
			},
		),
	]
	for idx in range(launches.size()):
		var path := _scratch_dir.path_join("tier_%d.toml" % idx)
		var client := _codex_client(path)
		var result := McpTomlStrategy.configure(client, "godot-ai", "http://unused", launches[idx])
		assert_eq(result.get("status"), "ok")
		var content := _read(path)
		assert_contains(content, "command = ")
		assert_contains(content, "args = [")
		assert_contains(content, '"attach"')
		assert_contains(content, "startup_timeout_sec = 60")
		assert_contains(content, "tool_timeout_sec = 360")
		assert_eq(McpTomlStrategy.check_status(client, "godot-ai", "", launches[idx]), McpClient.Status.CONFIGURED)
		if str(launches[idx].get("tier", "")) == "uvx":
			assert_contains(content, '"--link-mode"')
		else:
			assert_false(content.contains('"--link-mode"'))


func test_claude_json_render_for_all_discovery_tiers() -> void:
	var launches := [
		McpClientConfigurator.resolve_attach_launch(
			_context(),
			{
				"venv_python": "C:/repo/.venv/Scripts/python.exe",
				"uvx_path": "",
				"system_path": "",
				"consoleless_python": "C:/repo/.venv/Scripts/pythonw.exe",
			}
		),
		_uvx_launch(),
		McpClientConfigurator.resolve_attach_launch(
			_context(),
			{
				"venv_python": "", "uvx_path": "", "system_path": "C:/Tools/godot-ai.exe",
				"consoleless_python": "C:/Python313/pythonw.exe",
				"system_version_result": _probe("godot-ai 3.0.6\n"),
			},
		),
	]
	var client := McpClientRegistry.get_by_id("claude_desktop")
	for launch in launches:
		var entry := McpJsonStrategy.build_entry(client, "http://unused", null, launch)
		assert_eq(entry.get("command"), launch.get("command"))
		assert_eq(entry.get("args"), launch.get("args"))
		assert_true(McpJsonStrategy.verify_entry(client, entry, "http://unused", launch))


func test_json_encoder_matches_python_fixture() -> void:
	var launch := McpClientConfigurator.resolve_attach_launch(
		_context("audio,particle"),
		{
			"venv_python": "",
			"uvx_path": 'C:\\Users\\Agent "quoted"\\bin\\uvx.exe',
			"system_path": "",
			"consoleless_python": "C:/Python313/pythonw.exe",
		},
	)
	var client := McpClientRegistry.get_by_id("claude_desktop")
	var rendered := McpJsonStrategy.build_entry(client, "http://unused", null, launch)
	var fixture := FileAccess.open("res://tests/fixtures/attach_json_sample.json", FileAccess.READ)
	assert_true(fixture != null, "cross-language JSON fixture must be readable")
	var expected = JSON.parse_string(fixture.get_as_text().replace("{{DEPENDENCY_CUTOFF}}", preload("res://addons/godot_ai/utils/uv_resolution_policy.gd").dependency_cutoff()))
	fixture.close()
	assert_eq(rendered, expected)


func test_codex_migration_preserves_multiline_values_and_renames_legacy_subtables() -> void:
	var path := _scratch_dir.path_join("legacy_migration.toml")
	var original_span := (
		"enabled_tools = [\n"
		+ "  \"scene_get_hierarchy\", # keep this comment\n"
		+ "  \"editor_state\",\n"
		+ "]\n"
		+ "description = \"\"\"\n"
		+ "user-owned multiline text\n"
		+ "must survive byte-for-byte\n"
		+ "\"\"\"\n"
		+ "# adjacent user comment"
	)
	_write(
		path,
		"[mcp_servers.godot_ai]\n"
		+ "url = \"http://127.0.0.1:8000/mcp\"\n"
		+ "enabled = false\n"
		+ "startup_timeout_sec = 75\n"
		+ "tool_timeout_sec = 420\n"
		+ original_span + "\n\n"
		+ "[mcp_servers.godot_ai.tools.test_run]\n"
		+ "approval_mode = \"approve\"\n",
	)
	var client := _codex_client(path)
	var result := McpTomlStrategy.configure(client, "godot-ai", "http://unused", _uvx_launch())
	assert_eq(result.get("status"), "ok")
	var content := _read(path)
	assert_false(content.contains("url ="), "legacy URL must be removed")
	assert_contains(content, "enabled = false")
	assert_contains(content, "startup_timeout_sec = 75")
	assert_contains(content, "tool_timeout_sec = 420")
	assert_contains(content, original_span, "complete multiline spans/comments must survive")
	assert_contains(content, '[mcp_servers."godot-ai".tools.test_run]')
	assert_false(content.contains("mcp_servers.godot_ai"), "legacy parent and descendants must be renamed")
	assert_contains(content, 'approval_mode = "approve"')


func test_codex_status_is_semantic_and_detects_each_launch_drift() -> void:
	var path := _scratch_dir.path_join("semantic_status.toml")
	var client := _codex_client(path)
	var launch := _uvx_launch("audio")
	var args: Array = launch.get("args", [])
	var formatted_args: Array[String] = []
	for idx in range(args.size()):
		formatted_args.append("  %s%s" % [
			McpTomlStrategy.encode_basic_string(str(args[idx])),
			", # comment" if str(args[idx]) == "--link-mode" else ",",
		])
	_write(
		path,
		'[mcp_servers."godot-ai"]\n'
		+ "command = '%s' # literal string formatting\n" % str(launch.get("command", ""))
		+ "args = [\n%s\n]\n" % "\n".join(formatted_args)
		+ "enabled = false\n"
		+ "unknown_user_key = \"ignored\"\n",
	)
	assert_eq(McpTomlStrategy.check_status(client, "godot-ai", "", launch), McpClient.Status.CONFIGURED)

	var fresh := _read(path)
	var inline_args: Array[String] = []
	for arg in args:
		inline_args.append(McpTomlStrategy.encode_basic_string(str(arg)))
	_write(
		path,
		'[mcp_servers."godot-ai"]\ncommand = %s\nargs = [%s] # equivalent inline formatting\n'
		% [
			McpTomlStrategy.encode_basic_string(str(launch.get("command", ""))),
			", ".join(inline_args),
		],
	)
	assert_eq(
		McpTomlStrategy.check_status(client, "godot-ai", "", launch),
		McpClient.Status.CONFIGURED,
		"single-line and multiline args must verify semantically",
	)
	_write(path, fresh)
	for replacement in [
		["godot-ai==3.0.6", "godot-ai==3.0.5"],
		['"8123"', '"8999"'],
		['"9623"', '"9999"'],
		['"audio"', '"particle"'],
		["C:/Tools/uv/uvx.exe", "C:/Other/uvx.exe"],
	]:
		_write(path, fresh.replace(replacement[0], replacement[1]))
		assert_eq(McpTomlStrategy.check_status(client, "godot-ai", "", launch), McpClient.Status.CONFIGURED_MISMATCH)
	var without_link_mode := fresh.replace('  "--link-mode", # comment\n  "copy",', "")
	assert_ne(without_link_mode, fresh, "link-mode mutation must alter the fixture")
	_write(path, without_link_mode)
	assert_eq(McpTomlStrategy.check_status(client, "godot-ai", "", launch), McpClient.Status.CONFIGURED_MISMATCH)
	_write(path, fresh.replace("args = [", "args = [\"unterminated"))
	assert_eq(
		McpTomlStrategy.check_status(client, "godot-ai", "", launch),
		McpClient.Status.CONFIGURED_MISMATCH,
		"malformed launch values must not be treated as configured",
	)


func test_venv_and_system_entries_do_not_require_uvx_options() -> void:
	for launch in [
		McpClientConfigurator.resolve_attach_launch(
			_context(),
			{
				"venv_python": "C:/repo/.venv/Scripts/python.exe",
				"uvx_path": "",
				"system_path": "",
				"consoleless_python": "C:/repo/.venv/Scripts/pythonw.exe",
			}
		),
		McpClientConfigurator.resolve_attach_launch(
			_context(),
			{
				"venv_python": "", "uvx_path": "", "system_path": "C:/Tools/godot-ai.exe",
				"consoleless_python": "C:/Python313/pythonw.exe",
				"system_version_result": _probe("godot-ai 3.0.6\n"),
			},
		),
	]:
		var path := _scratch_dir.path_join("non_uvx_%s.toml" % str(launch.get("tier", "")))
		var client := _codex_client(path)
		assert_eq(McpTomlStrategy.configure(client, "godot-ai", "", launch).get("status"), "ok")
		assert_eq(McpTomlStrategy.check_status(client, "godot-ai", "", launch), McpClient.Status.CONFIGURED)
		assert_false(_read(path).contains("--link-mode"))


func test_legacy_url_is_mismatch_and_missing_launcher_is_error_without_write() -> void:
	var path := _scratch_dir.path_join("url_and_no_launcher.toml")
	var original := '[mcp_servers."godot-ai"]\nurl = "http://127.0.0.1:8123/mcp"\nenabled = false\n'
	_write(path, original)
	var client := _codex_client(path)
	var launch := _uvx_launch()
	assert_eq(McpTomlStrategy.check_status(client, "godot-ai", "", launch), McpClient.Status.CONFIGURED_MISMATCH)

	var unavailable := {"ok": false, "error": "Install uv."}
	var details := McpTomlStrategy.check_status_details(client, "godot-ai", "", unavailable)
	assert_eq(details.get("status"), McpClient.Status.ERROR)
	assert_contains(str(details.get("error_msg", "")), "Install uv")
	var configured := McpTomlStrategy.configure(client, "godot-ai", "", unavailable)
	assert_eq(configured.get("status"), "error")
	assert_eq(_read(path), original, "failed discovery must leave the config byte-identical")


func test_codex_manual_command_shows_only_authenticated_attach() -> void:
	var client := _codex_client("C:/Users/Agent/.codex/config.toml")
	var manual := McpManualCommand.build(
		client,
		"godot-ai",
		"http://127.0.0.1:8123/mcp",
		"C:/Users/Agent/.codex/config.toml",
		_uvx_launch(),
	)
	assert_contains(manual, "command = ")
	assert_contains(manual, '"attach"')
	assert_false(manual.contains("Advanced fallback"))
	assert_false(manual.contains('url = "http://127.0.0.1:8123/mcp"'))


func test_toml_command_transport_rejects_unsupported_values() -> void:
	var client := _codex_client(_scratch_dir.path_join("bad_transport.toml"))
	client.command_transport_key = "transport"
	client.command_transport_value = null
	var rendered := McpTomlStrategy.render_body(client, "http://unused", _uvx_launch())
	assert_false(bool(rendered.get("ok", true)))
	assert_contains(str(rendered.get("error", "")), "Unsupported TOML transport")


func test_server_url_from_prefers_captured_snapshot() -> void:
	assert_eq(
		McpClientConfigurator.server_url_from({"server_url": "http://captured:8123/mcp"}),
		"http://captured:8123/mcp",
	)


func test_registry_wide_attach_shape_declarations() -> void:
	## One row per registered client — the #838 decision table, pinned. A new
	## client must take an explicit position here (shape + pin + legacy keys).
	var expectations := {
		"claude_code": [McpClient.CommandShape.FLAT, "stdio", ["url"]],
		"claude_desktop": [McpClient.CommandShape.FLAT, null, ["url"]],
		"codex": [McpClient.CommandShape.COMMAND_ARRAY, null, ["url"]],
		"codebuddy": [McpClient.CommandShape.FLAT, "stdio", ["url", "headers"]],
		"cursor": [McpClient.CommandShape.FLAT, "stdio", ["url"]],
		"antigravity": [McpClient.CommandShape.FLAT, null, ["serverUrl"]],
		"gemini_cli": [McpClient.CommandShape.FLAT, null, ["httpUrl", "url"]],
		"qwen_code": [McpClient.CommandShape.FLAT, null, ["httpUrl", "url"]],
		"qoder": [McpClient.CommandShape.FLAT, "stdio", ["url", "headers", "qoder_url", "tcp", "oauth"]],
		"qoder_cn": [McpClient.CommandShape.FLAT, "stdio", ["url", "headers", "qoder_url", "tcp", "oauth"]],
		"kiro": [McpClient.CommandShape.FLAT, null, ["url"]],
		"kimi_code": [McpClient.CommandShape.FLAT, null, ["url", "transport"]],
		"windsurf": [McpClient.CommandShape.FLAT, null, ["serverUrl"]],
		"zed": [McpClient.CommandShape.FLAT, null, ["url", "headers", "oauth"]],
		"cline": [McpClient.CommandShape.FLAT, "stdio", ["url", "headers"]],
		"roo_code": [McpClient.CommandShape.FLAT, "stdio", ["url", "headers"]],
		"zoo_code": [McpClient.CommandShape.FLAT, "stdio", ["url", "headers"]],
		"kilo_code": [McpClient.CommandShape.FLAT, null, ["url", "type", "headers"]],
		"trae": [McpClient.CommandShape.FLAT, null, ["url", "headers"]],
		"vscode": [McpClient.CommandShape.FLAT, "stdio", ["url", "headers"]],
		"vscode_insiders": [McpClient.CommandShape.FLAT, "stdio", ["url", "headers"]],
		"opencode": [McpClient.CommandShape.COMMAND_ARRAY, "local", ["url", "headers"]],
		"grok": [McpClient.CommandShape.COMMAND_ARRAY, null, ["url", "headers"]],
		"hermes": [McpClient.CommandShape.FLAT, null, ["url", "headers"]],
		"pi": [McpClient.CommandShape.FLAT, null, ["url", "headers", "type"]],
		## omp is typeless FLAT like Pi; a leftover `type` from an http-era
		## entry is removed when rendering the canonical stdio configuration.
		"omp": [McpClient.CommandShape.FLAT, null, ["url", "headers", "type"]],
		## DeepSeek Harness nests the launch under the loader entry's `config`
		## and pins `transport` next to command/args (see _dsh_strategy.gd).
		"deepseek_harness": [McpClient.CommandShape.FLAT, "stdio", ["url"]],
		"zcode": [McpClient.CommandShape.FLAT, "stdio", ["url", "headers"]],
	}
	for id in McpClientRegistry.ids():
		assert_true(expectations.has(String(id)), "client %s has no #838 shape expectation — add one" % id)
		var client := McpClientRegistry.get_by_id(String(id))
		var expected: Array = expectations[String(id)]
		assert_eq(client.command_shape, expected[0], "%s shape" % id)
		if expected[1] == null:
			assert_true(client.command_transport_key.is_empty(), "%s must not pin a transport" % id)
		else:
			assert_eq(client.command_transport_value, expected[1], "%s transport pin" % id)
		for legacy_key in expected[2]:
			assert_true(
				client.command_legacy_keys.has(String(legacy_key)),
				"%s must scrub legacy key %s" % [id, legacy_key],
			)
		assert_ne(client.command_shape, McpClient.CommandShape.NONE, "%s must use authenticated attach" % id)


func test_cli_format_args_expands_launch_tokens_whole_element_only() -> void:
	var launch := _uvx_launch("audio")
	var argv := McpCliStrategy.format_args(
		PackedStringArray(["mcp", "add", "--scope", "user", "{name}", "--", "{command}", "{args...}"]),
		"godot-ai",
		"http://unused",
		launch,
	)
	var expected: Array[String] = ["mcp", "add", "--scope", "user", "godot-ai", "--", str(launch.get("command"))]
	for launch_arg in launch.get("args", []):
		expected.append(str(launch_arg))
	assert_eq(argv, expected)
	## Whole-element contract: embedded token text is NOT expanded, while the
	## substring tokens {name}/{url} keep their historical replacement rule.
	var literal := McpCliStrategy.format_args(
		PackedStringArray(["prefix-{command}", "x{args...}y", "{name}-suffix"]), "godot-ai", "u", launch
	)
	assert_eq(literal, ["prefix-{command}", "x{args...}y", "godot-ai-suffix"])


func test_cli_configure_and_status_fail_closed_without_launcher() -> void:
	var client := _claude_cli_clone(_scratch_dir.path_join("unused_cli.json"))
	var unavailable := {"ok": false, "error": "Install uv (provides uvx), then retry Configure."}
	var result := McpCliStrategy.configure(client, "godot-ai", "http://unused", unavailable)
	assert_eq(result.get("status"), "error")
	assert_contains(str(result.get("message", "")), "Install uv")
	## The launch gate must precede any CLI probing — a bogus binary never
	## spawns, and the error names the launcher problem, not the binary.
	assert_false(str(result.get("message", "")).contains("not found"))
	var details := McpCliStrategy.check_status_details(
		client, "godot-ai", "http://unused", "/definitely/missing/claude", unavailable
	)
	assert_eq(details.get("status"), McpClient.Status.ERROR)
	assert_contains(str(details.get("error_msg", "")), "Install uv")


func test_claude_cli_json_fallback_migrates_legacy_http_entry() -> void:
	var path := _scratch_dir.path_join("claude_cli_fallback.json")
	var launch := _uvx_launch()
	_write(
		path,
		JSON.stringify({
			"mcpServers": {
				"godot-ai": {"type": "http", "url": "http://127.0.0.1:8000/mcp"},
				"someone-else": {"type": "http", "url": "http://other/"},
			}
		}),
	)
	var client := _claude_cli_clone(path)
	## Legacy HTTP entry reads as migration drift, with a "present" fake CLI —
	## proving the JSON file is authoritative for command-shape CLI clients.
	var before := McpClientConfigurator._dispatch_check_status_with_cli_path_details(
		client, "http://127.0.0.1:8000/mcp", "/fake/claude-not-invoked", {}, launch
	)
	assert_eq(before.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	## The clone's cli_names never resolve, so dispatch takes the JSON
	## fallback write path with the launch threaded through.
	var result := McpClientConfigurator._dispatch_configure(client, "http://127.0.0.1:8000/mcp", launch)
	assert_eq(result.get("status"), "ok", str(result.get("message", "")))
	var written: Dictionary = JSON.parse_string(_read(path))
	var entry: Dictionary = written.get("mcpServers", {}).get("godot-ai", {})
	assert_eq(entry.get("type"), "stdio", "legacy http pin must flip to stdio")
	assert_false(entry.has("url"), "legacy url must be removed")
	assert_eq(entry.get("command"), launch.get("command"))
	assert_eq(entry.get("args"), launch.get("args"))
	assert_true(written.get("mcpServers", {}).has("someone-else"), "unrelated entries survive")
	var after := McpClientConfigurator._dispatch_check_status_with_cli_path_details(
		client, "http://127.0.0.1:8000/mcp", "/fake/claude-not-invoked", {}, launch
	)
	assert_eq(after.get("status"), McpClient.Status.CONFIGURED)
	## An env: {} written by the real `claude mcp add` must not read as drift.
	entry["env"] = {}
	written["mcpServers"]["godot-ai"] = entry
	_write(path, JSON.stringify(written))
	var with_empty_env := McpClientConfigurator._dispatch_check_status_with_cli_path_details(
		client, "http://127.0.0.1:8000/mcp", "/fake/claude-not-invoked", {}, launch
	)
	assert_eq(with_empty_env.get("status"), McpClient.Status.CONFIGURED)


func test_opencode_command_array_renders_and_migrates() -> void:
	var launch := _uvx_launch("audio")
	var client := McpClientRegistry.get_by_id("opencode")
	var legacy := {
		"type": "remote",
		"url": "http://127.0.0.1:8000/mcp",
		"enabled": false,
		"environment": {"KEEP": "1"},
	}
	var expected_argv: Array = [str(launch.get("command"))]
	expected_argv.append_array(launch.get("args", []))

	var entry := McpJsonStrategy.build_entry(client, "http://unused", legacy, launch)
	assert_eq(entry.get("command"), expected_argv, "command must be ONE argv array")
	assert_false(entry.has("args"), "OpenCode has no separate args key")
	assert_eq(entry.get("type"), "local", "schema-required discriminator must flip remote→local")
	assert_false(entry.has("url"))
	assert_false(entry.has("enabled"), "V2 has no enabled field")
	assert_eq(entry.get("protocol"), "legacy", "V2 pins the classic MCP dialect")
	assert_eq(entry.get("disabled"), true, "V1 enabled=false becomes V2 disabled=true")
	assert_eq(entry.get("environment", {}).get("KEEP"), "1", "user environment survives")
	assert_true(McpJsonStrategy.verify_entry(client, entry, "http://unused", launch))
	var stray_args := entry.duplicate(true)
	stray_args["args"] = ["stale"]
	assert_false(
		McpJsonStrategy.verify_entry(client, stray_args, "http://unused", launch),
		"a stale sibling args key is drift — ambiguous next to the argv array",
	)
	var argv_drift := entry.duplicate(true)
	argv_drift["command"] = expected_argv.slice(0, expected_argv.size() - 1)
	assert_false(McpJsonStrategy.verify_entry(client, argv_drift, "http://unused", launch))
	var fresh := McpJsonStrategy.build_entry(client, "http://unused", null, launch)
	assert_false(fresh.has("enabled"), "fresh V2 entries must not seed the V1 toggle")
	assert_eq(fresh.get("protocol"), "legacy")
	assert_false(fresh.has("disabled"), "fresh entries are enabled unless the user says otherwise")

	var legacy_entry := McpJsonStrategy.build_entry(client, "http://unused", legacy, launch, true)
	assert_eq(legacy_entry.get("command"), expected_argv)
	assert_eq(legacy_entry.get("type"), "local")
	assert_eq(legacy_entry.get("enabled"), false, "V1 keeps its user toggle")
	assert_false(legacy_entry.has("protocol"), "V1 has no protocol field")
	assert_false(legacy_entry.has("disabled"), "V1 has no disabled field")
	assert_true(McpJsonStrategy.verify_entry(client, legacy_entry, "http://unused", launch, true))
	var fresh_legacy := McpJsonStrategy.build_entry(client, "http://unused", null, launch, true)
	assert_eq(fresh_legacy.get("enabled"), true, "fresh V1 entries seed enabled: true")
	assert_false(fresh_legacy.has("protocol"))


func test_grok_renders_attach_toml_and_preserves_undocumented_enabled() -> void:
	var path := _scratch_dir.path_join("grok_attach.toml")
	_write(
		path,
		'[mcp_servers."godot-ai"]\n'
		+ 'url = "http://127.0.0.1:8000/mcp"\n'
		+ "enabled = false\n"
		+ "tool_timeout_sec = 420\n",
	)
	var client := _grok_clone(path)
	var launch := _uvx_launch()
	assert_eq(
		McpTomlStrategy.check_status(client, "godot-ai", "", launch),
		McpClient.Status.CONFIGURED_MISMATCH,
		"legacy url section must read as migration drift",
	)
	var result := McpTomlStrategy.configure(client, "godot-ai", "http://unused", launch)
	assert_eq(result.get("status"), "ok", str(result.get("message", "")))
	var content := _read(path)
	assert_false(content.contains("url ="), "legacy url must be removed")
	assert_contains(content, "command = ")
	assert_contains(content, "args = [")
	assert_contains(content, "enabled = false", "undocumented user key must survive untouched")
	assert_false(content.contains("enabled = true"), "seeding must not overwrite the user's toggle")
	assert_contains(content, "tool_timeout_sec = 420", "user-tuned timeout must survive")
	## Initial seeding is per-key: the legacy entry had no startup override, so
	## migration seeds the uvx cold-start headroom (docs default 30s is too
	## tight for a first `uvx` package install).
	assert_contains(content, "startup_timeout_sec = 60")
	assert_eq(McpTomlStrategy.check_status(client, "godot-ai", "", launch), McpClient.Status.CONFIGURED)
	## A user-tuned startup value must survive a later reconfigure untouched.
	_write(path, _read(path).replace("startup_timeout_sec = 60", "startup_timeout_sec = 90"))
	assert_eq(McpTomlStrategy.configure(client, "godot-ai", "http://unused", launch).get("status"), "ok")
	assert_contains(_read(path), "startup_timeout_sec = 90")


func test_pi_json_strategy_preserves_legacy_server_map_aliases() -> void:
	var launch := _uvx_launch()
	for alias in ["mcp-servers", "servers"]:
		var path := _scratch_dir.path_join("pi_%s.json" % alias.replace("-", "_"))
		var initial := {}
		initial[alias] = {
			"existing-server": {"command": "existing-command", "args": []},
		}
		_write(path, JSON.stringify(initial))
		var client := _pi_clone(path)
		var manual := McpManualCommand.build(client, "godot-ai", "http://unused", path, launch)
		assert_contains(manual, "under \"%s\"" % alias, "%s manual instructions must reuse the existing map" % alias)
		assert_false(manual.contains("under \"mcpServers\""), "%s manual instructions must not shadow the legacy map" % alias)
		var result := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
		assert_eq(result.get("status"), "ok", "%s configure: %s" % [alias, result.get("message", "")])

		var written: Dictionary = JSON.parse_string(_read(path))
		assert_false(
			written.has("mcpServers"),
			"Configure must not create mcpServers and shadow the existing %s map" % alias,
		)
		var holder: Dictionary = written.get(alias, {})
		assert_true(holder.has("existing-server"), "%s must preserve unrelated servers" % alias)
		assert_true(holder.has("godot-ai"), "%s must receive the configured server" % alias)
		assert_eq(
			McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
			McpClient.Status.CONFIGURED,
			"status must resolve the same %s map" % alias,
		)

		var removed := McpJsonStrategy.remove(client, "godot-ai")
		assert_eq(removed.get("status"), "ok", "%s remove: %s" % [alias, removed.get("message", "")])
		var after_remove: Dictionary = JSON.parse_string(_read(path))
		var remaining: Dictionary = after_remove.get(alias, {})
		assert_true(remaining.has("existing-server"), "%s remove must preserve unrelated servers" % alias)
		assert_false(remaining.has("godot-ai"), "%s remove must target the configured map" % alias)
		assert_false(after_remove.has("mcpServers"), "%s remove must not create the canonical map" % alias)


func test_pi_json_strategy_honors_merged_config_tier_precedence() -> void:
	var low_path := _scratch_dir.path_join("pi_global_low.json")
	var high_path := _scratch_dir.path_join("pi_global_high.json")
	var stale_low := {"command": "stale-low", "args": []}
	var stale_high := {"command": "stale-high", "args": []}
	_write(low_path, JSON.stringify({"mcpServers": {"godot-ai": stale_low, "low-other": stale_low}}))
	_write(high_path, JSON.stringify({"servers": {"godot-ai": stale_high, "high-other": stale_high}}))
	var client := _pi_clone(low_path)
	var tier_paths := PackedStringArray([low_path, high_path])
	client.config_merge_path_templates = {
		"darwin": tier_paths,
		"linux": tier_paths,
		"windows": tier_paths,
	}
	client.config_merge_project_paths = PackedStringArray()
	var launch := _uvx_launch()

	# A fully absent fresh install targets the first merge tier and does not
	# create or touch any later tier.
	var fresh_low_path := _scratch_dir.path_join("pi_global_fresh_low.json")
	var fresh_high_path := _scratch_dir.path_join("pi_global_fresh_high.json")
	assert_false(FileAccess.file_exists(fresh_low_path), "fresh first tier must start absent")
	assert_false(FileAccess.file_exists(fresh_high_path), "fresh second tier must start absent")
	var fresh_client := _pi_clone(fresh_low_path)
	var fresh_tier_paths := PackedStringArray([fresh_low_path, fresh_high_path])
	fresh_client.config_merge_path_templates = {
		"darwin": fresh_tier_paths,
		"linux": fresh_tier_paths,
		"windows": fresh_tier_paths,
	}
	fresh_client.config_merge_project_paths = PackedStringArray()
	var fresh_configured := McpJsonStrategy.configure(fresh_client, "godot-ai", "http://unused", launch)
	assert_eq(fresh_configured.get("status"), "ok", fresh_configured.get("message", "fresh configure failed"))
	assert_true(FileAccess.file_exists(fresh_low_path), "fresh Configure must create the first tier")
	var fresh_low_written: Dictionary = JSON.parse_string(_read(fresh_low_path))
	assert_true(fresh_low_written["mcpServers"].has("godot-ai"), "fresh Configure must create the entry in the first tier")
	assert_false(FileAccess.file_exists(fresh_high_path), "fresh Configure must leave the absent second tier untouched")

	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
	assert_eq(configured.get("status"), "ok", configured.get("message", "configure failed"))
	var low_written: Dictionary = JSON.parse_string(_read(low_path))
	var high_written: Dictionary = JSON.parse_string(_read(high_path))
	assert_eq(low_written["mcpServers"]["godot-ai"]["command"], "stale-low", "Configure need not rewrite an overridden lower tier")
	assert_eq(high_written["servers"]["godot-ai"]["command"], launch.get("command"), "Configure must update the effective higher tier")
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
		McpClient.Status.CONFIGURED,
		"status must verify the effective highest-precedence definition",
	)

	var high_config: Dictionary = JSON.parse_string(_read(high_path))
	high_config["servers"]["godot-ai"]["command"] = "stale-again"
	_write(high_path, JSON.stringify(high_config))
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
		McpClient.Status.CONFIGURED_MISMATCH,
		"a stale higher tier must not produce a false configured status",
	)
	var manual := McpManualCommand.build(client, "godot-ai", "http://unused", low_path, launch)
	assert_contains(manual, high_path, "manual instructions must name the effective higher tier")
	assert_contains(manual, "under \"servers\"", "manual instructions must honor the effective tier's alias")

	var removed := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "ok", removed.get("message", "remove failed"))
	var low_after: Dictionary = JSON.parse_string(_read(low_path))
	var high_after: Dictionary = JSON.parse_string(_read(high_path))
	assert_false(low_after["mcpServers"].has("godot-ai"), "Remove must clear the low tier")
	assert_false(high_after["servers"].has("godot-ai"), "Remove must clear the high tier")
	assert_true(low_after["mcpServers"].has("low-other"), "Remove must preserve low-tier peers")
	assert_true(high_after["servers"].has("high-other"), "Remove must preserve high-tier peers")


func test_pi_merged_configure_reuses_existing_alias_map() -> void:
	## No tier owns the entry: Configure is creating a fresh entry in the first
	## tier. It must reuse that tier's Pi alias map instead of creating
	## mcpServers, which Pi reads first and which would shadow the user's
	## existing servers.
	var launch := _uvx_launch()
	for alias in ["mcp-servers", "servers"]:
		var low_path := _scratch_dir.path_join("pi_merge_alias_%s.json" % alias.replace("-", "_"))
		var high_path := _scratch_dir.path_join("pi_merge_alias_%s_high.json" % alias.replace("-", "_"))
		DirAccess.remove_absolute(low_path)
		DirAccess.remove_absolute(high_path)
		var initial := {
			alias: {
				"existing-server": {"command": "existing-command", "args": []},
			},
		}
		_write(low_path, JSON.stringify(initial))
		var client := _pi_clone(low_path)
		var tier_paths := PackedStringArray([low_path, high_path])
		client.config_merge_path_templates = {
			"darwin": tier_paths,
			"linux": tier_paths,
			"windows": tier_paths,
		}
		client.config_merge_project_paths = PackedStringArray()

		var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
		assert_eq(configured.get("status"), "ok", "%s fresh configure: %s" % [alias, configured.get("message", "")])
		var written: Dictionary = JSON.parse_string(_read(low_path))
		assert_false(
			written.has("mcpServers"),
			"Configure must not create mcpServers and shadow the existing %s map" % alias,
		)
		var holder: Dictionary = written.get(alias, {})
		assert_true(holder.has("existing-server"), "%s must preserve unrelated servers" % alias)
		assert_true(holder.has("godot-ai"), "%s must receive the fresh entry" % alias)
		assert_false(FileAccess.file_exists(high_path), "fresh Configure must leave the later tier absent")
		assert_eq(
			McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
			McpClient.Status.CONFIGURED,
			"status must resolve the same %s map" % alias,
		)


func test_opencode_json_strategy_updates_the_jsonc_tier_that_wins_the_merge() -> void:
	## #1011: OpenCode merges opencode.json then opencode.jsonc, the later file
	## winning per key. Configure must update the effective (jsonc) definition,
	## status must verify it, and Remove must clear both tiers.
	var low_path := _scratch_dir.path_join("opencode_tier.json")
	var high_path := _scratch_dir.path_join("opencode_tier.jsonc")
	var stale_low := {"type": "local", "protocol": "legacy", "command": ["stale-low"]}
	var stale_high := {"type": "local", "protocol": "legacy", "command": ["stale-high"]}
	_write(low_path, JSON.stringify({"mcp": {"servers": {"godot-ai": stale_low, "low-other": stale_low}}}))
	_write(high_path, JSON.stringify({"mcp": {"servers": {"godot-ai": stale_high, "high-other": stale_high}}}))
	var client := _opencode_clone(low_path, PackedStringArray([low_path, high_path]))
	var launch := _uvx_launch()
	var expected_argv: Array = [str(launch.get("command"))]
	expected_argv.append_array(launch.get("args", []))

	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
	assert_eq(configured.get("status"), "ok", configured.get("message", "configure failed"))
	var low_written: Dictionary = JSON.parse_string(_read(low_path))
	var high_written: Dictionary = JSON.parse_string(_read(high_path))
	assert_eq(low_written["mcp"]["servers"]["godot-ai"]["command"], ["stale-low"], "the overridden json tier is left alone")
	assert_eq(high_written["mcp"]["servers"]["godot-ai"]["command"], expected_argv, "Configure must update the winning jsonc tier")
	assert_eq(high_written["mcp"]["servers"]["godot-ai"]["type"], "local")
	assert_eq(high_written["mcp"]["servers"]["godot-ai"]["protocol"], "legacy")
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
		McpClient.Status.CONFIGURED,
		"status must verify the jsonc definition that OpenCode will actually use",
	)

	var high_config: Dictionary = JSON.parse_string(_read(high_path))
	high_config["mcp"]["servers"]["godot-ai"]["command"] = ["stale-again"]
	_write(high_path, JSON.stringify(high_config))
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
		McpClient.Status.CONFIGURED_MISMATCH,
		"a stale jsonc override must not read as configured",
	)

	var removed := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "ok", removed.get("message", "remove failed"))
	var low_after: Dictionary = JSON.parse_string(_read(low_path))
	var high_after: Dictionary = JSON.parse_string(_read(high_path))
	assert_false(low_after["mcp"]["servers"].has("godot-ai"), "Remove must clear the json tier")
	assert_false(high_after["mcp"]["servers"].has("godot-ai"), "Remove must clear the jsonc tier")
	assert_true(low_after["mcp"]["servers"].has("low-other"), "Remove must preserve json peers")
	assert_true(high_after["mcp"]["servers"].has("high-other"), "Remove must preserve jsonc peers")
	DirAccess.remove_absolute(low_path)
	DirAccess.remove_absolute(high_path)


func test_opencode_commented_jsonc_tier_is_read_but_never_rewritten() -> void:
	## #1235: comments are the point of opencode.jsonc. A commented jsonc tier
	## without our entry must not block Configure into opencode.json, and one
	## that holds our entry verifies but refuses any write that would drop
	## the comments.
	var low_path := _scratch_dir.path_join("opencode_commented.json")
	var high_path := _scratch_dir.path_join("opencode_commented.jsonc")
	var commented := '{\n  // my theme\n  "theme": "dark", /* keep */\n  "mcp": {"servers": {"other": {"type": "local", "command": ["other"]}}}\n}\n'
	_write(high_path, commented)
	DirAccess.remove_absolute(low_path)
	var client := _opencode_clone(low_path, PackedStringArray([low_path, high_path]))
	var launch := _uvx_launch()
	assert_eq(
		McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch).get("status"),
		McpClient.Status.NOT_CONFIGURED,
		"a comment in opencode.jsonc must not turn status into a parse error",
	)
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
	assert_eq(configured.get("status"), "ok", configured.get("message", "configure failed"))
	assert_eq(_read(high_path), commented, "the commented jsonc tier stays byte-for-byte")
	var low_written: Dictionary = JSON.parse_string(_read(low_path))
	assert_true(low_written["mcp"]["servers"].has("godot-ai"), "the entry lands in opencode.json")
	assert_eq(McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch), McpClient.Status.CONFIGURED)
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "ok", removed.get("message", "remove failed"))
	assert_eq(_read(high_path), commented, "Remove never scans or rewrites a tier without our entry")

	var entry := JSON.stringify(McpJsonStrategy.build_entry(client, "http://unused", null, launch))
	var holding := '{\n  // pinned by hand\n  "mcp": {"servers": {"godot-ai": %s}}\n}\n' % entry
	_write(high_path, holding)
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
		McpClient.Status.CONFIGURED,
		"status verifies an entry inside a commented jsonc tier",
	)
	var refused := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
	assert_eq(refused.get("status"), "error")
	assert_contains(str(refused.get("message", "")), "comments")
	var refused_remove := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(refused_remove.get("status"), "error")
	assert_eq(_read(high_path), holding, "refused writes preserve the commented file")
	DirAccess.remove_absolute(low_path)
	DirAccess.remove_absolute(high_path)


func test_opencode_exact_file_override_beats_the_merge_tiers() -> void:
	## $OPENCODE_CONFIG names one exact file; it must win over both tiers.
	var low_path := _scratch_dir.path_join("opencode_override_low.json")
	var high_path := _scratch_dir.path_join("opencode_override_high.jsonc")
	var exact_path := _scratch_dir.path_join("opencode_override_exact.json")
	_write(exact_path, JSON.stringify({"mcp": {}}))
	var client := _opencode_clone(low_path, PackedStringArray([low_path, high_path]))
	client.config_file_env = "OPENCODE_CONFIG_TEST"
	OS.set_environment("OPENCODE_CONFIG_TEST", exact_path)
	var details: Dictionary = client.resolved_config_path_details()
	OS.unset_environment("OPENCODE_CONFIG_TEST")
	assert_eq(str(details.get("error", "")), "", str(details.get("error", "")))
	assert_eq(str(details.get("path", "")).simplify_path(), exact_path.simplify_path())
	DirAccess.remove_absolute(exact_path)


func test_json_merge_transaction_rolls_back_earlier_write_failure() -> void:
	var first_path := _scratch_dir.path_join("merge_transaction_first.json")
	_write(first_path, "original")
	# "" is the unwritable second tier: McpAtomicWrite refuses an empty target
	# outright, so this fails without touching the filesystem.
	var result := McpJsonStrategy._write_transaction([
		{"path": first_path, "text": "changed", "original_text": "original"},
		{"path": "", "text": "cannot-write", "original_text": ""},
	])
	assert_false(result.get("ok", true), "a later write failure must fail the transaction")
	assert_eq(_read(first_path), "original", "an earlier tier must be restored after a later failure")


func test_pi_manual_json_falls_back_after_target_inspection_failure() -> void:
	var malformed_path := _scratch_dir.path_join("pi_manual_malformed.json")
	_write(malformed_path, "{not valid json")
	var client := _pi_clone(malformed_path)
	var tier_paths := PackedStringArray([malformed_path])
	client.config_merge_path_templates = {
		"darwin": tier_paths,
		"linux": tier_paths,
		"windows": tier_paths,
	}
	client.config_merge_project_paths = PackedStringArray()
	var manual := McpManualCommand.build(
		client, "custom-server", "http://unused", malformed_path, _uvx_launch()
	)
	assert_contains(manual, "under \"mcpServers\"", "manual fallback must use the descriptor's canonical server key")
	assert_contains(manual, "\"custom-server\"", "manual fallback must still render the requested server entry")
	assert_contains(manual, "Target inspection failed:", "manual fallback must retain the parse failure as a note")


func test_pi_json_strategy_fails_closed_on_malformed_merge_tier() -> void:
	var malformed_path := _scratch_dir.path_join("pi_malformed_merge.json")
	var malformed_text := "{not valid json"
	_write(malformed_path, malformed_text)
	var client := _pi_clone(malformed_path)
	var tier_paths := PackedStringArray([malformed_path])
	client.config_merge_path_templates = {
		"darwin": tier_paths,
		"linux": tier_paths,
		"windows": tier_paths,
	}
	client.config_merge_project_paths = PackedStringArray()
	var launch := _uvx_launch()

	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
	assert_eq(configured.get("status"), "error", configured.get("message", "configure must refuse a malformed tier"))
	assert_contains(str(configured.get("message", "")), malformed_path, "configure error must identify the malformed file")
	assert_eq(_read(malformed_path), malformed_text, "configure must leave the malformed source untouched")

	var details := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)
	assert_eq(details.get("status"), McpClient.Status.ERROR, "status must report ERROR for a malformed merge tier")
	assert_ne(str(details.get("error_msg", "")), "", "status error_msg must include actionable detail")
	assert_eq(_read(malformed_path), malformed_text, "status must not touch the malformed source")

	var removed := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "error", removed.get("message", "remove must refuse a malformed tier"))
	assert_contains(str(removed.get("message", "")), malformed_path, "remove error must identify the malformed file")
	assert_eq(_read(malformed_path), malformed_text, "remove must not touch the malformed source")


func test_pi_remove_merged_returns_not_configured_when_no_match() -> void:
	var low_path := _scratch_dir.path_join("pi_no_match_low.json")
	var high_path := _scratch_dir.path_join("pi_no_match_high.json")
	var stale_low := {"command": "stale-low", "args": []}
	var stale_high := {"command": "stale-high", "args": []}
	var low_text := JSON.stringify({"mcpServers": {"low-other": stale_low}})
	var high_text := JSON.stringify({"servers": {"high-other": stale_high}})
	_write(low_path, low_text)
	_write(high_path, high_text)
	var client := _pi_clone(low_path)
	client.config_merge_path_templates = {
		"darwin": PackedStringArray([low_path, high_path]),
		"linux": PackedStringArray([low_path, high_path]),
		"windows": PackedStringArray([low_path, high_path]),
	}
	client.config_merge_project_paths = PackedStringArray()
	var launch := _uvx_launch()

	var removed := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "ok", removed.get("message", "no-op remove must succeed"))
	assert_eq(removed.get("message"), "Not configured", "no-op remove must report honest 'Not configured'")
	assert_eq(_read(low_path), low_text, "no-op remove must leave the low tier byte-for-byte unchanged")
	assert_eq(_read(high_path), high_text, "no-op remove must leave the high tier byte-for-byte unchanged")


func test_pi_load_merge_tiers_accepts_bom_prefixed_valid_object() -> void:
	var bom_path := _scratch_dir.path_join("pi_bom_merge.json")
	# A leading U+FEFF must not break the parse path. The captured text is what
	# rollback would restore; whether Godot's text read surfaces that byte
	# verbatim or silently strips it is implementation-dependent, so this
	# assertion concentrates on the strategy contract: parse success plus
	# non-empty original_text for rollback.
	var bom_text := "\ufeff" + JSON.stringify({"mcpServers": {"unrelated": {"command": "untouched", "args": []}}})
	var file := FileAccess.open(bom_path, FileAccess.WRITE)
	assert_true(file != null, "could not write BOM-prefixed fixture: %s" % bom_path)
	file.store_string(bom_text)
	file.close()

	var client := _pi_clone(bom_path)
	client.config_merge_path_templates = {
		"darwin": PackedStringArray([bom_path]),
		"linux": PackedStringArray([bom_path]),
		"windows": PackedStringArray([bom_path]),
	}
	client.config_merge_project_paths = PackedStringArray()

	var loaded := McpJsonStrategy._load_merge_tiers(client)
	assert_true(loaded.get("ok", false), "BOM-prefixed valid JSON must parse cleanly via the captured text")
	var tiers: Array = loaded.get("tiers", [])
	assert_eq(tiers.size(), 1, "BOM-prefixed valid object must produce one tier")
	assert_true(tiers[0].get("exists", false), "an existing BOM-prefixed file must be flagged as a real tier")
	var parsed: Dictionary = tiers[0].get("data", {})
	assert_true(parsed.has("mcpServers"), "parsed data must surface the canonical map")
	var original_text: String = tiers[0].get("original_text", "")
	assert_ne(original_text, "", "original_text must capture non-empty source for rollback")


func test_pi_json_strategy_accepts_shared_project_stdio_entry() -> void:
	var global_path := _scratch_dir.path_join("pi_shared_global.json")
	var project_path := _scratch_dir.path_join("pi_shared_project.json")
	var client := _pi_clone(global_path)
	client.config_merge_path_templates = {"unix": PackedStringArray([global_path]), "windows": PackedStringArray([global_path])}
	client.config_merge_project_paths = PackedStringArray([project_path])
	var launch := _uvx_launch()
	var entry := {"command": launch.command, "args": launch.args, "env": {}}
	_write(global_path, JSON.stringify({"mcpServers": {}}))
	for typed in [false, true]:
		if typed:
			entry["type"] = "stdio"
		var original := JSON.stringify({"mcpServers": {"godot-ai": entry}})
		_write(project_path, original)
		assert_eq(
			McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
			McpClient.Status.CONFIGURED,
			"Pi must accept the matching project stdio entry, including Claude's optional type",
		)
		assert_eq(_read(project_path), original, "status must not rewrite the shared project file")


func test_pi_json_strategy_rejects_conflicting_project_transport() -> void:
	var global_path := _scratch_dir.path_join("pi_conflict_global.json")
	var project_path := _scratch_dir.path_join("pi_conflict_project.json")
	var client := _pi_clone(global_path)
	client.config_merge_path_templates = {"unix": PackedStringArray([global_path]), "windows": PackedStringArray([global_path])}
	client.config_merge_project_paths = PackedStringArray([project_path])
	var launch := _uvx_launch()
	_write(global_path, JSON.stringify({"mcpServers": {}}))
	for fields in [
		{"type": "http"}, {"type": "sse"}, {"type": null}, {"type": 1},
		{"type": true}, {"type": ["stdio"]}, {"type": {"value": "stdio"}},
		{"type": "stdio", "url": "http://legacy/mcp"},
		{"type": "stdio", "headers": {}},
		{"type": "stdio", "command": "stale"},
		{"type": "stdio", "args": []},
	]:
		var entry := {"command": launch.command, "args": launch.args, "env": {}}
		entry.merge(fields, true)
		var original := JSON.stringify({"mcpServers": {"godot-ai": entry}})
		_write(project_path, original)
		assert_eq(
			McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
			McpClient.Status.CONFIGURED_MISMATCH,
			"a conflicting project transport must remain a mismatch: %s" % str(fields),
		)
		assert_eq(_read(project_path), original, "status must preserve the conflicting project entry")


func test_pi_stdio_exception_does_not_change_other_clients() -> void:
	var launch := _uvx_launch()
	var entry := {"command": launch.command, "args": launch.args, "type": "stdio"}
	for id in ["kilo_code", "omp"]:
		assert_false(
			McpJsonStrategy.verify_entry(McpClientRegistry.get_by_id(id), entry, "http://unused", launch),
			"%s must still reject its legacy type field" % id,
		)
	assert_true(
		McpJsonStrategy.verify_entry(McpClientRegistry.get_by_id("claude_code"), entry, "http://unused", launch),
		"Claude's required stdio discriminator remains valid",
	)
	entry.erase("type")
	assert_false(
		McpJsonStrategy.verify_entry(McpClientRegistry.get_by_id("claude_code"), entry, "http://unused", launch),
		"Claude's transport discriminator is still required",
	)
	var migrated := McpJsonStrategy.build_entry(
		McpClientRegistry.get_by_id("pi"), "http://unused",
		{"type": "http", "url": "http://legacy/mcp", "headers": {}, "env": {"CUSTOM": "keep"}}, launch,
	)
	assert_eq(migrated, {"command": launch.command, "args": launch.args, "env": {"CUSTOM": "keep"}},
		"Pi migration must still remove legacy transport fields and preserve custom environment")


func test_pi_json_strategy_fails_closed_on_project_override() -> void:
	var global_path := _scratch_dir.path_join("pi_global.json")
	var project_path := _scratch_dir.path_join("pi_project.json")
	var stale := {"command": "stale-project", "args": []}
	_write(global_path, JSON.stringify({"mcpServers": {}}))
	_write(project_path, JSON.stringify({"servers": {"godot-ai": stale, "project-other": stale}}))
	var client := _pi_clone(global_path)
	var global_paths := PackedStringArray([global_path])
	client.config_merge_path_templates = {
		"darwin": global_paths,
		"linux": global_paths,
		"windows": global_paths,
	}
	# An absolute path isolates the test while exercising the same project-tier
	# detection used for Pi's cwd-relative `.pi/mcp.json` and `.mcp.json` files.
	client.config_merge_project_paths = PackedStringArray([project_path])
	var launch := _uvx_launch()

	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
	assert_eq(configured.get("status"), "error", "Configure must not guess which project root Pi uses")
	assert_contains(configured.get("message", ""), project_path, "Configure must identify the overriding file")
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
		McpClient.Status.CONFIGURED_MISMATCH,
		"a stale project override must not report configured",
	)
	var manual := McpManualCommand.build(client, "godot-ai", "http://unused", global_path, launch)
	assert_contains(manual, project_path, "manual instructions must point to the sole project override")
	assert_contains(manual, "under \"servers\"", "manual instructions must preserve the project alias")
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "error", "Remove must not mutate an inferred project root")
	assert_contains(removed.get("message", ""), project_path, "Remove must identify the file requiring manual action")
	var unchanged: Dictionary = JSON.parse_string(_read(project_path))
	assert_true(unchanged["servers"].has("godot-ai"), "fail-closed Remove must leave the project file untouched")
	assert_true(unchanged["servers"].has("project-other"), "fail-closed Remove must preserve peers")


func test_prewarm_argv_pins_exact_version_and_exits_via_version_flag() -> void:
	## The pre-warm spawn's whole job is to make `uvx --from godot-ai==<v>`
	## a warm cache hit for the post-update respawn: the argv must pin the
	## exact version and terminate via --version instead of starting a
	## server (#890).
	assert_eq(
		McpClientConfigurator.prewarm_server_package_argv("3.2.0"),
		[
			"--isolated",
			"--no-config",
			"--no-env-file",
			"--no-sources",
			"--no-build",
			"--index-strategy", "first-index",
			"--keyring-provider", "disabled",
			"--exclude-newer", preload("res://addons/godot_ai/utils/uv_resolution_policy.gd").dependency_cutoff(),
			"--exclude-newer-package", "godot-ai=false",
			"--python", ">=3.11,<3.15",
			"--index", "https://pypi.org/simple",
			"--default-index", "https://pypi.org/simple",
			"--find-links", "https://pypi.org/simple/godot-ai/",
			"--from", "godot-ai==3.2.0", "godot-ai", "--version",
		] as Array[String]
	)


func test_prewarm_argv_rejects_empty_and_non_pep440_versions() -> void:
	## The version can originate from a GitHub release tag — anything
	## outside the PEP 440 alphabet must produce no argv at all (no spawn),
	## same as an empty version (#890 review).
	assert_true(McpClientConfigurator.prewarm_server_package_argv("").is_empty())
	assert_true(McpClientConfigurator.prewarm_server_package_argv("   ").is_empty())
	assert_true(
		McpClientConfigurator.prewarm_server_package_argv("3.2.0 --index-url http://evil").is_empty(),
		"whitespace/flag smuggling must be rejected"
	)
	assert_true(
		McpClientConfigurator.prewarm_server_package_argv("3.2.0@https://evil/pkg.whl").is_empty(),
		"direct-reference smuggling must be rejected"
	)
	assert_true(
		McpClientConfigurator.prewarm_server_package_argv("3.2.*").is_empty(),
		"PEP 440 reserves * for prefix-match specifiers — a wildcard would turn the exact pin into a prefix match"
	)


## ----- Configure-time pre-warm planning (#851) -----
#
# The entry Configure writes pins an exact `godot-ai==X`. If uv has never
# built that environment, the first CLIENT spawn builds it (~67 packages) —
# which flashes a terminal window on Windows (#851) and can push the spawn
# past an MCP client's default 30s connect timeout, so the tools look like
# they vanished. Configure pays that cost up front instead. These pin the
# decision only; the plan is pure, so no environment is ever built here.

func _prewarm_overrides(tier: String) -> Dictionary:
	var overrides := {
		"venv_python": "",
		"uvx_path": "",
		"system_path": "",
		"consoleless_python": "C:/Python313/pythonw.exe",
	}
	match tier:
		"dev_venv":
			overrides["venv_python"] = "C:/repo/.venv/Scripts/python.exe"
			overrides["consoleless_python"] = "C:/repo/.venv/Scripts/pythonw.exe"
		"uvx":
			overrides["uvx_path"] = "C:/Tools/uv/uvx.exe"
		"system":
			overrides["system_path"] = "C:/Python313/Scripts/godot-ai.exe"
			overrides["system_version_result"] = {
				"exit_code": 0, "stdout": "godot-ai 3.0.6", "stderr": "",
				"output": "godot-ai 3.0.6", "timed_out": false, "spawn_failed": false,
			}
	return overrides


func test_prewarm_plan_warms_the_uvx_tier_with_the_written_pin() -> void:
	## The warmed version must be exactly the pin the entry carries, or the
	## warm builds an environment the client never launches.
	var plan := McpClientConfigurator.prewarm_attach_plan(
		_context(), _prewarm_overrides("uvx")
	)
	assert_true(bool(plan.get("warm", false)), "the uvx tier must be warmed")
	assert_eq(plan.get("version"), "3.0.6")


func test_prewarm_plan_skips_tiers_with_no_environment_to_build() -> void:
	## dev-venv and system launches run an already-installed package — there
	## is no per-version uv environment, so warming would be pure waste.
	for tier in ["dev_venv", "system"]:
		var plan := McpClientConfigurator.prewarm_attach_plan(
			_context(), _prewarm_overrides(tier)
		)
		assert_false(bool(plan.get("warm", false)), "%s tier must not be warmed" % tier)
		assert_contains(str(plan.get("reason", "")), tier)


func test_prewarm_plan_skips_when_launch_discovery_fails() -> void:
	## No launcher resolved means Configure itself failed; there is nothing
	## to warm and nothing to report.
	var plan := McpClientConfigurator.prewarm_attach_plan(
		_context(), _prewarm_overrides("none")
	)
	assert_false(bool(plan.get("warm", false)))
	assert_contains(str(plan.get("reason", "")), "discovery")


func test_prewarm_plan_strips_local_version_metadata_from_the_pin() -> void:
	## The pin written into the entry drops any `+local` segment, so the
	## warm must drop it identically — otherwise uv resolves a different
	## requirement and the client still cold-starts.
	var context := _context()
	context["plugin_version"] = "3.0.6+dev"
	var plan := McpClientConfigurator.prewarm_attach_plan(
		context, _prewarm_overrides("uvx")
	)
	assert_true(bool(plan.get("warm", false)))
	assert_eq(plan.get("version"), "3.0.6", "the +local segment must be stripped")


func test_prewarm_launch_skips_without_spawning_when_plan_declines() -> void:
	## The wrapper must surface the plan's reason and never reach a spawn.
	var result := McpClientConfigurator.prewarm_attach_launch(
		_context(), McpClientConfigurator.PREWARM_TIMEOUT_MS, _prewarm_overrides("dev_venv")
	)
	assert_true(bool(result.get("skipped", false)), "a declined plan must skip")
	assert_contains(str(result.get("reason", "")), "dev_venv")


func test_prewarm_blocking_skips_when_version_is_unusable() -> void:
	## Same PEP 440 hardening as the fire-and-forget spawn: an unusable pin
	## must skip rather than hand uv something it can reinterpret.
	for bad in ["", "   ", "3.2.*", "3.2.0 --index-url http://evil"]:
		var result := McpClientConfigurator.prewarm_server_package_blocking(bad, 1000)
		assert_true(
			bool(result.get("skipped", false)),
			"version %s must not reach a spawn" % [bad]
		)


func test_prewarm_timeout_budget_exceeds_the_cli_registry_default() -> void:
	## A cold build is expected to take tens of seconds. Reusing the 8s
	## registry budget would kill the warm exactly when it is doing the work
	## this feature exists to do.
	assert_true(
		McpClientConfigurator.PREWARM_TIMEOUT_MS > McpCliExec.DEFAULT_TIMEOUT_MS * 5,
		"pre-warm needs a budget sized for a cold package build"
	)


func _opencode_clone(path: String, tiers: PackedStringArray) -> McpClient:
	## Use the real descriptor so new shape fields, migrations, and the version
	## gate cannot drift out of sync with a hand-copied field list. Only the
	## scratch paths and the gate override are test-specific.
	var client: McpClient = load("res://addons/godot_ai/clients/opencode.gd").new()
	client.id = "opencode_test"
	client.display_name = "OpenCode Test"
	client.config_file_env = ""
	client.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	if tiers.size() > 1:
		client.config_merge_path_templates = {
			"darwin": tiers,
			"linux": tiers,
			"windows": tiers,
			"unix": tiers,
		}
	else:
		client.config_merge_path_templates = {}
	client.config_merge_project_paths = PackedStringArray()
	McpClientVersionGate.set_version_for_test("2.4.3")
	return client


func _pi_clone(path: String) -> McpClient:
	var registered := McpClientRegistry.get_by_id("pi")
	var client := McpClient.new()
	client.id = "pi_test"
	client.display_name = "Pi Test"
	client.config_type = "json"
	client.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	client.server_key_path = registered.server_key_path
	client.set("server_key_path_aliases", registered.get("server_key_path_aliases"))
	client.entry_url_field = registered.entry_url_field
	client.entry_extra_fields = registered.entry_extra_fields.duplicate(true)
	client.entry_initial_fields = registered.entry_initial_fields.duplicate(true)
	client.command_shape = registered.command_shape
	client.command_transport_key = registered.command_transport_key
	client.command_transport_value = registered.command_transport_value
	client.command_initial_fields = registered.command_initial_fields.duplicate(true)
	client.command_legacy_keys = registered.command_legacy_keys
	client.command_legacy_key_exceptions = registered.command_legacy_key_exceptions.duplicate(true)
	client.command_user_fields = registered.command_user_fields
	client.command_timeout_fields = registered.command_timeout_fields
	client.command_env_legacy_keys = registered.command_env_legacy_keys
	return client


func _claude_cli_clone(path: String) -> McpClient:
	var registered := McpClientRegistry.get_by_id("claude_code")
	var client := McpClient.new()
	client.id = "claude_code_test"
	client.display_name = "Claude Code Test"
	client.config_type = "cli"
	client.cli_names = PackedStringArray(["definitely-missing-claude-xyz"])
	client.cli_register_template = registered.cli_register_template
	client.cli_unregister_template = registered.cli_unregister_template
	client.cli_status_args = registered.cli_status_args
	client.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	client.server_key_path = PackedStringArray(["mcpServers"])
	client.entry_extra_fields = registered.entry_extra_fields.duplicate(true)
	client.command_shape = registered.command_shape
	client.command_transport_key = registered.command_transport_key
	client.command_transport_value = registered.command_transport_value
	client.command_legacy_keys = registered.command_legacy_keys
	client.command_user_fields = registered.command_user_fields
	return client


func _grok_clone(path: String) -> McpClient:
	var registered := McpClientRegistry.get_by_id("grok")
	var client := McpClient.new()
	client.id = "grok_test"
	client.display_name = "Grok Test"
	client.config_type = "toml"
	client.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	client.toml_section_path = registered.toml_section_path
	client.toml_legacy_section_aliases = registered.toml_legacy_section_aliases
	client.command_shape = registered.command_shape
	client.command_legacy_keys = registered.command_legacy_keys
	client.command_initial_fields = registered.command_initial_fields.duplicate(true)
	client.command_user_fields = registered.command_user_fields
	client.command_timeout_fields = registered.command_timeout_fields
	return client


func _context(exclusions: String = "") -> Dictionary:
	return {
		"http_port": 8123,
		"ws_port": 9623,
		"excluded_domains": exclusions,
		"plugin_version": "3.0.6",
		"allow_dev_venv": true,
		"platform": "Windows",
		"server_url": "http://127.0.0.1:8123/mcp",
	}


func _uvx_launch(exclusions: String = "") -> Dictionary:
	return McpClientConfigurator.resolve_attach_launch(
		_context(exclusions),
		{
			"venv_python": "",
			"uvx_path": "C:/Tools/uv/uvx.exe",
			"system_path": "",
			"consoleless_python": "C:/Python313/pythonw.exe",
		},
	)


func _probe(stdout: String) -> Dictionary:
	return {"exit_code": 0, "stdout": stdout, "timed_out": false, "spawn_failed": false}


func _resolve_on_worker(context: Dictionary, overrides: Dictionary) -> Dictionary:
	return McpClientConfigurator.resolve_attach_launch(context, overrides)


func _codex_client(path: String) -> McpClient:
	var registered := McpClientRegistry.get_by_id("codex")
	var client := McpClient.new()
	client.id = "codex_test"
	client.display_name = "Codex Test"
	client.config_type = "toml"
	client.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	client.toml_section_path = registered.toml_section_path
	client.toml_legacy_section_aliases = registered.toml_legacy_section_aliases
	client.command_shape = registered.command_shape
	client.command_legacy_keys = registered.command_legacy_keys
	client.command_initial_fields = registered.command_initial_fields.duplicate(true)
	client.command_user_fields = registered.command_user_fields
	client.command_timeout_fields = registered.command_timeout_fields
	return client


func _write(path: String, content: String) -> void:
	var file := FileAccess.open(path, FileAccess.WRITE)
	assert_true(file != null, "could not write scratch config: %s" % path)
	file.store_string(content)
	file.close()


func _read(path: String) -> String:
	var file := FileAccess.open(path, FileAccess.READ)
	assert_true(file != null, "could not read scratch config: %s" % path)
	var content := file.get_as_text()
	file.close()
	return content


func test_legacy_no_cutoff_client_migrates_only_with_matching_backup_policy() -> void:
	_check_previous_cutoff_migration("")


func test_old_cutoff_client_migrates_only_with_matching_backup_policy() -> void:
	_check_previous_cutoff_migration("2025-01-02T03:04:05Z")


## An entry left at 4.0.1 when this editor goes from 4.0.2 to 4.0.3: either an
## update missed it, or (as 4.0.2 from 4.0.1) another project moved it first.
func test_entry_left_behind_by_an_earlier_update_is_still_recognized() -> void:
	var path := _scratch_dir.path_join("missed-update.toml")
	var client := _codex_client(path)
	client.id = "missed_update_fixture"
	var context := _context("audio")
	context.plugin_version = "4.0.3"
	var discovery := _prewarm_overrides("uvx")
	var cached := {}
	McpClientConfigurator._attach_launch_cache_mutex.lock()
	for version in ["4.0.1", "4.0.3", "4.0.4", "3.9.9"]:
		var at := context.duplicate(true)
		at.plugin_version = version
		var key := McpClientConfigurator._attach_launch_cache_key(at)
		cached[key] = McpClientConfigurator._attach_launch_cache.get(key)
		McpClientConfigurator._attach_launch_cache[key] = McpClientConfigurator.resolve_attach_launch(at, discovery)
	McpClientConfigurator._attach_launch_cache_mutex.unlock()
	McpClientRegistry._by_id[client.id] = client

	var old_context := context.duplicate(true)
	old_context.plugin_version = "4.0.1"
	var old_launch := McpClientConfigurator.resolve_attach_launch(old_context, discovery)
	old_launch.args[old_launch.args.find("--exclude-newer") + 1] = "2025-01-02T03:04:05Z"
	assert_eq(McpTomlStrategy.configure(client, "godot-ai", "", old_launch).get("status"), "ok")
	var original := _read(path)
	context.previous_dependency_policy = {"known": true, "cutoff": "2025-02-02T03:04:05Z", "python": ""}
	assert_false(McpClientConfigurator.entry_drift_is_version_pin_only(client.id, "4.0.2", context))
	assert_true(_missed_update(client.id, "4.0.2", context), "an older release's own entry")
	assert_true(_missed_update(client.id, "4.0.0", context), "another project already moved it past 4.0.0")
	assert_false(_missed_update(client.id, "4.0.1", context), "the replaced release is judged by its recorded policy")
	assert_false(_missed_update(client.id, "", context), "nothing was replaced")
	assert_eq(_read(path), original, "the check is read-only")
	for changed in [
		original.replace("8123", "8124"),
		original.replace("audio", "particle"),
		original.replace("https://pypi.org/simple", "https://foreign.example/simple"),
		original.replace("2025-01-02T03:04:05Z", "yesterday"),
		original.replace(">=3.11,<3.15", "3.12"),
		original.replace("godot-ai==4.0.1", "godot-ai==4.0.4"),
		original.replace("godot-ai==4.0.1", "godot-ai==3.9.9"),
		original.replace("godot-ai==4.0.1", "foreign-package==4.0.1"),
	]:
		assert_ne(changed, original)
		_write(path, changed)
		assert_false(_missed_update(client.id, "4.0.2", context), changed)

	McpClientRegistry._by_id.erase(client.id)
	McpClientConfigurator._attach_launch_cache_mutex.lock()
	for key in cached:
		if cached[key] == null:
			McpClientConfigurator._attach_launch_cache.erase(key)
		else:
			McpClientConfigurator._attach_launch_cache[key] = cached[key]
	McpClientConfigurator._attach_launch_cache_mutex.unlock()


func _missed_update(id: String, from_version: String, context: Dictionary) -> bool:
	var details := McpClientConfigurator.check_status_details_for_url_with_cli_path(
		id, context.server_url, "", context
	)
	return McpClientConfigurator.entry_missed_earlier_update(
		id, from_version, details.get("launch_values", PackedStringArray()), context
	)


func _check_previous_cutoff_migration(cutoff: String) -> void:
	var path := _scratch_dir.path_join("cutoff-migration.toml")
	var client := _codex_client(path)
	client.id = "cutoff_migration_fixture"
	var context := _context("audio")
	context.plugin_version = "4.0.1"
	context.telemetry_enabled = false
	var old_context := context.duplicate(true)
	old_context.plugin_version = "4.0.0"
	var discovery := _prewarm_overrides("uvx")
	var launch := McpClientConfigurator.resolve_attach_launch(context, discovery)
	var old_launch := McpClientConfigurator.resolve_attach_launch(old_context, discovery)
	# Build the fixture independently from the production previous-policy helper.
	var index: int = old_launch.args.find("--exclude-newer")
	if cutoff.is_empty():
		old_launch.args.remove_at(index + 1)
		old_launch.args.remove_at(index)
		index = old_launch.args.find("--exclude-newer-package")
		old_launch.args.remove_at(index + 1)
		old_launch.args.remove_at(index)
	else:
		old_launch.args[index + 1] = cutoff
	# Releases before 4.4.2 launched without --python (#1244).
	index = old_launch.args.find("--python")
	old_launch.args.remove_at(index + 1)
	old_launch.args.remove_at(index)
	assert_eq(McpTomlStrategy.configure(client, "godot-ai", "", old_launch).get("status"), "ok")
	var original := _read(path)
	var registry_had := McpClientRegistry._by_id.has(client.id)
	var registry_prior: Variant = McpClientRegistry._by_id.get(client.id)
	McpClientRegistry._by_id[client.id] = client
	var cached_before := {}
	var cached_missing: Array[String] = []
	McpClientConfigurator._attach_launch_cache_mutex.lock()
	for ctx in [context, old_context]:
		var key := McpClientConfigurator._attach_launch_cache_key(ctx)
		if McpClientConfigurator._attach_launch_cache.has(key):
			cached_before[key] = McpClientConfigurator._attach_launch_cache[key]
		else:
			cached_missing.append(key)
		McpClientConfigurator._attach_launch_cache[key] = McpClientConfigurator.resolve_attach_launch(ctx, discovery)
	McpClientConfigurator._attach_launch_cache_mutex.unlock()
	assert_false(McpClientConfigurator.entry_drift_is_version_pin_only(client.id, "4.0.0", context), "unknown backup cannot authorize cutoff migration")
	assert_eq(_read(path), original)
	context.previous_dependency_policy = {"known": true, "cutoff": cutoff, "python": ""}
	assert_true(McpClientConfigurator.entry_drift_is_version_pin_only(client.id, "4.0.0", context), "exact previous launch is recognized from actual file contents")
	assert_eq(_read(path), original, "the eligibility check is read-only")
	for changed in [
		original.replace("8123", "8124"),
		original.replace("https://pypi.org/simple", "https://foreign.example/simple"),
		original.replace("godot-ai==4.0.0", "foreign-package==4.0.0"),
		original.replace("--disable-telemetry", "--foreign-option"),
		original.replace("audio", "particle"),
	]:
		assert_ne(changed, original)
		_write(path, changed)
		assert_false(McpClientConfigurator.entry_drift_is_version_pin_only(client.id, "4.0.0", context), "foreign drift remains ineligible")
		assert_eq(_read(path), changed, "refusal must preserve bytes")
	_write(path, original)
	context.previous_dependency_policy = {"known": true, "cutoff": "2024-01-02T03:04:05Z", "python": ""}
	assert_false(McpClientConfigurator.entry_drift_is_version_pin_only(client.id, "4.0.0", context), "another valid cutoff is still drift")
	context.previous_dependency_policy = {"known": true, "cutoff": cutoff, "python": ""}
	var written := McpClientConfigurator.configure(client.id, context.server_url, context)
	assert_eq(written.get("status"), "ok")
	assert_eq(McpTomlStrategy.check_status(client, "godot-ai", "", launch), McpClient.Status.CONFIGURED)
	var updated := _read(path)
	assert_contains(updated, "godot-ai==4.0.1")
	assert_contains(updated, preload("res://addons/godot_ai/utils/uv_resolution_policy.gd").dependency_cutoff())
	assert_contains(updated, "godot-ai=false")
	assert_contains(updated, ">=3.11,<3.15")
	assert_contains(updated, "--disable-telemetry")
	McpClientConfigurator._attach_launch_cache_mutex.lock()
	for key in cached_missing:
		McpClientConfigurator._attach_launch_cache.erase(key)
	for key in cached_before:
		McpClientConfigurator._attach_launch_cache[key] = cached_before[key]
	McpClientConfigurator._attach_launch_cache_mutex.unlock()
	if registry_had:
		McpClientRegistry._by_id[client.id] = registry_prior
	else:
		McpClientRegistry._by_id.erase(client.id)
