# Godot AI tool reference

[Named tools](#named-tools) · [Grouped operations](#grouped-operations) · [Read-only resources](#read-only-resources) · [Examples](#examples) · [C# support](#c-support)

Start with `editor_state` and `scene_get_hierarchy`. Use the returned paths for edits.
The running game has a separate tree. Inspect it with `game_manage(op="get_scene_tree")`.

**Several editors open?** Run `session_manage(op="list")` and pass `session_id` on each call.
`session_activate` changes the default for everyone sharing the server.

For grouped tools, pass `op` and `params` as shown here for `scene_manage`.
Put `session_id` alongside `op`. Save the placement with `scene_save`.

```json
{
  "op": "instantiate",
  "params": {
    "scene_path": "res://items/Coin.tscn",
    "parent_path": "/Level/Platform",
    "position": {"x": 32, "y": -16}
  }
}
```

The inventory covers all built-in groups. You can disable groups or install
[custom tools](plugin-architecture.md#custom-tools-third-party-addons).

<!-- BEGIN generated inventory -->

**47 tools** (19 named, 28 grouped) · **211 operations** · **21 resources**

## Named tools

| Tool | Purpose |
| --- | --- |
| `animation_create` | Create a new Animation clip inside an AnimationPlayer's default library. |
| `batch_execute` | Execute a list of editor sub-commands in order, stopping on first error. |
| `editor_reload_plugin` | Reload the Godot editor plugin. |
| `editor_screenshot` | Capture a screenshot of the Godot editor viewport or running game. |
| `editor_state` | Get current Godot editor state: version, readiness, open scene, play state. |
| `logs_read` | Read recent log lines from the Godot editor, plugin, or running game. |
| `node_create` | Create (spawn) a new node in the scene tree. |
| `node_find` | Find nodes in the scene tree by name, type, or group. |
| `node_get_properties` | Get properties of a node. |
| `node_set_property` | Set a property on a node. |
| `project_run` | Run (play) the Godot project from the editor. |
| `scene_get_hierarchy` | Get the scene tree hierarchy from the open scene. |
| `scene_open` | Open an existing scene file (.tscn) in the editor. |
| `scene_save` | Save the currently edited scene to disk. |
| `script_attach` | Attach a script to a node in the scene tree. |
| `script_create` | Create a script file on disk: GDScript (.gd, validated) or C# (.cs, text only). |
| `script_patch` | Anchor-based string-replace edit on a .gd or .cs file. |
| `session_activate` | Set the active Godot editor session for subsequent tool calls. |
| `test_run` | Run GDScript test suites inside the connected Godot editor. |

## Grouped operations

| Tool | Accepted values of `op` |
| --- | --- |
| `animation_manage` | `add_audio_track`, `add_bezier_track`, `add_method_track`, `add_property_track`, `create_simple`, `delete`, `get`, `library_add`, `library_list`, `library_remove`, `list`, `play`, `player_create`, `preset_fade`, `preset_pulse`, `preset_shake`, `preset_slide`, `set_autoplay`, `stop`, `tree_connect`, `tree_create`, `tree_disconnect`, `tree_get`, `tree_node_add`, `tree_node_remove`, `tree_node_set`, `tree_point_add`, `tree_point_remove`, `tree_point_set`, `tree_transition_add`, `tree_transition_remove`, `tree_transition_set`, `validate` |
| `api_manage` | `get_class` |
| `audio_manage` | `bus_add`, `bus_effect_add`, `bus_effect_remove`, `bus_effect_set`, `bus_layout_save`, `bus_list`, `bus_remove`, `bus_set`, `interactive_create`, `interactive_get`, `interactive_switch`, `list`, `play`, `player_create`, `player_set_playback`, `player_set_stream`, `stop` |
| `autoload_manage` | `add`, `list`, `remove` |
| `camera_manage` | `apply_preset`, `check_framing`, `configure`, `create`, `follow_2d`, `get`, `list`, `set_damping_2d`, `set_limits_2d` |
| `client_manage` | `configure`, `remove`, `status` |
| `csg_manage` | `bake_mesh`, `csg_create`, `csg_set_operation` |
| `custom_manage` | `invoke`, `list` |
| `editor_manage` | `game_eval`, `logs_clear`, `monitors_get`, `quit`, `selection_get`, `selection_set`, `state`, `viewport_overlays_get` |
| `filesystem_manage` | `import_get`, `import_set`, `move`, `read_text`, `reimport`, `remove`, `rename`, `scan`, `search`, `write_text` |
| `game_manage` | `debug_status`, `get_node_info`, `get_scene_tree`, `get_ui_elements`, `input_action`, `input_gamepad`, `input_key`, `input_mouse`, `input_sequence`, `input_state`, `next_frame`, `profiler_get`, `profiler_start`, `profiler_status`, `profiler_stop`, `resume`, `suspend`, `type_text` |
| `gridmap_manage` | `gridmap_clear`, `gridmap_fill`, `gridmap_get_used_cells`, `gridmap_list_library_items`, `gridmap_set_item` |
| `input_map_manage` | `add_action`, `bind_event`, `ensure_action`, `ensure_binding`, `list`, `remove_action` |
| `material_manage` | `apply_preset`, `apply_to_node`, `assign`, `create`, `get`, `inspect_surfaces`, `list`, `set_param`, `set_shader_param`, `shader_create`, `shader_get`, `shader_patch`, `shader_validate`, `visual_shader_create_graph`, `visual_shader_edit`, `visual_shader_get`, `visual_shader_node_catalog` |
| `navigation_manage` | `bake`, `path_get` |
| `node_manage` | `add_to_group`, `delete`, `duplicate`, `get_children`, `get_groups`, `move`, `remove_from_group`, `rename`, `reparent`, `set_editable_children` |
| `particle_manage` | `apply_preset`, `create`, `get`, `restart`, `set_draw_pass`, `set_main`, `set_process` |
| `project_manage` | `set_main_scene`, `settings_get`, `settings_set`, `stop` |
| `resource_manage` | `assign`, `create`, `curve_set_points`, `environment_create`, `get_info`, `gradient_texture_create`, `inspect`, `load`, `mesh_surface_formats`, `multimesh_set_instances`, `noise_texture_create`, `physics_shape_autofit`, `physics_shape_generate`, `search`, `set_properties`, `sprite_frames_create`, `sprite_import` |
| `scene_manage` | `close`, `create`, `get_roots`, `inherit`, `instantiate`, `save_as` |
| `script_manage` | `detach`, `find_symbols`, `read` |
| `session_manage` | `list` |
| `signal_manage` | `connect`, `disconnect`, `list` |
| `test_manage` | `results_get` |
| `theme_manage` | `apply`, `create`, `set_color`, `set_constant`, `set_font`, `set_font_size`, `set_icon`, `set_stylebox_flat`, `set_stylebox_texture`, `stylebox_override` |
| `tilemap_manage` | `tilemap_clear`, `tilemap_get_cells`, `tilemap_set_cell`, `tilemap_set_cells_rect` |
| `tileset_manage` | `tileset_create_atlas`, `tileset_get_atlas_image`, `tileset_get_atlas_tiles` |
| `ui_manage` | `build_layout`, `draw_recipe`, `set_anchor_preset`, `set_richtext`, `set_text` |

## Read-only resources

Use the tool form for reads pinned to a specific `session_id`.

| URI | Purpose |
| --- | --- |
| `godot://class/{class_name}` | ClassDB metadata for a class in the active Godot editor. |
| `godot://custom-tools` | List custom tools available in the project. |
| `godot://editor/state` | Editor version, project name, current scene, readiness, play state. |
| `godot://input_map` | All input map actions and their bound events. Excludes built-in ui_*. |
| `godot://logs/recent` | Read the last 100 plugin log lines. |
| `godot://materials` | All Material resources under res:// (every Material subclass + .tres). |
| `godot://node/{path*}/children` | Direct children of the node at scene path `path` (name, type, path each). |
| `godot://node/{path*}/groups` | Group names the node at scene path `path` belongs to. |
| `godot://node/{path*}/material_surfaces` | Materials and overrides for each surface of a MeshInstance3D in the active editor. |
| `godot://node/{path*}/properties` | All properties of the node at scene path `path` (e.g. Main/Camera3D). |
| `godot://performance` | Performance singleton snapshot (FPS, memory, draw calls, frame time). |
| `godot://project/info` | Project name, Godot version, paths, and play state. |
| `godot://project/settings` | Common project settings subset (display, physics, rendering). |
| `godot://scene/current` | Current scene path and root node info from the active Godot editor. |
| `godot://scene/hierarchy` | Scene tree hierarchy from the active Godot editor (first 100 nodes). |
| `godot://script/{path*}` | Read GDScript or C# using a path relative to `res://`. |
| `godot://selection/current` | Currently selected nodes in the Godot editor. |
| `godot://sessions` | All connected Godot editor sessions and their metadata. |
| `godot://shader/{path*}` | Read a .gdshader/.gdshaderinc file at the given res:// path. |
| `godot://test/results` | Most recent `test_run` results without re-executing tests. |
| `godot://visual_shader/{path*}` | Read a VisualShader graph at the given res:// path. |

<!-- END generated inventory -->

## Examples

### Inherit a saved scene

`scene_manage(op="inherit", params={"base_path": "res://Door.tscn", "path": "res://LockedDoor.tscn"})`
creates and opens a new scene. Save All first. Saving a scene that instances
the base can leave changes to the base's embedded resources only in memory.
Before closing the editor, save those edits to the owning scene or a separate
copy and verify them on disk.

Any edit in global undo history this session, including Inspector edits to
external resources, blocks inheritance even after undo or Save All. Once
you've preserved your edits, use Save All, then restart the editor.

Choose a new path that no other process is writing. The editor checks for
an existing file before renaming the staged scene. It can replace a file
another process creates between those two steps.

### Place a scene in world space

```python
scene_manage(op="instantiate", params={
    "scene_path": "res://doors/LockedDoor.tscn", "parent_path": "/Level/Doors",
    "name": "EastDoor", "space": "world", "position": {"x": 12, "y": 0, "z": 4},
    "rotation_degrees": {"x": 0, "y": 90, "z": 0}
})
```

Use local placement for objects that move with a parent. Use world placement
when you know the final position and the parent already has a transform.
Check the returned path before editing the instance.

**Batch edits.** `batch_execute` takes plugin command names such as `create_node`
and `set_property` in `commands[].command`. It stops at the first error.
With `undo=true` (default) it tries to reverse recorded actions. Disk writes
can persist even when `rolled_back` is true. If you mistype a grouped operation,
check the validation error message for suggestions.

### Animate a property

Use `animation_create` to create the clip, then `animation_manage` to add a track.
Choose a writable float relative to the player's `root_node`. Use `library/clip`
for a named library.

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

For a resource property, use `add_property_track` with a path such as
`Indicator:material_override:albedo_color`. For a fade, key its `:a` component.
After removing a point from a 2D blend space, check the remaining point indices.
Godot retriangulates automatically only with `auto_triangles` enabled.
[More keyframe recipes from the previous guide](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/animation-recipes.md)

### Switch music during a preview

Use `audio_manage` to create a native `AudioStreamInteractive`. Choose a new
file in an existing directory and use imported audio files from your project.

```json
{
  "op": "interactive_create",
  "params": {
    "path": "res://music/score.tres",
    "clips": [
      {"name": "forest", "stream_path": "res://music/forest.ogg"},
      {"name": "battle", "stream_path": "res://music/battle.ogg"}
    ],
    "initial_clip": "forest"
  }
}
```

Assign the resource with `player_set_stream`, call `play`, then use
`interactive_switch` with the same `player_path` and `clip="battle"`.
The switch queues on the current preview.

### Inspect resources and edit shaders

- Use `material_manage(op="inspect_surfaces")` to find the effective material
  before editing a mesh. Check overrides and whether the resource is shared.
- For `resource_manage(op="physics_shape_generate")` specify `shape_type` even when refreshing an
  existing shape. The default is a box. Use `shape_type="auto"` for a fit
  based on the mesh type and `overwrite=true` to refresh a marked collider.
- For visual shaders, inspect the node catalog for the stage, read the graph,
  apply the edit and read it back. Check port types and connections.

Use `material_manage` for raw shaders. Save the original before editing.
Validation failures leave the destination intact. Writes have no editor undo.
Restore the original to revert a patch or overwrite. Only delete a file
that the call created.

| Op | Purpose |
|----|---------|
| `shader_create(resource_path, code, overwrite=false, shader_type="spatial")` | Validate + atomically write a `.gdshader` or `.gdshaderinc`. |
| `shader_get(path)` | Full source + parsed metadata. Resource form: `godot://shader/{path*}`. |
| `shader_validate(code, kind="shader", shader_type="spatial", base_dir="")` | Check code without changing the destination shader. Temporary files require writable space in `user://` or the supplied `base_dir`. |
| `shader_patch(path, old_text, new_text, replace_all=false)` | Exact-match edit, revalidated before replacement. |

For example, create a shader with one uniform.

```json
{
  "op": "shader_create",
  "params": {
    "resource_path": "res://shaders/pulse.gdshader",
    "code": "shader_type spatial;\nuniform float pulse : hint_range(0.0, 1.0) = 0.5;\n\nvoid fragment() {\n\tALBEDO = vec3(pulse);\n}\n"
  }
}
```

See the archived [shader examples](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/shader-authoring.md) and
[visual graph walkthrough](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/visual-shader-authoring.md).

### Move or remove assets

Check the owners before moving files. Close affected scenes, fix literal
references and use a direct call for each mutation. Read `data.sub_code`
when the editor refuses a change.

- `INVALID_PARAMS` with `MUTATION_TARGET_LIMIT` means the request exceeds
  256 targets. Split it into smaller changes.
- `MUTATION_PATH_REWRITE_*` identifies a reference the editor cannot safely rewrite.
  Inspect `referenced_by` and update the owner first.
- `FILESYSTEM_DISCOVERY_FAILED` means the dependency scan could not finish.
  Resolve the reported scan problem before retrying.
- `DISCOVERY_OWNER_TOO_LARGE` names a script, scene or text resource over
  256 KiB that may refer to a target. It mentions the target's file name or
  UID, holds a U+0130 or U+212A character or a NUL byte, or the target's
  name is not ASCII. Images, sounds and other assets of any size can be
  moved or removed.

### Run the game and diagnose errors

`project_run` saves by default. Check `game_status.status` in its response
or in `editor_state`. The editor can report `is_playing=true` before the
game is ready.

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
Check `game_status.break` for `reason`, `can_debug` and `pre_live`. For [screenshot
availability](testing.md#screenshots), check `game_capture_ready` in `editor_state`.

For [GDScript tests](testing.md), restart the editor
after editing preloaded dependencies.

- Check `diagnostics` after each GDScript write, especially in headless
  sessions. A missing error hint does not guarantee a clean parse.
- Diagnostic hints arrive on the next editor command response. A server-local
  session listing does not consume them. For game errors, check the editor
  log for script details too.
- Poll each editor with `logs_read(source="editor", since_cursor=0)`. Reset to zero
  after an editor restart or plugin reload. Pass `next_cursor` as `since_cursor`
  immediately while `has_more` is true, then save it for the next poll.
  `truncated=true` means earlier entries are no longer available.
- Cursor reads miss Debugger-only errors. For **Errors** rows use `logs_read(source="editor", offset=0)`.
  Add `returned_count` to `offset` until it reaches `total_count` or the page is empty.
- After patching an open script, check `script_editor` for unsaved edits
  and `reloaded` or `reload_reason` for the cached script.

### Test a jump

Once the game is live, call `game_manage` with an action from the project's
Input Map. This example holds jump for six frames, releases it and waits
one frame. Send the sequence directly, outside `batch_execute`.

```json
{
  "op": "input_sequence",
  "params": {
    "steps": [
      {"at_frame": 0, "action": "jump", "pressed": true},
      {"at_frame": 6, "action": "jump", "pressed": false}
    ],
    "settle_frames": 1
  }
}
```

Check `actions_pressed_at_end` and release any actions still held.
Check the player's position with `game_manage`. Use the path from the running scene.

```json
{"op": "get_node_info", "params": {"path": "/Main/Player"}}
```

## C# support

Godot AI can read, write, patch and outline `.cs` files. `script_create` and
`script_patch` report `diagnostics_status="not_checked"`. Use the .NET editor's
**Build** button or `dotnet build` to check compilation. Attaching C# scripts
requires the .NET editor.
