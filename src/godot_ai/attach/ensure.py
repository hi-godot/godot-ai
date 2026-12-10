"""Start-or-adopt coordination for the shared Godot AI HTTP/WS backend."""

from __future__ import annotations

import asyncio
import errno
import hmac
import json
import os
import re
import socket
import stat
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Awaitable, Callable, Protocol

import httpx

from godot_ai import __version__
from godot_ai.attach._tls import LOOPBACK_TLS
from godot_ai.protocol.attach import (
    ATTACH_PROTOCOL_VERSION,
    ATTACH_SPAWNED_ENV,
    DEV_TRANSPORT_ENV,
    PLUGIN_SPAWNED_ENV,
)
from godot_ai.protocol.errors import ErrorCode
from godot_ai.transport import status_proof
from godot_ai.transport.capability import (
    HTTP_CAPABILITY_ENV,
    WS_CAPABILITY_ENV,
    LaunchCapabilities,
    directory_access_error,
    generate_capabilities,
    read_capabilities,
    validate_capability,
    validate_instance_nonce,
    validate_launch_capabilities,
    windows_repair_hint,
)

DEFAULT_HTTP_PORT = 8000
DEFAULT_WS_PORT = 9500
DEFAULT_HEALTH_TIMEOUT_SECONDS = 30.0
DEFAULT_LOCK_TIMEOUT_MARGIN_SECONDS = 15.0
## A backend this bridge already served that vanishes with its port free is
## usually being replaced by an editor (an update restart, the dock's Restart
## Server): the replacement takes the port within a retry of the kill. Wait
## this long for it to answer before spawning a backend of our own into what
## would otherwise be a race the editor's server loses on a fast machine.
REPLACEMENT_GRACE_SECONDS = 5.0
DEFAULT_PROBE_TIMEOUT_SECONDS = 1.0
MAX_STATUS_RESPONSE_BYTES = 64 * 1024
RUNTIME_DIR_ENV = "GODOT_AI_RUNTIME_DIR"


class ProcessHandle(Protocol):
    def poll(self) -> int | None: ...


@dataclass(frozen=True)
class BackendStatus:
    instance_id: str
    server_version: str
    attach_protocol_version: int
    ws_port: int
    exclude_domains: tuple[str, ...]
    owner_type: str
    tool_catalog_hash: str
    package_path: str

    @classmethod
    def from_payload(cls, payload: Any) -> BackendStatus:
        if not isinstance(payload, dict) or payload.get("name") != "godot-ai":
            raise ValueError("listener did not identify itself as godot-ai")
        required = {
            "instance_id": str,
            "server_version": str,
            "attach_protocol_version": int,
            "ws_port": int,
            "exclude_domains": list,
            "owner_type": str,
            "tool_catalog_hash": str,
            "package_path": str,
        }
        for key, expected_type in required.items():
            value = payload.get(key)
            if not isinstance(value, expected_type) or (
                expected_type is int and isinstance(value, bool)
            ):
                raise ValueError(f"godot-ai status is missing valid {key!r}")
        domains = payload["exclude_domains"]
        if not all(isinstance(item, str) for item in domains):
            raise ValueError("godot-ai status has invalid excluded domains")
        try:
            instance_id = validate_instance_nonce(payload["instance_id"])
        except ValueError as exc:
            raise ValueError("godot-ai status has invalid 'instance_id'") from exc
        return cls(
            instance_id=instance_id,
            server_version=payload["server_version"],
            attach_protocol_version=payload["attach_protocol_version"],
            ws_port=payload["ws_port"],
            exclude_domains=tuple(sorted(domains)),
            owner_type=payload["owner_type"],
            tool_catalog_hash=payload["tool_catalog_hash"],
            package_path=payload["package_path"],
        )


class AttachStartupError(RuntimeError):
    """Terminal attach startup failure written to stderr, never stdout."""

    def __init__(
        self,
        code: str,
        message: str,
        *,
        hint: str,
        exit_code: int = 1,
        retryable: bool = False,
        data: dict[str, Any] | None = None,
    ) -> None:
        super().__init__(f"[{code}] {message} Hint: {hint}")
        self.code = code
        self.message = message
        self.hint = hint
        self.exit_code = exit_code
        self.data = {"retryable": retryable, "hint": hint, **(data or {})}

    def stderr_text(self) -> str:
        details = json.dumps(self.data, ensure_ascii=False, sort_keys=True)
        return (
            f"godot-ai attach [{self.code}]: {self.message}\nHint: {self.hint}\nDetails: {details}"
        )


class InvalidStatusResponse(ValueError):
    """A listener returned a response outside the bounded status contract."""


def _unique_json_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise InvalidStatusResponse(f"duplicate status JSON key: {key!r}")
        result[key] = value
    return result


def user_runtime_dir() -> Path:
    """Return a private, per-user directory for locks and backend logs."""

    override = os.environ.get(RUNTIME_DIR_ENV, "").strip()
    if override:
        path = Path(override).expanduser()
    elif os.name == "nt":
        base = os.environ.get("LOCALAPPDATA", "").strip()
        path = (
            Path(base) / "godot-ai" / "runtime"
            if base
            else Path(tempfile.gettempdir()) / "godot-ai-runtime"
        )
    else:
        xdg_runtime = os.environ.get("XDG_RUNTIME_DIR", "").strip()
        path = (
            Path(xdg_runtime) / "godot-ai"
            if xdg_runtime
            else Path(tempfile.gettempdir()) / f"godot-ai-{os.getuid()}"
        )
    try:
        path.mkdir(parents=True, exist_ok=True)
        if os.name != "nt":
            info = path.lstat()
            if stat.S_ISLNK(info.st_mode):
                raise OSError(errno.ELOOP, "runtime path is a symbolic link", str(path))
            if not stat.S_ISDIR(info.st_mode):
                raise OSError(errno.ENOTDIR, "runtime path is not a directory", str(path))
            if info.st_uid != os.getuid():
                raise OSError(errno.EACCES, "runtime directory belongs to another user", str(path))
            path.chmod(0o700)
            if stat.S_IMODE(path.lstat().st_mode) != 0o700:
                raise OSError(errno.EACCES, "runtime directory mode is not 0700", str(path))
    except OSError as exc:
        hint = (
            f"Choose a private directory owned by your user with {RUNTIME_DIR_ENV}, "
            "or correct the directory ownership and permissions."
        )
        ## Explain Windows permissions for the default location; an explicit
        ## runtime override retains the directory-selection guidance above.
        if os.name == "nt" and isinstance(exc, PermissionError) and not override:
            hint = windows_repair_hint(path)
        raise AttachStartupError(
            "ATTACH_RUNTIME_DIR_ERROR",
            f"Cannot use attach runtime directory {path}: {exc}.",
            hint=hint,
            data={"path": str(path), "errno": exc.errno},
        ) from exc
    return path.resolve()


class AdvisoryFileLock:
    """Bounded cross-process advisory lock backed by one persistent file."""

    def __init__(
        self,
        path: Path,
        *,
        timeout_seconds: float = DEFAULT_HEALTH_TIMEOUT_SECONDS
        + DEFAULT_LOCK_TIMEOUT_MARGIN_SECONDS,
        poll_seconds: float = 0.05,
    ) -> None:
        self.path = path
        self.timeout_seconds = timeout_seconds
        self.poll_seconds = poll_seconds
        self._handle: Any = None

    async def __aenter__(self) -> AdvisoryFileLock:
        acquire_task = asyncio.create_task(asyncio.to_thread(self._acquire))
        try:
            await asyncio.shield(acquire_task)
        except asyncio.CancelledError:
            acquire_task.add_done_callback(self._release_after_cancelled_acquire)
            raise
        return self

    async def __aexit__(self, _exc_type: Any, _exc: Any, _tb: Any) -> None:
        await asyncio.to_thread(self._release)

    def _acquire(self) -> None:
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            handle = self.path.open("a+b")
        except OSError as exc:
            raise self._lock_error("open", exc) from exc
        # Both backends can lock an empty file. Do not initialize its first
        # byte before acquiring: another opener may already hold that byte's
        # Windows lock, making an otherwise valid contender fail on the write.
        deadline = time.monotonic() + self.timeout_seconds
        while True:
            try:
                handle.seek(0)
                if os.name == "nt":
                    import msvcrt

                    msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
                else:
                    import fcntl

                    fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                self._handle = handle
                return
            except OSError as exc:
                if not _is_lock_held_error(exc):
                    handle.close()
                    raise self._lock_error("acquire", exc) from exc
                if time.monotonic() >= deadline:
                    handle.close()
                    raise AttachStartupError(
                        "ATTACH_LOCK_TIMEOUT",
                        f"Timed out waiting for backend startup lock {self.path}.",
                        hint=(
                            "Close stale godot-ai attach processes or retry after "
                            "they finish starting."
                        ),
                        retryable=True,
                        data={"path": str(self.path)},
                    ) from exc
                time.sleep(self.poll_seconds)

    def _release_after_cancelled_acquire(self, task: asyncio.Task[None]) -> None:
        """Release a lock won by the worker after its caller was cancelled."""

        try:
            task.result()
        except BaseException:
            return
        self._release()

    def _lock_error(self, operation: str, exc: OSError) -> AttachStartupError:
        return AttachStartupError(
            "ATTACH_LOCK_ERROR",
            f"Could not {operation} backend startup lock {self.path}: {exc}.",
            hint=(
                "Check the runtime directory permissions and filesystem lock support, then retry."
            ),
            data={"path": str(self.path), "errno": exc.errno, "operation": operation},
        )

    def _release(self) -> None:
        handle = self._handle
        self._handle = None
        if handle is None:
            return
        try:
            handle.seek(0)
            if os.name == "nt":
                import msvcrt

                msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)
            else:
                import fcntl

                fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
        finally:
            handle.close()


def _is_lock_held_error(exc: OSError, *, platform: str | None = None) -> bool:
    """Return whether ``exc`` means another process currently owns the lock."""

    platform = os.name if platform is None else platform
    if platform == "nt":
        return exc.errno == errno.EACCES
    return exc.errno in {errno.EAGAIN, errno.EWOULDBLOCK}


async def probe_backend(
    port: int,
    http_capability: str | None = None,
    *,
    timeout: float = DEFAULT_PROBE_TIMEOUT_SECONDS,
) -> BackendStatus | None:
    """Authenticate and pin one atomic capability-record/status snapshot.

    A caller-supplied capability is used only while waiting for a child it
    launched. Normal adoption reads the private record. Either path accepts a
    status only when the current record binds that credential to the returned
    instance nonce. One retry is allowed solely when the record rotates.

    The capability itself is never sent: the listener is not yet known to be
    a godot-ai backend, so the probe carries a keyed proof over a fresh
    challenge and accepts a status only with the backend's proof over the
    same challenge and body (#1339).
    """

    url = f"http://127.0.0.1:{port}/godot-ai/status"
    pinned = validate_capability(http_capability) if http_capability is not None else None
    record = read_capabilities(port)
    if pinned is None and record is None:
        return None
    capability = pinned or record.http
    try:
        async with asyncio.timeout(timeout):
            # This fixed loopback HTTP endpoint never uses TLS or follows redirects.
            # Loading CA roots here can exhaust the probe budget on Windows.
            async with httpx.AsyncClient(
                timeout=timeout, trust_env=False, verify=LOOPBACK_TLS,
            ) as client:
                for attempt in range(2):
                    try:
                        response, body, proven = await _bounded_status_request(
                            client,
                            url,
                            capability,
                        )
                    except httpx.TransportError:
                        refreshed = read_capabilities(port)
                        if attempt == 0 and refreshed is not None and refreshed != record:
                            record = refreshed
                            capability = pinned or refreshed.http
                            continue
                        return None

                    refreshed = read_capabilities(port)
                    rotated = refreshed is not None and refreshed != record
                    if response.status_code == 200 and proven:
                        try:
                            payload = json.loads(body, object_pairs_hook=_unique_json_object)
                        except (ValueError, UnicodeDecodeError) as exc:
                            raise _foreign_occupant(
                                port,
                                "status probe did not return valid godot-ai JSON",
                            ) from exc
                        try:
                            status = BackendStatus.from_payload(payload)
                        except ValueError as exc:
                            if isinstance(payload, dict) and payload.get("name") == "godot-ai":
                                raise _incompatible_backend(str(exc), payload=payload) from exc
                            raise _foreign_occupant(port, str(exc)) from exc
                        if (
                            refreshed is not None
                            and hmac.compare_digest(refreshed.http, capability)
                            and hmac.compare_digest(refreshed.instance_nonce, status.instance_id)
                        ):
                            return status
                    if attempt == 0 and rotated:
                        record = refreshed
                        capability = pinned or refreshed.http
                        continue
                    if response.status_code == 200 and not proven:
                        detail = "listener did not prove it holds the godot-ai capability"
                    elif response.status_code == 200:
                        detail = "status instance did not match the private capability record"
                    elif _is_pre_proof_backend(response, body):
                        raise _unverifiable_backend(port)
                    else:
                        detail = f"status probe returned HTTP {response.status_code}"
                    raise _foreign_occupant(port, detail)
                raise AssertionError("bounded status retry exhausted")  # pragma: no cover
    except TimeoutError:
        return None
    except InvalidStatusResponse as exc:
        raise _foreign_occupant(port, str(exc)) from exc
    except httpx.TransportError:
        return None


async def _bounded_status_request(
    client: httpx.AsyncClient,
    url: str,
    capability: str,
) -> tuple[httpx.Response, bytes, bool]:
    """One bounded status exchange, and whether the listener proved itself."""

    challenge = status_proof.new_challenge()
    headers = {
        "accept-encoding": "identity",
        **status_proof.request_headers(capability, challenge),
    }
    async with client.stream("GET", url, headers=headers) as response:
        encoding = response.headers.get("content-encoding", "").strip().lower()
        if encoding not in {"", "identity"}:
            raise InvalidStatusResponse("encoded status response is not allowed")
        declared = response.headers.get("content-length")
        if declared is not None:
            try:
                length = int(declared)
            except ValueError as exc:
                raise InvalidStatusResponse("invalid status Content-Length") from exc
            if length < 0 or length > MAX_STATUS_RESPONSE_BYTES:
                raise InvalidStatusResponse("oversized status response")
        body = bytearray()
        async for chunk in response.aiter_raw():
            if len(body) + len(chunk) > MAX_STATUS_RESPONSE_BYTES:
                raise InvalidStatusResponse("oversized status response")
            body.extend(chunk)
        proven = status_proof.response_proves(
            capability,
            challenge,
            bytes(body),
            response.headers.get(status_proof.RESPONSE_PROOF_HEADER),
        )
        return response, bytes(body), proven


def _is_pre_proof_backend(response: httpx.Response, body: bytes) -> bool:
    """Whether an untrusted 401 looks like a godot-ai backend without the proof.

    Wording only: it selects the error text and grants nothing.
    """

    if response.status_code != 401 or status_proof.SUPPORT_HEADER in response.headers:
        return False
    try:
        payload = json.loads(body)
    except (ValueError, UnicodeDecodeError, RecursionError):
        ## Deeply nested JSON from an untrusted listener must not crash the probe.
        return False
    error = payload.get("error") if isinstance(payload, dict) else None
    return isinstance(error, dict) and error.get("code") == "TRANSPORT_AUTH_REQUIRED"


def port_available(port: int) -> bool:
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        if os.name != "nt":
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind(("127.0.0.1", port))
        except OSError:
            return False
        return True
    finally:
        sock.close()


def detached_spawn_kwargs(*, platform: str | None = None) -> dict[str, Any]:
    """Subprocess arguments that cannot contaminate the bridge's MCP stdio."""

    platform = os.name if platform is None else platform
    kwargs: dict[str, Any] = {"stdin": subprocess.DEVNULL, "close_fds": True}
    if platform == "nt":
        # Win32 ignores CREATE_NO_WINDOW when DETACHED_PROCESS is also set.
        # Keep the process-group boundary without defeating the fallback path's
        # invisible-console protection.
        kwargs["creationflags"] = getattr(
            subprocess, "CREATE_NEW_PROCESS_GROUP", 0x00000200
        ) | getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)
    else:
        kwargs["start_new_session"] = True
    return kwargs


@dataclass(frozen=True)
class SpawnedBackend:
    process: ProcessHandle
    log_path: Path


def backend_python_executable(
    executable: str | os.PathLike[str] | None = None,
    *,
    platform: str | None = None,
) -> str:
    """Choose a backend interpreter that cannot allocate a Windows console.

    ``CREATE_NO_WINDOW`` applies to the process created by ``Popen``, but a
    venv's console-subsystem ``python.exe`` redirector can start its real
    interpreter without preserving that property.  The sibling ``pythonw``
    redirector uses the GUI subsystem throughout while retaining the backend's
    file-backed stdout/stderr handles.
    """

    selected = Path(sys.executable if executable is None else executable)
    current_platform = os.name if platform is None else platform
    if current_platform == "nt":
        pythonw = selected.with_name("pythonw.exe")
        if pythonw.is_file():
            return str(pythonw)
    return str(selected)


def spawn_backend(
    port: int,
    ws_port: int,
    exclude_domains: tuple[str, ...],
    capabilities: LaunchCapabilities,
) -> SpawnedBackend:
    runtime_dir = user_runtime_dir()
    log_path = runtime_dir / f"backend-{port}.log"
    old_log_path = Path(f"{log_path}.old")
    args = [
        backend_python_executable(),
        "-m",
        "godot_ai",
        "--transport",
        "streamable-http",
        "--port",
        str(port),
        "--ws-port",
        str(ws_port),
    ]
    if exclude_domains:
        args.extend(("--exclude-domains", ",".join(exclude_domains)))
    env = _backend_spawn_env(capabilities)

    try:
        if log_path.exists():
            old_log_path.unlink(missing_ok=True)
            log_path.replace(old_log_path)
        log = log_path.open("ab", buffering=0)
    except OSError as exc:
        raise AttachStartupError(
            "BACKEND_START_FAILED",
            f"Could not prepare backend log {log_path}: {exc}.",
            hint=(
                "Stop any orphaned Godot AI backend that still has this log open, "
                "verify the runtime directory is writable, then retry."
            ),
            data={"log_path": str(log_path), "errno": exc.errno},
        ) from exc
    with log:
        process = subprocess.Popen(
            args,
            stdout=log,
            stderr=log,
            env=env,
            **detached_spawn_kwargs(),
        )
    return SpawnedBackend(process=process, log_path=log_path)


def _backend_spawn_env(capabilities: LaunchCapabilities) -> dict[str, str]:
    """Build a clean environment for the independent attach-owned backend."""

    capabilities = validate_launch_capabilities(capabilities.http, capabilities.websocket)
    env = os.environ.copy()
    env[ATTACH_SPAWNED_ENV] = "1"
    for inherited_process_key in (
        PLUGIN_SPAWNED_ENV,
        "GODOT_AI_OWNER_PID",
        # A plugin launch's port-wait and launch name are that launch's: an
        # attach-owned backend fails fast on a held port and reports no phase.
        "GODOT_AI_WAIT_FOR_PORT_MS",
        "GODOT_AI_LAUNCH_ID",
        HTTP_CAPABILITY_ENV,
        WS_CAPABILITY_ENV,
        # A bridge launched from a reload worker must not make its independent
        # child look like another reload worker; that marker disables reaping.
        DEV_TRANSPORT_ENV,
    ):
        env.pop(inherited_process_key, None)
    env[HTTP_CAPABILITY_ENV] = capabilities.http
    env[WS_CAPABILITY_ENV] = capabilities.websocket
    return env


Probe = Callable[..., Awaitable[BackendStatus | None]]
Spawn = Callable[[int, int, tuple[str, ...], LaunchCapabilities], SpawnedBackend]
PortCheck = Callable[[int], bool]


class BackendEnsurer:
    """Serialize backend adoption/spawn and retain the lock until health."""

    def __init__(
        self,
        port: int = DEFAULT_HTTP_PORT,
        ws_port: int = DEFAULT_WS_PORT,
        exclude_domains: tuple[str, ...] = (),
        *,
        probe: Probe = probe_backend,
        spawn: Spawn = spawn_backend,
        port_check: PortCheck = port_available,
        runtime_dir: Path | None = None,
        health_timeout_seconds: float = DEFAULT_HEALTH_TIMEOUT_SECONDS,
        lock_timeout_seconds: float | None = None,
        lock_timeout_margin_seconds: float = DEFAULT_LOCK_TIMEOUT_MARGIN_SECONDS,
        poll_seconds: float = 0.1,
        required_version: str = __version__,
        replacement_grace_seconds: float = REPLACEMENT_GRACE_SECONDS,
    ) -> None:
        self.port = port
        self.ws_port = ws_port
        self.exclude_domains = tuple(sorted(exclude_domains))
        self._probe = probe
        self._spawn = spawn
        self._port_check = port_check
        self._runtime_dir = runtime_dir
        self._health_timeout_seconds = health_timeout_seconds
        self._lock_timeout_seconds = (
            health_timeout_seconds + lock_timeout_margin_seconds
            if lock_timeout_seconds is None
            else lock_timeout_seconds
        )
        self._poll_seconds = poll_seconds
        self._required_version = required_version
        self._replacement_grace_seconds = replacement_grace_seconds
        self._served_backend = False

    @property
    def base_url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    @property
    def mcp_url(self) -> str:
        return f"{self.base_url}/mcp"

    def http_capability(self) -> str:
        """Read the current bearer value without retaining it in bridge state."""

        record = read_capabilities(self.port)
        if record is None:
            raise AttachStartupError(
                "BACKEND_CAPABILITY_UNAVAILABLE",
                "The backend capability record is missing or invalid.",
                hint="Wait for backend startup to finish, then retry.",
                retryable=True,
                data={"port": self.port},
            )
        return record.http

    async def ensure(self) -> BackendStatus:
        runtime_dir = self._runtime_dir or user_runtime_dir()
        lock = AdvisoryFileLock(
            runtime_dir / f"attach-http-{self.port}.lock",
            timeout_seconds=self._lock_timeout_seconds,
        )
        async with lock:
            status = await self._adopt_existing()
            if status is None and self._served_backend:
                status = await self._await_replacement()
            if status is not None:
                validated = self._validate(status)
                self._served_backend = True
                return validated
            if not self._port_check(self.ws_port):
                raise _foreign_occupant(self.ws_port, "WebSocket port is already occupied")

            capabilities = generate_capabilities()
            spawned = self._spawn(
                self.port,
                self.ws_port,
                self.exclude_domains,
                capabilities,
            )
            deadline = time.monotonic() + self._health_timeout_seconds
            while time.monotonic() < deadline:
                status = await self._probe(self.port, capabilities.http)
                if status is not None:
                    validated = self._validate(status)
                    self._served_backend = True
                    return validated
                exit_code = spawned.process.poll()
                if exit_code is not None:
                    raise AttachStartupError(
                        "BACKEND_START_FAILED",
                        f"Backend exited with code {exit_code} before becoming healthy.",
                        hint=f"Inspect the backend log at {spawned.log_path}.",
                        data={"log_path": str(spawned.log_path), "exit_code": exit_code},
                    )
                await asyncio.sleep(self._poll_seconds)
            raise AttachStartupError(
                "BACKEND_START_TIMEOUT",
                "Backend did not become healthy before the startup deadline.",
                hint=(
                    f"Inspect {spawned.log_path}. The bridge did not kill the child; "
                    "its boot-grace reaper will clean it up if it remains idle."
                ),
                retryable=True,
                data={"log_path": str(spawned.log_path)},
            )

    async def _await_replacement(self) -> BackendStatus | None:
        """Give an editor replacing our lost backend the port before we spawn.

        Called only after this bridge served a backend that is now gone with
        the port free. ``None`` after the grace means nobody took the port:
        the caller spawns as it would have.
        """
        deadline = time.monotonic() + self._replacement_grace_seconds
        while time.monotonic() < deadline:
            await asyncio.sleep(self._poll_seconds)
            status = await self._adopt_existing()
            if status is not None:
                return status
        return None

    async def _adopt_existing(self) -> BackendStatus | None:
        """Retry the status probe while the HTTP port is bound.

        ``None`` from the probe means no answer yet, including a timeout.
        A raised foreign-occupant error is not retried. If the port frees,
        return ``None`` so the caller can spawn. After the health deadline
        with the port still bound, raise ``PORT_OCCUPIED``.
        """
        deadline = time.monotonic() + self._health_timeout_seconds
        while True:
            status = await self._probe(self.port)
            if status is not None:
                return status
            if self._port_check(self.port):
                return None
            if time.monotonic() >= deadline:
                ## A listener that never answers an authenticated probe is
                ## usually a godot-ai backend whose record this account cannot
                ## read (#988): say so rather than blaming a foreign process.
                access_problem = directory_access_error()
                if access_problem:
                    raise _capability_directory_inaccessible(self.port, access_problem)
                raise _foreign_occupant(
                    self.port, "listener did not answer the godot-ai status probe"
                )
            await asyncio.sleep(self._poll_seconds)

    def _validate(self, status: BackendStatus) -> BackendStatus:
        differences: dict[str, Any] = {}
        if not compatible_server_version(status.server_version, self._required_version):
            differences["server_version"] = {
                "running": status.server_version,
                "required": self._required_version,
            }
        if status.attach_protocol_version != ATTACH_PROTOCOL_VERSION:
            differences["attach_protocol_version"] = {
                "running": status.attach_protocol_version,
                "required": ATTACH_PROTOCOL_VERSION,
            }
        if status.ws_port != self.ws_port:
            differences["ws_port"] = {"running": status.ws_port, "required": self.ws_port}
        if status.exclude_domains != self.exclude_domains:
            differences["exclude_domains"] = {
                "running": list(status.exclude_domains),
                "required": list(self.exclude_domains),
            }
        if differences:
            raise _incompatible_backend(
                "running backend is incompatible with this attach bridge",
                payload={
                    "instance_id": status.instance_id,
                    "owner_type": status.owner_type,
                    "package_path": status.package_path,
                    "differences": differences,
                },
            )
        return status


## A complete `major.minor.patch`, optionally followed by one separator and a
## non-empty suffix (`4.0.3+local.1`, `4.1.0-rc1`); a dangling separator or
## any other shape is not a version and falls back to exact equality.
_VERSION_MAJOR = re.compile(r"^(\d+)\.\d+\.\d+(?:$|[.+-][0-9A-Za-z][0-9A-Za-z.+-]*$)")


def compatible_server_version(running: str, required: str) -> bool:
    """Whether a bridge pinned to ``required`` may keep serving ``running``.

    The bridge is a stdio-to-HTTP proxy: tool catalogs, schemas and handlers
    all come from the backend, so a backend one patch or one minor ahead of
    (or behind) the bridge's package is the same protocol with a different
    catalog. Requiring exact equality forced every AI client to be quit and
    relaunched after every plugin update, because the running bridges kept
    refusing the freshly updated server. Same major version is the contract
    now; a version either side cannot parse falls back to exact equality, and
    ``attach_protocol_version`` still gates the wire format separately.
    """

    if running == required:
        return True
    running_major = _VERSION_MAJOR.match(running.strip())
    required_major = _VERSION_MAJOR.match(required.strip())
    if running_major is None or required_major is None:
        return False
    return running_major.group(1) == required_major.group(1)


def _capability_directory_inaccessible(port: int, repair: str) -> AttachStartupError:
    return AttachStartupError(
        "CAPABILITY_DIR_INACCESSIBLE",
        f"Port {port} is bound, but this account cannot read the godot-ai capability directory.",
        hint=repair,
        exit_code=98,
        data={"port": port},
    )


def _foreign_occupant(port: int, detail: str) -> AttachStartupError:
    return AttachStartupError(
        "PORT_OCCUPIED",
        f"Port {port} is occupied by a process the bridge cannot adopt: {detail}.",
        hint=(
            "Stop that process or configure Godot AI and the MCP client to use free matching ports."
        ),
        exit_code=98,
        data={"port": port},
    )


def _unverifiable_backend(port: int) -> AttachStartupError:
    return AttachStartupError(
        "BACKEND_UNVERIFIABLE",
        f"Port {port} is held by an older Godot AI backend that cannot prove its identity, "
        "so this bridge will not send it a credential.",
        hint=(
            "Update the Godot AI plugin in the editor that started it, or stop that backend, "
            "then start a new MCP client session."
        ),
        exit_code=98,
        data={"port": port},
    )


def _incompatible_backend(detail: str, *, payload: dict[str, Any]) -> AttachStartupError:
    return AttachStartupError(
        ErrorCode.NEW_CLIENT_SESSION_REQUIRED.value,
        f"A different Godot AI backend is already running: {detail}.",
        hint=(
            "This running MCP client session cannot be repaired. Reconfigure every Godot AI "
            "MCP client to the same major package version and ports, then start a new MCP client "
            "session. The bridge will not replace the running backend."
        ),
        data=payload,
    )
