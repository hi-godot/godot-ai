"""Decide whether the Claude web hook needs to launch this checkout's editor."""

import argparse
import asyncio
import os
import socket
from pathlib import Path
from urllib.parse import urlsplit

import httpx2
from fastmcp import Client
from fastmcp.client.transports import StreamableHttpTransport

from godot_ai.attach.ensure import probe_backend
from script._ci_session_guard import _normalized_project_path, _project_for_session, _sessions
from script._transport_auth import raw_capability


async def status(url: str, project: Path) -> str:
    endpoint = urlsplit(url)
    if (
        endpoint.scheme != "http"
        or endpoint.hostname not in {"localhost", "127.0.0.1"}
        or endpoint.username is not None
        or endpoint.password is not None
        or not endpoint.port
        or endpoint.path.rstrip("/") != "/mcp"
        or endpoint.query
        or endpoint.fragment
    ):
        raise ValueError("Use http://127.0.0.1:PORT/mcp for the web editor")
    # Use the exact IPv4 listener that probe_backend authenticates, even for localhost.
    port = endpoint.port
    url = f"http://127.0.0.1:{port}/mcp"
    pin = os.environ.get("GODOT_AI_SESSION_ID", "")
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=2):
            pass
    except ConnectionRefusedError:
        if pin:
            raise SystemExit("No server. Clear GODOT_AI_SESSION_ID to launch.") from None
        return "launch"

    # Use the same credential for the proof and the session query, even on rotation.
    capability = raw_capability(url)
    if await probe_backend(port, capability, timeout=5) is None:
        raise RuntimeError("Could not verify the Godot AI backend. Check MCP_SERVER_URL.")
    transport = StreamableHttpTransport(
        url,
        headers={"Authorization": f"Bearer {capability}"},
        httpx_client_factory=lambda **kw: httpx2.AsyncClient(trust_env=False, **kw),
    )
    async with Client(transport, timeout=5, init_timeout=5) as client:
        result = await client.call_tool("session_manage", {"op": "list"})
    sessions = _sessions(result.data)
    if not pin:
        if not sessions:
            return "launch"
        if len(sessions) > 1:
            raise SystemExit(
                "Multiple editors. Set GODOT_AI_SESSION_ID to this checkout's session "
                "from session_manage(op='list') and retry."
            )
        pin = sessions[0].get("session_id")
    actual = _project_for_session(result.data, session_id=pin)
    if _normalized_project_path(actual) != _normalized_project_path(str(project)):
        raise SystemExit("Different checkout. Check MCP_SERVER_URL and GODOT_AI_SESSION_ID.")
    return "connected"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=Path)
    print(asyncio.run(status(os.environ["MCP_SERVER_URL"], parser.parse_args().project)))
