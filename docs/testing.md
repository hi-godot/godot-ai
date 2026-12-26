# Test a game in Godot

`test_run` runs GDScript suites in the connected editor's current project.
Use `session_id` to [choose the editor](verification.md#choose-the-editor)
when several projects are open.

## Skeleton

```gdscript
@tool
extends McpTestSuite

func suite_name() -> String:
	return "player"              # short id, used by test_run suite=...

func test_something() -> void:   # every test_* method runs, alphabetical order
	assert_eq(1 + 1, 2)
```

Save as `res://tests/test_player.gd` in the open project, then call `test_run`.

## Discovery rules

The runner searches `res://tests/` recursively for `test_*.gd` scripts
extending `McpTestSuite`. It skips hidden directories, directory links
and folders containing `.gdignore`. Keep loadable assets outside ignored folders.

Use a unique `suite_name()`. For duplicates the first relative path in sort
order wins. Check `load_errors` for skipped scripts and duplicates.
An unknown `suite` filter returns `INVALID_PARAMS` and `suites_available`.
Suites run by name, then `test_*` methods alphabetically. Tests must run
synchronously. Suspending at `await` fails a test.

## API reference — `McpTestSuite`

Ordered as in `test_suite.gd`. Assertions latch on the first failure: later
assertions in the same test still increment the count but cannot overwrite the
failure message.

### Lifecycle and helpers

| Method | Behavior |
|---|---|
| `suite_name() -> String` | Override. Short suite id (e.g. `"scene"`), matched exactly by `test_run suite=...`. Default `"unnamed"`. |
| `suite_setup(ctx: Dictionary) -> void` | Override. Runs once before the suite. `ctx` is `{"undo_redo": EditorUndoRedoManager, "log_buffer": McpLogBuffer}`; each suite receives a fresh `ctx.duplicate(true)`, so Dictionary mutations can't leak between suites — but the contained Objects (the undo/redo manager, the log buffer) are shared editor references, so treat them as shared state. |
| `setup() -> void` | Override. Runs before each test. |
| `teardown() -> void` | Override. Runs after each test. |
| `suite_teardown() -> void` | Override. Runs once after the suite. |
| `track(obj: Object) -> Object` | Register a plain Object or out-of-tree Node to be freed after the current test (and again after `suite_teardown`). RefCounted instances are accepted but ignored (they self-manage). Returns `obj` for inline use. |
| `skip(reason := "") -> void` | Mark the current test skipped (unmet precondition — no scene open, etc.). Skips count separately from passed/failed; a prior failed assertion always beats a later `skip()`. |
| `fail_setup(reason: String) -> void` | Call inside `suite_setup()` to abort the suite with a single suite-level failure (reported as test `<suite_setup>`) instead of N zero-assertion failures. |
| `skip_suite(reason: String) -> void` | Call inside `suite_setup()` to skip the whole suite with a single suite-level skip (reported as test `<suite_setup>`). |
| `expect_script_error_containing(substring: String) -> void` | Allow one captured `SCRIPT ERROR` whose text contains `substring`. Only for negative-path tests that intentionally run invalid GDScript; any unexpected script error fails the test (`Aborted by SCRIPT ERROR: ...`). |
| `editor_undo(undo_redo: EditorUndoRedoManager) -> bool` | Undo the most recent action across the scene and global undo histories. Returns `false` when nothing was undone — assert on the return value. |
| `editor_redo(undo_redo: EditorUndoRedoManager) -> bool` | Redo mirror of `editor_undo`. |

### Assertions

Each records one assertion; `msg` is optional everywhere and replaces the
default failure message.

| Method | Passes when |
|---|---|
| `assert_true(condition, msg := "")` | `condition` is true |
| `assert_false(condition, msg := "")` | `condition` is false |
| `assert_eq(actual, expected, msg := "")` | `actual == expected` |
| `assert_ne(actual, not_expected, msg := "")` | `actual != not_expected` |
| `assert_gt(actual, threshold, msg := "")` | `actual > threshold` |
| `assert_has_key(dict, key, msg := "")` | `dict` is a Dictionary and has `key` (failure message lists the actual keys) |
| `assert_contains(haystack, needle, msg := "")` | String `haystack` contains `needle` as substring, or Array `haystack` has `needle` as element; any other haystack type fails |
| `assert_is_error(result, expected_code := "", msg := "")` | `result` has an `"error"` key; when `expected_code` is given, `result.error.code` must match it |

### Scene helpers

Underscore-prefixed convenience shared by the plugin's own suites (not a
stable public API): `_add_control(ctl_name: String, ctl: Control = null) ->
String` adds a Control (defaults to a new Panel) under the scene root and
returns its scene path (`""` when no scene is open); `_remove_control(path:
String)` removes it.

## Runner behavior and guardrails

- **Zero-assertion detection**: a test that completes with 0 assertions fails
  (`"likely skipped its logic"`). Use `skip("reason")` before any early
  `return` whose precondition can't be met.
- **Script-error capture**: any `SCRIPT ERROR` emitted during a test fails it
  unless allowlisted via `expect_script_error_containing`.
- **Failure beats skip**: a test that fails an assertion and then hits a
  `skip()` guard reports the failure.
- **Per-test cleanup**: `track()`-ed objects are freed after `teardown()`; any
  scene node whose name starts with `_McpTest` is freed after every test,
  anywhere in the tree, bypassing undo. Name throwaway scene nodes
  `_McpTest...` to get this for free.
- **Per-suite cleanup**: nodes added under the scene root during a suite and
  left behind are removed when the suite ends.
- **Suite isolation**: each suite receives a fresh `ctx.duplicate(true)` —
  Dictionary mutations can't leak between suites; the contained Objects are
  shared editor references (see `suite_setup` above).
- **Resilient discovery**: broken `test_*.gd` files land in `load_errors`
  without stopping the rest of the run.

## Running tests

MCP tool `test_run` (300 s server-side budget for the whole run; see
"Long runs and the abort ceiling" below):

```text
test_run                              # all suites — compact: counts + failures only
test_run suite=player                 # one suite (exact match on suite_name())
test_run test_name=speed              # only tests whose name contains "speed"
test_run exclude_test_name=slow,flaky # skip tests matching any comma-separated substring
test_run verbose=true                 # include every individual test result
test_run session_id=mygame@7f9c3a10d8e426b1 # pin to one editor when several are connected
```

Re-fetch the last results without re-running: `test_manage(op="results_get")`
(accepts `verbose` in `params`), or read the resource `godot://test/results`.

### Test-run freshness after dependency edits

Inspect `load_errors` and `cache_warning` even when a run passes. The runner
reloads suites, but compiled consumers can still use old preloaded scripts.
Restart the editor after changing a preloaded dependency, including nested
helpers. A filesystem scan or plugin reload alone is insufficient.

## Long runs and the abort ceiling

Call `test_run` directly. Batches reject `run_tests`. The runner services the
connection between phases. Keep each test, setup and teardown well under
20 seconds to prevent heartbeat timeouts. Check `duration_ms` in verbose results.

The 300-second budget includes a roughly ten-second margin. The runner
checks between phases, so a long phase can overshoot. On `TEST_RUN_TIMEOUT`
inspect partial results with `test_manage(op="results_get")`. Other callers
receiving `EDITOR_NOT_READY` with `EDITOR_TEST_RUNNING` should retry after
the run. More than 2,048 packets during a run can close the connection.

## Testing your own game

Save your [suite](#skeleton) under `res://tests/` with the plugin enabled.
Avoid modal dialogs, scene changes and starting or stopping the game from
a test. Use `skip()` when prerequisites are missing. Track objects you
create with `track()` and name temporary scene nodes `_McpTest*`.

## Screenshots

`editor_screenshot` captures scene content. It cannot show editor docks or the
Inspector. For startup or update UX checks, inspect the actual editor window.

| Call | When to use it |
| --- | --- |
| `editor_screenshot(source="viewport")` | 3D scene in the editor (default). Set `view_target` before adjusting coverage or angles. |
| `editor_screenshot(source="viewport_2d")` | 2D scene. Keep the current pan and zoom or target one visible Control or textured Sprite2D. |
| `editor_screenshot(source="cinematic")` | View through the current Camera3D, falling back to the first camera. |
| `editor_screenshot(source="game")` | Runtime menus, animation or effects. Start with `project_run` and wait for `game_capture_ready`. |

If game capture times out, check `game_status` and the editor log for boot
errors, confirm the `_mcp_game_helper` autoload and start a fresh play cycle.
See [playtesting](TOOLS.md#run-the-game-and-diagnose-errors) and the
[archived capture troubleshooting guide](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/screenshot-testing.md).

## Profiling a running game

`game_manage` records what the editor's Profiler, Visual Profiler and
Monitors panels show for the game attached to the debugger:

1. Start the game with `project_run`, then call
   `game_manage(op="profiler_start")`.
2. Play the part you want to measure, then call `profiler_stop`.
3. Read the results with `profiler_get`. Use `last_frames` to look at the
   newest frames only and `per_frame=true` for frame-by-frame rows.

Check `frame_cap.capped` before reading frame times: with vsync on, frame time
measures the wait for the screen, not the game. A capture shares the game-side
profilers with the editor's panels, so leave those panels alone while it runs.
A game paused at a debugger break records nothing; `profiler_status` reports it
as `game_paused`. The op descriptions list every result field and limit.

## Vision routing

For text-only clients, open **Clients & Tools → Settings → Vision Routing**.
Routing is off by default. Enabling it sends single screenshots and a prompt
to your selected external provider, even with `include_image=false`. Review
the provider's privacy terms and pricing before enabling it.

Choose an image-capable model, enter its ID and key and click **Test Connection**.
`GROQ_API_KEY`, `GOOGLE_API_KEY` or `XAI_API_KEY` overrides the corresponding key
stored in Editor Settings. Treat stored keys as locally recoverable.
A successful call returns `vision_description`. On failure the original image
passes through with a note. Turn routing off for image-capable clients.


### Opt-in dependent diagnostics

The default write response still covers only the written file. To prototype
cross-file checking, pass `check_dependents=true` to `script_patch`,
`script_create`, or as a write-text parameter to `filesystem_manage`.
Check `dependents_status` and `dependents_scan_complete` before using the
result. The prototype searches only editor-indexed GDScript files for
direct class-name, resource path or UID references. It compiles each matched
source before and after the edit, with no live script reloader for callers.
An already-broken caller is not counted as newly broken. New/unregistered
class names, changed caller bytes, incomplete diagnostic capture and budget
limits yield an explicit partial result rather than a false clean assertion.

Each check is limited to 50 candidate compilations per phase, 10,000 indexed
entries, 8 MiB cumulative discovery reads, 1 MiB per script and 500 ms per
phase (soft time limit: an individual synchronous native compile is not
interruptible). Opted-in GDScript writes use a 30-second transport budget;
this is not a hard compile deadline. A timeout without an editor receipt
means the write outcome is unknown, not a rollback or a partial result.
Do not retry blindly: inspect the file/editor state first. Repeating an edit
cannot recover its original before-state comparison. Ordinary writes keep
normal transport behavior. The skipped count is a lower bound if the indexed scan
itself was incomplete. A checked result is not transitive, scene, relative/dynamic
reference or not-yet-indexed file coverage. The project read policy is reused;
refused content is not returned and the check is partial. Broken/fixed results
share a 100-item and 64 KiB serialized UTF-8 output budget;
`dependents_results_omitted` reports items excluded by it. Compiler errors carry their
source line and message; column is null where Godot does not expose it.

Native regression: `pytest tests/integration/test_dependent_diagnostics.py`.
It exercises a real isolated editor through all three write tools, verifies
class-name, path and UID references, pre-existing errors and fixes, preserves
the default reply, and runs an observational budget check on 1,200 synthetic
scripts. Deterministic native unit tests cover candidate and output caps;
slow-host time cutoffs are reported as partial, not speed regressions.
