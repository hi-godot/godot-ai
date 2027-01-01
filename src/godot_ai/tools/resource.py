"""MCP tool for resource search, inspection, assignment, and creation.

Absorbs single-verb domains: ``curve``, ``environment``, ``physics_shape``,
and ``texture`` (gradient/noise procedural textures). All Resource-class
operations live here.
"""

from __future__ import annotations

from fastmcp import FastMCP

from godot_ai.handlers import curve as curve_handlers
from godot_ai.handlers import environment as environment_handlers
from godot_ai.handlers import physics_shape as physics_shape_handlers
from godot_ai.handlers import resource as resource_handlers
from godot_ai.handlers import texture as texture_handlers
from godot_ai.tools._meta_tool import register_manage_tool

_DESCRIPTION = """\
Resource (asset) search, inspection, assignment, and creation. Covers
generic Resource subclasses plus specialized authoring (Curve, Environment,
physics shapes, gradient/noise textures).

Ops:
  • search(type="", path="", offset=0, limit=100)
        Search for resources by type or path. Type matching includes
        subclasses. At least one filter required. Paginated.
  • load(path)
        Inspect a .tres / .res — returns type and editor-visible properties.
  • inspect(node_path, property, depth=2)
        Read a live native resource graph without loading or modifying files.
        Depth 0..3; shared references, omission reasons, fixed traversal and
        64 KiB encoded-result limits. Scripted/dynamic properties excluded.
  • mesh_surface_formats(node_path, scene_file="", offset=0, limit=16)
        Read native ArrayMesh primitive types and array channels on one MeshInstance3D.
        Returns at most 32 surfaces per page without extracting geometry.
  • assign(path, property, resource_path)
        Load and assign a resource to a node property. Undoable.
  • get_info(type)
        Introspect a Resource class — properties, parent, abstract flag,
        concrete_subclasses (for abstract bases). Read-only.
  • create(type, properties=None, path="", property="", resource_path="",
            overwrite=False)
        Instantiate a Resource subclass. Either path+property (assign to a
        node, undoable) or resource_path (save to .tres). For specific
        families (Curve, Environment, etc.) prefer the dedicated ops.
        Inline {"__class__": ...} constructors require Resource-typed slots
        or typed Resource collections. Untyped collections that discard a
        nested constructor are refused before saving or assigning.
        PackedByteArray properties accept lists of whole numbers 0..255,
        at most 65,536 bytes per value; [] clears.
  • sprite_frames_create(resource_path, animations, overwrite=False)
        Build saved SpriteFrames with native animations and textures. animations:
        [{"name":"walk","fps":8,"loop_mode":"linear","frames":[
          {"texture_path":"res://sheet.png","region":{"x":0,"y":0,
           "width":16,"height":16},"duration":1}]}]. Omit region for a whole
        texture; otherwise an AtlasTexture is built explicitly. loop_mode is
        none, linear, or pingpong. At most 4096 animations/total frames.
        Unknown fields and invalid regions fail before saving. Persistent,
        not scene-undoable; overwrite replaces the whole resource, retaining UID.
  • sprite_import(path, url="", frames=1, animation="", fps=8, loop=True,
                  sprite_frames_path="", node_path="", overwrite=False)
        Bring a finished sprite or sprite sheet into the project in one call.
        path: the res:// .png to save. url: public https PNG to download (up to
        2 MiB); omit it when the PNG is already at path. The texture is
        imported and ready to use when this returns.
        For an animation pass frames (a single row of equal frames) and/or
        animation (its name, default "default"). That builds SpriteFrames at
        sprite_frames_path (default: path with .tres), or adds the animation to
        an existing one and keeps the others.
        node_path: assign the result to a Sprite2D, AnimatedSprite2D or other
        node with a matching property, with nearest filtering so pixels stay
        sharp. Only that assignment is undoable. overwrite replaces an existing
        PNG or an animation of the same name.
  • set_properties(path, properties)
        Patch an existing non-imported res:// .tres/.res without resetting
        omitted values. Refreshes held references while preserving identity
        and UID. Engine built-in resources only, including nested resources.
        Custom scripts, GDExtension resources and resource cycles are refused.
        Persistent file edit, not scene-undoable.
        Validation/staging failures leave the original unchanged. Windows
        replacement retains a backup; it is not crash-atomic. Failed
        restoration reports recovery_backup and staged_resource paths. A rare
        post-save refresh failure reports disk_committed=true explicitly.
  • multimesh_set_instances(path, instances, mesh_path="", mesh_node_path="", scene_file="")
        Set all placements on a MultiMeshInstance3D in target-local space.
        Each row requires transform and may include color and custom_data
        (four shader floats). Omitted channels default to white and four zeros.
        The submitted and existing placements are limited to 4096 each.
        Reuse the current mesh, load a Mesh from mesh_path, or take the mesh
        of a MeshInstance3D at mesh_node_path. [] clears all placements.
        One scene undo restores the original MultiMesh, including sharing.
        Call directly for frame-budgeted processing outside batch_execute.
  • curve_set_points(points, path="", property="", resource_path="")
        Replace all points on a Curve / Curve2D / Curve3D. Auto-creates
        the curve resource if the slot is empty (curve_created flag).
  • environment_create(path="", preset="default", properties=None,
                        sky=None, resource_path="", overwrite=False)
        Build Environment + Sky chain. Presets: default | clear | sunset
        | night | fog. sky may be bool or a procedural sky dict such as
        {"sky_material": "procedural", "sky_top_color": "#0f172a"}.
        Either assign to a WorldEnvironment node or save .tres.
  • physics_shape_autofit(path, source_path="", shape_type="")
        Size a CollisionShape2D/3D to a nearby visual's bounds. Searches
        direct siblings then parent-siblings (handles nested
        Body→Collision layouts). Ambiguous matches return candidate paths
        in error.data.candidates. Auto-creates the concrete Shape subclass
        if needed. shape_type accepts either the short form ("box",
        "sphere", "capsule", "cylinder" for 3D; "rectangle", "circle",
        "capsule" for 2D) or the matching Godot class name ("BoxShape3D",
        "RectangleShape2D", etc.).
  • physics_shape_generate(paths, shape_type="box", body_type="static",
                           reparent_mesh=False, scene_file="", overwrite=False)
        Generate a physics body sibling (named <Mesh>Collider) with a
        CollisionShape3D for every MeshInstance3D path. Shapes are fitted in
        body-local space; a mesh that already has a collider sibling, a
        duplicate path, or a scene-root mesh is refused before anything is
        written. shape_type: auto | box | sphere | capsule | cylinder | convex |
        trimesh (or the class name for explicit shapes). Opt-in auto selects matching
        primitives for BoxMesh, SphereMesh, CapsuleMesh and CylinderMesh, with
        box bounds for every other mesh. The default remains box. Auto uses
        bounding fits (including tapered cylinders), not exact mesh geometry.
        convex/trimesh derive the shape from the
        mesh's own triangles, with the mesh scale baked into the shape, and are
        limited to 2048 triangles and 6144 vertices per mesh, with bounded mesh types
        (the hull build runs synchronously
        inside one editor-frame item); trimesh needs a static or area body, and
        a non-uniformly scaled parent chain refuses every type except box.
        body_type: static | area | rigid | character. rigid/character always
        wrap the mesh under the generated body (a detached dynamic body would
        fall away from the stationary visual); reparent_mesh=True does the same
        for static/area while preserving the mesh's world transform, and the
        reported mesh_path is then the post-move path.
        overwrite=True refreshes only a marked generated collider's shape and
        collision transform, preserving body/collision identity and user settings.
        Requested body type and wrapping must match; unmarked legacy bodies or
        broken provenance links are refused. Mixed fresh/refresh batches prepare
        all resources before one undo action; stale edits refuse the batch.
        scene_file pins the request to that edited scene. Up to 1024 paths are
        processed in bounded work across editor frames; inside batch_execute
        at most 16. The bulk write is one undo action.
        Returns: {created: [{mesh_path, body_path, shape_path, shape_type,
                  body_type, operation: "create"|"refresh"}], undoable: true}.
  • gradient_texture_create(stops, width=256, height=1, fill="linear",
                              path="", property="", resource_path="",
                              overwrite=False)
        Build GradientTexture2D from color stops. fill: linear | radial | square.
  • noise_texture_create(noise_type="simplex_smooth", width=512, height=512,
                          frequency=0.01, seed=0, fractal_octaves=0,
                          path="", property="", resource_path="",
                          overwrite=False)
        Build NoiseTexture2D wrapping FastNoiseLite. Noise types: simplex |
        simplex_smooth | perlin | cellular | value | value_cubic.
"""


def register_resource_tools(mcp: FastMCP) -> None:
    register_manage_tool(
        mcp,
        tool_name="resource_manage",
        description=_DESCRIPTION,
        ops={
            "search": resource_handlers.resource_search,
            "load": resource_handlers.resource_load,
            "inspect": resource_handlers.resource_inspect,
            "mesh_surface_formats": resource_handlers.mesh_surface_formats,
            "assign": resource_handlers.resource_assign,
            "get_info": resource_handlers.resource_get_info,
            "create": resource_handlers.resource_create,
            "set_properties": resource_handlers.resource_set_properties,
            "sprite_frames_create": resource_handlers.sprite_frames_create,
            "sprite_import": resource_handlers.sprite_import,
            "multimesh_set_instances": resource_handlers.multimesh_set_instances,
            "curve_set_points": curve_handlers.curve_set_points,
            "environment_create": environment_handlers.environment_create,
            "physics_shape_autofit": physics_shape_handlers.physics_shape_autofit,
            "physics_shape_generate": physics_shape_handlers.physics_shape_generate,
            "gradient_texture_create": texture_handlers.gradient_texture_create,
            "noise_texture_create": texture_handlers.noise_texture_create,
        },
        read_resource_forms={
            ## search/load/get_info take per-call queries or paths; no aggregate
            ## resource fits the URI shape.
            "search": None,
            "load": None,
            "inspect": None,
            "mesh_surface_formats": None,
            "get_info": None,
        },
    )
