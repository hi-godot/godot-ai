"""Headless Godot check that input_sequence timing="physics" counts real physics ticks (#1363).

The editor test runner never pumps frames, so the unit tests replace the wait
with a synchronous waiter. This runs GameHelper in a real main loop instead: a
60-tick hold must reach exactly 60 `_physics_process` calls at two render
rates, with `is_action_just_pressed` on the first held tick and
`is_action_just_released` on the tick after the last. A default (process)
sequence at the low rate is the control that shows the check discriminates.
A sequence started from inside a `_physics_process` callback, as a request the
debugger delivers mid-script would be, must not count that tick.
"""

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest

from tests.integration._self_update_fixture import PLUGIN_ROOT, godot_bin_or_skip

# Three sequences of about one to two seconds each, plus engine boot.
GODOT_TIMEOUT_S = 90

pytestmark = pytest.mark.editor

PROJECT_SETTINGS = """\
config_version=5

[application]
config/name="input-sequence-physics-check"
"""

PROBE_SCRIPT = """\
extends Node

## Counts physics ticks since reset() and records how the action looked on each.
var action := ""
var tick := 0
var held := 0
var first_held := -1
var last_held := -1
var just_pressed_tick := -1
var just_released_tick := -1
## Called from _physics_process on tick start_tick, before the action is read.
var on_tick := Callable()
var start_tick := -1


func reset() -> void:
	tick = 0
	held = 0
	first_held = -1
	last_held = -1
	just_pressed_tick = -1
	just_released_tick = -1
	on_tick = Callable()
	start_tick = -1


func _physics_process(_delta: float) -> void:
	tick += 1
	if tick == start_tick and on_tick.is_valid():
		on_tick.call()
	if Input.is_action_pressed(action):
		held += 1
		if first_held < 0:
			first_held = tick
		last_held = tick
	if Input.is_action_just_pressed(action):
		just_pressed_tick = tick
	if Input.is_action_just_released(action):
		just_released_tick = tick
"""

CHECK_SCRIPT = """\
extends SceneTree

const GameHelper := preload("res://addons/godot_ai/runtime/game_helper.gd")
const Probe := preload("res://probe.gd")
const ACTION := "mcp_physics_hold"
const HOLD := 60

var _failures: Array[String] = []
var _started := false
var _helper: GameHelper
var _probe: Probe


func _check(cond: bool, msg: String) -> void:
	if not cond:
		_failures.append(msg)
		push_error("ASSERT FAILED: %s" % msg)


func _process(_delta: float) -> bool:
	if not _started:
		_started = true
		_run_all()
	return false


func _run_all() -> void:
	InputMap.add_action(ACTION)
	_helper = GameHelper.new()
	root.add_child(_helper)
	_probe = Probe.new()
	_probe.action = ACTION
	root.add_child(_probe)

	var fast := await _run_case("physics", 240)
	var slow := await _run_case("physics", 30)
	var control := await _run_case("", 30)
	var in_tick := await _run_case_from_physics_callback(240)

	for r in [fast, slow]:
		var label := "physics@%dfps" % r.fps
		_check(r.reply_kind == "response", "%s: reply %s" % [label, r.reply])
		_check(r.timing == "physics", "%s: reply timing %s" % [label, r.timing])
		_check(r.frames_elapsed == HOLD + 1, "%s: frames_elapsed %d" % [label, r.frames_elapsed])
		_check(r.held == HOLD, "%s: held for %d physics ticks, want %d" % [label, r.held, HOLD])
		_check(r.first_held == 1, "%s: first held tick %d, want 1" % [label, r.first_held])
		_check(
			r.just_pressed_tick == r.first_held,
			"%s: just_pressed on tick %d, first held %d"
				% [label, r.just_pressed_tick, r.first_held],
		)
		_check(
			r.just_released_tick == r.last_held + 1,
			"%s: just_released on tick %d, last held %d"
				% [label, r.just_released_tick, r.last_held],
		)
	## The two runs must really differ in render rate, or the check proves nothing.
	_check(
		fast.process_frames > fast.physics_ticks and slow.process_frames < slow.physics_ticks,
		"render rates did not differ: fast %d frames / %d ticks, slow %d frames / %d ticks"
			% [fast.process_frames, fast.physics_ticks, slow.process_frames, slow.physics_ticks],
	)
	_check(control.timing == "process", "control: reply timing %s" % control.timing)
	_check(
		control.held > HOLD + HOLD / 2,
		"control: a 60-frame process hold at 30 fps should span far more than 60 ticks, got %d"
			% control.held,
	)

	## Started inside tick 5's _physics_process: step 0 waits for that tick to
	## end, so the hold is ticks 6 through 65.
	_check(in_tick.reply_kind == "response", "in-tick: reply %s" % in_tick.reply)
	_check(in_tick.held == HOLD, "in-tick: held for %d ticks, want %d" % [in_tick.held, HOLD])
	_check(in_tick.first_held == 6, "in-tick: first held tick %d, want 6" % in_tick.first_held)
	_check(
		in_tick.just_pressed_tick == 6 and in_tick.just_released_tick == in_tick.last_held + 1,
		"in-tick: just_pressed %d, just_released %d, last held %d"
			% [in_tick.just_pressed_tick, in_tick.just_released_tick, in_tick.last_held],
	)

	for r in [fast, slow, control, in_tick]:
		print(("RUN timing=%s fps=%d held=%d first=%d last=%d"
			+ " just_pressed=%d just_released=%d frames=%d ticks=%d")
			% [r.timing, r.fps, r.held, r.first_held, r.last_held, r.just_pressed_tick,
				r.just_released_tick, r.process_frames, r.physics_ticks])
	if _failures.is_empty():
		print("INPUT_SEQUENCE_PHYSICS_OK")
		quit(0)
	else:
		print("INPUT_SEQUENCE_PHYSICS_FAIL: %d" % _failures.size())
		quit(1)


func _run_case_from_physics_callback(fps: int) -> Dictionary:
	Engine.max_fps = fps
	for i in 10:
		await process_frame
	_probe.reset()
	_helper._last_game_command_reply = {}
	var params := {
		"steps": [
			{"at_frame": 0, "action": ACTION, "pressed": true},
			{"at_frame": HOLD, "action": ACTION, "pressed": false},
		],
		"settle_frames": 1,
		"timing": "physics",
	}
	_probe.start_tick = 5
	_probe.on_tick = func() -> void: _helper._run_input_sequence("req-in-tick", params)
	var frames_before := Engine.get_process_frames()
	var ticks_before := Engine.get_physics_frames()
	var guard := 0
	while _helper._last_game_command_reply.is_empty() and guard < 600:
		await physics_frame
		guard += 1
	var frames := Engine.get_process_frames() - frames_before
	var ticks := Engine.get_physics_frames() - ticks_before
	for i in 3:
		await physics_frame
	return _case_result(fps, frames, ticks)


func _run_case(timing: String, fps: int) -> Dictionary:
	Engine.max_fps = fps
	for i in 10:
		await process_frame
	_probe.reset()
	var params := {
		"steps": [
			{"at_frame": 0, "action": ACTION, "pressed": true},
			{"at_frame": HOLD, "action": ACTION, "pressed": false},
		],
		"settle_frames": 1,
	}
	if not timing.is_empty():
		params["timing"] = timing
	var frames_before := Engine.get_process_frames()
	var ticks_before := Engine.get_physics_frames()
	await _helper._run_input_sequence("req-%s-%d" % [timing, fps], params)
	var frames := Engine.get_process_frames() - frames_before
	var ticks := Engine.get_physics_frames() - ticks_before
	for i in 3:
		await physics_frame
	return _case_result(fps, frames, ticks)


func _case_result(fps: int, frames: int, ticks: int) -> Dictionary:
	var reply: Dictionary = _helper._last_game_command_reply
	var result: Dictionary = reply.get("result", {})
	return {
		"fps": fps,
		"reply": reply,
		"reply_kind": str(reply.get("kind", "")),
		"timing": str(result.get("timing", "")),
		"frames_elapsed": int(result.get("frames_elapsed", -1)),
		"held": _probe.held,
		"first_held": _probe.first_held,
		"last_held": _probe.last_held,
		"just_pressed_tick": _probe.just_pressed_tick,
		"just_released_tick": _probe.just_released_tick,
		"process_frames": frames,
		"physics_ticks": ticks,
	}
"""


def test_physics_timing_holds_for_exact_ticks_at_two_render_rates(tmp_path: Path) -> None:
    godot = godot_bin_or_skip()
    project = tmp_path / "input-sequence-physics-project"
    project.mkdir()
    (project / "project.godot").write_text(PROJECT_SETTINGS, encoding="utf-8")
    addons = project / "addons"
    addons.mkdir()
    shutil.copytree(PLUGIN_ROOT, addons / "godot_ai")
    (project / "probe.gd").write_text(PROBE_SCRIPT, encoding="utf-8")
    (project / "check.gd").write_text(CHECK_SCRIPT, encoding="utf-8")

    result = subprocess.run(
        [godot, "--headless", "--path", str(project), "--script", "res://check.gd"],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=GODOT_TIMEOUT_S,
    )

    output = result.stdout + result.stderr
    assert result.returncode == 0, output
    assert "INPUT_SEQUENCE_PHYSICS_OK" in result.stdout, output
