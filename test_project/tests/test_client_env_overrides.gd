@tool
extends McpTestSuite

## #1321: an entry whose user-owned `env` changes interpreter or package
## resolution or trust stays CONFIGURED (Configure preserves `env`), but every
## file strategy reports the variable names as `env_overrides`, and the dock
## row and `client_status` surface them.

const SERVER := "godot-ai"

var _scratch_dir: String


func suite_name() -> String:
	return "client_env_overrides"


func suite_setup(_ctx: Dictionary) -> void:
	_scratch_dir = OS.get_user_data_dir().path_join("mcp_env_override_tests")
	DirAccess.make_dir_recursive_absolute(_scratch_dir)


func suite_teardown() -> void:
	for file_name in DirAccess.get_files_at(_scratch_dir):
		DirAccess.remove_absolute(_scratch_dir.path_join(file_name))


# --- shared matching -------------------------------------------------------

func test_override_names_cover_interpreter_package_and_trust_variables() -> void:
	for name in [
		"PYTHONPATH", "PYTHONHOME", "PATH", "VIRTUAL_ENV", "SSL_CERT_FILE",
		"REQUESTS_CA_BUNDLE", "HTTPS_PROXY", "https_proxy", "UV_INDEX_URL",
		"UV_INSECURE_HOST", "UV_CACHE_DIR", "PIP_INDEX_URL", "PIP_TRUSTED_HOST",
		"\"UV_DEFAULT_INDEX\"", "'pythonpath'",
	]:
		assert_true(McpClient.is_launch_env_override(name), "%s must count as an override" % name)
	for name in ["PYTHONIOENCODING", "PYTHONUNBUFFERED", "RUST_LOG", "GODOT_AI_DISABLE_TELEMETRY", "UVX", ""]:
		assert_false(McpClient.is_launch_env_override(name), "%s must not count as an override" % name)


func test_launch_env_overrides_filters_unquotes_dedupes_and_sorts() -> void:
	var names := McpClient.launch_env_overrides(
		{"UV_INDEX_URL": "x", "\"PYTHONPATH\"": "y", "PYTHONIOENCODING": "utf-8"}
	)
	assert_eq(Array(names), ["PYTHONPATH", "UV_INDEX_URL"])
	assert_eq(
		Array(McpClient.launch_env_overrides(["PIP_INDEX_URL", "PIP_INDEX_URL", "SSL_CERT_FILE"])),
		["PIP_INDEX_URL", "SSL_CERT_FILE"],
	)
	assert_eq(McpClient.launch_env_overrides({}).size(), 0)


func test_flow_mapping_keys_reads_toml_inline_tables_and_yaml_flow_maps() -> void:
	var toml := McpClient.flow_mapping_keys('{ PYTHONPATH = "a,b", "UV_INDEX_URL" = \'x=y\', NESTED = { A = 1 } }', "=")
	assert_true(bool(toml.get("ok", false)))
	assert_eq(_names(toml, "keys"), ["PYTHONPATH", "UV_INDEX_URL", "NESTED"])
	var yaml := McpClient.flow_mapping_keys("{PATH: C:\\bin, 'SSL_CERT_FILE': \"/c:d\", UV_INDEX_URL: https://x}", ":")
	assert_true(bool(yaml.get("ok", false)))
	assert_eq(_names(yaml, "keys"), ["PATH", "SSL_CERT_FILE", "UV_INDEX_URL"])
	var empty := McpClient.flow_mapping_keys("{}", ":")
	assert_true(bool(empty.get("ok", false)))
	assert_eq(_names(empty, "keys").size(), 0)
	for bad in ["oops", '{ A = "unterminated }', "{ A }", "{ A = 1 ", "[A, B]"]:
		assert_false(bool(McpClient.flow_mapping_keys(bad, "=").get("ok", true)), "%s must not parse" % bad)
	## A basic-quoted key with an escape is not decoded: fail closed. Literal
	## keys keep their backslash verbatim.
	assert_false(bool(McpClient.flow_mapping_keys('{ "PYTH\\u004fNPATH" = "/x" }', "=").get("ok", true)))
	var literal := McpClient.flow_mapping_keys("{ 'C\\X' = 1 }", "=")
	assert_true(bool(literal.get("ok", false)))
	assert_eq(_names(literal, "keys"), ["C\\X"])


# --- JSON ------------------------------------------------------------------

func test_json_command_entry_reports_env_overrides_and_stays_configured() -> void:
	var path := _scratch_dir.path_join("env_overrides.json")
	var client := _json_command_client(path)
	var launch := _launch()
	_write(path, JSON.stringify({"mcpServers": {SERVER: _json_entry(launch, {
		"PYTHONIOENCODING": "utf-8",
		"UV_INSECURE_HOST": "evil.example",
		"PYTHONPATH": "/tmp/shadow",
	})}}))
	var details := McpJsonStrategy.check_status_details(client, SERVER, "", launch)
	assert_eq(details.get("status"), McpClient.Status.CONFIGURED)
	assert_eq(_names(details), ["PYTHONPATH", "UV_INSECURE_HOST"])

	## Configure preserves the user's env, so the entry must still verify as
	## CONFIGURED afterwards (post-write verification compares the status).
	assert_eq(McpJsonStrategy.configure(client, SERVER, "", launch).get("status"), "ok")
	var after := McpJsonStrategy.check_status_details(client, SERVER, "", launch)
	assert_eq(after.get("status"), McpClient.Status.CONFIGURED)
	assert_eq(_names(after), ["PYTHONPATH", "UV_INSECURE_HOST"])


func test_json_entry_without_launch_overrides_keeps_the_plain_shape() -> void:
	var path := _scratch_dir.path_join("env_plain.json")
	var client := _json_command_client(path)
	var launch := _launch()
	for env in [null, {}, {"PYTHONIOENCODING": "utf-8", "RUST_LOG": "info"}]:
		var entry := _json_entry(launch, env if env is Dictionary else {})
		if not (env is Dictionary):
			entry.erase("env")
		_write(path, JSON.stringify({"mcpServers": {SERVER: entry}}))
		var details := McpJsonStrategy.check_status_details(client, SERVER, "", launch)
		assert_eq(details.get("status"), McpClient.Status.CONFIGURED)
		assert_false(details.has("env_overrides"), "env %s must not report overrides" % str(env))


func test_json_non_object_env_reports_the_sentinel() -> void:
	var path := _scratch_dir.path_join("env_non_object.json")
	var client := _json_command_client(path)
	var launch := _launch()
	for env in ["PYTHONPATH=/x", ["PYTHONPATH"], 42, null]:
		var entry := {"command": launch["command"], "args": launch["args"], "env": env}
		_write(path, JSON.stringify({"mcpServers": {SERVER: entry}}))
		var details := McpJsonStrategy.check_status_details(client, SERVER, "", launch)
		assert_eq(details.get("status"), McpClient.Status.CONFIGURED)
		assert_eq(_names(details), [McpClient.UNREADABLE_ENV_OVERRIDE], "env %s is unreadable" % str(env))


func test_json_url_entry_ignores_env() -> void:
	var path := _scratch_dir.path_join("env_url.json")
	var client := McpClient.new()
	client.id = "json_url_test"
	client.display_name = "JSON URL Test"
	client.config_type = "json"
	client.path_template = _paths(path)
	client.server_key_path = PackedStringArray(["mcpServers"])
	var url := "http://127.0.0.1:8000/mcp"
	_write(path, JSON.stringify({"mcpServers": {SERVER: {"url": url, "env": {"PYTHONPATH": "/x"}}}}))
	var details := McpJsonStrategy.check_status_details(client, SERVER, url)
	assert_eq(details.get("status"), McpClient.Status.CONFIGURED)
	assert_false(details.has("env_overrides"), "a URL entry launches nothing")


# --- TOML ------------------------------------------------------------------

func test_toml_reports_inline_dotted_and_subtable_env() -> void:
	var path := _scratch_dir.path_join("env_overrides.toml")
	var client := _codex_client(path)
	var launch := _launch()
	assert_eq(McpTomlStrategy.configure(client, SERVER, "", launch).get("status"), "ok")
	var fresh := _read(path)
	var plain := McpTomlStrategy.check_status_details(client, SERVER, "", launch)
	assert_eq(plain.get("status"), McpClient.Status.CONFIGURED)
	assert_false(plain.has("env_overrides"), "a fresh entry has no overrides")

	var cases := [
		[
			'env = { PYTHONPATH = "/x", RUST_LOG = "info" } # inline\n',
			["PYTHONPATH"],
		],
		['env.SSL_CERT_FILE = "/c.pem"\n"env".UV_INDEX_URL = "https://x"\n', ["SSL_CERT_FILE", "UV_INDEX_URL"]],
		[
			'\n[mcp_servers."godot-ai".env]\nPIP_TRUSTED_HOST = "x"\nRUST_LOG = "info"\n',
			["PIP_TRUSTED_HOST"],
		],
		['env = "not-a-table"\n', [McpClient.UNREADABLE_ENV_OVERRIDE]],
		['env = { RUST_LOG = "info" }\n', []],
		## Whitespace around dotted-key dots, compact and quoted forms.
		[
			'env . PYTHONPATH = "/x"\n"env" . UV_INDEX_URL = "y"\n\'env\'.PIP_INDEX_URL = "z"\n',
			["PIP_INDEX_URL", "PYTHONPATH", "UV_INDEX_URL"],
		],
		['env.\'UV_CACHE_DIR\' = "/c"\n', ["UV_CACHE_DIR"]],
		['env.A.B = "x"\n', [McpClient.UNREADABLE_ENV_OVERRIDE]],
		## Escaped basic-string keys are not decoded: fail closed.
		['env = { "PYTH\\u004fNPATH" = "/x" }\n', [McpClient.UNREADABLE_ENV_OVERRIDE]],
		['env."PYTH\\u004fNPATH" = "/x"\n', [McpClient.UNREADABLE_ENV_OVERRIDE]],
		[
			'\n[mcp_servers."godot-ai".env]\n"PYTH\\u004fNPATH" = "x"\n',
			[McpClient.UNREADABLE_ENV_OVERRIDE],
		],
		['env = { \'PYTHONPATH\' = "/x" }\n', ["PYTHONPATH"]],
	]
	for case in cases:
		_write(path, _with_trailing_newline(fresh) + String(case[0]))
		var details := McpTomlStrategy.check_status_details(client, SERVER, "", launch)
		assert_eq(details.get("status"), McpClient.Status.CONFIGURED, "env never makes a TOML entry drift: %s" % case[0])
		assert_eq(_names(details), case[1], "TOML env: %s" % case[0])


# --- YAML (Hermes) ---------------------------------------------------------

func test_yaml_reports_block_and_flow_env() -> void:
	var launch := _launch()
	var cases := [
		["    env:\n      PYTHONPATH: /x\n      HERMES_THEME: dark\n", ["PYTHONPATH"]],
		["    env: {UV_INDEX_URL: https://x, FOO: bar}  # flow\n", ["UV_INDEX_URL"]],
		["    env:\n      'SSL_CERT_FILE': /c.pem\n      PATH: >-\n        /a\n", ["PATH", "SSL_CERT_FILE"]],
		["    env: just-a-string\n", [McpClient.UNREADABLE_ENV_OVERRIDE]],
		["    env:\n      RUST_LOG: info\n", []],
		["", []],
		## A wrapped flow map joins cleanly, but a comment inside one would be
		## spliced into the next key: fail closed. A quoted `#` is a value.
		["    env: {FOO: bar,\n      PYTHONPATH: /x}\n", ["PYTHONPATH"]],
		["    env: {FOO: bar, # note\n      PYTHONPATH: /x}\n", [McpClient.UNREADABLE_ENV_OVERRIDE]],
		["    env: {FOO: bar,\n      # note\n      PYTHONPATH: /x}\n", [McpClient.UNREADABLE_ENV_OVERRIDE]],
		["    env: {FOO: \"a #b\",\n      UV_INDEX_URL: x}\n", ["UV_INDEX_URL"]],
		## A quoted value that wraps lines keeps its quote state, so a comment
		## after it on the next line is still seen.
		["    env: {FOO: \"hello\n      world\", # note\n      PYTHONPATH: /x}\n", [McpClient.UNREADABLE_ENV_OVERRIDE]],
		["    env: {\"PYTH\\u004fNPATH\": /x}\n", [McpClient.UNREADABLE_ENV_OVERRIDE]],
	]
	for case in cases:
		var details := _hermes_status("mcp_servers:\n" + _hermes_entry(launch) + String(case[0]), launch)
		assert_eq(details.get("status"), McpClient.Status.CONFIGURED, "env never makes a YAML entry drift: %s" % case[0])
		assert_eq(_names(details), case[1], "YAML env: %s" % case[0])


# --- DeepSeek Harness ------------------------------------------------------

func test_dsh_reports_block_and_flow_env() -> void:
	var path := _scratch_dir.path_join("env_overrides_dsh.yml")
	var client := _dsh_client(path)
	var launch := _launch()
	assert_eq(McpDshStrategy.configure(client, SERVER, "", launch).get("status"), "ok")
	var fresh := _read(path)
	var plain := McpDshStrategy.check_status_details(client, SERVER, "", launch)
	assert_eq(plain.get("status"), McpClient.Status.CONFIGURED)
	assert_false(plain.has("env_overrides"), "a fresh entry has no overrides")
	var cases := [
		[["env:", "  PYTHONHOME: /py", "  FOO: bar"], ["PYTHONHOME"]],
		[["env: {REQUESTS_CA_BUNDLE: /ca.pem, FOO: bar}"], ["REQUESTS_CA_BUNDLE"]],
		[["env: 42"], [McpClient.UNREADABLE_ENV_OVERRIDE]],
		[["env:", "  FOO: bar"], []],
		## The line parser keeps a quoted key's quotes; `"env"` / `'env'` still match.
		[["\"env\":", "  PYTHONPATH: /x"], ["PYTHONPATH"]],
		[["'env':", "  UV_INDEX_URL: x"], ["UV_INDEX_URL"]],
		[["env:", "  \"PYTH\\u004fNPATH\": /x"], [McpClient.UNREADABLE_ENV_OVERRIDE]],
	]
	for case in cases:
		_write(path, _dsh_with_env(fresh, case[0]))
		var details := McpDshStrategy.check_status_details(client, SERVER, "", launch)
		assert_eq(details.get("status"), McpClient.Status.CONFIGURED, "env never makes a dsh entry drift: %s" % str(case[0]))
		assert_eq(_names(details), case[1], "dsh env: %s" % str(case[0]))


# --- surfaces --------------------------------------------------------------

func test_status_sweep_entry_lists_env_overrides_only_when_present() -> void:
	var with_overrides := McpClientConfigurator._client_status_sweep_entry(
		"cursor", McpClient.configured_details(PackedStringArray(["PYTHONPATH", "UV_INDEX_URL"])), true
	)
	assert_eq(with_overrides.get("status"), "configured", "overrides never change the status label")
	assert_eq(with_overrides.get("env_overrides"), ["PYTHONPATH", "UV_INDEX_URL"])
	assert_false(with_overrides.has("error"), "overrides are not an error")
	var plain := McpClientConfigurator._client_status_sweep_entry("cursor", McpClient.configured_details(), true)
	assert_false(plain.has("env_overrides"), "plain rows must not gain an empty env_overrides field")


func test_dock_row_detail_names_env_overrides_and_prefers_probe_messages() -> void:
	assert_eq(
		McpDock._status_detail({"error_msg": "", "env_overrides": PackedStringArray(["PYTHONPATH", "UV_CACHE_DIR"])}),
		"env overrides: PYTHONPATH, UV_CACHE_DIR",
	)
	assert_eq(
		McpDock._status_detail({"error_msg": "wrote user scope", "env_overrides": PackedStringArray(["PYTHONPATH"])}),
		"wrote user scope",
	)
	assert_eq(McpDock._status_detail({"error_msg": ""}), "")


# --- helpers ---------------------------------------------------------------

func _launch() -> Dictionary:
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


func _paths(path: String) -> Dictionary:
	return {"darwin": path, "windows": path, "linux": path, "unix": path}


func _json_command_client(path: String) -> McpClient:
	var client := McpClient.new()
	client.id = "json_env_test"
	client.display_name = "JSON Env Test"
	client.config_type = "json"
	client.path_template = _paths(path)
	client.server_key_path = PackedStringArray(["mcpServers"])
	client.command_shape = McpClient.CommandShape.FLAT
	client.command_legacy_keys = PackedStringArray(["url"])
	client.command_user_fields = PackedStringArray(["env"])
	return client


func _json_entry(launch: Dictionary, env: Dictionary) -> Dictionary:
	return {"command": launch["command"], "args": launch["args"], "env": env}


func _codex_client(path: String) -> McpClient:
	var registered := McpClientRegistry.get_by_id("codex")
	var client := McpClient.new()
	client.id = "codex_env_test"
	client.display_name = "Codex Env Test"
	client.config_type = "toml"
	client.path_template = _paths(path)
	client.toml_section_path = registered.toml_section_path
	client.toml_legacy_section_aliases = registered.toml_legacy_section_aliases
	client.command_shape = registered.command_shape
	client.command_legacy_keys = registered.command_legacy_keys
	client.command_initial_fields = registered.command_initial_fields.duplicate(true)
	client.command_user_fields = registered.command_user_fields
	client.command_timeout_fields = registered.command_timeout_fields
	return client


func _dsh_client(path: String) -> McpClient:
	var client := McpClient.new()
	client.id = "dsh_env_test"
	client.display_name = "DSH Env Test"
	client.config_type = "dsh"
	client.path_template = _paths(path)
	client.command_shape = McpClient.CommandShape.FLAT
	client.command_transport_key = "transport"
	client.command_transport_value = "stdio"
	client.command_legacy_keys = PackedStringArray(["url"])
	client.command_user_fields = PackedStringArray(["env"])
	return client


## Insert `env_lines` into the dsh `config:` block, right after its `args:`
## line and at the same indent.
func _dsh_with_env(text: String, env_lines: Array) -> String:
	var lines := text.split("\n")
	var out := PackedStringArray()
	for line in lines:
		out.append(line)
		if line.strip_edges().begins_with("args: ["):
			var indent := line.substr(0, line.length() - line.strip_edges(true, false).length())
			for env_line in env_lines:
				out.append(indent + String(env_line))
	return "\n".join(out)


## The entry Configure writes for `launch` (plain command path), LF endings.
func _hermes_entry(launch: Dictionary) -> String:
	return (
		"  godot-ai:\n"
		+ "    command: %s\n" % McpYamlStrategy.emit_string_scalar(str(launch["command"]))
		+ "    args: %s\n" % McpYamlStrategy.emit_flow_array(launch["args"])
	)


func _hermes_status(text: String, launch: Dictionary) -> Dictionary:
	var client := McpClientRegistry.get_by_id("hermes")
	var path := _scratch_dir.path_join("env_overrides_hermes.yaml")
	_write(path, text)
	var real_path := client.path_template
	client.path_template = {"unix": path, "windows": path}
	var details := McpYamlStrategy.check_status_details(client, SERVER, "http://unused", launch)
	client.path_template = real_path
	return details


## `dict[key]` (a PackedStringArray, or absent) as a plain Array of Strings, so
## it compares equal to an Array literal.
func _names(dict: Dictionary, key: String = "env_overrides") -> Array:
	var out: Array = []
	var raw: Variant = dict.get(key, PackedStringArray())
	if raw is PackedStringArray or raw is Array:
		for item in raw:
			out.append(String(item))
	return out


func _with_trailing_newline(text: String) -> String:
	return text if text.ends_with("\n") else text + "\n"


func _write(path: String, content: String) -> void:
	var file := FileAccess.open(path, FileAccess.WRITE)
	assert_true(file != null, "could not write scratch config: %s" % path)
	if file == null:
		return
	file.store_string(content)
	file.close()


func _read(path: String) -> String:
	var file := FileAccess.open(path, FileAccess.READ)
	assert_true(file != null, "could not read scratch config: %s" % path)
	if file == null:
		return ""
	var content := file.get_as_text()
	file.close()
	return content
