"""#1120: every filesystem mutation refusal names its refusal path.

move/rename/remove refusals reached callers and telemetry as a bare
INVALID_PARAMS, so a literal-path owner, an existing destination, an open
scene tab and a busy mutation slot all looked the same. Each refusal now
carries ``error.data.sub_code`` from a fixed vocabulary while the top-level
code stays INVALID_PARAMS. These source checks keep that true as the handler
changes: a refusal without a sub-code, a helper fault without one, or a
sub-code added on one side only fails here. Behavior is covered by
test_project/tests/test_filesystem.gd and
tests/integration/_filesystem_mutation_suite.gd in a real editor.
"""

from __future__ import annotations

import re
from pathlib import Path

from godot_ai.protocol.errors import FilesystemDiscoverySubCode, FilesystemMutationSubCode

PLUGIN = Path(__file__).resolve().parents[2] / "plugin" / "addons" / "godot_ai"
ERROR_CODES_GD = PLUGIN / "utils" / "error_codes.gd"
MUTATION_GD = PLUGIN / "handlers" / "filesystem_mutation.gd"

_CONST_RE = re.compile(r'^\s*const\s+(MUTATION_SUB_\w+)\s*:=\s*"(\w+)"\s*$', re.MULTILINE)
_SUB_CODE_ARG = r"Errors\.MUTATION_SUB_\w+"


def _gd_constants() -> dict[str, str]:
    return dict(_CONST_RE.findall(ERROR_CODES_GD.read_text(encoding="utf-8")))


def _calls(text: str, function: str) -> list[str]:
    """Argument text of every ``function(...)`` call, multiline included.
    Quoted strings are skipped so a parenthesis inside a message is ignored."""
    calls = []
    for match in re.finditer(rf"(?<![\w.]){function}\(", text):
        depth, index, quote = 1, match.end(), ""
        while depth:
            char = text[index]
            if quote:
                if char == "\\":
                    index += 1
                elif char == quote:
                    quote = ""
            elif char in "\"'":
                quote = char
            else:
                depth += {"(": 1, ")": -1}.get(char, 0)
            index += 1
        calls.append(text[match.end() : index - 1])
    return calls


def _arguments(arguments: str) -> list[str]:
    """Split call arguments at top-level commas, ignoring quoted text."""
    parts, depth, start, quote, index = [], 0, 0, "", 0
    while index < len(arguments):
        char = arguments[index]
        if quote:
            if char == "\\":
                index += 1
            elif char == quote:
                quote = ""
        elif char in "\"'":
            quote = char
        elif char in "([{":
            depth += 1
        elif char in ")]}":
            depth -= 1
        elif char == "," and depth == 0:
            parts.append(" ".join(arguments[start:index].split()))
            start = index + 1
        index += 1
    parts.append(" ".join(arguments[start:].split()))
    return parts


def _call_sites(text: str, function: str) -> list[list[str]]:
    """Arguments of each call, leaving out the function's own definition."""
    return [
        _arguments(call)
        for call in _calls(text, function)
        if not call.startswith("message: String")
    ]


def test_gdscript_constants_match_python_enum() -> None:
    gd = set(_gd_constants().values())
    py = {member.value for member in FilesystemMutationSubCode}
    assert gd, f"No MUTATION_SUB_* constants parsed from {ERROR_CODES_GD}"
    assert gd == py, (
        "MUTATION_SUB_* constants and FilesystemMutationSubCode drifted: "
        f"gd-only={sorted(gd - py)}, py-only={sorted(py - gd)}"
    )


def test_constant_names_follow_their_values() -> None:
    for name, value in _gd_constants().items():
        assert name == "MUTATION_SUB_" + value.removeprefix("MUTATION_"), (name, value)


def test_vocabulary_is_bounded_and_carries_no_detail() -> None:
    """Values are fixed identifiers, distinct from the discovery vocabulary,
    and short enough that telemetry never truncates them."""
    discovery = {member.value for member in FilesystemDiscoverySubCode}
    for member in FilesystemMutationSubCode:
        assert re.fullmatch(r"MUTATION_[A-Z_]+", member.value), member
        assert len(member.value) <= 64, member
        assert member.value not in discovery, member


def test_invalid_params_appears_only_in_the_refusal_helper() -> None:
    """Every INVALID_PARAMS refusal goes through ``_unchanged``, which pairs it
    with a sub-code; no handler line builds one directly."""
    text = MUTATION_GD.read_text(encoding="utf-8")
    lines = [line.strip() for line in text.splitlines() if "Errors.INVALID_PARAMS" in line]
    assert lines == [
        'return _failure(message, "unchanged", details.merged({"sub_code": sub_code}, true), '
        "Errors.INVALID_PARAMS)"
    ], lines


def test_every_refusal_passes_a_known_sub_code() -> None:
    text = MUTATION_GD.read_text(encoding="utf-8")
    sites = _call_sites(text, "_unchanged")
    assert len(sites) >= 18, sites
    allowed = re.compile(
        rf"{_SUB_CODE_ARG}"
        r"|_fault_sub_code"
        r'|_path_rewrite_sub_code\(str\(hit\.get\("via", ""\)\)\)'
    )
    for arguments in sites:
        assert len(arguments) >= 2, f"_unchanged call without a sub-code: {arguments}"
        assert allowed.fullmatch(arguments[1]), arguments


def test_every_helper_fault_passes_a_known_sub_code() -> None:
    """Faults that `_fault_result()` turns into INVALID_PARAMS are recorded
    through ``_refusal_fault`` with a sub-code, never by assigning ``_fault``."""
    text = MUTATION_GD.read_text(encoding="utf-8")
    assignments = [m.strip() for m in re.findall(r"^\s*_fault\s*=.*$", text, re.MULTILINE)]
    assert assignments == ['_fault = ""', "_fault = message"], (
        "only the per-run reset and _set_fault assign _fault; record faults via a helper"
    )
    sites = _call_sites(text, "_refusal_fault")
    assert sites, "no _refusal_fault call sites parsed"
    for arguments in sites:
        assert re.fullmatch(_SUB_CODE_ARG, arguments[-1]), arguments


def test_every_sub_code_is_emitted_and_every_emission_is_known() -> None:
    text = MUTATION_GD.read_text(encoding="utf-8")
    used = set(re.findall(r"Errors\.(MUTATION_SUB_\w+)", text))
    known = set(_gd_constants())
    assert used <= known, f"unknown sub-code constants: {sorted(used - known)}"
    assert used == known, f"sub-codes never emitted: {sorted(known - used)}"


def test_path_rewrite_refusal_names_each_reference_kind() -> None:
    """The path-rewrite refusal maps each hit's ``via`` to its own sub-code,
    and every ``via`` a reference scan records has a mapping."""
    text = MUTATION_GD.read_text(encoding="utf-8")
    body = text.split("static func _path_rewrite_sub_code", 1)[1].split("\n\n\n", 1)[0]
    mapped = dict(re.findall(r'"(\w+)":\s*return (Errors\.MUTATION_SUB_PATH_REWRITE_\w+)', body))
    assert len(set(mapped.values())) == len(mapped), mapped
    recorded = set(re.findall(r'"via":\s*"(\w+)"', text))
    literal_via = text.split("static func _text_literal_via", 1)[1].split("\n\n\n", 1)[0]
    recorded |= set(re.findall(r'(?:return|else) "(\w+)"', literal_via))
    assert recorded, "no reference kinds parsed"
    assert recorded == set(mapped), (sorted(recorded), sorted(mapped))
    path_rewrite_codes = {
        f"Errors.MUTATION_SUB_{member.value.removeprefix('MUTATION_')}"
        for member in FilesystemMutationSubCode
        if member.value.startswith("MUTATION_PATH_REWRITE_")
    }
    assert set(mapped.values()) | {"Errors.MUTATION_SUB_PATH_REWRITE_UNCLASSIFIED"} == (
        path_rewrite_codes
    )


def test_call_extraction_checks_each_multiline_call() -> None:
    """A multiline call with no sub-code must be seen, and a comma or
    parenthesis inside a message must not split it."""
    sample = (
        '_unchanged("a (b), c", Errors.MUTATION_SUB_BUSY)\n'
        '_unchanged(\n\t"Destination parent: %s" % x.get_base_dir()\n)\n'
    )
    assert _call_sites(sample, "_unchanged") == [
        ['"a (b), c"', "Errors.MUTATION_SUB_BUSY"],
        ['"Destination parent: %s" % x.get_base_dir()'],
    ]
