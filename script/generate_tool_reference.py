"""Refresh the built-in MCP inventory in docs/TOOLS.md without starting an editor."""

import argparse
import asyncio
from pathlib import Path

from godot_ai.server import create_server
from godot_ai.transport.capability import generate_capabilities

REFERENCE = Path(__file__).resolve().parents[1] / "docs/TOOLS.md"
START = "<!-- BEGIN generated inventory -->"
END = "<!-- END generated inventory -->"


def _summary(description: str) -> str:
    return description.strip().splitlines()[0].replace("``", "`").replace("|", r"\|")


async def render_reference(markdown: str) -> str:
    intro, rest = markdown.split(START)
    _, examples = rest.split(END)
    server = create_server(capabilities=generate_capabilities())
    tools = sorted(await server.list_tools(), key=lambda t: t.name)
    named = []
    grouped = []
    count = 0
    for tool in tools:
        if tool.name.endswith("_manage"):
            op = tool.parameters["properties"]["op"]
            operations = op["enum"] if "enum" in op else [op["const"]]
            count += len(operations)
            names = ", ".join(f"`{name}`" for name in sorted(operations))
            grouped.append(f"| `{tool.name}` | {names} |")
        else:
            named.append(f"| `{tool.name}` | {_summary(tool.description)} |")

    resources = [(str(r.uri), r.description) for r in await server.list_resources()]
    resources.extend(
        (str(r.uri_template), r.description) for r in await server.list_resource_templates()
    )
    descriptions = {
        "godot://custom-tools": "List custom tools available in the project.",
        "godot://logs/recent": "Read the last 100 plugin log lines.",
        "godot://script/{path*}": "Read GDScript or C# using a path relative to `res://`.",
    }
    rows = []
    for uri, description in sorted(resources):
        summary = descriptions.get(uri) or _summary(description)
        rows.append(f"| `{uri}` | {summary} |")

    lines = [
        START,
        "",
        f"**{len(tools)} tools** ({len(named)} named, {len(grouped)} grouped) · "
        f"**{count} operations** · **{len(rows)} resources**",
        "",
        "## Named tools",
        "",
        "| Tool | Purpose |",
        "| --- | --- |",
        *named,
        "",
        "## Grouped operations",
        "",
        "| Tool | Accepted values of `op` |",
        "| --- | --- |",
        *grouped,
        "",
        "## Read-only resources",
        "",
        "Use the tool form for reads pinned to a specific `session_id`.",
        "",
        "| URI | Purpose |",
        "| --- | --- |",
        *rows,
        "",
        END,
    ]
    return intro + "\n".join(lines) + examples


async def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="fail if the inventory is stale")
    args = parser.parse_args()
    current = REFERENCE.read_text(encoding="utf-8")
    updated = await render_reference(current)
    if current != updated:
        if args.check:
            raise SystemExit("Run python -m script.generate_tool_reference")
        REFERENCE.write_text(updated, encoding="utf-8", newline="\n")


if __name__ == "__main__":
    asyncio.run(main())
