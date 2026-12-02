@tool
extends RefCounted

const VariantSerializer := preload("res://addons/godot_ai/utils/variant_serializer.gd")

## Read-only animation introspection + shared value-coercion / serialization.
##
## Holds:
##   - Static helpers used by both the write handler (track building, simple
##     composer) and the preset module (target/property resolution).
##   - Instance methods that back the read MCP ops: animation_list,
##     animation_get, animation_validate.
##
## The instance methods need the handler to resolve players / animations.
## To keep that without introducing a RefCounted cycle (the handler holds a
## strong ref to this module via `_values`), the back-pointer is a WeakRef.
## When the handler is freed during plugin teardown, _h() returns null and
## the (no-longer-routable) calls short-circuit to a generic editor-not-ready
## error — matches the dispatcher already being torn down at that point.


const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const PropertyErrors := preload("res://addons/godot_ai/handlers/_property_errors.gd")
const _INT64_LIMIT := 9223372036854775808.0


const _NAMED_TRANSITIONS := {
	"linear": 1.0,
	"ease_in": 2.0,
	"ease_out": 0.5,
	"ease_in_out": -2.0,
}

## Component letters accepted on each aggregate base type, paired with the
## scalar Variant type the component resolves to. A subpath like `position:y`
## on a Vector3 maps to TYPE_FLOAT; on a Vector3i it maps to TYPE_INT.
const _SUBPATH_COMPONENTS := {
	TYPE_VECTOR2: ["xy", TYPE_FLOAT],
	TYPE_VECTOR3: ["xyz", TYPE_FLOAT],
	TYPE_VECTOR4: ["xyzw", TYPE_FLOAT],
	TYPE_QUATERNION: ["xyzw", TYPE_FLOAT],
	TYPE_COLOR: ["rgba", TYPE_FLOAT],
	TYPE_VECTOR2I: ["xy", TYPE_INT],
	TYPE_VECTOR3I: ["xyz", TYPE_INT],
	TYPE_VECTOR4I: ["xyzw", TYPE_INT],
}


var _handler_weak: WeakRef


func _init(handler) -> void:
	_handler_weak = weakref(handler)


func _h():
	return _handler_weak.get_ref()


# ============================================================================
# animation_list  (read)
# ============================================================================

func list_animations(params: Dictionary) -> Dictionary:
	var player_path: String = params.get("player_path", "")

	if player_path.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: player_path")

	var handler = _h()
	if handler == null:
		return ErrorCodes.make_not_ready(
			ErrorCodes.SUB_EDITOR_UNAVAILABLE,
			"AnimationHandler not available", false)
	var resolved: Dictionary = handler._resolve_player_read(player_path)
	if resolved.has("error"):
		return resolved
	var player: AnimationPlayer = resolved.player

	var animations: Array[Dictionary] = []
	for lib_name in player.get_animation_library_list():
		var lib: AnimationLibrary = player.get_animation_library(lib_name)
		for anim_name in lib.get_animation_list():
			var anim: Animation = lib.get_animation(anim_name)
			var display_name: String = anim_name if lib_name == "" else "%s/%s" % [lib_name, anim_name]
			animations.append({
				"name": display_name,
				"length": anim.length,
				"loop_mode": loop_mode_to_string(anim.loop_mode),
				"track_count": anim.get_track_count(),
			})

	return {
		"data": {
			"player_path": player_path,
			"animations": animations,
			"libraries": handler.library_metadata(player),
			"autoplay": String(player.autoplay),
			"count": animations.size(),
		}
	}


# ============================================================================
# animation_get  (read)
# ============================================================================

func get_animation(params: Dictionary) -> Dictionary:
	var player_path: String = params.get("player_path", "")
	var anim_name: String = params.get("animation_name", "")

	if player_path.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: player_path")
	if anim_name.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: animation_name")

	var handler = _h()
	if handler == null:
		return ErrorCodes.make_not_ready(
			ErrorCodes.SUB_EDITOR_UNAVAILABLE,
			"AnimationHandler not available", false)
	var resolved: Dictionary = handler._resolve_player_read(player_path)
	if resolved.has("error"):
		return resolved
	var player: AnimationPlayer = resolved.player

	var anim_resolved: Dictionary = handler._resolve_animation(player, anim_name)
	if anim_resolved.has("error"):
		return anim_resolved
	var anim: Animation = anim_resolved.animation

	var tracks: Array[Dictionary] = []
	for i in anim.get_track_count():
		var track_type := anim.track_get_type(i)
		var type_name := track_type_to_string(track_type)
		var keys: Array[Dictionary] = []
		for k in anim.track_get_key_count(i):
			var key_val = anim.track_get_key_value(i, k)
			var key := {
				"time": anim.track_get_key_time(i, k),
				"value": serialize_value(key_val),
				"transition": anim.track_get_key_transition(i, k),
			}
			if track_type == Animation.TYPE_BEZIER:
				var incoming := anim.bezier_track_get_key_in_handle(i, k)
				var outgoing := anim.bezier_track_get_key_out_handle(i, k)
				key["scalar_value"] = serialize_value(anim.bezier_track_get_key_value(i, k))
				key["in_handle"] = serialize_value([incoming.x, incoming.y])
				key["out_handle"] = serialize_value([outgoing.x, outgoing.y])
			keys.append(key)
		tracks.append({
			"index": i,
			"type": type_name,
			"path": str(anim.track_get_path(i)),
			"interpolation": interp_to_string(anim.track_get_interpolation_type(i)),
			"key_count": keys.size(),
			"keys": keys,
		})

	return {
		"data": {
			"player_path": player_path,
			"name": anim_name,
			"length": anim.length,
			"loop_mode": loop_mode_to_string(anim.loop_mode),
			"track_count": anim.get_track_count(),
			"tracks": tracks,
		}
	}


# ============================================================================
# animation_validate  (read-only)
# ============================================================================

func validate_animation(params: Dictionary) -> Dictionary:
	var player_path: String = params.get("player_path", "")
	var anim_name: String = params.get("animation_name", "")

	if player_path.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: player_path")
	if anim_name.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: animation_name")

	var handler = _h()
	if handler == null:
		return ErrorCodes.make_not_ready(
			ErrorCodes.SUB_EDITOR_UNAVAILABLE,
			"AnimationHandler not available", false)
	var resolved: Dictionary = handler._resolve_player_read(player_path)
	if resolved.has("error"):
		return resolved
	var player: AnimationPlayer = resolved.player

	if not player.has_animation(anim_name):
		return ErrorCodes.make(ErrorCodes.PROPERTY_NOT_ON_CLASS,
			"Animation '%s' not found on player at %s" % [anim_name, player_path])

	var anim: Animation = player.get_animation(anim_name)

	var root_node := player_root_node(player)

	var broken_tracks: Array[Dictionary] = []
	var valid_count := 0

	for i in anim.get_track_count():
		var track_path_str := str(anim.track_get_path(i))
		# Split on the FIRST colon (node↔property boundary), not the last.
		# Godot's get_node_or_null strips the ":property" tail natively, so
		# the valid/broken classification is the same either way — but for
		# BROKEN tracks the broken_tracks[].node_path field is what callers
		# read to diagnose the missing node, and rfind would surface
		# "MissingTarget:modulate" instead of "MissingTarget" for subpath
		# tracks like the "Target:modulate:a" shape preset_fade emits.
		var colon := track_path_str.find(":")
		var node_part: String
		if colon >= 0:
			node_part = track_path_str.substr(0, colon)
		else:
			node_part = track_path_str

		var target_node: Node = null
		if root_node != null:
			target_node = root_node.get_node_or_null(node_part)

		if target_node == null:
			broken_tracks.append({
				"index": i,
				"path": track_path_str,
				"type": track_type_to_string(anim.track_get_type(i)),
				"issue": "node_not_found",
				"node_path": node_part,
			})
		else:
			valid_count += 1

	return {
		"data": {
			"player_path": player_path,
			"animation_name": anim_name,
			"track_count": anim.get_track_count(),
			"valid_count": valid_count,
			"broken_count": broken_tracks.size(),
			"broken_tracks": broken_tracks,
			"valid": broken_tracks.is_empty(),
		}
	}


# ============================================================================
# Static helpers — shared with handler + presets
# ============================================================================

## Resolve the effective root node an AnimationPlayer animates against.
## Falls back to the player's parent when the explicit root_node NodePath is
## empty or unresolvable. Returns null when the player isn't in the tree.
##
## Mirrors the resolution Godot does at playback time so the validator,
## preset target resolver, and track-property coercer all see the same root.
static func player_root_node(player: AnimationPlayer) -> Node:
	if not player.is_inside_tree():
		return null
	var rn := player.root_node
	if rn != NodePath():
		var n := player.get_node_or_null(rn)
		if n != null:
			return n
	return player.get_parent()


## Resolve a track_path's target property type once, so callers coercing many
## keyframes avoid walking `get_property_list()` on every one. Returns:
##   {pass_through: true}                   — no resolution / authoring-time
##   {prop_type, prop_name, resource_target, component_base_type} — coercion context
##   {error: msg}                           — invalid path on an existing target
##
## As in the animation mixer, follow consecutive Resource-valued properties,
## then use the remaining property name and optional scalar component on the
## final target. The auto-create flow supplies the player's future parent.
static func resolve_track_prop_context(track_path: String, player: AnimationPlayer, override_root_node: Node = null) -> Dictionary:
	var parts := track_path.split(":", true)
	if parts.size() < 2:
		return {"error": "Track path has no property: '%s'" % track_path}
	for index in range(1, parts.size()):
		if parts[index].is_empty():
			return {"error": "Track path has an empty property segment: '%s'" % track_path}

	# Playback resolves an absolute path from the scene tree root, which in the
	# editor is the editor's own UI rather than the edited scene.
	if NodePath(track_path).is_absolute():
		return {"error": "Track path must be relative to AnimationPlayer.root_node, not absolute: '%s'" % track_path}
	var root_node: Node = override_root_node
	if root_node == null:
		root_node = player_root_node(player)
	if root_node == null:
		return _unresolved_track_context(parts, track_path)

	var target: Object = root_node.get_node_or_null(NodePath(track_path))
	if target == null:
		# Target node isn't in the scene yet — authoring-time path. Pass through.
		return _unresolved_track_context(parts, track_path)
	var scene_root := EditorInterface.get_edited_scene_root()
	if McpScenePath.from_node(target as Node, scene_root).is_empty():
		return {"error": "Track path '%s' must resolve inside the edited scene" % track_path}

	for index in range(1, parts.size()):
		var name := StringName(parts[index])
		var property := _track_property(target, name)
		if property.is_empty():
			return {"error": "%s (track path: '%s')" % [PropertyErrors.build_message(target, name), track_path]}
		var protected_error := _protected_track_property_error(target, property, track_path)
		if not protected_error.is_empty():
			return {"error": protected_error}
		var prop_type: int = property.type
		if index == parts.size() - 1:
			return _track_property_context(target, property, prop_type, track_path)

		if prop_type == TYPE_OBJECT or prop_type == TYPE_NIL:
			var holder: Variant = target.get(name)
			if holder is Script:
				return {"error": "Track path '%s' must not reach into a Script resource" % track_path}
			if holder is Resource:
				target = holder
				continue
			# Playback follows a Node-valued property too (get_indexed), so keep
			# walking through it and check each later property on its real owner.
			if holder is Node:
				if McpScenePath.from_node(holder, scene_root).is_empty():
					return {"error": "Track path '%s' reaches a node outside the edited scene through '%s'" % [track_path, name]}
				target = holder
				continue
			if holder == null:
				return {"error": "Resource property '%s' is null in track path '%s'; assign the resource first" % [name, track_path]}
			if prop_type == TYPE_NIL:
				prop_type = typeof(holder)

		if index == parts.size() - 2:
			var component_type := subpath_component_type(prop_type, parts[index + 1])
			if component_type != TYPE_NIL:
				return _track_property_context(target, property, component_type, track_path, prop_type)
		if not target is Resource:
			# Retain existing authoring support for uncommon node subpaths (such
			# as a key inside a Dictionary property). Playback resolves the rest
			# with indexed access, which can reach an object through a container
			# entry; refuse that rather than check each container type.
			for depth in range(index + 1, parts.size()):
				var reached: Variant = target.get_indexed(NodePath(":".join(parts.slice(index, depth))))
				if reached is Object:
					return {"error": "Track path '%s' must not reach an object through a container entry" % track_path}
			return _unresolved_track_context(parts.slice(index), track_path)
		return {"error": "Expected a resource property or a known scalar component after '%s' in track path '%s'" % [name, track_path]}
	return {"error": "Track path has no writable property: '%s'" % track_path}


## Properties a track may never key, because playing the animation in the
## editor sets them with no undo. Other tools refuse the same properties
## (`resource_handler.gd` refuses `script` and `resource_path`).
const _PROTECTED_TRACK_PROPERTIES: Array[StringName] = [&"script"]
const _PROTECTED_RESOURCE_TRACK_PROPERTIES: Array[StringName] = [
	&"resource_path", &"resource_name", &"resource_local_to_scene", &"resource_scene_unique_id",
]
## A file-hinted property holds a path, and its setter may load whatever that
## path names (for example `CompressedTexture2D.load_path`).
const _FILE_PATH_HINTS: Array[int] = [
	PROPERTY_HINT_FILE, PROPERTY_HINT_DIR, PROPERTY_HINT_GLOBAL_FILE, PROPERTY_HINT_GLOBAL_DIR,
	PROPERTY_HINT_SAVE_FILE, PROPERTY_HINT_GLOBAL_SAVE_FILE, PROPERTY_HINT_FILE_PATH,
]


## Pass-through for a track whose target cannot be resolved yet. Without an
## owner to inspect, refuse every protected name, including the resource
## identity names a resolved Node may legitimately use as script variables.
static func _unresolved_track_context(parts: PackedStringArray, track_path: String) -> Dictionary:
	for index in range(1, parts.size()):
		var segment := StringName(parts[index])
		if segment in _PROTECTED_TRACK_PROPERTIES or segment in _PROTECTED_RESOURCE_TRACK_PROPERTIES:
			return {"error": "Property '%s' cannot be animated (track path: '%s')" % [segment, track_path]}
	return {"pass_through": true}


static func _protected_track_property_error(target: Object, property: Dictionary, track_path: String) -> String:
	var name: StringName = property.name
	if name in _PROTECTED_TRACK_PROPERTIES or (target is Resource and name in _PROTECTED_RESOURCE_TRACK_PROPERTIES):
		return "Property '%s' cannot be animated (track path: '%s')" % [name, track_path]
	if int(property.get("hint", PROPERTY_HINT_NONE)) in _FILE_PATH_HINTS:
		return "Property '%s' holds a file path and cannot be animated (track path: '%s')" % [name, track_path]
	return ""


static func _track_property(target: Object, name: StringName) -> Dictionary:
	for property: Dictionary in target.get_property_list():
		var usage: int = property.usage
		if property.name == name and not usage & (PROPERTY_USAGE_CATEGORY | PROPERTY_USAGE_GROUP | PROPERTY_USAGE_SUBGROUP):
			return property
	return {}


static func _track_property_context(target: Object, property: Dictionary, prop_type: int, track_path: String, component_base_type: int = TYPE_NIL) -> Dictionary:
	var resource_target := target is Resource
	if resource_target:
		var name: StringName = property.name
		var native_class := target.get_class()
		var native_getter := ClassDB.class_get_property_getter(native_class, name)
		if (int(property.usage) & PROPERTY_USAGE_READ_ONLY) or (not native_getter.is_empty() and ClassDB.class_get_property_setter(native_class, name).is_empty()):
			return {"error": "Property '%s' is read-only in track path '%s'" % [name, track_path]}
		if prop_type == TYPE_NIL:
			prop_type = typeof(target.get(name))
	return {"prop_type": prop_type, "prop_name": track_path, "resource_target": resource_target, "component_base_type": component_base_type}


## Map a `property:sub` subpath to its scalar component type. Returns
## TYPE_NIL when the base type / subkey pair isn't one we recognise —
## callers pass-through in that case rather than mis-coerce.
static func subpath_component_type(base_type: int, sub: String) -> int:
	var entry = _SUBPATH_COMPONENTS.get(base_type)
	if entry == null or sub.length() != 1:
		return TYPE_NIL
	return entry[1] if (entry[0] as String).contains(sub) else TYPE_NIL


static func coerce_with_context(value: Variant, ctx: Dictionary) -> Dictionary:
	if ctx.get("pass_through", false):
		return {"ok": value}
	# Integer-vector components narrow to signed 32 bits when the mixer writes
	# them back to the resource, even though the key itself stores an int64.
	if ctx.resource_target and ctx.prop_type == TYPE_INT and ctx.component_base_type != TYPE_NIL and (value is int or value is float):
		if value < McpJsonValues.INT32_MIN or value > McpJsonValues.INT32_MAX:
			return {"error": "Expected a value in the signed 32-bit range for '%s'" % ctx.prop_name}
	if ctx.resource_target and value is float:
		if not is_finite(value):
			return {"error": "Expected a finite %s value for '%s'" % [type_string(ctx.prop_type), ctx.prop_name]}
		if ctx.prop_type == TYPE_INT and (value < -_INT64_LIMIT or value >= _INT64_LIMIT or floorf(value) != value):
			return {"error": "Expected an integral value in the int64 range for '%s'" % ctx.prop_name}
	var result := coerce_for_type(value, ctx.prop_type, ctx.prop_name)
	if result.has("error") or not ctx.resource_target or ctx.prop_type == TYPE_NIL:
		return result
	var converted: Variant = result.ok
	if ctx.prop_type == TYPE_OBJECT and converted == null:
		return result
	if typeof(converted) != ctx.prop_type or not _is_finite_track_value(converted):
		return {"error": "Expected a finite %s value for '%s'" % [type_string(ctx.prop_type), ctx.prop_name]}
	return result


static func _is_finite_track_value(value: Variant) -> bool:
	match typeof(value):
		TYPE_FLOAT:
			return is_finite(Vector2(value, 0.0).x)
		TYPE_VECTOR2, TYPE_VECTOR3, TYPE_VECTOR4:
			return value.is_finite()
		TYPE_COLOR:
			return is_finite(value.r) and is_finite(value.g) and is_finite(value.b) and is_finite(value.a)
	return true


## A rotation slerp can consume: all components finite and unit length within
## float32 precision. Guards the normalization path against a scaled result
## that is zero, infinite, or NaN.
static func _is_usable_rotation(quat: Quaternion) -> bool:
	if not is_finite(quat.x) or not is_finite(quat.y) or not is_finite(quat.z) or not is_finite(quat.w):
		return false
	return absf(quat.length() - 1.0) <= 0.001


## Coerce a single value to the given Godot variant type. Returns
## {"ok": coerced} or {"error": msg}. Unknown types pass through.
static func coerce_for_type(value: Variant, prop_type: int, prop_name: String) -> Dictionary:
	match prop_type:
		TYPE_COLOR:
			## Canonical strict parser (#714): same shapes as every other
			## color-accepting handler, including [r,g,b(,a)] arrays.
			var col = McpJsonValues.parse_color(value)
			if col != null:
				return {"ok": col}
			return {"error": "Cannot coerce value to Color for property '%s' (expected \"#rrggbb(aa)\"/named string, {r,g,b[,a]}, [r,g,b(,a)], or Color)" % prop_name}
		TYPE_VECTOR2:
			var v2 = McpJsonValues.parse_vector2(value)
			if v2 != null:
				return {"ok": v2}
			return {"error": "Cannot coerce value to Vector2 for property '%s' (expected {x,y}, [x,y], or Vector2)" % prop_name}
		TYPE_VECTOR3:
			var v3 = McpJsonValues.parse_vector3(value)
			if v3 != null:
				return {"ok": v3}
			return {"error": "Cannot coerce value to Vector3 for property '%s' (expected {x,y,z}, [x,y,z], or Vector3)" % prop_name}
		TYPE_FLOAT:
			## Canonical scalar parser (#964): int/float passthrough plus
			## strictly-numeric strings. Null falls through to the generic
			## passthrough below, matching the old behavior for garbage.
			var parsed: Variant = McpJsonValues.parse_float(value)
			if parsed != null:
				return {"ok": parsed}
		TYPE_INT:
			if value is float or value is int:
				return {"ok": int(value)}
		TYPE_BOOL:
			if value is int or value is float or value is bool:
				return {"ok": bool(value)}
		TYPE_VECTOR3I:
			var v3i = McpJsonValues.parse_vector3i(value)
			if v3i != null:
				return {"ok": v3i}
			return {"error": "Cannot coerce value to Vector3i for property '%s' (expected {x,y,z}, [x,y,z], or Vector3i; components must be finite and within int32 range)" % prop_name}
		TYPE_QUATERNION:
			var quat = McpJsonValues.parse_quaternion(value)
			if quat == null:
				return {"error": "Cannot coerce value to Quaternion for property '%s' (expected {x,y,z,w}, [x,y,z,w], or Quaternion; components must be finite)" % prop_name}
			## Rotation contract at the animation boundary: AnimationPlayer
			## slerps quaternions, and a non-unit one makes
			## value_track_interpolate emit a normalization error and return
			## identity. Normalize valid nonzero rotations so stored tracks are
			## usable; only an exactly zero-length quaternion is refused.
			## Scale by the largest component before measuring: components are
			## float32, so squaring one near the type's maximum overflows to
			## INF (normalized() then returns (0,0,0,0)), while squaring a tiny
			## nonzero one underflows to zero and misreads as zero-length.
			var largest := maxf(maxf(absf(quat.x), absf(quat.y)), maxf(absf(quat.z), absf(quat.w)))
			if largest == 0.0:
				return {"error": "Cannot coerce value to Quaternion for property '%s': zero-length quaternion is not a rotation" % prop_name}
			var normalized := Quaternion(
				quat.x / largest, quat.y / largest, quat.z / largest, quat.w / largest
			).normalized()
			## Validate the result instead of trusting the arithmetic: an
			## unusable rotation must fail here, not reach slerp as zero.
			if not _is_usable_rotation(normalized):
				return {"error": "Cannot coerce value to Quaternion for property '%s': components cannot be normalized to a usable rotation" % prop_name}
			return {"ok": normalized}
		TYPE_BASIS:
			var basis = McpJsonValues.parse_basis(value)
			if basis != null:
				return {"ok": basis}
			return {"error": "Cannot coerce value to Basis for property '%s' (expected {x,y,z} axis vectors, a 3x3 nested array, or Basis)" % prop_name}
		TYPE_TRANSFORM3D:
			var xform = McpJsonValues.parse_transform3d(value)
			if xform != null:
				return {"ok": xform}
			return {"error": "Cannot coerce value to Transform3D for property '%s' (expected {basis,origin}, {position,rotation_degrees?,scale?}, or Transform3D)" % prop_name}
		TYPE_RECT2:
			var rect = McpJsonValues.parse_rect2(value)
			if rect != null:
				return {"ok": rect}
			return {"error": "Cannot coerce value to Rect2 for property '%s' (expected {position,size}, [x,y,w,h], or Rect2)" % prop_name}
		TYPE_AABB:
			var aabb = McpJsonValues.parse_aabb(value)
			if aabb != null:
				return {"ok": aabb}
			return {"error": "Cannot coerce value to AABB for property '%s' (expected {position,size}, [x,y,z,w,h,d], or AABB)" % prop_name}
		TYPE_NODE_PATH:
			var node_path = McpJsonValues.parse_node_path(value)
			if node_path != null:
				return {"ok": node_path}
			return {"error": "Cannot coerce value to NodePath for property '%s' (expected a string path)" % prop_name}
		TYPE_STRING_NAME:
			var string_name = McpJsonValues.parse_string_name(value)
			if string_name != null:
				return {"ok": string_name}
			return {"error": "Cannot coerce value to StringName for property '%s' (expected a string)" % prop_name}
	return {"ok": value}


# ============================================================================
# Static helpers — parsing + serializing
# ============================================================================

## Parse a transition value: named string or raw float.
## Named values live in `_NAMED_TRANSITIONS` so the mapping has a single source.
static func parse_transition(v: Variant) -> float:
	if v is float or v is int:
		return float(v)
	if v is String:
		var key: String = (v as String).to_lower()
		if _NAMED_TRANSITIONS.has(key):
			return float(_NAMED_TRANSITIONS[key])
	return 1.0


## Map an Animation.TrackType enum to a stable string. Unknown types report
## as "unknown" rather than being silently coerced to "method" — callers that
## only produce value/method tracks can ignore the others; clients that want
## to round-trip bezier/audio/etc. get an honest label to key off.
static func track_type_to_string(track_type: int) -> String:
	match track_type:
		Animation.TYPE_VALUE: return "value"
		Animation.TYPE_METHOD: return "method"
		Animation.TYPE_POSITION_3D: return "position_3d"
		Animation.TYPE_ROTATION_3D: return "rotation_3d"
		Animation.TYPE_SCALE_3D: return "scale_3d"
		Animation.TYPE_BLEND_SHAPE: return "blend_shape"
		Animation.TYPE_BEZIER: return "bezier"
		Animation.TYPE_AUDIO: return "audio"
		Animation.TYPE_ANIMATION: return "animation"
		_: return "unknown"


static func loop_mode_to_string(mode: int) -> String:
	match mode:
		Animation.LOOP_LINEAR: return "linear"
		Animation.LOOP_PINGPONG: return "pingpong"
		_: return "none"


static func interp_to_string(mode: int) -> String:
	match mode:
		Animation.INTERPOLATION_NEAREST: return "nearest"
		Animation.INTERPOLATION_CUBIC: return "cubic"
		_: return "linear"


## Convert a Godot Variant to a JSON-safe value.
static func serialize_value(value: Variant) -> Variant:
	## Delegates to the shared serializer (#714) — the drifted private copy
	## stringified rotation_3d keyframe Quaternions into opaque text where
	## McpVariantSerializer emits the {x,y,z,w} dict callers can round-trip
	## (it also NaN/Inf-guards floats, matching the wire contract).
	return VariantSerializer.serialize(value)
