"""Source-structure regression tests for the path-traversal fix (issue #347, audit-v2 #3).

Before this fix, `script_handler.gd` and `filesystem_handler.gd` validated
resource paths only with `path.begins_with("res://")`, which accepts payloads
like `res://../etc/passwd.gd`. The fix adds `McpPathValidator` and replaces
every prefix-check call site in the named handlers with a validator call
that additionally rejects `..` substrings and boundary-violating paths.

These tests pin the structure so a future refactor can't silently
reintroduce the bare `begins_with("res://")` pattern in the affected
handlers (where every `path` originates from agent input and lands at a
real disk write or read).
"""

from __future__ import annotations

import re
from pathlib import Path

PLUGIN_ROOT = Path(__file__).resolve().parents[2] / "plugin" / "addons" / "godot_ai"
PATH_VALIDATOR = PLUGIN_ROOT / "utils" / "path_validator.gd"
SCRIPT_HANDLER = PLUGIN_ROOT / "handlers" / "script_handler.gd"
FILESYSTEM_HANDLER = PLUGIN_ROOT / "handlers" / "filesystem_handler.gd"


def test_path_validator_file_exists() -> None:
    assert PATH_VALIDATOR.exists(), (
        "McpPathValidator must live at utils/path_validator.gd — handlers "
        "depend on the project-wide class_name to delegate path validation."
    )


def test_path_validator_declares_class_name() -> None:
    """Project-wide class_name lets handlers reference McpPathValidator without preload."""
    source = PATH_VALIDATOR.read_text(encoding="utf-8")
    assert "class_name McpPathValidator" in source


def test_path_validator_implements_layered_checks() -> None:
    """The validator must implement every layer from issue #347's fix shape:
    non-empty, res:// prefix, no `..` substring, globalize-simplify
    normalisation, and boundary verification against the project root.

    Each layer catches a different escape vector — losing any of them silently
    weakens the security boundary without a single test failing on a single bad input.
    """
    source = PATH_VALIDATOR.read_text(encoding="utf-8")
    # 1) non-empty guard — without this, an empty path silently passes the
    # prefix check (since "".begins_with("res://") is false, the prefix
    # error fires, but the message would name the wrong layer).
    assert "is_empty()" in source, (
        "validator must reject empty paths explicitly so the error message "
        "names the missing-param layer rather than the prefix layer."
    )
    # 2) prefix check
    assert 'begins_with("res://")' in source, "validator must check res:// prefix"
    # 3) literal `..` substring rejection — the cheap defence-in-depth layer
    assert '".." in path' in source, "validator must reject any path containing '..'"
    # 4) globalize → simplify normalisation
    assert "ProjectSettings.globalize_path" in source
    assert "simplify_path()" in source
    # 5) boundary verification against the project root
    assert "res_root" in source, (
        "validator must compare the simplified globalised path against the "
        "simplified project root — a missing boundary check lets encoded "
        "traversal payloads through even after `..` substring rejection."
    )
    # 6) writes refuse links (#1305): the lexical check cannot see where a
    # symlink or junction inside the project points.
    assert "_reject_linked_write(path)" in source
    assert ".is_link(" in source
    # ...and remove/move/rename share that one link check instead of a copy.
    mutation = (PLUGIN_ROOT / "handlers" / "filesystem_mutation.gd").read_text(encoding="utf-8")
    assert "McpPathValidator.linked_segment(" in mutation


def _function_body(source: str, func_name: str) -> str:
    start = source.index(f"func {func_name}(")
    following = re.search(r"^(?:static )?func ", source[start + 1 :], re.MULTILINE)
    return source[start:] if following is None else source[start : start + 1 + following.start()]


def test_content_reads_refuse_links_through_read_error() -> None:
    """Reads that return file contents refuse links too (#1305).

    The plain ``path_error`` only checks the path lexically, so a link inside
    the project to ``/home`` let ``read_text`` return files from outside it.
    """
    handlers = PLUGIN_ROOT / "handlers"
    for file_name, func_name in (
        ("filesystem_handler.gd", "read_file"),
        ("filesystem_handler.gd", "_read_import_config"),
        ("script_handler.gd", "read_script"),
        ("script_handler.gd", "find_symbols"),
        ("shader_handler.gd", "get_shader"),
        ("visual_shader_handler.gd", "get_graph"),
    ):
        body = _function_body((handlers / file_name).read_text(encoding="utf-8"), func_name)
        assert "McpPathValidator.read_error(" in body, (
            f"{file_name}::{func_name} returns file contents and must validate with read_error"
        )
    # resource_manage load returns a JSON resource's parsed `data`.
    resource = (handlers / "resource_handler.gd").read_text(encoding="utf-8")
    for func_name in ("load_resource", "assign_resource"):
        assert "McpPathValidator.linked_json_error(" in _function_body(resource, func_name)


def test_script_handler_uses_path_validator_at_every_entry_point() -> None:
    """Every handler entry that takes a `path` param must delegate to McpPathValidator.

    Drift here is a security regression — if a future change re-inlines the
    bare prefix check, agent input flows back into the file write/read
    primitives without the `..` and boundary guards.
    """
    source = SCRIPT_HANDLER.read_text(encoding="utf-8")
    # No bare prefix check remains in this file.
    assert 'begins_with("res://")' not in source, (
        'script_handler.gd must not contain bare `begins_with("res://")` '
        "checks — replace with McpPathValidator.validate_resource_path."
    )
    # Each listed entry point (issue #347 + attach_script) calls the validator.
    # attach_script is included so a regression where it stops validating its
    # path is caught (Copilot review on #546).
    for func_name in (
        "create_script",
        "read_script",
        "patch_script",
        "attach_script",
        "find_symbols",
    ):
        assert f"func {func_name}" in source, f"{func_name} missing from script_handler"
    # Handlers delegate via path_error / loadable_error / validate_resource_path
    # — count any McpPathValidator. reference so the wrapper refactor still pins
    # that every one of the five entry points goes through the validator.
    validator_calls = source.count("McpPathValidator.")
    assert validator_calls >= 5, (
        f"script_handler.gd should delegate to McpPathValidator at least 5 times "
        f"(create_script, read_script, patch_script, attach_script, find_symbols); "
        f"found {validator_calls}"
    )


def test_filesystem_handler_uses_path_validator_at_every_entry_point() -> None:
    source = FILESYSTEM_HANDLER.read_text(encoding="utf-8")
    assert 'begins_with("res://")' not in source, (
        'filesystem_handler.gd must not contain bare `begins_with("res://")` '
        "checks — replace with McpPathValidator.validate_resource_path."
    )
    for func_name in ("read_file", "write_file", "reimport"):
        assert f"func {func_name}" in source
    validator_calls = source.count("McpPathValidator.")
    assert validator_calls >= 3, (
        f"filesystem_handler.gd should delegate to McpPathValidator at least 3 "
        f"times (read_file, write_file, reimport); found {validator_calls}"
    )
