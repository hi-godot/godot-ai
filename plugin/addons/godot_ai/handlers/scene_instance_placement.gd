@tool
extends RefCounted

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
# Bound the extra metadata work before the atomic editor instantiation. Packed
# arrays, textures, and other asset payloads are never walked or hashed.
const MAX_RESOURCE_PATHS := 256
const MAX_GRAPH_ENTRIES := 16384
const _LINK_VALUE_TYPES := [TYPE_NIL, TYPE_OBJECT, TYPE_ARRAY, TYPE_DICTIONARY]

var _source_path: String
var _edited_path: String
var _edited_uid := ResourceUID.INVALID_ID
var _directory: DirAccess
var _pending: Array[String] = []
var _visited: Dictionary = {}
var _load_queue: Array[String] = []
var _states: Array[Dictionary] = []
var _queued_scenes: Dictionary = {}
var _scene_edges: Dictionary = {}
var _remaining_entries := MAX_GRAPH_ENTRIES
var _loaded_values: Array[Dictionary] = []
var _seen_resources: Dictionary = {}


func _init(path: String, edited_path: String) -> void:
	_source_path = path
	_edited_path = edited_path.replace("\\", "/").simplify_path()
	if not _edited_path.is_empty():
		_edited_uid = ResourceLoader.get_resource_uid(_edited_path)
		_directory = DirAccess.open("res://")
	_enqueue(path)
	_load_queue.push_back(path)


func load_checked() -> Dictionary:
	while not _pending.is_empty() or not _states.is_empty() or not _loaded_values.is_empty() or not _load_queue.is_empty():
		var error := {}
		if not _pending.is_empty():
			error = _scan_dependencies(_pending.pop_back())
		elif not _loaded_values.is_empty():
			error = _scan_loaded_value()
		elif not _states.is_empty():
			var entry: Dictionary = _states.pop_back()
			error = _scan_scene(entry.key, entry.state)
		else:
			var path: String = _load_queue.pop_back()
			if not _queued_scenes.has(path):
				var packed := ResourceLoader.load(path) as PackedScene
				if packed == null:
					return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "Resource at %s is not a PackedScene" % path)
				_inspect_loaded_scene(path, packed)
		if not error.is_empty():
			return error
	var link_error := _validate_scene_links()
	if not link_error.is_empty():
		return link_error
	return {"scene": _queued_scenes[_source_path]}


func _within_budget(entries: int) -> bool:
	_remaining_entries -= entries
	return _remaining_entries >= 0


func _path_limit_error() -> Dictionary:
	return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "Scene dependency check exceeds %d resource paths" % MAX_RESOURCE_PATHS)


func _graph_limit_error() -> Dictionary:
	return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "Scene dependency check exceeds %d graph entries" % MAX_GRAPH_ENTRIES)


func _scan_dependencies(current: String) -> Dictionary:
	if _is_edited_scene(current):
		return _cycle_error()
	if not FileAccess.file_exists(current) or not ResourceLoader.exists(current):
		return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "Missing scene dependency: %s" % current)
	var dependencies := ResourceLoader.get_dependencies(current)
	if not _within_budget(dependencies.size()):
		return _graph_limit_error()
	for dependency in dependencies:
		var reference := dependency.get_slice("::", 0)
		if _edited_uid != ResourceUID.INVALID_ID and reference.begins_with("uid://") and ResourceUID.text_to_id(reference) == _edited_uid:
			return _cycle_error()
		var path := _dependency_path(dependency, current.get_base_dir())
		if path.is_empty():
			return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "Unresolved scene dependency: %s" % dependency)
		if not _enqueue(path):
			return _path_limit_error()
	return {}


func _inspect_loaded_scene(key: String, packed: PackedScene) -> void:
	if not _queued_scenes.has(key):
		_queued_scenes[key] = packed
		_seen_resources[packed] = true
		_scene_edges[key] = []
		_states.push_back({"key": key, "state": packed.get_state()})


func _scan_scene(key: String, state: SceneState) -> Dictionary:
	# Native dependency metadata omits placeholders and cached property edits.
	if not _within_budget(state.get_node_count() + state.get_connection_count()):
		return _graph_limit_error()
	for index in state.get_node_count():
		var property_count := state.get_node_property_count(index)
		if not _within_budget(property_count):
			return _graph_limit_error()
		for property in property_count:
			_enqueue_loaded_value(state.get_node_property_value(index, property))
		if state.is_node_instance_placeholder(index):
			var placeholder := state.get_node_instance_placeholder(index)
			# Godot loads a relative placeholder path from the project root.
			var path := _dependency_path(placeholder, "res://")
			if path.is_empty():
				return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "Unresolved scene placeholder: %s" % placeholder)
			if not _enqueue(path):
				return _path_limit_error()
			_scene_edges[key].append(path)
			_load_queue.push_back(path)
		else:
			var instance := state.get_node_instance(index)
			if instance != null:
				var target := "embedded:%d" % instance.get_instance_id() if instance.is_built_in() else _dependency_path(instance.resource_path, "res://")
				if not instance.is_built_in() and not _enqueue(target):
					return _path_limit_error()
				_scene_edges[key].append(target)
				_inspect_loaded_scene(target, instance)
	for index in state.get_connection_count():
		_enqueue_loaded_value(state.get_connection_binds(index))
	return {}


func _enqueue_loaded_value(value: Variant, ancestors: Array = []) -> void:
	if value is Array and (value.is_empty() or value.get_typed_builtin() not in _LINK_VALUE_TYPES):
		return
	if value is Dictionary and (value.is_empty() or (value.get_typed_key_builtin() not in _LINK_VALUE_TYPES and value.get_typed_value_builtin() not in _LINK_VALUE_TYPES)):
		return
	if value is Resource or value is Array or value is Dictionary:
		_loaded_values.append({"value": value, "ancestors": ancestors})


func _scan_loaded_value() -> Dictionary:
	var entry: Dictionary = _loaded_values.pop_back()
	var value: Variant = entry.value
	if value is Resource:
		if _seen_resources.has(value):
			return {}
		var key := ""
		if not value.is_built_in():
			key = _dependency_path(value.resource_path, "res://")
			if not _enqueue(key):
				return _path_limit_error()
		if value is PackedScene:
			_inspect_loaded_scene(key if not key.is_empty() else "embedded:%d" % value.get_instance_id(), value)
		else:
			_seen_resources[value] = true
			var properties: Array[Dictionary] = value.get_property_list()
			if not _within_budget(properties.size()):
				return _graph_limit_error()
			for property: Dictionary in properties:
				if property.usage & PROPERTY_USAGE_STORAGE and property.type in _LINK_VALUE_TYPES:
					_enqueue_loaded_value(value.get(property.name))
		return {}

	# Check sizes before duplicating ancestry or enumerating container contents.
	var size: int = value.size() * (2 if value is Dictionary else 1)
	if not _within_budget(size + entry.ancestors.size()):
		return _graph_limit_error()
	for ancestor in entry.ancestors:
		if is_same(value, ancestor):
			return {}
	var ancestors: Array = entry.ancestors.duplicate()
	ancestors.append(value)
	for child: Variant in value:
		_enqueue_loaded_value(child, ancestors)
		if value is Dictionary:
			_enqueue_loaded_value(value[child], ancestors)
	return {}


func _validate_scene_links() -> Dictionary:
	# A placeholder can materialize during editor instantiation. Reject any
	# cycles among loaded instance, inherited, and placeholder edges first.
	var incoming: Dictionary = {}
	for links: Array in _scene_edges.values():
		for target: String in links:
			incoming[target] = int(incoming.get(target, 0)) + 1
	var ready: Array[String] = []
	for source: String in _scene_edges:
		if not incoming.has(source):
			ready.push_back(source)
	var completed := 0
	while not ready.is_empty():
		var source: String = ready.pop_back()
		completed += 1
		for target: String in _scene_edges[source]:
			incoming[target] -= 1
			if incoming[target] == 0:
				ready.push_back(target)
	if completed != _scene_edges.size():
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "Instancing %s would expand a cycle of linked scenes; check its instance placeholders" % _source_path)
	return {}


func _enqueue(path: String) -> bool:
	if not path.is_absolute_path() or _visited.has(path):
		return true
	if _visited.size() == MAX_RESOURCE_PATHS:
		return false
	_visited[path] = true
	_pending.append(path)
	return true


func _is_edited_scene(path: String) -> bool:
	if _edited_path.is_empty():
		return false
	return path == _edited_path or (_directory != null and _directory.is_equivalent(path, _edited_path))


func _cycle_error() -> Dictionary:
	return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "Instancing %s here would create a scene dependency cycle through %s" % [_source_path, _edited_path])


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
