"""The web hook must only reuse a verified session for this checkout."""

from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock

import pytest

from script import web_editor_status as probe

URL = "http://127.0.0.1:8123/mcp"


@pytest.fixture(autouse=True)
def clear_pin(monkeypatch):
    monkeypatch.delenv("GODOT_AI_SESSION_ID", raising=False)


async def test_free_port_launches_editor(monkeypatch, tmp_path):
    connect = MagicMock(side_effect=ConnectionRefusedError)
    monkeypatch.setattr(probe.socket, "create_connection", connect)
    assert await probe.status(URL, tmp_path) == "launch"
    connect.assert_called_once_with(("127.0.0.1", 8123), timeout=2)


async def test_refused_connection_with_pinned_session_does_not_launch(monkeypatch, tmp_path):
    monkeypatch.setenv("GODOT_AI_SESSION_ID", "pinned")
    monkeypatch.setattr(
        probe.socket, "create_connection", MagicMock(side_effect=ConnectionRefusedError)
    )
    with pytest.raises(SystemExit, match="GODOT_AI_SESSION_ID"):
        await probe.status(URL, tmp_path)


async def test_occupied_port_requires_authentication(monkeypatch, tmp_path):
    monkeypatch.setattr(probe.socket, "create_connection", MagicMock())
    monkeypatch.setattr(probe, "raw_capability", MagicMock(side_effect=RuntimeError("missing")))
    with pytest.raises(RuntimeError, match="missing"):
        await probe.status(URL, tmp_path)


async def test_reuse_only_this_editor(monkeypatch, tmp_path):
    monkeypatch.setattr(probe.socket, "create_connection", MagicMock())
    monkeypatch.setattr(probe, "raw_capability", lambda url: "fixture")
    monkeypatch.setattr(probe, "probe_backend", AsyncMock(return_value=object()))
    client = MagicMock()
    call = AsyncMock()
    client.return_value.__aenter__.return_value.call_tool = call
    monkeypatch.setattr(probe, "Client", client)

    session = {"project_path": str(tmp_path), "session_id": "ours"}
    call.return_value = SimpleNamespace(data={"sessions": []})
    assert await probe.status(URL, tmp_path) == "launch"
    call.return_value = SimpleNamespace(data={"sessions": [session]})
    assert await probe.status(URL, tmp_path) == "connected"
    call.assert_awaited_with("session_manage", {"op": "list"})
    with pytest.raises(SystemExit):
        await probe.status(URL, tmp_path / "other")
    call.return_value = SimpleNamespace(data={"sessions": [session, session]})
    with pytest.raises(SystemExit):
        await probe.status(URL, tmp_path)

    other = {"project_path": str(tmp_path / "other"), "session_id": "other"}
    call.return_value = SimpleNamespace(data={"sessions": [session, other]})
    monkeypatch.setenv("GODOT_AI_SESSION_ID", "ours")
    assert await probe.status(URL, tmp_path) == "connected"
    monkeypatch.setenv("GODOT_AI_SESSION_ID", "other")
    with pytest.raises(SystemExit, match="Different checkout"):
        await probe.status(URL, tmp_path)
    call.return_value = SimpleNamespace(data={"sessions": []})
    with pytest.raises(SystemExit):
        await probe.status(URL, tmp_path)


async def test_unverified_listener_never_gets_bearer(monkeypatch, tmp_path):
    connect = MagicMock()
    monkeypatch.setattr(probe.socket, "create_connection", connect)
    monkeypatch.setattr(probe, "raw_capability", MagicMock(return_value="fixture"))
    proof = AsyncMock(return_value=None)
    monkeypatch.setattr(probe, "probe_backend", proof)
    transport = MagicMock()
    monkeypatch.setattr(probe, "StreamableHttpTransport", transport)
    with pytest.raises(RuntimeError, match="verify"):
        await probe.status("http://localhost:8123/mcp", tmp_path)
    connect.assert_called_once_with(("127.0.0.1", 8123), timeout=2)
    proof.assert_awaited_once_with(8123, "fixture", timeout=5)
    transport.assert_not_called()


@pytest.mark.parametrize("url", ["http://[::1]:8123/mcp", "http://user@127.0.0.1:8123/mcp"])
async def test_reject_unprobed_endpoints(url, tmp_path):
    with pytest.raises(ValueError, match="web editor"):
        await probe.status(url, tmp_path)
