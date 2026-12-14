@tool
extends VBoxContainer

## Dock subpanel — renders the MCP request/response log buffer. Owns its own
## UI subtree and the line-count cursor; Developer mode shows it. It
## receives copied `{sequence, reset, lines}` values; neither this view nor its
## parent Dock retains the root-owned log buffer.
##
## Extracted from mcp_dock.gd as part of audit-v2 #360 — see the comment at
## the top of mcp_dock.gd for the broader extraction story.

const Dock := preload("res://addons/godot_ai/mcp_dock.gd")

var _log_display: RichTextLabel
## Last `McpLogBuffer.total_logged()` value painted into the display. Tracking
## the buffer's monotonic sequence (rather than its bounded `total_count()`)
## keeps the viewer painting once the ring fills — a size-based cursor would
## freeze at MAX_LINES on every subsequent append. See PR #392 for the bug.
var _last_log_seq := 0


## Build the UI synchronously here so callers (and detached-tree tests that
## instantiate the dock with `McpDockScript.new()` and never enter the tree)
## can interact with the panel's controls right after `setup()`. Mirrors the
## pre-extraction inline-build behavior that test_dock.gd relies on.
##
## Idempotent: `_log_display == null` covers an unlikely double-`setup()` call
## without rebuilding (which would orphan the prior controls).
func setup() -> void:
	if _log_display == null:
		_build_ui()


func _build_ui() -> void:
	add_child(HSeparator.new())

	add_child(Dock._make_header("MCP Log"))

	_log_display = RichTextLabel.new()
	## Tall enough to read a few exchanges, scaled with the editor.
	_log_display.custom_minimum_size = Vector2(0, 140 * EditorInterface.get_editor_scale())
	## Takes the height the user drags the dock's log split to (#1378).
	_log_display.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_log_display.scroll_following = true
	_log_display.bbcode_enabled = false
	_log_display.selection_enabled = true
	add_child(_log_display)


func sequence() -> int:
	return _last_log_seq


func present_snapshot(snapshot: Dictionary) -> void:
	if _log_display == null:
		return
	var seq := int(snapshot.get("sequence", _last_log_seq))
	if bool(snapshot.get("reset", false)) or seq < _last_log_seq:
		_log_display.clear()
		_last_log_seq = 0
	var lines: Array[String] = []
	lines.assign(snapshot.get("lines", []))
	for line in lines:
		_log_display.add_text(line + "\n")
	_last_log_seq = seq

