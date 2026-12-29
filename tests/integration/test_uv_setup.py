"""A first run without uv: the server starts once uv is there (#1472)."""

from __future__ import annotations

import json
import os
import shlex
import shutil
import subprocess
import urllib.error
import urllib.request
from pathlib import Path

import pytest

from tests.conftest import allocate_free_ports
from tests.integration import _self_update_fixture as fixture
from tests.integration.test_peer_update import _editor, _wait
from tests.integration.test_self_update_upgrade_paths import _isolated_environment
from tests.integration.test_shared_bridge_update import _stop_server_on

pytestmark = pytest.mark.editor

FAKE_UVX = """\
import subprocess
import sys

if sys.argv[1:] == ["--version"]:
    print("uvx 99.0.0")
    raise SystemExit
target = sys.argv[sys.argv.index("--from") + 2 :]
assert target[0] == "godot-ai", sys.argv
raise SystemExit(subprocess.call([*{command!r}, *target[1:]]))
"""


def _path_without_launchers() -> str:
    """PATH less every directory that could start the server on its own."""
    names = ("uv", "uvx", "godot-ai", "uv.exe", "uvx.exe", "godot-ai.exe")
    return os.pathsep.join(
        entry
        for entry in os.environ["PATH"].split(os.pathsep)
        if not any((Path(entry) / name).exists() for name in names)
    )


def _trust_extra_certificates(env: dict[str, str], godot: str) -> None:
    """A sandbox's own CA: Godot reads it from the editor settings, not SSL_CERT_FILE."""
    certificates = os.environ.get("SSL_CERT_FILE", "")
    if not certificates or "XDG_CONFIG_HOME" not in env:
        return
    version = subprocess.run([godot, "--version"], capture_output=True, text=True, timeout=30)
    minor = ".".join(version.stdout.strip().split(".")[:2])
    settings = Path(env["XDG_CONFIG_HOME"]) / "godot" / f"editor_settings-{minor}.tres"
    settings.parent.mkdir(parents=True, exist_ok=True)
    settings.write_text(
        '[gd_resource type="EditorSettings" format=3]\n\n[resource]\n'
        f"network/tls/editor_tls_certificates = {json.dumps(certificates)}\n",
        encoding="utf-8",
    )


def _is_published(version: str) -> bool:
    try:
        url = f"https://pypi.org/pypi/godot-ai/{version}/json"
        with urllib.request.urlopen(url, timeout=30) as reply:
            return reply.status == 200
    except urllib.error.HTTPError as error:
        assert error.code == 404
        return False


def _project_without_uv(tmp_path: Path, http: int, ws: int) -> tuple[Path, dict[str, str]]:
    smoke = fixture.load_smoke_script()
    project = tmp_path / "first-run"
    project.mkdir()
    smoke.write_project_files(project)
    fixture.append_driver_autoload(project / "project.godot")
    addon = project / "addons" / "godot_ai"
    shutil.copytree(fixture.PLUGIN_ROOT, addon, ignore=smoke.copy_ignore)
    smoke.patch_port_isolation(
        addon / "client_configurator.gd", addon / "utils" / "settings.gd", http, ws
    )
    ## The folders every install is looked for in, whatever HOME and PATH say.
    finder = addon / "clients" / "_cli_finder.gd"
    source = finder.read_text(encoding="utf-8")
    for shared in ('"/opt/homebrew/bin"', '"/usr/local/bin"'):
        assert shared in source
        source = source.replace(shared, '"/nonexistent"')
    finder.write_text(source, encoding="utf-8")
    fixture.write_driver_support(project)
    shutil.copyfile(
        Path(__file__).with_name("_uv_setup_driver.gd"), project / "_test_runner_driver.gd"
    )
    env, _ = _isolated_environment(project / ".isolated")
    env["UV_SETUP_SECONDS"] = "100"
    ## A login shell would put the developer's own uv back on PATH.
    return project, env | {"PATH": _path_without_launchers(), "SHELL": shutil.which("false") or ""}


@pytest.mark.skipif(os.name == "nt", reason="uvx.exe cannot be faked with a script")
def test_server_starts_by_itself_once_uv_is_installed(tmp_path: Path) -> None:
    godot = fixture.godot_bin_or_skip()
    http, ws = allocate_free_ports(2)
    smoke = fixture.load_smoke_script()
    project, env = _project_without_uv(tmp_path, http, ws)
    version = fixture.read_plugin_version(fixture.PLUGIN_ROOT / "plugin.cfg")
    command, _ = smoke.prepare_local_server_runtime(project / ".isolated", "server", version)
    try:
        with _editor(godot, project, env, "first-run") as editor:
            blocked = json.loads(_wait(project / "blocked.json", [editor]))
            uvx = Path(env["HOME"]) / ".local" / "bin" / "uvx"
            uvx.parent.mkdir(parents=True)
            payload = project / ".isolated" / "fake_uvx.py"
            payload.write_text(FAKE_UVX.format(command=command), encoding="utf-8")
            python, script = shlex.quote(str(smoke.smoke_python())), shlex.quote(str(payload))
            uvx.write_text(f'#!/bin/sh\nexec {python} {script} "$@"\n', encoding="utf-8")
            uvx.chmod(0o700)
            (project / "installed").touch()
            started = json.loads(_wait(project / "started.json", [editor]))
    finally:
        _stop_server_on(http)
    log = editor[1].read_text(encoding="utf-8", errors="replace")
    print("\n".join(line for line in log.splitlines() if "MCP |" in line or "_TEST |" in line))
    assert blocked["setup_visible"]
    assert "astral.sh/uv/install.sh" in blocked["command"]
    assert started["connected"] and started["managed"] and not started["setup_visible"]
    assert started["plugin"] == blocked["plugin"], "the plugin was not reloaded"
    assert "SCRIPT ERROR" not in log


def test_set_up_for_me_downloads_uv_and_starts_the_server(tmp_path: Path) -> None:
    """The real download, by Godot, of the build pinned for this system."""
    godot = fixture.godot_bin_or_skip()
    http, ws = allocate_free_ports(2)
    project, env = _project_without_uv(tmp_path, http, ws)
    _trust_extra_certificates(env, godot)
    version = fixture.read_plugin_version(fixture.PLUGIN_ROOT / "plugin.cfg")
    env |= {"UV_SETUP_BY": "click", "UV_SETUP_SECONDS": "280"}
    (project / "installed").touch()
    try:
        with _editor(godot, project, env, "first-run") as editor:
            blocked = json.loads(_wait(project / "blocked.json", [editor]))
            started = json.loads(_wait(project / "started.json", [editor], 290))
    finally:
        _stop_server_on(http)
    log = editor[1].read_text(encoding="utf-8", errors="replace")
    print(started)
    print("\n".join(line for line in log.splitlines() if "MCP |" in line or "_TEST |" in line))
    assert started["failed"] == ""
    assert "Checking and unpacking uv…" in started["progress"]
    base = Path(env["LOCALAPPDATA"]) if os.name == "nt" else Path(env["HOME"], ".local", "share")
    uvx = Path(started["uvx"])
    assert uvx.parent.parent == base / "godot-ai" / "uv"
    assert [entry.name for entry in uvx.parent.parent.iterdir()] == [uvx.parent.name]
    reported = subprocess.run([uvx, "--version"], capture_output=True, text=True, timeout=30)
    assert uvx.parent.name in reported.stdout
    assert started["plugin"] == blocked["plugin"], "the plugin was not reloaded"
    assert "MCP | using uvx" in log
    ## A release candidate's server is not on PyPI yet, so uv cannot start it.
    if _is_published(version):
        assert started["connected"] and started["managed"]
    assert "SCRIPT ERROR" not in log
