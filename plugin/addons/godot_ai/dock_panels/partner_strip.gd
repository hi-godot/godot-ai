@tool
extends PanelContainer

## Dock subpanel: one quiet sponsored line under Clients. The dock decides
## when the moment is right (`present`); this panel decides whether the user
## still wants it.

const Partner := preload("res://addons/godot_ai/partner.gd")
const Palette := preload("res://addons/godot_ai/dock_panels/dock_palette.gd")

signal open_requested

var _text: Label
var _announcing := false
## Last inputs, so the dock can call `present` every frame without re-reading
## Editor Settings each time.
var _last_moment := -1


## Synchronous build, like the other dock panels: tests use a detached dock.
func setup() -> void:
	if _text != null:
		return
	visible = false
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 2)
	add_child(box)

	var top := HBoxContainer.new()
	var tag := Label.new()
	tag.text = "Sponsored"
	tag.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	Palette.tint(tag, Palette.ROLE_MUTED)
	top.add_child(tag)
	var close := Button.new()
	close.flat = true
	close.text = "✕"
	close.tooltip_text = "Hide this for good"
	close.pressed.connect(_on_dismissed)
	top.add_child(close)
	box.add_child(top)

	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 8)
	_text = Label.new()
	_text.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_text.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(_text)
	var more := Button.new()
	more.text = "See How"
	more.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	more.pressed.connect(func() -> void: open_requested.emit())
	row.add_child(more)
	box.add_child(row)
	_frame()


func _notification(what: int) -> void:
	if what == NOTIFICATION_THEME_CHANGED and _text != null:
		_frame()


## A thin outline in the editor's accent color, so the line reads as its own
## box without shouting. Setting an override sends THEME_CHANGED again, so an
## unchanged color must write nothing.
func _frame() -> void:
	var outline := Color(Palette.accent, 0.35)
	if has_theme_stylebox_override("panel"):
		var current := get_theme_stylebox("panel") as StyleBoxFlat
		if current != null and current.border_color == outline:
			return
	var box := StyleBoxFlat.new()
	box.bg_color = Color(Palette.accent, 0.06)
	box.border_color = outline
	box.set_border_width_all(1)
	box.set_corner_radius_all(4)
	box.set_content_margin_all(8)
	add_theme_stylebox_override("panel", box)


## `calm`: connected, a client is set up, and nothing in the dock needs the
## user. `just_updated`: an update finished cleanly in this editor session.
func present(calm: bool, just_updated: bool) -> void:
	var moment := int(calm) + 2 * int(just_updated)
	if moment == _last_moment:
		return
	_last_moment = moment
	var wanted := calm and Partner.ENABLED and not Partner.dismissed() and not Partner.linked()
	if wanted and just_updated and not _announcing and not Partner.announced():
		## Kept for the rest of the session, and never shown again after it.
		_announcing = true
		Partner.mark_announced()
	var text: String = Partner.ANNOUNCEMENT_TEXT if _announcing else Partner.STRIP_TEXT
	if _text.text != text:
		_text.text = text
	if visible != wanted:
		visible = wanted


## The user linked or unlinked the partner: decide again on the next frame.
func choices_changed() -> void:
	_last_moment = -1


func _on_dismissed() -> void:
	Partner.dismiss()
	visible = false
