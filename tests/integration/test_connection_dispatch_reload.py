"""Native script refresh must not invalidate an active transport frame."""

from __future__ import annotations

import shutil
from pathlib import Path

import pytest

from tests.integration._native_mcp_editor import _backend, _editor, _isolate_editor
from tests.integration._self_update_fixture import PLUGIN_ROOT, godot_bin_or_skip

pytestmark = pytest.mark.editor


async def test_connection_refresh_preserves_reply_and_subsequent_save(tmp_path, monkeypatch):
    godot = godot_bin_or_skip()
    _isolate_editor(monkeypatch, tmp_path, godot)
    project = tmp_path / "project"
    shutil.copytree(PLUGIN_ROOT, project / "addons/godot_ai")
    bootstrap = project / "addons/probe"
    bootstrap.mkdir()
    shutil.copyfile(
        Path(__file__).with_name("_connection_reload_driver.gd"), bootstrap / "driver.gd"
    )
    (bootstrap / "plugin.cfg").write_text(
        '[plugin]\nname="Connection reload probe"\nscript="driver.gd"\n', encoding="utf-8"
    )
    log = tmp_path / "editor.log"
    async with _backend() as (client, http_port, ws_port):
        (project / "project.godot").write_text(
            'config_version=5\n[application]\nconfig/name="Connection reload regression"\n'
            '[editor_plugins]\nenabled=PackedStringArray("res://addons/probe/plugin.cfg")\n'
            f"[probe]\nhttp_port={http_port}\nws_port={ws_port}\n",
            encoding="utf-8",
        )
        async with _editor(client, godot, project, log) as (tool, _session):
            await tool(
                "scene_manage",
                op="create",
                params={"path": "res://scratch.tscn", "root_type": "Node3D", "root_name": "Root"},
            )
            # Reload the connection's script inside real dispatch, keeping its
            # instance alive. The old inline tick resumes invalid bytecode here.
            for nonce in ("first", "second"):
                reply = await tool(
                    "batch_execute",
                    commands=[{"command": "fixture_reload_connection", "params": {"nonce": nonce}}],
                )
                assert reply["succeeded"] == 1, reply
                assert reply["results"][0]["data"] == {
                    "nonce": nonce,
                    "reload_error": 0,
                    "same_instance": True,
                }
                assert (await tool("scene_save"))["path"] == "res://scratch.tscn"
                assert (await tool("editor_state"))["current_scene"] == "res://scratch.tscn"
    output = log.read_text(encoding="utf-8", errors="replace")
    assert "SCRIPT ERROR" not in output, output
    assert "while flushing the message queue" not in output, output
