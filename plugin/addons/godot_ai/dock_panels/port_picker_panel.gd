@tool
extends VBoxContainer

## Dock subpanel — port-change escape hatch surfaced inside the spawn-failure
## crash panel when a port is contested or an incompatible server cannot be reclaimed.
##
## It moves BOTH ports. A godot-ai server binds its HTTP and WebSocket ports
## together, so moving only the HTTP port onto a free number lands the next
## launch on a WebSocket port the previous server still holds, and the server
## dies at preflight ("WebSocket port 19630 is already in use"). Emits
## `port_apply_requested(new_http_port, new_ws_port)` after range-validation;
## the dock writes the EditorSettings and reloads the plugin.
##
## Extracted from mcp_dock.gd as part of audit-v2 #360 — see the comment at
## the top of mcp_dock.gd for the broader extraction story.

const ClientConfigurator := preload("res://addons/godot_ai/client_configurator.gd")
const PortResolver := preload("res://addons/godot_ai/utils/port_resolver.gd")
const Palette := preload("res://addons/godot_ai/dock_panels/dock_palette.gd")

signal port_apply_requested(new_http_port: int, new_ws_port: int)

## Every control that saves a server setting and restarts the server to apply
## it carries this one label (ports here, tool domains and remote access in
## the settings window). It was "Apply + Reload" here and "Apply and Restart
## Server" there for the same action.
const APPLY_TEXT := "Apply and Restart Server"
const HTTP_TOOLTIP := "HTTP port: AI clients reach the server here."
const WS_TOOLTIP := "WebSocket port: this editor connects to the server here."

var _spinbox: SpinBox
var _ws_spinbox: SpinBox
var _apply_btn: Button
## Says why Apply did nothing. It used to return silently on an invalid pair.
var _error_label: Label
## Settings-tab mode: the boxes show the configured ports, and Apply stays
## disabled until one of them differs. The crash panel leaves this off,
## because there the boxes are seeded with suggestions and applying them as
## shown is the point.
var require_change := false
## Bind probe used when seeding; tests substitute a deterministic one.
var port_in_use_probe: Callable = Callable(PortResolver, "is_port_in_use")


## Build the UI synchronously here so callers (and detached-tree tests that
## instantiate the dock with `McpDockScript.new()` and never enter the tree)
## can interact with the panel's controls right after `setup()`. Mirrors the
## pre-extraction inline-build behavior that test_dock.gd relies on.
##
## Idempotent: `_spinbox == null` covers an unlikely double-`setup()` call
## without rebuilding (which would orphan the prior controls).
func setup() -> void:
	if _spinbox == null:
		_build_ui()


func _build_ui() -> void:
	add_theme_constant_override("separation", 4)
	visible = false

	## Wraps: two labelled boxes and the button do not fit one line of a
	## narrow side dock.
	var picker_row := HFlowContainer.new()
	picker_row.add_theme_constant_override("h_separation", 10)
	picker_row.add_theme_constant_override("v_separation", 4)

	_spinbox = _port_spinbox(ClientConfigurator.http_port(), HTTP_TOOLTIP)
	picker_row.add_child(_labelled("HTTP", _spinbox))
	_ws_spinbox = _port_spinbox(ClientConfigurator.ws_port(), WS_TOOLTIP)
	picker_row.add_child(_labelled("WebSocket", _ws_spinbox))

	_apply_btn = Button.new()
	_apply_btn.text = APPLY_TEXT
	_apply_btn.tooltip_text = (
		"Saves both ports to Editor Settings and reloads the plugin,\n"
		+ "which restarts the server on the new ports.\n"
		+ "Reconfigure your AI clients afterwards so they use the new ports."
	)
	_apply_btn.pressed.connect(_on_apply_pressed)
	picker_row.add_child(_apply_btn)

	add_child(picker_row)

	_error_label = Label.new()
	_error_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_error_label.visible = false
	Palette.tint(_error_label, Palette.ROLE_ERROR)
	add_child(_error_label)

	_spinbox.value_changed.connect(_on_port_value_changed)
	_ws_spinbox.value_changed.connect(_on_port_value_changed)


## A visible name beside the box: the two unlabelled number fields could only
## be told apart by hovering.
static func _labelled(text: String, spinbox: SpinBox) -> HBoxContainer:
	var pair := HBoxContainer.new()
	pair.add_theme_constant_override("separation", 4)
	var label := Label.new()
	label.text = text
	label.tooltip_text = spinbox.tooltip_text
	label.mouse_filter = Control.MOUSE_FILTER_STOP
	pair.add_child(label)
	pair.add_child(spinbox)
	return pair


static func _port_spinbox(value: int, tooltip: String) -> SpinBox:
	var spinbox := SpinBox.new()
	spinbox.min_value = ClientConfigurator.MIN_PORT
	spinbox.max_value = ClientConfigurator.MAX_PORT
	spinbox.step = 1
	spinbox.value = value
	spinbox.tooltip_text = tooltip
	return spinbox


## Seed both boxes every time the panel surfaces, so a stale value from a
## previous spawn-failure round cannot carry over. The diagnosed
## `conflict_port` and any port that is simply in use get a fresh free
## suggestion; a port that is free keeps its value, so clients whose entries
## carry it keep working. Note that this OVERWRITES unsaved user input — fine
## in practice because the dock only calls this on `server_status`
## transitions (`if server_status == _last_server_status: return`).
func seed_suggested_ports(conflict_port := 0, occupancy: Dictionary = {}) -> void:
	if _spinbox == null:
		return
	if OS.get_name() == "Windows" and occupancy.is_empty():
		occupancy = PortResolver.windows_listener_snapshot()
	var http := ClientConfigurator.http_port()
	var ws := ClientConfigurator.ws_port()
	var http_occupied: bool
	var ws_occupied: bool
	if OS.get_name() == "Windows":
		http_occupied = PortResolver.windows_port_occupancy(http, occupancy) != PortResolver.PortOccupancy.FREE
		ws_occupied = PortResolver.windows_port_occupancy(ws, occupancy) != PortResolver.PortOccupancy.FREE
	else:
		http_occupied = bool(port_in_use_probe.call(http))
		ws_occupied = bool(port_in_use_probe.call(ws))
	var unavailable := false
	if conflict_port == http or http_occupied:
		var suggested := ClientConfigurator.suggest_free_port(http + 1, 2048, occupancy)
		if suggested > 0:
			http = suggested
		else:
			unavailable = true
	if conflict_port == ws or ws == http or ws_occupied:
		var suggested := ClientConfigurator.suggest_free_port(ws + 1, 2048, occupancy)
		if suggested == http:
			suggested = ClientConfigurator.suggest_free_port(suggested + 1, 2048, occupancy)
		if suggested > 0:
			ws = suggested
		else:
			unavailable = true
	var detail := "Automatic port selection is unavailable. Choose ports manually or retry." if unavailable else ""
	_spinbox.tooltip_text = detail if unavailable else HTTP_TOOLTIP
	_ws_spinbox.tooltip_text = detail if unavailable else WS_TOOLTIP
	_spinbox.value = http
	_ws_spinbox.value = ws
	_show_error(detail)
	_refresh_apply_state()


## Settings-tab entry point: show the ports as configured, ready to edit.
func show_current_ports() -> void:
	if _spinbox == null:
		return
	visible = true
	_spinbox.value = ClientConfigurator.http_port()
	_ws_spinbox.value = ClientConfigurator.ws_port()
	_show_error("")
	_refresh_apply_state()


## Empty when the pair can be applied, otherwise the sentence to show.
static func validation_error(http: int, ws: int) -> String:
	for port in [http, ws]:
		if port < ClientConfigurator.MIN_PORT or port > ClientConfigurator.MAX_PORT:
			return "Ports must be between %d and %d." % [ClientConfigurator.MIN_PORT, ClientConfigurator.MAX_PORT]
	if http == ws:
		return "HTTP and WebSocket need different ports."
	return ""


func _on_port_value_changed(_value: float) -> void:
	_show_error("")
	_refresh_apply_state()


func _refresh_apply_state() -> void:
	if _apply_btn == null:
		return
	_apply_btn.disabled = (
		require_change
		and int(_spinbox.value) == ClientConfigurator.http_port()
		and int(_ws_spinbox.value) == ClientConfigurator.ws_port()
	)


func _show_error(text: String) -> void:
	if _error_label == null:
		return
	_error_label.text = text
	_error_label.visible = not text.is_empty()


func _on_apply_pressed() -> void:
	var new_http: int = int(_spinbox.value)
	var new_ws: int = int(_ws_spinbox.value)
	var problem := validation_error(new_http, new_ws)
	_show_error(problem)
	if not problem.is_empty():
		return
	port_apply_requested.emit(new_http, new_ws)
