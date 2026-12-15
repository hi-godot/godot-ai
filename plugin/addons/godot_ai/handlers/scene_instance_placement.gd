@tool
extends RefCounted

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
enum ScanPhase { DEPENDENCIES, PLACEHOLDERS, DONE }


static func load_checked(source: String, edited: String, cache_mode: ResourceLoader.CacheMode = ResourceLoader.CACHE_MODE_REUSE) -> Dictionary:
	var edited_uid := ResourceLoader.get_resource_uid(edited) if not edited.is_empty() else ResourceUID.INVALID_ID
	var visited := {}
	var active_scenes := {}
	var pending := [{"path": source, "phase": ScanPhase.DEPENDENCIES}]
	var scenes := {}  # Keep the native cache populated until the source has loaded.
	while not pending.is_empty():
		var entry: Dictionary = pending.pop_back()
		var path: String = entry.path
		if entry.phase == ScanPhase.DONE:
			active_scenes.erase(path)
			continue
		if entry.phase == ScanPhase.PLACEHOLDERS:
			# Native dependency metadata omits instance placeholders. Inspect
			# only their saved paths, after the ordinary dependencies are known.
			if edited_uid != ResourceUID.INVALID_ID and ResourceLoader.get_resource_uid(path) == edited_uid:
				return _cycle_error(source, edited)
			var scene := ResourceLoader.load(path, "PackedScene", cache_mode) as PackedScene
			if scene == null:
				return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "Resource at %s is not a PackedScene" % path)
			scenes[path] = scene
			var state := scene.get_state()
			for index in state.get_node_count():
				if state.is_node_instance_placeholder(index):
					var reference := state.get_node_instance_placeholder(index)
					var placeholder := _dependency_path(reference, "res://")
					if placeholder.is_empty():
						return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "Unresolved scene placeholder: %s" % reference)
					pending.append({"path": placeholder, "phase": ScanPhase.DEPENDENCIES})
			continue
		if path == edited or active_scenes.has(path):
			return _cycle_error(source, path)
		if visited.has(path):
			continue
		if path.is_empty() or not FileAccess.file_exists(path) or not ResourceLoader.exists(path):
			return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "Missing scene dependency: %s" % path)
		visited[path] = true
		if path.get_extension().to_lower() in ["tscn", "scn"]:
			active_scenes[path] = true
			pending.append({"path": path, "phase": ScanPhase.DONE})
			pending.append({"path": path, "phase": ScanPhase.PLACEHOLDERS})
		elif cache_mode == ResourceLoader.CACHE_MODE_IGNORE and path.get_extension().to_lower() in ["tres", "res"]:
			# IGNORE on a scene still reuses cached external resources.
			if ResourceLoader.load(path, "", cache_mode) == null:
				return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "Failed to load scene dependency: %s" % path)
		for dependency in ResourceLoader.get_dependencies(path):
			var reference := dependency.get_slice("::", 0)
			if reference.begins_with("uid://") and edited_uid != ResourceUID.INVALID_ID and ResourceUID.text_to_id(reference) == edited_uid:
				return _cycle_error(source, edited)
			var target := _dependency_path(dependency, path.get_base_dir())
			if target.is_empty():
				return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "Unresolved scene dependency: %s" % dependency)
			pending.append({"path": target, "phase": ScanPhase.DEPENDENCIES})
	return {"scene": scenes[source], "scenes": scenes}


static func _cycle_error(source: String, path: String) -> Dictionary:
	return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "Instancing %s would create a scene dependency cycle through %s" % [source, path])


static func _dependency_path(dependency: String, base_dir: String) -> String:
	var parts := dependency.split("::", true)
	var path := parts[0]
	if path.begins_with("uid://"):
		var uid := ResourceUID.text_to_id(path)
		if uid != ResourceUID.INVALID_ID and ResourceUID.has_id(uid):
			path = ResourceUID.get_id_path(uid)
		else:
			path = parts[2] if parts.size() >= 3 else ""
	if not path.is_empty() and path.is_relative_path():
		path = base_dir.path_join(path)
	return path.replace("\\", "/").simplify_path()


static func parse_fields(params: Dictionary) -> Dictionary:
	var fields := {}
	for field in ["position", "rotation_degrees", "scale"]:
		if not params.has(field):
			continue
		var result := _parse_field(field, params[field])
		if result.has("error"):
			return result
		fields[field] = result.value
	return {"fields": fields}


static func resolve_transform(node: Node, parent: Node, space: String, fields: Dictionary) -> Dictionary:
	if fields.is_empty():
		return {}
	if not (node is Node2D or node is Node3D):
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "Placement requires a Node2D or Node3D scene root")
	for field: String in fields:
		var required_type := TYPE_VECTOR3
		if node is Node2D:
			required_type = TYPE_FLOAT if field == "rotation_degrees" else TYPE_VECTOR2
		if typeof(fields[field]) != required_type:
			return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "%s must use %s for a %s scene root" % [field, type_string(required_type), node.get_class()])
	if node is Node2D:
		if space == "local":
			return _place_local_2d(node, fields)
		var parent_transform := Transform2D.IDENTITY
		if not node.top_level and parent is CanvasItem:
			parent_transform = parent.get_global_transform()
		return _place_world_2d(node.transform, parent_transform, fields)

	var parent_transform := Transform3D.IDENTITY
	if space == "world" and not node.top_level and parent is Node3D:
		parent_transform = parent.global_transform
	var rotation_order: EulerOrder = node.rotation_order if space == "local" else EULER_ORDER_YXZ
	return _place_3d(node.transform, parent_transform, fields, rotation_order, space == "world" and node.is_scale_disabled())


static func _parse_field(field: String, input: Variant) -> Dictionary:
	if field == "rotation_degrees" and _number(input):
		var angle := _angle(input)
		if not _native_number(angle):
			return _finite_error(field)
		return {"value": angle}
	if not input is Dictionary:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "%s must be numeric coordinates in an object%s" % [field, " or a number for 2D rotation" if field == "rotation_degrees" else ""])
	var axes := ["x", "y", "z"] if field == "rotation_degrees" or input.has("z") else ["x", "y"]
	if input.size() != axes.size():
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "%s must be an object with numeric fields %s" % [field, ", ".join(axes)])
	var components: Array[float] = []
	for axis in axes:
		if not _number(input.get(axis)):
			return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "%s.%s must be a number" % [field, axis])
		var component := _angle(input[axis]) if field == "rotation_degrees" else float(input[axis])
		if not _native_number(component):
			return _finite_error(field + "." + axis)
		components.append(component)
	var value: Variant = Vector2(components[0], components[1]) if axes.size() == 2 else Vector3(components[0], components[1], components[2])
	return {"value": value}


static func _number(value: Variant) -> bool:
	return value is float or value is int


static func _angle(input: Variant) -> float:
	# A rotation can be reduced before conversion to Godot's native precision.
	return deg_to_rad(fmod(float(input), 360.0))


static func _native_number(value: float) -> bool:
	var native := Vector2(value, 0.0).x
	return is_finite(native) and (native != 0.0 or value == 0.0)


static func _finite_error(field: String) -> Dictionary:
	return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "%s must be a finite number representable in a Godot transform" % field)


static func _place_local_2d(node: Node2D, fields: Dictionary) -> Dictionary:
	if fields.has("rotation_degrees") or fields.has("scale"):
		var rotation: float = fields.get("rotation_degrees", node.rotation)
		var scale: Vector2 = fields.get("scale", node.scale)
		var candidate := Transform2D(rotation, scale, node.skew, Vector2.ZERO)
		if not candidate.is_finite() or not _invertible(candidate.determinant()) or not _valid_2d_scale(scale):
			return _placement_error()
	# Node2D stores local components directly, including an authored negative X
	# scale that would be normalized to a different representation in a matrix.
	if fields.has("rotation_degrees"):
		fields = fields.duplicate()
		fields.rotation = fields.rotation_degrees
		fields.erase("rotation_degrees")
	return {"properties": fields}


static func _place_world_2d(original: Transform2D, parent: Transform2D, fields: Dictionary) -> Dictionary:
	if not _invertible(parent.determinant()) or not parent.is_finite():
		return _parent_transform_error()
	var inverse := parent.affine_inverse()
	if not inverse.is_finite():
		return _parent_transform_error()

	var target := parent * original
	target.origin = fields.get("position", target.origin)
	if not fields.has("rotation_degrees") and not fields.has("scale"):
		var position := inverse * target.origin
		if not position.is_finite() or not (parent * position).is_equal_approx(target.origin):
			return _placement_error()
		return {"properties": {"position": position}}
	if not _invertible(target.determinant()):
		return _placement_error()
	var rotation: float = fields.get("rotation_degrees", target.get_rotation())
	var scale: Vector2 = fields.get("scale", target.get_scale())
	target = Transform2D(rotation, scale, target.get_skew(), target.origin)
	if not target.get_scale().is_equal_approx(scale) or not is_zero_approx(angle_difference(rotation, target.get_rotation())):
		return _placement_error()
	var local := inverse * target

	# Node2D saves TRS and skew independently; its scale setter clamps tiny axes.
	var local_scale := local.get_scale()
	if not local.is_finite() or not _invertible(local.determinant()) or not _valid_2d_scale(local_scale):
		return _placement_error()
	var saved := Transform2D(local.get_rotation(), local_scale, local.get_skew(), local.origin)
	if not (parent * saved).is_equal_approx(target):
		return _placement_error()
	return {"properties": {"transform": local}}


static func _valid_2d_scale(scale: Vector2) -> bool:
	return not is_zero_approx(scale.x) and not is_zero_approx(scale.y)


static func _place_3d(original: Transform3D, parent: Transform3D, fields: Dictionary, rotation_order: EulerOrder, scale_disabled: bool) -> Dictionary:
	if not _invertible(parent.basis.determinant()) or not parent.is_finite():
		return _parent_transform_error()
	var inverse := parent.affine_inverse()
	if not inverse.is_finite():
		return _parent_transform_error()

	var local := original
	var target := parent * original
	target.origin = fields.get("position", target.origin)
	if fields.has("rotation_degrees") or fields.has("scale"):
		if not _invertible(target.basis.determinant()):
			if not fields.has("rotation_degrees") or not fields.has("scale"):
				return _placement_error()
			# Both components have replacements, so no authored basis needs decomposing.
			target.basis = Basis.IDENTITY
		var rotation := Basis(target.basis.get_rotation_quaternion())
		var expected_rotation := rotation
		if fields.has("rotation_degrees"):
			expected_rotation = Basis.from_euler(fields.rotation_degrees, rotation_order)
		var current_scale := target.basis.get_scale()
		var expected_scale: Vector3 = fields.get("scale", target.basis.orthonormalized().get_scale() if scale_disabled else current_scale)
		if fields.has("scale") and not scale_disabled:
			target.basis = target.basis.scaled_local(expected_scale / current_scale)
		if fields.has("rotation_degrees"):
			target.basis = expected_rotation * rotation.transposed() * target.basis
		if not target.basis.is_finite() or not _invertible(target.basis.determinant()):
			return _placement_error()
		var visible_basis := target.basis.orthonormalized() if scale_disabled else target.basis
		if not visible_basis.get_scale().is_equal_approx(expected_scale) or not Basis(visible_basis.get_rotation_quaternion()).is_equal_approx(expected_rotation):
			return _placement_error()
		local = inverse * target
	elif fields.has("position"):
		local.origin = inverse * target.origin

	if not local.is_finite() or not (parent * local).is_equal_approx(target):
		return _placement_error()
	return {"properties": {"transform": local}}


static func _invertible(determinant: float) -> bool:
	return is_finite(determinant) and determinant != 0.0


static func _parent_transform_error() -> Dictionary:
	return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "The effective parent transform is singular or non-finite; use local space or fix the parent transform")


static func _placement_error() -> Dictionary:
	return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "The requested placement cannot be represented by the scene root's saved transform; check rotation and scale for incompatible, singular or out-of-range values")
