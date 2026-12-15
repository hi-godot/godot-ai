"""Counter regression test for audit-v2 #21 (issue #365).

The pre-fix vocabulary had 471 INVALID_PARAMS sites in plugin handlers,
conflating "missing required param", "wrong type", "value out of range",
"node not found", "property not on this class", and "resource not found"
into one opaque code. The migration carved six finer codes out of that
catch-all (NODE_NOT_FOUND, RESOURCE_NOT_FOUND, PROPERTY_NOT_ON_CLASS,
VALUE_OUT_OF_RANGE, WRONG_TYPE, MISSING_REQUIRED_PARAM).

Without this counter test, a future handler is overwhelmingly likely to
copy-paste the nearest neighbor's error pattern and silently regress the
distribution back to "everything is INVALID_PARAMS". The ceiling here
isn't aspirational — it's the post-migration baseline plus a small slack
for genuinely-catch-all additions. If you need to raise it, ask whether
the new sites really belong under a more specific code first.
"""

from __future__ import annotations

import re
from pathlib import Path

HANDLERS_DIR = Path(__file__).resolve().parents[2] / "plugin" / "addons" / "godot_ai" / "handlers"

## Post-migration baseline: 97 INVALID_PARAMS sites in plugin/handlers/.
## The 367 specifically-coded sites are spread across NODE_NOT_FOUND (39),
## RESOURCE_NOT_FOUND (30), PROPERTY_NOT_ON_CLASS (28), VALUE_OUT_OF_RANGE
## (75), WRONG_TYPE (73), MISSING_REQUIRED_PARAM (122). The ceiling allows
## a small slack for new genuinely-catch-all errors (state conflicts,
## semantic violations, duplicate detections) without forcing this test
## to be re-baselined on every PR — but anything more than +13 should
## prompt review of whether the new sites really belong here.
##
## 4.1 shader authoring added 5 convention-consistent sites (shader parse
## failure rejection, exists-without-overwrite, two shader_patch anchor
## misses mirroring script_patch, and the shader_path-vs-code mutual
## exclusion mirroring McpResourceIO.validate_home), so the ceiling moved
## 110 -> 115.
## #1167 adds two scene-state conflicts: modifying a descendant of a locked
## instance, and rearranging an instance-owned node even with Editable Children.
## The nodes, properties, types, and values are valid; scene ownership prevents
## these edits from surviving serialization. None of the six specific codes
## describes that conflict.
## #1169 adds four autoload refusals: malformed identifiers, built-in type/name
## collisions, script class collisions, and native registration rejection.
## Non-Node resources use WRONG_TYPE separately. Together these six reviewed
## semantic conflicts move the ceiling from 115 to 121.
## #1171 adds refusal of unsaved scene closure without explicit discard.
## Explicit Editable Children adds two scene-state conflicts: a target that
## is not an instance root, and disabling that would discard saved overrides.
## Animation library attachment adds two duplicate conflicts: an occupied
## library name and a resource already attached under another name.
## Audio buses add a duplicate-name conflict and an incoming-send conflict.
## Cinematic PNG output adds one existing-file conflict: a valid path needs
## explicit overwrite permission. It is not a missing, malformed or out-of-range value.
## #1166 adds two revision conflicts: a stale caller snapshot and an external
## sidecar change during staging. Both requests have valid keys, types and
## values; concurrent state prevents committing the edit. These are genuine
## state conflicts, not range/type errors. Other import refusals use specific
## codes, so these two sites add two to the combined reviewed ceiling.
## CSG baking adds three semantic conflicts: an occupied destination, a valid
## operand that belongs to a different CSG root, and a synchronous invocation
## that cannot receive the deferred file result. A fourth reference translates
## the shared saver's late destination conflict into fresh-path guidance.
## Camera framing adds one scene-state conflict. Two valid scene paths can
## resolve to a camera and mesh in different World3D instances.
## Audio tracks add two conflicts: an existing native audio track targeting
## the same node and individually valid key times that Godot collapses.
# A second Bezier track targeting the same property is also a semantic conflict.
## MultiMesh placement adds four semantic conflicts: mutually exclusive mesh
## sources, an unowned target that cannot persist, a missing deferred context,
## and unsupported row fields.
## Scene inheritance adds two state conflicts, unsaved edits and an occupied destination.
INVALID_PARAMS_CEILING = 145

## Each new code should be used at least somewhere; a regression where a
## refactor accidentally drops every use of a code is exactly the kind of
## under-classification the audit was about. Floor is 1 (existence
## check); not a coverage target.
NEW_CODES_MIN_USES = {
    "NODE_NOT_FOUND": 1,
    "RESOURCE_NOT_FOUND": 1,
    "PROPERTY_NOT_ON_CLASS": 1,
    "VALUE_OUT_OF_RANGE": 1,
    "WRONG_TYPE": 1,
    "MISSING_REQUIRED_PARAM": 1,
    "FILESYSTEM_DISCOVERY_FAILED": 1,
}


def _count_code_uses(code: str) -> int:
    """Count word-boundary matches of `code` across all .gd files in handlers/."""
    pattern = re.compile(rf"\b{re.escape(code)}\b")
    total = 0
    for gd_file in HANDLERS_DIR.glob("*.gd"):
        total += len(pattern.findall(gd_file.read_text(encoding="utf-8")))
    return total


def test_invalid_params_stays_below_ceiling() -> None:
    count = _count_code_uses("INVALID_PARAMS")
    assert count <= INVALID_PARAMS_CEILING, (
        f"INVALID_PARAMS count is {count}, above the {INVALID_PARAMS_CEILING} "
        "ceiling. Audit-v2 #21 carved six finer codes out of the original "
        "471-site INVALID_PARAMS catch-all (NODE_NOT_FOUND, "
        "RESOURCE_NOT_FOUND, PROPERTY_NOT_ON_CLASS, VALUE_OUT_OF_RANGE, "
        "WRONG_TYPE, MISSING_REQUIRED_PARAM). Before raising the ceiling, "
        "check whether the new sites actually fit one of the specific codes."
    )


def test_each_new_code_is_actually_used() -> None:
    counts = {code: _count_code_uses(code) for code in NEW_CODES_MIN_USES}
    starved = {code: c for code, c in counts.items() if c < NEW_CODES_MIN_USES[code]}
    assert not starved, (
        f"New error codes that aren't used anywhere in handlers/: {starved}. "
        "A code that's never emitted is dead weight in the vocabulary."
    )
