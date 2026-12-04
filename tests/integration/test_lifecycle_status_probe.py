"""Exercise the real Godot status probe against delayed and refusing listeners."""

import json
import shutil
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import pytest

from godot_ai.transport import status_proof
from tests.integration._self_update_fixture import (
    PLUGIN_ROOT,
    godot_bin_or_skip,
    run_godot_editor,
)

pytestmark = pytest.mark.editor
HTTP = "h" * 32
INSTANCE = "b" * 32

DRIVER = '''@tool
extends Node
const Lifecycle := preload("res://addons/godot_ai/utils/server_lifecycle.gd")

func _ready() -> void:
    if Engine.is_editor_hint():
        run.call_deferred()

func run() -> void:
    var record := {"http": OS.get_environment("PROBE_TOKEN"),
        "instance_nonce": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}
    var result := Lifecycle._probe_with_capability(
        int(OS.get_environment("PROBE_PORT")), record, 3000)
    result["matches_record"] = Lifecycle._authenticated_status_matches_record(result, record)
    var file := FileAccess.open("res://result.json", FileAccess.WRITE)
    file.store_string(JSON.stringify(result))
    file.close()
    get_tree().quit()
'''


REFUSAL = json.dumps(
    {"error": {"code": "TRANSPORT_AUTH_REQUIRED", "message": "capability required"}}
).encode()

## What the listener on the port is, and what the probe must conclude:
## (status code, error, reachable, pre-proof wording flag).
LISTENERS = {
    # A current backend holding the record's capability; slower than the
    # former 800 ms probe budget, inside the three-second allowance.
    "slow-authenticated": (200, "", True, False),
    # A current backend with another capability refuses the proof.
    "foreign-403": (403, "http_403", False, False),
    # #1339: an impostor answers 200 with a perfect status body but cannot
    # produce the response proof.
    "impostor-200": (200, "unproven_listener", False, False),
    # A godot-ai backend from before the proof refuses the unknown scheme
    # and does not advertise proof support.
    "pre-proof-401": (401, "http_401", False, True),
}


@pytest.mark.parametrize("listener", sorted(LISTENERS))
def test_real_godot_status_probe_proves_the_listener_without_the_bearer(
    tmp_path: Path, listener: str,
) -> None:
    godot = godot_bin_or_skip()
    project = tmp_path / "probe"
    shutil.copytree(PLUGIN_ROOT, project / "addons" / "godot_ai")
    (project / "project.godot").write_text(
        'config_version=5\n[application]\nconfig/name="Status probe test"\n'
        '[autoload]\nProbeDriver="*res://driver.gd"\n', encoding="utf-8",
    )
    (project / "driver.gd").write_text(DRIVER, encoding="utf-8")
    requests: list[tuple[str, str]] = []
    status_body = json.dumps({"name": "godot-ai", "server_version": "4.0.0",
                              "ws_port": 19500, "instance_id": INSTANCE}).encode()

    class Handler(BaseHTTPRequestHandler):
        # Keep explicit-length responses persistent, like the real backend.
        # An HTTP/1.0 zero-body close is safely refused by Godot but can surface
        # as response_status_8 before its status code is projected.
        protocol_version = "HTTP/1.1"

        def setup(self) -> None:
            super().setup()
            self.connection.settimeout(5)

        def reply(self, code: int, body: bytes, proof: str = "") -> None:
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            if proof:
                self.send_header(status_proof.RESPONSE_PROOF_HEADER, proof)
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self) -> None:
            requests.append((self.path, str(self.headers)))
            challenge = self.headers.get(status_proof.CHALLENGE_HEADER, "")
            proven = self.headers.get("Authorization") == (
                f"{status_proof.AUTH_SCHEME} {status_proof.request_proof(HTTP, challenge)}"
            )
            if listener == "impostor-200":
                self.reply(200, status_body)
            elif listener == "pre-proof-401":
                self.reply(401, REFUSAL)
            elif not proven:
                self.reply(403, b"")
            else:
                time.sleep(1.2)
                self.reply(
                    200, status_body, status_proof.response_proof(HTTP, challenge, status_body)
                )

        def log_message(self, _format: str, *args: object) -> None:
            pass

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            token = "x" * 32 if listener == "foreign-403" else HTTP
            log = run_godot_editor(
                project, godot, allow_headless=False, timeout=60,
                environment={"PROBE_PORT": str(server.server_port), "PROBE_TOKEN": token},
            )
        finally:
            server.shutdown()
            worker.join(timeout=6)
        assert not worker.is_alive(), "bounded HTTP fixture must finish before teardown"
    assert "SCRIPT ERROR:" not in log
    assert [path for path, _headers in requests] == ["/godot-ai/status"]
    ## The capability is never on the wire, whoever answers.
    assert token not in requests[0][1]
    assert "Bearer" not in requests[0][1]
    result = json.loads((project / "result.json").read_text(encoding="utf-8"))
    code, error, reachable, pre_proof = LISTENERS[listener]
    assert result["status_code"] == code, result
    assert result["error"] == error, result
    assert result["reachable"] is reachable, result
    assert result["matches_record"] is reachable, result
    assert bool(result.get("pre_proof_server", False)) is pre_proof, result
    if reachable:
        assert result["name"] == "godot-ai"
        assert result["version"] == "4.0.0"
        assert result["instance_id"] == INSTANCE
        assert result["ws_port"] == 19500
    else:
        assert result["instance_id"] == ""
        assert result["name"] == ""
