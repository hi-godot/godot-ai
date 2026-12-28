"""script/update-uv-pin writes the only thing the plugin checks a uv download against."""

from __future__ import annotations

import re
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parents[2] / "script" / "update-uv-pin"
LOADER = SourceFileLoader("update_uv_pin", str(SCRIPT))
SPEC = spec_from_loader(LOADER.name, LOADER)
assert SPEC is not None
pin = module_from_spec(SPEC)
LOADER.exec_module(pin)


def _pinned() -> tuple[str, str, list[dict]]:
    source = pin.INSTALLER.read_text(encoding="utf-8")
    block = re.search(r'const VERSION := "([^"]+)"\nconst BUILDS := \{.*?\n\}\n', source, re.DOTALL)
    assert block is not None
    builds = re.findall(
        r'"path": "([^"]+)",\n\t\t"size": (\d+),\n\t\t"sha256": "([0-9a-f]{64})"', block[0]
    )
    files = [
        {
            "filename": path.rsplit("/", 1)[1],
            "url": pin.BASE + path,
            "size": int(size),
            "digests": {"sha256": digest},
            "yanked": False,
        }
        for path, size, digest in builds
    ]
    return block[1], block[0], files


def test_the_checked_in_pin_is_what_the_script_writes() -> None:
    version, block, files = _pinned()
    assert len(files) == len(pin.PLATFORMS)
    assert pin.pin_block(version, files) == block


def test_a_missing_yanked_or_foreign_wheel_is_refused() -> None:
    version, _, files = _pinned()
    for broken in (
        files[1:],
        [{**files[0], "yanked": True}, *files[1:]],
        [{**files[0], "url": "https://example.com/uv.whl"}, *files[1:]],
    ):
        with pytest.raises(SystemExit, match="no single usable"):
            pin.pin_block(version, broken)
