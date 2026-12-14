# Godot AI tool reference

[Named tools](#named-tools) · [Grouped operations](#grouped-operations) · [Read-only resources](#read-only-resources) · [C# support](#c-support) · [Examples and troubleshooting](#examples-and-troubleshooting)

**47 tools** (19 named, 28 grouped) · **205 operations** · **21 resources**

The counts include all built-in groups. You can disable groups or add [custom tools](scene-tools.md#custom-tools).

**Using multiple editors?** Run `session_manage(op="list")`. Pass `session_id` on each call to target one editor. `session_activate` changes the default for everyone sharing the server.

## Named tools

Start with `editor_state` and `scene_get_hierarchy`. Use the scene paths they return, such as `/Main/Camera3D`. A running game has a separate tree, available through `game_manage(op="get_scene_tree")`.

| Tool | What it does |
|---|---|
| `editor_state` | Check the active project, scene, editor readiness and game status. |
| `session_activate` | Select the server’s default editor. |
| `scene_get_hierarchy` | Browse the scene tree with `depth`, `offset` and `limit`. |
| `scene_open`, `scene_save` | Open a scene or save the edited scene. |
| `node_get_properties` | Read editor-visible properties. Use `fields` to request a subset. |
| `node_find`, `node_create`, `node_set_property` | Find or create nodes and change their properties. |
| `script_create`, `script_patch`, `script_attach` | Create or overwrite a script, patch it by anchor or attach it to a node. |
| `animation_create` | Create a clip and, if needed, its player and library. |
| `batch_execute` | Run plugin commands in order and stop at the first error. See rollback limits below. |
| `project_run` | Autosave by default, start playback and check `game_status`. |
| `editor_screenshot` | Capture the 3D viewport, 2D viewport, cinematic camera or running game. |
| `logs_read` | Read `plugin` (default), `editor`, `game` or `all` logs. |
| `test_run` | Run [GDScript test suites](testing.md). Restart the editor after editing preloaded dependencies. |
| `editor_reload_plugin` | Reload Godot AI and wait for it to reconnect. |

**Batch edits.** Use plugin commands such as `create_node` and `set_property` in `commands[].command`. With `undo=true` (default), the plugin attempts to reverse recorded undo actions on failure. Disk writes can persist even when `rolled_back` is true.

**Headless sessions.** Check `diagnostics` after each GDScript write. A parse failure can appear there without triggering `new_errors_since_last_call`. If the game fails to start, check `logs_read(source="editor", include_details=true)`. Boot errors can occur before the game logger starts.

### C# support

Godot AI can read, write, patch and outline `.cs` files. `script_create` and `script_patch` report `diagnostics_status="not_checked"`. Compile with the .NET editor’s **Build** button or `dotnet build` and read the compiler output there. Attaching C# scripts requires a .NET editor. [C# response fields](game-testing.md#c-support)

## Grouped operations

Choose a `*_manage` tool, set `op` and put its [arguments](scene-tools.md#grouped-tool-arguments) in `params`. This example places a saved scene with `scene_manage`.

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

Call `scene_save` to keep the placement. If you specify `session_id`, put it alongside `op`.

| Tool | Ops |
|------|-----|
| `scene_manage` | `create`, `instantiate`, `save_as`, `close`, `get_roots` |
| `node_manage` | `get_children`, `get_groups`, `delete`, `duplicate`, `rename`, `move`, `reparent`, `set_editable_children`, `add_to_group`, `remove_from_group` |
| `script_manage` | `read`, `detach`, `find_symbols` |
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
| `game_manage` | `get_scene_tree`, `get_node_info`, `get_ui_elements`, `suspend`, `resume`, `next_frame`, `debug_status`, `input_key`, `type_text`, `input_mouse`, `input_gamepad`, `input_action`, `input_sequence`, `input_state` |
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

**File changes.** Call `move`, `rename` and `remove` directly through `filesystem_manage`. Editor undo does not cover them. Removal defaults to the OS trash. Discovery does not lock files. Check [partial results](filesystem-tools.md#move-rename-and-remove) before retrying and run `scan` when `scan_required` is true.

## Read-only resources

These URIs use the active editor. Replace `{path*}` with a path that can include slashes. For example, `godot://node/Main/Camera3D/properties` reads `/Main/Camera3D`. Use the matching tool when you need to specify a session.

| Resource URI | Description |
|--------------|-------------|
| `godot://sessions` | All connected editor sessions with metadata |
| `godot://editor/state` | Editor version, project, current scene, readiness, play state |
| `godot://selection/current` | Current editor selection |
| `godot://logs/recent` | Last 100 plugin log lines |
| `godot://scene/current` | Active scene path + project + play state |
| `godot://scene/hierarchy` | Up to 100 nodes, with a depth limit of 10. Use `scene_get_hierarchy` to page or change depth. |
| `godot://node/{path*}/properties` | Editor-visible node properties |
| `godot://node/{path*}/children` | Direct children (name, type, path each) |
| `godot://node/{path*}/groups` | Group memberships for a node |
| `godot://node/{path*}/material_surfaces` | Mesh materials, active sources and overrides |
| `godot://class/{class_name}` | Class properties, methods, signals, enums and constants |
| `godot://script/{path*}` | GDScript or C# source. Omit the `res://` prefix. |
| `godot://project/info` | Active project metadata |
| `godot://project/settings` | Common project settings subset |
| `godot://materials` | Material files indexed under `res://` |
| `godot://visual_shader/{path*}` | VisualShader stages, nodes, parameters, connections and varyings |
| `godot://shader/{path*}` | Shader and shader include source with parsed metadata |
| `godot://input_map` | Project-defined input actions and bindings |
| `godot://performance` | Performance singleton snapshot |
| `godot://test/results` | Most recent `test_run` results |
| `godot://custom-tools` | Custom tools for the active editor |

## Examples and troubleshooting

- **Editor** · [Scene placement](scene-tools.md#place-a-saved-scene) · [Editable children](scene-tools.md#editable-children) · [Camera framing](scene-tools.md#camera-framing) · [Screenshots](screenshot-testing.md) · [Vision routing](vision-routing.md)
- **Playtesting** · [Launch status](game-testing.md#launch-status) · [Game logs](game-testing.md#game-logs) · [Script validation](game-testing.md#script-validation) · [Frame-timed input](game-testing.md#frame-timed-input) · [Typing](game-testing.md#type-text)
- **Files** · [Import settings](filesystem-tools.md#import-settings) · [Moves and recovery](filesystem-tools.md#move-rename-and-remove) · [Error codes](filesystem-tools.md#error-codes) · [Patching resources](resource-tools.md#patch-a-saved-resource)
- **Graphics** · [SpriteFrames and tile atlases](resource-tools.md#build-explicit-spriteframes-and-atlas-tilesets) · [Materials](resource-tools.md#find-which-material-a-mesh-surface-uses) · [Shaders](shader-authoring.md) · [Visual shaders](visual-shader-authoring.md)
- **3D** · [CSG baking](resource-tools.md#bake-a-csg-doorway-into-a-reusable-mesh) · [MultiMesh placement](resource-tools.md#place-a-fence-using-one-mesh) · [Physics shapes](resource-tools.md#choose-a-physics-shape)
- **Animation and audio** · [Recipes](animation-recipes.md) · [Tracks](animation-and-audio.md#animation-tracks-on-resources) · [AnimationTree](animation-and-audio.md#animationtree-graphs) · [Music](animation-and-audio.md#interactive-music) · [Audio buses](animation-and-audio.md#audio-bus-layouts)
