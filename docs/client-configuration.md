# Client configuration

Part of the Godot AI agent guide — see [AGENTS.md](../AGENTS.md) for the always-loaded rules.


The registry + strategy system that auto-configures MCP clients.

## Client configuration

The plugin auto-configures every registered MCP client via a registry + strategy
system in `plugin/addons/godot_ai/clients/` —
`_registry.gd::_CLIENT_SCRIPT_PATHS` is the authoritative list. Read that directory for the mechanics; two
rules are not visible in the code:

- **Descriptors are data only** — no `Callable` fields, no control flow. Strategies
  interpret the data. `test_descriptors_are_data_only` enforces this (issue #229:
  hot-reloaded per-client lambdas raced with worker threads).
- **No per-client branching inside strategies.** Non-standard entry shapes are
  expressed declaratively on the descriptor (`entry_url_field`, `entry_extra_fields`,
  `command_shape`, `command_initial_fields`, `command_legacy_keys`,
  `config_path_candidates`). Adding a client
  with a shape one of the existing strategies already writes means exactly two
  things: write `clients/<name>.gd` extending `McpClient`, then append its
  script path to `_CLIENT_SCRIPT_PATHS` in `_registry.gd`. No edits to the
  dock, the facade, or the strategies. A client whose config language is a
  genuinely new shape gets a small dedicated strategy instead (DeepSeek
  Harness' loader `insert` list is the current example: `_dsh_strategy.gd`,
  dispatched on `config_type "dsh"`), plus the matching branch in
  `client_configurator.gd` and `_manual_command.gd`.

### Path resolution fails closed

Every descriptor path is `~`- or `$VAR`-rooted and expands through
`_path_template.gd`. A token that cannot be resolved — the variable is unset, or
a dock worker is reading an env snapshot that was never warmed — is **left in
the string** rather than replaced with an empty string. Substituting the empty
string is what turned `$USERPROFILE/godot` into `/godot`, a root-relative path
that `is_absolute_path()` accepts, so every fail-closed guard in this layer
waved it through and Configure wrote somewhere the user never named.

The invariant that replaces it: **a resolved config path is absolute or it is an
error**. `McpClient.resolved_config_path_details()` enforces it for every
descriptor path (both env overrides, `config_path_candidates`, and plain
`path_template`), `_json_strategy.gd::_load_merge_tiers` enforces it for Pi's
merge tiers, and `McpAtomicWrite.write` refuses a non-absolute destination as a
last line of defence. The dock reports the unexpanded path, which still shows
what failed to resolve.

MCP tools `client_configure`, `client_remove`, and `client_status` expose this to
AI clients.

Client-owned attach entries carry an authenticated stdio launch command rather
than a persistent HTTP URL. Cherry Studio is not advertised in v4 because its
servers live in an internal database and it has no verified dynamic-capability
or stdio configuration surface. The dock captures
ports, canonical excluded domains, plugin version, dev/user mode, and the
telemetry preference on the main thread, then workers resolve the same three
launch tiers used by server startup (dev venv → exact-version uvx → matching
system install). A disabled telemetry preference renders as
`--disable-telemetry` on the attach argv — the env-injection path that covers
plugin-spawned servers never runs for a client-spawned bridge or its backend
(see docs/TELEMETRY.md). Package pins, command paths, ports, exclusions,
telemetry, and required uv options are verified as launch drift. In config
files read back by the plugin, Windows treats `/` and `\` in the launcher
command as the same; other platforms compare it exactly, and arguments are
always compared exactly. After an
update restarts the editor and the live tree verifies, the plugin repins
configured clients automatically when exact old-launch readback matches. The
drift banner's **Reconfigure** button is the manual repair when the
post-update repin reports drift, and after a port change, telemetry toggle or
tool-domain change. It leaves alone a client set up for a different port
that another program is listening on (possibly another editor), one on
another machine, one whose server it cannot tell, one whose port it could
not check, and a scoped CLI client (such as Claude Code at project or local
scope) whose user-scope entry Configure would also remove; an entry already
on this editor's own port is treated as drift and repaired; click the
button on that client's row to move it, labelled **Use With This Editor**
when another program holds the port. Click **Retry** on a row for a client
the plugin could not read, or **Retry client migration** in the update banner when the
post-update repin fails and startup stays blocked. Never silently fall back to a
bare `uvx` command for these entries—report ERROR and leave the config untouched
when no verified tier exists.

The uvx tier is isolated/no-config/no-build and names official PyPI explicitly.
It also carries the release's fixed `dependency_cutoff` from `plugin.cfg` as
`--exclude-newer`, with only `godot-ai` exempted so the release itself can be
uploaded after preparation. Server startup, client attach and package prewarm
share this policy. After a successful update, the plugin can migrate an exact
previous launch, including its old cutoff or legacy absence of one. It reads
only `addons/.godot_ai_update/backup/<from_version>/plugin.cfg` when the outcome
names that same retained backup and the metadata version matches. This binds
metadata to the update path/version; it does not independently authenticate the
previous tree. Missing or malformed backup metadata cannot authorize a cutoff
change. Other command, index, port, telemetry or domain drift still requires
Configure. All actual launches use the current cutoff; the previous policy is
constructed only as a readback expectation. If uv rejects the cutoff options, upgrade uv; the plugin
does not retry with unbounded dependency resolution.
Godot-owned server/prewarm spawns also clear inherited uv resolution controls;
client-owned bridges carry the same resolver policy in their persisted argv.
Only the process-local qualification switch documented in the release plan may
omit the public-index options, and it never persists its private endpoint or
credentials. This removes ambient alternate-index authority; it does not bind
the bytes later returned by public PyPI. PyPI/TLS, the selected uv executable
and cache, and same-user machine integrity remain runtime trust roots.

Dock-initiated Configure attempts to pre-build the pinned `godot-ai==X` uv
environment before the Dock reports completion (`prewarm_attach_plan` /
`prewarm_attach_launch`). When that best-effort prewarm succeeds, the first
client spawn is a warm cache hit.
Without it the *client* pays for building ~67 packages on its own critical
path, which flashes a terminal window on Windows (#851) and can overrun an MCP
client's default 30s connect timeout—the tools then appear to vanish until a
restart. Only the `uvx` tier is warmed; dev-venv and system launches run an
already-installed package. The warm is best-effort and never rewrites or rolls
back a successfully verified config entry. MCP `client_configure` keeps its
mutation-only deferred contract and deliberately skips this Dock convenience.
The Dock relabels the button `Installing…` while it runs so a cold build does
not read as a hang.

### Global mutation lock and recovery

Every automatic Configure or Remove operation—JSON, TOML, YAML, CLI, DSH, and
post-update client repinning—acquires one account-wide
durable lock at the exact path reported by
`McpClientMutationLock.recovery_message()`. It lives below the OS config
directory rather than `user://`, because global client configuration is shared
by every Godot project for the account. The claim stays held through post-write
status verification. Status probes and manual instructions remain lock-free.
A Flatpak editor that shares the host's config directory (through the home
directory, or a grant for the whole of `xdg-config`) takes the lock there, so
it contends with editors outside the sandbox for the files they both write.
Its own OS config directory is the per-app `~/.var/app/<id>/config`; only a
sandbox that shares neither still roots the lock there.

An existing or malformed lock fails closed. If a timed-out CLI mutation cannot
prove that its process tree terminated, the lock deliberately survives plugin
reload, editor restart, and crashes. Stop the relevant client processes—or
reboot—then explicitly remove the **entire exact lock directory printed in the
error** before retrying. Restarting Godot alone is not proof that a descendant
stopped, and deleting only `owner.json` leaves the deny marker in place.

The lock serializes each mutation and its readback; it does not make a
multi-client post-update repin batch or the earlier lock-free status/drift
probes atomic. The
migration fails closed on observed non-version drift, but another project can
complete a serialized write between that observation and a later per-client
claim. Treat that probe-to-write interval as an explicit P2 last-writer
limitation rather than claiming batch-wide compare-and-mutate semantics.

Per-strategy command rendering (`CommandShape` docs in `_base.gd`):

- **JSON** — FLAT (`command` string + `args` array, optional
  `command_transport_key` pin: VS Code's `type: "stdio"`, Claude Code's
  fallback file) and COMMAND_ARRAY (OpenCode: the `command` field IS the argv
  array, pinned `type: "local"`, env under `environment`). OpenCode V2 moved
  the server map from top-level `mcp.<name>` to `mcp.servers.<name>` and needs
  `protocol: "legacy"` for classic MCP servers. Its descriptor gates that
  shape on `opencode --version` (V2 and newer), migrates a legacy entry instead
  of leaving both shapes behind, and keeps the V1 shape for older installs.
  The gate needs a resolvable `opencode`/`opencode-cli`, so an install whose
  CLI is only bundled with the desktop app (not on `PATH`) cannot be probed;
  if that config already has the old `mcp.<name>` entry, Godot AI keeps the V1
  shape rather than guessing. Put the CLI on `PATH` (or create an
  `mcp.servers` map) to migrate.
- **TOML** — COMMAND_ARRAY renders `command = "…"` + `args = […]` lines
  (Codex, Grok).
- **YAML** — FLAT with flow-style `args` (Hermes); `url`/`headers` are the
  legacy keys there because Hermes infers transport from key presence.
  Writes splice only the `godot-ai` entry's lines inside `mcp_servers`
  (entry spans are found by indentation); every other line stays verbatim,
  and user keys inside our entry keep their original lines. `command`/`args`
  are parsed fully, including a flow list Hermes' ruamel.yaml wrapped across
  lines, but only the exact one-line form Configure writes reads CONFIGURED,
  so automatic paths never rewrite a reformatted entry (#1258). An entry the
  parser cannot read safely is ERROR and Configure refuses to write it. A
  UTF-8 BOM and each retained line's own line ending are kept.

  Configure, Remove and status accept only the YAML subset ruamel.yaml
  writes for Hermes: UTF-8 text of at most 1 MiB that re-encodes to the same
  bytes; one document (at most a single leading `---`) whose top level is a
  block mapping of `key:` lines; LF or CRLF line endings; space indentation;
  plain, quoted, flow and block values, with `|`/`>` block scalars using
  clip or strip chomping. Anything else is refused file-wide, with the file
  unchanged and status ERROR, and a "configure the client manually" error:
  bare CR, NEL, LS or PS line breaks; tab indentation or a tab after a `-`;
  `%` directives, a second `---` or any `...`; a root that is a flow
  collection, list or scalar; explicit `? ` keys; any anchor or alias
  (`&name`/`*name`) outside quotes and comments; and keep-chomping block
  scalars (`|+`). A tagged key on or in our entry is refused too. Written
  strings escape every control and line-break character.
- **JSON, typeless** — Antigravity, Pi Agent, Oh My Pi: FLAT `command`/`args`/
  `env` with no `type` discriminator; transport is inferred from key presence
  (`command` vs `url`), so `url`, `headers`, and any leftover `type` key
  from a previous http-era entry join `command_legacy_keys` and are
  scrubbed on reconfigure.
  Pi also accepts top-level `mcpServers`, `mcp-servers`, and `servers` maps;
  Configure and manual instructions reuse the first existing map in that
  precedence order so they do not shadow and deactivate legacy entries. Pi
  merges `~/.pi/agent/mcp.json`, `~/.pi/agent/.mcp.json`, then project-level
  `.pi/mcp.json` and `.mcp.json`. Configure updates the effective highest global
  definition, status verifies it, and Remove clears all global definitions with
  rollback on partial failure. Because project tiers are relative to Pi's own
  working directory, the dock identifies plausible overrides but fails closed
  with the exact path instead of mutating an inferred project root.
  Oh My Pi keeps the *first* definition instead of the last
  (`config_merge_first_wins`): its tiers are declared in omp's read order
  — user `mcp.json` before `.mcp.json` — so Configure updates the file
  that already owns the server, a fresh entry lands on the primary
  `mcp.json`, and a compatibility entry's user state is never shadowed.
  Because the active omp profile relocates the user scope per launch,
  `config_scope_globs` (`~/.omp/profiles/*`) makes Configure and Remove
  fail closed while any named profile exists, and known relocation
  environment variables also cause refusal. The
  primary file owns `disabledServers` (`config_denylist_key`): Configure
  and status refuse a suppressed server name without changing either tier.

- **DSH** — DeepSeek Harness (dsh) has no `mcp` CLI verb. MCP servers register
  as `@deepseek-ai/dsh-mcp-client` plugin entries in the HOME patch layer
  `$DSH_HOME/cordis.patch.yml` (applies over every profile, web GUI included).
  New servers must be added as `insert` rows — a plain `- id:` row only
  overrides an existing bundle id and is skipped with a warning (verified
  live against dsh 0.1.0-rc.6 via `dsh --profile web --dump-config`). The
  strategy writes one dedicated insert row and preserves every other row
  byte-for-byte (other insert rows, overrides, comments, `!!js` expressions).
  The entry's launch nests under `config`
  (`serverName`/`transport`/`command`/`args`); `serverName` is the
  model-facing tool namespace. dsh's patch parser rejects a non-array file at
  boot, so Remove deletes an all-blank patch file instead of writing it back.
- **CLI** — `cli_register_template` uses the whole-element tokens
  `{command}` / `{args...}`, plus the optional `{scope}` token resolved from
  the `godot_ai/mcp_client_scope` EditorSetting (Claude Code:
  `mcp add --scope {scope} {name} -- {command} {args...}`; `{scope}` is one of
  `user` / `project` / `local`, defaulting to `user`). Status for command-shape
  CLI clients reads the JSON fallback file the CLI itself writes — exact drift
  detection that `mcp list` stdout scanning cannot give — but **only while the
  selected scope is the one `path_template` points at**. `project` and `local`
  land outside that file, so status falls through to a CLI probe, which
  inherits the same cwd the register ran in and therefore agrees with it by
  construction (#872). Trading exact drift detection for a correct status dot
  is deliberate: `_verify_post_state` re-reads status after every Configure, so
  a file read that can't see the entry would report every successful
  project-scope Configure as a failure.

  That probe is `cli_scope_status_template`, **not** `cli_status_args`.
  `mcp list` prints whatever resolved for the current directory without saying
  which scope won, so a leftover user-scope entry carrying our exact command
  reads as CONFIGURED while the selected project scope is empty — a green dot
  over precisely the "loaded in every workspace" state the setting exists to
  end. `mcp get <name>` returns the command *and* a `Scope:` line in the same
  single subprocess (adding a second spawn per status check would be
  unacceptable — see #238 / #239), so an entry resolved from another scope is
  reported as MISMATCH and the dock's Reconfigure moves it. Verified against
  claude 2.1.241, which prints `Scope: User config (…)` /
  `Scope: Project config (…)` / `Scope: Local config (…)` and exits non-zero
  when the entry is absent. The parser matches the first word after `Scope:`
  and degrades to the command check if a future release drops the line.

Per-client sharp edges (each is descriptor data, cited in the descriptor):
Kilo Code stdio entries must stay TYPELESS (`type` is a legacy key — its v7
migrator drops http-typed command entries); Zed's untagged entry enum makes
removing `url`/`headers`/`oauth` load-bearing; VS Code's stdio schema is
`additionalProperties: false`; gemini-cli/qwen configs are one-of
`command`|`url`|`httpUrl`, so both URL keys are legacy; kimi_code also
removes its legacy `transport` key and honors `$KIMI_CODE_HOME`; DeepSeek
Harness writes the loader `insert` row into `$DSH_HOME/cordis.patch.yml`
(the home patch layer, not a per-profile file), requires `transport` next to
command fields, rejects `url` next to them, and honors `$DSH_HOME` for the
whole home root; ZCode nests its server map under `mcp.servers`, spells its
user-state key `enable` (not `enabled`), and stays manual-edit-only because a
`.zcode` entry makes ZCode skip that scope's `.agents/mcp.json` fallback.

`automatic_config_edits = false` marks a client whose settings file the dock
never rewrites: Configure and Remove return the manual entry instead.
`config_allows_comments = true` is its read-side companion for JSONC clients —
Zed's `settings.json` opens with a `//` header that `JSON.parse` rejects, so
without it a stock install shows a permanent parse error. Status, the manual
instructions, and Open/Reveal strip `//` and `/* */` from a throwaway parse
copy; markers inside JSON strings survive, and an unterminated block comment
fails closed. No write path takes that branch, and the flag is honored only
while `automatic_config_edits` is false, so a JSONC descriptor cannot pick up a
comment-destroying rewrite by flipping one field.

Command migrations deep-copy existing JSON entries before replacing pinned
launch fields. `command_user_fields` documents known client-owned settings but
is not a preservation whitelist: unknown future fields survive too.
`command_legacy_keys` removes conflicting top-level transport fields, while
`command_env_legacy_keys` removes only named legacy values inside `env` and
preserves every other user environment variable.

Manual instructions expose only authenticated stdio attach. A bare HTTP URL
cannot carry the private rotating bearer and must never be persisted as a v4
client configuration.

Packaged applications may expose a different effective config file to the app
than an unpackaged editor sees at the conventional path. Descriptors express
that through ordered, platform-specific `config_path_candidates`; candidates
remain plain data and may use one wildcard in a directory segment. Existing
files win in descriptor order, but a unique wildcard package match is
authoritative even before its config leaf exists. This creates a packaged
app's private config directly instead of relying on copy-on-write read-through
from a fallback path. When that private leaf is absent, the first later
existing candidate is a read-only seed: Configure starts from its complete
contents, merges the new entry, and writes only the authoritative private
target. If no wildcard package matches and no file exists, the create target
is the non-wildcard candidate whose own directories already exist, because the
client has run from there, and the first non-wildcard candidate when none do.
Candidates are compared level by level, from the directory that would hold
the file upward, so a client nested in its host app's settings (a VS Code
extension) follows the host app when its own directory exists nowhere. Only
directories the templates name below their shared root count: a container
such as `~/.config` exists whether or not the client does. Ambiguous wildcard
groups return a structured resolution error that status, Configure, Remove,
and manual instructions surface to the user. Claude Desktop uses this on
Windows to select the config file the installed build actually loads without
hardcoding the Store publisher hash: newer builds moved their user data out of
the MSIX-virtualized Roaming folder and read
`%LOCALAPPDATA%\Claude-Data\<package>\claude_desktop_config.json`, so a present
`Claude-Data` package root is the first candidate; the legacy
`Packages\Claude_*\LocalCache\Roaming` leaf stays second for installs that never
migrated, and conventional roaming is the fallback. With no Store package it
uses normal roaming; the dock never writes divergent copies.

Use wildcard `detect_paths` alongside packaged config candidates so a fresh
installation still receives an installed badge before it creates a config.
Configure, status, remove, manual instructions, and post-write verification all
call `resolved_config_path()`, so they operate on the same effective file.

Launch resolution intentionally fails **closed**: Configure returns ERROR and
leaves the config untouched if no valid launch tier exists on any platform, or
if `_finalize_attach_launch()` cannot resolve a consoleless interpreter on
Windows. The Windows result also carries the unwrapped console shape
(`console_command`/`console_args`); `launch_for_client()` swaps it in for
descriptors that set `needs_consoleless_launcher = false` — clients whose
spawner cannot drive a GUI-subsystem pythonw (Antigravity, #863) and which
hide child consoles themselves. Non-Windows platforms succeed as soon as a valid launch tier is
available; a missing entry is better than one known to be broken. Backend spawn
intentionally fails **open**: `backend_python_executable()` prefers a sibling
`pythonw.exe` on Windows but falls back to the current executable when it is
absent, because a visible console is better than a dead backend at runtime.

`client_status` returns `{"clients": [{id, display_name, status, installed,
error?, env_overrides?}, …]}`. `error` is present only when status resolution produced an
actionable diagnostic, such as an ambiguous package path or unreadable config.
`env_overrides` is present only on a `configured` command entry whose
user-owned `env` sets variables that change interpreter or package resolution
or trust (`PYTHONPATH`, `PYTHONHOME`, `PATH`, `VIRTUAL_ENV`, `SSL_CERT_FILE`,
`REQUESTS_CA_BUNDLE`, proxy variables, `UV_*`, `PIP_*`; the list lives in
`McpClient.LAUNCH_ENV_OVERRIDE_NAMES`). Configure preserves `env`, so the
status stays `configured` and the dock row names the variables instead
(#1321). The JSON, TOML, YAML and DeepSeek Harness strategies all report it;
an `env` whose names cannot be read reports `env` itself.
The dock renders one row per client with a status dot, Configure/Remove buttons,
and a per-row "Run this manually" fallback for cases when auto-configure cannot
find a CLI.

### Linux: Flatpak editors and Flatpak clients

Flatpak changes two things this layer depends on: where `XDG_CONFIG_HOME`
points, and which directories a sandboxed process can see. Everything below
was observed with the Flathub builds of Godot 4.7.2 and VS Code 1.139.1 under
Flatpak 1.16.6.

**The editor is a Flatpak.** Flatpak sets `XDG_CONFIG_HOME` to the editor's own
`~/.var/app/org.godotengine.Godot/config`. A client path expanded from it (VS
Code, VS Code Insiders, Zed, Cline, Kilo Code, Roo Code, Zoo Code, Trae, Claude
Desktop) was written, read back, and reported as configured in a directory no
client reads, and an existing config under `~/.config` was neither detected nor
migrated. Inside a sandbox `McpPathTemplate.expand` therefore reads
`$XDG_CONFIG_HOME` from `HOST_XDG_CONFIG_HOME`, which Flatpak sets only when
the host had `XDG_CONFIG_HOME`, and falls back to `~/.config`. A template names
the file the client reads, whatever the sandbox was granted.
`HOST_XDG_CONFIG_HOME` is part of the warmed environment snapshot and
`/.flatpak-info` is read once under the snapshot's mutex, so dock workers
resolve the same path as the main thread (#691).

**Whether the sandbox can write that file** is a separate question. The
Flathub Godot build holds `host`, which shares the home directory. With that
grant removed (Flatseal, or `flatpak override --nofilesystem=host`) the
sandbox's home directory is a private tmpfs: Configure wrote
`~/.cursor/mcp.json` there, read it back, and reported success for a file that
never existed on the host. Configure and Remove now ask
`McpClient.unshared_flatpak_config_error` before they touch anything, and
return its message when the directory that would hold the file is not shared
read-write with the host. Status does not ask. It keeps reading the path,
reports `not_configured` for a file it cannot see, and under a read-only grant
reports the client's real state.

Two sources decide, and both are pure functions in
`utils/transport_capability.gd`:

- **The grants** in `[Context] filesystems=` of `/.flatpak-info`
  (`flatpak_grant_over`). `home` and `host` share the home directory. `~/dir`
  and `/dir` share that location. `xdg-config` and `xdg-config/<dir>` share
  the host's config directory or one directory in it: Flatpak mounts such a
  grant at the host's own path, and a `<dir>` grant inside the per-app
  directory as well. The narrowest grant over a path decides, so a `:ro` grant
  on a client's directory stays read-only under a writable home. A grant for
  the file alone is not enough, because a config file is replaced by rename
  and a rename cannot land on a file Flatpak mounted by itself. The other
  `xdg-` names share nothing here: where they lie depends on host settings
  the sandbox cannot read.
- **The mounts** in `/proc/self/mountinfo` (`flatpak_blocking_mount`), because
  a grant says what Flatpak was asked for, not what it mounted. Flatpak skips
  a granted directory that does not exist when the app starts, unless the
  grant is `:create`. It also leaves denials out of `/.flatpak-info`: a
  directory hidden with `--nofilesystem` under a `home` grant is an empty
  tmpfs that only the mounts reveal. A mount list that cannot be read leaves
  the grant's answer standing.

The refusal names the fix: `flatpak override --user --filesystem=home
org.godotengine.Godot` when nothing covers the path, the read-only grant when
one does, the directory to create when a grant was skipped, or the rule to
remove when one hides it. A narrower grant than the home works too, such as
`--filesystem=~/.cursor`, or `--filesystem=xdg-config/Code:create` for a
directory that may not exist yet. Pi, OpenCode and Oh My Pi resolve their
merge tiers in `_json_strategy.gd`, so the same check runs there on every
tier, and one unshared tier refuses the whole action. A client configured
through its own CLI is checked on the JSON-fallback file, whether the CLI or
the fallback would write it. Configure is checked at every scope: `user` and
`local` both write `~/.claude.json`, and Configure's pre-cleanup sweep
removes from it at `project` scope too, so there a stale entry in the host's
file would survive unseen. Remove touches the selected scope only, and at
`project` scope, whose entry lives in the CLI's working directory, it is left
to the CLI.

**Where the credentials go** follows a narrower rule,
`McpTransportCapability.linux_config_home_variable`, mirrored by Python's
`capability_directory()`: the host's config directory when the sandbox holds
`host`, `home`, or the whole of `xdg-config` read-write, and otherwise the
per-app directory, which every instance of the app shares. An
`xdg-config/godot-ai` grant needs no rule of its own, since Flatpak mounts it
inside the per-app directory.

A sandbox that shares a client's directory but not the credentials would
write an entry that cannot connect: launched from outside, the bridge found
no record until the editor was also given
`--filesystem=xdg-config/godot-ai:create`. Configure therefore refuses there
too, after the path checks, and names that grant
(`McpPathTemplate.flatpak_hides_credentials`). A missing entry is better than
one known to be broken. The check asks whether the host's
`<config home>/godot-ai/capabilities` is shared read-write, by the same two
sources as above, and whether the server publishes there: directly when the
config home is shared, or through an `xdg-config/` grant mounted inside the
per-app directory. An editor started with `GODOT_AI_CAPABILITY_DIR` publishes
where this cannot judge and is never refused; its client needs the same
variable. Remove and status are not held to the check. [The shared-directory
guide](steam-capability-directory.md#client-configuration-from-a-restricted-flatpak-sandbox)
has the full setup for such a sandbox.

**What the entry launches.** The entry carries the launcher the sandboxed
editor resolved, so that path has to exist outside the sandbox too. `uvx` from
the standalone installer (`~/.local/bin`) and a development checkout's `.venv`
both qualify. The sandbox's `/usr` and `/app` belong to Flatpak's runtime, not
to the host: a distribution-packaged `uv` in the host's `/usr/bin` is invisible
to the editor, which then reports that no launcher was found instead of
writing one. The editor runs with `PATH=/app/bin:/usr/bin` and `SHELL=/bin/sh`,
so the login-shell lookup reads `~/.profile` but not `~/.bash_profile` or
`~/.zshrc`, and the well-known directories under the home directory are what
usually find `uvx` and client CLIs. Claude Code from its
native installer (`~/.local/bin/claude`, 2.1.287 checked) runs inside the
sandbox, and `claude mcp add` writes the host-visible `~/.claude.json`; with no
runnable CLI the JSON fallback writes the same file. The plugin never crosses
the boundary with `flatpak-spawn --host`. The Configure-time prewarm fills the
sandbox's own uv cache (`~/.var/app/<id>/cache/uv`), not the one a client
outside the sandbox uses, so that client's first launch still builds its
environment.

**The client is a Flatpak.** A Flatpak IDE reads only its own
`~/.var/app/<ide-id>/config`. VS Code (`com.visualstudio.code`, with Cline,
Kilo Code, Roo Code and Zoo Code inside it) and Zed (`dev.zed.Zed`) declare
that location as a second Linux entry in `config_path_candidates`, after
`path_template`. VS Code's was confirmed with `code --add-mcp`, which writes
`~/.var/app/com.visualstudio.code/config/Code/User/mcp.json`; Zed's follows
from its source, where the Flatpak build restarts on the host with
`FLATPAK_XDG_CONFIG_HOME` and reads `$FLATPAK_XDG_CONFIG_HOME/zed`. An editor
outside Flatpak sees both locations and applies the candidate rules above: an
existing file, then the location whose directories exist, then `~/.config`.
With both builds installed, the one outside Flatpak is configured and the
other needs the manual entry. A stray `~/.config/Code/User/mcp.json` left by an
earlier Configure counts as an existing file; delete it if VS Code is
installed only as a Flatpak.

A Flatpak editor cannot see another Flatpak app's directory. Flatpak mounts a
tmpfs over `~/.var/app` and binds only the running app's own directory into
it, whatever `host` or `home` grant the app holds, so a file created under
another app's path stays inside the sandbox. Such a candidate is therefore
neither evidence nor a create target. When nothing shows the client outside
Flatpak either, Configure writes nothing and returns the grant that makes the
directory visible:

```sh
flatpak override --user \
  --filesystem="$HOME/.var/app/com.visualstudio.code" org.godotengine.Godot
```

After Godot restarts, Configure writes into that directory. The resolution
carries this as `create_error`, not `error`: status keeps reading the ordinary
location and reports `not_configured`, so a client that is simply not
installed does not turn its row into an error, and the manual instructions
name both files. The write check above comes first: while the ordinary
location is one the sandbox cannot write, Configure reports that instead. A
granted app directory has to appear in `/.flatpak-info` like any other grant,
since `home` and `host` do not bring it.

The entry works inside the IDE's sandbox when that sandbox shares the home
directory, because the bridge finds the capability record by the same
config-home rule; launching the written entry inside VS Code's sandbox
returned `editor_state` from the sandboxed editor.

No Flatpak location is declared for VS Code Insiders, whose Flathub beta
package no longer installs, or for Trae and Claude Desktop, which have no
Flathub build.

### Agents on another machine or in a container

Every v4 HTTP request carries a bearer capability. The server generates it at
each start and publishes it only in the private record on the editor machine
(`~/.config/godot-ai/capabilities/http-<port>.json` on Linux,
`~/Library/Application Support/godot-ai/capabilities/` on macOS,
`%LOCALAPPDATA%\godot-ai\capabilities\` on Windows). The `godot-ai attach`
bridge reads that record and presents the capability; it has no remote mode
and talks only to loopback. An AI client that does not run on the editor
machine (a coding agent in Docker, a WSL2 distribution against a Windows
editor, another computer on the LAN) therefore runs the bridge **on the editor
machine** and reaches it over SSH. That is the supported path. A bare HTTP URL
cannot carry a rotating credential and must not be persisted (above), and
pasting the record's current `http` value into an `Authorization: Bearer`
header works only until the next server start.

1. **On the editor machine:** install `uv`, enable an SSH server, and set up
   key-based login for the **same user account that runs Godot**, because the
   bridge reads that user's capability record. On Windows, OpenSSH Server is
   an optional feature (`Add-WindowsCapability -Online -Name
   OpenSSH.Server~~~~0.0.1.0`, then `Start-Service sshd` and `Set-Service sshd
   -StartupType Automatic`; the feature adds its own firewall rule). Keys for
   an administrator account belong in
   `C:\ProgramData\ssh\administrators_authorized_keys`, not in the user's
   `.ssh\authorized_keys`.
2. **In the dock:** open the client row's **Run this manually** entry and copy
   the command. It has the shape
   `uvx --isolated --no-config ... --from godot-ai==<plugin version> godot-ai
   attach --port <http port> --ws-port <ws port>` plus `--exclude-domains` and
   `--disable-telemetry` when those settings apply.
3. **On the client's machine:** configure the MCP server as a stdio command
   that runs SSH with the copied command as the remote command. For a JSON
   `mcpServers` map:

   ```json
   "godot-ai": {
     "command": "ssh",
     "args": [
       "-T", "-o", "BatchMode=yes", "-o", "LogLevel=ERROR",
       "you@host.docker.internal",
       "uvx --isolated --no-config --no-env-file --no-sources --no-build --index-strategy first-index --keyring-provider disabled --index https://pypi.org/simple --default-index https://pypi.org/simple --find-links https://pypi.org/simple/godot-ai/ --link-mode copy --from godot-ai==4.0.4 godot-ai attach --port 8642 --ws-port 9500"
     ]
   }
   ```

   `-T` refuses a pseudo-terminal and `LogLevel=ERROR` silences banners, so
   nothing but the MCP stream reaches stdout. `BatchMode=yes` makes SSH fail
   instead of prompting, which a stdio MCP client could never answer. Before
   persisting the entry, connect once by hand from the client machine
   (`ssh -T you@<host> true`), check the host key fingerprint, and accept it so
   `known_hosts` carries it; do not turn off host-key checking to skip that
   step. Use the dock's command verbatim in place of the example; the version
   pin must share the installed plugin's major version (4.x with a 4.x
   plugin) or the bridge refuses the server. Within a major version a running
   bridge keeps serving across plugin updates.
4. **Host name:** Docker Desktop on Windows or macOS resolves
   `host.docker.internal` to the host; Docker Engine on Linux needs
   `--add-host=host.docker.internal:host-gateway` on the container. From WSL2
   in the default NAT mode, the Windows host is the address in
   `/etc/resolv.conf`'s `nameserver` line; in mirrored networking mode it is
   `localhost`. For another machine, use its name on a network you trust, or
   a VPN such as Tailscale; do not expose the editor port itself.

The bridge launched this way authenticates itself on every start, so a server
restart needs no manual step, and neither does a Godot AI **update** within
the same major version: a bridge at 4.0.4 or newer keeps serving the updated
server. A major-version update does, and so does the one-time move off a
bridge at 4.0.3 or earlier: the dock repins owned entries in config files on
the editor machine but cannot see a file on another machine, so refresh the
SSH command's version pin from **Run this manually** then. The Settings tab's
**Allow remote hosts (CIDR)**
allowlist is not needed for this recipe; it widens the HTTP bind for peers in
the named ranges, and those peers still need the bearer.

As of 4.0.2 this recipe is derived from the code rather than exercised by the
maintainers on Windows with Docker Desktop; reports either way belong on
[#1009](https://github.com/hi-godot/godot-ai/issues/1009), which also tracks
whether a first-class remote mode is worth building.

### CodeBuddy IDE

CodeBuddy uses the standard `mcpServers` JSON map with `type: "stdio"` and
`command`/`args`/`env` ([official MCP documentation](https://www.codebuddy.ai/docs/zh/ide/User-guide/MCP)).
Configure writes the user-scoped `~/.codebuddy/mcp.json` (Windows:
`%USERPROFILE%/.codebuddy/mcp.json`), whose location was verified by the
reporter of #941. For project scope, use the file opened by CodeBuddy IDE's
MCP settings and the dock's manual attach entry. Project paths vary between
CodeBuddy IDE and CodeBuddy Code (CLI); automatic project-scope selection is
not part of this descriptor.

### ZCode

ZCode (Z.AI's GLM coding agent) reads MCP servers from a native
`~/.zcode/cli/config.json` under the **nested** `mcp.servers` map, with flat
`command`/`args`/`env` entries and `type: "stdio"` ([official MCP
documentation](https://zcode.z.ai/en/docs/mcp-services)). Configure is
manual-only: the dock shows the exact entry to add under `mcp.servers` in the
user scope (`%USERPROFILE%/.zcode/cli/config.json` on Windows) and never
rewrites the file. The workspace scope (`<project>/.zcode/config.json`) is left
to the user because ZCode's working directory is unknown to the editor.
ZCode's user-state key is `enable` (singular) — absence means enabled — so it is
preserved, never written. `type: "stdio"` also repins a stale `type: "http"`
left on a hand-added remote entry.

ZCode also accepts an industry-standard `~/.agents/mcp.json` (`mcpServers`), but
it is only a fallback: once any server exists in a `.zcode` config, ZCode skips
the `.agents` file for that scope entirely — no merging. An automatic write
would therefore silently disable every server a user keeps in that fallback, so
Godot AI never writes the native file. Move those entries into
`~/.zcode/cli/config.json` first if both are needed, then add the Godot AI entry
shown by Configure.

### Oh My Pi

Oh My Pi (`omp`) uses a typeless `command`/`args`/`env` entry under
`mcpServers`. omp keeps the *first* definition of a duplicated server, so the
tiers are declared in omp's read order and every fold is first-wins: the
default-profile destination is `~/.omp/agent/mcp.json`
(`%USERPROFILE%/.omp/agent/mcp.json` on Windows), read before
`~/.omp/agent/.mcp.json`.

Configure updates the file that already owns the entry — a compatibility
entry in `~/.omp/agent/.mcp.json` is edited in place with its `enabled`,
`timeout` (including `0`, which disables it), and `env` preserved, instead of
being shadowed by a new primary definition. A fresh entry is only created when
no tier defines the server, and it lands on the primary `mcp.json` (omp itself
never writes the compatibility files). Project `.omp/mcp.json` precedes
`.omp/.mcp.json` and overrides the user files; duplicate names are not merged,
so Configure fails closed with the exact project path instead of mutating an
inferred project root. Configure and status also check the primary file's
top-level `disabledServers`
array, even when the entry lives in the compatibility file. A suppressed server
is refused with the primary path to review manually; neither file is changed.
Remove can still clear entries and preserves the denylist. An effective entry
with `enabled: false` (also string `"false"` or `"0"`, case-insensitive) reports
`CONFIGURED_MISMATCH` and Configure leaves it unchanged. The primary file's
`enabledServers` can override this toggle; `disabledServers` always wins.
Automatic post-update repinning leaves deliberately disabled entries alone.

The active profile is chosen per client launch (`omp --profile`,
`OMP_PROFILE`/`PI_PROFILE`) and is not persisted where the editor can read it,
and `~/.omp/profiles/<name>/agent/mcp.json` relocates the user scope entirely.
While any named profile directory exists, Configure and Remove fail closed
with the matched paths and the status row reports the ambiguity — the
default-profile files describe only the default profile. Known `PI_CONFIG_DIR`,
`PI_CODING_AGENT_DIR`, `OMP_PROFILE`, or `PI_PROFILE` environment settings also
make Configure, Remove and status refuse. The error names the variable without
disclosing its value; confirm the active client config path and edit manually.

The suggested fresh entry sets `timeout: 300000` milliseconds because omp's
30-second default can interrupt long Godot calls; an existing timeout is
preserved on reconfigure. `OMP_MCP_TIMEOUT_MS` takes precedence over this
per-server value. See the [upstream MCP configuration
guide](https://github.com/can1357/oh-my-pi/blob/main/docs/mcp-config.md).


## Qoder and Qoder CN

Choose **Qoder** or **Qoder CN** in the Godot AI dock and copy the manual
configuration into the client's settings. Both use the authenticated
`godot-ai attach` launcher. Their default user
configuration files are `~/.qoder/settings.json` and
`~/.qoder-cn/settings.json`, respectively. On Windows these directories are
under `%USERPROFILE%`. The generated `mcpServers.godot-ai` entry contains
`command`, `args`, and `type: "stdio"`. Use the dock's manual configuration
output for the exact executable and version appropriate to this installation.

Both editions allow comments in `settings.json`. Godot AI reads those comments
for status checks but leaves edits to you so comments and unrelated settings
remain intact. **Configure** and **Remove** refuse automatic writes. When
replacing an existing Godot AI entry, remove its remote transport fields,
including `qoder_url`, which overrides stdio. Preserve any client permissions
and disabled state you intend to keep.

`QODER_CONFIG_DIR` relocates Qoder's user directory; `QODERCN_CONFIG_DIR` does
the same for Qoder CN. When the corresponding variable is set in Godot's
environment, status reports that the active path is ambiguous. Confirm the
client's actual directory before manually editing `settings.json`.

Both editions can override user configuration with project
`.qoder/settings.json`, `.mcp.json`, and `.qoder/settings.local.json` files.
Resolve any project definition of the same server explicitly. Client command-line overrides,
plugin configuration and a different working directory are not observable
from Godot. If a configured server is missing, check those sources and the
client's server allow/exclude settings. Run `/mcp reload` in an existing CLI
session, or restart the client, after changing configuration.

The paths, stdio fields and precedence follow the official
[Qoder MCP reference](https://docs.qoder.com/cli/mcp-reference) and
[Qoder CN MCP reference](https://docs.qoder.cn/cli/mcp-reference). Comment support
and relocated directories follow the
[Qoder settings guide](https://docs.qoder.com/cli/settings) and
[Qoder CN settings guide](https://docs.qoder.cn/cli/settings).

## Automatic repair

The Settings tab has a **Keep this project's clients up to date** switch,
which is on for new installs (`godot_ai/auto_reconfigure_clients`); an install
that existed before keeps its saved setting. It leaves alone a client whose port
another program, such as another open editor, is listening on, and one the
status check could not place; the button on the client's row moves those.
After the editor connects to an authenticated backend, enabling it repairs changed launch
settings only for entries this project explicitly configured. A successful
Configure records the exact launch even when the switch is off. Configure from
another project explicitly transfers ownership of that entry.

Repair preserves client preferences, environment variables, timeouts, approval
lists, and other server entries. It checks the retained launch again under the
account-wide mutation lock before writing. Missing, disabled, suppressed,
corrupt, externally edited, or ambiguously scoped entries require Configure.
The current automatic path supports JSON, TOML, and Claude's verified user-scope
JSON entry when there is no project state or suppression list in that file.
Clients with project override tiers also require an explicit
`godot_ai/external_client_cwd`. Other CLI scopes and DeepSeek Harness's layered
YAML require manual Configure. TOML repair validates the entire file with an
available Python 3.11+ interpreter in isolated mode, with a 1 MiB file limit and
a three-second subprocess deadline. Unavailable parsers require manual Configure. Removing an entry revokes its repair enrollment.

Each resolved target and desired launch gets at most one completed attempt per
editor session. A repair cancelled before any write can retry after reconnecting;
ambiguous outcomes cannot. At most 128 repair requests are admitted in total,
including cancellations. Disabling the switch or losing the authenticated
connection cancels queued repairs and cancels a running repair before its write
boundary. An already completed file write is not rolled back.
Successful repair asks you to reload the client's MCP connection. The plugin
does not restart the client or choose different ports. Post-update migration
continues separately and does not enroll entries or transfer ownership.
