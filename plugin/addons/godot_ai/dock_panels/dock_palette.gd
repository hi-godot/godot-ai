@tool
extends RefCounted

## Colors for the dock and its settings window, read from the editor theme.
##
## The dock used fixed colors (0.7 grey, 0.95 near-white, pure red and green)
## that were chosen against the dark theme and washed out on Light: the
## section header was invisible and muted text unreadable. The editor theme
## already publishes a semantic set that it darkens or lightens per preset,
## so every role here maps to one of those.
##
## Roles, not raw colors, are what a control keeps: `tint()` records the role
## on the control, and `retint()` re-applies every recorded role after the
## theme changes, so no call site has to remember to restyle itself.

const ROLE_MUTED := &"muted"
const ROLE_OK := &"ok"
const ROLE_WARNING := &"warning"
const ROLE_ERROR := &"error"
const ROLE_ACCENT := &"accent"

const _TINT_META := &"godot_ai_tint"

## Defaults are the dark preset's values, used outside the editor and until
## the first `sync()`.
static var muted := Color(1, 1, 1, 0.65)
static var ok := Color("73f280")
static var warning := Color("d4c79e")
static var error := Color("ff786b")
static var accent := Color("569eff")


## Reads the editor theme into the palette. Returns true when a color
## changed, which is the caller's cue to `retint()`.
static func sync(theme: Theme = null) -> bool:
	if theme == null:
		if not Engine.is_editor_hint():
			return false
		theme = EditorInterface.get_editor_theme()
	if theme == null:
		return false
	var before := [muted, ok, warning, error, accent]
	muted = _editor_color(theme, "font_readonly_color", muted)
	ok = _editor_color(theme, "success_color", ok)
	warning = _editor_color(theme, "warning_color", warning)
	error = _editor_color(theme, "error_color", error)
	accent = _editor_color(theme, "accent_color", accent)
	return before != [muted, ok, warning, error, accent]


static func _editor_color(theme: Theme, name: String, fallback: Color) -> Color:
	return theme.get_color(name, "Editor") if theme.has_color(name, "Editor") else fallback


static func color_for(role: StringName) -> Color:
	match role:
		ROLE_OK:
			return ok
		ROLE_WARNING:
			return warning
		ROLE_ERROR:
			return error
		ROLE_ACCENT:
			return accent
	return muted


## Colors `control`'s text by role. Safe to call every frame: Godot's
## `add_theme_color_override` has no same-value short-circuit and re-sends
## NOTIFICATION_THEME_CHANGED on every call (#1121), so an unchanged tint
## writes nothing.
static func tint(control: Control, role: StringName) -> void:
	var color := color_for(role)
	if control.get_meta(_TINT_META, &"") != role:
		control.set_meta(_TINT_META, role)
	if (
		not control.has_theme_color_override("font_color")
		or control.get_theme_color("font_color") != color
	):
		control.add_theme_color_override("font_color", color)


## Returns `control` to the theme's own text color.
static func clear_tint(control: Control) -> void:
	if control.has_meta(_TINT_META):
		control.remove_meta(_TINT_META)
	if control.has_theme_color_override("font_color"):
		control.remove_theme_color_override("font_color")


static func role_of(control: Control) -> StringName:
	return control.get_meta(_TINT_META, &"")


## Re-applies every tint under `root` from the current palette. Walks
## internal children too, so content inside a child Window is covered.
static func retint(root: Node) -> void:
	if root is Control and root.has_meta(_TINT_META):
		tint(root, root.get_meta(_TINT_META))
	for child in root.get_children(true):
		retint(child)
