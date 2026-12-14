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
   changing [preloaded dependencies](testing.md#test-run-freshness-after-dependency-edits).
3. Exercise changed behavior in the editor. Check readiness, responses, logs,
   visible changes and undo. Inspect the diff for [accidental saves](../AGENTS.md#live-smoke-scene-hygiene).
4. Run the additional checks below when applicable. Commit only after they pass.

| Change | Additional verification |
| --- | --- |
| Lifecycle, updates, signing layout, migration, plugin enablement, attach or client configuration | Set `GODOT_BIN` to a supported engine and run the full `pytest -v`, including [upgrade paths](../tests/integration/test_self_update_upgrade_paths.py). Exercise the visible editor as described below. |
| Dispatcher, transport, readiness, routing or reload | [Storm tests](#storm-tests) on a disposable project |
| Release | [Release gates](releasing.md) on every supported desktop OS |

[CI](../.github/workflows/ci.yml) reports the [proposed matrix](../script/ci_plan.py)
and runs the full suite by default. The repository variable `CI_MATRIX_MODE`
can enable two stages for allowlisted PRs. `capture` keeps Linux SDR and Windows
HDR. `lean` also trims two Python versions, two package installs and both
unsupported-engine checks for standalone tool changes. Other paths, release
branches, pushes to main and manual runs keep full coverage. Use **Run workflow**
for a full run on a branch. Clear the variable to return to reporting only.
[Documentation checks](../tests/unit/test_documentation.py) also run on Markdown-only pull requests.

## Choose the editor

The Claude web hook verifies the backend at `http://127.0.0.1:PORT/mcp` before
sending credentials. With multiple editors, set `GODOT_AI_SESSION_ID` for this
checkout. The hook checks the project path even with an explicit pin.
Check `session_manage(op="list")` and match the absolute project path and editor
PID. If needed, start the editor in another terminal from this checkout.

```bash
GODOT_AI_ALLOW_HEADLESS=1 GODOT_AI_DISABLE_TELEMETRY=true \
  godot --headless --path tests/godot --editor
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
normalized `project_path` must match this checkout's `tests/godot/`. This also
catches a wrong `MCP_SERVER_URL` that happens to lead to one unrelated editor.
Once selected, the runner pins every subsequent non-session-management tool
call to that session so a later connection cannot change the target.

**With several editors connected, pin the one you mean.** Multiple editors
sharing one port is a supported setup (see [worktrees](CONTRIBUTING.md#worktrees)), so the
runners refuse to guess and list the connected sessions. Pick one with

```bash
GODOT_AI_SESSION_ID='<project-slug>@<16hex>' script/ci-godot-tests
```

For shell CI runners, a pin bypasses the checkout-path match for cross-worktree smoke
runs and is passed as a per-call `session_id`, so it does not disturb the active
session other clients are using. A pinned session that isn't connected fails
loudly rather than falling back to the active one.

For interactive calls, pass `session_id` next to `op` and `params`. Changing the
shared default with `session_activate` affects other clients. Stop only the
editor you started.

## Verify lifecycle and updates throughout implementation

Use only isolated projects and separate settings, client configs and capability
directories. Keep caches outside the project. Follow the [worktree rules](../AGENTS.md#worktrees).
Inspect a clean visible editor before and after each meaningful change. Load
real handlers first. Keep deliberate failure tests in a separate editor.

Watch startup, reload and update, including errors before connection. For
unchanged benchmarks inspect the first and last runs, use the same schedule
in both arms and exclude foreground capture from timed intervals. Set a
slow-start threshold up front. Monitor every run for errors, stalls, crashes
and lost connections. Stop on anomalies and preserve the window and logs.
Use `-o tmp_path_retention_policy=all` for interactive pytest runs.

Inspect screenshots before releasing the review gate. Save logs, receipts
and failure evidence. Release test clients and close disposable editors
normally after verifying the project and process creation identity. Check the
exit code and confirm exit before removing fixture caches. Never close user
editors, discard user changes or clean user directories.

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
