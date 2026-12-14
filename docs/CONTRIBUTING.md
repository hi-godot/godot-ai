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

> **Plugin link is built locally, not tracked in git.** `test_project/addons/godot_ai`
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

Run `script/verify-worktree` if Godot cannot find the plugin. Check that
`test_project/addons/godot_ai` resolves to **this checkout’s** `plugin/addons/godot_ai`.
If the plugin directory looks empty, stop and repair the link before staging.
A broken checkout can make the entire add-on appear deleted.

Open only your own checkout in Godot. Set `GODOT_BIN` to your Godot executable and use `script/open-godot-here` to start
its editor. A different project can share the same server. [Confirm the target](verification.md#choose-the-editor)
before writing. When changing Python, check which source tree the server loaded.

## Development server

For Python auto-reload, use **Start Dev Server** in the dock or launch
`script/serve-this-worktree` from the checkout. The terminal launcher uses
the root repository’s virtual environment with this checkout’s `src/` first.
The terminal owns that process. Stop it there when finished.

> **Check both ports first.** The terminal launcher attempts to stop the HTTP
> listener even if it belongs to another application. Use an unused pair that
> matches your test editor. Never run it against a shared server.

## Submit a change

Branch from `main`, include tests for the affected behavior and complete
[verification](verification.md) before committing. Check the diff for autosaved
scenes and generated files. Open a pull request explaining what changed and
how you verified it.

| Task | Guide |
| --- | --- |
| Add an MCP tool | [Tool registration](tool-surface.md) · [API reference](TOOLS.md) |
| Change the plugin | [Architecture](plugin-architecture.md) · [Server lifecycle](server-lifecycle.md) |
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
