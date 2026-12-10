# Available Tools

Godot AI exposes 46 MCP tools — 19 high-traffic verbs as named tools, plus
one rolled-up `<domain>_manage` per domain that takes `op="..."` + a `params`
dict. The rollup pattern keeps the tool count well below the 100-tool caps
some clients enforce while still exposing every action.

The plugin command surface (over WebSocket) is unchanged; only the MCP tool
names move. Inside `batch_execute`'s `commands[].command` field, keep using
the underlying plugin command names (e.g. `create_node`, `set_property`),
not the MCP tool names.

## Always-loaded core tools

| Tool | Description |
|------|-------------|
| `editor_state` | Editor version, project name, current scene, readiness, play state, and game liveness status |
| `scene_get_hierarchy` | Paginated scene tree walk (depth, offset, limit) |
| `node_get_properties` | Full property snapshot of a node |
| `session_activate` | Pin subsequent calls to a specific connected editor |

## Top-level deferred verbs (high-traffic write/read)

| Tool | Description |
|------|-------------|
| `batch_execute` | Run multiple plugin commands atomically (rollback on first error) |
| `node_create` / `node_set_property` / `node_find` | Common node writes + search |
| `scene_open` / `scene_save` | Open and save scenes |
| `script_create` / `script_attach` / `script_patch` | Create, attach, anchor-edit script files (GDScript validated; C# text-only, see [C# support](#c-support)) |
| `project_run` | Play the project, then wait briefly for game liveness (autosave persists in-memory MCP edits unless `autosave=False`) |
| `test_run` | Run GDScript test suites in the editor — see [testing.md](testing.md) for writing suites and the `McpTestSuite` API |
| `logs_read` | Read plugin / game / editor / combined log buffers. `source="editor"` surfaces parse errors, GDScript reload warnings, @tool/EditorPlugin runtime errors, push_error/push_warning, and visible Debugger dock Errors-tab rows — use this when the editor's Output or Debugger Errors panel shows red/yellow rows |
| `editor_screenshot` | Capture the editor 3D viewport (`viewport`), editor 2D viewport (`viewport_2d`), cinematic Camera3D render (`cinematic`), or running game framebuffer (`game`). A [targeted 2D capture](screenshot-testing.md#inspect-an-offscreen-hud-control) frames one visible Control or textured Sprite2D. Cinematic captures accept a `width`/`height` pair (each 1..4096), and `save_to="res://captures/frame.png"` saves the full render; parent directories are created, existing files require `overwrite=true`, and writes require a writable editor and cannot be undone. `include_image=false` with `save_to` returns only metadata (`saved_path`, `saved_width`, `saved_height`, `saved_bytes`), without transporting the PNG. Inline PNGs are downscaled to fit `max_resolution` and the MCP transport, including when `max_resolution=0`; metadata reports actual dimensions. These limits do not resize the saved file. Without `save_to`, `include_image=false` retains capture metadata without returning an image. With Vision Routing enabled, inline images are replaced by a text description (`vision_description` / `routed_via`) - see [vision-routing.md](vision-routing.md) |
| `editor_reload_plugin` | Reload the plugin and wait for reconnect (works with external and plugin-managed servers) |
| `animation_create` | Create an Animation clip (auto-creates AnimationPlayer + library if missing) |

For a single 3D viewport screenshot, `editor_screenshot` accepts
`render_mode="normal"` for scene lighting or `render_mode="unshaded"`
to see material colors without lighting. Omit the mode to capture the current
editor display. [Lighting comparison example](screenshot-testing.md#compare-a-material-with-and-without-scene-lighting)

A framed 3D screenshot also accepts `orthographic_view` for a standard axis
view or a custom elevation and azimuth. [Orthographic room views](screenshot-testing.md#inspect-a-room-in-orthographic-projection)

Use `editor_manage(op="viewport_overlays_get")` to read the first 3D viewport's
grid and node-gizmo settings and the editor-wide grid switch. For a single
3D viewport screenshot, `show_grid` and `show_gizmos` override those local
settings for the captured image. [Grid and gizmo examples](screenshot-testing.md#compare-grid-and-gizmo-overlays)

`node_set_property` accepts a `PackedByteArray` value as a JSON list of whole
numbers from 0 to 255, with at most 65,536 bytes per value. For example,
`value=[0,128,255]` writes three bytes and `value=[]` clears the array.
The same conversion applies to typed containers and resource constructor
properties, including `resource_manage(op="create")`. Strings, booleans,
fractions, nonfinite numbers, and out-of-range bytes are rejected before the
property is assigned. `TileMapLayer.tile_map_data` still requires Godot's
valid binary cell format; this conversion does not generate tile data.

`node_manage(op="set_editable_children", params={"path":"/Main/Model",
"editable":true})` explicitly enables child overrides for a scene instance.
The target must be an instance root beneath the active scene root, and its
ancestors must already permit editing. The optional `scene_file` guard checks
the active scene. The response reports `editable`, `previous_editable`,
`changed`, and `undoable`; repeating the current state creates no undo action.
Use `scene_save` to persist the flag. Structural edits to source-owned nodes
still require editing their source scene.

Disabling is allowed only when it will preserve saved edits. Child overrides,
groups, persistent signals, attachments beneath source-owned children, or
nested Editable Children cause a refusal because Godot would drop them on
save/reload. Revert those edits or disable nested instances first. Overrides
on the instance root and direct local attachments remain safe and do not
prevent disabling. The operation never enables ancestors or discards edits
implicitly.

`logs_read` also accepts `include_details=true` for `source="editor"`,
`source="game"`, and `source="all"`. Detailed entries include the original
Godot `_log_error` code/rationale when available, error type, resolved source
location, and stack/error-tree context corresponding to the Debugger dock's
Errors tab.

`project_run` starts playback and waits briefly for the running game to become
live through `_mcp_game_helper`. Its response includes `game_status`,
`helper_live`, `session_active`, and any `recent_errors` found while waiting.
The booleans are derived once inside `game_status` and mirrored at the top
level for convenience.
`game_status.status="live"` means the helper checked in. `"not_live"` means the
game launched but did not become live before the helper-ready window elapsed;
if a run-scoped parse/load error appeared, the response names it and points to
`logs_read(source="editor", include_details=true)`. `"no_helper"` means the
game launched but this project has no `_mcp_game_helper` autoload, as with some
headless/custom-main-loop setups: `helper_live=false` while
`session_active=true`. `"launching"` is a soft "not live yet" state and can
reconcile on a later `editor_state` poll. `"break"` means the game process is
parked in a remote-debugger break: during boot this is a GDScript parse/load
error (`GDScriptLanguage::debug_break_parse`) that freezes the game before the
helper can register and before any error record reaches the Errors tab, the
editor Logger, or the game log (#645). The plugin synthesizes an error record
from the debugger break (reason + Stack Trace frames) so the `project_run`
response names the failing script, and `game_status.break` carries `{reason,
can_debug, pre_live}`. The run cannot continue on its own — call
`project_manage(op="stop")`, fix the error, and relaunch. `helper_live=false`,
`session_active=true` while at a break.

`editor_state` includes the same `game_status` object in addition to the legacy
`is_playing` boolean and `game_capture_ready`. It also mirrors
`game_status.helper_live` (`game_status.status=="live"`) and
`game_status.session_active` (`game_status.status` is not `"not_live"` or
`"stopped"`). `is_playing` remains raw editor play-state for compatibility; use
`game_status.status` for liveness decisions.

`game_status` also reports `started_by` (`"mcp"` or `"editor"`),
`started_at` (Unix seconds observed by the plugin), and `elapsed_s` (monotonic
elapsed time). An already-running session keeps its original attribution when
`project_run` is called again. Stopped sessions return null origin/start time.
Adopting a run after the plugin loads records the adoption time.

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

Game and combined log responses also include `game_status`, `helper_live`, and
`session_active`; the top-level booleans mirror `game_status.helper_live` and
`game_status.session_active`. For compatibility, `is_running` is retained as an
alias of `session_active`; it is no longer raw editor play-state. Both are `false` for
`game_status.status` of `"not_live"` or `"stopped"`, and `true` for `"live"`,
`"launching"`, `"break"`, or `"no_helper"`. This lets a parse/load failure that leaves the
editor play button active report as not running, while a legitimate headless or
custom-main-loop project without `_mcp_game_helper` remains active with
`helper_live=false`, `session_active=true`, and
`game_status.status="no_helper"`.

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

Headless sessions: a parse failure in a `.gd` file written through MCP
(`script_create`, `script_patch`, `filesystem_manage(op="write_text")`) is
surfaced through the write response's `diagnostics` field and may never
increment `new_errors_since_last_call` — even after a settled
`filesystem_manage(op="scan")`. Per-write validation runs against a private
capture buffer kept out of the shared editor log, and a scan does not reload
an unchanged already-registered broken file, so no editor-origin parse event
enters the ring. Headless agents and CI harnesses must inspect each write
response's `diagnostics` — that is the contract-guaranteed channel for
MCP-written code (#766).

Set `GODOT_AI_SUPPRESS_DIAGNOSTIC_HINTS=true` (or `1`) before starting the
server to consume these diagnostic stamps without adding their counts or hints
to tool responses. Suppression covers both errors and warnings and discards
real diagnostic hints too; changing it requires a server restart. This is an
escape hatch, not a rollback switch for later scaffold-aware classification or
settlement stages.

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
`details.fallback_line`. In headless sessions this per-write `diagnostics`
field is the reliable error channel for MCP-written code: the parse failure
may never ring the `new_errors_since_last_call` doorbell (see "Headless
sessions" above, #766).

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

### C# support

GDScript (`.gd`) is the full contract above. C# (`.cs`) is **text-only**
(#908): the plugin writes, reads, patches and outlines `.cs` files, but it
never compiles .NET, so nothing on this surface reports a C# compiler error.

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
- Any other extension is still rejected; `filesystem_manage(op="write_text")`
  handles arbitrary text files.

A .NET build/diagnostics channel is tracked separately from this text-only
contract.

## Domain rollups (`<domain>_manage`)

Each rollup is a single MCP tool dispatched by `op` name + `params` dict.
The `op` field is a `Literal[...]` enum so MCP clients with schema-aware
autocomplete still see every valid verb. Unknown ops surface a structured
error with fuzzy `data.suggestions`.

The nested form is canonical. For compatibility, the server also accepts
op-specific parameters beside `op` and folds them into `params` when the client
transmits those extra fields. `op` and `session_id` always remain top-level.

Calls take the form:

```json
{"op": "set_color", "params": {"theme_path": "res://theme.tres",
                                "class_name": "Label", "name": "font_color",
                                "value": "#ff0000"}}
```

| Tool | Ops |
|------|-----|
| `scene_manage` | `create`, `instantiate`, `save_as`, `close`, `get_roots` |
| `node_manage` | `get_children`, `get_groups`, `delete`, `duplicate`, `rename`, `move`, `reparent`, `set_editable_children`, `add_to_group`, `remove_from_group` |
| `script_manage` | `read`, `detach`, `find_symbols` (`.gd` and `.cs`) |
| `project_manage` | `stop`, `settings_get`, `settings_set`, `set_main_scene` |
| `editor_manage` | `state`, `selection_get`, `selection_set`, `viewport_overlays_get`, `monitors_get`, `quit`, `logs_clear`, `game_eval` |
| `session_manage` | `list` |
| `test_manage` | `results_get` |
| `animation_manage` | `tree_point_add`, `tree_point_set`, `tree_point_remove`, `tree_create`, `tree_get`, `tree_node_add`, `tree_node_remove`, `tree_node_set`, `tree_connect`, `tree_disconnect`, `tree_transition_add`, `tree_transition_set`, `tree_transition_remove`, `library_add`, `library_remove`, `library_list`, `player_create`, `delete`, `validate`, `add_property_track`, `add_bezier_track`, `add_method_track`, `add_audio_track`, `set_autoplay`, `play`, `stop`, `list`, `get`, `create_simple`, `preset_fade`, `preset_slide`, `preset_shake`, `preset_pulse` |
| `material_manage` | `create`, `set_param`, `set_shader_param`, `get`, `list`, `inspect_surfaces`, `assign`, `apply_to_node`, `apply_preset`, `visual_shader_create_graph`, `visual_shader_get`, `visual_shader_node_catalog`, `visual_shader_edit`, `shader_create`, `shader_get`, `shader_validate`, `shader_patch` |
| `audio_manage` | `interactive_create`, `interactive_get`, `interactive_switch`, `bus_list`, `bus_add`, `bus_remove`, `bus_set`, `bus_effect_add`, `bus_effect_set`, `bus_effect_remove`, `bus_layout_save`, `player_create`, `player_set_stream`, `player_set_playback`, `play`, `stop`, `list` |
| `particle_manage` | `create`, `set_main`, `set_process`, `set_draw_pass`, `restart`, `get`, `apply_preset` |
| `camera_manage` | `create`, `configure`, `set_limits_2d`, `set_damping_2d`, `follow_2d`, `get`, `list`, `check_framing`, `apply_preset` |
| `signal_manage` | `list`, `connect`, `disconnect` |
| `input_map_manage` | `list`, `add_action`, `ensure_action`, `remove_action`, `bind_event`, `ensure_binding` |
| `game_manage` | `get_scene_tree`, `get_node_info`, `get_ui_elements`, `suspend`, `resume`, `next_frame`, `debug_status`, `input_key`, `type_text`, `input_mouse`, `input_gamepad`, `input_action`, `input_sequence`, `input_state`, `profiler_start`, `profiler_stop`, `profiler_status`, `profiler_get` |
| `autoload_manage` | `list`, `add`, `remove` |
| `filesystem_manage` | `read_text`, `write_text`, `import_get`, `import_set`, `reimport`, `scan`, `search`, `move`, `rename`, `remove` |
| `theme_manage` | `create`, `set_color`, `set_constant`, `set_font_size`, `set_stylebox_flat`, `set_stylebox_texture`, `set_font`, `set_icon`, `stylebox_override`, `apply` |
| `ui_manage` | `set_anchor_preset`, `set_text`, `set_richtext`, `build_layout`, `draw_recipe` |
| `resource_manage` | `search`, `load`, `inspect`, `mesh_surface_formats`, `assign`, `get_info`, `create`, `set_properties`, `sprite_frames_create`, `multimesh_set_instances`, `curve_set_points`, `environment_create`, `physics_shape_autofit`, `physics_shape_generate`, `gradient_texture_create`, `noise_texture_create` |
| `api_manage` | `get_class` |
| `client_manage` | `status`, `configure`, `remove` |
| `tilemap_manage` | `tilemap_set_cell`, `tilemap_set_cells_rect`, `tilemap_clear`, `tilemap_get_cells` |
| `tileset_manage` | `tileset_create_atlas`, `tileset_get_atlas_tiles`, `tileset_get_atlas_image` |
| `gridmap_manage` | `gridmap_set_item`, `gridmap_fill`, `gridmap_clear`, `gridmap_get_used_cells`, `gridmap_list_library_items` |
| `navigation_manage` | `bake`, `path_get` |
| `csg_manage` | `csg_create`, `csg_set_operation`, `bake_mesh` |
| `custom_manage` | `list`, `invoke` |

`animation_manage(op="add_audio_track")` adds a native, undoable audio track to
an existing animation. Pass `player_path`, `animation_name`, `target_node_path`,
and a nonempty `keyframes` list with `time` and the `stream_path` of a saved
`res://` AudioStream for each cue.
Optional `start_offset` and `end_offset` trim the beginning and end of the stream
and default to zero. Times and offsets are finite nonnegative seconds. Key times
must be distinct at Godot's track precision. Pass `target_node_path` relative to
the AnimationPlayer's `root_node`. The target must resolve to an `AudioStreamPlayer`,
`AudioStreamPlayer2D`, or `AudioStreamPlayer3D` in the edited scene. An existing
audio track for the same resolved target is refused before mutation. Use
`animation_manage(op="get")` to inspect the stored audio keys.

`camera_manage(op="check_framing", params={"camera_path":"/Main/Camera3D",
"target_paths":["/Main/AssetMesh"]})` checks the static mesh bounds of 1–16
explicit `MeshInstance3D` nodes in the named `Camera3D`'s world. Use `scene_file`
to pin the edited scene. The response includes the camera's scene path,
projection and actual viewport size used for the test. Each target has a
scene path, a `status`, and the named `outside_planes` and `crossed_planes`.

- `contained` means all eight transformed bounds corners are inside or on every plane.
- `outside` means at least one plane excludes every corner.
- `possible_overlap` means one or more planes split the corners and none
  excludes the whole box. Edge and corner cases may still put the box wholly
  outside the view.

The operation reads the edited scene without capturing an image. Check
`viewport_size` when comparing the result with a running game. A headless
editor or a differently sized game window can give the camera a different
aspect ratio. Results cover static mesh bounds. Render
layers, hidden nodes, occlusion, runtime animation and shader deformation are
outside the check.

`scene_manage(op="instantiate")` places a saved `.tscn` under a parent in the
edited scene. It keeps the source scene link and returns the actual node path
after Godot assigns a sibling name. One undo removes the instance. Call
`scene_save` to persist the placement.

```python
# Local 2D placement under a moving platform
scene_manage(op="instantiate", params={
    "scene_path": "res://items/Coin.tscn", "parent_path": "/Level/Platform",
    "position": {"x": 32, "y": -16}
})

# World placement under a rotated 3D parent
scene_manage(op="instantiate", params={
    "scene_path": "res://doors/LockedDoor.tscn", "parent_path": "/Level/Doors",
    "name": "EastDoor", "space": "world", "position": {"x": 12, "y": 0, "z": 4},
    "rotation_degrees": {"x": 0, "y": 90, "z": 0}
})
```

The default parent is the edited root. `name` defaults to the source root's name.
`scene_file` optionally identifies the expected edited scene. With placement
omitted, any instance root keeps its authored layout. For `Node2D` and `Node3D`
roots, set any combination of `position`, `rotation_degrees`, and `scale`.
Vectors require all their axes. A 2D rotation is a number in degrees. World
space in 2D uses global canvas coordinates. Specifying only a position keeps
the instance's orientation and scale. World placement requires an invertible
parent transform when the instance inherits it. The operation rejects rotation
or scale overrides that Godot cannot preserve on the saved instance. Call
`scene_manage(op="instantiate")` directly to record the placement as one scene undo action.

The cycle check follows saved resource dependencies by path and UID, including
scene placeholders. It visits each resource once and uses Godot's native scene
load, as `node_create(scene_path=...)` does.

`resource_manage(op="physics_shape_generate")` keeps `shape_type="box"` as its default.
Explicit `shape_type="auto"` chooses box, sphere, capsule or cylinder for the corresponding
BoxMesh, SphereMesh, CapsuleMesh or CylinderMesh; all other meshes use box bounds.
These are bounding fits, including tapered cylinders. Each created item reports its
resolved `shape_type`. Existing scale, ownership and undo rules still apply.

Third-party addons register custom tools in-editor (see
`docs/plugin-architecture.md` → "Custom Tools"). All enabled custom tools are
reachable via `custom_manage`; specs with `promoted = true` additionally
register as first-class MCP tools named `custom_<name>` with the addon's own
schema (capped; overflow stays behind `custom_manage`). The dock's Tools tab
lists registered custom tools with per-tool enable/disable that applies
immediately.

Composed motion effects that are not built-in presets — bounce, orbit, sweep,
drift — are documented as keyframe recipes in
[animation-recipes.md](animation-recipes.md), including a custom-tool addon
example for wrapping project-specific recipes.

`filesystem_manage.import_get(path)` reads one already-imported asset's importer,
current options, stored Variant types, writable option names, sidecar revision,
and native import validity. `import_set(path, options, reimport=True,
expected_revision="")` patches existing scalar options and optionally reimports.
Pass the revision from `import_get` to reject stale edits. Busy imports/scans and
stale revisions refuse before writing. File writes are not undoable; restore the
prior options and reimport to revert. ConfigFile preserves other sections and
UIDs while normalizing text formatting. Windows replacement retains a recovery
backup until commit or restoration; this is not crash-atomic.

Validation reports `schema_source=stored_import_config`: stored keys and scalar
types are available, but built-in importer enum/range schemas are not exposed to
GDScript. Unknown keys, complex/nil options, importer switching and `_subresources`
writes are unsupported. Subresource values remain readable. Godot's public
`EditorImportPlugin.append_import_external_resource` requires an import already
in progress; it cannot switch an arbitrary asset's importer. These remaining
parts of #1166 need a supported schema/importer-selection API.

Results distinguish `settings_committed`, `import_attempted`, `import_pending`
and `import_valid` (null when native status is unknown). A native import failure
after a successful settings write is an error with committed outcome metadata.
Some native importers (WAV in Godot 4.7) return OK despite load/save errors and
leave native validity true. `import_succeeded` therefore also requires no errors
captured during the import. `import_diagnostics` includes up to 20 recent editor
diagnostics, with message text capped at 2,048 characters, and
`import_error_count` counts all captured errors. `diagnostics_scope` is
`editor_during_reimport`: background errors may be unrelated to the requested
asset. A failure leaves `import_pending=True`; do not blindly retry.
With `reimport=False`, native validity describes the previous import and
`import_pending=True`. Imports are synchronous and may exceed the 120-second
command budget; a timeout cannot cancel native work. Inspect current settings
and editor state before retrying.

For batch `reimport`, `failed_imports` contains paths with false/unknown native
validity. Valid paths become `unconfirmed_imports` if any editor errors occurred
during the batch, since errors cannot reliably be attributed to individual assets.
Only confirmed paths are listed in `reimported`; `import_status` preserves the
native validity reported for every requested imported path.

`filesystem_manage.reimport` is intended for imported assets such as textures,
models, and audio. Godot scripts (`.gd`) are not imported resources: a successful
`.gd` entry only refreshes its editor filesystem cache entry and does not prove the
script was parsed or diagnostics were produced. Use `script_patch` or
`script_create` to save scripts and receive fresh diagnostics.

`filesystem_manage(op="scan")` coalesces concurrent callers and waits for native
scan completion, including script registration. Joining an existing scan, or an
uncertain native start, may require additional full scanning to include files
present when the request began. `was_already_scanning=true` identifies a joined operation.
Completion covers that operation; another editor listener may start later work.
A caller that reaches the 28-second wait limit receives `scan_completed=false`
and `scan_settle="timeout"`. Native work remains owned until its completion,
so a caller timeout does not permit overlapping plugin replacement.

`filesystem_manage(op="move"|"rename"|"remove")` performs bounded,
fail-closed resource-group mutations. Moves carry `.uid`/`.import` sidecars and
preserve verified UID references; they refuse literal-path dependencies,
project-setting references, affected open scene tabs and missing destination
parents. Automatic dependency rewriting is not supported. Discovery includes
literal relative, `res://` and `uid://` references in `.gd`, `.cs`, `.gdshader`,
`.gdshaderinc`, `.tscn` and `.tres` owners. Binary `.res`/`.scn` owners are
checked through Godot's resource dependency records, and those whose payload
is at most 256 KiB, after expanding a compressed container, are also scanned
for exact serialized path/UID bytes. Serialized strings in larger binary
owners that are not engine dependencies remain outside static discovery, like
computed runtime paths. A script or text resource over 256 KiB is searched in
pieces for each affected file's name and `uid://` text; one that contains
neither is skipped, and one that contains either (or an affected name that is
not ASCII) refuses the operation with `DISCOVERY_OWNER_TOO_LARGE`. Such a file
written within the last three seconds returns `DISCOVERY_CHANGED`; retry.
Discovery does not lock files. It re-reads the files it inspected before the
change, which catches most saves made while it runs, but it can miss one
that lands after a file's re-read or at the instant of the change. Only the
oversized scripts and text resources above get a last size and modified-time
check with nothing in between, and that check cannot see a write that
restores the modified time. Unreadable
metadata, discovery deadline/cancellation, discovery budgets, a link met in
the project walk, entries changing during discovery and a UID the cache does
not resolve return `FILESYSTEM_DISCOVERY_FAILED`, with `data.sub_code` naming
which: `DISCOVERY_EXPIRED`, `DISCOVERY_CANCELLED`, `DISCOVERY_ENTRY_LIMIT`,
`DISCOVERY_BYTE_LIMIT`, `DISCOVERY_OWNER_TOO_LARGE`,
`DISCOVERY_DIRECTORY_UNREADABLE`, `DISCOVERY_OWNER_UNREADABLE`,
`DISCOVERY_BINARY_UNREADABLE`, `DISCOVERY_LINKED_ENTRY`, `DISCOVERY_CHANGED`,
`DISCOVERY_UID_UNRESOLVED` or `DISCOVERY_UID_UNKNOWN`. The two UID refusals
also return `data.uid`, `data.target` and the referencing `data.owner`;
`DISCOVERY_UID_UNRESOLVED` adds `data.mapped_path`, the file the editor has
that UID registered to, and `DISCOVERY_UID_UNKNOWN` means the editor has no
record of it. A cancelled request's response is never
delivered, so callers do not see `DISCOVERY_CANCELLED`; it exists for the
discovery job itself. Semantic refusals remain `INVALID_PARAMS`, with
`data.sub_code` naming the refusal: `MUTATION_DIRECT_CALL_REQUIRED`,
`MUTATION_BUSY`, `MUTATION_PROTECTED_PATH`, `MUTATION_SIDECAR_PATH`,
`MUTATION_INVALID_NEW_NAME`, `MUTATION_SELF_OR_SUBTREE`,
`MUTATION_DESTINATION_PARENT_MISSING`,
`MUTATION_PERMANENT_DIRECTORY_UNSUPPORTED`, `MUTATION_LINKED_PATH`,
`MUTATION_LINK_INSPECTION_UNAVAILABLE`, `MUTATION_SOURCE_EXCLUDED`,
`MUTATION_TARGET_LIMIT`, `MUTATION_STILL_REFERENCED`,
`MUTATION_DESTINATION_EXISTS`, `MUTATION_PROJECT_SETTING_REFERENCE`,
`MUTATION_SCENE_OPEN`, `MUTATION_UID_NOT_AUTHORITATIVE` (with `data.uid`,
`data.target` and `data.mapped_path`) or `MUTATION_UID_UNKNOWN` (with
`data.uid` and `data.target`). A move blocked by
a literal-path owner returns `MUTATION_PATH_REWRITE_<KIND>` for the first
blocking reference, and each such entry in `referenced_by[].references` has a
lowercase `via` naming the same kind: `ext_resource` (`ext_resource` header
without the target's UID), `resource_string` (other string in a
`.tscn`/`.tres`), `script_literal`, `shader_literal`, `relative_literal`,
`binary_resource` or `oversized_binary` (dependency records of a binary owner
too large to read). The sub-code suffix is the same word in uppercase. A
reference whose kind is missing or unknown returns the defensive fallback
`MUTATION_PATH_REWRITE_UNCLASSIFIED`.
A mutation path that is itself linked is refused with `INVALID_PARAMS`
(`MUTATION_LINKED_PATH`), including when `force=true`. Engine metadata, VCS
internals and the loaded plugin implementation are excluded. Hidden folders and
folders holding a `.gdignore`, which Godot neither imports nor tracks, are left
out of discovery unless they hold or lie inside the mutation path; their
entries do not count toward the entry budget and links inside them do not
refuse the operation.

Remove defaults to OS trash. `force=true` permits known dangling references,
not unknown ownership. `permanent=true` supports files only; permanent directory
removal is refused. None of these operations participates in editor undo.
Call directly rather than through `batch_execute`. Directory mutations return
`scan_required=true`; follow with `filesystem_manage(op="scan")` to refresh the
editor tree. Discovery yields between bounded work units and refuses operations
exceeding 10,000 folders, scripts, scenes, resources and affected files (assets
and sidecars elsewhere do not count), 50,000 project entries of any kind, 256
affected resources, 256 KiB per inspected
target/small-owner file or 64 MiB of inspected bytes, including revalidation.
A project whose first listing is still running after 10 seconds is refused
then, rather than at the 25-second deadline; the deadline can still expire,
during the listing or after it, with `DISCOVERY_EXPIRED`. The two entry limits
and the slow first listing return `DISCOVERY_ENTRY_LIMIT`, name the top-level
folder (or the project root) holding the most entries listed so far, and
suggest a `.gdignore` for folders without game resources.
Larger scripts and text resources that name no affected file do not count
toward those byte limits.

Required fixups never fail silently: errors include `data.outcome` (`unchanged`,
`rolled_back` or `partial`) and actual affected/unrestored paths. A partial result
has `retry_safe=false`; inspect it before taking further action. File and sidecar
moves attempt rollback on failure, but multi-file disk operations and separate
OS trash calls are not claimed to be atomic against crashes or external writers.

`api_manage(op="get_class")` inspects Godot API/ClassDB metadata for a class
without creating an instance. By default it returns **only `properties`**
(direct members, capped at 100 items) — a bare `get_class` is almost always
"what properties does X have", and the full section dump costs an agent
thousands of tokens it rarely wanted. Pass `sections` to widen it
(`properties`, `methods`, `signals`, `enums`, `constants`, `inheritors`), or
`sections="all"` for the full documentation set (all of those **except**
`inheritors`, which stays opt-in by name). `include_inherited=true`,
`include_inheritors=true`, `offset`, and `limit=0` further shape the result.
When paginating, request one section at a time so `offset`/`limit` apply only
to the list you are paging. The `godot://class/{class_name}` resource form
cannot take `sections`, so it always returns the full set.

`game_manage(op="input_sequence")` drives a **frame-timed** action timeline in
the running game in a single call — the frame-accurate, multi-step form of
`input_action`. Reach for it whenever timing matters (jump arcs, combos,
"walk into the trigger then assert"): expressing the same thing as separate
`input_action` calls fails because each call lands on whichever frame its
network round-trip happens to complete on, so the timing drifts and the run
isn't reproducible. The game applies each step's action on its scheduled frame,
awaits `settle_frames` more, then replies once.

`game_manage(op="suspend"|"resume"|"next_frame")` uses Godot's native debugger
control path. Successful mutations report `path="embed_signal"` when Embedded
Game View accepted the shortcut, or `path="direct_session"` when the plugin
sent the native scene debugger message directly. The direct fallback works for
standalone/non-embedded runs, but `game_view_ui_synced=false` warns that the
Game View suspend button's visual pressed state was not updated.

Each step is `{at_frame, action, pressed=True, strength=1.0}`. Steps must be
ordered by non-decreasing `at_frame`; two steps sharing a frame is a valid
combo. Frames (not milliseconds) are the timing basis — that's what reproduces
identically across runs. Action-based input is focus-independent, so a sequence
works even against a backgrounded game window. A sequence is bounded (step and
frame caps) and cannot be nested inside `batch_execute` (its reply is deferred
and a batch has no completion channel for it).

Worked example — a jump arc (hold jump 6 frames, run right for 24, then let
1 frame settle before reading the landing):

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

`game_manage(op="input_key", params={"key": "", "pressed": True, "echo": False, "unicode": None})`
accepts an optional `unicode` parameter — either an integer Unicode scalar
codepoint (`0`–`0x10FFFF`, excluding UTF-16 surrogates `0xD800`–`0xDFFF`) or a
single-character string (normalized to its integer codepoint). Populating
`InputEventKey.unicode` is required for `LineEdit`, `TextEdit`, and other
text controls to insert characters. `key` may be omitted when a non-zero
`unicode` value is provided (`keycode`, `physical_keycode`, and `key_label`
stay `KEY_NONE`), while omitting `unicode` or passing `unicode=0` still
requires a valid `key`. When `unicode` is supplied, the reply includes the
resolved `unicode` integer.

`game_manage(op="type_text", params={"text": ..., "submit": False})` types a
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

`game_manage(op="profiler_start"|"profiler_stop"|"profiler_status"|"profiler_get")`
captures what the editor's **Profiler**, **Visual Profiler** and **Monitors**
panels show for the running game, so an agent can profile without anyone
reading the panels. `editor_manage(op="monitors_get")` reads the editor
process's own monitors instead. The profiler works on any game attached to this
editor's debugger: one started with `project_run`, or one launched outside the
editor with `--remote-debug` while Debug > Keep Debug Server Open is on.

`profiler_start` switches on the game's built-in profilers through
`EditorDebuggerSession.toggle_profiler` (the same messages the panels' Start
buttons send) and records their frames: `profilers` picks any of `"scripts"`
(per-function self/total time and calls, plus frame, process, physics and
script time), `"visual"` (CPU and GPU time per render pass) and `"monitors"`
(the Performance monitors the game sends about once a second: FPS, memory,
object, draw-call and primitive counts). `max_functions` (16..512, default 128)
is how many of each frame's slowest script functions, by total time, the game
reports, as in the editor's own setting; `include_native=true` also profiles
native calls. Calling it again restarts the capture; a few frames the game
sent before the restart can still land in the new one. The handler listens to the
debugger only while a capture runs.

`profiler_get` aggregates the capture, during or after it:

- `frame_times`: `frame_ms`, `process_ms`, `physics_ms` and `script_ms`, each
  with `count`, `avg`, `min`, `p50`, `p90`, `p99` and `max`. `script_ms` is the
  sum of self time over each frame's reported functions only, so it reads low
  when a frame runs more distinct functions than `max_functions`.
- `frame_cap`: the project's `max_fps` and vsync mode, the screen refresh rate
  and `cap_ms`, the refresh interval when vsync is on (enabled or adaptive).
  `capped=true` means the median frame sat at that interval, so frame time
  measures the vsync wait rather than the game's cost. `max_fps` is reported
  but never counts as capped: Godot adds its delay after timing the frame, so
  frame time stays the game's own cost under it. These are the editor's view
  (project settings and the editor's screen), so they can differ for a game
  that changes them at runtime or runs on another display or machine.
- `functions`: the `top_n` (1..200) script functions sorted by `sort_by`
  (`"self"`, `"total"` or `"calls"`), with script path and line, totals,
  per-frame averages (a frame the function did not run in counts as zero) and
  `self_ms_median` / `total_ms_median` over the frames it ran in (estimated
  from a uniform sample of up to 256 of them).
- `servers`: average ms per frame for each physics, audio or navigation server
  step.
- `visual`: render `cpu_ms`/`gpu_ms` stats and the 200 most expensive passes
  and categories (`areas_total` counts all), keyed by the Visual Profiler's
  tree path; `leaf=true` marks a pass, `leaf=false` a category that sums the
  passes under it plus the interval from its opening mark, as the Visual
  Profiler panel does. A tick that drew nothing new repeats the last render's
  frame number and is counted once.
- `monitors`: the built-in `Performance` monitors, each with `avg`, `min`,
  percentiles, `max` and `last`, in the raw units `Performance` reports
  (seconds, bytes, counts).
- `custom_monitors`: the game's custom monitors, kept apart from the built-in
  names (a custom ID may repeat one). They are labelled with the names the game
  helper reports at `profiler_start`; a game without the helper reports them as
  `custom_0`, `custom_1`, ... A game that adds or removes custom monitors while
  `profiler_start` waits for those names can get labels from the other set.

Functions, server steps and render passes are summed as frames arrive and
cover the whole capture. `last_frames=N` limits the time stats and per-frame
rows to the newest N frames of each stream (script and render), so when the
two streams' frame numbers are offset, `per_frame` can return up to 2N rows.
`per_frame=true` adds one timing row per frame
number, ascending, a page at a time: `per_frame_offset` and `per_frame_limit`
(default 500, at most 2000) pick the page, and `per_frame_page` reports
`total` and `next_offset` (`null` on the last page). Pages are stable once the
capture is stopped; while it runs, new frames move a `last_frames` window
between calls. Script times carry the process frame number and render times
the RenderingServer's profile frame number, which advances only when a frame
is drawn. They are separate counters, so a row may hold only script times or
only render times. The counters drift apart whenever the game skips
a draw (low-processor mode, a hidden window), so a row's script and render
times share a number but not necessarily a frame; compare them across rows,
not within one. Capture-wide stats are unaffected. A frame that reports more
script time than its frame time multiplied by the CPU's thread count is
impossible (worker threads can legitimately add up to more than one frame) and
is dropped from every aggregate; `dropped_frames` counts them. A capture keeps
at most 36000 frames per stream and 3600 monitor samples; reaching either cap
ends the capture and switches the profilers off, with `truncated=true`. The
capture also ends by itself with `game_exited=true` when the game closes.

`profiler_stop` switches the game-side profilers off; the capture stays
readable. With no capture of its own it still switches off profilers that an
earlier capture of the plugin left on (for example across a plugin reload,
which re-adopts the running game), and reports
`untracked_profilers_stopped=true`; profilers started from the editor's own
panels are left alone. Disabling or reloading the plugin switches off a running
capture.

Typical use: `project_run`, `profiler_start`, wait or drive input for a few
seconds, `profiler_stop`, then `profiler_get(top_n=20)`.

Limits: GPU pass times come from the renderer's timestamp queries and stay at
zero where the rendering driver has none. Profiling a game is not free: the
script profiler adds per-call overhead to the numbers it reports. If the
editor's own Profiler or Visual Profiler panel is recording, stopping the
capture also stops the game-side profiler behind that panel.

Every rolled-up tool also accepts an optional top-level `session_id` for
per-call multi-editor routing (sibling of `op` and `params`, *not* nested
inside `params`).

## MCP Resources

Read-only URIs served alongside the tool surface. They don't count against
tool caps and are preferred for active-session reads when the client
surfaces them. The matching tool form is the fallback for clients that
don't, and the only path that supports `session_id` pinning.

| Resource URI | Description |
|--------------|-------------|
| `godot://sessions` | All connected editor sessions with metadata |
| `godot://editor/state` | Editor version, project, current scene, readiness, play state |
| `godot://selection/current` | Current editor selection |
| `godot://logs/recent` | Last 100 plugin log lines |
| `godot://scene/current` | Active scene path + project + play state |
| `godot://scene/hierarchy` | Scene hierarchy from the active editor (first 100 nodes; sets `resource_truncated` + hint when larger — use the `scene_get_hierarchy` tool to page) |
| `godot://node/{path}/properties` | All properties of a node by scene path |
| `godot://node/{path}/children` | Direct children (name, type, path each) |
| `godot://node/{path}/groups` | Group memberships for a node |
| `godot://node/{path}/material_surfaces` | Mesh surface materials, active sources, and instance overrides in the active editor |
| `godot://class/{class_name}` | ClassDB metadata: properties, methods, signals, enums, constants, inheritance, and defaults |
| `godot://script/{path}` | GDScript source by res:// path (drop the `res://` prefix) |
| `godot://project/info` | Active project metadata |
| `godot://project/settings` | Common project settings subset |
| `godot://materials` | All Material resources under res:// |
| `godot://visual_shader/{path}` | VisualShader graph: stages, nodes, params, connections, varyings |
| `godot://shader/{path}` | Raw `.gdshader` / `.gdshaderinc` source + parsed metadata |
| `godot://input_map` | Project input actions and their bound events |
| `godot://performance` | Performance singleton snapshot |
| `godot://test/results` | Most recent `test_run` results |

### Test-run cache warning

`test_run` and `test_manage(op="results_get")` include `cache_warning` because
preloaded GDScript dependencies can remain stale after edits in the same
editor. Restart the editor before validating dependency changes; see the
[freshness contract](tool-surface.md#test-run-freshness-after-dependency-edits).

### Create resources with nested values

`resource_manage(op="create")` accepts `{"__class__": "AtlasTexture", ...}`
in Resource-typed properties and typed Resource arrays or dictionaries.
The 32-level nesting limit includes those typed containers.

Untyped engine collections may not expose enough type information to construct
their nested resources. For example, an inline texture inside
`SpriteFrames.animations[].frames[]` is refused with `WRONG_TYPE` and the
failing property path when Godot would discard it. The operation does not save
or assign the incomplete resource. Construct such collections through Godot's
API. Ordinary dictionaries that retain a literal `__class__` key remain data.

### Build explicit SpriteFrames and atlas TileSets

`resource_manage(op="sprite_frames_create", params={"resource_path":"res://walk.tres","animations":[{"name":"walk","fps":8,"loop_mode":"linear","frames":[{"texture_path":"res://sheet.png","region":{"x":0,"y":0,"width":16,"height":16},"duration":1}]}]})`
creates native SpriteFrames. Each frame supplies an existing Texture2D path. An
explicit `region` creates an AtlasTexture; omitting it uses the whole texture.
`fps` defaults to 5, `duration` to 1, and `loop_mode` to `linear` (`none` and
`pingpong` are also supported). Animation names must be unique. Regions must fit
inside the texture. Animations and total frames are each limited to 4096.

`tileset_manage(op="tileset_create_atlas", params={"resource_path":"res://tiles.tres","texture_path":"res://sheet.png","tile_size":{"x":16,"y":16},"tiles":[{"coords":{"x":0,"y":0}}]})`
creates a TileSet with one TileSetAtlasSource. `tile_size` sets the TileSet and
atlas cell size in pixels. Each tile has grid `coords` and optional `size`
(default one cell). `source_id` defaults to 0; pixel `margins` and `separation`
default to `{x:0,y:0}`. At most 4096 nonoverlapping tiles are accepted, all inside
the texture. Terrain, collision, animated tiles and alternatives require other
engine operations. Existing atlas read operations inspect the saved result.

Both builders reject unknown nested fields and report the offending field path.
They accept explicit fields, without interpreting `__class__` markers. They
validate and construct the complete resource before saving. Writes require a
non-imported `res://` `.tres` or `.res` path and are not scene-undoable.
`overwrite=true` replaces the **whole resource**, retains its UID and refreshes
cached references; it does not patch omitted fields. Overwrites use the same
staged replacement and Windows recovery contract as `set_properties` below.
Without `overwrite=true`, a destination that appears during staging is refused
before replacement. This final check is not atomic with the rename; another
process can still race it. Coordinate concurrent writers to the same path.

### Patch a saved resource

`resource_manage(op="set_properties", params={"path":"res://environment.tres","properties":{"background_energy_multiplier":2.0}})`
patches a saved engine built-in resource without resetting omitted properties or replacing
its cached identity. Nested resources must also be engine built-in and unscripted;
GDExtension resources and cyclic resource graphs are refused. The file
must be an existing, non-imported `.tres` or `.res` beneath `res://`; UID aliases,
subresource paths and script/path replacement are refused. Validation and staged
save failures leave the original file and live object unchanged. The edit preserves
its UID and immediately refreshes existing references. Windows replacement retains
a backup and restores it if the staged move fails; it is recoverable, not crash-atomic.
If restoration fails, the error includes `recovery_backup` and `staged_resource` paths. This persistent file edit
is **not scene-undoable**. Native setters that reject or normalize a requested value
are refused during validation. A post-save cache refresh failure explicitly reports
`disk_committed: true` and `live_refreshed: false`; reload before further edits.

### Inspect a live native resource

`resource_manage(op="mesh_surface_formats", params={"node_path":"/Main/Wall"})` reads
one placed native ArrayMesh. Each row contains its surface index, Godot's numeric
primitive type and format mask, and the names of the present array channels.
Use `scene_file` to guard the edited scene. `offset` starts at zero, `limit`
defaults to 16 (maximum 32), and `next_offset` is null on the last page.
The operation reads cached surface metadata without extracting vertices or
generating procedural meshes.

`resource_manage(op="inspect", params={"node_path":"/Main/Collider","property":"shape","depth":2})`
reads a Resource already assigned to a native node property. It does not load,
save, duplicate, or mutate resources. Existing node reads and `load` keep their
current response shapes. `session_id` remains a top-level rollup parameter.

The result has `root`, an ordered `resources` list, and `truncations`. Resource
values use response-local `ref` identifiers; repeated identities share a record.
Each record has `id`, `type`, `path`, and `properties`. Arrays are lists; dictionary
values use an `entries` list of key/value pairs so bounded keys cannot collide.

Supported native families are Shape2D/3D, Mesh, Material, PhysicsMaterial,
StyleBox, Gradient, Curve/Curve2D/Curve3D, GradientTexture1D/2D, CurveTexture, and
CurveXYZTexture. Scripted or unsupported roots are refused. Nested scripted or
unsupported resources retain a bounded type/path summary and an omission reason.
Only native editor-visible properties are read; script and dynamic getters are
excluded. Native engine getter execution time is not bounded by this operation.

Resource depth is 0 through 3, with the root at depth 0. Fixed upper limits are
32 resource records, 64 properties per resource, 64 entries per collection,
512 visited values, and 8 nested containers. Strings and keys are limited to
256 characters and 1,024 encoded JSON bytes. Up to 32 truncation records explain
omissions; repeated truncations may collapse to `truncation_limit`. A conservative
construction budget can stop traversal sooner. The complete encoded operation
result is capped at 64 KiB, including graph and truncation metadata. This is not
a cap on the surrounding MCP wire frame. A result that cannot fit is refused
with an explicit size error; reducing depth can make the request fit.

### Find which material a mesh surface uses

```python
material_manage(op="inspect_surfaces", params={
    "node_path": "/Level/Door/Mesh",
    "scene_file": "res://levels/demo.tscn",
}, session_id=level_editor_session)
```

The read includes unsaved changes in the edited scene, including assignments
inside linked scene instances. `scene_file` optionally guards against a tab
switch. The equivalent active-session resource for this mesh is
`godot://node/Level/Door/Mesh/material_surfaces`.

Each surface has an index, an authored name when available, and a slot such
as `surface_1` that you can pass to `material_manage(op="assign")`. Read
`active_material` and `active_source` to see what Godot uses. For example,
if the glass row lists frosted glass under `surface_override` and wood under
`active_material`, then `active_source: "material_override"` identifies a
whole-door override. The original `mesh_material` and the surface override
are both visible while that override is in effect. `material_overlay` draws
over the active material on all surfaces.

Unassigned materials are `null`. A meshless node has `mesh: null` and zero
surfaces. Resource descriptors contain `class`, `resource_name`,
`resource_path`, and a string `instance_id`. Names and paths may be empty.
Compare IDs within one editor session to distinguish anonymous materials or
recognize a shared resource. Use paths for comparisons across editor restarts.

### Bake a CSG doorway into a reusable mesh

```python
csg_manage(
    op="bake_mesh",
    params={
        "path": "/Workshop/Doorway",
        "resource_path": "res://meshes/doorway.res",
        "scene_file": "res://levels/workshop.tscn",
    },
    session_id=workshop_editor,
)
```

Choose the CSG root that owns the combined geometry. The bake uses the live
editor geometry, including unsaved changes, and saves vertices in that root's
local coordinates. Assign the resulting `ArrayMesh` to a `MeshInstance3D` in
another scene. Moving the new instance places the entire doorway.

By default the mesh keeps its surface materials. External material assets stay
linked, and scene-local materials are embedded in the new file. Set `apply_material_override`
to `True` to put the root's whole-node material override on every surface. When
the root has no override, the original surfaces keep their materials. Collision
and overlays belong to the source node. The source blockout stays editable,
and subsequent geometry edits require another bake to a fresh path.

The destination must be a fresh `res://` file ending in `.res` or `.tres`.
The editor refuses linked paths and rechecks the destination after staging the
mesh. On Unix, an independent writer that creates the file between this final
check and the rename can have its file replaced.
Call the operation directly so Godot can finish updating the CSG geometry.
The response includes `resource_path`, `surface_count`, and
`material_override_applied`. File creation returns `undoable: false`
with a reason and a cleanup hint.

### Place a fence using one mesh

Use `resource_manage(op="multimesh_set_instances")` on an editable
`MultiMeshInstance3D`. Supply the complete placement list in the target's local space.
For example, these two posts use the mesh of an imported model:

```python
resource_manage(
    op="multimesh_set_instances",
    params={
        "path": "/Level/Fence",
        "mesh_node_path": "/Level/ImportedKit/FencePost",
        "instances": [
            {"transform": {"position": [0, 0, 0]}},
            {
                "transform": {"position": [2, 0, 0], "rotation_degrees": [0, 15, 0]},
                "color": [0.8, 0.6, 0.4, 1],
                "custom_data": [0.25, 0, 0, 1],
            },
        ],
        "scene_file": "res://levels/yard.tscn",
    },
    session_id=level_editor_session,
)
```

Omit both mesh arguments to reuse the current mesh, or supply exactly one of
`mesh_node_path` (the mesh on a live `MeshInstance3D`) and `mesh_path` (a saved
`res://` Mesh). The source node can be inside a locked imported scene. Its transform
and material overrides stay on the source. When saving the edited scene, Godot
can embed a mesh borrowed from inside an imported model. For placements that
should keep following changes to a mesh asset, use a standalone mesh resource
or a model mesh configured to save to an external file.

For each `transform`, supply
`position` with optional rotation and scale, or supply the full `basis` and
`origin` to represent a transform such as a sheared placement.
The request replaces all placements. A channel is enabled if any new row
specifies it. Rows that omit an enabled channel receive white tint or four
zero shader values. Both the request and the existing MultiMesh are limited
to 4,096 instances. Pass `instances=[]`
to clear the placements. A populated 2D MultiMesh and a scripted MultiMesh
both require a different target.

To display tints, enable vertex colors as albedo on the material or use a shader
that reads `COLOR`. A spatial shader can read the four custom values through
`INSTANCE_CUSTOM` in its vertex function. [Godot MultiMesh reference](https://docs.godotengine.org/en/stable/classes/class_multimesh.html)

The result reports `path`, `instance_count`, `use_colors`, `use_custom_data`,
`changed`, and `undoable`. One undo restores the original resource and its
sharing with other nodes. Repeating an equivalent placement list adds no history.
Save the edited scene to persist the result. Call this operation directly so
Godot can prepare large placement lists across editor frames. `batch_execute`
cannot return its deferred result.

### Refresh generated physics shapes

`resource_manage(op="physics_shape_generate", params={"paths":["/Main/Mesh"],"overwrite":true})`
refreshes the shape and collision transform of a collider generated with provenance
markers by this version. It preserves the body and collision node identities, body
settings, scripts and other children. Body type and wrapping options must match the
existing layout. The default remains refusal when a collider already exists.

Unmarked legacy colliders, stale links, and topology changes are refused. The
markers are typed relative NodePaths saved with the scene; renaming or moving a
node can invalidate a link. A refreshed collider receives a new Shape3D, leaving
shared old resources untouched; undo restores the exact old resource and transform.
Convex/trimesh vertices are fitted in the existing body coordinate system, including
rotation, translation and mirrored winding. Existing hull budgets and scale guards
still apply. Mixed creation and refresh requests prepare resources across frames,
revalidate against intervening edits, then commit one undo action. Each returned
`created` item includes `operation` (`create` or `refresh`).

The 4 ms budget applies to cooperative preparation. Final validation and the
atomic undo action cannot yield; a maximum-size batch can exceed that budget.


### Animation tracks on resources

`animation_manage add_property_track` and `create_simple` can animate properties
on assigned resources. For example, `Indicator:material_override:albedo_color`
accepts color keys, and `Indicator:material_override:albedo_color:a` accepts
numeric alpha keys. See the [door indicator recipe](animation-recipes.md#animate-a-door-indicators-material).

### Bézier animation tracks

`animation_manage(op="add_bezier_track")` adds a native Bézier track to an
existing `AnimationPlayer` clip. Use a `track_path` relative to the player's
configured `root_node`. The path must select a writable floating-point property
or component, such as `Icon:position:x` or `Panel:modulate:a`. A path such as
`.:position:x` targets the root itself. Use `library/clip` for a named library.

```json
{
  "op": "add_bezier_track",
  "params": {
    "player_path": "/Main/AnimationPlayer",
    "animation_name": "slide",
    "track_path": "Icon:position:x",
    "keyframes": [
      {"time": 0, "value": 0, "out_handle": [0.25, 10]},
      {"time": 1, "value": 120, "in_handle": [-0.25, -10]}
    ]
  }
}
```

Supply at least one key with a finite value and a finite, nonnegative time
in seconds. Times must stay distinct at Godot's stored precision. Handles
are `[time_offset, value_offset]` relative to the key, with finite offsets.
The incoming time offset must be nonpositive and the outgoing time offset
must be nonnegative. Omitted handles default to `[0, 0]`.

The operation adds the track and all its keys in one editor undo action.
One Bézier track may target each resolved node and property in an animation.
Use `animation_manage(op="get")` on the clip to inspect the `bezier` track.
Each Bézier key includes `scalar_value`, `in_handle`, and `out_handle` along
with the generic key fields. Save the scene to persist an embedded clip.

### Animation libraries

`animation_manage library_add` attaches an existing AnimationLibrary with
`player_path`, `resource_path`, and optional `library_name` (empty selects the
default library). Library operations accept AnimationPlayer and AnimationTree.
Duplicate names and attaching the same resource twice to one mixer are refused;
remove the old library explicitly before replacing it. Adding/removing a library
is undoable and the attachment persists when the scene is saved. The source
library file is not modified. Removing a library also clears autoplay when it
refers to that library; undo restores both.

`library_list` returns each library's name, resource path and animation names,
plus `autoplay` for AnimationPlayer. Existing `list` also includes library
metadata and autoplay alongside its clip details.


### Interactive music

Use `audio_manage(op="interactive_create")` to save a named playlist as a native
`AudioStreamInteractive`. Supply a fresh `path` ending in `.tres`, an ordered
`clips` array such as `[{"name":"forest","stream_path":"res://music/forest.ogg"},{"name":"battle","stream_path":"res://music/battle.ogg"}]`,
and optionally an `initial_clip` name. The parent directory must already exist.
`interactive_get(path)` reads the saved clips and entry from disk. To audition,
assign the resource with `player_set_stream`, call `play`, then call
`interactive_switch(player_path, clip="battle")`. The request queues on the
existing preview playback and reports the previous and requested clips. The
saved score uses Godot's default transition behavior.

### Audio bus layouts

`audio_manage` exposes native AudioServer buses and effects. Bus/effect edits
use global editor undo and do not require an open scene. Master cannot be
removed; sends must target an existing earlier bus. Before removing a bus,
reroute incoming bus sends and compressor sidechain references. Bus names must be unique. Effect operations
accept unscripted native AudioEffect classes and editor-visible properties, including
compressor sidechain bus names. They preserve effect identity through edits
and restore effect order and enabled state on undo.

Godot's audio editor may automatically save changes to its active bus layout.
`bus_layout_save(path, overwrite=False)` explicitly exports a snapshot to a
`.tres` or `.res` file. It does not switch the editor's active layout, alter
`audio/buses/default_bus_layout`, or clear undo history. Replacing an existing
snapshot requires `overwrite=True`. File export itself is not undoable.

### AnimationTree graphs

`animation_manage tree_create` creates an inactive AnimationTree linked to an
existing AnimationPlayer. Choose `root_type="state_machine"`, `"blend_tree"`, `"blend_space_1d"` or
`"blend_space_2d"`.
Use `tree_node_add` with a native AnimationNode class and its editable properties
to build the graph. State-machine children must be AnimationRootNodes.

Every graph operation takes `tree_path` and an optional `graph_path`. An empty
graph path selects the tree root; `"Locomotion/Blend"` selects a nested child.
`tree_get` returns nodes, positions, native property values, input names, edges
and current tree parameters. `tree_node_set` edits the selected node's properties.
Variable input counts must be configured when adding a node, with a limit of 256
inputs per node to bound work on the editor thread; changing them later
could drop existing connections, so that edit is refused.

`tree_connect` and `tree_disconnect` operate on blend-tree input ports. Each output
can feed one input, matching Godot; occupied inputs, reused outputs and cycles
are refused. `tree_transition_add`, `tree_transition_set` and
`tree_transition_remove` edit state-machine edges and their native transition
properties, including `xfade_time`, `switch_mode`, `advance_mode` and conditions.

`tree_node_remove` removes a child and its edges. Undo restores the original
resource identities, edge order and stored tree parameters. Graph edits preserve
shared resources, so other trees using the same graph see those edits too. Scene
instance ownership rules apply. Save the scene to persist embedded graphs.
Enable the finished tree and set parameters through `node_set_property`, for
example `active=true` or `parameters/Locomotion/Blend/blend_amount=0.5`.

`tree_point_add`, `tree_point_set` and `tree_point_remove` edit named blend-space
points. A 1D position is a number; a 2D position is `{x, y}`. Names must be unique
within the space and cannot contain `.` or `/`. Add accepts `at_index` for
insertion, with `-1` appending, and the same native node type/properties as
`tree_node_add`. Godot permits at most 64 points per space. Nested graph paths
can traverse a point by its name. Use `tree_node_set` there to edit its animation
or nested graph; use `tree_point_set` to move its position.

Blend-space bounds, snap, labels, blend mode and sync settings are available
through `tree_node_set` and `tree_get`. Godot generates 2D triangles automatically;
a mutation response may precede that editor-frame update, so use a subsequent
`tree_get` for triangle readback. Removing a point queues native retriangulation.
For existing manually triangulated spaces, point insertion/removal adjusts
native indices, and undo restores the original triangles. These tools do not
switch triangulation mode or author manual triangles.
