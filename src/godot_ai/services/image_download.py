"""Bounded PNG download for ``resource_manage(op="sprite_import")``.

The agent supplies the URL, so treat it as untrusted: HTTPS only, public
addresses only (checked for every hop, before the request and again on the
connected peer), a fixed size and time budget, and PNG bytes only. Nothing is
written here; the plugin validates the image and owns the project write.
"""

from __future__ import annotations

import asyncio
import ipaddress
import socket
from urllib.parse import urljoin, urlsplit

import httpx

from godot_ai.godot_client.client import GodotCommandError
from godot_ai.protocol.errors import ErrorCode

## Base64 grows this by a third, which stays well inside the 4 MiB WebSocket
## message limit. Pixel art is kilobytes; this leaves room for large sheets.
MAX_IMAGE_BYTES = 2 * 1024 * 1024
MAX_REDIRECTS = 3
TOTAL_TIMEOUT_SEC = 20.0
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"

_SAVE_IT_YOURSELF = (
    "Save the PNG inside the project yourself, then call sprite_import with only its path."
)


def _refuse(message: str) -> GodotCommandError:
    return GodotCommandError(
        code=ErrorCode.VALUE_OUT_OF_RANGE, message=f"url: {message}. {_SAVE_IT_YOURSELF}"
    )


def _require_public(address: str) -> None:
    ip = ipaddress.ip_address(address.split("%", 1)[0])
    mapped = getattr(ip, "ipv4_mapped", None)
    if not (mapped or ip).is_global or ip.is_multicast:
        raise _refuse("the host does not resolve to a public address")


def _parse(url: str) -> tuple[str, int]:
    try:
        parts = urlsplit(url)
        host, port = parts.hostname, parts.port or 443
    except ValueError as exc:
        raise _refuse("not a valid URL") from exc
    if parts.scheme != "https" or not host:
        raise _refuse("only https:// URLs are accepted")
    if parts.username is not None or parts.password is not None:
        raise _refuse("credentials in the URL are not accepted")
    return host, port


async def _check_host(url: str) -> None:
    host, port = _parse(url)
    try:
        rows = await asyncio.get_running_loop().getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except (OSError, UnicodeError) as exc:
        raise _refuse("the host could not be resolved") from exc
    if not rows:
        raise _refuse("the host could not be resolved")
    for row in rows:
        _require_public(str(row[4][0]))


def _check_peer(response: httpx.Response) -> None:
    """Re-check the address actually connected to, so DNS cannot change in between."""
    stream = response.extensions.get("network_stream")
    peer = stream.get_extra_info("server_addr") if stream is not None else None
    if not peer:
        raise _refuse("the connected address could not be verified")
    _require_public(str(peer[0]))


async def _read_png(response: httpx.Response) -> bytes:
    data = bytearray()
    async for chunk in response.aiter_bytes():
        data += chunk
        if len(data) > MAX_IMAGE_BYTES:
            raise _refuse(f"the image is larger than {MAX_IMAGE_BYTES} bytes")
    if not data.startswith(PNG_SIGNATURE):
        raise _refuse("the response is not a PNG image")
    return bytes(data)


async def _download(url: str) -> bytes:
    ## trust_env=False: a proxy would hide the peer address from _check_peer.
    async with httpx.AsyncClient(follow_redirects=False, trust_env=False) as client:
        for _ in range(MAX_REDIRECTS + 1):
            await _check_host(url)
            async with client.stream("GET", url, headers={"Accept": "image/png"}) as response:
                _check_peer(response)
                if response.is_redirect:
                    url = urljoin(url, response.headers["location"])
                    continue
                if response.status_code != httpx.codes.OK:
                    raise _refuse(f"the server answered HTTP {response.status_code}")
                return await _read_png(response)
    raise _refuse(f"more than {MAX_REDIRECTS} redirects")


async def download_png(url: str) -> bytes:
    """Return the PNG at ``url``. Error text never repeats the URL, which may be signed."""
    try:
        async with asyncio.timeout(TOTAL_TIMEOUT_SEC):
            return await _download(url)
    except TimeoutError as exc:
        raise _refuse(f"the download took longer than {TOTAL_TIMEOUT_SEC:.0f} seconds") from exc
    except (httpx.HTTPError, httpx.InvalidURL) as exc:
        raise _refuse(f"the download failed ({type(exc).__name__})") from exc
