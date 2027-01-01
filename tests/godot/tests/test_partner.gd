@tool
extends McpTestSuite

## The promises partner.gd makes to users.

const Partner := preload("res://addons/godot_ai/partner.gd")
const StripScript := preload("res://addons/godot_ai/dock_panels/partner_strip.gd")
const TabScript := preload("res://addons/godot_ai/dock_panels/partners_tab.gd")
const EditorHandler := preload("res://addons/godot_ai/handlers/editor_handler.gd")
const KEYS := [
	McpSettings.SETTING_PARTNER_DISMISSED, McpSettings.SETTING_PARTNER_ANNOUNCED,
	McpSettings.SETTING_PARTNER_LINKED, McpSettings.SETTING_PARTNER_AGENT_NOTE,
]

var _saved := {}


func suite_name() -> String:
	return "partner"


func suite_setup(_ctx: Dictionary) -> void:
	var es := EditorInterface.get_editor_settings()
	for key in KEYS:
		if es.has_setting(key):
			_saved[key] = es.get_setting(key)


func setup() -> void:
	for key in KEYS:
		EditorInterface.get_editor_settings().set_setting(key, "")


func suite_teardown() -> void:
	for key in KEYS:
		EditorInterface.get_editor_settings().set_setting(key, _saved.get(key, null))


func _strip() -> StripScript:
	var strip := StripScript.new()
	strip.setup()
	return strip


static func _label_texts(root: Node) -> Array[String]:
	var texts: Array[String] = []
	for child in root.find_children("*", "Label", true, false):
		texts.append((child as Label).text)
	return texts


func test_strip_waits_for_a_calm_moment_and_is_labelled() -> void:
	var strip := _strip()
	strip.present(false, false)
	assert_true(not strip.visible, "hidden while anything needs the user")
	strip.present(true, false)
	assert_true(strip.visible)
	assert_contains(_label_texts(strip), "Sponsored")
	assert_contains(_label_texts(strip), Partner.STRIP_TEXT)
	strip.present(false, false)
	assert_true(not strip.visible, "steps aside again")
	strip.free()


func test_closing_the_strip_is_permanent() -> void:
	var strip := _strip()
	strip.present(true, false)
	strip._on_dismissed()
	assert_true(not strip.visible)
	strip.present(false, false)
	strip.present(true, false)
	assert_true(not strip.visible)
	strip.free()
	var next_session := _strip()
	next_session.present(true, true)
	assert_true(not next_session.visible, "not even after an update")
	next_session.free()


func test_update_line_shows_in_one_session_only() -> void:
	var strip := _strip()
	strip.present(true, true)
	assert_eq(strip._text.text, Partner.ANNOUNCEMENT_TEXT)
	strip.present(false, true)
	strip.present(true, true)
	assert_eq(strip._text.text, Partner.ANNOUNCEMENT_TEXT, "stable within the session")
	strip.free()
	var after_next_update := _strip()
	after_next_update.present(true, true)
	assert_eq(after_next_update._text.text, Partner.STRIP_TEXT)
	after_next_update.free()


func test_agent_hears_nothing_until_linked() -> void:
	var handler := EditorHandler.new(McpLogBuffer.new())
	assert_true(Partner.agent_note().is_empty())
	assert_true(not handler.get_editor_state({}).data.has("art_source"))
	Partner.set_agent_note(true)
	assert_true(Partner.agent_note().is_empty(), "the switch alone is not enough")
	Partner.set_linked(true)
	var note: Dictionary = handler.get_editor_state({}).data.art_source
	assert_eq(note.sponsored, true)
	assert_contains(note.note, "sponsors")
	Partner.set_agent_note(false)
	assert_true(not handler.get_editor_state({}).data.has("art_source"), "off again at once")


func test_linking_hides_the_strip_and_undo_clears_the_note() -> void:
	var strip := _strip()
	strip.present(true, false)
	Partner.set_linked(true)
	strip.choices_changed()
	strip.present(true, false)
	assert_true(not strip.visible)
	strip.free()
	Partner.set_linked(false)
	assert_true(not Partner.agent_note_enabled())


func test_tab_copies_a_step_and_links_only_on_the_users_word() -> void:
	var tab := TabScript.new()
	tab.setup()
	var copied: Array[String] = []
	var opened: Array[String] = []
	tab.copy_text = func(text: String) -> void: copied.append(text)
	tab.open_url = func(url: String) -> void: opened.append(url)
	assert_contains(_label_texts(tab), "Sponsored")
	assert_true(tab._note_toggle.disabled)
	tab.refresh(["codex"])
	tab._on_connect_pressed()
	assert_eq(copied, ["codex mcp add spritefusion --url https://www.spritefusion.com/mcp"])
	assert_eq(opened, [], "copying opens nothing")
	assert_true(not Partner.linked(), "copying is not connecting")
	assert_true(tab._done_btn.visible)
	tab._set_linked(true)
	assert_true(Partner.linked())
	assert_true(not tab._link_section.visible)
	assert_true(tab._note_toggle.button_pressed and not tab._note_toggle.disabled)
	tab.free()


func test_every_client_option_has_something_to_copy_and_a_next_step() -> void:
	for client in Partner.CLIENTS:
		assert_contains(client.copy, Partner.MCP_URL, client.label)
		assert_true(not str(client.next).is_empty(), client.label)
	for url in [Partner.MCP_URL, Partner.SITE_URL, Partner.GUIDE_URL]:
		assert_true(url.begins_with("https://www.spritefusion.com/"), url)
