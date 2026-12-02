"""A server that loses the HTTP port claim must exit on its own, on every OS.

The lifespan waits for the incumbent to release the claim, then raises; the
only worker thread in the process is telemetry's daemon, so that uncaught
failure ends the process. This drives the real path in a subprocess so a claim
loser that outlives its failed startup shows up here as a failure, not as a
zombie in a spawn storm.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

from godot_ai.transport.capability import acquire_port_claim, read_capabilities
from tests.conftest import allocate_free_ports

## The claim loop waits ten seconds for the incumbent (the claim deadline in
## create_server); the rest covers interpreter startup and the exit itself.
## A process still alive after that is stuck, not slow.
CLAIM_LOSER_EXIT_TIMEOUT_S = 40
KILL_WAIT_TIMEOUT_S = 5  # force-kill wait before the test lets a stuck child go
ROOT = Path(__file__).resolve().parents[2]


def _environment(tmp_path: Path) -> tuple[dict[str, str], Path]:
    """A child environment whose capability records live under ``tmp_path``.

    Returns the environment and the directory the child resolves, so the test
    can hold the claim on the very file the child tries to lock. Windows reads
    the records from ``%LOCALAPPDATA%`` and rejects ``GODOT_AI_CAPABILITY_DIR``;
    POSIX takes the override.
    """
    env = dict(os.environ)
    for name in (
        "GODOT_AI_HTTP_CAPABILITY",
        "GODOT_AI_WS_TOKEN",
        "GODOT_AI_OWNER_PID",
        "GODOT_AI_PLUGIN_SPAWNED",
        "GODOT_AI_DEV_TRANSPORT",
    ):
        env.pop(name, None)
    root = tmp_path / "profile"
    env.update(PYTHONPATH=str(ROOT / "src"), GODOT_AI_DISABLE_TELEMETRY="true")
    if os.name == "nt":
        env.pop("GODOT_AI_CAPABILITY_DIR", None)
        env["LOCALAPPDATA"] = str(root)
        return env, root / "godot-ai" / "capabilities"
    env["GODOT_AI_CAPABILITY_DIR"] = str(root / "capabilities")
    return env, root / "capabilities"


def test_claim_loser_exits_on_its_own_after_its_failed_lifespan(tmp_path):
    http_port, ws_port = allocate_free_ports(2)
    env, directory = _environment(tmp_path)
    ## This process stands in for the incumbent: it holds the real claim, so
    ## the child's lifespan waits for the port and then fails exactly as a
    ## loser of a simultaneous launch does.
    incumbent = acquire_port_claim(http_port, directory)
    report = tmp_path / "startup-report.json"
    try:
        with (tmp_path / "loser.log").open("wb") as log:
            loser = subprocess.Popen(
                [
                    sys.executable, "-m", "godot_ai",
                    "--transport", "streamable-http",
                    "--port", str(http_port), "--ws-port", str(ws_port),
                    "--startup-report", str(report),
                ],
                env=env, stdout=log, stderr=subprocess.STDOUT,
            )
        try:
            ## No timer may be needed for this: the failed lifespan alone
            ## takes the process down. The status is only checked for
            ## "not success" because the runner sets the exact number.
            returncode = loser.wait(timeout=CLAIM_LOSER_EXIT_TIMEOUT_S)
            assert returncode != 0, "a claim loser must report a failed start"
        except subprocess.TimeoutExpired:
            pytest.fail("the claim loser outlived its failed lifespan; inspect loser.log")
        finally:
            if loser.poll() is None:
                loser.kill()
                loser.wait(timeout=KILL_WAIT_TIMEOUT_S)
        assert read_capabilities(http_port, directory) is None, "a loser never publishes a record"
        ## The first report wins: the editor reads the specific cause, not the
        ## traceback that ends the process.
        written = json.loads(report.read_text(encoding="utf-8"))
        assert written["error"] == "RuntimeError"
        expected = f"HTTP port {http_port} is already claimed by another godot-ai server"
        assert written["message"] == expected
    finally:
        incumbent.release()
