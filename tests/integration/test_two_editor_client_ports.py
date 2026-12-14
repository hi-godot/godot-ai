"""Two real editors on different ports: automatic repair leaves a client entry
alone while another editor's server is listening on the port it names."""

from __future__ import annotations

import asyncio
import json
import shutil
from pathlib import Path

import pytest

from tests.integration._native_mcp_editor import _backend, _editor, _isolate_editor
from tests.integration._self_update_fixture import PLUGIN_ROOT, godot_bin_or_skip

pytestmark = pytest.mark.editor

CLIENT = "cursor"


def _write_project(project: Path, name: str, http_port: int, ws_port: int) -> None:
    (project / "project.godot").write_text(
        f'config_version=5\n[application]\nconfig/name="{name}"\n'
        '[editor_plugins]\nenabled=PackedStringArray("res://addons/probe/plugin.cfg")\n'
        f"[probe]\nhttp_port={http_port}\nws_port={ws_port}\n",
        encoding="utf-8",
    )


def _make_project(root: Path, name: str) -> Path:
    project = root / name
    shutil.copytree(PLUGIN_ROOT, project / "addons/godot_ai")
    probe = project / "addons/probe"
    probe.mkdir()
    shutil.copyfile(Path(__file__).with_name("_two_editor_ports_driver.gd"), probe / "driver.gd")
    (probe / "plugin.cfg").write_text(
        '[plugin]\nname="Two editor ports probe"\nscript="driver.gd"\n', encoding="utf-8"
    )
    return project


def _entry_port(root: Path) -> int:
    """The port the client's godot-ai entry names, from the isolated profile."""
    found = [
        path
        for home in ("home", "userprofile")
        if (path := root / home / ".cursor" / "mcp.json").is_file()
    ]
    assert len(found) == 1, found
    args = json.loads(found[0].read_text(encoding="utf-8"))["mcpServers"]["godot-ai"]["args"]
    return int(args[args.index("--port") + 1])


async def _client_status(tool) -> str:
    clients = (await tool("client_manage", op="status"))["clients"]
    (row,) = [client for client in clients if client["id"] == CLIENT]
    return row["status"]


async def test_auto_repair_waits_for_the_other_editor_to_close(tmp_path, monkeypatch):
    godot = godot_bin_or_skip()
    _isolate_editor(monkeypatch, tmp_path, godot)
    ours = _make_project(tmp_path, "ours")
    other = _make_project(tmp_path, "other")
    logs = [tmp_path / f"editor-{index}.log" for index in range(4)]

    async with _backend() as (new_client, new_http, new_ws):
        async with _backend() as (old_client, old_http, old_ws):
            # Our editor configures the client while it serves the old port.
            _write_project(ours, "Ours", old_http, old_ws)
            async with _editor(old_client, godot, ours, logs[0]) as (tool, _session):
                configured = await tool("client_manage", op="configure", client=CLIENT)
                assert configured["status"] == "ok", configured
                assert await _client_status(tool) == "configured"
            assert _entry_port(tmp_path) == old_http

            # Another editor takes the old port; ours reopens on a new one.
            _write_project(other, "Other", old_http, old_ws)
            _write_project(ours, "Ours", new_http, new_ws)
            async with _editor(old_client, godot, other, logs[1]):
                async with _editor(new_client, godot, ours, logs[2]) as (tool, _session):
                    # Every status sweep offers the stale entry to automatic
                    # repair. It must stay where the other editor serves it.
                    for _ in range(5):
                        assert await _client_status(tool) == "configured_mismatch"
                        assert _entry_port(tmp_path) == old_http
                        await asyncio.sleep(1)

    # The other editor and its server are gone, so nothing listens on the old
    # port: the same stale entry is now ours to repair. A closing editor takes
    # the server it adopted with it, so this start gets a fresh one.
    async with _backend() as (last_client, last_http, last_ws):
        _write_project(ours, "Ours", last_http, last_ws)
        async with _editor(last_client, godot, ours, logs[3]) as (tool, _session):
            async with asyncio.timeout(60):
                while (await _client_status(tool)) != "configured":
                    await asyncio.sleep(1)
            assert _entry_port(tmp_path) == last_http

    for log in logs:
        assert "SCRIPT ERROR" not in log.read_text(encoding="utf-8", errors="replace"), log
