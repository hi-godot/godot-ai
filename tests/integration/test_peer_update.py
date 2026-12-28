"""Same-editor signed update while another Godot editor still serves the original ports."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import time
from contextlib import contextmanager
from pathlib import Path

import pytest

from tests.conftest import allocate_free_ports
from tests.integration import _self_update_fixture as fixture
from tests.integration.test_self_update_upgrade_paths import _isolated_environment

pytestmark = pytest.mark.editor


def _wait(path, editors, seconds=110):
    deadline = time.monotonic() + seconds
    while not path.is_file() or not path.stat().st_size:
        for proc, log in editors:
            if proc.poll() is not None or time.monotonic() > deadline:
                tail = log.read_text(encoding="utf-8", errors="replace")[-2200:]
                pytest.fail(f"Waiting for {path.name}: {tail}")
        time.sleep(0.15)
    return path.read_text(encoding="utf-8")


@contextmanager
def _editor(godot, project, env, role):
    log = project.parent / f"{role}.log"
    with log.open("w", encoding="utf-8") as stream:
        proc = subprocess.Popen(
            [godot, "--headless", "--editor", "--path", str(project)],
            env={
                **os.environ,
                **env,
                "GODOT_AI_ALLOW_HEADLESS": "1",
                "GODOT_AI_DISABLE_TELEMETRY": "true",
                "PEER_EDITOR": role,
            },
            stdout=stream,
            stderr=subprocess.STDOUT,
        )
        try:
            yield proc, log
        finally:
            (project / "stop").touch()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.terminate()
                proc.wait(timeout=10)


def test_update_keeps_other_editor_and_client_on_original_ports(tmp_path):
    godot = fixture.godot_bin_or_skip()
    http, ws = allocate_free_ports(2)
    smoke = fixture.load_smoke_script()
    before = fixture.read_plugin_version(fixture.PLUGIN_ROOT / "plugin.cfg")
    after = smoke.bump_patch_version(before)
    logo, hud = tmp_path / "logo-preview", tmp_path / "hud-studio"
    for project in (logo, hud):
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
            Path(__file__).with_name("_peer_update_driver.gd"), project / "_test_runner_driver.gd"
        )
    env, _ = _isolated_environment(hud / ".self-update-integration")
    env["TARGET_VERSION"] = after
    cfg = Path(env["CODEX_HOME"]) / "config.toml"
    fixture.write_owned_codex_pin(
        cfg.parent, command=tmp_path / "uvx", version="4.4.1", http_port=http, ws_port=ws
    )
    original = cfg.read_bytes()
    with _editor(godot, logo, env, "logo") as first:
        instance = _wait(logo / "logo.ready", [first])
        with _editor(godot, hud, env, "hud") as second:
            assert _wait(hud / "hud.before", [first, second]) == instance
            ports = json.loads(_wait(hud / "hud.ready", [first, second]))
            assert len({http, ws, ports["http_port"], ports["ws_port"]}) == 4
            (logo / "check").touch()
            assert _wait(logo / "logo.checked", [first, second]) == instance
            assert cfg.read_bytes() == original
            print("Update preserved the logo server and Codex pin", http, ws, ports)
        ## The temporary ports ended with that editor. An ordinary start of the
        ## updated project finds logo's older server and must leave it to the click.
        (hud / "stop").unlink()
        (logo / "check").unlink()
        (logo / "logo.checked").unlink()
        with _editor(godot, hud, env, "reopened") as third:
            assert _wait(hud / "hud.reopened", [first, third]) == instance
            (logo / "check").touch()
            assert _wait(logo / "logo.checked", [first, third]) == instance
    hud_log = second[1].read_text(encoding="utf-8", errors="replace")
    assert "This session uses port" in hud_log
    assert "reload preserved both ports" in hud_log
    # Tearing down an authenticated connection logs endpoint loss. Check both
    # startups separately, excluding the intentional disconnects during teardown.
    update, reload_log = hud_log.split("PEER_TEST | reloading after ", 1)
    assert "server start blocked" not in update
    startup = reload_log.split("MCP | plugin unloaded", 1)[1].split("PEER_TEST | HUD done")[0]
    assert "server start blocked" not in startup
    reopened_log = third[1].read_text(encoding="utf-8", errors="replace")
    assert "may be serving another editor" in reopened_log
    for proc, log in (first, second, third):
        assert proc.returncode == 0
        assert "SCRIPT ERROR" not in log.read_text(encoding="utf-8", errors="replace")
