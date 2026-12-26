"""Verify game-sourced frame-cap metadata through the live profiler tool."""

from __future__ import annotations

import asyncio
import json
import math
import shutil
from pathlib import Path

import pytest

from tests.integration._native_mcp_editor import _backend, _editor, _isolate_editor, _receipt
from tests.integration._self_update_fixture import PLUGIN_ROOT, godot_bin_or_skip

pytestmark = pytest.mark.editor

BOOTSTRAP = """@tool
extends EditorPlugin

func _enter_tree() -> void:
    EditorInterface.get_editor_settings().set_setting("godot_ai/v4_endpoint_ports", {
        "http_port": ProjectSettings.get_setting("probe/http_port"),
        "ws_port": ProjectSettings.get_setting("probe/ws_port"),
    })
    _enable_mcp.call_deferred()

func _enable_mcp() -> void:
    EditorInterface.set_plugin_enabled("godot_ai", true)
"""

GAME = """extends Node

func _ready() -> void:
    Engine.max_fps = 73
    var refresh := DisplayServer.screen_get_refresh_rate(DisplayServer.window_get_current_screen())
    var file := FileAccess.open("res://game_ready.json", FileAccess.WRITE)
    file.store_string(JSON.stringify({
        "max_fps": Engine.max_fps,
        "vsync_mode": DisplayServer.window_get_vsync_mode(),
        "refresh_rate": refresh,
    }))
    file.close()
"""


def _write_project(project: Path, http_port: int, ws_port: int) -> None:
    shutil.copytree(PLUGIN_ROOT, project / "addons/godot_ai")
    bootstrap = project / "addons/probe"
    bootstrap.mkdir()
    (bootstrap / "driver.gd").write_text(BOOTSTRAP, encoding="utf-8")
    (bootstrap / "plugin.cfg").write_text(
        '[plugin]\nname="Profiler cap regression probe"\nscript="driver.gd"\n',
        encoding="utf-8",
    )
    (project / "project.godot").write_text(
        'config_version=5\n[application]\nconfig/name="Profiler cap regression"\n'
        'run/main_scene="res://main.tscn"\nrun/max_fps=20\n'
        '[editor]\nrun/main_run_args="--headless"\n'
        '[rendering]\nrenderer/rendering_method="gl_compatibility"\n'
        '[editor_plugins]\nenabled=PackedStringArray("res://addons/probe/plugin.cfg")\n'
        f"[probe]\nhttp_port={http_port}\nws_port={ws_port}\n",
        encoding="utf-8",
    )
    (project / "game.gd").write_text(GAME, encoding="utf-8")
    (project / "main.tscn").write_text(
        '[gd_scene load_steps=2 format=3]\n'
        '[ext_resource type="Script" path="res://game.gd" id="1"]\n'
        '[node name="Main" type="Node"]\nscript=ExtResource("1")\n',
        encoding="utf-8",
    )
    tests = project / "tests"
    tests.mkdir()
    source = Path(__file__).parents[1] / "godot/tests"
    for filename in ("test_profiler.gd", "test_game_helper.gd"):
        shutil.copyfile(source / filename, tests / filename)


async def test_profiler_reads_running_game_cap_over_debugger(tmp_path, monkeypatch):
    godot = godot_bin_or_skip()
    _isolate_editor(monkeypatch, tmp_path / "profile", godot)
    project = tmp_path / "project"
    log = tmp_path / "editor.log"
    async with _backend() as (client, http_port, ws_port):
        _write_project(project, http_port, ws_port)
        async with _editor(client, godot, project, log) as (tool, _session):
            assert (await tool("scene_open", path="res://main.tscn"))["path"] == "res://main.tscn"
            suite = await tool("test_run", suite="profiler", verbose=True)
            helper = await tool("test_run", suite="game_helper", test_name="monitor_names",
                                verbose=True)
            assert suite["failed"] == 0 and suite["skipped"] == 0 and suite["passed"] >= 80, suite
            assert (
                helper["failed"] == 0 and helper["skipped"] == 0 and helper["passed"] >= 2
            ), helper
            (tmp_path / "suite.json").write_text(json.dumps(suite), encoding="utf-8")
            (tmp_path / "helper.json").write_text(json.dumps(helper), encoding="utf-8")
            await tool("project_run", mode="main", autosave=False)
            try:
                actual = await _receipt(project / "game_ready.json")
                assert actual["max_fps"] == 73 != 20
                started = await tool("game_manage", op="profiler_start",
                                     params={"profilers": ["monitors"]})
                assert started["capturing"] is True
                async with asyncio.timeout(12):
                    while True:
                        data = await tool("game_manage", op="profiler_get", params={})
                        if (data["frame_cap"]["source"] == "game"
                                and data["frames"]["monitors"] >= 3):
                            break
                        await asyncio.sleep(0.25)
                await tool("game_manage", op="profiler_stop", params={})
                data = await tool("game_manage", op="profiler_get", params={})
                cap = data["frame_cap"]
                modes = ("disabled", "enabled", "adaptive", "mailbox")
                assert cap["source"] == "game"
                assert cap["max_fps"] == actual["max_fps"]
                assert cap["vsync_mode"] == modes[int(actual["vsync_mode"])]
                assert cap["refresh_rate"] == pytest.approx(actual["refresh_rate"], abs=0.01)
                assert cap["capped"] is False
                p50 = data["monitors"].get("time_fps", {}).get("p50")
                # max_fps is an upper bound, not a throughput guarantee. A
                # busy CI host may run below it; test the reported heuristic
                # against the actual captured median, not a desired rate.
                expected = None
                if isinstance(p50, (float, int)) and math.isfinite(p50) and p50 > 0:
                    expected = 0.9 * actual["max_fps"] <= p50 <= 1.1 * actual["max_fps"]
                assert cap["fps_limited"] is expected, data
                (tmp_path / "live.json").write_text(
                    json.dumps({"game": actual, "frame_cap": cap, "frames": data["frames"],
                                "time_fps": data["monitors"]["time_fps"]}), encoding="utf-8"
                )
            finally:
                await tool("project_manage", op="stop", params={})
    output = log.read_text(encoding="utf-8", errors="replace")
    assert "SCRIPT ERROR" not in output, output
