"""CLI entry point for the client-owned Godot AI stdio bridge."""

from __future__ import annotations

import argparse
import asyncio
import os
import sys
from collections.abc import Sequence

import httpx

from godot_ai import __version__
from godot_ai.attach.ensure import AttachStartupError, BackendEnsurer, probe_backend
from godot_ai.attach.lease import LeaseClient
from godot_ai.attach.proxy import (
    DEFAULT_MONITOR_PROBE_TIMEOUT_SECONDS,
    create_attach_proxy,
)
from godot_ai.tools.domains import parse_exclude_list


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="godot-ai attach", description="Godot AI stdio bridge")
    parser.add_argument(
        "--version",
        action="version",
        version=f"godot-ai attach {__version__}",
    )
    parser.add_argument("--port", type=int, default=8642, help="Shared backend HTTP port")
    parser.add_argument("--ws-port", type=int, default=9500, help="Godot editor WebSocket port")
    parser.add_argument(
        "--exclude-domains",
        default="",
        help="Comma-separated backend tool domains to exclude",
    )
    parser.add_argument(
        "--disable-telemetry",
        action="store_true",
        help="Disable anonymous telemetry in this bridge and any backend it spawns",
    )
    return parser


async def run_attach(port: int, ws_port: int, exclude_domains: tuple[str, ...]) -> None:
    ensurer = BackendEnsurer(port, ws_port, exclude_domains)
    lease: LeaseClient

    async def ensure_ready():
        status = await ensurer.ensure()
        await lease.sync(status)
        return status

    async def observe_backend():
        # In-flight observation must never acquire the spawn lock or create a
        # backend. A slow/inconclusive probe is handled conservatively by the
        # monitor's consecutive-failure threshold.
        return await probe_backend(port, timeout=DEFAULT_MONITOR_PROBE_TIMEOUT_SECONDS)

    # Lease recovery calls the raw ensure operation. Passing ensure_ready here
    # would recurse back into lease.sync() while the lease lock is held.
    lease = LeaseClient(ensurer.base_url, ensurer.ensure, ensurer.http_capability)
    initial_status = await ensurer.ensure()
    await lease.start(initial_status)
    proxy = create_attach_proxy(
        ensurer.mcp_url,
        ensure_ready,
        observe_backend,
        ensurer.http_capability,
    )
    try:
        await proxy.run_async(transport="stdio", show_banner=False)
    finally:
        await lease.close()


## The startup failures the bridge reports: every AttachStartupError code,
## plus ATTACH_START_FAILED for a backend lease that could not be set up. A code
## outside this set is recorded as "other", so a future code cannot carry
## unreviewed text into telemetry.
_REPORTED_STARTUP_FAILURES: frozenset[str] = frozenset(
    {
        "ATTACH_LOCK_ERROR",
        "ATTACH_LOCK_TIMEOUT",
        "ATTACH_RUNTIME_DIR_ERROR",
        "ATTACH_START_FAILED",
        "BACKEND_CAPABILITY_UNAVAILABLE",
        "BACKEND_START_FAILED",
        "BACKEND_START_TIMEOUT",
        "BACKEND_UNVERIFIABLE",
        "CAPABILITY_DIR_INACCESSIBLE",
        "NEW_CLIENT_SESSION_REQUIRED",
        "PORT_OCCUPIED",
    }
)


def _report_startup_failure(code: str) -> None:
    """Record why the bridge could not start, then flush before exiting.

    A bridge that fails here never reaches a server, so no tool call or
    connection event exists to carry the failure. Only the error code is
    sent: no port, path or message. Honors the telemetry opt-out, and never
    changes the exit: any error here is swallowed.
    """
    try:
        from godot_ai import telemetry

        telemetry.record_failure(
            "attach", code if code in _REPORTED_STARTUP_FAILURES else "other"
        )
        telemetry.shutdown_if_initialized()
    except Exception:  # noqa: BLE001
        pass


def main(argv: Sequence[str] | None = None) -> None:
    parser = _parser()
    args = parser.parse_args(argv)
    try:
        exclude_domains = tuple(sorted(parse_exclude_list(args.exclude_domains)))
    except ValueError as exc:
        parser.error(str(exc))
    if args.disable_telemetry:
        ## The editor's telemetry opt-out only reaches plugin-spawned servers
        ## via env injection at spawn time (server_lifecycle.gd). An attach
        ## backend is spawned by THIS process with a copy of os.environ
        ## (ensure._backend_spawn_env), so the client entry carries the opt-out
        ## as an argv flag and the bridge translates it back into the env
        ## contract telemetry.py already honors.
        os.environ["GODOT_AI_DISABLE_TELEMETRY"] = "true"
    try:
        asyncio.run(run_attach(args.port, args.ws_port, exclude_domains))
    except AttachStartupError as exc:
        print(exc.stderr_text(), file=sys.stderr)
        _report_startup_failure(exc.code)
        raise SystemExit(exc.exit_code) from exc
    except httpx.HTTPError as exc:
        _report_startup_failure("ATTACH_START_FAILED")
        print(
            f"godot-ai attach [ATTACH_START_FAILED]: failed to establish the backend lease. {exc}",
            file=sys.stderr,
        )
        raise SystemExit(1) from exc
