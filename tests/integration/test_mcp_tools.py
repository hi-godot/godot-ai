"""Integration tests: MCP tools through the full FastMCP stack with mock Godot plugin."""

from __future__ import annotations

import asyncio
import json

import pytest
import websockets

from tests.conftest import (
    allocate_free_ports,
    create_test_server,
    isolate_capability_directory,
)


class TestNoActiveSessionDiagnostics:
    async def test_tool_error_explains_missing_editor_session(self, monkeypatch, tmp_path):
        from fastmcp import Client

        http_port, ws_port = allocate_free_ports(2)
        isolate_capability_directory(monkeypatch, tmp_path)
        mcp = create_test_server(ws_port=ws_port, http_port=http_port)
        async with Client(mcp) as client:
            result = await client.call_tool("editor_state", {}, raise_on_error=False)

        assert result.is_error
        error = result.structured_content["error"]
        assert error["code"] == "PLUGIN_DISCONNECTED"
        assert "No active Godot session" in error["message"]
        assert error["data"]["reason"] == "no_active_session"
        assert error["data"]["connected"] is False
        assert "session_manage(op='list')" in error["data"]["hint"]
        assert "container localhost is not host localhost" in error["data"]["hint"]

    async def test_tool_error_explains_missing_pinned_session(self, monkeypatch, tmp_path):
        from fastmcp import Client

        http_port, ws_port = allocate_free_ports(2)
        isolate_capability_directory(monkeypatch, tmp_path)
        mcp = create_test_server(ws_port=ws_port, http_port=http_port)
        async with Client(mcp) as client:
            result = await client.call_tool(
                "editor_state",
                {"session_id": "ghost"},
                raise_on_error=False,
            )

        assert result.is_error
        error = result.structured_content["error"]
        assert error["code"] == "PLUGIN_DISCONNECTED"
        assert "ghost" in error["message"]
        assert error["data"]["reason"] == "session_not_found"
        assert error["data"]["session_id"] == "ghost"
        assert error["data"]["connected"] is False
        assert "session_manage(op='list')" in error["data"]["hint"]


# ---------------------------------------------------------------------------
# scene_get_hierarchy
# ---------------------------------------------------------------------------


class TestSceneGetHierarchyTool:
    async def test_returns_paginated_nodes(self, mcp_stack):
        client, plugin = mcp_stack
        nodes = [{"name": f"Node{i}", "type": "Node3D", "path": f"/Root/Node{i}"} for i in range(5)]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_scene_tree"
            assert cmd["params"] == {"depth": 10, "offset": 1, "limit": 2}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "nodes": nodes[1:3],
                    "total_count": 5,
                    "offset": 1,
                    "limit": 2,
                    "has_more": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "scene_get_hierarchy", {"depth": 10, "offset": 1, "limit": 2}
        )
        await task

        data = result.data
        assert len(data["nodes"]) == 2
        assert data["nodes"][0]["name"] == "Node1"
        assert data["total_count"] == 5
        assert data["has_more"] is True
        assert data["offset"] == 1
        assert data["limit"] == 2

    async def test_last_page_has_more_false(self, mcp_stack):
        client, plugin = mcp_stack
        nodes = [{"name": "Only", "type": "Node3D", "path": "/Only"}]

        async def respond():
            cmd = await plugin.recv_command()
            await plugin.send_response(
                cmd["request_id"],
                {
                    "nodes": nodes,
                    "total_count": 1,
                    "offset": 0,
                    "limit": 100,
                    "has_more": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "scene_get_hierarchy", {"depth": 10, "offset": 0, "limit": 100}
        )
        await task

        assert result.data["has_more"] is False
        assert result.data["total_count"] == 1


# ---------------------------------------------------------------------------
# scene_get_roots
# ---------------------------------------------------------------------------


class TestSceneGetRootsTool:
    async def test_returns_open_scenes(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_open_scenes"
            await plugin.send_response(
                cmd["request_id"],
                {"scenes": ["res://main.tscn"], "current": "res://main.tscn"},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("scene_manage", {"op": "get_roots", "params": {}})
        await task

        assert result.data["current"] == "res://main.tscn"


# ---------------------------------------------------------------------------
# game_manage profiler ops
# ---------------------------------------------------------------------------


class TestGameProfilerOps:
    async def test_profiler_get_round_trip(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "profiler_get"
            assert cmd["params"] == {
                "top_n": 3,
                "sort_by": "calls",
                "last_frames": 60,
                "per_frame": False,
            }
            await plugin.send_response(
                cmd["request_id"],
                {"capturing": False, "frames": {"scripts": 60}, "functions": []},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "game_manage",
            {
                "op": "profiler_get",
                "params": {"top_n": 3, "sort_by": "calls", "last_frames": 60},
            },
        )
        await task

        assert result.data["frames"]["scripts"] == 60

    async def test_profiler_start_forwards_options(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "profiler_start"
            assert cmd["params"]["profilers"] == ["scripts", "monitors"]
            assert cmd["params"]["max_functions"] == 64
            await plugin.send_response(cmd["request_id"], {"capturing": True})

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "game_manage",
            {
                "op": "profiler_start",
                "params": {"profilers": ["scripts", "monitors"], "max_functions": 64},
            },
        )
        await task

        assert result.data["capturing"] is True


# ---------------------------------------------------------------------------
# scene_create
# ---------------------------------------------------------------------------


class TestSceneCreateTool:
    async def test_create_scene(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "create_scene"
            assert cmd["params"]["path"] == "res://scenes/level.tscn"
            assert cmd["params"]["root_type"] == "Node2D"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://scenes/level.tscn",
                    "root_type": "Node2D",
                    "root_name": "level",
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "scene_manage",
            {"op": "create", "params": {"path": "res://scenes/level.tscn", "root_type": "Node2D"}},
        )
        await task

        assert result.data["path"] == "res://scenes/level.tscn"
        assert result.data["root_type"] == "Node2D"
        assert result.data["undoable"] is False

    async def test_create_scene_default_root(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["root_type"] == "Node3D"
            # When root_name is omitted, the handler must NOT forward the key —
            # the plugin falls back to the filename basename.
            assert "root_name" not in cmd["params"]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://new.tscn",
                    "root_type": "Node3D",
                    "root_name": "new",
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "scene_manage", {"op": "create", "params": {"path": "res://new.tscn"}}
        )
        await task
        assert result.data["root_type"] == "Node3D"

    async def test_create_scene_explicit_root_name(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["root_name"] == "Market"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://scenes/market.tscn",
                    "root_type": "Node3D",
                    "root_name": "Market",
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "scene_manage",
            {"op": "create", "params": {"path": "res://scenes/market.tscn", "root_name": "Market"}},
        )
        await task
        assert result.data["root_name"] == "Market"


# ---------------------------------------------------------------------------
# scene_open
# ---------------------------------------------------------------------------


class TestSceneOpenTool:
    async def test_open_scene(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "open_scene"
            assert cmd["params"]["path"] == "res://levels/world.tscn"
            await plugin.send_response(
                cmd["request_id"],
                {"path": "res://levels/world.tscn", "undoable": False},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("scene_open", {"path": "res://levels/world.tscn"})
        await task

        assert result.data["path"] == "res://levels/world.tscn"
        assert result.data["undoable"] is False

    async def test_open_scene_force_reload(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "open_scene"
            assert cmd["params"] == {
                "path": "res://levels/world.tscn",
                "force_reload": True,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://levels/world.tscn",
                    "force_reload": True,
                    "reloaded_from_disk": True,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "scene_open",
            {"path": "res://levels/world.tscn", "force_reload": True},
        )
        await task

        assert result.data["reloaded_from_disk"] is True


# ---------------------------------------------------------------------------
# scene_save
# ---------------------------------------------------------------------------


class TestSceneSaveTool:
    async def test_save_scene(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "save_scene"
            await plugin.send_response(
                cmd["request_id"],
                {"path": "res://main.tscn", "undoable": False},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("scene_save", {})
        await task

        assert result.data["path"] == "res://main.tscn"


# ---------------------------------------------------------------------------
# scene_save_as
# ---------------------------------------------------------------------------


class TestSceneSaveAsTool:
    async def test_save_scene_as(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "save_scene_as"
            assert cmd["params"]["path"] == "res://backup/main_copy.tscn"
            await plugin.send_response(
                cmd["request_id"],
                {"path": "res://backup/main_copy.tscn", "undoable": False},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "scene_manage", {"op": "save_as", "params": {"path": "res://backup/main_copy.tscn"}}
        )
        await task

        assert result.data["path"] == "res://backup/main_copy.tscn"
        assert result.data["undoable"] is False


# ---------------------------------------------------------------------------
# scene_manage close
# ---------------------------------------------------------------------------


class TestSceneCloseTool:
    async def test_close_scene(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "close_scene"
            assert cmd["params"] == {"path": "res://scratch/preview.tscn", "discard_changes": True}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://scratch/preview.tscn",
                    "discarded_changes": True,
                    "current_scene": "res://main.tscn",
                    "open_scenes": ["res://main.tscn"],
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "scene_manage",
            {
                "op": "close",
                "params": {"path": "res://scratch/preview.tscn", "discard_changes": True},
            },
        )
        await task

        assert result.data["discarded_changes"] is True
        assert result.data["current_scene"] == "res://main.tscn"
        assert result.data["undoable"] is False


# ---------------------------------------------------------------------------
# editor_state
# ---------------------------------------------------------------------------


class TestEditorStateTool:
    async def test_returns_editor_state(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_editor_state"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "godot_version": "4.4.1",
                    "project_name": "TestGame",
                    "current_scene": "res://main.tscn",
                    "is_playing": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("editor_state", {})
        await task

        assert result.data["project_name"] == "TestGame"
        assert result.data["is_playing"] is False


# ---------------------------------------------------------------------------
# editor_selection_get
# ---------------------------------------------------------------------------


class TestEditorSelectionGetTool:
    async def test_returns_selection(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_selection"
            await plugin.send_response(cmd["request_id"], {"selected": ["/Main/Camera3D"]})

        task = asyncio.create_task(respond())
        result = await client.call_tool("editor_manage", {"op": "selection_get", "params": {}})
        await task

        assert result.data["selected"] == ["/Main/Camera3D"]


# ---------------------------------------------------------------------------
# logs_read
# ---------------------------------------------------------------------------


class TestLogsReadTool:
    async def test_returns_paginated_logs(self, mcp_stack):
        client, plugin = mcp_stack
        lines = [f"line {i}" for i in range(10)]
        entries = [{"source": "plugin", "level": "info", "text": line} for line in lines]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_logs"
            await plugin.send_response(cmd["request_id"], {"lines": entries})

        task = asyncio.create_task(respond())
        result = await client.call_tool("logs_read", {"count": 3, "offset": 2})
        await task

        data = result.data
        assert data["lines"] == ["line 2", "line 3", "line 4"]
        assert data["total_count"] == 10
        assert data["offset"] == 2
        assert data["limit"] == 3
        assert data["has_more"] is True

    async def test_source_game_passes_through_and_returns_structured(self, mcp_stack):
        client, plugin = mcp_stack
        entries = [
            {"source": "game", "level": "info", "text": "spawned 12 blocks"},
            {"source": "game", "level": "warn", "text": "low fps"},
            {"source": "game", "level": "error", "text": "null deref"},
        ]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_logs"
            assert cmd["params"]["source"] == "game"
            assert cmd["params"]["count"] == 50
            assert cmd["params"]["offset"] == 0
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "game",
                    "lines": entries,
                    "total_count": 3,
                    "returned_count": 3,
                    "offset": 0,
                    "run_id": "rABC",
                    "is_running": True,
                    "dropped_count": 4,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("logs_read", {"source": "game"})
        await task

        data = result.data
        assert data["source"] == "game"
        assert data["lines"] == entries
        assert data["run_id"] == "rABC"
        assert data["is_running"] is True
        assert data["dropped_count"] == 4
        assert data["stale_run_id"] is False

    async def test_since_run_id_stale_returns_empty(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "game",
                    "lines": [],
                    "total_count": 0,
                    "returned_count": 0,
                    "offset": 0,
                    "run_id": "rNEW",
                    "is_running": True,
                    "dropped_count": 0,
                    "stale_run_id": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("logs_read", {"source": "game", "since_run_id": "rOLD"})
        await task

        data = result.data
        assert data["stale_run_id"] is True
        assert data["lines"] == []
        assert data["run_id"] == "rNEW"

    async def test_since_run_id_forwarded_and_retained_run_returned(self, mcp_stack):
        client, plugin = mcp_stack
        retained = [
            {"source": "game", "level": "info", "text": "old run line", "run_id": "rOLD"},
        ]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_logs"
            ## The whole prior-run feature hinges on this param reaching
            ## the plugin — it used to be dropped here (see #642 smoke).
            assert cmd["params"]["since_run_id"] == "rOLD"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "game",
                    "lines": retained,
                    "total_count": 1,
                    "returned_count": 1,
                    "offset": 0,
                    "run_id": "rOLD",
                    "current_run_id": "rNEW",
                    "is_running": False,
                    "dropped_count": 0,
                    "stale_run_id": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("logs_read", {"source": "game", "since_run_id": "rOLD"})
        await task

        data = result.data
        assert data["lines"] == retained
        assert data["total_count"] == 1
        assert data["run_id"] == "rOLD"
        assert data["current_run_id"] == "rNEW"
        assert data["stale_run_id"] is True

    async def test_source_editor_returns_structured_script_errors(self, mcp_stack):
        client, plugin = mcp_stack
        entries = [
            {
                "source": "editor",
                "level": "error",
                "text": "Parse Error: Expected statement, got 'EOF' instead.",
                "path": "res://broken.gd",
                "line": 12,
                "function": "",
            },
            {
                "source": "editor",
                "level": "warn",
                "text": "Integer division: 5 / 2",
                "path": "res://math.gd",
                "line": 4,
                "function": "_compute",
            },
        ]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_logs"
            assert cmd["params"]["source"] == "editor"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "editor",
                    "lines": entries,
                    "total_count": 2,
                    "returned_count": 2,
                    "offset": 0,
                    "dropped_count": 0,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("logs_read", {"source": "editor"})
        await task

        data = result.data
        assert data["source"] == "editor"
        assert data["lines"] == entries
        ## run_id and is_running are absent in the plugin payload but the
        ## tool fills them with empty defaults so the response schema stays
        ## stable across sources.
        assert data["run_id"] == ""
        assert data["is_running"] is False
        assert data["dropped_count"] == 0
        assert data["stale_run_id"] is False

    async def test_source_editor_since_cursor_passes_through(self, mcp_stack):
        client, plugin = mcp_stack
        entries = [
            {
                "source": "editor",
                "level": "error",
                "text": "Parse Error: Expected statement",
                "path": "res://broken.gd",
                "line": 12,
                "function": "GDScript::reload",
            },
        ]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_logs"
            assert cmd["params"] == {
                "count": 1,
                "offset": 0,
                "source": "editor",
                "since_cursor": 7,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "editor",
                    "lines": entries,
                    "total_count": 9,
                    "returned_count": 1,
                    "offset": 0,
                    "dropped_count": 0,
                    "cursor": 7,
                    "oldest_cursor": 0,
                    "next_cursor": 8,
                    "appended_total": 9,
                    "truncated": False,
                    "has_more": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "logs_read",
            {"source": "editor", "since_cursor": 7, "count": 1},
        )
        await task

        data = result.data
        assert data["lines"] == entries
        assert data["cursor"] == 7
        assert data["next_cursor"] == 8
        assert data["appended_total"] == 9
        assert data["truncated"] is False
        assert data["has_more"] is True

    async def test_include_details_returns_errors_tab_context(self, mcp_stack):
        client, plugin = mcp_stack
        entries = [
            {
                "source": "editor",
                "level": "error",
                "text": "Invalid get index 'hp' on base Nil.",
                "path": "res://player.gd",
                "line": 44,
                "function": "_take_damage",
                "details": {
                    "code": "Invalid get index 'hp' on base Nil.",
                    "rationale": "",
                    "error_type": 2,
                    "error_type_name": "script",
                    "source": {
                        "path": "core/variant/variant_utility.cpp",
                        "line": 1000,
                        "function": "push_error",
                    },
                    "resolved": {
                        "path": "res://player.gd",
                        "line": 44,
                        "function": "_take_damage",
                    },
                    "frames": [
                        {
                            "path": "res://player.gd",
                            "line": 44,
                            "function": "_take_damage",
                        },
                        {
                            "path": "res://main.gd",
                            "line": 12,
                            "function": "_ready",
                        },
                    ],
                },
            }
        ]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_logs"
            assert cmd["params"] == {
                "count": 50,
                "offset": 0,
                "source": "editor",
                "include_details": True,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "editor",
                    "lines": entries,
                    "total_count": 1,
                    "returned_count": 1,
                    "offset": 0,
                    "dropped_count": 0,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "logs_read",
            {"source": "editor", "include_details": True},
        )
        await task

        data = result.data
        assert data["lines"] == entries
        assert data["lines"][0]["details"]["resolved"]["path"] == "res://player.gd"
        assert data["lines"][0]["details"]["frames"][1]["function"] == "_ready"


# ---------------------------------------------------------------------------
# node_find
# ---------------------------------------------------------------------------


class TestNodeFindTool:
    async def test_returns_paginated_results(self, mcp_stack):
        client, plugin = mcp_stack
        nodes = [
            {"name": f"Mesh{i}", "type": "MeshInstance3D", "path": f"/Root/Mesh{i}"}
            for i in range(6)
        ]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "find_nodes"
            await plugin.send_response(cmd["request_id"], {"nodes": nodes})

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "node_find", {"type": "MeshInstance3D", "offset": 2, "limit": 3}
        )
        await task

        data = result.data
        assert len(data["nodes"]) == 3
        assert data["nodes"][0]["name"] == "Mesh2"
        assert data["total_count"] == 6
        assert data["has_more"] is True


# ---------------------------------------------------------------------------
# node_get_properties / node_get_children / node_get_groups
# ---------------------------------------------------------------------------


class TestNodeReadTools:
    async def test_get_properties(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_node_properties"
            assert cmd["params"]["path"] == "/Main/Camera3D"
            await plugin.send_response(
                cmd["request_id"],
                {"properties": [{"name": "fov", "value": 75, "type": "float"}]},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("node_get_properties", {"path": "/Main/Camera3D"})
        await task

        assert result.data["properties"][0]["name"] == "fov"

    async def test_get_children(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_children"
            await plugin.send_response(
                cmd["request_id"],
                {"children": [{"name": "Ground", "type": "MeshInstance3D"}]},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "node_manage", {"op": "get_children", "params": {"path": "/Main/World"}}
        )
        await task

        assert result.data["children"][0]["name"] == "Ground"

    async def test_get_groups(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_groups"
            await plugin.send_response(cmd["request_id"], {"groups": ["enemies", "damageable"]})

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "node_manage", {"op": "get_groups", "params": {"path": "/Main/Enemy"}}
        )
        await task

        assert "enemies" in result.data["groups"]


# ---------------------------------------------------------------------------
# node_create
# ---------------------------------------------------------------------------


class TestNodeCreateTool:
    async def test_create_node(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "create_node"
            assert cmd["params"]["type"] == "MeshInstance3D"
            await plugin.send_response(
                cmd["request_id"],
                {"path": "/Main/NewMesh", "type": "MeshInstance3D", "undoable": True},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "node_create", {"type": "MeshInstance3D", "name": "NewMesh", "parent_path": "/Main"}
        )
        await task

        assert result.data["path"] == "/Main/NewMesh"
        assert result.data["undoable"] is True


# ---------------------------------------------------------------------------
# node_delete
# ---------------------------------------------------------------------------


class TestNodeDeleteTool:
    async def test_delete_node(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "delete_node"
            assert cmd["params"]["path"] == "/Main/Enemy"
            await plugin.send_response(
                cmd["request_id"],
                {"path": "/Main/Enemy", "undoable": True},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "node_manage", {"op": "delete", "params": {"path": "/Main/Enemy"}}
        )
        await task

        assert result.data["path"] == "/Main/Enemy"
        assert result.data["undoable"] is True


# ---------------------------------------------------------------------------
# node_reparent
# ---------------------------------------------------------------------------


class TestNodeReparentTool:
    async def test_reparent_node(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "reparent_node"
            assert cmd["params"]["path"] == "/Main/Player"
            assert cmd["params"]["new_parent"] == "/Main/World"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/World/Player",
                    "old_parent": "/Main",
                    "new_parent": "/Main/World",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "node_manage",
            {"op": "reparent", "params": {"path": "/Main/Player", "new_parent": "/Main/World"}},
        )
        await task

        assert result.data["new_parent"] == "/Main/World"
        assert result.data["undoable"] is True


# ---------------------------------------------------------------------------
# node_set_property
# ---------------------------------------------------------------------------


class TestNodeSetPropertyTool:
    async def test_set_property(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "set_property"
            assert cmd["params"]["path"] == "/Main/Camera3D"
            assert cmd["params"]["property"] == "fov"
            assert cmd["params"]["value"] == 90
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Camera3D",
                    "property": "fov",
                    "value": 90,
                    "old_value": 75,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "node_set_property",
            {"path": "/Main/Camera3D", "property": "fov", "value": 90},
        )
        await task

        assert result.data["value"] == 90
        assert result.data["old_value"] == 75
        assert result.data["undoable"] is True


# ---------------------------------------------------------------------------
# node_rename
# ---------------------------------------------------------------------------


class TestNodeRenameTool:
    async def test_rename_node(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "rename_node"
            assert cmd["params"] == {"path": "/Main/Player", "new_name": "Hero"}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Hero",
                    "old_path": "/Main/Player",
                    "name": "Hero",
                    "old_name": "Player",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "node_manage", {"op": "rename", "params": {"path": "/Main/Player", "new_name": "Hero"}}
        )
        await task

        assert result.data["name"] == "Hero"
        assert result.data["old_name"] == "Player"
        assert result.data["path"] == "/Main/Hero"
        assert result.data["undoable"] is True


# ---------------------------------------------------------------------------
# node_duplicate
# ---------------------------------------------------------------------------


class TestNodeDuplicateTool:
    async def test_duplicate_node(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "duplicate_node"
            assert cmd["params"]["path"] == "/Main/Enemy"
            assert cmd["params"]["name"] == "Enemy2"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Enemy2",
                    "original_path": "/Main/Enemy",
                    "name": "Enemy2",
                    "type": "CharacterBody3D",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "node_manage", {"op": "duplicate", "params": {"path": "/Main/Enemy", "name": "Enemy2"}}
        )
        await task

        assert result.data["name"] == "Enemy2"
        assert result.data["undoable"] is True


# ---------------------------------------------------------------------------
# node_move
# ---------------------------------------------------------------------------


class TestNodeMoveTool:
    async def test_move_node(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "move_node"
            assert cmd["params"]["path"] == "/Main/Camera3D"
            assert cmd["params"]["index"] == 2
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Camera3D",
                    "old_index": 0,
                    "new_index": 2,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "node_manage", {"op": "move", "params": {"path": "/Main/Camera3D", "index": 2}}
        )
        await task

        assert result.data["new_index"] == 2
        assert result.data["undoable"] is True


# ---------------------------------------------------------------------------
# node_add_to_group / node_remove_from_group
# ---------------------------------------------------------------------------


class TestNodeGroupTools:
    async def test_add_to_group(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "add_to_group"
            assert cmd["params"]["group"] == "enemies"
            await plugin.send_response(
                cmd["request_id"],
                {"path": "/Main/Enemy", "group": "enemies", "undoable": True},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "node_manage",
            {"op": "add_to_group", "params": {"path": "/Main/Enemy", "group": "enemies"}},
        )
        await task

        assert result.data["group"] == "enemies"
        assert result.data["undoable"] is True

    async def test_remove_from_group(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "remove_from_group"
            assert cmd["params"]["group"] == "enemies"
            await plugin.send_response(
                cmd["request_id"],
                {"path": "/Main/Enemy", "group": "enemies", "undoable": True},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "node_manage",
            {"op": "remove_from_group", "params": {"path": "/Main/Enemy", "group": "enemies"}},
        )
        await task

        assert result.data["group"] == "enemies"

    async def test_add_to_group_json_shaped_string_stays_string(self, mcp_stack):
        ## Issue #297 finding #8: nested meta-tool coercion must not decode a
        ## JSON-shaped value for a string-typed handler param. A group named
        ## like an array is unusual, but still a legitimate string value.
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "add_to_group"
            assert cmd["params"]["group"] == '["a","b"]'
            await plugin.send_response(
                cmd["request_id"],
                {"path": "/Main/Enemy", "group": '["a","b"]', "undoable": True},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "node_manage",
            {
                "op": "add_to_group",
                "params": {"path": "/Main/Enemy", "group": '["a","b"]'},
            },
        )
        await task
        assert result.data["group"] == '["a","b"]'


# ---------------------------------------------------------------------------
# editor_selection_set
# ---------------------------------------------------------------------------


class TestEditorSelectionSetTool:
    async def test_set_selection(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "set_selection"
            assert cmd["params"]["paths"] == ["/Main/Camera3D", "/Main/World"]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "selected": ["/Main/Camera3D", "/Main/World"],
                    "not_found": [],
                    "count": 2,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "editor_manage",
            {"op": "selection_set", "params": {"paths": ["/Main/Camera3D", "/Main/World"]}},
        )
        await task

        assert result.data["count"] == 2
        assert result.data["selected"] == ["/Main/Camera3D", "/Main/World"]

    async def test_set_selection_with_missing_nodes(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            await plugin.send_response(
                cmd["request_id"],
                {
                    "selected": ["/Main/Camera3D"],
                    "not_found": ["/Main/Ghost"],
                    "count": 1,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "editor_manage",
            {"op": "selection_set", "params": {"paths": ["/Main/Camera3D", "/Main/Ghost"]}},
        )
        await task

        assert result.data["count"] == 1
        assert result.data["not_found"] == ["/Main/Ghost"]


# ---------------------------------------------------------------------------
# project_settings_get
# ---------------------------------------------------------------------------


class TestProjectSettingsGetTool:
    async def test_returns_setting(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_project_setting"
            await plugin.send_response(
                cmd["request_id"],
                {"key": "application/config/name", "value": "MyGame", "type": "String"},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "project_manage", {"op": "settings_get", "params": {"key": "application/config/name"}}
        )
        await task

        assert result.data["value"] == "MyGame"


# ---------------------------------------------------------------------------
# project_settings_set
# ---------------------------------------------------------------------------


class TestProjectSettingsSetTool:
    async def test_set_setting(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "set_project_setting"
            assert cmd["params"]["key"] == "display/window/size/viewport_width"
            assert cmd["params"]["value"] == 1920
            await plugin.send_response(
                cmd["request_id"],
                {
                    "key": "display/window/size/viewport_width",
                    "value": 1920,
                    "old_value": 1152,
                    "type": "int",
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "project_manage",
            {
                "op": "settings_set",
                "params": {"key": "display/window/size/viewport_width", "value": 1920},
            },
        )
        await task

        assert result.data["value"] == 1920
        assert result.data["old_value"] == 1152


# ---------------------------------------------------------------------------
# project_set_main_scene
# ---------------------------------------------------------------------------


class TestProjectSetMainSceneTool:
    async def test_set_main_scene(self, mcp_stack):
        ## #915: the op exists because settings_set refuses
        ## application/run/main_scene, which left an agent-scaffolded project
        ## with nothing for project_run(mode="main") to launch.
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "set_main_scene"
            assert cmd["params"] == {"path": "res://levels/level1.tscn"}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "key": "application/run/main_scene",
                    "path": "res://levels/level1.tscn",
                    "old_value": "res://main.tscn",
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "project_manage",
            {"op": "set_main_scene", "params": {"path": "res://levels/level1.tscn"}},
        )
        await task

        assert result.data["key"] == "application/run/main_scene"
        assert result.data["path"] == "res://levels/level1.tscn"
        assert result.data["old_value"] == "res://main.tscn"


# ---------------------------------------------------------------------------
# filesystem_search
# ---------------------------------------------------------------------------


class TestFilesystemSearchTool:
    async def test_returns_paginated_files(self, mcp_stack):
        client, plugin = mcp_stack
        files = [{"path": f"res://scripts/script_{i}.gd", "type": "GDScript"} for i in range(8)]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "search_filesystem"
            await plugin.send_response(cmd["request_id"], {"files": files, "count": 8})

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "filesystem_manage",
            {"op": "search", "params": {"type": "GDScript", "offset": 5, "limit": 10}},
        )
        await task

        data = result.data
        assert len(data["files"]) == 3
        assert data["total_count"] == 8
        assert data["offset"] == 5
        assert data["has_more"] is False


# ---------------------------------------------------------------------------
# editor_quit
# ---------------------------------------------------------------------------


class TestEditorQuitTool:
    async def test_quit_editor(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "quit_editor"
            await plugin.send_response(
                cmd["request_id"],
                {"status": "quitting", "message": "Editor quit initiated"},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("editor_manage", {"op": "quit", "params": {}})
        await task

        assert result.data["status"] == "quitting"


# ---------------------------------------------------------------------------
# reload_plugin
# ---------------------------------------------------------------------------
# No GDScript test for reload_plugin — calling it triggers a real plugin
# reload that kills the test runner.


class TestReloadPluginTool:
    async def test_reload_cycle(self, mcp_stack, mcp_ws_port):
        """Full reload cycle: ack, disconnect, reconnect with new session."""
        client, plugin = mcp_stack
        ws_port = mcp_ws_port  # matches mcp_stack fixture

        async def simulate_reload():
            # Receive the reload command and ack it
            cmd = await plugin.recv_command()
            assert cmd["command"] == "reload_plugin"
            await plugin.send_response(
                cmd["request_id"],
                {"status": "reloading", "message": "Plugin reload initiated"},
            )
            # Simulate the plugin dying and reconnecting
            await plugin.close()
            await asyncio.sleep(0.1)
            # Reconnect as a new session
            ws = await websockets.connect(f"ws://127.0.0.1:{ws_port}")
            from tests.conftest import perform_v4_handshake

            await perform_v4_handshake(ws, session_id="reloaded-session")
            return ws

        task = asyncio.create_task(simulate_reload())
        result = await client.call_tool("editor_reload_plugin", {})
        new_ws = await task

        assert result.data["status"] == "reloaded"
        assert result.data["old_session_id"] == "mcp-test"
        assert result.data["new_session_id"] == "reloaded-session"
        await new_ws.close()

    async def test_plugin_managed_returns_preflight_ack(self, mcp_stack, monkeypatch, tmp_path):
        """Issue #393: when the server is plugin-managed, the structured
        ack must come back to the caller AND the WS reload command must
        only fire afterward, from the background task. Gate that task on an
        event so the ordering proof depends on causality, not CI scheduling."""
        from godot_ai import runtime_info
        from godot_ai.handlers import editor as editor_handlers

        monkeypatch.setattr(runtime_info, "_PID_FILE_PATH", tmp_path / "fake.pid")
        monkeypatch.setattr(editor_handlers, "PLUGIN_MANAGED_RELOAD_DELAY_SEC", 0)
        dispatch_started = asyncio.Event()
        release_dispatch = asyncio.Event()
        original_dispatch = editor_handlers._dispatch_reload_async

        async def gated_dispatch(runtime, old_id):
            dispatch_started.set()
            await release_dispatch.wait()
            await original_dispatch(runtime, old_id)

        monkeypatch.setattr(editor_handlers, "_dispatch_reload_async", gated_dispatch)

        client, plugin = mcp_stack
        result = await client.call_tool("editor_reload_plugin", {})
        await asyncio.wait_for(dispatch_started.wait(), timeout=2.0)

        assert result.data["status"] == "reload_initiated"
        assert result.data["transport_will_drop"] is True
        assert result.data["old_session_id"] == "mcp-test"
        guidance = result.data["guidance"]
        assert guidance.startswith("Server is plugin-managed;")
        assert "session_manage(op='list')" in guidance
        ## A pre-flight ack must NOT carry a new_session_id field — the
        ## new session lives in the next server's registry, which this
        ## process can never observe.
        assert "new_session_id" not in result.data

        ## The call returned while the background dispatcher was held at a
        ## deterministic gate. Releasing it now proves the command is sent by
        ## the retained background task after the pre-flight response exists.
        release_dispatch.set()
        cmd = await plugin.recv_command(timeout=2.0)
        assert cmd["command"] == "reload_plugin"
        await plugin.send_response(
            cmd["request_id"],
            {"status": "reloading", "message": "Plugin reload initiated"},
        )


# ---------------------------------------------------------------------------
# session_list / session_activate
# ---------------------------------------------------------------------------


class TestSessionTools:
    async def test_session_list_returns_connected_session(self, mcp_stack):
        client, plugin = mcp_stack
        result = await client.call_tool("session_manage", {"op": "list", "params": {}})
        assert result.data["count"] == 1
        assert result.data["sessions"][0]["session_id"] == "mcp-test"
        assert result.data["sessions"][0]["is_active"] is True
        ## #772: the server-global exclusion set rides along so agents can
        ## tell a configured exclusion from a discovery failure.
        assert result.data["exclude_domains"] == []

    async def test_session_activate_existing(self, mcp_stack):
        client, plugin = mcp_stack
        result = await client.call_tool("session_activate", {"session_id": "mcp-test"})
        assert result.data["status"] == "ok"

    async def test_session_activate_nonexistent(self, mcp_stack):
        client, plugin = mcp_stack
        result = await client.call_tool("session_activate", {"session_id": "no-such-session"})
        assert result.data["status"] == "error"

    async def test_call_tolerates_cline_task_progress_kwarg(self, mcp_stack):
        ## #193 — Cline injects `task_progress` into every tools/call. With
        ## strict pydantic schemas the call would otherwise fail with
        ## `Unexpected keyword argument` and force a wasteful retry.
        client, _plugin = mcp_stack
        result = await client.call_tool(
            "session_manage",
            {
                "op": "list",
                "params": {},
                "task_progress": "- [x] checked the editor state",
            },
        )
        assert result.data["count"] == 1
        assert result.data["sessions"][0]["session_id"] == "mcp-test"

    async def test_session_list_reports_server_launch_mode_from_handshake(self, harness):
        ## End-to-end: plugin sends server_launch_mode in handshake →
        ## websocket parses it → Session stores it → session_list surfaces it.
        ## This is the signal agents use to detect "plugin self-updated but
        ## old server still running" drift described in #113.
        plugin = await harness.connect_plugin(
            session_id="dev-session", server_launch_mode="dev_venv"
        )
        try:
            session = harness.registry.get("dev-session")
            assert session is not None
            assert session.to_dict()["server_launch_mode"] == "dev_venv"
        finally:
            await plugin.close()

    async def test_session_list_reports_unknown_for_legacy_plugin(self, harness):
        ## Legacy plugin that doesn't send the field — envelope default
        ## lands as "unknown" rather than dropping the handshake.
        plugin = await harness.connect_plugin(session_id="legacy-session")
        try:
            session = harness.registry.get("legacy-session")
            assert session is not None
            assert session.to_dict()["server_launch_mode"] == "unknown"
        finally:
            await plugin.close()


# ---------------------------------------------------------------------------
# client_configure / client_status
# ---------------------------------------------------------------------------


class TestClientTools:
    async def test_client_status(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "check_client_status"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "clients": [
                        {
                            "id": "claude_code",
                            "display_name": "Claude Code",
                            "status": "configured",
                            "installed": True,
                        },
                        {
                            "id": "codex",
                            "display_name": "Codex",
                            "status": "not_configured",
                            "installed": False,
                        },
                    ]
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("client_manage", {"op": "status", "params": {}})
        await task
        clients = {entry["id"]: entry for entry in result.data["clients"]}
        assert clients["claude_code"]["status"] == "configured"
        assert clients["codex"]["installed"] is False

    async def test_client_configure(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "configure_client"
            assert cmd["params"]["client"] == "codex"
            await plugin.send_response(cmd["request_id"], {"status": "ok"})

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "client_manage", {"op": "configure", "params": {"client": "codex"}}
        )
        await task
        assert result.data["status"] == "ok"

    async def test_client_remove(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "remove_client"
            assert cmd["params"]["client"] == "cursor"
            await plugin.send_response(cmd["request_id"], {"status": "ok"})

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "client_manage", {"op": "remove", "params": {"client": "cursor"}}
        )
        await task
        assert result.data["status"] == "ok"


# ---------------------------------------------------------------------------
# run_tests / get_test_results
# ---------------------------------------------------------------------------


class TestTestingTools:
    async def test_run_tests(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "run_tests"
            await plugin.send_response(cmd["request_id"], {"passed": 3, "failed": 0, "results": []})

        task = asyncio.create_task(respond())
        result = await client.call_tool("test_run", {})
        await task
        assert result.data["passed"] == 3

    async def test_run_tests_with_suite(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "run_tests"
            assert cmd["params"]["suite"] == "scene"
            await plugin.send_response(cmd["request_id"], {"passed": 2, "failed": 0, "results": []})

        task = asyncio.create_task(respond())
        result = await client.call_tool("test_run", {"suite": "scene"})
        await task
        assert result.data["passed"] == 2

    async def test_run_tests_with_exclude_test_name(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "run_tests"
            assert cmd["params"]["exclude_test_name"] == "test_flaky"
            await plugin.send_response(
                cmd["request_id"],
                {"passed": 2, "failed": 0, "skipped": 1, "results": []},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("test_run", {"exclude_test_name": "test_flaky"})
        await task
        assert result.data["skipped"] == 1

    async def test_get_test_results(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_test_results"
            await plugin.send_response(cmd["request_id"], {"passed": 5, "failed": 1, "results": []})

        task = asyncio.create_task(respond())
        result = await client.call_tool("test_manage", {"op": "results_get", "params": {}})
        await task
        assert result.data["failed"] == 1


# ---------------------------------------------------------------------------
# Resource reads (through MCP client)
# ---------------------------------------------------------------------------


class TestResourceReads:
    async def test_read_sessions_resource(self, mcp_stack):
        client, plugin = mcp_stack
        result = await client.read_resource("godot://sessions")
        data = json.loads(result[0].text)
        assert data["count"] == 1
        assert data["sessions"][0]["session_id"] == "mcp-test"

    async def test_read_project_info_resource(self, mcp_stack):
        client, plugin = mcp_stack
        result = await client.read_resource("godot://project/info")
        data = json.loads(result[0].text)
        assert data["session_id"] == "mcp-test"

    async def test_read_selection_resource(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_selection"
            await plugin.send_response(cmd["request_id"], {"selected": ["/Main/Cam"]})

        task = asyncio.create_task(respond())
        result = await client.read_resource("godot://selection/current")
        await task
        data = json.loads(result[0].text)
        assert data["selected"] == ["/Main/Cam"]

    async def test_read_logs_resource(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_logs"
            await plugin.send_response(
                cmd["request_id"],
                {"lines": [{"source": "plugin", "level": "info", "text": "log line 1"}]},
            )

        task = asyncio.create_task(respond())
        result = await client.read_resource("godot://logs/recent")
        await task
        data = json.loads(result[0].text)
        assert data["lines"] == ["log line 1"]

    async def test_read_scene_current_resource(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_editor_state"
            await plugin.send_response(
                cmd["request_id"],
                {"current_scene": "res://main.tscn", "project_name": "Test", "is_playing": False},
            )

        task = asyncio.create_task(respond())
        result = await client.read_resource("godot://scene/current")
        await task
        data = json.loads(result[0].text)
        assert data["current_scene"] == "res://main.tscn"

    async def test_read_scene_hierarchy_resource(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_scene_tree"
            ## Mirror the current plugin contract: paginated shape, no `root`.
            await plugin.send_response(
                cmd["request_id"],
                {
                    "nodes": [{"name": "Main"}, {"name": "Camera3D"}],
                    "total_count": 2,
                    "offset": 0,
                    "limit": 0,
                    "has_more": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.read_resource("godot://scene/hierarchy")
        await task
        data = json.loads(result[0].text)
        assert "root" not in data
        assert data["nodes"][0]["name"] == "Main"
        assert data["total_count"] == 2
        assert data["has_more"] is False


# ---------------------------------------------------------------------------
# script_create
# ---------------------------------------------------------------------------


class TestScriptCreateTool:
    async def test_create_script(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "create_script"
            assert cmd["params"]["path"] == "res://scripts/player.gd"
            assert "extends" in cmd["params"]["content"]
            await plugin.send_response(
                cmd["request_id"],
                {"path": "res://scripts/player.gd", "size": 42, "undoable": False},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "script_create",
            {"path": "res://scripts/player.gd", "content": "extends Node3D\n"},
        )
        await task

        assert result.data["path"] == "res://scripts/player.gd"
        assert result.data["undoable"] is False


# ---------------------------------------------------------------------------
# script_patch
# ---------------------------------------------------------------------------


class TestScriptPatchTool:
    async def test_patch_script(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "patch_script"
            assert cmd["params"] == {
                "path": "res://scripts/player.gd",
                "old_text": "speed = 5",
                "new_text": "speed = 10",
                "replace_all": False,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://scripts/player.gd",
                    "replacements": 1,
                    "size": 120,
                    "old_size": 119,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "script_patch",
            {
                "path": "res://scripts/player.gd",
                "old_text": "speed = 5",
                "new_text": "speed = 10",
            },
        )
        await task

        assert result.data["replacements"] == 1
        assert result.data["undoable"] is False


# ---------------------------------------------------------------------------
# script_read
# ---------------------------------------------------------------------------


class TestScriptReadTool:
    async def test_read_script(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "read_script"
            assert cmd["params"]["path"] == "res://scripts/player.gd"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://scripts/player.gd",
                    "content": "extends Node3D\n",
                    "size": 15,
                    "line_count": 2,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "script_manage", {"op": "read", "params": {"path": "res://scripts/player.gd"}}
        )
        await task

        assert result.data["content"] == "extends Node3D\n"
        assert result.data["line_count"] == 2

    async def test_read_script_accepts_flat_param_alias(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "read_script"
            assert cmd["params"] == {"path": "res://scripts/flat.gd"}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://scripts/flat.gd",
                    "content": "extends Node\n",
                    "size": 13,
                    "line_count": 2,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "script_manage", {"op": "read", "path": "res://scripts/flat.gd"}
        )
        await task

        assert not result.is_error
        assert result.data["content"] == "extends Node\n"

    async def test_read_script_decodes_params_before_flat_merge(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "read_script"
            assert cmd["params"] == {"path": "res://scripts/flat.gd"}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://scripts/flat.gd",
                    "content": "extends Node\n",
                    "size": 13,
                    "line_count": 2,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "script_manage",
            {
                "op": "read",
                "params": '{"path": "res://scripts/flat.gd"}',
                "path": "res://scripts/flat.gd",
            },
        )
        await task

        assert not result.is_error

    async def test_read_script_rejects_conflicting_flat_param(self, mcp_stack):
        client, _ = mcp_stack

        result = await client.call_tool(
            "script_manage",
            {
                "op": "read",
                "path": "res://scripts/A.gd",
                "params": {"path": "res://scripts/B.gd"},
            },
            raise_on_error=False,
        )

        assert result.is_error
        text = str(result.content)
        assert "passed both at the top level" in text
        assert "res://scripts/A.gd" in text
        assert "res://scripts/B.gd" in text
        assert "Keep it in 'params' only" in text


# ---------------------------------------------------------------------------
# script_attach
# ---------------------------------------------------------------------------


class TestScriptAttachTool:
    async def test_attach_script(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "attach_script"
            assert cmd["params"]["path"] == "/Main/Player"
            assert cmd["params"]["script_path"] == "res://scripts/player.gd"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Player",
                    "script_path": "res://scripts/player.gd",
                    "had_previous_script": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "script_attach",
            {"path": "/Main/Player", "script_path": "res://scripts/player.gd"},
        )
        await task

        assert result.data["script_path"] == "res://scripts/player.gd"
        assert result.data["undoable"] is True


# ---------------------------------------------------------------------------
# script_detach
# ---------------------------------------------------------------------------


class TestScriptDetachTool:
    async def test_detach_script(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "detach_script"
            assert cmd["params"]["path"] == "/Main/Player"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Player",
                    "removed_script": "res://scripts/player.gd",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "script_manage", {"op": "detach", "params": {"path": "/Main/Player"}}
        )
        await task

        assert result.data["removed_script"] == "res://scripts/player.gd"
        assert result.data["undoable"] is True

    async def test_detach_no_script(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "detach_script"
            await plugin.send_response(
                cmd["request_id"],
                {"path": "/Main/Player", "had_script": False, "undoable": False},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "script_manage", {"op": "detach", "params": {"path": "/Main/Player"}}
        )
        await task

        assert result.data["had_script"] is False


# ---------------------------------------------------------------------------
# script_find_symbols
# ---------------------------------------------------------------------------


class TestScriptFindSymbolsTool:
    async def test_find_symbols(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "find_symbols"
            assert cmd["params"]["path"] == "res://scripts/player.gd"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://scripts/player.gd",
                    "class_name": "Player",
                    "extends": "CharacterBody3D",
                    "functions": [{"name": "_ready", "line": 5}],
                    "signals": ["health_changed"],
                    "exports": [{"name": "speed", "line": 3}],
                    "function_count": 1,
                    "signal_count": 1,
                    "export_count": 1,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "script_manage", {"op": "find_symbols", "params": {"path": "res://scripts/player.gd"}}
        )
        await task

        assert result.data["class_name"] == "Player"
        assert result.data["function_count"] == 1
        assert result.data["functions"][0]["name"] == "_ready"
        assert result.data["signals"] == ["health_changed"]


# ---------------------------------------------------------------------------
# resource_search
# ---------------------------------------------------------------------------


class TestResourceSearchTool:
    async def test_search_resources(self, mcp_stack):
        client, plugin = mcp_stack
        resources = [
            {"path": f"res://materials/mat_{i}.tres", "type": "StandardMaterial3D"}
            for i in range(5)
        ]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "search_resources"
            assert cmd["params"]["type"] == "Material"
            await plugin.send_response(cmd["request_id"], {"resources": resources, "count": 5})

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage",
            {"op": "search", "params": {"type": "Material", "offset": 2, "limit": 2}},
        )
        await task

        data = result.data
        assert len(data["resources"]) == 2
        assert data["total_count"] == 5
        assert data["has_more"] is True


# ---------------------------------------------------------------------------
# resource_load
# ---------------------------------------------------------------------------


class TestResourceLoadTool:
    async def test_load_resource(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "load_resource"
            assert cmd["params"]["path"] == "res://materials/ground.tres"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://materials/ground.tres",
                    "type": "StandardMaterial3D",
                    "properties": [{"name": "albedo_color", "type": "Color"}],
                    "property_count": 1,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage", {"op": "load", "params": {"path": "res://materials/ground.tres"}}
        )
        await task

        assert result.data["type"] == "StandardMaterial3D"
        assert result.data["property_count"] == 1


# ---------------------------------------------------------------------------
# resource_assign
# ---------------------------------------------------------------------------


class TestResourceAssignTool:
    async def test_assign_resource(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "assign_resource"
            assert cmd["params"]["path"] == "/Main/Ground"
            assert cmd["params"]["property"] == "material_override"
            assert cmd["params"]["resource_path"] == "res://materials/ground.tres"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Ground",
                    "property": "material_override",
                    "resource_path": "res://materials/ground.tres",
                    "resource_type": "StandardMaterial3D",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage",
            {
                "op": "assign",
                "params": {
                    "path": "/Main/Ground",
                    "property": "material_override",
                    "resource_path": "res://materials/ground.tres",
                },
            },
        )
        await task

        assert result.data["resource_type"] == "StandardMaterial3D"
        assert result.data["undoable"] is True


# ---------------------------------------------------------------------------
# resource_create
# ---------------------------------------------------------------------------


class TestResourceCreateTool:
    async def test_create_and_assign_inline(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "create_resource"
            assert cmd["params"]["type"] == "BoxMesh"
            assert cmd["params"]["path"] == "/Main/Mesh"
            assert cmd["params"]["property"] == "mesh"
            assert cmd["params"]["properties"] == {"size": {"x": 2, "y": 2, "z": 2}}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Mesh",
                    "property": "mesh",
                    "type": "BoxMesh",
                    "resource_class": "BoxMesh",
                    "properties_applied": 1,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage",
            {
                "op": "create",
                "params": {
                    "type": "BoxMesh",
                    "path": "/Main/Mesh",
                    "property": "mesh",
                    "properties": {"size": {"x": 2, "y": 2, "z": 2}},
                },
            },
        )
        await task

        assert result.data["resource_class"] == "BoxMesh"
        assert result.data["undoable"] is True

    async def test_create_and_save_to_disk(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "create_resource"
            assert cmd["params"]["type"] == "BoxShape3D"
            assert cmd["params"]["resource_path"] == "res://shapes/box.tres"
            assert cmd["params"]["overwrite"] is True
            assert "path" not in cmd["params"]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "resource_path": "res://shapes/box.tres",
                    "type": "BoxShape3D",
                    "resource_class": "BoxShape3D",
                    "properties_applied": 1,
                    "overwritten": True,
                    "undoable": False,
                    "reason": "File creation is persistent; delete the file manually to revert",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage",
            {
                "op": "create",
                "params": {
                    "type": "BoxShape3D",
                    "resource_path": "res://shapes/box.tres",
                    "properties": {"size": {"x": 1, "y": 2, "z": 1}},
                    "overwrite": True,
                },
            },
        )
        await task

        assert result.data["resource_class"] == "BoxShape3D"
        assert result.data["overwritten"] is True
        assert result.data["undoable"] is False


# ---------------------------------------------------------------------------
# resource_get_info
# ---------------------------------------------------------------------------


class TestResourceGetInfoTool:
    async def test_concrete_type_returns_properties(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_resource_info"
            assert cmd["params"] == {"type": "BoxMesh"}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "type": "BoxMesh",
                    "parent_class": "PrimitiveMesh",
                    "can_instantiate": True,
                    "is_abstract": False,
                    "properties": [
                        {"name": "size", "type": "Vector3", "hint": 0, "usage": 4},
                    ],
                    "property_count": 1,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage", {"op": "get_info", "params": {"type": "BoxMesh"}}
        )
        await task

        assert result.data["type"] == "BoxMesh"
        assert result.data["can_instantiate"] is True
        assert result.data["is_abstract"] is False
        assert any(p["name"] == "size" for p in result.data["properties"])

    async def test_abstract_type_returns_concrete_subclasses(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"] == {"type": "Shape3D"}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "type": "Shape3D",
                    "parent_class": "Resource",
                    "can_instantiate": False,
                    "is_abstract": True,
                    "properties": [],
                    "property_count": 0,
                    "concrete_subclasses": [
                        "BoxShape3D",
                        "CapsuleShape3D",
                        "CylinderShape3D",
                        "SphereShape3D",
                    ],
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage", {"op": "get_info", "params": {"type": "Shape3D"}}
        )
        await task

        assert result.data["is_abstract"] is True
        assert "BoxShape3D" in result.data["concrete_subclasses"]


# ---------------------------------------------------------------------------
# api_manage get_class
# ---------------------------------------------------------------------------


class TestApiGetClassTool:
    async def test_returns_class_metadata(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_class_info"
            assert cmd["params"] == {
                "class_name": "CharacterBody3D",
                "include_inherited": False,
                "include_inheritors": False,
                "offset": 0,
                "limit": 100,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "class_name": "CharacterBody3D",
                    "engine_version": "4.6.3.stable",
                    "parent_class": "PhysicsBody3D",
                    "inheritance_chain": ["CharacterBody3D", "PhysicsBody3D", "Node"],
                    "can_instantiate": True,
                    "is_abstract": False,
                    "inheritors": [],
                    "concrete_inheritors": [],
                    "properties": [
                        {
                            "name": "motion_mode",
                            "type": "int",
                            "class_name": "",
                            "hint": 2,
                            "hint_string": "Grounded,Floating",
                            "usage": 6,
                            "default": 0,
                        }
                    ],
                    "property_count": 1,
                    "methods": [],
                    "method_count": 0,
                    "signals": [],
                    "signal_count": 0,
                    "enums": [],
                    "enum_count": 0,
                    "constants": [],
                    "constant_count": 0,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "api_manage", {"op": "get_class", "params": {"class_name": "CharacterBody3D"}}
        )
        await task

        assert result.data["class_name"] == "CharacterBody3D"
        assert result.data["properties"][0]["hint_string"] == "Grounded,Floating"

    async def test_forwards_options(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_class_info"
            assert cmd["params"] == {
                "class_name": "Control",
                "sections": ["properties"],
                "include_inherited": True,
                "include_inheritors": True,
                "offset": 10,
                "limit": 5,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "class_name": "Control",
                    "properties": [],
                    "property_count": 200,
                    "property_returned_count": 0,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "api_manage",
            {
                "op": "get_class",
                "params": {
                    "class_name": "Control",
                    "sections": ["properties"],
                    "include_inherited": True,
                    "include_inheritors": True,
                    "offset": 10,
                    "limit": 5,
                },
            },
        )
        await task

        assert result.data["class_name"] == "Control"

    async def test_invalid_section_returns_suggestions(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_class_info"
            await plugin.send_error(
                cmd["request_id"],
                "INVALID_PARAMS",
                "Unknown class-info section(s): method. Valid sections: properties, methods",
                {"suggestions": {"method": ["methods"]}},
            )

        task = asyncio.create_task(respond())
        with pytest.raises(Exception, match="INVALID_PARAMS.*method.*methods"):
            await client.call_tool(
                "api_manage",
                {"op": "get_class", "params": {"class_name": "Control", "sections": ["method"]}},
            )
        await task


# ---------------------------------------------------------------------------
# curve_set_points
# ---------------------------------------------------------------------------


class TestCurveSetPointsTool:
    async def test_set_points_on_node_curve(self, mcp_stack):
        client, plugin = mcp_stack
        points = [
            {"position": {"x": 0, "y": 0, "z": 0}},
            {"position": {"x": 5, "y": 0, "z": 0}},
        ]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "curve_set_points"
            assert cmd["params"]["path"] == "/Main/Path3D"
            assert cmd["params"]["property"] == "curve"
            assert len(cmd["params"]["points"]) == 2
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Path3D",
                    "property": "curve",
                    "curve_class": "Curve3D",
                    "point_count": 2,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage",
            {
                "op": "curve_set_points",
                "params": {"points": points, "path": "/Main/Path3D", "property": "curve"},
            },
        )
        await task

        assert result.data["curve_class"] == "Curve3D"
        assert result.data["point_count"] == 2


# ---------------------------------------------------------------------------
# gradient_texture_create / noise_texture_create
# ---------------------------------------------------------------------------


class TestTextureTools:
    async def test_gradient_texture_inline(self, mcp_stack):
        client, plugin = mcp_stack
        stops = [
            {"offset": 0.0, "color": {"r": 1, "g": 0, "b": 0, "a": 1}},
            {"offset": 1.0, "color": {"r": 0, "g": 0, "b": 1, "a": 1}},
        ]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "gradient_texture_create"
            assert cmd["params"]["fill"] == "linear"
            assert len(cmd["params"]["stops"]) == 2
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Line",
                    "property": "texture",
                    "texture_class": "GradientTexture2D",
                    "gradient_class": "Gradient",
                    "stop_count": 2,
                    "fill": "linear",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage",
            {
                "op": "gradient_texture_create",
                "params": {
                    "stops": stops,
                    "path": "/Main/Line",
                    "property": "texture",
                },
            },
        )
        await task

        assert result.data["texture_class"] == "GradientTexture2D"
        assert result.data["stop_count"] == 2

    async def test_noise_texture_save(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "noise_texture_create"
            assert cmd["params"]["noise_type"] == "simplex"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "resource_path": "res://noise.tres",
                    "texture_class": "NoiseTexture2D",
                    "noise_class": "FastNoiseLite",
                    "noise_type": "simplex",
                    "overwritten": False,
                    "undoable": False,
                    "reason": "File creation is persistent; delete the file manually to revert",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage",
            {
                "op": "noise_texture_create",
                "params": {
                    "noise_type": "simplex",
                    "resource_path": "res://noise.tres",
                },
            },
        )
        await task

        assert result.data["texture_class"] == "NoiseTexture2D"
        assert result.data["undoable"] is False


# ---------------------------------------------------------------------------
# environment_create
# ---------------------------------------------------------------------------


class TestEnvironmentCreateTool:
    async def test_create_inline_with_preset(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "environment_create"
            assert cmd["params"]["path"] == "/Main/World"
            assert cmd["params"]["preset"] == "sunset"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/World",
                    "preset": "sunset",
                    "sky_created": True,
                    "sky_material_class": "ProceduralSkyMaterial",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage",
            {"op": "environment_create", "params": {"path": "/Main/World", "preset": "sunset"}},
        )
        await task

        assert result.data["preset"] == "sunset"
        assert result.data["sky_created"] is True


# ---------------------------------------------------------------------------
# physics_shape_autofit
# ---------------------------------------------------------------------------


class TestPhysicsShapeAutofitTool:
    async def test_autofit_3d_box(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "physics_shape_autofit"
            assert cmd["params"]["path"] == "/Main/Body/Collision"
            assert cmd["params"]["source_path"] == "/Main/Body/Mesh"
            assert cmd["params"]["shape_type"] == "box"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Body/Collision",
                    "source_path": "/Main/Body/Mesh",
                    "shape_type": "box",
                    "shape_class": "BoxShape3D",
                    "shape_created": True,
                    "size": {"x": 2.0, "y": 1.0, "z": 1.0},
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage",
            {
                "op": "physics_shape_autofit",
                "params": {
                    "path": "/Main/Body/Collision",
                    "source_path": "/Main/Body/Mesh",
                    "shape_type": "box",
                },
            },
        )
        await task

        assert result.data["shape_class"] == "BoxShape3D"
        assert result.data["shape_created"] is True
        assert result.data["size"]["x"] == 2.0

    async def test_ambiguous_visual_candidates_preserved_in_structured_error(self, mcp_stack):
        client, plugin = mcp_stack
        candidates = ["/Main/VisualA", "/Main/VisualB"]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "physics_shape_autofit"
            await plugin.send_error(
                cmd["request_id"],
                "INVALID_PARAMS",
                "Multiple visual candidates near /Main/Body/Collision",
                data={"candidates": candidates},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage",
            {
                "op": "physics_shape_autofit",
                "params": {"path": "/Main/Body/Collision"},
            },
            raise_on_error=False,
        )
        await task

        assert result.is_error
        assert result.structured_content["error"]["code"] == "INVALID_PARAMS"
        assert result.structured_content["error"]["data"]["candidates"] == candidates


# ---------------------------------------------------------------------------
# physics_shape_generate
# ---------------------------------------------------------------------------


class TestVisualShaderCreateGraphTool:
    async def test_dispatches_through_material_manage(self, mcp_stack):
        client, plugin = mcp_stack
        stages = [{"stage": "fragment", "nodes": [], "connections": []}]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "visual_shader_create_graph"
            assert cmd["params"] == {
                "resource_path": "res://graph.tres", "stages": stages,
                "shader_type": "spatial", "overwrite": False,
            }
            await plugin.send_response(cmd["request_id"], {
                "resource_path": "res://graph.tres", "undoable": False,
                "id_map": {"fragment": []}, "node_count": 0, "connection_count": 0,
            })

        task = asyncio.create_task(respond())
        result = await client.call_tool("material_manage", {
            "op": "visual_shader_create_graph",
            "params": {"resource_path": "res://graph.tres", "stages": stages},
        })
        await task
        assert result.data["resource_path"] == "res://graph.tres"
        assert result.data["undoable"] is False
        assert result.data["id_map"] == {"fragment": []}

    async def test_forwards_varyings(self, mcp_stack):
        client, plugin = mcp_stack
        stages = [{"stage": "fragment", "nodes": [], "connections": []}]
        varyings = [{"name": "glow", "mode": "frag_to_light", "type": "vector3"}]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "visual_shader_create_graph"
            assert cmd["params"]["varyings"] == varyings
            await plugin.send_response(cmd["request_id"], {
                "resource_path": "res://graph.tres", "undoable": False,
                "id_map": {"fragment": []}, "node_count": 0, "connection_count": 0,
                "varyings": ["glow"],
            })

        task = asyncio.create_task(respond())
        result = await client.call_tool("material_manage", {
            "op": "visual_shader_create_graph",
            "params": {
                "resource_path": "res://graph.tres",
                "stages": stages,
                "varyings": varyings,
            },
        })
        await task
        assert result.data["varyings"] == ["glow"]


class TestVisualShaderGetTool:
    async def test_dispatches_through_material_manage(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "visual_shader_get"
            assert cmd["params"] == {"path": "res://graph.tres"}
            await plugin.send_response(cmd["request_id"], {
                "path": "res://graph.tres",
                "shader_type": "spatial",
                "stages": [{
                    "stage": "fragment",
                    "nodes": [{"id": 2, "type": "VisualShaderNodeColorConstant",
                               "position": {"x": 0, "y": 0}, "params": {}}],
                    "connections": [],
                }],
                "node_count": 1,
                "connection_count": 0,
                "varyings": [{"name": "glow", "mode": "frag_to_light", "type": "vector3"}],
            })

        task = asyncio.create_task(respond())
        result = await client.call_tool("material_manage", {
            "op": "visual_shader_get",
            "params": {"path": "res://graph.tres"},
        })
        await task
        assert result.data["shader_type"] == "spatial"
        assert result.data["node_count"] == 1
        assert result.data["varyings"][0]["name"] == "glow"


class TestVisualShaderNodeCatalogTool:
    async def test_dispatches_through_material_manage(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "visual_shader_node_catalog"
            assert cmd["params"] == {"filter": "Float", "offset": 0, "limit": 10}
            await plugin.send_response(cmd["request_id"], {
                "nodes": [{"type": "VisualShaderNodeFloatConstant", "params": ["constant"]}],
                "count": 1, "total": 1, "offset": 0, "limit": 10, "aliases": {},
            })

        task = asyncio.create_task(respond())
        result = await client.call_tool("material_manage", {
            "op": "visual_shader_node_catalog",
            "params": {"filter": "Float", "limit": 10},
        })
        await task
        assert result.data["count"] == 1
        assert result.data["nodes"][0]["type"] == "VisualShaderNodeFloatConstant"


class TestVisualShaderEditTool:
    async def test_dispatches_through_material_manage(self, mcp_stack):
        client, plugin = mcp_stack
        operations = [
            {"op": "add_node", "stage": "fragment", "id": "extra",
             "type": "VisualShaderNodeFloatConstant", "params": {"constant": 0.5}},
        ]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "visual_shader_edit"
            assert cmd["params"] == {
                "resource_path": "res://graph.tres",
                "operations": operations,
            }
            await plugin.send_response(cmd["request_id"], {
                "resource_path": "res://graph.tres",
                "operations_applied": 1,
                "added": [{"id": "extra", "node_id": 2, "stage": "fragment"}],
                "node_count": 1,
                "connection_count": 0,
                "undoable": False,
            })

        task = asyncio.create_task(respond())
        result = await client.call_tool("material_manage", {
            "op": "visual_shader_edit",
            "params": {"resource_path": "res://graph.tres", "operations": operations},
        })
        await task
        assert result.data["operations_applied"] == 1
        assert result.data["added"][0]["node_id"] == 2


class TestPhysicsShapeGenerateTool:
    async def test_generate_refresh_forwards_opt_in(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "physics_shape_generate"
            assert cmd["params"] == {
                "paths": ["/Main/Sphere"], "shape_type": "auto",
                "overwrite": True, "body_type": "static",
            }
            await plugin.send_response(cmd["request_id"], {
                "created": [{
                    "mesh_path": "/Main/Sphere", "shape_type": "sphere",
                    "operation": "refresh",
                }],
                "undoable": True,
            })

        task = asyncio.create_task(respond())
        result = await client.call_tool("resource_manage", {
            "op": "physics_shape_generate",
            "params": {"paths": ["/Main/Sphere"], "shape_type": "auto", "overwrite": True},
        })
        await task
        assert result.data["created"] == [{
            "mesh_path": "/Main/Sphere", "shape_type": "sphere", "operation": "refresh",
        }]
        assert result.data["undoable"] is True

    async def test_generate_auto_forwards_and_returns_resolved_shape(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "physics_shape_generate"
            assert cmd["params"] == {
                "paths": ["/Main/Sphere"], "shape_type": "auto", "body_type": "static",
            }
            await plugin.send_response(cmd["request_id"], {
                "created": [{"mesh_path": "/Main/Sphere", "shape_type": "sphere"}],
                "undoable": True,
            })

        task = asyncio.create_task(respond())
        result = await client.call_tool("resource_manage", {
            "op": "physics_shape_generate",
            "params": {"paths": ["/Main/Sphere"], "shape_type": "auto"},
        })
        await task
        assert result.data["created"] == [{"mesh_path": "/Main/Sphere", "shape_type": "sphere"}]
        assert result.data["undoable"] is True

    async def test_generate_dispatches_through_resource_manage(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "physics_shape_generate"
            assert cmd["params"] == {
                "paths": ["/Main/Body", "/Main/Wing"],
                "shape_type": "box",
                "body_type": "static",
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "created": [
                        {
                            "mesh_path": "/Main/Body",
                            "body_path": "/Main/BodyCollider",
                            "shape_path": "/Main/BodyCollider/CollisionShape3D",
                            "shape_type": "box",
                            "body_type": "static",
                        }
                    ],
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage",
            {
                "op": "physics_shape_generate",
                "params": {"paths": ["/Main/Body", "/Main/Wing"]},
            },
        )
        await task

        assert result.data["created"][0]["body_path"] == "/Main/BodyCollider"
        assert result.data["undoable"] is True

    async def test_generate_threads_new_options(self, mcp_stack):
        """convex + rigid + reparent_mesh reach the plugin command unchanged."""
        client, plugin = mcp_stack

        async def respond():
            """Assert the plugin command carries every new option verbatim."""
            cmd = await plugin.recv_command()
            assert cmd["command"] == "physics_shape_generate"
            assert cmd["params"] == {
                "paths": ["/Main/Body"],
                "shape_type": "convex",
                "body_type": "rigid",
                "reparent_mesh": True,
            }
            await plugin.send_response(
                cmd["request_id"], {"created": [], "undoable": True}
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "resource_manage",
            {
                "op": "physics_shape_generate",
                "params": {
                    "paths": ["/Main/Body"],
                    "shape_type": "convex",
                    "body_type": "rigid",
                    "reparent_mesh": True,
                },
            },
        )
        await task
        assert result.data["undoable"] is True


# ---------------------------------------------------------------------------
# navigation_manage
# ---------------------------------------------------------------------------


class TestNavigationManageTool:
    async def test_bake_dispatches_deferred_command(self, mcp_stack):
        """bake forwards the region path and force_sync and reports the settled shape."""
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "navigation_bake"
            assert cmd["params"] == {"path": "/Main/NavRegion3D", "force_sync": True}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/NavRegion3D",
                    "mesh_class": "NavigationMesh",
                    "polygon_count": 2,
                    "vertex_count": 4,
                    "force_sync": True,
                    "bake_settle": "settled",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "navigation_manage",
            {"op": "bake", "params": {"path": "/Main/NavRegion3D"}},
        )
        await task
        assert result.data["polygon_count"] == 2
        assert result.data["bake_settle"] == "settled"
        assert result.data["undoable"] is True

    async def test_path_get_dispatches(self, mcp_stack):
        """path_get forwards the explicit region/map and force_sync params."""
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "navigation_path_get"
            assert cmd["params"] == {
                "from_point": {"x": -8.0, "y": 0.5, "z": -8.0},
                "to_point": {"x": 8.0, "y": 0.5, "z": 8.0},
                "dimension": "3d",
                "optimize": True,
                "navigation_layers": 1,
                "force_sync": False,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "dimension": "3d",
                    "from_point": {"x": -8.0, "y": 0.5, "z": -8.0},
                    "to_point": {"x": 8.0, "y": 0.5, "z": 8.0},
                    "optimize": True,
                    "navigation_layers": 1,
                    "force_sync": False,
                    "region_path": "",
                    "map_source": "world",
                    "point_count": 2,
                    "points": [
                        {"x": -8.0, "y": 0.5, "z": -8.0},
                        {"x": 8.0, "y": 0.5, "z": 8.0},
                    ],
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "navigation_manage",
            {
                "op": "path_get",
                "params": {
                    "from_point": {"x": -8.0, "y": 0.5, "z": -8.0},
                    "to_point": {"x": 8.0, "y": 0.5, "z": 8.0},
                },
            },
        )
        await task
        assert result.data["point_count"] == 2
        assert len(result.data["points"]) == 2
        assert result.data["map_source"] == "world"


# ---------------------------------------------------------------------------
# filesystem_read_text
# ---------------------------------------------------------------------------


class TestFilesystemReadTextTool:
    async def test_read_text(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "read_file"
            assert cmd["params"]["path"] == "res://project.godot"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://project.godot",
                    "content": "[gd_scene]\n",
                    "size": 11,
                    "line_count": 2,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "filesystem_manage", {"op": "read_text", "params": {"path": "res://project.godot"}}
        )
        await task

        assert result.data["content"] == "[gd_scene]\n"
        assert result.data["size"] == 11


# ---------------------------------------------------------------------------
# filesystem_write_text
# ---------------------------------------------------------------------------


class TestFilesystemWriteTextTool:
    async def test_write_text(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "write_file"
            assert cmd["params"]["path"] == "res://data/config.json"
            assert "key" in cmd["params"]["content"]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://data/config.json",
                    "size": 14,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "filesystem_manage",
            {
                "op": "write_text",
                "params": {"path": "res://data/config.json", "content": '{"key": "val"}'},
            },
        )
        await task

        assert result.data["path"] == "res://data/config.json"
        assert result.data["undoable"] is False


# ---------------------------------------------------------------------------
# import_reimport
# ---------------------------------------------------------------------------


class TestFilesystemReorganizeTools:
    """#907: move / rename / remove ride the filesystem_manage rollup."""

    async def test_move(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "move_file"
            assert cmd["params"] == {
                "path": "res://old/player.gd",
                "new_path": "res://actors/player.gd",
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://old/player.gd",
                    "new_path": "res://actors/player.gd",
                    "kind": "file",
                    "moved_count": 1,
                    "dependencies_updated": ["res://main.tscn"],
                    "script_references_unfixed": [],
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "filesystem_manage",
            {
                "op": "move",
                "params": {"path": "res://old/player.gd", "new_path": "res://actors/player.gd"},
            },
        )
        await task

        assert result.data["new_path"] == "res://actors/player.gd"
        assert result.data["dependencies_updated"] == ["res://main.tscn"]
        assert result.data["undoable"] is False

    async def test_rename(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "rename_file"
            assert cmd["params"] == {"path": "res://old/player.gd", "new_name": "hero.gd"}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://old/player.gd",
                    "new_path": "res://old/hero.gd",
                    "kind": "file",
                    "moved_count": 1,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "filesystem_manage",
            {"op": "rename", "params": {"path": "res://old/player.gd", "new_name": "hero.gd"}},
        )
        await task

        assert result.data["new_path"] == "res://old/hero.gd"

    async def test_remove_passes_flags_through(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "remove_file"
            assert cmd["params"] == {"path": "res://scratch.gd", "force": True, "permanent": True}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://scratch.gd",
                    "kind": "file",
                    "removed": ["res://scratch.gd"],
                    "removed_count": 1,
                    "trashed": False,
                    "referenced_by": [
                        {"path": "res://main.tscn", "references": ["res://scratch.gd"]}
                    ],
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "filesystem_manage",
            {
                "op": "remove",
                "params": {"path": "res://scratch.gd", "force": True, "permanent": True},
            },
        )
        await task

        assert result.data["removed"] == ["res://scratch.gd"]
        assert result.data["trashed"] is False
        assert result.data["referenced_by"][0]["path"] == "res://main.tscn"


# ---------------------------------------------------------------------------
# import_reimport
# ---------------------------------------------------------------------------


class TestImportReimportTool:
    async def test_reimport(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "reimport"
            assert cmd["params"]["paths"] == ["res://icon.png", "res://logo.png"]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "reimported": ["res://icon.png", "res://logo.png"],
                    "not_found": [],
                    "reimported_count": 2,
                    "not_found_count": 0,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "filesystem_manage",
            {"op": "reimport", "params": {"paths": ["res://icon.png", "res://logo.png"]}},
        )
        await task

        assert result.data["reimported_count"] == 2
        assert result.data["not_found_count"] == 0

    async def test_reimport_passes_through_non_imported_split(self, mcp_stack):
        """#778: the imported/non-imported split survives the round trip."""
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "reimport"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "reimported": ["res://icon.png"],
                    "skipped_non_imported": ["res://player.gd"],
                    "not_found": [],
                    "reimported_count": 1,
                    "skipped_non_imported_count": 1,
                    "not_found_count": 0,
                    "skipped_non_imported_hint": "1 path(s) are not imported resources.",
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "filesystem_manage",
            {"op": "reimport", "params": {"paths": ["res://icon.png", "res://player.gd"]}},
        )
        await task

        assert result.data["reimported"] == ["res://icon.png"]
        assert result.data["skipped_non_imported"] == ["res://player.gd"]
        assert result.data["skipped_non_imported_count"] == 1
        assert "not imported resources" in result.data["skipped_non_imported_hint"]


# ---------------------------------------------------------------------------
# signal_list / signal_connect / signal_disconnect
# ---------------------------------------------------------------------------


class TestSignalListTool:
    async def test_list_signals(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "list_signals"
            assert cmd["params"]["path"] == "/Main/Button"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Button",
                    "signals": [{"name": "pressed", "args": []}],
                    "signal_count": 1,
                    "connections": [],
                    "connection_count": 0,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "signal_manage", {"op": "list", "params": {"path": "/Main/Button"}}
        )
        await task

        assert result.data["signal_count"] == 1
        assert result.data["signals"][0]["name"] == "pressed"


class TestSignalConnectTool:
    async def test_connect_signal(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "connect_signal"
            assert cmd["params"]["signal"] == "pressed"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "/Main/Button",
                    "signal": "pressed",
                    "target": "/Main/Player",
                    "method": "_on_pressed",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "signal_manage",
            {
                "op": "connect",
                "params": {
                    "path": "/Main/Button",
                    "signal": "pressed",
                    "target": "/Main/Player",
                    "method": "_on_pressed",
                },
            },
        )
        await task

        assert result.data["undoable"] is True


class TestSignalDisconnectTool:
    async def test_disconnect_signal(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "disconnect_signal"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "/Main/Button",
                    "signal": "pressed",
                    "target": "/Main/Player",
                    "method": "_on_pressed",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "signal_manage",
            {
                "op": "disconnect",
                "params": {
                    "path": "/Main/Button",
                    "signal": "pressed",
                    "target": "/Main/Player",
                    "method": "_on_pressed",
                },
            },
        )
        await task

        assert result.data["undoable"] is True


# ---------------------------------------------------------------------------
# autoload_list / autoload_add / autoload_remove
# ---------------------------------------------------------------------------


class TestAutoloadListTool:
    async def test_list_autoloads(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "list_autoloads"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "autoloads": [
                        {
                            "name": "GameManager",
                            "path": "res://autoloads/game_manager.gd",
                            "singleton": True,
                        },
                    ],
                    "count": 1,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("autoload_manage", {"op": "list", "params": {}})
        await task

        assert result.data["count"] == 1
        assert result.data["autoloads"][0]["name"] == "GameManager"


class TestAutoloadAddTool:
    async def test_add_autoload(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "add_autoload"
            assert cmd["params"]["name"] == "AudioBus"
            assert cmd["params"]["path"] == "res://audio_bus.gd"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "name": "AudioBus",
                    "path": "res://audio_bus.gd",
                    "singleton": True,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "autoload_manage",
            {"op": "add", "params": {"name": "AudioBus", "path": "res://audio_bus.gd"}},
        )
        await task

        assert result.data["name"] == "AudioBus"


class TestAutoloadRemoveTool:
    async def test_remove_autoload(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "remove_autoload"
            assert cmd["params"]["name"] == "AudioBus"
            await plugin.send_response(
                cmd["request_id"],
                {"name": "AudioBus", "removed": True, "undoable": False},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "autoload_manage", {"op": "remove", "params": {"name": "AudioBus"}}
        )
        await task

        assert result.data["removed"] is True


# ---------------------------------------------------------------------------
# input_map_list / input_map_add_action / input_map_remove_action / input_map_bind_event
# ---------------------------------------------------------------------------


class TestInputMapListTool:
    async def test_list_actions(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "list_actions"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "actions": [
                        {"name": "jump", "events": [], "event_count": 0, "is_builtin": False},
                    ],
                    "count": 1,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("input_map_manage", {"op": "list", "params": {}})
        await task

        assert result.data["count"] == 1
        assert result.data["actions"][0]["name"] == "jump"


class TestInputMapAddActionTool:
    async def test_add_action(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "add_action"
            assert cmd["params"]["action"] == "attack"
            await plugin.send_response(
                cmd["request_id"],
                {"action": "attack", "deadzone": 0.5, "undoable": False},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "input_map_manage", {"op": "add_action", "params": {"action": "attack"}}
        )
        await task

        assert result.data["action"] == "attack"


class TestInputMapEnsureActionTool:
    async def test_ensure_action(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "ensure_action"
            assert cmd["params"] == {"action": "attack", "deadzone": 0.5}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "action": "attack",
                    "deadzone": 0.5,
                    "already_exists": True,
                    "persisted": True,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "input_map_manage", {"op": "ensure_action", "params": {"action": "attack"}}
        )
        await task

        assert result.data["persisted"] is True

    async def test_ensure_action_creates_missing_action(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "ensure_action"
            assert cmd["params"] == {"action": "dash", "deadzone": 0.25}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "action": "dash",
                    "deadzone": 0.25,
                    "created": True,
                    "already_exists": False,
                    "loaded_in_input_map": True,
                    "persisted": True,
                    "undoable": False,
                    "reason": "Input actions are saved to project.godot",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "input_map_manage",
            {"op": "ensure_action", "params": {"action": "dash", "deadzone": 0.25}},
        )
        await task

        assert result.data["created"] is True
        assert result.data["already_exists"] is False
        assert result.data["persisted"] is True


class TestInputMapRemoveActionTool:
    async def test_remove_action(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "remove_action"
            assert cmd["params"]["action"] == "attack"
            await plugin.send_response(
                cmd["request_id"],
                {"action": "attack", "removed": True, "undoable": False},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "input_map_manage", {"op": "remove_action", "params": {"action": "attack"}}
        )
        await task

        assert result.data["removed"] is True


class TestInputMapBindEventTool:
    async def test_bind_key_event(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "bind_event"
            assert cmd["params"]["action"] == "jump"
            assert cmd["params"]["event_type"] == "key"
            assert cmd["params"]["keycode"] == "Space"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "action": "jump",
                    "event": {"type": "key", "keycode": "Space"},
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "input_map_manage",
            {
                "op": "bind_event",
                "params": {"action": "jump", "event_type": "key", "keycode": "Space"},
            },
        )
        await task

        assert result.data["event"]["type"] == "key"
        assert result.data["event"]["keycode"] == "Space"

    async def test_bind_key_event_with_modifiers(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["ctrl"] is True
            assert cmd["params"]["alt"] is True
            assert cmd["params"]["shift"] is True
            assert cmd["params"]["meta"] is True
            await plugin.send_response(
                cmd["request_id"],
                {
                    "action": "save",
                    "event": {"type": "key", "keycode": "S", "ctrl": True},
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "input_map_manage",
            {
                "op": "bind_event",
                "params": {
                    "action": "save",
                    "event_type": "key",
                    "keycode": "S",
                    "ctrl": True,
                    "alt": True,
                    "shift": True,
                    "meta": True,
                },
            },
        )
        await task

        assert result.data["event"]["type"] == "key"

    async def test_bind_mouse_button_event(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["event_type"] == "mouse_button"
            assert cmd["params"]["button"] == 1
            await plugin.send_response(
                cmd["request_id"],
                {
                    "action": "shoot",
                    "event": {"type": "mouse_button", "button": 1},
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "input_map_manage",
            {
                "op": "bind_event",
                "params": {"action": "shoot", "event_type": "mouse_button", "button": 1},
            },
        )
        await task

        assert result.data["event"]["type"] == "mouse_button"
        assert result.data["event"]["button"] == 1


class TestInputMapEnsureBindingTool:
    async def test_ensure_binding(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "ensure_binding"
            assert cmd["params"]["action"] == "shoot"
            assert cmd["params"]["event_type"] == "mouse_button"
            assert cmd["params"]["button"] == 1
            await plugin.send_response(
                cmd["request_id"],
                {
                    "action": "shoot",
                    "event": {"type": "mouse_button", "button": 1},
                    "already_bound": True,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "input_map_manage",
            {
                "op": "ensure_binding",
                "params": {"action": "shoot", "event_type": "mouse_button", "button": 1},
            },
        )
        await task

        assert result.data["already_bound"] is True


# ---------------------------------------------------------------------------
# input_map_list (include_builtin)
# ---------------------------------------------------------------------------


class TestInputMapListBuiltinFilter:
    async def test_list_with_include_builtin(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "list_actions"
            assert cmd["params"]["include_builtin"] is True
            await plugin.send_response(
                cmd["request_id"],
                {
                    "actions": [
                        {"name": "ui_accept", "events": [], "event_count": 0, "is_builtin": True},
                    ],
                    "count": 1,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "input_map_manage", {"op": "list", "params": {"include_builtin": True}}
        )
        await task

        assert result.data["count"] == 1
        assert result.data["actions"][0]["is_builtin"] is True


# ---------------------------------------------------------------------------
# Readiness gating
# ---------------------------------------------------------------------------


class TestReadinessGating:
    @pytest.fixture(autouse=True)
    def _no_importing_hold(self, monkeypatch):
        """Zero out the #651 stage-2 bounded importing hold by default.

        The rejection tests here answer exactly ONE gate probe with a
        blocking state; with the production ~8s cap the gate would keep
        re-probing (unanswered probes = 2s timeouts each) and leave stray
        ``get_editor_state`` commands in the mock plugin's queue for later
        responders to trip over. Hold semantics are unit-tested with a
        fake clock in test_readiness.py; the end-to-end held-write test
        below re-enables a miniature real hold explicitly."""
        from godot_ai.handlers import _readiness as readiness_gate

        monkeypatch.setattr(readiness_gate, "_IMPORTING_HOLD_CAP_SECONDS", 0.0)

    async def _set_readiness(self, plugin, readiness: str) -> None:
        """Send a readiness_changed event and wait for it to be processed."""
        await plugin.send_event("readiness_changed", {"readiness": readiness})
        await asyncio.sleep(0.05)

    async def _answer_state_probe(self, plugin, readiness: str) -> None:
        """Respond to one gate `get_editor_state` probe with the given
        readiness. Rejection tests echo the blocking state the cache holds
        (so the gate raises instead of waiting out the 2s probe timeout);
        the held-write test answers successive probes with different states
        to walk the gate through an import window."""
        cmd = await plugin.recv_command()
        assert cmd["command"] == "get_editor_state"
        await plugin.send_response(
            cmd["request_id"],
            {
                "godot_version": "4.4.1",
                "project_name": "Test",
                "current_scene": "",
                "is_playing": readiness == "playing",
                "readiness": readiness,
            },
        )

    async def test_write_tool_rejected_when_importing(self, mcp_stack):
        client, plugin = mcp_stack
        await self._set_readiness(plugin, "importing")

        probe_task = asyncio.create_task(self._answer_state_probe(plugin, "importing"))
        result = await client.call_tool(
            "node_create",
            {"type": "Node3D", "name": "Blocked"},
            raise_on_error=False,
        )
        await probe_task

        assert result.is_error
        assert "EDITOR_NOT_READY" in str(result.content)
        assert result.structured_content["error"]["data"]["next_call"] == {
            "tool": "editor_state",
            "arguments": {"session_id": plugin.session_id},
            "reason": "Recheck live editor readiness before deciding how to recover.",
        }
        with pytest.raises(TimeoutError):
            await plugin.recv_command(timeout=0.1)

    async def test_write_tool_held_through_import_window_then_proceeds(
        self, mcp_stack, monkeypatch
    ):
        """#651 stage 2 end-to-end: a write colliding with an import window
        is held at the gate, re-probed, and proceeds on its own once the
        editor leaves ``importing`` — the caller never sees an error. Uses
        a miniature real hold (tiny cap/interval) rather than the
        fake-clock unit path, so the sleep→re-probe→dispatch sequence runs
        through the actual server stack."""
        from godot_ai.handlers import _readiness as readiness_gate

        monkeypatch.setattr(readiness_gate, "_IMPORTING_HOLD_CAP_SECONDS", 2.0)
        monkeypatch.setattr(readiness_gate, "_IMPORTING_HOLD_PROBE_INTERVAL_SECONDS", 0.02)

        client, plugin = mcp_stack
        await self._set_readiness(plugin, "importing")

        async def respond():
            # Initial gate probe confirms the import is really in flight...
            await self._answer_state_probe(plugin, "importing")
            # ...the first hold re-probe sees it cleared...
            await self._answer_state_probe(plugin, "ready")
            # ...and the held write dispatches without the caller retrying.
            cmd = await plugin.recv_command()
            assert cmd["command"] == "create_node"
            await plugin.send_response(
                cmd["request_id"],
                {"path": "/Main/Held", "type": "Node3D"},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("node_create", {"type": "Node3D", "name": "Held"})
        await task

        assert not result.is_error
        assert result.data["path"] == "/Main/Held"

    async def test_write_tool_rejected_when_playing(self, mcp_stack):
        client, plugin = mcp_stack
        await self._set_readiness(plugin, "playing")

        probe_task = asyncio.create_task(self._answer_state_probe(plugin, "playing"))
        result = await client.call_tool("scene_save", {}, raise_on_error=False)
        await probe_task

        assert result.is_error
        assert "EDITOR_NOT_READY" in str(result.content)

    async def test_read_tool_allowed_when_importing(self, mcp_stack):
        client, plugin = mcp_stack
        await self._set_readiness(plugin, "importing")

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_editor_state"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "godot_version": "4.4.1",
                    "project_name": "Test",
                    "current_scene": "",
                    "is_playing": False,
                    "readiness": "importing",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("editor_state", {})
        await task

        assert not result.is_error

    async def test_write_tool_works_after_readiness_restored(self, mcp_stack):
        client, plugin = mcp_stack
        # First set importing to block writes
        await self._set_readiness(plugin, "importing")

        probe_task = asyncio.create_task(self._answer_state_probe(plugin, "importing"))
        result = await client.call_tool(
            "node_create",
            {"type": "Node3D", "name": "Blocked"},
            raise_on_error=False,
        )
        await probe_task
        assert result.is_error

        # Restore readiness
        await self._set_readiness(plugin, "ready")

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "create_node"
            await plugin.send_response(
                cmd["request_id"],
                {"path": "/Main/Unblocked", "type": "Node3D"},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("node_create", {"type": "Node3D", "name": "Unblocked"})
        await task

        assert not result.is_error
        assert result.data["path"] == "/Main/Unblocked"


# ---------------------------------------------------------------------------
# logs_clear
# ---------------------------------------------------------------------------


class TestLogsClearTool:
    async def test_clears_log_buffer(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "clear_logs"
            await plugin.send_response(cmd["request_id"], {"cleared_count": 12})

        task = asyncio.create_task(respond())
        result = await client.call_tool("editor_manage", {"op": "logs_clear", "params": {}})
        await task

        assert not result.is_error
        assert result.data["cleared_count"] == 12

    async def test_clear_debugger_errors_opt_in_forwards(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "clear_logs"
            assert cmd["params"]["clear_debugger_errors"] is True
            await plugin.send_response(
                cmd["request_id"], {"cleared_count": 3, "debugger_errors_cleared": 2}
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "editor_manage",
            {"op": "logs_clear", "params": {"clear_debugger_errors": True}},
        )
        await task

        assert not result.is_error
        assert result.data["debugger_errors_cleared"] == 2


# ---------------------------------------------------------------------------
# project_run / project_stop
# ---------------------------------------------------------------------------


class TestProjectRunTool:
    async def test_run_main_scene(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "run_project"
            assert cmd["params"]["mode"] == "main"
            await plugin.send_response(
                cmd["request_id"],
                {"mode": "main", "scene": "", "undoable": False},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("project_run", {})
        await task

        assert not result.is_error
        assert result.data["mode"] == "main"

    async def test_run_current_scene(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["mode"] == "current"
            await plugin.send_response(
                cmd["request_id"],
                {"mode": "current", "scene": "", "undoable": False},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("project_run", {"mode": "current"})
        await task

        assert not result.is_error
        assert result.data["mode"] == "current"

    async def test_run_custom_scene(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["mode"] == "custom"
            assert cmd["params"]["scene"] == "res://levels/level1.tscn"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "mode": "custom",
                    "scene": "res://levels/level1.tscn",
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "project_run",
            {"mode": "custom", "scene": "res://levels/level1.tscn"},
        )
        await task

        assert not result.is_error
        assert result.data["scene"] == "res://levels/level1.tscn"

    async def test_run_autosave_false_forwarded_to_plugin(self, mcp_stack):
        # Issue #81: autosave=False must reach the plugin so it can suppress
        # Godot's save-before-running and leave the .tscn on disk untouched.
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["autosave"] is False
            await plugin.send_response(
                cmd["request_id"],
                {
                    "mode": "current",
                    "scene": "",
                    "autosave": False,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("project_run", {"mode": "current", "autosave": False})
        await task

        assert not result.is_error
        assert result.data["autosave"] is False


class TestProjectStopTool:
    async def test_stop_running_project(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "stop_project"
            await plugin.send_response(
                cmd["request_id"],
                {"stopped": True, "undoable": False},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("project_manage", {"op": "stop", "params": {}})
        await task

        assert not result.is_error
        assert result.data["stopped"] is True

    async def test_stop_with_omitted_params(self, mcp_stack):
        """Bare ``project_manage(op="stop")`` — the most common shape.

        Telemetry shows 87 unique installs/24h hit INVALID_PARAMS on this op.
        The dispatch layer must accept a missing ``params`` field and forward
        an empty call to the plugin without error.
        """
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "stop_project"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "stopped": True,
                    "was_running": False,
                    "undoable": False,
                    "reason": "Project was not running; no action taken",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("project_manage", {"op": "stop"})
        await task

        assert not result.is_error
        assert result.data["stopped"] is True
        assert result.data["was_running"] is False

    async def test_stop_with_stringified_params(self, mcp_stack):
        """Some MCP clients stringify ``params`` — middleware must JSON-decode."""
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "stop_project"
            await plugin.send_response(
                cmd["request_id"],
                {"stopped": True, "was_running": True, "undoable": False},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("project_manage", {"op": "stop", "params": "{}"})
        await task

        assert not result.is_error

    async def test_stop_rejects_extra_keys_with_helpful_hint(self, mcp_stack):
        """Invented kwargs like ``force=True`` must surface the accepted set.

        Before this fix, the response was a bare ``TypeError`` text wrapped as
        INVALID_PARAMS — agents couldn't tell which key was wrong. Now the
        error names the unexpected key(s) and the accepted set (here, none).
        """
        client, _ = mcp_stack

        result = await client.call_tool(
            "project_manage",
            {"op": "stop", "params": {"force": True}},
            raise_on_error=False,
        )
        assert result.is_error
        text = str(result.content)
        assert "Unexpected param(s)" in text
        assert "'force'" in text
        assert "Accepted params for op 'stop'" in text

    async def test_stop_rejects_flat_invented_key_after_folding(self, mcp_stack):
        client, _ = mcp_stack

        result = await client.call_tool(
            "project_manage",
            {"op": "stop", "force": True},
            raise_on_error=False,
        )

        assert result.is_error
        text = str(result.content)
        assert "Unexpected param(s)" in text
        assert "'force'" in text
        assert "Accepted params for op 'stop'" in text
        assert "must be nested inside the 'params' object" not in text


# ---------------------------------------------------------------------------
# editor_screenshot
# ---------------------------------------------------------------------------


class TestEditorScreenshotTool:
    _ONE_PX_PNG_B64 = (
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4"
        "nGP4DwABAQEBYY2JxQAAAABJRU5ErkJggg=="
    )

    async def test_viewport_overlays_get(self, mcp_stack):
        client, plugin = mcp_stack
        state = {"show_grid": True, "show_gizmos": False, "global_grid_enabled": False}

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_viewport_overlays"
            assert cmd["params"] == {}
            await plugin.send_response(cmd["request_id"], state)

        task = asyncio.create_task(respond())
        result = await client.call_tool("editor_manage", {"op": "viewport_overlays_get"})
        await task
        assert result.data == state

    @pytest.mark.parametrize(
        "overrides,include_image",
        [
            ({"show_grid": False}, True),
            ({"show_gizmos": True}, False),
            ({"show_grid": True, "show_gizmos": False}, True),
        ],
    )
    async def test_viewport_overlay_capture(self, mcp_stack, overrides, include_image):
        client, plugin = mcp_stack
        applied = {"show_grid": False, "show_gizmos": False, "global_grid_enabled": True}
        applied.update(overrides)

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "take_screenshot"
            assert cmd["params"] == {"source": "viewport", "max_resolution": 640, **overrides}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "viewport",
                    "width": 1,
                    "height": 1,
                    "original_width": 1,
                    "original_height": 1,
                    "format": "png",
                    "image_base64": self._ONE_PX_PNG_B64,
                    "viewport_overlays": applied,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "editor_screenshot", {"include_image": include_image, **overrides}
        )
        await task
        assert not result.is_error
        assert [block.type for block in result.content] == (
            ["text", "image"] if include_image else ["text"]
        )
        assert json.loads(result.content[0].text)["viewport_overlays"] == applied

    @pytest.mark.parametrize("mode", [None, "normal", "unshaded"])
    async def test_screenshot_with_image(self, mcp_stack, mode):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "take_screenshot"
            if mode is None:
                assert "render_mode" not in cmd["params"]
            else:
                assert cmd["params"]["render_mode"] == mode
            assert "orthographic_view" not in cmd["params"]
            assert "show_grid" not in cmd["params"] and "show_gizmos" not in cmd["params"]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "viewport",
                    "width": 640,
                    "height": 480,
                    "original_width": 1920,
                    "original_height": 1080,
                    "format": "png",
                    "image_base64": self._ONE_PX_PNG_B64,
                    **({"render_mode": mode} if mode is not None else {}),
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("editor_screenshot", {"render_mode": mode} if mode else {})
        await task

        assert not result.is_error
        assert [block.type for block in result.content] == ["text", "image"]
        metadata = json.loads(result.content[0].text)
        if mode is None:
            assert "render_mode" not in metadata
        else:
            assert metadata["render_mode"] == mode

    @pytest.mark.parametrize("view", ["top", "custom"])
    async def test_orthographic_screenshot(self, mcp_stack, view):
        client, plugin = mcp_stack
        params = {
            "source": "viewport",
            "view_target": "/Level/A,/Level/B",
            "orthographic_view": view,
            "render_mode": "unshaded",
            "max_resolution": 320,
        }
        angles = {"elevation": -12.0, "azimuth": -45.0} if view == "custom" else {}
        applied_angles = {"elevation": -12.0, "azimuth": 315.0} if view == "custom" else {}
        include_image = view == "top"

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "take_screenshot"
            assert cmd["params"] == {**params, **angles}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "viewport",
                    "width": 320,
                    "height": 180,
                    "original_width": 1280,
                    "original_height": 720,
                    "format": "png",
                    "image_base64": self._ONE_PX_PNG_B64,
                    "view_target_count": 2,
                    "orthographic_view": view,
                    "orthographic_size": 12.5,
                    "render_mode": "unshaded",
                    **applied_angles,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "editor_screenshot", {**params, **angles, "include_image": include_image}
        )
        await task
        assert not result.is_error
        assert [block.type for block in result.content] == (
            ["text", "image"] if include_image else ["text"]
        )
        meta = json.loads(result.content[0].text)
        assert meta["orthographic_view"] == view
        assert meta["orthographic_size"] == 12.5
        assert meta["view_target_count"] == 2
        assert meta["render_mode"] == "unshaded"
        for key, value in applied_angles.items():
            assert meta[key] == value

    @pytest.mark.parametrize("coverage", [False, True])
    @pytest.mark.parametrize("oversized", [False, True])
    async def test_screenshot_wire_budget(self, mcp_stack, coverage, oversized):
        import base64

        from mcp.types import JSONRPCResponse

        from godot_ai.handlers.editor import SCREENSHOT_RESULT_MAX_BYTES

        client, plugin = mcp_stack
        count = 2 if coverage else 1
        png_budget = (SCREENSHOT_RESULT_MAX_BYTES - 64 * 1024) * 3 // 4
        payload = base64.b64encode(b"x" * (800_000 if oversized else png_budget // count)).decode()

        async def respond():
            cmd = await plugin.recv_command()
            image = {
                "source": "viewport",
                "width": 512,
                "height": 512,
                "original_width": 1024,
                "original_height": 1024,
                "format": "png",
                "image_base64": payload,
            }
            data = image
            if coverage:
                data = {
                    "source": "viewport",
                    "coverage": True,
                    "images": [
                        dict(image, label="establishing", elevation=25, azimuth=20, fov=50),
                        dict(image, label="top", elevation=90, azimuth=0, fov=50),
                    ],
                }
            await plugin.send_response(cmd["request_id"], data)

        task = asyncio.create_task(respond())
        result = await client.call_tool_mcp("editor_screenshot", {"coverage": coverage})
        await task
        wire = JSONRPCResponse(
            jsonrpc="2.0", id="request-123", result=result.model_dump(by_alias=True)
        ).model_dump_json(by_alias=True)
        assert len(wire.encode()) < 1024 * 1024
        assert result.is_error is oversized
        if oversized:
            assert "lower max_resolution" in result.content[0].text
        else:
            images = [block for block in result.content if block.type == "image"]
            assert len(images) == count
            assert all(block.data == payload for block in images)

    async def test_screenshot_metadata_only(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "viewport",
                    "width": 640,
                    "height": 480,
                    "original_width": 1920,
                    "original_height": 1080,
                    "format": "png",
                    "image_base64": self._ONE_PX_PNG_B64,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("editor_screenshot", {"include_image": False})
        await task

        assert not result.is_error
        assert result.data["source"] == "viewport"
        assert result.data["width"] == 640

    async def test_screenshot_custom_source(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["source"] == "game"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "game",
                    "width": 640,
                    "height": 480,
                    "original_width": 1920,
                    "original_height": 1080,
                    "format": "png",
                    "image_base64": self._ONE_PX_PNG_B64,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "editor_screenshot",
            {"source": "game", "include_image": False},
        )
        await task

        assert result.data["source"] == "game"

    async def test_screenshot_with_view_target(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["view_target"] == "/Main/MyCube"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "viewport",
                    "width": 640,
                    "height": 480,
                    "original_width": 1920,
                    "original_height": 1080,
                    "format": "png",
                    "image_base64": self._ONE_PX_PNG_B64,
                    "view_target": "/Main/MyCube",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "editor_screenshot",
            {"view_target": "/Main/MyCube", "include_image": False},
        )
        await task

        assert not result.is_error
        assert result.data["view_target"] == "/Main/MyCube"

    @pytest.mark.parametrize("include_image", [True, False])
    async def test_screenshot_with_2d_target(self, mcp_stack, include_image):
        client, plugin = mcp_stack
        params = {"source": "viewport_2d", "view_target": "HUD/HealthBar", "max_resolution": 320}

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "take_screenshot"
            assert cmd["params"] == params
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "viewport_2d",
                    "width": 320,
                    "height": 180,
                    "original_width": 1280,
                    "original_height": 720,
                    "format": "png",
                    "image_base64": self._ONE_PX_PNG_B64,
                    "view_target": "/Main/HUD/HealthBar",
                    "view_target_count": 1,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "editor_screenshot", {**params, "include_image": include_image}
        )
        await task

        assert not result.is_error
        assert [block.type for block in result.content] == (
            ["text", "image"] if include_image else ["text"]
        )
        metadata = json.loads(result.content[0].text)
        assert metadata["source"] == "viewport_2d"
        assert metadata["view_target"] == "/Main/HUD/HealthBar"
        assert metadata["view_target_count"] == 1
        assert (metadata["width"], metadata["height"]) == (320, 180)
        assert (metadata["original_width"], metadata["original_height"]) == (1280, 720)

    async def test_screenshot_with_multi_view_target(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["view_target"] == "/Main/A,/Main/B"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "viewport",
                    "width": 640,
                    "height": 480,
                    "original_width": 1920,
                    "original_height": 1080,
                    "format": "png",
                    "image_base64": self._ONE_PX_PNG_B64,
                    "view_target": "/Main/A,/Main/B",
                    "view_target_count": 2,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "editor_screenshot",
            {"view_target": "/Main/A,/Main/B", "include_image": False},
        )
        await task

        assert not result.is_error
        assert result.data["view_target"] == "/Main/A,/Main/B"
        assert result.data["view_target_count"] == 2

    async def test_screenshot_coverage_round_trip(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"].get("coverage") is True
            assert cmd["params"]["view_target"] == "/Main/X"
            images = []
            for preset in [
                {
                    "label": "establishing",
                    "elevation": 25.0,
                    "azimuth": 20.0,
                    "fov": 50.0,
                    "ortho": False,
                },
                {"label": "top", "elevation": 90.0, "azimuth": 0.0, "fov": 0.0, "ortho": True},
            ]:
                images.append(
                    {
                        "source": "viewport",
                        "width": 1,
                        "height": 1,
                        "original_width": 100,
                        "original_height": 100,
                        "format": "png",
                        "image_base64": self._ONE_PX_PNG_B64,
                        **preset,
                    }
                )
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "viewport",
                    "view_target": "/Main/X",
                    "view_target_count": 1,
                    "coverage": True,
                    "images": images,
                    "aabb_center": [1.0, 0.5, 0.0],
                    "aabb_size": [3.0, 2.0, 2.0],
                    "aabb_longest_ground_axis": "x",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "editor_screenshot",
            {"view_target": "/Main/X", "coverage": True},
        )
        await task

        assert not result.is_error
        # 1 text metadata + 2 images = 3 content blocks
        assert len(result.content) == 3

    async def test_screenshot_custom_angles_round_trip(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["elevation"] == 45.0
            assert cmd["params"]["azimuth"] == 90.0
            await plugin.send_response(
                cmd["request_id"],
                {
                    "source": "viewport",
                    "width": 1,
                    "height": 1,
                    "original_width": 100,
                    "original_height": 100,
                    "format": "png",
                    "image_base64": self._ONE_PX_PNG_B64,
                    "view_target": "/Main/X",
                    "view_target_count": 1,
                    "elevation": 45.0,
                    "azimuth": 90.0,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "editor_screenshot",
            {
                "view_target": "/Main/X",
                "elevation": 45.0,
                "azimuth": 90.0,
                "include_image": False,
            },
        )
        await task

        assert not result.is_error
        assert result.data["elevation"] == 45.0
        assert result.data["azimuth"] == 90.0


# ---------------------------------------------------------------------------
# performance_monitors_get
# ---------------------------------------------------------------------------


class TestPerformanceMonitorsGetTool:
    async def test_get_all_monitors(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_performance_monitors"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "monitors": {
                        "time/fps": 60.0,
                        "memory/static": 1048576,
                    },
                    "monitor_count": 2,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("editor_manage", {"op": "monitors_get", "params": {}})
        await task

        assert not result.is_error
        assert result.data["monitors"]["time/fps"] == 60.0
        assert result.data["monitor_count"] == 2

    async def test_get_filtered_monitors(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["monitors"] == ["time/fps"]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "monitors": {"time/fps": 60.0},
                    "monitor_count": 1,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "editor_manage",
            {"op": "monitors_get", "params": {"monitors": ["time/fps"]}},
        )
        await task

        assert not result.is_error
        assert result.data["monitor_count"] == 1


# ---------------------------------------------------------------------------
# batch_execute
# ---------------------------------------------------------------------------


class TestBatchExecuteTool:
    async def test_forwards_commands_and_returns_results(self, mcp_stack):
        client, plugin = mcp_stack
        cmds = [
            {"command": "create_node", "params": {"type": "Node3D"}},
            {"command": "set_property", "params": {"path": "/A", "property": "x"}},
        ]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "batch_execute"
            assert cmd["params"]["commands"] == cmds
            assert cmd["params"]["undo"] is True
            await plugin.send_response(
                cmd["request_id"],
                {
                    "succeeded": 2,
                    "stopped_at": None,
                    "results": [
                        {"command": "create_node", "status": "ok", "data": {"undoable": True}},
                        {"command": "set_property", "status": "ok", "data": {"undoable": True}},
                    ],
                    "undo": True,
                    "rolled_back": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("batch_execute", {"commands": cmds})
        await task

        assert not result.is_error
        assert result.data["succeeded"] == 2
        assert result.data["stopped_at"] is None
        assert result.data["undoable"] is True

    async def test_reports_sub_command_failure(self, mcp_stack):
        client, plugin = mcp_stack
        cmds = [
            {"command": "create_node", "params": {"type": "Node3D"}},
            {"command": "set_property", "params": {"path": "/Missing", "property": "x"}},
        ]

        async def respond():
            cmd = await plugin.recv_command()
            await plugin.send_response(
                cmd["request_id"],
                {
                    "succeeded": 1,
                    "stopped_at": 1,
                    "results": [
                        {"command": "create_node", "status": "ok", "data": {"undoable": True}},
                        {
                            "command": "set_property",
                            "status": "error",
                            "error": {"code": "INVALID_PARAMS", "message": "Not found"},
                        },
                    ],
                    "undo": True,
                    "rolled_back": True,
                    "undoable": False,
                    "error": {"code": "INVALID_PARAMS", "message": "Not found"},
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("batch_execute", {"commands": cmds})
        await task

        assert not result.is_error
        assert result.data["succeeded"] == 1
        assert result.data["stopped_at"] == 1
        assert result.data["rolled_back"] is True
        assert result.data["error"]["code"] == "INVALID_PARAMS"

    async def test_undo_false_is_forwarded(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["undo"] is False
            await plugin.send_response(
                cmd["request_id"],
                {
                    "succeeded": 1,
                    "stopped_at": None,
                    "results": [
                        {"command": "create_node", "status": "ok", "data": {"undoable": True}}
                    ],
                    "undo": False,
                    "rolled_back": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "batch_execute",
            {"commands": [{"command": "create_node", "params": {"type": "Node"}}], "undo": False},
        )
        await task

        assert not result.is_error

    async def test_empty_list_returns_invalid_params_without_plugin_call(self, mcp_stack):
        client, _plugin = mcp_stack
        result = await client.call_tool("batch_execute", {"commands": []})
        assert not result.is_error
        assert result.data["error"]["code"] == "INVALID_PARAMS"
        assert result.data["succeeded"] == 0

    # Note: the shape of the new enriched UNKNOWN_COMMAND error — naming-convention
    # hint in the message + `error.data.suggestions` — is covered by the
    # GDScript suite (`test_batch.gd::test_unknown_command_*`). The Python
    # integration harness only verifies the transport; adding a mock that
    # returns this error would duplicate the GDScript contract without
    # exercising any additional Python code path.


# ---------------------------------------------------------------------------
# Per-call session routing via session_id parameter
# ---------------------------------------------------------------------------


class TestPerCallSessionRouting:
    async def _connect_second_plugin(self, port: int, session_id: str, readiness: str = "ready"):
        """Connect a second mock plugin to the same MCP stack server."""
        from tests.conftest import MockGodotPlugin, perform_v4_handshake

        ws = await websockets.connect(f"ws://127.0.0.1:{port}")
        await perform_v4_handshake(
            ws,
            session_id=session_id,
            project_path=f"/tmp/{session_id}",
            readiness=readiness,
        )
        return MockGodotPlugin(ws=ws, session_id=session_id)

    async def test_session_id_routes_to_specific_session(self, mcp_stack, mcp_ws_port):
        client, plugin_a = mcp_stack
        ## Rename the implicit session "mcp-test" for clarity: active=proj-a@0001.
        plugin_b = await self._connect_second_plugin(mcp_ws_port, "proj-b@0002")
        try:
            ## No session_id -> active (the default mcp-test plugin).
            async def respond_active():
                cmd = await plugin_a.recv_command()
                await plugin_a.send_response(
                    cmd["request_id"],
                    {"scenes": ["res://from_a.tscn"], "current": "res://from_a.tscn"},
                )

            task = asyncio.create_task(respond_active())
            result = await client.call_tool("scene_manage", {"op": "get_roots", "params": {}})
            await task
            assert result.data["current"] == "res://from_a.tscn"

            ## session_id="proj-b@0002" -> routed to plugin_b, not plugin_a.
            async def respond_b():
                cmd = await plugin_b.recv_command()
                await plugin_b.send_response(
                    cmd["request_id"],
                    {"scenes": ["res://from_b.tscn"], "current": "res://from_b.tscn"},
                )

            task = asyncio.create_task(respond_b())
            result = await client.call_tool(
                "scene_manage", {"op": "get_roots", "params": {}, "session_id": "proj-b@0002"}
            )
            await task
            assert result.data["current"] == "res://from_b.tscn"
        finally:
            await plugin_b.close()

    @pytest.mark.parametrize(
        ("code", "details", "expected_tool"),
        [
            ("NODE_NOT_FOUND", {"hint": "existing hint"}, "scene_get_hierarchy"),
            ("PROPERTY_NOT_ON_CLASS", {}, "node_get_properties"),
            ("PROPERTY_NOT_ON_CLASS", {"valid_properties": []}, None),
            ("EDITED_SCENE_MISMATCH", {}, None),
            ("TRANSPORT_OUTCOME_UNKNOWN", {"retryable": False}, None),
        ],
    )
    async def test_property_edit_recovery_is_advisory_and_pinned(
        self, mcp_stack, mcp_ws_port, code, details, expected_tool
    ):
        client, plugin_a = mcp_stack
        plugin_b = await self._connect_second_plugin(mcp_ws_port, "recovery-b@0002")
        path = "/Main/Label"
        try:
            activated = await client.call_tool(
                "session_activate", {"session_id": plugin_b.session_id}
            )
            assert activated.data["status"] == "ok"

            async def reject():
                cmd = await plugin_b.recv_command()
                assert cmd["command"] == "set_property"
                assert cmd["params"]["path"] == path
                await plugin_b.send_error(cmd["request_id"], code, "test rejection", data=details)

            result, _ = await asyncio.gather(
                client.call_tool(
                    "node_set_property",
                    {"path": path, "property": "missing", "value": 1},
                    raise_on_error=False,
                ),
                reject(),
            )
            assert result.is_error
            error = result.structured_content["error"]
            assert error["code"] == code
            assert error["message"] == "test rejection"
            assert all(error["data"][key] == value for key, value in details.items())
            if expected_tool is None:
                assert error["data"] == details
            else:
                next_call = error["data"]["next_call"]
                assert next_call["tool"] == expected_tool
                expected_args = {"session_id": plugin_b.session_id}
                if expected_tool == "node_get_properties":
                    expected_args["path"] = path
                assert next_call["arguments"] == expected_args
                assert next_call["reason"]
                # Neither editor received an automatically dispatched recovery call.
                with pytest.raises(TimeoutError):
                    await plugin_b.recv_command(timeout=0.1)
                with pytest.raises(TimeoutError):
                    await plugin_a.recv_command(timeout=0.1)

                activated = await client.call_tool(
                    "session_activate", {"session_id": plugin_a.session_id}
                )
                assert activated.data["status"] == "ok"

                async def respond_to_read():
                    cmd = await plugin_b.recv_command()
                    expected_command = (
                        "get_scene_tree"
                        if expected_tool == "scene_get_hierarchy"
                        else "get_node_properties"
                    )
                    assert cmd["command"] == expected_command
                    await plugin_b.send_response(cmd["request_id"], {"nodes": []})

                read, _ = await asyncio.gather(
                    client.call_tool(next_call["tool"], next_call["arguments"]),
                    respond_to_read(),
                )
                assert not read.is_error
            with pytest.raises(TimeoutError):
                await plugin_a.recv_command(timeout=0.1)
        finally:
            await plugin_b.close()

    async def test_unknown_editor_session_omits_recovery_hint(self, mcp_stack):
        client, plugin = mcp_stack
        result = await client.call_tool(
            "node_set_property",
            {
                "path": "/Main/Label",
                "property": "visible",
                "value": False,
                "session_id": "unavailable@0000",
            },
            raise_on_error=False,
        )
        assert result.is_error
        error = result.structured_content["error"]
        assert error["code"] == "PLUGIN_DISCONNECTED"
        assert "next_call" not in error["data"]
        with pytest.raises(TimeoutError):
            await plugin.recv_command(timeout=0.1)

    async def test_multimesh_placement_routes_to_pinned_editor(self, mcp_stack, mcp_ws_port):
        client, _ = mcp_stack
        pinned = await self._connect_second_plugin(mcp_ws_port, "fence-editor")
        params = {
            "path": "/Level/Fence",
            "mesh_node_path": "/Level/Kit/Post",
            "scene_file": "res://yard.tscn",
            "instances": [
                {
                    "transform": {"position": [2, 0, 0], "rotation_degrees": [0, 15, 0]},
                    "color": [0.8, 0.6, 0.4, 1],
                    "custom_data": [0.25, -1, 2, 1],
                }
            ],
        }
        reply = {
            "path": "/Level/Fence",
            "instance_count": 1,
            "use_colors": True,
            "use_custom_data": True,
            "changed": True,
            "undoable": True,
        }

        async def respond():
            command = await pinned.recv_command()
            assert command["command"] == "multimesh_set_instances"
            assert command["params"] == params
            await pinned.send_response(command["request_id"], reply)

        try:
            result, _ = await asyncio.gather(
                client.call_tool(
                    "resource_manage",
                    {
                        "op": "multimesh_set_instances",
                        "params": params,
                        "session_id": pinned.session_id,
                    },
                ),
                respond(),
            )
            assert result.data == reply
        finally:
            await pinned.close()

    async def test_material_surfaces_tool_and_resource_target_their_editors(
        self, mcp_stack, mcp_ws_port
    ):
        client, active = mcp_stack
        pinned = await self._connect_second_plugin(mcp_ws_port, "door-editor", readiness="playing")
        path = "/Level/Front Door/Mesh"
        params = {"node_path": path, "scene_file": "res://level.tscn"}

        async def respond(plugin, expected_params, name):
            command = await plugin.recv_command()
            assert command["command"] == "material_inspect_surfaces"
            assert command["params"] == expected_params
            await plugin.send_response(
                command["request_id"],
                {"node_path": path, "surfaces": [{"index": 0, "name": name}]},
            )

        try:
            tool, resource, _, _ = await asyncio.gather(
                client.call_tool(
                    "material_manage",
                    {"op": "inspect_surfaces", "params": params, "session_id": pinned.session_id},
                ),
                client.read_resource("godot://node/Level/Front%20Door/Mesh/material_surfaces"),
                respond(pinned, params, "Glass"),
                respond(active, {"node_path": path}, "Wood"),
            )
            assert tool.data["surfaces"] == [{"index": 0, "name": "Glass"}]
            assert resource[0].mime_type == "application/json"
            assert json.loads(resource[0].text)["surfaces"] == [{"index": 0, "name": "Wood"}]
        finally:
            await pinned.close()

    async def test_bake_mesh_routes_source_guard_and_override_to_pinned_editor(
        self, mcp_stack, mcp_ws_port
    ):
        client, _ = mcp_stack
        pinned = await self._connect_second_plugin(mcp_ws_port, "door-editor")
        params = {
            "path": "/Workshop/Doorway",
            "resource_path": "res://door.tres",
            "apply_material_override": True,
            "scene_file": "res://workshop.tscn",
        }
        reply = {
            "path": params["path"],
            "resource_path": params["resource_path"],
            "surface_count": 2,
            "material_override_applied": True,
            "undoable": False,
            "reason": "File creation is persistent",
        }

        async def respond():
            request = await pinned.recv_command()
            assert request["command"] == "csg_bake_mesh"
            assert request["params"] == params
            await pinned.send_response(request["request_id"], reply)

        try:
            result, _ = await asyncio.gather(
                client.call_tool(
                    "csg_manage",
                    {"op": "bake_mesh", "params": params, "session_id": pinned.session_id},
                ),
                respond(),
            )
            assert result.data == reply
        finally:
            await pinned.close()

    @pytest.mark.parametrize("readiness", ["importing", "playing"])
    async def test_bake_mesh_refuses_busy_pinned_editor(
        self, mcp_stack, mcp_ws_port, monkeypatch, readiness
    ):
        from godot_ai.handlers import _readiness

        monkeypatch.setattr(_readiness, "_IMPORTING_HOLD_CAP_SECONDS", 0)
        client, _ = mcp_stack
        pinned = await self._connect_second_plugin(mcp_ws_port, "door-editor", readiness)

        async def respond_to_probe():
            request = await pinned.recv_command()
            assert request["command"] == "get_editor_state"
            await pinned.send_response(
                request["request_id"], {"readiness": readiness}, readiness=readiness
            )

        try:
            result, _ = await asyncio.gather(
                client.call_tool(
                    "csg_manage",
                    {
                        "op": "bake_mesh",
                        "params": {"path": "/Workshop/Doorway", "resource_path": "res://door.res"},
                        "session_id": pinned.session_id,
                    },
                    raise_on_error=False,
                ),
                respond_to_probe(),
            )
            assert result.is_error
            assert "EDITOR_NOT_READY" in str(result.content)
            assert readiness in str(result.content)
        finally:
            await pinned.close()

    async def test_concurrent_read_and_write_route_to_target_sessions(self, mcp_stack, mcp_ws_port):
        client, plugin_a = mcp_stack
        plugin_b = await self._connect_second_plugin(mcp_ws_port, "proj-b@0002")
        try:

            async def respond_a():
                cmd = await plugin_a.recv_command()
                assert cmd["command"] == "get_open_scenes"
                await plugin_a.send_response(
                    cmd["request_id"],
                    {"scenes": ["res://from_a.tscn"], "current": "res://from_a.tscn"},
                )

            async def respond_b():
                cmd = await plugin_b.recv_command()
                assert cmd["command"] == "create_node"
                assert cmd["params"] == {"type": "Node3D", "name": "FromB", "parent_path": ""}
                await plugin_b.send_response(
                    cmd["request_id"],
                    {"path": "/Main/FromB", "type": "Node3D", "undoable": True},
                )

            responders = [asyncio.create_task(respond_a()), asyncio.create_task(respond_b())]
            read_result, write_result = await asyncio.gather(
                client.call_tool(
                    "scene_manage",
                    {"op": "get_roots", "params": {}, "session_id": "mcp-test"},
                ),
                client.call_tool(
                    "node_create",
                    {
                        "type": "Node3D",
                        "name": "FromB",
                        "session_id": "proj-b@0002",
                    },
                ),
            )
            await asyncio.gather(*responders)

            assert read_result.data["current"] == "res://from_a.tscn"
            assert write_result.data["path"] == "/Main/FromB"
        finally:
            await plugin_b.close()

    async def test_scene_instantiate_forwards_placement_to_pinned_session(
        self, mcp_stack, mcp_ws_port
    ):
        client, _ = mcp_stack
        plugin = await self._connect_second_plugin(mcp_ws_port, "level@0002")
        params = {
            "scene_path": "res://Door.tscn",
            "parent_path": "/Level/Doors",
            "name": "EastDoor",
            "scene_file": "res://Level.tscn",
            "space": "world",
            "position": {"x": 12, "y": 0, "z": 4},
            "rotation_degrees": {"x": 0, "y": 90, "z": 0},
            "scale": {"x": 1, "y": 2, "z": 1},
        }
        try:

            async def respond():
                cmd = await plugin.recv_command()
                await plugin.send_response(
                    cmd["request_id"], {"path": "/Level/Doors/EastDoor", "undoable": True}
                )
                return cmd

            result, command = await asyncio.gather(
                client.call_tool(
                    "scene_manage",
                    {"op": "instantiate", "params": params, "session_id": "level@0002"},
                ),
                respond(),
            )
            assert command["command"] == "instantiate_scene"
            assert command["params"] == params
            assert result.data["path"] == "/Level/Doors/EastDoor"
            assert result.data["undoable"] is True
        finally:
            await plugin.close()

    @pytest.mark.parametrize(
        ("tool", "params"),
        [
            ("node_create", {"type": "Node3D", "name": "Blocked"}),
            (
                "scene_manage",
                {
                    "op": "inherit",
                    "params": {"base_path": "res://Door.tscn", "path": "res://D.tscn"},
                },
            ),
            ("scene_manage", {"op": "instantiate", "params": {"scene_path": "res://Door.tscn"}}),
        ],
    )
    async def test_session_id_respects_target_readiness(self, mcp_stack, mcp_ws_port, tool, params):
        client, plugin_a = mcp_stack
        ## Active session (plugin_a/mcp-test) is ready; plugin_b is playing.
        plugin_b = await self._connect_second_plugin(
            mcp_ws_port, "proj-b@0002", readiness="playing"
        )
        try:
            ## require_writable must see the bound session's readiness, not active.
            result = await client.call_tool(
                tool,
                {**params, "session_id": "proj-b@0002"},
                raise_on_error=False,
            )
            assert result.is_error
            assert "EDITOR_NOT_READY" in str(result.content)
        finally:
            await plugin_b.close()


# ---------------------------------------------------------------------------
# JSON-string coercion for list params (issue #11 — Claude Code MCP client
# stringifies complex-typed args before sending)
# ---------------------------------------------------------------------------


class TestJsonStringParamCoercion:
    async def test_batch_execute_accepts_stringified_commands(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "batch_execute"
            assert cmd["params"]["commands"] == [
                {"command": "create_node", "params": {"type": "Node3D", "name": "X"}}
            ]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "succeeded": 1,
                    "stopped_at": None,
                    "results": [
                        {"command": "create_node", "status": "ok", "data": {"undoable": True}}
                    ],
                    "undo": True,
                    "rolled_back": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "batch_execute",
            {
                "commands": json.dumps(
                    [{"command": "create_node", "params": {"type": "Node3D", "name": "X"}}]
                )
            },
        )
        await task
        assert not result.is_error
        assert result.data["succeeded"] == 1

    async def test_editor_selection_set_accepts_stringified_paths(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["paths"] == ["/Main/Camera3D", "/Main/World"]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "selected": ["/Main/Camera3D", "/Main/World"],
                    "not_found": [],
                    "count": 2,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "editor_manage",
            {
                "op": "selection_set",
                "params": {"paths": json.dumps(["/Main/Camera3D", "/Main/World"])},
            },
        )
        await task
        assert result.data["count"] == 2

    async def test_filesystem_reimport_accepts_stringified_paths(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["paths"] == ["res://a.png", "res://b.png"]
            await plugin.send_response(
                cmd["request_id"],
                {"reimported": ["res://a.png", "res://b.png"], "count": 2},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "filesystem_manage",
            {"op": "reimport", "params": {"paths": json.dumps(["res://a.png", "res://b.png"])}},
        )
        await task
        assert result.data["count"] == 2

    async def test_performance_monitors_get_accepts_stringified_monitors(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["monitors"] == ["time/fps"]
            await plugin.send_response(
                cmd["request_id"], {"monitors": {"time/fps": 60}, "missing": []}
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "editor_manage",
            {"op": "monitors_get", "params": {"monitors": json.dumps(["time/fps"])}},
        )
        await task
        assert result.data["monitors"]["time/fps"] == 60

    async def test_real_list_still_works(self, mcp_stack):
        """Regression check — passing actual lists must continue to work."""
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["paths"] == ["res://x.png"]
            await plugin.send_response(
                cmd["request_id"], {"reimported": ["res://x.png"], "count": 1}
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "filesystem_manage",
            {"op": "reimport", "params": {"paths": ["res://x.png"]}},
        )
        await task
        assert result.data["count"] == 1

    async def test_malformed_json_string_falls_through_unchanged(self, mcp_stack):
        """A non-JSON string is left as-is (only ``[``/``{``-prefixed strings coerce).

        The post-refactor meta-tool layer only attempts coercion on values
        that *look* like JSON arrays/objects. Strings that aren't valid JSON
        and don't start with ``[`` or ``{`` pass through to the handler
        unchanged. The plugin then surfaces whatever error its own handler
        produces. This test verifies the value is preserved verbatim.
        """
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["paths"] == "not-json-at-all"
            await plugin.send_error(cmd["request_id"], "INVALID_PARAMS", "paths must be a list")

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "filesystem_manage",
            {"op": "reimport", "params": {"paths": "not-json-at-all"}},
            raise_on_error=False,
        )
        await task
        assert result.is_error
        assert "paths must be a list" in str(result.content)


# ---------------------------------------------------------------------------
# ui_set_anchor_preset
# ---------------------------------------------------------------------------


class TestUiSetAnchorPresetTool:
    async def test_defaults_resize_mode_and_margin(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "set_anchor_preset"
            assert cmd["params"] == {
                "path": "/Main/HUD",
                "preset": "full_rect",
                "resize_mode": "minsize",
                "margin": 0,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/HUD",
                    "preset": "full_rect",
                    "resize_mode": "minsize",
                    "margin": 0,
                    "anchors": {"left": 0.0, "top": 0.0, "right": 1.0, "bottom": 1.0},
                    "offsets": {"left": 0.0, "top": 0.0, "right": 0.0, "bottom": 0.0},
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "ui_manage",
            {"op": "set_anchor_preset", "params": {"path": "/Main/HUD", "preset": "full_rect"}},
        )
        await task

        assert result.data["preset"] == "full_rect"
        assert result.data["anchors"]["right"] == 1.0
        assert result.data["undoable"] is True

    async def test_passes_resize_mode_and_margin(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["resize_mode"] == "keep_size"
            assert cmd["params"]["margin"] == 16
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/HUD/Panel",
                    "preset": "center",
                    "resize_mode": "keep_size",
                    "margin": 16,
                    "anchors": {"left": 0.5, "top": 0.5, "right": 0.5, "bottom": 0.5},
                    "offsets": {"left": -50.0, "top": -25.0, "right": 50.0, "bottom": 25.0},
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "ui_manage",
            {
                "op": "set_anchor_preset",
                "params": {
                    "path": "/Main/HUD/Panel",
                    "preset": "center",
                    "resize_mode": "keep_size",
                    "margin": 16,
                },
            },
        )
        await task

        assert result.data["margin"] == 16
        assert result.data["resize_mode"] == "keep_size"


# ---------------------------------------------------------------------------
# ui_set_text
# ---------------------------------------------------------------------------


class TestUiSetTextTool:
    async def test_forwards_path_and_text(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "set_text"
            assert cmd["params"] == {"path": "/Main/HUD/Score", "text": "100"}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/HUD/Score",
                    "text": "100",
                    "old_text": "0",
                    "node_type": "Label",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "ui_manage",
            {"op": "set_text", "params": {"path": "/Main/HUD/Score", "text": "100"}},
        )
        await task

        assert result.data["text"] == "100"
        assert result.data["old_text"] == "0"
        assert result.data["node_type"] == "Label"
        assert result.data["undoable"] is True

    async def test_surfaces_plugin_error(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            await plugin.send_error(
                cmd["request_id"],
                "INVALID_PARAMS",
                "Node /Main/Camera3D is not a Control (got Camera3D)",
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "ui_manage",
            {"op": "set_text", "params": {"path": "/Main/Camera3D", "text": "x"}},
            raise_on_error=False,
        )
        await task

        assert result.is_error
        assert "not a Control" in str(result.content)


class TestUiSetRichtextTool:
    async def test_forwards_bbcode_flag(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "set_richtext"
            assert cmd["params"] == {
                "path": "/Main/HUD/Log",
                "text": "[color=red]HP[/color]",
                "bbcode": True,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/HUD/Log",
                    "bbcode": True,
                    "length": 21,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "ui_manage",
            {
                "op": "set_richtext",
                "params": {"path": "/Main/HUD/Log", "text": "[color=red]HP[/color]"},
            },
        )
        await task
        assert result.data["bbcode"] is True
        assert result.data["length"] == 21


# ---------------------------------------------------------------------------
# ui_build_layout
# ---------------------------------------------------------------------------


class TestUiBuildLayoutTool:
    async def test_forwards_tree_and_parent(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "build_layout"
            assert cmd["params"]["tree"]["type"] == "VBoxContainer"
            assert cmd["params"]["parent_path"] == "/Main/HUD"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "root_path": "/Main/HUD/PauseMenu",
                    "node_count": 4,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "ui_manage",
            {
                "op": "build_layout",
                "params": {
                    "tree": {
                        "type": "VBoxContainer",
                        "name": "PauseMenu",
                        "children": [
                            {"type": "Label", "properties": {"text": "Paused"}},
                            {"type": "Button", "properties": {"text": "Resume"}},
                        ],
                    },
                    "parent_path": "/Main/HUD",
                },
            },
        )
        await task

        assert result.data["node_count"] == 4
        assert result.data["undoable"] is True

    async def test_accepts_stringified_tree_via_json_coercion(self, mcp_stack):
        """Some MCP clients stringify complex args — JsonCoerced must decode them."""
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            # After JsonCoerced, the tree is a real dict, not a string.
            assert cmd["params"]["tree"]["type"] == "Panel"
            await plugin.send_response(
                cmd["request_id"],
                {"root_path": "/Panel", "node_count": 1, "undoable": True},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "ui_manage",
            {"op": "build_layout", "params": {"tree": '{"type": "Panel"}'}},
        )
        await task
        assert result.data["node_count"] == 1


# ---------------------------------------------------------------------------
# theme_create / theme_set_* / theme_apply
# ---------------------------------------------------------------------------


class TestThemeCreateTool:
    async def test_create_theme(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "create_theme"
            assert cmd["params"] == {
                "path": "res://ui/themes/game.tres",
                "overwrite": False,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://ui/themes/game.tres",
                    "overwritten": False,
                    "undoable": False,
                    "reason": "File creation is persistent",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "theme_manage", {"op": "create", "params": {"path": "res://ui/themes/game.tres"}}
        )
        await task
        assert result.data["path"] == "res://ui/themes/game.tres"


class TestThemeSetColorTool:
    async def test_set_color_hex(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "theme_set_color"
            assert cmd["params"]["value"] == "#e0e0ff"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://ui/themes/game.tres",
                    "kind": "color",
                    "class_name": "Label",
                    "name": "font_color",
                    "value": {"r": 0.88, "g": 0.88, "b": 1.0, "a": 1.0},
                    "previous_value": None,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "theme_manage",
            {
                "op": "set_color",
                "params": {
                    "theme_path": "res://ui/themes/game.tres",
                    "class_name": "Label",
                    "name": "font_color",
                    "value": "#e0e0ff",
                },
            },
        )
        await task
        assert result.data["kind"] == "color"
        assert result.data["undoable"] is True


class TestThemeSetConstantTool:
    async def test_set_constant(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["value"] == 16
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://ui/themes/game.tres",
                    "kind": "constant",
                    "class_name": "VBoxContainer",
                    "name": "separation",
                    "value": 16,
                    "previous_value": None,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "theme_manage",
            {
                "op": "set_constant",
                "params": {
                    "theme_path": "res://ui/themes/game.tres",
                    "class_name": "VBoxContainer",
                    "name": "separation",
                    "value": 16,
                },
            },
        )
        await task
        assert result.data["value"] == 16


class TestThemeSetFontSizeTool:
    async def test_set_font_size(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["value"] == 24
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://ui/themes/game.tres",
                    "kind": "font_size",
                    "class_name": "Label",
                    "name": "font_size",
                    "value": 24,
                    "previous_value": None,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "theme_manage",
            {
                "op": "set_font_size",
                "params": {
                    "theme_path": "res://ui/themes/game.tres",
                    "class_name": "Label",
                    "name": "font_size",
                    "value": 24,
                },
            },
        )
        await task
        assert result.data["value"] == 24


class TestThemeSetStyleboxFlatTool:
    async def test_composes_stylebox_fields(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "theme_set_stylebox_flat"
            params = cmd["params"]
            assert params["class_name"] == "Button"
            assert params["name"] == "normal"
            assert params["bg_color"] == "#101820"
            assert params["border_color"] == "#00ffff"
            assert params["corners"] == {"all": 8}
            # Fields not supplied must not be forwarded.
            assert "shadow" not in params
            assert "margins" not in params
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://ui/themes/game.tres",
                    "class_name": "Button",
                    "name": "normal",
                    "stylebox_class": "StyleBoxFlat",
                    "bg_color": {"r": 0.06, "g": 0.09, "b": 0.13, "a": 1.0},
                    "border": {"top": 2, "bottom": 2, "left": 2, "right": 2},
                    "corners": {"top_left": 8, "top_right": 8, "bottom_left": 8, "bottom_right": 8},
                    "margins": {"top": 0, "bottom": 0, "left": 0, "right": 0},
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "theme_manage",
            {
                "op": "set_stylebox_flat",
                "params": {
                    "theme_path": "res://ui/themes/game.tres",
                    "class_name": "Button",
                    "name": "normal",
                    "bg_color": "#101820",
                    "border_color": "#00ffff",
                    "border": {"all": 2},
                    "corners": {"all": 8},
                },
            },
        )
        await task
        assert result.data["corners"]["top_left"] == 8

    async def test_nested_dicts_with_overrides_forwarded(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "theme_set_stylebox_flat"
            params = cmd["params"]
            assert params["border"] == {"all": 1, "top": 4, "bottom": 2}
            assert params["corners"] == {"top_left": 12}
            assert params["margins"] == {"top": 16.0}
            assert params["shadow"] == {"color": "#000000", "size": 6}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://themes/game.tres",
                    "class_name": "Button",
                    "name": "normal",
                    "stylebox_class": "StyleBoxFlat",
                    "bg_color": {"r": 0, "g": 0, "b": 0, "a": 1},
                    "border": {"top": 4, "bottom": 2, "left": 1, "right": 1},
                    "corners": {
                        "top_left": 12,
                        "top_right": 0,
                        "bottom_left": 0,
                        "bottom_right": 0,
                    },
                    "margins": {"top": 16.0, "bottom": 0, "left": 0, "right": 0},
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "theme_manage",
            {
                "op": "set_stylebox_flat",
                "params": {
                    "theme_path": "res://themes/game.tres",
                    "class_name": "Button",
                    "name": "normal",
                    "border": {"all": 1, "top": 4, "bottom": 2},
                    "corners": {"top_left": 12},
                    "margins": {"top": 16.0},
                    "shadow": {"color": "#000000", "size": 6},
                },
            },
        )
        await task
        assert result.data["border"]["top"] == 4
        assert result.data["margins"]["top"] == 16.0


class TestThemeStyleboxTextureTool:
    async def test_composes_texture_fields(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "theme_set_stylebox_texture"
            params = cmd["params"]
            assert params["texture_path"] == "res://ui/panel.png"
            assert params["region"] == [1, 2, 4, 4]
            assert params["margins"] == {"all": 2.0}
            assert params["axis_stretch_horizontal"] == "tile"
            # Fields not supplied must not be forwarded.
            assert "draw_center" not in params
            assert "modulate_color" not in params
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://ui/themes/game.tres",
                    "class_name": "Button",
                    "name": "normal",
                    "stylebox_class": "StyleBoxTexture",
                    "texture_path": "res://ui/panel.png",
                    "region": {"position": {"x": 1, "y": 2}, "size": {"x": 4, "y": 4}},
                    "margins": {"left": 2.0, "top": 2.0, "right": 2.0, "bottom": 2.0},
                    "draw_center": True,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "theme_manage",
            {
                "op": "set_stylebox_texture",
                "params": {
                    "theme_path": "res://ui/themes/game.tres",
                    "class_name": "Button",
                    "name": "normal",
                    "texture_path": "res://ui/panel.png",
                    "region": [1, 2, 4, 4],
                    "margins": {"all": 2.0},
                    "axis_stretch_horizontal": "tile",
                },
            },
        )
        await task
        assert result.data["stylebox_class"] == "StyleBoxTexture"
        assert result.data["undoable"] is True

    async def test_stylebox_override_dispatches(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "theme_stylebox_override"
            assert cmd["params"] == {
                "path": "/Main/HUD/Frame",
                "slot": "panel",
                "patch": {"border": {"all": 0}},
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/HUD/Frame",
                    "slot": "panel",
                    "stylebox_class": "StyleBoxFlat",
                    "overrode_existing": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "theme_manage",
            {
                "op": "stylebox_override",
                "params": {
                    "path": "/Main/HUD/Frame",
                    "slot": "panel",
                    "patch": {"border": {"all": 0}},
                },
            },
        )
        await task
        assert result.data["slot"] == "panel"
        assert result.data["overrode_existing"] is False


class TestThemeApplyTool:
    async def test_apply(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "apply_theme"
            assert cmd["params"] == {
                "node_path": "/Main/HUD",
                "theme_path": "res://ui/themes/game.tres",
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "node_path": "/Main/HUD",
                    "theme_path": "res://ui/themes/game.tres",
                    "cleared": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "theme_manage",
            {
                "op": "apply",
                "params": {
                    "node_path": "/Main/HUD",
                    "theme_path": "res://ui/themes/game.tres",
                },
            },
        )
        await task
        assert result.data["cleared"] is False

    async def test_apply_empty_clears(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["theme_path"] == ""
            await plugin.send_response(
                cmd["request_id"],
                {
                    "node_path": "/Main/HUD",
                    "theme_path": "",
                    "cleared": True,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "theme_manage", {"op": "apply", "params": {"node_path": "/Main/HUD"}}
        )
        await task
        assert result.data["cleared"] is True


# ---------------------------------------------------------------------------
# animation_player_create / animation_create / animation_add_*_track / etc.
# ---------------------------------------------------------------------------


class TestAnimationPlayerCreateTool:
    async def test_create_player(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_player_create"
            assert cmd["params"] == {"parent_path": "/Main", "name": "AnimationPlayer"}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/AnimationPlayer",
                    "parent_path": "/Main",
                    "name": "AnimationPlayer",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage", {"op": "player_create", "params": {"parent_path": "/Main"}}
        )
        await task
        assert result.data["path"] == "/Main/AnimationPlayer"
        assert result.data["undoable"] is True

    async def test_create_player_custom_name(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["name"] == "MyPlayer"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/MyPlayer",
                    "parent_path": "/Main",
                    "name": "MyPlayer",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {"op": "player_create", "params": {"parent_path": "/Main", "name": "MyPlayer"}},
        )
        await task
        assert result.data["name"] == "MyPlayer"


class TestAnimationCreateTool:
    async def test_create_animation(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_create"
            assert cmd["params"]["name"] == "idle"
            assert cmd["params"]["length"] == 1.0
            assert cmd["params"]["loop_mode"] == "linear"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "name": "idle",
                    "length": 1.0,
                    "loop_mode": "linear",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_create",
            {"player_path": "/Main/AP", "name": "idle", "length": 1.0, "loop_mode": "linear"},
        )
        await task
        assert result.data["loop_mode"] == "linear"

    async def test_create_animation_default_loop(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["loop_mode"] == "none"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "name": "run",
                    "length": 0.5,
                    "loop_mode": "none",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        await client.call_tool(
            "animation_create", {"player_path": "/Main/AP", "name": "run", "length": 0.5}
        )
        await task

    async def test_create_animation_player_created_flag_passes_through(self, mcp_stack):
        # The plugin signals auto-creation via animation_player_created=true;
        # the tool layer should pass that straight through so callers see it.
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/NewAP",
                    "name": "idle",
                    "length": 1.0,
                    "loop_mode": "none",
                    "library_created": True,
                    "animation_player_created": True,
                    "overwritten": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_create",
            {"player_path": "/Main/NewAP", "name": "idle", "length": 1.0},
        )
        await task
        assert result.data["animation_player_created"] is True
        assert result.data["library_created"] is True


class TestAnimationAddPropertyTrackTool:
    @pytest.mark.parametrize(
        "track_path", ["Panel:modulate", "Indicator:material_override:albedo_color"]
    )
    async def test_add_property_track(self, mcp_stack, track_path):
        client, plugin = mcp_stack
        keyframes = [
            {"time": 0.0, "value": {"r": 1, "g": 1, "b": 1, "a": 0}},
            {"time": 0.5, "value": {"r": 1, "g": 1, "b": 1, "a": 1}},
        ]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_add_property_track"
            assert cmd["params"]["track_path"] == track_path
            assert cmd["params"]["interpolation"] == "linear"
            assert cmd["params"]["keyframes"] == keyframes
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animation_name": "fade",
                    "track_path": track_path,
                    "interpolation": "linear",
                    "keyframe_count": 2,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {
                "op": "add_property_track",
                "params": {
                    "player_path": "/Main/AP",
                    "animation_name": "fade",
                    "track_path": track_path,
                    "keyframes": keyframes,
                },
            },
        )
        await task
        assert result.data["keyframe_count"] == 2
        assert result.data["undoable"] is True

    async def test_add_property_track_accepts_stringified_keyframes(self, mcp_stack):
        """JsonCoerced must decode string-encoded keyframes from MCP clients."""
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            # After JsonCoerced the keyframes list should be decoded.
            assert isinstance(cmd["params"]["keyframes"], list)
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animation_name": "anim",
                    "track_path": ".:modulate",
                    "interpolation": "linear",
                    "keyframe_count": 1,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {
                "op": "add_property_track",
                "params": {
                    "player_path": "/Main/AP",
                    "animation_name": "anim",
                    "track_path": ".:modulate",
                    "keyframes": '[{"time": 0.0, "value": 1.0}]',
                },
            },
        )
        await task
        assert result.data["keyframe_count"] == 1


class TestAnimationAddMethodTrackTool:
    async def test_add_method_track(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_add_method_track"
            assert cmd["params"]["target_node_path"] == "."
            kf = cmd["params"]["keyframes"][0]
            assert kf["method"] == "queue_free"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animation_name": "die",
                    "target_node_path": ".",
                    "keyframe_count": 1,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {
                "op": "add_method_track",
                "params": {
                    "player_path": "/Main/AP",
                    "animation_name": "die",
                    "target_node_path": ".",
                    "keyframes": [{"time": 1.0, "method": "queue_free"}],
                },
            },
        )
        await task
        assert result.data["undoable"] is True


class TestAnimationAddAudioTrackTool:
    @pytest.mark.parametrize("stringified", [False, True], ids=["array", "json-string"])
    async def test_add_audio_track_routes_keyframes(self, mcp_stack, stringified):
        client, plugin = mcp_stack
        params = {
            "player_path": "/Main/Animator/AP",
            "animation_name": "movement",
            "target_node_path": "../Speaker",
            "keyframes": [
                {"time": 0, "stream_path": "res://step.wav"},
                {
                    "time": 1.5,
                    "stream_path": "res://land.ogg",
                    "start_offset": 0.2,
                    "end_offset": 0.1,
                },
            ],
        }
        response = {
            "player_path": "/Main/Animator/AP",
            "animation_name": "movement",
            "target_node_path": "../Speaker",
            "keyframe_count": 2,
            "undoable": True,
        }

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_add_audio_track"
            assert cmd["params"] == params
            await plugin.send_response(cmd["request_id"], response)

        arguments = dict(params)
        if stringified:
            arguments["keyframes"] = json.dumps(params["keyframes"])
        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {
                "op": "add_audio_track",
                "params": arguments,
                "session_id": plugin.session_id,
            },
        )
        await task
        assert result.data == response


class TestAnimationSetAutoplayTool:
    async def test_set_autoplay(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_set_autoplay"
            assert cmd["params"]["animation_name"] == "idle"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animation_name": "idle",
                    "previous_autoplay": "",
                    "cleared": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {"op": "set_autoplay", "params": {"player_path": "/Main/AP", "animation_name": "idle"}},
        )
        await task
        assert result.data["cleared"] is False

    async def test_set_autoplay_clear(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["animation_name"] == ""
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animation_name": "",
                    "previous_autoplay": "idle",
                    "cleared": True,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage", {"op": "set_autoplay", "params": {"player_path": "/Main/AP"}}
        )
        await task
        assert result.data["cleared"] is True


class TestAnimationPlaybackTool:
    async def test_play(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_play"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animation_name": "idle",
                    "undoable": False,
                    "reason": "Runtime playback state — not saved with scene",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {"op": "play", "params": {"player_path": "/Main/AP", "animation_name": "idle"}},
        )
        await task
        assert result.data["undoable"] is False

    async def test_stop(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_stop"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "undoable": False,
                    "reason": "Runtime playback state — not saved with scene",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage", {"op": "stop", "params": {"player_path": "/Main/AP"}}
        )
        await task
        assert result.data["undoable"] is False


class TestAnimationListTool:
    async def test_list(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_list"
            assert cmd["params"]["player_path"] == "/Main/AP"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animations": [
                        {"name": "idle", "length": 2.0, "loop_mode": "linear", "track_count": 3},
                    ],
                    "count": 1,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage", {"op": "list", "params": {"player_path": "/Main/AP"}}
        )
        await task
        assert result.data["count"] == 1
        assert result.data["animations"][0]["name"] == "idle"


class TestAnimationGetTool:
    async def test_get(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_get"
            assert cmd["params"]["animation_name"] == "fade"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "name": "fade",
                    "length": 0.5,
                    "loop_mode": "none",
                    "track_count": 1,
                    "tracks": [
                        {
                            "index": 0,
                            "type": "value",
                            "path": "Panel:modulate",
                            "interpolation": "linear",
                            "key_count": 2,
                            "keys": [],
                        }
                    ],
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {"op": "get", "params": {"player_path": "/Main/AP", "animation_name": "fade"}},
        )
        await task
        assert result.data["name"] == "fade"
        assert result.data["tracks"][0]["type"] == "value"


class TestAnimationCreateSimpleTool:
    @pytest.mark.parametrize("property_path", ["modulate", "material_override:albedo_color"])
    async def test_create_simple(self, mcp_stack, property_path):
        client, plugin = mcp_stack
        tweens = [
            {
                "target": "Panel",
                "property": property_path,
                "from": {"r": 1, "g": 1, "b": 1, "a": 0},
                "to": {"r": 1, "g": 1, "b": 1, "a": 1},
                "duration": 0.5,
            }
        ]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_create_simple"
            assert cmd["params"]["name"] == "fade_in"
            assert cmd["params"]["tweens"] == tweens
            assert cmd["params"]["loop_mode"] == "none"
            assert "length" not in cmd["params"]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "name": "fade_in",
                    "length": 0.5,
                    "loop_mode": "none",
                    "track_count": 1,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {
                "op": "create_simple",
                "params": {"player_path": "/Main/AP", "name": "fade_in", "tweens": tweens},
            },
        )
        await task
        assert result.data["track_count"] == 1
        assert result.data["undoable"] is True

    async def test_create_simple_accepts_stringified_tweens(self, mcp_stack):
        """JsonCoerced must handle string-encoded tweens from MCP clients."""
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert isinstance(cmd["params"]["tweens"], list)
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "name": "pulse",
                    "length": 0.5,
                    "loop_mode": "pingpong",
                    "track_count": 1,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {
                "op": "create_simple",
                "params": {
                    "player_path": "/Main/AP",
                    "name": "pulse",
                    "loop_mode": "pingpong",
                    "tweens": (
                        '[{"target":"Button","property":"scale",'
                        '"from":{"x":1,"y":1},"to":{"x":1.1,"y":1.1},"duration":0.4}]'
                    ),
                },
            },
        )
        await task
        assert result.data["undoable"] is True


class TestAnimationDeleteTool:
    async def test_delete(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_delete"
            assert cmd["params"]["player_path"] == "/Main/AP"
            assert cmd["params"]["animation_name"] == "idle"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animation_name": "idle",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {"op": "delete", "params": {"player_path": "/Main/AP", "animation_name": "idle"}},
        )
        await task
        assert result.data["undoable"] is True


class TestAnimationValidateTool:
    async def test_validate(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_validate"
            assert cmd["params"]["player_path"] == "/Main/AP"
            assert cmd["params"]["animation_name"] == "walk"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animation_name": "walk",
                    "track_count": 2,
                    "valid_count": 1,
                    "broken_count": 1,
                    "broken_tracks": [
                        {"index": 1, "path": "Gone:visible", "issue": "node_not_found"},
                    ],
                    "valid": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {"op": "validate", "params": {"player_path": "/Main/AP", "animation_name": "walk"}},
        )
        await task
        assert result.data["valid"] is False
        assert result.data["broken_count"] == 1


class TestAnimationPresetTools:
    async def test_preset_fade(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_preset_fade"
            assert cmd["params"]["player_path"] == "/Main/AP"
            assert cmd["params"]["target_path"] == "Panel"
            assert cmd["params"]["mode"] == "in"
            assert cmd["params"]["duration"] == 0.5
            # Optional params omitted when not set.
            assert "animation_name" not in cmd["params"]
            assert "overwrite" not in cmd["params"]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animation_name": "fade_in",
                    "mode": "in",
                    "length": 0.5,
                    "track_count": 1,
                    "library_created": False,
                    "overwritten": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {
                "op": "preset_fade",
                "params": {
                    "player_path": "/Main/AP",
                    "target_path": "Panel",
                    "mode": "in",
                    "duration": 0.5,
                },
            },
        )
        await task
        assert result.data["animation_name"] == "fade_in"
        assert result.data["undoable"] is True

    async def test_preset_fade_overwrite_forwards(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["overwrite"] is True
            assert cmd["params"]["animation_name"] == "hud_flash"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animation_name": "hud_flash",
                    "mode": "out",
                    "length": 0.25,
                    "track_count": 1,
                    "library_created": False,
                    "overwritten": True,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {
                "op": "preset_fade",
                "params": {
                    "player_path": "/Main/AP",
                    "target_path": "HUD",
                    "mode": "out",
                    "duration": 0.25,
                    "animation_name": "hud_flash",
                    "overwrite": True,
                },
            },
        )
        await task
        assert result.data["overwritten"] is True

    async def test_preset_slide_forwards_direction_and_distance(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_preset_slide"
            assert cmd["params"]["direction"] == "left"
            assert cmd["params"]["mode"] == "in"
            assert cmd["params"]["distance"] == 250.0
            assert cmd["params"]["duration"] == 0.4
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animation_name": "slide_in_left",
                    "direction": "left",
                    "mode": "in",
                    "distance": 250.0,
                    "length": 0.4,
                    "track_count": 1,
                    "library_created": False,
                    "overwritten": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {
                "op": "preset_slide",
                "params": {
                    "player_path": "/Main/AP",
                    "target_path": "Menu",
                    "direction": "left",
                    "mode": "in",
                    "distance": 250.0,
                },
            },
        )
        await task
        assert result.data["direction"] == "left"

    async def test_preset_slide_distance_omitted_when_default(self, mcp_stack):
        """`distance=None` means the plugin picks the 2D/3D default — don't leak it."""
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert "distance" not in cmd["params"]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animation_name": "slide_in_left",
                    "direction": "left",
                    "mode": "in",
                    "distance": 100.0,
                    "length": 0.4,
                    "track_count": 1,
                    "library_created": False,
                    "overwritten": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        await client.call_tool(
            "animation_manage",
            {"op": "preset_slide", "params": {"player_path": "/Main/AP", "target_path": "Menu"}},
        )
        await task

    async def test_preset_shake_forwards_seed_and_frequency(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_preset_shake"
            assert cmd["params"]["seed"] == 42
            assert cmd["params"]["frequency"] == 60.0
            assert cmd["params"]["intensity"] == 8.0
            assert cmd["params"]["duration"] == 0.2
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animation_name": "shake",
                    "length": 0.2,
                    "frequency": 60.0,
                    "intensity": 8.0,
                    "keyframe_count": 13,
                    "track_count": 1,
                    "library_created": False,
                    "overwritten": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {
                "op": "preset_shake",
                "params": {
                    "player_path": "/Main/AP",
                    "target_path": "Camera",
                    "intensity": 8.0,
                    "duration": 0.2,
                    "frequency": 60.0,
                    "seed": 42,
                },
            },
        )
        await task
        assert result.data["keyframe_count"] == 13

    async def test_preset_pulse_forwards_scale_bounds(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "animation_preset_pulse"
            assert cmd["params"]["from_scale"] == 1.0
            assert cmd["params"]["to_scale"] == 1.25
            assert cmd["params"]["duration"] == 0.3
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/AP",
                    "animation_name": "pulse",
                    "from_scale": 1.0,
                    "to_scale": 1.25,
                    "length": 0.3,
                    "track_count": 1,
                    "library_created": False,
                    "overwritten": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "animation_manage",
            {
                "op": "preset_pulse",
                "params": {
                    "player_path": "/Main/AP",
                    "target_path": "Button",
                    "from_scale": 1.0,
                    "to_scale": 1.25,
                    "duration": 0.3,
                },
            },
        )
        await task
        assert result.data["animation_name"] == "pulse"


# ---------------------------------------------------------------------------
# material_create / material_set_param / material_assign / material_apply_*
# ---------------------------------------------------------------------------


class TestMaterialCreateTool:
    async def test_create_standard(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "material_create"
            assert cmd["params"] == {
                "path": "res://materials/red.tres",
                "type": "standard",
                "overwrite": False,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://materials/red.tres",
                    "type": "standard",
                    "class": "StandardMaterial3D",
                    "overwritten": False,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "material_manage", {"op": "create", "params": {"path": "res://materials/red.tres"}}
        )
        await task
        assert result.data["class"] == "StandardMaterial3D"
        assert result.data["undoable"] is False

    async def test_create_shader_forwards_shader_path(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["type"] == "shader"
            assert cmd["params"]["shader_path"] == "res://shaders/pulse.gdshader"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://mat/shader.tres",
                    "type": "shader",
                    "class": "ShaderMaterial",
                    "shader_path": "res://shaders/pulse.gdshader",
                    "overwritten": False,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "material_manage",
            {
                "op": "create",
                "params": {
                    "path": "res://mat/shader.tres",
                    "type": "shader",
                    "shader_path": "res://shaders/pulse.gdshader",
                },
            },
        )
        await task
        assert result.data["shader_path"] == "res://shaders/pulse.gdshader"


class TestMaterialSetParamTool:
    async def test_set_color(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "material_set_param"
            assert cmd["params"]["param"] == "albedo_color"
            assert cmd["params"]["value"] == "#ff0000"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://materials/red.tres",
                    "param": "albedo_color",
                    "value": {"r": 1, "g": 0, "b": 0, "a": 1},
                    "previous_value": {"r": 1, "g": 1, "b": 1, "a": 1},
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "material_manage",
            {
                "op": "set_param",
                "params": {
                    "path": "res://materials/red.tres",
                    "param": "albedo_color",
                    "value": "#ff0000",
                },
            },
        )
        await task
        assert result.data["undoable"] is True


class TestMaterialSetShaderParamTool:
    async def test_set_shader_uniform(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "material_set_shader_param"
            assert cmd["params"]["param"] == "pulse_strength"
            assert cmd["params"]["value"] == 0.75
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://mat/shader.tres",
                    "param": "pulse_strength",
                    "value": 0.75,
                    "previous_value": 0.0,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "material_manage",
            {
                "op": "set_shader_param",
                "params": {
                    "path": "res://mat/shader.tres",
                    "param": "pulse_strength",
                    "value": 0.75,
                },
            },
        )
        await task
        assert result.data["param"] == "pulse_strength"


class TestMaterialAssignTool:
    async def test_assign_resource(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "material_assign"
            assert cmd["params"]["slot"] == "override"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "node_path": "/Main/Box",
                    "property": "material_override",
                    "slot": "override",
                    "resource_path": "res://materials/red.tres",
                    "material_class": "StandardMaterial3D",
                    "material_created": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "material_manage",
            {
                "op": "assign",
                "params": {
                    "node_path": "/Main/Box",
                    "resource_path": "res://materials/red.tres",
                },
            },
        )
        await task
        assert result.data["material_created"] is False


class TestMaterialGetTool:
    async def test_get_material(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "material_get"
            assert cmd["params"] == {"path": "res://materials/red.tres"}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://materials/red.tres",
                    "class": "StandardMaterial3D",
                    "type": "standard",
                    "properties": [
                        {
                            "name": "albedo_color",
                            "type": "Color",
                            "value": {"r": 1, "g": 0, "b": 0, "a": 1},
                        }
                    ],
                    "property_count": 1,
                    "shader_parameters": [],
                    "shader_path": "",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "material_manage", {"op": "get", "params": {"path": "res://materials/red.tres"}}
        )
        await task
        assert result.data["class"] == "StandardMaterial3D"


class TestMaterialListTool:
    async def test_list_materials(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "material_list"
            assert cmd["params"]["root"] == "res://materials"
            assert cmd["params"]["type"] == "StandardMaterial3D"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "materials": [
                        {"path": "res://materials/red.tres", "class": "StandardMaterial3D"},
                    ],
                    "count": 1,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "material_manage",
            {"op": "list", "params": {"root": "res://materials", "type": "StandardMaterial3D"}},
        )
        await task
        assert result.data["count"] == 1


class TestShaderCreateTool:
    async def test_create_dispatch(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "shader_create"
            assert cmd["params"]["resource_path"] == "res://shaders/pulse.gdshader"
            assert cmd["params"]["overwrite"] is False
            assert cmd["params"]["shader_type"] == "spatial"
            assert cmd["params"]["code"].startswith("shader_type spatial;")
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://shaders/pulse.gdshader",
                    "kind": "shader",
                    "shader_type": "spatial",
                    "uniform_count": 1,
                    "overwritten": False,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "material_manage",
            {
                "op": "shader_create",
                "params": {
                    "resource_path": "res://shaders/pulse.gdshader",
                    "code": "shader_type spatial;\nuniform float pulse;\n",
                },
            },
        )
        await task
        assert result.data["kind"] == "shader"
        assert result.data["uniform_count"] == 1

    async def test_parse_failure_preserves_diagnostics(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "shader_create"
            await plugin.send_error(
                cmd["request_id"],
                "INVALID_PARAMS",
                "Shader parse failed; res://shaders/bad.gdshader was not written",
                data={
                    "errors": [
                        {"level": "error", "line": 5, "text": "Expected ';'"}
                    ]
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "material_manage",
            {
                "op": "shader_create",
                "params": {
                    "resource_path": "res://shaders/bad.gdshader",
                    "code": "shader_type spatial;",
                },
            },
            raise_on_error=False,
        )
        await task
        assert result.is_error
        error = result.structured_content["error"]
        assert error["code"] == "INVALID_PARAMS"
        assert error["data"]["errors"][0]["line"] == 5


class TestShaderGetTool:
    async def test_get_dispatch(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "shader_get"
            assert cmd["params"] == {"path": "res://shaders/pulse.gdshader"}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://shaders/pulse.gdshader",
                    "kind": "shader",
                    "shader_type": "canvas_item",
                    "uniform_count": 2,
                    "code": "shader_type canvas_item;\n",
                    "line_count": 2,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "material_manage",
            {"op": "shader_get", "params": {"path": "res://shaders/pulse.gdshader"}},
        )
        await task
        assert result.data["shader_type"] == "canvas_item"
        assert result.data["uniform_count"] == 2


class TestShaderValidateTool:
    async def test_validate_dispatch(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "shader_validate"
            assert cmd["params"]["kind"] == "include"
            assert cmd["params"]["shader_type"] == "spatial"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "valid": True,
                    "kind": "include",
                    "errors": [],
                    "warnings": [],
                    "diagnostics": [],
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "material_manage",
            {
                "op": "shader_validate",
                "params": {"code": "uniform float x;", "kind": "include"},
            },
        )
        await task
        assert result.data["valid"] is True
        assert result.data["kind"] == "include"


class TestShaderPatchTool:
    async def test_patch_dispatch(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "shader_patch"
            assert cmd["params"]["old_text"] == "0.5"
            assert cmd["params"]["new_text"] == "0.9"
            assert cmd["params"]["replace_all"] is True
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://shaders/pulse.gdshader",
                    "kind": "shader",
                    "replacements": 2,
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "material_manage",
            {
                "op": "shader_patch",
                "params": {
                    "path": "res://shaders/pulse.gdshader",
                    "old_text": "0.5",
                    "new_text": "0.9",
                    "replace_all": True,
                },
            },
        )
        await task
        assert result.data["replacements"] == 2


class TestMaterialApplyToNodeTool:
    async def test_apply_inline(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "material_apply_to_node"
            assert cmd["params"]["params"] == {
                "albedo_color": "#00ff00",
                "metallic": 0.5,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "node_path": "/Main/Box",
                    "property": "material_override",
                    "slot": "override",
                    "type": "standard",
                    "class": "StandardMaterial3D",
                    "applied_params": ["albedo_color", "metallic"],
                    "material_created": True,
                    "saved_to": "",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "material_manage",
            {
                "op": "apply_to_node",
                "params": {
                    "node_path": "/Main/Box",
                    "params": {"albedo_color": "#00ff00", "metallic": 0.5},
                },
            },
        )
        await task
        assert "albedo_color" in result.data["applied_params"]


class TestMaterialApplyPresetTool:
    async def test_apply_glass_preset(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "material_apply_preset"
            assert cmd["params"]["preset"] == "glass"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "preset": "glass",
                    "type": "standard",
                    "path": "",
                    "node_path": "/Main/Box",
                    "material_created": True,
                    "assigned": True,
                    "saved_to_disk": False,
                    "undoable": True,
                    "reason": "",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "material_manage",
            {"op": "apply_preset", "params": {"preset": "glass", "node_path": "/Main/Box"}},
        )
        await task
        assert result.data["assigned"] is True


# ---------------------------------------------------------------------------
# particle_create / particle_set_* / particle_apply_preset
# ---------------------------------------------------------------------------


class TestParticleCreateTool:
    async def test_create_gpu_3d(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "particle_create"
            assert cmd["params"] == {
                "parent_path": "/Main",
                "name": "Fire",
                "type": "gpu_3d",
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Fire",
                    "parent_path": "/Main",
                    "name": "Fire",
                    "type": "gpu_3d",
                    "class": "GPUParticles3D",
                    "process_material_created": True,
                    "draw_pass_mesh_created": True,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "particle_manage", {"op": "create", "params": {"parent_path": "/Main", "name": "Fire"}}
        )
        await task
        assert result.data["process_material_created"] is True
        assert result.data["draw_pass_mesh_created"] is True


class TestParticleSetMainTool:
    async def test_set_main_props(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "particle_set_main"
            assert cmd["params"]["properties"]["amount"] == 120
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Fire",
                    "applied": ["amount", "lifetime"],
                    "values": {"amount": 120, "lifetime": 2.0},
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "particle_manage",
            {
                "op": "set_main",
                "params": {
                    "node_path": "/Main/Fire",
                    "properties": {"amount": 120, "lifetime": 2.0},
                },
            },
        )
        await task
        assert result.data["values"]["amount"] == 120


class TestParticleSetProcessTool:
    async def test_color_ramp_forwarded(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "particle_set_process"
            ramp = cmd["params"]["properties"]["color_ramp"]
            assert ramp["stops"][0]["color"] == [1, 1, 1, 1]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Fire",
                    "applied": ["color_ramp"],
                    "values": {"color_ramp": {"type": "GradientTexture1D", "stops": []}},
                    "process_material_created": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "particle_manage",
            {
                "op": "set_process",
                "params": {
                    "node_path": "/Main/Fire",
                    "properties": {
                        "color_ramp": {"stops": [{"time": 0, "color": [1, 1, 1, 1]}]},
                    },
                },
            },
        )
        await task
        assert "color_ramp" in result.data["applied"]


class TestParticleSetDrawPassTool:
    async def test_set_draw_pass_forwards_pass_and_mesh(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "particle_set_draw_pass"
            assert cmd["params"]["pass"] == 2
            assert cmd["params"]["mesh"] == "res://meshes/spark.mesh"
            assert "texture" not in cmd["params"]
            assert "material" not in cmd["params"]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Fire",
                    "pass": 2,
                    "mesh_path": "res://meshes/spark.mesh",
                    "mesh_class": "Mesh",
                    "material_path": "",
                    "draw_pass_mesh_created": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "particle_manage",
            {
                "op": "set_draw_pass",
                "params": {
                    "node_path": "/Main/Fire",
                    "pass_": 2,
                    "mesh": "res://meshes/spark.mesh",
                },
            },
        )
        await task
        assert result.data["pass"] == 2


class TestParticleApplyPresetTool:
    async def test_apply_fire(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "particle_apply_preset"
            assert cmd["params"]["preset"] == "fire"
            assert cmd["params"]["type"] == "gpu_3d"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Fire",
                    "parent_path": "/Main",
                    "name": "Fire",
                    "preset": "fire",
                    "type": "gpu_3d",
                    "class": "GPUParticles3D",
                    "applied_main": ["amount", "lifetime"],
                    "applied_process": ["emission_shape", "color_ramp"],
                    "process_material_created": True,
                    "draw_pass_mesh_created": True,
                    "is_3d": True,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "particle_manage",
            {
                "op": "apply_preset",
                "params": {"parent_path": "/Main", "name": "Fire", "preset": "fire"},
            },
        )
        await task
        assert result.data["process_material_created"] is True
        assert "color_ramp" in result.data["applied_process"]


class TestParticleRestartTool:
    async def test_restart_is_not_undoable(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "particle_restart"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Fire",
                    "undoable": False,
                    "reason": "Restart is a runtime operation",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "particle_manage", {"op": "restart", "params": {"node_path": "/Main/Fire"}}
        )
        await task
        assert result.data["undoable"] is False


class TestParticleGetTool:
    async def test_get_returns_structured_snapshot(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "particle_get"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Fire",
                    "type": "gpu_3d",
                    "class": "GPUParticles3D",
                    "main": {"amount": 80, "lifetime": 1.2},
                    "process": {
                        "class": "ParticleProcessMaterial",
                        "properties": {"emission_shape": 1},
                    },
                    "draw_passes": [
                        {"pass": 1, "mesh_class": "QuadMesh"},
                        {"pass": 2, "mesh_class": ""},
                        {"pass": 3, "mesh_class": ""},
                        {"pass": 4, "mesh_class": ""},
                    ],
                    "texture_path": "",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "particle_manage", {"op": "get", "params": {"node_path": "/Main/Fire"}}
        )
        await task
        assert result.data["main"]["amount"] == 80
        assert result.data["draw_passes"][0]["mesh_class"] == "QuadMesh"


# ---------------------------------------------------------------------------
# camera_*
# ---------------------------------------------------------------------------


class TestCameraCreateTool:
    async def test_create_2d_forwards_params(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "camera_create"
            assert cmd["params"] == {
                "parent_path": "/Main",
                "name": "Cam",
                "type": "2d",
                "make_current": False,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Cam",
                    "parent_path": "/Main",
                    "name": "Cam",
                    "type": "2d",
                    "class": "Camera2D",
                    "current": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "camera_manage", {"op": "create", "params": {"parent_path": "/Main", "name": "Cam"}}
        )
        await task
        assert result.data["class"] == "Camera2D"

    async def test_create_3d_with_make_current(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "camera_create"
            assert cmd["params"]["type"] == "3d"
            assert cmd["params"]["make_current"] is True
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Cam3D",
                    "parent_path": "/Main",
                    "name": "Cam3D",
                    "type": "3d",
                    "class": "Camera3D",
                    "current": True,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "camera_manage",
            {
                "op": "create",
                "params": {
                    "parent_path": "/Main",
                    "name": "Cam3D",
                    "type": "3d",
                    "make_current": True,
                },
            },
        )
        await task
        assert result.data["current"] is True


class TestCameraConfigureTool:
    async def test_zoom_vector_forwarded(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "camera_configure"
            assert cmd["params"]["properties"]["zoom"] == {"x": 2.0, "y": 2.0}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Cam",
                    "type": "2d",
                    "class": "Camera2D",
                    "applied": ["zoom"],
                    "values": {"zoom": {"x": 2.0, "y": 2.0}},
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "camera_manage",
            {
                "op": "configure",
                "params": {
                    "camera_path": "/Main/Cam",
                    "properties": {"zoom": {"x": 2.0, "y": 2.0}},
                },
            },
        )
        await task
        assert "zoom" in result.data["applied"]

    async def test_enum_by_name_forwarded(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["properties"]["keep_aspect"] == "keep_height"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Cam3D",
                    "type": "3d",
                    "class": "Camera3D",
                    "applied": ["keep_aspect"],
                    "values": {"keep_aspect": 1},
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "camera_manage",
            {
                "op": "configure",
                "params": {
                    "camera_path": "/Main/Cam3D",
                    "properties": {"keep_aspect": "keep_height"},
                },
            },
        )
        await task
        assert result.data["applied"] == ["keep_aspect"]


class TestCameraSetLimits2DTool:
    async def test_partial_limits(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "camera_set_limits_2d"
            assert cmd["params"] == {
                "camera_path": "/Main/Cam",
                "left": -500,
                "right": 500,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Cam",
                    "applied": ["limit_left", "limit_right"],
                    "values": {"limit_left": -500, "limit_right": 500},
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "camera_manage",
            {
                "op": "set_limits_2d",
                "params": {"camera_path": "/Main/Cam", "left": -500, "right": 500},
            },
        )
        await task
        assert "limit_left" in result.data["applied"]


class TestCameraSetDamping2DTool:
    async def test_forwards_all_params(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "camera_set_damping_2d"
            params = cmd["params"]
            assert params["position_speed"] == 4.0
            assert params["rotation_speed"] == 3.0
            assert params["drag_margins"] == {"left": 0.2, "right": 0.2}
            assert params["drag_horizontal_enabled"] is True
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Cam",
                    "applied": [
                        "position_smoothing_enabled",
                        "position_smoothing_speed",
                        "rotation_smoothing_enabled",
                        "rotation_smoothing_speed",
                        "drag_horizontal_enabled",
                        "drag_left_margin",
                        "drag_right_margin",
                    ],
                    "values": {},
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "camera_manage",
            {
                "op": "set_damping_2d",
                "params": {
                    "camera_path": "/Main/Cam",
                    "position_speed": 4.0,
                    "rotation_speed": 3.0,
                    "drag_margins": {"left": 0.2, "right": 0.2},
                    "drag_horizontal_enabled": True,
                },
            },
        )
        await task
        assert "position_smoothing_speed" in result.data["applied"]

    async def test_only_position_speed(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            # Only camera_path + position_speed should be forwarded.
            assert cmd["params"] == {
                "camera_path": "/Main/Cam",
                "position_speed": 5.0,
            }
            await plugin.send_response(
                cmd["request_id"],
                {"path": "/Main/Cam", "applied": [], "values": {}, "undoable": True},
            )

        task = asyncio.create_task(respond())
        await client.call_tool(
            "camera_manage",
            {"op": "set_damping_2d", "params": {"camera_path": "/Main/Cam", "position_speed": 5.0}},
        )
        await task


class TestCameraFollow2DTool:
    async def test_forwards_target(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "camera_follow_2d"
            assert cmd["params"] == {
                "camera_path": "/Main/Cam",
                "target_path": "/Main/Player",
                "smoothing_speed": 6.0,
                "zero_transform": True,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Player/Cam",
                    "target_path": "/Main/Player",
                    "reparented": True,
                    "smoothing_speed": 6.0,
                    "zero_transform": True,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "camera_manage",
            {
                "op": "follow_2d",
                "params": {
                    "camera_path": "/Main/Cam",
                    "target_path": "/Main/Player",
                    "smoothing_speed": 6.0,
                },
            },
        )
        await task
        assert result.data["reparented"] is True


class TestCameraGetTool:
    async def test_get_current_via_empty_path(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "camera_get"
            assert cmd["params"] == {"camera_path": ""}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Cam",
                    "type": "2d",
                    "class": "Camera2D",
                    "current": True,
                    "properties": {"zoom": {"x": 2.0, "y": 2.0}},
                    "resolved_via": "current",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("camera_manage", {"op": "get", "params": {}})
        await task
        assert result.data["resolved_via"] == "current"


class TestCameraListTool:
    async def test_list_enumerates(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "camera_list"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "cameras": [
                        {
                            "path": "/Main/Cam2D",
                            "class": "Camera2D",
                            "type": "2d",
                            "current": True,
                        },
                        {
                            "path": "/Main/Cam3D",
                            "class": "Camera3D",
                            "type": "3d",
                            "current": False,
                        },
                    ],
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("camera_manage", {"op": "list", "params": {}})
        await task
        assert len(result.data["cameras"]) == 2


class TestCameraCheckFramingTool:
    async def test_check_framing_round_trips_with_scene_and_session_pins(self, mcp_stack):
        client, plugin = mcp_stack
        params = {
            "camera_path": "/Main/Cam",
            "target_paths": ["/Main/Target"],
            "scene_file": "res://main.tscn",
        }
        data = {
            "camera_path": "/Main/Cam",
            "projection": "orthogonal",
            "viewport_size": {"x": 400.0, "y": 200.0},
            "targets": [
                {
                    "path": "/Main/Target",
                    "status": "possible_overlap",
                    "outside_planes": [],
                    "crossed_planes": ["top"],
                },
            ],
        }

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "camera_check_framing"
            assert cmd["params"] == params
            await plugin.send_response(cmd["request_id"], data)

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "camera_manage",
            {"op": "check_framing", "params": params, "session_id": plugin.session_id},
        )
        await task
        assert result.data == data


class TestCameraApplyPresetTool:
    async def test_topdown_2d(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "camera_apply_preset"
            assert cmd["params"]["preset"] == "topdown_2d"
            assert cmd["params"]["make_current"] is True
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Cam",
                    "parent_path": "/Main",
                    "name": "Cam",
                    "preset": "topdown_2d",
                    "type": "2d",
                    "class": "Camera2D",
                    "applied": ["zoom", "anchor_mode", "position_smoothing_enabled"],
                    "current": True,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "camera_manage",
            {
                "op": "apply_preset",
                "params": {
                    "parent_path": "/Main",
                    "name": "Cam",
                    "preset": "topdown_2d",
                },
            },
        )
        await task
        assert result.data["preset"] == "topdown_2d"
        assert result.data["current"] is True

    async def test_overrides_forwarded(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["overrides"] == {"zoom": {"x": 3.0, "y": 3.0}}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Cam",
                    "parent_path": "/Main",
                    "name": "Cam",
                    "preset": "topdown_2d",
                    "type": "2d",
                    "class": "Camera2D",
                    "applied": ["zoom"],
                    "current": True,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        await client.call_tool(
            "camera_manage",
            {
                "op": "apply_preset",
                "params": {
                    "parent_path": "/Main",
                    "name": "Cam",
                    "preset": "topdown_2d",
                    "overrides": {"zoom": {"x": 3.0, "y": 3.0}},
                },
            },
        )
        await task


# audio_player_create / audio_player_set_stream / audio_play / audio_stop / audio_list
# ---------------------------------------------------------------------------


class TestAudioPlayerCreateTool:
    async def test_create_3d(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "audio_player_create"
            assert cmd["params"] == {
                "parent_path": "/Main",
                "name": "Footsteps",
                "type": "3d",
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Footsteps",
                    "parent_path": "/Main",
                    "name": "Footsteps",
                    "type": "3d",
                    "class": "AudioStreamPlayer3D",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "audio_manage",
            {
                "op": "player_create",
                "params": {"parent_path": "/Main", "name": "Footsteps", "type": "3d"},
            },
        )
        await task
        assert result.data["class"] == "AudioStreamPlayer3D"
        assert result.data["undoable"] is True


class TestAudioPlayerSetStreamTool:
    async def test_set_stream_forwards_path(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "audio_player_set_stream"
            assert cmd["params"] == {
                "player_path": "/Main/Footsteps",
                "stream_path": "res://sfx/step.ogg",
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/Footsteps",
                    "stream_path": "res://sfx/step.ogg",
                    "stream_class": "AudioStreamOggVorbis",
                    "duration_seconds": 0.42,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "audio_manage",
            {
                "op": "player_set_stream",
                "params": {"player_path": "/Main/Footsteps", "stream_path": "res://sfx/step.ogg"},
            },
        )
        await task
        assert result.data["stream_class"] == "AudioStreamOggVorbis"
        assert result.data["duration_seconds"] == 0.42


class TestAudioPlayerSetPlaybackTool:
    async def test_partial_update_omits_none_fields(self, mcp_stack):
        """Only fields the caller passes should end up on the wire."""
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "audio_player_set_playback"
            assert cmd["params"] == {"player_path": "/Main/Music", "volume_db": -3.0}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/Music",
                    "applied": ["volume_db"],
                    "values": {"volume_db": -3.0},
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "audio_manage",
            {
                "op": "player_set_playback",
                "params": {"player_path": "/Main/Music", "volume_db": -3.0},
            },
        )
        await task
        assert result.data["applied"] == ["volume_db"]


class TestAudioPlayTool:
    async def test_play_is_runtime_only(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "audio_play"
            assert cmd["params"] == {
                "player_path": "/Main/Footsteps",
                "from_position": 0.0,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/Footsteps",
                    "from_position": 0.0,
                    "playing": True,
                    "undoable": False,
                    "reason": "Runtime playback state — not saved with scene",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "audio_manage", {"op": "play", "params": {"player_path": "/Main/Footsteps"}}
        )
        await task
        assert result.data["undoable"] is False
        assert result.data["playing"] is True


class TestAudioStopTool:
    async def test_stop(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "audio_stop"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "player_path": "/Main/Footsteps",
                    "playing": False,
                    "undoable": False,
                    "reason": "Runtime playback state — not saved with scene",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "audio_manage", {"op": "stop", "params": {"player_path": "/Main/Footsteps"}}
        )
        await task
        assert result.data["playing"] is False


class TestAudioListTool:
    async def test_list_returns_streams(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "audio_list"
            assert cmd["params"] == {"root": "res://", "include_duration": True}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "root": "res://",
                    "streams": [
                        {
                            "path": "res://sfx/click.ogg",
                            "class": "AudioStreamOggVorbis",
                            "duration_seconds": 0.1,
                        }
                    ],
                    "count": 1,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool("audio_manage", {"op": "list", "params": {}})
        await task
        assert result.data["count"] == 1
        assert result.data["streams"][0]["class"] == "AudioStreamOggVorbis"


# ---------------------------------------------------------------------------
# control_draw_recipe
# ---------------------------------------------------------------------------


class TestControlDrawRecipeTool:
    async def test_forwards_ops_and_clear_existing(self, mcp_stack):
        client, plugin = mcp_stack

        ops = [
            {"draw": "line", "from": [0, 0], "to": [18, 0], "color": "#00eaff", "width": 2},
            {"draw": "line", "from": [0, 0], "to": [0, 18], "color": "#00eaff", "width": 2},
        ]

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "control_draw_recipe"
            assert cmd["params"]["path"] == "/Main/HUD/Panel"
            assert cmd["params"]["ops"] == ops
            assert cmd["params"]["clear_existing"] is True
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/HUD/Panel",
                    "ops_count": 2,
                    "script_attached": True,
                    "script_replaced": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "ui_manage",
            {"op": "draw_recipe", "params": {"path": "/Main/HUD/Panel", "ops": ops}},
        )
        await task
        assert result.data["ops_count"] == 2
        assert result.data["undoable"] is True
        assert result.data["script_attached"] is True

    async def test_clear_existing_false_forwarded(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["clear_existing"] is False
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Foo",
                    "ops_count": 0,
                    "script_attached": False,
                    "script_replaced": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        await client.call_tool(
            "ui_manage",
            {"op": "draw_recipe", "params": {"path": "/Foo", "ops": [], "clear_existing": False}},
        )
        await task

    async def test_json_coerced_ops_accepted_as_string(self, mcp_stack):
        """Some MCP clients stringify list[dict] args; JsonCoerced handles it."""
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["params"]["ops"] == [
                {"draw": "circle", "center": [5, 5], "radius": 3, "color": "red"}
            ]
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Foo",
                    "ops_count": 1,
                    "script_attached": True,
                    "script_replaced": False,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        await client.call_tool(
            "ui_manage",
            {
                "op": "draw_recipe",
                "params": {
                    "path": "/Foo",
                    "ops": '[{"draw":"circle","center":[5,5],"radius":3,"color":"red"}]',
                },
            },
        )
        await task


# ---------------------------------------------------------------------------
# *_manage with stringified params (#206)
# ---------------------------------------------------------------------------


class TestManageRollupAcceptsStringifiedParams:
    async def test_scene_manage_with_stringified_params(self, mcp_stack):
        """Cline-style stringified params dict reaches the handler intact."""
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "get_open_scenes"
            await plugin.send_response(
                cmd["request_id"],
                {"scenes": ["res://main.tscn"], "current": "res://main.tscn"},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "scene_manage",
            {"op": "get_roots", "params": "{}"},
        )
        await task

        assert result.data["current"] == "res://main.tscn"

    async def test_scene_manage_with_stringified_params_carrying_values(self, mcp_stack):
        """Stringified params with real keys land in the underlying handler."""
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "create_scene"
            assert cmd["params"]["path"] == "res://demo.tscn"
            assert cmd["params"]["root_type"] == "Node3D"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "res://demo.tscn",
                    "root_type": "Node3D",
                    "root_name": "demo",
                    "undoable": False,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "scene_manage",
            {
                "op": "create",
                "params": '{"path": "res://demo.tscn", "root_type": "Node3D"}',
            },
        )
        await task

        assert result.data["path"] == "res://demo.tscn"


class TestTilemapAndTilesetManageRollups:
    async def test_tilemap_manage_set_cell_dispatches_plugin_command(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "tilemap_set_cell"
            assert cmd["params"] == {
                "path": "/Main/Ground",
                "source_id": 2,
                "atlas_col": 1,
                "atlas_row": 3,
                "map_x": 8,
                "map_y": 9,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Ground",
                    "map_x": 8,
                    "map_y": 9,
                    "source_id": 2,
                    "atlas_col": 1,
                    "atlas_row": 3,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "tilemap_manage",
            {
                "op": "tilemap_set_cell",
                "params": {
                    "path": "/Main/Ground",
                    "source_id": 2,
                    "atlas_col": 1,
                    "atlas_row": 3,
                    "map_x": 8,
                    "map_y": 9,
                },
            },
        )
        await task

        assert result.data["map_x"] == 8
        assert result.data["map_y"] == 9
        assert result.data["undoable"] is True

    async def test_tileset_manage_get_atlas_image_dispatches_plugin_command(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "tileset_get_atlas_image"
            assert cmd["params"] == {
                "tileset_path": "res://tilesets/atlas.tres",
                "source_id": 7,
                "max_size": 128,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "image_base64": "aGVsbG8=",
                    "width": 128,
                    "height": 64,
                    "original_width": 512,
                    "original_height": 256,
                    "format": "png",
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "tileset_manage",
            {
                "op": "tileset_get_atlas_image",
                "params": {
                    "tileset_path": "res://tilesets/atlas.tres",
                    "source_id": 7,
                    "max_size": 128,
                },
            },
        )
        await task

        assert result.data["format"] == "png"
        assert result.data["width"] == 128
        assert result.data["original_width"] == 512


class TestGridmapAndCsgManageRollups:
    async def test_gridmap_manage_set_item_dispatches_plugin_command(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "gridmap_set_item"
            assert cmd["params"] == {
                "path": "/Main/Terrain",
                "item": 3,
                "map_x": 1,
                "map_y": 2,
                "map_z": 0,
                "orientation": 9,
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "map_x": 1,
                    "map_y": 2,
                    "map_z": 0,
                    "item": 3,
                    "orientation": 9,
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "gridmap_manage",
            {
                "op": "gridmap_set_item",
                "params": {
                    "path": "/Main/Terrain",
                    "item": 3,
                    "map_x": 1,
                    "map_y": 2,
                    "map_z": 0,
                    "orientation": 9,
                },
            },
        )
        await task

        assert result.data["map_x"] == 1
        assert result.data["map_y"] == 2
        assert result.data["map_z"] == 0
        assert result.data["item"] == 3
        assert result.data["undoable"] is True

    async def test_gridmap_manage_set_item_preserves_envelope_readiness(self, mcp_stack):
        """An explicit envelope-level readiness in the plugin response must
        survive the server pipeline (per-envelope self-heal may not clobber
        it), for the new gridmap commands.
        """
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "gridmap_set_item"
            await plugin.send_response(
                cmd["request_id"],
                {
                    "map_x": 1,
                    "map_y": 2,
                    "map_z": 0,
                    "item": 3,
                    "orientation": 0,
                    "undoable": True,
                },
                readiness="importing",
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "gridmap_manage",
            {
                "op": "gridmap_set_item",
                "params": {
                    "path": "/Main/Terrain",
                    "item": 3,
                    "map_x": 1,
                    "map_y": 2,
                    "map_z": 0,
                },
            },
        )
        await task

        assert result.data["item"] == 3

        sessions = await client.call_tool("session_manage", {"op": "list"})
        assert sessions.data["sessions"][0]["readiness"] == "importing"

    async def test_gridmap_manage_list_library_items_dispatches_plugin_command(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "gridmap_list_library_items"
            assert cmd["params"] == {"path": "/Main/Terrain"}
            await plugin.send_response(
                cmd["request_id"],
                {
                    "library": "res://libraries/ruins.tres",
                    "items": [{"item": 0, "name": "Wall", "mesh": "res://meshes/wall.glb"}],
                    "count": 1,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "gridmap_manage",
            {
                "op": "gridmap_list_library_items",
                "params": {"path": "/Main/Terrain"},
            },
        )
        await task

        assert result.data["count"] == 1
        assert result.data["items"][0]["item"] == 0

    async def test_csg_manage_create_dispatches_plugin_command(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "csg_create"
            assert cmd["params"] == {
                "parent_path": "/Main",
                "name": "Cave",
                "shape": "sphere",
                "operation": "subtraction",
            }
            await plugin.send_response(
                cmd["request_id"],
                {
                    "path": "/Main/Cave",
                    "name": "Cave",
                    "shape": "sphere",
                    "operation": "subtraction",
                    "undoable": True,
                },
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "csg_manage",
            {
                "op": "csg_create",
                "params": {
                    "parent_path": "/Main",
                    "name": "Cave",
                    "shape": "sphere",
                    "operation": "subtraction",
                },
            },
        )
        await task

        assert result.data["path"] == "/Main/Cave"
        assert result.data["operation"] == "subtraction"
        assert result.data["undoable"] is True

    async def test_csg_manage_set_operation_dispatches_plugin_command(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            cmd = await plugin.recv_command()
            assert cmd["command"] == "csg_set_operation"
            assert cmd["params"] == {
                "path": "/Main/Cave",
                "operation": "union",
            }
            await plugin.send_response(
                cmd["request_id"],
                {"operation": "union", "undoable": True},
            )

        task = asyncio.create_task(respond())
        result = await client.call_tool(
            "csg_manage",
            {
                "op": "csg_set_operation",
                "params": {"path": "/Main/Cave", "operation": "union"},
            },
        )
        await task

        assert result.data["operation"] == "union"
        assert result.data["undoable"] is True


# ---------------------------------------------------------------------------
# *_manage op typo "Did you mean" hint (#211)
# ---------------------------------------------------------------------------


class TestManageRollupHintsOnOpTypo:
    async def test_op_typo_surfaces_did_you_mean_message(self, mcp_stack):
        """Typo'd op hits the middleware hint, not the raw Pydantic enum dump."""
        from fastmcp.exceptions import ToolError

        client, _plugin = mcp_stack

        with pytest.raises(ToolError) as info:
            await client.call_tool(
                "node_manage",
                {"op": "get_childen", "params": {"path": "/Main"}},
            )

        msg = str(info.value)
        assert "'get_childen'" in msg
        assert "did you mean" in msg.lower()
        assert "'get_children'" in msg


async def test_resource_set_properties_public_mcp_dispatch(mcp_stack):
    client, plugin = mcp_stack
    properties = {"background_energy_multiplier": 2.0}

    async def respond():
        command = await plugin.recv_command()
        assert command["command"] == "set_resource_properties"
        assert command["params"] == {"path": "res://environment.tres", "properties": properties}
        await plugin.send_response(command["request_id"], {
            "path": "res://environment.tres", "properties_applied": 1,
            "live_refreshed": True, "undoable": False,
        })

    task = asyncio.create_task(respond())
    result = await client.call_tool("resource_manage", {
        "op": "set_properties",
        "params": {"path": "res://environment.tres", "properties": properties},
    })
    await task
    assert result.data["path"] == "res://environment.tres"
    assert result.data["properties_applied"] == 1
    assert result.data["live_refreshed"] is True
    assert result.data["undoable"] is False


async def test_sprite_import_public_mcp_dispatch(mcp_stack):
    client, plugin = mcp_stack
    params = {"path": "res://hero.png", "frames": 4, "animation": "run", "node_path": "/Main/Hero"}

    async def respond():
        command = await plugin.recv_command()
        assert command["command"] == "import_sprite"
        assert command["params"] == params | {
            "fps": 8.0, "loop": True, "sprite_frames_path": "", "overwrite": False,
        }
        await plugin.send_response(command["request_id"], {
            "path": "res://hero.png", "animation": "run", "undoable": False,
        })

    task = asyncio.create_task(respond())
    result = await client.call_tool("resource_manage", {"op": "sprite_import", "params": params})
    await task
    assert result.data["path"] == "res://hero.png"
    assert result.data["animation"] == "run"


@pytest.mark.parametrize(
    ("tool", "operation", "command_name", "params", "defaults"),
    [
        (
            "resource_manage", "sprite_frames_create", "create_sprite_frames",
            {"resource_path": "res://frames.tres", "animations": [{"name": "idle", "frames": []}]},
            {"overwrite": False},
        ),
        (
            "tileset_manage", "tileset_create_atlas", "tileset_create_atlas",
            {"resource_path": "res://tiles.tres", "texture_path": "res://atlas.png",
             "tile_size": {"x": 16, "y": 16}, "tiles": [{"coords": {"x": 0, "y": 0}}]},
            {"source_id": 0, "margins": {"x": 0, "y": 0},
             "separation": {"x": 0, "y": 0}, "overwrite": False},
        ),
    ],
)
async def test_explicit_resource_builders_public_mcp_dispatch(
    mcp_stack, tool, operation, command_name, params, defaults
):
    client, plugin = mcp_stack

    async def respond():
        command = await plugin.recv_command()
        assert command["command"] == command_name
        assert command["params"] == params | defaults
        await plugin.send_response(command["request_id"], {
            "resource_path": params["resource_path"], "undoable": False,
        })

    task = asyncio.create_task(respond())
    result = await client.call_tool(tool, {"op": operation, "params": params})
    await task
    assert result.data["resource_path"] == params["resource_path"]
    assert result.data["undoable"] is False


class TestImportSettingsTools:
    @pytest.mark.parametrize(
        "op,params,response",
        [
            (
                "import_get",
                {"path": "res://sound.wav"},
                {
                    "path": "res://sound.wav",
                    "options": {"edit/loop_mode": 0},
                    "schema_source": "stored_import_config",
                    "revision": "prior",
                },
            ),
            (
                "import_set",
                {
                    "path": "res://sound.wav",
                    "options": {"edit/loop_mode": 2},
                    "reimport": False,
                    "expected_revision": "prior",
                },
                {
                    "settings_committed": True,
                    "import_attempted": False,
                    "import_pending": True,
                    "revision": "new",
                },
            ),
        ],
    )
    async def test_round_trip(self, mcp_stack, op, params, response):
        client, plugin = mcp_stack

        async def respond():
            command = await plugin.recv_command()
            assert command["command"] == op
            assert command["params"] == params
            await plugin.send_response(command["request_id"], response)

        task = asyncio.create_task(respond())
        result = await client.call_tool("filesystem_manage", {"op": op, "params": params})
        await task
        assert result.data == response

    async def test_committed_import_failure_is_visible(self, mcp_stack):
        client, plugin = mcp_stack

        async def respond():
            command = await plugin.recv_command()
            await plugin.send_error(
                command["request_id"],
                "INTERNAL_ERROR",
                "Native import failed",
                data={"settings_committed": True, "import_valid": False, "import_attempted": True},
            )

        task = asyncio.create_task(respond())
        with pytest.raises(Exception, match="settings_committed.*True"):
            await client.call_tool(
                "filesystem_manage",
                {
                    "op": "import_set",
                    "params": {
                        "path": "res://sound.wav",
                        "options": {"edit/loop_mode": 2},
                    },
                },
            )
        await task
