# Verify a change

Run these checks from your own [development checkout](CONTRIBUTING.md).
Use a clean disposable test project. Never point a runner at a user’s game.

## Before every commit

1. Activate the development environment. Run the same lint and Python checks as CI.

   ```bash
   export GODOT_AI_DISABLE_TELEMETRY=true
   ruff check src/ tests/ script/ \
     script/ci-game-capture-smoke script/ci-stale-server-smoke \
     script/ci-unsupported-godot-smoke script/generate-star-history \
     script/local-game-capture-diag script/local-self-update-smoke script/v4-release
   pytest -m "not editor"
   ```

2. [Choose the editor](#choose-the-editor) and run `script/ci-godot-tests`.
   This runs `test_run` against real Godot. Require zero failures. Restart after
   changing [preloaded dependencies](tool-surface.md#test-run-freshness-after-dependency-edits).
3. Exercise changed behavior in the editor. Check readiness, responses, logs,
   visible changes and undo. Inspect the diff for [accidental saves](../AGENTS.md#live-smoke-scene-hygiene).
4. Run the additional checks below when applicable. Commit only after they pass.

| Change | Additional verification |
| --- | --- |
| Lifecycle, updates, signing layout, migration, plugin enablement, attach or client configuration | Set `GODOT_BIN` to a supported engine and run the full `pytest -v`, including [upgrade paths](../tests/integration/test_self_update_upgrade_paths.py). Exercise the visible editor as described below. |
| Dispatcher, transport, readiness, routing or reload | [Storm tests](#storm-tests) on a disposable project |
| Release | [Release gates](releasing.md) on every supported desktop OS |

[CI](../.github/workflows/ci.yml) defines the exact interpreter and OS combinations.
It runs all supported Python versions on Linux, both endpoints on Windows and
the newest on macOS. Read the workflow for the conflict and reload steps.
[Documentation checks](../tests/unit/test_documentation.py) also run on Markdown-only pull requests.

## Choose the editor

The Claude web hook checks this checkout over authenticated MCP before launching.
Check `session_manage(op="list")` and match the absolute project path and editor
PID. If needed, start the editor in another terminal from this checkout.

```bash
GODOT_AI_ALLOW_HEADLESS=1 GODOT_AI_DISABLE_TELEMETRY=true \
  godot --headless --path test_project --editor
```

The runner loads the private credential for its endpoint. Check the port in
the editor log. New installations default to 8642. Override it when necessary.

```bash
MCP_SERVER_URL=http://127.0.0.1:8123/mcp script/ci-godot-tests
```

The symptom of forgetting is a healthy editor log next to
`No Godot session connected after 60 attempts`: the runner was polling a
different server the whole time.

Every shell `script/ci-*` runner verifies the editor before its first tool
mutation. With no explicit pin, exactly one session must be connected and its
normalized `project_path` must match this checkout's `test_project/`. This also
catches a wrong `MCP_SERVER_URL` that happens to lead to one unrelated editor.
Once selected, the runner pins every subsequent non-session-management tool
call to that session so a later connection cannot change the target.

**With several editors connected, pin the one you mean.** Multiple editors
sharing one port is a supported setup (see [worktrees](CONTRIBUTING.md#worktrees)), so the
runners refuse to guess and list the connected sessions. Pick one with

```bash
GODOT_AI_SESSION_ID='<project-slug>@<16hex>' script/ci-godot-tests
```

This intentionally bypasses the checkout-path match for cross-worktree smoke
runs and is passed as a per-call `session_id`, so it does not disturb the active
session other clients are using. A pinned session that isn't connected fails
loudly rather than falling back to the active one.

For interactive calls, pass `session_id` next to `op` and `params`. Changing the
shared default with `session_activate` affects other clients. Stop only the
editor you started.

## Verify lifecycle and updates throughout implementation

Close each disposable editor when its test is finished. Preserve logs and
receipts, inspect the final screenshot, then request a normal exit and verify
that the exact process has stopped. Match both its project path and process
creation identity before closing it. Discard only known smoke-test mutations;
leave user editors and unsaved user work alone. Release test-owned client
connections normally, and keep only editors needed for active checks running.
After exit, remove disposable generated caches from the verified fixture paths.
Keep source snapshots, logs, receipts, and the small evidence needed to explain
failures; do not retain entire thumbnail/import caches as test evidence. Never
clean a live fixture or a user's settings/cache directories.

Full handler suites include deliberate error cases. Label their editor clearly
and attribute console diagnostics to specific tests; passing assertions do not
excuse errors from valid-input cases. Use a separate clean editor for the
user-facing startup and update checks.

For interactive pytest runs, pass `-o tmp_path_retention_policy=all` and copy
the compact evidence before releasing the visual-review gate. The default
retains only failed tests; passing assertions can otherwise delete the editor
log even when visual review found a transient error worth investigating.

Keep isolated settings and caches outside the Godot project, or create a
`.gdignore` in their directory before the first editor launch. Otherwise Godot
can import its own thumbnail cache and produce misleading scan/load timings.

Run a visible Godot editor before and after each meaningful lifecycle or update
change. Load real scenes and exercise handlers before testing recovery or an
update. A clean startup with no handlers loaded does not cover retained script
state. Repeat these checks during implementation, not only before the commit.

Watch the editor during startup, reload, and update, including failure states.
Do not wait for a successful connection before inspecting the dock. For
automated interactive runs, inspect startup after each relevant change, and
inspect every plugin reload and upgrade. For unchanged benchmark repetitions,
review the first and last runs; intermediate runs may advance automatically.
Monitor every run for errors, crashes, connection loss and unexpectedly slow
startup. On an anomaly, stop the series, capture the exact editor window when
available, and preserve its logs for inspection. Choose and record the slow-start
threshold before running. Keep foreground capture out of routine measured
startup intervals; use an excluded warmup for startup visual observation.
Continue monitoring for connection loss while awaiting visual review. A saved screenshot
without visual inspection is not a completed UI check. Check the editor's actual
exit code as well as the harness result. Use the same observation schedule in
both arms of a performance comparison.

Use isolated projects owned by the current session. Keep client configuration
and capability directories separate from the user's normal environment. Follow
the [worktree and scene safety rules](../AGENTS.md#worktrees).

1. Test the actual published predecessor. Also use **3.2.5 and 4.0.4** as fixed compatibility fixtures. Verify the release
   signatures and record the untouched add-on's file hashes. Record the actual
   backend and attach-bridge package versions as well as the plugin version.
2. Connect a real client through that release's bridge. Open a scene and call
   scene, node, and script handlers. Verify a scene mutation and its undo.
3. Exercise connection loss, plugin disable and enable, plugin reload, and
   editor restart. Check the scene, reconnecting client, and subsequent tool
   responses after each action. A socket loss must not kill a healthy backend.
4. Click **Update** in the actual dock. Observe its confirmation, progress,
   activation, and completion. Verify the installed tree, client configuration,
   and authenticated tool calls after activation, and compare editor PIDs. Current updates and the final v3 capsule retain the editor. The untouched 4.0.4 updater restarts on its first crossing.
5. Record editor and server PIDs, versions, logs, scene continuity, and every
   manual recovery action. Agree on the allowed editor and client restarts
   before evaluating whether the update is seamless. A harness that expects a
   restart does not by itself establish that UX requirement.

A failed visible-editor check fails verification even when unit tests pass.
Keep the failure open until the exact sequence passes. Report any unavailable
check as incomplete.

Distinguish local fixtures from exact release evidence. The interactive
`script/local-self-update-smoke` supports `--from-v3-tag v3.2.5` and
`--base-from-release-tag v4.0.4`, but modifies fixture code and uses local server
snapshots. Record those substitutions. These runs help catch regressions during
development, but cannot prove an untouched published stack upgrades correctly.

An untouched published updater accepts only a candidate signed by its trusted
release key. Obtain that candidate through the existing
[release qualification workflow](releasing.md), then verify both published
origins against it. Reuse `script/runtime_qualification.py` for immutable
artifact and packaged-runtime checks, and add the visible dock interaction.
Its automated headless run does not cover that interaction. Do not replace the
trust key or bypass signature verification and report the result as exact
release evidence. A pristine published-to-published run is useful baseline
evidence, but does not verify an unpublished candidate.

## Storm tests

**Every example can write files. Use a disposable project.** Turning off reloads
keeps the write operations enabled. Exploratory input-map changes can persist
in `project.godot` outside the scratch folder.

Run [stormtest.py](../script/stormtest.py) to exercise concurrent MCP clients,
measure latency and check reload survival. Use the deterministic suites to
check individual operations. The [full harness notes](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/STRESS_TESTING.md#locked-and-replayable-runs)
record the original profile design.

### Storm safety

- Exploratory workers follow the active session unless you pass
  `--target NAME=URL,SESSION_ID`. Use an isolated editor or pin explicitly.
  Each worker writes under its own scene node. Workers share a scratch
  scene and can change settings outside it.
- Locked profiles require a saved original scene, no existing
  `res://_stormtest/` and a regular `.godot-ai-stormtest-disposable` file at
  the disposable project root containing exactly `godot-ai-stormtest-disposable-v1`.
  They limit input-map operations to reads, verify editor identity, restore
  the original scene and compare the final project tree against the original.
- After an interruption, close only the disposable editor, inspect the scratch
  tree and restore the project before another run. A retained Godot tab can
  save stale data back over a file. A locked run refuses leftover scratch files.

### Running a storm

The target editor's MCP server must be reachable (default `:8642`). The harness
authenticates every HTTP connection from the private capability record for the
target loopback port; a tokenless endpoint is not supported. For a true test of
a branch's code, point the editor at that branch's worktree and serve that
worktree's `src/` (see
[development server precautions](CONTRIBUTING.md#development-server)), so both the
GDScript plugin and the Python server are the code under test.

The examples use Bash syntax. Set the equivalent environment variables in PowerShell. `stormtest.py`
re-execs itself into the project `.venv` on launch, so you don't need to
activate the venv or name `.venv/bin/python` vs `.venv\Scripts\python.exe`
first — any `python` on PATH works (opt out with `SS_NO_REEXEC=1`). Host-side
paths are already platform-agnostic.

```bash
# default ≈ 1000 calls, with reload churn, against localhost:8642
python script/stormtest.py

# brutal ≈ 9000 calls
SS_WORKERS=12 SS_WAVES=30 python script/stormtest.py

# Skip reloads. Still writes to the disposable project.
SS_RELOAD=0 SS_WORKERS=4 SS_WAVES=3 python script/stormtest.py

# target a loopback server on another port
SS_URL=http://127.0.0.1:8010/mcp python script/stormtest.py

# isolated reload survival (single-threaded; the Windows-friendly mode)
SS_RELOAD_MODE=isolated python script/stormtest.py
```

For a single-threaded reload check, use `SS_RELOAD_MODE=isolated`. On a pinned
run, each reload must produce exactly one new session with the original
project path and editor PID. A different editor or stale session fails the run.

### Locked and replayable runs

For reproducible diagnostics use a checked-in profile, approved seed, explicit
target route and exact disposable-project binding. Create the marker file in the
disposable project root with the single token documented in [Storm safety](#storm-safety):

```bash
python script/stormtest.py \
  --profile steady \
  --seed 41001 \
  --target editor-a=http://127.0.0.1:8642/mcp \
  --qualification-project editor-a=/absolute/path/to/disposable-project \
  --trace-out /tmp/steady-41001.json
```

`steady` and `reload-churn` use the canonical target name `editor-a`.
`multi-editor` requires two repeated `--target` arguments named exactly
`editor-a` and `editor-b` (in that order) with explicit session IDs, plus one
distinct `--qualification-project NAME=/absolute/path` binding for each name.
Target IDs are part of the worker RNG seed, so locking them is necessary for a
profile + seed to identify one canonical operation trace. The single-editor
profiles require their endpoint to expose exactly one session; `multi-editor`
proves each explicit route against its separate project root.
`--replay-trace` runs the exact retained schedule and rejects tampering through
its embedded SHA-256.

Locked profiles reject `--thresholds` and `SS_THRESHOLDS`; their effective
thresholds come only from `docs/verification/storm-profiles-v1.json` and are hashed
into the report. Exploratory non-locked runs may use a threshold file. Changing
a locked threshold requires a reviewed change to the checked-in manifest, not
a per-run override. A locked run also refuses before contacting an editor while
that manifest declares any unresolved baseline gate or lacks positive finite
overall and per-operation p95/p99 ceilings.

To measure the exact canonical schedule before those ceilings are reviewed,
add `--measure-baseline` to the locked command above. This explicit mode keeps
the fixed profile, seed, trace, target identity, error, coverage, original-scene
and exact-tree cleanup checks. It permits unresolved numeric baselines but
always records `baseline_measurement: true`, adds the contract failure
`baseline measurement is not qualification`, and exits nonzero. It cannot pass
qualification even after numeric ceilings are supplied. Threshold overrides
and noncanonical configurations remain forbidden.

A completed baseline observation must have exactly that one contract failure,
the exact scheduled-operation count, and successful cleanup; preserve and
investigate every additional failure. Do not interpret any nonzero exit as a
successful measurement. Baseline reports are developmental inputs to reviewed
ceilings, not promotion evidence. After review, rerun without the flag for a threshold comparison.
See [releasing](releasing.md) for the actual publication gates.

### Resource measurement companion

Use `python -m script.qualification_resources --help` to sample memory,
threads and OS resources. Supply verified editor and backend PIDs and a new
output path outside the project. Re-establish identity after any restart.
Require a complete JSONL stream and a zero exit status. Measurements alone
cannot qualify a release. See the [measurement procedure](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/STRESS_TESTING.md#resource-measurement-companion).

### Knobs (env)

| Var | Default | Meaning |
|---|---|---|
| `SS_WORKERS` | 8 | parallel client connections |
| `SS_WAVES` | 5 | waves per worker |
| `SS_CALLS` | 25 | calls per worker per wave |
| `SS_RELOAD` | 1 | include `editor_reload_plugin` churn (`0` to skip) |
| `SS_RELOAD_EVERY` | 2 | chaos worker reloads every N waves (concurrent mode) |
| `SS_RELOAD_MODE` | `concurrent` | `concurrent` churn, or `isolated` single-threaded reload survival loop |
| `SS_ISOLATED_ITERS` | 10 | reload iterations in `isolated` mode |
| `SS_RECONNECT_TIMEOUT` | 30 | seconds to wait for the server to return after a reload |
| `SS_CLOSE_TIMEOUT` | 5 | hard cap (s) on client teardown so a dead-server socket can't wedge the loop |
| `SS_NO_REEXEC` | _(unset)_ | set to skip the auto re-exec into the project `.venv` (run under the current interpreter as-is) |
| `SS_CALL_TIMEOUT` | 20 | per-call hard cap (s) — shapes every latency number in the report |
| `SS_URL` | `http://127.0.0.1:8642/mcp` | target MCP endpoint; loopback capability is discovered from its private port record |
| `SS_REPORT` | `<platform temp dir>/stormtest_report.json` | where to write the JSON snapshot (temp dir via `tempfile.gettempdir()`; `%TEMP%` on Windows) |

Total calls ≈ `WORKERS × WAVES × CALLS` minus the chaos worker's reload waves.

### Reading the result

Check `stormtest_report.json` for editor survival, reload recovery time,
latency and per-operation errors. On locked runs also verify every replacement
session, scene restoration, tree hashes and cleanup. Investigate missing or
partial reports and any nonzero exit even if the editor survived.

### Error contract

Locked profiles permit only `CONNECTION` and `EDITOR_NOT_READY`, only for the
affected target while an explicit reload window is open. The window opens only
after that target's worker calls drain in `multi-editor`; `reload-churn` opens
it immediately before reload so it retains load-through-reload semantics. Both
close after exactly one distinct authenticated replacement with the original
editor PID + canonical project path is pinned and the scratch scene is
recovered. A call that started inside a reload window or crossed a recorded
reload epoch remains attributed to that reload even if its timeout is observed
after recovery. These errors are counted separately as reload transients.

Every other error, and every error outside that window, is unexpected and fails
the locked contract. `SESSION` is never tolerated; it indicates stale or
misrouted work and aborts a locked run. `NODE_NOT_FOUND` indicates harness state
drift rather than healthy concurrency noise: workers own disjoint namespaces,
so the harness must keep rename/delete bookkeeping correct. Exploratory runs
still print the complete histogram and per-operation table for diagnosis.

For Python auto-reload, follow the [launcher precautions](CONTRIBUTING.md#development-server).

## Platform fixtures

On Windows, make Git for Windows' Bash and OpenSSL available to the test
process. An installed Git can be on PATH while those companion tools are not.
For the default installation, set this in the current PowerShell session:

```powershell
$env:PATH = "$env:ProgramFiles\Git\bin;$env:ProgramFiles\Git\usr\bin;$env:PATH"
Get-Command bash, openssl
```

Use the actual Git installation directory for a non-default installation.
`bash` must resolve to Git's executable, not the Windows WSL launcher. These
tools create disposable signing/TLS fixtures and exercise the CI shell helpers.

Prepare and launch Windows fixtures under the same user context. Files created
by a separate sandbox account can deny the editor's child Python process access
to its launcher. If startup exits before publishing proof, inspect captured
stderr and fixture ACLs before attributing the failure to the plugin.

On Linux, use the [sandbox guide](steam-capability-directory.md). Test the real
Steam or Flatpak runtime, including host clients, private credential access,
config path resolution and refusals when grants are missing. The
[Linux reproduction notes](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/verification.md#L99-L166)
record the exact sandbox setup and limits of those observations.
