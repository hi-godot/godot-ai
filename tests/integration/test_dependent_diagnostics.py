"""Opt-in direct dependency diagnostics through an actual Godot editor and MCP."""

from __future__ import annotations

import json
import shutil
from pathlib import Path

import pytest

from tests.integration._native_mcp_editor import _backend, _editor, _isolate_editor
from tests.integration._self_update_fixture import PLUGIN_ROOT, godot_bin_or_skip

pytestmark = pytest.mark.editor

BOOTSTRAP = """@tool
extends EditorPlugin

func _enter_tree() -> void:
    EditorInterface.get_editor_settings().set_setting("godot_ai/v4_endpoint_ports", {
        "http_port": ProjectSettings.get_setting("probe/http_port"),
        "ws_port": ProjectSettings.get_setting("probe/ws_port"),
    })
    _enable_mcp.call_deferred()

func _enable_mcp() -> void:
    EditorInterface.set_plugin_enabled("godot_ai", true)
"""

LIB = """class_name DepTestLib
extends RefCounted

static func get_speed() -> float:
    return 300.0
"""


def _project(project: Path, http_port: int, ws_port: int, *, large: bool = False) -> None:
    shutil.copytree(PLUGIN_ROOT, project / "addons/godot_ai")
    bootstrap = project / "addons/probe"
    bootstrap.mkdir()
    (bootstrap / "driver.gd").write_text(BOOTSTRAP, encoding="utf-8")
    (bootstrap / "plugin.cfg").write_text(
        '[plugin]\nname="Dependent diagnostics probe"\nscript="driver.gd"\n',
        encoding="utf-8",
    )
    (project / "project.godot").write_text(
        'config_version=5\n[application]\nconfig/name="Dependent diagnostics probe"\n'
        'run/main_scene="res://main.tscn"\n'
        '[rendering]\nrenderer/rendering_method="gl_compatibility"\n'
        '[editor_plugins]\nenabled=PackedStringArray("res://addons/probe/plugin.cfg")\n'
        f"[probe]\nhttp_port={http_port}\nws_port={ws_port}\n",
        encoding="utf-8",
    )
    (project / "main.tscn").write_text(
        '[gd_scene format=3]\n[node name="Main" type="Node"]\n', encoding="utf-8"
    )
    dep = project / "dep_test"
    dep.mkdir()
    files = {
        "lib.gd": LIB,
        "lib.gd.uid": "uid://dd0knsiowtls7\n",
        "caller.gd": "extends Node\n\nfunc _ready() -> void:\n"
                     "    print(DepTestLib.get_speed())\n",
        "caller_path.gd": 'extends Node\nconst Lib = preload("res://dep_test/lib.gd")\n'
                          "func _ready() -> void:\n    print(Lib.get_speed())\n",
        "caller_uid.gd": 'extends Node\nconst Lib = preload("uid://dd0knsiowtls7")\n'
                         "func _ready() -> void:\n    print(Lib.get_speed())\n",
        "prebroken.gd": "extends Node\nfunc _ready() -> void:\n"
                        "    print(DepTestLib.does_not_exist())\n",
        "cap_lib.gd": LIB.replace("DepTestLib", "CapTestLib"),
    }
    for name, content in files.items():
        (dep / name).write_text(content, encoding="utf-8")
    tests = project / "tests"
    tests.mkdir()
    source = Path(__file__).parents[1] / "godot/tests/test_dependent_diagnostics.gd"
    shutil.copyfile(source, tests / source.name)
    if large:
        samples = project / "0_samples"
        samples.mkdir()
        for i in range(1200):
            body = "extends RefCounted\nfunc probe() -> int:\n    return 1\n"
            if i < 60:
                body = (
                    "extends RefCounted\nfunc probe() -> float:\n"
                    "    return CapTestLib.get_speed()\n"
                )
            (samples / f"script_{i:04d}.gd").write_text(body, encoding="utf-8")


_TIME_BUDGET_REASONS = {"scan_time_budget", "before_time_budget", "after_time_budget"}


def _require_complete(result: dict) -> None:
    # Slow CI is an allowed partial result. Do not claim a functional pass
    # without complete before/after evidence; deterministic cap tests below
    # remain independent of scheduling.
    if result["dependents_status"] == "partial":
        reasons = set(result["dependents_partial_reasons"])
        if reasons and reasons <= _TIME_BUDGET_REASONS:
            pytest.skip(f"Native editor exhausted the supported time budget: {reasons}")
    assert result["dependents_status"] == "checked", result
    assert result["dependents_scan_complete"] and result["dependents_results_omitted"] == 0


async def test_opt_in_dependent_diagnostics(tmp_path, monkeypatch):
    godot = godot_bin_or_skip()
    _isolate_editor(monkeypatch, tmp_path / "profile", godot)
    project = tmp_path / "project"
    path = "res://dep_test/lib.gd"
    expected = {
        "res://dep_test/caller.gd",
        "res://dep_test/caller_path.gd",
        "res://dep_test/caller_uid.gd",
    }
    changed = LIB.replace("get_speed()", "get_move_speed()")
    log = tmp_path / "editor.log"
    async with _backend() as (client, http_port, ws_port):
        _project(project, http_port, ws_port)
        async with _editor(client, godot, project, log) as (tool, _session):
            assert (await tool("scene_open", path="res://main.tscn"))["path"] == "res://main.tscn"
            suite = await tool("test_run", suite="dependent_diagnostics", verbose=True)
            assert suite["passed"] == 7 and suite["failed"] == suite["skipped"] == 0, suite
            (tmp_path / "budget_unit.json").write_text(json.dumps(suite), encoding="utf-8")
            unused = await tool("script_create", path=path, content=LIB)
            assert unused["diagnostics_scope"] == "this_file"
            assert "dependents_checked" not in unused

            patched = await tool(
                "script_patch", path=path, old_text="get_speed()",
                new_text="get_move_speed()", check_dependents=True,
            )
            assert patched["diagnostics"] == []
            assert patched["diagnostics_scope"] == "this_file_and_dependents"
            _require_complete(patched)
            assert patched["dependents_checked"] == 4, patched
            broken = patched["dependents_broken"]
            assert {row["path"] for row in broken} == expected, broken
            assert all(row["line"] == 4 and "get_speed" in row["message"] for row in broken)

            restored = await tool("script_create", path=path, content=LIB, check_dependents=True)
            _require_complete(restored)
            assert not restored["dependents_broken"]
            assert set(restored["dependents_fixed"]) == expected

            wrote = await tool(
                "filesystem_manage", op="write_text",
                params={"path": path, "content": changed, "check_dependents": True},
            )
            _require_complete(wrote)
            assert {row["path"] for row in wrote["dependents_broken"]} == expected

            fixed_caller = await tool(
                "script_patch", path="res://dep_test/caller.gd",
                old_text="get_speed()", new_text="get_move_speed()", check_dependents=True,
            )
            assert fixed_caller["diagnostics"] == []
            _require_complete(fixed_caller)
            assert not fixed_caller["dependents_broken"]
            new_class = await tool(
                "script_create", path="res://dep_test/new_class.gd",
                content="class_name FreshDiagnosticClass\nextends RefCounted\n",
                check_dependents=True,
            )
            assert new_class["dependents_status"] == "partial"
            assert "class_registration_changed" in new_class["dependents_partial_reasons"]

            (tmp_path / "dependents.json").write_text(
                json.dumps({"patch": patched, "create": restored, "write": wrote,
                            "fixed_caller": fixed_caller, "new_class": new_class,
                            "default": unused}, indent=2),
                encoding="utf-8",
            )
    # Intended script parse errors are the fixture's result; no helper errors.
    output = log.read_text(encoding="utf-8", errors="replace")
    assert "Failed to load script \"res://addons/godot_ai/" not in output


async def test_large_project_budget_is_observational(tmp_path, monkeypatch):
    godot = godot_bin_or_skip()
    _isolate_editor(monkeypatch, tmp_path / "profile", godot)
    project = tmp_path / "project"
    log = tmp_path / "editor.log"
    async with _backend() as (client, http_port, ws_port):
        _project(project, http_port, ws_port, large=True)
        async with _editor(client, godot, project, log) as (tool, _session):
            assert (await tool("scene_open", path="res://main.tscn"))["path"] == "res://main.tscn"
            result = await tool(
                "script_patch", path="res://dep_test/cap_lib.gd", old_text="get_speed()",
                new_text="get_move_speed()", check_dependents=True,
            )
            assert result["diagnostics"] == []
            assert result["dependents_status"] == "partial", result
            assert 0 <= result["dependents_checked"] <= 50, result
            reasons = set(result["dependents_partial_reasons"])
            assert reasons and reasons <= (_TIME_BUDGET_REASONS | {"candidate_cap"}), result
            if result["dependents_scan_complete"]:
                assert result["dependents_checked"] + result["dependents_skipped"] == 60, result
                assert result["dependents_skipped"] >= 10, result
            else:
                assert reasons & _TIME_BUDGET_REASONS, result
            assert result["dependents_results_omitted"] == 0, result
            (tmp_path / "budget.json").write_text(json.dumps(result, indent=2), encoding="utf-8")


async def test_literal_caller_with_normalizable_target(tmp_path, monkeypatch):
    godot = godot_bin_or_skip()
    _isolate_editor(monkeypatch, tmp_path / "profile", godot)
    project = tmp_path / "project"
    canonical = "res://dep_test/alias_lib.gd"
    alias = "res://dep_test/./alias_lib.gd"
    caller = "res://dep_test/alias_caller.gd"
    original = "extends RefCounted\n\nstatic func speed() -> float:\n    return 3.0\n"
    changed = original.replace("speed()", "new_speed()")
    log = tmp_path / "editor.log"
    rows = {}
    async with _backend() as (client, http_port, ws_port):
        _project(project, http_port, ws_port)
        dep = project / "dep_test"
        (dep / "alias_lib.gd").write_text(original, encoding="utf-8")
        (dep / "alias_caller.gd").write_text(
            f'extends Node\nconst Lib = preload("{canonical}")\n'
            'func _ready() -> void:\n    print(Lib.speed())\n', encoding="utf-8",
        )
        async with _editor(client, godot, project, log) as (tool, _session):
            assert (await tool("scene_open", path="res://main.tscn"))["path"] == "res://main.tscn"
            for path, key in [(canonical, "canonical"), (alias, "alias")]:
                result = await tool(
                    "script_patch", path=path, old_text="speed()",
                    new_text="new_speed()", check_dependents=True,
                )
                rows[key] = result
                (tmp_path / "alias_regression.json").write_text(
                    json.dumps(rows, indent=2), encoding="utf-8",
                )
                assert result["diagnostics"] == [], result
                _require_complete(result)
                assert (dep / "alias_lib.gd").read_text(encoding="utf-8") == changed
                assert result["dependents_checked"] == 1, (key, result)
                broken_paths = {row["path"] for row in result["dependents_broken"]}
                assert broken_paths == {caller}, (key, result)
                restored = await tool(
                    "script_create", path=canonical, content=original, check_dependents=True,
                )
                rows[key + "_restore"] = restored
                (tmp_path / "alias_regression.json").write_text(
                    json.dumps(rows, indent=2), encoding="utf-8",
                )
                _require_complete(restored)
                assert set(restored["dependents_fixed"]) == {caller}, (key, restored)
    output = log.read_text(encoding="utf-8", errors="replace")
    assert 'Failed to load script "res://addons/godot_ai/' not in output


async def test_class_name_tab_discovery(tmp_path, monkeypatch):
    godot = godot_bin_or_skip()
    _isolate_editor(monkeypatch, tmp_path / "profile", godot)
    project = tmp_path / "project"
    target = "res://dep_test/lib.gd"
    caller = "res://dep_test/caller.gd"
    log = tmp_path / "editor.log"
    async with _backend() as (client, http_port, ws_port):
        _project(project, http_port, ws_port)
        (project / "dep_test/lib.gd").write_text(
            LIB.replace("class_name DepTestLib", "class_name\tDepTestLib"), encoding="utf-8",
        )
        content = (project / "dep_test/caller.gd").read_text(encoding="utf-8")
        assert "DepTestLib" in content and target not in content and "uid://" not in content
        async with _editor(client, godot, project, log) as (tool, _session):
            assert (await tool("scene_open", path="res://main.tscn"))["path"] == "res://main.tscn"
            initial = await tool("script_create", path=caller, content=content)
            assert initial["diagnostics"] == [], initial
            symbols = await tool("script_manage", op="find_symbols", params={"path": target})
            assert symbols["class_name"] == "DepTestLib", symbols
            result = await tool(
                "script_patch", path=target, old_text="get_speed()",
                new_text="get_move_speed()", check_dependents=True,
            )
            (tmp_path / "tab_result.json").write_text(json.dumps({
                "baseline": initial, "symbols": symbols, "result": result,
            }, indent=2), encoding="utf-8")
            assert result["diagnostics"] == [], result
            _require_complete(result)
            assert result["dependents_checked"] == 4, result
            assert {row["path"] for row in result["dependents_broken"]} == {
                caller, "res://dep_test/caller_path.gd", "res://dep_test/caller_uid.gd",
            }, result



async def test_class_name_lexical_header_discovery(tmp_path, monkeypatch):
    godot = godot_bin_or_skip()
    _isolate_editor(monkeypatch, tmp_path / "profile", godot)
    project = tmp_path / "project"
    named = "res://dep_test/lib.gd"
    unnamed = "res://dep_test/unnamed.gd"
    unnamed_caller = "res://dep_test/unnamed_caller.gd"
    log = tmp_path / "editor.log"
    rows = {}
    async with _backend() as (client, http_port, ws_port):
        _project(project, http_port, ws_port)
        dep = project / "dep_test"
        named_source = LIB.replace("class_name DepTestLib", "class_name DepTestLib#note")
        unnamed_source = (
            'extends RefCounted\nconst DOC = """\nclass_name NotAClass\n"""\n'
            'static func speed() -> int:\n    return 17\n'
        )
        (dep / "lib.gd").write_text(named_source, encoding="utf-8")
        (dep / "unnamed.gd").write_text(unnamed_source, encoding="utf-8")
        (dep / "unnamed_caller.gd").write_text(
            f'extends Node\nconst Lib = preload("{unnamed}")\n'
            'func probe() -> int:\n    return Lib.speed()\n', encoding="utf-8",
        )
        async with _editor(client, godot, project, log) as (tool, _session):
            assert (await tool("scene_open", path="res://main.tscn"))["path"] == "res://main.tscn"
            for path, key, old_text, new_text in [
                (named, "inline_comment", "get_speed()", "get_move_speed()"),
                (unnamed, "literal", "speed()", "new_speed()"),
            ]:
                symbols = await tool("script_manage", op="find_symbols", params={"path": path})
                result = await tool(
                    "script_patch", path=path, old_text=old_text,
                    new_text=new_text, check_dependents=True,
                )
                rows[key] = {"symbols": symbols, "result": result}
            # A false declaration in a valid ordinary write must not trigger the
            # existing registration hint either. Restore the unnamed source.
            rows["unnamed_write"] = await tool(
                "script_create", path=unnamed, content=unnamed_source,
            )
            (tmp_path / "lexical_result.json").write_text(
                json.dumps(rows, indent=2), encoding="utf-8",
            )
            assert rows["inline_comment"]["symbols"]["class_name"] == "DepTestLib", rows
            assert rows["literal"]["symbols"]["class_name"] == "", rows
            for key, expected in [
                ("inline_comment", {
                    "res://dep_test/caller.gd", "res://dep_test/caller_path.gd",
                    "res://dep_test/caller_uid.gd",
                }),
                ("literal", {unnamed_caller}),
            ]:
                result = rows[key]["result"]
                assert result["diagnostics"] == [], result
                _require_complete(result)
                assert result["dependents_checked"] == (4 if key == "inline_comment" else 1), result
                assert {row["path"] for row in result["dependents_broken"]} == expected, result
            assert rows["unnamed_write"]["diagnostics"] == [], rows["unnamed_write"]
            assert "class_registration" not in rows["unnamed_write"], rows["unnamed_write"]


async def test_class_name_registration_transition_and_continuations(tmp_path, monkeypatch):
    godot = godot_bin_or_skip()
    _isolate_editor(monkeypatch, tmp_path / "profile", godot)
    project = tmp_path / "project"
    log = tmp_path / "editor.log"
    rows = {}
    async with _backend() as (client, http_port, ws_port):
        _project(project, http_port, ws_port)
        dep = project / "dep_test"
        (dep / "icon.svg").write_text(
            '<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8">'
            '<rect width="8" height="8" fill="#ffffff"/></svg>', encoding="utf-8",
        )
        sources = {
            "header_icon": '@icon \\\n("res://dep_test/icon.svg")\nclass_name HeaderIcon\n',
            "header_tool": '@tool \\\n\tclass_name HeaderTool\n',
        }
        for key, header in sources.items():
            name = "HeaderIcon" if key == "header_icon" else "HeaderTool"
            source = header + 'extends RefCounted\nstatic func speed() -> int:\n    return 17\n'
            (dep / f"{key}.gd").write_text(source, encoding="utf-8")
            (dep / f"{key}_caller.gd").write_text(
                f'extends Node\nfunc probe() -> int:\n    return {name}.speed()\n',
                encoding="utf-8",
            )
            sources[key] = source
        async with _editor(client, godot, project, log) as (tool, _session):
            assert (await tool("scene_open", path="res://main.tscn"))["path"] == "res://main.tscn"
            for key, source in sources.items():
                target = f"res://dep_test/{key}.gd"
                caller = f"res://dep_test/{key}_caller.gd"
                # Both the continued header and its class-only caller must be
                # valid in the actual Godot parser before testing discovery.
                baseline = await tool("script_create", path=target, content=source)
                baseline_caller = await tool(
                    "script_create", path=caller,
                    content=(dep / f"{key}_caller.gd").read_text(encoding="utf-8"),
                )
                assert not any(d.get("level") == "error" for d in baseline["diagnostics"]), baseline
                assert baseline_caller["diagnostics"] == [], baseline_caller
                symbols = await tool("script_manage", op="find_symbols", params={"path": target})
                result = await tool(
                    "script_patch", path=target, old_text="speed()",
                    new_text="new_speed()", check_dependents=True,
                )
                rows[key] = {
                    "baseline": baseline, "baseline_caller": baseline_caller,
                    "symbols": symbols, "result": result,
                }
            # The old real class is replaced by a standalone documentation
            # literal with the identical text, not an actual declaration.
            # Pre/post class-registration guard must detect the removal.
            previous = await tool("script_create", path="res://dep_test/lib.gd", content=LIB)
            assert previous["diagnostics"] == [], previous
            decoy = '"""\nclass_name DepTestLib\n"""\n' + LIB.split("\n", 1)[1]
            transition = await tool(
                "script_create", path="res://dep_test/lib.gd",
                content=decoy, check_dependents=True,
            )
            transition_symbols = await tool(
                "script_manage", op="find_symbols", params={"path": "res://dep_test/lib.gd"},
            )
            rows["transition"] = {"result": transition, "symbols": transition_symbols}
            (tmp_path / "registration_continuation_result.json").write_text(
                json.dumps(rows, indent=2), encoding="utf-8",
            )
            assert not any(d.get("level") == "error" for d in transition["diagnostics"]), transition
            assert transition["dependents_status"] == "partial", transition
            reasons = transition["dependents_partial_reasons"]
            assert "class_registration_changed" in reasons, transition
            assert transition_symbols["class_name"] == "", transition_symbols
            for key, name in [("header_icon", "HeaderIcon"), ("header_tool", "HeaderTool")]:
                assert rows[key]["symbols"]["class_name"] == name, rows[key]
                result = rows[key]["result"]
                assert result["diagnostics"] == [], result
                _require_complete(result)
                assert result["dependents_checked"] == 1, result
                assert {row["path"] for row in result["dependents_broken"]} == {
                    f"res://dep_test/{key}_caller.gd",
                }, result


async def test_unicode_class_only_discovery_and_conservative_candidates(tmp_path, monkeypatch):
    godot = godot_bin_or_skip()
    _isolate_editor(monkeypatch, tmp_path / "profile", godot)
    project = tmp_path / "project"
    target = "res://dep_test/unicode_lib.gd"
    caller = "res://dep_test/unicode_caller.gd"
    source = "class_name Café\nextends RefCounted\nstatic func speed() -> int:\n    return 17\n"
    caller_source = "extends Node\nfunc probe() -> int:\n    return Café.speed()\n"
    assert target not in caller_source and "uid://" not in caller_source
    # Similar spellings and comments are intentionally conservative candidates.
    # Only a compiler result that became broken may enter dependents_broken.
    controls = {
        "unicode_similar.gd": (
            "class_name Caféteria\nextends RefCounted\n"
            "static func speed() -> int:\n    return 23\n"
        ),
        "unicode_similar_caller.gd": (
            "extends Node\nfunc probe() -> int:\n    return Caféteria.speed()\n"
        ),
        "unicode_comment.gd": (
            "extends Node\n# Café is documentation, not a reference.\n"
            "func probe() -> int:\n    return 31\n"
        ),
    }
    prebroken = "extends Node\nfunc probe() -> int:\n    return Café.does_not_exist()\n"
    log = tmp_path / "editor.log"
    rows = {}
    async with _backend() as (client, http_port, ws_port):
        _project(project, http_port, ws_port)
        dep = project / "dep_test"
        (dep / "unicode_lib.gd").write_text(source, encoding="utf-8")
        (dep / "unicode_caller.gd").write_text(caller_source, encoding="utf-8")
        (dep / "unicode_prebroken.gd").write_text(prebroken, encoding="utf-8")
        for filename, body in controls.items():
            (dep / filename).write_text(body, encoding="utf-8")
        async with _editor(client, godot, project, log) as (tool, _session):
            assert (await tool("scene_open", path="res://main.tscn"))["path"] == "res://main.tscn"
            rows["target_before"] = await tool("script_create", path=target, content=source)
            rows["caller_before"] = await tool(
                "script_create", path=caller, content=caller_source,
            )
            rows["symbols"] = await tool(
                "script_manage", op="find_symbols", params={"path": target},
            )
            assert rows["target_before"]["diagnostics"] == []
            assert rows["caller_before"]["diagnostics"] == []
            assert rows["symbols"]["class_name"] == "Café"
            rows["controls_before"] = {}
            for filename, body in controls.items():
                control = await tool(
                    "script_create", path=f"res://dep_test/{filename}", content=body,
                )
                rows["controls_before"][filename] = control
                assert control["diagnostics"] == [], control
            rows["patched"] = await tool(
                "script_patch", path=target, old_text="speed()",
                new_text="new_speed()", check_dependents=True,
            )
            rows["controls_after"] = {}
            for filename, body in controls.items():
                control = await tool(
                    "script_create", path=f"res://dep_test/{filename}", content=body,
                )
                rows["controls_after"][filename] = control
                assert control["diagnostics"] == [], control
            rows["restored"] = await tool(
                "script_create", path=target, content=source, check_dependents=True,
            )
            (tmp_path / "unicode_positive_result.json").write_text(
                json.dumps(rows, ensure_ascii=False, indent=2), encoding="utf-8",
            )
            patched = rows["patched"]
            assert patched["diagnostics"] == [], patched
            _require_complete(patched)
            # Four explicit controls + actual caller are all text candidates.
            # The copied helper-suite source also mentions the Unicode name.
            assert patched["dependents_checked"] >= 5, patched
            assert {row["path"] for row in patched["dependents_broken"]} == {caller}, patched
            assert "speed()" in patched["dependents_broken"][0]["message"]
            restored = rows["restored"]
            _require_complete(restored)
            assert not restored["dependents_broken"], restored
            assert set(restored["dependents_fixed"]) == {caller}, restored
