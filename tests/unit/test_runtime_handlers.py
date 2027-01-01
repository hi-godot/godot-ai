"""Unit tests for the direct runtime adapter and shared handlers."""

from __future__ import annotations

import asyncio
import re
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace

import pytest

from godot_ai import runtime_info
from godot_ai.godot_client.client import GodotCommandError
from godot_ai.handlers import _readiness as readiness_gate
from godot_ai.handlers import animation as animation_handlers
from godot_ai.handlers import api as api_handlers
from godot_ai.handlers import audio as audio_handlers
from godot_ai.handlers import autoload as autoload_handlers
from godot_ai.handlers import batch as batch_handlers
from godot_ai.handlers import camera as camera_handlers
from godot_ai.handlers import client as client_handlers
from godot_ai.handlers import control as control_handlers
from godot_ai.handlers import curve as curve_handlers
from godot_ai.handlers import editor as editor_handlers
from godot_ai.handlers import environment as environment_handlers
from godot_ai.handlers import filesystem as filesystem_handlers
from godot_ai.handlers import game as game_handlers
from godot_ai.handlers import input_map as input_map_handlers
from godot_ai.handlers import material as material_handlers
from godot_ai.handlers import navigation as navigation_handlers
from godot_ai.handlers import node as node_handlers
from godot_ai.handlers import particle as particle_handlers
from godot_ai.handlers import physics_shape as physics_shape_handlers
from godot_ai.handlers import project as project_handlers
from godot_ai.handlers import resource as resource_handlers
from godot_ai.handlers import scene as scene_handlers
from godot_ai.handlers import script as script_handlers
from godot_ai.handlers import session as session_handlers
from godot_ai.handlers import signal as signal_handlers
from godot_ai.handlers import testing as testing_handlers
from godot_ai.handlers import texture as texture_handlers
from godot_ai.handlers import theme as theme_handlers
from godot_ai.handlers import ui as ui_handlers
from godot_ai.protocol.errors import ErrorCode
from godot_ai.runtime.direct import DirectRuntime
from godot_ai.sessions.registry import Session, SessionRegistry


@pytest.fixture(autouse=True)
def _no_importing_hold(monkeypatch):
    """Zero out the #651 stage-2 bounded importing hold for this module.

    The ``*_requires_writable`` tests pin ``live_readiness = "importing"``
    permanently, so with the production ~8s cap each would sleep out the
    full hold before rejecting. They assert gate *wiring* (handler calls
    ``require_writable_async`` and the rejection surfaces), not hold
    timing — the hold's own semantics are covered with a fake clock in
    test_readiness.py."""
    monkeypatch.setattr(readiness_gate, "_IMPORTING_HOLD_CAP_SECONDS", 0.0)


class StubClient:
    def __init__(self):
        self.calls: list[dict] = []
        ## What the probe in `require_writable_async` should observe as
        ## the editor's live readiness. Tests that exercise the gating
        ## behavior with a blocking cached state must set this to match
        ## the cached value (otherwise the probe heals the cache and the
        ## write incorrectly slips through).
        self.live_readiness: str = "ready"

    async def send(
        self,
        command: str,
        params: dict | None = None,
        session_id: str | None = None,
        timeout: float = 5.0,
        hint_policy=None,
    ) -> dict:
        self.calls.append(
            {
                "command": command,
                "params": params,
                "session_id": session_id,
                "timeout": timeout,
                "hint_policy": hint_policy,
            }
        )
        if command == "quit_editor":
            return {"status": "quitting", "message": "Editor quit initiated"}
        if command == "get_logs":
            params_dict = params or {}
            source = params_dict.get("source", "plugin")
            include_details = bool(params_dict.get("include_details", False))
            if source == "game":
                req_offset = int(params_dict.get("offset", 0))
                req_count = int(params_dict.get("count", 50))
                ## Mirror the plugin's get_run_page: the ring retains
                ## prior-run lines keyed by run_id, and the requested run
                ## is echoed back as `run_id` (unknown ids page empty).
                current_run_id = "rstub"
                retained_runs = {
                    "rstub": [f"game {i}" for i in range(5)],
                    "rprev": ["prev 0", "prev 1"],
                }
                since_run_id = str(params_dict.get("since_run_id") or "")
                target_run_id = since_run_id or current_run_id
                all_entries = [
                    {"source": "game", "level": "info", "text": text}
                    for text in retained_runs.get(target_run_id, [])
                ]
                if include_details:
                    for entry in all_entries:
                        entry["details"] = {
                            "code": entry["text"],
                            "rationale": "",
                            "error_type": 0,
                            "error_type_name": "error",
                            "source": {"path": "", "line": 0, "function": ""},
                            "resolved": {"path": "", "line": 0, "function": ""},
                            "frames": [],
                        }
                page = all_entries[req_offset : req_offset + req_count]
                response = {
                    "source": "game",
                    "lines": page,
                    "total_count": len(all_entries),
                    "returned_count": len(page),
                    "offset": req_offset,
                    "run_id": target_run_id,
                    "current_run_id": current_run_id,
                    "is_running": True,
                    "dropped_count": 0,
                    "stale_run_id": bool(since_run_id) and since_run_id != current_run_id,
                }
                return response
            if source == "editor":
                req_offset = int(params_dict.get("offset", 0))
                req_count = int(params_dict.get("count", 50))
                req_since_cursor = params_dict.get("since_cursor")
                all_entries = [
                    {
                        "source": "editor",
                        "level": "error",
                        "text": f"editor err {i}",
                        "path": f"res://script_{i}.gd",
                        "line": 10 + i,
                        "function": "_ready",
                    }
                    for i in range(3)
                ]
                if include_details:
                    for entry in all_entries:
                        entry["details"] = {
                            "code": entry["text"],
                            "rationale": "",
                            "error_type": 2,
                            "error_type_name": "script",
                            "source": {
                                "path": "core/variant/variant_utility.cpp",
                                "line": 1000,
                                "function": "push_error",
                            },
                            "resolved": {
                                "path": entry["path"],
                                "line": entry["line"],
                                "function": entry["function"],
                            },
                            "frames": [
                                {
                                    "path": entry["path"],
                                    "line": entry["line"],
                                    "function": entry["function"],
                                }
                            ],
                        }
                if req_since_cursor is not None:
                    start = min(max(int(req_since_cursor), 0), len(all_entries))
                    page = all_entries[start : start + req_count]
                    return {
                        "source": "editor",
                        "lines": page,
                        "total_count": len(all_entries),
                        "returned_count": len(page),
                        "offset": 0,
                        "dropped_count": 0,
                        "cursor": int(req_since_cursor),
                        "oldest_cursor": 0,
                        "next_cursor": start + len(page),
                        "appended_total": len(all_entries),
                        "truncated": False,
                        "has_more": start + len(page) < len(all_entries),
                    }
                page = all_entries[req_offset : req_offset + req_count]
                return {
                    "source": "editor",
                    "lines": page,
                    "total_count": len(all_entries),
                    "returned_count": len(page),
                    "offset": req_offset,
                    "dropped_count": 0,
                    "next_cursor": len(all_entries),
                    "appended_total": len(all_entries),
                }
            if source == "all":
                return {
                    "source": "all",
                    "lines": [
                        {"source": "plugin", "level": "info", "text": "p0"},
                        {
                            "source": "editor",
                            "level": "error",
                            "text": "ed-err",
                            "path": "res://foo.gd",
                            "line": 7,
                            "function": "_init",
                        },
                        {"source": "game", "level": "warn", "text": "g0"},
                    ],
                    "total_count": 3,
                    "returned_count": 3,
                    "offset": 0,
                    "run_id": "rstub",
                    "is_running": True,
                    "dropped_count": 0,
                }
            return {
                "lines": [
                    {"source": "plugin", "level": "info", "text": f"line {i}"} for i in range(6)
                ]
            }
        if command == "game_command":
            return {
                "source": "game",
                "op": params.get("op", ""),
                "params": params.get("params", {}),
            }
        if command == "get_project_setting":
            key = params["key"] if params else ""
            return {"key": key, "value": f"value:{key}"}
        if command == "set_project_setting":
            key = params.get("key", "")
            value = params.get("value")
            return {
                "key": key,
                "value": value,
                "old_value": None,
                "type": type(value).__name__,
                "undoable": False,
            }
        if command == "set_main_scene":
            return {
                "key": "application/run/main_scene",
                "path": params.get("path", ""),
                "old_value": "res://old.tscn",
                "undoable": False,
            }
        if command == "get_editor_state":
            return {
                "current_scene": "res://main.tscn",
                "project_name": "TestProject",
                "is_playing": self.live_readiness == "playing",
                "godot_version": "4.4.1",
                "readiness": self.live_readiness,
            }
        if command == "get_selection":
            return {"selected": ["/Main/Camera3D"]}
        if command == "get_scene_tree":
            all_nodes = [{"name": f"Node{i}", "type": "Node3D"} for i in range(3)]
            offset = max(0, int((params or {}).get("offset", 0)))
            limit = int((params or {}).get("limit", 100))
            nodes = all_nodes[offset:] if limit <= 0 else all_nodes[offset : offset + limit]
            return {
                "nodes": nodes,
                "total_count": len(all_nodes),
                "offset": offset,
                "limit": limit,
                "has_more": limit > 0 and offset + limit < len(all_nodes),
            }
        if command == "get_open_scenes":
            return {"scenes": ["res://main.tscn"], "current": "res://main.tscn"}
        if command == "find_nodes":
            return {"nodes": [{"name": "Player", "type": "CharacterBody3D"}]}
        if command == "create_node":
            return {"path": "/Main/NewNode", "type": params.get("type", "Node")}
        if command == "get_node_properties":
            return {"properties": [{"name": "position", "value": "(0, 0, 0)"}]}
        if command == "get_children":
            return {"children": [{"name": "Child1", "type": "Node3D"}]}
        if command == "get_groups":
            return {"groups": ["enemies"]}
        if command == "delete_node":
            return {"path": params.get("path", ""), "undoable": True}
        if command == "reparent_node":
            return {
                "path": "/Main/World/" + params.get("path", "").split("/")[-1],
                "old_parent": "/Main",
                "new_parent": params.get("new_parent", ""),
                "undoable": True,
            }
        if command == "set_property":
            return {
                "path": params.get("path", ""),
                "property": params.get("property", ""),
                "value": params.get("value"),
                "old_value": "old",
                "undoable": True,
            }
        if command == "duplicate_node":
            return {
                "path": params.get("path", "") + "2",
                "original_path": params.get("path", ""),
                "name": params.get("name", "Dup"),
                "type": "Node3D",
                "undoable": True,
            }
        if command == "rename_node":
            path = params.get("path", "")
            new_name = params.get("new_name", "")
            parent = "/".join(path.split("/")[:-1]) if "/" in path else ""
            return {
                "path": f"{parent}/{new_name}" if parent else f"/{new_name}",
                "old_path": path,
                "name": new_name,
                "old_name": path.split("/")[-1],
                "undoable": True,
            }
        if command == "move_node":
            return {
                "path": params.get("path", ""),
                "old_index": 0,
                "new_index": params.get("index", 0),
                "undoable": True,
            }
        if command == "add_to_group":
            return {
                "path": params.get("path", ""),
                "group": params.get("group", ""),
                "undoable": True,
            }
        if command == "remove_from_group":
            return {
                "path": params.get("path", ""),
                "group": params.get("group", ""),
                "undoable": True,
            }
        if command == "set_selection":
            paths = params.get("paths", [])
            return {"selected": paths, "not_found": [], "count": len(paths)}
        if command == "create_scene":
            return {
                "path": params.get("path", ""),
                "root_type": params.get("root_type", "Node3D"),
                "root_name": params.get("root_name") or "new_scene",
                "undoable": False,
            }
        if command == "get_resource_info":
            return {
                "type": params.get("type", ""),
                "parent_class": "Resource",
                "can_instantiate": True,
                "is_abstract": False,
                "properties": [{"name": "size", "type": "Vector3", "hint": 0, "usage": 4}],
                "property_count": 1,
            }
        if command == "get_class_info":
            return {
                "class_name": params.get("class_name", ""),
                "parent_class": "PhysicsBody3D",
                "inheritance_chain": ["CharacterBody3D", "PhysicsBody3D", "Node"],
                "properties": [],
                "methods": [],
                "signals": [],
                "enums": [],
                "constants": [],
            }
        if command == "open_scene":
            return {"path": params.get("path", ""), "undoable": False}
        if command == "save_scene":
            return {"path": "res://main.tscn", "undoable": False}
        if command == "save_scene_as":
            return {"path": params.get("path", ""), "undoable": False}
        if command == "close_scene":
            return {"path": params.get("path", ""), "undoable": False}
        if command == "search_filesystem":
            return {"files": [{"path": f"res://file_{i}.gd"} for i in range(3)]}
        if command == "run_tests":
            return {
                "passed": 5,
                "failed": 0,
                "total": 5,
                "duration_ms": 12,
                "suites_run": ["scene", "node"],
                "suite_count": 2,
            }
        if command == "get_test_results":
            return {
                "passed": 5,
                "failed": 0,
                "total": 5,
                "duration_ms": 12,
                "suites_run": ["scene", "node"],
                "suite_count": 2,
            }
        if command == "configure_client":
            return {"status": "ok", "client": params.get("client", "")}
        if command == "remove_client":
            return {"status": "ok", "client": params.get("client", "")}
        if command == "check_client_status":
            return {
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
            }
        if command == "patch_script":
            return {
                "path": params.get("path", ""),
                "replacements": 1,
                "size": 100,
                "old_size": 90,
                "undoable": False,
            }
        if command == "create_script":
            return {
                "path": params.get("path", ""),
                "size": len(params.get("content", "")),
                "undoable": False,
            }
        if command == "read_script":
            return {
                "path": params.get("path", ""),
                "content": "extends Node\n",
                "size": 14,
                "line_count": 2,
            }
        if command == "attach_script":
            return {
                "path": params.get("path", ""),
                "script_path": params.get("script_path", ""),
                "had_previous_script": False,
                "undoable": True,
            }
        if command == "detach_script":
            return {
                "path": params.get("path", ""),
                "removed_script": "res://old.gd",
                "undoable": True,
            }
        if command == "find_symbols":
            return {
                "path": params.get("path", ""),
                "class_name": "MyClass",
                "extends": "Node3D",
                "functions": [{"name": "_ready", "line": 5}],
                "signals": ["died"],
                "exports": [{"name": "speed", "line": 3}],
                "function_count": 1,
                "signal_count": 1,
                "export_count": 1,
            }
        if command == "search_resources":
            return {
                "resources": [
                    {"path": f"res://resource_{i}.tres", "type": "Material"} for i in range(4)
                ]
            }
        if command == "load_resource":
            return {
                "path": params.get("path", ""),
                "type": "StandardMaterial3D",
                "properties": [
                    {
                        "name": "albedo_color",
                        "type": "Color",
                        "value": {"r": 1, "g": 1, "b": 1, "a": 1},
                    }
                ],
                "property_count": 1,
            }
        if command == "assign_resource":
            return {
                "path": params.get("path", ""),
                "property": params.get("property", ""),
                "resource_path": params.get("resource_path", ""),
                "resource_type": "StandardMaterial3D",
                "undoable": True,
            }
        if command == "curve_set_points":
            if params.get("resource_path"):
                return {
                    "resource_path": params["resource_path"],
                    "curve_class": "Curve3D",
                    "point_count": len(params.get("points", [])),
                    "undoable": False,
                    "reason": "File save is persistent; edit the .tres file manually to revert",
                }
            return {
                "path": params.get("path", ""),
                "property": params.get("property", ""),
                "curve_class": "Curve3D",
                "point_count": len(params.get("points", [])),
                "undoable": True,
            }
        if command == "gradient_texture_create":
            if params.get("resource_path"):
                return {
                    "resource_path": params["resource_path"],
                    "texture_class": "GradientTexture2D",
                    "gradient_class": "Gradient",
                    "stop_count": len(params.get("stops", [])),
                    "fill": params.get("fill", "linear"),
                    "overwritten": False,
                    "undoable": False,
                    "reason": "File creation is persistent; delete the file manually to revert",
                }
            return {
                "path": params.get("path", ""),
                "property": params.get("property", ""),
                "texture_class": "GradientTexture2D",
                "gradient_class": "Gradient",
                "stop_count": len(params.get("stops", [])),
                "fill": params.get("fill", "linear"),
                "undoable": True,
            }
        if command == "noise_texture_create":
            if params.get("resource_path"):
                return {
                    "resource_path": params["resource_path"],
                    "texture_class": "NoiseTexture2D",
                    "noise_class": "FastNoiseLite",
                    "noise_type": params.get("noise_type", "simplex_smooth"),
                    "overwritten": False,
                    "undoable": False,
                    "reason": "File creation is persistent; delete the file manually to revert",
                }
            return {
                "path": params.get("path", ""),
                "property": params.get("property", ""),
                "texture_class": "NoiseTexture2D",
                "noise_class": "FastNoiseLite",
                "noise_type": params.get("noise_type", "simplex_smooth"),
                "undoable": True,
            }
        if command == "environment_create":
            if params.get("resource_path"):
                return {
                    "resource_path": params["resource_path"],
                    "preset": params.get("preset", "default"),
                    "overwritten": False,
                    "undoable": False,
                    "reason": "File creation is persistent; delete the file manually to revert",
                }
            return {
                "path": params.get("path", ""),
                "preset": params.get("preset", "default"),
                "sky_created": params.get("sky", True) is not False,
                "sky_material_class": "ProceduralSkyMaterial",
                "undoable": True,
            }
        if command == "physics_shape_autofit":
            return {
                "path": params.get("path", ""),
                "source_path": params.get("source_path", "/auto"),
                "shape_type": params.get("shape_type", "box"),
                "shape_class": "BoxShape3D",
                "shape_created": True,
                "size": {"x": 2.0, "y": 1.0, "z": 1.0},
                "undoable": True,
            }
        if command == "physics_shape_generate":
            return {
                "created": [
                    {
                        "mesh_path": path,
                        "body_path": f"{path}Collider",
                        "shape_path": f"{path}Collider/CollisionShape3D",
                        "shape_type": params.get("shape_type", "box"),
                        "body_type": params.get("body_type", "static"),
                    }
                    for path in params.get("paths", [])
                ],
                "undoable": True,
            }
        if command == "create_resource":
            if params.get("resource_path"):
                return {
                    "resource_path": params["resource_path"],
                    "type": params.get("type", ""),
                    "resource_class": params.get("type", ""),
                    "properties_applied": len(params.get("properties", {}) or {}),
                    "overwritten": False,
                    "undoable": False,
                    "reason": "File creation is persistent; delete the file manually to revert",
                }
            return {
                "path": params.get("path", ""),
                "property": params.get("property", ""),
                "type": params.get("type", ""),
                "resource_class": params.get("type", ""),
                "properties_applied": len(params.get("properties", {}) or {}),
                "undoable": True,
            }
        if command == "read_file":
            return {
                "path": params.get("path", ""),
                "content": "[gd_scene]\n",
                "size": 11,
                "line_count": 2,
            }
        if command == "write_file":
            return {
                "path": params.get("path", ""),
                "size": len(params.get("content", "")),
                "undoable": False,
            }
        if command == "reimport":
            paths = params.get("paths", [])
            return {
                "reimported": paths,
                "not_found": [],
                "reimported_count": len(paths),
                "not_found_count": 0,
                "undoable": False,
            }
        if command == "move_file":
            return {
                "path": params["path"],
                "new_path": params["new_path"],
                "kind": "file",
                "moved_count": 1,
                "dependencies_updated": ["res://main.tscn"],
                "undoable": False,
            }
        if command == "rename_file":
            return {
                "path": params["path"],
                "new_path": "res://old/hero.gd",
                "kind": "file",
                "moved_count": 1,
                "undoable": False,
            }
        if command == "remove_file":
            return {
                "path": params["path"],
                "kind": "file",
                "removed_count": 1,
                "trashed": not params.get("permanent", False),
                "undoable": False,
            }
        if command == "scan_filesystem":
            return {
                "scan_completed": True,
                "scan_settle": "settled",
                "was_already_scanning": False,
                "global_class_count": 7,
                "global_classes_registered_delta": 1,
                "undoable": False,
            }
        if command == "list_signals":
            return {
                "path": params.get("path", ""),
                "signals": [
                    {"name": "ready", "args": []},
                    {"name": "tree_entered", "args": []},
                ],
                "signal_count": 2,
                "connections": [],
                "connection_count": 0,
            }
        if command == "connect_signal":
            return {
                "source": params.get("path", ""),
                "signal": params.get("signal", ""),
                "target": params.get("target", ""),
                "method": params.get("method", ""),
                "undoable": True,
            }
        if command == "disconnect_signal":
            return {
                "source": params.get("path", ""),
                "signal": params.get("signal", ""),
                "target": params.get("target", ""),
                "method": params.get("method", ""),
                "undoable": True,
            }
        if command == "list_autoloads":
            return {
                "autoloads": [
                    {
                        "name": "GameManager",
                        "path": "res://autoloads/game_manager.gd",
                        "singleton": True,
                    },
                ],
                "count": 1,
            }
        if command == "add_autoload":
            return {
                "name": params.get("name", ""),
                "path": params.get("path", ""),
                "singleton": params.get("singleton", True),
                "undoable": False,
            }
        if command == "remove_autoload":
            return {
                "name": params.get("name", ""),
                "removed": True,
                "undoable": False,
            }
        if command == "set_anchor_preset":
            return {
                "path": params.get("path", ""),
                "preset": params.get("preset", ""),
                "resize_mode": params.get("resize_mode", "minsize"),
                "margin": params.get("margin", 0),
                "anchors": {"left": 0.0, "top": 0.0, "right": 1.0, "bottom": 1.0},
                "offsets": {"left": 0.0, "top": 0.0, "right": 0.0, "bottom": 0.0},
                "undoable": True,
            }
        if command == "build_layout":
            return {
                "root_path": "/Main/HUD/PauseMenu",
                "node_count": 5,
                "undoable": True,
            }
        if command == "control_draw_recipe":
            ops_list = params.get("ops", []) if params else []
            return {
                "path": params.get("path", "") if params else "",
                "ops_count": len(ops_list),
                "script_attached": True,
                "script_replaced": False,
                "undoable": True,
            }
        if command == "create_theme":
            return {
                "path": params.get("path", ""),
                "overwritten": False,
                "undoable": False,
            }
        if command == "theme_set_color":
            return {
                "path": params.get("theme_path", ""),
                "kind": "color",
                "class_name": params.get("class_name", ""),
                "name": params.get("name", ""),
                "value": params.get("value"),
                "previous_value": None,
                "undoable": True,
            }
        if command == "theme_set_constant":
            return {
                "path": params.get("theme_path", ""),
                "kind": "constant",
                "class_name": params.get("class_name", ""),
                "name": params.get("name", ""),
                "value": params.get("value"),
                "previous_value": None,
                "undoable": True,
            }
        if command == "theme_set_font_size":
            return {
                "path": params.get("theme_path", ""),
                "kind": "font_size",
                "class_name": params.get("class_name", ""),
                "name": params.get("name", ""),
                "value": params.get("value"),
                "previous_value": None,
                "undoable": True,
            }
        if command == "theme_set_stylebox_flat":
            border = params.get("border") or {}
            corners = params.get("corners") or {}
            margins = params.get("margins") or {}
            return {
                "path": params.get("theme_path", ""),
                "class_name": params.get("class_name", ""),
                "name": params.get("name", ""),
                "stylebox_class": "StyleBoxFlat",
                "bg_color": params.get("bg_color"),
                "border": {
                    "top": border.get("top", border.get("all", 0)),
                    "bottom": border.get("bottom", border.get("all", 0)),
                    "left": border.get("left", border.get("all", 0)),
                    "right": border.get("right", border.get("all", 0)),
                },
                "corners": {
                    "top_left": corners.get("top_left", corners.get("all", 0)),
                    "top_right": corners.get("top_right", corners.get("all", 0)),
                    "bottom_left": corners.get("bottom_left", corners.get("all", 0)),
                    "bottom_right": corners.get("bottom_right", corners.get("all", 0)),
                },
                "margins": {
                    "top": margins.get("top", margins.get("all", 0)),
                    "bottom": margins.get("bottom", margins.get("all", 0)),
                    "left": margins.get("left", margins.get("all", 0)),
                    "right": margins.get("right", margins.get("all", 0)),
                },
                "undoable": True,
            }
        if command == "apply_theme":
            return {
                "node_path": params.get("node_path", ""),
                "theme_path": params.get("theme_path", ""),
                "cleared": not params.get("theme_path"),
                "undoable": True,
            }
        if command == "list_actions":
            return {
                "actions": [
                    {"name": "ui_accept", "events": [], "event_count": 0, "is_builtin": True},
                    {"name": "jump", "events": [], "event_count": 0, "is_builtin": False},
                ],
                "count": 2,
            }
        if command == "add_action":
            return {
                "action": params.get("action", ""),
                "deadzone": params.get("deadzone", 0.5),
                "undoable": False,
            }
        if command == "ensure_action":
            return {
                "action": params.get("action", ""),
                "deadzone": params.get("deadzone", 0.5),
                "already_exists": True,
                "persisted": True,
                "undoable": False,
            }
        if command == "remove_action":
            return {
                "action": params.get("action", ""),
                "removed": True,
                "undoable": False,
            }
        if command == "bind_event":
            return {
                "action": params.get("action", ""),
                "event": {
                    "type": params.get("event_type", ""),
                    "keycode": params.get("keycode", ""),
                },
                "undoable": False,
            }
        if command == "ensure_binding":
            return {
                "action": params.get("action", ""),
                "event": {
                    "type": params.get("event_type", ""),
                    "keycode": params.get("keycode", ""),
                },
                "already_bound": True,
                "undoable": False,
            }
        if command == "take_screenshot":
            # 1x1 red PNG as base64
            import base64

            one_px_png = (
                b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01"
                b"\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00"
                b"\x00\x00\x0cIDATx\x9cc\xf8\x0f\x00\x00\x01\x01\x00"
                b"\x05\x18\xd8N\x00\x00\x00\x00IEND\xaeB`\x82"
            )
            img_b64 = base64.b64encode(one_px_png).decode()

            # Coverage response: return 2 reference shots (establishing + top)
            if params.get("coverage") and params.get("view_target"):
                presets = [
                    {
                        "label": "establishing",
                        "elevation": 25.0,
                        "azimuth": 20.0,
                        "fov": 50.0,
                        "ortho": False,
                    },
                    {"label": "top", "elevation": 90.0, "azimuth": 0.0, "fov": 0.0, "ortho": True},
                ]
                images = []
                for p in presets:
                    images.append(
                        {
                            "source": "viewport",
                            "width": 1,
                            "height": 1,
                            "original_width": 100,
                            "original_height": 100,
                            "format": "png",
                            "image_base64": img_b64,
                            **p,
                        }
                    )
                result = {
                    "source": "viewport",
                    "view_target": params["view_target"],
                    "view_target_count": len(
                        {pt.strip() for pt in params["view_target"].split(",") if pt.strip()}
                    ),
                    "coverage": True,
                    "images": images,
                    "aabb_center": [1.0, 0.5, 0.0],
                    "aabb_size": [3.0, 2.0, 2.0],
                    "aabb_longest_ground_axis": "x",
                }
                return result

            result = {
                "source": params.get("source", "viewport"),
                "width": 1,
                "height": 1,
                "original_width": 100,
                "original_height": 100,
                "format": "png",
                "image_base64": img_b64,
            }
            if params.get("view_target"):
                result["view_target"] = params["view_target"]
                result["view_target_count"] = len(
                    {p.strip() for p in params["view_target"].split(",") if p.strip()}
                )
                result["aabb_center"] = [1.0, 0.5, 0.0]
                result["aabb_size"] = [3.0, 2.0, 2.0]
                result["aabb_longest_ground_axis"] = "x"
            # Pass through angle/fov if provided
            if "elevation" in params:
                result["elevation"] = params["elevation"]
            if "azimuth" in params:
                result["azimuth"] = params["azimuth"]
            if "fov" in params:
                result["fov"] = params["fov"]
            if params.get("source") == "cinematic":
                result["camera_path"] = "/Main/Camera3D"
            # #777: game-source captures taken while the game's main loop is
            # frozen (backgrounded window) return the last rendered frame
            # flagged stale plus an explanatory note.
            if params.get("source") == "game":
                result["stale_frame"] = True
                result["frames_drawn"] = 42
                result["note"] = "The game window appears backgrounded; returning last frame."
            return result
        if command == "clear_logs":
            return {"cleared_count": 5}
        if command == "batch_execute":
            sub_commands = params.get("commands", [])
            undo = params.get("undo", True)
            results = [
                {
                    "command": item["command"],
                    "status": "ok",
                    "data": {"undoable": True},
                }
                for item in sub_commands
            ]
            return {
                "succeeded": len(sub_commands),
                "stopped_at": None,
                "results": results,
                "undo": undo,
                "rolled_back": False,
                "undoable": True,
            }
        if command == "run_project":
            return {
                "mode": params.get("mode", "main"),
                "scene": params.get("scene", ""),
                "undoable": False,
            }
        if command == "stop_project":
            return {"stopped": True, "undoable": False}
        if command == "get_performance_monitors":
            return {
                "monitors": {
                    "time/fps": 60.0,
                    "time/process": 0.001,
                    "memory/static": 1048576,
                },
                "monitor_count": 3,
            }
        if command == "animation_player_create":
            return {
                "path": "/Main/" + params.get("name", "AnimationPlayer"),
                "parent_path": "/Main",
                "name": params.get("name", "AnimationPlayer"),
                "undoable": True,
            }
        if command == "animation_create":
            return {
                "player_path": params.get("player_path", ""),
                "name": params.get("name", ""),
                "length": params.get("length", 1.0),
                "loop_mode": params.get("loop_mode", "none"),
                "undoable": True,
            }
        if command == "animation_add_property_track":
            return {
                "player_path": params.get("player_path", ""),
                "animation_name": params.get("animation_name", ""),
                "track_path": params.get("track_path", ""),
                "interpolation": params.get("interpolation", "linear"),
                "keyframe_count": len(params.get("keyframes", [])),
                "undoable": True,
            }
        if command in {"animation_add_method_track", "animation_add_audio_track"}:
            return {
                "player_path": params.get("player_path", ""),
                "animation_name": params.get("animation_name", ""),
                "target_node_path": params.get("target_node_path", ""),
                "keyframe_count": len(params.get("keyframes", [])),
                "undoable": True,
            }
        if command == "animation_set_autoplay":
            name = params.get("animation_name", "")
            return {
                "player_path": params.get("player_path", ""),
                "animation_name": name,
                "previous_autoplay": "",
                "cleared": name == "",
                "undoable": True,
            }
        if command == "animation_play":
            return {
                "player_path": params.get("player_path", ""),
                "animation_name": params.get("animation_name", ""),
                "undoable": False,
                "reason": "Runtime playback state — not saved with scene",
            }
        if command == "animation_stop":
            return {
                "player_path": params.get("player_path", ""),
                "undoable": False,
                "reason": "Runtime playback state — not saved with scene",
            }
        if command == "animation_list":
            return {
                "player_path": params.get("player_path", ""),
                "animations": [
                    {"name": "idle", "length": 1.0, "loop_mode": "linear", "track_count": 2},
                    {"name": "run", "length": 0.5, "loop_mode": "none", "track_count": 1},
                ],
                "count": 2,
            }
        if command == "animation_get":
            return {
                "player_path": params.get("player_path", ""),
                "name": params.get("animation_name", ""),
                "length": 1.0,
                "loop_mode": "none",
                "track_count": 1,
                "tracks": [
                    {
                        "index": 0,
                        "type": "value",
                        "path": ".:modulate",
                        "interpolation": "linear",
                        "key_count": 2,
                        "keys": [
                            {
                                "time": 0.0,
                                "value": {"r": 1, "g": 1, "b": 1, "a": 0},
                                "transition": 1.0,
                            },
                            {
                                "time": 1.0,
                                "value": {"r": 1, "g": 1, "b": 1, "a": 1},
                                "transition": 1.0,
                            },
                        ],
                    }
                ],
            }
        if command == "animation_create_simple":
            tweens = params.get("tweens", [])
            computed_length = params.get("length")
            if computed_length is None:
                computed_length = max(
                    (t.get("delay", 0) + t.get("duration", 0) for t in tweens),
                    default=1.0,
                )
            return {
                "player_path": params.get("player_path", ""),
                "name": params.get("name", ""),
                "length": computed_length,
                "loop_mode": params.get("loop_mode", "none"),
                "track_count": len(tweens),
                "undoable": True,
            }
        if command == "material_create":
            return {
                "path": params.get("path", ""),
                "type": params.get("type", "standard"),
                "class": "StandardMaterial3D",
                "shader_path": params.get("shader_path", ""),
                "overwritten": False,
                "undoable": False,
                "reason": "File creation is persistent",
            }
        if command == "material_set_param":
            return {
                "path": params.get("path", ""),
                "param": params.get("param", ""),
                "value": params.get("value"),
                "previous_value": None,
                "undoable": True,
            }
        if command == "material_set_shader_param":
            return {
                "path": params.get("path", ""),
                "param": params.get("param", ""),
                "value": params.get("value"),
                "previous_value": None,
                "undoable": True,
            }
        if command == "material_get":
            return {
                "path": params.get("path", ""),
                "class": "StandardMaterial3D",
                "type": "standard",
                "properties": [
                    {
                        "name": "albedo_color",
                        "type": "Color",
                        "value": {"r": 1, "g": 1, "b": 1, "a": 1},
                    },
                    {"name": "metallic", "type": "float", "value": 0.0},
                ],
                "property_count": 2,
                "shader_parameters": [],
                "shader_path": "",
            }
        if command == "material_list":
            return {
                "materials": [
                    {"path": "res://materials/red.tres", "class": "StandardMaterial3D"},
                ],
                "count": 1,
            }
        if command == "material_assign":
            return {
                "node_path": params.get("node_path", ""),
                "property": "material_override",
                "slot": params.get("slot", "override"),
                "resource_path": params.get("resource_path", ""),
                "material_class": "StandardMaterial3D",
                "material_created": params.get("create_if_missing", False)
                and not params.get("resource_path", ""),
                "undoable": True,
            }
        if command == "material_apply_to_node":
            applied = list((params.get("params") or {}).keys())
            return {
                "node_path": params.get("node_path", ""),
                "property": "material_override",
                "slot": params.get("slot", "override"),
                "type": params.get("type", "standard"),
                "class": "StandardMaterial3D",
                "applied_params": applied,
                "material_created": True,
                "saved_to": params.get("save_to", ""),
                "undoable": True,
            }
        if command == "material_apply_preset":
            return {
                "preset": params.get("preset", ""),
                "type": "standard",
                "path": params.get("path", ""),
                "node_path": params.get("node_path", ""),
                "material_created": True,
                "assigned": bool(params.get("node_path")),
                "saved_to_disk": bool(params.get("path")),
                "undoable": bool(params.get("node_path")),
                "reason": "",
            }
        if command == "particle_create":
            return {
                "path": params.get("parent_path", "") + "/" + params.get("name", "Particles"),
                "parent_path": params.get("parent_path", ""),
                "name": params.get("name", "Particles"),
                "type": params.get("type", "gpu_3d"),
                "class": "GPUParticles3D",
                "process_material_created": params.get("type", "gpu_3d").startswith("gpu"),
                "draw_pass_mesh_created": params.get("type", "gpu_3d") == "gpu_3d",
                "undoable": True,
            }
        if command == "particle_set_main":
            props = params.get("properties") or {}
            return {
                "path": params.get("node_path", ""),
                "applied": list(props.keys()),
                "values": {k: props[k] for k in props},
                "undoable": True,
            }
        if command == "particle_set_process":
            props = params.get("properties") or {}
            return {
                "path": params.get("node_path", ""),
                "applied": list(props.keys()),
                "values": {k: props[k] for k in props},
                "process_material_created": False,
                "undoable": True,
            }
        if command == "particle_set_draw_pass":
            return {
                "path": params.get("node_path", ""),
                "pass": params.get("pass", 1),
                "mesh_path": params.get("mesh", ""),
                "mesh_class": "QuadMesh" if not params.get("mesh") else "",
                "material_path": params.get("material", ""),
                "draw_pass_mesh_created": not params.get("mesh"),
                "undoable": True,
            }
        if command == "particle_restart":
            return {
                "path": params.get("node_path", ""),
                "undoable": False,
                "reason": "Restart is a runtime operation",
            }
        if command == "particle_get":
            return {
                "path": params.get("node_path", ""),
                "type": "gpu_3d",
                "class": "GPUParticles3D",
                "main": {"amount": 80, "lifetime": 1.2},
                "process": {"class": "ParticleProcessMaterial", "properties": {}},
                "draw_passes": [
                    {"pass": 1, "mesh_class": "QuadMesh"},
                    {"pass": 2, "mesh_class": ""},
                    {"pass": 3, "mesh_class": ""},
                    {"pass": 4, "mesh_class": ""},
                ],
                "texture_path": "",
            }
        if command == "particle_apply_preset":
            return {
                "path": params.get("parent_path", "") + "/" + params.get("name", ""),
                "parent_path": params.get("parent_path", ""),
                "name": params.get("name", ""),
                "preset": params.get("preset", ""),
                "type": params.get("type", "gpu_3d"),
                "class": "GPUParticles3D",
                "applied_main": ["amount", "lifetime"],
                "applied_process": ["emission_shape", "color_ramp"],
                "process_material_created": params.get("type", "gpu_3d").startswith("gpu"),
                "draw_pass_mesh_created": params.get("type", "gpu_3d") == "gpu_3d",
                "is_3d": params.get("type", "gpu_3d").endswith("_3d"),
                "undoable": True,
            }
        if command == "audio_player_create":
            type_str = params.get("type", "1d")
            class_name = {
                "1d": "AudioStreamPlayer",
                "2d": "AudioStreamPlayer2D",
                "3d": "AudioStreamPlayer3D",
            }.get(type_str, "AudioStreamPlayer")
            return {
                "path": params.get("parent_path", "") + "/" + params.get("name", ""),
                "parent_path": params.get("parent_path", ""),
                "name": params.get("name", ""),
                "type": type_str,
                "class": class_name,
                "undoable": True,
            }
        if command == "audio_player_set_stream":
            return {
                "player_path": params.get("player_path", ""),
                "stream_path": params.get("stream_path", ""),
                "stream_class": "AudioStreamOggVorbis",
                "duration_seconds": 1.23,
                "undoable": True,
            }
        if command == "audio_player_set_playback":
            applied = [k for k in ("volume_db", "pitch_scale", "autoplay", "bus") if k in params]
            return {
                "player_path": params.get("player_path", ""),
                "applied": applied,
                "values": {k: params[k] for k in applied},
                "undoable": True,
            }
        if command == "audio_play":
            return {
                "player_path": params.get("player_path", ""),
                "from_position": params.get("from_position", 0.0),
                "playing": True,
                "undoable": False,
                "reason": "Runtime playback state — not saved with scene",
            }
        if command == "audio_stop":
            return {
                "player_path": params.get("player_path", ""),
                "playing": False,
                "undoable": False,
                "reason": "Runtime playback state — not saved with scene",
            }
        if command == "audio_list":
            include_duration = params.get("include_duration", True)
            entry = {"path": "res://sfx/click.ogg", "class": "AudioStreamOggVorbis"}
            if include_duration:
                entry["duration_seconds"] = 0.42
            return {
                "root": params.get("root", "res://"),
                "streams": [entry],
                "count": 1,
            }
        return {"status": "ok"}


class ReloadStubClient:
    def __init__(
        self,
        registry: SessionRegistry,
        new_session_id: str = "reloaded",
        raise_timeout: bool = False,
        target_id: str = "old-session",
        target_project_path: str = "/tmp/test_project",
    ):
        self.registry = registry
        self.new_session_id = new_session_id
        self.raise_timeout = raise_timeout
        self.target_id = target_id
        self.target_project_path = target_project_path
        self.calls: list[dict] = []

    async def send(
        self,
        command: str,
        params: dict | None = None,
        session_id: str | None = None,
        timeout: float = 5.0,
        hint_policy=None,
    ) -> dict:
        self.calls.append(
            {
                "command": command,
                "params": params,
                "session_id": session_id,
                "timeout": timeout,
                "hint_policy": hint_policy,
            }
        )
        if command == "reload_plugin":
            self.registry.unregister(self.target_id)
            self.registry.register(
                _make_session(
                    self.new_session_id,
                    project_path=self.target_project_path,
                )
            )
            if self.raise_timeout:
                raise TimeoutError("disconnect during reload")
            return {"status": "reloading", "message": "Plugin reload initiated"}
        return {"status": "ok"}


def _make_session(session_id: str = "test-001", **overrides) -> Session:
    defaults = {
        "session_id": session_id,
        "godot_version": "4.4.1",
        "project_path": "/tmp/test_project",
        "plugin_version": "0.0.1",
    }
    defaults.update(overrides)
    return Session(**defaults)


def test_direct_runtime_exposes_registry_state():
    registry = SessionRegistry()
    registry.register(_make_session("a"))
    registry.register(_make_session("b"))
    registry.set_active("b")
    runtime = DirectRuntime(registry=registry, client=StubClient())

    assert runtime.active_session_id == "b"
    assert runtime.get_active_session().session_id == "b"
    assert [session.session_id for session in runtime.list_sessions()] == ["a", "b"]


async def test_direct_runtime_binds_session_for_send_command():
    registry = SessionRegistry()
    registry.register(_make_session("a"))
    registry.register(_make_session("b"))
    registry.set_active("a")
    client = StubClient()
    runtime = DirectRuntime(registry=registry, client=client, session_id="b")

    assert runtime.active_session_id == "b"
    assert runtime.get_active_session().session_id == "b"

    await runtime.send_command("get_editor_state")

    assert client.calls[-1]["session_id"] == "b"
    ## Global active is untouched — only this runtime is pinned.
    assert registry.active_session_id == "a"


async def test_direct_runtime_bound_id_defers_to_explicit_send_command_id():
    registry = SessionRegistry()
    registry.register(_make_session("a"))
    registry.register(_make_session("b"))
    client = StubClient()
    runtime = DirectRuntime(registry=registry, client=client, session_id="b")

    await runtime.send_command("get_editor_state", session_id="a")

    assert client.calls[-1]["session_id"] == "a"


def test_direct_runtime_bound_id_missing_returns_none_session():
    registry = SessionRegistry()
    registry.register(_make_session("a"))
    runtime = DirectRuntime(registry=registry, client=StubClient(), session_id="ghost")

    assert runtime.active_session_id == "ghost"
    assert runtime.get_active_session() is None


async def test_direct_runtime_unbound_pins_active_for_call_duration():
    registry = SessionRegistry()
    registry.register(_make_session("a"))
    registry.register(_make_session("b"))
    registry.set_active("a")
    client = StubClient()
    runtime = DirectRuntime(registry=registry, client=client)

    await runtime.send_command("get_editor_state")

    ## Unbound runtime pins the then-active session so a later activate
    ## cannot retarget this call (#911).
    assert client.calls[-1]["session_id"] == "a"
    assert runtime.active_session_id == "a"

    registry.set_active("b")
    await runtime.send_command("get_editor_state")
    assert client.calls[-1]["session_id"] == "a"
    assert runtime.get_active_session().session_id == "a"


class _LifespanCtxStub:
    """Quacks like fastmcp.Context for from_context: only lifespan_context is read."""

    def __init__(self, lifespan_context):
        self.lifespan_context = lifespan_context


def test_direct_runtime_from_context_reads_public_lifespan_accessor():
    registry = SessionRegistry()
    registry.register(_make_session("a"))
    registry.set_active("a")
    app_context = SimpleNamespace(registry=registry, client=StubClient())

    runtime = DirectRuntime.from_context(_LifespanCtxStub(app_context), session_id="a")

    assert runtime.get_active_session().session_id == "a"


@pytest.mark.parametrize("absent", [None, {}], ids=["none", "empty-dict"])
def test_direct_runtime_from_context_rejects_absent_lifespan(absent):
    ## fastmcp's public lifespan_context reports "lifespan never ran" as None
    ## or an empty dict (never our AppContext shape) — both must raise, like
    ## the old private-attribute None check did.
    with pytest.raises(RuntimeError, match="lifespan context is not available"):
        DirectRuntime.from_context(_LifespanCtxStub(absent))


def test_direct_runtime_from_context_rejects_context_without_accessor():
    ## A Context-like object with no lifespan_context attribute at all (an
    ## API change, or something that merely resembles Context) must surface
    ## as the same stable RuntimeError, not an AttributeError.
    with pytest.raises(RuntimeError, match="lifespan context is not available"):
        DirectRuntime.from_context(object())


async def test_logs_read_handler_uses_runtime_and_paginates():
    runtime = DirectRuntime(registry=SessionRegistry(), client=StubClient())

    result = await editor_handlers.logs_read(runtime, count=2, offset=3)

    assert result["lines"] == ["line 3", "line 4"]
    assert result["offset"] == 3
    assert result["limit"] == 2
    assert result["total_count"] == 6
    assert result["has_more"] is True


async def test_logs_read_handler_invalid_source_raises():
    runtime = DirectRuntime(registry=SessionRegistry(), client=StubClient())

    with pytest.raises(ValueError, match="Invalid source"):
        await editor_handlers.logs_read(runtime, source="bogus")


async def test_logs_read_handler_source_game_passes_through():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    result = await editor_handlers.logs_read(runtime, count=2, offset=1, source="game")

    ## Plugin params should carry source + offset/count so the buffer can
    ## window itself authoritatively (preserving run_id semantics).
    last_call = client.calls[-1]
    assert last_call["command"] == "get_logs"
    assert last_call["params"] == {"count": 2, "offset": 1, "source": "game"}

    assert result["source"] == "game"
    assert result["lines"] == [
        {"source": "game", "level": "info", "text": "game 1"},
        {"source": "game", "level": "info", "text": "game 2"},
    ]
    assert result["total_count"] == 5
    assert result["returned_count"] == 2
    assert result["run_id"] == "rstub"
    assert result["is_running"] is True
    assert result["dropped_count"] == 0
    assert result["has_more"] is True
    assert result["stale_run_id"] is False


async def test_logs_read_handler_since_run_id_returns_retained_run():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    result = await editor_handlers.logs_read(runtime, source="game", since_run_id="rprev")

    ## The param must reach the plugin — dropping it here is what made
    ## retained prior-run reads unreachable through MCP.
    assert client.calls[-1]["params"]["since_run_id"] == "rprev"
    assert [entry["text"] for entry in result["lines"]] == ["prev 0", "prev 1"]
    assert result["total_count"] == 2
    assert result["run_id"] == "rprev"
    assert result["current_run_id"] == "rstub"
    assert result["stale_run_id"] is True


async def test_logs_read_handler_since_run_id_matching_current_run_not_stale():
    runtime = DirectRuntime(registry=SessionRegistry(), client=StubClient())

    result = await editor_handlers.logs_read(runtime, source="game", since_run_id="rstub")

    assert result["stale_run_id"] is False
    assert result["run_id"] == "rstub"
    assert result["total_count"] == 5


async def test_logs_read_handler_since_run_id_unknown_run_returns_empty_stale():
    runtime = DirectRuntime(registry=SessionRegistry(), client=StubClient())

    result = await editor_handlers.logs_read(runtime, source="game", since_run_id="r-evicted")

    assert result["stale_run_id"] is True
    assert result["lines"] == []
    assert result["total_count"] == 0
    ## The plugin echoes the requested id; the caller learns the current
    ## run from current_run_id.
    assert result["run_id"] == "r-evicted"
    assert result["current_run_id"] == "rstub"


class StampingClient(StubClient):
    """Simulates GodotClient.send merging the consumed error-watermark
    stamp into the raw command result (client.py does this exactly once
    per pending batch)."""

    async def send(
        self,
        command: str,
        params: dict | None = None,
        session_id: str | None = None,
        timeout: float = 5.0,
        hint_policy=None,
    ) -> dict:
        result = await super().send(command, params, session_id, timeout, hint_policy)
        if command == "get_logs":
            result = dict(result)
            result["new_errors_since_last_call"] = 3
            result["new_errors_hint"] = (
                "3 new GDScript errors since your last call. If you are mid-way through "
                "a planned multi-file scaffold, finish the related writes and run "
                'filesystem_manage(op="scan") before debugging; otherwise inspect with '
                "logs_read(source='editor'|'game', include_details=true)."
            )
        return result


@pytest.mark.parametrize(
    ("kwargs", "expect_stale"),
    [
        ({"source": "plugin"}, False),
        ({"source": "game"}, False),
        ({"source": "editor"}, False),
        ({"source": "game", "since_run_id": "r-old"}, True),
    ],
)
async def test_logs_read_handler_preserves_error_watermark_stamp(kwargs, expect_stale):
    ## The client consumes Session.pending_new_errors into the raw result
    ## exactly once; every logs_read rebuild branch must re-attach it or the
    ## single delivery is destroyed (#641 silent-drop class — an agent whose
    ## first call after a broken launch is logs_read would never see it).
    runtime = DirectRuntime(registry=SessionRegistry(), client=StampingClient())

    result = await editor_handlers.logs_read(runtime, **kwargs)

    assert result["new_errors_since_last_call"] == 3
    assert "logs_read(source='editor'" in result["new_errors_hint"]
    assert result.get("stale_run_id", False) is expect_stale


async def test_logs_read_handler_game_forwards_editor_error_hint_fields():
    class HintingClient(StubClient):
        async def send(
            self,
            command: str,
            params: dict | None = None,
            session_id: str | None = None,
            timeout: float = 5.0,
            hint_policy=None,
        ) -> dict:
            result = await super().send(command, params, session_id, timeout, hint_policy)
            if command == "get_logs" and (params or {}).get("source") == "game":
                result = dict(result)
                result["current_run_id"] = "rstub"
                result["helper_live"] = True
                result["session_active"] = True
                result["game_status"] = {"status": "live", "run_token": 3}
                result["editor_errors_count"] = 2
                result["editor_errors_hint"] = (
                    "2 editor-side errors from this run (first: Parse Error: "
                    "Expected parameter name. (res://boom.gd:3)) missing from "
                    "the game log — boot-time parse/load errors occur before "
                    "the game helper's logger attaches. Read "
                    "logs_read(source='editor', include_details=true)."
                )
            return result

    runtime = DirectRuntime(registry=SessionRegistry(), client=HintingClient())

    result = await editor_handlers.logs_read(runtime, source="game")

    ## #641/#642: the plugin's cross-scope hint (and liveness context) must
    ## survive the python response reshaping — a clean game log carrying the
    ## hint is the only signal that boot-time scripts failed to parse.
    assert result["editor_errors_count"] == 2
    assert "res://boom.gd" in result["editor_errors_hint"]
    assert result["current_run_id"] == "rstub"
    assert result["helper_live"] is True
    assert result["session_active"] is True
    assert result["game_status"]["status"] == "live"


async def test_logs_read_handler_source_all_returns_structured():
    runtime = DirectRuntime(registry=SessionRegistry(), client=StubClient())

    result = await editor_handlers.logs_read(runtime, source="all")

    assert result["source"] == "all"
    sources = [entry["source"] for entry in result["lines"]]
    assert sources == ["plugin", "editor", "game"]
    assert result["lines"][1]["level"] == "error"
    assert result["lines"][1]["path"] == "res://foo.gd"
    assert result["lines"][2]["level"] == "warn"
    assert result["run_id"] == "rstub"


async def test_logs_read_handler_source_editor_passes_through():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    result = await editor_handlers.logs_read(runtime, count=2, offset=1, source="editor")

    last_call = client.calls[-1]
    assert last_call["command"] == "get_logs"
    assert last_call["params"] == {"count": 2, "offset": 1, "source": "editor"}

    assert result["source"] == "editor"
    assert result["lines"] == [
        {
            "source": "editor",
            "level": "error",
            "text": "editor err 1",
            "path": "res://script_1.gd",
            "line": 11,
            "function": "_ready",
        },
        {
            "source": "editor",
            "level": "error",
            "text": "editor err 2",
            "path": "res://script_2.gd",
            "line": 12,
            "function": "_ready",
        },
    ]
    assert result["total_count"] == 3
    assert result["returned_count"] == 2
    assert result["offset"] == 1
    assert result["limit"] == 2
    assert result["dropped_count"] == 0
    ## Editor logs don't rotate (no run_id) — but the response shape stays
    ## consistent with game/all so dashboards don't have to special-case.
    assert result["run_id"] == ""
    assert result["is_running"] is False
    assert result["stale_run_id"] is False
    assert result["has_more"] is False
    assert result["next_cursor"] == 3
    assert result["appended_total"] == 3


async def test_logs_read_handler_source_editor_since_cursor_passes_through():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    result = await editor_handlers.logs_read(runtime, count=1, source="editor", since_cursor=1)

    last_call = client.calls[-1]
    assert last_call["command"] == "get_logs"
    assert last_call["params"] == {
        "count": 1,
        "offset": 0,
        "source": "editor",
        "since_cursor": 1,
    }

    assert result["source"] == "editor"
    assert result["lines"] == [
        {
            "source": "editor",
            "level": "error",
            "text": "editor err 1",
            "path": "res://script_1.gd",
            "line": 11,
            "function": "_ready",
        },
    ]
    assert result["cursor"] == 1
    assert result["oldest_cursor"] == 0
    assert result["next_cursor"] == 2
    assert result["appended_total"] == 3
    assert result["truncated"] is False
    assert result["has_more"] is True


async def test_logs_read_handler_include_details_passes_through():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    result = await editor_handlers.logs_read(
        runtime,
        count=1,
        offset=0,
        source="editor",
        include_details=True,
    )

    last_call = client.calls[-1]
    assert last_call["command"] == "get_logs"
    assert last_call["params"] == {
        "count": 1,
        "offset": 0,
        "source": "editor",
        "include_details": True,
    }
    assert result["lines"][0]["details"]["error_type_name"] == "script"
    assert result["lines"][0]["details"]["frames"][0]["path"] == "res://script_0.gd"


async def test_logs_read_handler_plugin_normalizes_structured_payload():
    ## A plugin upgrade ships structured entries even for source=plugin;
    ## the public Python API still returns the legacy [str] shape for that
    ## source so existing callers don't shift.
    class StructuredPluginClient(StubClient):
        async def send(self, command, params=None, session_id=None, timeout=5.0, hint_policy=None):
            self.calls.append(
                {
                    "command": command,
                    "params": params,
                    "session_id": session_id,
                    "timeout": timeout,
                }
            )
            return {
                "lines": [
                    {"source": "plugin", "level": "info", "text": "structured 0"},
                    {"source": "plugin", "level": "info", "text": "structured 1"},
                ]
            }

    runtime = DirectRuntime(registry=SessionRegistry(), client=StructuredPluginClient())

    result = await editor_handlers.logs_read(runtime, count=10)

    assert result["lines"] == ["structured 0", "structured 1"]


# ---------------------------------------------------------------------------
# Runtime game handler tests
# ---------------------------------------------------------------------------


async def test_game_debug_control_ops_use_editor_bridge():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    cases = [
        (game_handlers.game_suspend, "suspend"),
        (game_handlers.game_resume, "resume"),
        (game_handlers.game_next_frame, "next_frame"),
        (game_handlers.game_debug_status, "debug_status"),
    ]
    for handler, action in cases:
        await handler(runtime)
        assert client.calls[-1]["command"] == "game_debug_control"
        assert client.calls[-1]["params"] == {"action": action}
        assert client.calls[-1]["timeout"] == game_handlers.GAME_DEBUG_TIMEOUT_SEC


async def test_game_profiler_ops_send_profiler_commands():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    await game_handlers.game_profiler_start(runtime)
    assert client.calls[-1]["command"] == "profiler_start"
    assert client.calls[-1]["params"] == {"max_functions": 128, "include_native": False}

    await game_handlers.game_profiler_start(
        runtime, profilers=["visual"], max_functions=32, include_native=True
    )
    assert client.calls[-1]["params"] == {
        "max_functions": 32,
        "include_native": True,
        "profilers": ["visual"],
    }

    await game_handlers.game_profiler_stop(runtime)
    assert client.calls[-1]["command"] == "profiler_stop"
    await game_handlers.game_profiler_status(runtime)
    assert client.calls[-1]["command"] == "profiler_status"

    await game_handlers.game_profiler_get(runtime, top_n=5, sort_by="total")
    assert client.calls[-1]["command"] == "profiler_get"
    assert client.calls[-1]["params"] == {
        "top_n": 5,
        "sort_by": "total",
        "last_frames": 0,
        "per_frame": False,
    }

    await game_handlers.game_profiler_get(
        runtime, per_frame=True, per_frame_offset=500, per_frame_limit=100
    )
    assert client.calls[-1]["params"] == {
        "top_n": 20,
        "sort_by": "self",
        "last_frames": 0,
        "per_frame": True,
        "per_frame_offset": 500,
        "per_frame_limit": 100,
    }


async def test_game_get_scene_tree_sends_game_command():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    result = await game_handlers.game_get_scene_tree(runtime, depth=4, root_path="/Main")

    assert result["source"] == "game"
    assert result["op"] == "get_scene_tree"
    assert client.calls[-1]["command"] == "game_command"
    assert client.calls[-1]["params"] == {
        "op": "get_scene_tree",
        "params": {"depth": 4, "root_path": "/Main"},
    }
    assert client.calls[-1]["timeout"] == game_handlers.GAME_COMMAND_TIMEOUT_SEC


async def test_game_get_node_info_sends_game_command():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    await game_handlers.game_get_node_info(runtime, path="/Main/Player")

    assert client.calls[-1]["params"] == {
        "op": "get_node_info",
        "params": {"path": "/Main/Player", "include_properties": True},
    }


async def test_game_get_ui_elements_sends_game_command():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    await game_handlers.game_get_ui_elements(
        runtime,
        root_path="/Main/HUD",
        include_hidden=True,
        include_disabled=False,
        max_depth=3,
    )

    assert client.calls[-1]["command"] == "game_command"
    assert client.calls[-1]["params"] == {
        "op": "get_ui_elements",
        "params": {
            "root_path": "/Main/HUD",
            "include_hidden": True,
            "include_disabled": False,
            "max_depth": 3,
        },
    }
    assert client.calls[-1]["timeout"] == game_handlers.GAME_COMMAND_TIMEOUT_SEC


async def test_game_input_key_sends_game_command():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    await game_handlers.game_input_key(runtime, key="Space", pressed=True, echo=False)

    assert client.calls[-1]["params"] == {
        "op": "input_key",
        "params": {"key": "Space", "pressed": True, "echo": False},
    }


async def test_game_input_mouse_sends_game_command():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    await game_handlers.game_input_mouse(
        runtime, event="button", position={"x": 10, "y": 20}, button="left", pressed=True
    )

    assert client.calls[-1]["params"] == {
        "op": "input_mouse",
        "params": {
            "event": "button",
            "position": {"x": 10, "y": 20},
            "button": "left",
            "pressed": True,
        },
    }


async def test_game_input_mouse_forwards_buttons_only_when_given():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    await game_handlers.game_input_mouse(
        runtime, event="motion", position={"x": 30, "y": 40}, buttons=["left"]
    )

    assert client.calls[-1]["params"]["params"]["buttons"] == ["left"]

    await game_handlers.game_input_mouse(runtime, event="motion", position={"x": 31, "y": 40})

    assert "buttons" not in client.calls[-1]["params"]["params"]


async def test_game_input_gamepad_sends_game_command():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    await game_handlers.game_input_gamepad(
        runtime, device=1, control="button", index=0, pressed=True
    )

    assert client.calls[-1]["params"] == {
        "op": "input_gamepad",
        "params": {"device": 1, "control": "button", "index": 0, "pressed": True},
    }


async def test_game_input_gamepad_axis_sends_value_not_pressed():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    await game_handlers.game_input_gamepad(runtime, device=2, control="axis", index=1, value=0.5)

    params = client.calls[-1]["params"]["params"]
    assert client.calls[-1]["params"]["op"] == "input_gamepad"
    assert params == {"device": 2, "control": "axis", "index": 1, "value": 0.5}
    assert "pressed" not in params


async def test_game_input_action_sends_game_command():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    await game_handlers.game_input_action(runtime, action="shoot", pressed=True, strength=0.75)

    assert client.calls[-1]["params"] == {
        "op": "input_action",
        "params": {"action": "shoot", "pressed": True, "strength": 0.75},
    }


async def test_game_input_state_sends_game_command():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    await game_handlers.game_input_state(runtime, actions=["ui_accept"])

    assert client.calls[-1]["params"] == {
        "op": "input_state",
        "params": {"actions": ["ui_accept"]},
    }


async def test_project_settings_resource_collects_results():
    runtime = DirectRuntime(registry=SessionRegistry(), client=StubClient())

    result = await project_handlers.project_settings_resource_data(runtime)

    assert result["settings"]["application/config/name"] == "value:application/config/name"
    assert result["errors"] is None


def test_session_handlers_keep_active_flag_shape():
    registry = SessionRegistry()
    registry.register(_make_session("a"))
    registry.register(_make_session("b"))
    registry.set_active("b")
    runtime = DirectRuntime(registry=registry, client=StubClient())

    result = session_handlers.session_list(runtime)

    sessions = {session["session_id"]: session["is_active"] for session in result["sessions"]}
    assert sessions == {"a": False, "b": True}


async def test_reload_plugin_returns_existing_replacement_session_without_wait_race():
    registry = SessionRegistry()
    registry.register(_make_session("old-session"))
    runtime = DirectRuntime(
        registry=registry,
        client=ReloadStubClient(registry=registry, new_session_id="new-session"),
    )

    result = await editor_handlers.editor_reload_plugin(runtime)

    assert result == {
        "status": "reloaded",
        "old_session_id": "old-session",
        "new_session_id": "new-session",
    }
    assert runtime.active_session_id == "new-session"


async def test_reload_plugin_handles_disconnect_before_ack_if_replacement_is_present():
    registry = SessionRegistry()
    registry.register(_make_session("old-session"))
    runtime = DirectRuntime(
        registry=registry,
        client=ReloadStubClient(
            registry=registry,
            new_session_id="new-after-timeout",
            raise_timeout=True,
        ),
    )

    result = await editor_handlers.editor_reload_plugin(runtime)

    assert result["new_session_id"] == "new-after-timeout"
    assert runtime.active_session_id == "new-after-timeout"


async def test_reload_plugin_reports_structured_failure_when_replacement_never_connects(
    monkeypatch,
):
    class NoReplacementClient:
        def __init__(self, registry):
            self.registry = registry

        async def send(self, command, **_kwargs):
            if command == "reload_plugin":
                self.registry.unregister("old-session")
                raise TimeoutError("disconnect during reload")
            return {"status": "ok"}

    monkeypatch.setattr(editor_handlers, "PLUGIN_RELOAD_RECONNECT_TIMEOUT_SEC", 0.01)
    registry = SessionRegistry()
    registry.register(_make_session("old-session"))
    runtime = DirectRuntime(registry=registry, client=NoReplacementClient(registry))

    with pytest.raises(GodotCommandError) as exc_info:
        await editor_handlers.editor_reload_plugin(runtime)

    error = exc_info.value
    assert error.code == "PLUGIN_DISCONNECTED"
    assert error.data["reason"] == "reload_timeout"
    assert error.data["connected"] is False
    assert error.data["retryable"] is False
    assert error.data["old_session_id"] == "old-session"
    assert error.data["project_path"] == "/tmp/test_project"
    assert error.data["timeout_seconds"] == 0.01
    assert error.data["diagnostics"]["check_sessions"] == "session_manage(op='list')"


def test_plugin_scan_wait_fits_inside_the_reconnect_budget():
    """The plugin's own scan wait must be long enough for a slow editor and
    shorter than the server's reconnect wait, or a reload abandoned by the
    plugin leaves the caller waiting for a replacement that never comes."""
    root = Path(__file__).resolve().parents[2]
    reload_script = (root / "plugin/addons/godot_ai/utils/plugin_reload.gd").read_text(
        encoding="utf-8"
    )
    match = re.search(r"^const SCAN_TIMEOUT_SECONDS := ([0-9.]+)$", reload_script, re.M)
    assert match, "plugin_reload.gd must declare SCAN_TIMEOUT_SECONDS"
    scan_wait = float(match.group(1))
    assert 30.0 <= scan_wait < editor_handlers.PLUGIN_RELOAD_RECONNECT_TIMEOUT_SEC
    smoke = (root / "script/ci-stale-server-smoke").read_text(encoding="utf-8")
    client = re.search(r"Client\(transport, timeout=(\d+), init_timeout=\d+\)", smoke)
    assert client, "the ownership smoke must bound its MCP client"
    assert int(client.group(1)) > editor_handlers.PLUGIN_RELOAD_RECONNECT_TIMEOUT_SEC


def test_reload_plugin_default_reconnect_budget_covers_slow_editor_imports():
    assert editor_handlers.PLUGIN_RELOAD_RECONNECT_TIMEOUT_SEC == 90.0


async def test_reload_plugin_raises_when_no_active_session():
    runtime = DirectRuntime(registry=SessionRegistry(), client=StubClient())
    with pytest.raises(GodotCommandError) as exc_info:
        await editor_handlers.editor_reload_plugin(runtime)
    assert exc_info.value.code == "PLUGIN_DISCONNECTED"
    assert "No active Godot session" in exc_info.value.message
    assert exc_info.value.data["reason"] == "no_active_session"
    assert exc_info.value.data["connected"] is False
    assert exc_info.value.data["diagnostics"]["check_sessions"] == "session_manage(op='list')"


async def test_reload_plugin_pins_target_session_when_multiple_connected():
    """Reload must target the active session by explicit id, not by falling
    back to whatever registry.get_active() returns at send time."""
    registry = SessionRegistry()
    registry.register(_make_session("session-a", project_path="/projects/a"))
    registry.register(_make_session("session-b", project_path="/projects/b"))
    registry.set_active("session-b")
    stub = ReloadStubClient(
        registry=registry,
        new_session_id="session-b-new",
        target_id="session-b",
        target_project_path="/projects/b",
    )
    runtime = DirectRuntime(registry=registry, client=stub)

    result = await editor_handlers.editor_reload_plugin(runtime)

    reload_calls = [c for c in stub.calls if c["command"] == "reload_plugin"]
    assert len(reload_calls) == 1
    assert reload_calls[0]["session_id"] == "session-b", (
        "Reload must be pinned to the old active id, not resolved implicitly"
    )
    assert result["old_session_id"] == "session-b"
    assert result["new_session_id"] == "session-b-new"
    assert runtime.active_session_id == "session-b-new"


@pytest.fixture
def plugin_managed_mode(monkeypatch, tmp_path):
    """Pretend the server was spawned by the plugin (--pid-file present),
    and zero out the post-ack delay so the background reload dispatch
    fires immediately on the next event-loop tick."""
    monkeypatch.setattr(runtime_info, "_PID_FILE_PATH", tmp_path / "fake.pid")
    monkeypatch.setattr(editor_handlers, "PLUGIN_MANAGED_RELOAD_DELAY_SEC", 0)
    ## A leftover task from a prior test would make the retention assertions
    ## here ambiguous; clear the set so we're measuring this test's task only.
    editor_handlers._pending_reload_tasks.clear()


async def test_reload_plugin_returns_preflight_ack_when_plugin_managed(
    plugin_managed_mode,
):
    """Issue #393: when our own server was spawned by the plugin, the
    reload kills us before any sync `wait_for_session` could deliver a
    payload. Hand back a structured ack immediately and dispatch the
    actual reload async."""
    registry = SessionRegistry()
    registry.register(_make_session("old-session"))
    stub = ReloadStubClient(registry=registry, new_session_id="new-session")
    runtime = DirectRuntime(registry=registry, client=stub)

    result = await editor_handlers.editor_reload_plugin(runtime)

    assert result == {
        "status": "reload_initiated",
        "transport_will_drop": True,
        "old_session_id": "old-session",
        "guidance": (
            "Server is plugin-managed; the WebSocket transport will drop "
            "as part of the reload. Reconnect, then call "
            "session_manage(op='list') to find the new session_id."
        ),
    }
    ## The reload command itself must NOT have left the wire yet — the
    ## point of the pre-flight ack is that the structured response gets
    ## back to the caller before the server tears itself down.
    assert not [c for c in stub.calls if c["command"] == "reload_plugin"]
    ## A strong reference to the background task must be retained — the
    ## event loop only weakrefs tasks, so without this the GC could collect
    ## the task during the post-ack delay and silently skip the reload.
    assert len(editor_handlers._pending_reload_tasks) == 1
    ## Drain so the task doesn't leak into the next test.
    await asyncio.gather(*editor_handlers._pending_reload_tasks.values())


async def test_reload_plugin_dispatches_reload_async_when_plugin_managed(
    plugin_managed_mode,
):
    """The pre-flight ack returns first; the WS reload command then fires
    from a background task. Verify both halves: the ack returns synchronously
    and the reload command lands on the wire after the loop runs the task."""
    registry = SessionRegistry()
    registry.register(_make_session("old-session"))
    stub = ReloadStubClient(registry=registry, new_session_id="new-session")
    runtime = DirectRuntime(registry=registry, client=stub)

    result = await editor_handlers.editor_reload_plugin(runtime)
    assert result["status"] == "reload_initiated"

    ## Await the task by reference rather than `sleep(N)` — synchronizes
    ## on actual completion, not a timing budget that could miss on a
    ## loaded CI runner.
    await asyncio.gather(*editor_handlers._pending_reload_tasks.values())
    ## And the done-callback must have removed it from the retention set
    ## so successive reloads don't pile up.
    assert editor_handlers._pending_reload_tasks == {}

    reload_calls = [c for c in stub.calls if c["command"] == "reload_plugin"]
    assert len(reload_calls) == 1
    assert reload_calls[0]["session_id"] == "old-session", (
        "Async reload dispatch must still pin to the original active id"
    )


async def test_reload_plugin_async_dispatch_swallows_disconnect_errors(
    plugin_managed_mode,
):
    """The plugin tearing down our server is the *expected* side effect
    of reload_plugin, so a Connection/Timeout error from the WS send in
    the background task must not surface as an unhandled task exception."""
    registry = SessionRegistry()
    registry.register(_make_session("old-session"))
    stub = ReloadStubClient(
        registry=registry,
        new_session_id="new-session",
        raise_timeout=True,
    )
    runtime = DirectRuntime(registry=registry, client=stub)

    result = await editor_handlers.editor_reload_plugin(runtime)
    assert result["status"] == "reload_initiated"

    ## Drain the background task by reference; if it raised an unhandled
    ## exception (TimeoutError counted as expected) `gather` would surface
    ## it here.
    await asyncio.gather(*editor_handlers._pending_reload_tasks.values())


async def test_plugin_managed_reload_is_single_flight_per_session(plugin_managed_mode):
    registry = SessionRegistry()
    registry.register(_make_session("old-session"))
    stub = ReloadStubClient(registry=registry, new_session_id="new-session")
    runtime = DirectRuntime(registry=registry, client=stub)

    for _ in range(100):
        result = await editor_handlers.editor_reload_plugin(runtime)
        assert result["status"] == "reload_initiated"

    assert list(editor_handlers._pending_reload_tasks) == ["old-session"]
    await asyncio.gather(*editor_handlers._pending_reload_tasks.values())
    assert editor_handlers._pending_reload_tasks == {}
    assert len([call for call in stub.calls if call["command"] == "reload_plugin"]) == 1


async def test_dispatch_reload_async_swallows_unexpected_errors(plugin_managed_mode):
    """The generic `except Exception` fallback must keep an unexpected
    error from a misbehaving WS send out of the asyncio loop's unhandled
    task path. Direct-await of `_dispatch_reload_async` — without the
    catch this `await` would re-raise the RuntimeError."""
    registry = SessionRegistry()
    registry.register(_make_session("old-session"))

    class RaisingClient:
        async def send(self, *args, **kwargs):
            raise RuntimeError("simulated unexpected failure")

    runtime = DirectRuntime(registry=registry, client=RaisingClient())

    await editor_handlers._dispatch_reload_async(runtime, "old-session")


async def test_dispatch_reload_async_honors_delay(monkeypatch):
    """The `PLUGIN_MANAGED_RELOAD_DELAY_SEC > 0` branch must actually
    sleep before firing the WS command — that's the whole reason the
    delay exists (give the HTTP/SSE response time to flush)."""
    monkeypatch.setattr(editor_handlers, "PLUGIN_MANAGED_RELOAD_DELAY_SEC", 0.05)
    registry = SessionRegistry()
    registry.register(_make_session("old-session"))
    stub = ReloadStubClient(registry=registry, new_session_id="new-session")
    runtime = DirectRuntime(registry=registry, client=stub)

    sleep_calls: list[float] = []
    real_sleep = asyncio.sleep

    async def recording_sleep(delay, *args, **kwargs):
        sleep_calls.append(delay)
        await real_sleep(0)

    monkeypatch.setattr(asyncio, "sleep", recording_sleep)

    await editor_handlers._dispatch_reload_async(runtime, "old-session")

    assert 0.05 in sleep_calls, (
        "_dispatch_reload_async must sleep for PLUGIN_MANAGED_RELOAD_DELAY_SEC "
        "before firing the reload command"
    )
    reload_calls = [c for c in stub.calls if c["command"] == "reload_plugin"]
    assert len(reload_calls) == 1


async def test_reload_plugin_external_path_unchanged_when_not_plugin_managed():
    """The pid-file isn't set by default, so external-server callers keep
    the current sync `wait_for_session` shape that returns new_session_id."""
    assert not runtime_info.is_plugin_managed()
    registry = SessionRegistry()
    registry.register(_make_session("old-session"))
    runtime = DirectRuntime(
        registry=registry,
        client=ReloadStubClient(registry=registry, new_session_id="new-session"),
    )

    result = await editor_handlers.editor_reload_plugin(runtime)

    assert result == {
        "status": "reloaded",
        "old_session_id": "old-session",
        "new_session_id": "new-session",
    }


def test_unregister_active_with_multiple_survivors_clears_active():
    """Disconnect of the active session with ≥2 survivors must not silently
    promote another — that's the 'first-registered wins' routing footgun."""
    registry = SessionRegistry()
    registry.register(_make_session("session-a"))
    registry.register(_make_session("session-b"))
    registry.register(_make_session("session-c"))
    registry.set_active("session-b")

    registry.unregister("session-b")

    assert registry.active_session_id is None
    assert registry.get_active() is None


def test_unregister_active_with_one_survivor_promotes_it():
    """audit-v2 #8: at n=1-survivor the order ambiguity disappears, so
    promote the survivor — solo-user agents would otherwise see opaque
    'no active session' errors after a crash."""
    registry = SessionRegistry()
    registry.register(_make_session("session-a"))
    registry.register(_make_session("session-b"))
    registry.set_active("session-b")

    registry.unregister("session-b")

    assert registry.active_session_id == "session-a"
    assert registry.get_active().session_id == "session-a"


def test_unregister_non_active_session_leaves_active_unchanged():
    registry = SessionRegistry()
    registry.register(_make_session("session-a"))
    registry.register(_make_session("session-b"))
    registry.set_active("session-b")

    registry.unregister("session-a")

    assert registry.active_session_id == "session-b"


def test_register_promotes_first_session_when_no_active():
    """Zero-config single-editor UX: first registration becomes active."""
    registry = SessionRegistry()
    registry.register(_make_session("first"))
    assert registry.active_session_id == "first"

    registry.register(_make_session("second"))
    assert registry.active_session_id == "first"  # unchanged


def test_register_reclaims_active_after_active_disconnected():
    """After the active session disconnects (active cleared), the next
    registration should re-promote — covering the single-editor reload case
    where the same editor disconnects and immediately reconnects."""
    registry = SessionRegistry()
    registry.register(_make_session("old"))
    registry.unregister("old")
    assert registry.active_session_id is None

    registry.register(_make_session("new"))
    assert registry.active_session_id == "new"


# ---------------------------------------------------------------------------
# Editor handler passthrough tests
# ---------------------------------------------------------------------------


async def test_editor_state_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_state(runtime)
    assert result["project_name"] == "TestProject"
    assert client.calls[-1]["command"] == "get_editor_state"


async def test_editor_quit_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_quit(runtime)
    assert result["status"] == "quitting"
    assert client.calls[-1]["command"] == "quit_editor"


async def test_editor_selection_get_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_selection_get(runtime)
    assert result["selected"] == ["/Main/Camera3D"]


async def test_selection_resource_data_handler():
    runtime = DirectRuntime(registry=SessionRegistry(), client=StubClient())
    result = await editor_handlers.selection_resource_data(runtime)
    assert "selected" in result


async def test_logs_resource_data_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.logs_resource_data(runtime)
    assert result["lines"] == [f"line {i}" for i in range(6)]
    assert client.calls[-1]["params"] == {"count": 100}


# ---------------------------------------------------------------------------
# Scene handler tests
# ---------------------------------------------------------------------------


async def test_scene_get_hierarchy_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await scene_handlers.scene_get_hierarchy(runtime, depth=5, offset=0, limit=2)
    assert len(result["nodes"]) == 2
    assert result["total_count"] == 3
    assert result["has_more"] is True
    assert client.calls[-1]["params"] == {"depth": 5, "offset": 0, "limit": 2}


class _PaginatingSceneClient:
    """Stub plugin that paginates server-side and stamps `has_more`."""

    def __init__(self):
        self.calls: list[dict] = []

    async def send(self, command, params=None, session_id=None, timeout=5.0, **_):
        self.calls.append({"command": command, "params": params})
        p = params or {}
        off = int(p.get("offset", 0))
        lim = int(p.get("limit", 0))
        all_nodes = [{"name": f"Node{i}", "type": "Node3D"} for i in range(5)]
        page = all_nodes[off:] if lim <= 0 else all_nodes[off : off + lim]
        return {
            "nodes": page,
            "total_count": len(all_nodes),
            "offset": off,
            "limit": lim,
            "has_more": lim > 0 and off + lim < len(all_nodes),
        }


async def test_scene_get_hierarchy_passthrough_when_plugin_paginates():
    ## A plugin that already paginated must not be sliced again.
    runtime = DirectRuntime(registry=SessionRegistry(), client=_PaginatingSceneClient())
    result = await scene_handlers.scene_get_hierarchy(runtime, depth=5, offset=1, limit=2)
    assert [n["name"] for n in result["nodes"]] == ["Node1", "Node2"]
    assert result["total_count"] == 5
    assert result["offset"] == 1
    assert result["limit"] == 2
    assert result["has_more"] is True
    assert "root" not in result


async def test_scene_get_roots_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await scene_handlers.scene_get_roots(runtime)
    assert result["scenes"] == ["res://main.tscn"]


async def test_current_scene_resource_data_handler():
    runtime = DirectRuntime(registry=SessionRegistry(), client=StubClient())
    result = await scene_handlers.current_scene_resource_data(runtime)
    assert result["current_scene"] == "res://main.tscn"
    assert result["project_name"] == "TestProject"
    assert result["is_playing"] is False


async def test_scene_hierarchy_resource_data_handler():
    runtime = DirectRuntime(registry=SessionRegistry(), client=StubClient())
    result = await scene_handlers.scene_hierarchy_resource_data(runtime)
    assert "nodes" in result
    assert result["total_count"] == 3
    assert result["has_more"] is False
    assert "root" not in result


async def test_scene_create_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await scene_handlers.scene_create(
        runtime,
        path="res://scenes/level.tscn",
        root_type="Node2D",
    )
    assert result["path"] == "res://scenes/level.tscn"
    assert result["root_type"] == "Node2D"
    assert client.calls[-1]["params"] == {"path": "res://scenes/level.tscn", "root_type": "Node2D"}


async def test_scene_create_handler_default_root_type():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await scene_handlers.scene_create(runtime, path="res://new.tscn")
    assert result["root_type"] == "Node3D"
    assert client.calls[-1]["params"] == {"path": "res://new.tscn", "root_type": "Node3D"}


async def test_scene_create_handler_explicit_root_name_forwarded():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await scene_handlers.scene_create(
        runtime,
        path="res://scenes/market.tscn",
        root_type="Node3D",
        root_name="Market",
    )
    # Param must be forwarded to the plugin and echoed in the response.
    assert client.calls[-1]["params"] == {
        "path": "res://scenes/market.tscn",
        "root_type": "Node3D",
        "root_name": "Market",
    }
    assert result["root_name"] == "Market"


async def test_scene_create_handler_omits_empty_root_name():
    # Empty root_name must NOT be sent — plugin should fall back to the filename basename.
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await scene_handlers.scene_create(runtime, path="res://new.tscn", root_name="")
    assert "root_name" not in client.calls[-1]["params"]


async def test_scene_open_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await scene_handlers.scene_open(runtime, path="res://main.tscn")
    assert result["path"] == "res://main.tscn"
    assert client.calls[-1]["params"] == {"path": "res://main.tscn"}


async def test_scene_open_force_reload_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await scene_handlers.scene_open(
        runtime,
        path="res://main.tscn",
        force_reload=True,
    )
    assert result["path"] == "res://main.tscn"
    assert client.calls[-1]["params"] == {
        "path": "res://main.tscn",
        "force_reload": True,
    }


async def test_scene_save_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await scene_handlers.scene_save(runtime)
    assert result["path"] == "res://main.tscn"
    assert client.calls[-1]["command"] == "save_scene"


async def test_scene_save_as_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await scene_handlers.scene_save_as(runtime, path="res://copy.tscn")
    assert result["path"] == "res://copy.tscn"
    assert client.calls[-1]["params"] == {"path": "res://copy.tscn"}


async def test_scene_close_handler_omits_default_discard_flag():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await scene_handlers.scene_close(runtime, path="res://scratch.tscn")
    assert result["path"] == "res://scratch.tscn"
    assert client.calls[-1]["command"] == "close_scene"
    assert client.calls[-1]["params"] == {"path": "res://scratch.tscn"}


async def test_scene_close_handler_forwards_discard_changes():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await scene_handlers.scene_close(runtime, path="res://scratch.tscn", discard_changes=True)
    assert client.calls[-1]["params"] == {"path": "res://scratch.tscn", "discard_changes": True}


async def test_scene_inherit_delegates_file_creation_to_editor():
    params = {"base_path": "res://doors/DoorBase.tscn", "path": "res://doors/LockedDoor.tscn"}
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await scene_handlers.scene_inherit(runtime, **params)
    assert client.calls[-1]["command"] == "inherit_scene"
    assert client.calls[-1]["params"] == params


@pytest.mark.parametrize("rotation", [0, None])
async def test_scene_instantiate_handler_forwards_explicit_values_and_omits_unspecified(rotation):
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await scene_handlers.scene_instantiate(
        runtime, scene_path="res://Door.tscn", rotation_degrees=rotation
    )
    assert client.calls[-1]["command"] == "instantiate_scene"
    assert client.calls[-1]["params"] == {
        "scene_path": "res://Door.tscn",
        "space": "local",
        "rotation_degrees": rotation,
    }


async def test_scene_instantiate_timeout_identifies_how_to_check_before_retry():
    class TimeoutClient(StubClient):
        async def send(self, command, **kwargs):
            if command == "instantiate_scene":
                assert kwargs["timeout"] == 30.0
                raise TimeoutError("Timed out waiting for the editor")
            return await super().send(command, **kwargs)

    runtime = DirectRuntime(registry=SessionRegistry(), client=TimeoutClient())
    with pytest.raises(TimeoutError, match="Check the parent for the new instance before retrying"):
        await scene_handlers.scene_instantiate(runtime, scene_path="res://Door.tscn")


# ---------------------------------------------------------------------------
# Node handler tests
# ---------------------------------------------------------------------------


async def test_node_create_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await node_handlers.node_create(
        runtime,
        type="Sprite2D",
        name="MySprite",
        parent_path="/Main",
    )
    assert result["type"] == "Sprite2D"
    expected = {"type": "Sprite2D", "name": "MySprite", "parent_path": "/Main"}
    assert client.calls[-1]["params"] == expected


async def test_node_find_handler_paginates():
    runtime = DirectRuntime(registry=SessionRegistry(), client=StubClient())
    result = await node_handlers.node_find(runtime, name="Player", offset=0, limit=10)
    assert result["nodes"] == [{"name": "Player", "type": "CharacterBody3D"}]
    assert result["total_count"] == 1


async def test_node_get_properties_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await node_handlers.node_get_properties(runtime, path="/Main/Camera3D")
    assert "properties" in result
    ## No fields -> params stay minimal so existing callers are unaffected.
    assert client.calls[-1]["params"] == {"path": "/Main/Camera3D"}


async def test_node_get_properties_handler_forwards_fields():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await node_handlers.node_get_properties(
        runtime, path="/Main/Camera3D", fields=["fov", "current"]
    )
    assert client.calls[-1]["params"] == {
        "path": "/Main/Camera3D",
        "fields": ["fov", "current"],
    }


async def test_node_get_properties_handler_empty_fields_omitted():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await node_handlers.node_get_properties(runtime, path="/Main/Camera3D", fields=[])
    ## An empty list is not a filter — it must not be forwarded (would filter
    ## everything out plugin-side otherwise).
    assert client.calls[-1]["params"] == {"path": "/Main/Camera3D"}


async def test_node_get_children_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await node_handlers.node_get_children(runtime, path="/Main")
    assert result["children"] == [{"name": "Child1", "type": "Node3D"}]


async def test_node_get_groups_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await node_handlers.node_get_groups(runtime, path="/Main/Enemy")
    assert result["groups"] == ["enemies"]


async def test_node_delete_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await node_handlers.node_delete(runtime, path="/Main/Enemy")
    assert result["path"] == "/Main/Enemy"
    assert result["undoable"] is True
    assert client.calls[-1]["params"] == {"path": "/Main/Enemy"}


async def test_node_reparent_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await node_handlers.node_reparent(
        runtime,
        path="/Main/Player",
        new_parent="/Main/World",
    )
    assert result["new_parent"] == "/Main/World"
    assert result["undoable"] is True
    assert client.calls[-1]["params"] == {"path": "/Main/Player", "new_parent": "/Main/World"}


async def test_node_set_property_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await node_handlers.node_set_property(
        runtime,
        path="/Main/Camera3D",
        property="fov",
        value=90,
    )
    assert result["property"] == "fov"
    assert result["value"] == 90
    assert result["undoable"] is True


async def test_node_rename_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await node_handlers.node_rename(
        runtime,
        path="/Main/Player",
        new_name="Hero",
    )
    assert result["name"] == "Hero"
    assert result["old_name"] == "Player"
    assert result["old_path"] == "/Main/Player"
    assert result["path"] == "/Main/Hero"
    assert result["undoable"] is True
    assert client.calls[-1]["params"] == {"path": "/Main/Player", "new_name": "Hero"}


async def test_node_duplicate_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await node_handlers.node_duplicate(
        runtime,
        path="/Main/Enemy",
        name="Enemy2",
    )
    assert result["original_path"] == "/Main/Enemy"
    assert result["name"] == "Enemy2"
    assert result["undoable"] is True
    assert client.calls[-1]["params"] == {"path": "/Main/Enemy", "name": "Enemy2"}


async def test_node_delete_handler_forwards_scene_file():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await node_handlers.node_delete(
        runtime,
        path="/Main/Enemy",
        scene_file="res://game/main.tscn",
    )
    assert client.calls[-1]["params"] == {
        "path": "/Main/Enemy",
        "scene_file": "res://game/main.tscn",
    }


async def test_node_move_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await node_handlers.node_move(runtime, path="/Main/Camera3D", index=2)
    assert result["new_index"] == 2
    assert result["undoable"] is True
    assert client.calls[-1]["params"] == {"path": "/Main/Camera3D", "index": 2}


async def test_node_set_editable_children_forwards_explicit_state_and_scene_guard():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await node_handlers.node_set_editable_children(
        runtime, path="/Main/Model", editable=False, scene_file="res://main.tscn",
    )
    assert client.calls[-1]["command"] == "set_editable_children"
    assert client.calls[-1]["params"] == {
        "path": "/Main/Model", "editable": False, "scene_file": "res://main.tscn",
    }


async def test_node_set_editable_children_requires_writable():
    client = StubClient()
    client.live_readiness = "importing"
    registry = SessionRegistry()
    registry.register(Session(
        session_id="editable-test", godot_version="4.7", project_path="/tmp/p",
        plugin_version="4.3.1", readiness="importing",
    ))
    runtime = DirectRuntime(registry=registry, client=client)
    with pytest.raises(GodotCommandError):
        await node_handlers.node_set_editable_children(runtime, path="/Main/Model", editable=True)
    assert not any(call["command"] == "set_editable_children" for call in client.calls)


async def test_node_add_to_group_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await node_handlers.node_add_to_group(
        runtime,
        path="/Main/Enemy",
        group="damageable",
    )
    assert result["group"] == "damageable"
    assert result["undoable"] is True
    assert client.calls[-1]["params"] == {"path": "/Main/Enemy", "group": "damageable"}


async def test_node_remove_from_group_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await node_handlers.node_remove_from_group(
        runtime,
        path="/Main/Enemy",
        group="enemies",
    )
    assert result["group"] == "enemies"
    assert result["undoable"] is True
    assert client.calls[-1]["params"] == {"path": "/Main/Enemy", "group": "enemies"}


async def test_editor_selection_set_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_selection_set(
        runtime,
        paths=["/Main/Camera3D", "/Main/World"],
    )
    assert result["selected"] == ["/Main/Camera3D", "/Main/World"]
    assert result["count"] == 2
    assert client.calls[-1]["params"] == {"paths": ["/Main/Camera3D", "/Main/World"]}


# ---------------------------------------------------------------------------
# Testing handler tests
# ---------------------------------------------------------------------------


async def test_run_tests_handler_with_no_params():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await testing_handlers.test_run(runtime)
    assert result["passed"] == 5
    ## The per-call budget always rides in the envelope so the plugin can
    ## derive its between-test abort ceiling from the same constant that
    ## bounds the server-side await (transport-starvation plan D2).
    assert client.calls[-1]["params"] == {
        "timeout_budget_sec": testing_handlers.TEST_RUN_TIMEOUT_SEC
    }


async def test_run_tests_handler_uses_full_suite_timeout():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await testing_handlers.test_run(runtime)
    assert client.calls[-1]["timeout"] == testing_handlers.TEST_RUN_TIMEOUT_SEC
    assert client.calls[-1]["timeout"] > 30.0


async def test_run_tests_handler_with_suite_and_test_name():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await testing_handlers.test_run(runtime, suite="scene", test_name="test_tree")
    assert client.calls[-1]["params"] == {
        "suite": "scene",
        "test_name": "test_tree",
        "timeout_budget_sec": testing_handlers.TEST_RUN_TIMEOUT_SEC,
    }


async def test_run_tests_handler_with_exclude_test_name():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await testing_handlers.test_run(runtime, exclude_test_name="test_flaky")
    assert client.calls[-1]["params"] == {
        "exclude_test_name": "test_flaky",
        "timeout_budget_sec": testing_handlers.TEST_RUN_TIMEOUT_SEC,
    }


async def test_get_test_results_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await testing_handlers.test_results_get(runtime)
    assert result["passed"] == 5
    assert client.calls[-1]["command"] == "get_test_results"


async def test_run_tests_handler_verbose():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await testing_handlers.test_run(runtime, verbose=True)
    assert client.calls[-1]["params"] == {
        "verbose": True,
        "timeout_budget_sec": testing_handlers.TEST_RUN_TIMEOUT_SEC,
    }


async def test_get_test_results_handler_verbose():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await testing_handlers.test_results_get(runtime, verbose=True)
    assert client.calls[-1]["params"] == {"verbose": True}


async def test_input_map_list_handler_with_include_builtin():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await input_map_handlers.input_map_list(runtime, include_builtin=True)
    assert client.calls[-1]["params"] == {"include_builtin": True}


# ---------------------------------------------------------------------------
# Client handler tests
# ---------------------------------------------------------------------------


async def test_client_configure_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await client_handlers.client_configure(runtime, client="codex")
    assert result["client"] == "codex"
    assert client.calls[-1]["command"] == "configure_client"
    assert client.calls[-1]["params"] == {"client": "codex"}
    assert client_handlers.CLIENT_CONFIGURE_TIMEOUT_SECONDS == 85.0
    assert client.calls[-1]["timeout"] == 85.0


async def test_client_remove_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await client_handlers.client_remove(runtime, client="cursor")
    assert result["client"] == "cursor"
    assert client.calls[-1]["command"] == "remove_client"
    assert client.calls[-1]["params"] == {"client": "cursor"}
    assert client_handlers.CLIENT_REMOVE_TIMEOUT_SECONDS == 85.0
    assert client.calls[-1]["timeout"] == 85.0


async def test_client_status_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await client_handlers.client_status(runtime)
    clients = {entry["id"]: entry for entry in result["clients"]}
    assert clients["claude_code"]["status"] == "configured"
    assert clients["codex"]["installed"] is False
    assert client.calls[-1]["command"] == "check_client_status"
    assert client_handlers.CLIENT_STATUS_TIMEOUT_SECONDS == 30.0
    assert client.calls[-1]["timeout"] == 30.0


# ---------------------------------------------------------------------------
# Session handler tests
# ---------------------------------------------------------------------------


def test_session_activate_handler_success():
    registry = SessionRegistry()
    registry.register(_make_session("a"))
    runtime = DirectRuntime(registry=registry, client=StubClient())
    result = session_handlers.session_activate(runtime, "a")
    assert result["status"] == "ok"
    assert result["active_session_id"] == "a"
    assert result["matched"] == "exact_id"


def test_session_activate_handler_not_found():
    runtime = DirectRuntime(registry=SessionRegistry(), client=StubClient())
    result = session_handlers.session_activate(runtime, "nonexistent")
    assert result["status"] == "error"
    assert "No session matches" in result["message"]


def test_session_activate_by_project_name_hint():
    registry = SessionRegistry()
    registry.register(_make_session("aaaa-uuid-1", project_path="/home/user/projects/my_game/"))
    registry.register(_make_session("bbbb-uuid-2", project_path="/home/user/projects/other_tool/"))
    runtime = DirectRuntime(registry=registry, client=StubClient())

    result = session_handlers.session_activate(runtime, "my_game")

    assert result["status"] == "ok"
    assert result["active_session_id"] == "aaaa-uuid-1"
    assert result["matched"] == "hint"
    assert result["matched_name"] == "my_game"


def test_session_activate_by_project_path_substring():
    registry = SessionRegistry()
    registry.register(_make_session("aaaa-uuid-1", project_path="/home/user/projects/my_game/"))
    registry.register(_make_session("bbbb-uuid-2", project_path="/tmp/other/"))
    runtime = DirectRuntime(registry=registry, client=StubClient())

    result = session_handlers.session_activate(runtime, "projects")

    assert result["status"] == "ok"
    assert result["active_session_id"] == "aaaa-uuid-1"


def test_session_activate_ambiguous_hint_errors_with_candidates():
    registry = SessionRegistry()
    registry.register(_make_session("aaaa-uuid", project_path="/home/user/game_project_one/"))
    registry.register(_make_session("bbbb-uuid", project_path="/home/user/game_project_two/"))
    runtime = DirectRuntime(registry=registry, client=StubClient())

    result = session_handlers.session_activate(runtime, "game_project")

    assert result["status"] == "error"
    assert "matched 2 sessions" in result["message"]
    assert len(result["candidates"]) == 2
    candidate_ids = {candidate["session_id"] for candidate in result["candidates"]}
    assert candidate_ids == {"aaaa-uuid", "bbbb-uuid"}


def test_session_activate_exact_id_wins_over_substring_ambiguity():
    """If a hint equals one session's id exactly, it wins even if the string
    would otherwise match other sessions as a substring."""
    registry = SessionRegistry()
    registry.register(_make_session("test", project_path="/tmp/test_one/"))
    registry.register(_make_session("xyz", project_path="/tmp/test_two/"))
    runtime = DirectRuntime(registry=registry, client=StubClient())

    result = session_handlers.session_activate(runtime, "test")

    assert result["status"] == "ok"
    assert result["matched"] == "exact_id"
    assert result["active_session_id"] == "test"


def test_session_activate_no_match_lists_available_sessions():
    registry = SessionRegistry()
    registry.register(_make_session("aaaa", project_path="/home/user/game/"))
    runtime = DirectRuntime(registry=registry, client=StubClient())

    result = session_handlers.session_activate(runtime, "nomatch")

    assert result["status"] == "error"
    assert len(result["available"]) == 1
    assert result["available"][0]["name"] == "game"


def test_session_activate_empty_hint_does_not_match_any():
    registry = SessionRegistry()
    registry.register(_make_session("aaaa"))
    runtime = DirectRuntime(registry=registry, client=StubClient())

    result = session_handlers.session_activate(runtime, "")

    assert result["status"] == "error"


def test_session_resource_data_delegates_to_session_list():
    registry = SessionRegistry()
    registry.register(_make_session("a"))
    runtime = DirectRuntime(registry=registry, client=StubClient())
    result = session_handlers.session_resource_data(runtime)
    assert result["count"] == 1
    assert result["sessions"][0]["session_id"] == "a"


# ---------------------------------------------------------------------------
# Project handler tests
# ---------------------------------------------------------------------------


def test_project_info_resource_data_with_active_session():
    registry = SessionRegistry()
    registry.register(_make_session("proj-1"))
    runtime = DirectRuntime(registry=registry, client=StubClient())
    result = project_handlers.project_info_resource_data(runtime)
    assert result["session_id"] == "proj-1"
    assert "connected_at" not in result


def test_project_info_resource_data_no_session():
    runtime = DirectRuntime(registry=SessionRegistry(), client=StubClient())
    result = project_handlers.project_info_resource_data(runtime)
    assert "No active Godot session" in result["error"]
    assert result["connected"] is False
    assert result["reason"] == "no_active_session"
    assert result["retryable"] is True
    assert "container localhost is not host localhost" in result["hint"]


async def test_filesystem_search_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await filesystem_handlers.filesystem_search(
        runtime,
        name="file",
        type="GDScript",
        path="res://",
        offset=0,
        limit=2,
    )
    assert len(result["files"]) == 2
    assert result["total_count"] == 3
    assert client.calls[-1]["params"] == {"name": "file", "type": "GDScript", "path": "res://"}


async def test_project_settings_set_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await project_handlers.project_settings_set(
        runtime, key="display/window/size/viewport_width", value=1920
    )
    assert result["key"] == "display/window/size/viewport_width"
    assert result["value"] == 1920
    assert client.calls[-1]["command"] == "set_project_setting"
    assert client.calls[-1]["params"] == {
        "key": "display/window/size/viewport_width",
        "value": 1920,
    }


async def test_project_set_main_scene_handler():
    ## #915: settings_set refuses application/run/main_scene, so the only way
    ## to make a scaffolded project bootable is this dedicated plugin command.
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await project_handlers.project_set_main_scene(runtime, path="res://main.tscn")
    assert result["key"] == "application/run/main_scene"
    assert result["path"] == "res://main.tscn"
    assert client.calls[-1]["command"] == "set_main_scene"
    assert client.calls[-1]["params"] == {"path": "res://main.tscn"}


# ---------------------------------------------------------------------------
# Script handler tests
# ---------------------------------------------------------------------------


async def test_script_create_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await script_handlers.script_create(
        runtime,
        path="res://scripts/player.gd",
        content="extends Node3D\n",
    )
    assert result["path"] == "res://scripts/player.gd"
    assert result["undoable"] is False
    assert client.calls[-1]["params"] == {
        "path": "res://scripts/player.gd",
        "content": "extends Node3D\n",
    }


async def test_script_patch_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await script_handlers.script_patch(
        runtime,
        path="res://scripts/player.gd",
        old_text="var speed = 5",
        new_text="var speed = 10",
    )
    assert result["replacements"] == 1
    assert result["undoable"] is False
    assert client.calls[-1]["params"] == {
        "path": "res://scripts/player.gd",
        "old_text": "var speed = 5",
        "new_text": "var speed = 10",
        "replace_all": False,
    }


async def test_script_patch_handler_replace_all():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await script_handlers.script_patch(
        runtime,
        path="res://scripts/player.gd",
        old_text="foo",
        new_text="bar",
        replace_all=True,
    )
    assert client.calls[-1]["params"]["replace_all"] is True


async def test_script_read_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await script_handlers.script_read(runtime, path="res://scripts/player.gd")
    assert result["content"] == "extends Node\n"
    assert client.calls[-1]["params"] == {"path": "res://scripts/player.gd"}


async def test_script_attach_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await script_handlers.script_attach(
        runtime,
        path="/Main/Player",
        script_path="res://scripts/player.gd",
    )
    assert result["script_path"] == "res://scripts/player.gd"
    assert result["undoable"] is True
    assert client.calls[-1]["params"] == {
        "path": "/Main/Player",
        "script_path": "res://scripts/player.gd",
    }


async def test_script_detach_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await script_handlers.script_detach(runtime, path="/Main/Player")
    assert result["removed_script"] == "res://old.gd"
    assert result["undoable"] is True
    assert client.calls[-1]["params"] == {"path": "/Main/Player"}


async def test_script_find_symbols_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await script_handlers.script_find_symbols(
        runtime,
        path="res://scripts/player.gd",
    )
    assert result["class_name"] == "MyClass"
    assert result["function_count"] == 1
    assert result["functions"][0]["name"] == "_ready"
    assert client.calls[-1]["params"] == {"path": "res://scripts/player.gd"}


# ---------------------------------------------------------------------------
# Resource handler tests
# ---------------------------------------------------------------------------


async def test_resource_search_handler_paginates():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await resource_handlers.resource_search(
        runtime,
        type="Material",
        offset=1,
        limit=2,
    )
    assert len(result["resources"]) == 2
    assert result["total_count"] == 4
    assert result["has_more"] is True
    assert client.calls[-1]["params"] == {"type": "Material", "path": ""}


async def test_resource_load_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await resource_handlers.resource_load(runtime, path="res://mat.tres")
    assert result["type"] == "StandardMaterial3D"
    assert result["property_count"] == 1
    assert client.calls[-1]["params"] == {"path": "res://mat.tres"}


async def test_resource_assign_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await resource_handlers.resource_assign(
        runtime,
        path="/Main/Ground",
        property="mesh",
        resource_path="res://cube.tres",
    )
    assert result["resource_type"] == "StandardMaterial3D"
    assert result["undoable"] is True
    assert client.calls[-1]["params"] == {
        "path": "/Main/Ground",
        "property": "mesh",
        "resource_path": "res://cube.tres",
    }


async def test_resource_create_assign_inline_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await resource_handlers.resource_create(
        runtime,
        type="BoxMesh",
        path="/Main/Mesh",
        property="mesh",
        properties={"size": {"x": 2, "y": 2, "z": 2}},
    )
    assert result["resource_class"] == "BoxMesh"
    assert result["undoable"] is True
    assert client.calls[-1]["params"] == {
        "type": "BoxMesh",
        "properties": {"size": {"x": 2, "y": 2, "z": 2}},
        "path": "/Main/Mesh",
        "property": "mesh",
    }


async def test_resource_create_save_to_disk_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await resource_handlers.resource_create(
        runtime,
        type="BoxShape3D",
        resource_path="res://shapes/box.tres",
        overwrite=True,
    )
    assert result["resource_class"] == "BoxShape3D"
    assert result["undoable"] is False
    assert client.calls[-1]["params"] == {
        "type": "BoxShape3D",
        "resource_path": "res://shapes/box.tres",
        "overwrite": True,
    }


async def test_resource_create_minimal_omits_empty_params():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await resource_handlers.resource_create(
        runtime,
        type="BoxMesh",
        path="/Main/Mesh",
        property="mesh",
    )
    # Omitted optional params should NOT appear in the outgoing params dict
    # so the plugin sees a clean "either/or" shape.
    params = client.calls[-1]["params"]
    assert "resource_path" not in params
    assert "overwrite" not in params
    assert "properties" not in params


async def test_resource_get_info_handler_forwards_type():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await resource_handlers.resource_get_info(runtime, type="BoxMesh")
    assert client.calls[-1]["command"] == "get_resource_info"
    assert client.calls[-1]["params"] == {"type": "BoxMesh"}
    assert result["type"] == "BoxMesh"
    assert result["can_instantiate"] is True
    assert any(p["name"] == "size" for p in result["properties"])


async def test_api_get_class_handler_forwards_class_name():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await api_handlers.api_get_class(runtime, class_name="CharacterBody3D")
    assert client.calls[-1]["command"] == "get_class_info"
    assert client.calls[-1]["params"] == {
        "class_name": "CharacterBody3D",
        "include_inherited": False,
        "include_inheritors": False,
        "offset": 0,
        "limit": 100,
    }
    assert result["class_name"] == "CharacterBody3D"


async def test_api_get_class_handler_forwards_options():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await api_handlers.api_get_class(
        runtime,
        class_name="Control",
        sections=["properties"],
        include_inherited=True,
        include_inheritors=True,
        offset=100,
        limit=50,
    )
    assert client.calls[-1]["params"] == {
        "class_name": "Control",
        "sections": ["properties"],
        "include_inherited": True,
        "include_inheritors": True,
        "offset": 100,
        "limit": 50,
    }


async def test_curve_set_points_inline_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    points = [
        {"position": {"x": 0, "y": 0, "z": 0}},
        {"position": {"x": 5, "y": 0, "z": 0}},
    ]
    result = await curve_handlers.curve_set_points(
        runtime,
        points=points,
        path="/Main/Path3D",
        property="curve",
    )
    assert result["point_count"] == 2
    assert result["undoable"] is True
    assert client.calls[-1]["params"] == {
        "points": points,
        "path": "/Main/Path3D",
        "property": "curve",
    }


async def test_curve_set_points_disk_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await curve_handlers.curve_set_points(
        runtime,
        points=[{"position": {"x": 0, "y": 0, "z": 0}}],
        resource_path="res://paths/main.tres",
    )
    assert result["undoable"] is False
    assert client.calls[-1]["params"]["resource_path"] == "res://paths/main.tres"


async def test_curve_set_points_requires_writable():
    from godot_ai.godot_client.client import GodotCommandError
    from godot_ai.sessions.registry import Session

    client = StubClient()
    client.live_readiness = "importing"
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="importing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    with pytest.raises(GodotCommandError):
        await curve_handlers.curve_set_points(
            runtime,
            points=[],
            path="/Main/Path3D",
            property="curve",
        )


async def test_gradient_texture_create_inline_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    stops = [
        {"offset": 0.0, "color": {"r": 1, "g": 0, "b": 0, "a": 1}},
        {"offset": 1.0, "color": {"r": 0, "g": 0, "b": 1, "a": 1}},
    ]
    result = await texture_handlers.gradient_texture_create(
        runtime,
        stops=stops,
        path="/Main/Line",
        property="texture",
        fill="radial",
    )
    assert result["texture_class"] == "GradientTexture2D"
    assert result["stop_count"] == 2
    assert result["fill"] == "radial"
    params = client.calls[-1]["params"]
    assert params["stops"] == stops
    assert params["fill"] == "radial"
    assert params["path"] == "/Main/Line"
    assert params["property"] == "texture"


async def test_gradient_texture_create_requires_writable():
    from godot_ai.godot_client.client import GodotCommandError
    from godot_ai.sessions.registry import Session

    client = StubClient()
    client.live_readiness = "importing"
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="importing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    with pytest.raises(GodotCommandError):
        await texture_handlers.gradient_texture_create(
            runtime,
            stops=[{"offset": 0, "color": "#f00"}, {"offset": 1, "color": "#00f"}],
            path="/Main/Line",
            property="texture",
        )


async def test_noise_texture_create_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await texture_handlers.noise_texture_create(
        runtime,
        noise_type="perlin",
        resource_path="res://textures/noise.tres",
        frequency=0.05,
        seed=42,
        fractal_octaves=4,
    )
    assert result["texture_class"] == "NoiseTexture2D"
    assert result["noise_type"] == "perlin"
    params = client.calls[-1]["params"]
    assert params["noise_type"] == "perlin"
    assert params["frequency"] == 0.05
    assert params["seed"] == 42
    assert params["fractal_octaves"] == 4
    assert params["resource_path"] == "res://textures/noise.tres"


async def test_noise_texture_create_requires_writable():
    from godot_ai.godot_client.client import GodotCommandError
    from godot_ai.sessions.registry import Session

    client = StubClient()
    client.live_readiness = "importing"
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="importing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    with pytest.raises(GodotCommandError):
        await texture_handlers.noise_texture_create(
            runtime, path="/Main/Sprite", property="texture"
        )


async def test_environment_create_inline_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await environment_handlers.environment_create(
        runtime,
        path="/Main/World",
        preset="sunset",
    )
    assert result["preset"] == "sunset"
    assert result["undoable"] is True
    assert client.calls[-1]["params"] == {
        "preset": "sunset",
        "path": "/Main/World",
    }


async def test_environment_create_save_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await environment_handlers.environment_create(
        runtime,
        resource_path="res://environments/night.tres",
        preset="night",
        sky=False,
        overwrite=True,
    )
    assert result["undoable"] is False
    assert client.calls[-1]["params"] == {
        "preset": "night",
        "resource_path": "res://environments/night.tres",
        "sky": False,
        "overwrite": True,
    }


async def test_environment_create_forwards_rich_sky_dict():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    sky = {
        "sky_material": "procedural",
        "sky_top_color": "#0f172a",
        "sky_horizon_color": "#334155",
    }
    result = await environment_handlers.environment_create(
        runtime,
        path="/Main/World",
        preset="night",
        properties={"ambient_light_energy": 0.35},
        sky=sky,
    )
    assert result["undoable"] is True
    assert client.calls[-1]["params"] == {
        "preset": "night",
        "path": "/Main/World",
        "properties": {"ambient_light_energy": 0.35},
        "sky": sky,
    }


async def test_environment_create_requires_writable():
    from godot_ai.godot_client.client import GodotCommandError
    from godot_ai.sessions.registry import Session

    client = StubClient()
    client.live_readiness = "importing"
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="importing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    with pytest.raises(GodotCommandError):
        await environment_handlers.environment_create(runtime, path="/Main/World")


async def test_physics_shape_autofit_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await physics_shape_handlers.physics_shape_autofit(
        runtime,
        path="/Main/Body/Collision",
        source_path="/Main/Body/Mesh",
        shape_type="box",
    )
    assert result["shape_class"] == "BoxShape3D"
    assert result["shape_created"] is True
    assert client.calls[-1]["params"] == {
        "path": "/Main/Body/Collision",
        "source_path": "/Main/Body/Mesh",
        "shape_type": "box",
    }


async def test_physics_shape_autofit_minimal_omits_empty():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await physics_shape_handlers.physics_shape_autofit(runtime, path="/Main/Body/Collision")
    params = client.calls[-1]["params"]
    assert "source_path" not in params
    assert "shape_type" not in params


async def test_physics_shape_autofit_passes_class_name_unchanged():
    """Issue #395: Python handler must forward class-name forms unchanged.

    Normalization between class names ("BoxShape3D") and short forms
    ("box") happens on the GDScript side. The Python layer is agnostic
    and just relays whatever the caller sent.
    """
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await physics_shape_handlers.physics_shape_autofit(
        runtime,
        path="/Main/Body/Collision",
        shape_type="BoxShape3D",
    )
    assert client.calls[-1]["params"]["shape_type"] == "BoxShape3D"


async def test_physics_shape_autofit_requires_writable():
    from godot_ai.godot_client.client import GodotCommandError
    from godot_ai.sessions.registry import Session

    client = StubClient()
    client.live_readiness = "importing"
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="importing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    with pytest.raises(GodotCommandError):
        await physics_shape_handlers.physics_shape_autofit(runtime, path="/Main/Body/Collision")


async def test_multimesh_set_instances_clear_and_saved_mesh():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await resource_handlers.multimesh_set_instances(runtime, "/Fence", [])
    assert client.calls[-1]["command"] == "multimesh_set_instances"
    assert client.calls[-1]["params"] == {"path": "/Fence", "instances": []}
    assert client.calls[-1]["timeout"] == resource_handlers.MULTIMESH_TIMEOUT_SEC

    rows = [{"transform": {"position": [2, 0, 0]}}]
    await resource_handlers.multimesh_set_instances(
        runtime, "/Fence", rows, mesh_path="res://post.tres"
    )
    assert client.calls[-1]["params"] == {
        "path": "/Fence",
        "instances": rows,
        "mesh_path": "res://post.tres",
    }


def test_multimesh_timeout_covers_native_deferred_budget():
    source = (
        Path(__file__).resolve().parents[2] / "plugin/addons/godot_ai/handlers/multimesh_handler.gd"
    ).read_text(encoding="utf-8")
    budget = re.search(r"^const _DEFERRED_TIMEOUT_MS := (\d+)$", source, re.M)
    assert budget and int(budget.group(1)) == resource_handlers.MULTIMESH_PLUGIN_TIMEOUT_MS
    assert resource_handlers.MULTIMESH_TIMEOUT_SEC == int(budget.group(1)) / 1000 + 2


@pytest.mark.parametrize("readiness", ["importing", "playing"])
async def test_multimesh_set_instances_requires_writable(readiness):
    client = StubClient()
    client.live_readiness = readiness
    registry = SessionRegistry()
    registry.register(_make_session(readiness=readiness))
    runtime = DirectRuntime(registry=registry, client=client)
    with pytest.raises(GodotCommandError) as error:
        await resource_handlers.multimesh_set_instances(runtime, "/Fence", [])
    assert error.value.code == "EDITOR_NOT_READY"
    assert all(call["command"] != "multimesh_set_instances" for call in client.calls)


async def test_physics_shape_generate_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await physics_shape_handlers.physics_shape_generate(
        runtime,
        paths=["/Main/Body", "/Main/Wing"],
        shape_type="sphere",
        body_type="area",
    )
    assert result["created"][0]["shape_type"] == "sphere"
    assert result["created"][0]["body_type"] == "area"
    assert client.calls[-1]["command"] == "physics_shape_generate"
    assert client.calls[-1]["params"] == {
        "paths": ["/Main/Body", "/Main/Wing"],
        "shape_type": "sphere",
        "body_type": "area",
    }
    assert client.calls[-1]["timeout"] == physics_shape_handlers.PHYSICS_SHAPE_GENERATE_TIMEOUT_SEC


async def test_physics_shape_generate_threads_scene_file_only_when_given():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await physics_shape_handlers.physics_shape_generate(
        runtime, paths=["/Main/Body"], scene_file="res://main.tscn"
    )
    assert client.calls[-1]["params"]["scene_file"] == "res://main.tscn"
    await physics_shape_handlers.physics_shape_generate(runtime, paths=["/Main/Body"])
    assert "scene_file" not in client.calls[-1]["params"]


async def test_physics_shape_generate_threads_reparent_mesh_only_when_requested():
    """reparent_mesh travels to the plugin only when set; the default payload stays minimal."""
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await physics_shape_handlers.physics_shape_generate(
        runtime,
        paths=["/Main/Body"],
        shape_type="trimesh",
        body_type="area",
        reparent_mesh=True,
    )
    assert client.calls[-1]["params"] == {
        "paths": ["/Main/Body"],
        "shape_type": "trimesh",
        "body_type": "area",
        "reparent_mesh": True,
    }
    await physics_shape_handlers.physics_shape_generate(runtime, paths=["/Main/Body"])
    assert "reparent_mesh" not in client.calls[-1]["params"]


def test_physics_shape_generate_timeout_derives_from_the_plugin_budget():
    """The plugin owns the deferred budget; Python adds only the transport margin."""
    source = (
        Path(__file__).resolve().parents[2]
        / "plugin/addons/godot_ai/handlers/physics_shape_handler.gd"
    ).read_text(encoding="utf-8")
    match = re.search(r"^const _GENERATE_DEFERRED_TIMEOUT_MS := (\d+)$", source, re.M)
    assert match, "the handler must declare _GENERATE_DEFERRED_TIMEOUT_MS"
    assert int(match.group(1)) == physics_shape_handlers.PHYSICS_SHAPE_GENERATE_PLUGIN_TIMEOUT_MS
    assert physics_shape_handlers.PHYSICS_SHAPE_GENERATE_TIMEOUT_SEC == pytest.approx(
        int(match.group(1)) / 1000.0 + 2.0
    )


async def test_physics_shape_generate_defaults():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await physics_shape_handlers.physics_shape_generate(runtime, paths=["/Main/Body"])
    assert client.calls[-1]["params"] == {
        "paths": ["/Main/Body"],
        "shape_type": "box",
        "body_type": "static",
    }


async def test_physics_shape_generate_requires_writable():
    from godot_ai.godot_client.client import GodotCommandError
    from godot_ai.sessions.registry import Session

    client = StubClient()
    client.live_readiness = "importing"
    session = Session(
        session_id="s1",
        godot_version="4.5",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="importing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    with pytest.raises(GodotCommandError):
        await physics_shape_handlers.physics_shape_generate(runtime, paths=["/Main/Body"])


@pytest.mark.parametrize(
    "operation",
    ["create", "set_properties", "sprite_frames_create", "sprite_import", "tileset_create_atlas"],
)
async def test_resource_create_requires_writable(operation):
    """Write tools must raise EDITOR_NOT_READY when editor is importing."""
    from godot_ai.godot_client.client import GodotCommandError
    from godot_ai.sessions.registry import Session

    client = StubClient()
    client.live_readiness = "importing"
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="importing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)

    with pytest.raises(GodotCommandError):
        if operation == "sprite_frames_create":
            await resource_handlers.sprite_frames_create(runtime, "res://frames.tres", [])
        elif operation == "sprite_import":
            await resource_handlers.sprite_import(runtime, "res://a.png")
        elif operation == "tileset_create_atlas":
            from godot_ai.handlers import tileset as tileset_handlers

            await tileset_handlers.tileset_create_atlas(
                runtime, "res://tiles.tres", "res://atlas.png", {"x": 16, "y": 16}, []
            )
        elif operation == "set_properties":
            await resource_handlers.resource_set_properties(
                runtime, path="res://mesh.tres", properties={"size": {"x": 2, "y": 2, "z": 2}}
            )
        else:
            await resource_handlers.resource_create(
                runtime, type="BoxMesh", path="/Main/Mesh", property="mesh"
            )


# ---------------------------------------------------------------------------
# Filesystem handler tests
# ---------------------------------------------------------------------------


async def test_filesystem_read_text_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await filesystem_handlers.filesystem_read_text(
        runtime,
        path="res://project.godot",
    )
    assert result["content"] == "[gd_scene]\n"
    assert result["size"] == 11
    assert client.calls[-1]["params"] == {"path": "res://project.godot"}


async def test_filesystem_write_text_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await filesystem_handlers.filesystem_write_text(
        runtime,
        path="res://data/config.json",
        content='{"key": "val"}',
    )
    assert result["path"] == "res://data/config.json"
    assert result["undoable"] is False
    assert client.calls[-1]["params"] == {
        "path": "res://data/config.json",
        "content": '{"key": "val"}',
    }


async def test_import_reimport_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await filesystem_handlers.filesystem_reimport(
        runtime,
        paths=["res://icon.png", "res://logo.png"],
    )
    assert result["reimported_count"] == 2
    assert result["reimported"] == ["res://icon.png", "res://logo.png"]
    assert client.calls[-1]["params"] == {"paths": ["res://icon.png", "res://logo.png"]}


async def test_filesystem_scan_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await filesystem_handlers.filesystem_scan(runtime)
    assert result["scan_completed"] is True
    assert result["global_classes_registered_delta"] == 1
    last = client.calls[-1]
    assert last["command"] == "scan_filesystem"
    assert last["params"] == {}
    # A full scan can exceed the default 5s command timeout; the handler must
    # request a longer budget than the plugin's 28s internal settle cap.
    assert last["timeout"] == 35.0


async def test_filesystem_scan_runs_while_importing():
    # op="scan" must be issuable even when the active session reports
    # "importing" (a scan already in flight). The handler deliberately skips
    # require_writable so the single-flight plugin path can await the running
    # scan — gating it on readiness like writes do would reject op="scan"
    # exactly when it's most needed.
    from godot_ai.godot_client.client import GodotCommandError

    client = StubClient()
    client.live_readiness = "importing"
    session = _make_session("importing-1", readiness="importing")
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)

    # scan passes straight through to the plugin...
    result = await filesystem_handlers.filesystem_scan(runtime)
    assert result["scan_completed"] is True
    assert client.calls[-1]["command"] == "scan_filesystem"

    # ...while a write op (reimport) on the identical importing session is gated.
    with pytest.raises(GodotCommandError):
        await filesystem_handlers.filesystem_reimport(runtime, paths=["res://a.png"])


async def test_filesystem_move_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await filesystem_handlers.filesystem_move(
        runtime, path="res://old/player.gd", new_path="res://actors/player.gd"
    )
    assert result["new_path"] == "res://actors/player.gd"
    assert result["dependencies_updated"] == ["res://main.tscn"]
    last = client.calls[-1]
    assert last["command"] == "move_file"
    assert last["params"] == {"path": "res://old/player.gd", "new_path": "res://actors/player.gd"}
    # The plugin walks every resource in the project to find owners; give it
    # scan-class headroom rather than the 5s default.
    assert last["timeout"] == 35.0


async def test_filesystem_rename_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await filesystem_handlers.filesystem_rename(
        runtime, path="res://old/player.gd", new_name="hero.gd"
    )
    assert result["new_path"] == "res://old/hero.gd"
    last = client.calls[-1]
    assert last["command"] == "rename_file"
    assert last["params"] == {"path": "res://old/player.gd", "new_name": "hero.gd"}
    assert last["timeout"] == 35.0


async def test_filesystem_remove_handler_defaults_to_trash():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await filesystem_handlers.filesystem_remove(runtime, path="res://scratch.txt")
    assert result["trashed"] is True
    last = client.calls[-1]
    assert last["command"] == "remove_file"
    # Both flags are always sent explicitly so the plugin never guesses.
    assert last["params"] == {"path": "res://scratch.txt", "force": False, "permanent": False}
    assert last["timeout"] == 35.0


async def test_filesystem_remove_handler_passes_force_and_permanent():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await filesystem_handlers.filesystem_remove(
        runtime, path="res://scratch.txt", force=True, permanent=True
    )
    assert result["trashed"] is False
    assert client.calls[-1]["params"] == {
        "path": "res://scratch.txt",
        "force": True,
        "permanent": True,
    }


class _SlowReorganizeClient(StubClient):
    """Holds each move/rename/remove open and records how many overlap."""

    def __init__(self):
        super().__init__()
        self.running = 0
        self.most_at_once = 0
        self.release = asyncio.Event()

    async def send(self, command, params=None, session_id=None, timeout=5.0, hint_policy=None):
        if command not in ("move_file", "rename_file", "remove_file"):
            return await super().send(command, params, session_id, timeout, hint_policy)
        self.running += 1
        self.most_at_once = max(self.most_at_once, self.running)
        try:
            await self.release.wait()
            return await super().send(command, params, session_id, timeout, hint_policy)
        finally:
            self.running -= 1


@pytest.fixture(autouse=True)
def _fresh_reorganize_queues():
    # A lock belongs to the event loop that first waited on it, and a
    # traceback can keep one alive into the next test's loop.
    filesystem_handlers._reorganize_locks.clear()
    filesystem_handlers._reorganize_waiting.clear()
    yield


def _connected(*session_ids):
    registry = SessionRegistry()
    for session_id in session_ids:
        registry.register(_make_session(session_id))
    return registry


async def test_parallel_filesystem_reorganize_calls_wait_their_turn():
    # The plugin refuses a second mutation with MUTATION_BUSY (#1439), so the
    # server sends one at a time per editor.
    client = _SlowReorganizeClient()
    runtime = DirectRuntime(registry=_connected("editor-a"), client=client, session_id="editor-a")
    calls = [
        asyncio.create_task(filesystem_handlers.filesystem_remove(runtime, path="res://a.txt")),
        asyncio.create_task(filesystem_handlers.filesystem_remove(runtime, path="res://b.txt")),
        asyncio.create_task(
            filesystem_handlers.filesystem_rename(runtime, path="res://c.gd", new_name="d.gd")
        ),
    ]
    for _ in range(10):
        await asyncio.sleep(0)
    assert client.running == 1
    client.release.set()
    await asyncio.gather(*calls)
    assert client.most_at_once == 1
    sent = [c["command"] for c in client.calls if c["command"].endswith("_file")]
    assert sent == ["remove_file", "remove_file", "rename_file"]


async def test_filesystem_reorganize_queue_is_per_editor():
    client = _SlowReorganizeClient()
    registry = _connected("editor-a", "editor-b")
    first = DirectRuntime(registry=registry, client=client, session_id="editor-a")
    second = DirectRuntime(registry=registry, client=client, session_id="editor-b")
    calls = [
        asyncio.create_task(filesystem_handlers.filesystem_remove(first, path="res://a.txt")),
        asyncio.create_task(filesystem_handlers.filesystem_remove(second, path="res://a.txt")),
    ]
    for _ in range(10):
        await asyncio.sleep(0)
    assert client.running == 2
    client.release.set()
    await asyncio.gather(*calls)


async def test_filesystem_reorganize_call_is_sent_when_its_turn_never_comes(monkeypatch):
    # A bounded wait: the plugin then answers for the call, as it did before.
    monkeypatch.setattr(filesystem_handlers, "_REORGANIZE_QUEUE_SECONDS", 0.01)
    client = _SlowReorganizeClient()
    runtime = DirectRuntime(registry=_connected("editor-a"), client=client, session_id="editor-a")
    calls = [
        asyncio.create_task(filesystem_handlers.filesystem_remove(runtime, path="res://a.txt")),
        asyncio.create_task(filesystem_handlers.filesystem_remove(runtime, path="res://b.txt")),
    ]
    await asyncio.sleep(0.05)
    assert client.running == 2
    client.release.set()
    await asyncio.gather(*calls)
    # The late call did not hold the turn, so the queue is free again.
    await filesystem_handlers.filesystem_remove(runtime, path="res://c.txt")


async def test_filesystem_reorganize_call_without_an_editor_does_not_wait():
    # A call that starts with no editor selected must not sit in a queue
    # while one becomes active: it would then be sent there.
    client = _SlowReorganizeClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    assert runtime.active_session_id is None
    calls = [
        asyncio.create_task(filesystem_handlers.filesystem_remove(runtime, path="res://a.txt")),
        asyncio.create_task(filesystem_handlers.filesystem_remove(runtime, path="res://b.txt")),
    ]
    for _ in range(10):
        await asyncio.sleep(0)
    assert client.running == 2
    client.release.set()
    await asyncio.gather(*calls)


async def test_filesystem_reorganize_call_for_a_disconnected_editor_does_not_wait():
    # Naming an editor that is not connected must reach the disconnected
    # answer at once, not wait behind a call the editor left unfinished.
    client = _SlowReorganizeClient()
    registry = _connected("editor-a")
    runtime = DirectRuntime(registry=registry, client=client, session_id="editor-a")
    held = asyncio.create_task(filesystem_handlers.filesystem_remove(runtime, path="res://a.txt"))
    for _ in range(10):
        await asyncio.sleep(0)
    assert client.running == 1
    registry.unregister("editor-a")
    late = DirectRuntime(registry=registry, client=client, session_id="editor-a")
    call = asyncio.create_task(filesystem_handlers.filesystem_remove(late, path="res://b.txt"))
    for _ in range(10):
        await asyncio.sleep(0)
    assert client.running == 2
    client.release.set()
    await asyncio.gather(held, call)


async def test_filesystem_reorganize_queue_holds_a_limited_number_of_calls(monkeypatch):
    # Waiting calls occupy HTTP slots shared by every editor, so a burst
    # past the limit is sent at once and the plugin answers for it.
    monkeypatch.setattr(filesystem_handlers, "_REORGANIZE_QUEUE_LIMIT", 2)
    client = _SlowReorganizeClient()
    runtime = DirectRuntime(registry=_connected("editor-a"), client=client, session_id="editor-a")
    calls = [
        asyncio.create_task(filesystem_handlers.filesystem_remove(runtime, path=f"res://{n}.txt"))
        for n in range(5)
    ]
    for _ in range(10):
        await asyncio.sleep(0)
    # One holds the turn, two wait, two were sent without waiting.
    assert client.running == 3
    client.release.set()
    await asyncio.gather(*calls)
    assert filesystem_handlers._reorganize_waiting == {}


async def test_filesystem_reorganize_queue_limit_holds_while_a_turn_is_handed_over(monkeypatch):
    # The lock reads free between a release and the next waiter resuming.
    monkeypatch.setattr(filesystem_handlers, "_REORGANIZE_QUEUE_LIMIT", 2)
    client = _SlowReorganizeClient()
    runtime = DirectRuntime(registry=_connected("editor-a"), client=client, session_id="editor-a")

    def remove(name):
        return asyncio.create_task(filesystem_handlers.filesystem_remove(runtime, path=name))

    lock = filesystem_handlers._reorganize_locks["editor-a"] = asyncio.Lock()
    await lock.acquire()
    calls = [remove(f"res://{n}.txt") for n in range(2)]
    for _ in range(10):
        await asyncio.sleep(0)
    assert filesystem_handlers._reorganize_waiting == {"editor-a": 2}
    # These start in the handoff window: after the release, before a waiter resumes.
    calls += [remove(f"res://late{n}.txt") for n in range(3)]
    lock.release()
    assert not lock.locked()
    for _ in range(10):
        await asyncio.sleep(0)
    # The three late calls were sent at once; one waiter got the turn.
    assert client.running == 4
    client.release.set()
    await asyncio.gather(*calls)


async def test_filesystem_reorganize_queue_has_a_limit_across_editors(monkeypatch):
    monkeypatch.setattr(filesystem_handlers, "_REORGANIZE_QUEUE_TOTAL", 1)
    client = _SlowReorganizeClient()
    registry = _connected("editor-a", "editor-b")
    first = DirectRuntime(registry=registry, client=client, session_id="editor-a")
    second = DirectRuntime(registry=registry, client=client, session_id="editor-b")
    calls = [
        asyncio.create_task(filesystem_handlers.filesystem_remove(runtime, path=f"res://{n}.txt"))
        for runtime in (first, second)
        for n in range(2)
    ]
    for _ in range(10):
        await asyncio.sleep(0)
    # Each editor runs one; one call waits; the other was sent at once.
    assert client.running == 3
    client.release.set()
    await asyncio.gather(*calls)


async def test_waiting_filesystem_reorganize_call_fails_when_its_editor_reconnects():
    # A call in flight fails on disconnect. One still waiting must too,
    # even when the editor is back under the same id by its turn.
    client = _SlowReorganizeClient()
    # Same connect time on both connections: a coarse clock can do that.
    connected_at = datetime(2026, 1, 1, tzinfo=timezone.utc)
    registry = SessionRegistry()
    registry.register(_make_session("editor-a", connected_at=connected_at))
    runtime = DirectRuntime(registry=registry, client=client, session_id="editor-a")
    held = asyncio.create_task(filesystem_handlers.filesystem_remove(runtime, path="res://a.txt"))
    waiting = asyncio.create_task(
        filesystem_handlers.filesystem_remove(runtime, path="res://b.txt")
    )
    for _ in range(10):
        await asyncio.sleep(0)
    registry.unregister("editor-a")
    registry.register(_make_session("editor-a", connected_at=connected_at))
    client.release.set()
    await held
    with pytest.raises(GodotCommandError) as excinfo:
        await waiting
    assert excinfo.value.code == ErrorCode.PLUGIN_DISCONNECTED
    assert excinfo.value.data["retryable"] is True
    assert excinfo.value.data["reason"] == "disconnected_while_queued"
    removed = [c["params"]["path"] for c in client.calls if c["command"] == "remove_file"]
    assert removed == ["res://a.txt"]
    # The queue is free for the new connection.
    await filesystem_handlers.filesystem_remove(
        DirectRuntime(registry=registry, client=client, session_id="editor-a"), path="res://c.txt"
    )


async def test_cancelled_filesystem_reorganize_call_is_never_sent():
    client = _SlowReorganizeClient()
    runtime = DirectRuntime(registry=_connected("editor-a"), client=client, session_id="editor-a")
    first = asyncio.create_task(filesystem_handlers.filesystem_remove(runtime, path="res://a.txt"))
    waiting = asyncio.create_task(
        filesystem_handlers.filesystem_remove(runtime, path="res://b.txt")
    )
    for _ in range(10):
        await asyncio.sleep(0)
    # Cancel as the turn is handed over: the first call finishes in the same
    # loop step, so the grant and the cancellation race.
    client.release.set()
    waiting.cancel()
    await first
    with pytest.raises(asyncio.CancelledError):
        await waiting
    sent = [c["params"]["path"] for c in client.calls if c["command"] == "remove_file"]
    assert sent == ["res://a.txt"]
    await asyncio.wait_for(
        filesystem_handlers.filesystem_remove(runtime, path="res://c.txt"), timeout=1.0
    )


async def test_failed_filesystem_reorganize_call_frees_the_queue():
    client = StubClient()
    client.live_readiness = "importing"
    registry = SessionRegistry()
    registry.register(_make_session("editor-a", readiness="importing"))
    runtime = DirectRuntime(registry=registry, client=client, session_id="editor-a")
    with pytest.raises(GodotCommandError):
        await filesystem_handlers.filesystem_remove(runtime, path="res://a.txt")
    client.live_readiness = "ready"
    await asyncio.wait_for(
        filesystem_handlers.filesystem_remove(runtime, path="res://a.txt"), timeout=1.0
    )
    assert client.calls[-1]["command"] == "remove_file"


async def test_filesystem_reorganize_ops_are_gated_while_importing():
    # move/rename/remove mutate the project on disk and must respect the
    # same readiness gate as write_text/reimport (unlike scan).
    from godot_ai.godot_client.client import GodotCommandError

    client = StubClient()
    client.live_readiness = "importing"
    session = _make_session("importing-2", readiness="importing")
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)

    with pytest.raises(GodotCommandError):
        await filesystem_handlers.filesystem_move(runtime, path="res://a.gd", new_path="res://b.gd")
    with pytest.raises(GodotCommandError):
        await filesystem_handlers.filesystem_rename(runtime, path="res://a.gd", new_name="b.gd")
    with pytest.raises(GodotCommandError):
        await filesystem_handlers.filesystem_remove(runtime, path="res://a.gd")
    reorganize_commands = {"move_file", "rename_file", "remove_file"}
    assert not [c for c in client.calls if c["command"] in reorganize_commands]


async def test_filesystem_search_handler_empty_params():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await filesystem_handlers.filesystem_search(runtime)
    assert client.calls[-1]["params"] == {}


async def test_project_settings_resource_data_collects_errors():
    """When a setting fetch raises, the error is collected not propagated."""

    class FailingClient(StubClient):
        async def send(self, command, params=None, **kwargs):
            if command == "get_project_setting":
                key = params["key"] if params else ""
                if key == "application/config/name":
                    raise RuntimeError("connection lost")
            return await super().send(command, params, **kwargs)

    runtime = DirectRuntime(registry=SessionRegistry(), client=FailingClient())
    result = await project_handlers.project_settings_resource_data(runtime)
    assert result["errors"] is not None
    error_keys = [e["key"] for e in result["errors"]]
    assert "application/config/name" in error_keys
    # Other settings should still succeed
    assert len(result["settings"]) == len(project_handlers.COMMON_SETTINGS) - 1


# ---------------------------------------------------------------------------
# Signal handler tests
# ---------------------------------------------------------------------------


async def test_signal_list_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await signal_handlers.signal_list(runtime, path="/Main/Player")
    assert result["signal_count"] == 2
    assert result["signals"][0]["name"] == "ready"
    assert client.calls[-1]["command"] == "list_signals"
    assert client.calls[-1]["params"] == {"path": "/Main/Player", "include_editor": False}


async def test_signal_connect_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await signal_handlers.signal_connect(
        runtime,
        path="/Main/Button",
        signal="pressed",
        target="/Main/Player",
        method="_on_button_pressed",
    )
    assert result["signal"] == "pressed"
    assert result["undoable"] is True
    assert client.calls[-1]["command"] == "connect_signal"


async def test_signal_disconnect_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await signal_handlers.signal_disconnect(
        runtime,
        path="/Main/Button",
        signal="pressed",
        target="/Main/Player",
        method="_on_button_pressed",
    )
    assert result["signal"] == "pressed"
    assert result["undoable"] is True
    assert client.calls[-1]["command"] == "disconnect_signal"


# ---------------------------------------------------------------------------
# Autoload handler tests
# ---------------------------------------------------------------------------


async def test_autoload_list_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await autoload_handlers.autoload_list(runtime)
    assert result["count"] == 1
    assert result["autoloads"][0]["name"] == "GameManager"
    assert client.calls[-1]["command"] == "list_autoloads"


async def test_autoload_add_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await autoload_handlers.autoload_add(
        runtime, name="AudioBus", path="res://autoloads/audio_bus.gd"
    )
    assert result["name"] == "AudioBus"
    assert result["path"] == "res://autoloads/audio_bus.gd"
    assert client.calls[-1]["command"] == "add_autoload"


async def test_autoload_remove_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await autoload_handlers.autoload_remove(runtime, name="GameManager")
    assert result["name"] == "GameManager"
    assert result["removed"] is True
    assert client.calls[-1]["command"] == "remove_autoload"


# ---------------------------------------------------------------------------
# Input map handler tests
# ---------------------------------------------------------------------------


async def test_input_map_list_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await input_map_handlers.input_map_list(runtime)
    assert result["count"] == 2
    assert result["actions"][0]["name"] == "ui_accept"
    assert client.calls[-1]["command"] == "list_actions"


async def test_input_map_add_action_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await input_map_handlers.input_map_add_action(runtime, action="jump", deadzone=0.3)
    assert result["action"] == "jump"
    assert result["deadzone"] == 0.3
    assert client.calls[-1]["command"] == "add_action"


async def test_input_map_ensure_action_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await input_map_handlers.input_map_ensure_action(runtime, action="jump", deadzone=0.3)
    assert result["action"] == "jump"
    assert result["deadzone"] == 0.3
    assert client.calls[-1]["command"] == "ensure_action"


async def test_input_map_remove_action_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await input_map_handlers.input_map_remove_action(runtime, action="jump")
    assert result["action"] == "jump"
    assert result["removed"] is True
    assert client.calls[-1]["command"] == "remove_action"


async def test_input_map_bind_event_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await input_map_handlers.input_map_bind_event(
        runtime, action="jump", event_type="key", keycode="Space"
    )
    assert result["action"] == "jump"
    assert result["event"]["type"] == "key"
    assert client.calls[-1]["command"] == "bind_event"
    assert client.calls[-1]["params"]["keycode"] == "Space"


async def test_input_map_ensure_binding_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await input_map_handlers.input_map_ensure_binding(
        runtime, action="jump", event_type="key", keycode="Space"
    )
    assert result["action"] == "jump"
    assert result["event"]["type"] == "key"
    assert client.calls[-1]["command"] == "ensure_binding"
    assert client.calls[-1]["params"]["deadzone"] == 0.5
    assert client.calls[-1]["params"]["keycode"] == "Space"


# ---------------------------------------------------------------------------
# Logs clear handler tests
# ---------------------------------------------------------------------------


async def test_logs_clear_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.logs_clear(runtime)
    assert result["cleared_count"] == 5
    assert client.calls[-1]["command"] == "clear_logs"
    assert client.calls[-1]["params"] == {}


async def test_logs_clear_handler_passes_clear_debugger_errors_opt_in():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await editor_handlers.logs_clear(runtime, clear_debugger_errors=True)
    assert client.calls[-1]["command"] == "clear_logs"
    assert client.calls[-1]["params"] == {"clear_debugger_errors": True}


# ---------------------------------------------------------------------------
# Project run/stop handler tests
# ---------------------------------------------------------------------------


async def test_project_run_handler_default_mode():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await project_handlers.project_run(runtime)
    assert result["mode"] == "main"
    assert client.calls[-1]["command"] == "run_project"
    assert client.calls[-1]["params"] == {"mode": "main"}


async def test_project_run_handler_current_mode():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await project_handlers.project_run(runtime, mode="current")
    assert result["mode"] == "current"
    assert client.calls[-1]["params"] == {"mode": "current"}


async def test_project_run_handler_custom_mode():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await project_handlers.project_run(
        runtime, mode="custom", scene="res://levels/level1.tscn"
    )
    assert result["mode"] == "custom"
    assert client.calls[-1]["params"] == {
        "mode": "custom",
        "scene": "res://levels/level1.tscn",
    }


async def test_project_run_handler_autosave_default_omits_param():
    # Issue #81: default autosave=True keeps the wire format minimal — older
    # plugins never see the new key and behavior stays identical.
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await project_handlers.project_run(runtime)
    assert "autosave" not in client.calls[-1]["params"]


async def test_project_run_handler_autosave_false_forwarded():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await project_handlers.project_run(runtime, mode="current", autosave=False)
    assert client.calls[-1]["params"] == {"mode": "current", "autosave": False}


async def test_project_stop_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await project_handlers.project_stop(runtime)
    assert result["stopped"] is True
    assert client.calls[-1]["command"] == "stop_project"


async def test_project_stop_handler_passes_through_idempotent_payload():
    """Idempotent-stop path (was_running=false) flows through the Python wrapper
    untouched. Regression for the fleet-wide INVALID_PARAMS pattern: 87 unique
    installs/24h hit the old "Project is not running" error. The plugin now
    returns success; the Python handler must not re-wrap it as an error.
    """

    class IdempotentStopClient(StubClient):
        async def send(self, command, params=None, session_id=None, timeout=5.0, hint_policy=None):
            self.calls.append({"command": command, "params": params})
            return {
                "stopped": True,
                "was_running": False,
                "undoable": False,
                "reason": "Project was not running; no action taken",
            }

    client = IdempotentStopClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await project_handlers.project_stop(runtime)
    assert result["stopped"] is True
    assert result["was_running"] is False


async def test_project_run_handler_passes_through_already_running_payload():
    """Idempotent-run path (was_already_running=true) flows through unchanged."""

    class AlreadyRunningClient(StubClient):
        async def send(self, command, params=None, session_id=None, timeout=5.0, hint_policy=None):
            self.calls.append({"command": command, "params": params})
            return {
                "mode": (params or {}).get("mode", "main"),
                "scene": "",
                "autosave": True,
                "was_already_running": True,
                "undoable": False,
            }

    client = AlreadyRunningClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await project_handlers.project_run(runtime)
    assert result["was_already_running"] is True
    assert result["mode"] == "main"


# ---------------------------------------------------------------------------
# Performance monitor handler tests
# ---------------------------------------------------------------------------


# ---------------------------------------------------------------------------
# Screenshot handler tests
# ---------------------------------------------------------------------------


async def test_editor_screenshot_handler_with_image():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_screenshot(runtime, include_image=True)
    # Returns a list of [TextContent, McpImage]
    assert isinstance(result, list)
    assert len(result) == 2
    assert result[0].type == "text"
    assert client.calls[-1]["command"] == "take_screenshot"


async def test_editor_screenshot_handler_without_image():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_screenshot(runtime, include_image=False)
    # Returns just metadata dict
    assert isinstance(result, dict)
    assert result["source"] == "viewport"
    assert result["width"] == 1
    assert result["original_width"] == 100
    assert "image_base64" not in result


@pytest.mark.parametrize("readiness", ["importing", "playing"])
async def test_editor_screenshot_file_write_requires_writable(readiness):
    client = StubClient()
    client.live_readiness = readiness
    registry = SessionRegistry()
    registry.register(_make_session(readiness=readiness))
    runtime = DirectRuntime(registry=registry, client=client)
    with pytest.raises(GodotCommandError) as error:
        await editor_handlers.editor_screenshot(
            runtime, source="cinematic", save_to="res://captures/frame.png"
        )
    assert error.value.code == "EDITOR_NOT_READY"
    assert not any(call["command"] == "take_screenshot" for call in client.calls)

    result = await editor_handlers.editor_screenshot(runtime, include_image=False)
    assert result["source"] == "viewport"
    assert client.calls[-1]["command"] == "take_screenshot"


async def test_editor_screenshot_handler_passes_source():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await editor_handlers.editor_screenshot(runtime, source="game", include_image=False)
    assert client.calls[-1]["params"]["source"] == "game"


async def test_editor_screenshot_game_stale_metadata_passthrough():
    """#777: a frozen-main-loop game capture returns the last rendered frame
    flagged stale; the handler must surface stale_frame/frames_drawn/note in
    the metadata instead of dropping them."""
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_screenshot(runtime, source="game", include_image=False)
    assert result["stale_frame"] is True
    assert result["frames_drawn"] == 42
    assert "backgrounded" in result["note"]


async def test_editor_screenshot_viewport_has_no_stale_metadata():
    """Staleness keys are game-source only; viewport captures must not grow
    them from the passthrough list."""
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_screenshot(
        runtime, source="viewport", include_image=False
    )
    assert "stale_frame" not in result
    assert "frames_drawn" not in result
    assert "note" not in result


async def test_editor_screenshot_timeout_exceeds_plugin_deferred_timeout():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await editor_handlers.editor_screenshot(runtime, source="game", include_image=False)
    assert client.calls[-1]["timeout"] == editor_handlers.GAME_SCREENSHOT_TIMEOUT_SEC
    assert client.calls[-1]["timeout"] > 30.0


async def test_editor_screenshot_viewport_uses_common_case_timeout():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await editor_handlers.editor_screenshot(runtime, source="viewport", include_image=False)
    assert client.calls[-1]["timeout"] == editor_handlers.SCREENSHOT_TIMEOUT_SEC
    assert client.calls[-1]["timeout"] == 15.0


async def test_editor_screenshot_handler_passes_max_resolution():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await editor_handlers.editor_screenshot(runtime, max_resolution=1024, include_image=False)
    assert client.calls[-1]["params"]["max_resolution"] == 1024


async def test_editor_screenshot_handler_passes_view_target():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_screenshot(
        runtime, view_target="/Main/MyCube", include_image=False
    )
    assert client.calls[-1]["params"]["view_target"] == "/Main/MyCube"
    assert result["view_target"] == "/Main/MyCube"
    assert result["view_target_count"] == 1
    # AABB metadata always included for view_target responses
    assert result["aabb_center"] == [1.0, 0.5, 0.0]
    assert result["aabb_size"] == [3.0, 2.0, 2.0]
    assert result["aabb_longest_ground_axis"] == "x"


async def test_editor_screenshot_handler_omits_view_target_when_empty():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_screenshot(runtime, include_image=False)
    assert "view_target" not in client.calls[-1]["params"]
    assert "view_target" not in result


async def test_editor_screenshot_handler_passes_comma_view_target():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_screenshot(
        runtime, view_target="/Main/A,/Main/B", include_image=False
    )
    assert client.calls[-1]["params"]["view_target"] == "/Main/A,/Main/B"
    assert result["view_target"] == "/Main/A,/Main/B"
    assert result["view_target_count"] == 2


async def test_editor_screenshot_handler_forwards_user_prompt():
    """Vision Routing: a caller-supplied user_prompt must reach the plugin so
    the vision model can describe what the agent is looking for."""
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await editor_handlers.editor_screenshot(runtime, user_prompt="Why is the spider red?")
    assert client.calls[-1]["params"]["user_prompt"] == "Why is the spider red?"


async def test_editor_screenshot_handler_omits_empty_user_prompt():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await editor_handlers.editor_screenshot(runtime, user_prompt="")
    assert "user_prompt" not in client.calls[-1]["params"]


async def test_editor_screenshot_routed_metadata_forwarded_without_image():
    """Vision Routing: a capture the plugin routed through a vision API
    carries `vision_description` / `routed_via`; with include_image=False
    they must surface in the returned metadata."""
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    original_send = client.send

    async def routed_send(command: str, params: dict | None = None, **kwargs):
        result = await original_send(command, params, **kwargs)
        if command == "take_screenshot":
            result["render_mode"] = params["render_mode"]
            result["routed_via"] = "groq:qwen/qwen3.6-27b"
            result["vision_description"] = "A rusty spider robot on a platform."
        return result

    client.send = routed_send  # type: ignore[method-assign]
    result = await editor_handlers.editor_screenshot(
        runtime, render_mode="unshaded", include_image=False
    )
    assert result["render_mode"] == "unshaded"
    assert result["routed_via"] == "groq:qwen/qwen3.6-27b"
    assert "spider" in result["vision_description"]


async def test_editor_screenshot_routed_drops_image_block():
    """Vision Routing: when the plugin replaced the image with a text
    description (`routed_via` set), the handler must not forward an image
    block - a text-only model cannot use it, and the placeholder would
    waste tokens. Only the metadata text is returned."""
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)

    original_send = client.send

    async def routed_send(command: str, params: dict | None = None, **kwargs):
        result = await original_send(command, params, **kwargs)
        if command == "take_screenshot":
            result["routed_via"] = "groq:qwen/qwen3.6-27b"
            result["vision_description"] = "A rusty spider robot on a platform."
        return result

    client.send = routed_send  # type: ignore[method-assign]
    result = await editor_handlers.editor_screenshot(runtime, include_image=True)
    assert isinstance(result, list)
    assert len(result) == 1
    assert result[0].type == "text"
    assert '"routed_via": "groq:qwen/qwen3.6-27b"' in result[0].text
    assert "vision_description" in result[0].text
    assert "spider" in result[0].text


async def test_editor_screenshot_handler_coverage_passes_param():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await editor_handlers.editor_screenshot(
        runtime, view_target="/Main/X", coverage=True, include_image=False
    )
    assert client.calls[-1]["params"]["coverage"] is True
    assert client.calls[-1]["params"]["view_target"] == "/Main/X"


async def test_editor_screenshot_handler_coverage_multi_image():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_screenshot(
        runtime, view_target="/Main/X", coverage=True, include_image=True
    )
    # 1 text metadata + 2 images
    assert isinstance(result, list)
    assert len(result) == 3
    assert result[0].type == "text"
    import json

    meta = json.loads(result[0].text)
    assert meta["coverage"] is True
    assert meta["image_count"] == 2
    assert len(meta["images"]) == 2
    assert meta["images"][0]["label"] == "establishing"
    assert meta["images"][1]["label"] == "top"
    assert meta["images"][1].get("ortho") is True
    assert meta["aabb_center"] == [1.0, 0.5, 0.0]
    assert meta["aabb_size"] == [3.0, 2.0, 2.0]
    assert meta["aabb_longest_ground_axis"] == "x"


async def test_editor_screenshot_handler_coverage_no_image():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_screenshot(
        runtime, view_target="/Main/X", coverage=True, include_image=False
    )
    assert isinstance(result, dict)
    assert result["coverage"] is True
    assert result["image_count"] == 2
    assert len(result["images"]) == 2
    assert "image_base64" not in result
    assert "aabb_center" in result
    assert "aabb_size" in result
    assert "aabb_longest_ground_axis" in result


async def test_editor_screenshot_handler_custom_angles():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_screenshot(
        runtime,
        view_target="/Main/X",
        elevation=45.0,
        azimuth=90.0,
        include_image=False,
    )
    assert client.calls[-1]["params"]["elevation"] == 45.0
    assert client.calls[-1]["params"]["azimuth"] == 90.0
    assert result["elevation"] == 45.0
    assert result["azimuth"] == 90.0


async def test_editor_screenshot_handler_view_target_not_found_single():
    class NotFoundClient:
        async def send(self, command, params=None, session_id=None, timeout=5.0, hint_policy=None):
            return {
                "source": "viewport",
                "width": 1,
                "height": 1,
                "original_width": 100,
                "original_height": 100,
                "format": "png",
                "image_base64": "",
                "view_target": params["view_target"],
                "view_target_count": 2,
                "view_target_not_found": ["/Main/Missing"],
            }

    runtime = DirectRuntime(registry=SessionRegistry(), client=NotFoundClient())
    result = await editor_handlers.editor_screenshot(
        runtime, view_target="/Main/X,/Main/Missing", include_image=False
    )
    assert result["view_target_not_found"] == ["/Main/Missing"]
    assert result["view_target_count"] == 2


async def test_editor_screenshot_handler_view_target_not_found_coverage():
    class NotFoundCoverageClient:
        async def send(self, command, params=None, session_id=None, timeout=5.0, hint_policy=None):
            return {
                "source": "viewport",
                "view_target": params["view_target"],
                "view_target_count": 2,
                "view_target_not_found": ["/Main/Missing"],
                "coverage": True,
                "images": [
                    {
                        "label": "establishing",
                        "elevation": 25.0,
                        "azimuth": 20.0,
                        "fov": 50.0,
                        "width": 1,
                        "height": 1,
                        "image_base64": "",
                        "format": "png",
                    }
                ],
            }

    runtime = DirectRuntime(registry=SessionRegistry(), client=NotFoundCoverageClient())
    result = await editor_handlers.editor_screenshot(
        runtime,
        view_target="/Main/X,/Main/Missing",
        coverage=True,
        include_image=False,
    )
    assert result["view_target_not_found"] == ["/Main/Missing"]
    assert result["view_target_count"] == 2
    assert result["coverage"] is True


async def test_editor_screenshot_handler_fov_passes_param():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_screenshot(
        runtime,
        view_target="/Main/X",
        fov=30.0,
        include_image=False,
    )
    assert client.calls[-1]["params"]["fov"] == 30.0
    assert result["fov"] == 30.0


async def test_editor_screenshot_handler_cinematic_passes_source():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_screenshot(
        runtime, source="cinematic", include_image=False
    )
    assert client.calls[-1]["params"]["source"] == "cinematic"
    assert result["source"] == "cinematic"


async def test_editor_screenshot_handler_cinematic_surfaces_camera_path():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.editor_screenshot(
        runtime, source="cinematic", include_image=False
    )
    assert result["camera_path"] == "/Main/Camera3D"


async def test_editor_screenshot_handler_relays_viewport_not_3d_error():
    """When the plugin rejects a viewport screenshot on a 2D scene with the
    new structured EDITOR_NOT_READY + data.editor_state=viewport_not_3d, the
    handler must surface the data dict on the raised GodotCommandError so
    LLM callers see the hint and can switch source or open a 3D scene.
    Fixes the 152-hit / 63-uuid INTERNAL_ERROR cluster on editor_screenshot.
    """
    from godot_ai.godot_client.client import GodotCommandError

    class ViewportNot3DClient:
        async def send(self, command, params=None, session_id=None, timeout=5.0, hint_policy=None):
            raise GodotCommandError(
                code="EDITOR_NOT_READY",
                message=(
                    "The 3D viewport is empty because the current scene is 2D "
                    "(Node2D root). Options: (a) open a 3D scene, "
                    '(b) use source="cinematic" if a Camera3D exists in the scene, '
                    "(c) call scene_get_hierarchy first to inspect what's available."
                ),
                data={
                    "editor_state": "viewport_not_3d",
                    "scene_root_type": "Node2D",
                },
            )

    runtime = DirectRuntime(registry=SessionRegistry(), client=ViewportNot3DClient())
    with pytest.raises(GodotCommandError) as excinfo:
        await editor_handlers.editor_screenshot(runtime, include_image=False)
    err = excinfo.value
    assert err.code == "EDITOR_NOT_READY"
    assert err.data["editor_state"] == "viewport_not_3d"
    assert err.data["scene_root_type"] == "Node2D"
    ## Hint copy lives in `message` (not duplicated into `data`); the LLM
    ## still sees it via str(err) since GodotCommandError formats the
    ## message + data suffix.
    assert "scene_get_hierarchy" in err.message


async def test_editor_screenshot_handler_relays_viewport_empty_error():
    """The fallback empty-image guards (post-precheck) now return
    EDITOR_NOT_READY + data.editor_state=viewport_empty instead of
    INTERNAL_ERROR. Verify the data dict propagates through the handler.
    """
    from godot_ai.godot_client.client import GodotCommandError

    class ViewportEmptyClient:
        async def send(self, command, params=None, session_id=None, timeout=5.0, hint_policy=None):
            raise GodotCommandError(
                code="EDITOR_NOT_READY",
                message="Captured an empty image from viewport.",
                data={
                    "editor_state": "viewport_empty",
                    "source": "viewport",
                },
            )

    runtime = DirectRuntime(registry=SessionRegistry(), client=ViewportEmptyClient())
    with pytest.raises(GodotCommandError) as excinfo:
        await editor_handlers.editor_screenshot(runtime, include_image=False)
    err = excinfo.value
    assert err.code == "EDITOR_NOT_READY"
    assert err.data["editor_state"] == "viewport_empty"
    assert err.data["source"] == "viewport"


# ---------------------------------------------------------------------------
# Performance monitor handler tests
# ---------------------------------------------------------------------------


async def test_performance_get_monitors_handler_all():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await editor_handlers.performance_monitors_get(runtime)
    assert result["monitor_count"] == 3
    assert result["monitors"]["time/fps"] == 60.0
    assert client.calls[-1]["command"] == "get_performance_monitors"
    assert client.calls[-1]["params"] == {}


async def test_performance_get_monitors_handler_filtered():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await editor_handlers.performance_monitors_get(runtime, monitors=["time/fps"])
    assert client.calls[-1]["params"] == {"monitors": ["time/fps"]}


# ---------------------------------------------------------------------------
# Batch execute handler tests
# ---------------------------------------------------------------------------


async def test_batch_execute_forwards_commands_and_undo_true():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    cmds = [
        {"command": "create_node", "params": {"type": "Node3D"}},
        {"command": "set_property", "params": {"path": "/Main/A", "property": "x"}},
    ]
    result = await batch_handlers.batch_execute(runtime, commands=cmds)
    assert client.calls[-1]["command"] == "batch_execute"
    assert client.calls[-1]["params"]["commands"] == cmds
    assert client.calls[-1]["params"]["undo"] is True
    assert result["succeeded"] == 2
    assert result["stopped_at"] is None


async def test_batch_execute_passes_undo_false():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await batch_handlers.batch_execute(
        runtime,
        commands=[{"command": "create_node", "params": {"type": "Node"}}],
        undo=False,
    )
    assert client.calls[-1]["params"]["undo"] is False


async def test_batch_execute_rejects_non_list():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await batch_handlers.batch_execute(runtime, commands="nope")  # type: ignore[arg-type]
    assert result["error"]["code"] == "INVALID_PARAMS"
    assert result["succeeded"] == 0
    # No command should have been sent to the plugin
    assert not client.calls


async def test_batch_execute_rejects_empty_list():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await batch_handlers.batch_execute(runtime, commands=[])
    assert result["error"]["code"] == "INVALID_PARAMS"
    assert not client.calls


# ---------------------------------------------------------------------------
# UI handler tests
# ---------------------------------------------------------------------------


async def test_ui_set_anchor_preset_handler_defaults():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await ui_handlers.ui_set_anchor_preset(runtime, path="/Main/HUD", preset="full_rect")
    assert client.calls[-1]["command"] == "set_anchor_preset"
    assert client.calls[-1]["params"] == {
        "path": "/Main/HUD",
        "preset": "full_rect",
        "resize_mode": "minsize",
        "margin": 0,
    }
    assert result["preset"] == "full_rect"
    assert result["undoable"] is True


async def test_ui_set_anchor_preset_handler_passes_resize_mode_and_margin():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await ui_handlers.ui_set_anchor_preset(
        runtime,
        path="/Main/Hud/Panel",
        preset="center",
        resize_mode="keep_size",
        margin=12,
    )
    assert client.calls[-1]["params"] == {
        "path": "/Main/Hud/Panel",
        "preset": "center",
        "resize_mode": "keep_size",
        "margin": 12,
    }


# ---------------------------------------------------------------------------
# UI build_layout handler tests
# ---------------------------------------------------------------------------


async def test_ui_build_layout_handler_forwards_tree_and_parent():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    tree = {
        "type": "VBoxContainer",
        "name": "PauseMenu",
        "properties": {"theme_override_constants/separation": 16},
        "children": [{"type": "Label", "properties": {"text": "Paused"}}],
    }
    result = await ui_handlers.ui_build_layout(runtime, tree=tree, parent_path="/Main/HUD")
    assert client.calls[-1]["command"] == "build_layout"
    assert client.calls[-1]["params"] == {"tree": tree, "parent_path": "/Main/HUD"}
    assert result["node_count"] == 5


async def test_ui_build_layout_handler_defaults_parent_to_empty():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await ui_handlers.ui_build_layout(runtime, tree={"type": "Panel"})
    assert client.calls[-1]["params"]["parent_path"] == ""


async def test_ui_set_richtext_handler():
    """set_richtext threads the bbcode flag (default True)."""
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await ui_handlers.ui_set_richtext(
        runtime, path="/Main/HUD/Log", text="[color=red]HP[/color]"
    )
    assert client.calls[-1]["command"] == "set_richtext"
    assert client.calls[-1]["params"] == {
        "path": "/Main/HUD/Log",
        "text": "[color=red]HP[/color]",
        "bbcode": True,
    }
    await ui_handlers.ui_set_richtext(
        runtime, path="/Main/HUD/Log", text="plain", bbcode=False
    )
    assert client.calls[-1]["params"]["bbcode"] is False


# ---------------------------------------------------------------------------
# control_draw_recipe handler tests
# ---------------------------------------------------------------------------


async def test_control_draw_recipe_handler_forwards_ops_list():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    ops = [
        {"draw": "line", "from": [0, 0], "to": [18, 0], "color": "#00eaff", "width": 2},
        {"draw": "circle", "center": [10, 10], "radius": 3, "color": "red"},
    ]
    result = await control_handlers.control_draw_recipe(runtime, path="/Main/HUD/Panel", ops=ops)
    assert client.calls[-1]["command"] == "control_draw_recipe"
    assert client.calls[-1]["params"] == {
        "path": "/Main/HUD/Panel",
        "ops": ops,
        "clear_existing": True,
    }
    assert result["ops_count"] == 2
    assert result["undoable"] is True


async def test_control_draw_recipe_handler_clear_existing_false():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await control_handlers.control_draw_recipe(runtime, path="/Foo", ops=[], clear_existing=False)
    assert client.calls[-1]["params"]["clear_existing"] is False


async def test_control_draw_recipe_handler_empty_ops():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await control_handlers.control_draw_recipe(runtime, path="/Foo", ops=[])
    assert client.calls[-1]["params"]["ops"] == []
    assert result["ops_count"] == 0


# ---------------------------------------------------------------------------
# Theme handler tests
# ---------------------------------------------------------------------------


async def test_theme_create_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await theme_handlers.theme_create(runtime, path="res://ui/themes/game.tres")
    assert client.calls[-1]["command"] == "create_theme"
    assert client.calls[-1]["params"] == {
        "path": "res://ui/themes/game.tres",
        "overwrite": False,
    }
    assert result["path"] == "res://ui/themes/game.tres"


async def test_theme_create_handler_overwrite_passthrough():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await theme_handlers.theme_create(runtime, path="res://ui/themes/game.tres", overwrite=True)
    assert client.calls[-1]["params"]["overwrite"] is True


async def test_theme_set_color_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await theme_handlers.theme_set_color(
        runtime,
        theme_path="res://ui/themes/game.tres",
        class_name="Label",
        name="font_color",
        value="#e0e0ff",
    )
    assert client.calls[-1]["command"] == "theme_set_color"
    assert client.calls[-1]["params"] == {
        "theme_path": "res://ui/themes/game.tres",
        "class_name": "Label",
        "name": "font_color",
        "value": "#e0e0ff",
    }
    assert result["class_name"] == "Label"


async def test_theme_set_constant_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await theme_handlers.theme_set_constant(
        runtime,
        theme_path="res://ui/themes/game.tres",
        class_name="VBoxContainer",
        name="separation",
        value=12,
    )
    assert client.calls[-1]["command"] == "theme_set_constant"
    assert client.calls[-1]["params"]["value"] == 12


async def test_theme_set_font_size_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await theme_handlers.theme_set_font_size(
        runtime,
        theme_path="res://ui/themes/game.tres",
        class_name="Label",
        name="font_size",
        value=24,
    )
    assert client.calls[-1]["command"] == "theme_set_font_size"
    assert client.calls[-1]["params"]["value"] == 24


async def test_theme_set_stylebox_flat_handler_only_passes_provided_fields():
    """Unset optional params must not be forwarded — lets the plugin side keep
    StyleBoxFlat defaults when a caller only wants to set a few fields."""
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await theme_handlers.theme_set_stylebox_flat(
        runtime,
        theme_path="res://ui/themes/game.tres",
        class_name="Button",
        name="normal",
        bg_color="#101820",
        corners={"all": 8},
    )
    params = client.calls[-1]["params"]
    assert params["bg_color"] == "#101820"
    assert params["corners"] == {"all": 8}
    # Fields that weren't set should be absent, not None.
    assert "border_color" not in params
    assert "border" not in params
    assert "shadow" not in params
    assert "anti_aliasing" not in params


async def test_theme_set_stylebox_flat_handler_forwards_nested_dicts():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await theme_handlers.theme_set_stylebox_flat(
        runtime,
        theme_path="res://ui/themes/game.tres",
        class_name="Panel",
        name="panel",
        bg_color="#0a0a14",
        border_color="#00ffff",
        border={"all": 2, "top": 4},
        corners={"all": 10},
        margins={"all": 12.0, "bottom": 20.0},
        shadow={"color": "#000000", "size": 8, "offset_x": 0, "offset_y": 4},
        anti_aliasing=True,
    )
    params = client.calls[-1]["params"]
    assert params["anti_aliasing"] is True
    assert params["border"] == {"all": 2, "top": 4}
    assert params["corners"] == {"all": 10}
    assert params["margins"] == {"all": 12.0, "bottom": 20.0}
    assert params["shadow"]["offset_y"] == 4


async def test_theme_set_stylebox_texture_handler_threads_fields():
    """Unset optional fields stay out; set fields reach the plugin verbatim."""
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await theme_handlers.theme_set_stylebox_texture(
        runtime,
        theme_path="res://ui/themes/game.tres",
        class_name="Button",
        name="normal",
        texture_path="res://ui/panel.png",
        region=[1, 2, 4, 4],
        margins={"all": 2.0},
        axis_stretch_horizontal="tile",
        draw_center=False,
    )
    assert client.calls[-1]["command"] == "theme_set_stylebox_texture"
    params = client.calls[-1]["params"]
    assert params["texture_path"] == "res://ui/panel.png"
    assert params["region"] == [1, 2, 4, 4]
    assert params["margins"] == {"all": 2.0}
    assert params["axis_stretch_horizontal"] == "tile"
    assert params["draw_center"] is False
    assert "modulate_color" not in params
    assert "axis_stretch_vertical" not in params


async def test_theme_set_font_and_icon_handlers():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await theme_handlers.theme_set_font(
        runtime,
        theme_path="res://ui/themes/game.tres",
        class_name="Button",
        name="font",
        font_path="res://ui/fonts/body.ttf",
    )
    assert client.calls[-1]["command"] == "theme_set_font"
    assert client.calls[-1]["params"]["font_path"] == "res://ui/fonts/body.ttf"
    await theme_handlers.theme_set_icon(
        runtime,
        theme_path="res://ui/themes/game.tres",
        class_name="CheckBox",
        name="checked",
        texture_path="res://ui/icons/check.svg",
    )
    assert client.calls[-1]["command"] == "theme_set_icon"
    assert client.calls[-1]["params"]["texture_path"] == "res://ui/icons/check.svg"


async def test_theme_stylebox_override_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await theme_handlers.theme_stylebox_override(
        runtime,
        path="/Main/HUD/Frame",
        slot="panel",
        patch={"border": {"all": 0}},
    )
    assert client.calls[-1]["command"] == "theme_stylebox_override"
    assert client.calls[-1]["params"] == {
        "path": "/Main/HUD/Frame",
        "slot": "panel",
        "patch": {"border": {"all": 0}},
    }


async def test_theme_apply_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await theme_handlers.theme_apply(
        runtime,
        node_path="/Main/HUD",
        theme_path="res://ui/themes/game.tres",
    )
    assert client.calls[-1]["command"] == "apply_theme"
    assert client.calls[-1]["params"] == {
        "node_path": "/Main/HUD",
        "theme_path": "res://ui/themes/game.tres",
    }


async def test_theme_apply_handler_clears_when_empty():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await theme_handlers.theme_apply(runtime, node_path="/Main/HUD")
    assert client.calls[-1]["params"]["theme_path"] == ""
    assert result["cleared"] is True


# ---------------------------------------------------------------------------
# Animation handler tests
# ---------------------------------------------------------------------------


async def test_animation_player_create_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await animation_handlers.animation_player_create(
        runtime, parent_path="/Main", name="AnimationPlayer"
    )
    assert client.calls[-1]["command"] == "animation_player_create"
    assert client.calls[-1]["params"] == {
        "parent_path": "/Main",
        "name": "AnimationPlayer",
    }
    assert result["path"] == "/Main/AnimationPlayer"
    assert result["undoable"] is True


async def test_animation_player_create_default_name():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await animation_handlers.animation_player_create(runtime, parent_path="/Main")
    assert client.calls[-1]["params"]["name"] == "AnimationPlayer"


async def test_animation_create_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await animation_handlers.animation_create(
        runtime,
        player_path="/Main/AnimationPlayer",
        name="pulse",
        length=0.5,
        loop_mode="pingpong",
    )
    assert client.calls[-1]["command"] == "animation_create"
    assert client.calls[-1]["params"] == {
        "player_path": "/Main/AnimationPlayer",
        "name": "pulse",
        "length": 0.5,
        "loop_mode": "pingpong",
    }
    assert result["name"] == "pulse"
    assert result["loop_mode"] == "pingpong"


async def test_animation_create_default_loop_mode():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await animation_handlers.animation_create(
        runtime, player_path="/Main/AP", name="idle", length=1.0
    )
    assert client.calls[-1]["params"]["loop_mode"] == "none"


async def test_animation_add_property_track_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    keyframes = [
        {"time": 0.0, "value": {"r": 1, "g": 1, "b": 1, "a": 0}},
        {"time": 0.5, "value": {"r": 1, "g": 1, "b": 1, "a": 1}},
    ]
    result = await animation_handlers.animation_add_property_track(
        runtime,
        player_path="/Main/AP",
        animation_name="fade",
        track_path="Panel:modulate",
        keyframes=keyframes,
        interpolation="linear",
    )
    assert client.calls[-1]["command"] == "animation_add_property_track"
    params = client.calls[-1]["params"]
    assert params["track_path"] == "Panel:modulate"
    assert params["keyframes"] == keyframes
    assert params["interpolation"] == "linear"
    assert result["keyframe_count"] == 2
    assert result["undoable"] is True


async def test_animation_add_property_track_default_interpolation():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await animation_handlers.animation_add_property_track(
        runtime,
        player_path="/Main/AP",
        animation_name="anim",
        track_path=".:position",
        keyframes=[{"time": 0.0, "value": {"x": 0, "y": 0}}],
    )
    assert client.calls[-1]["params"]["interpolation"] == "linear"


async def test_animation_add_method_track_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    keyframes = [{"time": 1.0, "method": "queue_free", "args": []}]
    result = await animation_handlers.animation_add_method_track(
        runtime,
        player_path="/Main/AP",
        animation_name="death",
        target_node_path=".",
        keyframes=keyframes,
    )
    assert client.calls[-1]["command"] == "animation_add_method_track"
    params = client.calls[-1]["params"]
    assert params["target_node_path"] == "."
    assert params["keyframes"] == keyframes
    assert result["keyframe_count"] == 1


async def test_animation_add_audio_track_forwards_keyframes():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    params = {
        "player_path": "/Main/AP",
        "animation_name": "step",
        "target_node_path": "../Speaker",
        "keyframes": [
            {"time": 0.0, "stream_path": "res://step.wav"},
            {"time": 0.75, "stream_path": "res://step.ogg", "start_offset": 0.1, "end_offset": 0.2},
        ],
    }

    result = await animation_handlers.animation_add_audio_track(runtime, **params)

    assert len(client.calls) == 1
    assert client.calls[0]["command"] == "animation_add_audio_track"
    assert client.calls[0]["params"] == params
    assert result["target_node_path"] == "../Speaker"
    assert result["keyframe_count"] == 2
    assert result["undoable"] is True


async def test_animation_add_audio_track_refuses_unwritable_pinned_editor():
    client = StubClient()
    client.live_readiness = "playing"
    registry = SessionRegistry()
    registry.register(_make_session("active"))
    registry.register(_make_session("pinned", readiness="playing"))
    runtime = DirectRuntime(registry=registry, client=client, session_id="pinned")

    with pytest.raises(GodotCommandError) as error:
        await animation_handlers.animation_add_audio_track(
            runtime,
            player_path="/Main/AP",
            animation_name="step",
            target_node_path="Speaker",
            keyframes=[{"time": 0.0, "stream_path": "res://step.wav"}],
        )

    assert error.value.code == "EDITOR_NOT_READY"
    assert error.value.data["sub_code"] == "EDITOR_PLAYING"
    assert [(call["command"], call["session_id"]) for call in client.calls] == [
        ("get_editor_state", "pinned")
    ]


async def test_animation_set_autoplay_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await animation_handlers.animation_set_autoplay(
        runtime, player_path="/Main/AP", animation_name="idle"
    )
    assert client.calls[-1]["command"] == "animation_set_autoplay"
    assert client.calls[-1]["params"] == {
        "player_path": "/Main/AP",
        "animation_name": "idle",
    }
    assert result["cleared"] is False


async def test_animation_set_autoplay_clears_with_empty():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await animation_handlers.animation_set_autoplay(runtime, player_path="/Main/AP")
    assert client.calls[-1]["params"]["animation_name"] == ""
    assert result["cleared"] is True


async def test_animation_play_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await animation_handlers.animation_play(
        runtime, player_path="/Main/AP", animation_name="idle"
    )
    assert client.calls[-1]["command"] == "animation_play"
    assert result["undoable"] is False


async def test_animation_stop_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await animation_handlers.animation_stop(runtime, player_path="/Main/AP")
    assert client.calls[-1]["command"] == "animation_stop"
    assert result["undoable"] is False


async def test_animation_list_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await animation_handlers.animation_list(runtime, player_path="/Main/AP")
    assert client.calls[-1]["command"] == "animation_list"
    assert result["count"] == 2
    assert result["animations"][0]["name"] == "idle"


async def test_animation_get_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await animation_handlers.animation_get(
        runtime, player_path="/Main/AP", animation_name="fade"
    )
    assert client.calls[-1]["command"] == "animation_get"
    assert client.calls[-1]["params"] == {
        "player_path": "/Main/AP",
        "animation_name": "fade",
    }
    assert result["track_count"] == 1
    assert result["tracks"][0]["type"] == "value"


async def test_animation_create_simple_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    tweens = [
        {
            "target": "Panel",
            "property": "modulate",
            "from": {"r": 1, "g": 1, "b": 1, "a": 0},
            "to": {"r": 1, "g": 1, "b": 1, "a": 1},
            "duration": 0.5,
        }
    ]
    result = await animation_handlers.animation_create_simple(
        runtime,
        player_path="/Main/AP",
        name="fade_in",
        tweens=tweens,
        loop_mode="none",
    )
    assert client.calls[-1]["command"] == "animation_create_simple"
    params = client.calls[-1]["params"]
    assert params["name"] == "fade_in"
    assert params["tweens"] == tweens
    assert params["loop_mode"] == "none"
    assert "length" not in params  # omitted when None
    assert result["track_count"] == 1
    assert result["undoable"] is True


async def test_animation_create_simple_passes_explicit_length():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await animation_handlers.animation_create_simple(
        runtime,
        player_path="/Main/AP",
        name="slide",
        tweens=[
            {
                "target": ".",
                "property": "position",
                "from": {"x": -400, "y": 0},
                "to": {"x": 0, "y": 0},
                "duration": 0.3,
            }
        ],
        length=2.0,
    )
    assert client.calls[-1]["params"]["length"] == 2.0


async def test_animation_list_does_not_require_writable():
    """animation_list is a read tool — it must not call require_writable."""
    from godot_ai.sessions.registry import Session

    client = StubClient()
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="playing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    # Should NOT raise even though readiness is "playing"
    result = await animation_handlers.animation_list(runtime, player_path="/Main/AP")
    assert result["count"] == 2


async def test_animation_play_does_not_require_writable():
    """animation_play is a preview op — it must not call require_writable."""
    from godot_ai.sessions.registry import Session

    client = StubClient()
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="playing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    await animation_handlers.animation_play(runtime, player_path="/Main/AP", animation_name="idle")


async def test_animation_stop_does_not_require_writable():
    """animation_stop is a preview op — it must not call require_writable."""
    from godot_ai.sessions.registry import Session

    client = StubClient()
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="playing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    await animation_handlers.animation_stop(runtime, player_path="/Main/AP")


async def test_animation_player_create_requires_writable():
    """Write tools must raise EDITOR_NOT_READY when editor is importing."""
    from godot_ai.godot_client.client import GodotCommandError
    from godot_ai.sessions.registry import Session

    client = StubClient()
    client.live_readiness = "importing"
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="importing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)

    with pytest.raises(GodotCommandError):
        await animation_handlers.animation_player_create(runtime, parent_path="/Main")


async def test_animation_delete_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await animation_handlers.animation_delete(
        runtime, player_path="/Main/AP", animation_name="idle"
    )
    assert client.calls[-1]["command"] == "animation_delete"
    assert client.calls[-1]["params"] == {
        "player_path": "/Main/AP",
        "animation_name": "idle",
    }


async def test_animation_create_overwrite_param():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await animation_handlers.animation_create(
        runtime,
        player_path="/Main/AP",
        name="test",
        length=1.0,
        overwrite=True,
    )
    assert client.calls[-1]["params"]["overwrite"] is True


async def test_animation_create_no_overwrite_by_default():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await animation_handlers.animation_create(
        runtime, player_path="/Main/AP", name="test", length=1.0
    )
    assert "overwrite" not in client.calls[-1]["params"]


async def test_animation_create_simple_overwrite_param():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await animation_handlers.animation_create_simple(
        runtime,
        player_path="/Main/AP",
        name="test",
        tweens=[{"target": ".", "property": "visible", "from": True, "to": False, "duration": 1.0}],
        overwrite=True,
    )
    assert client.calls[-1]["params"]["overwrite"] is True


async def test_node_create_scene_path_param():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await node_handlers.node_create(runtime, scene_path="res://main.tscn", name="Instanced")
    assert client.calls[-1]["params"]["scene_path"] == "res://main.tscn"
    assert client.calls[-1]["params"]["name"] == "Instanced"


async def test_animation_validate_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await animation_handlers.animation_validate(
        runtime, player_path="/Main/AP", animation_name="idle"
    )
    assert client.calls[-1]["command"] == "animation_validate"
    assert client.calls[-1]["params"] == {
        "player_path": "/Main/AP",
        "animation_name": "idle",
    }


async def test_animation_validate_does_not_require_writable():
    """animation_validate is read-only — must not call require_writable."""
    from godot_ai.sessions.registry import Session

    client = StubClient()
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="playing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    # Should NOT raise even when readiness is "playing".
    await animation_handlers.animation_validate(
        runtime, player_path="/Main/AP", animation_name="idle"
    )


async def test_project_stop_handler_returns_fast_when_no_session():
    """Without an active session there's nothing to poll on — return immediately."""
    import time

    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    t0 = time.monotonic()
    await project_handlers.project_stop(runtime)
    elapsed = time.monotonic() - t0
    assert elapsed < 0.1, f"Expected near-zero elapsed, got {elapsed:.3f}s"
    assert client.calls[-1]["command"] == "stop_project"


def _make_stop_project_runtime(
    readiness_after: str, session_id: str
) -> tuple[DirectRuntime, "Session"]:
    from godot_ai.sessions.registry import Session

    class ReadinessAfterStub(StubClient):
        async def send(self, command, params=None, session_id=None, timeout=5.0, hint_policy=None):
            self.calls.append({"command": command, "params": params})
            return {"stopped": True, "undoable": False, "readiness_after": readiness_after}

    registry = SessionRegistry()
    session = Session(
        session_id=session_id,
        godot_version="4.6",
        project_path="/tmp/test",
        plugin_version="0.2.0",
        readiness="playing",
    )
    registry.register(session)
    registry.set_active(session.session_id)
    return DirectRuntime(registry=registry, client=ReadinessAfterStub()), session


async def test_project_stop_handler_consumes_readiness_after():
    """When plugin returns `readiness_after`, handler copies it to session.readiness
    without polling — this is the happy path for issue #29 plugins."""
    import time

    runtime, session = _make_stop_project_runtime("no_scene", "t@0003")

    t0 = time.monotonic()
    result = await project_handlers.project_stop(runtime)
    elapsed = time.monotonic() - t0
    # No polling: plugin already waited, handler should return ~instantly.
    assert elapsed < 0.1, f"Expected near-zero elapsed, got {elapsed:.3f}s"
    assert runtime.get_session(session.session_id).readiness == "no_scene"
    assert result["readiness_after"] == "no_scene"


async def test_project_stop_handler_rejects_unknown_readiness_after():
    runtime, session = _make_stop_project_runtime("bogus_state", "t@0004")
    await project_handlers.project_stop(runtime)
    assert runtime.get_session(session.session_id).readiness == "playing"


# ---------------------------------------------------------------------------
# Material handler tests
# ---------------------------------------------------------------------------


async def test_material_create_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await material_handlers.material_create(
        runtime, path="res://materials/red.tres", type="standard"
    )
    assert client.calls[-1]["command"] == "material_create"
    assert client.calls[-1]["params"] == {
        "path": "res://materials/red.tres",
        "type": "standard",
        "overwrite": False,
    }
    assert result["path"] == "res://materials/red.tres"


async def test_material_create_forwards_shader_path():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await material_handlers.material_create(
        runtime,
        path="res://mat/shader.tres",
        type="shader",
        shader_path="res://shaders/pulse.gdshader",
        overwrite=True,
    )
    assert client.calls[-1]["params"]["shader_path"] == "res://shaders/pulse.gdshader"
    assert client.calls[-1]["params"]["overwrite"] is True


async def test_material_set_param_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await material_handlers.material_set_param(
        runtime,
        path="res://materials/red.tres",
        param="albedo_color",
        value="#ff0000",
    )
    assert client.calls[-1]["command"] == "material_set_param"
    assert client.calls[-1]["params"]["param"] == "albedo_color"
    assert client.calls[-1]["params"]["value"] == "#ff0000"
    assert result["undoable"] is True


async def test_material_set_shader_param_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await material_handlers.material_set_shader_param(
        runtime, path="res://mat/shader.tres", param="pulse", value=0.7
    )
    assert client.calls[-1]["command"] == "material_set_shader_param"
    assert client.calls[-1]["params"]["param"] == "pulse"
    assert client.calls[-1]["params"]["value"] == 0.7


async def test_material_get_handler_is_readonly():
    """material_get should not require writable — no require_writable call."""
    client = StubClient()
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="playing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    # Must not raise even in "playing" readiness.
    await material_handlers.material_get(runtime, path="res://materials/red.tres")
    assert client.calls[-1]["command"] == "material_get"


@pytest.mark.parametrize("scene_file", ["", "res://levels/door.tscn"])
async def test_material_inspect_surfaces_reads_edited_scene_while_playing(scene_file):
    client = StubClient()
    client.live_readiness = "playing"
    registry = SessionRegistry()
    registry.register(_make_session(readiness="playing"))
    runtime = DirectRuntime(registry=registry, client=client)
    await material_handlers.material_inspect_surfaces(runtime, "/Door/Mesh", scene_file)
    assert [call["command"] for call in client.calls] == ["material_inspect_surfaces"]
    expected_params = {"node_path": "/Door/Mesh"}
    if scene_file:
        expected_params["scene_file"] = scene_file
    assert client.calls[0]["params"] == expected_params


async def test_material_list_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await material_handlers.material_list(
        runtime, root="res://materials", type="StandardMaterial3D"
    )
    params = client.calls[-1]["params"]
    assert params["root"] == "res://materials"
    assert params["type"] == "StandardMaterial3D"


async def test_material_list_omits_empty_type():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await material_handlers.material_list(runtime)
    assert "type" not in client.calls[-1]["params"]


async def test_material_assign_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await material_handlers.material_assign(
        runtime,
        node_path="/Main/Box",
        resource_path="res://materials/red.tres",
        slot="override",
    )
    assert client.calls[-1]["command"] == "material_assign"
    assert client.calls[-1]["params"]["slot"] == "override"
    assert result["undoable"] is True


async def test_material_assign_create_if_missing_flag():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await material_handlers.material_assign(
        runtime,
        node_path="/Main/Box",
        create_if_missing=True,
        type="orm",
    )
    params = client.calls[-1]["params"]
    assert params["create_if_missing"] is True
    assert params["type"] == "orm"
    # resource_path omitted when empty
    assert "resource_path" not in params


async def test_material_apply_to_node_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await material_handlers.material_apply_to_node(
        runtime,
        node_path="/Main/Box",
        type="standard",
        params={"albedo_color": "#00ff00", "metallic": 0.5},
    )
    sent = client.calls[-1]["params"]
    assert sent["params"] == {"albedo_color": "#00ff00", "metallic": 0.5}
    assert "save_to" not in sent
    assert result["material_created"] is True


async def test_material_apply_to_node_forwards_save_to():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await material_handlers.material_apply_to_node(
        runtime,
        node_path="/Main/Box",
        type="standard",
        params={"albedo_color": "#ff00ff"},
        save_to="res://materials/my_mat.tres",
    )
    sent = client.calls[-1]["params"]
    assert sent["save_to"] == "res://materials/my_mat.tres"


async def test_material_apply_to_node_forwards_overwrite_with_save_to():
    ## #685: overwrite defaults to False and travels only alongside save_to —
    ## the plugin's clobber guard keys on it, so an inline apply (no save_to)
    ## must not carry the flag at all.
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await material_handlers.material_apply_to_node(
        runtime,
        node_path="/Main/Box",
        save_to="res://materials/my_mat.tres",
    )
    assert client.calls[-1]["params"]["overwrite"] is False

    await material_handlers.material_apply_to_node(
        runtime,
        node_path="/Main/Box",
        save_to="res://materials/my_mat.tres",
        overwrite=True,
    )
    assert client.calls[-1]["params"]["overwrite"] is True

    await material_handlers.material_apply_to_node(runtime, node_path="/Main/Box")
    assert "overwrite" not in client.calls[-1]["params"]


async def test_material_apply_preset_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await material_handlers.material_apply_preset(runtime, preset="glass", node_path="/Main/Box")
    params = client.calls[-1]["params"]
    assert params["preset"] == "glass"
    assert params["node_path"] == "/Main/Box"
    # Omit path/overrides when empty
    assert "path" not in params
    assert "overrides" not in params


async def test_material_apply_preset_with_overrides():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await material_handlers.material_apply_preset(
        runtime,
        preset="emissive",
        path="res://materials/glow.tres",
        overrides={"emission_energy_multiplier": 8},
    )
    params = client.calls[-1]["params"]
    assert params["path"] == "res://materials/glow.tres"
    assert params["overrides"] == {"emission_energy_multiplier": 8}


# ---------------------------------------------------------------------------
# Particle handler tests
# ---------------------------------------------------------------------------


async def test_particle_create_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await particle_handlers.particle_create(
        runtime, parent_path="/Main", name="Fire", type="gpu_3d"
    )
    assert client.calls[-1]["command"] == "particle_create"
    assert client.calls[-1]["params"] == {
        "parent_path": "/Main",
        "name": "Fire",
        "type": "gpu_3d",
    }
    assert result["process_material_created"] is True
    assert result["draw_pass_mesh_created"] is True


async def test_particle_create_cpu_2d():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await particle_handlers.particle_create(
        runtime, parent_path="/Main", name="Drops", type="cpu_2d"
    )
    assert result["process_material_created"] is False
    assert result["draw_pass_mesh_created"] is False


async def test_particle_set_main_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await particle_handlers.particle_set_main(
        runtime,
        node_path="/Main/Fire",
        properties={"amount": 120, "lifetime": 2.5, "one_shot": False},
    )
    params = client.calls[-1]["params"]
    assert params["properties"] == {"amount": 120, "lifetime": 2.5, "one_shot": False}


async def test_particle_set_process_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await particle_handlers.particle_set_process(
        runtime,
        node_path="/Main/Fire",
        properties={
            "emission_shape": "sphere",
            "emission_sphere_radius": 0.4,
            "color_ramp": {"stops": [{"time": 0.0, "color": [1, 1, 1, 1]}]},
        },
    )
    params = client.calls[-1]["params"]
    assert params["properties"]["emission_shape"] == "sphere"
    assert params["properties"]["color_ramp"]["stops"][0]["time"] == 0.0


async def test_particle_set_draw_pass_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await particle_handlers.particle_set_draw_pass(
        runtime,
        node_path="/Main/Fire",
        pass_=2,
        mesh="res://meshes/spark.mesh",
    )
    params = client.calls[-1]["params"]
    assert params["pass"] == 2
    assert params["mesh"] == "res://meshes/spark.mesh"
    assert "texture" not in params
    assert "material" not in params


async def test_particle_set_draw_pass_forwards_texture_and_material():
    """2D particles use `texture`; 3D particles optionally overlay a `material`."""
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await particle_handlers.particle_set_draw_pass(
        runtime,
        node_path="/Main/Rain2D",
        texture="res://fx/raindrop.png",
        material="res://materials/splash.tres",
    )
    params = client.calls[-1]["params"]
    assert params["texture"] == "res://fx/raindrop.png"
    assert params["material"] == "res://materials/splash.tres"
    assert "mesh" not in params


async def test_particle_restart_handler_is_nonwriting():
    """particle_restart is runtime-only and must not require writable state."""
    client = StubClient()
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="playing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    result = await particle_handlers.particle_restart(runtime, node_path="/Main/Fire")
    assert client.calls[-1]["command"] == "particle_restart"
    assert result["undoable"] is False


async def test_particle_get_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await particle_handlers.particle_get(runtime, node_path="/Main/Fire")
    assert client.calls[-1]["command"] == "particle_get"
    assert "main" in result
    assert "process" in result


async def test_particle_apply_preset_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await particle_handlers.particle_apply_preset(
        runtime,
        parent_path="/Main/Anchor",
        name="Campfire",
        preset="fire",
        type="gpu_3d",
    )
    params = client.calls[-1]["params"]
    assert params["preset"] == "fire"
    assert params["type"] == "gpu_3d"
    assert "overrides" not in params
    assert result["preset"] == "fire"


async def test_particle_apply_preset_with_overrides():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await particle_handlers.particle_apply_preset(
        runtime,
        parent_path="/Main",
        name="Spark",
        preset="spark_burst",
        overrides={"amount": 200},
    )
    params = client.calls[-1]["params"]
    assert params["overrides"] == {"amount": 200}


# ----- camera handlers -----


async def test_camera_set_limits_2d_forwards_all_edges():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await camera_handlers.camera_set_limits_2d(
        runtime,
        camera_path="/Main/Cam",
        left=-500,
        right=500,
        top=-300,
        bottom=300,
        smoothed=True,
    )
    params = client.calls[-1]["params"]
    assert params == {
        "camera_path": "/Main/Cam",
        "left": -500,
        "right": 500,
        "top": -300,
        "bottom": 300,
        "smoothed": True,
    }


async def test_camera_set_limits_2d_omits_unset_edges():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await camera_handlers.camera_set_limits_2d(runtime, camera_path="/Main/Cam", left=-100)
    params = client.calls[-1]["params"]
    assert params == {"camera_path": "/Main/Cam", "left": -100}


async def test_camera_set_damping_2d_forwards_all_options():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await camera_handlers.camera_set_damping_2d(
        runtime,
        camera_path="/Main/Cam",
        position_speed=4.0,
        rotation_speed=3.0,
        drag_margins={"left": 0.2, "right": 0.2},
        drag_horizontal_enabled=True,
        drag_vertical_enabled=False,
    )
    params = client.calls[-1]["params"]
    assert params["position_speed"] == 4.0
    assert params["rotation_speed"] == 3.0
    assert params["drag_margins"] == {"left": 0.2, "right": 0.2}
    assert params["drag_horizontal_enabled"] is True
    assert params["drag_vertical_enabled"] is False


async def test_camera_set_damping_2d_omits_unset():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await camera_handlers.camera_set_damping_2d(runtime, camera_path="/Main/Cam")
    params = client.calls[-1]["params"]
    assert params == {"camera_path": "/Main/Cam"}


async def test_camera_apply_preset_forwards_type():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await camera_handlers.camera_apply_preset(
        runtime,
        parent_path="/Main",
        name="Cam",
        preset="topdown_2d",
        type="2d",
    )
    params = client.calls[-1]["params"]
    assert params["type"] == "2d"
    assert params["preset"] == "topdown_2d"
    assert "overrides" not in params


async def test_camera_apply_preset_omits_type_when_none():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await camera_handlers.camera_apply_preset(
        runtime,
        parent_path="/Main",
        name="Cam",
        preset="topdown_2d",
    )
    params = client.calls[-1]["params"]
    assert "type" not in params
    assert params["make_current"] is True


async def test_camera_get_empty_path():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await camera_handlers.camera_get(runtime)
    params = client.calls[-1]["params"]
    assert params == {"camera_path": ""}


async def test_camera_list_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await camera_handlers.camera_list(runtime)
    assert client.calls[-1]["command"] == "camera_list"


@pytest.mark.parametrize("scene_file", ["", "res://main.tscn"])
async def test_camera_check_framing_forwards_targets_as_a_pinned_read(scene_file):
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client, session_id="framing-editor")
    targets = ["/Main/Box", "/Main/Plane"]
    await camera_handlers.camera_check_framing(runtime, "/Main/Cam", targets, scene_file)

    assert len(client.calls) == 1
    call = client.calls[0]
    assert call["command"] == "camera_check_framing"
    assert call["session_id"] == "framing-editor"
    expected = {"camera_path": "/Main/Cam", "target_paths": targets}
    if scene_file:
        expected["scene_file"] = scene_file
    assert call["params"] == expected


# ---------------------------------------------------------------------------
# Audio handler tests
# ---------------------------------------------------------------------------


async def test_audio_player_create_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await audio_handlers.audio_player_create(
        runtime, parent_path="/Main", name="Footsteps", type="3d"
    )
    assert client.calls[-1]["command"] == "audio_player_create"
    assert client.calls[-1]["params"] == {
        "parent_path": "/Main",
        "name": "Footsteps",
        "type": "3d",
    }
    assert result["class"] == "AudioStreamPlayer3D"
    assert result["undoable"] is True


async def test_audio_player_create_defaults_to_1d():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await audio_handlers.audio_player_create(runtime, parent_path="/Main")
    assert client.calls[-1]["params"]["type"] == "1d"
    assert client.calls[-1]["params"]["name"] == "AudioStreamPlayer"
    assert result["class"] == "AudioStreamPlayer"


async def test_audio_player_set_stream_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await audio_handlers.audio_player_set_stream(
        runtime,
        player_path="/Main/Footsteps",
        stream_path="res://sfx/step.ogg",
    )
    assert client.calls[-1]["command"] == "audio_player_set_stream"
    assert client.calls[-1]["params"] == {
        "player_path": "/Main/Footsteps",
        "stream_path": "res://sfx/step.ogg",
    }
    assert result["duration_seconds"] == 1.23
    assert result["undoable"] is True


async def test_audio_player_set_playback_partial_update():
    """Only provided fields should go into params — None values stay out."""
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await audio_handlers.audio_player_set_playback(
        runtime,
        player_path="/Main/Footsteps",
        volume_db=-6.0,
    )
    params = client.calls[-1]["params"]
    assert params == {"player_path": "/Main/Footsteps", "volume_db": -6.0}
    assert "pitch_scale" not in params
    assert "autoplay" not in params
    assert "bus" not in params


async def test_audio_player_set_playback_all_fields():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await audio_handlers.audio_player_set_playback(
        runtime,
        player_path="/Main/Music",
        volume_db=-3.0,
        pitch_scale=1.1,
        autoplay=True,
        bus="Music",
    )
    params = client.calls[-1]["params"]
    assert params == {
        "player_path": "/Main/Music",
        "volume_db": -3.0,
        "pitch_scale": 1.1,
        "autoplay": True,
        "bus": "Music",
    }
    assert set(result["applied"]) == {"volume_db", "pitch_scale", "autoplay", "bus"}


async def test_audio_play_handler_does_not_require_writable():
    """audio_play is runtime-only — should succeed even when the editor is 'playing'."""
    client = StubClient()
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="playing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    result = await audio_handlers.audio_play(
        runtime, player_path="/Main/Footsteps", from_position=0.5
    )
    assert client.calls[-1]["command"] == "audio_play"
    assert client.calls[-1]["params"] == {
        "player_path": "/Main/Footsteps",
        "from_position": 0.5,
    }
    assert result["undoable"] is False
    assert result["playing"] is True


async def test_audio_stop_handler_does_not_require_writable():
    client = StubClient()
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="playing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    result = await audio_handlers.audio_stop(runtime, player_path="/Main/Footsteps")
    assert client.calls[-1]["command"] == "audio_stop"
    assert result["undoable"] is False
    assert result["playing"] is False


async def test_audio_list_handler():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    result = await audio_handlers.audio_list(runtime)
    assert client.calls[-1]["command"] == "audio_list"
    assert client.calls[-1]["params"] == {"root": "res://", "include_duration": True}
    assert result["count"] == 1
    assert result["streams"][0]["duration_seconds"] == 0.42


async def test_audio_list_handler_is_read_only():
    """audio_list is read-only — should succeed even when the editor is 'importing'."""
    client = StubClient()
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="importing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    result = await audio_handlers.audio_list(runtime, include_duration=False)
    params = client.calls[-1]["params"]
    assert params["include_duration"] is False
    assert "duration_seconds" not in result["streams"][0]


async def test_audio_player_create_blocks_when_not_writable():
    """audio_player_create requires a writable session (uses require_writable)."""
    from godot_ai.godot_client.client import GodotCommandError

    client = StubClient()
    client.live_readiness = "playing"
    session = Session(
        session_id="s1",
        godot_version="4.4",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="playing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    with pytest.raises(GodotCommandError) as exc_info:
        await audio_handlers.audio_player_create(runtime, parent_path="/Main")
    assert "play mode" in str(exc_info.value).lower()
    ## The gate fires one `get_editor_state` probe to confirm the cache
    ## isn't stale before raising — that's expected. What must NOT have
    ## happened is the actual write command leaving the server.
    sent = [call["command"] for call in client.calls]
    assert "audio_player_create" not in sent


async def test_navigation_bake_and_path_get_handlers():
    """Bake claims the deferred budget; path_get forwards the explicit map params."""
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await navigation_handlers.navigation_bake(runtime, path="/Main/Region")
    assert client.calls[-1]["command"] == "navigation_bake"
    assert client.calls[-1]["params"] == {"path": "/Main/Region", "force_sync": True}
    ## The bake is deferred; the transport timeout must cover the plugin's
    ## deferred budget plus a margin.
    assert client.calls[-1]["timeout"] == navigation_handlers.NAVIGATION_BAKE_TIMEOUT_SEC
    assert (
        navigation_handlers.NAVIGATION_BAKE_TIMEOUT_SEC
        > navigation_handlers.NAVIGATION_BAKE_PLUGIN_TIMEOUT_MS / 1000.0
    )
    await navigation_handlers.navigation_bake(
        runtime, path="/Main/Region", scene_file="res://main.tscn", force_sync=False
    )
    assert client.calls[-1]["params"] == {
        "path": "/Main/Region",
        "force_sync": False,
        "scene_file": "res://main.tscn",
    }
    await navigation_handlers.navigation_path_get(
        runtime,
        from_point={"x": -8.0, "y": 0.5, "z": -8.0},
        to_point=[8.0, 0.5, 8.0],
        dimension="3d",
        optimize=False,
        navigation_layers=2,
    )
    assert client.calls[-1]["command"] == "navigation_path_get"
    assert client.calls[-1]["params"] == {
        "from_point": {"x": -8.0, "y": 0.5, "z": -8.0},
        "to_point": [8.0, 0.5, 8.0],
        "dimension": "3d",
        "optimize": False,
        "navigation_layers": 2,
        "force_sync": False,
    }
    await navigation_handlers.navigation_path_get(
        runtime,
        from_point=[-8.0, -8.0],
        to_point=[8.0, 8.0],
        dimension="2d",
        region_path="/Main/NavRegion2D",
        force_sync=True,
    )
    assert client.calls[-1]["params"] == {
        "from_point": [-8.0, -8.0],
        "to_point": [8.0, 8.0],
        "dimension": "2d",
        "optimize": True,
        "navigation_layers": 1,
        "force_sync": True,
        "region_path": "/Main/NavRegion2D",
    }


async def test_navigation_bake_requires_writable():
    from godot_ai.godot_client.client import GodotCommandError
    from godot_ai.sessions.registry import Session

    client = StubClient()
    client.live_readiness = "importing"
    session = Session(
        session_id="s1",
        godot_version="4.5",
        project_path="/tmp/p",
        plugin_version="0.1",
        readiness="importing",
    )
    registry = SessionRegistry()
    registry.register(session)
    runtime = DirectRuntime(registry=registry, client=client)
    with pytest.raises(GodotCommandError):
        await navigation_handlers.navigation_bake(runtime, path="/Main/Region")


async def test_resource_inspect_handler_preserves_graph_and_routes_read():
    from unittest.mock import AsyncMock

    runtime = AsyncMock(spec=DirectRuntime)
    expected = {
        "root": {"ref": "r1"},
        "resources": [
            {"id": "r1", "type": "BoxShape3D", "properties": {"size": {"x": 2, "y": 3, "z": 4}}}
        ],
        "truncations": [],
    }
    runtime.send_command.return_value = expected
    result = await resource_handlers.resource_inspect(runtime, "/Main/Collider", "shape", 1)
    assert result == expected
    runtime.send_command.assert_awaited_once_with(
        "inspect_resource", {"node_path": "/Main/Collider", "property": "shape", "depth": 1}
    )


async def test_import_settings_forward_revision_and_native_import_budget():
    client = StubClient()
    runtime = DirectRuntime(registry=SessionRegistry(), client=client)
    await filesystem_handlers.filesystem_import_get(runtime, path="res://sound.wav")
    assert client.calls[-1]["command"] == "import_get"
    assert client.calls[-1]["params"] == {"path": "res://sound.wav"}
    await filesystem_handlers.filesystem_import_set(
        runtime,
        path="res://sound.wav",
        options={"edit/loop_mode": 2},
        reimport=False,
        expected_revision="revision",
    )
    call = client.calls[-1]
    assert call["command"] == "import_set"
    assert call["params"] == {
        "path": "res://sound.wav",
        "options": {"edit/loop_mode": 2},
        "reimport": False,
        "expected_revision": "revision",
    }
    assert call["timeout"] == 120.0
    await filesystem_handlers.filesystem_reimport(runtime, paths=["res://sound.wav"])
    assert client.calls[-1]["timeout"] == 120.0


async def test_import_settings_write_requires_ready_editor():
    client = StubClient()
    client.live_readiness = "importing"
    registry = SessionRegistry()
    registry.register(_make_session("importing-1", readiness="importing"))
    runtime = DirectRuntime(registry=registry, client=client)
    await filesystem_handlers.filesystem_import_get(runtime, path="res://sound.wav")
    assert client.calls[-1]["command"] == "import_get"
    with pytest.raises(GodotCommandError, match="EDITOR_NOT_READY"):
        await filesystem_handlers.filesystem_import_set(
            runtime, path="res://sound.wav", options={"edit/loop_mode": 2}
        )
    assert not any(call["command"] == "import_set" for call in client.calls)
