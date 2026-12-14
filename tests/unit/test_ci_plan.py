"""Exercise selection, the matrix actually exported to Actions, and the final gate."""

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest
import yaml

from script import ci_plan

ROOT = Path(__file__).resolve().parents[2]
JOBS = yaml.safe_load((ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8"))["jobs"]
LEAF = "src/godot_ai/handlers/audio.py"
CLIENT = "plugin/addons/godot_ai/clients/cursor.gd"


@pytest.mark.parametrize(
    "path",
    [
        ".github/workflows/ci.yml",
        "script/ci-game-capture-smoke",
        "pyproject.toml",
        "src/godot_ai/transport/websocket.py",
        "src/godot_ai/handlers/editor.py",
        "plugin/addons/godot_ai/plugin.gd",
        "plugin/addons/godot_ai/utils/screenshot_encode.gd",
        "plugin/addons/godot_ai/runtime/game_helper.gd",
        "tests/godot/capture_smoke.gd",
        "tests/godot/project.godot",
        "docs/verification.md",
        "unknown",
        "other\n" + LEAF,
    ],
)
def test_sensitive_or_mixed_diffs_always_run_full(path):
    assert ci_plan.classify({LEAF, path}) == "full"


def test_actual_git_diff_includes_old_name_and_earlier_commits(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)

    def git(*args):
        return subprocess.check_output(["git", *args], text=True).strip()

    def commit():
        git("add", ".")
        git(
            "-c",
            "user.name=Test",
            "-c",
            "user.email=ci@example.org",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "-qm",
            "fixture",
        )
        return git("rev-parse", "HEAD")

    git("init", "-q")
    Path("sensitive").write_text("initial", encoding="utf-8")
    env = dict(
        GITHUB_EVENT_NAME="pull_request",
        GITHUB_BASE_REF="main",
        GITHUB_HEAD_REF="feat/test",
        BASE_SHA=commit(),
    )
    Path(LEAF).parent.mkdir(parents=True)
    Path("sensitive").rename(LEAF)
    env["HEAD_SHA"] = commit()
    assert ci_plan.candidate(env) == "full"
    base = env["HEAD_SHA"]
    Path(LEAF).write_text("new", encoding="utf-8")
    env["HEAD_SHA"] = commit()
    assert ci_plan.candidate(env) == "full"
    env["BASE_SHA"] = base
    assert ci_plan.candidate(env) == "lean"
    for event in ("workflow_dispatch", "push"):
        assert ci_plan.candidate({**env, "GITHUB_EVENT_NAME": event}) == "full"
    for branch in ("rc/4.7", "release/4.7", "dependabot/foo"):
        assert ci_plan.candidate({**env, "GITHUB_HEAD_REF": branch}) == "full"
    assert ci_plan.candidate({**env, "HEAD_SHA": "0" * 40}) == "full"


@pytest.mark.parametrize(
    "request_mode,paths,expected",
    [
        ("", {LEAF}, "full"),
        ("typo", {LEAF}, "full"),
        ("capture", {LEAF}, "capture"),
        ("lean", {LEAF, CLIENT}, "capture"),
        ("lean", {LEAF}, "lean"),
        ("lean", {LEAF, "unknown"}, "full"),
        ("lean", set(), "full"),
    ],
)
def test_exported_cells(tmp_path, monkeypatch, request_mode, paths, expected):
    monkeypatch.setattr(ci_plan, "candidate", lambda env: ci_plan.classify(paths))
    monkeypatch.setenv("CI_MATRIX_MODE", request_mode)
    monkeypatch.setenv("GITHUB_OUTPUT", str(tmp_path / "outputs"))
    monkeypatch.setenv("GITHUB_STEP_SUMMARY", str(tmp_path / "summary"))
    ci_plan.main()
    output = dict(
        line.split("=", 1)
        for line in (tmp_path / "outputs").read_text(encoding="utf-8").splitlines()
    )
    assert output["mode"] == expected
    linux, windows, mac = "ubuntu-latest", "windows-latest", "macos-latest"
    python = {(c["os"], c["python-version"]) for c in json.loads(output["python"])}
    required = {(linux, "3.11"), (linux, "3.13"), (linux, "3.14"), (windows, "3.14"), (mac, "3.14")}
    if expected != "lean":
        required.update({(linux, "3.12"), (windows, "3.11")})
    assert python == required
    capture = {(c["os"], c["hdr_2d"]) for c in json.loads(output["capture"])}
    pixels = {(linux, "0"), (windows, "1")}
    if expected == "full":
        pixels.update({(mac, "0"), (mac, "1"), (windows, "0")})
    assert capture == pixels
    assert json.loads(output["release"]) == (
        [linux] if expected == "lean" else [linux, mac, windows]
    )


def test_gate_covers_every_job_and_rejects_unexpected_skips():
    gate = JOBS["ci-result"]
    assert set(gate["needs"]) == JOBS.keys() - {"ci-result"}
    assert gate["if"] == "always()"
    jobs = {name: {"result": "success"} for name in gate["needs"]}
    jobs["plan"]["outputs"] = {"mode": "full"}

    def accepted():
        return (
            subprocess.run(
                [sys.executable, "-c", gate["steps"][0]["run"]],
                env={**os.environ, "JOBS": json.dumps(jobs)},
            ).returncode
            == 0
        )

    assert accepted()
    jobs["unsupported-godot-floor"]["result"] = "skipped"
    assert not accepted()
    jobs["plan"]["outputs"]["mode"] = "lean"
    assert accepted()
    for bad in ("cancelled", "skipped", "failure"):
        jobs["game-capture-smoke"]["result"] = bad
        assert not accepted()
