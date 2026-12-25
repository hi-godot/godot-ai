"""Signed update of an editor that shares the server an AI client's bridge started (#1449)."""

from __future__ import annotations

import asyncio
import json
import os
import shutil
import sys
from pathlib import Path

import psutil
import pytest
from fastmcp import Client
from fastmcp.client.transports import StdioTransport

from godot_ai.attach.ensure import ATTACH_SPAWNED_ENV
from tests.conftest import allocate_free_ports
from tests.integration import _self_update_fixture as fixture
from tests.integration.test_peer_update import _editor, _wait
from tests.integration.test_self_update_upgrade_paths import _isolated_environment

pytestmark = pytest.mark.editor


def _stop_server_on(port: int) -> None:
    """Stop the detached server these tests left listening on their own port."""
    for process in psutil.process_iter(["cmdline"]):
        command = process.info["cmdline"] or []
        if "--port" in command and str(port) in command and "attach" not in command:
            process.kill()


async def _sessions(bridge: Client) -> list[dict]:
    result = await bridge.call_tool("session_manage", {"op": "list"})
    return result.structured_content["sessions"]


@pytest.mark.parametrize("another_editor", [False, True], ids=["alone", "another-editor"])
async def test_update_replaces_a_bridge_server_only_when_no_other_editor_uses_it(
    tmp_path: Path, another_editor: bool
) -> None:
    godot = fixture.godot_bin_or_skip()
    http, ws = allocate_free_ports(2)
    smoke = fixture.load_smoke_script()
    before = fixture.read_plugin_version(fixture.PLUGIN_ROOT / "plugin.cfg")
    after = smoke.bump_patch_version(before)
    here = Path(__file__)
    updating, other = tmp_path / "updating", tmp_path / "logo-preview"
    projects = {updating: "_shared_bridge_update_driver.gd"}
    if another_editor:
        projects[other] = "_peer_update_driver.gd"
    for project, driver in projects.items():
        fixture.prepare_signed_update_project(
            project,
            base_version=before,
            next_version=after,
            base_server_version=before,
            next_server_version=after,
            http_port=http,
            ws_port=ws,
        )
        fixture.write_driver_support(project)
        shutil.copyfile(here.with_name(driver), project / "_test_runner_driver.gd")
    env, _ = _isolated_environment(updating / ".self-update-integration")
    env["TARGET_VERSION"] = after

    transport = StdioTransport(
        command=sys.executable,
        args=["-m", "godot_ai", "attach", "--port", str(http), "--ws-port", str(ws)],
        env={
            **{key: value for key, value in os.environ.items() if key != ATTACH_SPAWNED_ENV},
            **env,
            "GODOT_AI_DISABLE_TELEMETRY": "true",
        },
        keep_alive=False,
    )
    try:
        async with Client(transport, timeout=90) as bridge:
            ## The bridge starts the server before any editor is open.
            assert await _sessions(bridge) == []
            if another_editor:
                with _editor(godot, other, env, "logo") as first:
                    shared = await asyncio.to_thread(_wait, other / "logo.ready", [first])
                    with _editor(godot, updating, env, "updating") as second:
                        editors = [first, second]
                        result = json.loads(
                            await asyncio.to_thread(_wait, updating / "updated.json", editors)
                        )
                        (other / "check").touch()
                        checked = await asyncio.to_thread(_wait, other / "logo.checked", editors)
                        sessions = await _sessions(bridge)
            else:
                with _editor(godot, updating, env, "updating") as second:
                    result = json.loads(
                        await asyncio.to_thread(_wait, updating / "updated.json", [second])
                    )
                    assert result["outcome"] == "connected", result
                    async with asyncio.timeout(60):
                        while True:
                            try:
                                sessions = await _sessions(bridge)
                            except Exception as error:  # the bridge is changing servers
                                print("bridge call during the replacement:", error)
                                sessions = []
                            if sessions:
                                break
                            await asyncio.sleep(0.5)
    finally:
        _stop_server_on(http)

    log = second[1].read_text(encoding="utf-8", errors="replace")
    assert "adopted external server" in log
    assert "SCRIPT ERROR" not in log
    if another_editor:
        assert result["outcome"] == "kept", log
        assert result["instance"] == result["old"] == shared == checked
        assert result["can_replace"] and result["button_visible"]
        assert "may be serving another editor" in log
        assert [session["name"] for session in sessions] == ["logo-preview"]
    else:
        assert result["instance"] != result["old"]
        assert result["version"] == after
        assert f"replacing the v{before} server left on port {http} by the update" in log
        assert "leaving it running" not in log
        assert [session["plugin_version"] for session in sessions] == [after]
        assert [session["server_version"] for session in sessions] == [after]
