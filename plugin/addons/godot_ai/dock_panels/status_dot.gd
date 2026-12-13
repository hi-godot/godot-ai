@tool
extends Control

## Status marker for the dock: a color and a shape.
##
## The dock's status squares carried state by color alone (pure green, amber,
## red, grey), which a color-blind user cannot tell apart and which the Light
## theme washed out. Each state here has its own silhouette as well, and the
## color comes from the editor theme through the palette:
##
##   NEUTRAL  hollow ring         nothing to report
##   PENDING  ring with a center  working, not settled
##   OK       disc with a check
##   WARNING  triangle with a bar
##   ERROR    square with a cross
##
## Drawn rather than taken from the editor's Status* icons, so the marker
## uses exactly the palette color the neighbouring text uses and scales with
## the editor.

const Palette := preload("res://addons/godot_ai/dock_panels/dock_palette.gd")

enum State { NEUTRAL, PENDING, OK, WARNING, ERROR }

var state: int = State.NEUTRAL:
	set(value):
		if state == value:
			return
		state = value
		queue_redraw()

## The palette color of the current state. Read-only: set `state`.
var color: Color:
	get:
		return Palette.color_for(role_for(state))


func _init(logical_size: float = 12.0) -> void:
	var scale := EditorInterface.get_editor_scale() if Engine.is_editor_hint() else 1.0
	custom_minimum_size = Vector2(logical_size, logical_size) * scale
	mouse_filter = Control.MOUSE_FILTER_PASS


static func role_for(dot_state: int) -> StringName:
	match dot_state:
		State.OK:
			return Palette.ROLE_OK
		State.PENDING, State.WARNING:
			return Palette.ROLE_WARNING
		State.ERROR:
			return Palette.ROLE_ERROR
	return Palette.ROLE_MUTED


func _notification(what: int) -> void:
	if what == NOTIFICATION_THEME_CHANGED:
		queue_redraw()


func _draw() -> void:
	var side := minf(size.x, size.y)
	var center := size / 2.0
	var radius := side / 2.0
	var stroke := maxf(side / 7.0, 1.0)
	var fill := color
	## The glyph inside a filled shape takes whichever of black or white
	## reads against the fill.
	var ink := Color(0, 0, 0, 0.85) if fill.get_luminance() > 0.45 else Color(1, 1, 1, 0.95)
	match state:
		State.OK:
			draw_circle(center, radius, fill, true, -1.0, true)
			draw_polyline(PackedVector2Array([
				center + Vector2(-0.45, 0.02) * radius,
				center + Vector2(-0.12, 0.36) * radius,
				center + Vector2(0.46, -0.32) * radius,
			]), ink, stroke, true)
		State.WARNING:
			draw_colored_polygon(PackedVector2Array([
				center + Vector2(0, -radius),
				center + Vector2(radius, radius * 0.86),
				center + Vector2(-radius, radius * 0.86),
			]), fill)
			draw_line(center + Vector2(0, -0.38) * radius, center + Vector2(0, 0.22) * radius, ink, stroke, true)
			draw_circle(center + Vector2(0, 0.56) * radius, stroke * 0.6, ink, true, -1.0, true)
		State.ERROR:
			draw_rect(Rect2(center - Vector2(radius, radius) * 0.9, Vector2(side, side) * 0.9), fill)
			var arm := radius * 0.42
			draw_line(center - Vector2(arm, arm), center + Vector2(arm, arm), ink, stroke, true)
			draw_line(center + Vector2(-arm, arm), center + Vector2(arm, -arm), ink, stroke, true)
		State.PENDING:
			draw_arc(center, radius - stroke / 2.0, 0.0, TAU, 32, fill, stroke, true)
			draw_circle(center, radius * 0.34, fill, true, -1.0, true)
		_:
			draw_arc(center, radius - stroke / 2.0, 0.0, TAU, 32, fill, stroke, true)
