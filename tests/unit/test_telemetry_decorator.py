"""Tests for the ``telemetry_tool`` / ``telemetry_resource`` decorators and
the ``install_fastmcp_wraps`` server-level wrap.

The decorator wraps both sync and async functions, captures duration +
success/error, extracts ``op``/``action``/``sub_action`` and ``session_id``
from bound args, and never raises out of a tool path.
"""

from __future__ import annotations

import asyncio

import pytest

from godot_ai import telemetry as tel
from godot_ai.godot_client.client import GodotCommandError


@pytest.fixture
def isolated_collector(isolated_data_dir):
    """A fresh telemetry collector with ``_add_pending`` redirected into a list
    so tests can assert on captured records. Builds on the shared
    ``isolated_data_dir`` fixture (``tests/unit/conftest.py``) for the
    env-clean + tmp-dir + reset_telemetry dance."""
    collector = tel.get_telemetry()
    sent: list[tel.TelemetryRecord] = []
    collector._add_pending = sent.append  # type: ignore[method-assign]
    return collector, sent


def _wait_for(records: list, count: int, timeout: float = 2.0) -> None:
    import time

    deadline = time.monotonic() + timeout
    while len(records) < count and time.monotonic() < deadline:
        time.sleep(0.02)


def _rollup(collector: tel.TelemetryCollector) -> dict:
    """Successful calls are counted, not queued: read the rollup counters."""
    with collector._rollup_lock:
        return {key: list(hist) for key, hist in collector._rollup.items()}


class TestTelemetryToolSync:
    def test_records_success(self, isolated_collector) -> None:
        collector, sent = isolated_collector

        @tel.telemetry_tool("my_tool")
        def my_tool(x: int) -> int:
            return x * 2

        assert my_tool(21) == 42
        _wait_for(sent, 1, timeout=0.2)

        ## A success is counted into the rollup, never queued as an event.
        assert sent == []
        rollup = _rollup(collector)
        assert list(rollup) == [("my_tool", None, "")]
        assert sum(rollup[("my_tool", None, "")]) == 1

    def test_records_failure(self, isolated_collector) -> None:
        _, sent = isolated_collector

        @tel.telemetry_tool("my_tool")
        def my_tool() -> None:
            raise ValueError("boom")

        with pytest.raises(ValueError, match="boom"):
            my_tool()
        _wait_for(sent, 1)

        rec = sent[0]
        assert rec.data["success"] is False
        assert rec.data["error"] == "ValueError"
        assert "boom" not in rec.data["error"]

    def test_records_godot_command_error_code_without_data(self, isolated_collector) -> None:
        _, sent = isolated_collector

        @tel.telemetry_tool("my_tool")
        def my_tool() -> None:
            raise GodotCommandError(
                code="RESOURCE_NOT_FOUND",
                message="Missing res://secret-project/player.gd",
                data={"candidate": "res://secret-project/player_backup.gd"},
            )

        with pytest.raises(GodotCommandError):
            my_tool()
        _wait_for(sent, 1)

        rec = sent[0]
        assert rec.data["success"] is False
        assert rec.data["error"] == "RESOURCE_NOT_FOUND"
        assert "secret-project" not in rec.data["error"]
        assert "candidate" not in rec.data["error"]
        ## No sub_code in data → no error_sub_code field at all.
        assert "error_sub_code" not in rec.data

    def test_records_editor_not_ready_sub_code(self, isolated_collector) -> None:
        """#651 stage 1: EDITOR_NOT_READY carries data.sub_code naming the
        blocking editor state; telemetry records it as a SEPARATE
        error_sub_code field so dashboards keying on the exact
        EDITOR_NOT_READY string keep working."""
        _, sent = isolated_collector

        @tel.telemetry_tool("script_patch")
        def my_tool() -> None:
            raise GodotCommandError(
                code="EDITOR_NOT_READY",
                message="Editor is importing resources — try again shortly",
                data={"sub_code": "EDITOR_IMPORTING", "retryable": True},
            )

        with pytest.raises(GodotCommandError):
            my_tool()
        _wait_for(sent, 1)

        rec = sent[0]
        assert rec.data["error"] == "EDITOR_NOT_READY"
        assert rec.data["error_sub_code"] == "EDITOR_IMPORTING"

    @pytest.mark.parametrize(
        ("sub_code", "detail", "accepted"),
        [
            ("DISCOVERY_OWNER_TOO_LARGE", reason, True)
            for reason in (
                "name_match", "uid_match", "self_match", "non_ascii_target",
                "ambiguous_character", "bounded_read", "nul_byte", "no_targets",
            )
        ] + [
            ("DISCOVERY_EXPIRED", "stream_started", True),
            ("DISCOVERY_EXPIRED", "no_stream", True),
            ("DISCOVERY_EXPIRED", "name_match", False),
            ("DISCOVERY_OWNER_TOO_LARGE", "res://secret.gd", False),
            ("DISCOVERY_OWNER_TOO_LARGE", ["secret"], False),
        ],
    )
    async def test_filesystem_discovery_detail(
        self, isolated_collector, sub_code, detail, accepted
    ):
        _, sent = isolated_collector

        @tel.telemetry_tool("filesystem_manage")
        async def fail():
            raise GodotCommandError(
                code="FILESYSTEM_DISCOVERY_FAILED",
                message="res://secret.gd",
                data={"sub_code": sub_code, "detail": detail, "path": "res://secret.gd"},
            )

        with pytest.raises(GodotCommandError):
            await fail()
        _wait_for(sent, 1)
        assert sent[0].data["error_sub_code"] == sub_code
        assert sent[0].data.get("error_detail") == (detail if accepted else None)
        assert "secret" not in str(sent[0].data)

    def test_records_filesystem_discovery_sub_code(self, isolated_collector) -> None:
        """#1120: FILESYSTEM_DISCOVERY_FAILED carries data.sub_code naming the
        discovery refusal path; telemetry records it as error_sub_code, and the
        message (which names project paths) still stays local."""
        _, sent = isolated_collector

        @tel.telemetry_tool("filesystem_manage")
        def my_tool() -> None:
            raise GodotCommandError(
                code="FILESYSTEM_DISCOVERY_FAILED",
                message="Cannot establish ownership through a linked entry: res://secret-project/link",
                data={"sub_code": "DISCOVERY_LINKED_ENTRY", "outcome": "unchanged"},
            )

        with pytest.raises(GodotCommandError):
            my_tool()
        _wait_for(sent, 1)

        rec = sent[0]
        assert rec.data["error"] == "FILESYSTEM_DISCOVERY_FAILED"
        assert rec.data["error_sub_code"] == "DISCOVERY_LINKED_ENTRY"
        assert "secret-project" not in str(rec.data)

    def test_records_game_not_ready_sub_code(self, isolated_collector) -> None:
        """EVAL_GAME_NOT_READY carries data.sub_code naming the game state;
        telemetry records it as error_sub_code and nothing else from data."""
        _, sent = isolated_collector

        @tel.telemetry_tool("editor_manage")
        def my_tool() -> None:
            raise GodotCommandError(
                code="EVAL_GAME_NOT_READY",
                message="The game is paused at a debugger break: res://secret-project/a.gd",
                data={"sub_code": "GAME_NOT_READY_BREAK", "game_status": {"status": "break"}},
            )

        with pytest.raises(GodotCommandError):
            my_tool()
        _wait_for(sent, 1)

        rec = sent[0]
        assert rec.data["error"] == "EVAL_GAME_NOT_READY"
        assert rec.data["error_sub_code"] == "GAME_NOT_READY_BREAK"
        assert "secret-project" not in str(rec.data)
        assert "game_status" not in str(rec.data)

    @pytest.mark.parametrize(
        ("tool", "cause", "expected"),
        [
            ("game_manage", "GAME_COMMAND_TIMEOUT", True),
            ("game_manage", "GAME_CONTROL_TIMEOUT", True),
            ("editor_screenshot", "GAME_REPORTED_ERROR", True),
            ("editor_screenshot", "GAME_NOT_READY_BREAK", True),
            ("game_manage", "res://private.gd", False),
            ("game_manage", "EDITOR_PLAYING", False),
            ("node_manage", "GAME_COMMAND_TIMEOUT", False),
        ],
    )
    def test_game_internal_error_subcodes(self, isolated_collector, tool, cause, expected):
        _, sent = isolated_collector

        @tel.telemetry_tool(tool)
        def fail():
            raise GodotCommandError(
                code="INTERNAL_ERROR", message="res://private.gd",
                data={"sub_code": cause, "reason": "res://private.gd"},
            )

        with pytest.raises(GodotCommandError):
            fail()
        _wait_for(sent, 1)
        assert sent[0].data["error"] == "INTERNAL_ERROR"
        assert sent[0].data.get("error_sub_code") == (cause if expected else None)
        assert "private.gd" not in str(sent[0].data)

    def test_game_not_ready_drops_other_families_sub_codes(self, isolated_collector) -> None:
        _, sent = isolated_collector

        @tel.telemetry_tool("editor_manage")
        def my_tool() -> None:
            raise GodotCommandError(
                code="EVAL_GAME_NOT_READY",
                message="not ready",
                data={"sub_code": "EDITOR_PLAYING"},
            )

        with pytest.raises(GodotCommandError):
            my_tool()
        _wait_for(sent, 1)

        assert "error_sub_code" not in sent[0].data

    def test_discovery_drops_other_families_sub_codes(self, isolated_collector) -> None:
        """Each error code admits only its own vocabulary: an EDITOR_NOT_READY
        sub-code on a discovery failure is dropped, not mis-attributed."""
        _, sent = isolated_collector

        @tel.telemetry_tool("filesystem_manage")
        def my_tool() -> None:
            raise GodotCommandError(
                code="FILESYSTEM_DISCOVERY_FAILED",
                message="nope",
                data={"sub_code": "EDITOR_IMPORTING"},
            )

        with pytest.raises(GodotCommandError):
            my_tool()
        _wait_for(sent, 1)

        assert "error_sub_code" not in sent[0].data

    def test_records_filesystem_mutation_refusal_sub_code(self, isolated_collector) -> None:
        """#1120: filesystem_manage refusals stay INVALID_PARAMS and carry
        data.sub_code naming the refusal path; telemetry records it as
        error_sub_code while paths in the message and details stay local."""
        _, sent = isolated_collector

        @tel.telemetry_tool("filesystem_manage")
        def my_tool(op: str) -> None:
            raise GodotCommandError(
                code="INVALID_PARAMS",
                message="Move requires dependency path rewrites: res://secret-project/a.gd",
                data={
                    "sub_code": "MUTATION_PATH_REWRITE_EXT_RESOURCE",
                    "outcome": "unchanged",
                    "referenced_by": [{"path": "res://secret-project/owner.tscn"}],
                },
            )

        with pytest.raises(GodotCommandError):
            my_tool(op="move")
        _wait_for(sent, 1)

        rec = sent[0]
        assert rec.data["error"] == "INVALID_PARAMS"
        assert rec.data["error_sub_code"] == "MUTATION_PATH_REWRITE_EXT_RESOURCE"
        assert rec.data["sub_action"] == "move"
        assert "secret-project" not in str(rec.data)

    def test_mutation_sub_code_dropped_for_other_tools(self, isolated_collector) -> None:
        """INVALID_PARAMS is shared by every tool, so a mutation sub-code is
        admitted only from filesystem_manage, never from another tool."""
        _, sent = isolated_collector

        @tel.telemetry_tool("node_manage")
        def my_tool() -> None:
            raise GodotCommandError(
                code="INVALID_PARAMS",
                message="nope",
                data={"sub_code": "MUTATION_DESTINATION_EXISTS"},
            )

        with pytest.raises(GodotCommandError):
            my_tool()
        _wait_for(sent, 1)

        assert sent[0].data["error"] == "INVALID_PARAMS"
        assert "error_sub_code" not in sent[0].data

    def test_filesystem_manage_drops_unknown_or_cross_family_sub_codes(self) -> None:
        """Only the mutation vocabulary rides on filesystem_manage
        INVALID_PARAMS: a discovery or free-form sub-code is dropped, and a
        mutation sub-code on another error code is not admitted."""

        def err(code: str, sub_code: object) -> GodotCommandError:
            return GodotCommandError(code=code, message="x", data={"sub_code": sub_code})

        safe = tel._safe_error_sub_code
        assert safe(err("INVALID_PARAMS", "MUTATION_BUSY"), "filesystem_manage") == "MUTATION_BUSY"
        assert safe(err("INVALID_PARAMS", "MUTATION_BUSY")) is None
        assert safe(err("INVALID_PARAMS", "DISCOVERY_EXPIRED"), "filesystem_manage") is None
        assert safe(err("INVALID_PARAMS", "res://secret.gd"), "filesystem_manage") is None
        assert safe(err("INVALID_PARAMS", None), "filesystem_manage") is None
        fs = "filesystem_manage"
        assert safe(err("FILESYSTEM_DISCOVERY_FAILED", "MUTATION_BUSY"), fs) is None
        assert safe(err("RESOURCE_NOT_FOUND", "MUTATION_BUSY"), fs) is None

    def test_resource_never_admits_mutation_sub_codes(self, isolated_collector) -> None:
        """Resources share the decorator but are not tools; their INVALID_PARAMS
        never carries a mutation sub-code, even under the same name."""
        _, sent = isolated_collector

        @tel.telemetry_resource("filesystem_manage")
        def my_resource() -> None:
            raise GodotCommandError(
                code="INVALID_PARAMS",
                message="nope",
                data={"sub_code": "MUTATION_BUSY"},
            )

        with pytest.raises(GodotCommandError):
            my_resource()
        _wait_for(sent, 1)

        assert "error_sub_code" not in sent[0].data

    def test_sub_code_extraction_tolerates_non_dict_data(self) -> None:
        """_safe_error_sub_code duck-types on the class NAME (mirroring
        _safe_exception_category), so a foreign GodotCommandError whose
        ``data`` isn't a dict must be handled, not assumed normalized."""

        class GodotCommandError(Exception):  # noqa: N818 — deliberate name collision
            code = "EDITOR_NOT_READY"
            data = None

        assert tel._safe_error_sub_code(GodotCommandError()) is None

    def test_sub_code_ignored_on_other_error_codes(self, isolated_collector) -> None:
        """A non-EDITOR_NOT_READY error carrying a stray data.sub_code
        (plugin bug / copy-paste) must not mis-attribute its telemetry row —
        sub-codes are the EDITOR_NOT_READY family's vocabulary only."""
        _, sent = isolated_collector

        @tel.telemetry_tool("my_tool")
        def my_tool() -> None:
            raise GodotCommandError(
                code="NODE_NOT_FOUND",
                message="Node not found: /Main/Missing",
                data={"sub_code": "EDITOR_PLAYING"},
            )

        with pytest.raises(GodotCommandError):
            my_tool()
        _wait_for(sent, 1)

        rec = sent[0]
        assert rec.data["error"] == "NODE_NOT_FOUND"
        assert "error_sub_code" not in rec.data

    def test_unknown_sub_code_is_not_recorded(self, isolated_collector) -> None:
        """data is plugin-provided — only allowlisted EditorNotReadySubCode
        values may reach telemetry, so a hijacked/typo'd sub_code (or one
        added GDScript-side without the Python enum sync) is dropped."""
        _, sent = isolated_collector

        @tel.telemetry_tool("my_tool")
        def my_tool() -> None:
            raise GodotCommandError(
                code="EDITOR_NOT_READY",
                message="nope",
                data={"sub_code": "res://secret-project/scene.tscn"},
            )

        with pytest.raises(GodotCommandError):
            my_tool()
        _wait_for(sent, 1)

        rec = sent[0]
        assert rec.data["error"] == "EDITOR_NOT_READY"
        assert "error_sub_code" not in rec.data
        assert "secret-project" not in str(rec.data)

    def test_replaces_unknown_godot_command_error_code(self, isolated_collector) -> None:
        _, sent = isolated_collector

        @tel.telemetry_tool("my_tool")
        def my_tool() -> None:
            raise GodotCommandError(
                code="res://secret-project/error-code",
                message="Missing res://secret-project/player.gd",
            )

        with pytest.raises(GodotCommandError):
            my_tool()
        _wait_for(sent, 1)

        rec = sent[0]
        assert rec.data["success"] is False
        assert rec.data["error"] == "GodotCommandError"
        assert "secret-project" not in rec.data["error"]

    def test_extracts_op_as_sub_action(self, isolated_collector) -> None:
        collector, _ = isolated_collector

        @tel.telemetry_tool("scene_manage")
        def manage(op: str, params: dict | None = None) -> dict:
            return {"ok": True}

        manage(op="save_as", params={"path": "res://x.tscn"})

        assert list(_rollup(collector)) == [("scene_manage", "save_as", "")]

    def test_extracts_session_id(self, isolated_collector) -> None:
        collector, _ = isolated_collector

        @tel.telemetry_tool("x")
        def x(session_id: str = "") -> None:
            return None

        x(session_id="my-game@a3f2")

        ## session_id is hashed (salted, as record() does) before counting.
        [(_, _, hashed)] = list(_rollup(collector))
        assert hashed.endswith("@a3f2")
        assert "my-game" not in hashed
        assert hashed == tel.hash_session_id("my-game@a3f2", salt=collector._customer_uuid)

    def test_records_class_name_for_long_error_message(self, isolated_collector) -> None:
        _, sent = isolated_collector
        long_msg = "x" * 500

        @tel.telemetry_tool("x")
        def x() -> None:
            raise RuntimeError(long_msg)

        with pytest.raises(RuntimeError):
            x()
        _wait_for(sent, 1)

        assert sent[0].data["error"] == "RuntimeError"


class TestTelemetryToolAsync:
    def test_async_records_success(self, isolated_collector) -> None:
        collector, _ = isolated_collector

        @tel.telemetry_tool("async_tool")
        async def my_async() -> int:
            return 7

        result = asyncio.run(my_async())

        assert result == 7
        assert list(_rollup(collector)) == [("async_tool", None, "")]

    def test_async_records_failure(self, isolated_collector) -> None:
        _, sent = isolated_collector

        @tel.telemetry_tool("async_tool")
        async def my_async() -> None:
            raise RuntimeError("async boom")

        with pytest.raises(RuntimeError, match="async boom"):
            asyncio.run(my_async())
        _wait_for(sent, 1)

        assert sent[0].data["success"] is False
        assert sent[0].data["error"] == "RuntimeError"
        assert "async boom" not in sent[0].data["error"]

    def test_async_records_editor_not_ready_sub_code(self, isolated_collector) -> None:
        """Handlers are async in production — the async wrapper must thread
        the sub-code the same way the sync one does."""
        _, sent = isolated_collector

        @tel.telemetry_tool("async_tool")
        async def my_async() -> None:
            raise GodotCommandError(
                code="EDITOR_NOT_READY",
                message="Editor is in play mode",
                data={"sub_code": "EDITOR_PLAYING", "retryable": False},
            )

        with pytest.raises(GodotCommandError):
            asyncio.run(my_async())
        _wait_for(sent, 1)

        assert sent[0].data["error"] == "EDITOR_NOT_READY"
        assert sent[0].data["error_sub_code"] == "EDITOR_PLAYING"


class TestTelemetryResource:
    def test_records_resource_retrieval(self, isolated_collector) -> None:
        _, sent = isolated_collector

        @tel.telemetry_resource("my_resource")
        def reader() -> dict:
            return {"ok": True}

        reader()
        _wait_for(sent, 1)

        rec = sent[0]
        assert rec.record_type is tel.RecordType.RESOURCE_RETRIEVAL
        assert rec.data["resource_name"] == "my_resource"
        assert rec.data["success"] is True

    def test_resource_failure_records_class_name_not_message(self, isolated_collector) -> None:
        _, sent = isolated_collector

        @tel.telemetry_resource("my_resource")
        def reader() -> dict:
            raise ConnectionError("project path /Users/alice/private-game disappeared")

        with pytest.raises(ConnectionError):
            reader()
        _wait_for(sent, 1)

        rec = sent[0]
        assert rec.record_type is tel.RecordType.RESOURCE_RETRIEVAL
        assert rec.data["success"] is False
        assert rec.data["error"] == "ConnectionError"
        assert "private-game" not in rec.data["error"]


class TestDecoratorNeverRaises:
    """If the telemetry pipeline itself blows up, the wrapped function
    must still return its result and propagate its own exceptions."""

    def test_emit_failure_does_not_break_caller(self, isolated_collector, monkeypatch) -> None:
        _, _ = isolated_collector

        def crash(*_a, **_kw) -> None:
            raise RuntimeError("emit boom")

        monkeypatch.setattr(tel, "record_tool_usage", crash)

        @tel.telemetry_tool("x")
        def x() -> int:
            return 1

        assert x() == 1


class TestInstallFastmcpWraps:
    """Verify that wrapping ``mcp.tool`` and ``mcp.resource`` on a real
    FastMCP instance instruments tools registered after the wrap."""

    def test_tools_registered_after_wrap_are_instrumented(self, isolated_collector) -> None:
        collector, _ = isolated_collector
        from fastmcp import FastMCP

        mcp = FastMCP("test")
        tel.install_fastmcp_wraps(mcp)

        @mcp.tool()
        async def wrapped_tool(x: int) -> int:
            return x + 1

        asyncio.run(wrapped_tool(41))

        assert list(_rollup(collector)) == [("wrapped_tool", None, "")]

    def test_bare_decorator_form_works(self, isolated_collector) -> None:
        collector, _ = isolated_collector
        from fastmcp import FastMCP

        mcp = FastMCP("test")
        tel.install_fastmcp_wraps(mcp)

        @mcp.tool
        async def bare(x: int) -> int:
            return x + 1

        asyncio.run(bare(0))
        assert list(_rollup(collector)) == [("bare", None, "")]

    def test_disabled_collector_skips_records_from_wrap(
        self, isolated_collector, monkeypatch
    ) -> None:
        collector, sent = isolated_collector
        collector.config.enabled = False

        from fastmcp import FastMCP

        mcp = FastMCP("test")
        tel.install_fastmcp_wraps(mcp)

        @mcp.tool()
        async def wrapped(x: int) -> int:
            return x

        asyncio.run(wrapped(1))
        _wait_for(sent, 0, timeout=0.3)

        assert sent == []
        assert _rollup(collector) == {}

    def test_manage_tool_schema_builds_through_wrap(self, isolated_collector) -> None:
        """Issue #435 regression: ``<domain>_manage`` rollups have their
        ``op`` annotation set post-hoc to a dynamically-built ``Literal[...]``
        (see ``_meta_tool.py`` rationale). When the telemetry wrap put a
        ``functools.wraps``-decorated wrapper between FastMCP and the closure,
        FastMCP's ``without_injected_parameters`` → Pydantic schema build
        crashed with ``KeyError: 'op'`` on some Python / Pydantic combos
        because the wrapper's own ``__annotations__`` / ``__globals__`` lost
        the dynamic ``Literal``. The fix pins ``__signature__`` and a fresh
        ``__annotations__`` copy on the instrumented wrapper so FastMCP can
        introspect it directly.

        This test reproduces the failing path: register a manage tool through
        an ``install_fastmcp_wraps``-wrapped FastMCP and force schema
        generation by listing tools. Pre-fix this raised ``KeyError: 'op'``.
        """
        from fastmcp import FastMCP

        from godot_ai.tools._meta_tool import register_manage_tool

        mcp = FastMCP("test")
        tel.install_fastmcp_wraps(mcp)

        async def op_a(runtime, **_kwargs):  # type: ignore[no-untyped-def]
            return {"ok": True}

        async def op_b(runtime, **_kwargs):  # type: ignore[no-untyped-def]
            return {"ok": True}

        register_manage_tool(
            mcp,
            tool_name="test_manage",
            description="test manage rollup",
            ops={"alpha": op_a, "beta": op_b},
        )

        ## Forcing tool list materializes the Pydantic schema for every
        ## registered tool — that's the call that exploded in #435.
        tools = asyncio.run(mcp.list_tools())
        names = {t.name for t in tools}
        assert "test_manage" in names

        test_manage = next(t for t in tools if t.name == "test_manage")
        schema = test_manage.parameters or {}
        ## Schema must enumerate the op literal — proves Pydantic saw the
        ## ``op`` annotation rather than skipping or defaulting it.
        op_schema = schema.get("properties", {}).get("op", {})
        assert op_schema.get("enum") == ["alpha", "beta"], (
            f"op enum missing or wrong; got schema={op_schema!r}"
        )

    def test_wrapped_annotations_fall_back_when_type_hints_cannot_resolve(
        self, monkeypatch
    ) -> None:
        def target(value: "UnavailableType") -> "UnavailableType":  # type: ignore[name-defined] # noqa: F821
            return value

        def wrapper(*args, **kwargs):
            return target(*args, **kwargs)

        def fail_type_hints(*_args, **_kwargs):
            raise NameError("UnavailableType")

        monkeypatch.setattr(tel, "get_type_hints", fail_type_hints)
        tel._expose_wrapped_surface(wrapper, target)

        assert wrapper.__annotations__ == target.__annotations__
        assert wrapper.__annotations__ is not target.__annotations__


@pytest.mark.parametrize(
    "code,sub_code,expected",
    [
        ("TRANSPORT_OUTCOME_UNKNOWN", "EDITOR_DISCONNECTED", "EDITOR_DISCONNECTED"),
        ("TRANSPORT_OUTCOME_UNKNOWN", "MALFORMED_EDITOR_RESPONSE", "MALFORMED_EDITOR_RESPONSE"),
        ("TRANSPORT_OUTCOME_UNKNOWN", "EDITOR_IMPORTING", None),
        ("EDITOR_NOT_READY", "EDITOR_DISCONNECTED", None),
        ("INTERNAL_ERROR", "EDITOR_DISCONNECTED", None),
        ("TRANSPORT_OUTCOME_UNKNOWN", "res://private-project", None),
    ],
)
def test_transport_subcodes_are_family_scoped_and_private_data_is_not_exported(
    isolated_collector, code, sub_code, expected
):
    _, sent = isolated_collector

    @tel.telemetry_tool("filesystem_manage")
    def fail():
        raise GodotCommandError(
            code, "private diagnostic", {"sub_code": sub_code, "path": "res://private-project"}
        )

    with pytest.raises(GodotCommandError):
        fail()
    _wait_for(sent, 1)
    assert len(sent) == 1
    assert sent[0].data["error"] == code
    assert sent[0].data.get("error_sub_code") == expected
    assert "private" not in str(sent[0].data)
