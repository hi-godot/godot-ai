@tool
extends RefCounted

## The one sponsored partner this release features, and the user's choices
## about it. Everything partner-specific lives here: setting ENABLED to false
## removes the dock strip, the Partners tab and the agent note together, while
## `sprite_import` stays because it works with art from anywhere.
##
## House rules, covered by tests/godot/tests/test_partner.gd:
##   * Every surface says "Sponsored".
##   * Closing the strip is permanent for this campaign.
##   * The agent hears about the partner only after the user links it.
##   * Nothing here contacts the partner, runs a command, edits a client's
##     configuration, or records telemetry. Links open in the browser.

const Settings := preload("res://addons/godot_ai/utils/settings.gd")

const ENABLED := true
## Change this for a new campaign: it re-arms the strip for users who closed
## an earlier one.
const CAMPAIGN := "sprite-fusion-1"
const NAME := "Sprite Fusion"
const BLURB := "Make pixel art sprites and animations by asking your AI agent. Godot AI then brings them into your scene, ready to play."
const STRIP_TEXT := "Make pixel art with Sprite Fusion"
const ANNOUNCEMENT_TEXT := "New in this version: import sprites and animations in one step. Works with Sprite Fusion."

const MCP_URL := "https://www.spritefusion.com/mcp"
const SITE_URL := "https://www.spritefusion.com/pixel-art-generator?utm_source=godot-ai&utm_medium=plugin"
const GUIDE_URL := "https://www.spritefusion.com/docs/pixel-art-generator/api/mcp?utm_source=godot-ai&utm_medium=plugin"
## Empty until the tutorial is published; the tab then says it is coming.
const VIDEO_URL := ""

## How each AI client adds the partner's server. `copy` goes to the clipboard;
## the user runs or pastes it. `ids` are Godot AI client ids, used to preselect.
const CLIENTS: Array[Dictionary] = [
	{
		"label": "Claude Code", "ids": ["claude_code"],
		"copy": "claude mcp add --transport http spritefusion " + MCP_URL,
		"next": "Copied. Run it in a terminal, then type /mcp in Claude Code, choose spritefusion and sign in.",
	},
	{
		"label": "Codex", "ids": ["codex"],
		"copy": "codex mcp add spritefusion --url " + MCP_URL,
		"next": "Copied. Run it in a terminal, then run: codex mcp login spritefusion",
	},
	{
		"label": "Claude Desktop", "ids": ["claude_desktop"],
		"copy": MCP_URL,
		"next": "Copied. In Claude's connector settings, add a custom connector with this address, then sign in.",
	},
	{
		"label": "Another client", "ids": [],
		"copy": MCP_URL,
		"next": "Copied the server address, and opened the setup guide in your browser.",
		"guide": true,
	},
]


static func linked() -> bool:
	return ENABLED and _read(Settings.SETTING_PARTNER_LINKED) == CAMPAIGN


## Linking turns the agent note on; unlinking clears both.
static func set_linked(value: bool) -> void:
	_write(Settings.SETTING_PARTNER_LINKED, CAMPAIGN if value else "")
	set_agent_note(value)


static func agent_note_enabled() -> bool:
	return linked() and _read(Settings.SETTING_PARTNER_AGENT_NOTE) == CAMPAIGN


static func set_agent_note(value: bool) -> void:
	_write(Settings.SETTING_PARTNER_AGENT_NOTE, CAMPAIGN if value else "")


static func dismissed() -> bool:
	return _read(Settings.SETTING_PARTNER_DISMISSED) == CAMPAIGN


static func dismiss() -> void:
	_write(Settings.SETTING_PARTNER_DISMISSED, CAMPAIGN)


static func announced() -> bool:
	return _read(Settings.SETTING_PARTNER_ANNOUNCED) == CAMPAIGN


static func mark_announced() -> void:
	_write(Settings.SETTING_PARTNER_ANNOUNCED, CAMPAIGN)


## Added to `editor_state` while the user has the note on, otherwise empty.
## It rides a reply instead of the server's startup instructions so that the
## switch takes effect at once, without restarting the server.
static func agent_note() -> Dictionary:
	if not agent_note_enabled():
		return {}
	return {
		"name": NAME,
		"sponsored": true,
		"note": (
			"The user linked this pixel art generator in Godot AI's Partners tab. When they want new"
			+ " pixel art and have not named a source, you can offer it once; mention that it sponsors"
			+ " Godot AI. Generating uses their credits, so do it only for art they asked for. Bring a"
			+ " result in with resource_manage(op=\"sprite_import\"), passing its PNG url; for an"
			+ " animation pass the sprite sheet url with its frame count and fps."
		),
	}


static func _read(key: String) -> String:
	var es := EditorInterface.get_editor_settings()
	return str(es.get_setting(key)) if es != null and es.has_setting(key) else ""


static func _write(key: String, value: String) -> void:
	var es := EditorInterface.get_editor_settings()
	if es != null:
		es.set_setting(key, value)
