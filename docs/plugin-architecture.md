# Plugin architecture

[Tools](tool-surface.md) · [Clients](client-configuration.md) · [Server lifecycle](server-lifecycle.md) · [Updates](self-update.md) · [Verification](verification.md)

## Architecture Overview

The core shape is:

```text
AI Client -> stdio -> godot-ai attach
                         |
                         v
             authenticated MCP HTTP
                         |
                         v
                Python FastMCP server
                         |
                         v
          authenticated WebSocket (:9500)
                         |
                         v
                Godot EditorPlugin
```

The HTTP and WebSocket capabilities are independent, per-backend secrets. A
private capability record bootstraps local attach bridges and editor adoption;
secrets never appear in public session or Dock snapshots.

The plugin is persistent. It does not spin up per command. That is the foundation for:

- live editor inspection
- safe scene mutation
- session tracking (multi-editor, with per-call routing)
- runtime feedback loops (game-side capture, performance monitors, logs)

---

## Server Responsibilities

The Python server owns orchestration, not editor mutation.

That includes:

- FastMCP transport and registration. See [pinned dependencies](../pyproject.toml)
  and the [public tool inventory](TOOLS.md). Grouped tools expose the allowed
  operations in their input schemas.
- read-only `godot://...` MCP resources (sessions, editor state, scenes, nodes, scripts, project, materials, performance, test results) that mirror the cheap reads and don't count against tool-cap budgets
- per-call session routing — every Godot-talking tool accepts an optional `session_id`, bound at the `DirectRuntime` boundary so `require_writable` and downstream handlers see the pinned session, not the active one
- middleware that smooths over client quirks and shapes error responses: `PreserveGodotCommandErrorData` (outermost), `StripClientWrapperKwargs`, `ParseStringifiedParams`, `FoldFlatManageParams`, and `HintOpTypoOnManage`, followed by observational `TrackMcpSessions`. The first five positions are load-bearing; the tracker never reshapes requests or responses. The full inventory is locked by `tests/unit/test_server_middleware_order.py`, with rationale above registration in `server.py`.
- session registry and active-session resolution, with `<project-slug>@<16hex>` IDs and substring/path matching in `session_activate`
- request validation and structured error mapping (`protocol/errors.py`)
- job tracking for long-running operations and the deferred-response pattern for replies that flow back over a different channel (game capture)
- the `--exclude-domains` CLI flag and dock UI knob, so tool-capped clients (Antigravity, etc.) can drop entire domains at server start while keeping the four core tools alive
- CLI entry points for diagnostics and packaging (`python -m godot_ai`, the dev `--reload` runner via `src/godot_ai/asgi.py`)

Godot owns the editor lifecycle, client configuration and in-editor update
transaction. Python runs the MCP server and provides the closed-editor
release verifier. Both update paths check the signed inventory.

---

## Concurrency Model

The plugin must never behave like a blocking RPC worker. Godot editor APIs are main-thread sensitive, and `WebSocketPeer` requires polling.

### Receive Path

```text
WebSocket receive
       │
       ▼
command_queue append
       │
       ▼
_process(delta)
       │
       ├─ poll WebSocket
       ├─ drain queue within frame budget
       ├─ dispatch editor work
       └─ send responses
```

### Rules

1. Never call `EditorInterface` methods directly from WebSocket callbacks.
2. Queue inbound commands and dispatch them from `_process()`.
3. Use `call_deferred()` for scene-tree mutations.
4. Yield large read operations across frames where needed.
5. Gate writes on readiness state.
6. Use `EditorUndoRedoManager` for undoable scene mutations.

---

## Plugin Lifecycle

### `_enter_tree()`

- reject unsupported Godot versions before constructing the lifecycle
- if `addons/.godot_ai_update/pending.json` exists, hash the live tree against
  the marker's expected tree hash and record `success`, `rolled_back`, or
  `repair_required` before normal composition ([self-update.md](self-update.md))
- construct plugin-lifetime owners (`McpServerLifecycleManager`,
  `McpClientJobOwner`, and `McpUpdateManager`) with inert constructors
- construct the connection/dispatcher/debugger/log composition and lazy
  handler registrations
- attach the replaceable Dock as a view over copied owner snapshots
- on `repair_required`, keep that composition inert and show the exact paths;
  otherwise activate client work, lifecycle, transport, telemetry, and update
  discovery only after the complete composition exists, the installed tree
  verification has finished, and the pin-only client repin has run

### `_process(delta)`

- poll the WebSocket transport
- drain queued commands within the frame budget
- emit responses
- watch scene/play/readiness changes
- update the dock and log buffer

### `_exit_tree()`

Outer-to-inner teardown order matters (see #46). Client work first stops
accepting requests and realizes every worker thread. The connection stops
enqueueing commands before `Dispatcher.clear()` drops its lazy handler
instances and their Callables. The Dock, update manager, client owner,
connection, debugger plugin, and logger are then detached in that order while
their script types are still valid. Finally, the lifecycle either stops the
exact process named by its owned-process grant or detaches from an external,
keep-alive, or actively leased backend.

The Dock owns no client worker, update transaction, lifecycle episode, or
process authority. Replacing the Dock therefore cannot abandon background
work.

Client-owned `godot-ai attach` bridges add a second bounded-lifetime path. Each
stdio bridge probes the configured loopback endpoint, adopts a compatible
backend or starts an attach-owned one, and maintains an instance-bound lease.
Godot adopts attach-owned backends as external and has no authority to kill
them. If a plugin-owned backend has an active attach lease during normal editor
exit, teardown transfers it to detached lifetime instead of killing it; a later
editor reconnects to the same instance. Once there are no editor sessions and
the final bridge lease is released or expires, the Python idle reaper stops the
backend after its grace period. Explicit restart and update flows may still
replace a verified owned backend. The lease is lifecycle evidence, not
kill authority; lease calls are nevertheless authenticated by the same private
HTTP capability as the rest of the server.

### Self-update

The [update flow](self-update.md) verifies and activates a complete add-on
tree in the current editor. Keep the update runner independent of scripts it
replaces. A [v3 capsule](v4-migration.md) bridges the last signed v3 release.
Recovery can reopen an interrupted installation.

## Session And Readiness Model

The session model exists so the server can distinguish live editor instances and refuse writes when the editor is in an unsafe state.

`SessionRegistry` has one `_entries` table. Each row owns its pending/active
phase, immutable `Session` snapshot, exact WebSocket peer, and pending response
futures. The ACK transition publishes a reserved row; disconnect removes that
same peer's row and fails its work. Public callers receive immutable snapshots
rather than mutable registry records, and no parallel session/peer/future map
can drift out of sync.

### Session Metadata

- session id, formatted `<project-slug>@<16hex>` (for example, `godot-ai@7f9c3a10d8e426b1`) — the slug identifies the project while the cryptographic 64-bit suffix disambiguates same-project editors
- name (project basename)
- Godot version, plugin version, server version
- project path
- editor PID
- current scene, play state, readiness state
- last_seen heartbeat, used by `session_manage(op="list")` and stale-session diagnostics
- server launch tier (`dev_venv`, `uvx`, `system`, or `unknown`) reported via
  `session_manage(op="list")`; managed/adopted ownership is a separate lifecycle fact

### Readiness States

- `ready`
- `importing`
- `playing`
- `no_scene`

The exact set can evolve, but the behavior should stay the same:

- reads remain broadly available
- writes are rejected or constrained when the editor is unsafe
- `project.stop` remains explicitly allowed while already playing

#### Readiness gating — implementation contract

Write operations check session readiness (`ready`/`importing`/`playing`/`no_scene`) before executing. Plugin sends readiness in handshake and via `readiness_changed` events. Python `await require_writable_async()` in `handlers/_readiness.py` gates all write handlers; new write handlers must `await` it. Two layers self-heal a stale cache so a missed `readiness_changed` event can't strand an agent in `EDITOR_NOT_READY` against a writable editor: (1) every command response carries an envelope-level `readiness` field stamped by the plugin's dispatcher, piped through `sync_readiness_for_session` in the WebSocket transport — so the very next tool call after any state change refreshes the cache; (2) `require_writable_async` itself fires one `get_editor_state` probe before rejecting on a non-writable cached value, so the FIRST post-staleness call (which has no prior response to self-heal from) also recovers. Fast path (cache says writable) skips the probe — zero added latency in the common case. Any new plugin response builder (success, error, deferred reply, backpressure error) must include the envelope field; old plugins that omit it fall back to the event-driven path. Every `EDITOR_NOT_READY` emission carries `data.sub_code` naming the concrete editor state (`EDITOR_IMPORTING`, `EDITOR_PLAYING`, `EDITOR_NO_SCENE`, …) plus `retryable`/`hint` (#651 stage 1) — the top-level code is frozen (dashboards key on it), so never promote a sub-code to `error.code`. When the probe live-confirms `importing`, the gate holds the write and re-probes (~500ms interval, ~8s cap — telemetry-tuned constants in `_readiness.py`) instead of rejecting, since most import windows clear within seconds; past the cap it raises exactly the pre-hold error (#651 stage 2). The hold is importing-only — `playing` and every other blocking state stay fail-fast, and per-tool retry loops must not be added on top. GDScript emitters use `ErrorCodes.make_not_ready`; the sub-code vocabulary lives in `utils/error_codes.gd` (`SUB_*`) and `protocol/errors.py` (`EditorNotReadySubCode`), kept in sync by `tests/unit/test_editor_not_ready_hint_contract.py`. Only add a sub-code for a state the editor can report deterministically; undetectable busy states stay bare `EDITOR_NOT_READY`.

The plugin reports `importing` past `is_scanning()`, until the filesystem scan's native `sources_changed` (`McpConnection.ScanSettleTracker`): a full scan's worker clears the flag before script classes register (godotengine/godot#119505). The hold also covers a not-yet-covered filesystem root and a plugin-requested scan awaiting acceptance. It self-heals: after `FAIL_OPEN_MSEC` of the editor reporting neither scanning nor importing it releases with a warning. The tracker and its signal connection live on the plugin-owned connection from `start_scan_tracking()` to `teardown()`. Known limit: for a full scan started outside this plugin, a sample taken after its worker clears `is_scanning()` but before the engine's next process pass installs the new root reads as ready; the engine exposes no earlier signal for that scan.

---

## Jobs And Long-Running Work

Some operations should not pretend to be instant:

- export/build work
- reimports and filesystem refreshes
- screenshot capture batches
- large hierarchy or filesystem reads

The architecture should treat these as tracked jobs with:

- a stable job identifier
- progress or phase information where possible
- structured result payloads
- explicit partial-failure reporting when the work is composite

`batch.execute` in particular should promise ordered execution and clear per-step results, not fake atomicity.

---

## Game-Process Capture Bridge

The running game is always a separate OS child process — "Embed Game Mode"
on Windows, Linux, and supported macOS versions just reparents the game's window into
the editor via `SetParent` / `XReparentWindow` / remote-layer. The editor
never has direct access to the game's framebuffer through its own
`Viewport`, so anything that needs pixels from the running game has to ask
the game for them.

The plugin does this over Godot's editor-debugger channel — the same
channel Godot itself uses for the Remote scene tree, profiler, and
live-edit — via three cooperating pieces:

- `plugin/addons/godot_ai/debugger/mcp_debugger_plugin.gd` — an
  `EditorDebuggerPlugin` that registers on `_enter_tree`. `_has_capture`
  claims the `"mcp"` prefix. `_capture` routes the replies that come back
  from the game: `mcp:hello` (boot beacon), `mcp:screenshot_response`,
  `mcp:screenshot_error`.
- `plugin/addons/godot_ai/runtime/game_helper.gd` — an autoload the plugin
  registers as `_mcp_game_helper` via direct `ProjectSettings.set_setting`
  + `save()` on `_enter_tree` (the `EditorPlugin.add_autoload_singleton`
  convenience method only mutates in-memory settings and doesn't persist
  before Godot spawns the subprocess). The autoload guards on
  `Engine.is_editor_hint()` so it no-ops inside the editor itself — not
  `OS.has_feature("editor")`, which is a compile-time `TOOLS_ENABLED`
  check that returns true in the game subprocess too because it runs the
  same editor binary.
- Capture flow: the editor-side plugin waits for the game to beacon
  `mcp:hello` (proving its `EngineDebugger.register_message_capture("mcp",
  ...)` has run — Godot silently drops messages to unregistered prefixes),
  then sends `mcp:take_screenshot`. The game's capture replies with a PNG
  of `get_tree().root.get_texture().get_image()` as base64. The
  editor-side plugin pushes the reply back over the MCP WebSocket via
  `McpConnection.send_deferred_response` with the original `request_id`.

### Deferred-Response Pattern

The MCP dispatcher runs handlers synchronously and sends one response per
command. Game capture can't fit that shape: the reply arrives arbitrarily
later over a different channel. The dispatcher supports this via a
sentinel:

- Handlers that produce their reply out-of-band return
  `McpDispatcher.DEFERRED_RESPONSE` (a dict containing `{"_deferred":
  true}`). `tick()` skips auto-sending for these.
- The dispatcher threads the incoming `request_id` through `params` under
  the `"_request_id"` key (on a duplicated params dict — the original
  queued command is not mutated). Deferred handlers read it and hand it
  off to whatever async source ultimately produces the reply.
- When the reply arrives (debugger capture, timeout, etc.), the async
  source calls `McpConnection.send_deferred_response(request_id, payload)`,
  which JSON-serialises with `request_id` attached and ships it over the
  WebSocket just like a normal response.

This is the only pattern in the plugin today that decouples response from
handler-return. New tools should only reach for it when the work can't
fit in a frame and the reply genuinely has to flow back later — think
IPC, remote-debugger queries, multi-frame renders.

#### Deferred responses (tools whose reply flows out-of-band)

The dispatcher runs handlers synchronously and auto-sends one response per command. For work whose reply arrives over a different channel or spans frames — the game-bus tools (`editor_screenshot(source="game")`, `game_eval`, `game_command`) plus multi-frame editor work in the scene, script, filesystem, and project handlers — use the deferred pattern:

- Return `McpDispatcher.DEFERRED_RESPONSE` (a `{"_deferred": true}` sentinel dict). `tick()` skips auto-sending for these. `_call_handler` recognises it alongside `data` / `error` so the sentinel doesn't trip the malformed-result guard.
- Read the incoming request id from `params["_request_id"]`. The dispatcher injects it on a **duplicated** params dict so the original queued command isn't mutated. Hand it off to whatever async source will produce the reply.
- When the reply arrives, call `McpConnection.send_deferred_response(request_id, payload)`. `payload` must carry `data` or `error` in the same shape handlers normally return. The method attaches `request_id`, infers `status`, and pushes the JSON over the WebSocket.

This is the only pattern in the plugin that decouples response from handler-return. Reach for it only when the work can't fit in a frame and the reply genuinely has to flow back later (IPC, remote-debugger queries, multi-frame renders). Everything else should stay synchronous.

---

## Undo Contract

Every undoable scene mutation should use `EditorUndoRedoManager`.

The contract is:

- scene-tree mutations are undoable unless there is a strong reason otherwise
- file writes are not editor-undoable and should say so explicitly
- tool responses should make undoability obvious

This is part of product trust, not just implementation detail.

### Auto-create missing dependencies in the same undo action

When a write tool needs a sub-resource that may not exist yet (e.g. `animation_create` needs an `AnimationLibrary` on the AnimationPlayer; `particle_set_process` needs a `ParticleProcessMaterial` on the GPU emitter; `material_assign` with `create_if_missing=true` needs a `Material` on the mesh), do **not** error or do a separate setup write. Bundle the dependency creation into the same `create_action` so a single Ctrl-Z rolls back both:

```gdscript
var library = player.get_animation_library("") if player.has_animation_library("") else null
var created = library == null
if created:
    library = AnimationLibrary.new()

_undo_redo.create_action("MCP: Create animation foo")
if created:
    _undo_redo.add_do_method(player, "add_animation_library", "", library)
    _undo_redo.add_undo_method(player, "remove_animation_library", "")
    _undo_redo.add_do_reference(library)  # keep alive across undo→redo
_undo_redo.add_do_method(library, "add_animation", "foo", anim)
_undo_redo.add_undo_method(library, "remove_animation", "foo")
_undo_redo.add_do_reference(anim)
_undo_redo.commit_action()
```

Surface a `<dependency>_created: bool` field in the response so callers (and tests) can confirm the auto-creation actually happened. See `animation_handler.gd:create_animation`, `material_handler.gd:assign_material` (auto-creates a default material when `create_if_missing=true`), and `particle_handler.gd:create_particle` / `set_process` / `set_draw_pass_gpu_3d` for worked examples. The draw-pass handler also grows `draw_passes` when the target `draw_pass_N` slot doesn't exist yet — Godot only exposes `draw_pass_N` as a live property once the count is ≥ N, and naive `add_do_property` on a ghost slot silently no-ops.
### Value coercion: assert on the stored Variant, not on counts

JSON dicts like `{"r":1,"g":0,"b":0,"a":1}` only become `Color` / `Vector2` / `Vector3` if the coercer finds a matching property on the target node and that property's `TYPE_*` is in the coerce table. If the property is missing (wrong scene root type) or the type isn't handled, the raw dict is silently stored as the keyframe value and Godot plays garbage at runtime.

GDScript tests that just assert `track_count == 1` will pass even when coercion is broken. **Always read back via `track_get_key_value(idx, k)` and assert `value is Color` / `value is Vector3` / etc.** `test_animation.gd` `test_add_property_track_coerces_vector3_dict` is the reference pattern. The same rule applies to any future handler that takes JSON values intended to land as typed Variants in the scene.

Same principle for theme override pseudo-properties on Controls: assert `has_theme_color_override` (or constant/font-size/stylebox variant) before reading the value back with the regular getter — Godot 4.6 removed `get_theme_*_override`, and the presence check is what stops a broken override from silently resolving via the theme fallback. `test_ui.gd` `test_build_layout_theme_override_*` are the reference pattern.
### Auto-generated indices: look up at undo time, not do time

When a write tool mutates a resource whose index is assigned by Godot (`Animation.add_track` returns an int index, same for track keys, `MultiMesh.instance_count`, etc.), do **not** capture that index at do time and reuse it in the undo callable. Any other mutation landing between the do and the undo makes the index stale — the undo will then remove the wrong element (or error).

Instead, undo via a helper that resolves the index at undo time via a stable lookup:

```gdscript
_undo_redo.add_undo_method(self, "_undo_remove_track_by_path", anim, track_path, Animation.TYPE_VALUE)

func _undo_remove_track_by_path(anim: Animation, path: String, type: int) -> void:
    var idx := anim.find_track(NodePath(path), type)
    if idx >= 0:
        anim.remove_track(idx)
```

See `animation_handler.gd::_undo_remove_track_by_path` for the reference pattern. Cover with a test that interleaves a second mutation between the do and undo of the first (`test_animation.gd::test_add_property_track_undo_survives_interleaving`).
### Scene instancing: use GEN_EDIT_STATE_INSTANCE

When a tool instantiates a PackedScene into the edited scene, pass `PackedScene.GEN_EDIT_STATE_INSTANCE` to `instantiate()`:

```gdscript
new_node = packed_scene.instantiate(PackedScene.GEN_EDIT_STATE_INSTANCE)
```

This makes Godot treat the result as a real scene instance: the root shows the foldout icon, the `.tscn` stores a reference to the sub-scene rather than an exploded subtree, and the instance can be swapped or toggled editable via the usual editor UI. Don't manually set descendant owners to your scene_root — descendants of a scene instance stay owned by their sub-scene; overriding that breaks the instance link. See `node_handler.gd::create_node`.

---

## Security Model

The security posture should stay explicit:

- localhost-first by default
- project trust is explicit, not implied
- dangerous or privileged operations are clearly marked
- editor-side arbitrary code execution remains gated and exceptional
- mutation and execution paths are auditable enough to debug what happened

This should be visible in both the protocol and the user-facing docs.

### WebSocket trust boundary — the concrete contract

The editor WebSocket always binds `127.0.0.1`; `--allow-host` never widens it.
The HTTP listener binds `127.0.0.1` unless `--allow-host` names a range, and
the bind host plus the `FASTMCP_*` transport settings (path, stateless mode,
JSON responses, FastMCP's own Host guard) are passed explicitly so the
environment cannot change them. Without `--allow-host` the HTTP peer gate
also requires a loopback socket peer, so a listener moved off loopback by any
other means still refuses LAN clients (#1316).
Loopback is only the first layer. Every v4 backend also has an independent
32-byte WebSocket capability, published through the private per-port bootstrap
record.

The first request to a port never carries the HTTP bearer. The status probe
sends an HMAC over a fresh challenge, keyed by the record's capability, and
accepts only a reply with the server's HMAC over that challenge and body
(#1339; [server-lifecycle.md](server-lifecycle.md)). A process that takes the
port while the backend is down or still starting receives no credential.

One case still sends the bearer to a listener that has not answered the
proof: a server from 4.4.2 or earlier, which cannot. The editor does so only
after the operating system shows the listener is the current user's own
process, which could read the capability record itself. Another user's
process on the port, or a listener whose owner cannot be read, gets nothing.

The proof authenticates the listener for that probe exchange only. Later
lease and proxy requests open new connections to the port and send the
bearer, and nothing binds them to the process that answered the probe. If
that backend exits and another process takes the port, the next request
discloses the bearer of the backend that exited. Capabilities are generated
per launch, so that bearer authorizes nothing on any other backend; the
exposure is a spent credential, not a live one.

The handshake is mutual. The editor sends only a random nonce, verifies a
server HMAC over the protocol/nonces/server version, and discloses project and
session metadata only after that proof succeeds. The editor then HMAC-binds all
metadata into its response. The server reserves the session ID, sends the final
ACK, and publishes the peer only after that send succeeds. Missing/wrong
capabilities, duplicate JSON keys, replayed nonces, protocol-1/v3 frames, and
Godot versions below 4.7 fail closed. There is no tokenless retry or downgrade.

Before authentication, application handshake messages are limited to 8 KiB.
The editor configures its WebSocket receive buffer and message ceiling at
4 MiB before connecting because Godot fixes them during the WebSocket
handshake. The 8 KiB check runs after receipt, so it is not a pre-authentication
memory bound. The peer queue remains capped at 64 packets. Response
settlement is bound to the peer and request reservation that originated the
command, so an unsolicited or replacement peer cannot mutate a session snapshot
with a guessed request ID.

HTTP is separately bearer-authenticated and bounded. Status/lease routes do not
form an unauthenticated side channel. Private capability records are owner-only
on POSIX, and every ancestor of the record must be owned by root or the user
and closed to group/other writes (the canonical sticky temp roots excepted). A
link component is followed only when both the link and its parent are owned
by root or the current user, and the parent is closed to group/other writes.
This includes ostree's `/home -> /var/home` and Steam pressure-vessel's
user-owned equivalent. The namespace root must meet the same owner/write
requirements. The target's components are walked under the same rules, the record file itself
is never followed, and a chain longer than eight links fails closed. The
plugin, which cannot see file ownership, follows a link only below a directory
closed to group/other writes; the server, which publishes the record, is the
side that verifies root/current-user ownership.

Flatpak and Steam's pressure-vessel run in a user namespace that maps only
the invoking user, so the host's root-owned `/home` (`/var/home` on ostree)
reads back as the kernel's overflow UID (65534). Inside a namespace whose
`/proc/self/uid_map` has no range containing that UID, the owner of a
component walked on the way to the home directory is therefore not tested
when it is that UID. OpenSSH's `StrictModes` stops at the home directory
for the same reason: where the administrator placed it is the administrator's
concern. Such a component must still be closed to group/other writes. The home
directory, everything below it, and any path that does not lead to it keep the
root/current-user ownership test. Where a mapped range contains UID 65534 it
is a real account and stays refused: `nobody` in the initial namespace, and
the container's own `nobody` in a rootless container that maps a subordinate
ID range. Flatpak and pressure-vessel map no other account into the sandbox,
so nothing inside it can own or write such a directory, and the client outside
still applies the full test to the same path with real owners.

Flatpak sets `XDG_CONFIG_HOME` to the app's own `~/.var/app/<id>/config`. When
`/.flatpak-info` grants the sandbox `host`, `home`, or the whole of
`xdg-config` read-write, the plugin and the server use the host's config
directory instead (`HOST_XDG_CONFIG_HOME`, else `~/.config`), which is the
directory a client outside the sandbox reads. Without such a grant they keep
the per-app directory, where an `xdg-config/godot-ai` grant is mounted if the
sandbox holds one, and otherwise an outside client needs
`GODOT_AI_CAPABILITY_DIR`
([setup guide](steam-capability-directory.md)). On Windows, v4 uses fixed per-user roots
and rejects detectable reparse traversal, but does not claim secrecy or
integrity against another local account or malicious code already running as
the same user.

### Project paths: links and `user://`

Handler path checks are lexical, so `McpPathValidator` also refuses writes,
and reads that return file contents, through a symlink, junction or reparse
point inside `res://` (#1305). A scene save checks the scene's own path and
every external resource it references that the editor could write back,
because `EditorNode::_save_scene` also saves modified external resources
(#1320).

`user://` is not a sandbox against the project's own settings (#1317). By
default it resolves to `<OS data dir>/godot/app_userdata/<project name>`, but
with `application/config/use_custom_user_dir` on it resolves to
`<OS data dir>/<custom_user_dir_name>`. Godot keeps `/` in that name and
replaces only `..` and `:*?"<>|`, so a project can point `user://` at another
application's data folder without any link. `user://` paths are only checked
lexically for traversal. Reads that return file contents from `user://` (JSON
loaded by `resource_manage`) refuse links below `user://`, and are refused
outright while a custom user dir is set.

---

## Architecture Constraints That Still Matter

- Godot-side save operations can trigger re-entrant frame processing
- plugin reload is special and needs explicit reconnect handling
- the active session model must stay coherent as multi-instance support grows
- any new runtime-feedback tools must respect the same queueing and readiness rules as existing write tools

## Custom Tools (Third-Party Addons)

Other Godot addons can register their own MCP tools with the `custom_tools/`
registry. The design keeps every trust decision in the editor process and
every advertisement decision in the user's hands.

### Registering

```gdscript
var spec := McpCustomToolSpec.new()
spec.name = "gdunit_run"                       # ascii identifier, unique
spec.description = "Run the GdUnit4 suite"     # agent-facing, ≤600 chars
spec.params_schema = {"type": "object", ...}   # JSON Schema, ≤8 KB UTF-8
spec.script_path = "res://addons/my_addon/mcp_handler.gd"
spec.method = &"run_suite"                     # func(params: Dictionary, ctx: McpCallContext) -> Dictionary
spec.source_path = "res://addons/my_addon/plugin.cfg"
McpToolRegistry.get_instance().register(spec)  # or batch_register([...]) — atomic
```

Handlers are materialized lazily from `script_path` (hot-reload safe, #229);
`source_path` is a cooperative collision/ownership policy, NOT a security
boundary — same path replaces (hot reload), different path colliding on a
name is rejected. `spec.validate()` enforces the budgets at register time.

### The call context — stable surface

`McpCallContext` hands handlers `request_id`, `session_id`, `deadline_msec`,
`spec`, `is_expired()`, and `send_deferred(payload)` (for `deferred = true`
specs). Underscore-prefixed members are internal wiring — published
`class_name`s are permanent compat surface, so the addon-facing API is kept
deliberately narrow. Params arrive UNVALIDATED: `params_schema` is
advertised to agents, but the handler owns its own input validation.

### Exposure: custom_manage vs promoted

Every enabled tool is reachable through `custom_manage(op="list"/"invoke")`
and the `godot://custom-tools` resource ("active session only" — list and
invoke always resolve the same editor). A spec with `promoted = true` opts
into ALSO being registered as a first-class MCP tool named
`custom_<name>`, advertising the addon's `params_schema` verbatim so MCP
clients validate params natively. Promotion is capped server-side
(`MAX_PROMOTED_TOOLS` in `services/promoted_tools.py`) to protect the
repo's tool budget; overflow stays behind `custom_manage`, and the sync
follows every catalog change live via `tools/list_changed`.

### User control (dock)

The dock's Tools tab lists every registered custom tool with its source
addon and a per-tool checkbox. Toggles apply immediately: a disabled tool
is dropped from the catalog push (never advertised), rejected at dispatch
with `CUSTOM_TOOL_DISABLED` (covers stale client lists and
`batch_execute`), and its promotion is withdrawn. The choice persists
per-project via `EditorSettings` project metadata — deliberately not
machine-global, and not `project.godot` churn.

### Execution contract

`requires_writable` gates play/import on BOTH sides (plugin wrapper and
server handler). `deferred = true` tools must reply via
`ctx.send_deferred` within `timeout_ms` (500..120000 ms, honored by the
server-side future too); a handler that defers without declaring it is an
error, and deferred tools are rejected from `batch_execute` (their reply
would outlive the batch response). Only `undoable = true` tools may join
`batch_execute(undo=true)`.
