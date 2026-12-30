# Godot AI Telemetry

Godot AI uses pseudonymous telemetry to track usage, performance and failures.
[Opt out](#opting-out) in the editor or via an environment variable.

## Privacy first

- **Installation ID.** Events include a random UUID that lets the collector
  associate events from the same installation.
- **Project names.** In session IDs, the server replaces the project folder
  name with the first eight hex characters of `sha256(customer_uuid + slug)`.
  The hash stays consistent on that install. Common names may still be
  guessable because events also include the installation ID.
- **Tool usage.** The server groups successes into counts and latency histograms.
  It reports failed calls and resource requests individually.
- **Delivery.** A background worker sends batches about every 15 minutes and
  at shutdown. Update starts and bridge startup failures can send immediately.

## What we collect

### Tool & resource execution
Every **failed** MCP tool call, and every resource call, emits one
`tool_execution` / `resource_retrieval` record with:
- tool / resource name (e.g. `node_create`, `scene_manage`)
- `sub_action` — for rollup tools, the `op` (e.g. `save_as` for `scene_manage`)
- `success` bool
- `duration_ms`
- an error *category* on failure — the structured error-code value for `GodotCommandError`, otherwise just the exception class name. Fixed subcodes can identify editor readiness, unknown transport outcomes, filesystem discovery failures, invalid filesystem mutations and game readiness. For `game_manage` and `editor_screenshot`, `INTERNAL_ERROR` can also identify a missing session, timeout, runtime control failure or game-reported error. A readiness subcode can show that the game was paused at a debugger break. Messages, paths and raw debugger details are excluded.
- the hashed `session_id` if the tool targets a specific editor

**Successful** tool calls are not sent individually. The server counts them
in memory and, at each flush, sends a single `tool_rollup` record covering
the window since the previous flush. Its `data` holds `window_start` /
`window_end` (epoch seconds) and a `tools` list with one entry per
(tool, `sub_action`, hashed session id) combination seen in the window:

- `tool_name`, `sub_action` (or `null`), `s` — the hashed session id (or `""`)
- `ok` — how many calls succeeded in the window
- `h` — those calls' durations as a 13-bucket histogram, with bucket upper
  bounds of 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000, 30000 and
  60000 ms, the last bucket counting everything slower (`ok` = `sum(h)`)

Successful calls have no individual timestamps or exact durations.

For failed filesystem mutations, `error_detail` can identify which check
refused an oversized owner or whether streaming had started when discovery
expired. These are fixed categories. Filenames, UID values and file contents
stay local.

A call refused as `INVALID_PARAMS` can carry `error_sub_code`, which names
the kind of mistake: a missing or unexpected parameter, a wrong type, an
`input_sequence` rule, patch text that was not found, or an unknown test
suite. These are fixed categories. Parameter names, values, file contents
and suite names stay local.

### Startup

The server reports `server_version`, `ws_port`, `http_port` when known,
`lifespan_start_ms` and `diagnostic_hints_suppressed` (whether the default
hint policy is `discard`). It records `FIRST_STARTUP` once in `milestones.json`.

### Connection events
- `godot_connection` on plugin connect / disconnect: `godot_version`,
  `plugin_version`, `protocol_version`, `server_launch_mode`,
  `session_count`.
- `MULTIPLE_SESSIONS` milestone when a second concurrent editor connects.

### Plugin events (from the GDScript side)
Relayed through the existing WebSocket as a `plugin_event` envelope.
Allowlist (mirrored in `plugin/addons/godot_ai/telemetry.gd` and
`src/godot_ai/transport/websocket.py::_PLUGIN_EVENT_NAMES`):
- `dock_startup` — dock loaded
- `plugin_reload` — `set_plugin_enabled(false→true)` outcome
- `self_update` — `started` is sent immediately when downloading begins.
  The outcome is `success`, `failed_clean` or `failed_mixed`.
- `dev_server_toggle` — managed server start, restart or stop button activity.
- `server_start_blocked` — the editor could not start or adopt a server. Every
  field is a fixed vocabulary or a flag; no port number, path or message is
  sent.
  - `state` — `incompatible`, `crashed`, `no_command`, `port_excluded`,
    `foreign_port`, `unsupported_config` or `other`. `crashed` groups every
    cause without its own state, so read it with `reason`. `no_command` means
    there is no usable uv: `reason` is `no_command` when it is missing and
    `uv_outdated` when it is too old.
  - `reason` — the lifecycle's reason for the block, such as `endpoint_lost`,
    `launch_failed` or `incompatible`, from the list in
    `telemetry.gd::SERVER_START_BLOCKED_REASONS`; anything else is `other`.
  - `after_update` — whether this was the first start after a plugin update.
  - `auto_recovery` — whether the plugin was already recovering without a
    click: replacing an older server left on the port, or re-probing a lost
    connection.
  - `resolved` — how long the block lasted before the editor connected:
    `under_5s`, `under_30s`, `under_5m` or `over_5m`. `later_session` means
    the duration is unknown: the record was sent by a different editor
    process than the one that wrote it, either after a restart or by another
    open editor, or it was written by a plugin from before this field.

  A blocked start usually has no server to
  report through, so the event is held in EditorSettings and sent the next
  time an editor connects; at most one is ever waiting, and it stays held
  until a connection accepts it. Nothing is held while telemetry is off, and
  an event held before an opt-out is discarded when the opt-out is applied.

### Attach bridge startup failures
When `godot-ai attach` (the bridge an AI client launches) cannot start, it
sends one `failure` record before exiting:
- `component` — always `attach`
- `error` — the startup error code: `PORT_OCCUPIED`,
  `CAPABILITY_DIR_INACCESSIBLE`, `BACKEND_START_FAILED`,
  `BACKEND_START_TIMEOUT`, `BACKEND_CAPABILITY_UNAVAILABLE`,
  `BACKEND_UNVERIFIABLE`, `NEW_CLIENT_SESSION_REQUIRED`, `ATTACH_LOCK_ERROR`,
  `ATTACH_LOCK_TIMEOUT`, `ATTACH_RUNTIME_DIR_ERROR`, `ATTACH_START_FAILED`
  (the backend lease could not be set up), or `other`

No port number, path or message is sent. The bridge honors the same opt-out
as the server, including its `--disable-telemetry` flag, and waits at most
two seconds for the record to leave before it exits.

### Fields excluded from telemetry payloads
- Source code, scene contents, file paths
- Project names (the slug is hashed before sending)
- Editor logs, console output
- Email, IP address and account fields

## Opting out

Telemetry is **on by default** — a fresh install posts usage
events to the maintainers' endpoint. There are two ways to opt out:

### Via the editor UI

Turn off **Godot AI → Clients & Tools → Settings → Telemetry**. Godot saves
the preference in Editor Settings. The current server stops sending immediately.
Enabling telemetry again takes effect on the next server start.

Godot passes `GODOT_AI_DISABLE_TELEMETRY` to servers it starts. Reconfigure
existing client entries so `godot-ai attach` gets `--disable-telemetry` and
passes the preference to any server it launches.

### Reaching a server the plugin did not spawn

The editor reasserts opt-out on every authenticated WebSocket connection.
It applies to all editors sharing that server until the process exits.
Re-enabling telemetry takes effect on a new server. Check `telemetry_enabled`
on `/godot-ai/status` when supported.

On first connection to an independently started server, a `connected` event
can be queued before the editor delivers its preference. Set the environment
variable on that server before launch to prevent this.

### Via environment variable

Set either environment variable to `true` / `1` / `yes` / `on`:

```bash
# Godot-AI-specific
export GODOT_AI_DISABLE_TELEMETRY=true

# Cross-tool convention also honored
export DISABLE_TELEMETRY=true
```

Explicit environment values update the editor preference across restarts.

### Effect

A disabled server starts without creating an ID, worker or telemetry directory.
It removes existing telemetry files. Opting out during a run stops collection
and discards queued events. The worker stays idle and files remain until the
next startup with telemetry disabled.

## Endpoint configuration

The default endpoint is `TelemetryConfig.DEFAULT_ENDPOINT` in
`src/godot_ai/telemetry.py`. Each POST contains an `events` array with
up to 500 records.

Self-hosters and CI flows can override the destination:

```bash
# Send to your own collector / database front-end instead:
export GODOT_AI_TELEMETRY_ENDPOINT=https://telemetry.example.com/events

# Optional: customize request timeout (default 1.5 seconds):
export GODOT_AI_TELEMETRY_TIMEOUT=2.5

# Optional: batch flush interval in seconds (default 900, minimum 1).
# Mostly useful for smoke tests that don't want to wait 15 minutes:
export GODOT_AI_TELEMETRY_FLUSH_INTERVAL=5

# Local-sink smoke testing (loopback endpoints are otherwise rejected):
export GODOT_AI_TELEMETRY_ALLOW_LOOPBACK=1
export GODOT_AI_TELEMETRY_ENDPOINT=http://127.0.0.1:7777/
```

Only `http://` and `https://` schemes are accepted; localhost is rejected
unless `GODOT_AI_TELEMETRY_ALLOW_LOOPBACK=1` is also set. Plain `http://`
to a non-loopback host is rejected (it would ship telemetry in cleartext)
unless `GODOT_AI_TELEMETRY_ALLOW_INSECURE_HTTP=1` is set. An invalid
override does **not** silently fall back to the baked-in default — it
disables sending and emits a warning, so a misconfigured self-host
can't accidentally ship events to the maintainers' endpoint.

## Where data is stored locally

Per-OS data directory:

- **macOS**: `~/Library/Application Support/godot-ai/`
- **Linux**: `$XDG_DATA_HOME/godot-ai/` (default `~/.local/share/godot-ai/`)
- **Windows**: `%APPDATA%\godot-ai\`

Two files:

- `customer_uuid.txt` — random installation ID
- `milestones.json` — one-shot event ledger (so each FIRST_X fires once)

Servers on different ports share these files. To reset them, close editors
and AI clients that could restart a server, stop all Godot AI servers for
this account, then remove only these two files.

## Adding a new plugin event

1. Add the name to the allowlist in
   `plugin/addons/godot_ai/telemetry.gd` (`_ALLOWED_EVENTS`).
2. Mirror it in `src/godot_ai/transport/websocket.py`
   (`_PLUGIN_EVENT_NAMES`).
3. Document the field shape here.
4. Add a test in `tests/godot/tests/test_plugin_telemetry.gd`.
