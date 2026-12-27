"""Signed update of an editor that no longer holds the grant for its own server."""

from __future__ import annotations

import asyncio
import json
import os
import shutil
import sys
from pathlib import Path

import pytest
from fastmcp import Client
from fastmcp.client.transports import StdioTransport

from godot_ai.attach.ensure import ATTACH_SPAWNED_ENV
from tests.conftest import allocate_free_ports
from tests.integration import _self_update_fixture as fixture
from tests.integration.test_peer_update import _editor, _wait
from tests.integration.test_self_update_upgrade_paths import _isolated_environment
from tests.integration.test_shared_bridge_update import _sessions, _stop_server_on

pytestmark = pytest.mark.editor


@pytest.mark.parametrize("leave_by", ["reload", "reopen", "interrupted"])
async def test_update_replaces_the_server_this_editor_left_running(
    tmp_path: Path, leave_by: str
) -> None:
    godot = fixture.godot_bin_or_skip()
    http, ws = allocate_free_ports(2)
    smoke = fixture.load_smoke_script()
    before = fixture.read_plugin_version(fixture.PLUGIN_ROOT / "plugin.cfg")
    after = smoke.bump_patch_version(before)
    project = tmp_path / "updating"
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
    shutil.copyfile(
        Path(__file__).with_name("_own_server_update_driver.gd"),
        project / "_test_runner_driver.gd",
    )
    env, _ = _isolated_environment(project / ".self-update-integration")
    env |= {"TARGET_VERSION": after, "LEAVE_BY": leave_by}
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

    async def updated(bridge: Client, editor) -> tuple[dict, list[dict]]:
        result = json.loads(await asyncio.to_thread(_wait, project / "updated.json", [editor]))
        print("result", result)
        for _ in range(40):
            try:
                sessions = await _sessions(bridge)
            except Exception as error:  # the bridge is changing servers
                print("bridge call during the replacement:", error)
                sessions = []
            if sessions:
                break
            await asyncio.sleep(0.5)
        return result, sessions

    try:
        with _editor(godot, project, env, "first") as first:
            owned = json.loads(await asyncio.to_thread(_wait, project / "owned.json", [first]))
            async with Client(transport, timeout=90) as bridge:
                assert len(await _sessions(bridge)) == 1
                (project / "bridge.ready").touch()
                if leave_by == "reload":
                    last = first
                    result, sessions = await updated(bridge, first)
                else:
                    await asyncio.to_thread(first[0].wait, 80)
                    with _editor(godot, project, env, "reopened") as last:
                        result, sessions = await updated(bridge, last)
    finally:
        _stop_server_on(http)

    log = last[1].read_text(encoding="utf-8", errors="replace")
    print("\n".join(line for line in log.splitlines() if "MCP |" in line or "_TEST |" in line))
    assert "MCP | replacing the v" in log
    if last is not first:
        first_log = first[1].read_text(encoding="utf-8", errors="replace")
        assert "MCP | replacing the v" not in first_log
    assert result["outcome"] == "connected", result
    assert result["version"] == after
    assert result["instance"] != owned["instance"]
    assert (result["endpoint"]["http_port"], result["endpoint"]["ws_port"]) == (http, ws)
    assert "is still running" not in log
    assert [session["plugin_version"] for session in sessions] == [after]
    assert "SCRIPT ERROR" not in log
