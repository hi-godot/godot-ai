"""Meshy text-to-3D operations that don't require a connected editor."""

from __future__ import annotations

import os
import re

import httpx

from godot_ai import __version__
from godot_ai.godot_client.client import GodotCommandError
from godot_ai.protocol.errors import ErrorCode
from godot_ai.runtime.direct import DirectRuntime

_API_URL = "https://api.meshy.ai/openapi/v2/"
_TASK_ID = re.compile(r"[a-zA-Z0-9_-]{1,128}")


def _submission_unknown() -> GodotCommandError:
    return GodotCommandError(
        ErrorCode.TRANSPORT_OUTCOME_UNKNOWN,
        "Meshy submission outcome unknown. Check your Meshy tasks before retrying.",
    )


async def _request(method: str, path: str, **kwargs) -> dict:
    api_key = os.getenv("MESHY_API_KEY", "").strip()
    if not api_key:
        raise GodotCommandError(
            ErrorCode.MISSING_REQUIRED_PARAM, "Set MESHY_API_KEY in the Godot AI server environment"
        )

    async with httpx.AsyncClient(
        base_url=_API_URL,
        timeout=15.0,
        headers={"Authorization": f"Bearer {api_key}", "User-Agent": f"godot-ai/{__version__}"},
    ) as client:
        try:
            response = await client.request(method, path, **kwargs)
        except httpx.RequestError:
            if method == "POST":
                raise _submission_unknown() from None
            raise GodotCommandError(ErrorCode.INTERNAL_ERROR, "Could not reach Meshy") from None
    if method == "POST" and response.is_server_error:
        raise _submission_unknown()
    if not response.is_success:
        raise GodotCommandError(
            ErrorCode.INTERNAL_ERROR, f"Meshy returned HTTP {response.status_code}"
        )
    try:
        task = response.json()
    except ValueError:
        task = None
    if not isinstance(task, dict) or not isinstance(task.get("status"), str):
        if method == "POST":
            raise _submission_unknown()
        raise GodotCommandError(ErrorCode.INTERNAL_ERROR, "Invalid Meshy task response")
    return task


async def meshy_generate(_runtime: DirectRuntime, prompt: str) -> dict:
    prompt = prompt.strip()
    if not 1 <= len(prompt) <= 800:
        raise GodotCommandError(ErrorCode.INVALID_PARAMS, "prompt must be 1 to 800 characters")

    task = await _request(
        "POST",
        "text-to-3d",
        json={
            "prompt": prompt,
            "ai_model": "latest",
            "should_texture": False,
            "target_formats": ["glb"],
        },
    )
    task_id = task.get("id")
    if not isinstance(task_id, str) or not _TASK_ID.fullmatch(task_id):
        raise _submission_unknown()
    return {"task_id": task_id, "status": task["status"]}


async def meshy_status(_runtime: DirectRuntime, task_id: str) -> dict:
    if not _TASK_ID.fullmatch(task_id):
        raise GodotCommandError(ErrorCode.INVALID_PARAMS, "Invalid Meshy task ID")

    task = await _request("GET", f"tasks/{task_id}")
    if task.get("type") != "text-to-3d":
        raise GodotCommandError(ErrorCode.INVALID_PARAMS, "Not a Meshy one-call text-to-3D task")

    result = {"task_id": task_id, "status": task["status"], "progress": task.get("progress")}
    if task["status"] == "FAILED":
        error = task.get("task_error")
        if isinstance(error, dict):
            result["error_code"] = error.get("code")
    if task["status"] == "SUCCEEDED":
        output = task.get("output")
        urls = output.get("model_urls") if isinstance(output, dict) else None
        glb_url = urls.get("glb") if isinstance(urls, dict) else None
        if not isinstance(glb_url, str) or not glb_url.startswith("https://"):
            raise GodotCommandError(ErrorCode.INTERNAL_ERROR, "Meshy task did not return a GLB URL")
        result["glb_url"] = glb_url
    return result
