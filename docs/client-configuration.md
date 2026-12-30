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

## OpenCode

If Godot AI can’t detect the OpenCode version, it uses an existing
`mcp.servers` map first, then a legacy `mcp` map. With neither present,
it writes the OpenCode 2 format. If you use an older version, make its
CLI available to the editor before configuring a new file.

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

For a Flatpak client, check its own `~/.var/app/<ide-id>/config`.
VS Code and Zed have alternate Linux paths. If both native and Flatpak
versions are installed, check the path selected by **Configure** and use the
manual entry for the other copy. A sandboxed editor may lack access to
another app's configuration. See [Linux troubleshooting](steam-capability-directory.md).

### Agents on another machine or in a container

The v4 MCP endpoint requires a bearer capability. The server generates it at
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
2. Open **Run this manually**. Extract the bridge executable (`command`) and
   ordered `args` from the generated server entry. For CLI registration,
   keep only the bridge launch portion. Omit registration commands, JSON
   wrappers and panel instructions. Quote each argument for the remote
   shell and preserve the version, dependency cutoff, Python selection,
   ports, domain exclusions and telemetry options.

   If the panel says **Attach launch command unavailable**, start Godot where
   it can run `uvx` and reopen the panel. Alternatively, with a matching
   `godot-ai` installation on the editor host, use its absolute path and the
   dock's ports, for example `/opt/bin/godot-ai attach --port 8642 --ws-port 9500`.
   Add `--disable-telemetry` if opted out and `--exclude-domains` with your
   comma-separated exclusions, if any. For a local sandbox, use this command
   directly in the client's stdio entry. Only remote clients need the SSH step.
3. On the client machine, put that launch command in the last SSH argument
   as one JSON string. Escape any quotes and backslashes for JSON.

   ```json
   {"godot-ai": {
     "command": "ssh",
     "args": [
       "-T", "-o", "BatchMode=yes", "-o", "LogLevel=ERROR",
       "you@host.docker.internal",
       "<shell-quoted bridge executable and arguments>"
     ]
   }}
   ```

   `-T` refuses a pseudo-terminal and `LogLevel=ERROR` silences banners, so
   nothing but the MCP stream reaches stdout. `BatchMode=yes` makes SSH fail
   instead of prompting, which a stdio MCP client could never answer. Before
   persisting the entry, connect once by hand from the client machine
   (`ssh -T you@<host> true`), check the host key fingerprint, and accept it so
   `known_hosts` carries it; do not turn off host-key checking to skip that
   step. The bridge and plugin must share a major version.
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
| [ZCode](https://zcode.z.ai/en/docs/mcp-services) | ZCode ignores `~/.agents/mcp.json` once you add a native server. First copy any servers you need from that file into `mcp.servers` in `~/.zcode/cli/config.json`. Add the manual stdio entry there and keep the existing `enable` setting. |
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

An entry in a file made to be committed is the exception. If the client expands
environment references there, set `cli_project_scope_expands_env` on its
descriptor. Configure then names the home folder by variable and leaves the
account name out of the file.

Use `client_manage` with `op="configure"`, `op="remove"` or `op="status"`.

### Global mutation lock and recovery

Configure, Remove and post-update repinning take an account-wide lock through
readback. Status and manual instructions remain available. The lock covers
one mutation at a time. Another editor can write between a status check
and a later migration.

An existing or malformed lock fails closed. If a timed-out CLI mutation cannot
prove that its process tree terminated, the lock deliberately survives plugin
reload, editor restart, and crashes. Stop the relevant client processes—or
reboot—then explicitly remove the **entire exact lock directory printed in the
error** before retrying. Restarting Godot alone is not proof that a descendant
stopped, and deleting only `owner.json` leaves the deny marker in place.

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

See [client tests](../tests/godot/tests/test_clients.gd) for current cases and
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
