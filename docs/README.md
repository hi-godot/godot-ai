<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="hero.png">
    <img src="images/hero.webp" alt="Godot AI — The wait is over" width="700">
  </picture><br>
  <sub>Logo <a href="https://github.com/hi-godot/godot-ai/blob/main/docs/logo/banner/animation.gd">created</a> with Godot AI.</sub>
</p>

# Godot AI

[![CI](https://github.com/hi-godot/godot-ai/actions/workflows/ci.yml/badge.svg)](https://github.com/hi-godot/godot-ai/actions/workflows/ci.yml)
[![codecov](https://codecov.io/gh/hi-godot/godot-ai/graph/badge.svg)](https://codecov.io/gh/hi-godot/godot-ai)
[![4,000+ GitHub stars](https://img.shields.io/github/stars/hi-godot/godot-ai?style=flat&logo=github)](https://github.com/hi-godot/godot-ai/stargazers)
[![Discord](https://img.shields.io/badge/Discord-Join%20chat-5865F2?logo=discord&logoColor=white)](https://discord.gg/FDZ5fr2QkP)

Connect Claude Code, Codex, Cursor, or another [MCP client](https://modelcontextprotocol.io/introduction)
to your running Godot editor. Ask it to build a scene, edit a script, connect
signals, or run tests. [Browse the tools](TOOLS.md).

<p align="center">
  <img src="images/signal.webp" alt="The early 2026 HUD gives way to a new, interactive dashboard over a neon skyline" width="800"><br>
  <em>Update of our early 2026 <a href="https://github.com/hi-godot/cyberpunk-hud-demo">HUD</a> demo above. Built entirely in code with Godot AI, no AI-generated art.</em>
</p>

## Quick start

**Already installed?** Click **Update** in the Godot AI dock. Never extract a
new version over an existing add-on. [Upgrading from v3](v4-migration.md).

For a new install, use **Godot 4.7 or later in the 4.x series** and an MCP client.

1. [Install uv](https://docs.astral.sh/uv/getting-started/installation/) to run the Python server.

   **macOS and Linux**
   ```sh
   curl -LsSf https://astral.sh/uv/install.sh | sh
   ```

   **Windows PowerShell**
   ```powershell
   powershell -ExecutionPolicy ByPass -c "irm https://astral.sh/uv/install.ps1 | iex"
   ```

   Or skip this step: without uv, or with one that is too old, the dock offers
   **Set Up for Me**, which downloads Godot AI's own copy and starts the server.

2. Install **Godot AI** from Godot's **Asset Store** tab. For a manual install,
   extract [`godot-ai-v4-plugin.zip`](https://github.com/hi-godot/godot-ai/releases/latest)
   into the project root, next to `project.godot`. Check that
   `addons/godot_ai/plugin.cfg` exists.
3. Enable **Godot AI** under **Project → Project Settings → Plugins**.
4. In the **Godot AI** dock, open **Clients & Tools** and click **Configure**
   next to your client. Restart the client if it doesn't pick up the change.
5. Open a scene and ask your client, **"Which Godot project is open? Show me
   the scene tree."** Check that the nodes match the Scene dock.

## Client setup

<details>
<summary><strong>Connecting a client</strong></summary>

If the dock shows **Run this manually**, copy the command. It starts
`godot-ai attach` with the right version, ports, and tools.
A bare HTTP URL cannot authenticate.

Pi Coding Agent needs an MCP extension that reads `~/.pi/agent/mcp.json`.
Godot AI v4 doesn't support Cherry Studio. Remove its v3 entry in Cherry Studio.

[Client configuration](client-configuration.md) ·
[Remote clients and containers](client-configuration.md#agents-on-another-machine-or-in-a-container)

</details>

<details>
<summary><strong>Keeping client settings up to date</strong></summary>

New installs turn on **Keep this project's clients up to date** in
**Clients & Tools → Settings**. Upgrades keep your saved preference.
When ports or settings change, Godot AI repairs supported entries you
configured from this project. It skips clients another editor is using.
If prompted, reload the client's MCP connection.

[How automatic repair works](client-configuration.md#automatic-repair)

</details>

<details>
<summary><strong>Configuring a client for one project</strong></summary>

CLI clients default to `user` scope. Launch Godot from the project directory.
In **Editor Settings → Plugins**, set `godot_ai/mcp_client_scope` to
`project` or, where supported, `local`.

**Configure** removes existing `godot-ai` entries across scopes before writing
the selected one. This can change a checked-in `.mcp.json`. **Remove** only
affects the selected scope.

Click **Configure** again. For Claude Code, run `claude` in the project
directory to approve the entry once.

</details>

<details>
<summary><strong>Using two editors</strong></summary>

Editors with the same Godot AI version and ports share a server.
Ask your client to list editors with `session_manage(op="list")` and select
one with `session_activate`. For parallel agents, pass `session_id` on each
call. Changing the active editor affects both agents.

For different versions, use separate ports. Changes under **Clients & Tools
→ Settings → Server Ports** affect every project in that Godot install. For independent
settings, use a separate self-contained Godot install with a `_sc_` or
`._sc_` file next to its executable.

Most clients share one `godot-ai` entry across projects. **Configure** or
**Use With This Editor** redirects that entry to the current editor.

</details>

<details>
<summary><strong>GDScript and C#</strong></summary>

Godot AI checks GDScript syntax, reloads scripts, and attaches them to nodes.
For C#, it can write, patch, and outline `.cs` files. Attaching a C# script
requires a .NET editor. Run the build separately to see compiler errors.
[C# support](TOOLS.md#c-support)

</details>

## Try it

- "Add a Camera3D named MainCamera under the scene root."
- "Run the scene test suite and explain any failures."
- "Make a pixel-art firebreather. Animate him in a few frames and use special effects for a super-realistic plume of smoke and fire":

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="images/emberfall-still.webp">
    <img src="images/emberfall.webp" alt="A pixel-art firebreather exhales a rolling plume of fire and smoke above a crowd under strings of lights" width="800">
  </picture>
</p>

## Security

Connect only AI clients you trust. They can [run project code in the
editor](plugin-architecture.md#security-model) with your account’s permissions.

The updater verifies the release signature and every file before installation.
Keep Godot AI up to date and follow the
[security advisories](https://github.com/hi-godot/godot-ai/security/advisories).

<details>
<summary><strong>How connections work</strong></summary>

```text
MCP client
  → godot-ai attach (stdio)
  → Python server (authenticated HTTP)
  → Godot editor plugin (authenticated WebSocket)
```

New installs use HTTP port `8642` and WebSocket port `9500`. Upgrades keep
your saved ports. Both connections use separate rotating credentials.
The editor WebSocket accepts only local connections.

These controls cannot protect you from a compromised process running as
your user. On Windows, Godot AI does not guarantee isolation from other
local accounts.

[Security model](plugin-architecture.md#security-model) ·
[Package trust boundaries](releasing.md#package-trust-boundaries)

</details>

## Privacy

Telemetry records a random installation ID, tool usage, errors, timing,
platform, and version. It excludes code, scene contents, and file paths. Session IDs
use a short hash in place of the project folder name. [Opt out](TELEMETRY.md) in the editor or set
`GODOT_AI_DISABLE_TELEMETRY=true` or `DISABLE_TELEMETRY=true`.

## Docs and help

- [Tools, operations, and resources](TOOLS.md) ·
  [Write and run tests for your game](testing.md) ·
  [Community addons and custom tools](CONTRIBUTING.md#community-addons)
- [Linux troubleshooting](steam-capability-directory.md) (Bazzite, Steam, Flatpak) ·
  [Changelog](CHANGELOG.md)
- [Contributing](CONTRIBUTING.md) ·
  [Discord](https://discord.gg/FDZ5fr2QkP) for questions and showcases ·
  [GitHub Issues](https://github.com/hi-godot/godot-ai/issues) for bugs

## Star history

<!-- Generated by .github/workflows/star-history.yml on the star-history branch. -->
<a href="https://github.com/hi-godot/godot-ai/stargazers">
  <img src="https://raw.githubusercontent.com/hi-godot/godot-ai/star-history/star-history.svg" alt="Star History Chart" width="700">
</a>

[MIT license](../LICENSE)
