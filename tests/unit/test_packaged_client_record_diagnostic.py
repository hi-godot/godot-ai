"""Source contract for the Windows packaged-client record diagnostic (#1279).

An MSIX-packaged AI client can leave the server's capability record in its
private ``Packages\\<package>\\LocalCache\\Local\\godot-ai`` folder. The plugin
may learn only that such a record exists: the file holds the backend's
secret. These checks keep file reads, link resolution, and record parsing out
of the lookup, and keep the lookup on the one blocked path that needs it. The
behaviour itself is covered in ``test_project/tests/test_server_lifecycle.gd``.
"""

from __future__ import annotations

from pathlib import Path

from tests.unit._gdscript_text import get_func_block

ROOT = Path(__file__).resolve().parents[2]
PLUGIN = ROOT / "plugin" / "addons" / "godot_ai"
CAPABILITY = PLUGIN / "utils" / "transport_capability.gd"
LIFECYCLE = PLUGIN / "utils" / "server_lifecycle.gd"

FOLDER_SIGNATURE = (
    "static func packaged_client_record_folder(http_port: int, local_app_data: String) -> String:"
)


def test_packaged_client_lookup_never_opens_or_resolves_the_record() -> None:
    block = get_func_block(CAPABILITY.read_text(encoding="utf-8"), FOLDER_SIGNATURE)
    for forbidden in (
        "FileAccess",
        "file_exists",
        "_read_path",
        "read_for_http_port",
        "_resolve_trusted_path",
        "real_path",
        "read_link",
        "JSON",
        "OS.get_environment",
    ):
        assert forbidden not in block, forbidden
    assert "DirAccess.get_files_at(" in block
    assert "_unlinked_directory(" in block
    assert "PACKAGED_CLIENT_MAX_PACKAGES" in block


def test_packaged_client_hint_runs_only_when_an_occupied_port_has_no_record() -> None:
    source = LIFECYCLE.read_text(encoding="utf-8")
    assert source.count("apply_packaged_client_record_hint(blocked, port,") == 1
    probe = get_func_block(source, "func _effect_probe(payload: Dictionary) -> Dictionary:")
    occupied = probe.split("if occupied:", 1)[1]
    guarded = (
        'elif str(capability.get("http", "")).is_empty():\n'
        "\t\t\tapply_packaged_client_record_hint(blocked, port, _packaged_client_local_app_data())"
    )
    assert guarded in occupied
    assert occupied.index(guarded) < occupied.index("return blocked")

    seam = get_func_block(source, "func _packaged_client_local_app_data() -> String:")
    assert 'if OS.get_name() != "Windows":\n\t\treturn ""' in seam
    assert 'OS.get_environment("LOCALAPPDATA")' in seam


def test_packaged_client_hint_is_wording_only() -> None:
    source = LIFECYCLE.read_text(encoding="utf-8")
    apply = get_func_block(
        source,
        "static func apply_packaged_client_record_hint(",
    )
    assert "replaceable" not in apply
    assert "_transport_from" not in apply
    assert "read_for_http_port" not in apply
    assert 'blocked["target"]["hint"] = PACKAGED_CLIENT_RECORD_HINT' in apply
