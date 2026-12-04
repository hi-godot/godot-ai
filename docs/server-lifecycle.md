# Server lifecycle, authority, and plugin reload

Part of the Godot AI agent guide — see [AGENTS.md](../AGENTS.md) for the
always-loaded rules.

Godot AI v4 has one lifecycle owner:
`plugin/addons/godot_ai/utils/server_lifecycle.gd`. The plugin root captures an
immutable launch plan on the main thread, configures the owner without side
effects, completes composition, and only then activates it. When
`addons/.godot_ai_update/pending.json` exists, the root first hashes the live
tree against the marker and records the outcome
([self-update.md](self-update.md)); a `repair_required` outcome keeps the
plugin inactive. Otherwise the root may construct owners and UI but keeps
`_normal_start_released == false`: lifecycle start/restart/recover and all
other normal client, update, transport, and telemetry effects remain barred
until that post-restart tree verification and the pin-only client repin have
finished. Stop remains available so shutdown cannot be trapped behind the
release gate.

## Diagnosing slow plugin startup

Enable **Godot AI > Log Startup Timing** in Editor Settings, or set
`GODOT_AI_STARTUP_TRACE=1` before launching the editor. Existing `phase=`
records report the time since the preceding phase. A long `server_start`
phase therefore includes endpoint selection and launch-plan discovery; it
is not evidence that server launch itself took that long.

Paired `call=<name> begin` / `call=<name> end elapsed_ms=...` records separate
synchronous endpoint selection, environment warming, worktree and command
discovery, port reservation checks, lifecycle configuration, and startup
release. These records use a monotonic clock and leave the coarse phase
clock unchanged. They contain fixed operation names and timings, not
command arguments, environment values, or capability paths. The timings
measure the synchronous calls only; asynchronous startup is still reported
by lifecycle progress and the final `done path=...` record.

If startup stops after a call's `begin`, retain that line and the surrounding
log: the matching call has not completed. This identifies where to investigate,
not the underlying cause. An `end` indicates return, not successful startup;
consult the adjacent lifecycle error if the endpoint was refused. Disable the
setting after collecting a trace. Tracing does not change startup timeouts,
authentication, or retries.

Launcher discovery adds `lookup=` records when startup tracing is enabled.
Each record names the lookup tier and result, elapsed milliseconds, and
execution flags. A `cached_miss` means an earlier lookup returned no path;
it does not establish that the executable is absent or explain the earlier
failure. Failed and successful lookups also retain the bounded absolute
candidate paths and the selected path when available; raw command output and
environment values are omitted. The dock's explicit Refresh retains its
existing negative-cache recovery.

A failed Windows launch can also report bounded snapshot diagnostics naming
the capture pair or its first or final member and a fixed failure category.
`collector_null` means the collector returned no usable snapshot; it does not identify the
underlying operating-system exception.

A proof that times out or is refused adds one identity-capture record. It
names the proof stage (`launch`, `first_server`, or `final_server`), one fixed
failure category (`process_query`, `json_shape`, `ancestor_capture`, or
`identity_mismatch`), the PID, creation-time identity, attempt, and elapsed
milliseconds. When the collector recorded its own refusal, the record also
carries that refusal as `detail` and, for an ancestor row, its `depth`.
Process-query failures mean the collector did not return a usable result;
JSON-shape failures mean the returned structure was invalid; ancestor-capture
failures identify an invalid ancestor row or lineage; identity mismatches mean
the observed fingerprint or lineage changed. The records never include raw
command lines or capability values. These diagnostics do not grant process
ownership or change the checks required before stopping a process.

## Upgrading from a pre-v4 installation

A verified pre-v4 to v4 update selects two free loopback ports before starting
client migration or the server. It stores the pair in
`godot_ai/v4_endpoint_ports` and uses that same pair for the capability record,
server launch, editor connection, and repinned client entries. Later updated
editors reuse the pair. The historical `godot_ai/http_port` and
`godot_ai/ws_port` settings remain available to older plugins. A normal v4
update without this override keeps its existing custom ports.

This avoids waiting for an already-running v3 bridge to release its server.
The old bridge cannot authenticate to v4, and updating its configuration does
not change the running process. Reload the AI client's MCP configuration and
reconnect once; clients that cannot reload configuration need an application
relaunch. The editor can connect to v4 while the old bridge remains running.
No legacy server is killed or treated as authenticated by this migration.
A repinned global client entry now targets the new server; other projects
still using older plugins need their own plugin update or explicit endpoint
configuration to join it.

On Windows, client-config rewrites retain complete newline sequences even
when the existing file uses CRLF. Upgrade checks parse the raw TOML bytes so
text-reader newline normalization cannot hide an invalid trailing carriage
return.

Endpoint selection is bounded. If no pair is available, startup remains
blocked with a retry button. A malformed saved pair also blocks startup;
correct or remove the named Editor Setting before retrying. The dock's port
changes update the complete saved pair once the override exists. Ordinary
capability and ownership checks still apply if another process takes a port
between selection and launch.

## One serialized episode

The lifecycle stores one tagged episode with these states:

```text
DORMANT -> STARTING -> READY
                    -> BLOCKED
READY   -> STOPPING -> DORMANT
BLOCKED -> RECOVERING -> STARTING
```

An authenticated endpoint that drops moves `READY -> BLOCKED(endpoint_lost)`
and revokes the connection, then schedules one re-probe. Successive losses
without a full minute in `READY` use delays of 1, 2, 4, 8, and 16 seconds.
Automatic recovery probes the existing backend before deciding whether to
launch. A lost socket does not
authorize killing a healthy shared backend. For an owned process, the probe
checks the PID, fingerprint, authenticated endpoint, and listener identity
before retaining ownership. If the process is dead and both ports are free,
recovery may launch a replacement through the normal startup path. An identity
that cannot be proven blocks recovery. The dock's explicit Restart remains a
separate process-control action.

After five recovery attempts, another loss stays blocked until Restart. A
server that holds `READY` for 60 seconds earns a fresh budget on its next loss.
A failed recovery probe can leave the lifecycle blocked immediately; the five
delays limit repeated disconnects, not retries of a single failed probe.

The same budget bounds a start probe whose occupant is unproven: a
godot-ai capability record names the port, yet the status probe through it did
not complete, or a Windows listener table could not be read. The record proves
nothing about who holds the port. The occupant may be a peer server slow to
answer, one whose listener died, or an unrelated process behind a stale
record, and nothing tells them apart. So the block keeps its probed reason,
is re-probed on the five delays instead of blocking at once, and after the
last attempt stays `BLOCKED` until the user frees the port or the occupant
answers and clicks Restart. That evidence never makes the occupant
replaceable, and an owned endpoint keeps its process grant through the
re-probe, with every attempt re-checking the same identity. A foreign occupant
that answers, a pre-v4 server, and an incompatible version still block at
once.

Once either budget is spent, a read-only watch runs every 60 seconds (#1294).
Each check repeats the start probe without leaving `BLOCKED`. Only a server
the probe proves (an authenticated record that matches the live status) is
adopted, or owned again when this editor still holds that process's grant.
Every other result keeps the block unchanged. The watch never launches, stops
or replaces a process, so a server that comes back later, for example from
`godot-ai attach` or a restart after a crash, is picked up without a spawn
storm. Restart, Stop or any new episode ends it. `adoption_watch` in the status
reports it, and the dock adds "watching..." to the blocked heading.

A backend whose HTTP listener is closed by the event loop after an accept
failure (Windows reports `WinError 64` and the proactor stops accepting)
shuts itself down, releasing both ports and its capability record so the
next editor or bridge can start a fresh one. Two independent triggers share
one exit: the loop's exception handler for the accept-failure report, and a
listener probe that connects to the HTTP port on the listener's loopback
address family (`::1` for IPv6-only binds, `127.0.0.1` otherwise) every poll
interval. The probe arms after one successful connect, stops once an ordinary
server shutdown begins so listener closure during request draining cannot force
an early exit, and requires `PROBE_FAILURE_THRESHOLD` consecutive failed polls
to request shutdown, so a single slow poll under load cannot kill a healthy
server. The process sends itself `SIGINT` once.

Only the CLI's non-reload HTTP transports arm these triggers
(`create_server(exit_on_listener_loss=True)`), because the signal ends the
whole process. In-process tests, embedding hosts, and `--reload` leave them
off. The lifespan restores the previous loop exception handler on exit.

Startup effects are `PROBE`, `LAUNCH`, and `PROVE`; control effects are
`REPLACE` and `STOP`. Every effect carries the active episode ID. Completion
for an older or cancelled episode is discarded, so a late worker cannot revive
state from a superseded start/stop/replacement attempt. The lifecycle exposes
copied snapshots and narrow effect signals; it does not retain the plugin or
Dock and has no generic `_host.*` callback surface.

## Capabilities are not process authority

The three authority values are deliberately separate:

- `TransportAuthority` contains the HTTP/WS ports, server instance ID, and the
  two independent private capabilities. Its public snapshot omits both
  secrets. It permits authenticated communication, not process control.
- `OwnedProcessGrant` binds a PID to a process fingerprint captured after the
  launched backend publishes and proves its capability record. Stop/restart
  rechecks that exact identity before killing anything.
- `ReplacementAuthorization` is created only from an explicit Dock intent. It
  is short-lived, bound to one instance/version/port tuple, and spend-once.
  Re-probing must match that tuple before replacement proceeds.

Possessing transport metadata, seeing a branded status response, or occupying
the expected port never upgrades into kill authority. A foreign,
unauthenticated, changed, or otherwise unproven occupant leaves the lifecycle
in `BLOCKED`.

## Startup and adoption

Status probes share a three-second deadline during normal startup, recovery,
and post-update adoption. The former 800 ms normal-start window could reject
a healthy backend whose authenticated status took over a second. This gives
slow responses a finite settling window; it does not retry a failed probe on
its own (an occupant left unproven joins the endpoint budget described above)
or eliminate concurrent-launch races. An unanswered port with no record can
still leave startup blocked when that deadline expires.

1. Read the private per-port capability record.
2. Probe `/godot-ai/status` with a proof of the record's HTTP capability over
   a fresh challenge, never the bearer itself, and enforce the 8 KiB response
   bound. Believe the reply only with the server's proof over the same
   challenge and body. A server from 4.4.2 or earlier cannot answer the
   proof; the bearer follows only when the operating system shows the
   listener is the current user's own process (see the status route below).
3. If the authenticated endpoint has the expected version and WS port, adopt
   its transport authority. Adoption deliberately carries no process grant.
4. If the HTTP port is free, check the WebSocket port too: the server binds
   both before it publishes anything, so a held WebSocket port (a server moved
   off the HTTP port, another editor) blocks the start with `ws_occupied` and
   names `godot_ai/ws_port` instead of dying at the server's preflight. The
   dock's port picker moves both ports and keeps whichever one is free. Then
   launch the configured command with fresh independent HTTP and WebSocket
   capabilities.
5. Wait for the new capability record, authenticate status, and bind the live
   process fingerprint before publishing `READY`.

Two diagnostics sit around step 4. On Windows the plugin creates and probes
the capability directory before it spawns: the server would otherwise create
it with `mode=0o700`, which CPython renders as a DACL of SYSTEM, Administrators
and OWNER RIGHTS only, and a directory first created by an elevated process is
unusable from the user's unelevated editor, server and bridge (#988). A failed
probe blocks the start with the exact directory path and permission guidance;
the server and the `attach` bridge report the same message from their side.
Restore the Windows account's access to that directory and reopen the editor
and clients unelevated. The diagnostic never recommends deleting a directory
based on its name. The plugin also passes `--startup-report <user://...json>` beside
`--pid-file` and removes any stale report before the spawn. A server that
fails before publishing its record writes `{pid, error, message, hint}` there
(a port already in use, an unwritable directory, an import error); the first
report wins and the record's publication disarms it. The dock appends that
text to "exited before publishing capabilities", to the proof timeout, and to
a launch whose process identity could not be captured (the process usually
died refusing to start, and the report says why). The report is quoted,
bounded and never interpreted.

A launch can die before Python runs at all: uvx refuses an interpreter, finds
no wheel under `--no-build`, or hits a proxy or cache failure, and no report is
written (#1165). The spawn still discards the child's output. Piping the
server's stdio would tie every later log write to pipes the editor must keep
draining, and those pipes close when the editor exits while the server keeps
running for keep-alive, attach leases, or adoption by the next editor. Instead,
when the launched process has exited, no startup report exists, and the launch
is `launch_unproven` or the proof finds it `launch_gone`, the plugin re-runs the
same command once with only `--version` appended. That re-run repeats uv's
interpreter, resolution and download steps and the server's dependency check,
then exits without binding a port. It goes through `McpCliExec` with a
10-second bound, a kill on timeout, the same uv environment isolation and no
capabilities. A non-zero exit appends ` Launcher reported: <line>` to the block
message, which the dock shows and the editor log prints. The line is uv's
`error:` line when there is one, otherwise the last line of a Python traceback,
the first non-progress line, or a `warning:`, capped at 300 characters. A
re-check that succeeds or times out adds nothing.

When the HTTP port is held and a capability
record exists for it but does not authenticate the occupant, the block names
the reason (a probe timeout, a different instance, a non-godot-ai listener).
When no readable record exists on Windows, the block checks whether an
MSIX-packaged client's redirected copy exists under
`%LOCALAPPDATA%\Packages\*\LocalCache\Local\godot-ai\capabilities` and, if
so, names the package and sets the wording-only `packaged_client_record`
hint. That check lists directories only and follows no link. It never opens
the file, and it grants no transport or replacement authority
([port-conflicts.md](port-conflicts.md#windows-a-packaged-ai-client-hides-the-record)).

The Python server owns the private record and a per-port launch claim. A
launch that cannot take the claim waits ten seconds for the incumbent, then
fails; the failed lifespan ends the process by itself, and its startup report
carries the cause. HTTP and lease routes require the HTTP bearer. The status
route accepts the bearer too, but neither the editor nor the attach bridge
sends it there to a listener it has not identified: a status probe is the
first request to a port, before the listener is known to be a godot-ai
server, so the bearer would go to whoever holds the port (#1339). The probe sends a random challenge and an HMAC over
it, keyed by the record's HTTP capability, and believes a reply only when it
carries the server's HMAC over the same challenge and the exact response
body. That proof is accepted on `GET /godot-ai/status` and nowhere else, so a
listener that captures one can at most read the real server's status
document. A godot-ai server from before the proof (4.4.2 or earlier) refuses
the scheme and can only be verified with the bearer. The editor sends it
only after the operating system shows that the listener on the port is the
current user's own process: every listening socket's owner in
`/proc/net/tcp` on Linux, the owner SID of every listening PID on Windows,
and on macOS an `lsof` listener of the current user on exactly
`127.0.0.1:<port>`. Such a process can already read the capability record,
so the bearer tells it nothing new. This is what lets an update replace the
old server that an attached AI client keeps alive across it. When ownership
cannot be shown, the editor blocks with a message naming an older server
and does not adopt or replace it. The ownership check and the request are
not atomic: a bearer sent after the listener changed belongs to the
instance that just left the port. The attach bridge has no such check and
exits with `BACKEND_UNVERIFIABLE`. The
editor WebSocket stays on IPv4 loopback and uses a transcript-bound
challenge/response before the editor reveals project metadata. There is no
legacy v3 protocol fallback, tokenless retry, or bare URL fallback in v4. One
deliberately untrusted read exists beside the probe:
when the port is bound and the authenticated probe finds no record, the
lifecycle performs a single bounded, tokenless GET of `/godot-ai/status`
and, only if the body claims `name: godot-ai` with a `3.x`
`server_version`, words the BLOCKED message as a pre-v4 server kept
alive by a client's old bridge. That result never enters the probe
outcome, never becomes a transport, and grants no replacement or kill
authority; the occupant stays `replaceable: false`. After an update the
plugin re-probes such a block slowly for about three and a half minutes,
long enough for the old bridge's lease and the server's idle backstop to
run out once the user quits and relaunches that client.

An adopted backend remains external. Ordinary teardown drops the transport and
leaves it running. A plugin-launched backend is stopped only with its matching
owned-process grant, except when `keep_server_on_exit` is enabled or a live
attach lease requires continuity; in either case the plugin deliberately
detaches. Lease counts are finite and authenticated like every other HTTP
route.

Replacement keeps the new child in its port wait for at most 60 seconds. A
Windows upgrade recorded the old 15-second wait expiring after 15.020 seconds,
while the incumbent released the port 25.262 seconds after the wait began.
The longer bound preserves the existing process checks before termination.
Python applies the same 60-second cap. Waiting for the child to announce its
port-wait phase remains bounded at 120 seconds; capability proof starts after
replacement returns and has a separate 180-second deadline.

## Command discovery

The immutable plan uses one three-tier command order:

1. `.venv/bin/python -m godot_ai` for a nearby development checkout;
2. isolated/no-config/no-build `uvx --from godot-ai==VERSION godot-ai` with
   official PyPI explicit for an exact user version;
3. a matching `godot-ai` executable as the system fallback.

`PYTHONPATH`, ports, exclusions, allow-host ranges, telemetry preference,
keep-alive policy, PID-file path, and command argv are captured on the main
thread. Worker effects consume those copied values and do not read mutable
EditorSettings or environment state.

For Python auto-reload during development, start one explicit external server
from the intended worktree:

```bash
script/serve-this-worktree
```

The script prepends that worktree's `src/` and starts Uvicorn with `--reload`;
the editor adopts it through the same authenticated capability boundary. The
Dock does not own or kill this external reload supervisor.

## Headless and unsupported editors

Normal headless launches return before server composition. Set
`GODOT_AI_ALLOW_HEADLESS=1` only for intentional CI/editor sessions. Godot 4.5
and 4.6 are below the v4 floor and return even earlier: they emit the Godot 4.7
requirement and construct no lifecycle, exporter, updater, transport, or client
worker.

## Plugin reload

`editor_reload_plugin` disables and re-enables the plugin in the same editor.
All client threads are realized, dispatcher references are cleared, transport
is torn down, and the lifecycle either stops its exact owned process or detaches
according to the rules above. The Python handler waits for a distinct
authenticated replacement session; it never treats the old session entry as a
successful reload.

The tool reserves its reload before scheduling the scan. The dispatcher blocks
nested ticks and stops starting queued handlers after returning the reload
response. The reservation holds through scan completion and plugin teardown;
a scan timeout releases it so queued commands can resume. This prevents a later
handler's filesystem operation from pumping an already-scheduled tool reload.
`reload_plugin` is rejected inside `batch_execute` before any batch operation
runs. Previously started deferred work retains its existing lifetime rules;
this command-dispatch gate does not certify its quiescence or cover a Dock
callback scheduled while a handler is already executing.

The editor tool first waits for the filesystem's main-thread completion
notification, not merely `is_scanning() == false`: that worker flag can clear
before Godot applies resource/script reloads. One bounded native-signal handoff
survives those script reloads without retaining a suspended handler coroutine.
A real-time sixty-second deadline leaves the plugin unchanged on timeout;
duplicate requests are refused, stale callbacks cannot consume a later request,
and direct reload cancels pending scan work. The script-work ledger remains
busy until this handoff actually completes or is cancelled. The transaction
coordinator already has its own notification-driven scan state and is unchanged.

Ordinary reloads from the editor tool, Dock, and pre-mutation update-abort
recovery share `utils/plugin_reload.gd`. It requires an enabled plugin, toggles
it, verifies re-enablement, then saves project settings **after** the engine's
enable call has completed. Startup/autoload callbacks may save the temporary
disabled list during that call; without the final save, a working reloaded
plugin can be disabled on the next editor start. Enable/save failures are
reported, not treated as persisted success. This helper does not replace or
relax the transaction coordinator's separate quiescence and readiness protocol.

The Dock's managed-server control is visible only in developer mode. It starts,
restarts, or stops only the lifecycle's exact fingerprinted child. If the port
belongs to any external process—including `serve-this-worktree`—the control
reads **External Server Running** and is disabled; stop that process at its
owner rather than transferring kill authority to the Dock.
