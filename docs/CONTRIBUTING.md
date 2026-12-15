# Contributing to Godot AI

AI assistants working in this repository should read the shared guide in
[AGENTS.md](../AGENTS.md). Client-specific files should point there instead of
duplicating general repo guidance.

## Development Setup

**macOS / Linux:**

```bash
git clone https://github.com/hi-godot/godot-ai.git
cd godot-ai
script/setup-dev             # creates .venv, installs deps, builds plugin symlink, installs git hooks
source .venv/bin/activate
```

**Windows (PowerShell):**

```powershell
git clone https://github.com/hi-godot/godot-ai.git
cd godot-ai
.\script\setup-dev.ps1       # creates .venv, installs deps, builds plugin junction, installs git hooks
.venv\Scripts\Activate.ps1
```

> **Plugin link is built locally, not tracked in git.** `tests/godot/addons/godot_ai`
> is a symlink (Unix) or directory junction (Windows) into `plugin/addons/godot_ai`,
> created fresh by `setup-dev`. A clone without running `setup-dev` has no link and
> Godot won't find the plugin. The Windows flavor uses `mklink /J`, which works
> without admin rights and without Windows Developer Mode.

> **One-time per clone:** `setup-dev` installs a `post-checkout` git hook
> (from `script/githooks/`) into `.git/hooks/`. The hook auto-builds the plugin
> link on every `git worktree add` and `git checkout <branch>`, so every
> future worktree of this clone gets a working link automatically. You only
> need to run `setup-dev` once per clone.

On macOS, `script/setup-dev` also installs a `sitecustomize.py` fallback for
hidden editable-install paths. If Python subprocesses cannot import
`godot_ai`, rerun setup and check `python -c "import godot_ai"` in the venv.

## Worktrees

If Godot cannot find the plugin, run `script/verify-worktree` in Bash
or `.\script\setup-dev.ps1` in PowerShell. Check that
`tests/godot/addons/godot_ai` resolves to **this checkout’s** `plugin/addons/godot_ai`.
If the plugin directory looks empty, stop and repair the link before staging.
A broken checkout can make the entire add-on appear deleted.

Set `GODOT_BIN` to your Godot executable. From your checkout, run
`script/open-godot-here` in Bash or `& $env:GODOT_BIN --editor --path .\tests\godot`
in PowerShell. Projects can share a server. [Confirm the target](verification.md#choose-the-editor)
before writing. The session identifies the editor. The server can run another checkout’s Python code.

## Development server

Enable **Developer mode** in the Godot AI dock to see **Start Managed Server**
or **Restart Managed Server**. An external server stays under its launcher's control.

For Python auto-reload, use the terminal launcher below. Check its `Serving worktree`
and `PYTHONPATH` lines for your checkout and its `src/`. If you cannot confirm the
source of a running server, leave it alone and launch a separate one.

**Choose two unused ports first.** The launcher can stop any listener on its HTTP
port, even an unrelated app. Run one command from your checkout with free ports.
The launcher uses the main checkout’s `.venv` and your worktree’s source.

- Bash — `script/serve-this-worktree --port 18130 --ws-port 19630`
- PowerShell — `.\script\serve-this-worktree.ps1 --port 18130 --ws-port 19630`

Match the [test editor’s HTTP and WebSocket ports](port-conflicts.md#change-the-saved-ports)
to that pair. Saved settings are shared across projects, so use isolated editor
settings for parallel tests. Stop the server in the terminal that started it.

## Submit a change

Branch from `main`, include tests for the affected behavior and complete
[verification](verification.md) before committing. Check the diff for autosaved
scenes and generated files. Open a pull request explaining what changed and
how you verified it.

| Task | Guide |
| --- | --- |
| Add an MCP tool | [Tool registration](#adding-a-tool) · [API reference](TOOLS.md) |
| Change the plugin | [Architecture](plugin-architecture.md) · [Server lifecycle](plugin-architecture.md#server-lifecycle) |
| Support an AI app | [Client descriptors](client-configuration.md#client-descriptors) |
| Test an update | [Update flow](self-update.md) · [Verification](verification.md) |
| Prepare a release | [Qualification and publication](releasing.md) |
| Maintain README media | [Images and star chart](images/README.md) |

## Engineering history

These links pin the records before consolidation. Use them for decisions and
reproductions. Recheck outstanding items against current code before starting
work. The original design still informs changes to the protocol, lifecycle,
retained backups and signing boundaries. In particular, keep the signed v3
capsule, manual Zed setup, the Windows trust limits and retained backups.

- **Architecture and proof requirements** · [architecture simplification plan](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/architecture-simplification-plan.md) · [architecture simplification verification plan](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/architecture-simplification-verification-plan.md) · [architecture simplification plan review 1](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/architecture-simplification-plan-review-1.md) · [architecture simplification plan review 2](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/architecture-simplification-plan-review-2.md) · [architecture simplification plan review 3](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/architecture-simplification-plan-review-3.md)
- **Release evidence** · [v4 phase 0 baseline](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/v4-phase-0-baseline.md) · [v4 local implementation checkpoint](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/v4-local-implementation-checkpoint.md) · [v4 pr head checkpoint](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/v4-pr-head-checkpoint.md) · [v4 release review followup](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/v4-release-review-followup.md) · [pre v4 updater one time evidence](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/verification/pre-v4-updater-one-time-evidence.md)
- **Investigations** · [audit tier2 plan](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/audit-tier2-plan.md) · [lifecycle review 2026 09](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/lifecycle-review-2026-09.md) · [collision follow up](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/collision-follow-up.md) · [test run transport starvation plan](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/test-run-transport-starvation-plan.md) · [native GLES undo reproduction](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/verification/native-gles-environment-undo/README.md)
- **Design and benchmarks** · [implementation plan](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/implementation-plan.md) · [tool taxonomy](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/tool-taxonomy.md) · [friction log](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/friction-log.md) · [poteto workflow](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/poteto-workflow.md) · [testing strategy](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/testing-strategy.md)

The original comparison tree lives at `checkpoint/architecture-hardening-2026-08-30-draft1`.
Treat the old benchmark exit criteria and deferred features as proposals.
Use [current test behavior](testing.md#long-runs-and-the-abort-ceiling) for long suites.

## Adding a tool

1. Register the GDScript handler with `_dispatcher.register_lazy` in `plugin.gd`.
   For a new handler file add `register_lazy_handler` too.
2. In `src/godot_ai/handlers/` map the public operation to the plugin command.
   Gate writes with `await require_writable_async(runtime)`.
3. Prefer an operation on the domain's `register_manage_tool` to fit client tool
   limits. Update its description. For a new named tool use `DEFER_META`, accept
   `session_id` and pass it to `DirectRuntime.from_context`. Consider a
   `godot://` resource for common reads using the active session.
4. Update `tool_catalog.gd` and the instructions in `server.py`. Run
   `python -m script.generate_tool_reference` from the development checkout.
   Review the generated tables in [TOOLS.md](TOOLS.md) and edit examples outside
   the markers. CI compares the tables with the live registration code.
5. Add handler, integration and GDScript tests. Run [verification](verification.md).

## Community addons

Optional addons extend Godot AI with tools for specific workflows. Install them
alongside Godot AI and follow each project's setup instructions. These addons
are maintained by their authors; compatibility below is reported by the addon.

| Addon | What it adds | Requirements |
| --- | --- | --- |
| [Godot AI Terrain Tools](https://github.com/michaltomczykowski/godot-ai-terrain-tools) | Editor tools for heightmap terrain creation, sculpting, erosion, roads, and painting. | Godot 4.7+, Godot AI 4.1+. |
| [Godot AI Animation Toolkit](https://github.com/michaltomczykowski/godot-ai-animation-toolkit) | Author character animations and attach props to animated skeleton bones. | Godot 4.7.2, Godot AI 4.4.2 or later stable. |
| [Godot AI Audio Toolkit](https://github.com/michaltomczykowski/godot-ai-audio-toolkit) | Trim and fade PCM WAV clips, find loop points, and author adaptive music with native interactive audio streams. | Godot 4.7.2, Godot AI 4.4.2, Python 3.11–3.14. |
| [Godot AI 3D Level Tools](https://github.com/michaltomczykowski/godot-ai-3d-level-tools) | Align modular rooms and props by their markers and find mesh surfaces missing lightmap UV2 or normals. | Godot 4.7.2, Godot AI 4.4.2. |
| [Godot AI Gameplay Toolkit](https://github.com/michaltomczykowski/godot-ai-gameplay-toolkit) | Configure 2D and 3D physics bodies and named collision layers, and set up 3D follow cameras with smoothing and collision avoidance. | Godot 4.7.2, Godot AI 4.6.1 or 4.6.2. |

Use `custom_manage` with `op="list"` to discover enabled custom tools in your
project. An addon may also expose selected operations as named `custom_*` tools.

### Publish an addon

See the [custom-tool authoring guide](plugin-architecture.md#custom-tools-third-party-addons).
The terrain addon's [registration code](https://github.com/michaltomczykowski/godot-ai-terrain-tools/blob/main/addons/godot_ai_terrain_tools/plugin.gd)
is an example of registering tools and handling Godot AI reloads.

To add your published addon to this directory, submit a PR with its repository
link, a short description, supported Godot and Godot AI versions, and installation
instructions in the addon's README. Keep entries focused on available addons;
proposals can be listed once there is something users can install.

New integrations with paid or third-party cloud services ship as addons, not
in core. Core tools work on the local editor and project and need no vendor
account or API key. The one existing exception is
[vision routing](testing.md#vision-routing), which is off by default and sends
screenshots to a provider the user selects.
