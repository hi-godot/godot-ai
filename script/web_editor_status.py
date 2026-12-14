"""Decide whether the Claude web hook needs to launch this checkout's editor."""

import asyncio
import os
import socket
from pathlib import Path
from urllib.parse import urlsplit

import httpx2
from fastmcp import Client
from fastmcp.client.transports import StreamableHttpTransport

from script._ci_session_guard import _select_session, _sessions
from script._transport_auth import authorization_header


async def status(url: str, project: Path) -> str:
    endpoint = urlsplit(url)
    if endpoint.scheme != "http" or endpoint.hostname not in {"localhost", "127.0.0.1", "::1"}:
        raise ValueError("The web editor requires a local MCP endpoint")
    try:
        with socket.create_connection((endpoint.hostname, endpoint.port or 80), timeout=2):
            pass
    except ConnectionRefusedError:
        return "launch"

    # An occupied port alone proves neither readiness nor checkout identity.
    transport = StreamableHttpTransport(
        url,
        headers={"Authorization": authorization_header(url)},
        httpx_client_factory=lambda **kw: httpx2.AsyncClient(trust_env=False, **kw),
    )
    async with Client(transport, timeout=5, init_timeout=5) as client:
        result = await client.call_tool("session_manage", {"op": "list"})
    if not _sessions(result.data):
        return "launch"
    _select_session(result.data, expected_project=str(project), explicit_pin="")
    return "connected"


if __name__ == "__main__":
    print(asyncio.run(status(os.environ["MCP_SERVER_URL"], Path("test_project"))))
