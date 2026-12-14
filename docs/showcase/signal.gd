extends Node2D

const PERIOD := 8.0
const RECHARGE := [1.2, 1.8, 3.0]
const MODULES := ["Pulse", "Barrier", "Surge"]
const KEYS := [KEY_Q, KEY_E, KEY_R]
const CONTACTS := [Vector2(-69, -35), Vector2(45, -65), Vector2(73, 22), Vector2(-56, 67), Vector2(-29, 23)]

var clock := 0.0
var manual := false
var age := [10.0, 10.0, 10.0]
var log_lines: Array = []
var shield_boost := 0.0
var hover := -1


func _ready() -> void:
	record("Sector 07 linked", -4.1)
	record("Hostile detected", -3.2)
	record("Shield charging", -1.8)
	record("Surge ready", -0.85)


func record(message: String, offset := 0.0) -> void:
	var second := 54 + int(floor(clock + offset))
	log_lines.append(["%02d:%02d:%02d" % [21, (37+second/60)%60, second%60], message, clock+offset])
	if log_lines.size() > 6:
		log_lines.pop_front()


func center(i: int) -> Vector2:
	return Vector2(800+(i-1)*158,760)


func _input(event: InputEvent) -> void:
	if event is InputEventMouse:
		hover = -1
		for i in 3:
			if center(i).distance_to(event.position) < 70:
				hover = i
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and event.pressed and hover >= 0:
		activate(hover, true)
	if event is InputEventKey and event.pressed and not event.echo:
		if event.keycode == KEY_SPACE:
			manual = not manual
		elif event.keycode in KEYS:
			activate(KEYS.find(event.keycode), true)


func activate(i: int, by_player := false) -> void:
	manual = manual or by_player
	if age[i] < RECHARGE[i]:
		return
	age[i] = 0.0
	if i == 1:
		shield_boost = 21.0
	record(MODULES[i]+" activated")


func _process(delta: float) -> void:
	var t := fmod(clock, PERIOD)
	clock += delta
	shield_boost = maxf(0, shield_boost-delta*6)
	for i in 3:
		age[i] += delta
		if age[i] >= RECHARGE[i] and age[i]-delta < RECHARGE[i]:
			record(MODULES[i]+" ready")
		if not manual and t < 2.2+i*0.84 and t+delta >= 2.2+i*0.84:
			activate(i)
	if t < 0.83 and t+delta >= 0.83:
		record("Hull impact  /  -16 HP")
	if t < 1.55 and t+delta >= 1.55:
		record("Hostile detected")
	if t < 3.44 and t+delta >= 3.44:
		record("Bounty  /  +2,989 CR")
	if t < 5.6 and t+delta >= 5.6:
		record("Shield charging")
	$Transit.queue_redraw()
	$Interface.queue_redraw()
