# Animation and audio

[Godot AI tool reference](TOOLS.md)

Composed motion effects that are not built-in presets — bounce, orbit, sweep,
drift — are documented as keyframe recipes in
[animation-recipes.md](animation-recipes.md), including a custom-tool addon
example for wrapping project-specific recipes.

## Animation tracks on resources

The `add_property_track` and `create_simple` operations on `animation_manage` can animate properties
on assigned resources. For example, `Indicator:material_override:albedo_color`
accepts color keys, and `Indicator:material_override:albedo_color:a` accepts
numeric alpha keys. See the [door indicator recipe](animation-recipes.md#animate-a-door-indicators-material).

## Bézier animation tracks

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

## Audio tracks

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

## Animation libraries

`animation_manage(op="library_add")` attaches an existing AnimationLibrary with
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

## AnimationTree graphs

`animation_manage(op="tree_create")` takes `parent_path` and `player_path` to create an
inactive AnimationTree linked to an existing AnimationPlayer. Choose `root_type="state_machine"`, `"blend_tree"`, `"blend_space_1d"` or
`"blend_space_2d"`.
Use `tree_node_add` with a native AnimationNode class and its editable properties
to build the graph. State-machine children must be AnimationRootNodes.

After creation, each graph operation takes `tree_path` and an optional `graph_path`. An empty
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

## Interactive music

Use `audio_manage(op="interactive_create")` to save a named playlist as a native
`AudioStreamInteractive`. Supply a fresh `path` ending in `.tres`, an ordered
`clips` array such as `[{"name":"forest","stream_path":"res://music/forest.ogg"},{"name":"battle","stream_path":"res://music/battle.ogg"}]`,
and optionally an `initial_clip` name. The parent directory must already exist.
`interactive_get(path)` reads the saved clips and entry from disk. To audition,
assign the resource with `player_set_stream`, call `play`, then call
`interactive_switch(player_path, clip="battle")`. The request queues on the
existing preview playback and reports the previous and requested clips. The
saved score uses Godot's default transition behavior.

## Audio bus layouts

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
