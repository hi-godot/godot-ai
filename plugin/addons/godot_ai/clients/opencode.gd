@tool
extends McpClient

## OpenCode V2 stores MCP servers under `mcp.servers.<name>` and uses
## `type: "local"` for stdio entries. The V1 top-level `mcp.<name>` shape is
## still read by current releases but cannot carry the `protocol` pin, so it
## is only written for installs that predate `mcp.servers` (V2).
##
## Modern entries must pin `protocol: "legacy"`: `godot-ai attach` speaks the
## classic MCP initialize handshake and only revises up to 2025-11-25. Without
## the pin, OpenCode probes the 2026-07-28 dialect and the connection can fail
## before falling back. V1 has no `protocol` field and no `disabled` field; its
## `enabled` toggle is removed while migrating to the V2 shape.
##
## `$HOME` on Windows is deliberate: OpenCode reads ~/.config/... on ALL
## platforms (verified via `opencode debug paths`), and
## McpPathTemplate._home() falls back to USERPROFILE when HOME is unset —
## pinned by test_opencode_client_uses_home_config_on_windows. The documented
## `OPENCODE_CONFIG` override names an exact file and must win over this
## default for configure, status, remove, and manual instructions.
func _init() -> void:
	id = "opencode"
	display_name = "OpenCode"
	config_type = "json"
	path_template = {
		"unix": "~/.config/opencode/opencode.json",
		"windows": "$HOME/.config/opencode/opencode.json",
	}
	config_file_env = "OPENCODE_CONFIG"
	## OpenCode loads BOTH opencode.json and opencode.jsonc from its config
	## directory and merges them, later file winning per key
	## (anomalyco/opencode#32447). Writing only opencode.json therefore
	## leaves a stale `godot-ai` entry in an existing opencode.jsonc in
	## charge (#1011). Declaring the merge order makes Configure update the
	## effective last definition, status verify it, and Remove clear both.
	config_merge_path_templates = {
		"unix": PackedStringArray([
			"~/.config/opencode/opencode.json",
			"~/.config/opencode/opencode.jsonc",
		]),
		"windows": PackedStringArray([
			"$HOME/.config/opencode/opencode.json",
			"$HOME/.config/opencode/opencode.jsonc",
		]),
	}
	## V2 canonical shape. V1's top-level `mcp.<name>` map is the legacy
	## shape; the gate below decides which one Configure writes.
	server_key_path = PackedStringArray(["mcp", "servers"])
	server_key_path_legacy = PackedStringArray(["mcp"])
	server_key_path_version_cli = PackedStringArray(["opencode", "opencode-cli"])
	server_key_path_version_args = PackedStringArray(["--version"])
	server_key_path_version_min = "2.0.0"
	entry_extra_fields = {"type": "remote"}
	## Attach migration (#838). OpenCode local entries carry the launch as ONE
	## argv array — `"command": ["uvx", …]` with no separate args key — plus a
	## schema-REQUIRED `type: "local"` (McpLocalConfig in opencode.ai/config.json;
	## env lives under `environment`, not `env`). The pin rewrites the legacy
	## `type: "remote"` in place; url/headers are remote-only and must go.
	command_shape = McpClient.CommandShape.COMMAND_ARRAY
	command_transport_key = "type"
	command_transport_value = "local"
	command_legacy_keys = PackedStringArray(["url", "headers", "enabled"])
	command_legacy_field_migrations = {
		"enabled": {"target": "disabled", "invert": true},
	}
	command_extra_fields = {"protocol": "legacy"}
	command_initial_fields = {}
	## OpenCode 2.0.x before expandServerTimeouts only accepts the object form
	## in `mcp.servers`; expand a V1 integer timeout to every purpose.
	command_timeout_object_keys = PackedStringArray(["startup", "catalog", "execution"])
	## V1 shape: top-level `mcp.<name>`, `enabled` toggle, no `protocol`.
	command_legacy_keys_legacy = PackedStringArray(["url", "headers", "protocol", "disabled"])
	command_extra_fields_legacy = {}
	command_initial_fields_legacy = {"enabled": true}
	command_user_fields = PackedStringArray(["enabled", "disabled", "timeout", "environment", "cwd"])
	command_timeout_fields = PackedStringArray(["timeout"])
