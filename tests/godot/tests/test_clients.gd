@tool
extends McpTestSuite

const ClientHandler := preload("res://addons/godot_ai/handlers/client_handler.gd")
const ClientBaseScript := preload("res://addons/godot_ai/clients/_base.gd")
const ClientMutationLock := preload("res://addons/godot_ai/utils/client_mutation_lock.gd")

## Tests for the client configuration registry + strategies.
##
## Per-client production paths point at real config files on the user's
## machine — we never touch those here. Instead we build synthetic McpClient
## descriptors with path_templates pointing inside user:// and exercise the
## JSON / TOML / facade behaviour against scratch files.

var _handler: ClientHandler
var _scratch_dir: String
## Snapshot the user's live port overrides at suite entry so our
## per-test set/clear dance doesn't leave the editor pointing at the wrong
## port if a test fails mid-flight.
##
## Presence is tracked alongside value for each key: a `null` snapshot means
## "no such setting", and writing the default back into it would leave the
## suite having *created* an EditorSetting it found absent. Same idiom as
## test_allow_hosts.gd and test_dock.gd's Developer mode test.
var _had_http_port_setting := false
var _saved_http_port: Variant = null
var _had_ws_port_setting := false
var _saved_ws_port: Variant = null
var _had_v4_endpoint_ports := false
var _saved_v4_endpoint_ports: Variant = null
## Same reason as the ports: these tests drive godot_ai/mcp_client_scope
## through its valid and invalid values and must not leave the editor
## registering at a scope the user never chose.
var _had_client_scope_setting := false
var _saved_client_scope: Variant = null


class _StatusOwner:
	var requests: Array[String] = []
	var accept := true

	func request_mcp_status(request_id: String) -> bool:
		requests.append(request_id)
		return accept


class _ActionOwner:
	var requests: Array[Dictionary] = []
	var accept := true

	func request_mcp_action(request_id: String, client_id: String, action: String) -> Dictionary:
		requests.append({"request_id": request_id, "client_id": client_id, "action": action})
		if not accept:
			return {"ok": false, "error": "action owner is busy"}
		return {"ok": true, "deferred_timeout_ms": 80000}


func suite_name() -> String:
	return "clients"


func suite_setup(_ctx: Dictionary) -> void:
	_handler = ClientHandler.new()
	_scratch_dir = OS.get_user_data_dir().path_join("mcp_client_tests")
	DirAccess.make_dir_recursive_absolute(_scratch_dir)
	var es := EditorInterface.get_editor_settings()
	if es != null:
		_had_http_port_setting = es.has_setting(McpSettings.SETTING_HTTP_PORT)
		if _had_http_port_setting:
			_saved_http_port = es.get_setting(McpSettings.SETTING_HTTP_PORT)
		_had_ws_port_setting = es.has_setting(McpClientConfigurator.SETTING_WS_PORT)
		if _had_ws_port_setting:
			_saved_ws_port = es.get_setting(McpClientConfigurator.SETTING_WS_PORT)
		_had_v4_endpoint_ports = es.has_setting(McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS)
		if _had_v4_endpoint_ports:
			_saved_v4_endpoint_ports = es.get_setting(McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS)
			if _saved_v4_endpoint_ports is Dictionary or _saved_v4_endpoint_ports is Array:
				_saved_v4_endpoint_ports = _saved_v4_endpoint_ports.duplicate(true)
		_had_client_scope_setting = es.has_setting(McpSettings.SETTING_CLIENT_SCOPE)
		if _had_client_scope_setting:
			_saved_client_scope = es.get_setting(McpSettings.SETTING_CLIENT_SCOPE)


func suite_teardown() -> void:
	# Best-effort cleanup of scratch files. user:// is writable so the dir
	# stays around for the next run; only the JSON / TOML files matter.
	for f in DirAccess.get_files_at(_scratch_dir):
		DirAccess.remove_absolute(_scratch_dir.path_join(f))
	_restore_port_settings()


## Every test starts outside Flatpak, whatever the editor running the suite is
## in. The scratch files live under user:// and /tmp, and inside a real
## sandbox /tmp is the sandbox's own, so the write gate would refuse tests
## that have nothing to do with it. The Flatpak tests stand in the sandbox
## they need.
func setup() -> void:
	McpPathTemplate._set_flatpak_info_for_test("")


func teardown() -> void:
	McpPathTemplate._set_flatpak_info_for_test(null)
	McpClientVersionGate.clear_version_for_test()
	OS.unset_environment("OPENCODE_CONFIG_TEST")


# ----- registry sanity -----

func test_registry_loads_all_clients() -> void:
	var ids := McpClientRegistry.ids()
	assert_eq(
		ids.size(),
		McpClientRegistry._CLIENT_SCRIPT_PATHS.size(),
		"Every registered client script must load; got %d of %d" % [ids.size(), McpClientRegistry._CLIENT_SCRIPT_PATHS.size()]
	)
	# Each existing client must remain registered for behaviour parity.
	for required in ["claude_code", "claude_desktop", "codex", "grok", "antigravity", "zoo_code", "hermes", "pi", "deepseek_harness", "codebuddy", "omp"]:
		assert_true(McpClientRegistry.has_id(required), "Missing client: %s" % required)


func test_grok_client_toml_descriptor() -> void:
	var client := McpClientRegistry.get_by_id("grok")
	assert_true(client != null, "grok client must be registered")
	assert_eq(client.display_name, "Grok Build")
	assert_eq(client.config_type, "toml")
	assert_eq(
		String(client.path_template.get("unix", "")),
		"~/.grok/config.toml",
		"Grok Build config path must be ~/.grok/config.toml"
	)
	assert_eq(client.toml_section_path.size(), 2)
	assert_eq(String(client.toml_section_path[0]), "mcp_servers")
	assert_eq(String(client.toml_section_path[1]), "godot-ai")


func test_pypi_pin_strips_local_build_metadata() -> void:
	## PEP 440 local version tags must not be sent to uvx/PyPI.
	assert_eq(McpClientConfigurator._pypi_pin_version("3.0.2+local.1"), "3.0.2")
	assert_eq(McpClientConfigurator._pypi_pin_version("3.0.2+grok.2"), "3.0.2")
	assert_eq(McpClientConfigurator._pypi_pin_version("3.0.2"), "3.0.2")
	## Pre-release segments stay intact (only '+' local metadata is stripped).
	assert_eq(McpClientConfigurator._pypi_pin_version("3.1.0-rc1"), "3.1.0-rc1")
	assert_eq(McpClientConfigurator._pypi_pin_version("  1.2.3+dev  "), "1.2.3")


func test_resolve_addons_realpath_non_empty() -> void:
	## Always returns a usable absolute path for res://addons/godot_ai
	## (logical path, or junction/symlink target when linked).
	var path := McpClientConfigurator.resolve_addons_realpath()
	assert_false(path.is_empty(), "resolve_addons_realpath must not be empty in tests/godot")
	assert_true(
		path.contains("godot_ai"),
		"resolved path should name the godot_ai addons dir, got: %s" % path
	)


func test_registry_ids_are_unique() -> void:
	var seen := {}
	for id in McpClientRegistry.ids():
		assert_false(seen.has(id), "Duplicate client id: %s" % id)
		seen[id] = true
	assert_gt(seen.size(), 0)


func test_windsurf_rebrand_to_devin_desktop() -> void:
	## #623: Windsurf was rebranded to Devin Desktop by Cognition (June 2026).
	## The registry id must stay "windsurf" (stable key for configured-status
	## lookups) and the config path is unchanged — migrated installs keep
	## ~/.codeium/windsurf/mcp_config.json. Only the display name and docs
	## URL changed. Pin the exact path templates so base-path drift (not
	## just a suffix change) fails loudly.
	var client := McpClientRegistry.get_by_id("windsurf")
	assert_true(client != null, "windsurf id must remain registered after #623 rebrand")
	assert_eq(client.display_name, "Devin Desktop (Windsurf)")
	assert_eq(
		String(client.path_template.get("unix", "")),
		"~/.codeium/windsurf/mcp_config.json",
		"windsurf unix config path must stay exactly ~/.codeium/windsurf/mcp_config.json (#623)"
	)
	assert_eq(
		String(client.path_template.get("windows", "")),
		"$USERPROFILE/.codeium/windsurf/mcp_config.json",
		"windsurf windows config path must stay exactly $USERPROFILE/.codeium/windsurf/mcp_config.json (#623)"
	)


func test_every_client_has_required_fields() -> void:
	for client in McpClientRegistry.all():
		assert_true(not client.id.is_empty(), "Client missing id: %s" % client)
		assert_true(not client.display_name.is_empty(), "%s missing display_name" % client.id)
		assert_contains(["json", "toml", "yaml", "cli", "dsh"], client.config_type, "%s has unexpected config_type %s" % [client.id, client.config_type])
		if client.config_type == "json":
			assert_gt(client.server_key_path.size(), 0, "%s missing server_key_path" % client.id)
		elif client.config_type == "yaml":
			## The YAML strategy reads the block name from server_key_path[0]
			## and writes the url under entry_url_field — both must be set.
			assert_gt(client.server_key_path.size(), 0, "%s yaml client missing server_key_path" % client.id)
			assert_true(not client.entry_url_field.is_empty(), "%s yaml client missing entry_url_field" % client.id)
		elif client.config_type == "dsh":
			## The DeepSeek Harness strategy writes a loader `insert` row into
			## the home patch file the path_template resolves to; it only
			## supports the stdio attach bridge, so the transport pin is
			## load-bearing.
			assert_gt(client.path_template.size(), 0, "%s dsh client missing path_template" % client.id)
			assert_eq(client.command_shape, McpClient.CommandShape.FLAT, "%s dsh client must use the FLAT command shape" % client.id)
			assert_eq(String(client.command_transport_key), "transport", "%s dsh client must pin the transport key" % client.id)
			assert_eq(String(client.command_transport_value), "stdio", "%s dsh client must pin transport to stdio" % client.id)
		elif client.config_type == "cli":
			assert_gt(client.cli_names.size(), 0, "%s cli client missing cli_names" % client.id)
			assert_gt(client.cli_register_template.size(), 0, "%s cli client missing cli_register_template" % client.id)
		elif client.config_type == "toml":
			assert_gt(client.toml_section_path.size(), 0, "%s toml client missing toml_section_path" % client.id)
			if client.command_shape != McpClient.CommandShape.NONE:
				continue
			assert_gt(client.toml_body_template.size(), 0, "%s toml client missing toml_body_template" % client.id)
			## #711: check_status parses a literal `url = "..."` line and
			## configure's initial-vs-pinned split keys on the {url}
			## placeholder — a template without that exact line shape would
			## silently break both. Pin the contract per descriptor.
			var has_url_line := false
			for template_line in client.toml_body_template:
				var line_text := String(template_line)
				if line_text.strip_edges().begins_with("url =") and line_text.contains("{url}"):
					has_url_line = true
					break
			assert_true(
				has_url_line,
				"%s toml_body_template must carry a `url = ...{url}...` line — check_status parses it" % client.id
			)


func test_config_path_facade_matches_client_descriptors() -> void:
	for client in McpClientRegistry.all():
		assert_eq(
			McpClientConfigurator.config_path(client.id),
			client.resolved_config_path(),
			"%s config_path facade must mirror resolved_config_path" % client.id
		)


func test_config_path_facade_handles_unknown_and_file_clients() -> void:
	assert_eq(McpClientConfigurator.config_path("__missing_client__"), "")
	var cursor_path := McpClientConfigurator.config_path("cursor")
	assert_false(cursor_path.is_empty(), "Cursor should expose a JSON config file path")
	assert_true(cursor_path.ends_with("mcp.json"), "Cursor config should resolve to mcp.json, got %s" % cursor_path)


func test_config_path_facade_returns_empty_for_pure_cli_client() -> void:
	## Decoupled from any specific registered client (#kimi-mcp-json): a "pure
	## CLI" client is any descriptor with config_type "cli" and no JSON
	## fallback (empty path_template / server_key_path). kimi_code used to be
	## the only example in the registry until it moved to config_type "json"
	## — see test_kimi_code_client_json_descriptor.
	##
	## config_path() resolves through ClientRegistry.get_by_id(id), so an
	## unregistered synthetic McpClient never reaches its descriptor logic at
	## all — it would just retrace the unknown-id path already covered by
	## test_config_path_facade_handles_unknown_and_file_clients. Discover a
	## real registered pure-CLI client instead, and skip with a clear reason
	## if none currently exists.
	var pure_cli_id := ""
	for id in McpClientConfigurator.client_ids():
		var client := McpClientRegistry.get_by_id(String(id))
		if client != null and client.config_type == "cli" and not client.has_json_fallback():
			pure_cli_id = String(id)
			break
	if pure_cli_id.is_empty():
		skip("No registered pure CLI client (config_type \"cli\" with no JSON fallback) is available")
		return
	assert_eq(McpClientConfigurator.config_path(pure_cli_id), "")


func test_kimi_code_client_json_descriptor() -> void:
	## Regression guard: Kimi Code has no `mcp` CLI subcommand (verified
	## against v0.28.1 — `kimi mcp` falls through to the root --help). Servers
	## are managed via ~/.kimi-code/mcp.json instead (see
	## moonshotai.github.io/kimi-code/en/customization/mcp). The previous
	## descriptor ran `kimi mcp add --transport http ...`, which always failed
	## with "error: unknown option '--transport'" since that verb doesn't
	## exist. Pin the JSON shape so a future revert reintroduces the failure
	## loudly here instead of silently at Configure time.
	var client := McpClientRegistry.get_by_id("kimi_code")
	assert_true(client != null, "kimi_code must remain registered")
	assert_eq(client.config_type, "json")
	assert_eq(
		String(client.path_template.get("unix", "")),
		"~/.kimi-code/mcp.json",
		"Kimi Code config path must be ~/.kimi-code/mcp.json"
	)
	assert_eq(
		String(client.path_template.get("windows", "")),
		"~/.kimi-code/mcp.json",
		"Kimi Code config path must be ~/.kimi-code/mcp.json on Windows too"
	)
	assert_eq(client.server_key_path.size(), 1)
	assert_eq(String(client.server_key_path[0]), "mcpServers")
	assert_eq(client.entry_extra_fields.get("transport"), "http")


func test_opencode_client_declares_json_then_jsonc_merge_tiers() -> void:
	var client := McpClientRegistry.get_by_id("opencode")
	assert_true(client != null, "OpenCode descriptor must be registered")
	if client == null:
		return
	var merge_templates: Dictionary = client.get("config_merge_path_templates")
	assert_false(merge_templates.is_empty(), "OpenCode must declare its merge tiers (#1011)")
	var merge_key := McpPathTemplate.platform_key(merge_templates)
	assert_false(merge_key.is_empty(), "OpenCode merge tiers must support this platform")
	if not merge_key.is_empty():
		var merge_paths: PackedStringArray = merge_templates[merge_key]
		assert_eq(merge_paths.size(), 2)
		if merge_paths.size() == 2:
			assert_true(String(merge_paths[0]).ends_with("/opencode.json"))
			assert_true(String(merge_paths[1]).ends_with("/opencode.jsonc"), "jsonc is the winning tier")


func test_pi_client_json_descriptor() -> void:
	## Regression guard: pi uses the `pi-codemode-mcp` extension to talk to
	## MCP servers, which reads definitions from ~/.pi/agent/mcp.json (first
	## merge tier; ~/.pi/agent/.mcp.json, .pi/mcp.json, .mcp.json merge after).
	## Documented at github.com/mitsuhiko/pi-codemode-mcp README "Configuration
	## files" section. There is no `pi mcp add` subcommand — earlier JSON-shape
	## descriptors that called one failed silently with "unknown subcommand",
	## and a CLI-shape descriptor would have the same fate. Pin the JSON shape
	## so a future revert reintroduces the failure loudly here instead of at
	## Configure time. Pi selects transport from `command` vs `url` and ignores
	## `type`; keep command_transport_key unset so generated stdio entries remain
	## canonical and typeless.
	var client := McpClientRegistry.get_by_id("pi")
	assert_true(client != null, "pi must remain registered")
	assert_eq(client.config_type, "json")
	assert_eq(
		String(client.path_template.get("unix", "")),
		"~/.pi/agent/mcp.json",
		"Pi config path must be ~/.pi/agent/mcp.json"
	)
	assert_eq(
		String(client.path_template.get("windows", "")),
		"$USERPROFILE/.pi/agent/mcp.json",
		"Pi config path must use $USERPROFILE on Windows"
	)
	assert_true(client.detect_paths.has("~/.pi/agent/mcp.json"))
	assert_true(client.detect_paths.has("$USERPROFILE/.pi/agent/mcp.json"))
	assert_eq(client.server_key_path.size(), 1)
	assert_eq(String(client.server_key_path[0]), "mcpServers")
	var server_key_path_aliases: Array = client.get("server_key_path_aliases")
	assert_eq(server_key_path_aliases.size(), 2)
	if server_key_path_aliases.size() == 2:
		assert_eq(server_key_path_aliases[0], PackedStringArray(["mcp-servers"]))
		assert_eq(server_key_path_aliases[1], PackedStringArray(["servers"]))
	var merge_templates: Dictionary = client.get("config_merge_path_templates")
	assert_false(merge_templates.is_empty(), "Pi must declare its ordered global merge tiers")
	var merge_key := McpPathTemplate.platform_key(merge_templates)
	assert_false(merge_key.is_empty(), "Pi merge tiers must support this platform")
	if not merge_key.is_empty():
		var merge_paths: PackedStringArray = merge_templates[merge_key]
		assert_eq(merge_paths.size(), 2)
		if merge_paths.size() == 2:
			assert_true(String(merge_paths[0]).ends_with("/mcp.json"))
			assert_true(String(merge_paths[1]).ends_with("/.mcp.json"))
	assert_eq(
		client.get("config_merge_project_paths"),
		PackedStringArray([".pi/mcp.json", ".mcp.json"]),
		"Pi project tiers must match upstream load order",
	)
	assert_eq(client.entry_url_field, "url")
	assert_eq(client.command_shape, McpClient.CommandShape.FLAT)
	var expected_legacy := PackedStringArray(["url", "headers", "type"])
	assert_eq(client.command_legacy_keys, expected_legacy)
	assert_true(
		client.command_user_fields.has("env"),
		"Pi's command_user_fields must preserve `env`"
	)
	assert_true(
		client.command_transport_key.is_empty(),
		"Pi stdio entries must remain typeless"
	)
	assert_true(
		client.command_transport_value == null or str(client.command_transport_value) == "",
		"Pi stdio entries must not emit a transport discriminator value"
	)
	assert_eq(
		client.entry_initial_fields.size(),
		0,
		"Pi documents no seed defaults; entry_initial_fields must stay empty"
	)


func test_descriptors_are_data_only() -> void:
	## #229 race-surface guard: every shipped descriptor must be pure data.
	## A worker thread walking a Callable on a hot-reloadable per-client `.gd`
	## file is what blew up in the issue — when the bytecode swaps under the
	## running thread, the IP walks off a cliff (Opcode: 0, Bad address
	## index, signal 11). Removing all Callable-typed fields on descriptors
	## reduces the worker's GDScript-IP exposure to the strategy files alone,
	## which churn far less. It also makes #192's stale-Callable workaround
	## obsolete: nothing to go stale.
	##
	## If this test fails, you almost certainly added a Callable field to
	## either McpClient (`_base.gd`) or one of the per-client descriptors.
	## Move the logic into the matching strategy and supply declarative data
	## (PackedStringArray template, Dictionary, scalar) on the descriptor
	## instead. See `_base.gd` doc-comment for the rationale.
	for client in McpClientRegistry.all():
		var props := client.get_property_list()
		for prop in props:
			# Skip script/internal properties — only inspect user-defined fields.
			if (prop.usage & PROPERTY_USAGE_SCRIPT_VARIABLE) == 0:
				continue
			var prop_name: String = prop.name
			var value = client.get(prop_name)
			var crumb: String = _find_callable(value, "%s.%s" % [client.id, prop_name])
			assert_true(
				crumb.is_empty(),
				"%s — descriptors must be data-only (issue #229)" % crumb,
			)


## Recursively walk a Variant looking for a Callable — top-level OR nested
## inside a Dictionary / Array. Returns the breadcrumb path of the offending
## field (e.g. "claude_desktop.entry_extra_fields[\"hook\"]") on hit, or "" on
## clean. Catches `entry_extra_fields = {"hook": Callable()}`-style sneaks
## that a top-level type check would miss.
func _find_callable(value: Variant, breadcrumb: String) -> String:
	if value is Callable:
		return breadcrumb
	if value is Dictionary:
		for k in value:
			var hit := _find_callable(value[k], "%s[%s]" % [breadcrumb, JSON.stringify(k)])
			if not hit.is_empty():
				return hit
	elif value is Array:
		for i in value.size():
			var hit := _find_callable(value[i], "%s[%d]" % [breadcrumb, i])
			if not hit.is_empty():
				return hit
	return ""


func test_status_label_callable_via_preload_alias() -> void:
	## Regression for #444: calling `status_label` on `McpClient` through a
	## `const ... := preload(...)` alias parses on stricter Godot versions.
	## Before the fix, the parser flagged
	##   `Invalid argument for "status_label()": argument 1 should be "Status"
	##    but is "McpClient.Status".`
	## because the parameter type was declared as the unqualified `Status`
	## (local-scope enum in `_base.gd`) while the argument resolved through
	## the preload alias as `McpClient.Status`. A parse failure in
	## `client_configurator.gd` then cascaded into runtime "Nonexistent
	## function" errors for `ensure_settings_registered` and
	## `startup_trace_enabled` at plugin enable.
	##
	## This test fails to *load* (caught by the runner's load_errors path) if
	## the parser regression returns, so even reaching `run_test()` here
	## proves the surface is intact. The asserts below additionally pin the
	## label values that agents pattern-match against.
	var via_alias_value: ClientBaseScript.Status = ClientBaseScript.Status.CONFIGURED
	assert_eq(ClientBaseScript.status_label(via_alias_value), "configured")
	assert_eq(ClientBaseScript.status_label(ClientBaseScript.Status.NOT_CONFIGURED), "not_configured")
	assert_eq(ClientBaseScript.status_label(ClientBaseScript.Status.CONFIGURED_MISMATCH), "configured_mismatch")
	assert_eq(ClientBaseScript.status_label(ClientBaseScript.Status.ERROR), "error")
	# And the class_name namespace form keeps working too.
	assert_eq(McpClient.status_label(McpClient.Status.CONFIGURED), "configured")


func test_every_client_has_manual_command() -> void:
	for client_id in McpClientConfigurator.client_ids():
		var cmd := McpClientConfigurator.manual_command(client_id)
		assert_true(not cmd.is_empty(), "%s missing manual command" % client_id)


func test_manual_command_escapes_backslashes_in_paths() -> void:
	## Regression: `_format_value` used to interpolate strings with bare `"..."`
	## quoting, so a Windows uvx path like `C:\Users\foo\uvx.exe` rendered as
	## `"C:\Users\foo\uvx.exe"` — invalid JSON, unsafe to paste into a config
	## file. The fix routes leaf strings through `JSON.stringify`, which
	## escapes backslashes / quotes / newlines per the JSON spec.
	##
	## Build a synthetic flat-bridge client with a path containing every
	## hazardous char so the inline JSON the manual command emits parses
	## back without errors.
	var config_path := _scratch_dir.path_join("manual_escape.json")
	_remove_if_exists(config_path)
	var client := McpClient.new()
	client.id = "manual_escape_test"
	client.display_name = "Escape Test"
	client.config_type = "json"
	client.path_template = {"darwin": config_path, "windows": config_path, "linux": config_path, "unix": config_path}
	client.server_key_path = PackedStringArray(["mcpServers"])
	client.command_shape = McpClient.CommandShape.FLAT
	client.command_initial_fields = {
		"hint": "say \"hello\"\nworld",
	}
	var launch := {
		"ok": true,
		"command": "C:\\Users\\foo bar\\uvx.exe",
		"args": ["godot-ai", "attach"],
	}

	var manual := McpManualCommand.build(
		client, "godot-ai", "http://x", config_path, launch
	)
	# Extract the JSON object body — everything from the first `{` after the
	# entry key onwards to the matching trailing `}`.
	var first_brace := manual.find("{")
	assert_gt(first_brace, 0, "manual command should contain a JSON-ish entry")
	if first_brace <= 0:
		return
	var entry_text := manual.substr(first_brace)
	var parsed = JSON.parse_string(entry_text)
	assert_true(
		parsed is Dictionary,
		"manual-command entry must be valid JSON; got: %s" % entry_text,
	)
	if not parsed is Dictionary:
		return
	assert_eq(parsed.get("command"), "C:\\Users\\foo bar\\uvx.exe")
	assert_eq(parsed.get("hint"), "say \"hello\"\nworld")
	assert_eq(parsed.get("args"), ["godot-ai", "attach"])
	assert_false(parsed.has("url"), "v4 manual instructions must not expose the backend URL")


# ----- server launch mode -----


func test_invalidate_cli_cache_clears_all_entries() -> void:
	McpCliFinder.invalidate()
	var miss := McpCliFinder.find(["mcp_test_definitely_no_such_cli_xyz"])
	assert_eq(miss, "")
	assert_true(McpCliFinder._searched.size() > 0)
	McpClientVersionGate.clear_cache()
	McpClientVersionGate.version_for(PackedStringArray(["mcp_test_definitely_no_such_opencode_cli_xyz"]))
	assert_true(McpClientVersionGate._cache.size() > 0, "the version probe must populate its cache first")

	McpClientConfigurator.invalidate_cli_cache()

	assert_eq(McpCliFinder._cache.size(), 0)
	assert_eq(McpCliFinder._searched.size(), 0, "Without dropping _searched, the next find() short-circuits on the stale negative")
	assert_eq(
		McpClientVersionGate._cache.size(),
		0,
		"a client update must clear the version-gate cache so the next shape decision re-probes",
	)


func test_server_launch_mode_returns_known_string() -> void:
	## get_server_launch_mode() powers the handshake field agents read to
	## detect plugin/server version drift. Always returns one of four
	## documented values so callers can pattern-match without guessing.
	var mode := McpClientConfigurator.get_server_launch_mode()
	assert_contains(["dev_venv", "uvx", "system", "unknown"], mode, "Unexpected launch mode: %s" % mode)


func test_server_launch_mode_agrees_with_get_server_command() -> void:
	## The two accessors resolve the same tiers; if get_server_command
	## returns a non-empty command, get_server_launch_mode must not be
	## "unknown" (and vice versa). Keeps the pair in sync against future
	## refactors that add a fourth launcher to one but not the other.
	var cmd := McpClientConfigurator.get_server_command()
	var mode := McpClientConfigurator.get_server_launch_mode()
	if cmd.is_empty():
		assert_eq(mode, "unknown", "Empty command should map to unknown mode")
	else:
		assert_true(mode != "unknown", "Non-empty command must map to a concrete mode, got %s" % mode)


func test_find_worktree_src_dir_locates_sibling_src_godot_ai() -> void:
	var root := _scratch_dir.path_join("fake_worktree")
	var godot_ai := root.path_join("src/godot_ai")
	var nested := root.path_join("test_project/addons/deep")
	DirAccess.make_dir_recursive_absolute(godot_ai)
	DirAccess.make_dir_recursive_absolute(nested)

	var expected := root.path_join("src")
	assert_eq(McpClientConfigurator.find_worktree_src_dir(root.path_join("test_project")), expected)
	assert_eq(McpClientConfigurator.find_worktree_src_dir(nested), expected)
	assert_eq(McpClientConfigurator.find_worktree_src_dir(root), expected)

	DirAccess.remove_absolute(nested)
	DirAccess.remove_absolute(root.path_join("test_project/addons"))
	DirAccess.remove_absolute(root.path_join("test_project"))
	DirAccess.remove_absolute(godot_ai)
	DirAccess.remove_absolute(root.path_join("src"))
	DirAccess.remove_absolute(root)


func test_find_worktree_src_dir_returns_empty_when_no_src_on_path() -> void:
	var bare := OS.get_user_data_dir().path_join("mcp_worktree_tests/bare")
	DirAccess.make_dir_recursive_absolute(bare)
	assert_eq(McpClientConfigurator.find_worktree_src_dir(bare), "")
	DirAccess.remove_absolute(bare)
	DirAccess.remove_absolute(OS.get_user_data_dir().path_join("mcp_worktree_tests"))


func test_find_worktree_src_dir_ignores_unrelated_src_directory() -> void:
	## An unrelated project's `src/` (no `godot_ai/` child) must not match —
	## otherwise a worktree launched inside a polyglot repo would get a
	## spurious PYTHONPATH override pointing at the wrong tree.
	var root := _scratch_dir.path_join("fake_other_project")
	DirAccess.make_dir_recursive_absolute(root.path_join("src/other_package"))
	assert_eq(McpClientConfigurator.find_worktree_src_dir(root), "")
	DirAccess.remove_absolute(root.path_join("src/other_package"))
	DirAccess.remove_absolute(root.path_join("src"))
	DirAccess.remove_absolute(root)


# ----- dev-venv detection requires sibling src/godot_ai -----
#
# `_find_venv_python` used to accept any `.venv/bin/python` it found while
# walking up from `res://` — so a user with `~/.venv` (from an unrelated
# Python project) got their venv picked up, `python -m godot_ai` failed with
# ModuleNotFoundError ~5s in, and the reconnect logic looped forever. These
# tests lock in the new rule: require a sibling `src/godot_ai/` in the same
# parent dir before treating a `.venv` as a godot-ai dev venv.


func test_find_venv_python_rejects_venv_without_godot_ai_src() -> void:
	## The money test. Reproduces the reported bug scenario: a user HOME
	## with `~/.venv/` from a data-science side project and no `src/godot_ai/`
	## anywhere on the path. The plugin must fall through to the uvx tier
	## instead of spawning the wrong interpreter.
	var root := _scratch_dir.path_join("fake_user_home")
	var venv_python := root.path_join(_venv_python_relpath())
	DirAccess.make_dir_recursive_absolute(venv_python.get_base_dir())
	_touch_file(venv_python)
	assert_eq(McpClientConfigurator._find_venv_python_in(root), "", "Plain .venv with no sibling src/godot_ai/ must be rejected")
	DirAccess.remove_absolute(venv_python)
	DirAccess.remove_absolute(venv_python.get_base_dir())
	DirAccess.remove_absolute(root.path_join(".venv"))
	DirAccess.remove_absolute(root)


func test_find_venv_python_accepts_venv_with_godot_ai_src() -> void:
	## Positive case: real godot-ai dev checkout has both `.venv/` and
	## `src/godot_ai/` as siblings at the worktree root. Both present →
	## return the venv python path.
	var root := _scratch_dir.path_join("fake_dev_checkout")
	var venv_python := root.path_join(_venv_python_relpath())
	DirAccess.make_dir_recursive_absolute(venv_python.get_base_dir())
	_touch_file(venv_python)
	DirAccess.make_dir_recursive_absolute(root.path_join("src/godot_ai"))
	assert_eq(McpClientConfigurator._find_venv_python_in(root), venv_python)
	DirAccess.remove_absolute(venv_python)
	DirAccess.remove_absolute(venv_python.get_base_dir())
	DirAccess.remove_absolute(root.path_join(".venv"))
	DirAccess.remove_absolute(root.path_join("src/godot_ai"))
	DirAccess.remove_absolute(root.path_join("src"))
	DirAccess.remove_absolute(root)


func test_find_venv_python_walks_up_from_nested_start_dir() -> void:
	## Mirrors the real res:// layout: start_dir is `test_project/addons/*`
	## deep inside a checkout; the venv and src/ live several levels up.
	var root := _scratch_dir.path_join("nested_walk")
	var deep := root.path_join("test_project/addons/pkg")
	var venv_python := root.path_join(_venv_python_relpath())
	DirAccess.make_dir_recursive_absolute(deep)
	DirAccess.make_dir_recursive_absolute(venv_python.get_base_dir())
	_touch_file(venv_python)
	DirAccess.make_dir_recursive_absolute(root.path_join("src/godot_ai"))
	assert_eq(McpClientConfigurator._find_venv_python_in(deep), venv_python)
	DirAccess.remove_absolute(venv_python)
	DirAccess.remove_absolute(venv_python.get_base_dir())
	DirAccess.remove_absolute(root.path_join(".venv"))
	DirAccess.remove_absolute(root.path_join("src/godot_ai"))
	DirAccess.remove_absolute(root.path_join("src"))
	DirAccess.remove_absolute(deep)
	DirAccess.remove_absolute(root.path_join("test_project/addons"))
	DirAccess.remove_absolute(root.path_join("test_project"))
	DirAccess.remove_absolute(root)


func test_find_venv_python_walks_junction_plugin_layout() -> void:
	## Junctioned plugins resolve to <repo>/plugin/addons/godot_ai (4 hops
	## to checkout root). Guard the 8-hop walk still finds the checkout venv.
	var root := _scratch_dir.path_join("junction_layout")
	var deep := root.path_join("plugin/addons/godot_ai")
	var venv_python := root.path_join(_venv_python_relpath())
	DirAccess.make_dir_recursive_absolute(deep)
	DirAccess.make_dir_recursive_absolute(venv_python.get_base_dir())
	_touch_file(venv_python)
	DirAccess.make_dir_recursive_absolute(root.path_join("src/godot_ai"))
	assert_eq(
		McpClientConfigurator._find_venv_python_in(deep),
		venv_python,
		"walk from plugin/addons/godot_ai must reach checkout .venv"
	)
	DirAccess.remove_absolute(venv_python)
	DirAccess.remove_absolute(venv_python.get_base_dir())
	DirAccess.remove_absolute(root.path_join(".venv"))
	DirAccess.remove_absolute(root.path_join("src/godot_ai"))
	DirAccess.remove_absolute(root.path_join("src"))
	DirAccess.remove_absolute(deep)
	DirAccess.remove_absolute(root.path_join("plugin/addons"))
	DirAccess.remove_absolute(root.path_join("plugin"))
	DirAccess.remove_absolute(root)


func test_find_venv_python_rejects_when_only_src_exists() -> void:
	## Complement of the first test: `src/godot_ai/` present but no `.venv/`.
	## Could happen if a user copied the source tree without running setup.
	## Nothing to return — the helper is a venv locator, not a src locator.
	var root := _scratch_dir.path_join("fake_src_only")
	DirAccess.make_dir_recursive_absolute(root.path_join("src/godot_ai"))
	assert_eq(McpClientConfigurator._find_venv_python_in(root), "")
	DirAccess.remove_absolute(root.path_join("src/godot_ai"))
	DirAccess.remove_absolute(root.path_join("src"))
	DirAccess.remove_absolute(root)


func test_uvx_server_command_uses_exact_pin_not_tilde() -> void:
	## Regression guard for #133: the uvx branch of get_server_command must
	## pin godot-ai with `==<version>`, not `~=<minor>`. With the tilde
	## constraint, uvx would reuse a cached tool env that matched the
	## minor — so an install first-spawning 1.2.0 would keep using 1.2.0
	## after 1.2.1/1.2.2 landed. Exact pinning makes the cache key
	## version-specific.
	##
	## Positive assertion only fires when the test env actually resolves
	## to the uvx tier. In dev-venv environments (CI, most worktrees) the
	## loop still runs as a negative assertion — no ~= anywhere — so a
	## future regression that re-introduced the tilde would fail here too.
	var cmd := McpClientConfigurator.get_server_command()
	for arg in cmd:
		assert_false(str(arg).contains("~="), "uvx command must not use ~= pin (got: %s)" % str(arg))
	if McpClientConfigurator.get_server_launch_mode() == "uvx":
		var has_exact_pin := false
		for arg in cmd:
			if str(arg).contains("godot-ai==") and str(arg).contains(McpClientConfigurator.get_plugin_version()):
				has_exact_pin = true
				break
		assert_true(has_exact_pin, "uvx tier command should contain godot-ai==<plugin_version>; got %s" % str(cmd))


# ----- mode override + symlink safety -----

## Mode override has two sources (EditorSetting wins, env var is fallback).
## These tests sit on isolated env-var territory — each one clears the
## EditorSetting first so a stale UI selection in the editor running the
## tests can't make the env-var path invisible. Any real UI selection is
## saved + restored around the test body.

func _clear_mode_override_setting() -> Variant:
	## Save the current EditorSetting (if any), clear it, return the prior
	## value so the test can restore. Returns null when the setting was
	## unset entirely. Tests need the setting empty so the env var — which
	## they DO control — takes effect.
	var es := EditorInterface.get_editor_settings()
	if es == null:
		return null
	var prior: Variant = null
	if es.has_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING):
		prior = es.get_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING)
	es.set_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING, "")
	return prior


func _restore_mode_override_setting(prior: Variant) -> void:
	var es := EditorInterface.get_editor_settings()
	if es == null:
		return
	es.set_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING, prior if prior != null else "")


func test_mode_override_returns_empty_when_unset() -> void:
	var prior_setting: Variant = _clear_mode_override_setting()
	var prior_env := OS.get_environment("GODOT_AI_MODE")
	OS.unset_environment("GODOT_AI_MODE")
	assert_eq(McpClientConfigurator.mode_override(), "")
	if not prior_env.is_empty():
		OS.set_environment("GODOT_AI_MODE", prior_env)
	_restore_mode_override_setting(prior_setting)


func test_mode_override_normalises_case_and_whitespace() -> void:
	var prior_setting: Variant = _clear_mode_override_setting()
	var prior_env := OS.get_environment("GODOT_AI_MODE")
	OS.set_environment("GODOT_AI_MODE", "  USER  ")
	assert_eq(McpClientConfigurator.mode_override(), "user")
	OS.set_environment("GODOT_AI_MODE", "Dev")
	assert_eq(McpClientConfigurator.mode_override(), "dev")
	OS.set_environment("GODOT_AI_MODE", "whatever")
	assert_eq(McpClientConfigurator.mode_override(), "", "unknown values fall back to auto")
	if prior_env.is_empty():
		OS.unset_environment("GODOT_AI_MODE")
	else:
		OS.set_environment("GODOT_AI_MODE", prior_env)
	_restore_mode_override_setting(prior_setting)


func test_is_dev_checkout_forced_user_mode() -> void:
	## Without this override, the .venv-next-door heuristic would report
	## true in any worktree that inherits the repo's .venv, making the
	## update-check path untestable from dev. With the override, the flow
	## can be exercised end-to-end.
	var prior_setting: Variant = _clear_mode_override_setting()
	var prior_env := OS.get_environment("GODOT_AI_MODE")
	OS.set_environment("GODOT_AI_MODE", "user")
	assert_false(McpClientConfigurator.is_dev_checkout(), "GODOT_AI_MODE=user must force user mode")
	if prior_env.is_empty():
		OS.unset_environment("GODOT_AI_MODE")
	else:
		OS.set_environment("GODOT_AI_MODE", prior_env)
	_restore_mode_override_setting(prior_setting)


func test_is_dev_checkout_forced_dev_mode() -> void:
	var prior_setting: Variant = _clear_mode_override_setting()
	var prior_env := OS.get_environment("GODOT_AI_MODE")
	OS.set_environment("GODOT_AI_MODE", "dev")
	assert_true(McpClientConfigurator.is_dev_checkout(), "GODOT_AI_MODE=dev must force dev mode")
	if prior_env.is_empty():
		OS.unset_environment("GODOT_AI_MODE")
	else:
		OS.set_environment("GODOT_AI_MODE", prior_env)
	_restore_mode_override_setting(prior_setting)


func test_get_server_command_forced_user_skips_dev_venv() -> void:
	## Forcing `user` mode must reroute `get_server_command` past the
	## dev_venv tier, not just relabel the dock. Before this fix, a user
	## whose `~/.venv` was wrongly detected had no UI-based escape — the
	## dropdown would say "user install" but the spawn would still use
	## the misidentified venv. Now flipping the override actually changes
	## what gets spawned.
	var prior_setting: Variant = _clear_mode_override_setting()
	var prior_env := OS.get_environment("GODOT_AI_MODE")
	OS.set_environment("GODOT_AI_MODE", "user")

	assert_true(McpClientConfigurator.get_server_launch_mode() != "dev_venv", "mode=user must never resolve to dev_venv")

	var cmd := McpClientConfigurator.get_server_command()
	for arg in cmd:
		var s := str(arg)
		var is_venv_python := s.ends_with("/.venv/bin/python") or s.ends_with("\\.venv\\Scripts\\python.exe") or s.ends_with("/.venv/Scripts/python.exe")
		assert_false(is_venv_python, "mode=user must not spawn a .venv python binary (got: %s)" % str(cmd))

	if prior_env.is_empty():
		OS.unset_environment("GODOT_AI_MODE")
	else:
		OS.set_environment("GODOT_AI_MODE", prior_env)
	_restore_mode_override_setting(prior_setting)


func test_addons_dir_is_symlink_detects_canonical_layout() -> void:
	## `tests/godot/addons/godot_ai` is committed as a symlink
	## (git mode 120000) pointing at `plugin/addons/godot_ai`, so the
	## data-safety check must resolve that layout to `true`. If this
	## fails, either the symlink didn't survive the checkout (git not
	## preserving symlinks on the test platform) or DirAccess.is_link()
	## behaves unexpectedly — both are real bugs worth surfacing here.
	assert_true(McpClientConfigurator.addons_dir_is_symlink(), "res://addons/godot_ai is committed as a symlink; addons_dir_is_symlink() should report true")


func test_dropdown_flip_propagates_to_is_dev_checkout() -> void:
	## End-to-end mechanism: flipping the dropdown value (via EditorSetting)
	## must flip `is_dev_checkout()` regardless of what the .venv heuristic
	## would otherwise return. This is the concrete chain the install label
	## / update banner / `_check_for_updates` consume. The heuristic result
	## varies by env (dev worktree has a .venv; CI uses system Python with
	## no .venv in the repo root), so this test only asserts the overrides
	## — both flips must work whether auto resolves to dev or user.
	var es := EditorInterface.get_editor_settings()
	if es == null:
		skip("EditorInterface.get_editor_settings() unavailable in test env")
		return
	var had_setting := es.has_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING)
	var prior_setting: Variant = es.get_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING) if had_setting else null
	var prior_env := OS.get_environment("GODOT_AI_MODE")
	OS.unset_environment("GODOT_AI_MODE")

	# Dropdown=user → is_dev_checkout false (overrides heuristic in dev env,
	# matches heuristic in CI — either way, must be false).
	es.set_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING, "user")
	assert_false(McpClientConfigurator.is_dev_checkout(), "Dropdown='user' must force is_dev_checkout=false")

	# Dropdown=dev → is_dev_checkout true (matches heuristic in dev env,
	# overrides in CI — either way, must be true).
	es.set_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING, "dev")
	assert_true(McpClientConfigurator.is_dev_checkout(), "Dropdown='dev' must force is_dev_checkout=true")

	# Restore.
	if had_setting:
		es.set_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING, prior_setting)
	else:
		es.set_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING, "")
	if not prior_env.is_empty():
		OS.set_environment("GODOT_AI_MODE", prior_env)


func test_editor_setting_beats_env_var() -> void:
	## When both an EditorSetting and the env var are set, the EditorSetting
	## wins — the UI dropdown always reflects the user's latest explicit
	## choice even if a stale env var was inherited at launch.
	var es := EditorInterface.get_editor_settings()
	if es == null:
		skip("EditorInterface.get_editor_settings() unavailable in test env")
		return
	var had_setting := es.has_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING)
	var prior_setting: Variant = es.get_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING) if had_setting else null
	var prior_env := OS.get_environment("GODOT_AI_MODE")

	OS.set_environment("GODOT_AI_MODE", "dev")
	es.set_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING, "user")
	assert_eq(McpClientConfigurator.mode_override(), "user", "EditorSetting=user must override env=dev")

	es.set_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING, "")
	assert_eq(McpClientConfigurator.mode_override(), "dev", "Empty EditorSetting falls through to env var")

	# Restore.
	if had_setting:
		es.set_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING, prior_setting)
	else:
		# No cross-platform "erase" on EditorSettings — leave an empty string
		# which `mode_override()` treats identically to unset.
		es.set_setting(McpClientConfigurator.MODE_OVERRIDE_SETTING, "")
	if prior_env.is_empty():
		OS.unset_environment("GODOT_AI_MODE")
	else:
		OS.set_environment("GODOT_AI_MODE", prior_env)


func test_is_symlink_detects_real_symlink() -> void:
	## Create a temp symlink under user:// and assert the helper reports it
	## as one. Skipped on Windows where `ln -s` requires admin privileges
	## and the fsutil path isn't exercisable in a unit test.
	if OS.get_name() == "Windows":
		skip("symlink creation requires admin on Windows")
		return
	var target := _scratch_dir.path_join("symlink_target.txt")
	var link := _scratch_dir.path_join("symlink_source")
	_remove_if_exists(target)
	_remove_if_exists(link)
	var f := FileAccess.open(target, FileAccess.WRITE)
	f.store_string("hello")
	f.close()
	var exit := OS.execute("ln", ["-s", target, link], [], true)
	assert_eq(exit, 0, "ln -s must succeed in writable user://")
	assert_true(McpClientConfigurator._is_symlink(link), "_is_symlink should detect freshly-created symlink")
	assert_false(McpClientConfigurator._is_symlink(target), "_is_symlink should reject regular file")
	# Cleanup
	DirAccess.remove_absolute(link)
	DirAccess.remove_absolute(target)


# ----- port configuration -----
#
# http_port() / ws_port() read EditorSettings overrides and fall back to the
# baked-in defaults when the override is unset or out of [1024, 65535]. Each
# test owns its teardown via `_clear_port_settings` so a failure in the middle
# can't leak a bogus port into later assertions or the user's real editor.


func test_http_port_defaults_when_setting_absent() -> void:
	_clear_port_settings()
	assert_eq(McpClientConfigurator.http_port(), McpClientConfigurator.DEFAULT_HTTP_PORT)


func test_http_port_reads_configured_value() -> void:
	_clear_port_settings()
	var es := EditorInterface.get_editor_settings()
	assert_true(es != null, "EditorSettings unavailable")
	es.set_setting(McpSettings.SETTING_HTTP_PORT, 8123)
	assert_eq(McpClientConfigurator.http_port(), 8123)
	_clear_port_settings()


func test_the_old_log_setting_is_left_for_older_plugins() -> void:
	## dsarno on #1374: EditorSettings are shared across projects, so a
	## project still on an older plugin keeps its saved "off".
	var es := EditorInterface.get_editor_settings()
	assert_true(es != null, "EditorSettings unavailable")
	var had := es.has_setting("godot_ai/mcp_logging")
	var saved: Variant = es.get_setting("godot_ai/mcp_logging") if had else null
	es.set_setting("godot_ai/mcp_logging", false)
	McpClientConfigurator.ensure_settings_registered()
	var kept := es.has_setting("godot_ai/mcp_logging")
	if had:
		es.set_setting("godot_ai/mcp_logging", saved)
	else:
		es.erase("godot_ai/mcp_logging")
	assert_true(kept)


func test_an_existing_install_keeps_its_saved_8000() -> void:
	## New installs default to 8642. Godot saves every registered setting, so
	## an install from before the change has 8000 saved and keeps it: its
	## clients keep working without being touched.
	assert_eq(McpClientConfigurator.DEFAULT_HTTP_PORT, 8642)
	_clear_port_settings()
	var es := EditorInterface.get_editor_settings()
	assert_true(es != null, "EditorSettings unavailable")
	es.set_setting(McpSettings.SETTING_HTTP_PORT, 8000)
	assert_eq(McpClientConfigurator.http_port(), 8000)
	_clear_port_settings()


func test_http_port_rejects_out_of_range() -> void:
	## Privileged ports and anything above 65535 must fall back to the default,
	## not be returned verbatim — the Python server would refuse to bind and
	## the dock would be left with a useless number in the label.
	_clear_port_settings()
	var es := EditorInterface.get_editor_settings()
	assert_true(es != null, "EditorSettings unavailable")
	es.set_setting(McpSettings.SETTING_HTTP_PORT, 80)
	assert_eq(McpClientConfigurator.http_port(), McpClientConfigurator.DEFAULT_HTTP_PORT)
	es.set_setting(McpSettings.SETTING_HTTP_PORT, 70000)
	assert_eq(McpClientConfigurator.http_port(), McpClientConfigurator.DEFAULT_HTTP_PORT)
	_clear_port_settings()


func test_ws_port_defaults_when_setting_absent() -> void:
	_clear_port_settings()
	assert_eq(McpClientConfigurator.ws_port(), McpClientConfigurator.DEFAULT_WS_PORT)


func test_ws_port_reads_configured_value() -> void:
	_clear_port_settings()
	var es := EditorInterface.get_editor_settings()
	assert_true(es != null, "EditorSettings unavailable")
	es.set_setting(McpClientConfigurator.SETTING_WS_PORT, 9600)
	assert_eq(McpClientConfigurator.ws_port(), 9600)
	_clear_port_settings()


func test_ws_port_rejects_out_of_range() -> void:
	_clear_port_settings()
	var es := EditorInterface.get_editor_settings()
	assert_true(es != null, "EditorSettings unavailable")
	es.set_setting(McpClientConfigurator.SETTING_WS_PORT, 1023)
	assert_eq(McpClientConfigurator.ws_port(), McpClientConfigurator.DEFAULT_WS_PORT)
	es.set_setting(McpClientConfigurator.SETTING_WS_PORT, 99999)
	assert_eq(McpClientConfigurator.ws_port(), McpClientConfigurator.DEFAULT_WS_PORT)
	_clear_port_settings()


func test_http_url_uses_current_http_port() -> void:
	## http_url() is the single funnel every MCP-client descriptor flows through
	## when building `url` / `serverUrl` / `httpUrl` entries. If it drifts from
	## http_port() we would silently configure clients against the wrong port.
	_clear_port_settings()
	var es := EditorInterface.get_editor_settings()
	assert_true(es != null, "EditorSettings unavailable")
	es.set_setting(McpSettings.SETTING_HTTP_PORT, 8321)
	assert_eq(McpClientConfigurator.http_url(), "http://127.0.0.1:8321/mcp")
	_clear_port_settings()
	assert_eq(
		McpClientConfigurator.http_url(),
		"http://127.0.0.1:%d/mcp" % McpClientConfigurator.DEFAULT_HTTP_PORT,
	)


# ----- path template -----

func test_path_template_expands_home() -> void:
	var home := OS.get_environment("HOME")
	if home.is_empty():
		home = OS.get_environment("USERPROFILE")
	if home.is_empty():
		assert_true(false, "HOME / USERPROFILE not set in test environment")
		return
	var resolved := McpPathTemplate.expand("~/foo/bar.json")
	assert_eq(resolved, home.path_join("foo/bar.json"))


func test_path_template_xdg_fallback() -> void:
	var home := OS.get_environment("HOME")
	if home.is_empty():
		home = OS.get_environment("USERPROFILE")
	if home.is_empty():
		assert_true(false, "HOME / USERPROFILE not set in test environment")
		return
	var resolved := McpPathTemplate.expand("$XDG_CONFIG_HOME/foo")
	# Either uses XDG_CONFIG_HOME if set, or falls back to ~/.config
	assert_true(resolved.ends_with("/foo"))


func test_path_template_leaves_unresolvable_token_in_place() -> void:
	## Substituting "" for a token that resolves to nothing turned
	## `$USERPROFILE/godot` into `/godot` — root-relative, which
	## `is_absolute_path()` ACCEPTS, so every fail-closed guard in this layer
	## waved it through and the caller read (or wrote) a directory the user
	## never named. `$USERPROFILE` is the cheap repro: unset off Windows, and
	## the only one of these vars with no home-derived fallback.
	var saved := OS.get_environment("USERPROFILE")
	OS.unset_environment("USERPROFILE")
	var resolved := McpPathTemplate.expand("$USERPROFILE/godot")
	# Restore before asserting so a failure can't leak into later tests.
	if not saved.is_empty():
		OS.set_environment("USERPROFILE", saved)
	McpClientConfigurator.warm_env_snapshot()

	assert_eq(resolved, "$USERPROFILE/godot",
		"an unresolvable token must be left in place, not replaced with an empty string")
	assert_false(resolved.is_absolute_path(),
		"the survivor must stay non-absolute so is_absolute_path() guards catch it: %s" % resolved)


func test_path_template_still_expands_a_set_userprofile() -> void:
	## The counterpart to the test above: leaving tokens alone must not cost us
	## the substitution itself on Windows, where `$USERPROFILE` is the primary
	## spelling in every windows-keyed descriptor template.
	var saved := OS.get_environment("USERPROFILE")
	var fake := "/tmp/godot-ai-test-userprofile-set"
	OS.set_environment("USERPROFILE", fake)
	var resolved := McpPathTemplate.expand("$USERPROFILE/godot")
	if saved.is_empty():
		OS.unset_environment("USERPROFILE")
	else:
		OS.set_environment("USERPROFILE", saved)
	McpClientConfigurator.warm_env_snapshot()

	assert_eq(resolved, fake.path_join("godot"))
	assert_true(resolved.is_absolute_path())


func test_path_template_leaves_home_derived_tokens_in_place_without_home() -> void:
	## Every remaining token reaches the same state as `$USERPROFILE` once
	## `_home()` is empty — reachable in production when a dock worker reads a
	## snapshot that was never warmed (see `env_lookup`), not only when the user
	## really has no HOME. The home-derived fallbacks must NOT fire either:
	## `"".path_join(".config")` is the relative `.config`, which reads against
	## the editor's own working directory instead of the user's config dir.
	##
	## `~` is in here too. It was already the caught spelling — it collapsed to
	## a relative path — but it collapsed to `godot`, which names nothing the
	## user could act on. Both spellings of the same intent now fail the same
	## way, and both still say what failed.
	## HOST_XDG_CONFIG_HOME is what `$XDG_CONFIG_HOME` reads when this suite
	## runs inside a Flatpak editor that shares the home directory.
	const VARS := [
		"HOME", "USERPROFILE", "XDG_CONFIG_HOME", "HOST_XDG_CONFIG_HOME", "APPDATA", "LOCALAPPDATA",
	]
	var saved := {}
	for var_name in VARS:
		saved[var_name] = OS.get_environment(var_name)
		OS.unset_environment(var_name)

	var templates := PackedStringArray([
		"~/godot",
		"$HOME/godot",
		"$XDG_CONFIG_HOME/godot",
		"$APPDATA/godot",
		"$LOCALAPPDATA/godot",
	])
	var resolved := PackedStringArray()
	for template in templates:
		resolved.append(McpPathTemplate.expand(template))
	# Restore before asserting: leaving HOME unset would break every later test.
	for var_name in VARS:
		if not str(saved[var_name]).is_empty():
			OS.set_environment(var_name, str(saved[var_name]))
	McpClientConfigurator.warm_env_snapshot()

	for index in range(templates.size()):
		assert_eq(resolved[index], templates[index],
			"%s must survive expansion unchanged when home is unresolvable" % templates[index])
		assert_false(resolved[index].is_absolute_path(),
			"%s must not expand to an absolute path" % templates[index])


# ----- Flatpak editor: XDG_CONFIG_HOME is the sandbox's own directory -----

const _SANDBOX_CONFIG_HOME := "/sandbox/app/config"
const _XDG_CLIENT_TEMPLATE := "$XDG_CONFIG_HOME/Code/User/mcp.json"


func test_xdg_config_home_is_the_host_directory_inside_flatpak() -> void:
	## Flatpak points XDG_CONFIG_HOME at ~/.var/app/<id>/config. Expanding a
	## client path from it wrote VS Code's mcp.json where VS Code never looks,
	## read it back from there, and reported "configured". A template names the
	## file the client reads whatever the sandbox was granted. Whether the
	## sandbox can write that file is the write gate's question.
	var home := OS.get_environment("HOME")
	if home.is_empty():
		home = OS.get_environment("USERPROFILE")
	var saved := _enter_environment({
		"XDG_CONFIG_HOME": _SANDBOX_CONFIG_HOME, "HOST_XDG_CONFIG_HOME": "",
	})
	var host_default := {}
	var grants := [
		"xdg-run/speech-dispatcher;host;", "home;", "xdg-run/speech-dispatcher;",
		"xdg-config/Code;", "xdg-config;", "home:ro;", "~/projects;",
	]
	for filesystems in grants:
		McpPathTemplate._set_flatpak_info_for_test(_flatpak_info(filesystems))
		host_default[filesystems] = McpPathTemplate.expand(_XDG_CLIENT_TEMPLATE)
	## Flatpak forwards the host's own XDG_CONFIG_HOME under this name, and
	## only when the host had one.
	OS.set_environment("HOST_XDG_CONFIG_HOME", "/host/config")
	var host_named := McpPathTemplate.expand(_XDG_CLIENT_TEMPLATE)
	_leave_environment(saved)

	assert_false(home.is_empty(), "HOME / USERPROFILE not set in test environment")
	assert_eq(host_default.size(), grants.size())
	for filesystems in host_default:
		assert_eq(host_default[filesystems], home.path_join(".config/Code/User/mcp.json"),
			"filesystems=%s: with no HOST_XDG_CONFIG_HOME the host's config directory is ~/.config"
			% filesystems)
	assert_eq(host_named, "/host/config/Code/User/mcp.json")


func test_host_xdg_config_home_means_nothing_outside_flatpak() -> void:
	var saved := _enter_environment({
		"XDG_CONFIG_HOME": _SANDBOX_CONFIG_HOME, "HOST_XDG_CONFIG_HOME": "/host/config",
	})
	McpPathTemplate._set_flatpak_info_for_test("")
	var resolved := McpPathTemplate.expand(_XDG_CLIENT_TEMPLATE)
	_leave_environment(saved)

	assert_eq(resolved, _SANDBOX_CONFIG_HOME.path_join("Code/User/mcp.json"))


func test_client_paths_and_the_capability_directory_agree_where_the_config_home_is_shared() -> void:
	## The bridge a configured client launches looks for this editor's
	## credentials in the host's config directory. A sandbox that shares that
	## directory must publish there and configure clients there. One that does
	## not keeps its credentials in the per-app directory, which every instance
	## of the app shares, while client paths still name the host's files.
	var sharing_home := _flatpak_info("xdg-run/speech-dispatcher;host;")
	var sharing_config := _flatpak_info("xdg-config;xdg-run/speech-dispatcher;")
	var private := _flatpak_info("xdg-run/speech-dispatcher;xdg-config/Code;")
	var saved := _enter_environment({
		"XDG_CONFIG_HOME": _SANDBOX_CONFIG_HOME, "HOST_XDG_CONFIG_HOME": "/host/config",
	})
	var expanded := {}
	var capability := {}
	var lock := {}
	for info in [sharing_home, sharing_config, private, ""]:
		McpPathTemplate._set_flatpak_info_for_test(info)
		expanded[info] = McpPathTemplate.expand("$XDG_CONFIG_HOME")
		capability[info] = McpTransportCapability.linux_config_home(info)
		lock[info] = ClientMutationLock.lock_path()
	var os_lock := OS.get_config_dir().path_join("godot-ai/client_mutation.lock")
	_leave_environment(saved)

	for info in [sharing_home, sharing_config]:
		assert_eq(expanded[info], "/host/config")
		assert_eq(capability[info], "/host/config",
			"credentials must be published where the configured client's bridge reads")
		assert_eq(lock[info], "/host/config/godot-ai/client_mutation.lock",
			"and the lock taken where editors outside the sandbox look for it")
	assert_eq(expanded[private], "/host/config")
	assert_eq(capability[private], _SANDBOX_CONFIG_HOME)
	assert_eq(lock[private], os_lock)
	assert_eq(expanded[""], _SANDBOX_CONFIG_HOME, "outside Flatpak both read XDG_CONFIG_HOME")
	assert_eq(capability[""], _SANDBOX_CONFIG_HOME)
	assert_eq(lock[""], os_lock)


func test_flatpak_host_config_home_reaches_workers_from_the_snapshot() -> void:
	## #691: dock workers resolve config paths off the main thread and may only
	## read the warmed snapshot. Were HOST_XDG_CONFIG_HOME missing from it, a
	## worker would fall back to ~/.config while the main thread named the
	## host's directory, and the status sweep would look in a different file
	## than Configure wrote.
	var saved := _enter_environment({
		"XDG_CONFIG_HOME": _SANDBOX_CONFIG_HOME, "HOST_XDG_CONFIG_HOME": "/host/warmed",
	})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("host;"))
	McpPathTemplate.warm_env_snapshot()
	OS.set_environment("HOST_XDG_CONFIG_HOME", "/host/mutated-after-warm")
	var thread := Thread.new()
	var start_err := thread.start(func() -> String:
		return McpPathTemplate.expand(_XDG_CLIENT_TEMPLATE)
	)
	var worker_path := str(thread.wait_to_finish()) if start_err == OK else ""
	_leave_environment(saved)

	assert_eq(start_err, OK, "worker thread must start")
	assert_eq(worker_path, "/host/warmed/Code/User/mcp.json",
		"a worker must resolve the host directory from the snapshot, not the live env")


func test_flatpak_info_is_read_once_and_only_on_linux() -> void:
	McpPathTemplate._set_flatpak_info_for_test("[Application]\nname=test.Injected\n")
	var injected := McpPathTemplate._flatpak_info_text()
	var injected_id := McpPathTemplate.flatpak_app_id()
	McpPathTemplate._set_flatpak_info_for_test(null)
	var forgotten := not McpPathTemplate._flatpak_info_read
	var real := McpPathTemplate._flatpak_info_text()
	var cached := McpPathTemplate._flatpak_info_read
	var real_id := McpPathTemplate.flatpak_app_id()

	assert_eq(injected, "[Application]\nname=test.Injected\n")
	assert_eq(injected_id, "test.Injected")
	assert_true(forgotten, "passing null must drop the stand-in")
	assert_true(cached, "the first read must be kept for the life of the process")
	## This suite also runs inside a real Flatpak editor, where the file exists.
	var on_linux := OS.get_name() != "macOS" and OS.get_name() != "Windows"
	assert_eq(real, McpTransportCapability._flatpak_info() if on_linux else "",
		"only Linux has Flatpak; elsewhere the leading slash names a drive root")
	assert_eq(real_id.is_empty(), real.is_empty())


func test_hidden_flatpak_app_dir_is_reported_only_from_a_sandbox_that_hides_it() -> void:
	var home := _fresh_scratch("flatpak_hidden_home")
	DirAccess.make_dir_recursive_absolute(home.path_join(".var/app/org.godotengine.Godot/config"))
	DirAccess.make_dir_recursive_absolute(home.path_join(".var/app/com.example.Granted/config"))
	var hidden_file := home.path_join(".var/app/com.example.Ide/config/App/User/mcp.json")
	var granted_file := home.path_join(".var/app/com.example.Granted/config/App/mcp.json")
	var own_file := home.path_join(".var/app/org.godotengine.Godot/config/godot/editor.json")
	var plain_file := home.path_join(".config/App/mcp.json")
	var saved := _enter_environment({"HOME": home})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;host;"))
	var in_sandbox := {}
	for path in [hidden_file, granted_file, own_file, plain_file]:
		in_sandbox[path] = McpPathTemplate.hidden_flatpak_app_dir(path)
	McpPathTemplate._set_flatpak_info_for_test("")
	var outside := McpPathTemplate.hidden_flatpak_app_dir(hidden_file)
	_leave_environment(saved)
	_remove_dir_recursive(home)

	assert_eq(in_sandbox[hidden_file], home.path_join(".var/app/com.example.Ide"),
		"another app's directory that the sandbox does not show is unknown, not absent")
	assert_eq(in_sandbox[granted_file], "", "a granted directory is visible")
	assert_eq(in_sandbox[own_file], "", "the editor's own directory is always mounted")
	assert_eq(in_sandbox[plain_file], "", "only ~/.var/app is masked")
	assert_eq(outside, "", "outside Flatpak a missing directory is simply absent")


func test_xdg_client_configures_the_host_file_from_a_flatpak_editor() -> void:
	## The reported failure end to end: Configure, the read-back verification
	## and status must all name the host's ~/.config, and nothing may be left
	## in the sandbox's per-app directory.
	var root := _fresh_scratch("flatpak_host_config")
	var sandbox_config := root.path_join(".var/app/org.godotengine.Godot/config")
	var host_path := root.path_join(".config/Code/User/mcp.json")
	## A config the host's client already has must be found, not shadowed.
	_write_text(host_path, '{"servers":{"someone-else":{"command":"keep-me"}}}')
	var client := _make_test_json_client(_XDG_CLIENT_TEMPLATE)
	client.display_name = "XDG Client Test"
	client.server_key_path = PackedStringArray(["servers"])
	var saved := _enter_environment({
		"HOME": root, "XDG_CONFIG_HOME": sandbox_config, "HOST_XDG_CONFIG_HOME": "",
	})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;host;"))
	var url := "http://127.0.0.1:8000/mcp"
	var resolved := client.resolved_config_path()
	var before := McpJsonStrategy.check_status(client, "godot-ai", url)
	var configured := McpJsonStrategy.configure(client, "godot-ai", url)
	var verified := McpClientConfigurator._verify_post_state(
		client, configured, McpClient.Status.CONFIGURED, url, "configure"
	)
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	var after_remove := McpJsonStrategy.check_status(client, "godot-ai", url)
	_leave_environment(saved)

	assert_eq(resolved, host_path)
	assert_eq(before, McpClient.Status.NOT_CONFIGURED)
	assert_eq(configured.get("status"), "ok")
	assert_eq(verified.get("status"), "ok", "verification must read the file Configure wrote")
	assert_eq(removed.get("status"), "ok")
	assert_eq(after_remove, McpClient.Status.NOT_CONFIGURED)
	var remaining = JSON.parse_string(_read_text(host_path))
	assert_true(remaining is Dictionary and remaining.get("servers", {}).has("someone-else"),
		"the host's existing servers must survive")
	assert_false(DirAccess.dir_exists_absolute(sandbox_config.path_join("Code")),
		"nothing may be written into the sandbox's per-app config directory")
	_remove_dir_recursive(root)


func test_linux_xdg_descriptors_resolve_outside_the_flatpak_app_directory() -> void:
	## Every shipped descriptor whose Linux path is rooted at XDG_CONFIG_HOME,
	## driven through the real registry. Status detection and the post-update
	## migration both start from this path.
	if OS.get_name() == "macOS" or OS.get_name() == "Windows":
		skip("Linux path templates")
		return
	var home := _fresh_scratch("flatpak_descriptor_home")
	var vscode_storage := "Code/User/globalStorage"
	var expected := {
		"vscode": "Code/User/mcp.json",
		"vscode_insiders": "Code - Insiders/User/mcp.json",
		"zed": "zed/settings.json",
		"cline": vscode_storage.path_join("saoudrizwan.claude-dev/settings/cline_mcp_settings.json"),
		"kilo_code": vscode_storage.path_join("kilocode.kilo-code/settings/mcp_settings.json"),
		"roo_code": vscode_storage.path_join("rooveterinaryinc.roo-cline/settings/mcp_settings.json"),
		"zoo_code": vscode_storage.path_join("zoocodeorganization.zoo-code/settings/mcp_settings.json"),
		"trae": "Trae/User/mcp.json",
		"claude_desktop": "Claude/claude_desktop_config.json",
	}
	var saved := _enter_environment({
		"HOME": home,
		"XDG_CONFIG_HOME": home.path_join(".var/app/org.godotengine.Godot/config"),
		"HOST_XDG_CONFIG_HOME": "",
	})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;host;"))
	var host_default := {}
	for id in expected:
		host_default[id] = McpClientRegistry.get_by_id(id).resolved_config_path()
	OS.set_environment("HOST_XDG_CONFIG_HOME", "/host/config")
	var host_named := {}
	for id in expected:
		host_named[id] = McpClientRegistry.get_by_id(id).resolved_config_path()
	_leave_environment(saved)

	## Fails when a descriptor is added with an XDG_CONFIG_HOME path and left
	## out of the map above.
	for id in McpClientRegistry.ids():
		var client := McpClientRegistry.get_by_id(id)
		if str(client.path_template.get("linux", "")).begins_with("$XDG_CONFIG_HOME"):
			assert_true(expected.has(id), "%s resolves through XDG_CONFIG_HOME but is not covered" % id)
	for id in expected:
		assert_eq(host_default[id], home.path_join(".config").path_join(expected[id]), id)
		assert_eq(host_named[id], "/host/config".path_join(expected[id]), id)


# ----- Flatpak IDEs: settings under ~/.var/app/<ide-id> -----

func test_candidate_create_target_follows_the_existing_settings_directory() -> void:
	## A Flatpak-only IDE has no ~/.config/<App>, so that directory's absence
	## and the per-app directory's presence say which file the IDE reads.
	var root := _fresh_scratch("candidate_settings_dir")
	var native_path := root.path_join("config/Code/User/mcp.json")
	var flatpak_path := root.path_join("var-app/com.example.Ide/config/Code/User/mcp.json")
	DirAccess.make_dir_recursive_absolute(flatpak_path.get_base_dir())
	var client := _make_two_location_client(native_path, flatpak_path)
	McpPathTemplate._set_flatpak_info_for_test("")
	var url := "http://127.0.0.1:8000/mcp"
	var resolution := client.resolved_config_path_details()
	var configured := McpJsonStrategy.configure(client, "godot-ai", url)
	var status := McpJsonStrategy.check_status(client, "godot-ai", url)
	McpPathTemplate._set_flatpak_info_for_test(null)

	assert_eq(resolution.get("path"), flatpak_path)
	assert_eq(str(resolution.get("create_error", "")), "")
	assert_eq(configured.get("status"), "ok")
	assert_eq(status, McpClient.Status.CONFIGURED)
	assert_true(FileAccess.file_exists(flatpak_path), "the entry must land where the IDE reads")
	assert_false(DirAccess.dir_exists_absolute(root.path_join("config")),
		"the location the IDE does not use must not be created")
	_remove_dir_recursive(root)


func test_candidate_existing_file_wins_over_an_earlier_settings_directory() -> void:
	var root := _fresh_scratch("candidate_file_over_dir")
	var native_path := root.path_join("config/Code/User/mcp.json")
	var flatpak_path := root.path_join("var-app/com.example.Ide/config/Code/User/mcp.json")
	DirAccess.make_dir_recursive_absolute(native_path.get_base_dir())
	_write_text(flatpak_path, '{"mcpServers":{"someone-else":{"command":"keep-me"}}}')
	var client := _make_two_location_client(native_path, flatpak_path)
	McpPathTemplate._set_flatpak_info_for_test("")
	var with_later_file := client.resolved_config_path()
	_write_text(native_path, "{}")
	var with_both_files := client.resolved_config_path()
	McpPathTemplate._set_flatpak_info_for_test(null)

	assert_eq(with_later_file, flatpak_path, "an existing file outranks an earlier bare directory")
	assert_eq(with_both_files, native_path, "existing files win in descriptor order")
	_remove_dir_recursive(root)


func test_candidate_first_template_is_the_create_target_without_evidence() -> void:
	## Unchanged default: nothing installed anywhere, or both locations in use.
	var root := _fresh_scratch("candidate_no_evidence")
	var native_path := root.path_join("config/Code/User/mcp.json")
	var flatpak_path := root.path_join("var-app/com.example.Ide/config/Code/User/mcp.json")
	var client := _make_two_location_client(native_path, flatpak_path)
	McpPathTemplate._set_flatpak_info_for_test("")
	var nothing_exists := client.resolved_config_path_details()
	DirAccess.make_dir_recursive_absolute(native_path.get_base_dir())
	DirAccess.make_dir_recursive_absolute(flatpak_path.get_base_dir())
	var both_directories := client.resolved_config_path_details()
	McpPathTemplate._set_flatpak_info_for_test(null)

	assert_eq(nothing_exists.get("path"), native_path)
	assert_eq(str(nothing_exists.get("create_error", "")), "",
		"outside a sandbox a missing directory is absent, not hidden")
	assert_eq(both_directories.get("path"), native_path, "descriptor order breaks the tie")
	_remove_dir_recursive(root)


func test_candidate_shared_root_directories_are_not_evidence() -> void:
	## Both templates sit under one existing root, which says nothing about
	## where the client keeps its settings. With neither location's own
	## directories present the first template stays the create target, even
	## though the second is the shallower path.
	var root := _fresh_scratch("candidate_shared_root")
	DirAccess.make_dir_recursive_absolute(root)
	var deep_path := root.path_join("vendor/app/settings/mcp.json")
	var shallow_path := root.path_join("app/mcp.json")
	var client := _make_two_location_client(deep_path, shallow_path)
	McpPathTemplate._set_flatpak_info_for_test("")
	var without_evidence := client.resolved_config_path()
	DirAccess.make_dir_recursive_absolute(shallow_path.get_base_dir())
	var with_evidence := client.resolved_config_path()
	McpPathTemplate._set_flatpak_info_for_test(null)

	assert_eq(without_evidence, deep_path, "a shared container must not select a location")
	assert_eq(with_evidence, shallow_path, "the location's own directory does")
	_remove_dir_recursive(root)


func test_hidden_flatpak_ide_refuses_configure_instead_of_writing_an_unread_file() -> void:
	## A Flatpak editor cannot see another Flatpak app's ~/.var/app directory.
	## With no sign of an install outside Flatpak either, writing ~/.config
	## would report success for a file a Flatpak IDE never reads, and creating
	## the per-app path would land on the sandbox's private tmpfs.
	var home := _fresh_scratch("flatpak_blind_home")
	var own_config := home.path_join(".var/app/org.godotengine.Godot/config")
	DirAccess.make_dir_recursive_absolute(own_config)
	var native_path := home.path_join(".config/Code/User/mcp.json")
	var ide_dir := home.path_join(".var/app/com.example.Ide")
	var flatpak_path := ide_dir.path_join("config/Code/User/mcp.json")
	var client := _make_two_location_client(
		_XDG_CLIENT_TEMPLATE, "~/.var/app/com.example.Ide/config/Code/User/mcp.json"
	)
	var saved := _enter_environment({
		"HOME": home, "XDG_CONFIG_HOME": own_config, "HOST_XDG_CONFIG_HOME": "",
	})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;host;"))
	var url := "http://127.0.0.1:8000/mcp"
	var resolution := client.resolved_config_path_details()
	var configured := McpJsonStrategy.configure(client, "godot-ai", url)
	var status := McpJsonStrategy.check_status_details(client, "godot-ai", url)
	var facade_configure := McpClientConfigurator._config_create_error(client)
	var facade_status := McpClientConfigurator._config_path_resolution_error(client)
	_leave_environment(saved)

	var create_error := str(resolution.get("create_error", ""))
	assert_eq(resolution.get("path"), native_path, "status keeps reading the ordinary location")
	assert_eq(resolution.get("error"), "", "an uninstalled client must not turn its row into an error")
	assert_eq(resolution.get("hidden_paths"), PackedStringArray([flatpak_path]))
	assert_contains(create_error, native_path.get_base_dir())
	assert_contains(
		create_error,
		"flatpak override --user --filesystem=%s org.godotengine.Godot" % ide_dir,
		"the refusal must carry the grant that fixes it",
	)
	assert_eq(configured.get("status"), "error")
	assert_eq(configured.get("message"), create_error)
	assert_eq(facade_configure, create_error, "Configure must stop before launch discovery")
	assert_eq(facade_status, "")
	assert_eq(status.get("status"), McpClient.Status.NOT_CONFIGURED)
	assert_eq(status.get("error_msg"), "")
	assert_false(DirAccess.dir_exists_absolute(home.path_join(".config")),
		"a refused Configure must not create the ordinary location")
	assert_false(DirAccess.dir_exists_absolute(ide_dir),
		"nor a per-app directory that only this sandbox would see")
	assert_false(DirAccess.dir_exists_absolute(own_config.path_join("Code")))
	_remove_dir_recursive(home)


func test_every_strategy_refuses_to_create_a_file_the_resolution_cannot_vouch_for() -> void:
	## `create_error` is honoured where the file would be created, so a
	## descriptor of any config type that gains a Flatpak location is covered,
	## not only the JSON ones that have one today.
	var home := _fresh_scratch("flatpak_blind_strategies")
	var own_config := home.path_join(".var/app/org.godotengine.Godot/config")
	DirAccess.make_dir_recursive_absolute(own_config)
	var candidates := [
		"$XDG_CONFIG_HOME/App/settings.conf",
		"~/.var/app/com.example.Ide/config/App/settings.conf",
	]
	var yaml := McpClient.new()
	yaml.id = "yaml_test"
	yaml.display_name = "YAML Test"
	yaml.config_type = "yaml"
	yaml.server_key_path = PackedStringArray(["mcp_servers"])
	var clients: Array[McpClient] = [
		_make_test_json_client(candidates[0]),
		_make_test_toml_client(candidates[0]),
		yaml,
		_make_test_dsh_client(candidates[0]),
	]
	for client in clients:
		client.config_path_candidates = {
			"darwin": candidates, "windows": candidates, "linux": candidates, "unix": candidates,
		}
	var saved := _enter_environment({
		"HOME": home, "XDG_CONFIG_HOME": own_config, "HOST_XDG_CONFIG_HOME": "",
	})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;host;"))
	var url := "http://127.0.0.1:8000/mcp"
	var results := {
		"json": McpJsonStrategy.configure(clients[0], "godot-ai", url),
		"toml": McpTomlStrategy.configure(clients[1], "godot-ai", url),
		"yaml": McpYamlStrategy.configure(clients[2], "godot-ai", url),
		"dsh": McpDshStrategy.configure(clients[3], "godot-ai", url, _test_attach_launch()),
	}
	_leave_environment(saved)

	for config_type in results:
		assert_eq(results[config_type].get("status"), "error", config_type)
		assert_contains(str(results[config_type].get("message", "")), "flatpak override --user",
			"%s must return the resolution's refusal" % config_type)
	assert_false(DirAccess.dir_exists_absolute(home.path_join(".config")),
		"no strategy may create the ordinary location")
	assert_false(DirAccess.dir_exists_absolute(own_config.path_join("App")))
	_remove_dir_recursive(home)


func test_nested_client_follows_its_host_app_when_its_own_directory_is_missing() -> void:
	## A VS Code extension keeps its settings inside VS Code's. With the
	## extension's directory nowhere yet, taking the first location would build
	## a second ~/.config/Code tree beside a Flatpak-only VS Code, and that
	## stray tree would then pass for an install outside Flatpak.
	var root := _fresh_scratch("candidate_nested_client")
	var native_ide := root.path_join("config/Code/User")
	var flatpak_ide := root.path_join("var-app/com.example.Ide/config/Code/User")
	DirAccess.make_dir_recursive_absolute(flatpak_ide.path_join("globalStorage"))
	var extension_file := "globalStorage/publisher.extension/settings/mcp_settings.json"
	var extension := _make_two_location_client(
		native_ide.path_join(extension_file), flatpak_ide.path_join(extension_file)
	)
	var ide := _make_two_location_client(
		native_ide.path_join("mcp.json"), flatpak_ide.path_join("mcp.json")
	)
	McpPathTemplate._set_flatpak_info_for_test("")
	var extension_target := extension.resolved_config_path()
	var configured := McpJsonStrategy.configure(extension, "godot-ai", "http://127.0.0.1:8000/mcp")
	var ide_target := ide.resolved_config_path()
	McpPathTemplate._set_flatpak_info_for_test(null)

	assert_eq(extension_target, flatpak_ide.path_join(extension_file),
		"the extension's entry belongs inside the app that would host it")
	assert_eq(configured.get("status"), "ok")
	assert_eq(ide_target, flatpak_ide.path_join("mcp.json"),
		"configuring the extension must not change where its host app is found")
	assert_false(DirAccess.dir_exists_absolute(root.path_join("config")),
		"no settings tree may appear for an install that does not exist")
	_remove_dir_recursive(root)


func test_hidden_flatpak_ide_does_not_block_an_install_outside_flatpak() -> void:
	var home := _fresh_scratch("flatpak_native_ide_home")
	var own_config := home.path_join(".var/app/org.godotengine.Godot/config")
	DirAccess.make_dir_recursive_absolute(own_config)
	var native_path := home.path_join(".config/Code/User/mcp.json")
	## The app's own directory is enough; it need not have created User/ yet.
	DirAccess.make_dir_recursive_absolute(home.path_join(".config/Code"))
	var client := _make_two_location_client(
		_XDG_CLIENT_TEMPLATE, "~/.var/app/com.example.Ide/config/Code/User/mcp.json"
	)
	var saved := _enter_environment({
		"HOME": home, "XDG_CONFIG_HOME": own_config, "HOST_XDG_CONFIG_HOME": "",
	})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;host;"))
	var resolution := client.resolved_config_path_details()
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	_leave_environment(saved)

	assert_eq(resolution.get("path"), native_path)
	assert_eq(str(resolution.get("create_error", "")), "",
		"a directory the client created is evidence enough to write there")
	assert_eq(configured.get("status"), "ok")
	assert_true(FileAccess.file_exists(native_path))
	_remove_dir_recursive(home)


func test_granted_flatpak_ide_is_configured_from_a_flatpak_editor() -> void:
	## After `flatpak override --filesystem=~/.var/app/<ide-id>` the directory
	## is visible, and the entry belongs in it.
	var home := _fresh_scratch("flatpak_granted_ide_home")
	var own_config := home.path_join(".var/app/org.godotengine.Godot/config")
	DirAccess.make_dir_recursive_absolute(own_config)
	var ide_dir := home.path_join(".var/app/com.example.Ide")
	var flatpak_path := ide_dir.path_join("config/Code/User/mcp.json")
	DirAccess.make_dir_recursive_absolute(flatpak_path.get_base_dir())
	var client := _make_two_location_client(
		_XDG_CLIENT_TEMPLATE, "~/.var/app/com.example.Ide/config/Code/User/mcp.json"
	)
	var saved := _enter_environment({
		"HOME": home, "XDG_CONFIG_HOME": own_config, "HOST_XDG_CONFIG_HOME": "",
	})
	## The grant is what makes the directory visible, so the sandbox lists it,
	## and Flatpak mounts it over the tmpfs that hides ~/.var/app.
	McpPathTemplate._set_flatpak_info_for_test(
		_flatpak_info("xdg-run/speech-dispatcher;host;~/.var/app/com.example.Ide;"),
		_flatpak_mountinfo([home, own_config.get_base_dir(), ide_dir], [home.path_join(".var/app")]),
	)
	var resolution := client.resolved_config_path_details()
	var write_error := client.config_write_error()
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	## The same directory in view with no grant behind it is not the IDE's.
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;host;"))
	var ungranted := client.config_write_error()
	_leave_environment(saved)

	assert_eq(resolution.get("path"), flatpak_path)
	assert_eq(str(resolution.get("create_error", "")), "")
	assert_eq(write_error, "")
	assert_eq(configured.get("status"), "ok")
	assert_true(FileAccess.file_exists(flatpak_path))
	assert_false(DirAccess.dir_exists_absolute(home.path_join(".config")))
	assert_contains(
		ungranted,
		"flatpak override --user --filesystem=%s org.godotengine.Godot" % ide_dir,
		"the home does not bring another app's directory with it",
	)
	_remove_dir_recursive(home)


func test_flatpak_ide_descriptors_keep_path_template_as_the_first_candidate() -> void:
	## `path_template` stays the documented location outside Flatpak, and the
	## per-app candidate must name one Flatpak app's directory: that shape is
	## what the hidden-directory rule recognises.
	var with_flatpak_candidate := PackedStringArray()
	for id in McpClientRegistry.ids():
		var client := McpClientRegistry.get_by_id(id)
		var candidates: Array = client.config_path_candidates.get("linux", [])
		if candidates.is_empty():
			continue
		with_flatpak_candidate.append(id)
		assert_eq(str(candidates[0]), str(client.path_template.get("linux", "")),
			"%s: the first Linux candidate must be path_template" % id)
		for index in range(1, candidates.size()):
			assert_true(str(candidates[index]).begins_with("~/.var/app/"),
				"%s: %s is not a Flatpak per-app path" % [id, candidates[index]])
	with_flatpak_candidate.sort()
	assert_eq(
		with_flatpak_candidate,
		PackedStringArray(["cline", "kilo_code", "roo_code", "vscode", "zed", "zoo_code"]),
		"VS Code, its extensions and Zed are the clients with a maintained Flathub build",
	)


func test_linux_descriptors_find_a_flatpak_ide_from_an_editor_outside_flatpak() -> void:
	if OS.get_name() == "macOS" or OS.get_name() == "Windows":
		skip("Linux path templates")
		return
	var home := _fresh_scratch("flatpak_ide_descriptor_home")
	var vscode_user := ".var/app/com.visualstudio.code/config/Code/User"
	var expected := {
		"vscode": vscode_user.path_join("mcp.json"),
		"cline": vscode_user.path_join(
			"globalStorage/saoudrizwan.claude-dev/settings/cline_mcp_settings.json"
		),
		"kilo_code": vscode_user.path_join("globalStorage/kilocode.kilo-code/settings/mcp_settings.json"),
		"roo_code": vscode_user.path_join(
			"globalStorage/rooveterinaryinc.roo-cline/settings/mcp_settings.json"
		),
		"zoo_code": vscode_user.path_join(
			"globalStorage/zoocodeorganization.zoo-code/settings/mcp_settings.json"
		),
		"zed": ".var/app/dev.zed.Zed/config/zed/settings.json",
	}
	## What a Flatpak IDE that has been started leaves behind. No extension has
	## run, so each one is found through VS Code's own directories.
	DirAccess.make_dir_recursive_absolute(home.path_join(vscode_user).path_join("globalStorage"))
	DirAccess.make_dir_recursive_absolute(home.path_join(".var/app/dev.zed.Zed/config/zed"))
	var saved := _enter_environment({"HOME": home, "XDG_CONFIG_HOME": "", "HOST_XDG_CONFIG_HOME": ""})
	McpPathTemplate._set_flatpak_info_for_test("")
	var resolved := {}
	for id in expected:
		resolved[id] = McpClientRegistry.get_by_id(id).resolved_config_path_details()
	_leave_environment(saved)

	for id in expected:
		assert_eq(resolved[id].get("path"), home.path_join(expected[id]), id)
		assert_eq(str(resolved[id].get("create_error", "")), "", id)
	_remove_dir_recursive(home)


func test_linux_manual_instructions_name_the_flatpak_file_the_editor_cannot_see() -> void:
	## A refused Configure leaves the user with this text, and Zed is always
	## edited by hand: naming only ~/.config would send a Flatpak-IDE user to a
	## file the IDE never reads.
	if OS.get_name() == "macOS" or OS.get_name() == "Windows":
		skip("Linux path templates")
		return
	var home := _fresh_scratch("flatpak_manual_home")
	var own_config := home.path_join(".var/app/org.godotengine.Godot/config")
	DirAccess.make_dir_recursive_absolute(own_config)
	## Resolve the attach launcher under the real HOME first. It is cached per
	## launch context, so the calls below reuse it instead of searching the
	## scratch home and caching "no launcher" for the rest of the session.
	McpClientConfigurator.resolve_attach_launch(McpClientConfigurator.capture_launch_context())
	var saved := _enter_environment({
		"HOME": home, "XDG_CONFIG_HOME": own_config, "HOST_XDG_CONFIG_HOME": "",
	})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;host;"))
	var blind := McpClientConfigurator.manual_command("zed")
	var refused := McpClientConfigurator.configure("vscode")
	McpPathTemplate._set_flatpak_info_for_test("")
	var outside := McpClientConfigurator.manual_command("zed")
	_leave_environment(saved)

	var flatpak_settings := home.path_join(".var/app/dev.zed.Zed/config/zed/settings.json")
	assert_contains(blind, home.path_join(".config/zed/settings.json"))
	assert_contains(blind, "A Flatpak build keeps this file at %s instead" % flatpak_settings)
	assert_false(outside.contains("A Flatpak build keeps this file"),
		"outside a sandbox nothing is hidden, so there is nothing to add")
	assert_eq(refused.get("status"), "error")
	assert_contains(
		str(refused.get("message", "")),
		"--filesystem=%s" % home.path_join(".var/app/com.visualstudio.code"),
	)
	assert_false(DirAccess.dir_exists_absolute(home.path_join(".config")),
		"the refused Configure must not have written anything")
	_remove_dir_recursive(home)


# ----- Flatpak editor: files only the sandbox can see -----

const _UNSHARED_CLIENT_TEMPLATE := "~/.client/mcp.json"
const _HOME_OVERRIDE := "flatpak override --user --filesystem=home org.godotengine.Godot"


func test_flatpak_sandbox_without_the_home_refuses_to_write_a_file_only_it_can_see() -> void:
	## The reported failure: with `--nofilesystem=host` the sandbox's home is a
	## private tmpfs. Configure wrote ~/.cursor/mcp.json there, read it back,
	## and reported "configured" while the host had no such file.
	var home := _fresh_scratch("flatpak_unshared_home")
	var own_dir := home.path_join(".var/app/org.godotengine.Godot")
	DirAccess.make_dir_recursive_absolute(own_dir.path_join("config"))
	var path := home.path_join(".client/mcp.json")
	var client := _make_test_json_client(_UNSHARED_CLIENT_TEMPLATE)
	client.display_name = "Unshared Test"
	var saved := _enter_environment({
		"HOME": home, "XDG_CONFIG_HOME": own_dir.path_join("config"), "HOST_XDG_CONFIG_HOME": "",
	})
	McpPathTemplate._set_flatpak_info_for_test(
		_flatpak_info("xdg-run/speech-dispatcher;"), _flatpak_mountinfo([own_dir])
	)
	var url := "http://127.0.0.1:8000/mcp"
	var resolution := client.resolved_config_path_details()
	var write_error := client.config_write_error()
	var configured := McpJsonStrategy.configure(client, "godot-ai", url)
	var status := McpJsonStrategy.check_status_details(client, "godot-ai", url)
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	var facade_write := McpClientConfigurator._config_write_error(client, "configure")
	var facade_remove := McpClientConfigurator._config_write_error(client, "remove")
	var facade_status := McpClientConfigurator._config_path_resolution_error(client)
	_leave_environment(saved)

	assert_eq(resolution.get("path"), path, "status keeps reading the path the client uses")
	assert_eq(resolution.get("error"), "", "an unseen client must not turn its row into an error")
	assert_contains(write_error, path)
	assert_contains(write_error, "Unshared Test")
	assert_contains(write_error, _HOME_OVERRIDE, "the refusal must carry the grant that fixes it")
	assert_contains(write_error, "docs/steam-capability-directory.md")
	assert_false(write_error.contains("Flatpak was asked to share"), "no grant names this path")
	assert_eq(configured.get("status"), "error")
	assert_eq(configured.get("message"), write_error)
	assert_eq(removed.get("status"), "error", "Remove cannot vouch for a file it cannot see either")
	assert_eq(removed.get("message"), write_error)
	assert_eq(facade_write, write_error, "the facade must stop before launcher discovery and the lock")
	assert_eq(facade_remove, write_error)
	assert_eq(facade_status, "")
	assert_eq(status.get("status"), McpClient.Status.NOT_CONFIGURED)
	assert_eq(status.get("error_msg"), "")
	assert_false(DirAccess.dir_exists_absolute(home.path_join(".client")),
		"a refused Configure must not write into the sandbox's private home")
	_remove_dir_recursive(home)


func test_unshared_flatpak_path_blocks_an_update_as_well_as_a_create() -> void:
	## `create_error` only stops a file being created. A file that already
	## sits at a path the sandbox does not share is the sandbox's own copy, so
	## this refusal must hold with the file present too.
	var home := _fresh_scratch("flatpak_unshared_existing")
	var path := home.path_join(".client/mcp.json")
	var private_copy := '{"mcpServers":{"godot-ai":{"url":"http://127.0.0.1:8000/mcp"}}}'
	_write_text(path, private_copy)
	var client := _make_test_json_client(_UNSHARED_CLIENT_TEMPLATE)
	var saved := _enter_environment({"HOME": home})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;"))
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:9000/mcp")
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	_leave_environment(saved)

	assert_eq(configured.get("status"), "error")
	assert_contains(str(configured.get("message", "")), _HOME_OVERRIDE)
	assert_eq(removed.get("status"), "error")
	assert_eq(_read_text(path), private_copy, "neither action may touch the file")
	assert_false(FileAccess.file_exists(path + ".backup"))
	_remove_dir_recursive(home)


func test_every_strategy_refuses_to_write_an_unshared_flatpak_path() -> void:
	var home := _fresh_scratch("flatpak_unshared_strategies")
	var template := "~/.app/settings.conf"
	var yaml := McpClient.new()
	yaml.id = "yaml_test"
	yaml.display_name = "YAML Test"
	yaml.config_type = "yaml"
	yaml.path_template = {
		"darwin": template, "windows": template, "linux": template, "unix": template,
	}
	yaml.server_key_path = PackedStringArray(["mcp_servers"])
	var json := _make_test_json_client(template)
	var toml := _make_test_toml_client(template)
	var dsh := _make_test_dsh_client(template)
	var saved := _enter_environment({"HOME": home})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;"))
	var url := "http://127.0.0.1:8000/mcp"
	var results := {
		"json configure": McpJsonStrategy.configure(json, "godot-ai", url),
		"json remove": McpJsonStrategy.remove(json, "godot-ai"),
		"toml configure": McpTomlStrategy.configure(toml, "godot-ai", url),
		"toml remove": McpTomlStrategy.remove(toml, "godot-ai"),
		"yaml configure": McpYamlStrategy.configure(yaml, "godot-ai", url),
		"yaml remove": McpYamlStrategy.remove(yaml, "godot-ai"),
		"dsh configure": McpDshStrategy.configure(dsh, "godot-ai", url, _test_attach_launch()),
		"dsh remove": McpDshStrategy.remove(dsh, "godot-ai"),
	}
	_leave_environment(saved)

	assert_eq(results.size(), 8)
	for action in results:
		assert_eq(results[action].get("status"), "error", action)
		assert_contains(str(results[action].get("message", "")), _HOME_OVERRIDE,
			"%s must return the resolution's refusal" % action)
	assert_false(DirAccess.dir_exists_absolute(home.path_join(".app")),
		"no strategy may create the unshared location")
	_remove_dir_recursive(home)


func test_flatpak_grants_make_their_directories_configurable_without_the_home() -> void:
	## A sandbox without the home still reaches what it was granted. Flatpak
	## mounts `~/dir` at its own path, and `xdg-config/<dir>` at the host's
	## ~/.config/<dir> as well as inside the per-app directory. Refusing those
	## would break a setup that works.
	var home := _fresh_scratch("flatpak_granted_home")
	var own_dir := home.path_join(".var/app/org.godotengine.Godot")
	## What an earlier mount of the grant leaves behind in the per-app
	## directory: an empty directory that is not the host's.
	DirAccess.make_dir_recursive_absolute(own_dir.path_join("config/Code"))
	DirAccess.make_dir_recursive_absolute(home.path_join(".client"))
	DirAccess.make_dir_recursive_absolute(home.path_join(".config/Code"))
	var clients := {
		home.path_join(".client/mcp.json"): _make_test_json_client(_UNSHARED_CLIENT_TEMPLATE),
		home.path_join(".config/Code/User/mcp.json"): _make_test_json_client(_XDG_CLIENT_TEMPLATE),
	}
	var saved := _enter_environment({
		"HOME": home, "XDG_CONFIG_HOME": own_dir.path_join("config"), "HOST_XDG_CONFIG_HOME": "",
	})
	McpPathTemplate._set_flatpak_info_for_test(
		_flatpak_info("xdg-run/speech-dispatcher;xdg-config/Code;~/.client;"),
		_flatpak_mountinfo([own_dir, home.path_join(".client"), home.path_join(".config/Code")]),
	)
	var url := "http://127.0.0.1:8000/mcp"
	var results := {}
	for path in clients:
		var client: McpClient = clients[path]
		var configured := McpJsonStrategy.configure(client, "godot-ai", url)
		results[path] = {
			"resolved": client.resolved_config_path(),
			"write_error": client.config_write_error(),
			"configured": configured,
			"written": FileAccess.file_exists(path),
			"status": McpJsonStrategy.check_status(client, "godot-ai", url),
			"removed": McpJsonStrategy.remove(client, "godot-ai"),
		}
	_leave_environment(saved)

	assert_eq(results.size(), 2)
	for path in results:
		var result: Dictionary = results[path]
		assert_eq(result["resolved"], path)
		assert_eq(result["write_error"], "", path)
		assert_eq(result["configured"].get("status"), "ok", path)
		assert_true(result["written"], "the entry must land in the granted directory: %s" % path)
		assert_eq(result["status"], McpClient.Status.CONFIGURED, path)
		assert_eq(result["removed"].get("status"), "ok", path)
	assert_false(DirAccess.dir_exists_absolute(own_dir.path_join("config/Code/User")),
		"nothing may be written through the per-app directory")
	_remove_dir_recursive(home)


func test_flatpak_grant_the_sandbox_did_not_mount_refuses_configure() -> void:
	## `/.flatpak-info` lists what Flatpak was asked for. It skips a granted
	## directory that does not exist when the app starts, and it leaves out
	## denials: a directory hidden with --nofilesystem under a `home` grant is
	## an empty tmpfs. Only the mounts tell either from a shared directory.
	if OS.get_name() == "Windows":
		skip("a mount table holds POSIX paths, and no drive path lies under its root")
		return
	var home := _fresh_scratch("flatpak_unmounted_home")
	var own_dir := home.path_join(".var/app/org.godotengine.Godot")
	var granted := home.path_join(".client")
	DirAccess.make_dir_recursive_absolute(own_dir)
	DirAccess.make_dir_recursive_absolute(granted)
	var client := _make_test_json_client(_UNSHARED_CLIENT_TEMPLATE)
	var sandboxes := {
		"granted directory was absent at launch": [
			"~/.client;", _flatpak_mountinfo([own_dir]),
			"Flatpak was asked to share %s but mounted nothing there" % granted,
		],
		"denial hides the directory under a home grant": [
			"home;", _flatpak_mountinfo([home, own_dir], [granted]),
			"Flatpak hides %s from this sandbox, as a --nofilesystem rule does" % granted,
		],
		"the home is mounted read-only": [
			"home;", _flatpak_mountinfo([home + ":ro", own_dir]),
			"%s is mounted read-only" % home,
		],
		"granted and mounted": ["~/.client;", _flatpak_mountinfo([own_dir, granted]), ""],
		"home shared": ["xdg-run/speech-dispatcher;host;", _flatpak_mountinfo([home, own_dir]), ""],
		## Unreadable evidence leaves the grant's answer standing.
		"no mount list": ["~/.client;", "", ""],
	}
	var saved := _enter_environment({"HOME": home})
	var write_errors := {}
	for sandbox in sandboxes:
		McpPathTemplate._set_flatpak_info_for_test(
			_flatpak_info(sandboxes[sandbox][0]), sandboxes[sandbox][1]
		)
		write_errors[sandbox] = client.config_write_error()
	_leave_environment(saved)

	assert_eq(write_errors.size(), sandboxes.size())
	for sandbox in sandboxes:
		var reason := str(sandboxes[sandbox][2])
		if reason.is_empty():
			assert_eq(write_errors[sandbox], "", sandbox)
			continue
		assert_contains(write_errors[sandbox], reason,
			"%s: the refusal must say why the grant is not in effect" % sandbox)
		assert_false(write_errors[sandbox].contains("flatpak override"),
			"%s: the grant is already there, so granting it again fixes nothing" % sandbox)
		assert_contains(write_errors[sandbox], "docs/steam-capability-directory.md", sandbox)
	_remove_dir_recursive(home)


func test_granted_app_directory_flatpak_did_not_mount_refuses_configure() -> void:
	## Flatpak hides ~/.var/app behind a tmpfs and binds a granted app
	## directory into it only if it exists at launch. A path under a skipped
	## one lies on that tmpfs, which sits between the home and the grant.
	if OS.get_name() == "Windows":
		skip("a mount table holds POSIX paths, and no drive path lies under its root")
		return
	var home := _fresh_scratch("flatpak_unmounted_app_dir")
	var apps := home.path_join(".var/app")
	var own_dir := apps.path_join("org.godotengine.Godot")
	var ide_dir := apps.path_join("com.example.Ide")
	DirAccess.make_dir_recursive_absolute(own_dir)
	var client := _make_test_json_client("~/.var/app/com.example.Ide/config/Code/User/mcp.json")
	var saved := _enter_environment({"HOME": home})
	McpPathTemplate._set_flatpak_info_for_test(
		_flatpak_info("host;~/.var/app/com.example.Ide;"), _flatpak_mountinfo([home, own_dir], [apps])
	)
	var skipped := client.config_write_error()
	McpPathTemplate._set_flatpak_info_for_test(
		_flatpak_info("host;~/.var/app/com.example.Ide;"),
		_flatpak_mountinfo([home, own_dir, ide_dir], [apps]),
	)
	var mounted := client.config_write_error()
	_leave_environment(saved)

	assert_contains(skipped, "Flatpak was asked to share %s but mounted nothing there" % ide_dir)
	assert_eq(mounted, "")
	_remove_dir_recursive(home)


func test_home_reached_through_a_link_is_found_among_the_mounts_by_its_real_path() -> void:
	## ostree systems keep homes in /var/home behind a /home link, and HOME may
	## use either spelling. The kernel lists mounts by real path.
	if OS.get_name() == "Windows":
		skip("creating POSIX symlinks is not portable on Windows")
		return
	var scratch := _fresh_scratch("flatpak_linked_home")
	var real_home := scratch.path_join("var/home/dev")
	var linked_home := scratch.path_join("home/dev")
	DirAccess.make_dir_recursive_absolute(real_home.path_join(".client"))
	var rc := OS.execute("ln", ["-s", "var/home", scratch.path_join("home")])
	var directory := DirAccess.open(scratch)
	if rc != 0 or directory == null or not directory.is_link(scratch.path_join("home")):
		skip("could not create a symlink on this platform")
		return
	var client := _make_test_json_client(_UNSHARED_CLIENT_TEMPLATE)
	var saved := _enter_environment({"HOME": linked_home})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("home;"), _flatpak_mountinfo([real_home]))
	var home_shared := client.config_write_error()
	McpPathTemplate._set_flatpak_info_for_test(
		_flatpak_info("~/.client;"), _flatpak_mountinfo([real_home.path_join(".client")])
	)
	var granted := client.config_write_error()
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("~/.client;"), _flatpak_mountinfo([]))
	var skipped := client.config_write_error()
	_leave_environment(saved)

	assert_eq(home_shared, "")
	assert_eq(granted, "")
	assert_contains(
		skipped,
		"Flatpak was asked to share %s but mounted nothing there" % linked_home.path_join(".client"),
		"the refusal keeps the spelling the user knows",
	)
	DirAccess.remove_absolute(scratch.path_join("home"))
	_remove_dir_recursive(scratch)


func test_unshared_path_outside_the_home_names_its_own_directory() -> void:
	## `--filesystem=home` does not reach a config kept outside the home (a
	## CODEX_HOME on another disk), so the refusal names the directory.
	if OS.get_name() == "Windows":
		skip("a Flatpak grant names a POSIX path")
		return
	var scratch := _fresh_scratch("flatpak_outside_home")
	var directory := scratch.path_join("elsewhere/client")
	var client := _make_test_json_client(directory.path_join("mcp.json"))
	var saved := _enter_environment({"HOME": scratch.path_join("home")})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("home;"))
	var ungranted := client.config_write_error()
	McpPathTemplate._set_flatpak_info_for_test(
		_flatpak_info("home;%s;" % scratch.path_join("elsewhere"))
	)
	var granted := client.config_write_error()
	_leave_environment(saved)

	assert_contains(
		ungranted, "flatpak override --user --filesystem=%s org.godotengine.Godot" % directory
	)
	assert_false(ungranted.contains("--filesystem=home"),
		"the home is shared already and does not hold this path")
	assert_eq(granted, "")
	_remove_dir_recursive(scratch)


func test_read_only_flatpak_grant_reports_status_and_refuses_writes() -> void:
	## A `:ro` grant shows the client's real file, so status must keep reading
	## it. It cannot be changed from the sandbox, so Remove must say why
	## instead of failing on the write.
	var home := _fresh_scratch("flatpak_read_only_home")
	var path := home.path_join(".client/mcp.json")
	var url := "http://127.0.0.1:8000/mcp"
	var host_file := '{"mcpServers":{"godot-ai":{"url":"%s"}}}' % url
	_write_text(path, host_file)
	var client := _make_test_json_client(_UNSHARED_CLIENT_TEMPLATE)
	var saved := _enter_environment({"HOME": home})
	McpPathTemplate._set_flatpak_info_for_test(
		_flatpak_info("home:ro;xdg-run/speech-dispatcher;"), _flatpak_mountinfo([home + ":ro"])
	)
	var status := McpJsonStrategy.check_status_details(client, "godot-ai", url)
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:9000/mcp")
	## A read-only grant on the client's own directory stays read-only under
	## a writable home, so it is the grant that has to change.
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("home;~/.client:ro;"))
	var narrower := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:9000/mcp")
	_leave_environment(saved)

	assert_eq(status.get("status"), McpClient.Status.CONFIGURED,
		"status must report what the client has, not that the row is broken")
	assert_eq(status.get("error_msg"), "")
	assert_eq(removed.get("status"), "error")
	assert_contains(str(removed.get("message", "")), _HOME_OVERRIDE)
	assert_eq(configured.get("status"), "error")
	assert_eq(narrower.get("status"), "error")
	assert_contains(
		str(narrower.get("message", "")),
		"flatpak override --user --filesystem=~/.client org.godotengine.Godot",
	)
	assert_eq(_read_text(path), host_file)
	_remove_dir_recursive(home)


func test_flatpak_grant_for_the_file_alone_is_not_enough_to_write_it() -> void:
	## Verified live with `--filesystem=~/.claude.json`: Flatpak mounts the file
	## by itself, and a config file is replaced by rename, which cannot land on
	## a mount point. The write failed with "Cannot write to". Status can still
	## read such a file, and the refusal has to name a grant that works.
	var home := _fresh_scratch("flatpak_file_grant")
	var path := home.path_join(".client.json")
	var url := "http://127.0.0.1:8000/mcp"
	var host_file := '{"mcpServers":{"godot-ai":{"url":"%s"}}}' % url
	_write_text(path, host_file)
	var client := _make_test_json_client("~/.client.json")
	var saved := _enter_environment({"HOME": home})
	McpPathTemplate._set_flatpak_info_for_test(
		_flatpak_info("xdg-run/speech-dispatcher;~/.client.json;"), _flatpak_mountinfo([path])
	)
	var status := McpJsonStrategy.check_status(client, "godot-ai", url)
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:9000/mcp")
	_leave_environment(saved)

	assert_eq(status, McpClient.Status.CONFIGURED)
	assert_eq(configured.get("status"), "error")
	assert_contains(str(configured.get("message", "")), _HOME_OVERRIDE)
	assert_eq(_read_text(path), host_file)
	_remove_dir_recursive(home)


func test_merge_tier_client_refuses_tiers_the_flatpak_sandbox_does_not_share() -> void:
	## Pi, OpenCode and Oh My Pi resolve their files in the JSON strategy, not
	## through `resolved_config_path_details`, so the gate has to be there too.
	var home := _fresh_scratch("flatpak_unshared_tiers")
	var own_dir := home.path_join(".var/app/org.godotengine.Godot")
	DirAccess.make_dir_recursive_absolute(own_dir)
	DirAccess.make_dir_recursive_absolute(home.path_join(".pi"))
	var inside := _make_merged_json_client(
		PackedStringArray(["~/.pi/agent/mcp.json", "~/.pi/agent/.mcp.json"])
	)
	## One tier under the grant is not enough: the other may hold the
	## definition the client uses.
	var straddling := _make_merged_json_client(
		PackedStringArray(["~/.pi/agent/mcp.json", "~/.elsewhere/.mcp.json"])
	)
	var url := "http://127.0.0.1:8000/mcp"
	var saved := _enter_environment({"HOME": home})
	McpPathTemplate._set_flatpak_info_for_test(
		_flatpak_info("xdg-run/speech-dispatcher;"), _flatpak_mountinfo([own_dir])
	)
	var unshared_configure := McpJsonStrategy.configure(inside, "godot-ai", url)
	var unshared_remove := McpJsonStrategy.remove(inside, "godot-ai")
	var unshared_status := McpJsonStrategy.check_status_details(inside, "godot-ai", url)
	McpPathTemplate._set_flatpak_info_for_test(
		_flatpak_info("xdg-run/speech-dispatcher;~/.pi;"),
		_flatpak_mountinfo([own_dir, home.path_join(".pi")]),
	)
	var straddling_configure := McpJsonStrategy.configure(straddling, "godot-ai", url)
	var straddling_remove := McpJsonStrategy.remove(straddling, "godot-ai")
	var nothing_written := not DirAccess.dir_exists_absolute(home.path_join(".pi/agent"))
	var granted_configure := McpJsonStrategy.configure(inside, "godot-ai", url)
	var granted_status := McpJsonStrategy.check_status(inside, "godot-ai", url)
	var granted_remove := McpJsonStrategy.remove(inside, "godot-ai")
	_leave_environment(saved)

	for refused in [unshared_configure, unshared_remove]:
		assert_eq(refused.get("status"), "error")
		assert_contains(str(refused.get("message", "")), home.path_join(".pi/agent/mcp.json"))
		assert_contains(str(refused.get("message", "")), _HOME_OVERRIDE)
	assert_eq(unshared_status.get("status"), McpClient.Status.NOT_CONFIGURED)
	assert_eq(unshared_status.get("error_msg"), "")
	for refused in [straddling_configure, straddling_remove]:
		assert_eq(refused.get("status"), "error")
		assert_contains(str(refused.get("message", "")), home.path_join(".elsewhere/.mcp.json"),
			"the refusal must name the tier the sandbox does not share")
	assert_true(nothing_written, "a refused Configure must leave every tier alone")
	assert_eq(granted_configure.get("status"), "ok")
	assert_eq(granted_status, McpClient.Status.CONFIGURED)
	assert_eq(granted_remove.get("status"), "ok")
	_remove_dir_recursive(home)


func test_cli_client_is_gated_on_the_file_its_cli_or_fallback_would_write() -> void:
	## Claude Code falls back to writing ~/.claude.json when `claude` cannot
	## run in the sandbox. When it can, the CLI writes the same file from
	## inside the same sandbox, and sweeps it at every scope before registering.
	var es := EditorInterface.get_editor_settings()
	if es == null:
		skip("EditorSettings unavailable in test environment")
		return
	var home := _fresh_scratch("flatpak_unshared_cli")
	var fallback := _make_cli_json_fallback_client("~/.cli-client.json")
	var scoped := _make_scope_cli_client("~/.cli-client.json")
	## A CLI that resolves. `true` stands in for it, so a refusal that went
	## missing would run nothing worse.
	var runnable := _make_scope_cli_client("~/.cli-client.json")
	runnable.cli_names = PackedStringArray(["true"])
	## A CLI client whose file is not where its entry goes.
	var detected := _make_cli_json_fallback_client("~/.cli-client.json")
	detected.server_key_path = PackedStringArray()
	var url := "http://127.0.0.1:8000/mcp"
	var saved := _enter_environment({"HOME": home})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;"))
	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, McpSettings.DEFAULT_CLIENT_SCOPE)
	var refusals := {
		"fallback configure": McpClientConfigurator._dispatch_configure(fallback, url),
		"fallback remove": McpClientConfigurator._dispatch_remove(fallback),
		"cli configure": McpCliStrategy.configure(runnable, "godot-ai", url, _test_attach_launch()),
		"cli remove": McpCliStrategy.remove(runnable, "godot-ai"),
	}
	var user_scope := McpCliStrategy.configure_write_error(scoped)
	var user_remove := McpCliStrategy.remove_write_error(scoped)
	var facade := McpClientConfigurator._config_write_error(scoped, "configure")
	var facade_remove := McpClientConfigurator._config_write_error(scoped, "remove")
	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, "local")
	var local_scope := McpCliStrategy.configure_write_error(scoped)
	var local_remove := McpCliStrategy.remove_write_error(scoped)
	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, "project")
	var project_scope := McpCliStrategy.configure_write_error(scoped)
	var project_remove := McpCliStrategy.remove_write_error(scoped)
	var project_facade := McpClientConfigurator._config_write_error(scoped, "configure")
	var project_facade_remove := McpClientConfigurator._config_write_error(scoped, "remove")
	var project_cli_configure := McpCliStrategy.configure(
		runnable, "godot-ai", url, _test_attach_launch()
	)
	## Remove at the project scope is left to the CLI: `true` stands in for it.
	var project_cli_remove := McpCliStrategy.remove(runnable, "godot-ai")
	var unscoped_cli := McpCliStrategy.configure_write_error(fallback)
	var unscoped_remove := McpCliStrategy.remove_write_error(fallback)
	var detection_only := McpCliStrategy.configure_write_error(detected)
	McpPathTemplate._set_flatpak_info_for_test("")
	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, McpSettings.DEFAULT_CLIENT_SCOPE)
	var outside_flatpak := McpCliStrategy.configure_write_error(scoped)
	var outside_flatpak_remove := McpCliStrategy.remove_write_error(scoped)
	_restore_client_scope()
	_leave_environment(saved)

	assert_eq(refusals.size(), 4)
	for action in refusals:
		assert_eq(refusals[action].get("status"), "error", action)
		assert_contains(str(refusals[action].get("message", "")), home.path_join(".cli-client.json"), action)
		assert_contains(str(refusals[action].get("message", "")), _HOME_OVERRIDE, action)
	assert_contains(user_scope, _HOME_OVERRIDE,
		"a CLI that runs inside the sandbox writes the same unshared file")
	assert_eq(user_remove, user_scope)
	assert_eq(facade, user_scope, "the facade must refuse before launcher discovery and the lock")
	assert_eq(facade_remove, user_scope)
	assert_eq(local_scope, user_scope, "the local scope's block goes into the same file")
	assert_eq(local_remove, user_scope)
	assert_eq(project_scope, user_scope,
		"Configure's pre-cleanup sweep removes from the file at the project scope too (#872)")
	assert_eq(project_facade, user_scope, "the facade applies Configure's rule to Configure")
	assert_eq(project_cli_configure.get("status"), "error")
	assert_eq(project_cli_configure.get("message"), user_scope)
	assert_eq(project_remove, "",
		"Remove touches the selected scope only, and the project scope's entry is not in this file")
	assert_eq(project_facade_remove, "")
	assert_false(str(project_cli_remove.get("message", "")).contains(_HOME_OVERRIDE),
		"the CLI is left to remove the project scope's entry")
	## A different display name, so the message is compared on its grant.
	assert_contains(unscoped_cli, _HOME_OVERRIDE,
		"a CLI with one place for its entry is gated whatever the scope setting says")
	assert_contains(unscoped_remove, _HOME_OVERRIDE)
	assert_eq(detection_only, "", "a file the entry does not go into decides nothing")
	assert_eq(outside_flatpak, "")
	assert_eq(outside_flatpak_remove, "")
	assert_false(FileAccess.file_exists(home.path_join(".cli-client.json")))
	_remove_dir_recursive(home)


func test_flatpak_sandbox_that_keeps_its_credentials_refuses_configure() -> void:
	## Verified live: with only `--filesystem=~/.cursor`, Configure wrote a
	## correct entry into the host's file, and the bridge that entry starts
	## found no credentials. The server had published them in the per-app
	## directory, which no client reads. Granting `xdg-config/godot-ai:create`
	## as well made the same entry connect.
	var home := _fresh_scratch("flatpak_credentials_home")
	var own_dir := home.path_join(".var/app/org.godotengine.Godot")
	var host_credentials := home.path_join(".config/godot-ai")
	DirAccess.make_dir_recursive_absolute(own_dir.path_join("config"))
	DirAccess.make_dir_recursive_absolute(host_credentials)
	DirAccess.make_dir_recursive_absolute(home.path_join(".client"))
	var granted := [own_dir, home.path_join(".client")]
	var sandboxes := {
		"client directory only": ["~/.client;", _flatpak_mountinfo(granted), true],
		## Flatpak mounts a path grant at its own location only, and the server
		## publishes in the per-app directory.
		"credentials granted by path": [
			"~/.client;~/.config/godot-ai;", _flatpak_mountinfo(granted + [host_credentials]), true,
		],
		"credentials granted read-only": [
			"~/.client;xdg-config/godot-ai:ro;",
			_flatpak_mountinfo(granted + [host_credentials + ":ro"]),
			true,
		],
		"credentials granted": [
			"~/.client;xdg-config/godot-ai:create;",
			_flatpak_mountinfo(granted + [host_credentials]),
			false,
		],
		"whole config directory": [
			"xdg-config;~/.client;", _flatpak_mountinfo(granted + [home.path_join(".config")]), false,
		],
		"home shared": ["xdg-run/speech-dispatcher;host;", _flatpak_mountinfo([home, own_dir]), false],
		"home shared, config directory denied": [
			"home;", _flatpak_mountinfo([home, own_dir], [home.path_join(".config")]), true,
		],
		"home read-only": ["home:ro;", _flatpak_mountinfo([home + ":ro", own_dir]), true],
	}
	## A mount table holds POSIX paths, and no drive path lies under its root,
	## so a directory Flatpak skipped cannot be shown on Windows.
	if OS.get_name() != "Windows":
		sandboxes["credentials granted, directory absent at launch"] = [
			"~/.client;xdg-config/godot-ai;", _flatpak_mountinfo(granted), true,
		]
	var attach := _make_claude_flat_client(_UNSHARED_CLIENT_TEMPLATE)
	var url_only := _make_test_json_client(_UNSHARED_CLIENT_TEMPLATE)
	var saved := _enter_environment({
		"HOME": home,
		"USERPROFILE": home,
		"XDG_CONFIG_HOME": own_dir.path_join("config"),
		"HOST_XDG_CONFIG_HOME": "",
		"GODOT_AI_CAPABILITY_DIR": "",
	})
	var hidden := {}
	for sandbox in sandboxes:
		McpPathTemplate._set_flatpak_info_for_test(
			_flatpak_info(sandboxes[sandbox][0]), sandboxes[sandbox][1]
		)
		hidden[sandbox] = McpPathTemplate.flatpak_hides_credentials()
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("~/.client;"), _flatpak_mountinfo(granted))
	var file_is_writable := attach.config_write_error()
	var refusal := McpClientConfigurator._credentials_error(attach)
	var url_refusal := McpClientConfigurator._credentials_error(url_only)
	## An editor told where to publish cannot be judged from here: its client
	## needs the same variable, and the setup guide says so.
	OS.set_environment("GODOT_AI_CAPABILITY_DIR", home.path_join("shared"))
	var with_override := McpPathTemplate.flatpak_hides_credentials()
	OS.unset_environment("GODOT_AI_CAPABILITY_DIR")
	## Through the facade, for a registered client whose directory is granted.
	DirAccess.make_dir_recursive_absolute(home.path_join(".cursor"))
	McpPathTemplate._set_flatpak_info_for_test(
		_flatpak_info("~/.cursor;"), _flatpak_mountinfo([own_dir, home.path_join(".cursor")])
	)
	var configured := McpClientConfigurator.configure("cursor")
	McpPathTemplate._set_flatpak_info_for_test("")
	var outside := McpPathTemplate.flatpak_hides_credentials()
	_leave_environment(saved)

	assert_eq(hidden.size(), sandboxes.size())
	for sandbox in sandboxes:
		assert_eq(hidden[sandbox], sandboxes[sandbox][2], sandbox)
	assert_eq(file_is_writable, "", "the client's own file is not the obstacle here")
	assert_contains(
		refusal,
		"flatpak override --user --filesystem=xdg-config/godot-ai:create org.godotengine.Godot",
	)
	assert_contains(refusal, "Claude Desktop Test")
	assert_contains(refusal, "docs/steam-capability-directory.md")
	assert_eq(url_refusal, "", "an entry that launches no bridge needs no credentials")
	assert_false(with_override, "GODOT_AI_CAPABILITY_DIR is the user's own arrangement")
	assert_false(outside)
	assert_eq(configured.get("status"), "error")
	assert_contains(str(configured.get("message", "")), "--filesystem=xdg-config/godot-ai:create")
	assert_false(FileAccess.file_exists(home.path_join(".cursor/mcp.json")),
		"a refused Configure must leave the client's file alone")
	_remove_dir_recursive(home)


func test_symlinked_config_is_gated_on_the_file_the_write_lands_on() -> void:
	## #534: a write follows a symlinked config to its target. With a dotfile
	## manager that target lies outside the directory the grant names.
	if OS.get_name() == "Windows":
		skip("creating POSIX symlinks is not portable on Windows")
		return
	var home := _fresh_scratch("flatpak_symlinked_config")
	var link := home.path_join(".client/mcp.json")
	var target := home.path_join("dotfiles/client-mcp.json")
	_write_text(target, "{}")
	DirAccess.make_dir_recursive_absolute(link.get_base_dir())
	var rc := OS.execute("ln", ["-s", target, link])
	var directory := DirAccess.open(link.get_base_dir())
	if rc != 0 or directory == null or not directory.is_link(link):
		skip("could not create a symlink on this platform")
		return
	var client := _make_test_json_client(_UNSHARED_CLIENT_TEMPLATE)
	var saved := _enter_environment({"HOME": home})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("~/.client;"))
	var link_only := client.config_write_error()
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("~/.client;~/dotfiles;"))
	var both := client.config_write_error()
	_leave_environment(saved)

	assert_contains(link_only, _HOME_OVERRIDE,
		"the grant covers the link, not the file a write would land on")
	assert_eq(both, "")
	_remove_dir_recursive(home)


func test_unshared_ordinary_location_outranks_the_hidden_flatpak_ide_refusal() -> void:
	## Where a Flatpak build of the client keeps its settings is beside the
	## point until the sandbox can write the ordinary location at all: the
	## advice to start the client once would send the user nowhere.
	var home := _fresh_scratch("flatpak_unshared_two_locations")
	var client := _make_two_location_client(
		_XDG_CLIENT_TEMPLATE, "~/.var/app/com.example.Ide/config/Code/User/mcp.json"
	)
	var saved := _enter_environment({
		"HOME": home,
		"XDG_CONFIG_HOME": home.path_join(".var/app/org.godotengine.Godot/config"),
		"HOST_XDG_CONFIG_HOME": "",
	})
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;"))
	var resolution := client.resolved_config_path_details()
	var write_error := client.config_write_error()
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	var facade := McpClientConfigurator._config_write_error(client, "configure")
	_leave_environment(saved)

	assert_eq(resolution.get("path"), home.path_join(".config/Code/User/mcp.json"))
	assert_contains(str(resolution.get("create_error", "")), "flatpak override --user",
		"the resolution still carries the hidden-directory refusal")
	assert_contains(write_error, _HOME_OVERRIDE)
	assert_eq(configured.get("message"), write_error, "and Configure reports the one that comes first")
	assert_eq(facade, write_error)
	assert_false(DirAccess.dir_exists_absolute(home.path_join(".config")))
	_remove_dir_recursive(home)


func test_every_registered_client_refuses_configure_from_an_unshared_flatpak_sandbox() -> void:
	## Driven through the real registry and facade so a descriptor added later,
	## whatever its strategy or path root, is covered without being listed.
	var home := _fresh_scratch("flatpak_unshared_registry")
	var environment := {
		"HOME": home,
		"USERPROFILE": home,
		"APPDATA": home.path_join("AppData/Roaming"),
		"LOCALAPPDATA": home.path_join("AppData/Local"),
		"XDG_CONFIG_HOME": home.path_join(".var/app/org.godotengine.Godot/config"),
		"HOST_XDG_CONFIG_HOME": "",
		## With the override set the credentials are never the obstacle, and
		## this sandbox has to show which refusal comes first when both apply.
		"GODOT_AI_CAPABILITY_DIR": "",
	}
	## A developer's own CODEX_HOME or OPENCODE_CONFIG must not steer this,
	## and neither may the scope their editor is set to.
	for id in McpClientRegistry.ids():
		var described := McpClientRegistry.get_by_id(id)
		for variable in [described.config_file_env, described.config_home_env]:
			if not variable.is_empty():
				environment[variable] = ""
	var es := EditorInterface.get_editor_settings()
	if es != null:
		es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, McpSettings.DEFAULT_CLIENT_SCOPE)
	var saved := _enter_environment(environment)
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;"))
	var write_errors := {}
	var configured := {}
	var removed := {}
	for id in McpClientRegistry.ids():
		var client := McpClientRegistry.get_by_id(id)
		if not client.resolved_config_path().is_empty():
			write_errors[id] = client.config_write_error()
		## Claude Code is included: the facade and its strategy both refuse
		## before anything looks for the CLI, so none is run.
		if client.automatic_config_edits:
			configured[id] = McpClientConfigurator.configure(id)
			removed[id] = McpClientConfigurator.remove(id)
	var hides_credentials := McpPathTemplate.flatpak_hides_credentials()
	_leave_environment(saved)
	_restore_client_scope()

	assert_true(write_errors.size() > 15,
		"expected most descriptors to resolve on this platform, got %d" % write_errors.size())
	for id in write_errors:
		assert_contains(write_errors[id], _HOME_OVERRIDE, "%s: a resolved path must carry the refusal" % id)
	assert_true(configured.size() > 15, "expected the automatic clients, got %d" % configured.size())
	assert_true(configured.has("claude_code"), "a client configured through its CLI is covered too")
	assert_true(hides_credentials, "this sandbox shares the credentials no more than the clients")
	for id in configured:
		assert_eq(configured[id].get("status"), "error", id)
		assert_eq(removed[id].get("status"), "error", id)
		if write_errors.has(id):
			assert_eq(configured[id].get("message"), write_errors[id],
				"%s: the grant that fixes the file and the credentials together comes first" % id)
			assert_eq(removed[id].get("message"), write_errors[id], id)
	assert_false(DirAccess.dir_exists_absolute(home),
		"no client may have been written into the private home")


func test_write_gate_is_inert_outside_flatpak() -> void:
	McpPathTemplate._set_flatpak_info_for_test("")
	var block := McpPathTemplate.flatpak_write_block("/nonexistent/godot-ai/mcp.json")
	var client := _make_test_json_client("/nonexistent/godot-ai/mcp.json")
	var write_error := client.config_write_error()
	var unresolved := McpClient.new().config_write_error()
	McpPathTemplate._set_flatpak_info_for_test(null)

	assert_eq(block, {})
	assert_eq(write_error, "")
	assert_eq(unresolved, "", "a client with no path on this platform has nothing to refuse")


func test_path_candidate_expansion_supports_directory_wildcard_and_missing_leaf() -> void:
	var root := _scratch_dir.path_join("candidate_expand")
	_remove_dir_recursive(root)
	var package_root := root.path_join("Packages/Claude_testpublisher")
	DirAccess.make_dir_recursive_absolute(package_root)
	var template := root.path_join(
		"Packages/Claude_*/LocalCache/Roaming/Claude/claude_desktop_config.json"
	)
	var candidates := McpPathTemplate.expand_path_candidates(template)
	assert_eq(candidates.size(), 1)
	assert_eq(
		candidates[0],
		package_root.path_join("LocalCache/Roaming/Claude/claude_desktop_config.json"),
		"wildcard resolution must produce a create target even when the leaf is absent",
	)
	var install_matches := McpPathTemplate.expand_path_candidates(root.path_join("Packages/Claude_*"))
	assert_eq(install_matches, PackedStringArray([package_root]))
	_remove_dir_recursive(root)


func test_wildcard_segment_match_rejects_overlapping_fixed_parts() -> void:
	assert_false(
		McpPathTemplate._wildcard_segment_matches("Claude_", "Claude_", "Claude_"),
		"prefix and suffix must not overlap inside a value shorter than their combined length",
	)
	assert_true(McpPathTemplate._wildcard_segment_matches("Claude_Beta", "Claude_", "Beta"))


func test_ordered_config_candidates_choose_effective_existing_file() -> void:
	var root := _scratch_dir.path_join("candidate_existing")
	_remove_dir_recursive(root)
	var package_root := root.path_join("Packages/Claude_store")
	var container_path := package_root.path_join(
		"LocalCache/Roaming/Claude/claude_desktop_config.json"
	)
	var roaming_path := root.path_join("Roaming/Claude/claude_desktop_config.json")
	_write_text(container_path, "container")
	_write_text(roaming_path, "roaming")
	var client := _make_candidate_json_client(root, roaming_path)
	assert_eq(
		client.resolved_config_path(),
		container_path,
		"an existing Store-private config must win over the roaming file",
	)
	_remove_if_exists(container_path)
	var create_resolution := client.resolved_config_path_details()
	assert_eq(
		create_resolution.get("path"),
		container_path,
		"an installed Store package must create its private config instead of relying on read-through",
	)
	assert_eq(
		create_resolution.get("seed_path"),
		roaming_path,
		"an existing roaming config must seed a new authoritative private file",
	)
	_remove_dir_recursive(package_root)
	assert_eq(client.resolved_config_path(), roaming_path, "roaming wins when no Store package exists")
	_remove_dir_recursive(root)


func test_candidate_fresh_private_config_seeds_roaming_losslessly() -> void:
	var root := _scratch_dir.path_join("candidate_seed_roaming")
	_remove_dir_recursive(root)
	var package_root := root.path_join("Packages/Claude_store")
	var container_path := package_root.path_join(
		"LocalCache/Roaming/Claude/claude_desktop_config.json"
	)
	var roaming_path := root.path_join("Roaming/Claude/claude_desktop_config.json")
	DirAccess.make_dir_recursive_absolute(package_root)
	var roaming_seed := JSON.stringify({
		"mcpServers": {"someone-else": {"command": "keep-me"}},
		"preferences": {"theme": "dark"},
	})
	_write_text(roaming_path, roaming_seed)
	var client := _make_candidate_json_client(root, roaming_path)
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://new")
	assert_eq(configured.get("status"), "ok")
	assert_true(FileAccess.file_exists(container_path), "Configure must create the private target")
	var private_data = JSON.parse_string(_read_text(container_path))
	assert_true(private_data.get("mcpServers", {}).has("someone-else"))
	assert_eq(private_data.get("preferences"), {"theme": "dark"})
	assert_eq(
		private_data.get("mcpServers", {}).get("godot-ai", {}).get("url"),
		"http://new",
	)
	assert_eq(_read_text(roaming_path), roaming_seed, "the roaming seed must stay byte-identical")
	_remove_dir_recursive(root)


func test_candidate_invalid_roaming_seed_fails_without_private_write() -> void:
	var root := _scratch_dir.path_join("candidate_invalid_seed")
	_remove_dir_recursive(root)
	var package_root := root.path_join("Packages/Claude_store")
	var container_path := package_root.path_join(
		"LocalCache/Roaming/Claude/claude_desktop_config.json"
	)
	var roaming_path := root.path_join("Roaming/Claude/claude_desktop_config.json")
	DirAccess.make_dir_recursive_absolute(package_root)
	var invalid_seed := "{ broken json"
	_write_text(roaming_path, invalid_seed)
	var client := _make_candidate_json_client(root, roaming_path)
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://new")
	assert_eq(configured.get("status"), "error")
	assert_contains(str(configured.get("message", "")), roaming_path)
	assert_false(FileAccess.file_exists(container_path), "an invalid seed must not create a private file")
	assert_eq(_read_text(roaming_path), invalid_seed, "a failed seed read must not rewrite roaming")
	_remove_dir_recursive(root)


## An ambiguous legacy package group must fail closed when the migrated leaf
## would be created: one of those packages may hold the servers this write is
## supposed to carry over (#1379 review).
func test_candidate_ambiguous_legacy_seed_fails_before_creating_migrated_config() -> void:
	var root := _scratch_dir.path_join("candidate_ambiguous_seed")
	_remove_dir_recursive(root)
	var data_root := root.path_join("Claude-Data/Claude_A")
	var data_path := data_root.path_join("claude_desktop_config.json")
	var legacy_path := root.path_join(
		"Packages/Claude_A/LocalCache/Roaming/Claude/claude_desktop_config.json"
	)
	DirAccess.make_dir_recursive_absolute(data_root)
	DirAccess.make_dir_recursive_absolute(root.path_join("Packages/Claude_A"))
	DirAccess.make_dir_recursive_absolute(root.path_join("Packages/Claude_B"))
	_write_text(
		legacy_path,
		JSON.stringify({"mcpServers": {"someone-else": {"command": "keep-me"}}}),
	)
	var roaming_path := root.path_join("Roaming/Claude/claude_desktop_config.json")
	var client := _make_claude_data_candidate_client(root, roaming_path)
	var resolution := client.resolved_config_path_details()
	assert_true(
		not str(resolution.get("error", "")).is_empty(),
		"an ambiguous legacy package group must surface a resolution error",
	)
	assert_contains(str(resolution.get("error", "")), "multiple matching config package paths")
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://new")
	assert_eq(configured.get("status"), "error")
	assert_false(
		FileAccess.file_exists(data_path),
		"an ambiguous seed must not create a migrated config without the legacy servers",
	)
	assert_true(FileAccess.file_exists(legacy_path), "the legacy config must stay untouched")
	_remove_dir_recursive(root)


## A migrated leaf that already exists wins before any seed search, so an
## ambiguous legacy group cannot block an update of an existing config
## (#1379 review).
func test_candidate_existing_migrated_leaf_ignores_ambiguous_legacy_group() -> void:
	var root := _scratch_dir.path_join("candidate_existing_migrated")
	_remove_dir_recursive(root)
	var data_path := root.path_join("Claude-Data/Claude_A/claude_desktop_config.json")
	var legacy_path := root.path_join(
		"Packages/Claude_A/LocalCache/Roaming/Claude/claude_desktop_config.json"
	)
	DirAccess.make_dir_recursive_absolute(root.path_join("Claude-Data/Claude_A"))
	DirAccess.make_dir_recursive_absolute(root.path_join("Packages/Claude_A"))
	DirAccess.make_dir_recursive_absolute(root.path_join("Packages/Claude_B"))
	_write_text(
		data_path,
		JSON.stringify({"mcpServers": {"someone-else": {"command": "keep-me"}}}),
	)
	_write_text(legacy_path, JSON.stringify({"mcpServers": {"legacy": {"command": "old"}}}))
	var roaming_path := root.path_join("Roaming/Claude/claude_desktop_config.json")
	var client := _make_claude_data_candidate_client(root, roaming_path)
	assert_eq(
		client.resolved_config_path(),
		data_path,
		"an existing migrated leaf must resolve without an ambiguity error",
	)
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://new")
	assert_eq(configured.get("status"), "ok")
	var data = JSON.parse_string(_read_text(data_path))
	assert_true(data.get("mcpServers", {}).has("someone-else"))
	assert_eq(data.get("mcpServers", {}).get("godot-ai", {}).get("url"), "http://new")
	_remove_dir_recursive(root)


## #1379: newer Claude builds migrated their user data out of the MSIX
## virtualized Roaming folder and read `%LOCALAPPDATA%\Claude-Data\<package>\`
## instead. A present Claude-Data package root is the file the app actually
## loads, so it must win over the legacy leaf — and a fresh migrated leaf is
## seeded from the legacy one so existing servers survive the migration.
func test_candidate_claude_data_root_is_authoritative_after_msix_migration() -> void:
	var root := _scratch_dir.path_join("candidate_claude_data")
	_remove_dir_recursive(root)
	var data_root := root.path_join("Claude-Data/Claude_store")
	var data_path := data_root.path_join("claude_desktop_config.json")
	var legacy_path := root.path_join(
		"Packages/Claude_store/LocalCache/Roaming/Claude/claude_desktop_config.json"
	)
	var roaming_path := root.path_join("Roaming/Claude/claude_desktop_config.json")
	DirAccess.make_dir_recursive_absolute(data_root)
	DirAccess.make_dir_recursive_absolute(root.path_join("Packages/Claude_store"))
	var legacy_seed := JSON.stringify({
		"mcpServers": {"someone-else": {"command": "keep-me"}},
	})
	_write_text(legacy_path, legacy_seed)
	var client := _make_claude_data_candidate_client(root, roaming_path)
	assert_eq(
		client.resolved_config_path(),
		data_path,
		"a Claude-Data package root must be the effective config after the MSIX migration",
	)
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://new")
	assert_eq(configured.get("status"), "ok")
	assert_true(
		FileAccess.file_exists(data_path),
		"Configure must create the leaf the app actually loads",
	)
	var migrated = JSON.parse_string(_read_text(data_path))
	assert_true(
		migrated.get("mcpServers", {}).has("someone-else"),
		"the legacy leaf must seed the migrated leaf",
	)
	assert_eq(migrated.get("mcpServers", {}).get("godot-ai", {}).get("url"), "http://new")
	assert_eq(_read_text(legacy_path), legacy_seed, "the legacy seed must stay byte-identical")
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://new"),
		McpClient.Status.CONFIGURED,
	)
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "ok")
	var after_remove = JSON.parse_string(_read_text(data_path))
	assert_false(after_remove.get("mcpServers", {}).has("godot-ai"))
	assert_eq(_read_text(legacy_path), legacy_seed, "Remove must target only the effective config")
	_remove_dir_recursive(root)


## Installs that never migrated keep writing to the legacy MSIX leaf: an
## absent Claude-Data root must not become a create target.
func test_candidate_legacy_msix_leaf_still_authoritative_without_claude_data() -> void:
	var root := _scratch_dir.path_join("candidate_legacy_msix")
	_remove_dir_recursive(root)
	var legacy_path := root.path_join(
		"Packages/Claude_store/LocalCache/Roaming/Claude/claude_desktop_config.json"
	)
	var roaming_path := root.path_join("Roaming/Claude/claude_desktop_config.json")
	DirAccess.make_dir_recursive_absolute(root.path_join("Packages/Claude_store"))
	var client := _make_claude_data_candidate_client(root, roaming_path)
	assert_eq(
		client.resolved_config_path(),
		legacy_path,
		"without a Claude-Data root the legacy MSIX leaf stays authoritative",
	)
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://new")
	assert_eq(configured.get("status"), "ok")
	assert_true(FileAccess.file_exists(legacy_path))
	assert_false(
		FileAccess.file_exists(root.path_join("Claude-Data/Claude_store/claude_desktop_config.json")),
		"no Claude-Data file may be created without that package root",
	)
	_remove_dir_recursive(root)


## A Claude-Data directory that exists without any package child is not
## installation evidence: the legacy leaf stays the effective config.
func test_candidate_empty_claude_data_directory_falls_back_to_legacy() -> void:
	var root := _scratch_dir.path_join("candidate_claude_data_empty")
	_remove_dir_recursive(root)
	var legacy_path := root.path_join(
		"Packages/Claude_store/LocalCache/Roaming/Claude/claude_desktop_config.json"
	)
	var roaming_path := root.path_join("Roaming/Claude/claude_desktop_config.json")
	DirAccess.make_dir_recursive_absolute(root.path_join("Claude-Data"))
	DirAccess.make_dir_recursive_absolute(root.path_join("Packages/Claude_store"))
	var client := _make_claude_data_candidate_client(root, roaming_path)
	assert_eq(
		client.resolved_config_path(),
		legacy_path,
		"an empty Claude-Data directory must not become the create target",
	)
	_remove_dir_recursive(root)


func test_ordered_config_candidates_define_fresh_create_target() -> void:
	var root := _scratch_dir.path_join("candidate_create")
	_remove_dir_recursive(root)
	var package_root := root.path_join("Packages/Claude_store")
	DirAccess.make_dir_recursive_absolute(package_root)
	var roaming_path := root.path_join("Roaming/Claude/claude_desktop_config.json")
	var client := _make_candidate_json_client(root, roaming_path)
	assert_eq(
		client.resolved_config_path(),
		package_root.path_join("LocalCache/Roaming/Claude/claude_desktop_config.json"),
		"a unique Store package root must define the fresh create target",
	)
	_remove_dir_recursive(package_root)
	assert_eq(
		client.resolved_config_path(),
		roaming_path,
		"without a Store package, the descriptor's roaming candidate is deterministic",
	)
	_remove_dir_recursive(root)


func test_ordered_config_candidates_fail_closed_for_ambiguous_store_roots() -> void:
	var root := _scratch_dir.path_join("candidate_ambiguous")
	_remove_dir_recursive(root)
	DirAccess.make_dir_recursive_absolute(root.path_join("Packages/Claude_alpha"))
	DirAccess.make_dir_recursive_absolute(root.path_join("Packages/Claude_beta"))
	var roaming_path := root.path_join("Roaming/Claude/claude_desktop_config.json")
	_write_text(roaming_path, '{"mcpServers":{}}')
	var client := _make_candidate_json_client(root, roaming_path)
	var resolution := client.resolved_config_path_details()
	assert_eq(
		resolution.get("path"),
		"",
		"multiple Store targets must fail closed even when a roaming fallback exists",
	)
	assert_contains(str(resolution.get("error", "")), "multiple matching config package paths")
	assert_contains(str(resolution.get("error", "")), "Claude_alpha")
	assert_contains(str(resolution.get("error", "")), "Claude_beta")
	assert_eq(client._last_config_path_warning, resolution.get("error"))
	var repeated_resolution := client.resolved_config_path_details()
	assert_eq(repeated_resolution.get("error"), resolution.get("error"))
	assert_eq(
		client._last_config_path_warning,
		resolution.get("error"),
		"repeated resolution must retain one de-duplication key",
	)
	assert_eq(McpClientConfigurator._config_path_resolution_error(client), resolution.get("error"))
	var details := McpJsonStrategy.check_status_details(client, "godot-ai", "http://x")
	assert_eq(details.get("status"), McpClient.Status.ERROR)
	assert_eq(details.get("error_msg"), resolution.get("error"))
	var configure := McpJsonStrategy.configure(client, "godot-ai", "http://x")
	assert_eq(configure.get("status"), "error")
	assert_eq(configure.get("message"), resolution.get("error"))
	assert_false(str(configure.get("message", "")).contains("on this OS"))
	var remove := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(remove.get("status"), "error")
	assert_eq(remove.get("message"), resolution.get("error"))
	_remove_dir_recursive(root.path_join("Packages/Claude_beta"))
	client.resolved_config_path_details()
	assert_eq(client._last_config_path_warning, "", "successful resolution resets warning de-duplication")
	_remove_dir_recursive(root)


func test_ordered_config_candidates_fail_closed_for_unresolvable_root() -> void:
	## An unresolved candidate expands to an empty wildcard group, which used to
	## look identical to an absent package and fall through to the later path.
	## We cannot conclude that the higher-priority config is absent when its
	## root could not be resolved, so the entire resolution must fail closed.
	var fallback := _scratch_dir.path_join("candidate_unresolved/fallback.json")
	_remove_if_exists(fallback)
	var client := _make_test_json_client(fallback)
	client.display_name = "Unresolved Candidate Test"
	var candidates := [
		"$USERPROFILE/godot_ai_unresolved/config.json",
		fallback,
	]
	client.config_path_candidates = {
		"darwin": candidates,
		"windows": candidates,
		"linux": candidates,
		"unix": candidates,
	}
	var saved := OS.get_environment("USERPROFILE")
	OS.unset_environment("USERPROFILE")

	var resolution := client.resolved_config_path_details()
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")

	if not saved.is_empty():
		OS.set_environment("USERPROFILE", saved)
	McpClientConfigurator.warm_env_snapshot()

	assert_eq(resolution.get("path"), "",
		"an unresolvable higher-priority candidate must not fall through")
	assert_contains(str(resolution.get("error", "")), "$USERPROFILE")
	assert_eq(configured.get("status"), "error")
	assert_eq(configured.get("message"), resolution.get("error"))
	assert_false(FileAccess.file_exists(fallback),
		"Configure must not write the later candidate when the first cannot be inspected")
	_remove_if_exists(fallback)


func test_authoritative_wildcard_target_fails_closed_for_unresolvable_seed() -> void:
	## An installed Store package makes its private config authoritative, but
	## a later read-through root can contain the user's current config. If that
	## root cannot be resolved, creating an empty private file would mask it.
	var root := _scratch_dir.path_join("candidate_unresolved_seed")
	_remove_dir_recursive(root)
	var package_root := root.path_join("Packages/Claude_store")
	DirAccess.make_dir_recursive_absolute(package_root)
	var private_path := package_root.path_join(
		"LocalCache/Roaming/Claude/claude_desktop_config.json"
	)
	var client := _make_test_json_client(private_path)
	client.display_name = "Unresolved Seed Test"
	var candidates := [
		root.path_join("Packages/Claude_*/LocalCache/Roaming/Claude/claude_desktop_config.json"),
		"$USERPROFILE/godot_ai_unresolved/claude_desktop_config.json",
	]
	client.config_path_candidates = {
		"darwin": candidates,
		"windows": candidates,
		"linux": candidates,
		"unix": candidates,
	}
	var saved := OS.get_environment("USERPROFILE")
	OS.unset_environment("USERPROFILE")

	var resolution := client.resolved_config_path_details()
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")

	if not saved.is_empty():
		OS.set_environment("USERPROFILE", saved)
	McpClientConfigurator.warm_env_snapshot()
	assert_eq(resolution.get("path"), "",
		"an unresolvable read-through seed must block the private target write")
	assert_contains(str(resolution.get("error", "")), "$USERPROFILE")
	assert_eq(configured.get("status"), "error")
	assert_false(FileAccess.file_exists(private_path),
		"Configure must not mask an unknown fallback with a fresh private file")
	_remove_dir_recursive(root)


func test_candidate_detect_path_marks_store_package_installed_without_config() -> void:
	var root := _scratch_dir.path_join("candidate_detect")
	_remove_dir_recursive(root)
	DirAccess.make_dir_recursive_absolute(root.path_join("Packages/Claude_store"))
	var client := _make_candidate_json_client(
		root, root.path_join("Roaming/Claude/claude_desktop_config.json")
	)
	client.detect_paths = PackedStringArray([root.path_join("Packages/Claude_*")])
	assert_true(client.is_installed(), "the Store package root must drive the installed badge")
	_remove_dir_recursive(root)


func test_candidate_effective_path_drives_json_configure_verify_status_and_remove() -> void:
	var root := _scratch_dir.path_join("candidate_e2e")
	_remove_dir_recursive(root)
	var container_path := root.path_join(
		"Packages/Claude_store/LocalCache/Roaming/Claude/claude_desktop_config.json"
	)
	var roaming_path := root.path_join("Roaming/Claude/claude_desktop_config.json")
	var container_seed := {
		"mcpServers": {
			"someone-else": {"command": "keep-me"},
		},
		"containerOnly": true,
	}
	var roaming_seed := '{"mcpServers":{"roaming-only":{"command":"untouched"}}}'
	_write_text(container_path, JSON.stringify(container_seed))
	_write_text(roaming_path, roaming_seed)
	var client := _make_candidate_json_client(root, roaming_path)
	client.command_shape = McpClient.CommandShape.FLAT
	var launch := _test_attach_launch()
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
	var verified := McpClientConfigurator._verify_post_state(
		client,
		configured,
		McpClient.Status.CONFIGURED,
		"http://unused",
		"configure",
		launch,
	)
	assert_eq(configured.get("status"), "ok")
	assert_eq(verified.get("status"), "ok", "post-state verification must read the effective path")
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
		McpClient.Status.CONFIGURED,
	)
	var configured_data = JSON.parse_string(_read_text(container_path))
	assert_true(configured_data.get("mcpServers", {}).has("someone-else"))
	assert_eq(configured_data.get("containerOnly"), true)
	assert_eq(_read_text(roaming_path), roaming_seed, "the non-effective config must stay byte-identical")
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "ok")
	var after_remove = JSON.parse_string(_read_text(container_path))
	assert_true(after_remove.get("mcpServers", {}).has("someone-else"))
	assert_false(after_remove.get("mcpServers", {}).has("godot-ai"))
	assert_eq(_read_text(roaming_path), roaming_seed, "Remove must target only the effective config")
	_remove_dir_recursive(root)


# ----- env snapshot (#691) -----

const TEST_SNAPSHOT_ENV := "GODOT_AI_TEST_ENV_SNAPSHOT"


func test_env_lookup_main_thread_reads_live_and_refreshes_snapshot() -> void:
	OS.set_environment(TEST_SNAPSHOT_ENV, "live-value")
	assert_eq(McpPathTemplate.env_lookup(TEST_SNAPSHOT_ENV), "live-value")
	OS.set_environment(TEST_SNAPSHOT_ENV, "updated-value")
	assert_eq(McpPathTemplate.env_lookup(TEST_SNAPSHOT_ENV), "updated-value",
		"main-thread reads must always be live, never stale snapshot")
	OS.unset_environment(TEST_SNAPSHOT_ENV)


func test_env_lookup_worker_thread_serves_snapshot_not_live_env() -> void:
	## The #691 contract: a worker-thread read must come from the snapshot,
	## proving it can never call OS.get_environment concurrently with a
	## main-thread setenv/unsetenv window. We change the real env AFTER
	## warming and assert the worker still sees the warmed value.
	OS.set_environment(TEST_SNAPSHOT_ENV, "warmed-value")
	McpPathTemplate.warm_env_snapshot(PackedStringArray([TEST_SNAPSHOT_ENV]))
	OS.set_environment(TEST_SNAPSHOT_ENV, "mutated-after-warm")

	var thread := Thread.new()
	var start_err := thread.start(func() -> String:
		return McpPathTemplate.env_lookup(TEST_SNAPSHOT_ENV)
	)
	assert_eq(start_err, OK, "worker thread must start")
	var worker_value := str(thread.wait_to_finish())

	assert_eq(worker_value, "warmed-value",
		"worker read must be served from the snapshot, not the live env")
	## Main-thread read refreshes the snapshot to the current live value.
	assert_eq(McpPathTemplate.env_lookup(TEST_SNAPSHOT_ENV), "mutated-after-warm")
	OS.unset_environment(TEST_SNAPSHOT_ENV)


func test_env_lookup_worker_thread_never_warmed_var_reads_empty() -> void:
	## A worker read of a var nobody warmed must return "" (the unset
	## value), NOT fall back to a live OS.get_environment — the fallback
	## would reintroduce the #691 race for exactly the un-warmed vars.
	const NEVER_WARMED := "GODOT_AI_TEST_ENV_NEVER_WARMED"
	OS.set_environment(NEVER_WARMED, "live-only-value")
	var thread := Thread.new()
	var start_err := thread.start(func() -> String:
		return McpPathTemplate.env_lookup(NEVER_WARMED)
	)
	assert_eq(start_err, OK, "worker thread must start")
	var worker_value := str(thread.wait_to_finish())
	OS.unset_environment(NEVER_WARMED)
	assert_eq(worker_value, "",
		"un-warmed worker read must degrade to \"\", never touch the live env")


func test_editor_setting_lookup_worker_thread_serves_snapshot() -> void:
	## #691: mode_override() runs on the startup walk's discovery worker
	## (via get_server_command) and EditorSettings is not thread-safe. A
	## worker read must come from the main-thread-warmed snapshot; a
	## never-warmed key must read as null (unset), never touch
	## EditorInterface off-main.
	var es := EditorInterface.get_editor_settings()
	var setting_name := McpClientConfigurator.MODE_OVERRIDE_SETTING
	var had_setting := es.has_setting(setting_name)
	var prior: Variant = es.get_setting(setting_name) if had_setting else null
	es.set_setting(setting_name, "dev")
	McpClientConfigurator.warm_env_snapshot()

	var thread := Thread.new()
	var start_err := thread.start(func() -> Array:
		return [
			McpClientConfigurator._editor_setting_lookup(setting_name),
			McpClientConfigurator._editor_setting_lookup("godot_ai/never_warmed_probe"),
		]
	)
	assert_eq(start_err, OK, "worker thread must start")
	var results: Array = thread.wait_to_finish()

	if had_setting:
		es.set_setting(setting_name, prior)
	else:
		es.erase(setting_name)
	McpClientConfigurator.warm_env_snapshot()

	assert_eq(str(results[0]), "dev",
		"worker read must serve the warmed EditorSetting value")
	assert_true(results[1] == null,
		"a never-warmed setting must read as null on a worker, not hit EditorInterface")


func test_capture_launch_context_worker_thread_serves_snapshot() -> void:
	McpClientConfigurator.warm_env_snapshot()
	var expected := McpClientConfigurator.capture_launch_context()
	var thread := Thread.new()
	var start_err := thread.start(func() -> Dictionary:
		return McpClientConfigurator.capture_launch_context()
	)
	assert_eq(start_err, OK, "worker thread must start")
	var worker_context: Dictionary = thread.wait_to_finish()
	assert_eq(
		worker_context,
		expected,
		"worker launch capture must use the complete main-thread snapshot",
	)


func test_resolved_ws_port_is_one_published_launch_policy() -> void:
	var configured := 23001
	var resolved := 23002
	var policy := McpClientConfigurator.capture_endpoint_policy(configured)
	policy["http_port"] = 23000
	policy["ws_port"] = resolved
	var published := McpClientConfigurator.capture_launch_context(policy)
	# Mutating the caller's policy after publication must not alias the retained
	# endpoint used by later main-thread or worker launch derivations.
	policy["http_port"] = 24000
	policy["ws_port"] = configured
	var refreshed := McpClientConfigurator.capture_launch_context()
	var thread := Thread.new()
	var start_err := thread.start(func() -> Dictionary:
		return McpClientConfigurator.capture_launch_context()
	)
	assert_eq(start_err, OK)
	var worker_context: Dictionary = thread.wait_to_finish()
	var attach := McpClientConfigurator.resolve_attach_launch(refreshed, {
		"venv_python": "/tmp/godot-ai-test-python",
		"consoleless_python": "C:/Python313/pythonw.exe",
	})
	var server_flags := McpServerLifecycleManager._server_flags({
		"http_port": refreshed.http_port,
		"ws_port": refreshed.ws_port,
		"pid_file": "/tmp/godot-ai-test.pid",
	})
	# Restore the standalone-test default after proving the published override.
	McpClientConfigurator.capture_launch_context(
		McpClientConfigurator.capture_endpoint_policy()
	)
	assert_eq(int(published.ws_port), resolved)
	assert_eq(int(refreshed.http_port), 23000)
	assert_eq(int(refreshed.ws_port), resolved)
	assert_eq(int(worker_context.ws_port), resolved)
	assert_true(bool(attach.get("ok", false)))
	assert_eq(str(attach.args[attach.args.find("--ws-port") + 1]), str(resolved))
	assert_eq(str(server_flags[server_flags.find("--ws-port") + 1]), str(resolved))
	assert_false(attach.args.has(str(configured)))
	assert_false(server_flags.has(str(configured)))


func test_warm_env_snapshot_covers_descriptor_config_path_envs() -> void:
	## ClientConfigurator.warm_env_snapshot must include every descriptor's
	## config-file/config-home env so worker-side path resolution never falls
	## into the degraded un-warmed path.
	var tested_count := 0
	for id in McpClientConfigurator.client_ids():
		var client := McpClientRegistry.get_by_id(String(id))
		if client == null:
			continue
		var env_names := PackedStringArray([client.config_file_env, client.config_home_env])
		env_names.append_array(client.config_scope_envs)
		for env_variant in env_names:
			var env_name := String(env_variant)
			if env_name.is_empty():
				continue
			tested_count += 1
			var prior_env := OS.get_environment(env_name)
			OS.set_environment(env_name, "warm-probe")
			McpClientConfigurator.warm_env_snapshot()
			if prior_env.is_empty():
				OS.unset_environment(env_name)
			else:
				OS.set_environment(env_name, prior_env)
			var thread := Thread.new()
			var start_err := thread.start(func() -> String:
				return McpPathTemplate.env_lookup(env_name)
			)
			assert_eq(start_err, OK)
			var worker_value := str(thread.wait_to_finish())
			assert_eq(worker_value, "warm-probe",
				"%s must be pre-warmed by ClientConfigurator.warm_env_snapshot" % env_name)
			## Re-warm the restored value so the probe cannot leak into later tests.
			McpClientConfigurator.warm_env_snapshot()
	assert_true(tested_count > 0,
		"no descriptor declared a config path env — this test exercised nothing")


# ----- config-home env override (#617) -----

const TEST_CFG_HOME_ENV := "GODOT_AI_TEST_CFG_HOME"
const TEST_CFG_FILE_ENV := "GODOT_AI_TEST_CFG_FILE"


func _make_env_override_toml_client(default_path: String) -> McpClient:
	var c := _make_test_toml_client(default_path)
	c.config_home_env = TEST_CFG_HOME_ENV
	c.config_home_env_subpath = "config.toml"
	return c


func test_config_home_env_overrides_path_template() -> void:
	var default_path := _scratch_dir.path_join("env_default/config.toml")
	var client := _make_env_override_toml_client(default_path)
	var prior_env := OS.get_environment(TEST_CFG_HOME_ENV)
	var env_home := _scratch_dir.path_join("env_home")
	OS.set_environment(TEST_CFG_HOME_ENV, env_home)
	var resolved := client.resolved_config_path()
	if prior_env.is_empty():
		OS.unset_environment(TEST_CFG_HOME_ENV)
	else:
		OS.set_environment(TEST_CFG_HOME_ENV, prior_env)
	assert_eq(resolved, env_home.path_join("config.toml"), "env var should override path_template")


func test_config_home_env_unset_falls_back_to_path_template() -> void:
	var default_path := _scratch_dir.path_join("env_default/config.toml")
	var client := _make_env_override_toml_client(default_path)
	var prior_env := OS.get_environment(TEST_CFG_HOME_ENV)
	OS.unset_environment(TEST_CFG_HOME_ENV)
	var resolved_unset := client.resolved_config_path()
	# Empty / whitespace-only value must also fall back — an exported-but-blank
	# var means "not relocated".
	OS.set_environment(TEST_CFG_HOME_ENV, "   ")
	var resolved_blank := client.resolved_config_path()
	if prior_env.is_empty():
		OS.unset_environment(TEST_CFG_HOME_ENV)
	else:
		OS.set_environment(TEST_CFG_HOME_ENV, prior_env)
	assert_eq(resolved_unset, default_path, "unset env var should fall back to path_template")
	assert_eq(resolved_blank, default_path, "blank env var should fall back to path_template")


func test_config_home_override_requires_both_fields() -> void:
	var default_path := _scratch_dir.path_join("env_default/config.toml")
	var client := _make_test_toml_client(default_path)
	client.config_home_env = TEST_CFG_HOME_ENV
	# subpath left empty → no override even when the env var is set.
	var prior_env := OS.get_environment(TEST_CFG_HOME_ENV)
	OS.set_environment(TEST_CFG_HOME_ENV, _scratch_dir.path_join("env_home"))
	var resolved := client.resolved_config_path()
	var override := client.config_home_override()
	if prior_env.is_empty():
		OS.unset_environment(TEST_CFG_HOME_ENV)
	else:
		OS.set_environment(TEST_CFG_HOME_ENV, prior_env)
	assert_eq(override, "", "missing subpath must disable the override")
	assert_eq(resolved, default_path, "missing subpath must fall back to path_template")


func test_config_home_env_configure_and_drift_use_override() -> void:
	## End-to-end: with the env var set, Configure writes to the env-var
	## location, drift detection reads it back from there, and Remove cleans
	## it up — the path_template default is never touched.
	var default_path := _scratch_dir.path_join("env_default_untouched.toml")
	_remove_if_exists(default_path)
	var client := _make_env_override_toml_client(default_path)
	var env_home := _scratch_dir.path_join("env_home_e2e")
	DirAccess.make_dir_recursive_absolute(env_home)
	var env_path := env_home.path_join("config.toml")
	_remove_if_exists(env_path)
	var prior_env := OS.get_environment(TEST_CFG_HOME_ENV)
	OS.set_environment(TEST_CFG_HOME_ENV, env_home)

	var result := McpTomlStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	var wrote_env := FileAccess.file_exists(env_path)
	var wrote_default := FileAccess.file_exists(default_path)
	var status := McpTomlStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	var drift := McpTomlStrategy.check_status(client, "godot-ai", "http://127.0.0.1:9000/mcp")
	var installed := client.is_installed()
	var removed := McpTomlStrategy.remove(client, "godot-ai")
	var post_remove := McpTomlStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp")

	if prior_env.is_empty():
		OS.unset_environment(TEST_CFG_HOME_ENV)
	else:
		OS.set_environment(TEST_CFG_HOME_ENV, prior_env)
	_remove_if_exists(env_path)

	assert_eq(result.get("status"), "ok")
	assert_true(wrote_env, "Configure must write the env-var location")
	assert_false(wrote_default, "Configure must not touch the path_template default")
	assert_eq(status, McpClient.Status.CONFIGURED)
	assert_eq(drift, McpClient.Status.CONFIGURED_MISMATCH, "URL drift must be detected at the overridden path")
	assert_true(installed, "config existing at the env-var location must count as installed")
	assert_eq(removed.get("status"), "ok")
	assert_eq(post_remove, McpClient.Status.NOT_CONFIGURED)


func test_config_file_env_configure_status_remove_and_manual_use_exact_file() -> void:
	## Exact-file overrides must drive every path consumer. Otherwise Configure
	## and its post-verification can agree with each other while the client reads
	## a different file — the OPENCODE_CONFIG false-success regression.
	var default_path := _scratch_dir.path_join("file_env_default_untouched.json")
	var override_path := _scratch_dir.path_join("file_env_override/opencode.json")
	_remove_if_exists(default_path)
	_remove_if_exists(override_path)
	var client := _make_test_json_client(default_path)
	client.display_name = "Exact File Test"
	client.config_file_env = TEST_CFG_FILE_ENV
	client.command_shape = McpClient.CommandShape.FLAT
	var launch := _test_attach_launch()
	var drift_launch := launch.duplicate(true)
	var drift_args: Array = (launch.get("args", []) as Array).duplicate()
	var port_index := drift_args.find("--port")
	drift_args[port_index + 1] = "9000"
	drift_launch["args"] = drift_args
	var prior_env := OS.get_environment(TEST_CFG_FILE_ENV)
	OS.set_environment(TEST_CFG_FILE_ENV, override_path)

	var resolution := client.resolved_config_path_details()
	var result := McpJsonStrategy.configure(
		client, "godot-ai", "http://127.0.0.1:8000/mcp", launch
	)
	var status := McpJsonStrategy.check_status(
		client, "godot-ai", "http://127.0.0.1:8000/mcp", launch
	)
	var drift := McpJsonStrategy.check_status(
		client, "godot-ai", "http://127.0.0.1:8000/mcp", drift_launch
	)
	var manual := McpManualCommand.build(
		client,
		"godot-ai",
		"http://127.0.0.1:8000/mcp",
		str(resolution.get("path", "")),
		launch,
	)
	var installed := client.is_installed()
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	var post_remove := McpJsonStrategy.check_status(
		client, "godot-ai", "http://127.0.0.1:8000/mcp", launch
	)

	if prior_env.is_empty():
		OS.unset_environment(TEST_CFG_FILE_ENV)
	else:
		OS.set_environment(TEST_CFG_FILE_ENV, prior_env)
	_remove_if_exists(override_path)

	assert_eq(resolution.get("path"), override_path)
	assert_eq(resolution.get("error"), "")
	assert_eq(result.get("status"), "ok")
	assert_false(FileAccess.file_exists(default_path),
		"Configure must not touch the path_template default")
	assert_eq(status, McpClient.Status.CONFIGURED)
	assert_eq(drift, McpClient.Status.CONFIGURED_MISMATCH)
	assert_contains(manual, override_path, "manual instructions must name the exact-file override")
	assert_true(installed, "the exact-file override must count as installation evidence")
	assert_eq(removed.get("status"), "ok")
	assert_eq(post_remove, McpClient.Status.NOT_CONFIGURED)


func test_registry_stale_session_probe_and_gate() -> void:
	## #850: an in-session self-update can leave descriptor instances answering
	## Nil for vars the update added. The registry's coherence probe detects
	## that; a consistent checkout must never trip it, and an object without
	## the current schema must.
	assert_false(
		McpClientRegistry.stale_session_detected(),
		"a consistent session must not report a stale update"
	)
	assert_true(
		McpClientRegistry._instance_is_coherent(McpClientRegistry.get_by_id("claude_desktop")),
		"a freshly loaded descriptor must read coherent"
	)
	assert_false(
		McpClientRegistry._instance_is_coherent(RefCounted.new()),
		"an instance missing current-schema fields must read incoherent"
	)
	assert_false(McpClientRegistry._instance_is_coherent(null))
	assert_contains(
		McpClientRegistry.RESTART_TO_FINISH_UPDATE,
		"Restart the editor",
		"the stale-session message must name the one repair"
	)


func test_configure_message_names_the_written_transport() -> void:
	## The success line must describe the transport that was actually written:
	## "stdio attach" for command-shape entries, "(HTTP: <url>)" only for
	## URL-mode entries. Found live in the #838 Windows smoke — every attach
	## write reported the HTTP URL the migration had just moved away from.
	var attach_path := _scratch_dir.path_join("message_attach.json")
	_remove_if_exists(attach_path)
	var attach_client := _make_test_json_client(attach_path)
	attach_client.command_shape = McpClient.CommandShape.FLAT
	var configured := McpJsonStrategy.configure(
		attach_client, "godot-ai", "http://127.0.0.1:8000/mcp", _test_attach_launch()
	)
	assert_eq(configured.get("status"), "ok")
	var message := str(configured.get("message", ""))
	assert_contains(message, "stdio attach", "attach write must name its transport: %s" % message)
	assert_false(
		message.contains("HTTP:"),
		"attach write must not claim an HTTP transport: %s" % message,
	)
	_remove_if_exists(attach_path)

	var url_path := _scratch_dir.path_join("message_url.json")
	_remove_if_exists(url_path)
	var url_client := _make_test_json_client(url_path)
	var url_configured := McpJsonStrategy.configure(
		url_client, "godot-ai", "http://127.0.0.1:8000/mcp"
	)
	assert_eq(url_configured.get("status"), "ok")
	assert_contains(
		str(url_configured.get("message", "")),
		"HTTP: http://127.0.0.1:8000/mcp",
		"URL-mode write keeps the HTTP wording",
	)
	_remove_if_exists(url_path)


func test_config_file_env_relative_path_fails_closed() -> void:
	var client := _make_test_json_client(_scratch_dir.path_join("file_env_default.json"))
	client.display_name = "Exact File Test"
	client.config_file_env = TEST_CFG_FILE_ENV
	var prior_env := OS.get_environment(TEST_CFG_FILE_ENV)
	OS.set_environment(TEST_CFG_FILE_ENV, "relative/opencode.json")
	var details := client.resolved_config_path_details()
	if prior_env.is_empty():
		OS.unset_environment(TEST_CFG_FILE_ENV)
	else:
		OS.set_environment(TEST_CFG_FILE_ENV, prior_env)
	assert_eq(details.get("path"), "")
	assert_contains(str(details.get("error", "")), "absolute config-file path")


func test_config_home_env_relative_path_fails_closed() -> void:
	## A relative $CODEX_HOME / $CLAUDE_CONFIG_DIR resolves against the EDITOR's
	## working directory, not the client's, so honouring it aims Configure at
	## the Godot project directory instead of the file the client reads. Fail
	## closed with the same variable-naming diagnostic the exact-file override
	## gives: the write layer's generic "Cannot write to <relative path>" never
	## says which env var mangled the path, so the user has nothing to fix.
	var default_path := _scratch_dir.path_join("home_env_default_untouched.toml")
	_remove_if_exists(default_path)
	var client := _make_env_override_toml_client(default_path)
	var relative_home := "godot_ai_relative_cfg_home"
	var leak_dir := ProjectSettings.globalize_path("res://").path_join(relative_home)
	var project_leak := leak_dir.path_join("config.toml")
	_remove_if_exists(project_leak)
	DirAccess.remove_absolute(leak_dir)
	var prior_env := OS.get_environment(TEST_CFG_HOME_ENV)
	OS.set_environment(TEST_CFG_HOME_ENV, relative_home)

	var details := client.resolved_config_path_details()
	var override := client.config_home_override()
	var configured := McpTomlStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	var status := McpTomlStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp")

	if prior_env.is_empty():
		OS.unset_environment(TEST_CFG_HOME_ENV)
	else:
		OS.set_environment(TEST_CFG_HOME_ENV, prior_env)

	var error := str(details.get("error", ""))
	assert_eq(override, "", "a relative config-home value must not resolve to a path")
	assert_eq(details.get("path"), "",
		"a failed-closed override must not fall back to path_template")
	assert_contains(error, "$%s" % TEST_CFG_HOME_ENV,
		"the error must name the env var that produced the path: %s" % error)
	assert_contains(error, "absolute",
		"the error must say the value has to be absolute: %s" % error)
	assert_contains(error, relative_home,
		"the error must echo the offending value: %s" % error)
	assert_eq(configured.get("status"), "error")
	assert_eq(configured.get("message"), error,
		"Configure must surface the env-var explanation, not a generic write failure")
	assert_eq(status, McpClient.Status.ERROR,
		"the dock row must read ERROR, not a silently-unconfigured green/grey")
	assert_false(FileAccess.file_exists(default_path),
		"a failed-closed override must not fall back to writing the path_template default")
	assert_false(FileAccess.file_exists(project_leak),
		"a relative override must never write a config into the Godot project directory")
	## The atomic write creates the parent before it discovers it cannot open
	## the file, so the un-gated path leaves a stray directory in the project
	## even on the "Cannot write to ..." failure. Nothing may be created here.
	assert_false(DirAccess.dir_exists_absolute(leak_dir),
		"a relative override must not create a directory in the Godot project either")
	_remove_if_exists(project_leak)
	DirAccess.remove_absolute(leak_dir)


func test_config_home_env_tilde_value_still_resolves() -> void:
	## The absolute-path gate must not reject the shell-style value it was
	## always meant to accept: `CODEX_HOME=~/codex-alt` expands to an absolute
	## home-relative directory before the check runs.
	var default_path := _scratch_dir.path_join("home_env_tilde_default.toml")
	var client := _make_env_override_toml_client(default_path)
	var prior_env := OS.get_environment(TEST_CFG_HOME_ENV)
	OS.set_environment(TEST_CFG_HOME_ENV, "~/godot_ai_tilde_cfg_home")
	var details := client.resolved_config_path_details()
	if prior_env.is_empty():
		OS.unset_environment(TEST_CFG_HOME_ENV)
	else:
		OS.set_environment(TEST_CFG_HOME_ENV, prior_env)

	assert_eq(details.get("error"), "", "a ~-prefixed config home must not fail closed")
	var path := str(details.get("path", ""))
	assert_true(path.is_absolute_path(), "~ must expand to an absolute path: %s" % path)
	assert_true(path.ends_with("godot_ai_tilde_cfg_home/config.toml"),
		"the subpath must still be joined onto the expanded home: %s" % path)


func test_unresolvable_path_template_fails_closed() -> void:
	## The descriptor's own `path_template` had no gate at all — the two env
	## overrides above are checked, but the path every other client resolves
	## through was taken on trust. That was survivable only while `expand`
	## replaced an unresolvable token with "", which produced the root-relative
	## `/godot_ai_unresolved/config.toml` and read as absolute. Now the token
	## survives, so the path is relative and would resolve against the EDITOR's
	## working directory — Configure would create a literal `$USERPROFILE`
	## folder in the Godot project. Fail closed, and say which variable failed.
	var relative_root := "$USERPROFILE/godot_ai_unresolved"
	var client := _make_test_toml_client(relative_root.path_join("config.toml"))
	client.display_name = "Unresolved Template Test"
	var leak_dir := ProjectSettings.globalize_path("res://").path_join("$USERPROFILE")
	var saved := OS.get_environment("USERPROFILE")
	OS.unset_environment("USERPROFILE")

	var details := client.resolved_config_path_details()
	var path := client.resolved_config_path()
	var configured := McpTomlStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	var status := McpTomlStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp")

	if not saved.is_empty():
		OS.set_environment("USERPROFILE", saved)
	McpClientConfigurator.warm_env_snapshot()

	var error := str(details.get("error", ""))
	assert_eq(details.get("path"), "",
		"an unresolved template must not be handed to the write layer")
	assert_eq(path, "", "the plain accessor must fail closed too")
	assert_contains(error, "$USERPROFILE",
		"the error must name the variable that failed to resolve: %s" % error)
	assert_contains(error, client.display_name,
		"the error must name the client whose path failed: %s" % error)
	assert_eq(configured.get("status"), "error")
	assert_eq(configured.get("message"), error,
		"Configure must surface the resolution failure, not a generic write error")
	assert_eq(status, McpClient.Status.ERROR,
		"the dock row must read ERROR, not a silently-unconfigured grey")
	assert_false(DirAccess.dir_exists_absolute(leak_dir),
		"an unresolved template must never create a token-named directory in the project")


func test_unresolvable_merge_tier_template_fails_closed() -> void:
	## Pi-style merge tiers resolve their own templates and never pass through
	## `resolved_config_path_details`, so they need the same gate. Failing the
	## whole fold — rather than dropping the tier — is the point: a dropped
	## tier reads as "the user has no config there", which is exactly the wrong
	## conclusion to draw from a path we could not resolve well enough to look
	## at. Pi's real windows tiers are `$USERPROFILE`-rooted.
	var readable_tier := _scratch_dir.path_join("merge_unresolved/mcp.json")
	_remove_if_exists(readable_tier)
	_write_text(readable_tier, JSON.stringify({"mcpServers": {}}))
	var client := _make_merged_json_client(PackedStringArray([
		"$USERPROFILE/godot_ai_unresolved/mcp.json",
		readable_tier,
	]))
	var saved := OS.get_environment("USERPROFILE")
	OS.unset_environment("USERPROFILE")

	var status := McpJsonStrategy.check_status_details(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")

	if not saved.is_empty():
		OS.set_environment("USERPROFILE", saved)
	McpClientConfigurator.warm_env_snapshot()

	assert_eq(status.get("status"), McpClient.Status.ERROR,
		"an unresolvable tier must not read as NOT_CONFIGURED")
	assert_contains(str(status.get("error_msg", "")), "$USERPROFILE",
		"the status error must name the variable that failed: %s" % status.get("error_msg", ""))
	assert_eq(configured.get("status"), "error")
	assert_contains(str(configured.get("message", "")), "$USERPROFILE")
	assert_eq(_read_text(readable_tier), JSON.stringify({"mcpServers": {}}),
		"the resolvable tier must be left untouched — the fold fails as a whole")
	_remove_if_exists(readable_tier)


func test_codex_declares_codex_home_override() -> void:
	var client := McpClientRegistry.get_by_id("codex")
	assert_true(client != null, "codex must be registered")
	assert_eq(client.config_home_env, "CODEX_HOME")
	assert_eq(client.config_home_env_subpath, "config.toml", "config.toml lives directly in $CODEX_HOME")


func test_claude_code_declares_claude_config_dir_override() -> void:
	var client := McpClientRegistry.get_by_id("claude_code")
	assert_true(client != null, "claude_code must be registered")
	assert_eq(client.config_home_env, "CLAUDE_CONFIG_DIR")
	assert_eq(client.config_home_env_subpath, ".claude.json")


func test_opencode_declares_exact_config_file_override() -> void:
	var client := McpClientRegistry.get_by_id("opencode")
	assert_true(client != null, "opencode must be registered")
	assert_eq(client.config_file_env, "OPENCODE_CONFIG")


func test_opencode_v2_shape_descriptor() -> void:
	var client := McpClientRegistry.get_by_id("opencode")
	assert_true(client != null, "opencode must be registered")
	assert_eq(client.server_key_path, PackedStringArray(["mcp", "servers"]))
	assert_eq(client.server_key_path_legacy, PackedStringArray(["mcp"]))
	assert_eq(client.server_key_path_version_min, "2.0.0")
	assert_eq(client.command_extra_fields.get("protocol"), "legacy")
	assert_false(client.command_initial_fields.has("enabled"))
	assert_true(client.command_legacy_keys.has("enabled"), "V2 must scrub a leftover V1 enabled flag")
	assert_eq(client.command_initial_fields_legacy.get("enabled"), true)
	assert_true(
		client.command_legacy_keys_legacy.has("protocol"),
		"V1 must not receive the V2 protocol pin",
	)


func test_opencode_v2_configure_migrates_v1_entry() -> void:
	var path := _scratch_dir.path_join("opencode_v2_migrate.json")
	_remove_if_exists(path)
	_write_text(path, JSON.stringify({
		"theme": "dark",
		"mcp": {
			"godot-ai": {
				"type": "local",
				"command": ["godot-ai", "attach", "--port", "8000"],
				"enabled": false,
				"environment": {"KEEP": "1"},
				"timeout": 30000,
			},
			"other": {"command": ["other"]},
		},
	}, "\t", false))
	var client := _make_opencode_shape_client(PackedStringArray([path]))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var launch := _test_attach_launch()
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
	assert_eq(configured.get("status"), "ok", str(configured))
	var parsed: Dictionary = JSON.parse_string(_read_text(path))
	assert_eq(parsed.get("theme"), "dark")
	assert_false(parsed["mcp"].has("godot-ai"), "V1 top-level entry must be migrated away")
	assert_true(parsed["mcp"].has("other"), "an unrelated legacy sibling must survive")
	var entry: Dictionary = parsed["mcp"]["servers"]["godot-ai"]
	assert_eq(entry.get("type"), "local")
	assert_eq(entry.get("protocol"), "legacy")
	assert_false(entry.has("enabled"), "enabled is invalid in the V2 servers shape")
	assert_eq(entry.get("disabled"), true, "V1 enabled=false must become V2 disabled=true")
	assert_false(entry.has("args"), "the command array is the argv")
	assert_eq(entry.get("environment"), {"KEEP": "1"})
	var timeout: Dictionary = entry.get("timeout", {})
	assert_eq(int(timeout.get("startup", 0)), 30000, "V1's integer timeout must expand to startup")
	assert_eq(int(timeout.get("catalog", 0)), 30000, "V1's integer timeout must expand to catalog")
	assert_eq(int(timeout.get("execution", 0)), 30000, "V1's integer timeout must expand to execution")
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
		McpClient.Status.CONFIGURED,
	)
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "ok", str(removed))
	var after: Dictionary = JSON.parse_string(_read_text(path))
	assert_false(after["mcp"]["servers"].has("godot-ai"))
	assert_eq(after.get("theme"), "dark")


func test_opencode_v1_version_keeps_legacy_shape() -> void:
	var path := _scratch_dir.path_join("opencode_v1_shape.json")
	_remove_if_exists(path)
	var client := _make_opencode_shape_client(PackedStringArray([path]))
	McpClientVersionGate.set_version_for_test("1.19.5")
	var launch := _test_attach_launch()
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
	assert_eq(configured.get("status"), "ok", str(configured))
	var parsed: Dictionary = JSON.parse_string(_read_text(path))
	assert_true(parsed["mcp"].has("godot-ai"), "V1 gets the top-level mcp.<name> shape")
	assert_false(parsed["mcp"].has("servers"), "V1 must not receive the V2 map")
	var entry: Dictionary = parsed["mcp"]["godot-ai"]
	assert_eq(entry.get("enabled"), true)
	assert_false(entry.has("protocol"), "V1 has no protocol field")
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
		McpClient.Status.CONFIGURED,
	)
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "ok", str(removed))
	var after: Dictionary = JSON.parse_string(_read_text(path))
	assert_false(after["mcp"].has("godot-ai"))


func test_opencode_v2_status_flags_legacy_and_enabled_drift() -> void:
	var path := _scratch_dir.path_join("opencode_v2_status.json")
	_remove_if_exists(path)
	var launch := _test_attach_launch()
	var client := _make_opencode_shape_client(PackedStringArray([path]))
	McpClientVersionGate.set_version_for_test("2.4.3")
	_write_text(path, JSON.stringify({
		"mcp": {
			"godot-ai": {"type": "local", "command": ["old"], "enabled": true},
		},
	}, "\t", false))
	var legacy_status := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)
	assert_eq(legacy_status.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	assert_contains(str(legacy_status.get("error_msg", "")), "migrate")
	assert_false(bool(legacy_status.get("owned", true)), "a foreign legacy entry must stay unowned")

	_write_text(path, JSON.stringify({
		"mcp": {
			"godot-ai": {
				"type": "local",
				"command": ["godot-ai", "attach", "--port", "8000"],
				"enabled": true,
			},
		},
	}, "\t", false))
	var owned_status := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)
	assert_eq(owned_status.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	assert_true(
		bool(owned_status.get("owned", false)),
		"the legacy mismatch must keep its launch-ownership flag for post-update migration",
	)

	_write_text(path, JSON.stringify({
		"mcp": {
			"servers": {
				"godot-ai": {
					"type": "local",
					"protocol": "legacy",
					"command": [launch["command"]] + launch["args"],
					"enabled": true,
				},
			},
		},
	}, "\t", false))
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
		McpClient.Status.CONFIGURED_MISMATCH,
		"a leftover V1 enabled flag must surface as drift",
	)


func test_opencode_v2_migration_refuses_commented_alternate_tier() -> void:
	var json_path := _scratch_dir.path_join("opencode_merge_commented/opencode.json")
	var jsonc_path := _scratch_dir.path_join("opencode_merge_commented/opencode.jsonc")
	_remove_if_exists(json_path)
	_remove_if_exists(jsonc_path)
	_write_text(json_path, JSON.stringify({
		"mcp": {
			"servers": {
				"godot-ai": {
					"type": "local",
					"protocol": "legacy",
					"command": ["new"],
				},
			},
		},
	}, "\t", false))
	var commented := (
		"{\n"
		+ "\t\"mcp\": {\n"
		+ "\t\t\"godot-ai\": /* keep this migration note */ {\n"
		+ "\t\t\t\"type\": \"local\",\n"
		+ "\t\t\t\"command\": [\"old\"]\n"
		+ "\t\t}\n"
		+ "\t}\n"
		+ "}\n"
	)
	_write_text(jsonc_path, commented)
	var client := _make_opencode_shape_client(PackedStringArray([json_path, jsonc_path]))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var result := McpJsonStrategy.configure(client, "godot-ai", "http://unused", _test_attach_launch())
	assert_eq(result.get("status"), "error", "a commented alternate tier must fail closed")
	assert_contains(str(result.get("message", "")), "contains comments")
	assert_eq(_read_text(jsonc_path), commented, "the commented alternate tier must stay byte-identical")


func test_opencode_manual_target_uses_configure_shape() -> void:
	var json_path := _scratch_dir.path_join("opencode_manual_shape/opencode.json")
	var jsonc_path := _scratch_dir.path_join("opencode_manual_shape/opencode.jsonc")
	_remove_if_exists(json_path)
	_remove_if_exists(jsonc_path)
	_write_text(json_path, JSON.stringify({
		"mcp": {"godot-ai": {"type": "local", "command": ["old"], "enabled": true}},
	}, "\t", false))
	_write_text(jsonc_path, JSON.stringify({"mcp": {"servers": {}}}, "\t", false))
	var client := _make_opencode_shape_client(PackedStringArray([json_path, jsonc_path]))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var target := McpJsonStrategy.manual_target_details(client, "godot-ai", json_path)
	assert_true(bool(target.get("ok", false)), str(target))
	assert_eq(target.get("path"), json_path, "manual instructions must name the legacy owner's file")
	assert_eq(target.get("key_path"), PackedStringArray(["mcp", "servers"]))
	assert_false(bool(target.get("legacy_shape", true)))
	var entry := McpJsonStrategy.build_entry(
		client, "http://unused", null, _test_attach_launch(), bool(target.get("legacy_shape", false))
	)
	assert_eq(entry.get("protocol"), "legacy", "manual instructions must match Configure's V2 shape")


func test_opencode_migration_refuses_non_boolean_enabled_before_writing() -> void:
	var path := _scratch_dir.path_join("malformed/opencode.json")
	var other := path + "c"
	McpClientVersionGate.set_version_for_test("2.4.3")
	for paths in [PackedStringArray([path]), PackedStringArray([path, other])]:
		var client := _make_opencode_shape_client(paths)
		for value in ["false", 0, null]:
			var original := JSON.stringify({"mcp": {"godot-ai": {
				"type": "local", "command": ["godot-ai", "attach"], "enabled": value,
			}}})
			_write_text(path, original)
			var result := McpJsonStrategy.configure(client, "godot-ai", "http://unused", _test_attach_launch())
			assert_eq(result.get("status"), "error", str(result))
			assert_true("enabled" in str(result.get("message")), str(result))
			assert_eq(_read_text(path), original)
			assert_false(FileAccess.file_exists(other))


func test_opencode_ambiguous_alternate_removal_preserves_both_tiers() -> void:
	var path := _scratch_dir.path_join("ambiguous/opencode.json")
	var other := path + "c"
	var client := _make_opencode_shape_client(PackedStringArray([path, other]))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var entry := '{"type":"local","command":["godot-ai","attach","--port","8000"]}'
	var active := '{"mcp":{"servers":{"godot-ai":%s}}}' % entry
	for keys in ['"godot\\u002dai":%s' % entry, '"godot-ai":%s,"godot-ai":%s' % [entry, entry]]:
		var legacy := '{"mcp":{%s}}' % keys
		for reverse in [false, true]:
			var first := active if reverse else legacy
			var second := legacy if reverse else active
			_write_text(path, first)
			_write_text(other, second)
			var result := McpJsonStrategy.configure(client, "godot-ai", "http://unused", _test_attach_launch())
			assert_eq(result.get("status"), "error", str(result))
			assert_eq(_read_text(path), first)
			assert_eq(_read_text(other), second)
			var removed := McpJsonStrategy.remove(client, "godot-ai")
			assert_eq(removed.get("status"), "error", str(removed))
			assert_eq(_read_text(path), first)
			assert_eq(_read_text(other), second)


func test_opencode_stray_enabled_is_ignored_when_disabled_is_set() -> void:
	var path := _scratch_dir.path_join("stray/opencode.json")
	McpClientVersionGate.set_version_for_test("2.4.3")
	var client := _make_opencode_shape_client(PackedStringArray([path, path + "c"]))
	_write_text(path, JSON.stringify({"mcp": {"servers": {"godot-ai": {
		"type": "local", "command": ["godot-ai", "attach"], "disabled": true, "enabled": "x",
	}}}}))
	var result := McpJsonStrategy.configure(client, "godot-ai", "http://unused", _test_attach_launch())
	assert_eq(result.get("status"), "ok", str(result))
	var entry: Dictionary = JSON.parse_string(_read_text(path)).mcp.servers["godot-ai"]
	assert_eq(entry.get("disabled"), true)
	assert_false(entry.has("enabled"))


func test_opencode_refused_migration_does_not_block_post_update_startup() -> void:
	var client := McpClientRegistry.get_by_id("opencode")
	var saved := {}
	for key in ["config_file_env", "path_template", "config_merge_path_templates"]:
		saved[key] = client.get(key)
	var path := _scratch_dir.path_join("opencode_repin/opencode.json")
	var other := path + "c"
	client.config_file_env = ""
	client.path_template = {"unix": path, "windows": path}
	client.config_merge_path_templates = {"unix": PackedStringArray([path, other]), "windows": PackedStringArray([path, other])}
	McpClientVersionGate.set_version_for_test("2.4.3")
	var context := {"plugin_version": "opencode-repin-new", "server_url": "http://127.0.0.1:8000/mcp", "project_roots": PackedStringArray()}
	var launch := _test_attach_launch()
	launch["args"] = Array(launch.args).map(func(arg): return str(arg).replace("godot-ai==3.0.7", "godot-ai==4.0.0"))
	var cache_key := McpClientConfigurator._attach_launch_cache_key(context)
	McpClientConfigurator._attach_launch_cache_mutex.lock()
	McpClientConfigurator._attach_launch_cache[cache_key] = launch
	McpClientConfigurator._attach_launch_cache_mutex.unlock()
	var owner = load("res://addons/godot_ai/utils/client_job_owner.gd").new()
	var probes: Array[Dictionary] = [{"id": "opencode", "cli_path": ""}]
	var old := McpJsonStrategy.build_entry(client, context.server_url, {}, _test_attach_launch(), true)
	var active := JSON.stringify({"mcp": {"servers": {"godot-ai": McpJsonStrategy.build_entry(client, context.server_url, {}, _test_attach_launch())}}})
	var legacy := JSON.stringify({"mcp": {"godot-ai": old}})
	var malformed := old.duplicate(true)
	malformed["enabled"] = "false"
	var cases := [
		[JSON.stringify({"mcp": {"godot-ai": malformed}}), "", false],
		[legacy.replace('"godot-ai":', '"godot\\u002dai":'), active, false],
		[legacy, "", true],
	]
	for case in cases:
		_remove_if_exists(other)
		_write_text(path, case[0])
		if case[1] != "":
			_write_text(other, case[1])
		var result: Dictionary = owner._run_post_update_repin(probes, context, "opencode-repin-old", "", true, 1)
		assert_true(bool(result.get("ok", false)), str(result))
		assert_eq(result.get("repinned_ids"), ["opencode"] if case[2] else [], str(result))
		assert_eq(result.get("foreign_ids"), [] if case[2] else ["opencode"], str(result))
		if not case[2]:
			assert_eq(_read_text(path), case[0])
	owner.free()
	McpClientConfigurator._attach_launch_cache_mutex.lock()
	McpClientConfigurator._attach_launch_cache.erase(cache_key)
	McpClientConfigurator._attach_launch_cache_mutex.unlock()
	for key in saved:
		client.set(key, saved[key])
	_remove_if_exists(path)
	_remove_if_exists(other)


func test_opencode_v2_merged_configure_migrates_legacy_tier() -> void:
	var json_path := _scratch_dir.path_join("opencode_merge/opencode.json")
	var jsonc_path := _scratch_dir.path_join("opencode_merge/opencode.jsonc")
	_remove_if_exists(json_path)
	_remove_if_exists(jsonc_path)
	_write_text(json_path, JSON.stringify({
		"mcp": {"godot-ai": {"type": "local", "command": ["godot-ai", "attach", "--port", "8000"], "enabled": true}},
	}, "\t", false))
	_write_text(jsonc_path, JSON.stringify({
		"mcp": {
			"servers": {
				"godot-ai": {
					"type": "local",
					"protocol": "legacy",
					"command": ["godot-ai", "attach", "--port", "8000"],
					"enabled": true,
				},
				"penpot": {"type": "remote", "url": "https://design.penpot.app/mcp/stream"},
			},
		},
	}, "\t", false))
	var client := _make_opencode_shape_client(PackedStringArray([json_path, jsonc_path]))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var launch := _test_attach_launch()
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
	assert_eq(configured.get("status"), "ok", str(configured))
	var lower: Dictionary = JSON.parse_string(_read_text(json_path))
	assert_false(lower["mcp"].has("godot-ai"), "the legacy tier entry must be removed")
	var winning: Dictionary = JSON.parse_string(_read_text(jsonc_path))
	var entry: Dictionary = winning["mcp"]["servers"]["godot-ai"]
	assert_eq(entry.get("protocol"), "legacy")
	assert_false(entry.has("enabled"))
	assert_true(winning["mcp"]["servers"].has("penpot"), "unrelated servers must survive")
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
		McpClient.Status.CONFIGURED,
	)


func test_version_gate_parses_cli_version_output() -> void:
	assert_eq(McpClientVersionGate.parse_version("opencode v2.4.3\n"), "2.4.3")
	assert_eq(McpClientVersionGate.parse_version("2.4.3"), "2.4.3")
	assert_eq(McpClientVersionGate.parse_version("opencode 1.0.0-rc1"), "1.0.0")
	assert_eq(McpClientVersionGate.parse_version("no version here"), "")


func test_version_gate_at_least_compares_semantic_versions() -> void:
	assert_true(McpClientVersionGate.at_least("2.4.3", "2.0.0"))
	assert_true(McpClientVersionGate.at_least("2.0.0", "2.0.0"))
	assert_false(McpClientVersionGate.at_least("1.19.5", "2.0.0"))
	assert_false(McpClientVersionGate.at_least("2.0.0", "2.4.3"))
	assert_false(McpClientVersionGate.at_least("", "2.0.0"))
	assert_false(McpClientVersionGate.at_least("not-a-version", "2.0.0"))


func test_version_gate_missing_cli_caches_empty_result() -> void:
	McpClientVersionGate.clear_cache()
	McpClientVersionGate.reset_probe_count_for_test()
	var cli_names := PackedStringArray(["mcp_test_definitely_no_such_opencode_cli_xyz"])
	assert_eq(McpClientVersionGate.version_for(cli_names), "", "a missing CLI resolves to an empty version")
	assert_true(McpClientVersionGate._cache.size() > 0, "the failed probe must be cached")
	assert_eq(McpClientVersionGate.get_probe_count_for_test(), 1)
	assert_eq(
		McpClientVersionGate.version_for(cli_names),
		"",
		"the cached failure must not spawn another probe",
	)
	assert_eq(
		McpClientVersionGate.get_probe_count_for_test(),
		1,
		"a cached miss must skip the probe entirely",
	)


func test_opencode_unknown_version_prefers_existing_v2_map() -> void:
	var path := _scratch_dir.path_join("opencode_unknown_v2.json")
	_remove_if_exists(path)
	var client := _make_opencode_shape_client(PackedStringArray([path]))
	var launch := _test_attach_launch()
	var entry := McpJsonStrategy.build_entry(client, "http://unused", null, launch)
	_write_text(path, JSON.stringify({"mcp": {"servers": {"godot-ai": entry}}}, "\t", false))
	McpClientVersionGate.set_version_for_test("")
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
		McpClient.Status.CONFIGURED,
		"an existing mcp.servers entry selects V2 when the CLI is unknown",
	)
	assert_eq(
		McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch).get("status"),
		"ok",
	)
	var parsed: Dictionary = JSON.parse_string(_read_text(path))
	assert_false(parsed["mcp"].has("godot-ai"), "the legacy top-level entry must stay absent")
	assert_true(parsed["mcp"]["servers"].has("godot-ai"))


func test_opencode_unknown_version_merged_fallback_scans_all_tiers() -> void:
	var path := _scratch_dir.path_join("opencode_unknown_tiers.json")
	var client := _make_opencode_shape_client(PackedStringArray([path]))
	McpClientVersionGate.set_version_for_test("")
	var legacy_tier := {"data": {"mcp": {"godot-ai": {"type": "local", "command": ["godot-ai"]}}}}
	var canonical_tier := {"data": {"mcp": {"servers": {}}}}
	assert_false(
		McpJsonStrategy._merged_legacy_shape(client, [legacy_tier, canonical_tier], false),
		"a canonical map in a later tier must select V2",
	)
	assert_false(
		McpJsonStrategy._merged_legacy_shape(client, [canonical_tier, legacy_tier], false),
		"a canonical map in an earlier tier must select V2",
	)
	assert_true(
		McpJsonStrategy._merged_legacy_shape(client, [legacy_tier, legacy_tier], false),
		"legacy maps in every tier select V1",
	)


func test_opencode_unknown_version_keeps_existing_v1_map() -> void:
	var path := _scratch_dir.path_join("opencode_unknown_v1.json")
	_remove_if_exists(path)
	var client := _make_opencode_shape_client(PackedStringArray([path]))
	var launch := _test_attach_launch()
	var entry := McpJsonStrategy.build_entry(client, "http://unused", null, launch, true)
	_write_text(path, JSON.stringify({"mcp": {"godot-ai": entry}}, "\t", false))
	McpClientVersionGate.set_version_for_test("")
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
		McpClient.Status.CONFIGURED,
		"an existing legacy entry selects V1 when the CLI is unknown",
	)
	assert_eq(
		McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch).get("status"),
		"ok",
	)
	var parsed: Dictionary = JSON.parse_string(_read_text(path))
	assert_false(parsed["mcp"].has("servers"), "V1 must not gain the V2 map")
	assert_true(parsed["mcp"].has("godot-ai"))
	assert_eq(parsed["mcp"]["godot-ai"].get("enabled"), true)


func test_opencode_unknown_version_defaults_to_v2_on_empty_config() -> void:
	var path := _scratch_dir.path_join("opencode_unknown_empty.json")
	_remove_if_exists(path)
	var client := _make_opencode_shape_client(PackedStringArray([path]))
	var launch := _test_attach_launch()
	McpClientVersionGate.set_version_for_test("")
	assert_eq(
		McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch).get("status"),
		"ok",
	)
	var parsed: Dictionary = JSON.parse_string(_read_text(path))
	assert_false(parsed["mcp"].has("godot-ai"), "an empty config defaults to the V2 map")
	var entry: Dictionary = parsed["mcp"]["servers"]["godot-ai"]
	assert_eq(entry.get("protocol"), "legacy")
	assert_false(entry.has("enabled"))


func test_opencode_merged_status_ownership_follows_active_entry() -> void:
	## A stale legacy entry owned by Godot AI must not authorize a post-update
	## migration to overwrite a foreign entry in the active map.
	var json_path := _scratch_dir.path_join("opencode_ownership/opencode.json")
	var jsonc_path := _scratch_dir.path_join("opencode_ownership/opencode.jsonc")
	_remove_if_exists(json_path)
	_remove_if_exists(jsonc_path)
	_write_text(json_path, JSON.stringify({
		"mcp": {
			"godot-ai": {
				"type": "local",
				"command": ["godot-ai", "attach", "--port", "8000"],
				"enabled": true,
			},
		},
	}, "\t", false))
	_write_text(jsonc_path, JSON.stringify({
		"mcp": {
			"servers": {
				"godot-ai": {
					"type": "local",
					"protocol": "legacy",
					"command": ["someone-else"],
				},
			},
		},
	}, "\t", false))
	var client := _make_opencode_shape_client(PackedStringArray([json_path, jsonc_path]))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var details := McpJsonStrategy.check_status_details(
		client, "godot-ai", "http://unused", _test_attach_launch()
	)
	assert_eq(details.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	assert_false(
		bool(details.get("owned", true)),
		"the active foreign entry owns the mismatch, not the legacy entry",
	)
	assert_contains(str(details.get("error_msg", "")), "migrate")


func test_opencode_manual_target_prefers_active_owner() -> void:
	var json_path := _scratch_dir.path_join("opencode_manual_owner/opencode.json")
	var jsonc_path := _scratch_dir.path_join("opencode_manual_owner/opencode.jsonc")
	_remove_if_exists(json_path)
	_remove_if_exists(jsonc_path)
	var launch := _test_attach_launch()
	var client := _make_opencode_shape_client(PackedStringArray([json_path, jsonc_path]))
	_write_text(json_path, JSON.stringify({
		"mcp": {
			"servers": {
				"godot-ai": McpJsonStrategy.build_entry(client, "http://unused", null, launch),
			},
		},
	}, "\t", false))
	_write_text(jsonc_path, JSON.stringify({
		"mcp": {
			"godot-ai": {
				"type": "local",
				"command": ["old"],
				"enabled": true,
			},
		},
	}, "\t", false))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var target := McpJsonStrategy.manual_target_details(client, "godot-ai", json_path)
	assert_true(bool(target.get("ok", false)), str(target))
	assert_eq(target.get("path"), json_path, "manual instructions must name the active owner's file")
	assert_eq(target.get("key_path"), PackedStringArray(["mcp", "servers"]))
	assert_false(bool(target.get("legacy_shape", true)))
	assert_eq(
		McpJsonStrategy.authoritative_tier_path(client, "godot-ai", PackedStringArray()),
		json_path,
		"Open/Reveal must follow the same active owner as manual instructions",
	)
	var manual := McpManualCommand.build(client, "godot-ai", "http://unused", json_path, launch)
	assert_contains(manual, jsonc_path, "manual instructions must name the old-shape entry's file")
	assert_contains(manual, "old-shape", "manual instructions must tell the user to remove the old entry")


func test_opencode_unknown_version_ignores_legacy_server_named_servers() -> void:
	var path := _scratch_dir.path_join("opencode_unknown_servers_collision.json")
	_remove_if_exists(path)
	var client := _make_opencode_shape_client(PackedStringArray([path]))
	var launch := _test_attach_launch()
	var legacy := McpJsonStrategy.build_entry(client, "http://unused", null, launch, true)
	_write_text(path, JSON.stringify({
		"mcp": {
			"servers": {"type": "local", "command": ["some-other-server"]},
			"godot-ai": legacy,
		},
	}, "\t", false))
	McpClientVersionGate.set_version_for_test("")
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch),
		McpClient.Status.CONFIGURED,
		"a V1 server literally named `servers` must not select the V2 shape",
	)
	assert_eq(
		McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch).get("status"),
		"ok",
	)
	var parsed: Dictionary = JSON.parse_string(_read_text(path))
	assert_true(parsed["mcp"].has("godot-ai"), "V1 stays on the top-level map")
	assert_eq(
		parsed["mcp"]["servers"].get("command"),
		["some-other-server"],
		"the legacy server named `servers` must survive untouched",
	)


func test_opencode_v2_configure_refuses_server_named_servers_collision() -> void:
	var path := _scratch_dir.path_join("opencode_v2_servers_collision.json")
	_remove_if_exists(path)
	var original := JSON.stringify({
		"mcp": {"servers": {"type": "local", "command": ["some-other-server"]}},
	}, "\t", false)
	_write_text(path, original)
	var client := _make_opencode_shape_client(PackedStringArray([path]))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var result := McpJsonStrategy.configure(client, "godot-ai", "http://unused", _test_attach_launch())
	assert_eq(result.get("status"), "error")
	assert_contains(str(result.get("message", "")), "V1 server definition")
	assert_eq(_read_text(path), original, "the colliding legacy server must not be rewritten")


func test_opencode_v1_refuses_existing_v2_entry() -> void:
	var path := _scratch_dir.path_join("opencode_v1_existing_v2.json")
	_remove_if_exists(path)
	var original := JSON.stringify({
		"mcp": {
			"servers": {
				"godot-ai": {
					"type": "local",
					"protocol": "legacy",
					"command": ["godot-ai", "attach", "--port", "8000"],
				},
				"penpot": {"type": "remote", "url": "https://design.penpot.app/mcp/stream"},
			},
		},
	}, "\t", false)
	_write_text(path, original)
	var client := _make_opencode_shape_client(PackedStringArray([path]))
	McpClientVersionGate.set_version_for_test("1.19.5")
	var result := McpJsonStrategy.configure(client, "godot-ai", "http://unused", _test_attach_launch())
	assert_eq(result.get("status"), "error")
	assert_contains(str(result.get("message", "")), "Remove it manually or upgrade OpenCode")
	assert_eq(_read_text(path), original, "a refused downgrade must leave the file untouched")


func test_opencode_v2_configure_migrates_legacy_url_entry() -> void:
	var path := _scratch_dir.path_join("opencode_v2_legacy_url.json")
	_remove_if_exists(path)
	_write_text(path, JSON.stringify({
		"mcp": {
			"godot-ai": {
				"type": "remote",
				"url": "http://127.0.0.1:8000/mcp",
				"enabled": true,
			},
		},
	}, "\t", false))
	var client := _make_opencode_shape_client(PackedStringArray([path]))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var result := McpJsonStrategy.configure(client, "godot-ai", "http://unused", _test_attach_launch())
	assert_eq(result.get("status"), "ok", str(result))
	var parsed: Dictionary = JSON.parse_string(_read_text(path))
	assert_false(parsed["mcp"].has("godot-ai"), "the plugin's own legacy URL entry must migrate")
	var entry: Dictionary = parsed["mcp"]["servers"]["godot-ai"]
	assert_eq(entry.get("type"), "local")
	assert_eq(entry.get("protocol"), "legacy")
	assert_false(entry.has("url"))


func test_opencode_single_file_v1_verifying_entry_is_owned() -> void:
	var path := _scratch_dir.path_join("opencode_single_v1_owned.json")
	_remove_if_exists(path)
	var launch := _test_attach_launch()
	var client := _make_opencode_shape_client(PackedStringArray([path]))
	var legacy := McpJsonStrategy.build_entry(client, "http://unused", null, launch, true)
	_write_text(path, JSON.stringify({"mcp": {"godot-ai": legacy}}, "\t", false))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var details := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)
	assert_eq(details.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	assert_true(
		bool(details.get("owned", false)),
		"a verifying V1 entry must be owned so the major-update repin runs",
	)


func test_opencode_merged_v1_verifying_entry_is_owned() -> void:
	var json_path := _scratch_dir.path_join("opencode_merged_owned/opencode.json")
	var jsonc_path := _scratch_dir.path_join("opencode_merged_owned/opencode.jsonc")
	_remove_if_exists(json_path)
	_remove_if_exists(jsonc_path)
	var launch := _test_attach_launch()
	var client := _make_opencode_shape_client(PackedStringArray([json_path, jsonc_path]))
	var legacy := McpJsonStrategy.build_entry(client, "http://unused", null, launch, true)
	_write_text(json_path, JSON.stringify({"mcp": {"godot-ai": legacy}}, "\t", false))
	_write_text(jsonc_path, JSON.stringify({"mcp": {"servers": {}}}, "\t", false))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var details := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)
	assert_eq(details.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	assert_true(
		bool(details.get("owned", false)),
		"a verifying V1 entry in a merge tier must be owned for the repin",
	)


func test_opencode_legacy_url_entry_stays_foreign() -> void:
	var path := _scratch_dir.path_join("opencode_legacy_url_foreign.json")
	_remove_if_exists(path)
	var client := _make_opencode_shape_client(PackedStringArray([path]))
	_write_text(path, JSON.stringify({
		"mcp": {
			"godot-ai": {
				"type": "remote",
				"url": "http://127.0.0.1:8000/mcp",
				"enabled": true,
			},
		},
	}, "\t", false))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var details := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", _test_attach_launch())
	assert_eq(details.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	assert_false(
		bool(details.get("owned", true)),
		"a localhost URL entry must not be rewritten automatically",
	)


func test_opencode_v2_status_soft_defers_commented_duplicate() -> void:
	var json_path := _scratch_dir.path_join("opencode_commented_dup/opencode.json")
	var jsonc_path := _scratch_dir.path_join("opencode_commented_dup/opencode.jsonc")
	_remove_if_exists(json_path)
	_remove_if_exists(jsonc_path)
	var launch := _test_attach_launch()
	var client := _make_opencode_shape_client(PackedStringArray([json_path, jsonc_path]))
	_write_text(json_path, JSON.stringify({
		"mcp": {
			"servers": {
				"godot-ai": McpJsonStrategy.build_entry(client, "http://unused", null, launch),
			},
		},
	}, "\t", false))
	_write_text(jsonc_path, (
		"{\n  // keep my note\n"
		+ "  \"mcp\": {\"godot-ai\": {\"type\": \"local\", \"command\": [\"godot-ai\", \"attach\"], \"enabled\": true}}\n"
		+ "}\n"
	))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var details := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)
	assert_eq(details.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	assert_false(
		bool(details.get("owned", false)),
		"a commented duplicate must defer to the soft path, not block startup",
	)


func test_opencode_dock_lookups_do_not_probe_the_cli() -> void:
	var low_path := _scratch_dir.path_join("opencode_dock_probe_low.json")
	var high_path := _scratch_dir.path_join("opencode_dock_probe_high.jsonc")
	_remove_if_exists(low_path)
	_remove_if_exists(high_path)
	_write_text(low_path, JSON.stringify({"mcp": {"servers": {}}}, "\t", false))
	_write_text(high_path, JSON.stringify({"mcp": {}}, "\t", false))
	var client := _make_opencode_shape_client(PackedStringArray([low_path, high_path]))
	McpClientVersionGate.clear_version_for_test()
	McpClientVersionGate.clear_cache()
	McpClientVersionGate.reset_probe_count_for_test()
	McpJsonStrategy.authoritative_tier_path(client, "godot-ai", PackedStringArray())
	assert_eq(
		McpClientVersionGate.get_probe_count_for_test(),
		0,
		"Open/Reveal must not spawn a CLI probe on the main thread",
	)
	McpManualCommand.build(client, "godot-ai", "http://unused", low_path, _test_attach_launch())
	assert_eq(
		McpClientVersionGate.get_probe_count_for_test(),
		0,
		"manual instructions must not spawn a CLI probe on the main thread",
	)


func test_opencode_v2_status_does_not_claim_foreign_duplicate() -> void:
	var json_path := _scratch_dir.path_join("opencode_duplicate/opencode.json")
	var jsonc_path := _scratch_dir.path_join("opencode_duplicate/opencode.jsonc")
	_remove_if_exists(json_path)
	_remove_if_exists(jsonc_path)
	var launch := _test_attach_launch()
	var client := _make_opencode_shape_client(PackedStringArray([json_path, jsonc_path]))
	_write_text(json_path, JSON.stringify({
		"mcp": {
			"servers": {
				"godot-ai": McpJsonStrategy.build_entry(client, "http://unused", null, launch),
			},
		},
	}, "\t", false))
	_write_text(jsonc_path, JSON.stringify({
		"mcp": {
			"godot-ai": {
				"type": "local",
				"command": ["someone-else"],
				"enabled": true,
			},
		},
	}, "\t", false))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var details := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)
	assert_eq(details.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	assert_false(
		bool(details.get("owned", false)),
		"a foreign duplicate must not authorize automatic removal",
	)


func test_opencode_v2_configure_refuses_foreign_legacy_entry() -> void:
	var path := _scratch_dir.path_join("opencode_v2_foreign_legacy.json")
	_remove_if_exists(path)
	var original := JSON.stringify({
		"mcp": {
			"godot-ai": {
				"type": "local",
				"command": ["someone-else"],
				"enabled": true,
			},
		},
	}, "\t", false)
	_write_text(path, original)
	var client := _make_opencode_shape_client(PackedStringArray([path]))
	McpClientVersionGate.set_version_for_test("2.4.3")
	var result := McpJsonStrategy.configure(client, "godot-ai", "http://unused", _test_attach_launch())
	assert_eq(result.get("status"), "error")
	assert_contains(str(result.get("message", "")), "launches something other than Godot AI")
	assert_eq(_read_text(path), original, "a foreign legacy entry must never be deleted")
	assert_false(_read_text(path).contains("mcp.servers"))


# ----- JSON strategy round-trip -----

func test_json_strategy_round_trip() -> void:
	var path := _scratch_dir.path_join("json_round_trip.json")
	_remove_if_exists(path)
	var client := _make_test_json_client(path)

	var result := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "ok")
	assert_true(FileAccess.file_exists(path))

	var status := McpJsonStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(status, McpClient.Status.CONFIGURED)

	# A wrong URL is drift, not "never configured" — the user re-configured
	# at one point but the stored URL is now stale (most commonly because
	# they changed `godot_ai/http_port`). Surfacing it as a distinct status
	# lets the dock render an amber "stale" banner instead of conflating
	# drift with a brand-new install.
	var wrong_status := McpJsonStrategy.check_status(client, "godot-ai", "http://wrong/")
	assert_eq(wrong_status, McpClient.Status.CONFIGURED_MISMATCH)

	var removed := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "ok")
	assert_eq(McpJsonStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp"), McpClient.Status.NOT_CONFIGURED)


## #463: a CLI client (Claude Code) installed only as a VS Code/Cursor
## extension has no `claude` binary on PATH. With a JSON fallback declared,
## Configure/Remove/status must route through the config file directly.
func _make_cli_json_fallback_client(path: String) -> McpClient:
	var c := McpClient.new()
	c.id = "cli_fallback_test"
	c.display_name = "CLI Fallback Test"
	c.config_type = "cli"
	# A binary name that will never resolve on PATH, forcing the fallback.
	c.cli_names = PackedStringArray(["godot-ai-nonexistent-cli-xyz"])
	c.cli_register_template = PackedStringArray(["mcp", "add", "{name}", "{url}"])
	c.cli_unregister_template = PackedStringArray(["mcp", "remove", "{name}"])
	c.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	c.server_key_path = PackedStringArray(["mcpServers"])
	c.entry_extra_fields = {"type": "http"}
	return c


## A command-shape CLI descriptor that takes `{scope}`, shaped like
## claude_code but pointed at a scratch file. Used to exercise the scope-aware
## status routing without touching the user's real ~/.claude.json.
func _make_scope_cli_client(path: String) -> McpClient:
	var c := McpClient.new()
	c.id = "scope_cli_test"
	c.display_name = "Scope CLI Test"
	c.config_type = "cli"
	# Never resolves on PATH, so the CLI probe spawn-fails deterministically.
	c.cli_names = PackedStringArray(["godot-ai-nonexistent-cli-xyz"])
	c.cli_register_template = PackedStringArray(
		["mcp", "add", "--scope", "{scope}", "{name}", "--", "{command}", "{args...}"]
	)
	c.cli_unregister_template = PackedStringArray(["mcp", "remove", "--scope", "{scope}", "{name}"])
	c.cli_status_args = PackedStringArray(["mcp", "list"])
	## #878: without this the dispatch gate in client_configurator.gd is
	## unreachable from any test, so `check_scope_status_details` never runs —
	## a full suite spawned `mcp list` three times and `mcp get` zero times.
	## Mirrors claude_code.gd so the fixture routes the way the real descriptor
	## does; `mcp get` also renders differently from `cli_status_args`, which is
	## what lets a test notice if the two are ever swapped.
	c.cli_scope_status_template = PackedStringArray(["mcp", "get", "{name}"])
	c.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	c.server_key_path = PackedStringArray(["mcpServers"])
	c.command_shape = McpClient.CommandShape.FLAT
	c.command_transport_key = "type"
	c.command_transport_value = "stdio"
	return c


func test_has_json_fallback_semantics() -> void:
	var path := _scratch_dir.path_join("fallback_sem.json")
	var with_fallback := _make_cli_json_fallback_client(path)
	assert_true(with_fallback.has_json_fallback(), "cli client with path_template + server_key_path should report a JSON fallback")
	var no_path := _make_cli_json_fallback_client(path)
	no_path.path_template = {}
	assert_false(no_path.has_json_fallback(), "cli client without path_template should not report a JSON fallback")
	# JSON-config clients are not "cli fallbacks".
	assert_false(_make_test_json_client(path).has_json_fallback(), "a plain json client should not report a cli JSON fallback")


func test_claude_code_has_claude_json_fallback() -> void:
	var client := McpClientRegistry.get_by_id("claude_code")
	assert_true(client != null, "claude_code must be registered")
	assert_eq(client.config_type, "cli")
	assert_true(client.has_json_fallback(), "claude_code should declare a ~/.claude.json fallback (#463)")
	assert_eq(client.server_key_path.size(), 1)
	assert_eq(client.server_key_path[0], "mcpServers")
	assert_eq(client.entry_extra_fields.get("type"), "http", "URL-fallback rendering keeps the type:http shape")
	assert_true(client.resolved_config_path().ends_with(".claude.json"), "fallback path should be ~/.claude.json, got %s" % client.resolved_config_path())


func test_claude_code_declares_stdio_attach_registration() -> void:
	## #838: registration goes through `claude mcp add --scope <scope> <name> --
	## <command> <args...>` (stdio is the CLI's default transport; verified
	## live in an isolated CLAUDE_CONFIG_DIR). The JSON fallback file renders
	## the same entry the CLI itself writes: type:stdio + command + args.
	var client := McpClientRegistry.get_by_id("claude_code")
	assert_eq(client.command_shape, McpClient.CommandShape.FLAT)
	assert_eq(client.command_transport_key, "type")
	assert_eq(client.command_transport_value, "stdio")
	assert_true(client.command_legacy_keys.has("url"), "legacy HTTP entry's url must be removed")
	var register := client.cli_register_template
	assert_true(register.has("--scope"), "registration must stay explicitly scoped")
	assert_true(register.has("{scope}"), "scope comes from the setting, not a hardcoded value")
	assert_true(register.has("--"), "`--` must stop claude's own flag parsing")
	assert_true(register.has("{command}"), "register template must take the launch command token")
	assert_true(register.has("{args...}"), "register template must splice the launch args")
	var separator_index := register.find("--")
	var command_index := register.find("{command}")
	var args_index := register.find("{args...}")
	assert_true(separator_index >= 0 and separator_index < command_index,
		"`--` must precede {command} so Claude stops parsing its own flags")
	assert_eq(args_index, command_index + 1, "{args...} must immediately follow {command}")
	assert_false(register.has("--transport"), "stdio is the default transport — no pin in argv")
	assert_true(client.cli_unregister_template.has("--scope"), "unscoped remove could eat a project-local entry")
	assert_true(client.cli_unregister_template.has("{scope}"),
		"remove must target the same scope the register wrote to")


func test_client_scope_defaults_to_user() -> void:
	## Existing installs must keep registering where they always have; the
	## setting is opt-in, not a silent behaviour change on upgrade.
	var es := EditorInterface.get_editor_settings()
	if es != null and es.has_setting(McpSettings.SETTING_CLIENT_SCOPE):
		es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, McpSettings.DEFAULT_CLIENT_SCOPE)
	assert_eq(McpSettings.client_scope(), "user")
	var client := McpClientRegistry.get_by_id("claude_code")
	var args := McpCliStrategy.format_args(
		client.cli_register_template, "godot-ai", "", {"command": "uvx", "args": ["godot-ai"]}
	)
	var scope_index := args.find("--scope")
	assert_true(scope_index >= 0, "register argv must carry --scope")
	assert_eq(args[scope_index + 1], "user", "default scope must render as user")
	assert_false(args.has("{scope}"), "the token must be substituted, never passed through to the CLI")


func test_client_scope_project_renders_in_argv() -> void:
	## The whole point of the setting: `project` makes the CLI write
	## <project>/.mcp.json instead of the global ~/.claude.json block.
	var es := EditorInterface.get_editor_settings()
	if es == null:
		skip("EditorSettings unavailable in test environment")
		return
	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, "project")
	assert_eq(McpSettings.client_scope(), "project")
	var client := McpClientRegistry.get_by_id("claude_code")
	var register := McpCliStrategy.format_args(
		client.cli_register_template, "godot-ai", "", {"command": "uvx", "args": ["godot-ai"]}
	)
	var reg_index := register.find("--scope")
	assert_true(reg_index >= 0, "register argv must carry --scope")
	assert_eq(register[reg_index + 1], "project")
	## Remove must follow the same scope, or Configure-then-Remove leaves the
	## entry behind in whichever scope the register actually wrote.
	var unregister := McpCliStrategy.format_args(client.cli_unregister_template, "godot-ai", "")
	var unreg_index := unregister.find("--scope")
	assert_true(unreg_index >= 0, "unregister argv must carry --scope")
	assert_eq(unregister[unreg_index + 1], "project")
	_restore_client_scope()


func test_client_scope_rejects_unknown_value() -> void:
	## A hand-edited editor_settings-4.tres must not make the plugin shell out
	## with a bad --scope flag; fall back to the default instead.
	var es := EditorInterface.get_editor_settings()
	if es == null:
		skip("EditorSettings unavailable in test environment")
		return
	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, "not-a-scope")
	assert_eq(McpSettings.client_scope(), McpSettings.DEFAULT_CLIENT_SCOPE)
	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, "  PROJECT  ")
	assert_eq(McpSettings.client_scope(), "project", "value should be trimmed and case-folded")
	_restore_client_scope()


func test_client_scope_pre_cleanup_sweeps_every_scope() -> void:
	## #872: flipping the setting and pressing Configure must not strand the
	## entry the previous scope wrote — that is precisely the "loaded in every
	## unrelated workspace" problem the setting exists to fix. The pre-cleanup
	## therefore removes from all CLIENT_SCOPES, not just the selected one.
	var client := McpClientRegistry.get_by_id("claude_code")
	assert_true(client != null, "claude_code must be registered")
	assert_true(McpCliStrategy.uses_scope_token(client), "claude_code register template takes {scope}")
	var swept := McpCliStrategy._cleanup_scopes(client)
	for scope in McpSettings.CLIENT_SCOPES:
		assert_true(swept.has(String(scope)), "pre-cleanup must sweep the %s scope" % scope)
	## A descriptor without the token keeps its single pass, so opting into
	## `{scope}` is what costs the extra subprocess spawns — nothing else
	## changes. claude_code is currently the only registered cli client, so
	## the negative case uses the synthetic descriptor rather than a dead
	## `if config_type == "cli"` branch that would pass with zero assertions.
	var plain := _make_cli_json_fallback_client(_scratch_dir.path_join("cleanup_scopes.json"))
	assert_false(McpCliStrategy.uses_scope_token(plain), "descriptor without the token must not opt in")
	var plain_scopes := McpCliStrategy._cleanup_scopes(plain)
	assert_eq(plain_scopes.size(), 1, "non-scope clients keep one pass")
	assert_eq(plain_scopes[0], "", "the single pass resolves the scope normally")


func test_project_scope_status_leaves_the_user_scope_file() -> void:
	## #872 blocker: `--scope project` writes <cwd>/.mcp.json and `--scope
	## local` writes a per-project block, neither of which is the file
	## `path_template` resolves to. A status path that keeps reading the
	## user-scope file makes _verify_post_state turn every successful
	## project-scope Configure into "configure ok but verification still reads
	## Not configured", and pins the dock row red.
	var es := EditorInterface.get_editor_settings()
	if es == null:
		skip("EditorSettings unavailable in test environment")
		return
	var path := _scratch_dir.path_join("scope_status.json")
	_remove_if_exists(path)
	var client := _make_scope_cli_client(path)
	var launch := {"ok": true, "command": "uvx", "args": ["godot-ai", "attach"]}
	## Seed the user-scope file through the strategy that actually writes it,
	## so the entry is in exactly the shape the verifier accepts and a JSON
	## read-back would report CONFIGURED.
	var seeded := McpJsonStrategy.configure(client, "godot-ai", "", launch)
	assert_eq(seeded.get("status"), "ok", "seed write should succeed: %s" % seeded.get("message", ""))

	## Passing cli_path explicitly is what makes the divergence real without
	## depending on a `claude` binary existing on this machine. It never
	## resolves, so the CLI probe spawn-fails rather than reporting CONFIGURED.
	var fake_cli := "godot-ai-nonexistent-cli-xyz"

	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, McpSettings.DEFAULT_CLIENT_SCOPE)
	var at_user := McpClientConfigurator._dispatch_check_status_with_cli_path_details(
		client, "", fake_cli, {}, launch
	)
	assert_eq(at_user.get("status"), McpClient.Status.CONFIGURED,
		"user scope must keep reading the JSON fallback file for exact drift detection")

	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, "project")
	var at_project := McpClientConfigurator._dispatch_check_status_with_cli_path_details(
		client, "", fake_cli, {}, launch
	)
	assert_ne(at_project.get("status"), McpClient.Status.CONFIGURED,
		"project scope must not verify against the user-scope file it never wrote")

	## With no CLI to run the register, Configure falls back to the #463 JSON
	## writer, which is user-scoped whatever the setting says — so the file is
	## the correct thing to read again even at project scope.
	var at_project_no_cli := McpClientConfigurator._dispatch_check_status_with_cli_path_details(
		client, "", "", {}, launch
	)
	assert_eq(at_project_no_cli.get("status"), McpClient.Status.CONFIGURED,
		"without a CLI the JSON fallback owns both the write and the read-back")
	_restore_client_scope()
	_remove_if_exists(path)


## A fake CLI that records its argv to `argv_log` and prints whatever is in
## `probe_stdout.txt`, so the scope probe's SUBPROCESS wrapper
## (`check_scope_status_details`) and the dispatch gate that reaches it run for
## real without a `claude` binary on the machine (#878). Windows gets a .bat —
## McpCliExec wraps those in `cmd.exe /c`; elsewhere a shebang script chmod 0755.
## Approach adapted from @dsarno's #881, which was closed unmerged.
func _write_fake_probe_cli(stdout_fixture: String, argv_log: String) -> String:
	var out_path := _scratch_dir.path_join("probe_stdout.txt")
	_write_text(out_path, stdout_fixture)
	if OS.get_name() == "Windows":
		var bat := _scratch_dir.path_join("fake_scope_cli.bat")
		## Backslashes are load-bearing. `user://` paths come back with forward
		## slashes and cmd.exe's `type` cannot open one — it exits 1 with "The
		## system cannot find the file specified" and prints nothing, which
		## reaches the probe as empty stdout and a NOT_CONFIGURED verdict for
		## entirely the wrong reason. Verified both ways before relying on it.
		var bat_body := (
			"@echo off\r\n"
			+ "echo %%* > \"%s\"\r\n" % argv_log.replace("/", "\\")
			+ "type \"%s\"\r\n" % out_path.replace("/", "\\")
		)
		_write_text(bat, bat_body)
		return bat
	var sh := _scratch_dir.path_join("fake_scope_cli.sh")
	var sh_body := (
		"#!/bin/sh\n"
		+ "printf '%%s ' \"$@\" > \"%s\"\n" % argv_log
		+ "cat \"%s\"\n" % out_path
	)
	_write_text(sh, sh_body)
	var exec_mode := (
		FileAccess.UNIX_READ_OWNER | FileAccess.UNIX_WRITE_OWNER | FileAccess.UNIX_EXECUTE_OWNER
		| FileAccess.UNIX_READ_GROUP | FileAccess.UNIX_EXECUTE_GROUP
		| FileAccess.UNIX_READ_OTHER | FileAccess.UNIX_EXECUTE_OTHER
	)
	assert_eq(FileAccess.set_unix_permissions(sh, exec_mode), OK, "test setup: chmod 0755")
	return sh

func test_scope_probe_dispatch_uses_its_own_template_and_the_selected_scope() -> void:
	## #878: until this test nothing set `cli_scope_status_template`, so the
	## probe gate in _dispatch_check_status_with_cli_path_details was unreachable
	## from the suite — a full run spawned `mcp get` zero times — and two
	## mutations survived it:
	##   1. client_configurator.gd passing DEFAULT_CLIENT_SCOPE to the probe
	##      instead of the live setting;
	##   2. _cli_strategy.gd probing with `cli_status_args` instead of
	##      `cli_scope_status_template`.
	## Asserting on rendered templates does NOT catch either — the mutations
	## change which template the probe *passes* and which scope it *compares*,
	## neither of which a direct format_args() call observes. Both are verified
	## dead by mutating those two lines and watching this test fail.
	var es := EditorInterface.get_editor_settings()
	if es == null:
		skip("EditorSettings unavailable in test environment")
		return
	var argv_log := _scratch_dir.path_join("probe_argv.log")
	_remove_if_exists(argv_log)
	var matching_user_probe := _PROBE_USER.replace("Args: --flag", "Args:")
	var cli := _write_fake_probe_cli(matching_user_probe, argv_log)
	var client := _make_scope_cli_client(_scratch_dir.path_join("probe_route.json"))
	var launch := {"ok": true, "command": _PROBE_TARGET, "args": []}

	## The fake CLI prints a USER-scope entry. Under a `project` selection that
	## must read as mismatch — mutation 1 (expected scope hardcoded to the
	## default) would call this the ordinary green path.
	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, "project")
	var at_project := McpClientConfigurator._dispatch_check_status_with_cli_path_details(
		client, "", cli, {}, launch
	)
	assert_eq(at_project.get("status"), McpClient.Status.CONFIGURED_MISMATCH,
		"a user-scope entry under a project selection must read as mismatch")
	assert_contains(str(at_project.get("error_msg", "")), "user scope, not project")
	assert_eq(at_project.get("resolved_scope"), "user",
		"the mismatch verdict must carry the resolved scope as data, not only prose (#879)")

	## The spawned argv must come from cli_scope_status_template (`mcp get`),
	## not cli_status_args (`mcp list`) — mutation 2.
	var logged := _read_text(argv_log)
	assert_contains(logged, "get")
	assert_contains(logged, "godot-ai")
	assert_false(logged.contains("list"),
		"probe must render cli_scope_status_template, got argv: %s" % logged)

	## A different selection moves only the expected side of the comparison,
	## proving the live setting is threaded through rather than a constant.
	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, "local")
	var at_local := McpClientConfigurator._dispatch_check_status_with_cli_path_details(
		client, "", cli, {}, launch
	)
	assert_eq(at_local.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	assert_contains(str(at_local.get("error_msg", "")), "user scope, not local")

	## And the green path through the same subprocess: swap the canned output to
	## a project-scope entry and re-probe at project scope.
	var matching_project_probe := _PROBE_PROJECT.replace("Args: --p", "Args:")
	_write_text(_scratch_dir.path_join("probe_stdout.txt"), matching_project_probe)
	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, "project")
	var matching := McpClientConfigurator._dispatch_check_status_with_cli_path_details(
		client, "", cli, {}, launch
	)
	assert_eq(matching.get("status"), McpClient.Status.CONFIGURED,
		"a project-scope entry under a project selection is the ordinary green path")
	_restore_client_scope()
	_remove_if_exists(argv_log)


func test_home_prefix_is_replaced_only_for_the_home_folder() -> void:
	var win := func(path: String) -> String:
		return McpPathTemplate._replace_home_prefix(path, "C:\\Users\\Ann Lee", "USERPROFILE", true)
	assert_eq(win.call("C:/Users/Ann Lee/.local/bin/uvx.exe"), "${USERPROFILE}/.local/bin/uvx.exe")
	assert_eq(win.call("c:\\users\\ann lee\\uvx.exe"), "${USERPROFILE}\\uvx.exe",
		"Windows paths match in any case and with either slash")
	assert_eq(win.call("C:/Users/Ann Leeds/uvx.exe"), "C:/Users/Ann Leeds/uvx.exe",
		"another account that shares the prefix is not this home folder")
	assert_eq(win.call("--isolated"), "--isolated")
	assert_eq(McpPathTemplate._replace_home_prefix("/home/ann/bin/uvx", "/home/ann/", "HOME", false),
		"${HOME}/bin/uvx")
	assert_eq(McpPathTemplate._replace_home_prefix("/Home/ann/uvx", "/home/ann", "HOME", false),
		"/Home/ann/uvx", "case matters outside Windows")
	for unusable in ["", "/"]:
		assert_eq(McpPathTemplate._replace_home_prefix("/usr/bin/uvx", unusable, "HOME", false),
			"/usr/bin/uvx")


func test_project_scope_entry_names_the_home_folder_by_variable() -> void:
	## .mcp.json is committed, so a full path there publishes the account name
	## and breaks the entry for everyone else who opens the project.
	var es := EditorInterface.get_editor_settings()
	var var_name := "USERPROFILE" if OS.get_name() == "Windows" else "HOME"
	var home := OS.get_environment(var_name).replace("\\", "/")
	if es == null or home.is_empty():
		skip("EditorSettings or the home variable is unavailable in test environment")
		return
	var client := McpClientRegistry.get_by_id("claude_code")
	var launch := {
		"ok": true, "command": home + "/bin/launcher", "args": [home + "/.local/bin/uvx", "--isolated"],
	}
	var reference := "${%s}" % var_name

	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, "project")
	var registered := McpCliStrategy.register_args(client, "godot-ai", "", launch)
	var manual := McpManualCommand.build(client, "godot-ai", "", "", launch)
	var unsupported := McpCliStrategy.registered_launch(
		_make_scope_cli_client(_scratch_dir.path_join("no_env.json")), launch
	)
	var argv_log := _scratch_dir.path_join("home_reference_argv.log")
	var probe := func(scope: String, root: String, flag: String) -> Dictionary:
		var cli := _write_fake_probe_cli(
			"godot-ai:\n  Scope: %s config\n  Type: stdio\n" % scope
			+ "  Command: %s/bin/launcher\n  Args: %s/.local/bin/uvx %s\n" % [root, root, flag],
			argv_log
		)
		return McpClientConfigurator._dispatch_check_status_with_cli_path_details(
			client, "", cli, {}, launch
		)
	var shared_probe: Dictionary = probe.call("Project", reference, "--isolated")
	var full_probe: Dictionary = probe.call("Project", home, "--isolated")
	var drifted_probe: Dictionary = probe.call("Project", reference, "--changed")
	var wrong_scope_probe: Dictionary = probe.call("Local", reference, "--isolated")
	_remove_if_exists(argv_log)
	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, "user")
	var private := McpCliStrategy.registered_launch(client, launch)
	_restore_client_scope()

	assert_eq(registered, [
		"mcp", "add", "--scope", "project", "godot-ai", "--",
		reference + "/bin/launcher", reference + "/.local/bin/uvx", "--isolated",
	])
	assert_contains(manual, reference + "/.local/bin/uvx")
	assert_false(manual.contains(home), "the manual command must match what Configure runs")
	assert_eq(unsupported, launch, "a client that does not expand variables keeps full paths")
	assert_eq(private, launch, "a private entry keeps full paths")
	assert_eq(shared_probe.get("status"), McpClient.Status.CONFIGURED)
	assert_eq(full_probe.get("status"), McpClient.Status.CONFIGURED,
		"an entry from an older version still launches")
	assert_eq(drifted_probe.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	assert_eq(wrong_scope_probe.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	assert_contains(str(wrong_scope_probe.get("error_msg", "")), "local scope, not project")


## Real `claude mcp get godot-ai` output, captured from claude 2.1.241 in an
## isolated CLAUDE_CONFIG_DIR. Recorded verbatim so the parser is tested
## against what the CLI actually prints rather than an idealised shape.
const _PROBE_USER := """godot-ai:
  Scope: User config (available in all your projects)
  Status: ✘ Failed to connect
  Issue: -32000: MCP error -32000: Connection closed
  Type: stdio
  Command: C:/Program Files/Git/usr/bin/true
  Args: --flag
  Environment:
"""

const _PROBE_PROJECT := """godot-ai:
  Scope: Project config (shared via .mcp.json)
  Status: ⏸ Pending approval (run `claude` to approve)
  Type: stdio
  Command: C:/Program Files/Git/usr/bin/true
  Args: --p
  Environment:
"""

const _PROBE_LOCAL := """godot-ai:
  Scope: Local config (private to you in this project)
  Status: ✘ Failed to connect
  Type: stdio
  Command: C:/Program Files/Git/usr/bin/true
  Args: --l
  Environment:
"""

const _PROBE_TARGET := "C:/Program Files/Git/usr/bin/true"


func test_scope_probe_parses_real_cli_scope_labels() -> void:
	## The parser matches the first word after "Scope:", so the parenthetical
	## blurb can be reworded by a future CLI release without breaking us.
	assert_eq(McpCliStrategy._scope_from_probe_output(_PROBE_USER), "user")
	assert_eq(McpCliStrategy._scope_from_probe_output(_PROBE_PROJECT), "project")
	assert_eq(McpCliStrategy._scope_from_probe_output(_PROBE_LOCAL), "local")
	assert_eq(McpCliStrategy._scope_from_probe_output("no scope line here"), "",
		"an unrecognisable probe must report empty, not guess a scope")


func test_scope_probe_verdict_flags_entry_resolved_from_another_scope() -> void:
	## The bug this exists to catch: `mcp list` prints a leftover user-scope
	## entry with our exact command, so a name+target scan calls an EMPTY
	## project scope CONFIGURED — a green dot over the "loaded in every
	## workspace" state the setting exists to end. Verified against claude
	## 2.1.241, where the user entry does win the resolve.
	var wrong_scope := McpCliStrategy._scope_probe_verdict(
		0, _PROBE_USER, "project", _PROBE_TARGET
	)
	assert_eq(wrong_scope.get("status"), McpClient.Status.CONFIGURED_MISMATCH,
		"an entry resolved from user scope is not a configured project scope")
	assert_contains(str(wrong_scope.get("error_msg", "")), "user",
		"the row message should name the scope that actually resolved")

	## Same output, matching selection — this is the ordinary green path.
	assert_eq(
		McpCliStrategy._scope_probe_verdict(0, _PROBE_USER, "user", _PROBE_TARGET).get("status"),
		McpClient.Status.CONFIGURED,
	)
	assert_eq(
		McpCliStrategy._scope_probe_verdict(0, _PROBE_PROJECT, "project", _PROBE_TARGET).get("status"),
		McpClient.Status.CONFIGURED,
	)
	assert_eq(
		McpCliStrategy._scope_probe_verdict(0, _PROBE_LOCAL, "local", _PROBE_TARGET).get("status"),
		McpClient.Status.CONFIGURED,
	)


func test_scope_probe_verdict_absent_entry_and_drift() -> void:
	## `claude mcp get` exits 1 with "No MCP server named ..." when absent.
	assert_eq(
		McpCliStrategy._scope_probe_verdict(1, "No MCP server named \"godot-ai\".", "project", _PROBE_TARGET).get("status"),
		McpClient.Status.NOT_CONFIGURED,
	)
	## Right scope, wrong launcher — still drift, same as the JSON path.
	var drifted := McpCliStrategy._scope_probe_verdict(
		0, _PROBE_PROJECT, "project", "/somewhere/else/uvx"
	)
	assert_eq(drifted.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	## #879 regression guard: a launcher drift sends the user to the wrong file
	## just as readily as a scope drift does. The `Scope:` label is right there
	## in the probe output, so the verdict must carry it — without it
	## `_post_state_path_hint` falls back to `resolved_config_path()` and names
	## ~/.claude.json for an entry that actually lives in .mcp.json.
	assert_eq(drifted.get("resolved_scope"), "project",
		"a target drift must still report the scope the entry resolved from")

	## ...but only when the label actually parsed. A drift with no readable
	## scope must not fabricate one; the hint degrades to the historical path.
	var drift_no_label := McpCliStrategy._scope_probe_verdict(
		0, "godot-ai:\n  Command: /somewhere/else/uvx\n", "project", _PROBE_TARGET
	)
	assert_eq(drift_no_label.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	assert_false(drift_no_label.has("resolved_scope"),
		"an unparseable Scope line must not invent a scope for the path hint")
	## A future CLI that stops printing a Scope line must degrade to the
	## target check, not invent a red dot on a working install.
	var no_label := "godot-ai:\n  Command: %s\n" % _PROBE_TARGET
	assert_eq(
		McpCliStrategy._scope_probe_verdict(0, no_label, "project", _PROBE_TARGET).get("status"),
		McpClient.Status.CONFIGURED,
		"an unparseable Scope line degrades to the target check",
	)


func test_scope_probe_verdict_requires_exact_type_command_and_version_pinned_args() -> void:
	var old_pin := """godot-ai:
  Scope: Project config (shared via .mcp.json)
  Type: stdio
  Command: /opt/homebrew/bin/uvx
  Args: --from godot-ai==3.2.4 godot-ai attach --port 8000 --ws-port 9500
"""
	var expected_args: Array[String] = [
		"--from", "godot-ai==4.0.0", "godot-ai", "attach",
		"--port", "8000", "--ws-port", "9500",
	]
	var drifted := McpCliStrategy._scope_probe_verdict(
		0, old_pin, "project", "/opt/homebrew/bin/uvx", expected_args, "stdio"
	)
	assert_eq(drifted.get("status"), McpClient.Status.CONFIGURED_MISMATCH,
		"the same uvx path with an old godot-ai pin must enter M6 repin")
	var current := old_pin.replace("godot-ai==3.2.4", "godot-ai==4.0.0")
	assert_eq(
		McpCliStrategy._scope_probe_verdict(
			0, current, "project", "/opt/homebrew/bin/uvx", expected_args, "stdio"
		).get("status"),
		McpClient.Status.CONFIGURED,
	)
	var wrong_type := current.replace("Type: stdio", "Type: http")
	assert_eq(
		McpCliStrategy._scope_probe_verdict(
			0, wrong_type, "project", "/opt/homebrew/bin/uvx", expected_args, "stdio"
		).get("status"),
		McpClient.Status.CONFIGURED_MISMATCH,
	)


func test_json_fallback_configure_notes_the_scope_it_could_not_honour() -> void:
	## #872 + #463: with no CLI on PATH, Configure falls back to writing the
	## config file directly — and that file is the USER-scope one whatever the
	## setting says. The write is real and works, so it stays `ok`; the caveat
	## rides in the message rather than in the status, because
	## _verify_post_state converts any non-CONFIGURED status after a successful
	## write into an error (see test_verify_post_state_treats_drift_as_failure_
	## after_configure) and a correct write must not report as a failure.
	var es := EditorInterface.get_editor_settings()
	if es == null:
		skip("EditorSettings unavailable in test environment")
		return
	var path := _scratch_dir.path_join("fallback_scope_note.json")
	_remove_if_exists(path)
	var client := _make_scope_cli_client(path)
	var launch := {"ok": true, "command": "uvx", "args": ["godot-ai", "attach"]}

	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, "project")
	var noted := McpClientConfigurator._dispatch_configure(client, "", launch)
	assert_eq(noted.get("status"), "ok", "the fallback write really did land — it is not a failure")
	var msg := str(noted.get("message", ""))
	assert_contains(msg, "project", "the message must name the scope that was asked for")
	assert_contains(msg, "user", "...and the scope it actually wrote")

	## The status still reads CONFIGURED, so Configure does not end in the
	## "configure ok but verification reads Not configured" false error.
	var status := McpClientConfigurator._dispatch_check_status_with_cli_path_details(
		client, "", "", {}, launch
	)
	assert_eq(status.get("status"), McpClient.Status.CONFIGURED,
		"a fallback-written entry must verify clean, or configure reports success as failure")

	## At the default scope there is nothing to warn about — no note.
	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, McpSettings.DEFAULT_CLIENT_SCOPE)
	var plain := McpClientConfigurator._dispatch_configure(client, "", launch)
	assert_eq(plain.get("status"), "ok")
	assert_false(str(plain.get("message", "")).contains("wrote user scope"),
		"no scope caveat when the selected scope is the one the fallback writes")
	_restore_client_scope()
	_remove_if_exists(path)


func test_claude_code_declares_scope_aware_status_probe() -> void:
	## `mcp list` cannot say which scope resolved, so a `{scope}` descriptor
	## needs the richer probe. Same single subprocess — see #238/#239 for why
	## adding a second CLI spawn per status check would not be acceptable.
	var client := McpClientRegistry.get_by_id("claude_code")
	assert_true(client != null, "claude_code must be registered")
	var probe := client.cli_scope_status_template
	assert_false(probe.is_empty(), "scope-token client must declare a scope probe")
	assert_true(probe.has("get"), "the probe must be `mcp get`, which prints the Scope line")
	assert_true(probe.has("{name}"), "probe must target our server by name")
	var args := McpCliStrategy.format_args(probe, "godot-ai", "")
	assert_true(args.has("godot-ai"), "{name} must substitute")
	assert_false(args.has("{name}"), "no token may reach the CLI unsubstituted")


func test_claude_code_manual_command_shows_json_fallback() -> void:
	# The CLI form is still the primary hint, but a user without the `claude`
	# binary (VS Code extension) needs the ~/.claude.json edit too (#463).
	var cmd := McpClientConfigurator.manual_command("claude_code")
	assert_contains(cmd, "claude mcp add", "manual command should still show the CLI form")
	assert_contains(cmd, ".claude.json", "manual command should also show the JSON fallback path")
	assert_contains(cmd, " -- ", "CLI form must carry the argv separator")
	assert_contains(cmd, "\"type\": \"stdio\"", "JSON fallback should show the stdio entry shape")
	assert_false(cmd.contains("Advanced fallback"))
	assert_false(cmd.contains("\"type\": \"http\""))


func test_claude_code_manual_command_renders_pre_cleanup_sweep() -> void:
	## #877: Configure's first act is the all-scope `mcp remove` sweep, and its
	## `--scope project` pass edits the .mcp.json in the CLI's cwd. The manual
	## text has to show those removes, in the order Configure runs them —
	## otherwise the snippet the user is told to run is not what the button runs
	## and the sweep's side effect stays invisible.
	var cmd := McpClientConfigurator.manual_command("claude_code")
	for scope in McpSettings.CLIENT_SCOPES:
		assert_contains(cmd, "mcp remove --scope %s godot-ai" % scope)
	var remove_pos := cmd.find("mcp remove")
	var add_pos := cmd.find("mcp add")
	assert_true(add_pos >= 0 and remove_pos >= 0 and remove_pos < add_pos,
		"the sweep must precede the register line, as Configure runs them")
	## One shell label for the whole block, so it stays a single copy-paste.
	assert_eq(cmd.count("Run in PowerShell:") + cmd.count("Run in a POSIX shell:"), 1,
		"removes and register belong under one label, not one label each")
	## The cwd hazard cannot be read off the commands themselves.
	assert_contains(cmd, "launched from",
		"the manual text must say the project remove targets the editor's cwd")


func test_manual_cli_shell_renderers_preserve_literal_argv() -> void:
	var powershell_parts: Array[String] = [
		"tool", "hello world", "C:\\Users\\Agent Name\\pythonw.exe",
		'say "hello"', "it's", "$HOME", "`literal`", "@splat", "a,b", "",
	]
	assert_eq(
		McpManualCommand._format_shell_command(powershell_parts, McpManualCommand.SHELL_POWERSHELL),
		"Run in PowerShell:\ntool 'hello world' 'C:\\Users\\Agent Name\\pythonw.exe' 'say \"hello\"' 'it''s' '$HOME' '`literal`' '@splat' 'a,b' ''",
	)
	var posix_parts: Array[String] = powershell_parts.duplicate()
	assert_eq(
		McpManualCommand._format_shell_command(posix_parts, McpManualCommand.SHELL_POSIX),
		"Run in a POSIX shell:\ntool 'hello world' 'C:\\Users\\Agent Name\\pythonw.exe' 'say \"hello\"' 'it'\"'\"'s' '$HOME' '`literal`' '@splat' 'a,b' ''",
	)


func test_cli_fallback_dispatch_writes_json_when_binary_missing() -> void:
	var path := _scratch_dir.path_join("cli_fallback.json")
	_remove_if_exists(path)
	# Pre-seed an unrelated server that must survive the fallback write.
	var seed := {"mcpServers": {"someone-else": {"url": "http://other/"}}}
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(JSON.stringify(seed))
	f.close()

	var client := _make_cli_json_fallback_client(path)
	# The bogus cli_names never resolve, so dispatch must take the JSON fallback.
	var result := McpClientConfigurator._dispatch_configure(client, "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "ok", "fallback configure should succeed: %s" % result.get("message", ""))

	var status := McpClientConfigurator._dispatch_check_status_with_cli_path_details(client, "http://127.0.0.1:8000/mcp", "")
	assert_eq(status.get("status"), McpClient.Status.CONFIGURED, "fallback-configured entry should read CONFIGURED")

	# The written entry carries type:http + url, and the other server survives.
	var read_file := FileAccess.open(path, FileAccess.READ)
	var json := JSON.new()
	assert_eq(json.parse(read_file.get_as_text()), OK)
	read_file.close()
	var servers: Dictionary = json.data["mcpServers"]
	assert_true(servers.has("someone-else"), "unrelated server entry must be preserved")
	var entry: Dictionary = servers["godot-ai"]
	assert_eq(entry.get("type"), "http", "fallback entry should pin type:http")
	assert_eq(entry.get("url"), "http://127.0.0.1:8000/mcp")

	# Remove also goes through the fallback so the entry stays removable.
	var removed := McpClientConfigurator._dispatch_remove(client)
	assert_eq(removed.get("status"), "ok")
	var after := McpClientConfigurator._dispatch_check_status_with_cli_path_details(client, "http://127.0.0.1:8000/mcp", "")
	assert_eq(after.get("status"), McpClient.Status.NOT_CONFIGURED, "removed fallback entry should read NOT_CONFIGURED")


func test_json_strategy_preserves_other_servers() -> void:
	var path := _scratch_dir.path_join("preserve.json")
	# Pre-seed the file with another server entry that must survive.
	var seed := {"mcpServers": {"someone-else": {"url": "http://other/"}}}
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(JSON.stringify(seed))
	f.close()

	var client := _make_test_json_client(path)
	var result := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "ok")

	var content_file := FileAccess.open(path, FileAccess.READ)
	var content := content_file.get_as_text()
	content_file.close()
	var parsed = JSON.parse_string(content)
	assert_true(parsed.has("mcpServers"))
	assert_true(parsed["mcpServers"].has("someone-else"), "Existing entry was wiped")
	assert_true(parsed["mcpServers"].has("godot-ai"), "Our entry not added")


func test_json_strategy_preserves_integer_fields() -> void:
	## Godot parses every JSON number as a float; a naive round-trip re-emits the
	## user's integer fields (ports, counts) as "8080.0", which strict consumers
	## reject and which churns numbers across the user's other entries. The
	## strategy must re-narrow integral numbers so ints stay ints. (#528 / TC-2)
	var path := _scratch_dir.path_join("ints.json")
	var seed := {
		"mcpServers": {"someone-else": {"url": "http://other/", "port": 8080, "retries": 3}},
		"numStartups": 47,
		"weights": [1, 2, 3],
	}
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(JSON.stringify(seed))
	f.close()

	var client := _make_test_json_client(path)
	var result := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "ok")

	var content_file := FileAccess.open(path, FileAccess.READ)
	var content := content_file.get_as_text()
	content_file.close()
	# Integers must survive as integers — not be floatified to "8080.0".
	assert_true(content.contains('"port": 8080'), "port int must be present")
	assert_false(content.contains('"port": 8080.0'), "port must not become 8080.0")
	assert_false(content.contains('"retries": 3.0'), "retries must not be floatified")
	assert_false(content.contains('"numStartups": 47.0'), "top-level int must not be floatified")
	# Check each element regardless of trailing comma/newline so a floatified
	# last element ("3.0" with no comma) is also caught.
	for floatified in ["1.0", "2.0", "3.0"]:
		assert_false(content.contains(floatified), "array int must not be floatified (%s)" % floatified)
	# Still valid JSON, other entry preserved, our entry added.
	var parsed = JSON.parse_string(content)
	assert_true(parsed["mcpServers"].has("someone-else"))
	assert_true(parsed["mcpServers"].has("godot-ai"))


func test_json_strategy_refuses_to_overwrite_unparseable_file() -> void:
	## Regression: if the config file exists but we can't parse it (trailing
	## comma, stray comment, truncated write), `configure()` used to silently
	## fall back to `{}` and write only the godot-ai entry — wiping every
	## other MCP the user had configured. Now it must refuse and surface an
	## error so the user can inspect and recover.
	var path := _scratch_dir.path_join("unparseable.json")
	var bogus := "{\n  \"mcpServers\": {\n    \"someone-else\": {\"url\": \"http://other/\"},  // trailing comment\n  }\n"
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(bogus)
	f.close()

	var client := _make_test_json_client(path)
	var result := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "error", "Configure must error on unparseable JSON, not silently overwrite")
	var msg: String = result.get("message", "")
	assert_true(msg.find("Refusing to overwrite") >= 0, "Error message should flag refusal: %s" % msg)

	# File on disk must be byte-for-byte what the user wrote. Anything else
	# is data loss.
	var check_file := FileAccess.open(path, FileAccess.READ)
	var preserved := check_file.get_as_text()
	check_file.close()
	assert_eq(preserved, bogus, "Unparseable config file must not be mutated")


func test_json_strategy_refuses_to_overwrite_non_object_root() -> void:
	## JSON that parses fine but whose root isn't an object (a bare array, a
	## string, a number) also can't be safely merged into. Refuse rather
	## than overwriting.
	var path := _scratch_dir.path_join("non_object_root.json")
	var bogus := "[\"some\", \"array\"]"
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(bogus)
	f.close()

	var client := _make_test_json_client(path)
	var result := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "error")

	var check_file := FileAccess.open(path, FileAccess.READ)
	assert_eq(check_file.get_as_text(), bogus, "Non-object-root config must not be mutated")
	check_file.close()


func test_json_strategy_tolerates_utf8_bom() -> void:
	## JSON saved with a UTF-8 BOM (common from Windows editors) parses as
	## invalid under Godot's JSON.parse. Under the old strategy that meant a
	## silent fall-through to `{}` and a wipe on the next write. The strategy
	## must strip the BOM and preserve existing entries.
	var path := _scratch_dir.path_join("bom.json")
	var seed := {"mcpServers": {"someone-else": {"url": "http://other/"}}}
	var body := "﻿" + JSON.stringify(seed)
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(body)
	f.close()

	var client := _make_test_json_client(path)
	var result := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "ok", "BOM-prefixed JSON should parse after strip")

	var check_file := FileAccess.open(path, FileAccess.READ)
	var parsed = JSON.parse_string(check_file.get_as_text())
	check_file.close()
	assert_true(parsed is Dictionary and parsed.has("mcpServers"))
	assert_true(parsed["mcpServers"].has("someone-else"), "Existing entry wiped after BOM parse recovery")
	assert_true(parsed["mcpServers"].has("godot-ai"), "godot-ai entry not added")


func test_json_strategy_remove_preserves_utf8_bom() -> void:
	## Godot's UTF-8 decoder eats a leading EF BB BF, so a `get_as_text()` read
	## dropped the BOM from `original_text` and Remove spliced-and-wrote a
	## BOM-less file — a byte mutation outside the entry we were asked to
	## touch, which is exactly what the byte-survival contract forbids.
	## Asserted on raw bytes: decoding the result would hide the loss.
	var path := _scratch_dir.path_join("bom_remove.json")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_buffer(PackedByteArray([0xEF, 0xBB, 0xBF]))
	f.store_string(
		"{\n\t\"mcpServers\": {\n\t\t\"godot-ai\": {\"url\": \"http://x\"},\n"
		+ "\t\t\"other\": {\"url\": \"http://y\"}\n\t}\n}\n"
	)
	f.close()

	var client := _make_test_json_client(path)
	var removed := McpJsonStrategy.remove(client, "godot-ai")

	var check := FileAccess.open(path, FileAccess.READ)
	var after := check.get_buffer(check.get_length())
	check.close()
	_remove_if_exists(path)

	assert_eq(removed.get("status"), "ok", str(removed.get("message", "")))
	assert_true(
		after.size() >= 3 and after[0] == 0xEF and after[1] == 0xBB and after[2] == 0xBF,
		"BOM must survive Remove; got first bytes %s" % [Array(after.slice(0, 4))],
	)
	var text := after.get_string_from_utf8()
	assert_false(text.contains("godot-ai"), "the entry must still be removed")
	assert_true(text.contains("other"), "unrelated entries must survive")


func test_json_strategy_remove_preserves_utf8_bom_before_leading_newline() -> void:
	## Windows editors commonly write BOM + newline before the root object. The
	## splice must skip the BOM before the whitespace walk, or the root `{` is
	## never consumed and Remove reports ok while leaving the entry in place.
	var path := _scratch_dir.path_join("bom_newline_remove.json")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_buffer(PackedByteArray([0xEF, 0xBB, 0xBF]))
	f.store_string(
		"\n{\n\t\"mcpServers\": {\n\t\t\"godot-ai\": {\"url\": \"http://x\"},\n"
		+ "\t\t\"other\": {\"url\": \"http://y\"}\n\t}\n}\n"
	)
	f.close()

	var client := _make_test_json_client(path)
	var removed := McpJsonStrategy.remove(client, "godot-ai")

	var check := FileAccess.open(path, FileAccess.READ)
	var after := check.get_buffer(check.get_length())
	check.close()
	_remove_if_exists(path)

	assert_eq(removed.get("status"), "ok", str(removed.get("message", "")))
	assert_true(
		after.size() >= 4 and after[0] == 0xEF and after[1] == 0xBB and after[2] == 0xBF and after[3] == 0x0A,
		"BOM and the leading newline must survive; got first bytes %s" % [Array(after.slice(0, 4))],
	)
	var text := after.get_string_from_utf8()
	assert_false(text.contains("godot-ai"), "the entry must be removed even behind BOM + newline")
	assert_true(text.contains("other"), "unrelated entries must survive")


func test_json_strategy_status_reads_bom_prefixed_file() -> void:
	## The BOM now reaches `original_text`, which makes the parse-copy strip
	## load-bearing rather than dead code: JSON.parse rejects a leading U+FEFF.
	var path := _scratch_dir.path_join("bom_status.json")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_buffer(PackedByteArray([0xEF, 0xBB, 0xBF]))
	f.store_string("{\"mcpServers\": {\"godot-ai\": {\"url\": \"http://x\"}}}")
	f.close()

	var client := _make_test_json_client(path)
	var details := McpJsonStrategy.check_status_details(client, "godot-ai", "http://x")
	_remove_if_exists(path)

	assert_eq(
		details.get("status"),
		McpClient.Status.CONFIGURED,
		"a BOM must not read as a broken file: %s" % String(details.get("error_msg", "")),
	)


func test_json_strategy_treats_bom_only_file_as_empty() -> void:
	## A BOM-only file is empty, not broken — emptiness is measured on the body
	## so Configure still seeds it instead of refusing with a parse error.
	var path := _scratch_dir.path_join("bom_only.json")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_buffer(PackedByteArray([0xEF, 0xBB, 0xBF]))
	f.close()

	var client := _make_test_json_client(path)
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://x")
	_remove_if_exists(path)

	assert_eq(configured.get("status"), "ok", str(configured.get("message", "")))


func test_json_strategy_remove_refuses_unparseable_file() -> void:
	## remove() has the same wipe-risk as configure() — it also round-trips
	## through _read_or_init and writes back. Must refuse on bad input.
	var path := _scratch_dir.path_join("remove_unparseable.json")
	var bogus := "{not-valid-json"
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(bogus)
	f.close()

	var client := _make_test_json_client(path)
	var result := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(result.get("status"), "error")

	var check_file := FileAccess.open(path, FileAccess.READ)
	assert_eq(check_file.get_as_text(), bogus, "Unparseable config must not be mutated on remove")
	check_file.close()


func test_json_strategy_distinguishes_missing_entry_from_url_drift() -> void:
	## Three statuses, three causes — dock surfaces them as muted dot,
	## green dot, amber dot respectively. Conflating "never configured"
	## with "URL out of date" loses the drift signal.
	var path := _scratch_dir.path_join("drift.json")
	_remove_if_exists(path)
	var client := _make_test_json_client(path)

	# 1. No file at all → NOT_CONFIGURED.
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp"),
		McpClient.Status.NOT_CONFIGURED,
	)

	# 2. Configure at port 8000 → CONFIGURED at the matching URL.
	McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp"),
		McpClient.Status.CONFIGURED,
	)

	# 3. Same file, but the active URL has shifted (user changed http_port).
	#    Entry still exists under the same name — drift, not absence.
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://127.0.0.1:9000/mcp"),
		McpClient.Status.CONFIGURED_MISMATCH,
	)

	# 4. Entry under a *different* name leaves our slot empty → NOT_CONFIGURED.
	var seed := {"mcpServers": {"someone-else": {"url": "http://127.0.0.1:8000/mcp"}}}
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(JSON.stringify(seed))
	f.close()
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp"),
		McpClient.Status.NOT_CONFIGURED,
	)


func test_json_strategy_drift_with_bridge_entry() -> void:
	## Command clients (Claude Desktop "flat") run through a different verify path in
	## `_json_strategy.verify_entry` than the default url-field comparison. Drift must still
	## surface as CONFIGURED_MISMATCH, not NOT_CONFIGURED — dock contract is the same.
	var path := _scratch_dir.path_join("verify_drift.json")
	_remove_if_exists(path)
	var client := McpClient.new()
	client.id = "verify_test"
	client.display_name = "Verify Test"
	client.config_type = "json"
	client.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	client.server_key_path = PackedStringArray(["mcpServers"])
	client.command_shape = McpClient.CommandShape.FLAT
	var launch := {"ok": true, "command": "C:/Tools/godot-ai.exe", "args": ["attach", "--port", "8000"]}

	McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	var drifted_launch := launch.duplicate(true)
	drifted_launch["args"] = ["attach", "--port", "9000"]
	assert_eq(
		McpJsonStrategy.check_status(client, "godot-ai", "http://127.0.0.1:9000/mcp", drifted_launch),
		McpClient.Status.CONFIGURED_MISMATCH,
	)


func test_json_strategy_supports_nested_key_path() -> void:
	var path := _scratch_dir.path_join("nested.json")
	_remove_if_exists(path)
	var client := McpClient.new()
	client.id = "nested_test"
	client.display_name = "Nested Test"
	client.config_type = "json"
	client.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	# Mirror OpenCode's `mcp.<name>` shape.
	client.server_key_path = PackedStringArray(["mcp"])
	client.entry_extra_fields = {"type": "remote"}

	var result := McpJsonStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "ok")
	var status := McpJsonStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(status, McpClient.Status.CONFIGURED)


# ----- TOML strategy round-trip -----

func test_toml_strategy_round_trip() -> void:
	var path := _scratch_dir.path_join("config.toml")
	_remove_if_exists(path)
	var client := _make_test_toml_client(path)

	var result := McpTomlStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "ok")

	var status := McpTomlStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(status, McpClient.Status.CONFIGURED)

	var removed := McpTomlStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "ok")
	assert_eq(McpTomlStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp"), McpClient.Status.NOT_CONFIGURED)


func test_toml_strategy_distinguishes_missing_section_from_url_drift() -> void:
	## Same three-state contract as the JSON strategy, in TOML shape.
	## Section header present + url mismatch → CONFIGURED_MISMATCH.
	## No matching header → NOT_CONFIGURED.
	var path := _scratch_dir.path_join("drift.toml")
	_remove_if_exists(path)
	var client := _make_test_toml_client(path)

	assert_eq(
		McpTomlStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp"),
		McpClient.Status.NOT_CONFIGURED,
	)

	McpTomlStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(
		McpTomlStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp"),
		McpClient.Status.CONFIGURED,
	)

	# Drift: section still present (we never re-configured) but the active
	# server URL has shifted underneath it.
	assert_eq(
		McpTomlStrategy.check_status(client, "godot-ai", "http://127.0.0.1:9000/mcp"),
		McpClient.Status.CONFIGURED_MISMATCH,
	)

	# A disabled section is CONFIGURED, not drift (#711): `enabled` is
	# user-mutable state under the JSON strategy's entry_initial_fields
	# contract — the verifier ignores those keys, and reconfigure preserves
	# them — so flagging the user's own toggle amber would nag forever and
	# wedge configure's post-verify against the preserved value.
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string("[mcp_servers.\"godot-ai\"]\nurl = \"http://127.0.0.1:8000/mcp\"\nenabled = false\n")
	f.close()
	assert_eq(
		McpTomlStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp"),
		McpClient.Status.CONFIGURED,
	)


func test_toml_reconfigure_preserves_user_mutable_state() -> void:
	## #711: the TOML mirror of the JSON initial-vs-pinned split. On
	## reconfigure of an existing section: {url}-bearing template lines are
	## pinned (repointed), placeholder-less template lines (`enabled`) keep
	## the user's value, and unknown user keys + comments survive verbatim.
	var path := _scratch_dir.path_join("reconfigure_preserve.toml")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(
		"[mcp_servers.\"godot-ai\"]\n"
		+ "url = \"http://127.0.0.1:9999/mcp\"\n"
		+ "enabled = false\n"
		+ "# user note: keep disabled until launch\n"
		+ "startup_timeout_ms = 20000\n"
	)
	f.close()

	var client := _make_test_toml_client(path)
	var result := McpTomlStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "ok")

	var content_file := FileAccess.open(path, FileAccess.READ)
	var content := content_file.get_as_text()
	content_file.close()
	_remove_if_exists(path)
	assert_contains(content, "url = \"http://127.0.0.1:8000/mcp\"", "pinned url line must repoint")
	assert_false(content.contains("9999"), "old url must not survive the repoint")
	assert_contains(content, "enabled = false", "user's enabled toggle must survive reconfigure")
	assert_false(content.contains("enabled = true"), "template initial must not duplicate the preserved key")
	assert_contains(content, "# user note: keep disabled until launch", "user comments must survive")
	assert_contains(content, "startup_timeout_ms = 20000", "unknown user keys must survive")


func test_toml_fresh_configure_writes_template_initials() -> void:
	## Fresh section: no user state to preserve — the template body lands
	## verbatim, including the `enabled = true` initial.
	var path := _scratch_dir.path_join("fresh_initials.toml")
	_remove_if_exists(path)
	var client := _make_test_toml_client(path)
	var result := McpTomlStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "ok")
	var content_file := FileAccess.open(path, FileAccess.READ)
	var content := content_file.get_as_text()
	content_file.close()
	_remove_if_exists(path)
	assert_contains(content, "enabled = true")
	assert_contains(content, "url = \"http://127.0.0.1:8000/mcp\"")


func test_json_unparseable_config_reports_error_status() -> void:
	## #711: an existing-but-broken config file is Status.ERROR carrying the
	## parse error — NOT_CONFIGURED would invite a Configure click the write
	## path then refuses.
	var path := _scratch_dir.path_join("broken_config.json")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string("{ this is not json")
	f.close()
	var client := _make_test_json_client(path)
	var details := McpJsonStrategy.check_status_details(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	_remove_if_exists(path)
	assert_eq(details.get("status"), McpClient.Status.ERROR)
	assert_contains(String(details.get("error_msg", "")), "parse error", "error_msg must carry the parse diagnostic")


func test_status_details_shape_for_missing_config() -> void:
	## Both strategies return the {status, error_msg} shape the dock's
	## refresh worker consumes — absent file is NOT_CONFIGURED with no error.
	var missing := _scratch_dir.path_join("never_written.toml")
	_remove_if_exists(missing)
	var toml_details := McpTomlStrategy.check_status_details(
		_make_test_toml_client(missing), "godot-ai", "http://127.0.0.1:8000/mcp"
	)
	assert_eq(toml_details.get("status"), McpClient.Status.NOT_CONFIGURED)
	assert_eq(toml_details.get("error_msg"), "")
	var missing_json := _scratch_dir.path_join("never_written.json")
	_remove_if_exists(missing_json)
	var json_details := McpJsonStrategy.check_status_details(
		_make_test_json_client(missing_json), "godot-ai", "http://127.0.0.1:8000/mcp"
	)
	assert_eq(json_details.get("status"), McpClient.Status.NOT_CONFIGURED)
	assert_eq(json_details.get("error_msg"), "")


func test_toml_strategy_preserves_other_sections() -> void:
	var path := _scratch_dir.path_join("preserve.toml")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string("[other_section]\nkey = \"value\"\n")
	f.close()

	var client := _make_test_toml_client(path)
	var result := McpTomlStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "ok")

	var content_file := FileAccess.open(path, FileAccess.READ)
	var content := content_file.get_as_text()
	content_file.close()
	assert_contains(content, "[other_section]")
	assert_contains(content, "[mcp_servers.\"godot-ai\"]")


func test_toml_strategy_remove_tolerates_inline_comment_on_next_header() -> void:
	## TOML allows a trailing comment after the closing `]` of a section
	## header (e.g. `[other] # note`). The pre-fix section-end check
	## required `ends_with("]")` and would walk past such a header, so
	## remove() would clobber unrelated sections that came after the
	## one being removed. _is_any_section_header now finds the `]` and
	## permits whitespace/`#` after it.
	var path := _scratch_dir.path_join("remove_inline_comment.toml")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(
		"[mcp_servers.\"godot-ai\"]\n" +
		"url = \"http://127.0.0.1:8000/mcp\"\n" +
		"enabled = true\n" +
		"\n" +
		"[other_section] # user's hand-written comment\n" +
		"key = \"value\"\n"
	)
	f.close()

	var client := _make_test_toml_client(path)
	var removed := McpTomlStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "ok")

	var after_remove_file := FileAccess.open(path, FileAccess.READ)
	var after_remove := after_remove_file.get_as_text()
	after_remove_file.close()

	assert_eq(after_remove.count("[mcp_servers.\"godot-ai\"]"), 0,
		"godot-ai section must be removed:\n%s" % after_remove)
	assert_contains(after_remove, "[other_section]")
	assert_contains(after_remove, "key = \"value\"")


func test_toml_strategy_detects_bare_key_section_no_duplicate_on_reconfigure() -> void:
	## Regression for the codex duplicate-key bug. TOML accepts bare keys
	## [A-Za-z0-9_-]+ unquoted, so a hand-written or older-plugin
	## [mcp_servers.godot-ai] section refers to the same logical key as
	## the quoted [mcp_servers."godot-ai"] we emit. Reconfigure must
	## update the bare-key section in place — appending a duplicate
	## quoted section makes the file fail to parse.
	var path := _scratch_dir.path_join("bare_key_codex.toml")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(
		"[mcp_servers.godot-ai]\n" +
		"url = \"http://127.0.0.1:7000/mcp\"\n" +
		"enabled = true\n" +
		"\n" +
		"[mcp_servers.godot-ai.tools.session_list]\n" +
		"approval_mode = \"approve\"\n"
	)
	f.close()

	var client := _make_test_toml_client(path)

	## check_status must recognise the bare-key form (was reporting
	## NOT_CONFIGURED, masking that an entry already existed).
	assert_eq(
		McpTomlStrategy.check_status(client, "godot-ai", "http://127.0.0.1:8000/mcp"),
		McpClient.Status.CONFIGURED_MISMATCH,
		"bare-key section must be detected by check_status"
	)

	## configure must update the bare-key section in place. After the
	## write there must be exactly one godot-ai section header (counting
	## both bare and quoted forms) — anything else is the duplicate that
	## breaks the user's TOML parser.
	var result := McpTomlStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "ok")

	var content := FileAccess.open(path, FileAccess.READ).get_as_text()
	var bare_count := content.count("[mcp_servers.godot-ai]\n")
	var quoted_count := content.count("[mcp_servers.\"godot-ai\"]\n")
	assert_eq(bare_count + quoted_count, 1,
		"exactly one godot-ai section must exist after reconfigure (bare=%d quoted=%d):\n%s" % [bare_count, quoted_count, content])

	## The user's nested subtable customisation must survive — the
	## strategy only owns the matched section, not its children.
	assert_contains(content, "[mcp_servers.godot-ai.tools.session_list]")
	assert_contains(content, "approval_mode = \"approve\"")

	## remove must clean the bare-key form (was a silent no-op) AND the
	## subtables under the namespace. Leaving subtables behind would
	## keep mcp_servers.godot-ai implicitly defined, so a later
	## configure rewriting [mcp_servers."godot-ai"] produces a
	## duplicate-key TOML error — the same shape the original bug took.
	var removed := McpTomlStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "ok")
	var after_remove := FileAccess.open(path, FileAccess.READ).get_as_text()
	assert_eq(after_remove.count("[mcp_servers.godot-ai]\n"), 0,
		"remove must clean the bare-key parent section:\n%s" % after_remove)
	assert_eq(after_remove.count("[mcp_servers.\"godot-ai\"]\n"), 0,
		"remove must clean the quoted-key parent section:\n%s" % after_remove)
	assert_eq(after_remove.count("[mcp_servers.godot-ai.tools.session_list]"), 0,
		"remove must clean subtables in the namespace:\n%s" % after_remove)
	assert_eq(after_remove.count("approval_mode"), 0,
		"subtable bodies must be removed too:\n%s" % after_remove)

	## Round-trip: configure-after-remove must produce a clean,
	## parseable file with exactly one godot-ai section.
	var reconfigure := McpTomlStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(reconfigure.get("status"), "ok")
	var final_content := FileAccess.open(path, FileAccess.READ).get_as_text()
	var final_bare := final_content.count("[mcp_servers.godot-ai]\n")
	var final_quoted := final_content.count("[mcp_servers.\"godot-ai\"]\n")
	assert_eq(final_bare + final_quoted, 1,
		"configure-after-remove must produce exactly one godot-ai section (bare=%d quoted=%d):\n%s" % [final_bare, final_quoted, final_content])


# ----- configure/remove verify-after-write (#201) -----
#
# A strategy returning `status: ok` is necessary but not sufficient — a write
# can land on a file the user's installed client doesn't actually read (path
# resolution mismatch), or a remove can be a silent no-op when the entry was
# stored under an unexpected key. The facade re-reads live state after every
# successful write so the dock surfaces a real error instead of a green dot
# the user can't act on.

func test_verify_post_state_passes_through_strategy_error() -> void:
	## A strategy-level error must not be transmuted into a verification
	## error — the original message is more actionable. Same client doesn't
	## even need to be touched on the verify side.
	var client := _make_test_json_client(_scratch_dir.path_join("verify_passthrough.json"))
	var err_result := {"status": "error", "message": "original strategy failure"}
	var got: Dictionary = McpClientConfigurator._verify_post_state(
		client, err_result, McpClient.Status.CONFIGURED, _verify_test_url(), "configure",
	)
	assert_eq(got, err_result, "Verify must not rewrite strategy errors")


func test_verify_post_state_returns_ok_when_actual_matches_expected() -> void:
	var path := _scratch_dir.path_join("verify_match.json")
	_remove_if_exists(path)
	var client := _make_test_json_client(path)
	var url := _verify_test_url()
	# Establish CONFIGURED state on disk so the verify read sees what the
	# strategy claims it wrote.
	McpJsonStrategy.configure(client, McpClientConfigurator.SERVER_NAME, url)
	var ok_result := {"status": "ok", "message": "wrote"}
	var got: Dictionary = McpClientConfigurator._verify_post_state(
		client, ok_result, McpClient.Status.CONFIGURED, url, "configure",
	)
	assert_eq(got, ok_result, "Verify must pass through ok results when state matches")


func test_verify_post_state_errors_when_configure_did_not_land() -> void:
	## The classic #201 shape: strategy reports ok but the entry isn't on
	## disk after the fact (e.g. the strategy wrote to a stale temp file, or
	## the read-back path resolves elsewhere). Surface a loud error with the
	## resolved config path so the user can self-diagnose instead of staring
	## at a green dot in the dock.
	var path := _scratch_dir.path_join("verify_missing.json")
	_remove_if_exists(path)
	var client := _make_test_json_client(path)
	# File doesn't exist → check_status returns NOT_CONFIGURED → verify
	# rejects the spurious "ok".
	var ok_result := {"status": "ok", "message": "claims to have written"}
	var got: Dictionary = McpClientConfigurator._verify_post_state(
		client, ok_result, McpClient.Status.CONFIGURED, _verify_test_url(), "configure",
	)
	assert_eq(got.get("status"), "error")
	var msg: String = got.get("message", "")
	assert_contains(msg, "not_configured", "Error must name the actual status: %s" % msg)
	assert_contains(msg, "configured", "Error must name the expected status: %s" % msg)
	assert_contains(msg, path, "Error must include the resolved config path: %s" % msg)


func test_post_state_path_hint_follows_resolved_scope() -> void:
	## #879: after a cross-scope mismatch the surviving entry is NOT in the file
	## `path_template` resolves to. Telling the user to inspect ~/.claude.json
	## for a project-scope survivor sends them somewhere with nothing to find.
	## The probe supplies `resolved_scope`; this pins the hint chosen from it
	## (the plumbing that produces it is pinned by
	## test_scope_probe_dispatch_uses_its_own_template_and_the_selected_scope).
	var client := McpClientRegistry.get_by_id("claude_code")
	assert_true(client != null, "claude_code must be registered")
	var project_hint := McpClientConfigurator._post_state_path_hint(client, "project")
	assert_contains(project_hint, ".mcp.json")
	assert_false(project_hint.contains(".claude.json"),
		"a project-scope survivor must not point at the user-scope file: %s" % project_hint)
	var local_hint := McpClientConfigurator._post_state_path_hint(client, "local")
	assert_contains(local_hint, ".claude.json",
		"local scope lives in a per-project block of the user-scope file")
	## Which block, though: `local` is keyed by the CLI's working directory, the
	## same cwd distinction the project branch spells out. "this project's
	## block" sends a user who launched the editor from elsewhere to a key that
	## does not exist while the entry sits under the launch directory.
	assert_contains(local_hint, "launched from",
		"the local hint must name the launch directory, not this project")

	## Every other branch guards an unresolvable path; this one used to render
	## " ... in  and remove ..." with a hole where the path belongs. Uses a
	## scratch descriptor rather than clearing `path_template` on the registered
	## claude_code, which the registry hands out by reference (#878).
	var unresolvable := _make_scope_cli_client(_scratch_dir.path_join("hint_no_path.json"))
	unresolvable.path_template = {}
	assert_eq(McpClientConfigurator._post_state_path_hint(unresolvable, "local"), "",
		"an unresolvable path yields no hint rather than a sentence with a hole")

	var default_hint := McpClientConfigurator._post_state_path_hint(client, "")
	assert_contains(default_hint, client.resolved_config_path(),
		"no probe scope keeps the historical resolved-path hint")


func test_configure_sweep_note_names_every_cleared_scope() -> void:
	## #877: the manual-command panel listing the pre-cleanup removes is only
	## shown when Configure FAILS, which left the success path — the one where
	## the sweep actually deleted `godot-ai` from a .mcp.json that may belong to
	## an unrelated repository — with no disclosure at all. The row note is that
	## disclosure, so it must name the same scopes the sweep actually walks.
	var client := McpClientRegistry.get_by_id("claude_code")
	assert_true(client != null, "claude_code must be registered")
	var note := McpClientConfigurator.configure_sweep_note("claude_code")
	assert_contains(note, "godot-ai", "the note must name the key Configure deletes")
	assert_contains(note, "attempted to clear",
		"configure() discards every remove result, so the note must not claim the scopes were cleared")
	for scope in McpCliStrategy.cleanup_scopes(client):
		assert_contains(note, String(scope),
			"the note must name every scope Configure clears, including %s" % scope)

	## Only `{scope}` CLI descriptors sweep beyond the entry they rewrite. A
	## single implicit pass removes exactly what the register puts back, so
	## everything else stays silent — the same rule `_sweep_caveat` applies.
	for id in McpClientConfigurator.client_ids():
		var other := McpClientRegistry.get_by_id(id)
		if other != null and other.config_type != "cli":
			assert_eq(McpClientConfigurator.configure_sweep_note(id), "",
				"%s is not a CLI client and must not claim a scope sweep" % id)

	assert_eq(McpClientConfigurator.configure_sweep_note("no_such_client_xyz"), "",
		"an unknown id yields no note rather than an error string")


func test_verify_post_state_errors_when_remove_left_entry_behind() -> void:
	## Symmetric case: remove returns ok but the entry still parses on
	## read-back. Most realistic in TOML clients with multiple aliases or
	## JSON files where the user maintains a custom server_name we don't
	## know about — but the contract is the same: never lie to the dock.
	var path := _scratch_dir.path_join("verify_leftover.json")
	_remove_if_exists(path)
	var client := _make_test_json_client(path)
	var url := _verify_test_url()
	# Real configure so the entry is actually present.
	McpJsonStrategy.configure(client, McpClientConfigurator.SERVER_NAME, url)
	var ok_result := {"status": "ok", "message": "claims removed"}
	var got: Dictionary = McpClientConfigurator._verify_post_state(
		client, ok_result, McpClient.Status.NOT_CONFIGURED, url, "remove",
	)
	assert_eq(got.get("status"), "error")
	var msg: String = got.get("message", "")
	assert_contains(msg, "configured", "Error must name the actual status: %s" % msg)
	assert_contains(msg, "not_configured", "Error must name the expected status: %s" % msg)
	assert_contains(msg, path, "Error must include the resolved config path: %s" % msg)


func test_verify_post_state_treats_drift_as_failure_after_configure() -> void:
	## CONFIGURED_MISMATCH is "entry present but URL is wrong" — for a
	## just-completed configure that wrote `http_url()`, drift means the
	## write didn't actually update the URL. Treat as a verification
	## failure so the dock can't show a green dot for stale state.
	var path := _scratch_dir.path_join("verify_drift_after_configure.json")
	_remove_if_exists(path)
	var client := _make_test_json_client(path)
	# Pre-seed an entry with a stale URL.
	var seed := {"mcpServers": {McpClientConfigurator.SERVER_NAME: {"url": "http://stale/"}}}
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(JSON.stringify(seed))
	f.close()
	var ok_result := {"status": "ok", "message": "wrote — but didn't"}
	var got: Dictionary = McpClientConfigurator._verify_post_state(
		client, ok_result, McpClient.Status.CONFIGURED, _verify_test_url(), "configure",
	)
	assert_eq(got.get("status"), "error")
	assert_contains(got.get("message", ""), "configured_mismatch")


## Pinned URL for verify tests so a port flip in EditorSettings between
## suite_setup and the assertion can't drift us from match to mismatch.
func _verify_test_url() -> String:
	return "http://127.0.0.1:%d/mcp" % McpClientConfigurator.DEFAULT_HTTP_PORT


# ----- atomic write -----

func test_atomic_write_replaces_existing_content() -> void:
	var path := _scratch_dir.path_join("atomic.txt")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string("old content")
	f.close()

	assert_true(McpAtomicWrite.write(path, "new content"))
	var read_file := FileAccess.open(path, FileAccess.READ)
	var got := read_file.get_as_text()
	read_file.close()
	assert_eq(got, "new content")


func test_atomic_write_creates_parent_dir() -> void:
	var path := _scratch_dir.path_join("nested/dir/file.txt")
	assert_true(McpAtomicWrite.write(path, "hello"))
	assert_true(FileAccess.file_exists(path))


func test_atomic_write_snapshots_prior_file_to_backup() -> void:
	## Issue #297 finding #10: on a failed swap the only escape route from
	## data loss is a `.backup` snapshot taken BEFORE we touch the target.
	## Pin that the snapshot is created and contains the prior bytes (not
	## the new bytes — a backup of the new file is useless for rollback).
	var path := _scratch_dir.path_join("backed_up.txt")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string("prior content")
	f.close()

	assert_true(McpAtomicWrite.write(path, "new content"))

	var backup_path := path + ".backup"
	assert_true(FileAccess.file_exists(backup_path), "backup snapshot should be created")
	var bf := FileAccess.open(backup_path, FileAccess.READ)
	var backup_text := bf.get_as_text()
	bf.close()
	assert_eq(backup_text, "prior content", "backup must contain the prior file's content")
	# Cleanup so suite_teardown doesn't trip over leftover .backup files.
	DirAccess.remove_absolute(backup_path)


func test_atomic_write_cleans_up_tmp_on_success() -> void:
	var path := _scratch_dir.path_join("cleaned.txt")
	assert_true(McpAtomicWrite.write(path, "hello"))
	assert_false(
		FileAccess.file_exists(path + ".tmp"),
		".tmp must not linger after a successful write",
	)


func test_atomic_write_written_size_matches_detects_match() -> void:
	## Direct unit test of the primitive the rename-commit gate (#687) relies
	## on: an intact write must report a match.
	var path := _scratch_dir.path_join("size_match_ok.txt")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string("hello world")
	f.close()
	assert_true(McpAtomicWrite._written_size_matches(path, "hello world"))


func test_atomic_write_written_size_matches_detects_truncation() -> void:
	## Simulates the disk-full failure mode #687 guards against: the on-disk
	## file is shorter than what was supposed to be written (a truncated
	## store_string). `_written_size_matches` must catch the mismatch so the
	## rename-commit gate added to `write()` can refuse to commit it.
	var path := _scratch_dir.path_join("size_match_truncated.txt")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string("hello")  # on-disk bytes shorter than the intended content
	f.close()
	assert_false(McpAtomicWrite._written_size_matches(path, "hello world"))


func test_atomic_write_written_size_matches_missing_file() -> void:
	var missing := _scratch_dir.path_join("does_not_exist.txt")
	assert_false(McpAtomicWrite._written_size_matches(missing, "anything"))


func test_atomic_write_preserves_destination_when_swap_fails() -> void:
	## Direct simulation of a Windows AV / lock failure is not portable, but
	## the on-disk invariant for #297 finding #10 is testable: when the
	## final swap can't complete, nothing under the destination path is
	## destroyed. The previous remove-then-rename fallback would clobber
	## the target unconditionally before retrying. We force both
	## rename_absolute and copy_absolute to reject the swap by pointing at
	## a non-empty directory destination, which fails on every supported
	## platform.
	var collision := _scratch_dir.path_join("collision_dir")
	DirAccess.make_dir_recursive_absolute(collision)
	var sentinel := collision.path_join("must_survive.txt")
	var sf := FileAccess.open(sentinel, FileAccess.WRITE)
	sf.store_string("survived")
	sf.close()

	var ok := McpAtomicWrite.write(collision, "would_clobber")

	assert_false(ok, "atomic write to a non-empty directory destination should fail")
	assert_true(
		FileAccess.file_exists(sentinel),
		"destination contents must survive a failed atomic write — issue #297 finding #10",
	)
	var sf_read := FileAccess.open(sentinel, FileAccess.READ)
	var still := sf_read.get_as_text()
	sf_read.close()
	assert_eq(still, "survived", "sentinel content unchanged after failed swap")
	assert_false(
		FileAccess.file_exists(collision + ".tmp"),
		".tmp must be cleaned up even on failure",
	)
	# Cleanup — nested dir is outside suite_teardown's flat-files cleanup.
	DirAccess.remove_absolute(sentinel)
	DirAccess.remove_absolute(collision)


func test_atomic_write_preserves_existing_file_when_swap_fails() -> void:
	## Companion to the directory-collision test: confirm that when a
	## regular existing file is the destination and the swap fails, the
	## rollback-from-backup path leaves the original bytes intact. We
	## simulate the failure by manually mid-flighting the state — pre-stage
	## a `.backup` snapshot, then overwrite the path with garbage to mimic
	## a partial copy that landed before failure was detected, and finally
	## invoke the public restore via the same `.backup`-based rollback the
	## production path uses on the failed-copy branch. The contract under
	## test is: regardless of how we got into the half-written state,
	## restoring from `.backup` must yield the original content.
	var path := _scratch_dir.path_join("config_to_recover.txt")
	var orig := "ORIGINAL_CONTENT"
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(orig)
	f.close()

	# Snapshot the original the same way McpAtomicWrite would.
	var backup_path := path + ".backup"
	assert_eq(DirAccess.copy_absolute(path, backup_path), OK, "backup snapshot must succeed")

	# Simulate a partial copy that clobbered the target.
	var clobber := FileAccess.open(path, FileAccess.WRITE)
	clobber.store_string("HALF_WRITTEN_GARB")
	clobber.close()

	# The production failure path restores via remove + copy from backup.
	# Mirror that here so a regression that drops the restore step is caught.
	DirAccess.remove_absolute(path)
	assert_eq(
		DirAccess.copy_absolute(backup_path, path), OK, "restore-from-backup must succeed"
	)

	var rf := FileAccess.open(path, FileAccess.READ)
	var got := rf.get_as_text()
	rf.close()
	assert_eq(got, orig, "original bytes must be recovered from .backup")
	# Cleanup
	DirAccess.remove_absolute(backup_path)


# ----- cross-owner mutation authority -----

func test_global_mutation_claim_allows_one_cross_owner_worker() -> void:
	## Cursor and Grok are file-backed clients, but their user-global configs can
	## be mutated from different projects/installations. Two independent workers
	## must therefore contend on the same OS-config claim, not merely on one
	## ClientJobOwner instance. This test never touches either client config.
	if ClientMutationLock.is_locked():
		skip("a real client mutation safety claim already exists")
		return
	var cursor_worker := Thread.new()
	var grok_worker := Thread.new()
	var cursor_start := cursor_worker.start(func() -> Dictionary:
		return ClientMutationLock.acquire("cursor", "configure")
	)
	var grok_start := grok_worker.start(func() -> Dictionary:
		return ClientMutationLock.acquire("grok", "remove")
	)
	var cursor_claim: Dictionary = (
		cursor_worker.wait_to_finish() if cursor_start == OK else {}
	)
	var grok_claim: Dictionary = (
		grok_worker.wait_to_finish() if grok_start == OK else {}
	)
	var claims: Array[Dictionary] = [cursor_claim, grok_claim]
	var winners: Array[Dictionary] = []
	for claim in claims:
		if bool(claim.get("ok", false)):
			winners.append(claim)
	var releases := 0
	## Clean up before assertions so even a broken exclusivity result does not
	## intentionally leave test-created durable state behind.
	for claim in winners:
		if ClientMutationLock.release(claim):
			releases += 1
	assert_eq(cursor_start, OK, "Cursor mutation worker must start")
	assert_eq(grok_start, OK, "Grok mutation worker must start")
	assert_eq(winners.size(), 1, "exactly one cross-owner mutation claim may win")
	assert_eq(releases, 1, "the exact winning claim must release cleanly")
	assert_false(ClientMutationLock.is_locked(), "the test claim must not leak")


func test_mutation_lock_follows_the_host_config_home_in_a_flatpak_editor() -> void:
	## A Flatpak editor that shares the home directory writes the host's client
	## configs, the same files an editor outside the sandbox writes. Its own OS
	## config directory is per-app, so a lock rooted there would serialize it
	## against other Flatpak editors only.
	var home := _fresh_scratch("flatpak_lock_home")
	var own_config := home.path_join(".var/app/org.godotengine.Godot/config")
	DirAccess.make_dir_recursive_absolute(own_config)
	DirAccess.make_dir_recursive_absolute(home.path_join(".config"))
	var saved := _enter_environment({
		"HOME": home, "XDG_CONFIG_HOME": own_config, "HOST_XDG_CONFIG_HOME": "",
	})
	var os_default := OS.get_config_dir().path_join("godot-ai/client_mutation.lock")
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;host;"))
	var shared := ClientMutationLock.lock_path()
	var claim := ClientMutationLock.acquire("cursor", "configure")
	var held := DirAccess.dir_exists_absolute(shared)
	var released := ClientMutationLock.release(claim)
	OS.set_environment("HOST_XDG_CONFIG_HOME", "/host/config")
	var host_named := ClientMutationLock.lock_path()
	McpPathTemplate._set_flatpak_info_for_test(_flatpak_info("xdg-run/speech-dispatcher;"))
	var without_home := ClientMutationLock.lock_path()
	McpPathTemplate._set_flatpak_info_for_test("")
	var outside := ClientMutationLock.lock_path()
	_leave_environment(saved)

	assert_eq(shared, home.path_join(".config/godot-ai/client_mutation.lock"))
	assert_true(bool(claim.get("ok", false)), "the claim must be taken in the host's directory")
	assert_true(held, "the lock directory must exist while the claim is held")
	assert_true(released, "the exact claim must release cleanly")
	assert_false(DirAccess.dir_exists_absolute(shared), "the test claim must not leak")
	assert_false(DirAccess.dir_exists_absolute(own_config.path_join("godot-ai")),
		"nothing may be created in the per-app directory")
	assert_eq(host_named, "/host/config/godot-ai/client_mutation.lock")
	assert_eq(without_home, os_default,
		"a sandbox that keeps its home to itself keeps its own lock")
	assert_eq(outside, os_default, "outside Flatpak the OS config directory is the shared one")
	_remove_dir_recursive(home)


# ----- atomic write: concurrency + symlink targets (#534) -----

## List leftover files in _scratch_dir whose name starts with `prefix` — used
## to prove no temp staging file (fixed or PID-suffixed) lingers after a write.
func _leftover_tmp_files(prefix: String) -> Array[String]:
	var out: Array[String] = []
	for f in DirAccess.get_files_at(_scratch_dir):
		if f.begins_with(prefix):
			out.append(f)
	return out


func test_atomic_write_leaves_no_stale_tmp_of_any_name() -> void:
	## #534: the temp name is now PID-suffixed. Whatever the exact name, no
	## staging file starting with "<file>.tmp" may survive a successful write.
	var path := _scratch_dir.path_join("pid_tmp.txt")
	assert_true(McpAtomicWrite.write(path, "hello"))
	var leftovers := _leftover_tmp_files("pid_tmp.txt.tmp")
	assert_eq(leftovers.size(), 0, "no .tmp staging file may linger: %s" % str(leftovers))


func test_atomic_write_leaves_no_stale_tmp_after_failed_write() -> void:
	## #534 review follow-up: the PID-suffixed staging file must also be
	## cleaned up when the write FAILS (destination is a directory, so the
	## rename and the copy fallback both reject) — otherwise a regression
	## could accumulate ".tmp.<pid>" files invisibly.
	var dir_dest := _scratch_dir.path_join("tmp_fail_dir.txt")
	DirAccess.make_dir_recursive_absolute(dir_dest)
	assert_false(
		McpAtomicWrite.write(dir_dest, "content"),
		"writing over a directory must fail",
	)
	var leftovers := _leftover_tmp_files("tmp_fail_dir.txt.tmp")
	assert_eq(leftovers.size(), 0, "no .tmp staging file may linger after a failed write: %s" % str(leftovers))


func test_atomic_write_refuses_a_non_absolute_destination() -> void:
	## A relative destination resolves against the EDITOR's working directory,
	## so the staging file is created inside the Godot project and left there
	## when the rename to the mangled destination fails. The empty path is the
	## live repro: `_write_transaction`'s own failure test passes `""`, and each
	## run of it used to drop an mkstemp-named file into `tests/godot/`.
	var project_root := ProjectSettings.globalize_path("res://")
	var before := _project_root_entries(project_root)

	assert_false(McpAtomicWrite.write("", "cannot-write"),
		"an empty destination must be refused, not staged relative to the editor")
	assert_false(McpAtomicWrite.write("relative/config.json", "cannot-write"),
		"a relative destination must be refused")

	assert_eq(_project_root_entries(project_root), before,
		"a refused write must leave nothing behind in the project directory")


func test_atomic_write_does_not_use_fixed_tmp_name() -> void:
	## #534: two editors clicking Configure at once must not interleave bytes
	## on a shared "<path>.tmp". Prove the fixed name is no longer the staging
	## path by parking an unwritable obstacle (a directory) at it — the write
	## must still succeed because it stages elsewhere (PID-suffixed).
	var path := _scratch_dir.path_join("no_fixed_tmp.txt")
	var fixed_tmp := path + ".tmp"
	DirAccess.make_dir_recursive_absolute(fixed_tmp)

	assert_true(
		McpAtomicWrite.write(path, "content"),
		"write must succeed even when '<path>.tmp' is occupied — the staging name must be process-unique",
	)
	var rf := FileAccess.open(path, FileAccess.READ)
	var got := rf.get_as_text()
	rf.close()
	assert_eq(got, "content")
	# Cleanup — the obstacle dir is outside suite_teardown's flat-file sweep.
	DirAccess.remove_absolute(fixed_tmp)


func test_atomic_write_preserves_symlinked_target() -> void:
	## #534: stow/chezmoi users symlink their configs. A rename over the link
	## path would replace the LINK with a regular file, detaching the config
	## from the dotfile repo. The write must land through the link into the
	## real target, leaving the symlink intact.
	if OS.get_name() == "Windows":
		skip("creating POSIX symlinks is not portable on Windows")
		return
	var target := _scratch_dir.path_join("symlink_real_target.json")
	var link := _scratch_dir.path_join("symlink_config.json")
	var tf := FileAccess.open(target, FileAccess.WRITE)
	tf.store_string("old")
	tf.close()
	DirAccess.remove_absolute(link)
	# Godot has no symlink-create API; shell out. Skip if ln isn't usable.
	var rc := OS.execute("ln", ["-s", target, link])
	var da := DirAccess.open(_scratch_dir)
	if rc != 0 or da == null or not da.is_link(link):
		skip("could not create a symlink on this platform")
		return

	assert_true(McpAtomicWrite.write(link, "new via link"))

	assert_true(da.is_link(link), "the symlink must survive the atomic write — issue #534")
	assert_true(
		ClientMutationLock._is_link(link),
		"the mutation lock's fail-closed link check must accept absolute child paths",
	)
	var rf := FileAccess.open(target, FileAccess.READ)
	var got := rf.get_as_text()
	rf.close()
	assert_eq(got, "new via link", "the new bytes must land in the symlink's real target")
	# Cleanup (the .backup lands next to the resolved target).
	DirAccess.remove_absolute(target + ".backup")
	DirAccess.remove_absolute(link)


# ----- atomic write: permission preservation (#297 finding TC-1) -----
#
# The Claude CLI creates ~/.claude.json as 0600 (it holds OAuth creds). A
# rewrite must preserve that mode rather than relaxing it to the umask default,
# and the .backup must not become a world-readable copy of a private file.
# These bits don't exist on Windows, so the suite skips there.

const _PERM_MASK := 0x1FF  # 0o777 — the rwx bits for owner/group/other


func _owner_only_mode() -> int:
	return FileAccess.UNIX_READ_OWNER | FileAccess.UNIX_WRITE_OWNER


func test_atomic_write_preserves_restrictive_mode_on_rewrite() -> void:
	if OS.get_name() == "Windows":
		skip("POSIX file permissions are unavailable on Windows")
		return
	var path := _scratch_dir.path_join("perm_preserve_0600.txt")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string("secret v1")
	f.close()
	var owner_only := _owner_only_mode()
	assert_eq(
		FileAccess.set_unix_permissions(path, owner_only), OK, "test setup: chmod 0600 must succeed"
	)

	assert_true(McpAtomicWrite.write(path, "secret v2"))

	assert_eq(
		FileAccess.get_unix_permissions(path) & _PERM_MASK,
		owner_only,
		"a rewrite must preserve the prior 0600 mode, not relax it to 0644",
	)
	DirAccess.remove_absolute(path + ".backup")


func test_atomic_write_backup_inherits_restrictive_mode() -> void:
	if OS.get_name() == "Windows":
		skip("POSIX file permissions are unavailable on Windows")
		return
	var path := _scratch_dir.path_join("perm_backup_0600.txt")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string("secret v1")
	f.close()
	var owner_only := _owner_only_mode()
	assert_eq(FileAccess.set_unix_permissions(path, owner_only), OK, "test setup: chmod 0600")

	assert_true(McpAtomicWrite.write(path, "secret v2"))

	var backup_path := path + ".backup"
	assert_true(FileAccess.file_exists(backup_path), "backup must exist")
	assert_eq(
		FileAccess.get_unix_permissions(backup_path) & _PERM_MASK,
		owner_only,
		"the .backup of a 0600 file must itself be 0600, not a world-readable copy",
	)
	DirAccess.remove_absolute(backup_path)


func test_atomic_write_new_file_defaults_to_owner_only() -> void:
	if OS.get_name() == "Windows":
		skip("POSIX file permissions are unavailable on Windows")
		return
	var path := _scratch_dir.path_join("perm_new_file.txt")
	# No prior file: nothing to preserve, so a fresh config defaults to 0600
	# regardless of the process umask.
	assert_false(FileAccess.file_exists(path), "test setup: target must not pre-exist")

	assert_true(McpAtomicWrite.write(path, "fresh token config"))

	assert_eq(
		FileAccess.get_unix_permissions(path) & _PERM_MASK,
		_owner_only_mode(),
		"a brand-new config must default to owner-only 0600",
	)


func test_atomic_write_restricts_empty_temp_before_payload_handle_opens() -> void:
	## Regression for the Godot 4.6 macOS warning wall seen during a 23-client
	## post-update repin. set_unix_permissions returns FAILED while a Godot
	## FileAccess owns the path, so the writer must close the empty create handle,
	## chmod the inode, and only then reopen it for payload bytes.
	if OS.get_name() == "Windows":
		skip("POSIX file permissions are unavailable on Windows")
		return
	var path := _scratch_dir.path_join("perm_restricted_before_payload.txt")
	var owner_only := _owner_only_mode()
	var payload_handle := McpAtomicWrite._open_restricted_temp(path, owner_only)

	assert_true(payload_handle != null, "restricted temp should reopen for payload writing")
	if payload_handle == null:
		return
	assert_eq(
		FileAccess.get_unix_permissions(path) & _PERM_MASK,
		owner_only,
		"temp inode must already be 0600 while the payload handle is open",
	)
	payload_handle.store_string("secret")
	payload_handle.close()


func test_atomic_write_preserves_relaxed_mode_on_rewrite() -> void:
	## We preserve the prior mode — we do NOT force 0600 on a file that was
	## already group/other-readable (e.g. a 0644 cursor config). This proves
	## the fix is "preserve", not "clamp everything to 0600".
	if OS.get_name() == "Windows":
		skip("POSIX file permissions are unavailable on Windows")
		return
	var path := _scratch_dir.path_join("perm_preserve_0644.txt")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string("public v1")
	f.close()
	var relaxed := (
		FileAccess.UNIX_READ_OWNER
		| FileAccess.UNIX_WRITE_OWNER
		| FileAccess.UNIX_READ_GROUP
		| FileAccess.UNIX_READ_OTHER
	)  # 0644
	assert_eq(FileAccess.set_unix_permissions(path, relaxed), OK, "test setup: chmod 0644")

	assert_true(McpAtomicWrite.write(path, "public v2"))

	assert_eq(
		FileAccess.get_unix_permissions(path) & _PERM_MASK,
		relaxed,
		"a 0644 file must stay 0644 — preserve the prior mode, don't clamp to 0600",
	)
	DirAccess.remove_absolute(path + ".backup")


# ----- handler -----

func test_handler_rejects_unknown_client() -> void:
	var result := _handler.configure_client({"client": "nonexistent_client_xyz"})
	assert_is_error(result)


func test_handler_status_requires_deferred_request_context() -> void:
	var result := _handler.check_client_status({})
	assert_is_error(result)
	assert_contains(str(result.get("error", {}).get("message", "")), "deferred request context")


func test_handler_mutations_require_deferred_request_context() -> void:
	var configured := _handler.configure_client({"client": "codex"})
	var removed := _handler.remove_client({"client": "codex"})
	for result in [configured, removed]:
		assert_is_error(result)
		assert_contains(
			str(result.get("error", {}).get("message", "")),
			"top-level deferred commands",
		)


func test_status_sweep_returns_array_of_clients() -> void:
	var statuses := {}
	for client_id in McpClientConfigurator.client_ids():
		statuses[client_id] = {
			"status": McpClient.Status.CONFIGURED,
			"installed": true,
			"error_msg": "",
		}
	var result := McpClientConfigurator.client_status_response(statuses)
	assert_has_key(result, "data")
	assert_has_key(result.data, "clients")
	var clients = result.data.clients
	assert_true(clients is Array)
	assert_gt(clients.size(), 10)
	# Each entry must include id / display_name / status / installed.
	# `status` is one of the four documented strings; agents pattern-match
	# against this set, so a fifth value being silently introduced would
	# break them. The handler's `match` only emits these four.
	var allowed_statuses := ["configured", "not_configured", "configured_mismatch", "error"]
	for entry in clients:
		assert_has_key(entry, "id")
		assert_has_key(entry, "display_name")
		assert_has_key(entry, "status")
		assert_has_key(entry, "installed")
		assert_contains(allowed_statuses, entry.status, "Unexpected status: %s" % entry.status)


func test_status_sweep_entry_surfaces_actionable_error_only_when_present() -> void:
	var with_error := McpClientConfigurator._client_status_sweep_entry(
		"cursor",
		{"status": McpClient.Status.ERROR, "error_msg": "two package roots matched"},
		true,
	)
	assert_eq(with_error.get("status"), "error")
	assert_eq(with_error.get("error"), "two package roots matched")
	var without_error := McpClientConfigurator._client_status_sweep_entry(
		"cursor", {"status": McpClient.Status.CONFIGURED, "error_msg": ""}, true
	)
	assert_false(without_error.has("error"), "healthy rows must not gain an empty error field")


func test_handler_delegates_status_to_the_client_job_owner() -> void:
	var owner := _StatusOwner.new()
	var handler := ClientHandler.new(owner)
	var result := handler.check_client_status({"_request_id": "status-1"})
	assert_eq(result, McpDispatcher.DEFERRED_RESPONSE)
	assert_eq(owner.requests, ["status-1"])
	owner.accept = false
	assert_is_error(handler.check_client_status({"_request_id": "status-2"}))


func test_handler_delegates_mutations_to_the_client_job_owner() -> void:
	var owner := _ActionOwner.new()
	var handler := ClientHandler.new(owner)
	var configured := handler.configure_client({"client": "codex", "_request_id": "action-1"})
	assert_true(bool(configured.get("_deferred", false)))
	assert_eq(int(configured.get("_deferred_timeout_ms", 0)), 80000)
	assert_eq(
		owner.requests[0],
		{"request_id": "action-1", "client_id": "codex", "action": "configure"},
	)
	var removed := handler.remove_client({"client": "codex", "_request_id": "action-2"})
	assert_true(bool(removed.get("_deferred", false)))
	assert_eq(owner.requests[1].get("action"), "remove")
	owner.accept = false
	assert_is_error(
		handler.configure_client({"client": "codex", "_request_id": "action-3"}),
		"INTERNAL_ERROR",
		"busy/unavailable mutation owners must fail closed",
	)


# ----- entry-builder shape sanity for shipped clients -----
#
# #838: every JSON client is command-shape now; the URL form survives only as
# the manual-instruction fallback, so its per-client key shape is pinned via
# `build_url_entry` and the command entry via `build_entry` + launch.

func test_cursor_attach_entry_and_url_fallback() -> void:
	var c := McpClientRegistry.get_by_id("cursor")
	assert_eq(c.command_shape, McpClient.CommandShape.FLAT)
	var launch := _test_attach_launch()
	var entry := McpJsonStrategy.build_entry(c, "http://unused", {"url": "http://old", "type": "http"}, launch)
	assert_eq(entry.get("command"), launch.get("command"))
	assert_eq(entry.get("args"), launch.get("args"))
	assert_eq(entry.get("type"), "stdio", "pin repins a stray legacy type value")
	assert_false(entry.has("url"), "legacy url must not survive migration")
	assert_true(McpJsonStrategy.verify_entry(c, entry, "http://unused", launch))
	var fallback := McpJsonStrategy.build_url_entry(c, "http://x")
	assert_eq(fallback.get("url", ""), "http://x")


func test_antigravity_attach_entry_and_serverUrl_fallback() -> void:
	var c := McpClientRegistry.get_by_id("antigravity")
	assert_eq(c.command_shape, McpClient.CommandShape.FLAT)
	var launch := _test_attach_launch()
	var entry := McpJsonStrategy.build_entry(c, "http://unused", {"serverUrl": "http://old"}, launch)
	assert_eq(entry.get("command"), launch.get("command"))
	assert_false(entry.has("serverUrl"), "legacy serverUrl must not survive next to a command")
	assert_false(entry.has("type"), "Antigravity documents no type field — never write one")
	assert_eq(entry.get("disabled", true), false, "disabled seeds on fresh entries")
	assert_true(McpJsonStrategy.verify_entry(c, entry, "http://unused", launch))
	var fallback := McpJsonStrategy.build_url_entry(c, "http://x")
	assert_eq(fallback.get("serverUrl", ""), "http://x")
	assert_eq(fallback.get("disabled", true), false)


func test_gemini_cli_attach_entry_removes_both_url_forms() -> void:
	var c := McpClientRegistry.get_by_id("gemini_cli")
	assert_eq(c.command_shape, McpClient.CommandShape.FLAT)
	var launch := _test_attach_launch()
	## Gemini's config is one-of command|url|httpUrl — a leftover of EITHER
	## URL key next to command violates the one-of and must be scrubbed.
	var entry := McpJsonStrategy.build_entry(
		c, "http://unused", {"httpUrl": "http://old", "url": "http://sse-old"}, launch
	)
	assert_eq(entry.get("command"), launch.get("command"))
	assert_false(entry.has("httpUrl"))
	assert_false(entry.has("url"))
	assert_false(entry.has("type"), "gemini-cli has no type field")
	assert_true(McpJsonStrategy.verify_entry(c, entry, "http://unused", launch))
	var fallback := McpJsonStrategy.build_url_entry(c, "http://x")
	assert_eq(fallback.get("httpUrl", ""), "http://x")


func test_qwen_code_matches_gemini_attach_shape() -> void:
	var c := McpClientRegistry.get_by_id("qwen_code")
	assert_eq(c.command_shape, McpClient.CommandShape.FLAT)
	assert_true(c.command_legacy_keys.has("httpUrl"))
	assert_true(c.command_legacy_keys.has("url"))
	assert_true(c.command_user_fields.has("discoveryTimeoutMs"), "Qwen-only stdio discovery cap is user-owned")


func test_kimi_code_attach_entry_removes_transport_key() -> void:
	var c := McpClientRegistry.get_by_id("kimi_code")
	assert_eq(c.command_shape, McpClient.CommandShape.FLAT)
	assert_eq(c.config_home_env, "KIMI_CODE_HOME", "documented $KIMI_CODE_HOME relocation (#617 analogue)")
	assert_eq(c.config_home_env_subpath, "mcp.json")
	var launch := _test_attach_launch()
	## `transport` is only defined for SSE-with-url in Kimi's docs — the
	## legacy `transport: "http"` pin must not survive on a command entry.
	var entry := McpJsonStrategy.build_entry(
		c, "http://unused", {"url": "http://old", "transport": "http"}, launch
	)
	assert_false(entry.has("url"))
	assert_false(entry.has("transport"))
	assert_true(McpJsonStrategy.verify_entry(c, entry, "http://unused", launch))
	var lingering_transport := entry.duplicate(true)
	lingering_transport["transport"] = "http"
	assert_false(
		McpJsonStrategy.verify_entry(c, lingering_transport, "http://unused", launch),
		"a lingering transport key is migration drift",
	)


func test_windsurf_and_trae_and_kiro_attach_declarations() -> void:
	for probe in [
		["windsurf", "serverUrl"],
		["trae", "url"],
		["kiro", "url"],
	]:
		var c := McpClientRegistry.get_by_id(String(probe[0]))
		assert_eq(c.command_shape, McpClient.CommandShape.FLAT, "%s must be FLAT" % probe[0])
		assert_true(c.command_legacy_keys.has(String(probe[1])), "%s must scrub %s" % [probe[0], probe[1]])
		assert_true(c.command_transport_key.is_empty(), "%s documents no type field" % probe[0])


func test_claude_desktop_declares_flat_attach_shape() -> void:
	var client := McpClientRegistry.get_by_id("claude_desktop")
	assert_eq(client.command_shape, McpClient.CommandShape.FLAT)
	var windows_candidates: Array = client.config_path_candidates.get("windows", [])
	assert_eq(windows_candidates.size(), 3)
	assert_contains(
		str(windows_candidates[0]),
		"Claude-Data/Claude_*/claude_desktop_config.json",
		"the migrated Claude-Data location is the first Windows candidate (#1379)",
	)
	assert_contains(str(windows_candidates[1]), "Packages/Claude_*")
	assert_eq(
		str(windows_candidates[2]),
		"$APPDATA/Claude/claude_desktop_config.json",
		"the last candidate is the deterministic conventional roaming fallback",
	)
	assert_false(
		str(windows_candidates[0]).contains("pzs8sxrjxfjjc"),
		"the Store publisher hash must not be hardcoded",
	)
	assert_true(client.detect_paths.has("$LOCALAPPDATA/Claude-Data/Claude_*"))
	assert_true(client.detect_paths.has("$LOCALAPPDATA/Packages/Claude_*"))
	assert_true(client.command_legacy_keys.has("url"), "URL migration must remove the legacy key")
	assert_true(client.command_env_legacy_keys.has("UV_LINK_MODE"), "legacy bridge env pin must be removed")
	assert_true(client.command_user_fields.has("env"))
	assert_true(client.command_user_fields.has("disabled"))


func test_claude_desktop_flat_entry_round_trips() -> void:
	var client := McpClientRegistry.get_by_id("claude_desktop")
	var launch := _test_attach_launch()
	var entry := McpJsonStrategy.build_entry(client, "http://unused", null, launch)
	assert_eq(entry.get("command"), launch.get("command"))
	assert_eq(entry.get("args"), launch.get("args"))
	assert_false(entry.has("url"))
	assert_true(McpJsonStrategy.verify_entry(client, entry, "http://unused", launch))


func test_json_flat_transport_and_initial_fields_are_declarative() -> void:
	var client := McpClient.new()
	client.display_name = "Typed Flat Test"
	client.command_shape = McpClient.CommandShape.FLAT
	client.command_transport_key = "transport"
	client.command_transport_value = null
	client.command_initial_fields = {"disabled": false}
	var launch := _test_attach_launch()
	var entry := McpJsonStrategy.build_entry(
		client, "http://unused", {"disabled": true, "future": 7}, launch
	)
	assert_true(entry.has("transport"), "a null-valued discriminator must still be emitted")
	assert_eq(entry.get("transport"), null)
	assert_eq(entry.get("disabled"), true, "initial fields must not reset user state")
	assert_eq(entry.get("future"), 7, "unknown fields must survive")
	assert_true(McpJsonStrategy.verify_entry(client, entry, "http://unused", launch))
	entry.erase("transport")
	assert_false(
		McpJsonStrategy.verify_entry(client, entry, "http://unused", launch),
		"a missing null-valued discriminator is still launch drift",
	)


func test_claude_desktop_legacy_proxy_and_url_entries_are_drift() -> void:
	var client := McpClientRegistry.get_by_id("claude_desktop")
	var launch := _test_attach_launch()
	var legacy_proxy := {
		"command": "uvx",
		"args": ["mcp-proxy==0.11.0", "--transport", "streamablehttp", "http://x"],
		"env": {"UV_LINK_MODE": "copy"},
	}
	assert_false(McpJsonStrategy.verify_entry(client, legacy_proxy, "http://x", launch))
	assert_false(
		McpJsonStrategy.verify_entry(client, {"url": "http://x"}, "http://x", launch),
		"legacy URL mode must surface migration drift",
	)


func test_claude_desktop_configure_migrates_losslessly() -> void:
	var path := _scratch_dir.path_join("claude_attach_migration.json")
	_remove_if_exists(path)
	var pre_existing := {
		"mcpServers": {
			"godot-ai": {
				"url": "http://old",
				"command": "uvx",
				"args": ["mcp-proxy==0.11.0", "--transport", "streamablehttp", "http://old"],
				"env": {
					"UV_LINK_MODE": "copy",
					"HTTP_PROXY": "http://corp-proxy:3128",
					"PYTHONUNBUFFERED": "1",
				},
				"disabled": true,
				"futureClaudeField": {"keep": true},
			}
		}
	}
	_write_text(path, JSON.stringify(pre_existing))

	var client := _make_claude_flat_client(path)
	var launch := _test_attach_launch()
	var before := McpJsonStrategy.check_status(client, "godot-ai", "http://new", launch)
	assert_eq(before, McpClient.Status.CONFIGURED_MISMATCH)
	var result := McpJsonStrategy.configure(client, "godot-ai", "http://new", launch)
	assert_eq(result.get("status"), "ok")

	var read_file := FileAccess.open(path, FileAccess.READ)
	var written = JSON.parse_string(read_file.get_as_text())
	read_file.close()
	var entry: Dictionary = written.get("mcpServers", {}).get("godot-ai", {})
	assert_false(entry.has("url"), "migration must remove the conflicting URL key")
	assert_eq(entry.get("command"), launch.get("command"))
	assert_eq(entry.get("args"), launch.get("args"))
	assert_eq(entry.get("disabled"), true, "user disabled state must survive")
	assert_eq(entry.get("futureClaudeField"), {"keep": true}, "unknown client fields must survive")
	var env: Dictionary = entry.get("env", {})
	assert_false(env.has("UV_LINK_MODE"), "obsolete bridge-only env pin must be removed")
	assert_eq(env.get("HTTP_PROXY"), "http://corp-proxy:3128")
	assert_eq(env.get("PYTHONUNBUFFERED"), "1")
	assert_eq(McpJsonStrategy.check_status(client, "godot-ai", "http://new", launch), McpClient.Status.CONFIGURED)


func test_claude_desktop_migration_omits_empty_env() -> void:
	var client := McpClientRegistry.get_by_id("claude_desktop")
	var existing := {"env": {"UV_LINK_MODE": "copy"}}
	var entry := McpJsonStrategy.build_entry(client, "http://unused", existing, _test_attach_launch())
	assert_false(entry.has("env"), "an env object emptied by migration must be omitted")


func test_consoleless_python_keeps_direct_sibling_without_probe() -> void:
	var directory := _scratch_dir.path_join("direct_python")
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(directory))
	var python := ProjectSettings.globalize_path(directory.path_join("python.exe"))
	var pythonw := ProjectSettings.globalize_path(directory.path_join("pythonw.exe"))
	_write_text(python, "fixture interpreter")
	_write_text(pythonw, "fixture GUI interpreter")
	assert_eq(McpClientConfigurator._consoleless_python_for_interpreter(
		python, {"exit_code": 1, "stdout": ""}
	), pythonw, "an installed sibling needs no subprocess")


func test_consoleless_python_resolves_uv_launcher_base_interpreter() -> void:
	var directory := _scratch_dir.path_join("managed_python")
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(directory))
	var launcher := ProjectSettings.globalize_path(_scratch_dir.path_join("python3.14.exe"))
	var python := ProjectSettings.globalize_path(directory.path_join("python.exe"))
	var pythonw := ProjectSettings.globalize_path(directory.path_join("pythonw.exe"))
	_write_text(launcher, "fixture uv launcher")
	_write_text(python, "fixture base interpreter")
	_write_text(pythonw, "fixture GUI interpreter")
	assert_eq(McpClientConfigurator._consoleless_python_for_interpreter(
		launcher, {"exit_code": 0, "stdout": python + "\r\n"}
	), pythonw, "a launcher without a sibling resolves the installed GUI interpreter")
	for invalid in [
		{"exit_code": 1, "stdout": python},
		{"exit_code": 0, "stdout": "relative/python.exe"},
		{"exit_code": 0, "stdout": python + "\nextra output"},
		{"exit_code": 0, "stdout": python + ".missing"},
		{"exit_code": 0, "stdout": 42},
	]:
		assert_eq(McpClientConfigurator._consoleless_python_for_interpreter(
			launcher, invalid
		), "", "failed or malformed interpreter discovery must not produce a launch")
	DirAccess.remove_absolute(pythonw)
	assert_eq(McpClientConfigurator._consoleless_python_for_interpreter(
		launcher, {"exit_code": 0, "stdout": python}
	), "", "a missing GUI interpreter must keep discovery unavailable")


func test_claude_desktop_missing_launch_is_error_without_write() -> void:
	var path := _scratch_dir.path_join("claude_attach_missing_launch.json")
	_remove_if_exists(path)
	var original := '{"mcpServers":{"godot-ai":{"url":"http://x"}}}'
	_write_text(path, original)
	var client := _make_claude_flat_client(path)
	var unavailable := {"ok": false, "error": "Install uv or repair the launcher."}
	var details := McpJsonStrategy.check_status_details(client, "godot-ai", "http://x", unavailable)
	assert_eq(details.get("status"), McpClient.Status.ERROR)
	assert_contains(str(details.get("error_msg", "")), "Install uv")
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://x", unavailable)
	assert_eq(configured.get("status"), "error")
	var read_file := FileAccess.open(path, FileAccess.READ)
	assert_eq(read_file.get_as_text(), original, "failed discovery must leave JSON byte-identical")
	read_file.close()


func test_claude_desktop_manual_command_shows_attach_without_url_fallback() -> void:
	var client := McpClientRegistry.get_by_id("claude_desktop")
	var manual := McpManualCommand.build(
		client, "godot-ai", "http://x", "/tmp/cd.json", _test_attach_launch()
	)
	assert_contains(manual, '"command": "C:/Python313/pythonw.exe"')
	assert_contains(manual, '"attach"')
	assert_false(manual.contains("Advanced fallback"))
	assert_false(manual.contains('"url": "http://x"'))
	var unavailable := McpManualCommand.build(
		client,
		"godot-ai",
		"http://x",
		"/tmp/cd.json",
		{"ok": false, "error": "Install uv first."},
	)
	assert_contains(unavailable, "Install uv first")
	assert_false(unavailable.contains('"url": "http://x"'))


func test_json_manual_command_rejects_unsupported_command_shape() -> void:
	var client := McpClient.new()
	client.display_name = "Future JSON Client"
	client.config_type = "json"
	client.server_key_path = PackedStringArray(["mcpServers"])
	client.command_shape = McpClient.CommandShape.TYPED_FLAT
	var manual := McpManualCommand.build(
		client, "godot-ai", "http://x", "/tmp/future.json", _test_attach_launch()
	)
	assert_contains(manual, "command shape not supported by JSON yet")
	assert_false(manual.contains('"godot-ai": {}'), "unsupported shapes must not render an empty entry")


func test_yaml_build_entry_rejects_unsupported_command_shape() -> void:
	var client := McpClient.new()
	client.command_shape = McpClient.CommandShape.COMMAND_ARRAY
	assert_true(
		McpYamlStrategy.build_entry(client, "http://unused", null, _test_attach_launch()).is_empty(),
		"YAML must not silently flatten an unsupported command shape",
	)


func test_zed_attach_entry_scrubs_every_http_only_key() -> void:
	var c := McpClientRegistry.get_by_id("zed")
	assert_eq(c.command_shape, McpClient.CommandShape.FLAT)
	assert_false(c.automatic_config_edits, "Zed JSONC settings must remain manual-edit-only")
	var launch := _test_attach_launch()
	## Zed's context_servers entry is an UNTAGGED serde enum — an entry
	## carrying `command` plus any HTTP-only key (url/headers/oauth) matches
	## no variant and breaks outright, so scrubbing them is load-bearing.
	var entry := McpJsonStrategy.build_entry(
		c,
		"http://unused",
		{"url": "http://old", "headers": {"X": "y"}, "enabled": false, "timeout": 90},
		launch,
	)
	assert_false(entry.has("url"))
	assert_false(entry.has("headers"))
	assert_false(entry.has("type"), "current Zed is shape-discriminated — no type/source tag")
	assert_eq(entry.get("enabled"), false, "user enabled toggle survives")
	assert_eq(entry.get("timeout"), 90, "stdio timeout is user-owned")
	assert_true(McpJsonStrategy.verify_entry(c, entry, "http://unused", launch))
	var fallback := McpJsonStrategy.build_url_entry(c, "http://x")
	assert_eq(fallback.get("url", ""), "http://x")


func test_zed_configure_and_remove_never_mutate_jsonc() -> void:
	var client := McpClientRegistry.get_by_id("zed")
	var saved_paths: Dictionary = client.path_template.duplicate(true)
	## Linux resolves through the candidates, which would bypass the redirect.
	var saved_candidates := client.config_path_candidates
	client.config_path_candidates = {}
	var path := _scratch_dir.path_join("zed-manual-only.json")
	var body := "// Zed settings\n{\n\t\"context_servers\": {}\n}\n"
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(body)
	file.close()
	client.path_template = {
		"darwin": path,
		"linux": path,
		"windows": path,
		"unix": path,
	}

	var resolved := client.resolved_config_path()
	var configured := McpClientConfigurator.configure("zed", "http://127.0.0.1:8000/mcp")
	var removed := McpClientConfigurator.remove("zed", "http://127.0.0.1:8000/mcp")
	var check := FileAccess.open(path, FileAccess.READ)
	var after := check.get_as_text()
	check.close()
	client.path_template = saved_paths
	client.config_path_candidates = saved_candidates

	assert_eq(resolved, path, "the descriptor must be aimed at the scratch file")
	assert_eq(configured.get("status"), "error")
	assert_contains(str(configured.get("message", "")), "manual edit")
	assert_eq(removed.get("status"), "error")
	assert_contains(str(removed.get("message", "")), "manual edit")
	assert_eq(after, body, "manual-only operations must preserve Zed settings byte-for-byte")


# ----- #914: comment-tolerant READ for JSONC clients -----
#
# Zed ships settings.json with a `//` header, which Godot's JSON.parse rejects,
# so a stock install reported a permanent parse error. Comments are stripped
# from a throwaway parse copy and only for clients nothing rewrites.


func test_zed_descriptor_opts_into_read_only_jsonc() -> void:
	var c := McpClientRegistry.get_by_id("zed")
	assert_true(c.config_allows_comments, "Zed settings.json is JSONC — its reads must tolerate comments")
	assert_false(
		c.automatic_config_edits,
		"comment tolerance is only safe while nothing re-serializes the file",
	)


func test_zed_status_reads_stock_jsonc_settings() -> void:
	## A default install carries a comment header and must show a real status.
	var client := McpClientRegistry.get_by_id("zed")
	var saved_paths: Dictionary = client.path_template.duplicate(true)
	## Linux resolves through the candidates, which would bypass the redirect.
	var saved_candidates := client.config_path_candidates
	client.config_path_candidates = {}
	var path := _scratch_dir.path_join("zed-stock-jsonc.json")
	var launch := _test_attach_launch()
	client.path_template = {"darwin": path, "linux": path, "windows": path, "unix": path}

	_write_text(path, "// Zed settings\n/* multi\n   line */\n{\n\t\"theme\": \"One Dark\"\n}\n")
	var absent := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)

	var entry := McpJsonStrategy.build_entry(client, "http://unused", null, launch)
	_write_text(
		path,
		"// Zed settings\n{\n\t\"context_servers\": {\n\t\t\"godot-ai\": %s\n\t}\n}\n" % JSON.stringify(entry),
	)
	var present := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)

	client.path_template = saved_paths
	client.config_path_candidates = saved_candidates
	_remove_if_exists(path)

	assert_eq(
		absent.get("status"),
		McpClient.Status.NOT_CONFIGURED,
		"a commented file without our entry is not configured, not broken",
	)
	assert_eq(String(absent.get("error_msg", "")), "", "a JSONC header is not an error")
	assert_eq(
		present.get("status"),
		McpClient.Status.CONFIGURED,
		"our entry must verify through a commented file: %s" % String(present.get("error_msg", "")),
	)


func test_zed_manual_instructions_do_not_report_a_parse_failure() -> void:
	## `manual_target_details` backs the "Run this manually" block Zed users are
	## sent to precisely because Configure will not write, so it must not
	## decorate those instructions with "Target inspection failed".
	var client := McpClientRegistry.get_by_id("zed")
	var path := _scratch_dir.path_join("zed-manual-target.json")
	_write_text(path, "// Zed settings\n{\n\t\"context_servers\": {}\n}\n")

	var target := McpJsonStrategy.manual_target_details(client, "godot-ai", path)
	_remove_if_exists(path)

	assert_true(
		target.get("ok", false),
		"manual target inspection must survive a JSONC header: %s" % str(target.get("error", "")),
	)
	assert_eq(str(target.get("path", "")), path)
	var key_path: PackedStringArray = target.get("key_path", PackedStringArray())
	assert_eq(key_path.size(), 1, "Zed's map is a single top-level key")
	if key_path.size() == 1:
		assert_eq(key_path[0], "context_servers")


func test_json_comment_tolerance_is_gated_on_manual_edit_descriptors() -> void:
	## `configure` re-serializes the parsed dict, so tolerating comments for a
	## writable client would hand back a comment-free rewrite. The gate is the
	## pair of flags, not either one alone.
	var path := _scratch_dir.path_join("jsonc_gate.json")
	_write_text(path, "// header\n{\n\t\"mcpServers\": {}\n}\n")
	var client := _make_test_json_client(path)

	var plain := McpJsonStrategy.check_status_details(client, "godot-ai", "http://x")
	client.config_allows_comments = true
	var writable := McpJsonStrategy.check_status_details(client, "godot-ai", "http://x")
	client.automatic_config_edits = false
	var manual := McpJsonStrategy.check_status_details(client, "godot-ai", "http://x")
	_remove_if_exists(path)

	assert_eq(plain.get("status"), McpClient.Status.ERROR, "a plain JSON client keeps the strict parser")
	assert_contains(String(plain.get("error_msg", "")), "parse error")
	assert_eq(
		writable.get("status"),
		McpClient.Status.ERROR,
		"opting in while the dock still writes the file must stay strict",
	)
	assert_contains(String(writable.get("error_msg", "")), "parse error")
	assert_eq(
		manual.get("status"),
		McpClient.Status.NOT_CONFIGURED,
		"a manual-edit JSONC client reads the commented file: %s" % String(manual.get("error_msg", "")),
	)


func test_json_jsonc_read_fails_closed_on_unterminated_block_comment() -> void:
	## Parsing the leftover source is worse than the error we set out to remove.
	var path := _scratch_dir.path_join("jsonc_unterminated.json")
	_write_text(path, "/* never closed\n{\n\t\"mcpServers\": {}\n}\n")
	var client := _make_test_json_client(path)
	client.config_allows_comments = true
	client.automatic_config_edits = false

	var details := McpJsonStrategy.check_status_details(client, "godot-ai", "http://x")
	_remove_if_exists(path)

	assert_eq(details.get("status"), McpClient.Status.ERROR)
	assert_contains(String(details.get("error_msg", "")), "unterminated block comment")


func test_merged_json_status_reads_jsonc_tiers() -> void:
	## Merge-tier reads fold through `_load_merge_tiers`; gating only the
	## single-file read would half-support the next JSONC descriptor.
	var tier := _scratch_dir.path_join("merge_jsonc/mcp.json")
	_write_text(
		tier,
		"// tier header\n{\n\t\"mcpServers\": {\n\t\t\"godot-ai\": {\"url\": \"http://127.0.0.1:8000/mcp\"}\n\t}\n}\n",
	)
	var client := _make_merged_json_client(PackedStringArray([tier]))
	client.config_allows_comments = true
	client.automatic_config_edits = false

	var details := McpJsonStrategy.check_status_details(client, "godot-ai", "http://127.0.0.1:8000/mcp")
	_remove_if_exists(tier)

	assert_eq(
		details.get("status"),
		McpClient.Status.CONFIGURED,
		"a commented merge tier must still verify: %s" % String(details.get("error_msg", "")),
	)


func test_strip_jsonc_preserves_comment_markers_inside_strings() -> void:
	var stripped := McpJsonStrategy._strip_jsonc('{"a": "// not a comment", "b": "/* also not */"}')
	assert_true(stripped.get("ok", false))
	var parsed: Variant = JSON.parse_string(str(stripped.get("text", "")))
	assert_true(parsed is Dictionary, "in-string comment markers must not break the parse")
	if parsed is Dictionary:
		assert_eq(parsed.get("a"), "// not a comment")
		assert_eq(parsed.get("b"), "/* also not */")


func test_strip_jsonc_does_not_glue_tokens_across_a_comment() -> void:
	## `tru/* x */e` must not be welded into the literal `true`.
	var stripped := McpJsonStrategy._strip_jsonc('{"a": tru/* x */e}')
	assert_true(stripped.get("ok", false))
	var json := JSON.new()
	assert_ne(
		json.parse(str(stripped.get("text", ""))),
		OK,
		"two half-tokens either side of a comment must not become one literal",
	)


func test_strip_jsonc_terminates_line_comments_on_cr() -> void:
	## `get_as_text()` keeps CR, so a CR-only file gives the scanner no `\n`.
	## Ending the comment only on `\n` would swallow the JSON behind it.
	var stripped := McpJsonStrategy._strip_jsonc("// header\r{\"a\": 1}\r")
	assert_true(stripped.get("ok", false))
	var parsed: Variant = JSON.parse_string(str(stripped.get("text", "")))
	assert_true(parsed is Dictionary, "a CR-terminated comment must not eat the object")
	if parsed is Dictionary:
		assert_eq(parsed.get("a"), 1.0)


func test_json_jsonc_read_handles_cr_only_line_endings() -> void:
	var path := _scratch_dir.path_join("jsonc_cr_only.json")
	_write_text(path, "// header\r{\r\t\"mcpServers\": {}\r}\r")
	var client := _make_test_json_client(path)
	client.config_allows_comments = true
	client.automatic_config_edits = false

	var details := McpJsonStrategy.check_status_details(client, "godot-ai", "http://x")
	_remove_if_exists(path)

	assert_eq(
		details.get("status"),
		McpClient.Status.NOT_CONFIGURED,
		"CR-only JSONC must read, not error: %s" % String(details.get("error_msg", "")),
	)


func test_strip_jsonc_keeps_block_comment_newlines() -> void:
	## So JSON.parse error lines still point at the user's source line.
	var stripped := McpJsonStrategy._strip_jsonc("/* one\ntwo */{\"a\": 1}")
	assert_true(stripped.get("ok", false))
	var text := str(stripped.get("text", ""))
	assert_eq(text.count("\n"), 1, "the comment's newline must be re-emitted")
	assert_true(text.strip_edges().begins_with("{"), "only the comment bytes are dropped")


func test_strip_jsonc_rejects_unterminated_comment_and_string() -> void:
	var comment := McpJsonStrategy._strip_jsonc("{\n\t\"a\": 1 /* open")
	assert_false(comment.get("ok", true))
	assert_contains(str(comment.get("error", "")), "unterminated block comment")
	var string_run := McpJsonStrategy._strip_jsonc('{"a": "open')
	assert_false(string_run.get("ok", true))
	assert_contains(str(string_run.get("error", "")), "unterminated string")


func test_vscode_attach_entry_flips_type_pin_to_stdio() -> void:
	for id in ["vscode", "vscode_insiders"]:
		var c := McpClientRegistry.get_by_id(id)
		assert_eq(c.server_key_path.size(), 1, "%s key path" % id)
		assert_eq(c.server_key_path[0], "servers", "%s uses the servers key" % id)
		assert_eq(c.command_shape, McpClient.CommandShape.FLAT, "%s shape" % id)
		var launch := _test_attach_launch()
		## VS Code's stdio schema is additionalProperties:false — leftover
		## url/headers invalidate the entry, and the legacy `type: "http"`
		## must flip to "stdio" rather than survive the deep copy.
		var entry := McpJsonStrategy.build_entry(
			c, "http://unused", {"type": "http", "url": "http://old"}, launch
		)
		assert_eq(entry.get("type"), "stdio", "%s type pin" % id)
		assert_false(entry.has("url"), "%s legacy url" % id)
		assert_true(McpJsonStrategy.verify_entry(c, entry, "http://unused", launch), "%s verify" % id)
		var fallback := McpJsonStrategy.build_url_entry(c, "http://x")
		assert_eq(fallback.get("type", ""), "http", "%s fallback keeps type:http" % id)
		assert_eq(fallback.get("url", ""), "http://x", "%s fallback url" % id)


func test_roo_family_attach_entries_pin_stdio_except_kilo() -> void:
	## #838: cline/roo/zoo write `type: "stdio"` (documented/schema-accepted in
	## each), which also flips the legacy streamable-http pin in place. Kilo is
	## the deliberate exception — its v7 migrator routes on `type` and only a
	## TYPELESS command entry works in both product generations, so kilo lists
	## `type` as a legacy key instead of pinning it.
	var launch := _test_attach_launch()
	for probe in [
		["cline", "streamableHttp"],
		["roo_code", "streamable-http"],
		["zoo_code", "streamable-http"],
	]:
		var c := McpClientRegistry.get_by_id(String(probe[0]))
		assert_eq(c.command_shape, McpClient.CommandShape.FLAT, "%s shape" % probe[0])
		var legacy := {"type": String(probe[1]), "url": "http://old", "disabled": true, "alwaysAllow": ["x"]}
		var entry := McpJsonStrategy.build_entry(c, "http://unused", legacy, launch)
		assert_eq(entry.get("type"), "stdio", "%s must repin type to stdio" % probe[0])
		assert_false(entry.has("url"), "%s legacy url must be removed" % probe[0])
		assert_eq(entry.get("disabled"), true, "%s user disabled state survives" % probe[0])
		assert_true(McpJsonStrategy.verify_entry(c, entry, "http://unused", launch), "%s verify" % probe[0])
	var kilo := McpClientRegistry.get_by_id("kilo_code")
	assert_eq(kilo.command_shape, McpClient.CommandShape.FLAT)
	assert_true(kilo.command_transport_key.is_empty(), "kilo stdio entries must stay typeless")
	assert_true(kilo.command_legacy_keys.has("type"), "kilo must scrub the legacy type key")
	var kilo_entry := McpJsonStrategy.build_entry(
		kilo, "http://unused", {"type": "streamable-http", "url": "http://old"}, launch
	)
	assert_false(kilo_entry.has("type"), "an http type left behind routes kilo's v7 migrator to the remote branch")
	assert_false(kilo_entry.has("url"))
	assert_true(McpJsonStrategy.verify_entry(kilo, kilo_entry, "http://unused", launch))
	assert_false(
		McpJsonStrategy.verify_entry(
			kilo,
			{"type": "stdio", "command": launch.get("command"), "args": launch.get("args")},
			"http://unused",
			launch,
		),
		"even a stdio-typed kilo entry is drift — the verified-safe form is typeless",
	)


func test_roo_family_legacy_url_entries_register_as_migration_drift() -> void:
	## Every pre-#838 URL entry — typeless, sse, or correctly pinned — must
	## read CONFIGURED_MISMATCH against the command contract so the dock
	## offers migration through the existing Configure flow (issue #838 rule:
	## legacy URL entries report CONFIGURED_MISMATCH, not CONFIGURED).
	var launch := _test_attach_launch()
	for id in ["cline", "roo_code", "kilo_code", "zoo_code"]:
		var c := McpClientRegistry.get_by_id(id)
		for legacy in [
			{"url": "http://x", "disabled": false},
			{"type": "sse", "url": "http://x"},
			{"type": "streamable-http", "url": "http://x"},
			{"type": "streamableHttp", "url": "http://x"},
		]:
			assert_false(
				McpJsonStrategy.verify_entry(c, legacy, "http://x", launch),
				"%s legacy entry %s must register as drift" % [id, str(legacy)],
			)


func test_roo_family_url_fallback_entries_keep_transport_pins() -> void:
	## The URL form survives as the manual-instruction fallback; its per-client
	## transport pin (#189/#190) must stay intact there.
	for probe in [
		["cline", "streamableHttp"],
		["roo_code", "streamable-http"],
		["kilo_code", "streamable-http"],
		["zoo_code", "streamable-http"],
	]:
		var c := McpClientRegistry.get_by_id(String(probe[0]))
		var fallback := McpJsonStrategy.build_url_entry(c, "http://x")
		assert_eq(fallback.get("type", ""), String(probe[1]), "%s fallback type pin" % probe[0])
		assert_eq(fallback.get("url", ""), "http://x")
		assert_eq(fallback.get("disabled"), false, "%s fallback seeds disabled" % probe[0])


# ----- entry_initial_fields: user-state preservation across reconfigure -----
#
# #838 moved every registered JSON client to a command shape, so these
# URL-contract tests run on a synthetic Roo-shaped URL descriptor — the URL
# path is still live code (manual fallback rendering and any future URL-only
# client), and the command-side twin of this contract is pinned by the
# claude_desktop / attach-config suites via command_initial_fields.

func _make_roo_shaped_url_client() -> McpClient:
	var c := McpClient.new()
	c.id = "url_contract_test"
	c.display_name = "URL Contract Test"
	c.config_type = "json"
	c.server_key_path = PackedStringArray(["mcpServers"])
	c.entry_extra_fields = {"type": "streamable-http"}
	c.entry_initial_fields = {"disabled": false, "alwaysAllow": []}
	return c


func test_verify_entry_ignores_initial_field_drift() -> void:
	## Default verifier must NOT compare `entry_initial_fields` keys: those are
	## user-state (auto-approval lists, `disabled` toggles) that the user is
	## expected to mutate after the initial Configure. A user with a customised
	## `alwaysAllow` array must not be flagged as drift — otherwise the dock's
	## Configure-All-Mismatched sweep silently overwrites their state.
	var c := _make_roo_shaped_url_client()
	var customised := {
		"type": "streamable-http",
		"url": "http://x",
		"disabled": false,
		"alwaysAllow": ["session_manage", "node_create"],  # ← user-added
	}
	assert_true(McpJsonStrategy.verify_entry(c, customised, "http://x"),
		"User-customised alwaysAllow must verify as CONFIGURED, not drift")
	var disabled_by_user := {
		"type": "streamable-http",
		"url": "http://x",
		"disabled": true,  # ← user disabled the entry
		"alwaysAllow": [],
	}
	assert_true(McpJsonStrategy.verify_entry(c, disabled_by_user, "http://x"),
		"User-disabled entry must verify as CONFIGURED — they explicitly turned it off")


func test_build_entry_preserves_existing_initial_fields() -> void:
	## Reconfigure must not overwrite user-mutable state with descriptor
	## defaults. The strategy passes the existing entry to `build_entry`; this
	## test locks in that contract by simulating a reconfigure on an entry the
	## user has customised.
	var c := _make_roo_shaped_url_client()
	var existing := {
		"type": "streamable-http",
		"url": "http://old:8000/mcp",
		"disabled": true,
		"alwaysAllow": ["session_manage", "node_create"],
	}
	var rebuilt := McpJsonStrategy.build_entry(c, "http://new:8001/mcp", existing)
	assert_eq(rebuilt.get("url"), "http://new:8001/mcp", "URL must be force-updated to current server_url")
	assert_eq(rebuilt.get("type"), "streamable-http", "type pin must be force-set from entry_extra_fields")
	assert_eq(rebuilt.get("disabled"), true,
		"existing `disabled: true` must survive — user explicitly turned the entry off")
	assert_eq(rebuilt.get("alwaysAllow"), ["session_manage", "node_create"],
		"existing alwaysAllow array must survive — wiping it would silently revoke user auto-approvals")


func test_build_entry_seeds_initial_fields_when_absent() -> void:
	## First-time Configure (no existing entry) must populate initial defaults
	## so the dock surfaces a fully-formed entry — same shape as pre-split.
	var c := _make_roo_shaped_url_client()
	var fresh := McpJsonStrategy.build_entry(c, "http://x")  # existing = null
	assert_eq(fresh.get("type"), "streamable-http", "type pin must be set on fresh entries")
	assert_eq(fresh.get("disabled"), false, "initial `disabled: false` must seed on fresh entries")
	assert_eq(fresh.get("alwaysAllow"), [], "initial `alwaysAllow: []` must seed on fresh entries")


func test_build_entry_force_overwrites_drifted_required_fields() -> void:
	## A user (or upstream) entry with a wrong `type` value gets corrected on
	## reconfigure — the type pin is in `entry_extra_fields` precisely because
	## a wrong value breaks transport negotiation. User-state preservation
	## must not extend to broken transport pins.
	var c := _make_roo_shaped_url_client()
	var legacy_sse := {
		"type": "sse",  # ← wrong, broken transport
		"url": "http://old/mcp",
		"disabled": false,
		"alwaysAllow": ["session_manage"],
	}
	var rebuilt := McpJsonStrategy.build_entry(c, "http://new/mcp", legacy_sse)
	assert_eq(rebuilt.get("type"), "streamable-http", "type pin must overwrite legacy SSE")
	assert_eq(rebuilt.get("alwaysAllow"), ["session_manage"], "user state still preserved across the type fix")


# ----- hermes -----

func test_hermes_is_registered() -> void:
	var c := McpClientRegistry.get_by_id("hermes")
	assert_true(c != null, "hermes client must be registered")
	assert_eq(c.display_name, "Hermes Agent")
	assert_eq(c.config_type, "yaml")


func test_hermes_attach_entry_is_flat_and_typeless() -> void:
	## #838: Hermes stdio entries are flat command/args, transport-inferred
	## exactly like the URL form — so the legacy url (and HTTP-only headers)
	## must be scrubbed, and no type field may ever be written.
	var c := McpClientRegistry.get_by_id("hermes")
	assert_eq(c.command_shape, McpClient.CommandShape.FLAT)
	var launch := _test_attach_launch()
	var entry := McpYamlStrategy.build_entry(
		c, "http://unused", {"url": "http://old", "headers": {"X": "y"}, "enabled": false}, launch
	)
	assert_eq(entry.get("command"), launch.get("command"))
	assert_eq(entry.get("args"), launch.get("args"))
	assert_false(entry.has("url"), "an entry with both url and command picks the wrong transport")
	assert_false(entry.has("headers"), "headers is HTTP-only and must not survive")
	assert_eq(entry.get("enabled"), false, "user enabled toggle survives")
	assert_false(entry.has("type"), "Hermes entries must NOT carry a type field")
	assert_true(McpYamlStrategy.verify_entry(c, entry, "http://unused", launch))
	var manual := McpManualCommand.build(c, "godot-ai", "http://x", "/tmp/hermes/config.yaml", launch)
	assert_contains(manual, "mcp_servers")
	assert_contains(manual, "command: C:/Python313/pythonw.exe")
	assert_contains(manual, "args: [")
	assert_contains(manual, "\"attach\"")
	assert_false(manual.contains("Advanced fallback"))
	assert_false(manual.contains("url: http://x"))
	assert_false(manual.contains("type:"), "manual hint must not mention a type field")


func test_hermes_verify_flags_launch_and_legacy_drift() -> void:
	var c := McpClientRegistry.get_by_id("hermes")
	var launch := _test_attach_launch()
	var current := McpYamlStrategy.build_entry(c, "http://unused", null, launch)
	assert_true(McpYamlStrategy.verify_entry(c, current, "http://unused", launch), "current entry must verify")
	assert_false(
		McpYamlStrategy.verify_entry(c, {"url": "http://x"}, "http://x", launch),
		"legacy URL entry must register as migration drift",
	)
	var lingering_url := current.duplicate(true)
	lingering_url["url"] = "http://x"
	assert_false(
		McpYamlStrategy.verify_entry(c, lingering_url, "http://unused", launch),
		"a url lingering next to command must register as drift",
	)
	var args_drift := current.duplicate(true)
	args_drift["args"] = ["attach", "--port", "9999"]
	assert_false(
		McpYamlStrategy.verify_entry(c, args_drift, "http://unused", launch),
		"args drift (port change) must register as drift",
	)
	var unavailable := {"ok": false, "error": "Install uv first."}
	assert_false(
		McpYamlStrategy.verify_entry(c, current, "http://unused", unavailable),
		"no verified launcher → nothing can verify",
	)


func test_hermes_windows_path_template_uses_local_appdata() -> void:
	## Hermes stores MCP config at $LOCALAPPDATA/hermes/config.yaml on
	## Windows (Local, not Roaming — confirmed by where the running Hermes
	## process reads; see the descriptor's comment). $VAR is the token shape
	## McpPathTemplate.expand actually substitutes — %VAR% would be left as a
	## literal invalid path and the write would land in a bogus location.
	var c := McpClientRegistry.get_by_id("hermes")
	assert_true(c != null, "hermes client must be registered")
	assert_true(c.path_template.has("windows"), "hermes descriptor must declare a windows path_template")
	var windows_template: String = c.path_template["windows"]
	assert_contains(windows_template, "$LOCALAPPDATA",
		"windows template must use $LOCALAPPDATA, got: %s" % windows_template)
	assert_contains(windows_template, "config.yaml",
		"windows template must point at config.yaml, got: %s" % windows_template)


func test_hermes_unix_path_template_uses_home() -> void:
	## Hermes stores MCP config at ~/.hermes/config.yaml on Unix.
	var c := McpClientRegistry.get_by_id("hermes")
	assert_true(c != null)
	assert_true(c.path_template.has("unix"), "hermes descriptor must declare a unix path_template")
	assert_eq(c.path_template["unix"], "~/.hermes/config.yaml")


func test_hermes_uses_snake_case_mcp_servers_key() -> void:
	## Hermes uses the snake_case `mcp_servers` key, NOT `mcpServers`.
	var c := McpClientRegistry.get_by_id("hermes")
	assert_eq(c.server_key_path[0], "mcp_servers")


func test_hermes_is_in_required_registry_check() -> void:
	## Ensure test_registry_loads_all_clients would not break if this test
	## was added to the required client list — just a forward-compat guard.
	assert_true(McpClientRegistry.has_id("hermes"), "hermes client must be in registry")


func _tmp_scratch_path(filename: String) -> String:
	var dir := OS.get_environment("TMPDIR")
	if dir.is_empty():
		dir = OS.get_environment("TEMP")
	if dir.is_empty():
		dir = "/tmp"
	return dir.path_join(filename)


func test_hermes_yaml_roundtrips_through_configure() -> void:
	## End-to-end: a configure write must produce YAML Hermes can read back
	## as CONFIGURED, preserving other top-level keys in the user's file.
	var c := McpClientRegistry.get_by_id("hermes")
	var path := _tmp_scratch_path("godot_ai_hermes_rt.yaml")
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	# Seed a config.yaml with an unrelated top-level key.
	var seed := "model: openai/gpt-4o\nmcp_servers:\n  github:\n    url: \"https://mcp.github.com/mcp\"\n"
	var f := FileAccess.open(path, FileAccess.WRITE)
	assert_true(f != null, "could not open temp yaml")
	f.store_string(seed)
	f.close()

	# Point the descriptor at our temp file for this test.
	var real_path := c.path_template
	c.path_template = {"unix": path, "windows": path}
	var launch := _test_attach_launch()
	var res := McpYamlStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	var status := McpYamlStrategy.check_status(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	c.path_template = real_path
	assert_eq(res.get("status", ""), "ok", "configure must report ok: %s" % res.get("message", ""))
	assert_eq(status, McpClient.Status.CONFIGURED, "written command entry must read back CONFIGURED")

	# Read back and assert shape.
	var reread := FileAccess.get_file_as_string(path)
	assert_contains(reread, "mcp_servers:")
	assert_contains(reread, "godot-ai:")
	assert_contains(reread, "command: C:/Python313/pythonw.exe")
	assert_contains(reread, "args: [\"-c\", ")
	assert_contains(reread, "\"attach\"")
	assert_false(reread.contains("godot-ai:\n    url:"), "our entry must be command-mode, not url-mode")
	# Unrelated key preserved.
	assert_contains(reread, "model: openai/gpt-4o")
	# github entry preserved byte-for-byte (#1258: other entries are never
	# re-serialized, so its quoting survives too).
	assert_contains(reread, "  github:\n    url: \"https://mcp.github.com/mcp\"\n")
	DirAccess.remove_absolute(path)


func test_hermes_yaml_empty_block_does_not_swallow_sibling_key() -> void:
	## Corruption regression: an EMPTY `mcp_servers:` block followed by a
	## top-level sibling key. The block parser must not consume the sibling
	## as a server entry — that would re-emit `model:` nested under
	## mcp_servers on rewrite and corrupt the user's config.
	var c := McpClientRegistry.get_by_id("hermes")
	var path := _tmp_scratch_path("godot_ai_hermes_empty_block.yaml")
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	var f := FileAccess.open(path, FileAccess.WRITE)
	assert_true(f != null, "could not open temp yaml")
	f.store_string("mcp_servers:\nmodel: openai/gpt-4o\n")
	f.close()

	var real_path := c.path_template
	c.path_template = {"unix": path, "windows": path}
	var res := McpYamlStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", _test_attach_launch())
	c.path_template = real_path
	assert_eq(res.get("status", ""), "ok", "configure must report ok: %s" % res.get("message", ""))

	var reread := FileAccess.get_file_as_string(path)
	assert_contains(reread, "godot-ai:")
	# model must survive AT TOP LEVEL — never indented under mcp_servers.
	var has_top_level_model := false
	for line in reread.split("\n"):
		if String(line).begins_with("model: openai/gpt-4o"):
			has_top_level_model = true
			break
	assert_true(has_top_level_model, "sibling key must stay top-level, got:\n%s" % reread)
	assert_false(reread.contains("  model:"), "sibling key must not be nested under mcp_servers, got:\n%s" % reread)
	DirAccess.remove_absolute(path)


func test_hermes_yaml_comments_in_block_are_not_parsed_as_entries() -> void:
	## Corruption regression: comment lines inside the mcp_servers block —
	## at entry indent or inside an entry — must never be parsed as entry
	## headers or keys (a `# note` entry would be re-emitted as a bogus
	## `# note:` server on rewrite).
	var c := McpClientRegistry.get_by_id("hermes")
	var path := _tmp_scratch_path("godot_ai_hermes_comments.yaml")
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	var f := FileAccess.open(path, FileAccess.WRITE)
	assert_true(f != null, "could not open temp yaml")
	f.store_string(
		"mcp_servers:\n"
		+ "  # my github server\n"
		+ "  github:\n"
		+ "    # auth for CI\n"
		+ "    url: \"https://mcp.github.com/mcp\"\n"
	)
	f.close()

	var real_path := c.path_template
	c.path_template = {"unix": path, "windows": path}
	var res := McpYamlStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", _test_attach_launch())
	c.path_template = real_path
	assert_eq(res.get("status", ""), "ok", "configure must report ok: %s" % res.get("message", ""))

	var reread := FileAccess.get_file_as_string(path)
	assert_contains(reread, "godot-ai:")
	## #1258: the github entry, its comments included, is kept verbatim.
	assert_contains(reread,
		"  # my github server\n  github:\n    # auth for CI\n    url: \"https://mcp.github.com/mcp\"\n")
	assert_false(reread.contains("# my github server:"),
		"a comment must never be re-emitted as an entry, got:\n%s" % reread)
	assert_false(reread.contains("# auth for CI:"),
		"an in-entry comment must never become a key, got:\n%s" % reread)
	DirAccess.remove_absolute(path)


func test_yaml_url_reconfigure_preserves_user_headers_drops_stdio_keys() -> void:
	## URL-mode reconfigure preservation contract (mirrors JSON's
	## entry_initial_fields split): user-mutable keys like `headers` survive a
	## repoint; stale stdio-bridge keys (`command`) are scrubbed so the client
	## never sees both a url and a command on one entry. Runs on a synthetic
	## URL-mode YAML descriptor — registered hermes is command-shape now
	## (#838), but the URL path stays live for its manual fallback.
	var c := McpClient.new()
	c.id = "yaml_url_contract_test"
	c.display_name = "YAML URL Contract Test"
	c.config_type = "yaml"
	c.server_key_path = PackedStringArray(["mcp_servers"])
	c.entry_url_field = "url"
	var existing := {
		"url": "http://old:1234/mcp",
		"command": "uvx mcp-proxy",
		"headers": {"Authorization": "Bearer abc"},
	}
	var entry := McpYamlStrategy.build_entry(c, "http://127.0.0.1:8000/mcp", existing)
	assert_eq(entry.get("url", ""), "http://127.0.0.1:8000/mcp", "url must be repointed")
	assert_false(entry.has("command"), "stdio-bridge command must be scrubbed")
	var headers: Dictionary = entry.get("headers", {})
	assert_eq(headers.get("Authorization", ""), "Bearer abc", "user headers must survive reconfigure")


func test_hermes_yaml_command_args_round_trip_through_flow_parser() -> void:
	## The emitted flow-style args line must parse back into the SAME array —
	## including items carrying quotes, spaces, and backslashes (the Windows
	## pythonw -c bootstrap) — or verification would drift on every refresh.
	var c := McpClientRegistry.get_by_id("hermes")
	var path := _tmp_scratch_path("godot_ai_hermes_flow_args.yaml")
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	var launch := {
		"ok": true,
		"tier": "uvx",
		"command": "C:/Python313/pythonw.exe",
		"args": [
			"-c", "import subprocess; \"quoted arg\"", 'C:\\Users\\Agent "quoted"\\bin\\uvx.exe',
			"godot-ai", "attach", "--port", "8123",
		],
	}
	var real_path := c.path_template
	c.path_template = {"unix": path, "windows": path}
	var res := McpYamlStrategy.configure(c, "godot-ai", "http://unused", launch)
	var status := McpYamlStrategy.check_status(c, "godot-ai", "http://unused", launch)
	var drifted := launch.duplicate(true)
	var port_index: int = drifted["args"].find("--port")
	assert_true(port_index >= 0 and port_index + 1 < drifted["args"].size(),
		"launch args must contain --port <value>")
	drifted["args"][port_index + 1] = "9999"
	var drift_status := McpYamlStrategy.check_status(c, "godot-ai", "http://unused", drifted)
	c.path_template = real_path
	assert_eq(res.get("status", ""), "ok", "configure must succeed: %s" % res.get("message", ""))
	assert_eq(status, McpClient.Status.CONFIGURED, "hazardous-char args must round-trip to CONFIGURED")
	assert_eq(drift_status, McpClient.Status.CONFIGURED_MISMATCH, "a changed port must read as drift")
	DirAccess.remove_absolute(path)


## Write `text` to a scratch YAML file (replacing any leftover) and return its
## path. The caller asserts on the returned path being non-empty.
func _write_hermes_scratch(filename: String, text: String) -> String:
	var path := _tmp_scratch_path(filename)
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return ""
	f.store_string(text)
	f.close()
	return path


## The Windows attach launch the #1258 fixtures wrap: backslash paths and
## URLs, i.e. exactly the items whose colons the old parser read as keys.
func _hermes_windows_launch() -> Dictionary:
	return {
		"ok": true,
		"tier": "uvx",
		"command": "C:\\Python312/pythonw.exe",
		"args": [
			"-c", "import subprocess,sys; raise SystemExit(subprocess.call(sys.argv[1:], stdin=sys.stdin))",
			"C:\\Users\\me/.local/bin/uvx.exe", "--index", "https://pypi.org/simple",
			"--from", "godot-ai==4.3.0", "godot-ai", "attach", "--port", "8000", "--ws-port", "9500",
		],
	}


## Our godot-ai entry in the shapes ruamel.yaml (Hermes) produces when it
## rewraps a long flow list: a break inside a double-quoted item (folded to
## one space) and an escaped line break (`\` at the end of a line joins
## without a space). The values equal `_hermes_windows_launch()` exactly.
const _HERMES_WRAPPED_ENTRY := (
	"  godot-ai:\n"
	+ "    command: \"C:\\\\Python312/pythonw.exe\"\n"
	+ "    args: [\"-c\", \"import subprocess,sys; raise SystemExit(subprocess.call(sys.argv[1:],\n"
	+ "        stdin=sys.stdin))\", \"C:\\\\Users\\\\me/.local/bin/uvx.exe\", \"--index\", \"https://pypi.org/simple\",\n"
	+ "      \"--from\", \"godot-ai==4.3.0\", \"godot-ai\", \"attach\", \"--port\", \"8000\", \"--ws-\\\n"
	+ "      port\", \"9500\"]\n"
)


func test_hermes_yaml_wrapped_args_flow_list_reconfigures_without_corruption() -> void:
	## #1258: Hermes rewraps `args` across lines. Configure must parse the
	## wrapped list back to the same values, rewrite only our entry (keeping
	## its user keys verbatim), and leave every other line of the file —
	## other servers, comments, other top-level keys — byte-identical.
	var c := McpClientRegistry.get_by_id("hermes")
	var launch := _hermes_windows_launch()
	var head := (
		"# Hermes Agent config\n"
		+ "model: openai/gpt-4o\n"
		+ "mcp_servers:\n"
		+ "  github:\n"
		+ "    url: \"https://mcp.github.com/mcp\"  # hosted\n"
	)
	var user_keys := (
		"    # paused while testing\n"
		+ "    enabled: true\n"
		+ "    tools:\n"
		+ "      include:\n"
		+ "        - read_file\n"
	)
	var tail := (
		"  other:\n"
		+ "    url: https://example.com/mcp\n"
		+ "agent:\n"
		+ "  max_turns: 90\n"
	)
	var seed_text := head + _HERMES_WRAPPED_ENTRY + user_keys + tail

	## The wrapped list decodes to exactly the launch values (fold + escaped
	## line break), with no bogus `"C`-style keys beside them.
	var doc := McpYamlStrategy._scan_document(seed_text)
	assert_false(doc.has("error"), "the seed's mcp_servers block must scan: %s" % doc.get("error", ""))
	var parsed := McpYamlStrategy._own_entry(doc, "godot-ai", McpYamlStrategy._owned_keys(c))
	assert_false(parsed.has("error"), "the wrapped entry must parse: %s" % parsed.get("error", ""))
	var parsed_data: Dictionary = parsed.get("data", {})
	assert_eq(parsed_data.get("command"), launch["command"], "wrapped entry command must decode")
	assert_eq(parsed_data.get("args"), launch["args"], "wrapped args must decode to the launch values")
	assert_eq(parsed_data.keys(), ["command", "args", "enabled", "tools"],
		"continuation lines must never become keys")

	var path := _write_hermes_scratch("godot_ai_hermes_wrapped_args.yaml", seed_text)
	assert_false(path.is_empty(), "could not open temp yaml")
	var real_path := c.path_template
	c.path_template = {"unix": path, "windows": path}
	var res := McpYamlStrategy.configure(c, "godot-ai", "http://unused", launch)
	var first_write := FileAccess.get_file_as_string(path)
	var status := McpYamlStrategy.check_status(c, "godot-ai", "http://unused", launch)
	var again := McpYamlStrategy.configure(c, "godot-ai", "http://unused", launch)
	var second_write := FileAccess.get_file_as_string(path)
	c.path_template = real_path

	assert_eq(res.get("status", ""), "ok", "configure must succeed: %s" % res.get("message", ""))
	var expected := (
		head
		+ "  godot-ai:\n"
		+ "    command: \"C:\\\\Python312/pythonw.exe\"\n"
		+ "    args: %s\n" % McpYamlStrategy.emit_flow_array(launch["args"])
		+ user_keys
		+ tail
	)
	assert_eq(first_write, expected,
		"only our entry may change; other entries and user keys stay byte-identical")
	assert_false(first_write.contains("\"C: "), "no bogus `\"C:` key may be written")
	assert_eq(status, McpClient.Status.CONFIGURED, "the normalized entry must read back CONFIGURED")
	assert_eq(again.get("status", ""), "ok", "reconfigure must succeed: %s" % again.get("message", ""))
	assert_eq(second_write, first_write, "a second Configure must give identical bytes")
	DirAccess.remove_absolute(path)


func test_hermes_yaml_other_server_shapes_stay_byte_identical() -> void:
	## #1258: YAML the line parser does not model — a block-style list, a
	## nested map with a key after it, an inline comment, a `|` block scalar
	## holding quote/colon/comment-looking lines, a non-JSON flow list and an
	## inline map — sits in OTHER servers' entries and must survive Configure
	## and Remove byte-for-byte. Remove restores the original file exactly.
	var c := McpClientRegistry.get_by_id("hermes")
	var launch := _test_attach_launch()
	var block := (
		"mcp_servers:\n"
		+ "  filesystem:\n"
		+ "    command: npx\n"
		+ "    args:\n"
		+ "      - -y\n"
		+ "      - \"@modelcontextprotocol/server-filesystem\"\n"
		+ "      - https://example.com/a:b\n"
		+ "    env:\n"
		+ "      ROOT: /tmp\n"
		+ "      NESTED:\n"
		+ "        deep: \"x: y\"\n"
		+ "    enabled: true  # keep me\n"
		+ "    note: |\n"
		+ "      first line\n"
		+ "      \"quoted: not a key\n"
		+ "      # not a comment\n"
		+ "    url_after_block: http://localhost:9/mcp\n"
		+ "  plain:\n"
		+ "    command: python\n"
		+ "    args: [a, 'b c', 8000]\n"
		+ "    headers: {Authorization: \"Bearer x\"}\n"
	)
	var tail := "\n# model settings\nmodel: gpt\n"
	var seed_text := block + tail
	var path := _write_hermes_scratch("godot_ai_hermes_other_shapes.yaml", seed_text)
	assert_false(path.is_empty(), "could not open temp yaml")
	var real_path := c.path_template
	c.path_template = {"unix": path, "windows": path}
	var res := McpYamlStrategy.configure(c, "godot-ai", "http://unused", launch)
	var configured := FileAccess.get_file_as_string(path)
	var status := McpYamlStrategy.check_status(c, "godot-ai", "http://unused", launch)
	var removed := McpYamlStrategy.remove(c, "godot-ai")
	var after_remove := FileAccess.get_file_as_string(path)
	c.path_template = real_path

	assert_eq(res.get("status", ""), "ok", "configure must succeed: %s" % res.get("message", ""))
	var ours := (
		"  godot-ai:\n"
		+ "    command: C:/Python313/pythonw.exe\n"
		+ "    args: %s\n" % McpYamlStrategy.emit_flow_array(launch["args"])
	)
	## Our entry goes after the block's trailing blank line (it may end a
	## keep-chomping scalar) but before the comment; every other line stays.
	assert_eq(configured, block + "\n" + ours + "# model settings\nmodel: gpt\n",
		"our entry goes at the end of the block; every other line stays byte-identical")
	assert_eq(status, McpClient.Status.CONFIGURED, "the inserted entry must read back CONFIGURED")
	assert_eq(removed.get("status", ""), "ok", "remove must succeed: %s" % removed.get("message", ""))
	assert_eq(after_remove, seed_text, "Remove must restore the original file exactly")
	DirAccess.remove_absolute(path)


func test_hermes_yaml_wrapped_entry_reports_mismatch_not_configured() -> void:
	## #1258: a wrapped entry whose VALUES match the launch still reads as
	## drift — only the exact form Configure writes is CONFIGURED, and it is
	## never claimed as `owned`. The automatic paths (post-update version-pin
	## repin, owned-mismatch migration) therefore never rewrite a file in a
	## shape they did not produce; the dock's Configure normalizes it. The
	## one-line form of the same values is the CONFIGURED control.
	var c := McpClientRegistry.get_by_id("hermes")
	var launch := _hermes_windows_launch()
	var wrapped_path := _write_hermes_scratch(
		"godot_ai_hermes_wrapped_status.yaml", "mcp_servers:\n" + _HERMES_WRAPPED_ENTRY
	)
	var canonical_path := _write_hermes_scratch(
		"godot_ai_hermes_canonical_status.yaml",
		"mcp_servers:\n  godot-ai:\n    command: \"C:\\\\Python312/pythonw.exe\"\n"
		+ "    args: %s\n" % McpYamlStrategy.emit_flow_array(launch["args"]),
	)
	assert_false(wrapped_path.is_empty(), "could not open wrapped temp yaml")
	assert_false(canonical_path.is_empty(), "could not open canonical temp yaml")
	var real_path := c.path_template
	c.path_template = {"unix": wrapped_path, "windows": wrapped_path}
	var wrapped := McpYamlStrategy.check_status_details(c, "godot-ai", "http://unused", launch)
	c.path_template = {"unix": canonical_path, "windows": canonical_path}
	var canonical := McpYamlStrategy.check_status_details(c, "godot-ai", "http://unused", launch)
	c.path_template = real_path

	assert_eq(wrapped.get("status"), McpClient.Status.CONFIGURED_MISMATCH,
		"a wrapped entry must read as drift, not CONFIGURED: %s" % wrapped.get("error_msg", ""))
	assert_eq(wrapped.get("error_msg"), "", "a parseable wrapped entry is drift, not an error")
	assert_eq(wrapped.get("owned"), false, "a reformatted entry must not be claimed for automatic rewrite")
	assert_eq(canonical.get("status"), McpClient.Status.CONFIGURED,
		"the one-line form of the same values must read CONFIGURED: %s" % canonical.get("error_msg", ""))
	DirAccess.remove_absolute(wrapped_path)
	DirAccess.remove_absolute(canonical_path)


func test_hermes_yaml_unparseable_own_entry_fails_closed() -> void:
	## #1258: when OUR entry cannot be parsed safely, Configure refuses and
	## leaves the file byte-identical, and status is ERROR (which the
	## post-update migration defers) — never a guessed rewrite. The first
	## case is the corrupted file the old parser produced. Remove only drops
	## our entry's lines, so it stays available as the way out.
	var c := McpClientRegistry.get_by_id("hermes")
	var launch := _hermes_windows_launch()
	var corrupted := (
		"mcp_servers:\n"
		+ "  github:\n"
		+ "    url: https://mcp.github.com/mcp\n"
		+ "  godot-ai:\n"
		+ "    command: \"C:\\\\Python312/pythonw.exe\"\n"
		+ "    args: [\"-c\", \"stdio-bootstrap\", \"9500\"]\n"
		+ "    \"C: \"\\\\Users\\\\me/.local/bin/uvx.exe\\\", \\\"--isolated\\\",\"\n"
		+ "    \"disabled\", \"--index\", \"https: \"//pypi.org/simple\\\"\"\n"
		+ "  other:\n"
		+ "    url: https://example.com/mcp\n"
	)
	var cases := {
		"old-parser corruption": corrupted,
		"inline map entry": "mcp_servers:\n  godot-ai: {command: x, args: [y]}\n  other:\n    url: z\n",
		"block scalar args": "mcp_servers:\n  godot-ai:\n    command: x\n    args: |\n      attach\n",
		"nested list args": "mcp_servers:\n  godot-ai:\n    command: x\n    args: [[\"a\"], \"b\"]\n",
		"unterminated args": "mcp_servers:\n  godot-ai:\n    command: x\n    args: [\"a\", \"b\"\n    enabled: true\n",
	}
	var real_path := c.path_template
	for case_name in cases:
		var seed_text: String = cases[case_name]
		var path := _write_hermes_scratch("godot_ai_hermes_fail_closed.yaml", seed_text)
		assert_false(path.is_empty(), "could not open temp yaml for %s" % case_name)
		c.path_template = {"unix": path, "windows": path}
		var res := McpYamlStrategy.configure(c, "godot-ai", "http://unused", launch)
		var after := FileAccess.get_file_as_string(path)
		var details := McpYamlStrategy.check_status_details(c, "godot-ai", "http://unused", launch)
		c.path_template = real_path
		assert_eq(res.get("status", ""), "error", "%s: configure must refuse" % case_name)
		assert_contains(str(res.get("message", "")), "godot-ai entry",
			"%s: the refusal must name our entry" % case_name)
		assert_eq(after, seed_text, "%s: a refused configure must leave the file byte-identical" % case_name)
		assert_eq(details.get("status"), McpClient.Status.ERROR, "%s: status must be ERROR" % case_name)
		assert_contains(str(details.get("error_msg", "")), "line ",
			"%s: the status error must point at a line" % case_name)
		DirAccess.remove_absolute(path)

	var remove_path := _write_hermes_scratch("godot_ai_hermes_fail_closed_remove.yaml", corrupted)
	assert_false(remove_path.is_empty(), "could not open temp yaml for remove")
	c.path_template = {"unix": remove_path, "windows": remove_path}
	var removed := McpYamlStrategy.remove(c, "godot-ai")
	var after_remove := FileAccess.get_file_as_string(remove_path)
	c.path_template = real_path
	assert_eq(removed.get("status", ""), "ok", "remove must still work: %s" % removed.get("message", ""))
	assert_eq(after_remove,
		"mcp_servers:\n  github:\n    url: https://mcp.github.com/mcp\n  other:\n    url: https://example.com/mcp\n",
		"remove drops exactly our entry's lines")
	DirAccess.remove_absolute(remove_path)


## Point Hermes at a scratch file holding `seed_text`, run `action`
## ("configure", "remove" or "status") and return {"path_ok", "result",
## "bytes", "text"} — `text` decoded from the exact bytes, so CR survives.
func _hermes_yaml_run(filename: String, seed_text: String, action: String, launch: Dictionary) -> Dictionary:
	return _hermes_yaml_run_bytes(filename, seed_text.to_utf8_buffer(), action, launch)


## `_hermes_yaml_run` for a seed given as raw bytes (NUL, invalid UTF-8).
func _hermes_yaml_run_bytes(filename: String, seed_bytes: PackedByteArray, action: String, launch: Dictionary) -> Dictionary:
	var c := McpClientRegistry.get_by_id("hermes")
	var path := _tmp_scratch_path(filename)
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return {"path_ok": false, "result": {}, "bytes": PackedByteArray(), "text": ""}
	f.store_buffer(seed_bytes)
	f.close()
	var real_path := c.path_template
	c.path_template = {"unix": path, "windows": path}
	var result: Dictionary = {}
	if action == "configure":
		result = McpYamlStrategy.configure(c, "godot-ai", "http://unused", launch)
	elif action == "remove":
		result = McpYamlStrategy.remove(c, "godot-ai")
	else:
		result = McpYamlStrategy.check_status_details(c, "godot-ai", "http://unused", launch)
	c.path_template = real_path
	var bytes := FileAccess.get_file_as_bytes(path)
	DirAccess.remove_absolute(path)
	return {"path_ok": true, "result": result, "bytes": bytes, "text": bytes.get_string_from_utf8()}


## The entry Configure writes for `launch` (plain command path), LF endings.
func _hermes_fresh_entry(launch: Dictionary) -> String:
	return (
		"  godot-ai:\n"
		+ "    command: %s\n" % McpYamlStrategy.emit_string_scalar(str(launch["command"]))
		+ "    args: %s\n" % McpYamlStrategy.emit_flow_array(launch["args"])
	)


func test_hermes_yaml_keeps_utf8_bom_on_configure_and_remove() -> void:
	## PR #1314 review: a leading UTF-8 BOM survives Configure and Remove
	## (Godot's text decoder drops it), and the line after it still reads as
	## the mcp_servers key, so our entry joins that block.
	var launch := _test_attach_launch()
	var bom := String.chr(0xFEFF)
	var body := "mcp_servers:\n  github:\n    url: https://mcp.github.com/mcp\n"
	var ours := _hermes_fresh_entry(launch)
	var configured := _hermes_yaml_run("godot_ai_hermes_bom.yaml", bom + body, "configure", launch)
	assert_true(bool(configured["path_ok"]), "could not open temp yaml")
	var res: Dictionary = configured["result"]
	assert_eq(res.get("status", ""), "ok", "configure must succeed: %s" % res.get("message", ""))
	var bytes: PackedByteArray = configured["bytes"]
	assert_true(bytes.size() > 3 and bytes[0] == 0xEF and bytes[1] == 0xBB and bytes[2] == 0xBF,
		"Configure must keep the UTF-8 BOM")
	assert_eq(bytes.slice(3).get_string_from_utf8(), body + ours, "the text after the BOM must be spliced, not re-blocked")

	var removed := _hermes_yaml_run("godot_ai_hermes_bom_remove.yaml", bom + body + ours, "remove", launch)
	assert_true(bool(removed["path_ok"]), "could not open temp yaml for remove")
	var remove_res: Dictionary = removed["result"]
	assert_eq(remove_res.get("status", ""), "ok", "remove must succeed: %s" % remove_res.get("message", ""))
	var removed_bytes: PackedByteArray = removed["bytes"]
	assert_true(removed_bytes.size() > 3 and removed_bytes[0] == 0xEF and removed_bytes[1] == 0xBB and removed_bytes[2] == 0xBF,
		"Remove must keep the UTF-8 BOM")
	assert_eq(removed_bytes.slice(3).get_string_from_utf8(), body, "Remove must drop only our entry")


func test_hermes_yaml_escaped_space_before_a_fold_is_kept() -> void:
	## PR #1314 review: `"run\ ` + newline + `tool"` is `run  tool` (an
	## escaped space, then the folded line break). Trailing whitespace must
	## not be trimmed before the value parser sees it — for a key's value and
	## for a block-list item alike.
	var text := (
		"mcp_servers:\n"
		+ "  godot-ai:\n"
		+ "    command: \"run\\ \n"
		+ "      tool\"\n"
		+ "    args:\n"
		+ "      - \"a\\ \n"
		+ "        b\"\n"
		+ "      - c\n"
	)
	var c := McpClientRegistry.get_by_id("hermes")
	var doc := McpYamlStrategy._scan_document(text)
	var parsed := McpYamlStrategy._own_entry(doc, "godot-ai", McpYamlStrategy._owned_keys(c))
	assert_false(parsed.has("error"), "the entry must parse: %s" % parsed.get("error", ""))
	var data: Dictionary = parsed.get("data", {})
	assert_eq(data.get("command"), "run  tool", "escaped space + fold must give two spaces")
	assert_eq(data.get("args"), ["a  b", "c"], "a block-list item keeps its escaped space too")


func test_hermes_yaml_tagged_or_anchored_keys_fail_closed() -> void:
	## PR #1314 review: `!!str url:` is the key `url`; keeping it as a user
	## key and writing another would duplicate it. Tags and anchors on keys
	## in our entry — and on our entry's own key — are refused.
	var launch := _test_attach_launch()
	var cases := {
		"tagged user key": "mcp_servers:\n  godot-ai:\n    command: x\n    args: [\"a\"]\n    !!str url: http://old\n",
		"tagged entry key": "mcp_servers:\n  !!str godot-ai:\n    command: x\n",
		"anchored owned key": "mcp_servers:\n  godot-ai:\n    &a command: x\n    args: [\"a\"]\n",
	}
	for case_name in cases:
		var seed_text: String = cases[case_name]
		var run := _hermes_yaml_run("godot_ai_hermes_props.yaml", seed_text, "configure", launch)
		assert_true(bool(run["path_ok"]), "could not open temp yaml for %s" % case_name)
		var res: Dictionary = run["result"]
		assert_eq(res.get("status", ""), "error", "%s: configure must refuse" % case_name)
		assert_eq(run["text"], seed_text, "%s: the file must stay byte-identical" % case_name)


func test_hermes_yaml_retained_lines_keep_their_line_endings() -> void:
	## PR #1314 review: in a CRLF file, a retained line that ends in LF keeps
	## its LF; only the lines Configure generates take the file's CRLF.
	var launch := _test_attach_launch()
	var mixed := (
		"mcp_servers:\r\n"
		+ "  godot-ai:\r\n"
		+ "    command: C:/Python313/pythonw.exe\r\n"
		+ "    args: [\"old\"]\r\n"
		+ "    enabled: true\n"
		+ "    # note\r\n"
		+ "model: x\r\n"
	)
	var run := _hermes_yaml_run("godot_ai_hermes_mixed_eol.yaml", mixed, "configure", launch)
	assert_true(bool(run["path_ok"]), "could not open temp yaml")
	var res: Dictionary = run["result"]
	assert_eq(res.get("status", ""), "ok", "configure must succeed: %s" % res.get("message", ""))
	var expected := (
		"mcp_servers:\r\n"
		+ "  godot-ai:\r\n"
		+ "    command: C:/Python313/pythonw.exe\r\n"
		+ "    args: %s\r\n" % McpYamlStrategy.emit_flow_array(launch["args"])
		+ "    enabled: true\n"
		+ "    # note\r\n"
		+ "model: x\r\n"
	)
	assert_eq(run["text"], expected, "retained lines keep their endings; generated lines use CRLF")
	var status_run := _hermes_yaml_run("godot_ai_hermes_mixed_eol.yaml", expected, "status", launch)
	var status: Dictionary = status_run["result"]
	assert_eq(status.get("status"), McpClient.Status.CONFIGURED, "the rewritten entry must read CONFIGURED")


func test_hermes_yaml_empty_inline_servers_keeps_its_comment() -> void:
	## PR #1314 review: Configure on `mcp_servers: {} # note` removes only the
	## `{}` token; the key, its comment and its CRLF ending survive.
	var launch := _test_attach_launch()
	var run := _hermes_yaml_run(
		"godot_ai_hermes_inline_empty.yaml", "mcp_servers: {} # managed by Hermes\r\nmodel: x\r\n", "configure", launch
	)
	assert_true(bool(run["path_ok"]), "could not open temp yaml")
	var res: Dictionary = run["result"]
	assert_eq(res.get("status", ""), "ok", "configure must succeed: %s" % res.get("message", ""))
	assert_eq(run["text"],
		"mcp_servers: # managed by Hermes\r\n" + _hermes_fresh_entry(launch).replace("\n", "\r\n") + "model: x\r\n",
		"the header keeps its comment and ending; the entry uses CRLF")


func test_hermes_yaml_supported_subset_gate_refuses_files_outside_it() -> void:
	## PR #1314 review: one file-wide gate refuses anything outside the YAML
	## subset ruamel.yaml writes for Hermes. Configure and Remove refuse with a
	## "configure the client manually" error and leave the bytes alone; status
	## reports ERROR with the same reason, so it never reads CONFIGURED for a
	## file Configure would refuse.
	var launch := _test_attach_launch()
	var cases := {
		"bare CR line breaks": "mcp_servers:\r  other:\r    url: x\r",
		"NEL character": "model: a" + String.chr(0x85) + "b\n",
		"LS character": "model: a" + String.chr(0x2028) + "b\n",
		"PS character": "model: a" + String.chr(0x2029) + "b\n",
		"explicit key": "model: x\n? mcp_servers\n: {}\n",
		"flow-mapping root": "{theme: dark}\n",
		"flow-sequence root": "[a, b]\n",
		"tab indentation": "model:\n\tx: 1\n",
		"tab after a dash": "mcp_servers:\n-\tother\n",
		"tab after a nested dash": "mcp_servers:\n  other:\n    args:\n      -\t--flag\n",
		"anchor": "name: &n godot-ai\nmcp_servers:\n  other:\n    url: x\n",
		"alias key": "mcp_servers:\n  *n :\n    url: x\n",
		"anchor after a flow colon": "mcp_servers:\n  godot-ai:\n    extras: {\"key\":&shared value}\nsaved: *shared\n",
		"anchor in our entry": (
			"mcp_servers:\n  godot-ai:\n    command: x\n    args: [\"a\"]\n    env: &shared\n      A: b\n"
			+ "  other:\n    env: *shared\n"
		),
		"keep-chomping scalar": (
			"mcp_servers:\n  other:\n    notes: |+\n      hello\n  godot-ai:\n    url: http://127.0.0.1:8000/mcp\n\ntheme: dark\n"
		),
		"keep chomping with an indentation indicator": "notes: >2+\n    x\n",
		"keep chomping after a quoted key holding a tab and a hash": (
			"mcp_servers:\n  other:\n    \"notes\t# label\": |+\n      hello\n  godot-ai:\n    url: http://localhost/mcp\n\ntheme: dark\n"
		),
		"keep chomping before a tab-separated comment": (
			"mcp_servers:\n  other:\n    notes: |+\t# note\n      hello\n  godot-ai:\n    url: http://127.0.0.1:8000/mcp\n\ntheme: dark\n"
		),
		"two start markers": "---\n---\nmodel: x\n",
		"start marker after content": "a: 1\n---\nb: 2\n",
		"document end marker": "model: x\n...\n",
		"directive": "%YAML 1.2\n---\nmodel: x\n",
	}
	for case_name in cases:
		var seed_text: String = cases[case_name]
		for action in ["configure", "remove", "status"]:
			var run := _hermes_yaml_run("godot_ai_hermes_subset.yaml", seed_text, action, launch)
			assert_true(bool(run["path_ok"]), "could not open temp yaml for %s" % case_name)
			var res: Dictionary = run["result"]
			if action == "status":
				assert_eq(res.get("status"), McpClient.Status.ERROR, "%s: status must be ERROR" % case_name)
				assert_contains(str(res.get("error_msg", "")), "configure the client manually",
					"%s: status must give the reason" % case_name)
			else:
				assert_eq(res.get("status", ""), "error", "%s: %s must refuse" % [case_name, action])
				assert_contains(str(res.get("message", "")), "configure the client manually",
					"%s: %s must say to configure manually" % [case_name, action])
			assert_eq(run["text"], seed_text, "%s: %s must leave the file byte-identical" % [case_name, action])


func test_hermes_yaml_supported_subset_allows_quoted_literals_and_clip_scalars() -> void:
	## The gate's controls: quoted `&`/`*`, `&&` in a plain value, clip and
	## strip block scalars and a single leading `---` stay editable. Appending
	## a new block keeps the file's trailing blank lines.
	var launch := _test_attach_launch()
	var ours := _hermes_fresh_entry(launch)
	var quoted := "mcp_servers:\n  other:\n    args: [\"a&b\", \"*.py\", 'it''s *'] # c &d\n"
	var scalars := "notes: |\n  hello\nmore: >-\n  x\nmcp_servers:\n  other:\n    url: x\n"
	var shell := "mcp_servers:\n  other:\n    command: bash -c cd a && b\n"
	var cases := {
		"quoted literals": [quoted, quoted + ours],
		"clip and strip scalars": [scalars, scalars + ours],
		"shell && in a plain value": [shell, shell + ours],
		"single leading start marker": ["---\nmodel: x\n", "---\nmodel: x\nmcp_servers:\n" + ours],
		"trailing blank lines on append": ["model: x\n\n", "model: x\n\nmcp_servers:\n" + ours],
	}
	for case_name in cases:
		var pair: Array = cases[case_name]
		var run := _hermes_yaml_run("godot_ai_hermes_subset_ok.yaml", String(pair[0]), "configure", launch)
		assert_true(bool(run["path_ok"]), "could not open temp yaml for %s" % case_name)
		var res: Dictionary = run["result"]
		assert_eq(res.get("status", ""), "ok", "%s: configure must succeed: %s" % [case_name, res.get("message", "")])
		assert_eq(run["text"], String(pair[1]), "%s: only our entry may be added" % case_name)


func test_hermes_yaml_remove_at_eof_without_newline_keeps_previous_terminator() -> void:
	## PR #1314 review: removing an entry that ends the file without a final
	## newline must not drop the newline ending the line before it — here
	## the last line of another server's `|` scalar, whose value is "hello\n".
	var run := _hermes_yaml_run(
		"godot_ai_hermes_remove_eof.yaml",
		"mcp_servers:\n  other:\n    notes: |\n      hello\n  godot-ai:\n    url: x",
		"remove",
		_test_attach_launch(),
	)
	assert_true(bool(run["path_ok"]), "could not open temp yaml")
	var res: Dictionary = run["result"]
	assert_eq(res.get("status", ""), "ok", "remove must succeed: %s" % res.get("message", ""))
	assert_eq(run["text"], "mcp_servers:\n  other:\n    notes: |\n      hello\n",
		"only the entry's own bytes may be removed")


func test_hermes_yaml_escaped_line_break_keeps_following_empty_lines() -> void:
	## PR #1314 review: in a double-quoted value, `\` at the end of a line
	## drops that break and joins the next content line without a space, but
	## every empty line after it is kept as a newline (YAML 1.2).
	var text := (
		"mcp_servers:\n"
		+ "  godot-ai:\n"
		+ "    command: \"one\\\n"
		+ "\n"
		+ "      two\"\n"
		+ "    args: [\"a\\\n"
		+ "      b\", \"c\\\n"
		+ "\n"
		+ "\n"
		+ "      d\"]\n"
	)
	var c := McpClientRegistry.get_by_id("hermes")
	var parsed := McpYamlStrategy._own_entry(McpYamlStrategy._scan_document(text), "godot-ai", McpYamlStrategy._owned_keys(c))
	assert_false(parsed.has("error"), "the entry must parse: %s" % parsed.get("error", ""))
	var data: Dictionary = parsed.get("data", {})
	assert_eq(data.get("command"), "one\ntwo", "one empty line after an escaped break is one newline")
	assert_eq(data.get("args"), ["ab", "c\n\nd"], "a bare escaped break joins; two empty lines are two newlines")


func test_hermes_yaml_emitter_escapes_line_breaks_and_control_characters() -> void:
	## Security audit (PR #1314): a launch value carrying a raw CR, LS, NEL,
	## DEL or C0 control must stay inside one double-quoted scalar, written
	## as escapes, and read back to the same value.
	var command := "C:/odd\rpath" + String.chr(0x2028) + "x" + String.chr(1) + "y.exe"
	var launch := {
		"ok": true,
		"tier": "uvx",
		"command": command,
		"args": ["a" + String.chr(0x85) + "b", "c" + String.chr(0x7F) + "d", "e" + String.chr(0x86) + String.chr(0x9F) + "f", "attach"],
	}
	var seed_text := "mcp_servers:\n  other:\n    url: x\n"
	var run := _hermes_yaml_run("godot_ai_hermes_escapes.yaml", seed_text, "configure", launch)
	assert_true(bool(run["path_ok"]), "could not open temp yaml")
	var res: Dictionary = run["result"]
	assert_eq(res.get("status", ""), "ok", "configure must succeed: %s" % res.get("message", ""))
	var written: String = run["text"]
	assert_eq(written,
		seed_text
		+ "  godot-ai:\n"
		+ "    command: \"C:/odd\\rpath\\u2028x\\u0001y.exe\"\n"
		+ "    args: [\"a\\u0085b\", \"c\\u007Fd\", \"e\\u0086\\u009Ff\", \"attach\"]\n",
		"every line break and control character must be escaped inside its quoted scalar")
	for raw in ["\r", String.chr(0x2028), String.chr(0x85), String.chr(0x86), String.chr(0x9F), String.chr(0x7F), String.chr(1)]:
		assert_false(written.contains(raw), "no raw U+%04X may reach the file" % raw.unicode_at(0))
	var status_run := _hermes_yaml_run("godot_ai_hermes_escapes.yaml", written, "status", launch)
	var status: Dictionary = status_run["result"]
	assert_eq(status.get("status"), McpClient.Status.CONFIGURED,
		"the escaped values must read back as the launch: %s" % status.get("error_msg", ""))


func test_hermes_yaml_refuses_lossy_text_and_oversized_files() -> void:
	## Security audit (PR #1314): a NUL byte or invalid UTF-8 in another
	## server's entry would be dropped or replaced by the text decoder, and a
	## splice would then rewrite those bytes; a file over 1 MiB is refused
	## before scanning. All leave the file untouched and read as ERROR.
	var launch := _test_attach_launch()
	var base := "mcp_servers:\n  other:\n    url: xy\n".to_utf8_buffer()
	var cut := base.find("y".unicode_at(0))
	var with_nul := base.duplicate()
	with_nul.insert(cut, 0)
	var with_invalid := base.duplicate()
	with_invalid.insert(cut, 0xFF)
	var oversized := ("model: x\n# " + "a".repeat(1 << 20) + "\n").to_utf8_buffer()
	var cases := {"NUL byte": with_nul, "invalid UTF-8": with_invalid, "file over 1 MiB": oversized}
	for case_name in cases:
		var seed_bytes: PackedByteArray = cases[case_name]
		for action in ["configure", "remove", "status"]:
			var run := _hermes_yaml_run_bytes("godot_ai_hermes_lossy.yaml", seed_bytes, action, launch)
			assert_true(bool(run["path_ok"]), "could not open temp yaml for %s" % case_name)
			var res: Dictionary = run["result"]
			if action == "status":
				assert_eq(res.get("status"), McpClient.Status.ERROR, "%s: status must be ERROR" % case_name)
			else:
				assert_eq(res.get("status", ""), "error", "%s: %s must refuse" % [case_name, action])
			assert_true(run["bytes"] == seed_bytes, "%s: %s must leave the bytes unchanged" % [case_name, action])


# ----- DeepSeek Harness (dsh) strategy -------------------------------------


func test_deepseek_harness_client_descriptor() -> void:
	## Pin the descriptor contract: the home patch layer, the DSH_HOME
	## relocation, the loader insert shape, and the stdio transport pin.
	var client := McpClientRegistry.get_by_id("deepseek_harness")
	assert_true(client != null, "deepseek_harness must remain registered")
	assert_eq(client.display_name, "DeepSeek Harness")
	assert_eq(client.config_type, "dsh")
	assert_eq(
		String(client.path_template.get("unix", "")),
		"~/.dsh/cordis.patch.yml",
		"DSH config path must be the home patch layer ~/.dsh/cordis.patch.yml"
	)
	assert_eq(
		String(client.path_template.get("windows", "")),
		"~/.dsh/cordis.patch.yml",
		"DSH home patch path must be the same on Windows (the loader resolves $DSH_HOME)"
	)
	assert_eq(client.config_home_env, "DSH_HOME", "DSH_HOME must relocate the home patch")
	assert_eq(client.config_home_env_subpath, "cordis.patch.yml")
	assert_eq(client.command_shape, McpClient.CommandShape.FLAT)
	assert_eq(String(client.command_transport_key), "transport")
	assert_eq(String(client.command_transport_value), "stdio")
	assert_true(
		McpDshStrategy.entry_id("godot-ai") == "mcp-godot-ai",
		"the loader entry id must be the mcp- prefixed server name"
	)


func test_dsh_strategy_round_trip() -> void:
	## End-to-end: a configure write must produce an `insert` row the dsh
	## loader composes (verified live via `dsh --profile web --dump-config`),
	## read back as CONFIGURED, and remove back to NOT_CONFIGURED.
	var c := _make_test_dsh_client(_tmp_scratch_path("godot_ai_dsh_rt.yaml"))
	var path := String(c.path_template["unix"])
	_remove_if_exists(path)
	var launch := _test_attach_launch()
	var res := McpDshStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	assert_eq(res.get("status", ""), "ok", "configure must report ok: %s" % res.get("message", ""))
	var status := McpDshStrategy.check_status(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	assert_eq(status, McpClient.Status.CONFIGURED, "written insert row must read back CONFIGURED")

	var reread := _read_text(path)
	assert_contains(reread, "- insert:", "a new server needs an insert row, not a plain row")
	assert_contains(reread, "    - id: mcp-godot-ai", "nested entry must carry the loader id")
	assert_contains(reread, "name: '@deepseek-ai/dsh-mcp-client'")
	assert_contains(reread, "serverName: godot-ai")
	assert_contains(reread, "transport: stdio")
	assert_contains(reread, "command: C:/Python313/pythonw.exe")
	assert_contains(reread, "args: [\"-c\", ")
	assert_false(reread.contains("url:"), "our entry must be command-mode, not url-mode")

	var rem := McpDshStrategy.remove(c, "godot-ai")
	assert_eq(rem.get("status", ""), "ok", "remove must report ok: %s" % rem.get("message", ""))
	assert_eq(
		McpDshStrategy.check_status(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch),
		McpClient.Status.NOT_CONFIGURED,
		"removed entry must read back NOT_CONFIGURED"
	)
	assert_false(
		FileAccess.file_exists(path),
		"an all-blank patch file must be deleted, not written back — dsh fails boot on a non-array file"
	)
	_remove_if_exists(path)


func test_dsh_strategy_preserves_other_rows() -> void:
	## The home patch file may already carry the user's own insert rows,
	## override rows, and comments. Configure/remove must touch only our
	## entry's lines and leave everything else byte-for-byte intact.
	var path := _tmp_scratch_path("godot_ai_dsh_preserve.yaml")
	_remove_if_exists(path)
	var seed := (
		"# my header comment\n"
		+ "- insert:\n"
		+ "    - id: mcp-github\n"
		+ "      name: '@deepseek-ai/dsh-mcp-client'\n"
		+ "      config:\n"
		+ "        serverName: github\n"
		+ "        transport: stdio\n"
		+ "        command: npx\n"
		+ "        args: ['-y', '@modelcontextprotocol/server-github']\n"
		+ "- id: session-telemetry-otel\n"
		+ "  disabled: true\n"
	)
	_write_text(path, seed)
	var c := _make_test_dsh_client(path)
	var launch := _test_attach_launch()
	var res := McpDshStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	assert_eq(res.get("status", ""), "ok", "configure must report ok: %s" % res.get("message", ""))
	var reread := _read_text(path)
	assert_contains(reread, "# my header comment")
	assert_contains(reread, "mcp-github")
	assert_contains(reread, "- id: session-telemetry-otel")
	assert_contains(reread, "disabled: true")
	assert_contains(reread, "mcp-godot-ai")

	var rem := McpDshStrategy.remove(c, "godot-ai")
	assert_eq(rem.get("status", ""), "ok", "remove must report ok: %s" % rem.get("message", ""))
	reread = _read_text(path)
	assert_contains(reread, "mcp-github", "other insert rows must survive remove")
	assert_contains(reread, "session-telemetry-otel", "override rows must survive remove")
	assert_false(reread.contains("mcp-godot-ai"), "our entry must be gone after remove")
	DirAccess.remove_absolute(path)


func test_dsh_strategy_reconfigure_preserves_user_fields() -> void:
	## A user-edited toolCallTimeoutMs inside our entry's config must survive
	## a reconfigure (the strategy only forces transport/launch fields).
	var path := _tmp_scratch_path("godot_ai_dsh_userfields.yaml")
	_remove_if_exists(path)
	var c := _make_test_dsh_client(path)
	var launch := _test_attach_launch()
	var res := McpDshStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	assert_eq(res.get("status", ""), "ok", "configure must report ok: %s" % res.get("message", ""))
	var text := _read_text(path)
	text = text.replace(
		"serverName: godot-ai",
		"serverName: godot-ai\n        toolCallTimeoutMs: 30000"
	)
	_write_text(path, text)
	res = McpDshStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	assert_eq(res.get("status", ""), "ok", "reconfigure must report ok: %s" % res.get("message", ""))
	var reread := _read_text(path)
	assert_contains(reread, "toolCallTimeoutMs: 30000", "user field must survive reconfigure")
	assert_eq(
		McpDshStrategy.check_status(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch),
		McpClient.Status.CONFIGURED,
		"user-mutable fields must not read as drift"
	)
	DirAccess.remove_absolute(path)


func test_dsh_strategy_reconfigure_preserves_nested_env() -> void:
	## A NESTED user field (env) must survive reconfigure intact: the child
	## lines of a nested block must not be re-parsed as top-level config
	## fields and duplicated at the config root (#867 review).
	var path := _tmp_scratch_path("godot_ai_dsh_env.yaml")
	_remove_if_exists(path)
	var c := _make_test_dsh_client(path)
	var launch := _test_attach_launch()
	var res := McpDshStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	assert_eq(res.get("status", ""), "ok", "configure must report ok: %s" % res.get("message", ""))
	var text := _read_text(path)
	text = text.replace(
		"serverName: godot-ai",
		"serverName: godot-ai\n        env:\n          FOO: bar"
	)
	_write_text(path, text)
	res = McpDshStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	assert_eq(res.get("status", ""), "ok", "reconfigure must report ok: %s" % res.get("message", ""))
	var reread := _read_text(path)
	assert_eq(reread.count("env:"), 1, "env must stay a single nested block, not be duplicated")
	assert_eq(reread.count("FOO: bar"), 1, "env child must not be re-parsed as a top-level config field")
	assert_contains(reread, "FOO: bar")
	assert_eq(
		McpDshStrategy.check_status(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch),
		McpClient.Status.CONFIGURED
	)
	DirAccess.remove_absolute(path)


func test_dsh_strategy_drift_and_legacy_url() -> void:
	## A changed port or a legacy `url` key inside the entry must read as
	## CONFIGURED_MISMATCH — the same drift contract the JSON/TOML/YAML
	## strategies use.
	var path := _tmp_scratch_path("godot_ai_dsh_drift.yaml")
	_remove_if_exists(path)
	var c := _make_test_dsh_client(path)
	var launch := _test_attach_launch()
	var res := McpDshStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	assert_eq(res.get("status", ""), "ok", "configure must report ok: %s" % res.get("message", ""))
	assert_eq(
		McpDshStrategy.check_status(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch),
		McpClient.Status.CONFIGURED
	)

	var drifted := launch.duplicate(true)
	var port_index: int = drifted["args"].find("--port")
	assert_true(port_index >= 0 and port_index + 1 < drifted["args"].size(),
		"launch args must contain --port <value>")
	drifted["args"][port_index + 1] = "9999"
	assert_eq(
		McpDshStrategy.check_status(c, "godot-ai", "http://127.0.0.1:8000/mcp", drifted),
		McpClient.Status.CONFIGURED_MISMATCH,
		"a changed port must read as drift"
	)

	var text := _read_text(path)
	text = text.replace("transport: stdio", "transport: stdio\n        url: \"http://old/mcp\"")
	_write_text(path, text)
	assert_eq(
		McpDshStrategy.check_status(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch),
		McpClient.Status.CONFIGURED_MISMATCH,
		"a legacy url key next to command fields must read as drift"
	)
	DirAccess.remove_absolute(path)


func test_dsh_url_mode_entry_builds_and_verifies() -> void:
	## URL-mode branch (CommandShape.NONE): build_entry delegates to
	## build_url_entry, and verify_entry checks the url plus the
	## streamable-http transport pin.
	var c := _make_test_dsh_client(_tmp_scratch_path("godot_ai_dsh_url.yaml"))
	c.command_shape = McpClient.CommandShape.NONE
	var entry := McpDshStrategy.build_entry(c, "godot-ai", "http://127.0.0.1:8000/mcp")
	assert_eq(String(entry.get("serverName", "")), "godot-ai")
	assert_eq(String(entry.get("transport", "")), "streamable-http")
	assert_eq(String(entry.get("url", "")), "http://127.0.0.1:8000/mcp")
	assert_true(
		McpDshStrategy.verify_entry(c, entry, "godot-ai", "http://127.0.0.1:8000/mcp"),
		"the built URL entry must verify against the same URL"
	)
	assert_false(
		McpDshStrategy.verify_entry(c, entry, "godot-ai", "http://127.0.0.1:9999/mcp"),
		"a changed port must fail URL-mode verification"
	)


func test_dsh_plain_row_is_inert_and_migrated() -> void:
	## A plain `- id: mcp-godot-ai` row only overrides an EXISTING bundle id;
	## for a new id the loader skips it with a warning, so status must read
	## NOT_CONFIGURED and Configure must migrate the row to the insert form.
	var path := _tmp_scratch_path("godot_ai_dsh_plain.yaml")
	_remove_if_exists(path)
	var seed := (
		"- id: mcp-godot-ai\n"
		+ "  name: '@deepseek-ai/dsh-mcp-client'\n"
		+ "  config:\n"
		+ "    serverName: godot-ai\n"
		+ "    transport: stdio\n"
		+ "    command: old\n"
		+ "    args: [\"old\"]\n"
	)
	_write_text(path, seed)
	var c := _make_test_dsh_client(path)
	var launch := _test_attach_launch()
	assert_eq(
		McpDshStrategy.check_status(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch),
		McpClient.Status.NOT_CONFIGURED,
		"a plain row for a new id is inert"
	)
	var res := McpDshStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	assert_eq(res.get("status", ""), "ok", "configure must migrate the plain row: %s" % res.get("message", ""))
	var reread := _read_text(path)
	assert_contains(reread, "- insert:", "configure must rewrite the plain row as an insert row")
	assert_contains(reread, "    - id: mcp-godot-ai", "nested entry must carry the loader id")
	assert_false(reread.contains("command: old"), "stale plain-row launch must be gone")
	assert_eq(
		McpDshStrategy.check_status(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch),
		McpClient.Status.CONFIGURED
	)
	DirAccess.remove_absolute(path)


func test_dsh_strategy_refuses_non_sequence_file() -> void:
	## A top-level mapping is not a loader patch list — dsh would fail boot on
	## it, so Configure must fail closed and leave the file untouched instead
	## of appending a row into a file that can never load (#867 review).
	var path := _tmp_scratch_path("godot_ai_dsh_non_sequence.yaml")
	_remove_if_exists(path)
	var seed := "not-a-patch-list: true\n"
	_write_text(path, seed)
	var c := _make_test_dsh_client(path)
	var launch := _test_attach_launch()
	var res := McpDshStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	assert_eq(res.get("status", ""), "error", "configure must fail closed on a non-sequence file")
	assert_contains(str(res.get("message", "")), "not a top-level YAML list")
	assert_eq(_read_text(path), seed, "the invalid file must be left untouched")
	DirAccess.remove_absolute(path)


func test_dsh_strategy_configure_replaces_empty_flow_sequence() -> void:
	## `[]` means "no rows", but the literal cannot survive an append — block
	## rows after `[]` are malformed YAML dsh rejects at boot. Configure must
	## drop exactly that line while keeping the user's comments around it.
	var path := _tmp_scratch_path("godot_ai_dsh_empty_flow.yaml")
	_remove_if_exists(path)
	_write_text(path, "# reserved for my patches\n[]\n")
	var c := _make_test_dsh_client(path)
	var launch := _test_attach_launch()
	var res := McpDshStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	assert_eq(res.get("status", ""), "ok", "configure must report ok: %s" % res.get("message", ""))
	var reread := _read_text(path)
	assert_contains(reread, "# reserved for my patches", "the user's comment must survive")
	assert_contains(reread, "- insert:")
	assert_false(reread.contains("[]\n"), "the empty flow sequence line must be gone")
	assert_eq(
		McpDshStrategy.check_status(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch),
		McpClient.Status.CONFIGURED,
		"the rewritten file must read back CONFIGURED"
	)
	DirAccess.remove_absolute(path)


func test_dsh_nested_id_under_non_insert_row_is_not_ours() -> void:
	## A `- id: mcp-godot-ai` nested under some OTHER top-level row (an
	## override row's own list, say) is not a loader entry: status must read
	## NOT_CONFIGURED and configure/remove must never touch those lines.
	var path := _tmp_scratch_path("godot_ai_dsh_foreign_nested.yaml")
	_remove_if_exists(path)
	var seed := (
		"- id: session-widgets\n"
		+ "  panels:\n"
		+ "    - id: mcp-godot-ai\n"
		+ "      title: not an mcp entry\n"
	)
	_write_text(path, seed)
	var c := _make_test_dsh_client(path)
	var launch := _test_attach_launch()
	assert_eq(
		McpDshStrategy.check_status(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch),
		McpClient.Status.NOT_CONFIGURED,
		"a nested id outside an insert row must not read as our entry"
	)
	var res := McpDshStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	assert_eq(res.get("status", ""), "ok", "configure must report ok: %s" % res.get("message", ""))
	var reread := _read_text(path)
	assert_contains(reread, "title: not an mcp entry", "the foreign nested row must survive configure")
	assert_contains(reread, "- insert:", "configure must append a fresh insert row instead")
	assert_eq(
		McpDshStrategy.check_status(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch),
		McpClient.Status.CONFIGURED
	)
	var rem := McpDshStrategy.remove(c, "godot-ai")
	assert_eq(rem.get("status", ""), "ok", "remove must report ok: %s" % rem.get("message", ""))
	reread = _read_text(path)
	assert_contains(reread, "title: not an mcp entry", "the foreign nested row must survive remove")
	assert_false(reread.contains("- insert:"), "our appended insert row must be gone after remove")
	DirAccess.remove_absolute(path)


func test_dsh_strategy_preserves_trailing_comments() -> void:
	## A comment a user wrote after our entry's last field (above the next
	## sibling) must survive both Configure and Remove (#867 review).
	var path := _tmp_scratch_path("godot_ai_dsh_trailing_comment.yaml")
	_remove_if_exists(path)
	var seed := (
		"- insert:\n"
		+ "    - id: mcp-godot-ai\n"
		+ "      name: '@deepseek-ai/dsh-mcp-client'\n"
		+ "      config:\n"
		+ "        serverName: godot-ai\n"
		+ "        transport: stdio\n"
		+ "        command: old\n"
		+ "        args: [\"old\"]\n"
		+ "    # keep this comment\n"
		+ "- insert:\n"
		+ "    - id: mcp-github\n"
		+ "      name: '@deepseek-ai/dsh-mcp-client'\n"
		+ "      config:\n"
		+ "        serverName: github\n"
		+ "        transport: stdio\n"
		+ "        command: npx\n"
		+ "        args: []\n"
	)
	_write_text(path, seed)
	var c := _make_test_dsh_client(path)
	var launch := _test_attach_launch()
	var res := McpDshStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	assert_eq(res.get("status", ""), "ok", "configure must report ok: %s" % res.get("message", ""))
	var reread := _read_text(path)
	assert_contains(reread, "# keep this comment", "configure must preserve the trailing comment")
	assert_contains(reread, "mcp-github")

	var rem := McpDshStrategy.remove(c, "godot-ai")
	assert_eq(rem.get("status", ""), "ok", "remove must report ok: %s" % rem.get("message", ""))
	reread = _read_text(path)
	assert_contains(reread, "# keep this comment", "remove must preserve the trailing comment")
	assert_contains(reread, "mcp-github", "the sibling row must survive remove")
	DirAccess.remove_absolute(path)


func test_dsh_strategy_replacement_matches_existing_indent() -> void:
	## A hand-written file nesting entries at 2 spaces must have our block
	## re-emitted at the SAME indent — items of one block sequence share
	## indentation, so a 4-space rewrite inside a 2-space list would not
	## parse (#867 review).
	var path := _tmp_scratch_path("godot_ai_dsh_indent.yaml")
	_remove_if_exists(path)
	var seed := (
		"- insert:\n"
		+ "  - id: mcp-godot-ai\n"
		+ "    name: '@deepseek-ai/dsh-mcp-client'\n"
		+ "    config:\n"
		+ "      serverName: godot-ai\n"
		+ "      transport: stdio\n"
		+ "      command: old\n"
		+ "      args: [\"old\"]\n"
	)
	_write_text(path, seed)
	var c := _make_test_dsh_client(path)
	var launch := _test_attach_launch()
	var res := McpDshStrategy.configure(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch)
	assert_eq(res.get("status", ""), "ok", "configure must report ok: %s" % res.get("message", ""))
	var reread := _read_text(path)
	assert_contains(reread, "  - id: mcp-godot-ai", "replacement must keep the existing 2-space header indent")
	assert_contains(reread, "      serverName: godot-ai", "config fields must stay at the 2-space style depth")
	assert_false(reread.contains("    - id: mcp-godot-ai"), "no 4-space nested header may appear")
	assert_eq(
		McpDshStrategy.check_status(c, "godot-ai", "http://127.0.0.1:8000/mcp", launch),
		McpClient.Status.CONFIGURED
	)
	DirAccess.remove_absolute(path)


func test_dsh_manual_command_shows_authenticated_insert_row() -> void:
	## The manual-instruction text must render the exact insert row Configure writes.
	var path := _tmp_scratch_path("godot_ai_dsh_manual.yaml")
	var c := _make_test_dsh_client(path)
	var manual := McpManualCommand.build(
		c, "godot-ai", "http://127.0.0.1:8000/mcp", path, _test_attach_launch()
	)
	assert_contains(manual, "- insert:")
	assert_contains(manual, "- id: mcp-godot-ai")
	assert_contains(manual, "name: '@deepseek-ai/dsh-mcp-client'")
	assert_contains(manual, "serverName: godot-ai")
	assert_contains(manual, "transport: stdio")
	assert_false(manual.contains("Advanced fallback"))
	assert_false(manual.contains("streamable-http"))

	var manual_no_launch := McpManualCommand.build(
		c, "godot-ai", "http://127.0.0.1:8000/mcp", path, {"ok": false, "error": "no launcher"}
	)
	assert_contains(manual_no_launch, "Attach launch command unavailable: no launcher")
	assert_false(manual_no_launch.contains("URL-mode"))


func _make_test_dsh_client(path: String) -> McpClient:
	var c := McpClient.new()
	c.id = "dsh_test"
	c.display_name = "DSH Test"
	c.config_type = "dsh"
	c.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	c.command_shape = McpClient.CommandShape.FLAT
	c.command_transport_key = "transport"
	c.command_transport_value = "stdio"
	c.command_legacy_keys = PackedStringArray(["url"])
	c.command_user_fields = PackedStringArray(["env", "toolCallTimeoutMs", "reconnect"])
	return c


func test_opencode_client_uses_home_config_on_windows() -> void:
	## Regression: OpenCode reads its MCP config from
	## ~/.config/opencode/opencode.json on ALL platforms (verified via
	## `opencode debug paths`). The Windows descriptor used to point at
	## $APPDATA/opencode/opencode.json, so auto-configure silently wrote
	## to a file OpenCode never read.
	var c := McpClientRegistry.get_by_id("opencode")
	assert_true(c != null, "opencode client must be registered")
	assert_true(c.path_template.has("windows"), "opencode descriptor must declare a windows path_template entry")
	var windows_template: String = c.path_template["windows"]
	assert_contains(windows_template, "$HOME", "windows template must use $HOME, got: %s" % windows_template)
	assert_false(windows_template.contains("$APPDATA"), "windows template must not use $APPDATA, got: %s" % windows_template)

	var home := OS.get_environment("HOME")
	if home.is_empty():
		home = OS.get_environment("USERPROFILE")
	if home.is_empty():
		skip("HOME / USERPROFILE not set")
		return
	var resolved := McpPathTemplate.expand(windows_template)
	assert_eq(resolved, home.path_join(".config/opencode/opencode.json"))


func test_path_template_expand_home_falls_back_to_userprofile() -> void:
	## Defensive coverage for the Windows fallback: when HOME is unset (a
	## stock Windows install), $HOME and ~ must both resolve via _home()'s
	## USERPROFILE fallback. The existing OpenCode descriptor test never
	## hits this branch on GitHub Actions Windows runners because GHA
	## injects HOME — explicitly mock the env so the fallback path is
	## exercised on every CI platform.
	var saved_home := OS.get_environment("HOME")
	var saved_userprofile := OS.get_environment("USERPROFILE")
	var fake_userprofile := "/tmp/godot-ai-test-userprofile"

	OS.unset_environment("HOME")
	OS.set_environment("USERPROFILE", fake_userprofile)
	var via_dollar := McpPathTemplate.expand("$HOME/foo")
	var via_tilde := McpPathTemplate.expand("~/foo")
	# Restore before asserting so a failure can't leak into later tests.
	# Mirror the unset-when-saved-was-empty pattern used by the
	# GODOT_AI_MODE tests above — `set_environment(var, "")` would
	# define a new empty-valued env var rather than leave it unset.
	if saved_home.is_empty():
		OS.unset_environment("HOME")
	else:
		OS.set_environment("HOME", saved_home)
	if saved_userprofile.is_empty():
		OS.unset_environment("USERPROFILE")
	else:
		OS.set_environment("USERPROFILE", saved_userprofile)

	assert_eq(via_dollar, fake_userprofile.path_join("foo"),
		"$HOME must fall back to USERPROFILE when HOME is unset")
	assert_eq(via_tilde, fake_userprofile.path_join("foo"),
		"~ must fall back to USERPROFILE when HOME is unset")
	assert_eq(via_dollar, via_tilde,
		"$HOME and ~ must resolve identically — both go through _home()")


# ----- launcher path separators (#1293) -----
## `_test_attach_launch()` supplies a forward-slash command. Stored entries below
## use other spellings of it: equal on Windows, drift everywhere else.

const _BACKSLASH_COMMAND := "C:\\Python313\\pythonw.exe"
const _MIXED_COMMAND := "C:\\Python313/pythonw.exe"
const _OTHER_COMMAND := "C:\\Python312\\pythonw.exe"


func test_commands_equal_normalizes_separators_only_on_windows() -> void:
	var forward := "C:/Python313/pythonw.exe"
	for stored in [_BACKSLASH_COMMAND, _MIXED_COMMAND]:
		assert_true(McpClient.commands_equal(stored, forward, "Windows"), stored)
		assert_true(McpClient.commands_equal(forward, stored, "Windows"), stored)
		for platform in ["Linux", "macOS"]:
			assert_false(McpClient.commands_equal(stored, forward, platform), platform)
	assert_true(McpClient.commands_equal(_BACKSLASH_COMMAND, _MIXED_COMMAND, "Windows"))
	assert_true(McpClient.commands_equal(forward, forward, "Linux"))
	assert_false(McpClient.commands_equal(_OTHER_COMMAND, forward, "Windows"))
	assert_false(McpClient.commands_equal(null, forward, "Windows"))


func test_command_array_normalizes_only_the_executable() -> void:
	var expected := ["C:/Python313/pythonw.exe", "C:/Tools/uv/uvx.exe"]
	var respelled := [_BACKSLASH_COMMAND, "C:/Tools/uv/uvx.exe"]
	assert_true(McpJsonStrategy._command_arrays_equal(respelled, expected, "Windows"))
	assert_false(McpJsonStrategy._command_arrays_equal(respelled, expected, "Linux"))
	var changed_arg := [_BACKSLASH_COMMAND, "C:\\Tools\\uv\\uvx.exe"]
	assert_false(McpJsonStrategy._command_arrays_equal(changed_arg, expected, "Windows"))
	var other := [_OTHER_COMMAND, "C:/Tools/uv/uvx.exe"]
	assert_false(McpJsonStrategy._command_arrays_equal(other, expected, "Windows"))


func test_json_flat_verify_handles_command_separators() -> void:
	var c := _make_claude_flat_client(_tmp_scratch_path("godot_ai_separators.json"))
	var launch := _test_attach_launch()
	var current := McpJsonStrategy.build_entry(c, "http://unused", null, launch)
	var on_windows := OS.get_name() == "Windows"
	for command in [_BACKSLASH_COMMAND, _MIXED_COMMAND]:
		var respelled := current.duplicate(true)
		respelled["command"] = command
		assert_eq(McpJsonStrategy.verify_entry(c, respelled, "http://unused", launch), on_windows, command)
	var other := current.duplicate(true)
	other["command"] = _OTHER_COMMAND
	assert_false(McpJsonStrategy.verify_entry(c, other, "http://unused", launch))
	var changed_arg := current.duplicate(true)
	changed_arg["args"][2] = "C:\\Tools\\uv\\uvx.exe"
	assert_false(McpJsonStrategy.verify_entry(c, changed_arg, "http://unused", launch))


func test_json_command_array_verify_handles_command_separators() -> void:
	var c := McpClientRegistry.get_by_id("opencode")
	assert_eq(c.command_shape, McpClient.CommandShape.COMMAND_ARRAY)
	var launch := _test_attach_launch()
	var current := McpJsonStrategy.build_entry(c, "http://unused", null, launch)
	var on_windows := OS.get_name() == "Windows"
	for command in [_BACKSLASH_COMMAND, _MIXED_COMMAND]:
		var respelled := current.duplicate(true)
		respelled["command"][0] = command
		assert_eq(McpJsonStrategy.verify_entry(c, respelled, "http://unused", launch), on_windows, command)
	var other := current.duplicate(true)
	other["command"][0] = _OTHER_COMMAND
	assert_false(McpJsonStrategy.verify_entry(c, other, "http://unused", launch))
	## argv[3] is launch arg 2, the uvx path.
	var changed_arg := current.duplicate(true)
	changed_arg["command"][3] = "C:\\Tools\\uv\\uvx.exe"
	assert_false(McpJsonStrategy.verify_entry(c, changed_arg, "http://unused", launch))


func test_yaml_verify_handles_command_separators() -> void:
	var c := McpClientRegistry.get_by_id("hermes")
	var launch := _test_attach_launch()
	var current := McpYamlStrategy.build_entry(c, "http://unused", null, launch)
	var on_windows := OS.get_name() == "Windows"
	for command in [_BACKSLASH_COMMAND, _MIXED_COMMAND]:
		var respelled := current.duplicate(true)
		respelled["command"] = command
		assert_eq(McpYamlStrategy.verify_entry(c, respelled, "http://unused", launch), on_windows, command)
	var other := current.duplicate(true)
	other["command"] = _OTHER_COMMAND
	assert_false(McpYamlStrategy.verify_entry(c, other, "http://unused", launch))
	var changed_arg := current.duplicate(true)
	changed_arg["args"][2] = "C:\\Tools\\uv\\uvx.exe"
	assert_false(McpYamlStrategy.verify_entry(c, changed_arg, "http://unused", launch))


func test_dsh_verify_handles_command_separators() -> void:
	var c := _make_test_dsh_client(_tmp_scratch_path("godot_ai_separators.yaml"))
	var launch := _test_attach_launch()
	var current := McpDshStrategy.build_entry(c, "godot-ai", "http://unused", null, launch)
	var on_windows := OS.get_name() == "Windows"
	for command in [_BACKSLASH_COMMAND, _MIXED_COMMAND]:
		var respelled := current.duplicate(true)
		respelled["command"] = command
		assert_eq(
			McpDshStrategy.verify_entry(c, respelled, "godot-ai", "http://unused", launch),
			on_windows,
			command,
		)
	var other := current.duplicate(true)
	other["command"] = _OTHER_COMMAND
	assert_false(McpDshStrategy.verify_entry(c, other, "godot-ai", "http://unused", launch))
	var changed_arg := current.duplicate(true)
	changed_arg["args"][2] = "C:\\Tools\\uv\\uvx.exe"
	assert_false(McpDshStrategy.verify_entry(c, changed_arg, "godot-ai", "http://unused", launch))


func test_toml_status_handles_command_separators() -> void:
	var path := _tmp_scratch_path("godot_ai_separators.toml")
	var c := _make_test_toml_client(path)
	c.command_shape = McpClient.CommandShape.COMMAND_ARRAY
	c.command_legacy_keys = PackedStringArray(["url"])
	var launch := _test_attach_launch()
	var on_windows := OS.get_name() == "Windows"
	var respelled_status: McpClient.Status = (
		McpClient.Status.CONFIGURED if on_windows else McpClient.Status.CONFIGURED_MISMATCH
	)
	var changed_arg := launch.duplicate(true)
	changed_arg["args"][2] = "C:\\Tools\\uv\\uvx.exe"
	var cases := [
		[_BACKSLASH_COMMAND, launch["args"], respelled_status],
		[_MIXED_COMMAND, launch["args"], respelled_status],
		[_OTHER_COMMAND, launch["args"], McpClient.Status.CONFIGURED_MISMATCH],
		[launch["command"], changed_arg["args"], McpClient.Status.CONFIGURED_MISMATCH],
	]
	for row in cases:
		_remove_if_exists(path)
		var stored := launch.duplicate(true)
		stored["command"] = row[0]
		stored["args"] = row[1]
		var written := McpTomlStrategy.configure(c, "godot-ai", "http://unused", stored)
		assert_eq(written.get("status", ""), "ok", str(written.get("message", "")))
		assert_eq(McpTomlStrategy.check_status(c, "godot-ai", "http://unused", launch), row[2], str(row[0]))
	_remove_if_exists(path)


# ----- helpers -----

func _test_attach_launch() -> Dictionary:
	return {
		"ok": true,
		"tier": "uvx",
		"command": "C:/Python313/pythonw.exe",
		"args": [
			"-c", "stdio-bootstrap", "C:/Tools/uv/uvx.exe",
			"--link-mode", "copy", "--from", "godot-ai==3.0.7",
			"godot-ai", "attach", "--port", "8000", "--ws-port", "9500",
		],
	}


func _make_claude_flat_client(path: String) -> McpClient:
	var client := McpClient.new()
	client.id = "claude_desktop_test"
	client.display_name = "Claude Desktop Test"
	client.config_type = "json"
	client.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	client.server_key_path = PackedStringArray(["mcpServers"])
	client.command_shape = McpClient.CommandShape.FLAT
	client.command_legacy_keys = PackedStringArray(["url"])
	client.command_env_legacy_keys = PackedStringArray(["UV_LINK_MODE"])
	client.command_user_fields = PackedStringArray(["env", "disabled"])
	return client


func _make_test_json_client(path: String) -> McpClient:
	var c := McpClient.new()
	c.id = "json_test"
	c.display_name = "JSON Test"
	c.config_type = "json"
	c.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	c.server_key_path = PackedStringArray(["mcpServers"])
	# entry_url_field defaults to "url"; entry_extra_fields stays empty
	# → strategy synthesises `{"url": <url>}`, matching the pre-refactor
	# entry_builder lambda.
	return c


## A real OpenCode descriptor aimed at scratch files. Used to exercise the
## version-gated V1/V2 shape without touching the developer's ~/.config.
func _make_opencode_shape_client(paths: PackedStringArray) -> McpClient:
	var c: McpClient = load("res://addons/godot_ai/clients/opencode.gd").new()
	c.config_file_env = ""
	c.path_template = {
		"darwin": paths[0],
		"windows": paths[0],
		"linux": paths[0],
		"unix": paths[0],
	}
	if paths.size() > 1:
		c.config_merge_path_templates = {
			"darwin": paths,
			"windows": paths,
			"linux": paths,
			"unix": paths,
		}
	else:
		c.config_merge_path_templates = {}
	return c


func _make_candidate_json_client(root: String, roaming_path: String) -> McpClient:
	var client := _make_test_json_client(roaming_path)
	var candidates := [
		root.path_join(
			"Packages/Claude_*/LocalCache/Roaming/Claude/claude_desktop_config.json"
		),
		roaming_path,
	]
	client.config_path_candidates = {
		"darwin": candidates,
		"windows": candidates,
		"linux": candidates,
		"unix": candidates,
	}
	return client


## Candidates in the order the shipped Claude Desktop descriptor declares
## them (#1379): the migrated `Claude-Data` package root, the legacy
## MSIX-virtualized `LocalCache/Roaming` leaf, then conventional roaming.
func _make_claude_data_candidate_client(root: String, roaming_path: String) -> McpClient:
	var client := _make_test_json_client(roaming_path)
	client.display_name = "Claude Desktop Path Test"
	var candidates := [
		root.path_join("Claude-Data/Claude_*/claude_desktop_config.json"),
		root.path_join(
			"Packages/Claude_*/LocalCache/Roaming/Claude/claude_desktop_config.json"
		),
		roaming_path,
	]
	client.config_path_candidates = {
		"darwin": candidates,
		"windows": candidates,
		"linux": candidates,
		"unix": candidates,
	}
	return client


## A client with one settings location outside Flatpak and one a Flatpak build
## of it would use, in the order the shipped descriptors declare them.
func _make_two_location_client(native_path: String, flatpak_path: String) -> McpClient:
	var client := _make_test_json_client(native_path)
	client.display_name = "Two Location Test"
	var candidates := [native_path, flatpak_path]
	client.config_path_candidates = {
		"darwin": candidates,
		"windows": candidates,
		"linux": candidates,
		"unix": candidates,
	}
	return client


## `/.flatpak-info` as Flatpak 1.16.6 writes it for the Flathub Godot build,
## with the sandbox's filesystem grants substituted.
func _flatpak_info(filesystems: String) -> String:
	return (
		"[Application]\nname=org.godotengine.Godot\n"
		+ "runtime=runtime/org.freedesktop.Sdk/x86_64/25.08\n\n"
		+ "[Instance]\nflatpak-version=1.16.6\nsession-bus-proxy=true\n\n"
		+ "[Context]\nshared=network;ipc;\nsockets=x11;pulseaudio;\ndevices=all;\n"
		+ "filesystems=%s\n\n"
		+ "[Session Bus Policy]\norg.freedesktop.Flatpak=talk\n"
	) % filesystems


## `/proc/self/mountinfo` as Flatpak 1.16.6 leaves it: the sandbox built on a
## tmpfs root, each of `shared` bind-mounted from the host at its own path
## (read-only when the entry ends in `:ro`), and an empty tmpfs over each of
## `hidden`, which is how Flatpak carries out a denial.
func _flatpak_mountinfo(shared: Array, hidden: Array = []) -> String:
	var lines := PackedStringArray([
		"102 85 0:66 /newroot / rw,nosuid,nodev,relatime - tmpfs tmpfs rw,uid=1000,gid=1000",
	])
	for entry in shared:
		var path := _mountinfo_path(str(entry).trim_suffix(":ro"))
		lines.append("%d 102 0:62 %s %s %s,nosuid,nodev,relatime - ext4 /dev/sda1 rw" % [
			200 + lines.size(), path, path, "ro" if str(entry).ends_with(":ro") else "rw",
		])
	for entry in hidden:
		lines.append(
			"%d 102 0:70 / %s rw,nosuid,nodev,relatime - tmpfs tmpfs rw,mode=755,uid=1000,gid=1000"
			% [200 + lines.size(), _mountinfo_path(str(entry))]
		)
	return "\n".join(lines) + "\n"


## A path as mountinfo lists it: resolved, with spaces and backslashes escaped.
## The user-data directory these fixtures live in has a space in it on macOS.
func _mountinfo_path(path: String) -> String:
	return McpTransportCapability.real_path(path).replace("\\", "\\134").replace(" ", "\\040")


## An empty starting point for a fixture tree. Fails the test when a previous
## run's files survive: most of these tests turn on a file being absent.
func _fresh_scratch(name: String) -> String:
	var path := _scratch_dir.path_join(name)
	_remove_dir_recursive(path)
	assert_false(DirAccess.dir_exists_absolute(path), "stale fixture at %s" % path)
	return path


## Set each variable ("" unsets it) and return what `_leave_environment` restores.
func _enter_environment(values: Dictionary) -> Dictionary:
	var saved := {}
	for variable in values:
		saved[variable] = OS.get_environment(variable)
		if str(values[variable]).is_empty():
			OS.unset_environment(variable)
		else:
			OS.set_environment(variable, str(values[variable]))
	return saved


## Restore the environment, forget any stand-in for `/.flatpak-info`, and
## re-warm the snapshot so no worker keeps serving a test's values.
func _leave_environment(saved: Dictionary) -> void:
	for variable in saved:
		if str(saved[variable]).is_empty():
			OS.unset_environment(variable)
		else:
			OS.set_environment(variable, str(saved[variable]))
	McpPathTemplate._set_flatpak_info_for_test(null)
	McpClientConfigurator.warm_env_snapshot()


func _make_test_toml_client(path: String) -> McpClient:
	var c := McpClient.new()
	c.id = "toml_test"
	c.display_name = "TOML Test"
	c.config_type = "toml"
	c.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	c.toml_section_path = PackedStringArray(["mcp_servers", "godot-ai"])
	c.toml_body_template = PackedStringArray(["url = \"{url}\"", "enabled = true"])
	return c


## Sorted file listing of the project root, used to prove a refused write
## leaves no debris there. Files only: the editor may touch directories
## (`.godot/`) for unrelated reasons mid-suite.
func _project_root_entries(project_root: String) -> PackedStringArray:
	var dir := DirAccess.open(project_root)
	assert_true(dir != null, "project root must be readable to snapshot it")
	if dir == null:
		return PackedStringArray()
	dir.include_hidden = true
	var entries := dir.get_files()
	entries.sort()
	assert_false(
		entries.is_empty(),
		"project root snapshot came back empty — enumeration is not trustworthy",
	)
	return entries


func _remove_if_exists(path: String) -> void:
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)


func _write_text(path: String, content: String) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	assert_true(file != null, "Failed to write scratch file at %s" % path)
	if file != null:
		file.store_string(content)
		file.close()


func _read_text(path: String) -> String:
	var file := FileAccess.open(path, FileAccess.READ)
	assert_true(file != null, "Failed to read scratch file at %s" % path)
	if file == null:
		return ""
	var content := file.get_as_text()
	file.close()
	return content


func _remove_dir_recursive(path: String) -> void:
	if not DirAccess.dir_exists_absolute(path):
		return
	var dir := DirAccess.open(path)
	if dir == null:
		return
	## Home-directory fixtures are made of dot-directories (.config, .var). Left
	## behind, they would hand the next run a file where it expects none.
	dir.include_hidden = true
	for file_name in dir.get_files():
		DirAccess.remove_absolute(path.path_join(file_name))
	for dir_name in dir.get_directories():
		_remove_dir_recursive(path.path_join(dir_name))
	DirAccess.remove_absolute(path)


## Relative path inside a scratch dir where `_find_venv_python_in` expects
## to find the python binary — OS-dependent, mirrors the same conditional
## in `client_configurator.gd::_find_venv_python_in`.
func _venv_python_relpath() -> String:
	return ".venv/Scripts/python.exe" if OS.get_name() == "Windows" else ".venv/bin/python"


func _touch_file(path: String) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	assert_true(f != null, "Failed to create scratch file at %s" % path)
	f.close()


## Reset http/ws port overrides to the built-in defaults for the duration of
## a single test. The suite-level teardown restores whatever the user had
## configured before the run so a mid-suite failure doesn't leave the editor
## with a stomped port.
func _clear_port_settings() -> void:
	var es := EditorInterface.get_editor_settings()
	if es == null:
		return
	es.erase(McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS)
	es.set_setting(McpSettings.SETTING_HTTP_PORT, McpClientConfigurator.DEFAULT_HTTP_PORT)
	es.set_setting(McpClientConfigurator.SETTING_WS_PORT, McpClientConfigurator.DEFAULT_WS_PORT)


func _restore_port_settings() -> void:
	var es := EditorInterface.get_editor_settings()
	if es == null:
		return
	if _had_http_port_setting:
		es.set_setting(McpSettings.SETTING_HTTP_PORT, _saved_http_port)
	elif es.has_setting(McpSettings.SETTING_HTTP_PORT):
		es.erase(McpSettings.SETTING_HTTP_PORT)
	if _had_ws_port_setting:
		es.set_setting(McpClientConfigurator.SETTING_WS_PORT, _saved_ws_port)
	elif es.has_setting(McpClientConfigurator.SETTING_WS_PORT):
		es.erase(McpClientConfigurator.SETTING_WS_PORT)
	if _had_v4_endpoint_ports:
		var saved: Variant = _saved_v4_endpoint_ports
		if saved is Dictionary or saved is Array:
			saved = saved.duplicate(true)
		es.set_setting(McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS, saved)
	else:
		es.erase(McpClientConfigurator.SETTING_V4_ENDPOINT_PORTS)
	_restore_client_scope()


## Per-test restore. The scope setting now steers status routing as well as
## argv (#872), so leaking `project` out of one test silently changes which
## code path every later test in the suite exercises.
func _restore_client_scope() -> void:
	var es := EditorInterface.get_editor_settings()
	if es == null:
		return
	if _had_client_scope_setting:
		es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, _saved_client_scope)
	elif es.has_setting(McpSettings.SETTING_CLIENT_SCOPE):
		es.erase(McpSettings.SETTING_CLIENT_SCOPE)


# ----- capture_project_roots canonicalization (F4) -----


func test_canonicalize_roots_collapses_res_and_absolute_for_same_dir() -> void:
	## Codex F4: when the editor cwd and `res://` globalize to the same directory,
	## the dedup pass must keep ONE entry — otherwise `_project_candidate_paths`
	## probes `.pi/mcp.json` against both representations and `manual_target_details`
	## sees multiple project tiers for what is actually a single override file.
	var abs_path := ProjectSettings.globalize_path("res://")
	var roots := McpClientConfigurator._canonicalize_roots_for_test(
		PackedStringArray(["res://", abs_path])
	)
	assert_eq(roots.size(), 1, "res:// form and its absolute twin must collapse to one entry; got %s" % str(roots))
	assert_eq(roots[0], abs_path.simplify_path(), "canonical form must be the absolute path")


func test_canonicalize_roots_preserves_order_and_filters_empty() -> void:
	## Canonicalization must preserve the input order (the seen dict iterates in
	## insertion order, so the first occurrence of a unique path wins). Empty
	## and whitespace-only inputs are dropped before globalize_path is called.
	var r1 := "/some/where/a"
	var r2 := "/some/where/b"
	var r3 := "/some/where/c"
	var roots := McpClientConfigurator._canonicalize_roots_for_test(
		PackedStringArray(["", "   ", r1, r2, r3, r1])
	)
	assert_eq(roots.size(), 3, "duplicates must dedupe; empties must drop; got %s" % str(roots))
	assert_eq(roots[0], r1)
	assert_eq(roots[1], r2)
	assert_eq(roots[2], r3)


func test_canonicalize_roots_handles_res_and_absolute_uniformly() -> void:
	## `ProjectSettings.globalize_path` accepts `res://` and `user://`; absolute
	## paths pass through. A mixed batch must all collapse correctly via a
	## single representation per directory.
	var abs_res := ProjectSettings.globalize_path("res://").simplify_path()
	var roots := McpClientConfigurator._canonicalize_roots_for_test(
		PackedStringArray([
			abs_res,
			"res://",
			abs_res + "/.",  # path that simplifies to abs_res
		])
	)
	assert_eq(roots.size(), 1, "all three representations must collapse to one entry; got %s" % str(roots))
	assert_eq(roots[0], abs_res)


func test_capture_project_roots_returns_unique_non_empty_entries() -> void:
	## End-to-end: `capture_project_roots` uses the same canonicalize-then-dedup
	## pass, so the live result is bounded by directory count, not candidate
	## count. All entries must be non-empty and unique regardless of whether
	## the editor's cwd matches `res://`.
	var roots := McpClientConfigurator.capture_project_roots()
	assert_gt(roots.size(), 0, "capture_project_roots must yield at least one root when running against a project")
	for i in range(roots.size()):
		assert_false(roots[i].is_empty(), "root entry must be non-empty")
		for j in range(i + 1, roots.size()):
			assert_ne(roots[i], roots[j], "duplicate root after canonicalization: %s" % roots[i])


# ----- merge-tier project-status fold (F2) -----


func _make_merged_json_client(tier_paths: PackedStringArray, project_paths: PackedStringArray = PackedStringArray([".pi/mcp.json", ".mcp.json"])) -> McpClient:
	## Build a synthetic JSON client that exercises `_check_status_merged` /
	## `_configure_merged` / `_remove_merged`. `tier_paths` is the ordered
	## global merge; `project_paths` are the per-root relative paths under
	## each entry of `project_roots`.
	var c := McpClient.new()
	c.id = "merged_test"
	c.display_name = "Merged Test"
	c.config_type = "json"
	# Pin path_template to the lowest tier so `resolved_config_path()` and the
	# row-config-path facade have something deterministic to return.
	c.path_template = {"darwin": tier_paths[0], "windows": tier_paths[0], "linux": tier_paths[0], "unix": tier_paths[0]}
	c.server_key_path = PackedStringArray(["mcpServers"])
	c.config_merge_path_templates = {"darwin": tier_paths, "windows": tier_paths, "linux": tier_paths, "unix": tier_paths}
	c.config_merge_project_paths = project_paths
	return c


func _write_project_tier(scratch_dir: String, project_path: String, entry: Dictionary) -> String:
	## Write `entry` under `scratch_dir/<project_path>` so `_project_candidate_paths`
	## can find it. Returns the absolute path written. The leading directory
	## (e.g. `.pi/` when `project_path == ".pi/mcp.json"`) is created on demand
	## — `FileAccess.open(WRITE)` doesn't auto-create intermediate dirs.
	var abs_path := scratch_dir.path_join(project_path)
	DirAccess.make_dir_recursive_absolute(abs_path.get_base_dir())
	var f := FileAccess.open(abs_path, FileAccess.WRITE)
	assert_true(f != null, "failed to open %s for writing" % abs_path)
	if f != null:
		f.store_string(JSON.stringify({"mcpServers": {McpClientConfigurator.SERVER_NAME: entry}}))
		f.close()
	return abs_path


func test_check_status_merged_project_tiers_last_definition_wins() -> void:
	## Codex F2: with two project tiers, an earlier-stale entry must not flip
	## the status to MISMATCH when the latest tier matches — pi-codemode-mcp's
	## documented merge order is last-definition-wins across the project tiers
	## just like the global tiers.
	var scratch := _scratch_dir.path_join("f2_last_wins")
	DirAccess.make_dir_recursive_absolute(scratch)
	# Earlier tier — stale URL.
	_write_project_tier(scratch, ".pi/mcp.json", {"url": "http://127.0.0.1:9999/mcp"})
	# Latest tier — current URL.
	_write_project_tier(scratch, ".mcp.json", {"url": "http://127.0.0.1:8000/mcp"})

	var client := _make_merged_json_client(
		PackedStringArray([scratch.path_join("global.json")]),
		PackedStringArray([".pi/mcp.json", ".mcp.json"]),
	)
	var details := McpJsonStrategy.check_status_details(
		client,
		McpClientConfigurator.SERVER_NAME,
		"http://127.0.0.1:8000/mcp",
		{},
		PackedStringArray([scratch]),
	)
	assert_eq(details.get("status"), McpClient.Status.CONFIGURED, "latest project's configured entry must drive status; got %s" % details.get("error_msg", ""))


func test_check_status_merged_project_tiers_latest_mismatch_is_drift() -> void:
	## When the LATEST project tier is the stale one (because the user has
	## updated the global tier but not yet refreshed the project override),
	## status must report CONFIGURED_MISMATCH and the error must name only the
	## latest path, not every tier in between.
	var scratch := _scratch_dir.path_join("f2_latest_stale")
	DirAccess.make_dir_recursive_absolute(scratch)
	_write_project_tier(scratch, ".pi/mcp.json", {"url": "http://127.0.0.1:8000/mcp"})
	var latest_path := _write_project_tier(scratch, ".mcp.json", {"url": "http://127.0.0.1:9999/mcp"})

	var client := _make_merged_json_client(
		PackedStringArray([scratch.path_join("global.json")]),
		PackedStringArray([".pi/mcp.json", ".mcp.json"]),
	)
	var details := McpJsonStrategy.check_status_details(
		client,
		McpClientConfigurator.SERVER_NAME,
		"http://127.0.0.1:8000/mcp",
		{},
		PackedStringArray([scratch]),
	)
	assert_eq(details.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	var msg: String = details.get("error_msg", "")
	assert_true(msg.contains(latest_path), "error must name the latest tier path; got: %s" % msg)
	assert_false(msg.contains(".pi/mcp.json"), "error must NOT name the earlier tier (last-wins); got: %s" % msg)


# ----- effective config_path facade (F3) -----


func _write_global_tier(path: String, entry: Dictionary) -> void:
	## Write a single global-tier JSON file containing `entry` under mcpServers.
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var f := FileAccess.open(path, FileAccess.WRITE)
	assert_true(f != null, "failed to open %s for writing" % path)
	if f != null:
		f.store_string(JSON.stringify({"mcpServers": {McpClientConfigurator.SERVER_NAME: entry}}))
		f.close()


func test_manual_target_details_resolves_highest_precedence_tier() -> void:
	## Codex F3: when an entry exists in a higher-precedence global tier, the
	## facade must return that tier's path so dock Open/Reveal land on the
	## file the entry actually lives in, not the lowest `path_template`.
	var scratch := _scratch_dir.path_join("f3_highest")
	DirAccess.make_dir_recursive_absolute(scratch)
	var lowest := scratch.path_join("lowest.json")
	var highest := scratch.path_join("highest.json")
	_write_global_tier(highest, {"url": "http://127.0.0.1:8000/mcp"})
	# Lowest tier left empty so `manual_target_details` must pick `highest`.

	var client := _make_merged_json_client(PackedStringArray([lowest, highest]))
	var target := McpJsonStrategy.manual_target_details(client, McpClientConfigurator.SERVER_NAME, lowest, PackedStringArray())
	assert_true(bool(target.get("ok", false)), "manual_target_details must succeed; got %s" % target)
	assert_eq(str(target.get("path", "")), highest, "facade must return the tier the entry actually lives in")


func test_manual_target_details_falls_back_to_path_template() -> void:
	## When no tier contains the entry, fall back to `path_template` so the dock
	## still has somewhere to point the Open/Reveal buttons at.
	var scratch := _scratch_dir.path_join("f3_fallback")
	DirAccess.make_dir_recursive_absolute(scratch)
	var lowest := scratch.path_join("lowest.json")
	var highest := scratch.path_join("highest.json")
	# Neither tier written — empty config files.

	var client := _make_merged_json_client(PackedStringArray([lowest, highest]))
	var target := McpJsonStrategy.manual_target_details(client, McpClientConfigurator.SERVER_NAME, lowest, PackedStringArray())
	assert_true(bool(target.get("ok", false)), "manual_target_details must succeed when no tier has the entry; got %s" % target)
	assert_eq(str(target.get("path", "")), lowest, "must fall back to the supplied fallback_path (path_template value)")


func test_effective_config_path_empty_for_unknown_id() -> void:
	## The facade must return "" for an unknown id rather than crashing or
	## silently returning `path_template`. Regression for the thin bridge between
	## the dock's row-id and `manual_target_details`.
	assert_eq(McpClientConfigurator.effective_config_path("definitely_not_registered"), "")


# ----- effective_authoritative_path (F-3-4) -----
# F-3-4 fixes the dock Open/Reveal buttons to land on the same file
# `_check_status_merged` considers authoritative. Before this, the dock
# used `effective_config_path` which failed closed on multiple project
# tiers and fell back to the lowest global `path_template` — sending
# users to `~/.pi/agent/mcp.json` when the status check said `.mcp.json`
# was driving Pi. These tests pin the new facade's last-wins behavior.

func test_authoritative_tier_path_returns_latest_project_tier() -> void:
	## F-3-4 (algorithm): two project tiers, both containing godot-ai, must
	## resolve to the LATEST tier (matching F2 status semantics). Tested
	## directly via `McpJsonStrategy.authoritative_tier_path` because the
	## public facade goes through `ClientRegistry.get_by_id` which only
	## knows about real registered clients; the synthetic
	## `_make_merged_json_client` has a `merged_test` id that's not
	## registered.
	var scratch := _scratch_dir.path_join("f34_latest_project")
	DirAccess.make_dir_recursive_absolute(scratch)
	_write_project_tier(scratch, ".pi/mcp.json", {"url": "http://127.0.0.1:9999/mcp"})
	var latest_path := _write_project_tier(scratch, ".mcp.json", {"url": "http://127.0.0.1:8000/mcp"})
	var client := _make_merged_json_client(PackedStringArray([scratch.path_join("global.json")]))
	var auth_path: String = McpJsonStrategy.authoritative_tier_path(
		client, McpClientConfigurator.SERVER_NAME, PackedStringArray([scratch])
	)
	assert_eq(auth_path, latest_path, "must return the latest project tier (F-3-4 last-wins); got: %s" % auth_path)

func test_authoritative_tier_path_falls_back_to_highest_global_tier() -> void:
	## F-3-4 (algorithm): no project tier, multiple global tiers with the
	## entry — the last-iterated-wins global tier wins (same loop pattern
	## as `manual_target_details`).
	var scratch := _scratch_dir.path_join("f34_latest_global")
	DirAccess.make_dir_recursive_absolute(scratch)
	var lower := scratch.path_join("low.json")
	var higher := scratch.path_join("high.json")
	_write_raw_json(lower, "{\n\t\"mcpServers\": {\n\t\t\"" + McpClientConfigurator.SERVER_NAME + "\": {\"url\": \"http://127.0.0.1:8000/mcp\"}\n\t}\n}\n")
	_write_raw_json(higher, "{\n\t\"mcpServers\": {\n\t\t\"" + McpClientConfigurator.SERVER_NAME + "\": {\"url\": \"http://127.0.0.1:8000/mcp\"}\n\t}\n}\n")
	var client := _make_merged_json_client(PackedStringArray([lower, higher]))
	var auth_path: String = McpJsonStrategy.authoritative_tier_path(
		client, McpClientConfigurator.SERVER_NAME, PackedStringArray()
	)
	assert_eq(auth_path, higher, "must return the last-iterated global tier (F-3-4); got: %s" % auth_path)
	assert_true(FileAccess.file_exists(auth_path), "returned path must exist; got: %s" % auth_path)


func test_authoritative_tier_path_returns_empty_when_no_entry_anywhere() -> void:
	## F-3-4 (algorithm): no project tier, no entry in any global tier —
	## helper returns "" and lets the facade decide the fallback
	## (`path_template`).
	var scratch := _scratch_dir.path_join("f34_no_entry")
	DirAccess.make_dir_recursive_absolute(scratch)
	var lower := scratch.path_join("low.json")
	var higher := scratch.path_join("high.json")
	_write_raw_json(lower, "{\n\t\"mcpServers\": {}\n}\n")
	_write_raw_json(higher, "{\n\t\"mcpServers\": {}\n}\n")
	var client := _make_merged_json_client(PackedStringArray([lower, higher]))
	var auth_path: String = McpJsonStrategy.authoritative_tier_path(
		client, McpClientConfigurator.SERVER_NAME, PackedStringArray()
	)
	assert_eq(auth_path, "", "must return empty when no entry anywhere; got: %s" % auth_path)


func test_effective_authoritative_path_facade_wires_through_for_registered_client() -> void:
	## F-3-4 (wiring): the public facade must look up the client via
	## `ClientRegistry.get_by_id` and return a non-empty string for a
	## registered client. Either the authoritative tier (if Pi's merge
	## paths exist on disk) or the `path_template` fallback is acceptable
	## here — we test the wiring, not Pi's specific disk state.
	var client: McpClient = McpClientRegistry.get_by_id("pi")
	assert_true(client != null, "pi must be a registered client; got null")
	var auth_path: String = McpClientConfigurator.effective_authoritative_path("pi")
	assert_false(auth_path.is_empty(), "facade must return non-empty for registered client; got empty")
	assert_eq(McpClientConfigurator.effective_authoritative_path("definitely_not_registered"), "")


# ----- external cwd EditorSetting + configure caveat (F1) -----


const _SETTING_EXTERNAL_CLIENT_CWD_KEY := "godot_ai/external_client_cwd"


func _with_external_cwd_setting(value: String, body: Callable) -> void:
	## Snapshot-restore wrapper for the `godot_ai/external_client_cwd` setting.
	## Saves the prior value + presence flag, sets the new value, runs `body`,
	## then restores — even if `body` fails. Inline pattern mirrors the
	## port/client_scope dance at the top of the suite without needing a
	## `defer_call` (the test base class has none).
	var es := EditorInterface.get_editor_settings()
	if es == null:
		body.call()
		return
	var had_setting := es.has_setting(_SETTING_EXTERNAL_CLIENT_CWD_KEY)
	var prior: Variant = null
	if had_setting:
		prior = es.get_setting(_SETTING_EXTERNAL_CLIENT_CWD_KEY)
	es.set_setting(_SETTING_EXTERNAL_CLIENT_CWD_KEY, value)
	# Warm the snapshot so `_editor_setting_lookup` returns the new value to any
	# thread that consults the snapshot afterwards.
	McpClientConfigurator._editor_setting_lookup(_SETTING_EXTERNAL_CLIENT_CWD_KEY)
	body.call()
	if had_setting:
		es.set_setting(_SETTING_EXTERNAL_CLIENT_CWD_KEY, prior)
	else:
		es.erase(_SETTING_EXTERNAL_CLIENT_CWD_KEY)
	McpClientConfigurator._editor_setting_lookup(_SETTING_EXTERNAL_CLIENT_CWD_KEY)


func test_capture_project_roots_includes_external_client_cwd() -> void:
	## Codex F1: when `godot_ai/external_client_cwd` is set, `capture_project_roots`
	## includes that directory in its returned roots so project overrides there are
	## actually probed instead of silently shadowed a global-tier write.
	var scratch := _scratch_dir.path_join("f1_external_cwd")
	DirAccess.make_dir_recursive_absolute(scratch)
	_with_external_cwd_setting(scratch, func():
		var roots := McpClientConfigurator.capture_project_roots()
		var found := false
		for r in roots:
			if r == scratch:
				found = true
				break
		assert_true(found, "capture_project_roots must include %s when the setting is set; got %s" % [scratch, str(roots)])
	)


func test_configure_merged_caveat_when_external_unset() -> void:
	## Codex F1: when a successful configure can't see any project override AND
	## the user hasn't told us the external cwd, the result message must include
	## the actionable caveat instead of a bare "configured".
	_with_external_cwd_setting("", func():
		var scratch := _scratch_dir.path_join("f1_caveat_unset")
		DirAccess.make_dir_recursive_absolute(scratch)
		var global_path := scratch.path_join("global.json")
		_write_global_tier(global_path, {"url": "http://127.0.0.1:8000/mcp"})

		var client := _make_merged_json_client(PackedStringArray([global_path]))
		var result := McpJsonStrategy.configure(
			client,
			McpClientConfigurator.SERVER_NAME,
			"http://127.0.0.1:8000/mcp",
			{},
			PackedStringArray(),
		)
		assert_eq(result.get("status"), "ok")
		var msg: String = result.get("message", "")
		assert_true(
			msg.contains("external_client_cwd"),
			"result message must carry the F1 caveat when the setting is empty; got: %s" % msg,
		)
	)


func test_configure_merged_caveat_absent_when_external_set() -> void:
	## With the external cwd explicitly set, the user has acknowledged the
	## potential blind spot — no need to nag on every configure. Result message
	## stays the standard `configured_message` without the caveat.
	var scratch := _scratch_dir.path_join("f1_caveat_set")
	DirAccess.make_dir_recursive_absolute(scratch)
	var global_path := scratch.path_join("global.json")
	_write_global_tier(global_path, {"url": "http://127.0.0.1:8000/mcp"})
	_with_external_cwd_setting(scratch, func():
		var client := _make_merged_json_client(PackedStringArray([global_path]))
		var result := McpJsonStrategy.configure(
			client,
			McpClientConfigurator.SERVER_NAME,
			"http://127.0.0.1:8000/mcp",
			{},
			PackedStringArray(),
		)
		assert_eq(result.get("status"), "ok")
		var msg: String = result.get("message", "")
		assert_false(
			msg.contains("external_client_cwd"),
			"caveat must NOT appear when the user has set the cwd; got: %s" % msg,
		)
	)


# ----- token-preserving remove + refuse lossy ints (F5) -----


func _write_raw_json(path: String, body: String) -> void:
	## Write `body` verbatim to `path` so the test can use literals that JSON
	## round-tripping would normalise (different whitespace, key order, etc.).
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var f := FileAccess.open(path, FileAccess.WRITE)
	assert_true(f != null, "failed to open %s for writing" % path)
	if f != null:
		f.store_string(body)
		f.close()


func _read_raw_json(path: String) -> String:
	var f := FileAccess.open(path, FileAccess.READ)
	assert_true(f != null, "failed to open %s for reading" % path)
	var content := ""
	if f != null:
		content = f.get_as_text()
		f.close()
	return content


func test_json_strategy_remove_preserves_unrelated_integers_above_2_53() -> void:
	## Codex F5 (simple path): a JSON file containing an integer above 2^53 must
	## come back byte-for-byte identical (modulo the removed entry block) after
	## Remove, even though Godot's JSON.parse stores the value as a lossy float.
	var scratch := _scratch_dir.path_join("f5_simple_preserve")
	DirAccess.make_dir_recursive_absolute(scratch)
	var path := scratch.path_join("big_id.json")
	# `bigId` is one above 2^53 — Godot parses it to an imprecise float that
	# `_narrow_integral_numbers` would NOT round-trip back to a literal. A
	# re-serialising Remove would emit `9.007199254740993e+15` or similar.
	var body := (
		"{\n"
		+ "\t\"settings\": {\n"
		+ "\t\t\"bigId\": 9007199254740993,\n"
		+ "\t\t\"keep\": \"value\"\n"
		+ "\t},\n"
		+ "\t\"mcpServers\": {\n"
		+ "\t\t\"" + McpClientConfigurator.SERVER_NAME + "\": {\"url\": \"http://127.0.0.1:8000/mcp\"}\n"
		+ "\t}\n"
		+ "}\n"
	)
	_write_raw_json(path, body)
	var client := _make_test_json_client(path)
	var result := McpJsonStrategy.remove(client, McpClientConfigurator.SERVER_NAME)
	assert_eq(result.get("status"), "ok", "remove must succeed; got %s" % result.get("message", ""))
	var after := _read_raw_json(path)
	assert_true(after.contains('"bigId": 9007199254740993'), "bigId literal must survive byte-for-byte; got: %s" % after)
	assert_true(after.contains('"keep": "value"'), "unrelated setting must survive; got: %s" % after)
	assert_false(after.contains('"bigId": 9.00719925474099'), "bigId must NOT be re-emitted as a float literal; got: %s" % after)


func test_json_strategy_pi_merge_remove_preserves_unrelated_integers_above_2_53() -> void:
	## Same coverage as the simple path, but for the merge-tier Remove path.
	var scratch := _scratch_dir.path_join("f5_merge_preserve")
	DirAccess.make_dir_recursive_absolute(scratch)
	var highest := scratch.path_join("highest.json")
	var lowest := scratch.path_join("lowest.json")
	# Highest tier carries our server + an unrelated lossy integer.
	_write_raw_json(highest, "{\n\t\"mcpServers\": {\n\t\t\"" + McpClientConfigurator.SERVER_NAME + "\": {\"url\": \"http://127.0.0.1:8000/mcp\"}\n\t},\n\t\"bigId\": 9007199254740993\n}\n")
	# Lowest tier has nothing relevant — kept to verify it's untouched.
	_write_raw_json(lowest, "{\n\t\"mcpServers\": {}\n}\n")
	var client := _make_merged_json_client(PackedStringArray([lowest, highest]))
	var result := McpJsonStrategy.remove(client, McpClientConfigurator.SERVER_NAME)
	assert_eq(result.get("status"), "ok", "merge-remove must succeed; got %s" % result.get("message", ""))
	var highest_after := _read_raw_json(highest)
	assert_true(highest_after.contains('"bigId": 9007199254740993'), "highest tier bigId literal must survive; got: %s" % highest_after)
	assert_false(highest_after.contains(McpClientConfigurator.SERVER_NAME), "our server entry must be removed from highest tier")
	var lowest_after := _read_raw_json(lowest)
	assert_eq(lowest_after, "{\n\t\"mcpServers\": {}\n}\n", "lowest tier must be untouched")


func test_json_strategy_pi_merge_remove_omits_only_target_entry() -> void:
	## A file with our entry plus several unrelated keys; Remove must produce a
	## file whose every other key is byte-for-byte identical to what we wrote.
	var scratch := _scratch_dir.path_join("f5_merge_only_target")
	DirAccess.make_dir_recursive_absolute(scratch)
	var tier := scratch.path_join("only_target.json")
	var body := (
		"{\n"
		+ "\t\"mcpServers\": {\n"
		+ "\t\t\"keep-me\": {\"url\": \"http://other/\"},\n"
		+ "\t\t\"" + McpClientConfigurator.SERVER_NAME + "\": {\"url\": \"http://127.0.0.1:8000/mcp\"}\n"
		+ "\t},\n"
		+ "\t\"alpha\": 1,\n"
		+ "\t\"beta\": \"two\"\n"
		+ "}\n"
	)
	_write_raw_json(tier, body)
	var client := _make_merged_json_client(PackedStringArray([tier]))
	var result := McpJsonStrategy.remove(client, McpClientConfigurator.SERVER_NAME)
	assert_eq(result.get("status"), "ok")
	var after := _read_raw_json(tier)
	assert_true(after.contains('"keep-me"'), "unrelated server must survive; got: %s" % after)
	assert_true(after.contains('"alpha": 1'), "unrelated key must survive; got: %s" % after)
	assert_true(after.contains('"beta": "two"'), "unrelated key must survive; got: %s" % after)
	assert_false(after.contains(McpClientConfigurator.SERVER_NAME), "our server entry must be gone")


func test_json_strategy_configure_refuses_when_file_has_lossy_numbers() -> void:
	## F5 (simple path): configure must fail closed when the file contains an
	## integer above 2^53, and the file must be byte-for-byte unchanged.
	var scratch := _scratch_dir.path_join("f5_simple_refuse")
	DirAccess.make_dir_recursive_absolute(scratch)
	var path := scratch.path_join("lossy.json")
	var body := (
		"{\n"
		+ "\t\"bigId\": 9007199254740993,\n"
		+ "\t\"mcpServers\": {\n"
		+ "\t\t\"" + McpClientConfigurator.SERVER_NAME + "\": {\"url\": \"http://127.0.0.1:9000/mcp\"}\n"
		+ "\t}\n"
		+ "}\n"
	)
	_write_raw_json(path, body)
	var client := _make_test_json_client(path)
	var result := McpJsonStrategy.configure(client, McpClientConfigurator.SERVER_NAME, "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "error", "configure must refuse a lossy file; got %s" % result.get("message", ""))
	assert_true(
		str(result.get("message", "")).contains("2^53") or str(result.get("message", "")).contains("imprecise"),
		"refusal message must explain why; got: %s" % result.get("message", ""),
	)
	assert_eq(_read_raw_json(path), body, "the file must NOT be mutated on refusal")


func test_json_strategy_pi_merge_configure_refuses_when_file_has_lossy_numbers() -> void:
	## F5 (merge path): same refusal contract as the simple path.
	var scratch := _scratch_dir.path_join("f5_merge_refuse")
	DirAccess.make_dir_recursive_absolute(scratch)
	var tier := scratch.path_join("lossy.json")
	var body := (
		"{\n"
		+ "\t\"bigId\": 9007199254740993,\n"
		+ "\t\"mcpServers\": {\n"
		+ "\t\t\"" + McpClientConfigurator.SERVER_NAME + "\": {\"url\": \"http://127.0.0.1:9000/mcp\"}\n"
		+ "\t}\n"
		+ "}\n"
	)
	_write_raw_json(tier, body)
	var client := _make_merged_json_client(PackedStringArray([tier]))
	var result := McpJsonStrategy.configure(client, McpClientConfigurator.SERVER_NAME, "http://127.0.0.1:8000/mcp")
	assert_eq(result.get("status"), "error", "merge-configure must refuse a lossy tier; got %s" % result.get("message", ""))
	assert_eq(_read_raw_json(tier), body, "the tier must NOT be mutated on refusal")


func test_text_remove_server_entry_is_byte_for_byte_outside_target() -> void:
	## Direct coverage of the new helper. Whole bytes outside the entry block
	## (including whitespace, comments-shape unused keys, and a literal above
	## 2^53) must survive verbatim.
	var helper := McpJsonStrategy
	var body := (
		"{\n"
		+ "\t\"settings\": {\"bigId\": 9007199254740993},\n"
		+ "\t\"mcpServers\": {\n"
		+ "\t\t\"keep\": {\"url\": \"http://other/\"},\n"
		+ "\t\t\"" + McpClientConfigurator.SERVER_NAME + "\": {\"url\": \"http://127.0.0.1:8000/mcp\"}\n"
		+ "\t}\n"
		+ "}\n"
	)
	var updated: String = helper._text_remove_server_entry(body, PackedStringArray(["mcpServers"]), McpClientConfigurator.SERVER_NAME)
	assert_false(updated.contains(McpClientConfigurator.SERVER_NAME), "entry must be removed")
	assert_true(updated.contains('"bigId": 9007199254740993'), "lossy integer literal must survive; got: %s" % updated)
	assert_true(updated.contains('"keep": {"url": "http://other/"}'), "unrelated entry must survive verbatim; got: %s" % updated)
	# The result must still parse as valid JSON.
	var parsed = JSON.parse_string(updated)
	assert_true(parsed is Dictionary, "result must remain valid JSON")
	assert_false((parsed as Dictionary)["mcpServers"].has(McpClientConfigurator.SERVER_NAME), "our server must not appear")


# ----- F5 scanner regression: middle-position + sibling-collision coverage -----
# The first F5 round's byte-surgery only exercised first/last positions and a
# single top-level container. Codex review (second round) confirmed two latent
# bugs in `_text_remove_server_entry`:
#   (a) middle-position entries produced `"x"}"y"` with no separator because
#       both leading and trailing commas were trimmed unconditionally;
#   (b) `_find_key_at_container_depth` kept scanning past a closed target
#       container, so a later sibling container at the same level (e.g. an
#       `extensions` block after `mcpServers`) re-balanced the depth counter
#       to 0 and any same-named key in that sibling was picked up — silent
#       data loss. The following legs pin both fixes.

func test_text_remove_server_entry_middle_position_removes_only_target() -> void:
	## F5 (round 2, bug a): a middle-position entry must delete ONLY its own
	## bytes + the trailing comma. The previous-implementation output was
	## `{"a": {...}"b": {...}}` (invalid JSON, comma between siblings gone).
	var helper := McpJsonStrategy
	var body := '{"mcpServers": {"a": {"command": "x"}, "' + McpClientConfigurator.SERVER_NAME + '": {"command": "y"}, "b": {"command": "z"}}}'
	var updated: String = helper._text_remove_server_entry(body, PackedStringArray(["mcpServers"]), McpClientConfigurator.SERVER_NAME)
	# Result must remain valid JSON and keep BOTH siblings.
	var parsed: Variant = JSON.parse_string(updated)
	assert_true(parsed is Dictionary, "middle-position removal must yield valid JSON; got: %s" % updated)
	assert_true((parsed as Dictionary)["mcpServers"].has("a"), "'a' sibling must survive; got: %s" % updated)
	assert_true((parsed as Dictionary)["mcpServers"].has("b"), "'b' sibling must survive; got: %s" % updated)
	assert_false((parsed as Dictionary)["mcpServers"].has(McpClientConfigurator.SERVER_NAME), "target must be gone; got: %s" % updated)
	# Spot-check the exact produced bytes — no missing separator.
	assert_true(updated.contains('"a": {"command": "x"}, "b"'), "comma between siblings must survive; got: %s" % updated)


func test_text_remove_server_entry_middle_position_preserves_unrelated_lossy_int() -> void:
	## F5 (round 2, combined): middle-position removal must NOT corrupt an
	## unrelated integer above 2^53 anywhere else in the file. This is the
	## real-world F5 scenario combined with the new bug-a fix.
	var helper := McpJsonStrategy
	var body := (
		"{\n"
		+ "\t\"settings\": {\"bigId\": 9007199254740993},\n"
		+ "\t\"mcpServers\": {\n"
		+ "\t\t\"a\": {\"command\": \"x\"},\n"
		+ "\t\t\"" + McpClientConfigurator.SERVER_NAME + "\": {\"command\": \"y\"},\n"
		+ "\t\t\"b\": {\"command\": \"z\"}\n"
		+ "\t}\n"
		+ "}\n"
	)
	var updated: String = helper._text_remove_server_entry(body, PackedStringArray(["mcpServers"]), McpClientConfigurator.SERVER_NAME)
	assert_true(updated.contains('"bigId": 9007199254740993'), "lossy integer literal must survive byte-for-byte; got: %s" % updated)
	assert_false(updated.contains('"bigId": 9.00719925474099'), "lossy integer must NOT be re-emitted as float; got: %s" % updated)
	# Verify the sibling separator (comma between 'a' and 'b') survives.
	# Note: the input has a newline+tab between the comma and the next key's
	# quote, so we check the parsed JSON shape rather than a substring of the
	# raw bytes.
	var parsed2: Variant = JSON.parse_string(updated)
	assert_true(parsed2 is Dictionary, "result must be valid JSON; got: %s" % updated)
	var mcpServers2: Dictionary = (parsed2 as Dictionary)["mcpServers"]
	assert_true(mcpServers2.has("a"), "'a' sibling must survive; got: %s" % updated)
	assert_true(mcpServers2.has("b"), "'b' sibling must survive; got: %s" % updated)
	assert_false(mcpServers2.has(McpClientConfigurator.SERVER_NAME), "target must be gone; got: %s" % updated)
	# Spot-check: the comma between siblings appears in the raw text — proves
	# the middle-position comma wasn't double-trimmed.
	assert_true(updated.contains(','), "at least one comma must remain between siblings; got: %s" % updated)


func test_text_remove_server_entry_target_container_has_no_match_returns_unchanged() -> void:
	## F5 (round 2, bug b): if the target container doesn't hold the entry, the
	## scanner must NOT fall through to a later sibling container at the same
	## level. Without the inner_depth < 0 guard, a same-named key in e.g. an
	## `extensions` block would be silently deleted.
	var helper := McpJsonStrategy
	var body := '{"mcpServers": {"other": {}}, "extensions": {"' + McpClientConfigurator.SERVER_NAME + '": {"pinned": true}}}'
	var updated: String = helper._text_remove_server_entry(body, PackedStringArray(["mcpServers"]), McpClientConfigurator.SERVER_NAME)
	assert_eq(updated, body, "no match in target container must be a no-op; got: %s" % updated)
	# And critically: extensions." + SERVER_NAME must STILL exist.
	assert_true(updated.contains('"extensions": {'), "extensions block must survive; got: %s" % updated)
	assert_true(updated.contains('"extensions": {"' + McpClientConfigurator.SERVER_NAME + '":'), "extensions." + McpClientConfigurator.SERVER_NAME + " must survive (sibling not deleted); got: %s" % updated)


func test_text_remove_server_entry_sibling_collision_deletes_only_target() -> void:
	## F5 (round 2, combined): when the entry exists in BOTH the target
	## container AND a later sibling container, only the target one must be
	## deleted. The inner_depth < 0 guard prevents the scanner from re-entering
	## the sibling after the target container closes.
	var helper := McpJsonStrategy
	var body := '{"mcpServers": {"' + McpClientConfigurator.SERVER_NAME + '": {"url": "http://127.0.0.1:8000/mcp"}, "keep": {"url": "http://other/"}}, "extensions": {"' + McpClientConfigurator.SERVER_NAME + '": {"pinned": true}}}'
	var updated: String = helper._text_remove_server_entry(body, PackedStringArray(["mcpServers"]), McpClientConfigurator.SERVER_NAME)
	var parsed: Variant = JSON.parse_string(updated)
	assert_true(parsed is Dictionary, "result must be valid JSON; got: %s" % updated)
	assert_false((parsed as Dictionary)["mcpServers"].has(McpClientConfigurator.SERVER_NAME), "target container's entry must be gone; got: %s" % updated)
	assert_true((parsed as Dictionary)["mcpServers"].has("keep"), "sibling key inside mcpServers must survive; got: %s" % updated)
	assert_true((parsed as Dictionary)["extensions"].has(McpClientConfigurator.SERVER_NAME), "extensions." + McpClientConfigurator.SERVER_NAME + " must SURVIVE (sibling collision guard); got: %s" % updated)


func test_text_remove_server_entry_whitespace_before_trailing_comma() -> void:
	## Codex round 4: when the target entry is FIRST in its container AND
	## there's whitespace between its value and the trailing comma (e.g.
	## `"godot-ai":{}   ,"other":{}`), the trailing-comma detector must
	## skip the whitespace. Without the fix, `had_trailing_comma` stays
	## false, no leading comma is consumed (because there isn't one for a
	## first-position entry), and the result has a dangling comma at the
	## start of the container — invalid JSON.
	var helper := McpJsonStrategy
	var body := '{"mcpServers":{"' + McpClientConfigurator.SERVER_NAME + '":{}   ,"other":{}}}'
	var updated: String = helper._text_remove_server_entry(body, PackedStringArray(["mcpServers"]), McpClientConfigurator.SERVER_NAME)
	var parsed: Variant = JSON.parse_string(updated)
	assert_true(parsed is Dictionary, "result must be valid JSON; got: %s" % updated)
	var mcp: Dictionary = (parsed as Dictionary)["mcpServers"]
	assert_false(mcp.has(McpClientConfigurator.SERVER_NAME), "target entry must be removed; got: %s" % updated)
	assert_true(mcp.has("other"), "sibling must survive; got: %s" % updated)
	assert_false(updated.contains("  ,"), "leading whitespace+comma artifact must not survive; got: %s" % updated)
	assert_false(updated.contains(",\"other\":") and updated.find(",\"other\":") > updated.find("\"mcpServers\":"), "no leading comma before other; got: %s" % updated)


func test_text_remove_server_entry_whitespace_before_trailing_comma_middle_position() -> void:
	## Codex round 4 (combined with F5 round 2 bug a): middle-position entry
	## with whitespace before its trailing comma must also still consume
	## that comma. Catches a future refactor that mishandles the
	## whitespace-skip path.
	var helper := McpJsonStrategy
	var body := '{"mcpServers":{"a":1,"' + McpClientConfigurator.SERVER_NAME + '":2   ,"b":3}}'
	var updated: String = helper._text_remove_server_entry(body, PackedStringArray(["mcpServers"]), McpClientConfigurator.SERVER_NAME)
	var parsed: Variant = JSON.parse_string(updated)
	assert_true(parsed is Dictionary, "result must be valid JSON; got: %s" % updated)
	var mcp: Dictionary = (parsed as Dictionary)["mcpServers"]
	assert_true(mcp.has("a"), "'a' must survive; got: %s" % updated)
	assert_true(mcp.has("b"), "'b' must survive; got: %s" % updated)
	assert_false(mcp.has(McpClientConfigurator.SERVER_NAME), "target must be gone; got: %s" % updated)
	# Belt-and-braces: a single comma between a and b.
	assert_eq(updated.count(","), 1, "exactly one comma must remain between 'a' and 'b'; got: %s" % updated)


# ----- F-3-6: UTF-8 BOM skip -----
# Windows editors (Notepad, some VSCode configs) save JSON with a leading
# UTF-8 BOM (U+FEFF, bytes 0xEF 0xBB 0xBF). `_read_file_text` strips the BOM
# only from the parse copy, leaving it in `original_text`. Before F-3-6,
# `_text_remove_server_entry` only skipped JSON whitespace, so the cursor
# landed on the BOM byte 0xEF and the `{` check failed — Remove silently
# left the entry in place. F-3-6 makes the scanner also skip the BOM. The
# BOM itself must stay in the file (byte-survival F5 contract).

func test_text_remove_server_entry_skips_utf8_bom() -> void:
	## F-3-6 (single entry): file with leading BOM must have its entry
	## removed AND the BOM preserved in the resulting file.
	var helper := McpJsonStrategy
	var body := "﻿" + '{"mcpServers": {"' + McpClientConfigurator.SERVER_NAME + '": {"url": "http://127.0.0.1:8000/mcp"}}}'
	var updated: String = helper._text_remove_server_entry(body, PackedStringArray(["mcpServers"]), McpClientConfigurator.SERVER_NAME)
	assert_true(updated.begins_with("﻿"), "BOM must survive byte-for-byte; got first bytes: %s" % updated.substr(0, 8))
	assert_false(updated.contains(McpClientConfigurator.SERVER_NAME), "entry must be removed; got: %s" % updated)
	# Strip the BOM before parsing — GDScript's `JSON.parse_string` rejects a
	# leading BOM. This mirrors what `_read_file_text` does for the parse copy.
	var parse_copy: String = updated
	if parse_copy.begins_with("﻿"):
		parse_copy = parse_copy.substr(1)
	var parsed: Variant = JSON.parse_string(parse_copy)
	assert_true(parsed is Dictionary, "result must be valid JSON; got: %s" % updated)


func test_text_remove_server_entry_bom_with_middle_position_entry() -> void:
	## F-3-6 + F5 round 2 bug-a: middle-position removal must still preserve
	## the sibling separator, even with a leading BOM. Catches regressions
	## where a future refactor to the root-skip block re-orders the BOM
	## check ahead of the cursor advance.
	var helper := McpJsonStrategy
	var body := "﻿" + '{"mcpServers": {"a": {"command": "x"}, "' + McpClientConfigurator.SERVER_NAME + '": {"command": "y"}, "b": {"command": "z"}}}'
	var updated: String = helper._text_remove_server_entry(body, PackedStringArray(["mcpServers"]), McpClientConfigurator.SERVER_NAME)
	assert_true(updated.begins_with("﻿"), "BOM must survive; got: %s" % updated.substr(0, 8))
	# Strip the BOM before parsing (parser can't handle it).
	var parse_copy: String = updated
	if parse_copy.begins_with("﻿"):
		parse_copy = parse_copy.substr(1)
	var parsed: Variant = JSON.parse_string(parse_copy)
	assert_true(parsed is Dictionary, "result must be valid JSON; got: %s" % updated)
	var mcp: Dictionary = (parsed as Dictionary)["mcpServers"]
	assert_true(mcp.has("a"), "'a' sibling must survive; got: %s" % updated)
	assert_true(mcp.has("b"), "'b' sibling must survive; got: %s" % updated)
	assert_false(mcp.has(McpClientConfigurator.SERVER_NAME), "target must be gone; got: %s" % updated)
	assert_true(updated.contains(','), "comma between siblings must survive; got: %s" % updated)


func test_text_remove_server_entry_bom_no_match_returns_unchanged() -> void:
	## F-3-6 safe no-op: a file with BOM but no godot-ai entry must come back
	## byte-for-byte unchanged (no spurious mutation).
	var helper := McpJsonStrategy
	var body := "﻿" + '{"mcpServers": {"other": {"command": "x"}}}'
	var updated: String = helper._text_remove_server_entry(body, PackedStringArray(["mcpServers"]), McpClientConfigurator.SERVER_NAME)
	assert_eq(updated, body, "no-op must leave file byte-for-byte identical; got: %s" % updated)


# ----- post-update migration ownership -----


func test_launch_mentions_godot_ai_recognizes_our_launch_shapes_only() -> void:
	assert_true(McpClient.launch_mentions_godot_ai("uvx --from godot-ai==3.2.4 godot-ai"))
	assert_true(McpClient.launch_mentions_godot_ai("/x/bin/godot-ai attach"))
	assert_true(McpClient.launch_mentions_godot_ai("C:\\Tools\\godot-ai.exe attach"))
	assert_true(McpClient.launch_mentions_godot_ai("python -m godot_ai"))
	assert_true(McpClient.launch_mentions_godot_ai("uvx godot-ai==4.0.0"))
	assert_false(McpClient.launch_mentions_godot_ai("/usr/bin/python3 my_server.py"))
	## Mentions that are not launches: a docs URL, a project directory, a name.
	assert_false(McpClient.launch_mentions_godot_ai("node server.js https://example.com/godot-ai/docs"))
	assert_false(McpClient.launch_mentions_godot_ai("/home/me/projects/godot-ai/run.sh"))
	assert_false(McpClient.launch_mentions_godot_ai("my-godot-ai-proxy --port 1"))
	assert_false(McpClient.launch_mentions_godot_ai("godot-ai-helper"))
	assert_false(McpClient.launch_mentions_godot_ai(""))
	## Structured values: a path with spaces stays whole; a URI is never an executable.
	assert_true(McpClient.launch_values_mention_godot_ai(
		PackedStringArray(["C:\\Program Files\\Godot AI\\godot-ai.exe", "attach"])
	))
	assert_true(McpClient.launch_values_mention_godot_ai(PackedStringArray(["/opt/godot ai/bin/godot-ai"])))
	assert_false(McpClient.launch_values_mention_godot_ai(PackedStringArray(["https://example.com/godot-ai"])))
	assert_false(McpClient.launch_values_mention_godot_ai(PackedStringArray(["curl", "http://x/godot-ai/"])))
	assert_false(McpClient.launch_mentions_godot_ai("node https://example.com/godot-ai"))


func test_json_mismatch_reports_whether_the_existing_entry_is_ours() -> void:
	## The post-update major migration rewrites a mismatched entry only when it
	## launches Godot AI; a foreign command under our name must read as not owned.
	var client := McpClient.new()
	client.id = "ownership_test"
	client.display_name = "Ownership Test"
	client.config_type = "json"
	client.server_key_path = PackedStringArray(["mcpServers"])
	client.command_shape = McpClient.CommandShape.FLAT
	var launch := {"ok": true, "command": "/x/bin/uvx", "args": ["--from", "godot-ai==4.0.0", "godot-ai", "attach"]}
	var foreign := McpJsonStrategy._entry_status_details(
		client, {"command": "/usr/bin/python3", "args": ["my_server.py"]}, "http://x", launch
	)
	assert_eq(int(foreign.get("status", -1)), McpClient.Status.CONFIGURED_MISMATCH)
	assert_false(bool(foreign.get("owned", true)), "a foreign command is not ours to rewrite")
	var stale := McpJsonStrategy._entry_status_details(
		client, {"command": "/x/bin/uvx", "args": ["--from", "godot-ai==3.2.4", "godot-ai", "attach"]}, "http://x", launch
	)
	assert_eq(int(stale.get("status", -1)), McpClient.Status.CONFIGURED_MISMATCH)
	assert_true(bool(stale.get("owned", false)), "a stale Godot AI pin is ours to repin")
	var current := McpJsonStrategy._entry_status_details(
		client, {"command": "/x/bin/uvx", "args": launch["args"]}, "http://x", launch
	)
	assert_eq(int(current.get("status", -1)), McpClient.Status.CONFIGURED)
	## Our own name inside the entry (or as its key) must never count as a launch.
	var named := McpJsonStrategy._entry_status_details(
		client, {"name": "godot-ai", "command": "/usr/bin/python3", "args": ["srv.py"]}, "http://x", launch
	)
	assert_false(bool(named.get("owned", true)), "the entry name is not a launch")
	assert_eq(
		McpClient.entry_launch_values({"name": "godot-ai", "command": "x", "args": ["a", 1]}),
		PackedStringArray(["x", "a", "1"]),
	)
	var url_entry := McpJsonStrategy._entry_status_details(
		client, {"command": "node", "args": ["https://example.com/godot-ai"]}, "http://x", launch
	)
	assert_false(bool(url_entry.get("owned", true)), "a URL ending in our name is not a launch")
	var spaced := McpJsonStrategy._entry_status_details(
		client, {"command": "C:\\Program Files\\Godot AI\\godot-ai.exe", "args": ["attach"]}, "http://x", launch
	)
	assert_true(bool(spaced.get("owned", false)), "a Windows path with spaces is ours")
	var docs_link := McpJsonStrategy._entry_status_details(
		client,
		{"command": "node", "args": ["server.js", "https://example.com/godot-ai/docs"]},
		"http://x",
		launch,
	)
	assert_false(bool(docs_link.get("owned", true)), "a URL containing our name is not a launch")


func test_codebuddy_descriptor_and_stdio_entry() -> void:
	var c := McpClientRegistry.get_by_id("codebuddy")
	assert_true(c != null, "CodeBuddy must be registered")
	assert_eq(c.display_name, "CodeBuddy")
	assert_eq(c.config_type, "json")
	assert_eq(c.path_template.get("unix"), "~/.codebuddy/mcp.json")
	assert_eq(c.path_template.get("windows"), "$USERPROFILE/.codebuddy/mcp.json")
	assert_eq(c.server_key_path, PackedStringArray(["mcpServers"]))
	var launch := _test_attach_launch()
	var entry := McpJsonStrategy.build_entry(c, "http://unused", {
		"type": "http", "url": "http://old", "headers": {"Authorization": "old"},
		"env": {"USER_SENTINEL": "preserved"}, "description": "My tools",
	}, launch)
	assert_eq(entry.get("type"), "stdio")
	assert_eq(entry.get("command"), launch.get("command"))
	assert_eq(entry.get("args"), launch.get("args"))
	assert_eq(entry.get("env", {}).get("USER_SENTINEL"), "preserved")
	assert_eq(entry.get("description"), "My tools")
	assert_false(entry.has("url"))
	assert_false(entry.has("headers"))
	assert_true(McpJsonStrategy.verify_entry(c, entry, "http://unused", launch))


func test_toml_crlf_reconfigure_and_remove_keep_complete_newlines() -> void:
	var path := _scratch_dir.path_join("crlf_lines.toml")
	var client := _make_test_toml_client(path)
	var source := "[mcp_servers.godot-ai]\r\nurl = \"old\"\r\nenabled = false\r\n"
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(source)
	file.close()
	assert_eq(McpTomlStrategy.configure(client, "godot-ai", "http://127.0.0.1:8000/mcp").get("status"), "ok")
	var written := FileAccess.get_file_as_bytes(path).get_string_from_utf8()
	assert_true(written.ends_with("\n"), "reconfigured CRLF file must not end in bare CR")
	assert_true(written.contains("enabled = false\r\n"), "preserved final assignment keeps CRLF")
	file = FileAccess.open(path, FileAccess.WRITE)
	file.store_string(written + "[other]\r\nkeep = true\r\n")
	file.close()
	assert_eq(McpTomlStrategy.remove(client, "godot-ai").get("status"), "ok")
	written = FileAccess.get_file_as_bytes(path).get_string_from_utf8()
	assert_true(written.ends_with("\n"), "remove keeps a complete final newline")
	assert_true(written.contains("keep = true\r\n"), "foreign final assignment stays intact")
	file = FileAccess.open(path, FileAccess.WRITE)
	file.store_string(source)
	file.close()
	assert_eq(McpTomlStrategy.remove(client, "godot-ai").get("status"), "ok")
	assert_eq(FileAccess.get_file_as_bytes(path).size(), 0, "removing the only section keeps an empty file")


func test_zcode_descriptor_and_stdio_entry() -> void:
	var c := McpClientRegistry.get_by_id("zcode")
	assert_true(c != null, "ZCode must be registered")
	assert_false(
		c.automatic_config_edits,
		"ZCode must stay manual-only: a native write would shadow ~/.agents/mcp.json",
	)
	assert_eq(c.display_name, "ZCode")
	assert_eq(c.config_type, "json")
	assert_eq(c.path_template.get("unix"), "~/.zcode/cli/config.json")
	assert_eq(c.path_template.get("windows"), "$USERPROFILE/.zcode/cli/config.json")
	## ZCode's user-scope native config nests the server map under `mcp.servers`.
	assert_eq(c.server_key_path, PackedStringArray(["mcp", "servers"]))
	assert_true(c.detect_paths.has("~/.zcode"), "ZCode install signal is ~/.zcode")
	var launch := _test_attach_launch()
	var entry := McpJsonStrategy.build_entry(c, "http://unused", {
		"type": "http", "url": "http://old", "headers": {"Authorization": "old"},
		"env": {"USER_SENTINEL": "preserved"}, "enable": false,
	}, launch)
	assert_eq(entry.get("type"), "stdio")
	assert_eq(entry.get("command"), launch.get("command"))
	assert_eq(entry.get("args"), launch.get("args"))
	assert_eq(entry.get("env", {}).get("USER_SENTINEL"), "preserved")
	assert_eq(entry.get("enable"), false, "`enable` is ZCode user-state and must survive")
	assert_false(entry.has("url"))
	assert_false(entry.has("headers"))
	assert_true(McpJsonStrategy.verify_entry(c, entry, "http://unused", launch))


func test_nested_server_map_path_configure_status_remove() -> void:
	## ZCode is the first client whose server map is nested (`mcp.servers`).
	## Pin the whole JSON-strategy round trip so a single-segment assumption
	## cannot silently write where ZCode never reads.
	var path := _scratch_dir.path_join("nested_server_map.json")
	_remove_if_exists(path)
	var client := McpClient.new()
	client.id = "nested_server_map_test"
	client.display_name = "Nested Server Map Test"
	client.config_type = "json"
	client.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	client.server_key_path = PackedStringArray(["mcp", "servers"])
	client.command_shape = McpClient.CommandShape.FLAT
	client.command_transport_key = "type"
	client.command_transport_value = "stdio"
	var launch := _test_attach_launch()
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
	assert_eq(configured.get("status"), "ok", str(configured))
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	assert_true(parsed is Dictionary, "nested configure must write a JSON object")
	assert_true(parsed["mcp"] is Dictionary, "configure must create the `mcp` parent")
	assert_true(parsed["mcp"]["servers"] is Dictionary, "configure must create `mcp.servers`")
	var written: Dictionary = parsed["mcp"]["servers"].get("godot-ai", {})
	assert_eq(written.get("type"), "stdio")
	assert_eq(written.get("command"), launch.get("command"))
	assert_eq(McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch), McpClient.Status.CONFIGURED)
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	assert_eq(removed.get("status"), "ok", str(removed))
	var after: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	assert_false(after["mcp"]["servers"].has("godot-ai"), "remove must drop the nested entry")


func test_manual_command_names_nested_server_map_path() -> void:
	## The manual fallback must name the full dotted map path; rendering only
	## the first segment told ZCode users to add the entry under `mcp`.
	var path := _scratch_dir.path_join("manual_nested_map.json")
	var client := McpClient.new()
	client.id = "manual_nested_map_test"
	client.display_name = "Nested Manual Test"
	client.config_type = "json"
	client.path_template = {"darwin": path, "windows": path, "linux": path, "unix": path}
	client.server_key_path = PackedStringArray(["mcp", "servers"])
	client.command_shape = McpClient.CommandShape.FLAT
	client.command_transport_key = "type"
	client.command_transport_value = "stdio"
	var manual := McpManualCommand.build(client, "godot-ai", "http://unused", path, _test_attach_launch())
	assert_contains(manual, "mcp.servers")
	assert_false(manual.contains('add under "mcp":'), "a nested map must not be named by its first segment")


func test_zcode_configure_is_manual_only_and_preserves_the_agents_fallback() -> void:
	## ZCode skips a scope's ~/.agents/mcp.json entirely once a native .zcode
	## server exists, so an automatic write could silently disable the other
	## servers there. ZCode is manual-only: Configure and Remove return
	## instructions and never create or modify the native file.
	var client := McpClientRegistry.get_by_id("zcode")
	var saved_paths: Dictionary = client.path_template.duplicate(true)
	var native_path := _scratch_dir.path_join("zcode_manual/cli/config.json")
	var fallback_path := _scratch_dir.path_join("zcode_manual/agents/mcp.json")
	var fallback_body := '{\n\t"mcpServers": {\n\t\t"other": {"command": "other-mcp"}\n\t}\n}\n'
	_write_text(fallback_path, fallback_body)
	## Redirect the write target so a regression that drops the manual-only gate
	## edits scratch space instead of the developer's real ~/.zcode config.
	client.path_template = {
		"darwin": native_path, "linux": native_path, "windows": native_path, "unix": native_path,
	}

	var configured := McpClientConfigurator.configure("zcode", "http://127.0.0.1:8000/mcp")
	var removed := McpClientConfigurator.remove("zcode", "http://127.0.0.1:8000/mcp")
	var native_exists := FileAccess.file_exists(native_path)
	var fallback_after := FileAccess.get_file_as_string(fallback_path)

	## An existing empty native map must be left alone too, not seeded.
	_write_text(native_path, '{\n\t"mcp": {\n\t\t"servers": {}\n\t}\n}\n')
	var empty_native_body := FileAccess.get_file_as_string(native_path)
	var configured_again := McpClientConfigurator.configure("zcode", "http://127.0.0.1:8000/mcp")
	var empty_native_after := FileAccess.get_file_as_string(native_path)

	client.path_template = saved_paths
	_remove_if_exists(native_path)
	_remove_if_exists(fallback_path)

	assert_eq(configured.get("status"), "error")
	assert_contains(str(configured.get("message", "")), "manual edit")
	assert_eq(removed.get("status"), "error")
	assert_contains(str(removed.get("message", "")), "manual edit")
	assert_false(native_exists, "manual-only Configure must not create the native .zcode config")
	assert_eq(fallback_after, fallback_body, "the .agents fallback must stay byte-for-byte intact")
	var parsed: Variant = JSON.parse_string(fallback_after)
	assert_true(
		parsed is Dictionary and parsed["mcpServers"].has("other"),
		"the fallback's other server stays effective while no native config exists",
	)
	assert_eq(configured_again.get("status"), "error")
	assert_eq(empty_native_after, empty_native_body, "an existing empty native map must not be seeded")


func test_omp_descriptor_and_stdio_entry() -> void:
	## Oh My Pi reads ~/.omp/agent/mcp.json as typeless FLAT stdio with a
	## first-definition-wins merge. Pin the shape so a future revert to a
	## typed or URL entry fails here instead of at Configure time, and pin
	## the tier data that lets the strategy fold onto omp's actual winner.
	var c := McpClientRegistry.get_by_id("omp")
	assert_true(c != null, "Oh My Pi must be registered")
	assert_eq(c.display_name, "Oh My Pi")
	assert_eq(c.config_type, "json")
	assert_true(c.automatic_config_edits, "omp writes are enabled; ambiguity is handled by the scope gate")
	assert_eq(c.path_template.get("unix"), "~/.omp/agent/mcp.json")
	assert_eq(c.path_template.get("windows"), "$USERPROFILE/.omp/agent/mcp.json")
	assert_eq(c.server_key_path, PackedStringArray(["mcpServers"]))
	assert_true(c.detect_paths.has("~/.omp/agent"), "omp install signal is ~/.omp/agent")
	assert_eq(
		c.get("config_merge_project_paths"),
		PackedStringArray([".omp/mcp.json", ".omp/.mcp.json"]),
		"omp reads .omp/mcp.json first; tiers are declared in read order",
	)
	assert_true(
		bool(c.get("config_merge_first_wins")),
		"omp keeps the first definition; the strategy folds must stop at the earliest defining tier",
	)
	assert_eq(
		c.get("config_scope_globs"),
		PackedStringArray(["~/.omp/profiles/*"]),
		"named profiles relocate the omp user scope",
	)
	assert_eq(c.get("config_denylist_key"), "disabledServers")
	assert_true(
		c.command_transport_key.is_empty(),
		"omp stdio entries must remain typeless",
	)
	var launch := _test_attach_launch()
	var fresh := McpJsonStrategy.build_entry(c, "http://unused", {}, launch)
	assert_eq(fresh.get("command"), launch.get("command"))
	assert_eq(fresh.get("args"), launch.get("args"))
	assert_false(fresh.has("type"), "generated stdio entry must omit `type`")
	assert_eq(fresh.get("enabled"), true, "fresh entry seeds `enabled`")
	assert_eq(fresh.get("timeout"), 300000, "fresh entry seeds a 300s request timeout")
	var entry := McpJsonStrategy.build_entry(c, "http://unused", {
		"type": "http",
		"url": "http://old",
		"headers": {"Authorization": "old"},
		"env": {"USER_SENTINEL": "preserved"},
		"enabled": false,
		"timeout": 600000,
	}, launch)
	assert_eq(entry.get("command"), launch.get("command"))
	assert_eq(entry.get("args"), launch.get("args"))
	assert_eq(entry.get("env", {}).get("USER_SENTINEL"), "preserved")
	assert_eq(entry.get("enabled"), false, "`enabled` is omp user-state and must survive")
	assert_eq(entry.get("timeout"), 600000, "`timeout` is omp user-state and must survive")
	assert_false(entry.has("type"), "a leftover `type` must be scrubbed")
	assert_false(entry.has("url"))
	assert_false(entry.has("headers"))
	assert_true(McpJsonStrategy.verify_entry(c, entry, "http://unused", launch))


func test_omp_configure_updates_effective_entry_first_wins() -> void:
	## #1085: omp keeps the FIRST definition of a duplicated server, so a
	## Configure that landed on the primary file would shadow a compatibility
	## entry's user state (enabled/timeout/env) behind a new definition. The
	## first-wins fold updates the tier that already owns the server instead,
	## and only creates an entry when no tier defines it.
	var client := McpClientRegistry.get_by_id("omp")
	var saved_paths: Dictionary = client.path_template.duplicate(true)
	var saved_merge: Dictionary = client.config_merge_path_templates.duplicate(true)
	var saved_project: PackedStringArray = client.config_merge_project_paths
	var saved_globs: PackedStringArray = client.config_scope_globs
	var base := _scratch_dir.path_join("omp_auto/agent")
	var primary := base.path_join("mcp.json")
	var compatibility := base.path_join(".mcp.json")
	var body := '{"mcpServers":{"godot-ai":{"command":"existing","enabled":true,"timeout":0,"env":{"SENTINEL":"keep"}},"other":{"command":"other"}}}'
	_write_text(compatibility, body)
	client.path_template = {"unix": primary, "windows": primary}
	client.config_merge_path_templates = {
		"unix": PackedStringArray([primary, compatibility]),
		"windows": PackedStringArray([primary, compatibility]),
	}
	client.config_merge_project_paths = PackedStringArray()
	client.config_scope_globs = PackedStringArray()
	var launch := _test_attach_launch()
	var updated := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
	var primary_created := FileAccess.file_exists(primary)
	var compatibility_after := FileAccess.get_file_as_string(compatibility)
	var status := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)
	_write_text(primary, '{"mcpServers":{"godot-ai":{"command":"primary-old","enabled":true,"timeout":1}}}')
	var repinned := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
	var repinned_primary := FileAccess.get_file_as_string(primary)
	var repinned_compatibility := FileAccess.get_file_as_string(compatibility)
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	var removed_primary := FileAccess.get_file_as_string(primary)
	var removed_compatibility := FileAccess.get_file_as_string(compatibility)
	client.path_template = saved_paths
	client.config_merge_path_templates = saved_merge
	client.config_merge_project_paths = saved_project
	client.config_scope_globs = saved_globs
	_remove_if_exists(primary)
	_remove_if_exists(compatibility)
	assert_eq(updated.get("status"), "ok", str(updated.get("message", "")))
	assert_false(
		primary_created,
		"a compatibility-only entry must not be shadowed by a new primary definition",
	)
	var updated_parsed: Variant = JSON.parse_string(compatibility_after)
	assert_true(updated_parsed is Dictionary, "compatibility tier stays valid JSON")
	var updated_servers: Dictionary = (updated_parsed as Dictionary).get("mcpServers", {})
	assert_true(updated_servers.has("other"), "unrelated servers survive")
	var updated_entry: Dictionary = updated_servers.get("godot-ai", {})
	assert_eq(updated_entry.get("command"), launch.get("command"), "the effective entry is updated in place")
	assert_eq(updated_entry.get("enabled"), true, "the effective entry's `enabled` survives")
	assert_eq(updated_entry.get("timeout"), 0, "the effective entry's `timeout` survives")
	assert_eq(updated_entry.get("env", {}).get("SENTINEL"), "keep", "the effective entry's env survives")
	assert_eq(
		status.get("status"),
		McpClient.Status.CONFIGURED,
		"status verifies the compatibility entry the client actually reads",
	)
	assert_eq(repinned.get("status"), "ok", str(repinned.get("message", "")))
	var repinned_parsed: Variant = JSON.parse_string(repinned_primary)
	assert_true(repinned_parsed is Dictionary, "primary tier stays valid JSON")
	var repinned_entry: Dictionary = (repinned_parsed as Dictionary).get("mcpServers", {}).get("godot-ai", {})
	assert_eq(repinned_entry.get("command"), launch.get("command"), "once the primary defines the server, it is the effective tier")
	assert_eq(repinned_entry.get("enabled"), true, "primary entry user state survives")
	assert_eq(repinned_entry.get("timeout"), 1, "primary entry user state survives")
	assert_eq(
		repinned_compatibility,
		compatibility_after,
		"once the primary owns the server, the dead compatibility tier is untouched",
	)
	assert_eq(removed.get("status"), "ok", str(removed.get("message", "")))
	assert_false(
		(JSON.parse_string(removed_primary) as Dictionary).get("mcpServers", {}).has("godot-ai"),
		"Remove clears the primary definition",
	)
	var removed_servers: Dictionary = (JSON.parse_string(removed_compatibility) as Dictionary).get("mcpServers", {})
	assert_false(removed_servers.has("godot-ai"), "Remove clears the compatibility definition")
	assert_true(removed_servers.has("other"), "Remove preserves unrelated servers")


func test_omp_named_profiles_fail_configure_and_remove_closed() -> void:
	## #1085: the active omp profile is chosen per client launch
	## (`omp --profile`, OMP_PROFILE/PI_PROFILE) and is not persisted where
	## the editor can read it, so any existing named profile makes the
	## user-scope destination ambiguous. Writes fail closed with the matched
	## paths and status reports the ambiguity instead of the default file.
	var client := McpClientRegistry.get_by_id("omp")
	var saved_paths: Dictionary = client.path_template.duplicate(true)
	var saved_merge: Dictionary = client.config_merge_path_templates.duplicate(true)
	var saved_project: PackedStringArray = client.config_merge_project_paths
	var saved_globs: PackedStringArray = client.config_scope_globs
	var base := _scratch_dir.path_join("omp_scope/agent")
	var primary := base.path_join("mcp.json")
	var compatibility := base.path_join(".mcp.json")
	var body := '{"mcpServers":{"godot-ai":{"command":"existing"}}}'
	_write_text(primary, body)
	_write_text(compatibility, body)
	var profile_dir := _scratch_dir.path_join("omp_scope/profiles/work")
	DirAccess.make_dir_recursive_absolute(profile_dir)
	client.path_template = {"unix": primary, "windows": primary}
	client.config_merge_path_templates = {
		"unix": PackedStringArray([primary, compatibility]),
		"windows": PackedStringArray([primary, compatibility]),
	}
	client.config_merge_project_paths = PackedStringArray()
	client.config_scope_globs = PackedStringArray([
		_scratch_dir.path_join("omp_scope/profiles/*"),
	])
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", _test_attach_launch())
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	var status := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", _test_attach_launch())
	var primary_after := FileAccess.get_file_as_string(primary)
	var compatibility_after := FileAccess.get_file_as_string(compatibility)
	client.path_template = saved_paths
	client.config_merge_path_templates = saved_merge
	client.config_merge_project_paths = saved_project
	client.config_scope_globs = saved_globs
	_remove_if_exists(primary)
	_remove_if_exists(compatibility)
	DirAccess.remove_absolute(profile_dir)
	assert_eq(configured.get("status"), "error", "Configure must fail closed while a named profile exists")
	assert_contains(str(configured.get("message", "")), "profiles found")
	assert_eq(removed.get("status"), "error", "Remove must fail closed while a named profile exists")
	assert_contains(str(removed.get("message", "")), "profiles found")
	assert_eq(
		status.get("status"),
		McpClient.Status.ERROR,
		"status must surface the ambiguity instead of green-lighting the default file",
	)
	assert_contains(str(status.get("error_msg", "")), "profiles found")
	assert_eq(primary_after, body, "ambiguous Configure/Remove leaves the primary file byte-identical")
	assert_eq(compatibility_after, body, "ambiguous Configure/Remove leaves the compatibility file byte-identical")


func test_omp_primary_denylist_refuses_without_mutating_either_tier() -> void:
	var client: McpClient = load("res://addons/godot_ai/clients/omp.gd").new()
	var primary := _scratch_dir.path_join("omp_deny/agent/mcp.json")
	var compatibility := _scratch_dir.path_join("omp_deny/agent/.mcp.json")
	var body := '{"disabledServers":["godot-ai","another","godot-ai"]}'
	var compat_body := '{"mcpServers":{"godot-ai":{"command":"old","enabled":false,"timeout":0,"env":{"SENTINEL":"keep"}},"other":{"command":"other"}}}'
	_write_text(primary, body)
	_write_text(compatibility, compat_body)
	client.config_merge_path_templates = {"unix": PackedStringArray([primary, compatibility]), "windows": PackedStringArray([primary, compatibility])}
	client.config_merge_project_paths = PackedStringArray()
	client.config_scope_globs = PackedStringArray()
	client.config_scope_envs = PackedStringArray()
	var launch := _test_attach_launch()
	var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
	var status := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)
	var primary_after := FileAccess.get_file_as_string(primary)
	var compatibility_after := FileAccess.get_file_as_string(compatibility)
	var removed := McpJsonStrategy.remove(client, "godot-ai")
	var removed_status := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)
	var primary_removed := FileAccess.get_file_as_string(primary)
	var compatibility_removed: Variant = JSON.parse_string(FileAccess.get_file_as_string(compatibility))
	_remove_if_exists(primary)
	_remove_if_exists(compatibility)
	assert_eq(configured.get("status"), "error")
	assert_contains(str(configured.get("message", "")), primary)
	assert_contains(str(configured.get("message", "")), "disabledServers")
	assert_eq(status.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	assert_contains(str(status.get("error_msg", "")), primary)
	assert_eq(primary_after, body)
	assert_eq(compatibility_after, compat_body)
	assert_eq(removed.get("status"), "ok")
	assert_eq(removed_status.get("status"), McpClient.Status.NOT_CONFIGURED)
	assert_eq(primary_removed, body, "Remove preserves primary disable state")
	assert_false(compatibility_removed.mcpServers.has("godot-ai"))
	assert_eq(compatibility_removed.mcpServers.other.command, "other")


func test_omp_known_relocation_refuses_without_disclosing_values() -> void:
	var client: McpClient = load("res://addons/godot_ai/clients/omp.gd").new()
	var primary := _scratch_dir.path_join("omp_env/agent/mcp.json")
	var body := '{"mcpServers":{"godot-ai":{"command":"old"}}}'
	_write_text(primary, body)
	client.config_merge_path_templates = {"unix": PackedStringArray([primary]), "windows": PackedStringArray([primary])}
	client.config_merge_project_paths = PackedStringArray()
	client.config_scope_globs = PackedStringArray()
	var declared_envs := client.config_scope_envs
	for env_name in declared_envs:
		client.config_scope_envs = PackedStringArray([env_name])
		var previous := OS.get_environment(env_name)
		OS.set_environment(env_name, "private-relocated-value")
		var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", _test_attach_launch())
		var removed := McpJsonStrategy.remove(client, "godot-ai")
		var status := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", _test_attach_launch())
		if previous.is_empty():
			OS.unset_environment(env_name)
		else:
			OS.set_environment(env_name, previous)
		McpPathTemplate.env_lookup(env_name)
		for result in [configured, removed]:
			assert_eq(result.get("status"), "error")
			assert_contains(str(result.get("message", "")), env_name)
			assert_false(str(result.get("message", "")).contains("private-relocated-value"))
		assert_eq(status.get("status"), McpClient.Status.ERROR)
		assert_contains(str(status.get("error_msg", "")), env_name)
		assert_false(str(status.get("error_msg", "")).contains("private-relocated-value"))
		assert_eq(FileAccess.get_file_as_string(primary), body)
	_remove_if_exists(primary)
	assert_eq(declared_envs.size(), 4)


func test_omp_effective_enable_state_and_primary_overrides() -> void:
	var client: McpClient = load("res://addons/godot_ai/clients/omp.gd").new()
	var primary := _scratch_dir.path_join("omp_enabled/agent/mcp.json")
	var compatibility := _scratch_dir.path_join("omp_enabled/agent/.mcp.json")
	client.config_merge_path_templates = {"unix": PackedStringArray([primary, compatibility]), "windows": PackedStringArray([primary, compatibility])}
	client.config_merge_project_paths = PackedStringArray()
	client.config_scope_globs = PackedStringArray()
	client.config_scope_envs = PackedStringArray()
	var launch := _test_attach_launch()
	for row in [
		{"value": false, "disabled": true},
		{"value": "FaLsE", "disabled": true},
		{"value": "0", "disabled": true},
		{"value": true, "disabled": false},
		{"value": "TrUe", "disabled": false},
		{"value": "1", "disabled": false},
		{"value": null, "disabled": false},
		{"value": 0, "disabled": false},
		{"value": "invalid", "disabled": false},
		{"value": false, "allow": true, "disabled": false},
		{"value": false, "allow": true, "deny": true, "disabled": true},
	]:
		var entry := McpJsonStrategy.build_entry(client, "http://unused", {}, launch)
		entry["enabled"] = row.value
		var primary_body := JSON.stringify({"enabledServers": ["godot-ai"] if row.get("allow", false) else [], "disabledServers": ["godot-ai"] if row.get("deny", false) else []})
		var compat_body := JSON.stringify({"mcpServers": {"godot-ai": entry}})
		_write_text(primary, primary_body)
		_write_text(compatibility, compat_body)
		var status := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)
		var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
		if row.disabled:
			assert_eq(status.get("status"), McpClient.Status.CONFIGURED_MISMATCH, str(row))
			assert_false(bool(status.get("owned", false)), "disabled entries must not enter automatic major migration")
			assert_contains(str(status.get("error_msg", "")), primary if row.get("deny", false) else compatibility)
			assert_eq(configured.get("status"), "error", str(row))
			assert_eq(FileAccess.get_file_as_string(compatibility), compat_body, "Configure preserves disabled entry bytes")
		else:
			assert_eq(status.get("status"), McpClient.Status.CONFIGURED, str(row))
			assert_eq(configured.get("status"), "ok", str(row))
			var after: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(compatibility))
			assert_eq(after.mcpServers["godot-ai"].get("enabled"), row.value, "Configure preserves enable state")
		assert_eq(FileAccess.get_file_as_string(primary), primary_body, "Configure never rewrites primary overrides")
	_remove_if_exists(primary)
	_remove_if_exists(compatibility)


func test_omp_disabled_project_entry_shadows_enabled_user_entry() -> void:
	var client: McpClient = load("res://addons/godot_ai/clients/omp.gd").new()
	var base := _scratch_dir.path_join("omp_project_disabled")
	var primary := base.path_join("agent/mcp.json")
	var project_path := base.path_join("project/.omp/mcp.json")
	client.config_merge_path_templates = {"unix": PackedStringArray([primary]), "windows": PackedStringArray([primary])}
	client.config_scope_globs = PackedStringArray()
	client.config_scope_envs = PackedStringArray()
	var launch := _test_attach_launch()
	var entry := McpJsonStrategy.build_entry(client, "http://unused", {}, launch)
	_write_text(primary, JSON.stringify({"mcpServers": {"godot-ai": entry}}))
	entry["enabled"] = false
	var project_body := JSON.stringify({"mcpServers": {"godot-ai": entry}})
	_write_text(project_path, project_body)
	var roots := PackedStringArray([base.path_join("project")])
	var disabled := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch, roots)
	assert_eq(disabled.get("status"), McpClient.Status.CONFIGURED_MISMATCH)
	assert_contains(str(disabled.get("error_msg", "")), project_path)
	assert_false(bool(disabled.get("owned", false)))
	_write_text(primary, JSON.stringify({"enabledServers": ["godot-ai"]}))
	var enabled := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch, roots)
	assert_eq(enabled.get("status"), McpClient.Status.CONFIGURED, "primary allowlist overrides project disable")
	assert_eq(FileAccess.get_file_as_string(project_path), project_body)
	_remove_if_exists(primary)
	_remove_if_exists(project_path)


func test_omp_post_update_repin_preserves_disabled_clients() -> void:
	var omp := McpClientRegistry.get_by_id("omp")
	var other := McpClientRegistry.get_by_id("claude_desktop")
	var saved_omp := {}
	for key in ["path_template", "config_merge_path_templates", "config_merge_project_paths", "config_scope_globs", "config_scope_envs"]:
		saved_omp[key] = omp.get(key)
	var saved_other := other.path_template
	var saved_other_candidates := other.config_path_candidates
	other.config_path_candidates = {}
	var base := _scratch_dir.path_join("omp_repin")
	var primary := base.path_join("mcp.json")
	var compatibility := base.path_join(".mcp.json")
	var other_path := base.path_join("other.json")
	omp.path_template = {"unix": primary, "windows": primary}
	omp.config_merge_path_templates = {"unix": PackedStringArray([primary, compatibility]), "windows": PackedStringArray([primary, compatibility])}
	omp.config_merge_project_paths = PackedStringArray()
	omp.config_scope_globs = PackedStringArray()
	omp.config_scope_envs = PackedStringArray()
	other.path_template = {"unix": other_path, "windows": other_path}
	var context := {"plugin_version": "omp-repin-new", "server_url": "http://127.0.0.1:8000/mcp", "project_roots": PackedStringArray()}
	var old_context := context.duplicate(true)
	old_context["plugin_version"] = "omp-repin-old"
	var old_launch := _test_attach_launch()
	var new_launch := old_launch.duplicate(true)
	new_launch["args"] = Array(old_launch.args).map(func(arg): return str(arg).replace("godot-ai==3.0.7", "godot-ai==4.0.0"))
	var cache_keys := [McpClientConfigurator._attach_launch_cache_key(context), McpClientConfigurator._attach_launch_cache_key(old_context)]
	McpClientConfigurator._attach_launch_cache_mutex.lock()
	McpClientConfigurator._attach_launch_cache[cache_keys[0]] = new_launch
	McpClientConfigurator._attach_launch_cache[cache_keys[1]] = old_launch
	McpClientConfigurator._attach_launch_cache_mutex.unlock()
	var owner = load("res://addons/godot_ai/utils/client_job_owner.gd").new()
	var probes: Array[Dictionary] = [{"id": "omp", "cli_path": ""}, {"id": "claude_desktop", "cli_path": ""}]
	for major in [false, true]:
		for denylisted in [false, true]:
			var disabled_entry := McpJsonStrategy.build_entry(omp, context.server_url, {}, old_launch)
			disabled_entry["enabled"] = denylisted
			var primary_body := JSON.stringify({"disabledServers": ["godot-ai"] if denylisted else []})
			var disabled_body := JSON.stringify({"mcpServers": {"godot-ai": disabled_entry}})
			_write_text(primary, primary_body)
			_write_text(compatibility, disabled_body)
			_write_text(other_path, JSON.stringify({"mcpServers": {"godot-ai": McpJsonStrategy.build_entry(other, context.server_url, {}, old_launch)}}))
			var result: Dictionary = owner._run_post_update_repin(probes, context, "omp-repin-old", "", major, 1)
			assert_true(bool(result.get("ok", false)), str(result))
			assert_eq(result.get("repinned_ids"), ["claude_desktop"], "enabled client migrates while disabled OMP is left alone: %s" % str(result))
			assert_eq(FileAccess.get_file_as_string(primary), primary_body)
			assert_eq(FileAccess.get_file_as_string(compatibility), disabled_body)
			var migrated: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(other_path))
			assert_eq(migrated.mcpServers["godot-ai"].args, new_launch.args)
	owner.free()
	McpClientConfigurator._attach_launch_cache_mutex.lock()
	for key in cache_keys:
		McpClientConfigurator._attach_launch_cache.erase(key)
	McpClientConfigurator._attach_launch_cache_mutex.unlock()
	for key in saved_omp:
		omp.set(key, saved_omp[key])
	other.path_template = saved_other
	other.config_path_candidates = saved_other_candidates
	for path in [primary, compatibility, other_path]:
		_remove_if_exists(path)


func test_qoder_descriptors_match_documented_scopes() -> void:
	for id in ["qoder", "qoder_cn"]:
		var client := McpClientRegistry.get_by_id(id)
		assert_true(client != null, "%s must be registered" % id)
		if client == null:
			continue
		var directory := ".qoder-cn" if id == "qoder_cn" else ".qoder"
		assert_eq(client.path_template.get("unix"), "~/%s/settings.json" % directory)
		assert_eq(client.path_template.get("windows"), "$USERPROFILE/%s/settings.json" % directory)
		assert_eq(client.server_key_path, PackedStringArray(["mcpServers"]))
		assert_false(client.automatic_config_edits, "commented settings require manual edits")
		assert_true(client.config_allows_comments, "status must read documented comments")
		assert_eq(client.config_scope_envs, PackedStringArray([
			"QODERCN_CONFIG_DIR" if id == "qoder_cn" else "QODER_CONFIG_DIR",
		]))
		assert_eq(client.config_merge_project_paths, PackedStringArray([
			".qoder/settings.json", ".mcp.json", ".qoder/settings.local.json",
		]))
		var launch := _test_attach_launch()
		var entry := McpJsonStrategy.build_entry(client, "http://unused", {
			"type": "http", "url": "https://old.invalid", "qoder_url": "https://gateway.invalid",
			"headers": {"Authorization": "old"}, "tcp": {"port": 1234}, "oauth": {"enabled": true},
			"env": {"KEEP": "value"}, "disabled": true, "trust": false,
		}, launch)
		assert_eq(entry.get("command"), launch.get("command"))
		assert_eq(entry.get("args"), launch.get("args"))
		assert_eq(entry.get("type"), "stdio")
		assert_eq(entry.get("env"), {"KEEP": "value"})
		assert_eq(entry.get("disabled"), true)
		assert_eq(entry.get("trust"), false)
		for field in ["url", "qoder_url", "headers", "tcp", "oauth"]:
			assert_false(entry.has(field), "%s must not override stdio" % field)
		assert_true(McpJsonStrategy.verify_entry(client, entry, "http://unused", launch))


func test_qoder_json_strategy_roundtrip_preserves_user_settings() -> void:
	for id in ["qoder", "qoder_cn"]:
		var client: McpClient = load("res://addons/godot_ai/clients/%s.gd" % id).new()
		var path := _scratch_dir.path_join("%s-roundtrip.json" % id)
		client.path_template = {"unix": path, "windows": path}
		client.config_merge_path_templates = {
			"unix": PackedStringArray([path]), "windows": PackedStringArray([path]),
		}
		var preferences := {
			"env": {"KEEP": "value"}, "cwd": "/my/project", "disabled": true,
			"timeout": 123456, "trust": false, "alwaysAllow": ["editor_state"],
			"includeTools": ["editor_state"], "excludeTools": ["node_create"],
		}
		var old_entry := preferences.duplicate(true)
		old_entry.merge({"type": "http", "url": "https://old.invalid", "qoder_url": "https://gateway.invalid"})
		_write_text(path, JSON.stringify({"language": "en", "mcpServers": {
			"godot-ai": old_entry, "other": {"command": "other"},
		}}))
		var launch := _test_attach_launch()
		var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
		assert_eq(configured.get("status"), "ok", str(configured))
		var data: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(path))
		assert_eq(data.get("language"), "en")
		assert_eq(data.mcpServers.get("other"), {"command": "other"})
		var entry: Dictionary = data.mcpServers.get("godot-ai", {})
		assert_eq(entry.get("command"), launch.get("command"))
		assert_eq(entry.get("args"), launch.get("args"))
		assert_eq(entry.get("type"), "stdio")
		for field in preferences:
			assert_eq(entry.get(field), preferences[field], "%s must survive Configure" % field)
		assert_false(entry.has("qoder_url"))
		assert_false(entry.has("url"))
		assert_eq(McpJsonStrategy.check_status(client, "godot-ai", "http://unused", launch), McpClient.Status.CONFIGURED, "status verifies the launch entry; disabled is preserved client policy")
		var removed := McpJsonStrategy.remove(client, "godot-ai")
		assert_eq(removed.get("status"), "ok", str(removed))
		data = JSON.parse_string(FileAccess.get_file_as_string(path))
		assert_eq(data.get("language"), "en")
		assert_eq(data.get("mcpServers"), {"other": {"command": "other"}})
		_remove_if_exists(path)


func test_qoder_project_overrides_refuse_global_mutation() -> void:
	for id in ["qoder", "qoder_cn"]:
		var client: McpClient = load("res://addons/godot_ai/clients/%s.gd" % id).new()
		var path := _scratch_dir.path_join("%s-global.json" % id)
		client.path_template = {"unix": path, "windows": path}
		client.config_merge_path_templates = {
			"unix": PackedStringArray([path]), "windows": PackedStringArray([path]),
		}
		var root := _scratch_dir.path_join("%s-project" % id)
		var original := '{"mcpServers":{"godot-ai":{"command":"global"}}}'
		_write_text(path, original)
		for relative in client.config_merge_project_paths:
			var override_path := root.path_join(relative)
			var override_body := '{"mcpServers":{"godot-ai":{"command":"project","disabled":true}}}'
			_write_text(override_path, override_body)
			var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", _test_attach_launch(), PackedStringArray([root]))
			assert_eq(configured.get("status"), "error", "project override must refuse Configure")
			assert_eq(FileAccess.get_file_as_string(path), original, "global bytes unchanged")
			assert_eq(FileAccess.get_file_as_string(override_path), override_body, "project bytes unchanged")
			_remove_if_exists(override_path)
		_remove_if_exists(path)


func test_qoder_commented_settings_status_and_public_actions_preserve_bytes() -> void:
	for id in ["qoder", "qoder_cn"]:
		var client := McpClientRegistry.get_by_id(id)
		var saved_paths := client.path_template
		var saved_merge := client.config_merge_path_templates
		var path := _scratch_dir.path_join("%s-commented.json" % id)
		client.path_template = {"unix": path, "windows": path}
		client.config_merge_path_templates = {
			"unix": PackedStringArray([path]), "windows": PackedStringArray([path]),
		}
		var launch := _test_attach_launch()
		var entry := McpJsonStrategy.build_entry(client, "http://unused", null, launch)
		var body := "// Preserve this explanation\n{\n\"url\":\"https://example.invalid//keep\",\n\"mcpServers\":{\"godot-ai\":%s}\n}\n" % JSON.stringify(entry)
		_write_text(path, body)
		var status := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)
		var configured := McpClientConfigurator.configure(id, "http://unused")
		var removed := McpClientConfigurator.remove(id, "http://unused")
		var after := FileAccess.get_file_as_string(path)
		client.path_template = saved_paths
		client.config_merge_path_templates = saved_merge
		assert_eq(status.get("status"), McpClient.Status.CONFIGURED, str(status))
		for result in [configured, removed]:
			assert_eq(result.get("status"), "error")
			assert_contains(str(result.get("message", "")), "manual edit")
		assert_eq(after, body, "status and public actions must preserve JSONC byte-for-byte")
		_remove_if_exists(path)


func test_qoder_relocated_scope_refuses_default_status_and_mutations() -> void:
	for id in ["qoder", "qoder_cn"]:
		var client: McpClient = load("res://addons/godot_ai/clients/%s.gd" % id).new()
		var path := _scratch_dir.path_join("%s-default-scope.json" % id)
		var relocated := _scratch_dir.path_join("%s-relocated/settings.json" % id)
		client.path_template = {"unix": path, "windows": path}
		client.config_merge_path_templates = {
			"unix": PackedStringArray([path]), "windows": PackedStringArray([path]),
		}
		var launch := _test_attach_launch()
		var body := JSON.stringify({"mcpServers": {"godot-ai": McpJsonStrategy.build_entry(client, "http://unused", null, launch)}})
		var alternate := '{"mcpServers":{"godot-ai":{"command":"foreign"}}}'
		_write_text(path, body)
		_write_text(relocated, alternate)
		var env_name := "QODERCN_CONFIG_DIR" if id == "qoder_cn" else "QODER_CONFIG_DIR"
		var had_env := OS.has_environment(env_name)
		var previous := OS.get_environment(env_name)
		OS.set_environment(env_name, relocated.get_base_dir())
		var status := McpJsonStrategy.check_status_details(client, "godot-ai", "http://unused", launch)
		var configured := McpJsonStrategy.configure(client, "godot-ai", "http://unused", launch)
		var removed := McpJsonStrategy.remove(client, "godot-ai")
		if had_env:
			OS.set_environment(env_name, previous)
		else:
			OS.unset_environment(env_name)
		McpPathTemplate.env_lookup(env_name)
		assert_eq(status.get("status"), McpClient.Status.ERROR)
		assert_contains(str(status.get("error_msg", "")), env_name)
		for result in [configured, removed]:
			assert_eq(result.get("status"), "error")
			assert_contains(str(result.get("message", "")), env_name)
			assert_false(str(result.get("message", "")).contains(relocated.get_base_dir()))
		assert_eq(FileAccess.get_file_as_string(path), body)
		assert_eq(FileAccess.get_file_as_string(relocated), alternate)
		_remove_if_exists(path)
		_remove_if_exists(relocated)


func test_entry_endpoint_reads_the_forms_godot_ai_writes() -> void:
	var attach := McpClientConfigurator.entry_endpoint(PackedStringArray([
		"/x/bin/uvx", "--index", "https://pypi.example.com/simple", "--from", "godot-ai==4.5.3",
		"godot-ai", "attach", "--port", "8002", "--ws-port", "9502",
	]))
	assert_eq(attach, {"port": 8002, "host": "", "known": true}, "the package index URL is not the server")
	assert_eq(McpClientConfigurator.entry_endpoint(PackedStringArray(["godot-ai", "attach", "--port=8003"])),
		{"port": 8003, "host": "", "known": true})
	assert_eq(McpClientConfigurator.entry_endpoint(PackedStringArray(["http://127.0.0.1:8000/mcp"])),
		{"port": 8000, "host": "", "known": true})
	assert_eq(McpClientConfigurator.entry_endpoint(PackedStringArray(["http://localhost:8004/mcp"])),
		{"port": 8004, "host": "", "known": true})
	assert_eq(McpClientConfigurator.entry_endpoint(PackedStringArray(["http://[::1]:8005/mcp"])),
		{"port": 8005, "host": "", "known": true})
	assert_eq(McpClientConfigurator.entry_endpoint(PackedStringArray(["https://studio.example.com:8443/mcp"])),
		{"port": 8443, "host": "studio.example.com", "known": true}, "another machine keeps its host")
	for values in [
		PackedStringArray(["godot-ai", "attach"]),
		PackedStringArray(["godot-ai", "attach", "--port", "eighty"]),
		## CodeRabbit #1370: Godot AI writes one --port; a repeat is not guessed.
		PackedStringArray(["godot-ai", "attach", "--port", "8000", "--port", "47999"]),
		PackedStringArray(["godot-ai", "attach", "--port=8000", "--port", "47999"]),
		PackedStringArray(["godot-ai", "attach", "--port", "8000", "--po", "47999"]),
		PackedStringArray(["godot-ai", "attach", "--p=47999"]),
		PackedStringArray(["http://127.0.0.1/mcp"]),
		PackedStringArray(["/usr/bin/python3", "my_server.py"]),
		PackedStringArray(),
	]:
		assert_false(bool(McpClientConfigurator.entry_endpoint(values).get("known", true)),
			"%s is not a form Godot AI writes" % [values])


func test_a_scoped_cli_client_off_the_default_scope_reaches_unread_scopes() -> void:
	## CodeRabbit #1370: Configure removes a `{scope}` client from every scope;
	## off the default scope the status read cannot see the user-scope entry.
	var es := EditorInterface.get_editor_settings()
	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, "project")
	McpSettings.warm_client_scope()
	var at_project := McpClientConfigurator.cleanup_reaches_unread_scopes("claude_code")
	var cursor_at_project := McpClientConfigurator.cleanup_reaches_unread_scopes("cursor")
	es.set_setting(McpSettings.SETTING_CLIENT_SCOPE, McpSettings.DEFAULT_CLIENT_SCOPE)
	McpSettings.warm_client_scope()
	var at_user := McpClientConfigurator.cleanup_reaches_unread_scopes("claude_code")
	assert_true(at_project)
	assert_false(cursor_at_project, "only scoped CLI clients")
	assert_false(at_user, "the user-scope read sees what Configure removes there")


func test_mismatched_entries_report_their_launch_values() -> void:
	## The status sweep reads which server a stale entry names from these.
	var client := McpClient.new()
	client.id = "launch_values_test"
	client.display_name = "Launch Values Test"
	client.config_type = "json"
	client.server_key_path = PackedStringArray(["mcpServers"])
	client.command_shape = McpClient.CommandShape.FLAT
	var launch := {"ok": true, "command": "/x/bin/uvx", "args": ["godot-ai", "attach", "--port", "8000"]}
	var stale := McpJsonStrategy._entry_status_details(
		client, {"command": "/x/bin/uvx", "args": ["godot-ai", "attach", "--port", "8002"]}, "http://x", launch
	)
	assert_eq(stale.get("launch_values"), PackedStringArray(["/x/bin/uvx", "godot-ai", "attach", "--port", "8002"]))
	var probed := McpCliStrategy._probe_mismatch_details(
		"godot-ai:\n  Type: stdio\n  Command: uvx\n  Args: godot-ai attach --port 8002 --ws-port 9502\n"
	)
	assert_eq(int(probed.get("status", -1)), McpClient.Status.CONFIGURED_MISMATCH)
	assert_true(bool(probed.get("owned", false)))
	assert_eq(McpClientConfigurator.entry_endpoint(probed.get("launch_values")).get("port"), 8002)
	var http := McpCliStrategy._probe_mismatch_details(
		"godot-ai:\n  Type: http\n  URL: http://127.0.0.1:8001/mcp\n", "registered at user scope, not local"
	)
	assert_eq(str(http.get("error_msg", "")), "registered at user scope, not local")
	assert_eq(McpClientConfigurator.entry_endpoint(http.get("launch_values")).get("port"), 8001)
