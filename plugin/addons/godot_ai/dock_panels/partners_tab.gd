@tool
extends VBoxContainer

## "Partners" tab of the settings window: what the sponsor does, a short
## video, and how to link it to the user's own AI client. Godot AI only copies
## text and opens web pages here. Sign-in and credits stay between the user's
## AI client and the partner.

const Partner := preload("res://addons/godot_ai/partner.gd")
const Palette := preload("res://addons/godot_ai/dock_panels/dock_palette.gd")

signal link_changed

var _client_picker: OptionButton
var _connect_btn: Button
var _next_label: Label
var _done_btn: Button
var _link_section: VBoxContainer
var _linked_row: HBoxContainer
var _note_toggle: CheckButton
## Tests replace these so they never touch the clipboard or a browser.
var copy_text: Callable = func(text: String) -> void: DisplayServer.clipboard_set(text)
var open_url: Callable = func(url: String) -> void: OS.shell_open(url)


func setup() -> void:
	if _client_picker != null:
		return
	add_theme_constant_override("separation", 8)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL

	var title_row := HBoxContainer.new()
	var title := Label.new()
	title.text = Partner.NAME
	title.theme_type_variation = &"HeaderSmall"
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	title_row.add_child(title)
	title_row.add_child(_muted("Sponsored", false))
	add_child(title_row)
	add_child(_wrapped(Partner.BLURB))

	var media_row := HFlowContainer.new()
	media_row.add_theme_constant_override("h_separation", 8)
	var video := Button.new()
	video.text = "Watch How It Works" if not Partner.VIDEO_URL.is_empty() else "Video Coming Soon"
	video.tooltip_text = "Opens in your browser."
	video.disabled = Partner.VIDEO_URL.is_empty()
	if Engine.is_editor_hint():
		var theme_icons := EditorInterface.get_editor_theme()
		if theme_icons != null and theme_icons.has_icon("Play", "EditorIcons"):
			video.icon = theme_icons.get_icon("Play", "EditorIcons")
	video.pressed.connect(func() -> void: open_url.call(Partner.VIDEO_URL))
	media_row.add_child(video)
	var site := Button.new()
	site.text = "Visit Website"
	site.tooltip_text = "Opens spritefusion.com in your browser."
	site.pressed.connect(func() -> void: open_url.call(Partner.SITE_URL))
	media_row.add_child(site)
	add_child(media_row)
	add_child(HSeparator.new())

	_link_section = VBoxContainer.new()
	_link_section.add_theme_constant_override("separation", 8)
	add_child(_link_section)
	_link_section.add_child(_wrapped(
		"1. Connect it to your AI client below.\n"
		+ "2. Sign in to Sprite Fusion when asked. It has its own account and paid plans.\n"
		+ "3. Ask your agent for a sprite, such as \"give my player a run animation\"."
	))
	var connect_row := HFlowContainer.new()
	connect_row.add_theme_constant_override("h_separation", 8)
	_client_picker = OptionButton.new()
	for client in Partner.CLIENTS:
		_client_picker.add_item(client.label)
	_client_picker.item_selected.connect(func(_index: int) -> void: _reset_next_step())
	connect_row.add_child(_client_picker)
	_connect_btn = Button.new()
	_connect_btn.text = "Copy Setup Step"
	_connect_btn.tooltip_text = "Copies the command or address for this client. Godot AI doesn't run it or change your client's settings."
	_connect_btn.pressed.connect(_on_connect_pressed)
	connect_row.add_child(_connect_btn)
	_link_section.add_child(connect_row)
	_next_label = _wrapped("")
	_next_label.visible = false
	_link_section.add_child(_next_label)
	_done_btn = Button.new()
	_done_btn.text = "I've Connected It"
	_done_btn.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	_done_btn.visible = false
	_done_btn.pressed.connect(_set_linked.bind(true))
	_link_section.add_child(_done_btn)

	_linked_row = HBoxContainer.new()
	var linked_label := Label.new()
	linked_label.text = "Connected to your AI client"
	linked_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	Palette.tint(linked_label, Palette.ROLE_OK)
	_linked_row.add_child(linked_label)
	var unlink := Button.new()
	unlink.text = "Undo"
	unlink.tooltip_text = "Forgets this here. To disconnect fully, also remove spritefusion from your AI client."
	unlink.pressed.connect(_set_linked.bind(false))
	_linked_row.add_child(unlink)
	add_child(_linked_row)

	add_child(HSeparator.new())
	_note_toggle = CheckButton.new()
	_note_toggle.text = "Let my agent suggest Sprite Fusion"
	_note_toggle.toggled.connect(func(pressed: bool) -> void: Partner.set_agent_note(pressed))
	add_child(_note_toggle)
	add_child(_muted("Stays off until you connect it. When it's on, your agent knows it can use Sprite Fusion for pixel art you ask for, and that it's a sponsor.", true))
	refresh([])


## Re-read the saved choices, and preselect a client that is already set up.
func refresh(configured_client_ids: Array) -> void:
	var is_linked := Partner.linked()
	_link_section.visible = not is_linked
	_linked_row.visible = is_linked
	_note_toggle.disabled = not is_linked
	_note_toggle.set_pressed_no_signal(Partner.agent_note_enabled())
	if _next_label.visible:
		return
	for index in Partner.CLIENTS.size():
		for id in Partner.CLIENTS[index].ids:
			if id in configured_client_ids:
				_client_picker.select(index)
				return


func _on_connect_pressed() -> void:
	var client: Dictionary = Partner.CLIENTS[maxi(_client_picker.selected, 0)]
	copy_text.call(client.copy)
	if client.get("guide", false):
		open_url.call(Partner.GUIDE_URL)
	_next_label.text = client.next
	_next_label.visible = true
	_done_btn.visible = true


func _reset_next_step() -> void:
	_next_label.visible = false
	_done_btn.visible = false


func _set_linked(value: bool) -> void:
	Partner.set_linked(value)
	_reset_next_step()
	refresh([])
	link_changed.emit()


static func _wrapped(text: String) -> Label:
	var label := Label.new()
	label.text = text
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	return label


static func _muted(text: String, wrap: bool) -> Label:
	var label := _wrapped(text) if wrap else Label.new()
	label.text = text
	Palette.tint(label, Palette.ROLE_MUTED)
	return label
