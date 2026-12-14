"""Check the public inventory against the default MCP server, including single-op tools."""

import re
from pathlib import Path

from tests.conftest import create_test_server

REFERENCE = Path(__file__).resolve().parents[2] / "docs" / "TOOLS.md"


def _rows(markdown: str, heading: str) -> list[tuple[str, str]]:
    """Read the two-column table, ignoring prose, examples and the header row."""
    _, found, section = markdown.partition(f"## {heading}\n")
    assert found, f"Missing {heading} in {REFERENCE.name}"
    rows = []
    for line in section.split("\n## ")[0].splitlines():
        if line.startswith("|") and "`" in line:
            name, description = line.strip("| ").split("|", 1)
            rows.append((name.strip(), description.strip()))
    return rows


def _names(cell: str) -> list[str]:
    return re.findall(r"`([^`]+)`", cell)


async def test_tool_reference_matches_server():
    doc = REFERENCE.read_text(encoding="utf-8")
    server = create_test_server()
    tools = await server.list_tools()
    named = []
    grouped = {}
    for tool in tools:
        if tool.name.endswith("_manage"):
            op = tool.parameters["properties"]["op"]
            grouped[tool.name] = sorted(op["enum"]) if "enum" in op else [op["const"]]
        else:
            named.append(tool.name)

    # Compare lists so repeated names, rows and operations also fail the check.
    names = [name for cell, _ in _rows(doc, "Named tools") for name in _names(cell)]
    assert sorted(names) == sorted(named)

    rows = _rows(doc, "Grouped operations")
    assert sorted(tool for tool, _ in rows) == sorted(f"`{name}`" for name in grouped)
    for tool, operations in rows:
        name = tool.strip("`")
        assert sorted(_names(operations)) == grouped[name], name

    uris = [str(r.uri) for r in await server.list_resources()]
    uris.extend(str(t.uri_template) for t in await server.list_resource_templates())
    resources = [uri for cell, _ in _rows(doc, "Read-only resources") for uri in _names(cell)]
    assert sorted(resources) == sorted(uris)

    summary = doc.split("\n## ")[0]
    counts = re.findall(r"([0-9]+) (tools|named|grouped|operations|resources)\b", summary)
    assert sorted((label, int(count)) for count, label in counts) == sorted(
        {
            "tools": len(tools),
            "named": len(named),
            "grouped": len(grouped),
            "operations": sum(map(len, grouped.values())),
            "resources": len(uris),
        }.items()
    )
