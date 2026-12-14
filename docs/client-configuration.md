# Connect an AI client

Open **Godot AI → Clients & Tools**. Choose your app, click **Configure** and
open the app. For manual clients such as Zed, follow that row’s instructions.
If the app was already running, refresh its MCP connections or reopen it.

| What you see | What to do |
| --- | --- |
| Another editor is already using this app | Leave it connected there, or select **Use With This Editor** to move just that app. |
| A client needs attention | Review its row. Use **Reconfigure** for a stale entry. See [automatic repair](#automatic-repair). |
| Two editors after an update | The updated editor can use temporary ports until closed. If no pair is available, close an unused editor and retry. [How this works](self-update.md). |
| A different program is using the port | [Change the saved ports](port-conflicts.md#change-the-saved-ports). |
| A Windows app starts the server but Godot cannot find it | [Check for a packaged client](port-conflicts.md#windows-a-packaged-ai-client-hides-the-record). |
| Linux sandbox or remote client | [Linux](steam-capability-directory.md) · [Flatpak](#linux-flatpak-editors-and-flatpak-clients) · [SSH and containers](#agents-on-another-machine-or-in-a-container) |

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

## Platform and client setup

### Linux: Flatpak editors and Flatpak clients

**If Godot runs in Flatpak**, both the client’s configuration and the
[credential directory](steam-capability-directory.md#client-configuration-from-a-restricted-flatpak-sandbox)
must be accessible. Follow the dock’s message for the exact path. A grant
for a missing directory can require `:create`. Restart the sandbox after
changing permissions. Check every configuration tier when the client reads
several files.

The launcher also needs to exist in both environments. A `uvx` installation
under `~/.local/bin` can work across the boundary. Flatpak’s `/usr` belongs
to the sandbox. The first launch outside the sandbox may take time because
that client uses its own cache.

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
   the complete command, including version, dependency cutoff, Python
   selection and any configured port, domain or telemetry options.
3. **On the client's machine:** configure the MCP server as a stdio command
   that runs SSH with the copied command as the remote command. For a JSON
   `mcpServers` map:

   ```json
   {"godot-ai": {
     "command": "ssh",
     "args": [
       "-T", "-o", "BatchMode=yes", "-o", "LogLevel=ERROR",
       "you@host.docker.internal",
       "<paste the entire Run this manually command here>"
     ]
   }}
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

### App-specific setup

| App | Where to look |
| --- | --- |
| [CodeBuddy IDE](https://www.codebuddy.ai/docs/zh/ide/User-guide/MCP) | Configure writes the user file `~/.codebuddy/mcp.json`. For project scope, use the manual entry in the file opened by the IDE. |
| [ZCode](https://zcode.z.ai/en/docs/mcp-services) | Copy the manual stdio entry into `mcp.servers` in `~/.zcode/cli/config.json`. A native definition hides fallback servers in `~/.agents/mcp.json`. Preserve those first and keep the existing `enable` setting. |
| [Qoder](https://docs.qoder.com/cli/mcp-reference) and [Qoder CN](https://docs.qoder.cn/cli/mcp-reference) | Copy the entry to `mcpServers.godot-ai` in `~/.qoder/settings.json` or `~/.qoder-cn/settings.json`. Remove conflicting `qoder_url` fields. Check project overrides and custom config directories. Run `/mcp reload`. |
| [Oh My Pi](https://github.com/can1357/oh-my-pi/blob/main/docs/mcp-config.md) | The first definition wins. Project settings override `~/.omp/agent/mcp.json`, which precedes `~/.omp/agent/.mcp.json`. Verify the active profile and any `disabledServers` entry. Configure leaves deliberately disabled entries alone. For long calls check `OMP_MCP_TIMEOUT_MS`. |

## Client descriptors

The plugin describes supported clients through a registry and strategy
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

Resolve each path to an absolute location before writing. If an environment
variable is missing, preserve the unresolved token for the error message.
Check candidate paths, overrides and merge tiers. A missing token must never
turn a relative path into a root-level write.

Use `client_manage` with `op="configure"`, `op="remove"` or `op="status"`.

Client entries launch `godot-ai attach` over stdio. Capture settings on the
main thread, then resolve the development environment, pinned uvx command or
matching system install on a worker. Include the selected ports, exclusions
and telemetry preference. Repin only when readback matches the expected old
launch. If migration blocks startup, retry from the dock after fixing the
reported problem. Never silently downgrade to a bare command.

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

Configure warms the uvx environment when possible. Failure to warm the
cache leaves the verified entry intact. The MCP configure operation skips
this step.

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

### Client strategy checklist

Use [the registry](../plugin/addons/godot_ai/clients/_registry.gd) for client
selection and [the descriptor contract](../plugin/addons/godot_ai/clients/_base.gd)
for command shapes, path precedence, scope and launch requirements.

- Verify the effective target on read, Configure and Remove. Test missing,
  ambiguous, inaccessible, commented and malformed files. Include packaged
  and sandboxed installs when relevant.
- Preserve unrelated entries, permissions, disabled state, environment and
  timeouts. Use manual configuration when safe round trips are unsupported.
- Check CLI scope before changing it. Refuse ambiguous project overrides.
  Exercise cancellation, readback failure and lock recovery.
- Use the approved launcher for each platform. On Windows verify whether
  the client needs the console or consoleless command. Fail without writing
  when a verified launch cannot be resolved.

See [client tests](../test_project/tests/test_clients.gd) for current cases and
[the earlier strategy notes](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/client-configuration.md)
for implementation history.

`client_manage(op="status")` returns `{"clients": [{id, display_name, status, installed,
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
