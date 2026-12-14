"""Choose CI cells from the entire PR diff. Unknown inputs keep the full matrix."""

import json
import os
import re
import subprocess
from pathlib import Path

LINUX, MAC, WINDOWS = "ubuntu-latest", "macos-latest", "windows-latest"
DOMAINS = ("animation", "api", "audio", "gridmap", "navigation", "node", "signal")
HANDLERS = (*DOMAINS, "curve", "physics_shape")
LEAVES = {
    *(f"src/godot_ai/tools/{name}.py" for name in DOMAINS),
    *(f"src/godot_ai/handlers/{name}.py" for name in HANDLERS),
    *(f"plugin/addons/godot_ai/handlers/{name}_handler.gd" for name in HANDLERS),
    *(f"tests/godot/tests/test_{name}.gd" for name in HANDLERS),
    "plugin/addons/godot_ai/dock_panels/dock_palette.gd",
    "plugin/addons/godot_ai/dock_panels/log_viewer.gd",
    "plugin/addons/godot_ai/dock_panels/status_dot.gd",
    "tests/unit/test_animation_bezier.py",
    "tests/unit/test_audio_interactive.py",
    "tests/unit/test_signal_cleanup.py",
}


# Client settings and script edits retain the full platform and packaging matrix.
CAPTURE_ONLY = {
    "plugin/addons/godot_ai/handlers/script_handler.gd",
    "src/godot_ai/handlers/script.py",
    "src/godot_ai/tools/script.py",
    "tests/godot/tests/test_script.gd",
    "tests/godot/tests/test_clients.gd",
    *(f"plugin/addons/godot_ai/clients/{name}.gd" for name in (
        "claude_code", "claude_desktop", "codex", "cursor", "gemini_cli", "hermes",
        "opencode", "vscode", "windsurf", "zed", "_yaml_strategy", "_toml_strategy",
        "_json_strategy",
    )),
}


def classify(changed: set[str]) -> str:
    if changed and changed <= LEAVES:
        return "lean"
    if changed and changed <= LEAVES | CAPTURE_ONLY:
        return "capture"
    return "full"


def candidate(env: dict[str, str]) -> str:
    branch = env.get("GITHUB_HEAD_REF", "")
    if (
        env.get("GITHUB_EVENT_NAME") != "pull_request"
        or env.get("GITHUB_BASE_REF") != "main"
        or not branch
        or branch.lower().startswith(("rc/", "release/", "dependabot/"))
    ):
        return "full"
    base, head = env.get("BASE_SHA", ""), env.get("HEAD_SHA", "")
    if not all(re.fullmatch("[0-9a-f]{40}", sha) for sha in (base, head)):
        return "full"
    try:
        # Include both sides of renames. No API file cap or whitespace splitting.
        bases = subprocess.check_output(
            ["git", "merge-base", "--all", base, head], text=True, timeout=30
        ).splitlines()
        if len(bases) != 1:
            return "full"
        diff = subprocess.check_output(
            [
                "git",
                "diff",
                "--name-only",
                "--no-renames",
                "--ignore-submodules=none",
                "-z",
                bases[0],
                head,
                "--",
            ],
            timeout=30,
        )
    except (OSError, subprocess.SubprocessError):
        print("::warning::Unable to classify the PR diff. Running full CI.")
        return "full"
    changed = set(os.fsdecode(diff).split("\0")) - {""}
    return classify(changed)


def matrices(mode: str) -> dict:
    lean = mode == "lean"
    versions = ["3.11", "3.13", "3.14"] if lean else ["3.11", "3.12", "3.13", "3.14"]
    python = [(LINUX, v) for v in versions] + [(WINDOWS, "3.14"), (MAC, "3.14")]
    captures = [(LINUX, "Linux", "0"), (WINDOWS, "Windows (HDR 2D)", "1")]
    if not lean:
        python.append((WINDOWS, "3.11"))
    if mode not in ("capture", "lean"):
        captures.extend(
            [(MAC, "macOS", "0"), (WINDOWS, "Windows", "0"), (MAC, "macOS (HDR 2D)", "1")]
        )
    return {
        "python": [{"os": os_name, "python-version": ver} for os_name, ver in python],
        "capture": [
            {"os": os_name, "label": label, "hdr_2d": hdr} for os_name, label, hdr in captures
        ],
        "release": [LINUX] if lean else [LINUX, MAC, WINDOWS],
    }


def main() -> None:
    proposed = candidate(dict(os.environ))
    requested = os.environ.get("CI_MATRIX_MODE")
    mode = "full"
    if proposed != "full" and requested in ("capture", "lean"):
        mode = proposed if requested == "lean" else "capture"
    report = f"CI matrix **{mode}**. Proposed **{proposed}**."
    if proposed != "full":
        report += " The proposal defers macOS SDR/HDR and Windows SDR."
    if proposed == "lean":
        report += " It also defers Linux 3.12, Windows 3.11, desktop installs and Godot refusals."
    print(report)
    with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a", encoding="utf-8") as file:
        print(report, file=file)
    with Path(os.environ["GITHUB_OUTPUT"]).open("a", encoding="utf-8") as file:
        print(f"mode={mode}", file=file)
        for name, matrix in matrices(mode).items():
            print(f"{name}={json.dumps(matrix)}", file=file)


if __name__ == "__main__":
    main()
