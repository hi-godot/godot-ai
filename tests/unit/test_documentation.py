"""Offline checks for the guides people and assistants follow."""

import inspect
import json
import re
from functools import lru_cache
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit

from markdown_it import MarkdownIt

from godot_ai.tools._meta_tool import MANAGE_TOOL_HANDLERS
from script.generate_tool_reference import REFERENCE, render_reference
from tests.conftest import create_test_server

ROOT = Path(__file__).resolve().parents[2]
DOCS = sorted(
    [
        *ROOT.glob("*.md"),
        *ROOT.glob("docs/**/*.md"),
        *ROOT.glob(".claude/*.md"),
        *ROOT.glob(".claude/skills/**/*.md"),
        *ROOT.glob("plugin/**/*.md"),
    ]
)
MARKDOWN = MarkdownIt("commonmark").enable("table")


class _Html(HTMLParser):
    def __init__(self):
        super().__init__()
        self.links = []
        self.examples = []
        self.anchors = set()

    def handle_starttag(self, tag, attrs):
        for name, value in attrs:
            if not value:
                continue
            if name in ("src", "href"):
                self.links.append(value)
            if name == "srcset":
                self.links.extend(s.split()[0] for s in value.split(",") if s.strip())
            if name == "id" or (tag == "a" and name == "name"):
                self.anchors.add(value)


@lru_cache
def _parse(path: Path):
    tokens = MARKDOWN.parse(path.read_text(encoding="utf-8"))
    html = _Html()
    for i, token in enumerate(tokens):
        if token.type == "heading_open":
            parts = tokens[i + 1].children
            heading = "".join(t.content for t in parts if t.type in ("text", "code_inline"))
            slug = re.sub(r"[^\w -]", "", heading.lower()).replace(" ", "-")
            anchor = slug
            count = 0
            while anchor in html.anchors:
                count += 1
                anchor = f"{slug}-{count}"
            html.anchors.add(anchor)
        if token.type == "fence" and token.info == "json":
            html.examples.append((token.map[0] + 1, token.content))
        if token.type == "html_block":
            html.feed(token.content)
        for child in token.children or []:
            if child.type in ("link_open", "image"):
                html.links.append(child.attrGet("href") or child.attrGet("src"))
            elif child.type == "html_inline":
                html.feed(child.content)
    html.close()
    return html


def _broken(source, href):
    # Check the default branch as it would look after merging. Historical
    # links pinned to commits deliberately refer to files outside this tree.
    href = re.sub(r"^https://github\.com/hi-godot/godot-ai/(?:blob|tree)/main/", "/", href)
    url = urlsplit(href)
    if url.scheme or url.netloc:
        return False
    path = unquote(url.path)
    base = ROOT if path.startswith("/") else source.parent
    target = (base / path.lstrip("/")).resolve() if path else source
    if not target.is_relative_to(ROOT) or not target.exists():
        return True
    if target.is_dir():
        target = target / "README.md"
    if url.fragment and target.suffix == ".md":
        return not target.is_file() or unquote(url.fragment) not in _parse(target).anchors
    return False


def test_documentation_links():
    broken = [
        f"{p.relative_to(ROOT)} -> {href}"
        for p in DOCS
        for href in _parse(p).links
        if _broken(p, href)
    ]
    assert not broken, "\n".join(broken)


def test_link_checker_handles_fragments_and_embeds(tmp_path):
    source = tmp_path / "source.md"
    source.write_text(
        "# A `name`!\n# A name\n\n[link](#a-name-1)\n\n"
        '<img src="file.png"><source srcset="one.png 1x, two.png 2x">\n'
        "\n```md\n[example](missing.md)\n```\n",
        encoding="utf-8",
    )
    assert _parse(source).anchors == {"a-name", "a-name-1"}
    assert _parse(source).links == ["#a-name-1", "file.png", "one.png", "two.png"]
    readme = ROOT / "docs/README.md"
    assert readme in DOCS
    assert _broken(readme, "self-update.md#known-limits-400")
    assert _broken(readme, "no-such-image.png?raw=true")
    assert not _broken(readme, "self-update.md?raw=true#known-limits")


async def test_documented_tool_inventory():
    current = REFERENCE.read_text(encoding="utf-8")
    assert await render_reference(current) == current, (
        "Refresh docs/TOOLS.md with python -m script.generate_tool_reference"
    )


def test_documented_test_suite_api():
    suite = ROOT / "plugin/addons/godot_ai/testing/test_suite.gd"
    methods = re.findall(r"^(?:static )?func ([a-z]\w*)\(", suite.read_text(encoding="utf-8"), re.M)
    guide = (ROOT / "docs/testing.md").read_text(encoding="utf-8")
    guide = guide.split("## API reference — `McpTestSuite`", 1)[1].split("\n## ", 1)[0]
    documented = re.findall(r"^\| `(\w+)\(", guide, re.M)
    assert sorted(documented) == sorted(methods)


def _accepts_example(op, params):
    # A JSON example may omit the tool name. At least one registered handler
    # must accept this complete argument shape, including all required fields.
    for operations in MANAGE_TOOL_HANDLERS.values():
        if op in operations:
            try:
                inspect.signature(operations[op]).bind(None, **params)
            except TypeError:
                continue
            return True
    return False


async def test_grouped_examples_match_public_operations():
    groups = {}
    for tool in await create_test_server().list_tools():
        if tool.name.endswith("_manage"):
            op = tool.parameters["properties"]["op"]
            groups[tool.name] = op["enum"] if "enum" in op else [op["const"]]

    pattern = re.compile(r"""\b(\w+_manage)\s*\(\s*op\s*=\s*["'](\w+)["']""")
    for path in DOCS:
        if path.name == "CHANGELOG.md":
            continue
        for name, op in pattern.findall(path.read_text(encoding="utf-8")):
            assert op in groups.get(name, ()), f"{path}: unknown operation {name}.{op}"

        for line, source in _parse(path).examples:
            try:
                example = json.loads(source)
            except json.JSONDecodeError as error:
                raise AssertionError(f"{path}:{line}: {error}") from error
            if isinstance(example, dict) and {"op", "params"} <= example.keys():
                assert _accepts_example(example["op"], example["params"]), (
                    f"{path}:{line}: no handler accepts this example"
                )
