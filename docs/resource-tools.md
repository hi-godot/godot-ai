# Resources, materials and meshes

[Godot AI tool reference](TOOLS.md)

## Create resources with nested values

`resource_manage(op="create")` accepts `{"__class__": "AtlasTexture", ...}`
in Resource-typed properties and typed Resource arrays or dictionaries.
The 32-level nesting limit includes those typed containers.

Untyped engine collections may not expose enough type information to construct
their nested resources. For example, an inline texture inside
`SpriteFrames.animations[].frames[]` is refused with `WRONG_TYPE` and the
failing property path when Godot would discard it. The operation does not save
or assign the incomplete resource. Construct such collections through Godot's
API. Ordinary dictionaries that retain a literal `__class__` key remain data.

## Build explicit SpriteFrames and atlas TileSets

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

## Patch a saved resource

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

## Inspect a live native resource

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

## Find which material a mesh surface uses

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

## Bake a CSG doorway into a reusable mesh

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

## Place a fence using one mesh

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

## Choose a physics shape

`resource_manage(op="physics_shape_generate")` keeps `shape_type="box"` as its default.
Explicit `shape_type="auto"` chooses box, sphere, capsule or cylinder for the corresponding
BoxMesh, SphereMesh, CapsuleMesh or CylinderMesh; all other meshes use box bounds.
These are bounding fits, including tapered cylinders. Each created item reports its
resolved `shape_type`. Existing scale, ownership and undo rules still apply.

## Refresh generated physics shapes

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
