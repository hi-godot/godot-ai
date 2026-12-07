"""Meshy tool dispatch and provider HTTP contract."""

import json

import httpx
import pytest
from fastmcp import Client

from godot_ai import __version__
from godot_ai.godot_client.client import GodotCommandError
from godot_ai.handlers import meshy
from godot_ai.protocol.errors import ErrorCode
from tests.conftest import allocate_free_port, create_test_server, isolate_capability_directory

_TASK_ID = "018a210d-8ba4-705c-b111-1f1776f7f578"
_GLB_URL = "https://assets.meshy.ai/test/model.glb"


@pytest.fixture
def mock_http(monkeypatch):
    async_client = httpx.AsyncClient
    monkeypatch.setenv("MESHY_API_KEY", "fake-test-key")

    def install(handler):
        monkeypatch.setattr(
            meshy.httpx,
            "AsyncClient",
            lambda **kwargs: async_client(transport=httpx.MockTransport(handler), **kwargs),
        )

    return install


async def test_text_to_3d_tool_without_an_editor(mock_http, monkeypatch, tmp_path):
    def handle(request):
        assert request.headers["authorization"] == "Bearer fake-test-key"
        assert request.headers["user-agent"] == f"godot-ai/{__version__}"
        if request.method == "POST":
            assert request.url == "https://api.meshy.ai/openapi/v2/text-to-3d"
            assert json.loads(request.content) == {
                "prompt": "a stylized stone lantern",
                "ai_model": "latest",
                "should_texture": False,
                "target_formats": ["glb"],
            }
            return httpx.Response(202, json={"id": _TASK_ID, "status": "PENDING"})
        assert request.method == "GET"
        assert request.url == f"https://api.meshy.ai/openapi/v2/tasks/{_TASK_ID}"
        return httpx.Response(
            200,
            json={
                "id": _TASK_ID,
                "type": "text-to-3d",
                "status": "SUCCEEDED",
                "progress": 100,
                "output": {"model_urls": {"glb": _GLB_URL}},
            },
        )

    mock_http(handle)
    isolate_capability_directory(monkeypatch, tmp_path / "capabilities")
    server = create_test_server(ws_port=0, http_port=allocate_free_port())
    async with Client(server) as client:
        created = await client.call_tool(
            "resource_manage",
            {"op": "meshy_generate", "params": {"prompt": " a stylized stone lantern "}},
        )
        assert created.structured_content == {"task_id": _TASK_ID, "status": "PENDING"}
        task = await client.call_tool(
            "resource_manage", {"op": "meshy_status", "params": {"task_id": _TASK_ID}}
        )
        assert task.structured_content == {
            "task_id": _TASK_ID,
            "status": "SUCCEEDED",
            "progress": 100,
            "glb_url": _GLB_URL,
        }


async def test_missing_key_and_invalid_arguments_do_not_call_meshy(mock_http, monkeypatch):
    def unexpected(request):
        pytest.fail("Invalid or unconfigured call reached Meshy")

    mock_http(unexpected)
    monkeypatch.delenv("MESHY_API_KEY")
    with pytest.raises(GodotCommandError, match="server environment") as no_key:
        await meshy.meshy_generate(None, "a valid prompt")
    assert no_key.value.code == ErrorCode.MISSING_REQUIRED_PARAM
    for prompt in ("  ", "x" * 801):
        with pytest.raises(GodotCommandError, match="1 to 800") as bad_prompt:
            await meshy.meshy_generate(None, prompt)
        assert bad_prompt.value.code == ErrorCode.INVALID_PARAMS
    with pytest.raises(GodotCommandError, match="Invalid Meshy task ID") as bad_id:
        await meshy.meshy_status(None, "../balance")
    assert bad_id.value.code == ErrorCode.INVALID_PARAMS


async def test_submission_timeout_is_not_retried(mock_http):
    attempts = 0

    def timeout(request):
        nonlocal attempts
        attempts += 1
        raise httpx.ReadTimeout("test timeout", request=request)

    mock_http(timeout)
    with pytest.raises(GodotCommandError, match="Check your Meshy tasks") as exc:
        await meshy.meshy_generate(None, "a valid prompt")
    assert exc.value.code == ErrorCode.TRANSPORT_OUTCOME_UNKNOWN
    assert attempts == 1


async def test_failed_status_does_not_expose_the_provider_payload(mock_http):
    mock_http(
        lambda request: httpx.Response(
            200,
            json={
                "type": "text-to-3d",
                "status": "FAILED",
                "progress": 0,
                "task_error": {"code": "INVALID_PROMPT", "message": "provider diagnostics"},
            },
        )
    )
    assert await meshy.meshy_status(None, _TASK_ID) == {
        "task_id": _TASK_ID,
        "status": "FAILED",
        "progress": 0,
        "error_code": "INVALID_PROMPT",
    }
