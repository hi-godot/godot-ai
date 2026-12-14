# Playtesting and script diagnostics

[Godot AI tool reference](TOOLS.md)

## Launch status

Check `game_status.status` after `project_run` or in `editor_state`. The editor can still
report `is_playing=true` when the game fails to start. Both responses include
`helper_live` and `session_active` at the top level and inside `game_status`.

| Status | Helper live | Session active | Meaning and next step |
|---|---|---|---|
| `live` | Yes | Yes | The helper checked in. You can send game input. |
| `launching` | No | Yes | Poll `editor_state` again. |
| `no_helper` | No | Yes | The game launched without the `_mcp_game_helper` autoload. This can be intentional with a custom main loop. |
| `break` | No | Yes | The debugger paused execution. For a boot error, stop with `project_manage(op="stop")`, fix the script and relaunch. |
| `not_live` | No | No | The helper did not check in before the deadline. Check `recent_errors` and `logs_read(source="editor", include_details=true)`. |
| `stopped` | No | No | The game is stopped. |

A boot-time parse error can stop the game before the helper or loggers start.
The plugin uses the debugger reason and stack frames to identify the script.
Check `game_status.break` for `reason`, `can_debug` and `pre_live`. For screenshot
availability, check `game_capture_ready` in `editor_state`.

`game_status` also reports `started_by` (`"mcp"` or `"editor"`),
`started_at` (Unix seconds observed by the plugin), and `elapsed_s` (monotonic
elapsed time). An already-running session keeps its original attribution when
`project_run` is called again. Stopped sessions return null origin/start time.
Adopting a run after the plugin loads records the adoption time.

## Input activity

`last_input_age_s` estimates time since the game helper observed input, or
since helper startup if there has been none. `input_sample_age_s` says how old
the latest helper report is. Reports arrive at most once per second; both
fields are null until one arrives, and stale samples do not prove the game is
idle. Another node can consume input before the helper observes it, so even a
fresh report is not authoritative device idle time. Godot AI's injected input
is excluded. Other game scripts may synthesize
input that cannot be distinguished from device input. Only timing is sent,
not keys, mouse positions or other input contents. These facts inform caller
policy; Godot AI does not automatically stop an idle game. A confirmed
`EDITOR_PLAYING` refusal carries the latest probed `game_status` when available.

## Game logs

`logs_read` also accepts `include_details=true` for `source="editor"`,
`source="game"`, and `source="all"`. Detailed entries include the original
Godot `_log_error` code/rationale when available, error type, resolved source
location, and stack/error-tree context corresponding to the Debugger dock's
Errors tab.

For game logs, `logs_read(source="game")` returns lines from the current game
run only. Each play-start creates a new `run_id`, even if the game never reaches
the `_mcp_game_helper` hello beacon; prior run lines stay retained but do not
appear in the default response. To retrieve a prior run, keep the `run_id` from
an earlier response and pass `logs_read(source="game", since_run_id="...")`;
the response includes both `run_id` (the run being read) and `current_run_id`
(the latest run). `stale_run_id=true` means the requested run is not the current
one. There is no single `source="game"` call that returns every retained game
line across all runs; consumers that need history should retain run ids and
query each run explicitly.

Boot-time parse/load errors happen while autoload scripts compile — before the
game helper's logger attaches — so they can never appear in `source="game"`.
When editor-side errors were recorded during the current run, the game-scope
response adds `editor_errors_count` and `editor_errors_hint` pointing at
`logs_read(source="editor", include_details=true)`; a clean game log carrying
that hint means the run lost scripts, not that the launch was clean (#641).

Game and combined logs include the same [launch status](#launch-status).
The legacy `is_running` field mirrors `session_active`.

## Editor logs

For incremental editor-log polling, call `logs_read(source="editor")` once and
save the returned `next_cursor`; later calls can pass
`logs_read(source="editor", since_cursor=N)` to receive only Logger-backed
editor entries appended after that cursor. Cursor responses include
`cursor`, `oldest_cursor`, `next_cursor`, `appended_total`, `truncated`, and
`has_more`; `since_cursor` supersedes `offset`. If `truncated=true`, the
caller fell behind the ring and some entries were evicted before the poll —
continue from the returned `next_cursor` and treat `oldest_cursor` as the
earliest retained sequence. If the plugin reloads, a stale high cursor
self-heals to the new tail with an empty response and a corrected
`next_cursor`. Live Debugger dock Errors-tab rows are merged into regular
`source="editor"` reads, but they are UI state rather than ring-buffer entries
and are not included in `since_cursor` responses.

`editor_manage(op="logs_clear")` accepts `clear_debugger_errors=true` to also
clear the Debugger dock's visible Errors-tab rows (routed through the panel's
own Clear path so the tab badge and counters reset). The Errors panel is
user-facing UI, so the default leaves it untouched.

## Diagnostic hints

When new GDScript errors or warnings are observed since a client's previous
call — from the editor logger, the game log buffer, or Debugger Errors-tab
rows promoted by the run/stop deferred scans (#641) — the next tool response
carries `new_errors_since_last_call` / `new_warnings_since_last_call` (int)
and the corresponding `new_errors_hint` / `new_warnings_hint`. The hint is
conditional: if the client is partway through a planned multi-file scaffold,
it should finish the related writes and run `filesystem_manage(op="scan")`
before debugging; otherwise it should inspect
`logs_read(source="editor"|"game", include_details=true)`.

The count represents newly observed diagnostic entries after limited
cross-source overlap handling. It is not a count of affected files or distinct
logical error conditions. A single parse failure may contribute multiple
root-error and derived-wrapper entries. Treat the value as a doorbell, not as
a precise issue count, and inspect the diagnostics/logs for details. The
overlap handling covers cross-source views of the same event: a running game's
script error reaches the server through both the game log buffer and the
Errors tab, and those overlapping views are deduplicated rather than summed.
Error and warning stamps are independent. Each stamp is delivered exactly once
and consumed by that delivery — do not poll for it to repeat. It can appear on
any tool's response, including `logs_read` itself.

Set `GODOT_AI_SUPPRESS_DIAGNOSTIC_HINTS=true` (or `1`) before starting the
server to consume these diagnostic stamps without adding their counts or hints
to tool responses. Suppression covers both errors and warnings and discards
real diagnostic hints too; changing it requires a server restart.

## Script validation

In headless sessions, a parse failure in a `.gd` file written through MCP
(`script_create`, `script_patch`, `filesystem_manage(op="write_text")`) is
surfaced through the write response's `diagnostics` field and may never
increment `new_errors_since_last_call` — even after a settled
`filesystem_manage(op="scan")`. Per-write validation runs against a private
capture buffer kept out of the shared editor log, and a scan does not reload
an unchanged already-registered broken file, so no editor-origin parse event
enters the ring. Headless agents and CI harnesses must inspect each write
response's `diagnostics` — that is the contract-guaranteed channel for
MCP-written code (#766).

`script_create` and `script_patch` validate written `.gd` content before the
editor import step and include per-write diagnostics in their response:
`diagnostics` (array of structured editor-style entries), `diagnostics_scope`
(`"this_file"`), `diagnostics_status` (`"checked"` or `"partial"` if the scoped
validation log window overflowed), and `diagnostics_detail`.
`diagnostics_detail` is `"log_capture"` when Godot's Logger API supplied
real parse diagnostics for the written file, `"fallback"` when validation failed
but Logger details were unavailable, and `"none"`
when no diagnostics were reported. Fallback diagnostics still prove the content
failed validation, but their line number is a best-effort hint marked with
`details.fallback_line`.

## Open script tabs

`script_create`, `script_patch` and `filesystem_manage(op="write_text")` of a
`.gd` or `.cs` file also report the file's Script Editor tab as
`script_editor` (#1272):

- `"reloaded"`: the tab had no unsaved edits and now shows the written text.
  The plugin calls Godot's `ScriptEditor.reload_open_files()`, the check Godot
  otherwise runs only when its window regains focus. That check covers every
  open tab, so other clean tabs whose files changed on disk reload too.
- `"not_open"`: no Script Editor tab shows the file.
- `"unsaved_changes_kept"`: the tab has unsaved edits, so it is left alone and
  still shows them. Godot's "files changed on disk" dialog appears on its next
  check (window focus, or saving that script). Choose Reload to take the MCP
  write or Resave to overwrite it with the buffer. Saving a scene saves all
  open scripts without that check, which also overwrites the MCP write.
- `"auto_reload_disabled"`: the tab is clean, but the editor setting
  `text_editor/behavior/files/auto_reload_scripts_on_external_change` is off.
  The tab is left for Godot to ask about on its next check.
- `"unavailable"`: the editor has no Script Editor.

If another tab has unsaved edits to a file that also changed on disk, Godot
may show its dialog for that file when a write reloads tabs. Text files open
in the Script Editor (`.json`, `.txt` and so on) are not covered: Godot does
not let a plugin find out which file a clean text tab shows. Godot reloads
them when its window regains focus.

## C# support

The plugin reads, writes, patches and outlines `.cs` files. Compile them separately.

- `script_create` and `script_patch` accept `.cs`. The response carries
  `language: "csharp"`, an empty `diagnostics` array with
  `diagnostics_status: "not_checked"` (never `"checked"`), a
  `validation_hint` telling the caller to build, and `dotnet_editor`
  (whether the connected editor build has .NET at all). Overwrites and
  patches report `reloaded: false, reload_reason: "csharp_requires_build"`
  — C# only picks up new source when the assembly is rebuilt.
- To see compiler errors, use the editor **Build** button and inspect its
  Build panel, or run `dotnet build` and inspect the terminal output.
  `logs_read` can surface engine runtime/load errors; it does not capture
  the .NET build output.
- On a non-.NET editor build a `.cs` is not a resource: `script_create`
  replies synchronously (no import-settle wait), `cleanup.rm` lists only the
  `.cs` (no `.uid` sidecar), and `script_attach` returns
  `VALUE_OUT_OF_RANGE` naming the missing .NET support instead of a generic
  "Script not found". Overwriting also reports `import_settled: false` and
  `import_settle: "not_waited"` on a non-.NET build. On a .NET build, resource
  recognition does not verify compilation; build before expecting executable
  behavior from an attached script.
- `script_manage(op="find_symbols")` outlines a `.cs` from a line scan:
  the first `class` and its base type, methods, `[Signal]` delegates (the
  Godot `EventHandler` suffix is dropped) and `[Export]` members. Response
  `language` says which parser ran.
- Use `filesystem_manage(op="write_text")` for other text files.

## Test-run cache warning

`test_run` and `test_manage(op="results_get")` include `cache_warning` because
preloaded GDScript dependencies can remain stale after edits in the same
editor. Restart the editor before validating dependency changes; see the
[freshness contract](tool-surface.md#test-run-freshness-after-dependency-edits).

## Pause and step

`game_manage(op="suspend"|"resume"|"next_frame")` uses Godot's native debugger
control path. Successful mutations report `path="embed_signal"` when Embedded
Game View accepted the shortcut, or `path="direct_session"` when the plugin
sent the native scene debugger message directly. The direct fallback works for
standalone/non-embedded runs, but `game_view_ui_synced=false` warns that the
Game View suspend button's visual pressed state was not updated.

## Frame-timed input

Use `game_manage(op="input_sequence")` to schedule actions by frame in a single call.
This keeps timing independent of network delays between calls. The game applies
the sequence, waits for `settle_frames` and replies once.

Each step is `{at_frame, action, pressed=True, strength=1.0}`. Steps must be
ordered by non-decreasing `at_frame`; two steps sharing a frame is a valid
combo. Action-based input is focus-independent, so a sequence
works even against a backgrounded game window. A sequence is bounded (step and
frame caps) and cannot be nested inside `batch_execute` (its reply is deferred
and a batch has no completion channel for it).

This example holds jump for 6 frames, moves right for 24 frames and waits one frame.

```json
{
  "op": "input_sequence",
  "params": {
    "steps": [
      {"at_frame": 0,  "action": "jump",       "pressed": true},
      {"at_frame": 6,  "action": "jump",       "pressed": false},
      {"at_frame": 6,  "action": "move_right", "pressed": true},
      {"at_frame": 30, "action": "move_right", "pressed": false}
    ],
    "settle_frames": 1
  }
}
```

The reply reports `completed`, `steps_applied`, `frames_elapsed`, an `applied`
array (each step's `at_frame`/`action`/`pressed`), and `actions_pressed_at_end`
— the last so you know which actions are still held (a press with no matching
release stays down) and must be released before the next check. Follow with `get_node_info` / `get_scene_tree` to assert the
resulting world state.

## Keyboard input

`game_manage(op="input_key", params={"key": "A", "unicode": "a"})`
accepts an optional `unicode` parameter — either an integer Unicode scalar
codepoint (`0`–`0x10FFFF`, excluding UTF-16 surrogates `0xD800`–`0xDFFF`) or a
single-character string (normalized to its integer codepoint). Populating
`InputEventKey.unicode` is required for `LineEdit`, `TextEdit`, and other
text controls to insert characters. `key` may be omitted when a non-zero
`unicode` value is provided (`keycode`, `physical_keycode`, and `key_label`
stay `KEY_NONE`), while omitting `unicode` or passing `unicode=0` still
requires a valid `key`. When `unicode` is supplied, the reply includes the
resolved `unicode` integer.

## Type text

`game_manage(op="type_text", params={"text": "Hello", "submit": False})` types a
non-empty string (ASCII, CJK/Unicode, `\n`, `\r`, `\t`) into the running
game's currently focused `Control` (`LineEdit`, `TextEdit`, etc.) by injecting
paired press/release `InputEventKey` events with `unicode` codepoints
populated. Payloads are capped at 4,096 characters; UTF-16 surrogates and
control characters other than `\n`, `\r`, and `\t` are refused with
`INVALID_PARAMS`. `\r\n` collapses to a single `KEY_ENTER` tap (standalone
`\r`/`\n` also emits `KEY_ENTER`, and `\t` emits `KEY_TAB`); printable ASCII
maps to its Godot `Key` constant with `shift_pressed` preserved across press
and release for `A`–`Z`, while non-ASCII characters use `KEY_NONE` with
`unicode` set. Setting `submit=True` appends a `KEY_ENTER` tap after typing.
The reply reports `sent`, `text`, `characters_typed`, `events_sent`,
`submitted`, and `focus_owner` (the runtime path of the focused `Control`, or
`""` if none).
