@tool
extends McpTestSuite

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")

const ResourceHandler := preload("res://addons/godot_ai/handlers/resource_handler.gd")

## Tests for ResourceHandler — resource search, load, and assign.

var _handler: ResourceHandler
var _undo_redo: EditorUndoRedoManager


func suite_name() -> String:
	return "resource"


func suite_setup(ctx: Dictionary) -> void:
	_undo_redo = ctx.get("undo_redo")
	_handler = ResourceHandler.new(_undo_redo)


func test_mesh_surface_formats_pages_native_channels() -> void:
	var mesh := ArrayMesh.new()
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	var points := PackedVector3Array()
	points.resize(65536)
	arrays[Mesh.ARRAY_VERTEX] = points
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_POINTS, arrays)
	arrays[Mesh.ARRAY_VERTEX] = PackedVector3Array([Vector3.ZERO, Vector3.RIGHT, Vector3.UP])
	arrays[Mesh.ARRAY_TEX_UV2] = PackedVector2Array([Vector2.ZERO, Vector2.RIGHT, Vector2.UP])
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var instance := MeshInstance3D.new()
	instance.name = "SurfaceFormatsProbe"
	instance.mesh = mesh
	var root := EditorInterface.get_edited_scene_root()
	root.add_child(instance)
	var params := {"node_path": McpScenePath.from_node(instance, root), "limit": 1.0}
	var first := _handler.mesh_surface_formats(params)
	assert_has_key(first, "data")
	assert_eq(first.data.surface_count, 2)
	assert_eq(first.data.next_offset, 1)
	assert_eq(first.data.surfaces.size(), 1)
	assert_eq(first.data.surfaces[0].primitive, Mesh.PRIMITIVE_POINTS)
	assert_eq(first.data.surfaces[0].channels, ["vertex"])
	params.offset = 1
	var second := _handler.mesh_surface_formats(params)
	assert_eq(second.data.next_offset, null)
	assert_eq(second.data.surfaces[0].index, 1)
	assert_eq(second.data.surfaces[0].format, mesh.surface_get_format(1))
	assert_eq(second.data.surfaces[0].channels, ["vertex", "uv2"])
	params.offset = 100
	assert_eq(_handler.mesh_surface_formats(params).data.surfaces, [])
	instance.mesh = BoxMesh.new()
	assert_is_error(_handler.mesh_surface_formats(params), ErrorCodes.WRONG_TYPE)
	instance.free()


func test_mesh_surface_formats_refuses_invalid_page_and_scene() -> void:
	var params := {"node_path": "/Main/World/Ground"}
	for limit in [0, 33, -1]:
		params.limit = limit
		assert_is_error(_handler.mesh_surface_formats(params), ErrorCodes.VALUE_OUT_OF_RANGE)
	params.limit = 2.5
	assert_is_error(_handler.mesh_surface_formats(params), ErrorCodes.WRONG_TYPE)
	params.limit = 32
	params.scene_file = "res://other_scene.tscn"
	assert_is_error(_handler.mesh_surface_formats(params), ErrorCodes.EDITED_SCENE_MISMATCH)


func test_mesh_surface_formats_refuses_nodes_outside_the_edited_scene() -> void:
	## #1319: the node lookup falls back to get_node_or_null, which accepts
	## `/root/...` and `..`, so editor-internal meshes outside the scene could
	## be read. Like material_inspect_surfaces, refuse them as NODE_NOT_FOUND.
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		skip("No scene open")
		return
	var mesh := ArrayMesh.new()
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = PackedVector3Array([Vector3.ZERO, Vector3.RIGHT, Vector3.UP])
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var outside := track(MeshInstance3D.new()) as MeshInstance3D
	outside.name = "_McpSurfaceFormatsOutside"
	outside.mesh = mesh
	root.get_tree().root.add_child(outside)
	var outside_path := String(outside.get_path())
	for path in [outside_path, String(root.get_path_to(outside))]:
		assert_eq(root.get_node_or_null(path), outside, "Outside path resolves in the live tree: %s" % path)
		var result := _handler.mesh_surface_formats({"node_path": path})
		assert_is_error(result, ErrorCodes.NODE_NOT_FOUND)
		assert_false(result.has("data"), "no surface formats may come back for %s" % path)


# ----- search_resources -----

func test_search_resources_missing_filters() -> void:
	var result := _handler.search_resources({})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)


func test_search_resources_by_path() -> void:
	var result := _handler.search_resources({"path": "main"})
	assert_has_key(result, "data")
	assert_has_key(result.data, "resources")
	assert_has_key(result.data, "count")
	## Should find at least main.tscn
	assert_gt(result.data.count, 0, "Should find at least one resource matching 'main'")


func test_search_resources_by_type() -> void:
	var result := _handler.search_resources({"type": "PackedScene"})
	assert_has_key(result, "data")
	assert_gt(result.data.count, 0, "Should find at least one PackedScene")
	for res: Dictionary in result.data.resources:
		assert_eq(res.type, "PackedScene")


# ----- load_resource -----

func test_load_resource_missing_path() -> void:
	var result := _handler.load_resource({})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)


func test_load_resource_invalid_prefix() -> void:
	var result := _handler.load_resource({"path": "/tmp/bad.tres"})
	assert_is_error(result)


func test_load_resource_not_found() -> void:
	var result := _handler.load_resource({"path": "res://nonexistent.tres"})
	assert_is_error(result, ErrorCodes.RESOURCE_NOT_FOUND)


func test_load_resource_scene() -> void:
	var result := _handler.load_resource({"path": "res://main.tscn"})
	assert_has_key(result, "data")
	assert_eq(result.data.type, "PackedScene")
	assert_has_key(result.data, "properties")
	assert_has_key(result.data, "property_count")


# ----- assign_resource -----

func test_assign_resource_missing_path() -> void:
	var result := _handler.assign_resource({"property": "mesh", "resource_path": "res://foo.tres"})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)


func test_assign_resource_missing_property() -> void:
	var result := _handler.assign_resource({"path": "/Main/Camera3D", "resource_path": "res://foo.tres"})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)


func test_assign_resource_missing_resource_path() -> void:
	var result := _handler.assign_resource({"path": "/Main/Camera3D", "property": "mesh"})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)


func test_assign_resource_node_not_found() -> void:
	var result := _handler.assign_resource({
		"path": "/Main/DoesNotExist",
		"property": "mesh",
		"resource_path": "res://main.tscn",
	})
	assert_is_error(result, ErrorCodes.NODE_NOT_FOUND)


func test_assign_resource_property_not_found() -> void:
	var result := _handler.assign_resource({
		"path": "/Main/Camera3D",
		"property": "nonexistent_property_xyz",
		"resource_path": "res://main.tscn",
	})
	assert_is_error(result)
	# Issue #47: surface available property names + suggestions so the agent
	# doesn't need a round-trip to discover valid names.
	var msg: String = result.error.get("message", "")
	assert_contains(msg, "available:", "Error must list available property names")


# ----- _property_errors helper (issue #47) -----

func test_property_errors_suggests_top_radius_for_radius_on_cylinder_mesh() -> void:
	## Repro from issue #47: agent sends {"radius": 0.5} on a CylinderMesh.
	## Godot's property is split into `top_radius` and `bottom_radius`; the
	## error must surface both as suggestions.
	var mesh := CylinderMesh.new()
	var msg := McpPropertyErrors.build_message(mesh, "radius")
	assert_contains(msg, "top_radius", "Did-you-mean should surface top_radius")
	assert_contains(msg, "bottom_radius", "Did-you-mean should surface bottom_radius")
	assert_contains(msg, "Did you mean", "Message must mark suggestions explicitly")
	assert_contains(msg, "available:", "Message must list available properties")


func test_property_errors_no_suggestions_for_totally_unknown_name() -> void:
	## No close match means no "did you mean" segment — but the available-list
	## tail still gives the agent enough to pick the right property.
	var mesh := CylinderMesh.new()
	var msg := McpPropertyErrors.build_message(mesh, "asdfqwerty")
	assert_contains(msg, "asdfqwerty", "Bad name must appear verbatim")
	assert_contains(msg, "available:", "Available-list tail must appear")


func test_property_errors_includes_engine_class_label() -> void:
	var mesh := CylinderMesh.new()
	var msg := McpPropertyErrors.build_message(mesh, "radius")
	assert_contains(msg, "CylinderMesh", "Error must identify the target class")


func test_assign_resource_resource_not_found() -> void:
	var result := _handler.assign_resource({
		"path": "/Main/Camera3D",
		"property": "environment",
		"resource_path": "res://nonexistent.tres",
	})
	assert_is_error(result, ErrorCodes.RESOURCE_NOT_FOUND)


# ----- create_resource -----

func _add_mesh_instance(node_name: String = "TestMesh") -> Node:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		return null
	var mi := MeshInstance3D.new()
	mi.name = node_name
	scene_root.add_child(mi)
	mi.set_owner(scene_root)
	return mi


func _remove_node(node: Node) -> void:
	if node == null:
		return
	if node.get_parent() != null:
		node.get_parent().remove_child(node)
	node.queue_free()


func test_create_resource_missing_type() -> void:
	var result := _handler.create_resource({"path": "/Main/Foo", "property": "mesh"})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)
	assert_contains(result.error.message, "type")


func test_create_resource_no_home_errors() -> void:
	var result := _handler.create_resource({"type": "BoxMesh"})
	assert_is_error(result)
	assert_contains(result.error.message, "path")


func test_create_resource_both_homes_errors() -> void:
	var result := _handler.create_resource({
		"type": "BoxMesh",
		"path": "/Main/Foo",
		"property": "mesh",
		"resource_path": "res://foo.tres",
	})
	assert_is_error(result)
	assert_contains(result.error.message, "not both")


func test_create_resource_unknown_class() -> void:
	var result := _handler.create_resource({
		"type": "NotARealClass",
		"path": "/Main/Foo",
		"property": "mesh",
	})
	assert_is_error(result)
	assert_contains(result.error.message, "Unknown")
	# Steer agents to the one cheap recovery for a just-created class_name
	# instead of a full plugin reload (#614).
	assert_contains(result.error.message, "filesystem_manage(op=\"scan\")")


func test_create_resource_node_class_redirects_to_create_node() -> void:
	var result := _handler.create_resource({
		"type": "Node3D",
		"path": "/Main/Foo",
		"property": "mesh",
	})
	assert_is_error(result)
	assert_contains(result.error.message, "node_create")


func test_create_resource_non_resource_class() -> void:
	# RefCounted is neither Node nor Resource — should error.
	var result := _handler.create_resource({
		"type": "RefCounted",
		"path": "/Main/Foo",
		"property": "mesh",
	})
	assert_is_error(result)
	assert_contains(result.error.message, "not a Resource")


func test_create_resource_abstract_class() -> void:
	# Shape3D is the abstract base of BoxShape3D/SphereShape3D/etc., and
	# ClassDB.can_instantiate("Shape3D") returns false.
	var result := _handler.create_resource({
		"type": "Shape3D",
		"path": "/Main/Foo",
		"property": "mesh",
	})
	assert_is_error(result)
	assert_contains(result.error.message, "abstract")


func test_create_resource_assigns_box_mesh_typed() -> void:
	var mi := _add_mesh_instance("TestBoxMesh")
	if mi == null:
		skip("No scene root — is a scene open?")
		return
	var result := _handler.create_resource({
		"type": "BoxMesh",
		"path": "/%s/TestBoxMesh" % mi.get_parent().name,
		"property": "mesh",
		"properties": {"size": {"x": 2, "y": 3, "z": 4}},
	})
	assert_has_key(result, "data")
	assert_eq(result.data.resource_class, "BoxMesh")
	assert_true(result.data.undoable)
	# Assert on the stored Variant, not just the response — per CLAUDE.md
	# "assert on stored Variant, not counts".
	assert_true(mi.mesh is BoxMesh, "mesh should be a BoxMesh instance")
	assert_true(mi.mesh.size is Vector3, "size should be coerced to Vector3")
	assert_eq(mi.mesh.size.x, 2.0)
	assert_eq(mi.mesh.size.y, 3.0)
	assert_eq(mi.mesh.size.z, 4.0)
	_remove_node(mi)


func test_create_resource_undo_restores_previous_value() -> void:
	var mi := _add_mesh_instance("TestUndo")
	if mi == null:
		skip("No scene root — is a scene open?")
		return
	var old_mesh: Mesh = mi.mesh  # likely null
	var result := _handler.create_resource({
		"type": "SphereMesh",
		"path": "/%s/TestUndo" % mi.get_parent().name,
		"property": "mesh",
	})
	assert_has_key(result, "data")
	assert_true(mi.mesh is SphereMesh)
	assert_true(editor_undo(_undo_redo), "undo should succeed")
	assert_eq(mi.mesh, old_mesh, "Undo should restore the previous mesh value")
	assert_true(editor_redo(_undo_redo), "redo should succeed")
	assert_true(mi.mesh is SphereMesh, "Redo should re-apply the SphereMesh")
	_remove_node(mi)


func test_create_resource_property_not_on_node() -> void:
	var mi := _add_mesh_instance("TestBadProp")
	if mi == null:
		skip("No scene root — is a scene open?")
		return
	var result := _handler.create_resource({
		"type": "BoxMesh",
		"path": "/%s/TestBadProp" % mi.get_parent().name,
		"property": "not_a_real_property",
	})
	assert_is_error(result)
	_remove_node(mi)


func test_create_resource_unknown_property_in_properties_dict() -> void:
	var mi := _add_mesh_instance("TestBadPropKey")
	if mi == null:
		skip("No scene root — is a scene open?")
		return
	var result := _handler.create_resource({
		"type": "BoxMesh",
		"path": "/%s/TestBadPropKey" % mi.get_parent().name,
		"property": "mesh",
		"properties": {"not_a_real_field": 42},
	})
	assert_is_error(result, ErrorCodes.PROPERTY_NOT_ON_CLASS)
	# Error should enrich with valid_properties so the caller can recover without a round-trip.
	assert_has_key(result.error, "data")
	assert_has_key(result.error.data, "valid_properties")
	var valid: Array = result.error.data.valid_properties
	assert_contains(valid, "size", "BoxMesh's real 'size' property should appear in valid_properties")
	# The error message must point at a LITERALLY-CALLABLE discovery verb: the MCP
	# manage tool takes only op/params/session_id, so per-op args nest in params=.
	# A flat type= kwarg is non-callable (-> MISSING_REQUIRED_PARAM).
	assert_contains(result.error.message, "resource_manage(op=\"get_info\", params={\"type\":")
	assert_false(result.error.message.contains("get_info\", type="),
		"hint must not use the non-callable flat type= kwarg")
	_remove_node(mi)


# ----- get_resource_info -----

func test_get_resource_info_missing_type() -> void:
	var result := _handler.get_resource_info({})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)


func test_get_resource_info_unknown_type() -> void:
	var result := _handler.get_resource_info({"type": "DefinitelyNotAClass_xyz"})
	assert_is_error(result, ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_contains(result.error.message, "Unknown resource type")
	assert_contains(result.error.message, "filesystem_manage(op=\"scan\")")


func test_get_resource_info_non_resource_type() -> void:
	# RefCounted is not a Resource — the error should redirect cleanly.
	var result := _handler.get_resource_info({"type": "RefCounted"})
	assert_is_error(result)
	assert_contains(result.error.message, "not a Resource")


func test_get_resource_info_node_type_redirects() -> void:
	var result := _handler.get_resource_info({"type": "Node3D"})
	assert_is_error(result)
	assert_contains(result.error.message, "node_")


func test_get_resource_info_concrete_type_box_mesh() -> void:
	var result := _handler.get_resource_info({"type": "BoxMesh"})
	assert_has_key(result, "data")
	assert_eq(result.data.type, "BoxMesh")
	assert_true(result.data.can_instantiate, "BoxMesh should be instantiable")
	assert_false(result.data.is_abstract)
	assert_gt(result.data.property_count, 0)
	var prop_names: Array = []
	var size_prop: Dictionary = {}
	for p in result.data.properties:
		prop_names.append(p.name)
		if p.name == "size":
			size_prop = p
	assert_contains(prop_names, "size", "BoxMesh.size must appear in properties")
	assert_has_key(size_prop, "default")
	assert_eq(size_prop.default.x, 1.0)
	assert_eq(size_prop.default.y, 1.0)
	assert_eq(size_prop.default.z, 1.0)


func test_get_resource_info_concrete_type_cylinder_mesh() -> void:
	# The exact friction from the Night Market log: CylinderMesh uses
	# top_radius/bottom_radius, not `radius`. Tool must surface these.
	var result := _handler.get_resource_info({"type": "CylinderMesh"})
	assert_has_key(result, "data")
	var prop_names: Array = []
	for p in result.data.properties:
		prop_names.append(p.name)
	assert_contains(prop_names, "top_radius")
	assert_contains(prop_names, "bottom_radius")
	assert_contains(prop_names, "height")


func test_get_resource_info_abstract_type_shape3d() -> void:
	var result := _handler.get_resource_info({"type": "Shape3D"})
	assert_has_key(result, "data")
	assert_true(result.data.is_abstract, "Shape3D is abstract")
	assert_false(result.data.can_instantiate)
	assert_has_key(result.data, "concrete_subclasses")
	var subs: Array = result.data.concrete_subclasses
	assert_contains(subs, "BoxShape3D")
	assert_contains(subs, "SphereShape3D")


func test_get_resource_info_properties_sorted() -> void:
	var result := _handler.get_resource_info({"type": "BoxMesh"})
	assert_has_key(result, "data")
	var names: Array = []
	for p in result.data.properties:
		names.append(p.name)
	var sorted_names := names.duplicate()
	sorted_names.sort()
	assert_eq(names, sorted_names, "properties should be sorted alphabetically by name")


func test_get_resource_info_includes_hint_string() -> void:
	var result := _handler.get_resource_info({"type": "BaseMaterial3D"})
	assert_has_key(result, "data")
	var shading_mode: Dictionary = {}
	for prop in result.data.properties:
		if prop.name == "shading_mode":
			shading_mode = prop
			break
	assert_false(shading_mode.is_empty(), "shading_mode property should be present")
	assert_contains(shading_mode.hint_string, "Unshaded")


# ----- get_resource_info for project class_name Resources -----

func test_get_resource_info_custom_class_name_lists_script_and_inherited_props() -> void:
	# Consistency: resource_create can make custom class_name Resources, so
	# get_info must answer for them too — surfacing both the script's exported
	# properties and the inherited native (Resource) properties.
	var result := _handler.get_resource_info({"type": "MyTestResource"})
	assert_has_key(result, "data")
	assert_eq(result.data.type, "MyTestResource")
	assert_eq(result.data.parent_class, "Resource", "native base resolved via get_instance_base_type")
	assert_true(result.data.can_instantiate, "@tool custom Resource is instantiable")
	var prop_names: Array = []
	for p in result.data.properties:
		prop_names.append(p.name)
	assert_contains(prop_names, "label", "script export 'label' must be listed")
	assert_contains(prop_names, "sub", "script export 'sub' must be listed")
	assert_contains(prop_names, "resource_name", "inherited Resource property must be listed")


func test_get_resource_info_custom_class_is_side_effect_free() -> void:
	# A read-only introspection tool must NOT run _init(): resolve metadata from
	# the script + its native base, never scr.new().
	MyTestResource.init_count = 0
	var result := _handler.get_resource_info({"type": "MyTestResource"})
	assert_has_key(result, "data")
	assert_eq(MyTestResource.init_count, 0, "get_info must not construct the resource")


func test_get_resource_info_custom_class_non_resource_is_wrong_type() -> void:
	# A class_name whose native base is not a Resource (here @tool extends Node)
	# must be rejected as WRONG_TYPE — and, like the create path, without
	# constructing it (no orphan).
	McpToolNodeFixture.init_count = 0
	var result := _handler.get_resource_info({"type": "McpToolNodeFixture"})
	assert_is_error(result, ErrorCodes.WRONG_TYPE)
	assert_contains(result.error.message, "not a Resource type",
		"custom get_info Node-base rejection must name the type mismatch, not just the code")
	assert_eq(McpToolNodeFixture.init_count, 0,
		"non-Resource class must be rejected before construction")


func test_property_error_on_custom_resource_points_at_working_get_info() -> void:
	# Closes the loop: a bad property on a custom Resource must name the script
	# class (not the native base) and point at the real MCP discovery verb, which
	# now answers for custom class_name Resources.
	var res := MyTestResource.new()
	var err: Variant = ResourceHandler._apply_resource_properties(res, {"no_such_prop": 1})
	assert_true(err is Dictionary, "expected an error dict; got: %s" % str(err))
	if err is Dictionary:
		assert_contains(err.error.message, "MyTestResource",
			"hint should name the script class, not the native base 'Resource'")
		assert_contains(err.error.message, "resource_manage(op=\"get_info\", params={\"type\": \"MyTestResource\"})",
			"hint must be a literally-callable resource_manage(op, params={...}) form")


func test_get_resource_info_custom_props_have_uniform_default_key() -> void:
	# F3: every property entry (native inherited AND script export) must carry a
	# "default" key, so a consumer using prop["default"] (learned from a native
	# type) doesn't KeyError on the script-defined exports. Script exports carry
	# an explicit null — the resource is never constructed to read a real default.
	var result := _handler.get_resource_info({"type": "MyTestResource"})
	assert_has_key(result, "data")
	for p in result.data.properties:
		assert_has_key(p, "default", "property '%s' must carry a default key" % str(p.get("name", "?")))
	for p in result.data.properties:
		if p.name == "label":
			assert_eq(p.default, null, "script export default is null (resource is never constructed)")


func test_get_resource_info_non_tool_custom_class_not_mislabeled_abstract() -> void:
	# F4: a non-@tool concrete custom Resource is NOT abstract — it just isn't
	# instantiable in the editor. is_abstract must reflect real abstractness
	# (scr.is_abstract()), not editor-instantiability.
	var nontool := load("res://tests/mcp_non_tool_resource_fixture.gd") as Script
	assert_false(nontool.can_instantiate(),
		"fixture precondition: non-@tool script is non-instantiable in editor context")
	var result := _handler.get_resource_info({"type": "McpNonToolResource"})
	assert_has_key(result, "data")
	assert_false(result.data.is_abstract,
		"a concrete non-@tool Resource must not be reported abstract")
	assert_false(result.data.can_instantiate,
		"editor-instantiability is reported separately and is false here")


func test_get_resource_info_custom_class_reports_immediate_script_parent() -> void:
	# F5: parent_class must be the immediate SCRIPT parent for a multi-level custom
	# hierarchy (McpDerivedResource -> MyTestResource -> Resource), not the
	# collapsed native base. Inherited script exports must still surface.
	var result := _handler.get_resource_info({"type": "McpDerivedResource"})
	assert_has_key(result, "data")
	assert_eq(result.data.parent_class, "MyTestResource",
		"immediate script parent, not the native base")
	var names: Array = []
	for p in result.data.properties:
		names.append(p.name)
	assert_contains(names, "extra", "own script export must be listed")
	assert_contains(names, "label", "inherited script export (from MyTestResource) must be listed")


func test_script_base_type_or_error_reports_compile_failure_not_wrong_type() -> void:
	# F2: a registered class_name whose script fails to compile resolves to an
	# EMPTY base type; report a compile/load failure (INTERNAL_ERROR), not a
	# misleading WRONG_TYPE "(extends )". An empty GDScript reproduces the empty
	# base type (is Script, base == "") WITHOUT pushing a parse error that the
	# harness would flag as a test abort — and avoids a committed broken fixture
	# that would trip the parse gate.
	var empty := GDScript.new()
	# Dynamic dispatch on the loaded script (a Variant) — the typed const can't
	# call() directly, and this keeps the not-yet-existing helper from
	# static-parse-erroring the suite in the RED state.
	var rh: Variant = load("res://addons/godot_ai/handlers/resource_handler.gd")
	var result: Variant = rh.call("_script_base_type_or_error", empty, "McpEmptyProbe", "res://empty_probe.gd")
	assert_is_error(result, ErrorCodes.INTERNAL_ERROR)
	if result is Dictionary:
		assert_contains(result.error.message, "compile",
			"empty base type must be reported as a compile/parse failure")


func test_create_resource_saves_to_disk() -> void:
	var out_path := "res://test_tmp_box.tres"
	# Clean up any prior test artifact.
	if FileAccess.file_exists(out_path):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(out_path))
	var result := _handler.create_resource({
		"type": "BoxShape3D",
		"resource_path": out_path,
		"properties": {"size": {"x": 1, "y": 2, "z": 3}},
	})
	assert_has_key(result, "data")
	assert_eq(result.data.resource_class, "BoxShape3D")
	assert_false(result.data.undoable)
	assert_true(FileAccess.file_exists(out_path), "File should exist at %s" % out_path)
	# Cleanup hint lists the freshly-written .tres (issue #82).
	assert_has_key(result.data, "cleanup")
	assert_eq(result.data.cleanup.rm, [out_path])
	# Round-trip through ResourceLoader to verify the saved .tres is valid.
	var loaded := ResourceLoader.load(out_path)
	assert_true(loaded is BoxShape3D)
	assert_true(loaded.size is Vector3)
	assert_eq(loaded.size.x, 1.0)
	# #737: a freshly-created resource must carry a uid, matching what
	# Godot's own "New Resource" editor flow would have embedded.
	assert_true(ResourceLoader.get_resource_uid(out_path) != ResourceUID.INVALID_ID,
		"freshly created resource must carry a uid")
	# Clean up.
	DirAccess.remove_absolute(ProjectSettings.globalize_path(out_path))


func test_create_resource_save_refuses_overwrite_without_flag() -> void:
	var out_path := "res://test_tmp_overwrite.tres"
	if FileAccess.file_exists(out_path):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(out_path))
	var first := _handler.create_resource({
		"type": "BoxShape3D",
		"resource_path": out_path,
	})
	assert_has_key(first, "data")
	var original_uid := ResourceLoader.get_resource_uid(out_path)
	assert_true(original_uid != ResourceUID.INVALID_ID, "precondition: fresh resource must have a uid")
	var second := _handler.create_resource({
		"type": "BoxShape3D",
		"resource_path": out_path,
	})
	assert_is_error(second)
	assert_contains(second.error.message, "overwrite")
	var third := _handler.create_resource({
		"type": "BoxShape3D",
		"resource_path": out_path,
		"overwrite": true,
	})
	assert_has_key(third, "data")
	assert_true(third.data.overwritten)
	# Overwrite must not emit a cleanup hint — the caller already had the file.
	assert_false(third.data.has("cleanup"), "Overwrite must not emit a cleanup hint")
	# #737: overwriting an existing resource must keep its original uid, not
	# silently drop it (a bare ResourceSaver.save() resave used to strip it).
	assert_eq(ResourceLoader.get_resource_uid(out_path), original_uid,
		"overwrite must preserve the resource's original uid")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(out_path))


func test_create_resource_undo_survives_interleaving() -> void:
	# Per CLAUDE.md "Auto-generated indices: look up at undo time" — ensure
	# undo of a resource_create survives an unrelated mutation in between.
	var mi := _add_mesh_instance("TestInterleave")
	if mi == null:
		skip("No scene root — is a scene open?")
		return
	var result := _handler.create_resource({
		"type": "BoxMesh",
		"path": "/%s/TestInterleave" % mi.get_parent().name,
		"property": "mesh",
	})
	assert_has_key(result, "data")
	var assigned_mesh = mi.mesh
	assert_true(assigned_mesh is BoxMesh)
	# Interleave: rename the node through a separate undo action.
	_undo_redo.create_action("MCP: interleaved rename")
	_undo_redo.add_do_property(mi, "name", "Renamed")
	_undo_redo.add_undo_property(mi, "name", "TestInterleave")
	_undo_redo.commit_action()
	# Undo the interleaved action first, then the original — mesh should
	# still revert cleanly.
	assert_true(editor_undo(_undo_redo), "undo rename should succeed")
	assert_true(editor_undo(_undo_redo), "undo mesh assign should succeed")
	assert_true(mi.mesh == null or not (mi.mesh is BoxMesh), "Undo should have removed the BoxMesh")
	_remove_node(mi)


# ----- regression: count-dependent resource properties -----

func test_create_resource_dynamic_stream_properties_persist() -> void:
	var output := "res://tests/_mcp_dynamic_streams_1173.tres"
	assert_false(FileAccess.file_exists(output), "output fixture must not exist")
	var result := _handler.create_resource({
		"type": "AudioStreamRandomizer",
		"resource_path": output,
		"properties": {
			"streams_count": 2,
			"stream_0/stream": {"__class__": "AudioStreamWAV", "mix_rate": 22050},
			"stream_0/weight": 0.25,
			"stream_1/stream": {"__class__": "AudioStreamWAV", "mix_rate": 11025},
			"stream_1/weight": 0.75,
		},
	})
	assert_has_key(result, "data", "count-dependent properties should apply: %s" % result)
	if not result.has("data"):
		return
	var saved := ResourceLoader.load(output, "", ResourceLoader.CACHE_MODE_IGNORE) as AudioStreamRandomizer
	assert_true(saved is AudioStreamRandomizer, "saved resource must reload as AudioStreamRandomizer")
	if saved != null:
		assert_eq(saved.streams_count, 2)
		assert_true(saved.get_stream(0) is AudioStreamWAV, "first stream must be a real resource")
		assert_true(saved.get_stream(1) is AudioStreamWAV, "second stream must be a real resource")
		if saved.get_stream(0) is AudioStreamWAV:
			assert_eq(saved.get_stream(0).mix_rate, 22050)
		if saved.get_stream(1) is AudioStreamWAV:
			assert_eq(saved.get_stream(1).mix_rate, 11025)
		assert_eq(saved.get_stream_probability_weight(0), 0.25)
		assert_eq(saved.get_stream_probability_weight(1), 0.75)
	DirAccess.remove_absolute(output)


func test_create_resource_dynamic_invalid_stream_does_not_write() -> void:
	var output := "res://tests/_mcp_dynamic_invalid_stream_1173.tres"
	assert_false(FileAccess.file_exists(output), "output fixture must not exist")
	var result := _handler.create_resource({
		"type": "AudioStreamRandomizer",
		"resource_path": output,
		"properties": {
			"streams_count": 1,
			"stream_0/weight": 0.25,
			"stream_1/weight": 0.75,
		},
	})
	assert_is_error(result, ErrorCodes.PROPERTY_NOT_ON_CLASS)
	assert_contains(result.error.message, "stream_1/weight")
	assert_false(FileAccess.file_exists(output), "invalid dynamic property must not create output")


func test_apply_resource_properties_dynamic_removed_stream_is_rejected() -> void:
	var stream := AudioStreamRandomizer.new()
	stream.streams_count = 1
	var result: Variant = ResourceHandler._apply_resource_properties(stream, {
		"streams_count": 0,
		"stream_0/weight": 0.25,
	})
	assert_true(result is Dictionary, "removed requested property must be rejected")
	if not result is Dictionary:
		return
	assert_is_error(result, ErrorCodes.PROPERTY_NOT_ON_CLASS)
	assert_contains(result.error.message, "stream_0/weight")
	assert_eq(stream.streams_count, 0)


# ----- regression: overwrites refresh resources already held by scene nodes -----

func test_resource_overwrite_refreshes_live_cache() -> void:
	var path := "res://tests/_mcp_overwrite_cache_1172.tres"
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	var created := _handler.create_resource({
		"type": "Environment", "resource_path": path,
		"properties": {"background_mode": 1, "background_color": "#ff0000", "background_energy_multiplier": 3.0},
	})
	assert_has_key(created, "data", str(created))
	if not created.has("data"):
		return
	var held := ResourceLoader.load(path) as Environment
	assert_true(held != null, "created Environment should load")
	if held == null:
		DirAccess.remove_absolute(path)
		return
	assert_true(held.has_method("copy_from_resource"), "supported engine exposes native resource replacement")
	var world := WorldEnvironment.new()
	world.environment = held
	var uid := ResourceLoader.get_resource_uid(path)
	var replaced := _handler.create_resource({
		"type": "Environment", "resource_path": path, "overwrite": true,
		"properties": {"background_mode": 1, "background_color": "#00ff00"},
	})
	assert_has_key(replaced, "data", str(replaced))
	assert_eq(world.environment.background_color, Color.GREEN, "already assigned references must see replacement values")
	assert_eq(world.environment.background_energy_multiplier, 1.0, "omitted properties must reset to replacement defaults")
	assert_true(world.environment == held, "scene nodes must retain their resource instance")
	var cached := ResourceLoader.load(path) as Environment
	assert_true(cached == held, "refresh should preserve the cached instance")
	assert_eq(cached.resource_path, path, "refresh must preserve the cached path")
	var disk := ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE) as Environment
	assert_true(disk != null, "overwritten Environment should reload from disk")
	if disk != null:
		assert_eq(disk.background_color, Color.GREEN)
	assert_eq(ResourceLoader.get_resource_uid(path), uid, "overwrite must preserve UID")
	world.free()
	DirAccess.remove_absolute(path)


func test_resource_overwrite_rejects_cached_type_change_before_writing() -> void:
	var path := "res://tests/_mcp_overwrite_type_1172.tres"
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	var created := _handler.create_resource({"type": "Environment", "resource_path": path})
	assert_has_key(created, "data", str(created))
	if not created.has("data"):
		return
	var held := ResourceLoader.load(path) as Environment
	assert_true(held != null)
	var original := FileAccess.get_file_as_string(path)
	var replaced := _handler.create_resource({"type": "SphereMesh", "resource_path": path, "overwrite": true})
	assert_is_error(replaced, ErrorCodes.WRONG_TYPE)
	assert_eq(FileAccess.get_file_as_string(path), original, "refusal must preserve the original file and UID")
	assert_true(ResourceLoader.load(path) == held, "refusal must preserve the cache")
	DirAccess.remove_absolute(path)


func test_resource_overwrite_rejects_cached_script_change_before_writing() -> void:
	var path := "res://tests/_mcp_overwrite_script_1172.tres"
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	var first_script := GDScript.new()
	first_script.source_code = "@tool\nextends Resource\n"
	assert_eq(first_script.reload(), OK)
	var second_script := GDScript.new()
	second_script.source_code = "@tool\nextends Resource\n"
	assert_eq(second_script.reload(), OK)
	var original_resource: Resource = first_script.new()
	var replacement_resource: Resource = second_script.new()
	var created := McpResourceIO.save_to_disk(original_resource, path, false, "Resource")
	assert_has_key(created, "data", str(created))
	if not created.has("data"):
		return
	var held := ResourceLoader.load(path)
	assert_true(held != null)
	var original := FileAccess.get_file_as_string(path)
	var replaced := McpResourceIO.save_to_disk(replacement_resource, path, true, "Resource", {}, null, true)
	assert_is_error(replaced, ErrorCodes.WRONG_TYPE)
	assert_eq(FileAccess.get_file_as_string(path), original)
	assert_true(ResourceLoader.load(path) == held)
	DirAccess.remove_absolute(path)


# ----- regression: properties dict __class__ shortcut for nested Resource slots -----

func test_create_resource_missing_nested_resource_does_not_write() -> void:
	var missing := "res://tests/_mcp_missing_nested_gradient_963.tres"
	var output := "res://tests/_mcp_missing_nested_output_963.tres"
	assert_false(FileAccess.file_exists(missing), "missing-resource fixture must not exist")
	assert_false(FileAccess.file_exists(output), "output fixture must not exist")
	var result := _handler.create_resource({
		"type": "GradientTexture2D",
		"properties": {"gradient": missing},
		"resource_path": output,
	})
	assert_is_error(result, ErrorCodes.RESOURCE_NOT_FOUND)
	assert_contains(result.error.message, missing)
	assert_contains(result.error.message, "gradient")
	assert_false(FileAccess.file_exists(output), "failed nested load must not create the output")


func test_create_resource_nested_class_dict_instantiates_sub_resource() -> void:
	# resource_create type=GradientTexture2D properties={gradient: {__class__: Gradient}}
	# should land a real Gradient in .gradient, not leave the slot empty while
	# reporting properties_applied: 1.
	var s := _add_mesh_instance("TestNestedClass")
	if s == null:
		skip("No scene root — is a scene open?")
		return
	# Use GradientTexture2D → Gradient sub-resource as the test case (flat,
	# no shader dependencies required).
	s.mesh = PlaneMesh.new()
	s.material_override = StandardMaterial3D.new()
	# Assign a GradientTexture2D via resource_create with a nested Gradient.
	var result := _handler.create_resource({
		"type": "GradientTexture2D",
		"path": "/%s/TestNestedClass" % s.get_parent().name,
		"property": "material_override",  # material_override accepts any Material, so this will fail
	})
	# Actually reposition this test: use a 2D host so we can target a
	# texture property on a TextureRect, which accepts Texture2D (GradientTexture2D).
	_remove_node(s)

	var scene_root := EditorInterface.get_edited_scene_root()
	var tr := TextureRect.new()
	tr.name = "TestNestedClassTR"
	scene_root.add_child(tr)
	tr.set_owner(scene_root)
	var r2 := _handler.create_resource({
		"type": "GradientTexture2D",
		"path": tr.get_path(),
		"property": "texture",
		"properties": {
			"gradient": {
				"__class__": "Gradient",
			},
		},
	})
	assert_has_key(r2, "data", "Expected data response; got: %s" % str(r2))
	assert_true(tr.texture is GradientTexture2D)
	# Regression: .gradient must be a real Gradient, not null and not a Dictionary.
	assert_true(tr.texture.gradient is Gradient, "Nested __class__ must instantiate sub-resource")
	_remove_node(tr)


func test_create_resource_nested_class_dict_invalid_class() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root")
		return
	var tr := TextureRect.new()
	tr.name = "TestNestedBadClass"
	scene_root.add_child(tr)
	tr.set_owner(scene_root)
	var result := _handler.create_resource({
		"type": "GradientTexture2D",
		"path": tr.get_path(),
		"property": "texture",
		"properties": {
			"gradient": {"__class__": "NotARealClass"},
		},
	})
	assert_is_error(result)
	_remove_node(tr)


# ----- custom class_name Resource instantiation -----

func test_instantiate_resource_builtin_still_works() -> void:
	# Regression: engine built-ins must still resolve via ClassDB.
	assert_true(ResourceHandler._instantiate_resource("BoxMesh") is BoxMesh)


func test_instantiate_resource_custom_class_name() -> void:
	var made: Variant = ResourceHandler._instantiate_resource("MyTestResource")
	assert_true(made is MyTestResource, "should instantiate a project class_name Resource")


func test_instantiate_resource_unknown_type_errors() -> void:
	var result = ResourceHandler._instantiate_resource("NotARealType_xyz")
	assert_is_error(result, ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_contains(result.error.message, "filesystem_manage(op=\"scan\")")


func test_create_resource_custom_class_to_file() -> void:
	var out_path := "res://tests/_mcp_test_custom_resource.tres"
	if FileAccess.file_exists(out_path):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(out_path))
	var result := _handler.create_resource({
		"type": "MyTestResource",
		"resource_path": out_path,
		"properties": {"label": "hi"},
	})
	assert_has_key(result, "data")
	var loaded := load(out_path)
	assert_true(loaded is MyTestResource, "saved resource should load as MyTestResource")
	assert_eq(loaded.label, "hi")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(out_path))


# ----- regression: nested __class__ shortcut must resolve project class_name -----

func test_apply_properties_nested_custom_class_name_instantiates_sub_resource() -> void:
	# The nested {"__class__": ...} shortcut must resolve project class_name
	# Resources (not just engine built-ins), mirroring the top-level
	# _instantiate_resource path. A custom MyTestResource nested in a sub-resource
	# slot must instantiate rather than failing "Unknown resource type".
	var host := MyTestResource.new()
	var err: Variant = ResourceHandler._apply_resource_properties(host, {
		"sub": {"__class__": "MyTestResource", "label": "child"},
	})
	assert_true(err == null, "nested custom class_name should apply cleanly; got: %s" % str(err))
	assert_true(host.sub is MyTestResource, "nested __class__ must instantiate the custom Resource; got: %s" % str(host.sub))
	if host.sub is MyTestResource:
		assert_eq((host.sub as MyTestResource).label, "child")


## Build a {"__class__": "MyTestResource", "sub": {...}} chain `levels` deep.
func _nested_class_payload(levels: int) -> Dictionary:
	var payload := {"__class__": "MyTestResource"}
	for i in levels - 1:
		payload = {"__class__": "MyTestResource", "sub": payload}
	return payload


# ----- regression #536: nested __class__ recursion must be depth-capped -----

func test_apply_properties_rejects_nesting_beyond_depth_cap() -> void:
	# A caller-supplied payload nested past MAX_NESTED_RESOURCE_DEPTH must be
	# rejected with a clean structured error — not overflow the GDScript call
	# stack and crash the editor, and not silently truncate the chain.
	var host := MyTestResource.new()
	var over_cap := ResourceHandler.MAX_NESTED_RESOURCE_DEPTH + 8
	var err: Variant = ResourceHandler._apply_resource_properties(host, {
		"sub": _nested_class_payload(over_cap),
	})
	assert_true(err is Dictionary, "over-deep nesting must return an error dict; got: %s" % str(err))
	assert_is_error(err, ErrorCodes.INVALID_PARAMS)
	assert_contains(
		err.error.message,
		str(ResourceHandler.MAX_NESTED_RESOURCE_DEPTH),
		"the error must name the depth limit so the caller can adapt",
	)


func test_apply_properties_accepts_reasonable_nesting_depth() -> void:
	# The cap must not reject legitimate multi-level sub-resource chains.
	var host := MyTestResource.new()
	var err: Variant = ResourceHandler._apply_resource_properties(host, {
		"sub": _nested_class_payload(8),
	})
	assert_true(err == null, "8-level nesting should apply cleanly; got: %s" % str(err))
	# Walk the chain to confirm every level actually instantiated.
	var cursor: Resource = host
	for i in 8:
		assert_true(cursor.sub is MyTestResource, "level %d must be a MyTestResource" % (i + 1))
		cursor = cursor.sub


func test_nested_container_sprite_frames_refuses_silent_texture_loss() -> void:
	var output := "res://tests/_mcp_nested_frames_1182.tres"
	var result := _handler.create_resource({
		"type": "SpriteFrames", "resource_path": output,
		"properties": {"animations": [{
			"name": "idle", "speed": 5.0, "loop": true,
			"frames": [{"duration": 1.0, "texture": {
				"__class__": "AtlasTexture",
				"atlas": {"__class__": "GradientTexture2D", "width": 16, "height": 16},
				"region": {"position": {"x": 2, "y": 3}, "size": {"x": 4, "y": 5}},
			}}],
		}]},
	})
	assert_is_error(result, ErrorCodes.WRONG_TYPE)
	if result.has("error"):
		assert_contains(result.error.message, "animations[0].frames[0].texture")
	assert_false(FileAccess.file_exists(output), "a refused constructor must not save null textures")
	if FileAccess.file_exists(output):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(output))


func test_nested_container_preserves_literal_class_marker_data() -> void:
	var host := MyTestResource.new()
	var data := {"groups": [{"__class__": "ordinary-data", "value": 17}]}
	var error: Variant = ResourceHandler._apply_resource_properties(host, {"data": data})
	assert_eq(error, null)
	assert_eq(host.data, data, "untyped dictionary data must not become resource constructors")


func test_nested_container_invalid_constructors_preserve_existing_file() -> void:
	var output := "res://tests/_mcp_nested_existing_1182.tres"
	assert_eq(ResourceSaver.save(SpriteFrames.new(), output), OK)
	var original := FileAccess.get_file_as_bytes(output)
	for constructor in [
		{"__class__": "NotARealResource1182"},
		{"__class__": 17},
		{"__class__": "BoxMesh"},
		{"__class__": "AtlasTexture", "atlas": "res://tests/_missing_atlas_1182.tres"},
	]:
		var result := _handler.create_resource({
			"type": "SpriteFrames", "resource_path": output, "overwrite": true,
			"properties": {"animations": [{
				"name": "idle", "speed": 5.0, "loop": true,
				"frames": [{"duration": 1.0, "texture": constructor}],
			}]},
		})
		assert_is_error(result, ErrorCodes.WRONG_TYPE)
		assert_eq(FileAccess.get_file_as_bytes(output), original, "refused constructors must not overwrite")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(output))


func test_nested_container_detects_in_place_constructor_loss() -> void:
	var script := GDScript.new()
	script.source_code = "\n".join([
		"@tool", "extends Resource", "@export var data: Dictionary = {}:",
		"\tset(value):", "\t\tvalue[\"texture\"] = null", "\t\tdata = value",
	])
	assert_eq(script.reload(), OK)
	var resource: Resource = script.new()
	var error: Variant = ResourceHandler._apply_resource_properties(resource, {
		"data": {"texture": {"__class__": "AtlasTexture"}},
	})
	assert_true(error is Dictionary, "mutating the input must not conceal constructor loss")
	if error is Dictionary:
		assert_is_error(error, ErrorCodes.WRONG_TYPE)
		assert_contains(error.error.message, "data.texture")


func test_nested_container_detects_dictionary_constructor_content_loss() -> void:
	for mutation in [
		"value[\"texture\"] = {}",
		"value[\"texture\"].erase(\"__class__\")",
		"value[\"texture\"].erase(\"value\")",
		"value[\"texture\"][\"value\"][\"nested\"][0] = 99",
	]:
		var script := GDScript.new()
		script.source_code = "\n".join([
			"@tool", "extends Resource", "@export var data: Dictionary = {}:",
			"\tset(value):", "\t\t" + mutation, "\t\tdata = value",
		])
		assert_eq(script.reload(), OK)
		var resource: Resource = script.new()
		var error: Variant = ResourceHandler._apply_resource_properties(resource, {
			"data": {"texture": {"__class__": "ordinary-data", "value": {"nested": [17]}}},
		})
		assert_true(error is Dictionary, "constructor content loss must be refused: " + mutation)
		if error is Dictionary:
			assert_is_error(error, ErrorCodes.WRONG_TYPE)
			assert_contains(error.error.message, "data.texture")


func test_nested_container_accepts_setter_constructed_resource() -> void:
	var script := GDScript.new()
	script.source_code = "\n".join([
		"@tool", "extends Resource", "@export var data: Dictionary = {}:",
		"\tset(value):", "\t\tvalue[\"texture\"] = AtlasTexture.new()", "\t\tdata = value",
	])
	assert_eq(script.reload(), OK)
	var resource: Resource = script.new()
	var error: Variant = ResourceHandler._apply_resource_properties(resource, {
		"data": {"texture": {"__class__": "AtlasTexture"}},
	})
	assert_eq(error, null)
	assert_true(resource.get("data").texture is AtlasTexture)


func test_nested_container_retains_data_with_extra_fields_and_nested_resource() -> void:
	var script := GDScript.new()
	script.source_code = "\n".join([
		"@tool", "extends Resource", "@export var data: Dictionary = {}:",
		"\tset(value):",
		"\t\tvalue[\"texture\"][\"metadata\"] = \"added\"",
		"\t\tvalue[\"texture\"][\"values\"].append(23)",
		"\t\tvalue[\"texture\"][\"inner\"] = AtlasTexture.new()",
		"\t\tdata = value",
	])
	assert_eq(script.reload(), OK)
	var resource: Resource = script.new()
	var error: Variant = ResourceHandler._apply_resource_properties(resource, {
		"data": {"texture": {
			"__class__": "ordinary-data", "values": [17],
			"inner": {"__class__": "AtlasTexture"},
		}},
	})
	assert_eq(error, null, "retained data may gain fields or contain constructed resources")
	var stored: Dictionary = resource.get("data").texture
	assert_eq(stored["__class__"], "ordinary-data")
	assert_eq(stored.values, [17, 23])
	assert_eq(stored.metadata, "added")
	assert_true(stored.inner is AtlasTexture)


func test_nested_container_refusal_keeps_existing_node_resource() -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		skip("No scene root")
		return
	var sprite := AnimatedSprite2D.new()
	sprite.name = "TestNestedConstructor1182"
	root.add_child(sprite)
	sprite.owner = root
	var original := SpriteFrames.new()
	sprite.sprite_frames = original
	var result := _handler.create_resource({
		"type": "SpriteFrames", "path": str(sprite.get_path()), "property": "sprite_frames",
		"properties": {"animations": [{
			"name": "idle", "speed": 5.0, "loop": true,
			"frames": [{"duration": 1.0, "texture": {"__class__": "AtlasTexture"}}],
		}]},
	})
	assert_is_error(result, ErrorCodes.WRONG_TYPE)
	assert_true(sprite.sprite_frames == original, "a refused constructor must not assign a partial resource")
	_remove_node(sprite)


func test_nested_container_typed_resources_survive_save_reload() -> void:
	var output := "res://tests/_mcp_nested_typed_1182.tres"
	var result := _handler.create_resource({
		"type": "MyTestResource", "resource_path": output,
		"properties": {"children": [{
			"__class__": "MyTestResource", "named_children": {"frame": {
				"__class__": "AtlasTexture",
				"atlas": {"__class__": "GradientTexture2D", "width": 16, "height": 16},
				"region": {"position": {"x": 2, "y": 3}, "size": {"x": 4, "y": 5}},
			}},
		}]},
	})
	assert_has_key(result, "data")
	assert_false(result.get("data", {}).get("undoable", true))
	var loaded := ResourceLoader.load(output, "", ResourceLoader.CACHE_MODE_IGNORE) as MyTestResource
	assert_true(loaded != null)
	if loaded != null:
		assert_eq(loaded.children.size(), 1)
		if loaded.children.size() == 1:
			var child := loaded.children[0] as MyTestResource
			assert_true(child != null)
			if child != null:
				var texture: Variant = child.named_children.get("frame")
				assert_true(texture is AtlasTexture)
				if texture is AtlasTexture:
					assert_eq(texture.region, Rect2(2, 3, 4, 5))
					assert_true(texture.atlas is GradientTexture2D)
					if texture.atlas is GradientTexture2D:
						assert_eq(texture.atlas.width, 16)
						assert_eq(texture.atlas.height, 16)
	DirAccess.remove_absolute(ProjectSettings.globalize_path(output))


func test_nested_container_typed_arrays_keep_depth_bound() -> void:
	var payload := {"__class__": "MyTestResource", "label": "leaf"}
	for i in ResourceHandler.MAX_NESTED_RESOURCE_DEPTH + 2:
		payload = {"__class__": "MyTestResource", "children": [payload]}
	var host := MyTestResource.new()
	var error: Variant = ResourceHandler._apply_resource_properties(host, {"children": [payload]})
	assert_true(error is Dictionary, "typed-array nesting must retain the resource depth limit")
	if error is Dictionary:
		assert_is_error(error, ErrorCodes.INVALID_PARAMS)
	assert_eq(host.children.size(), 0, "an over-depth array must not partially apply")


func test_nested_container_typed_dictionaries_keep_depth_bound() -> void:
	var payload := {"__class__": "MyTestResource", "label": "leaf"}
	for i in ResourceHandler.MAX_NESTED_RESOURCE_DEPTH + 2:
		payload = {"__class__": "MyTestResource", "named_children": {"next": payload}}
	var host := MyTestResource.new()
	var error: Variant = ResourceHandler._apply_resource_properties(host, {"named_children": {"next": payload}})
	assert_true(error is Dictionary, "typed-dictionary nesting must retain the resource depth limit")
	if error is Dictionary:
		assert_is_error(error, ErrorCodes.INVALID_PARAMS)
	assert_eq(host.named_children.size(), 0, "an over-depth dictionary must not partially apply")


func test_instantiate_resource_non_instantiable_project_class_is_wrong_type() -> void:
	# A project class_name whose can_instantiate() is false (here a non-@tool
	# script, non-instantiable in the editor) must return WRONG_TYPE — mirroring
	# the built-in abstract path — not INTERNAL_ERROR.
	# Precondition: pin the load-bearing assumption that the non-@tool fixture is
	# non-instantiable in this (editor) context — so a future scripting-enabled
	# runner surfaces a clear precondition failure rather than a confusing
	# "expected error, got success" on the assertion below.
	var nontool := load("res://tests/mcp_non_tool_resource_fixture.gd") as Script
	assert_false(nontool.can_instantiate(),
		"fixture precondition: non-@tool script must be non-instantiable in editor context")
	var result: Variant = ResourceHandler._instantiate_resource("McpNonToolResource")
	assert_is_error(result, ErrorCodes.WRONG_TYPE)
	assert_contains(result["error"]["message"], "@tool",
		"non-@tool rejection must point at the actionable @tool remediation")


func test_instantiate_resource_tool_node_class_rejected_before_construction() -> void:
	# Regression for the orphan-Node leak: a project class_name whose native base
	# is NOT a Resource (here @tool extends Node) must be rejected BEFORE
	# scr.new(). Because it is @tool, can_instantiate() is true, so the old
	# construct-then-reject path ran _init() and leaked the orphan Node it never
	# frees (Node is not ref-counted). The base-type gate
	# (get_instance_base_type + is_parent_class) must reject it pre-construction.
	# Precondition: the fixture IS instantiable here, so a WRONG_TYPE can only
	# come from the pre-construction base-type gate, not from can_instantiate().
	var tool_node := load("res://tests/mcp_tool_node_fixture.gd") as Script
	assert_true(tool_node.can_instantiate(),
		"fixture precondition: @tool script must be instantiable, so rejection must be pre-construction")
	McpToolNodeFixture.init_count = 0
	var result: Variant = ResourceHandler._instantiate_resource("McpToolNodeFixture")
	assert_is_error(result, ErrorCodes.WRONG_TYPE)
	assert_contains(result["error"]["message"], "not a Resource type",
		"Node-base rejection must name the type mismatch, not just the code")
	assert_eq(McpToolNodeFixture.init_count, 0,
		"_init must NOT run: the script must be rejected before scr.new()")


func test_instantiate_resource_custom_class_with_required_init_arg_rejected() -> void:
	# A concrete @tool custom Resource whose _init() REQUIRES an argument:
	# can_instantiate() is true, so without a pre-construction guard scr.new()
	# (called with no args) raises mid-handler and aborts — the call null-cascades
	# into a generic "malformed result" error instead of a clean rejection.
	# _instantiate_resource must reject it as WRONG_TYPE BEFORE scr.new(), and
	# without running _init (no side-effect), mirroring the abstract / non-Resource
	# guards. Covers only the statically-detectable required-arg case; a _init that
	# runs but throws still falls through to the dispatcher's generic catch.
	# Precondition: the fixture IS instantiable, so the WRONG_TYPE can only come
	# from the arg-count guard, not from can_instantiate().
	var scr := load("res://tests/mcp_init_arg_fixture.gd") as Script
	assert_true(scr.can_instantiate(),
		"fixture precondition: @tool script is instantiable, so rejection must be the arg-count guard")
	McpInitArgResource.init_count = 0
	var result: Variant = ResourceHandler._instantiate_resource("McpInitArgResource")
	assert_is_error(result, ErrorCodes.WRONG_TYPE)
	assert_eq(McpInitArgResource.init_count, 0,
		"_init must NOT run: the script must be rejected before scr.new()")
	if result is Dictionary:
		assert_contains(result.error.message, "_init",
			"message should name the _init-requires-arguments cause")


func test_apply_properties_nested_failure_names_the_property() -> void:
	# Routing the nested __class__ shortcut through _instantiate_resource must
	# still name the offending property slot in the error, preserving the
	# diagnostic context the inline path used to provide.
	var host := MyTestResource.new()
	var err: Variant = ResourceHandler._apply_resource_properties(host, {
		"sub": {"__class__": "NotARealType_xyz"},
	})
	assert_true(err is Dictionary, "expected an error dict; got: %s" % str(err))
	if err is Dictionary:
		assert_contains(err["error"]["message"], "for property 'sub'")

# ----- _apply_resource_properties: typed Array[T] slots (#612 stage 1) -----

## Build a scripted Resource with typed-array exports — the exact shape of
## the #612 repro (custom Resources are where typed-array exports are the
## dominant idiom).
func _make_typed_array_resource() -> Resource:
	var script := GDScript.new()
	script.source_code = "\n".join([
		"@tool",
		"extends Resource",
		"@export var items: Array[int] = []",
		"@export var labels: Array[String] = []",
		"@export var tints: Array[Color] = []",
		"@export var textures: Array[Texture2D] = []",
		"@export var scores: Dictionary[String, int] = {}",
	])
	script.reload()
	return script.new()


func test_apply_resource_properties_fills_typed_int_array() -> void:
	## The literal #612 repro: {"items": [1, 2, 3]} used to return success
	## while the slot silently stayed [].
	var res := _make_typed_array_resource()
	var err: Variant = ResourceHandler._apply_resource_properties(res, {"items": [1, 2, 3]})
	assert_eq(err, null, "typed Array[int] write must succeed")
	var stored: Variant = res.get("items")
	assert_eq((stored as Array).size(), 3, "all elements must land — no silent drop")
	assert_eq(stored[0], 1)
	assert_eq(stored[2], 3)
	assert_true((stored as Array).is_typed(), "the slot must keep its typing")


func test_apply_resource_properties_typed_string_and_color_arrays() -> void:
	var res := _make_typed_array_resource()
	var err: Variant = ResourceHandler._apply_resource_properties(res, {
		"labels": ["a", "b"],
		"tints": [{"r": 1, "g": 0, "b": 0}, "#0000ff"],
	})
	assert_eq(err, null, "typed String/Color array writes must succeed")
	assert_eq((res.get("labels") as Array).size(), 2)
	assert_eq(res.get("labels")[1], "b")
	var tints: Variant = res.get("tints")
	assert_true(tints[0] is Color, "dict element must land as Color")
	assert_eq(tints[1], Color("#0000ff"))


func test_apply_resource_properties_typed_array_error_names_property_and_index() -> void:
	var res := _make_typed_array_resource()
	var err: Variant = ResourceHandler._apply_resource_properties(res, {"items": [1, "two"]})
	assert_is_error(err, ErrorCodes.WRONG_TYPE)
	assert_contains(err.error.message, "Property 'items'",
		"the error must name the property")
	assert_contains(err.error.message, "element 1",
		"the error must name the offending element index")
	assert_eq((res.get("items") as Array).size(), 0, "slot must stay untouched on error")


func test_apply_resource_properties_fills_object_element_array() -> void:
	## #612 stage 2 through the resource entry point — the custom-Resource
	## Array[Texture2D] idiom the issue calls the dominant case. The test
	## project ships no image assets, so stage a .tres texture to load from.
	var tex_path := "res://tests/_mcp_stage2_res_texture.tres"
	assert_eq(ResourceSaver.save(GradientTexture2D.new(), tex_path), OK,
		"seed texture must save")
	var res := _make_typed_array_resource()
	var err: Variant = ResourceHandler._apply_resource_properties(res, {
		"textures": [tex_path],
	})
	var stored: Variant = res.get("textures")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(tex_path))
	var efs := EditorInterface.get_resource_filesystem()
	if efs != null:
		efs.update_file(tex_path)
	assert_eq(err, null, "typed Array[Texture2D] write must succeed")
	assert_eq((stored as Array).size(), 1)
	assert_true(stored[0] is Texture2D, "res:// element must load as Texture2D")


func test_apply_resource_properties_object_element_wrong_class_errors() -> void:
	var res := _make_typed_array_resource()
	var err: Variant = ResourceHandler._apply_resource_properties(res, {
		"textures": [{"__class__": "BoxMesh"}],
	})
	assert_is_error(err, ErrorCodes.WRONG_TYPE)
	assert_contains(err.error.message, "element 0",
		"the error must name the offending element index")
	assert_eq((res.get("textures") as Array).size(), 0, "slot must stay untouched on error")


func test_apply_resource_properties_fills_typed_dictionary() -> void:
	## #612 stage 3 through the resource entry point.
	var res := _make_typed_array_resource()
	var err: Variant = ResourceHandler._apply_resource_properties(res, {"scores": {"a": 1}})
	assert_eq(err, null, "typed Dictionary[String, int] write must succeed")
	var stored: Variant = res.get("scores")
	assert_eq((stored as Dictionary).size(), 1)
	assert_eq(stored["a"], 1)
	assert_true((stored as Dictionary).is_typed(), "the slot must keep its typing")


func test_apply_resource_properties_typed_dictionary_error_names_property_and_key() -> void:
	var res := _make_typed_array_resource()
	var err: Variant = ResourceHandler._apply_resource_properties(res, {"scores": {"a": "one"}})
	assert_is_error(err, ErrorCodes.WRONG_TYPE)
	assert_contains(err.error.message, "Property 'scores'",
		"the error must name the property")
	assert_contains(err.error.message, 'key "a"',
		"the error must name the offending key")
	assert_eq((res.get("scores") as Dictionary).size(), 0, "slot must stay untouched on error")


func test_apply_resource_properties_typed_array_rejects_non_list() -> void:
	var res := _make_typed_array_resource()
	var err: Variant = ResourceHandler._apply_resource_properties(res, {"items": "1,2,3"})
	assert_is_error(err, ErrorCodes.WRONG_TYPE)
	assert_contains(err.error.message, "Array[int]", "the error must name the typed slot")
	assert_eq((res.get("items") as Array).size(), 0)


func test_apply_resource_properties_typed_array_null_element_prefixes_once() -> void:
	## PR #682 review: the null-element error used to stamp the property
	## context twice ("Property 'items': Property 'items' element 0: ...").
	var res := _make_typed_array_resource()
	var err: Variant = ResourceHandler._apply_resource_properties(res, {"items": [null]})
	assert_is_error(err, ErrorCodes.WRONG_TYPE)
	var msg := str(err.error.message)
	assert_contains(msg, "element 0", "the error must name the offending element index")
	assert_contains(msg, "cannot store null", "the error must name the null cause")
	assert_eq(msg.count("Property 'items'"), 1,
		"the property context must be stamped exactly once")


func test_create_resource_unknown_assign_property_enriches_error() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var result := _handler.create_resource({
		"type": "BoxMesh",
		"path": "/%s/Camera3D" % scene_root.name,
		"property": "definitely_not_a_property",
	})
	assert_is_error(result, ErrorCodes.PROPERTY_NOT_ON_CLASS)
	assert_contains(result.error.message, "available:",
		"assign-property errors must use McpPropertyErrors.build_message enrichment")


func test_resource_dynamic_properties_accept_reverse_key_order() -> void:
	var resource := AudioStreamRandomizer.new()
	var result: Variant = ResourceHandler._apply_resource_properties(resource, {
		"stream_0/weight": 0.25,
		"stream_0/stream": {"__class__": "AudioStreamWAV", "mix_rate": 22050},
		"streams_count": 1,
	})
	assert_eq(result, null, str(result))
	assert_eq(resource.streams_count, 1)
	assert_eq(resource.get("stream_0/weight"), 0.25)
	assert_true(resource.get("stream_0/stream") is AudioStreamWAV)


func test_resource_dynamic_unknown_property_still_fails_after_setters() -> void:
	var resource := AudioStreamRandomizer.new()
	var result: Variant = ResourceHandler._apply_resource_properties(resource, {
		"stream_9/weight": 0.25, "streams_count": 1,
	})
	assert_is_error(result, ErrorCodes.PROPERTY_NOT_ON_CLASS)
	assert_contains(result.error.message, "stream_9/weight")
	assert_eq(resource.streams_count, 1)


func test_resource_dynamic_property_removed_by_later_setter_is_rejected() -> void:
	var resource := AudioStreamRandomizer.new()
	resource.streams_count = 1
	var result: Variant = ResourceHandler._apply_resource_properties(resource, {
		"stream_0/weight": 0.25, "streams_count": 0,
	})
	assert_true(result is Dictionary, "removed requested property must be rejected")
	if not result is Dictionary:
		return
	assert_is_error(result, ErrorCodes.PROPERTY_NOT_ON_CLASS)
	assert_contains(result.error.message, "stream_0/weight")
