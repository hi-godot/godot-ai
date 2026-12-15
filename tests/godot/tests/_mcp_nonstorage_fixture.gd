@tool
extends Node

var _value: int = 7

func _get_property_list() -> Array[Dictionary]:
	return [{"name": "transient_probe", "type": TYPE_INT, "usage": PROPERTY_USAGE_EDITOR}]

func _get(property: StringName) -> Variant:
	if property == &"transient_probe":
		return _value
	return null

func _set(property: StringName, value: Variant) -> bool:
	if property == &"transient_probe":
		_value = int(value)
		return true
	return false
