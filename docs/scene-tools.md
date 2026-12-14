# Scenes, nodes and cameras

[Godot AI tool reference](TOOLS.md)

## Grouped tool arguments

Use `op` to choose the operation. Clients can suggest valid names from the tool schema.
For an unknown operation, check `data.suggestions` in the error response.

For example, call `theme_manage` with the following arguments.

```json
{"op": "set_color", "params": {"theme_path": "res://theme.tres",
                               "class_name": "Label", "name": "font_color",
                               "value": "#ff0000"}}
```

For compatibility, the server folds extra top-level operation arguments into
`params` if the client sends them. Keep `op` and `session_id` at the top level.

## Place a saved scene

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

## Editable children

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

## Byte arrays

`node_set_property` accepts a `PackedByteArray` value as a JSON list of whole
numbers from 0 to 255, with at most 65,536 bytes per value. For example,
`value=[0,128,255]` writes three bytes and `value=[]` clears the array.
The same conversion applies to typed containers and resource constructor
properties, including `resource_manage(op="create")`. Strings, booleans,
fractions, nonfinite numbers, and out-of-range bytes are rejected before the
property is assigned. `TileMapLayer.tile_map_data` still requires Godot's
valid binary cell format; this conversion does not generate tile data.

## Camera framing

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

## Screenshots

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

## Look up a Godot class

`api_manage(op="get_class", params={"class_name":"Label"})` returns the first
100 properties declared on the class. Pass `include_inherited=true` to include
base classes. Use `offset` and `limit` to page a section, or `limit=0` for all entries.

Request `properties`, `methods`, `signals`, `enums` or `constants` by name in `sections`.
The `sections="all"` option and `godot://class/{class_name}` resource request
all five sections. Request `inheritors` explicitly to see subclasses.

## Custom tools

Third-party addons register custom tools in-editor (see
[Custom tools](plugin-architecture.md#custom-tools-third-party-addons)). All enabled custom tools are
reachable via `custom_manage`; specs with `promoted = true` additionally
register as first-class MCP tools named `custom_<name>` with the addon's own
schema (capped; overflow stays behind `custom_manage`). The dock's Tools tab
lists registered custom tools with per-tool enable/disable that applies
immediately.
