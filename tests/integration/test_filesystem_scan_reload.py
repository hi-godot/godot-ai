"""A scan that reloads its own handler script still replies (#1344).

The scan a request waits for can register a changed copy of
``filesystem_handler.gd``, as on the first scan after a plugin update. Godot
then cancels every suspended coroutine in that script. A reply held by such a
coroutine never arrived: the dispatcher synthesised a 30 s DEFERRED_TIMEOUT and
the request's ScriptWork entry leaked.

Needs a GUI editor: a headless editor does not reload changed scripts when it
scans, so the bug cannot occur there. CI runs this under ``xvfb-run``.
"""

from __future__ import annotations

import shutil
import time
from pathlib import Path

import pytest

from tests.integration._native_mcp_editor import _backend, _editor, _isolate_editor
from tests.integration._self_update_fixture import PLUGIN_ROOT, godot_bin_or_skip

pytestmark = pytest.mark.editor

HANDLER = Path("addons/godot_ai/handlers/filesystem_handler.gd")


async def test_scan_replies_when_it_reloads_its_own_handler(tmp_path, monkeypatch):
    godot = godot_bin_or_skip()
    _isolate_editor(monkeypatch, tmp_path, godot)
    project = tmp_path / "project"
    shutil.copytree(PLUGIN_ROOT, project / "addons/godot_ai")
    probe = project / "addons/probe"
    probe.mkdir()
    shutil.copyfile(Path(__file__).with_name("_scan_reload_driver.gd"), probe / "driver.gd")
    (probe / "plugin.cfg").write_text(
        '[plugin]\nname="Scan reload probe"\nscript="driver.gd"\n', encoding="utf-8"
    )
    for i in range(200):
        (project / f"sample_{i}.gd").write_text(
            f"class_name ScanReloadSample{i}\nextends RefCounted\n", encoding="utf-8"
        )
    log = tmp_path / "editor.log"
    async with _backend() as (client, http_port, ws_port):
        (project / "project.godot").write_text(
            'config_version=5\n[application]\nconfig/name="Scan reload regression"\n'
            '[editor_plugins]\nenabled=PackedStringArray("res://addons/probe/plugin.cfg")\n'
            f"[probe]\nhttp_port={http_port}\nws_port={ws_port}\n",
            encoding="utf-8",
        )
        async with _editor(client, godot, project, log, headless=False) as (tool, _session):
            for attempt in range(2):
                marker = f"SCAN_RELOAD_MARKER_{attempt}"
                handler = project / HANDLER
                handler.write_text(
                    handler.read_text(encoding="utf-8") + f"\nconst {marker} := true\n",
                    encoding="utf-8",
                )
                started = time.monotonic()
                reply = await tool("filesystem_manage", op="scan", params={})
                elapsed = time.monotonic() - started
                assert reply["scan_completed"] is True, reply
                assert reply["scan_settle"] == "settled", reply
                assert elapsed < 28, elapsed
                probe_call = {"command": "fixture_scan_reload_probe", "params": {"marker": marker}}
                probed = await tool("batch_execute", commands=[probe_call])
                state = probed["results"][0]["data"]
                # The scan really reloaded the handler, and released its work.
                assert state == {"reloaded": True, "scan_work": 0}, state
    output = log.read_text(encoding="utf-8", errors="replace")
    assert "Canceling suspended execution" not in output, output
    assert "SCRIPT ERROR" not in output, output
