"""Exercise native scene inheritance through MCP in two real Godot editors."""

from __future__ import annotations

import re
import shutil
from pathlib import Path

import pytest

from tests.integration._native_mcp_editor import _backend, _editor, _isolate_editor
from tests.integration._self_update_fixture import PLUGIN_ROOT, godot_bin_or_skip

pytestmark = pytest.mark.editor

BASE = "res://doors/DoorBase.tscn"
DERIVED = "res://doors/LockedDoor.tscn"
GRANDCHILD = "res://doors/locked/SteelDoor.tscn"
OTHER = "res://Other.tscn"
ROOT = "/DoorBase"
SHAPE = f"{ROOT}/Body/Shape"


def _write_project(project: Path, http_port: int, ws_port: int) -> None:
    shutil.copytree(PLUGIN_ROOT, project / "addons/godot_ai")
    bootstrap = project / "addons/test_ports"
    bootstrap.mkdir()
    (bootstrap / "plugin.cfg").write_text(
        '[plugin]\nname="MCP test ports"\nscript="ports.gd"\n', encoding="utf-8"
    )
    (bootstrap / "ports.gd").write_text(
        "@tool\nextends EditorPlugin\n\n\nfunc _enter_tree() -> void:\n"
        '\tEditorInterface.get_editor_settings().set_setting("godot_ai/v4_endpoint_ports", {\n'
        f'\t\t"http_port": {http_port}, "ws_port": {ws_port},\n\t}})\n'
        '\tEditorInterface.set_plugin_enabled.call_deferred("godot_ai", true)\n',
        encoding="utf-8",
    )
    (project / "project.godot").write_text(
        'config_version=5\n[application]\nconfig/name="Scene inheritance acceptance"\n'
        '[editor_plugins]\nenabled=PackedStringArray("res://addons/test_ports/plugin.cfg")\n',
        encoding="utf-8",
    )
    (project / "doors/locked").mkdir(parents=True)
    (project / BASE.removeprefix("res://")).write_text(
        """[gd_scene format=3]

[sub_resource type="RectangleShape2D" id="RectangleShape2D_base"]
size = Vector2(20, 30)

[node name="DoorBase" type="Node2D"]

[node name="Override" type="Label" parent="."]
text = "base override target"

[node name="Inherits" type="Label" parent="."]
text = "original inherited text"

[node name="Body" type="StaticBody2D" parent="."]

[node name="Shape" type="CollisionShape2D" parent="Body"]
shape = SubResource("RectangleShape2D_base")

[node name="Visual" type="TextureRect" parent="."]
offset_right = 90.0
offset_bottom = 100.0
""",
        encoding="utf-8",
    )
    (project / OTHER.removeprefix("res://")).write_text(
        '[gd_scene format=3]\n\n[node name="Other" type="Node"]\n', encoding="utf-8"
    )


async def _open(tool, path: str) -> None:
    assert (await tool("scene_open", path=path))["switched"] is True
    assert (await tool("editor_state"))["current_scene"] == path


async def _inherit(tool, base_path: str, path: str, *, error: str | None = None) -> dict:
    return await tool(
        "scene_manage", op="inherit", params={"base_path": base_path, "path": path}, error=error
    )


async def _text(tool, label: str) -> str:
    node = await tool("node_get_properties", path=f"{ROOT}/{label}", fields=["text"])
    (prop,) = node["properties"]
    assert prop["name"] == "text", node
    return prop["value"]


async def _shape_size(tool) -> tuple[float, float]:
    graph = await tool(
        "resource_manage",
        op="inspect",
        params={"node_path": SHAPE, "property": "shape", "depth": 0},
    )
    (shape,) = graph["resources"]
    assert shape["type"] == "RectangleShape2D", graph
    size = shape["properties"]["size"]
    return size["x"], size["y"]


def _assert_immediate_base(scene: Path, base_path: str) -> None:
    text = scene.read_text(encoding="utf-8")
    packed_scene_links = re.findall(
        r'^\[ext_resource type="PackedScene" .*?path="([^"]+)" .*?id="([^"]+)"\]$', text, re.M
    )
    assert len(packed_scene_links) == 1, text
    ((path, resource_id),) = packed_scene_links
    assert path == base_path, text
    root = next(line for line in text.splitlines() if line.startswith("[node "))
    assert root.startswith('[node name="DoorBase" '), text
    assert f' instance=ExtResource("{resource_id}")' in root, text


async def test_native_inheritance_survives_fresh_editor(tmp_path: Path, monkeypatch) -> None:
    godot = godot_bin_or_skip()
    _isolate_editor(monkeypatch, tmp_path / "profile", godot)
    project = tmp_path / "project"
    base = project / BASE.removeprefix("res://")
    derived = project / DERIVED.removeprefix("res://")
    grandchild = project / GRANDCHILD.removeprefix("res://")

    async with _backend() as (client, http_port, ws_port):
        _write_project(project, http_port, ws_port)
        original_base = base.read_bytes()
        base_paths = [BASE]
        case_alias = BASE.lower()
        aliased_file = project / case_alias.removeprefix("res://")
        if aliased_file.is_file() and base.samefile(aliased_file):
            base_paths.append(case_alias)
            print(f"Checking dirty base through case alias {case_alias}")
        async with _editor(client, godot, project, tmp_path / "author.log") as (tool, author):
            print(
                f"Godot {author['godot_version']} PID {author['editor_pid']} "
                f"{author['session_id']} {author['project_path']}"
            )
            await _open(tool, BASE)
            assert await _shape_size(tool) == (20, 30)
            # Edit the existing subresource without making a separate node or tab dirty.
            fit = await tool(
                "resource_manage",
                op="physics_shape_autofit",
                params={"path": SHAPE, "source_path": f"{ROOT}/Visual", "shape_type": "rectangle"},
            )
            assert fit["shape_created"] is False and await _shape_size(tool) == (90, 100)
            for active in (BASE, OTHER):
                await _open(tool, active)
                tabs = await tool("scene_manage", op="get_roots")
                assert tabs["current_scene"] == active
                for base_path in base_paths:
                    refusal = await _inherit(tool, base_path, DERIVED, error="VALUE_OUT_OF_RANGE")
                    assert refusal["data"]["reason"] == "base_unsaved", refusal
                    assert "save the base scene first" in refusal["message"].casefold(), refusal
                    assert await tool("scene_manage", op="get_roots") == tabs
                    assert base.read_bytes() == original_base and not derived.exists()
                if active == BASE:
                    assert await _shape_size(tool) == (90, 100)
            await _open(tool, BASE)
            assert await _shape_size(tool) == (90, 100)
            assert (await tool("scene_save"))["path"] == BASE
            saved_base = base.read_bytes()
            tabs = await tool("scene_manage", op="get_roots")

            created = await _inherit(tool, BASE, DERIVED)
            assert created["path"] == DERIVED and created["base_path"] == BASE, created
            assert created["undoable"] is False and created["reason"], created
            opened = await tool("scene_manage", op="get_roots")
            assert opened["current_scene"] == DERIVED
            assert sorted(opened["scenes"]) == sorted([*tabs["scenes"], DERIVED])
            assert await _text(tool, "Override") == "base override target"
            assert await _shape_size(tool) == (90, 100)
            assert base.read_bytes() == saved_base
            _assert_immediate_base(derived, BASE)

            await tool(
                "node_set_property", path=f"{ROOT}/Override", property="text", value="derived"
            )
            await tool("node_create", type="Node", name="LocalChild", parent_path=ROOT)
            assert (await tool("scene_save"))["path"] == DERIVED
            _assert_immediate_base(derived, BASE)
            saved_derived = derived.read_bytes()

            await _open(tool, BASE)
            tabs = await tool("scene_manage", op="get_roots")
            refusal = await _inherit(tool, BASE, DERIVED, error="VALUE_OUT_OF_RANGE")
            assert refusal["data"]["reason"] == "destination_exists", refusal
            assert derived.read_bytes() == saved_derived
            assert await tool("scene_manage", op="get_roots") == tabs

            nested = await _inherit(tool, DERIVED, GRANDCHILD)
            assert nested["path"] == GRANDCHILD and nested["base_path"] == DERIVED, nested
            assert (await tool("editor_state"))["current_scene"] == GRANDCHILD
            _assert_immediate_base(grandchild, DERIVED)
            saved_grandchild = grandchild.read_bytes()

            await _open(tool, BASE)
            await tool(
                "node_set_property", path=f"{ROOT}/Inherits", property="text", value="new base text"
            )
            await tool("node_create", type="Node", name="NewBaseChild", parent_path=ROOT)
            assert (await tool("scene_save"))["path"] == BASE

        async with _editor(client, godot, project, tmp_path / "reopen.log") as (tool, reopened):
            assert reopened["session_id"] != author["session_id"]
            assert reopened["editor_pid"] != author["editor_pid"]
            print(
                f"Godot {reopened['godot_version']} PID {reopened['editor_pid']} "
                f"{reopened['session_id']} {reopened['project_path']}"
            )
            for path in (DERIVED, GRANDCHILD):
                await _open(tool, path)
                assert await _text(tool, "Override") == "derived"
                assert await _text(tool, "Inherits") == "new base text"
                assert await _shape_size(tool) == (90, 100)
                names = {node["name"] for node in (await tool("scene_get_hierarchy"))["nodes"]}
                assert {"LocalChild", "NewBaseChild"} <= names
            assert derived.read_bytes() == saved_derived
            assert grandchild.read_bytes() == saved_grandchild


async def test_failed_inheritance_only_closes_untouched_tab(tmp_path: Path, monkeypatch) -> None:
    godot = godot_bin_or_skip()
    _isolate_editor(monkeypatch, tmp_path / "profile", godot)
    project = tmp_path / "project"
    base_names = ("UntouchedBase", "EditedBase")
    destination = "res://Rejected.tscn"

    async with _backend() as (client, http_port, ws_port):
        _write_project(project, http_port, ws_port)
        shutil.copyfile(
            Path(__file__).with_name("_inheritance_validation_probe.gd"), project / "probe.gd"
        )
        for name in base_names:
            (project / f"{name}.tscn").write_text(
                '[gd_scene format=3]\n\n[ext_resource type="Script" path="res://probe.gd" id="1"]\n'
                f'\n[node name="{name}" type="Node2D"]\nscript = ExtResource("1")\n',
                encoding="utf-8",
            )
        # Keep the scenes in the cache while the editor opens an inherited tab.
        with (project / "addons/test_ports/ports.gd").open("a", encoding="utf-8") as bootstrap:
            retained = ", ".join(f'preload("res://{name}.tscn")' for name in base_names)
            bootstrap.write(f"\n\nvar _retained_scenes := [{retained}]\n")

        async with _editor(client, godot, project, tmp_path / "validation.log") as (tool, session):
            print(
                f"Godot {session['godot_version']} PID {session['editor_pid']} "
                f"{session['session_id']} {session['project_path']}"
            )
            await _open(tool, OTHER)
            original_tabs = await tool("scene_manage", op="get_roots")
            refusal = await _inherit(
                tool, "res://UntouchedBase.tscn", destination, error="EDITED_SCENE_MISMATCH"
            )
            assert "does not inherit directly" in refusal["message"], refusal
            assert await tool("scene_manage", op="get_roots") == original_tabs
            assert not (project / "Rejected.tscn").exists()

            refusal = await _inherit(
                tool, "res://EditedBase.tscn", destination, error="EDITED_SCENE_MISMATCH"
            )
            assert "does not inherit directly" in refusal["message"], refusal
            tabs = await tool("scene_manage", op="get_roots")
            assert tabs["current_scene"] == "" and tabs["scenes"] == [*original_tabs["scenes"], ""]
            node = await tool("node_get_properties", path="/EditedBase", fields=["rotation"])
            (rotation,) = node["properties"]
            assert rotation["name"] == "rotation" and rotation["value"] == pytest.approx(0.25), node
            assert not (project / "Rejected.tscn").exists()
