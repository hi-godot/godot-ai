"""A backend whose HTTP listener dies must exit and free the WebSocket port."""

from __future__ import annotations

import asyncio
import http.client
import os
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path
from types import SimpleNamespace

import pytest
import uvicorn

from godot_ai import server as server_module
from godot_ai.server import (
    ACCEPT_FAILED_MESSAGE,
    exit_on_dead_listener,
    listener_exit_request,
    listener_probe_host,
    watch_http_listener,
)
from godot_ai.transport.capability import read_capabilities
from godot_ai.transport.origin_guard import parse_allow_hosts
from tests.conftest import create_test_server, isolate_capability_directory

## The lifecycle under test never binds these; they only feed the factory.
FAKE_WS_PORT = 9564
FAKE_HTTP_PORT = 8124

needs_proactor = pytest.mark.skipif(
    os.name != "nt", reason="proactor accept failure is Windows-only"
)
ROOT = Path(__file__).resolve().parents[2]
## The exit is bounded by the shutdown path (SIGINT into uvicorn's graceful
## close); a longer hang means a bug this test must surface, not a slow boot.
CHILD_EXIT_TIMEOUT_S = 30  # shutdown budget: see exit_on_dead_listener in src/godot_ai/server.py
KILL_WAIT_TIMEOUT_S = 5  # force-kill wait: see subprocess.Popen.kill in the Python stdlib docs

## Child: every accept completed after the marker exists fails the way AcceptEx
## does when a client resets mid-handshake (ERROR_NETNAME_DELETED). CPython's
## proactor then closes the listener for good and only logs it.
CHILD = """
import asyncio, sys
from asyncio import windows_events
from pathlib import Path
from godot_ai import main

marker = Path(sys.argv[1])
real_accept = windows_events.IocpProactor.accept

def accept(self, listener):
    inner = real_accept(self, listener)
    outer = self._loop.create_future()
    def finish(done):
        if outer.done():
            return
        if done.cancelled():
            outer.cancel()
        elif marker.exists():
            outer.set_exception(OSError(None, "network name deleted", None, 64))
        elif done.exception() is not None:
            outer.set_exception(done.exception())
        else:
            outer.set_result(done.result())
    inner.add_done_callback(finish)
    outer.add_done_callback(lambda f: f.cancelled() and inner.cancel())
    return outer

windows_events.IocpProactor.accept = accept
main(sys.argv[2:])
"""


@needs_proactor
def test_dead_http_listener_exits_and_releases_websocket_port(tmp_path):
    with socket.socket() as http_socket, socket.socket() as ws_socket:
        http_socket.bind(("127.0.0.1", 0))
        ws_socket.bind(("127.0.0.1", 0))
        port, ws_port = http_socket.getsockname()[1], ws_socket.getsockname()[1]
    env = dict(os.environ, PYTHONPATH=str(ROOT / "src"), GODOT_AI_DISABLE_TELEMETRY="true")
    for name in ("GODOT_AI_HTTP_CAPABILITY", "GODOT_AI_WS_TOKEN", "GODOT_AI_OWNER_PID"):
        env.pop(name, None)
    script, marker = tmp_path / "child.py", tmp_path / "fail-accept"
    script.write_text(CHILD, encoding="utf-8")
    with (tmp_path / "backend.log").open("wb") as log:
        child = subprocess.Popen(
            [
                sys.executable,
                str(script),
                str(marker),
                "--transport",
                "streamable-http",
                "--port",
                str(port),
                "--ws-port",
                str(ws_port),
            ],
            env=env,
            stdout=log,
            stderr=subprocess.STDOUT,
        )
    try:
        deadline = time.monotonic() + 45
        while read_capabilities(port) is None:
            assert child.poll() is None, "backend exited early; inspect backend.log"
            assert time.monotonic() < deadline, "backend never published capabilities"
            time.sleep(0.05)
        marker.touch()
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
        try:
            connection.request("GET", "/godot-ai/status")
            connection.getresponse()
        except (OSError, http.client.HTTPException):
            pass
        finally:
            connection.close()
        child.wait(timeout=CHILD_EXIT_TIMEOUT_S)
    finally:
        if child.poll() is None:
            child.kill()
            child.wait(timeout=KILL_WAIT_TIMEOUT_S)
            pytest.fail("backend kept running without an HTTP listener")
    assert read_capabilities(port) is None, "shutdown must unwind the capability record"
    with socket.socket() as released:
        released.bind(("127.0.0.1", ws_port))


async def test_http_listener_probe_exits_only_after_first_success():
    calls: list[bool] = []
    server_sock = socket.socket()
    task: asyncio.Task | None = None
    try:
        ## Bound but not listening: probes fail as on a slow boot, and a
        ## failure before the first success must not trigger the exit.
        server_sock.bind(("127.0.0.1", 0))
        port = server_sock.getsockname()[1]
        task = asyncio.create_task(
            watch_http_listener(
                port,
                poll_seconds=0.02,
                probe_timeout=0.05,
                shutdown=lambda: calls.append(True),
            )
        )
        await asyncio.sleep(0.1)
        assert calls == [], "a failure before the first success must not exit"

        server_sock.listen(5)
        await asyncio.sleep(0.1)  ## first success arms the guard

        server_sock.close()
        await asyncio.sleep(0.025)
        assert calls == [], "one failure below the threshold must not exit"
        await asyncio.wait_for(task, timeout=2.0)
        assert calls == [True], "consecutive failures past the threshold must exit"
    finally:
        server_sock.close()
        if task is not None:
            task.cancel()
            try:
                await task
            except asyncio.CancelledError:
                pass


async def test_accept_failure_signals_once_and_restores_the_handler(monkeypatch):
    signals: list[int] = []
    seen: list[str] = []
    monkeypatch.setattr(signal, "raise_signal", signals.append)
    loop = asyncio.get_running_loop()
    original = loop.get_exception_handler()

    def previous(_loop, context):
        seen.append(context["message"])

    loop.set_exception_handler(previous)
    try:
        request = listener_exit_request()
        restore = exit_on_dead_listener(loop, request)
        loop.call_exception_handler({"message": "unrelated"})
        assert signals == [], "other loop errors must not exit"

        loop.call_exception_handler({"message": ACCEPT_FAILED_MESSAGE})
        loop.call_exception_handler({"message": ACCEPT_FAILED_MESSAGE})
        request()  ## the probe trigger shares the same one-shot request
        assert signals == [signal.SIGINT]
        assert seen == ["unrelated", ACCEPT_FAILED_MESSAGE, ACCEPT_FAILED_MESSAGE]

        restore()
        assert loop.get_exception_handler() is previous
    finally:
        loop.set_exception_handler(original)


@pytest.mark.parametrize("armed", [False, True])
async def test_lifespan_arms_listener_triggers_only_on_request(monkeypatch, tmp_path, armed):
    probed = asyncio.Event()

    class FakeWebSocketServer:
        def __init__(self, _registry, *, port: int, auth_token: str) -> None:
            self.port = port

        async def start(self) -> None:
            await asyncio.Event().wait()

        async def wait_until_ready(self) -> None:
            return None

    async def fake_watch_http_listener(_http_port, **_kwargs) -> None:
        probed.set()
        await asyncio.Event().wait()

    monkeypatch.setattr(server_module, "GodotWebSocketServer", FakeWebSocketServer)
    monkeypatch.setattr(
        server_module,
        "GodotClient",
        lambda *_args: SimpleNamespace(default_hint_policy="preserve"),
    )
    monkeypatch.setattr(server_module, "watch_http_listener", fake_watch_http_listener)
    monkeypatch.setattr(server_module, "should_arm_reaper", lambda _owner_pid: False)
    monkeypatch.setattr(server_module, "should_arm_idle_exit", lambda _owner_pid: False)
    monkeypatch.setattr(server_module, "should_arm_attach_idle_exit", lambda: False)
    monkeypatch.setattr(server_module, "shutdown_if_initialized", lambda: None)
    isolate_capability_directory(monkeypatch, tmp_path)

    loop = asyncio.get_running_loop()
    before = loop.get_exception_handler()
    ## The default is what in-process hosts and --reload get.
    options = {"exit_on_listener_loss": True} if armed else {}
    server = create_test_server(ws_port=FAKE_WS_PORT, http_port=FAKE_HTTP_PORT, **options)
    async with server._lifespan(server):
        await asyncio.sleep(0)
        assert probed.is_set() is armed
        assert (loop.get_exception_handler() is not before) is armed
    assert loop.get_exception_handler() is before


@pytest.mark.parametrize(
    ("allow_hosts", "configured_host", "expected"),
    [
        (None, "127.0.0.1", "127.0.0.1"),
        (None, "::", "::1"),
        (None, "::1", "::1"),
        (["::1/128"], "127.0.0.1", "::1"),
        (["fd00::/8"], "127.0.0.1", "::1"),
        (["203.0.113.0/24"], "::", "127.0.0.1"),
        (["203.0.113.0/24", "::1/128"], "::", "127.0.0.1"),
    ],
)
def test_listener_probe_host_matches_listener_family(allow_hosts, configured_host, expected):
    networks = parse_allow_hosts(allow_hosts) if allow_hosts is not None else None
    assert listener_probe_host(networks, configured_host=configured_host) == expected


async def test_lifespan_passes_ipv6_probe_host_for_ipv6_listener(monkeypatch, tmp_path):
    captured_hosts: list[str] = []

    class FakeWebSocketServer:
        def __init__(self, _registry, *, port: int, auth_token: str) -> None:
            self.port = port

        async def start(self) -> None:
            await asyncio.Event().wait()

        async def wait_until_ready(self) -> None:
            return None

    async def fake_watch_http_listener(_http_port, **kwargs) -> None:
        captured_hosts.append(kwargs["host"])
        await asyncio.Event().wait()

    monkeypatch.setattr(server_module, "GodotWebSocketServer", FakeWebSocketServer)
    monkeypatch.setattr(
        server_module,
        "GodotClient",
        lambda *_args: SimpleNamespace(default_hint_policy="preserve"),
    )
    monkeypatch.setattr(server_module, "watch_http_listener", fake_watch_http_listener)
    monkeypatch.setattr(server_module, "should_arm_reaper", lambda _owner_pid: False)
    monkeypatch.setattr(server_module, "should_arm_idle_exit", lambda _owner_pid: False)
    monkeypatch.setattr(server_module, "should_arm_attach_idle_exit", lambda: False)
    monkeypatch.setattr(server_module, "shutdown_if_initialized", lambda: None)
    isolate_capability_directory(monkeypatch, tmp_path)

    server = create_test_server(
        ws_port=FAKE_WS_PORT,
        http_port=FAKE_HTTP_PORT,
        allow_host_networks=parse_allow_hosts(["::1/128"]),
        exit_on_listener_loss=True,
    )
    async with server._lifespan(server):
        await asyncio.sleep(0)

    assert captured_hosts == ["::1"]


async def test_http_listener_probe_supports_ipv6_loopback():
    calls: list[bool] = []
    server_sock: socket.socket | None = None
    task: asyncio.Task | None = None
    try:
        try:
            server_sock = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
            server_sock.bind(("::1", 0))
        except OSError as exc:
            pytest.skip(f"IPv6 loopback unavailable: {exc}")
        port = server_sock.getsockname()[1]
        task = asyncio.create_task(
            watch_http_listener(
                port,
                host="::1",
                poll_seconds=0.02,
                probe_timeout=0.05,
                shutdown=lambda: calls.append(True),
            )
        )
        server_sock.listen(5)
        await asyncio.sleep(0.1)

        server_sock.close()
        await asyncio.wait_for(task, timeout=2.0)
        assert calls == [True]
    finally:
        if server_sock is not None:
            server_sock.close()
        if task is not None:
            task.cancel()
            try:
                await task
            except asyncio.CancelledError:
                pass


async def test_listener_exit_request_and_probe_suppress_signal_when_shutting_down(monkeypatch):
    signals: list[int] = []
    monkeypatch.setattr(signal, "raise_signal", signals.append)

    request = listener_exit_request(is_shutting_down=lambda: True)
    request()
    assert signals == [], "already-shutting-down server must not receive a second SIGINT"

    calls: list[bool] = []
    shutting_down = False
    server_sock = socket.socket()
    task: asyncio.Task | None = None
    try:
        server_sock.bind(("127.0.0.1", 0))
        server_sock.listen(5)
        port = server_sock.getsockname()[1]
        task = asyncio.create_task(
            watch_http_listener(
                port,
                poll_seconds=0.02,
                probe_timeout=0.05,
                shutdown=lambda: calls.append(True),
                stop_when=lambda: shutting_down,
            )
        )
        await asyncio.sleep(0.08)

        server_sock.close()
        await asyncio.sleep(0.03)
        shutting_down = True
        await asyncio.wait_for(task, timeout=2.0)
        assert calls == [], "ordinary shutdown must stop the probe before shutdown() fires"
    finally:
        server_sock.close()
        if task is not None:
            task.cancel()
            try:
                await task
            except asyncio.CancelledError:
                pass


async def test_probe_stops_on_ordinary_shutdown_without_cutting_drain_short(monkeypatch, tmp_path):
    class FakeWebSocketServer:
        def __init__(self, _registry, *, port: int, auth_token: str) -> None:
            self.port = port

        async def start(self) -> None:
            await asyncio.Event().wait()

        async def wait_until_ready(self) -> None:
            return None

    monkeypatch.setattr(server_module, "GodotWebSocketServer", FakeWebSocketServer)
    monkeypatch.setattr(
        server_module,
        "GodotClient",
        lambda *_args: SimpleNamespace(default_hint_policy="preserve"),
    )
    monkeypatch.setattr(server_module, "should_arm_reaper", lambda _owner_pid: False)
    monkeypatch.setattr(server_module, "should_arm_idle_exit", lambda _owner_pid: False)
    monkeypatch.setattr(server_module, "should_arm_attach_idle_exit", lambda: False)
    monkeypatch.setattr(server_module, "shutdown_if_initialized", lambda: None)
    monkeypatch.setenv("GODOT_AI_REAPER_POLL_SECONDS", "0.02")
    isolate_capability_directory(monkeypatch, tmp_path)

    with socket.socket() as ws_sock:
        ws_sock.bind(("127.0.0.1", 0))
        ws_port = ws_sock.getsockname()[1]

    http_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    http_sock.bind(("127.0.0.1", 0))
    http_sock.listen(socket.SOMAXCONN)
    http_port = http_sock.getsockname()[1]

    mcp_server = create_test_server(
        ws_port=ws_port,
        http_port=http_port,
        exit_on_listener_loss=True,
    )
    inner_app = mcp_server.http_app(transport="streamable-http")

    detector = server_module._uvicorn_shutting_down()
    in_flight_started = asyncio.Event()
    lifespan_shutdown_completed = False
    detected_during_drain = False
    lifespan_completed_during_drain: bool | None = None

    async def app(scope, receive, send):
        nonlocal lifespan_shutdown_completed, detected_during_drain, lifespan_completed_during_drain
        if scope["type"] == "lifespan":
            async def tracked_send(message):
                nonlocal lifespan_shutdown_completed
                if message["type"] == "lifespan.shutdown.complete":
                    lifespan_shutdown_completed = True
                await send(message)

            await inner_app(scope, receive, tracked_send)
            return
        if scope["type"] == "http" and scope.get("path") == "/slow-drain":
            in_flight_started.set()
            ## Hold longer than 3 * poll_seconds (0.06s) so an unguarded probe
            ## would fire SIGINT during uvicorn's graceful drain.
            await asyncio.sleep(0.25)
            detected_during_drain = detector()
            lifespan_completed_during_drain = lifespan_shutdown_completed
            body = b"drained"
            await send(
                {
                    "type": "http.response.start",
                    "status": 200,
                    "headers": [(b"content-length", str(len(body)).encode("ascii"))],
                }
            )
            await send({"type": "http.response.body", "body": body, "more_body": False})
            return
        await inner_app(scope, receive, send)

    previous_sigterm = signal.getsignal(signal.SIGTERM)
    signal.signal(signal.SIGTERM, lambda *_args: None)
    try:
        async with mcp_server._lifespan_manager():
            uvicorn_server = uvicorn.Server(
                uvicorn.Config(
                    app,
                    host="127.0.0.1",
                    port=http_port,
                    timeout_graceful_shutdown=2,
                    lifespan="on",
                    log_level="warning",
                )
            )
            serve_task = asyncio.create_task(uvicorn_server.serve(sockets=[http_sock]))
            while not uvicorn_server.started:
                await asyncio.sleep(0.01)
            ## Let watch_http_listener complete its first healthy poll and arm.
            await asyncio.sleep(0.08)
            assert detector() is False

            reader, writer = await asyncio.open_connection("127.0.0.1", http_port)
            try:
                request_bytes = (
                    f"GET /slow-drain HTTP/1.1\r\n"
                    f"Host: 127.0.0.1:{http_port}\r\n"
                    "Connection: close\r\n\r\n"
                ).encode("ascii")
                writer.write(request_bytes)
                await writer.drain()
                await asyncio.wait_for(in_flight_started.wait(), timeout=2.0)

                signal.raise_signal(signal.SIGTERM)
                response = await asyncio.wait_for(reader.read(), timeout=2.0)
            finally:
                writer.close()
                try:
                    await writer.wait_closed()
                except (ConnectionError, OSError):
                    pass

            await asyncio.wait_for(serve_task, timeout=2.0)
    finally:
        signal.signal(signal.SIGTERM, previous_sigterm)
        http_sock.close()

    assert b"200 OK" in response
    assert response.endswith(b"drained")
    assert detected_during_drain is True
    assert lifespan_completed_during_drain is False
    assert uvicorn_server.force_exit is False
    assert lifespan_shutdown_completed is True


def test_uvicorn_shutting_down_ignores_non_uvicorn_signal_handlers():
    class FakeOwner:
        should_exit = True
        force_exit = True

        def handle_exit(self, _sig, _frame):
            return None

    fake = FakeOwner()
    previous_sigterm = signal.getsignal(signal.SIGTERM)
    signal.signal(signal.SIGTERM, fake.handle_exit)
    try:
        detector = server_module._uvicorn_shutting_down()
        assert detector() is False
    finally:
        signal.signal(signal.SIGTERM, previous_sigterm)


async def test_lifespan_does_not_leak_loop_handler_on_post_publish_error(monkeypatch, tmp_path):
    class FakeWebSocketServer:
        def __init__(self, _registry, *, port: int, auth_token: str) -> None:
            self.port = port

        async def start(self) -> None:
            await asyncio.Event().wait()

        async def wait_until_ready(self) -> None:
            return None

    monkeypatch.setattr(server_module, "GodotWebSocketServer", FakeWebSocketServer)
    monkeypatch.setattr(
        server_module,
        "GodotClient",
        lambda *_args: SimpleNamespace(default_hint_policy="preserve"),
    )
    monkeypatch.setattr(server_module, "should_arm_reaper", lambda _owner_pid: False)
    monkeypatch.setattr(server_module, "should_arm_idle_exit", lambda _owner_pid: False)
    monkeypatch.setattr(server_module, "should_arm_attach_idle_exit", lambda: False)
    monkeypatch.setattr(
        server_module,
        "poll_seconds_from_env",
        lambda: (_ for _ in ()).throw(RuntimeError("boom")),
    )
    monkeypatch.setattr(server_module, "shutdown_if_initialized", lambda: None)
    isolate_capability_directory(monkeypatch, tmp_path)

    loop = asyncio.get_running_loop()
    before = loop.get_exception_handler()
    server = create_test_server(
        ws_port=FAKE_WS_PORT,
        http_port=FAKE_HTTP_PORT,
        exit_on_listener_loss=True,
    )
    with pytest.raises(RuntimeError, match="boom"):
        async with server._lifespan(server):
            pass
    assert loop.get_exception_handler() is before
