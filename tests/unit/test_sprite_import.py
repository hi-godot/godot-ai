"""Server side of ``resource_manage(op="sprite_import")``: download rules and dispatch."""

from __future__ import annotations

import base64
import socket

import httpx
import pytest

from godot_ai.godot_client.client import GodotCommandError
from godot_ai.handlers import resource as resource_handlers
from godot_ai.services import image_download

PNG = image_download.PNG_SIGNATURE + b"\x00" * 32
PUBLIC, PRIVATE = "93.184.215.14", "10.0.0.5"


class _Peer(httpx.AsyncBaseTransport):
    """Answers from a table and reports a chosen connected address."""

    def __init__(self, replies: dict[str, httpx.Response], peer: str):
        self.replies, self.peer, self.requested = replies, peer, []

    async def handle_async_request(self, request: httpx.Request) -> httpx.Response:
        self.requested.append(str(request.url))
        response = self.replies[str(request.url)]
        response.extensions["network_stream"] = self
        return response

    def get_extra_info(self, name: str):
        return (self.peer, 443) if name == "server_addr" else None


@pytest.fixture
def web(monkeypatch):
    hosts = {"art.example": PUBLIC, "inside.example": PRIVATE, "cdn.example": PUBLIC}

    def resolve(host, port, *args, **kwargs):
        address = hosts.get(host, host)
        family = socket.AF_INET6 if ":" in address else socket.AF_INET
        return [(family, socket.SOCK_STREAM, 6, "", (address, port))]

    monkeypatch.setattr(socket, "getaddrinfo", resolve)
    real_client = httpx.AsyncClient

    def install(replies, peer=PUBLIC):
        transport = _Peer(replies, peer)
        monkeypatch.setattr(
            image_download.httpx,
            "AsyncClient",
            lambda **kwargs: real_client(transport=transport, **kwargs),
        )
        return transport

    return install


async def test_download_returns_the_png(web):
    web({"https://art.example/a.png": httpx.Response(200, content=PNG)})
    assert await image_download.download_png("https://art.example/a.png") == PNG


async def test_download_follows_a_public_redirect(web):
    web(
        {
            "https://art.example/a": httpx.Response(302, headers={"location": "//cdn.example/b"}),
            "https://cdn.example/b": httpx.Response(200, content=PNG),
        }
    )
    assert await image_download.download_png("https://art.example/a") == PNG


@pytest.mark.parametrize(
    "url",
    [
        "http://art.example/a.png",
        "file:///etc/passwd",
        "https://user:secret@art.example/a.png",
        "https://inside.example/a.png",
        "https://127.0.0.1/a.png",
        "https://[::1]/a.png",
        "https://[::ffff:127.0.0.1]/a.png",
        "https://169.254.169.254/latest/meta-data",
        "not a url",
    ],
)
async def test_unsafe_urls_are_refused_before_any_request(web, url):
    transport = web({})
    with pytest.raises(GodotCommandError) as caught:
        await image_download.download_png(url)
    assert transport.requested == []
    assert "secret" not in str(caught.value)


async def test_redirect_into_a_private_network_is_refused(web):
    transport = web(
        {
            "https://art.example/a": httpx.Response(
                302, headers={"location": "https://inside.example/admin"}
            )
        }
    )
    with pytest.raises(GodotCommandError, match="public address"):
        await image_download.download_png("https://art.example/a")
    assert transport.requested == ["https://art.example/a"]


async def test_address_that_changes_after_the_check_is_refused(web):
    web({"https://art.example/a.png": httpx.Response(200, content=PNG)}, peer="127.0.0.1")
    with pytest.raises(GodotCommandError, match="public address"):
        await image_download.download_png("https://art.example/a.png")


@pytest.mark.parametrize(
    ("response", "reason"),
    [
        (httpx.Response(200, content=b"<html>sign in</html>"), "not a PNG"),
        (httpx.Response(404), "HTTP 404"),
        (
            httpx.Response(200, content=PNG + b"\x00" * image_download.MAX_IMAGE_BYTES),
            "larger than",
        ),
        (httpx.Response(302, headers={"location": "https://art.example/a.png"}), "redirects"),
    ],
)
async def test_bad_answers_are_refused_without_repeating_the_url(web, response, reason):
    url = "https://art.example/a.png"
    web({url: response})
    with pytest.raises(GodotCommandError, match=reason) as caught:
        await image_download.download_png(url)
    assert "art.example" not in str(caught.value)


class _Runtime:
    def __init__(self, replies):
        self.replies, self.sent = list(replies), []

    async def send_command(self, command, params=None, timeout=None):
        self.sent.append((command, params))
        reply = self.replies.pop(0)
        if isinstance(reply, Exception):
            raise reply
        return reply


@pytest.fixture
def writable(monkeypatch):
    async def ready(_runtime):
        return None

    monkeypatch.setattr(resource_handlers, "require_writable_async", ready)


async def test_import_sends_bytes_and_never_the_url(writable, monkeypatch):
    async def fetch(_url):
        return PNG

    monkeypatch.setattr(resource_handlers, "download_png", fetch)
    runtime = _Runtime([{"path": "res://a.png"}])
    await resource_handlers.sprite_import(
        runtime, "res://a.png", url="https://art.example/a.png?sig=1", frames=4, animation="run"
    )
    command, params = runtime.sent[0]
    assert command == "import_sprite"
    assert base64.b64decode(params["png_base64"]) == PNG
    assert params["frames"] == 4 and params["animation"] == "run"
    assert "url" not in params


async def test_import_without_url_downloads_nothing(writable):
    runtime = _Runtime([{"path": "res://a.png"}])
    await resource_handlers.sprite_import(runtime, "res://a.png")
    assert "png_base64" not in runtime.sent[0][1]


async def test_new_folder_is_scanned_and_the_request_sent_once_more(writable):
    unknown = GodotCommandError(
        "RESOURCE_NOT_FOUND", "not scanned", {"reason": "folder_not_scanned"}
    )
    runtime = _Runtime([unknown, {"scan_completed": True}, {"path": "res://new/a.png"}])
    result = await resource_handlers.sprite_import(runtime, "res://new/a.png")
    assert result == {"path": "res://new/a.png"}
    assert [name for name, _ in runtime.sent] == [
        "import_sprite",
        "scan_filesystem",
        "import_sprite",
    ]
    assert runtime.sent[0][1] == runtime.sent[2][1]


async def test_other_errors_are_not_retried(writable):
    runtime = _Runtime([GodotCommandError("INVALID_PARAMS", "exists")])
    with pytest.raises(GodotCommandError):
        await resource_handlers.sprite_import(runtime, "res://a.png")
    assert len(runtime.sent) == 1
