"""The web hook must only reuse a verified session for this checkout."""

from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock

import pytest

from script import web_editor_status as probe

URL = "http://127.0.0.1:8123/mcp"


async def test_free_port_launches_editor(monkeypatch, tmp_path):
    connect = MagicMock(side_effect=ConnectionRefusedError)
    monkeypatch.setattr(probe.socket, "create_connection", connect)
    assert await probe.status(URL, tmp_path) == "launch"
    connect.assert_called_once_with(("127.0.0.1", 8123), timeout=2)


async def test_occupied_port_requires_authentication(monkeypatch, tmp_path):
    monkeypatch.setattr(probe.socket, "create_connection", MagicMock())
    monkeypatch.setattr(
        probe, "authorization_header", MagicMock(side_effect=RuntimeError("missing"))
    )
    with pytest.raises(RuntimeError, match="missing"):
        await probe.status(URL, tmp_path)


async def test_reuse_only_this_editor(monkeypatch, tmp_path):
    monkeypatch.setattr(probe.socket, "create_connection", MagicMock())
    monkeypatch.setattr(probe, "authorization_header", lambda url: "Bearer fixture")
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
