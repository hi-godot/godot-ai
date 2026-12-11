@tool
class_name McpYamlStrategy
extends RefCounted

## Minimal YAML upsert for Hermes Agent MCP config.
##
## Hermes reads MCP servers from ~/.hermes/config.yaml under the
## `mcp_servers` key (snake_case, YAML). HTTP entries are transport-inferred:
## just `url` (plus optional `headers`), no `type` field. See issue #640.
##
## No general YAML parser — Godot has none in stdlib. Instead every write is a
## line splice (#1258): the scanner finds the top-level `mcp_servers` block and
## the line span of each server entry in it by indentation alone (a line
## indented deeper than a key belongs to that key), and only the span of OUR
## entry is replaced. Every other line of the file — other servers' entries,
## comments, other top-level keys — is kept byte-for-byte, whatever YAML it
## holds. Hermes saves this file through ruamel.yaml, which re-wraps long flow
## lists and quoted strings across lines; the old block re-serializer turned
## those continuation lines into bogus keys and corrupted the whole file.
##
## Inside our own entry, the keys this strategy owns (`command`/`args`, or
## `url` in URL mode) are parsed fully, including a wrapped flow list; every
## other key keeps its original lines. If our own entry cannot be parsed
## safely, Configure refuses without writing and status reports ERROR. A
## file outside the supported YAML subset (`_subset_error`) is refused the
## same way, by Remove too.

const INDENT := "  "  # YAML forbids tab indentation; match the 2-space style of ~/.hermes/config.yaml
const SERVERS_KEY := "mcp_servers"
## Files larger than this are refused before decoding (matches TOML repair).
const MAX_FILE_BYTES := 1 << 20


## The original lines of a key in our own entry that this strategy does not
## own. Kept verbatim on rewrite rather than re-serialized, so any YAML the
## line parser does not understand (block lists, nested maps, inline
## comments, block scalars) survives untouched.
class RawLines extends RefCounted:
	var lines: PackedStringArray

	func _init(source: PackedStringArray = PackedStringArray()) -> void:
		lines = source


static func configure(
	client: McpClient,
	server_name: String,
	server_url: String,
	launch: Dictionary = {},
) -> Dictionary:
	var resolution := client.resolved_config_path_details()
	var path := str(resolution.get("path", ""))
	var path_error := str(resolution.get("error", ""))
	if path_error.is_empty() and not path.is_empty():
		path_error = McpClient.unshared_flatpak_config_error(client.display_name, path)
	if not path_error.is_empty():
		return {"status": "error", "message": path_error}
	if path.is_empty():
		return {"status": "error", "message": "Could not resolve config path for %s on this OS" % client.display_name}
	## Set only while no candidate file exists, so this never blocks an update.
	var create_error := str(resolution.get("create_error", ""))
	if not create_error.is_empty():
		return {"status": "error", "message": create_error}
	## Fail closed before touching the file — same contract as JSON/TOML.
	var launch_error := command_launch_error(client, launch)
	if not launch_error.is_empty():
		return {"status": "error", "message": launch_error}

	var seed_path := str(resolution.get("seed_path", ""))
	var read_path := seed_path if not FileAccess.file_exists(path) and not seed_path.is_empty() else path
	var read := _read(read_path)
	if not read["ok"]:
		return {"status": "error", "message": "Refusing to overwrite %s: %s. Fix or move the file, then re-run Configure." % [read_path, read["error"]]}

	var doc := _scan_document(String(read["data"]))
	if doc.has("error"):
		return {"status": "error", "message": "Refusing to overwrite %s: %s. Fix the file, then re-run Configure." % [read_path, doc["error"]]}
	var target := _own_entry(doc, server_name, _owned_keys(client))
	if target.has("error"):
		return {
			"status": "error",
			"message": "Refusing to overwrite %s: cannot safely parse its %s entry (%s). Fix or remove that entry, then re-run Configure."
			% [read_path, server_name, target["error"]],
		}

	# Preserve existing entry's user-mutable keys; force the transport keys.
	var existing: Variant = target["data"] if bool(target["found"]) else null
	var new_entry := build_entry(client, server_url, existing, launch)
	var out := String(read["bom"]) + _splice_entry(doc, server_name, target, new_entry)
	if not McpAtomicWrite.write(path, out):
		return {"status": "error", "message": "Cannot write to %s" % path}
	return {"status": "ok", "message": McpClient.configured_message(client, server_url)}


static func check_status(
	client: McpClient, server_name: String, server_url: String, launch: Dictionary = {}
) -> McpClient.Status:
	return check_status_details(client, server_name, server_url, launch)["status"]


## Same contract as the JSON/TOML strategies (#711): {status, error_msg}.
## An existing-but-unreadable config is ERROR with the diagnostic — not
## NOT_CONFIGURED — so the dock row can tell "no config" from "config the
## editor can't read" instead of offering a Configure that would fail.
static func check_status_details(
	client: McpClient, server_name: String, server_url: String, launch: Dictionary = {}
) -> Dictionary:
	var resolution := client.resolved_config_path_details()
	var path := str(resolution.get("path", ""))
	var path_error := str(resolution.get("error", ""))
	if not path_error.is_empty():
		return {"status": McpClient.Status.ERROR, "error_msg": path_error}
	if path.is_empty() or not FileAccess.file_exists(path):
		return {"status": McpClient.Status.NOT_CONFIGURED, "error_msg": ""}
	var read := _read(path)
	if not read["ok"]:
		return {
			"status": McpClient.Status.ERROR,
			"error_msg": "Cannot read %s: %s" % [path, read["error"]],
		}
	var doc := _scan_document(String(read["data"]))
	if doc.has("error"):
		return {"status": McpClient.Status.ERROR, "error_msg": "Cannot parse %s: %s" % [path, doc["error"]]}
	## An entry Configure would refuse to rewrite is ERROR, not drift: offering
	## Reconfigure for it would only fail, and the post-update migration
	## defers an ERROR client instead of rewriting it.
	var target := _own_entry(doc, server_name, _owned_keys(client))
	if target.has("error"):
		return {
			"status": McpClient.Status.ERROR,
			"error_msg": "Cannot safely parse the %s entry in %s: %s" % [server_name, path, target["error"]],
		}
	if not bool(target["found"]):
		return {"status": McpClient.Status.NOT_CONFIGURED, "error_msg": ""}
	## An entry exists but no verified launcher does — mirror JSON/TOML: this
	## is an environment ERROR, not entry drift.
	var launch_error := command_launch_error(client, launch)
	if not launch_error.is_empty():
		return {"status": McpClient.Status.ERROR, "error_msg": launch_error}
	var entry: Dictionary = target["data"]
	## Only an entry in exactly the form Configure writes is CONFIGURED. One
	## that another writer reformatted (Hermes' ruamel.yaml wrapping `args`
	## across lines, say) reads as drift even when its values match, so the
	## automatic paths — which rewrite only a CONFIGURED-under-the-old-launch
	## entry — never rewrite a file in a shape they did not produce.
	var round_trips := _entry_round_trips(doc, target)
	if round_trips and verify_entry(client, entry, server_url, launch):
		return McpClient.configured_details(_env_overrides(client, entry))
	var launch_values := McpClient.entry_launch_values(_parsed_values(entry))
	return {
		"status": McpClient.Status.CONFIGURED_MISMATCH,
		"error_msg": "",
		## Same rule for the owned-mismatch migration: a reformatted entry is
		## never claimed as ours there; the dock's Configure normalizes it.
		"owned": round_trips and McpClient.launch_values_mention_godot_ai(launch_values),
		"launch_values": launch_values,
	}


## #1321: launch-affecting names in our command entry's `env`, which this
## strategy keeps as RawLines: a block mapping (one `NAME: value` line per
## variable) or a flow map (`env: {NAME: value}`). Any other form reports the
## env itself as unreadable rather than as setting nothing.
static func _env_overrides(client: McpClient, entry: Dictionary) -> PackedStringArray:
	if client.command_shape == McpClient.CommandShape.NONE or not (entry.get("env") is RawLines):
		return PackedStringArray()
	var unreadable := PackedStringArray([McpClient.UNREADABLE_ENV_OVERRIDE])
	var lines: PackedStringArray = (entry["env"] as RawLines).lines
	if lines.is_empty():
		return PackedStringArray()
	var head := _split_key(lines[0].trim_suffix("\r"))
	if head.is_empty():
		return unreadable
	var rest := String(head["rest"]).strip_edges()
	if rest.is_empty() or rest.begins_with("#"):
		var names := PackedStringArray()
		var child_indent := -1
		for i in range(1, lines.size()):
			var line := lines[i].trim_suffix("\r")
			if _is_blank_or_comment(line):
				continue
			var indent := _indent_of(line)
			if child_indent < 0:
				child_indent = indent
			## Deeper lines continue a wrapped value; they name nothing.
			if indent != child_indent:
				continue
			var kv := _split_key(line)
			if kv.is_empty():
				return unreadable
			names.append(String(kv["key"]))
		return McpClient.launch_env_overrides(names)
	if rest == "null" or rest == "~":
		return PackedStringArray()
	var pieces := PackedStringArray([rest])
	for i in range(1, lines.size()):
		var piece := lines[i].strip_edges()
		if not piece.is_empty():
			pieces.append(piece)
	## Joining a wrapped flow map would splice a comment into the next key, so
	## any unquoted comment in a multi-line map makes the env unreadable. The
	## scan carries quote state across lines, so a quoted value that wraps
	## onto the next line is still read as quoted.
	if pieces.size() > 1 and _has_unquoted_comment("\n".join(pieces)):
		return unreadable
	var text := " ".join(pieces)
	## A trailing `# comment` after the closing brace is not part of the map.
	var close := text.rfind("}")
	if close >= 0 and text.substr(close + 1).strip_edges().begins_with("#"):
		text = text.substr(0, close + 1)
	var flow := McpClient.flow_mapping_keys(text, ":")
	if not bool(flow.get("ok", false)):
		return unreadable
	return McpClient.launch_env_overrides(flow["keys"])


## Whether `text` holds a YAML comment: a `#` outside quotes at the start or
## after whitespace (including a line break). Quote state runs across the
## whole text, so pass a wrapped flow map's lines joined with "\n".
static func _has_unquoted_comment(line: String) -> bool:
	var quote := ""
	var i := 0
	while i < line.length():
		var c := line[i]
		if not quote.is_empty():
			if quote == "\"" and c == "\\":
				i += 2
				continue
			if c == quote:
				quote = ""
		elif c == "\"" or c == "'":
			quote = c
		elif c == "#" and (i == 0 or line[i - 1] == " " or line[i - 1] == "\t" or line[i - 1] == "\n"):
			return true
		i += 1
	return false


static func remove(client: McpClient, server_name: String) -> Dictionary:
	var resolution := client.resolved_config_path_details()
	var path := str(resolution.get("path", ""))
	var path_error := str(resolution.get("error", ""))
	if path_error.is_empty() and not path.is_empty():
		path_error = McpClient.unshared_flatpak_config_error(client.display_name, path)
	if not path_error.is_empty():
		return {"status": "error", "message": path_error}
	if path.is_empty() or not FileAccess.file_exists(path):
		return {"status": "ok", "message": "Not configured"}
	var read := _read(path)
	if not read["ok"]:
		return {"status": "error", "message": "Refusing to rewrite %s: %s." % [path, read["error"]]}
	var doc := _scan_document(String(read["data"]))
	if doc.has("error"):
		return {"status": "error", "message": "Refusing to rewrite %s: %s." % [path, doc["error"]]}
	var span_error := _span_error(doc, server_name)
	if not span_error.is_empty():
		return {"status": "error", "message": "Refusing to rewrite %s: %s." % [path, span_error]}
	var entries: Dictionary = doc["entries"]
	if not entries.has(server_name):
		return {"status": "ok", "message": "%s configuration removed" % client.display_name}
	## Removal drops only our entry's line span, so it needs no parse of the
	## entry's values: it stays available for an entry Configure refuses.
	var span: Dictionary = entries[server_name]
	var lines: PackedStringArray = doc["lines"]
	var kept := lines.slice(0, int(span["start"]))
	kept.append_array(lines.slice(int(span["end"])))
	## An entry ending the file without a final newline: joining would drop
	## the terminator of the line before it (which may end a block scalar's
	## value). Keep it — only the entry's own bytes are removed.
	if int(span["end"]) >= lines.size() and not kept.is_empty():
		kept.append("")
	var out := String(read["bom"]) + "\n".join(kept)
	if not McpAtomicWrite.write(path, out):
		return {"status": "error", "message": "Cannot write to %s" % path}
	return {"status": "ok", "message": "%s configuration removed" % client.display_name}


## Build the entry dict written under mcp_servers[server_name].
##
## URL mode (`CommandShape.NONE`): Hermes HTTP entries are transport-inferred
## — { url: <url> } plus whatever user-mutable keys (headers, enabled, tools,
## ...) the existing entry carries. Stdio-bridge keys are the one exception
## (see _STDIO_BRIDGE_KEYS). No `type` field.
##
## Command mode (`CommandShape.FLAT`, #838): flat `command` + `args` keys,
## transport inferred the same way — which is exactly why the descriptor's
## `command_legacy_keys` (url, headers) must be scrubbed: a Hermes entry with
## both a url and a command picks the wrong transport. User keys survive.
static func build_entry(
	client: McpClient,
	server_url: String,
	existing: Variant = null,
	launch: Dictionary = {},
) -> Dictionary:
	if client.command_shape == McpClient.CommandShape.FLAT:
		var command_entry: Dictionary = (existing as Dictionary).duplicate(true) if existing is Dictionary else {}
		command_entry["command"] = str(launch.get("command", ""))
		command_entry["args"] = _array_copy(launch.get("args", []))
		if not client.command_transport_key.is_empty():
			command_entry[client.command_transport_key] = client.command_transport_value
		for key in client.command_initial_fields:
			if not command_entry.has(key):
				command_entry[key] = client.command_initial_fields[key]
		for key in client.command_legacy_keys:
			command_entry.erase(String(key))
		return command_entry
	if client.command_shape != McpClient.CommandShape.NONE:
		## Every production caller checks command_launch_error first. Keep this
		## builder defensive too so a future unsupported shape cannot silently
		## degrade into a flat YAML entry.
		return {}
	var entry: Dictionary = {}
	if existing is Dictionary:
		## User-mutable keys (headers, enabled, tools, ...) survive a
		## reconfigure — the same preservation contract the JSON strategy's
		## entry_initial_fields split implements. Only the stdio-bridge keys
		## are scrubbed (see _STDIO_BRIDGE_KEYS), then the url is repointed.
		entry = (existing as Dictionary).duplicate(true)
		for stale_key in _STDIO_BRIDGE_KEYS:
			entry.erase(stale_key)
	entry[client.entry_url_field] = server_url
	return entry


## Keys a prior stdio-bridge entry (e.g. `command: uvx mcp-proxy`) may carry.
## These must NOT survive a URL reconfigure: a Hermes entry with both a url
## and a command picks the wrong transport.
const _STDIO_BRIDGE_KEYS := ["command", "args", "env"]


## Empty string when this client's launch requirements are satisfied.
## Mirrors `McpJsonStrategy.command_launch_error`; YAML supports FLAT only.
static func command_launch_error(client: McpClient, launch: Dictionary) -> String:
	if client.command_shape == McpClient.CommandShape.NONE:
		return ""
	if client.command_shape != McpClient.CommandShape.FLAT:
		return "%s uses a command shape not supported by YAML yet" % client.display_name
	if not bool(launch.get("ok", false)):
		return str(launch.get("error", "No compatible attach launcher was found."))
	return ""


## Verify a stored entry matches.
##
## URL mode: Hermes entries have no transport type pin, so verification is:
## url matches. Extra keys (headers, enabled, tools) are user-mutable and
## intentionally NOT checked (mirrors json entry_initial_fields).
##
## Command mode: every launch-affecting value must match exactly (the launcher
## command follows `McpClient.commands_equal`) and legacy URL-transport keys
## must be gone — their presence is migration drift.
static func verify_entry(
	client: McpClient,
	entry: Dictionary,
	server_url: String,
	launch: Dictionary = {},
) -> bool:
	if client.command_shape != McpClient.CommandShape.NONE:
		if client.command_shape != McpClient.CommandShape.FLAT or not bool(launch.get("ok", false)):
			return false
		for key in client.command_legacy_keys:
			if entry.has(String(key)):
				return false
		if not McpClient.commands_equal(entry.get("command"), launch.get("command")):
			return false
		if not _arrays_equal(entry.get("args", null), launch.get("args", null)):
			return false
		if not client.command_transport_key.is_empty():
			if entry.get(client.command_transport_key, null) != client.command_transport_value:
				return false
		return true
	return entry.get(client.entry_url_field, "") == server_url


static func _array_copy(value: Variant) -> Array:
	if value is Array:
		return (value as Array).duplicate(true)
	if value is PackedStringArray:
		return McpClient._array_from_packed(value)
	return []


static func _arrays_equal(left: Variant, right: Variant) -> bool:
	if not (left is Array or left is PackedStringArray):
		return false
	if not (right is Array or right is PackedStringArray):
		return false
	var left_array := _array_copy(left)
	var right_array := _array_copy(right)
	if left_array.size() != right_array.size():
		return false
	for i in range(left_array.size()):
		if left_array[i] != right_array[i]:
			return false
	return true


# --- mcp_servers block scan (line spans only, nothing re-serialized) ------

## Locate the top-level `mcp_servers` block and the line span of each server
## entry in it, without parsing any entry's values. Returns:
##   lines        — the raw lines (split on "\n"; a CRLF file keeps its "\r")
##   norm         — the same lines without a trailing "\r", for parsing
##   crlf         — true when the file's lines end in "\r\n"
##   header_idx   — the `mcp_servers:` line, -1 when the file has none
##   header_inline_empty — true for `mcp_servers: {}`, `null` or `~`
##   header_token — that empty-value token, when header_inline_empty
##   entry_indent — indent of the server entries, -1 when there are none
##   insert_idx   — where a new entry goes: after the block's last content
##                  line and the blank lines following it (or right after
##                  the header when empty)
##   entries      — name -> {"start", "end"} (end exclusive, stopping right
##                  after the entry's last content line)
##   duplicates   — names listed more than once
##   propertied   — names whose key carries a tag
## plus "error" when the file is outside the supported subset
## (`_subset_error`) or the block cannot be edited safely (a tagged or inline
## mcp_servers, ...). Every caller — Configure, Remove and status — goes
## through here, so all three refuse the same files. An entry's
## span is every following line indented deeper than its header (and a
## compact `- item` list at the header's own indent), so a value wrapped
## across lines or a block scalar always stays inside its entry.
static func _scan_document(text: String) -> Dictionary:
	## allow_empty must stay true: the lines are spliced back verbatim, so
	## dropping empty splits would strip the user's blank lines.
	var lines := text.split("\n")
	var norm := PackedStringArray()
	for raw: String in lines:
		norm.append(raw.trim_suffix("\r"))
	var doc := {
		"lines": lines,
		"norm": norm,
		"crlf": lines.size() > 1 and lines[0].ends_with("\r"),
		"header_idx": -1,
		"header_inline_empty": false,
		"entry_indent": -1,
		"insert_idx": -1,
		"entries": {},
		"duplicates": {},
		"propertied": {},
	}
	var subset_error := _subset_error(text)
	if not subset_error.is_empty():
		doc["error"] = subset_error
		return doc
	var header_idx := -1
	for i in range(norm.size()):
		if _indent_of(norm[i]) != 0 or _is_blank_or_comment(norm[i]):
			continue
		var kv := _split_key(norm[i])
		if kv.is_empty() or String(kv["key"]) != SERVERS_KEY:
			continue
		if bool(kv["props"]):
			doc["error"] = "the mcp_servers key on line %d carries a tag or anchor" % (i + 1)
			return doc
		if header_idx >= 0:
			doc["error"] = "it has more than one top-level mcp_servers key"
			return doc
		header_idx = i
	if header_idx < 0:
		return doc
	doc["header_idx"] = header_idx
	doc["insert_idx"] = header_idx + 1

	var header_value := String(_split_key(norm[header_idx])["rest"]).strip_edges()
	var comment_at := header_value.find(" #")
	if header_value.begins_with("#"):
		header_value = ""
	elif comment_at >= 0:
		header_value = header_value.substr(0, comment_at).strip_edges()
	if header_value in ["{}", "null", "Null", "NULL", "~"]:
		doc["header_inline_empty"] = true
		doc["header_token"] = header_value
		return doc
	if not header_value.is_empty():
		doc["error"] = "mcp_servers is written inline on line %d; only a block mapping can be edited safely" % (header_idx + 1)
		return doc

	# Empty block guard: the first content line after the header must sit
	# deeper than it to be an entry. At column 0 it is the next top-level key —
	# treating it as an entry would nest the user's key under mcp_servers.
	var probe := header_idx + 1
	while probe < norm.size() and _is_blank_or_comment(norm[probe]):
		probe += 1
	if probe >= norm.size():
		return doc
	if _indent_of(norm[probe]) == 0:
		## `- item` at column 0 is a compact list under mcp_servers, not the
		## next top-level key: an entry inserted above it would break the file.
		var first := norm[probe].strip_edges()
		if first == "-" or first.begins_with("- "):
			doc["error"] = "mcp_servers is a list on line %d, not a mapping of servers" % (probe + 1)
		return doc
	var entry_indent := _indent_of(norm[probe])
	doc["entry_indent"] = entry_indent
	var entries: Dictionary = doc["entries"]
	var duplicates: Dictionary = doc["duplicates"]
	var propertied: Dictionary = doc["propertied"]
	var i := probe
	while i < norm.size():
		## Comment-only lines between entries carry no structure; they stay
		## where they are because nothing outside our own entry is rewritten.
		if _is_blank_or_comment(norm[i]):
			i += 1
			continue
		var indent := _indent_of(norm[i])
		if indent < entry_indent:
			break
		var kv := _split_key(norm[i])
		if indent > entry_indent or kv.is_empty():
			doc["error"] = "line %d in mcp_servers is not a `name:` server entry" % (i + 1)
			return doc
		var end := _node_end(norm, i, entry_indent)
		var name := String(kv["key"])
		if bool(kv["props"]):
			propertied[name] = true
		if entries.has(name):
			duplicates[name] = true
		else:
			entries[name] = {"start": i, "end": end}
		doc["insert_idx"] = end
		i = end
	## A new entry goes after the blank lines that follow the last entry (but
	## before any comment): those blank lines can be the tail of a keep-
	## chomping block scalar (`|+`), whose value an entry above them would cut
	## short. The file's final empty segment (its trailing newline) stays last.
	var insert_idx := int(doc["insert_idx"])
	while insert_idx < norm.size() - 1 and norm[insert_idx].strip_edges().is_empty():
		insert_idx += 1
	doc["insert_idx"] = insert_idx
	return doc


## The supported subset gate (PR #1314 review). Rather than model more YAML,
## the strategy edits only files in the shape ruamel.yaml writes for Hermes,
## and refuses everything else file-wide — Configure, Remove and status alike
## — with a "configure manually" error. Supported: one document (an optional
## single leading `---`) whose top level is a block mapping of `key:` lines;
## LF or CRLF line endings; space indentation; plain, quoted, flow and block
## values, including `|`/`>` block scalars with clip or strip chomping.
## Refused: bare CR line endings and raw NEL/LS/PS characters (line breaks to
## some YAML readers), tab indentation or a tab after a `-` list
## indicator, `%` directives, a second `---` or any `...`, a root that is not
## a block mapping, explicit `? ` keys, anchors and aliases anywhere, and
## keep-chomping block scalars (`|+`), whose trailing blank lines a splice
## next to them would change. The checks are line based and conservative: a
## false positive only refuses.
static func _subset_error(text: String) -> String:
	var reason := _subset_violation(text)
	if reason.is_empty():
		return ""
	return "%s, which is outside the YAML subset Godot AI edits automatically; configure the client manually" % reason


## 1-based line number of character index `at`. (`String.count` treats a
## `to` of 0 as "to the end", so index 0 needs its own branch.)
static func _line_number_at(text: String, at: int) -> int:
	if at <= 0:
		return 1
	return text.count("\n", 0, at) + 1


static func _subset_violation(text: String) -> String:
	var cr := text.find("\r")
	while cr >= 0:
		if cr + 1 >= text.length() or text[cr + 1] != "\n":
			return "line %d ends in a bare CR line break" % _line_number_at(text, cr)
		cr = text.find("\r", cr + 1)
	## NEL, LS and PS are line breaks to some YAML readers and not to this
	## line splitter; they never appear in a file Hermes writes.
	for code: int in [0x85, 0x2028, 0x2029]:
		var at := text.find(String.chr(code))
		if at >= 0:
			return "line %d holds a U+%04X line separator" % [_line_number_at(text, at), code]
	var lines := text.split("\n")
	var starts := 0
	var seen_content := false
	for i in range(lines.size()):
		var line := lines[i].trim_suffix("\r")
		var body := line.strip_edges(true, false)
		if body.strip_edges().is_empty():
			continue
		var lead := line.substr(0, line.length() - body.length())
		if lead.contains("\t"):
			return "line %d is indented with a tab" % (i + 1)
		if body.begins_with("#"):
			continue
		if lead.is_empty():
			if line.begins_with("%"):
				return "line %d is a YAML directive" % (i + 1)
			if line == "..." or line.begins_with("... ") or line.begins_with("...\t"):
				return "line %d is a YAML document end marker (`...`)" % (i + 1)
			if line == "---" or line.begins_with("--- ") or line.begins_with("---\t"):
				starts += 1
				if starts > 1 or seen_content:
					return "line %d starts a second YAML document" % (i + 1)
				if not _is_blank_or_comment(line.substr(3)):
					return "line %d has content after its `---` marker" % (i + 1)
				continue
		if not seen_content:
			seen_content = true
			if not lead.is_empty() or _split_key(line).is_empty():
				return "line %d does not start a block mapping of `key:` lines" % (i + 1)
		if body == "?" or body.begins_with("? ") or body.begins_with("?\t"):
			return "line %d uses an explicit `?` key" % (i + 1)
		if body.begins_with("-\t") or body.contains(" -\t"):
			return "line %d has a tab after a `-` list indicator" % (i + 1)
		if _line_has_anchor_or_alias(body):
			return "line %d uses a YAML anchor or alias (`&name` / `*name`)" % (i + 1)
		if _line_opens_keep_scalar(body):
			return "line %d opens a keep-chomping block scalar (`|+`)" % (i + 1)
	return ""


## True when `body` (a line without its indentation) has an `&` or `*` that
## starts a token — at the start, or after whitespace, `:`, `,`, `[` or `{`
## — outside quoted scalars and comments. Quoted literal `&`/`*` pass; `&&`
## and a `*` before whitespace (shell or arithmetic text) pass too.
static func _line_has_anchor_or_alias(body: String) -> bool:
	var quote := ""
	var i := 0
	while i < body.length():
		var c := body[i]
		if not quote.is_empty():
			if quote == "\"" and c == "\\":
				i += 2
				continue
			if c == quote:
				if quote == "'" and i + 1 < body.length() and body[i + 1] == "'":
					i += 2
					continue
				quote = ""
			i += 1
			continue
		var at_token := i == 0 or body[i - 1] in [" ", "\t", ":", ",", "[", "{"]
		if c == "#" and i > 0 and (body[i - 1] == " " or body[i - 1] == "\t"):
			return false
		if at_token and (c == "\"" or c == "'"):
			quote = c
		elif at_token and (c == "&" or c == "*") and i + 1 < body.length():
			var after := body[i + 1]
			if not (after in [" ", "\t", ",", "]", "}"]) and not (c == "&" and after == "&"):
				return true
		i += 1
	return false


## True when any white-space-separated token on `line` looks like a block
## scalar header with keep chomping (`|+`, `>+`, `|2+`, `>+1`, ...).
## Deliberately over-eager: it does not try to tell a header from the same
## characters inside a quoted key, a plain value or a comment, because a
## false positive only makes the subset gate refuse the file.
static func _line_opens_keep_scalar(line: String) -> bool:
	for token: String in line.replace("\t", " ").split(" ", false):
		if _is_keep_chomp_header(token):
			return true
	return false


static func _is_keep_chomp_header(token: String) -> bool:
	if token.length() < 2 or token.length() > 4 or not (token.begins_with("|") or token.begins_with(">")):
		return false
	if not token.contains("+"):
		return false
	for k in range(1, token.length()):
		if not (token[k] == "+" or token[k] == "-" or token[k].is_valid_int()):
			return false
	return true


## Index just past the last content line that belongs to the node whose key
## sits on `lines[start]` at `indent`: every following line indented deeper,
## plus — when `dash_siblings` — `- item` lines at the same indent (YAML's
## compact block list under a key). Comment lines indented deeper count as
## content (inside a block scalar they are content); blank lines and shallower
## comments count only when more content follows. Trailing blank and comment
## lines therefore stay outside the span, so a splice never eats them.
static func _node_end(lines: PackedStringArray, start: int, indent: int, dash_siblings: bool = true) -> int:
	var last := start
	var j := start + 1
	while j < lines.size():
		var line := lines[j]
		var stripped := line.strip_edges()
		if stripped.is_empty():
			j += 1
			continue
		var line_indent := _indent_of(line)
		if stripped.begins_with("#"):
			if line_indent > indent:
				last = j
			j += 1
			continue
		var is_dash := stripped == "-" or stripped.begins_with("- ")
		if line_indent > indent or (dash_siblings and line_indent == indent and is_dash):
			last = j
			j += 1
			continue
		break
	return last + 1


## Split a block-mapping line into {"key", "rest", "props"} — the key
## unquoted, `rest` everything after its `:` (a suffix of `line`, trailing
## whitespace included: it can be an escaped space before a line fold), and
## `props` true when a tag, anchor or alias (`!!str url:`, `&a command:`)
## preceded the key — `key` is then the name after it, which callers that
## must know a key's identity refuse rather than guess. Returns {} for
## anything that is not an implicit `key:` line (list items, complex keys,
## flow collections, comments). The colon must be followed by whitespace or
## end the line, so a Windows path or URL inside a wrapped value never reads
## as a key.
static func _split_key(line: String) -> Dictionary:
	var stripped := line.strip_edges()
	if stripped.is_empty() or stripped.begins_with("#") or stripped == "-" or stripped.begins_with("- "):
		return {}
	if stripped == "?" or stripped.begins_with("? "):
		return {}
	var s := line.strip_edges(true, false)
	var props := false
	while s.begins_with("!") or s.begins_with("&") or s.begins_with("*"):
		props = true
		var cut := s.find(" ")
		var tab := s.find("\t")
		if tab >= 0 and (cut < 0 or tab < cut):
			cut = tab
		if cut < 0:
			return {}
		s = s.substr(cut).strip_edges(true, false)
	if s.begins_with("[") or s.begins_with("{"):
		return {}
	var key := ""
	var colon := -1
	if s.begins_with("\"") or s.begins_with("'"):
		var close := _quoted_end(s)
		if close < 0:
			return {}
		var quoted := s.substr(0, close + 1)
		if s.begins_with("\""):
			var parsed := _parse_dq(quoted, 0)
			if parsed.has("error"):
				return {}
			key = String(parsed["value"])
		else:
			key = quoted.substr(1, quoted.length() - 2).replace("''", "'")
		colon = close + 1
		while colon < s.length() and (s[colon] == " " or s[colon] == "\t"):
			colon += 1
		if colon >= s.length() or s[colon] != ":":
			return {}
	else:
		colon = _plain_key_colon(s)
		if colon < 0:
			return {}
		key = s.substr(0, colon).strip_edges()
	if colon + 1 < s.length() and s[colon + 1] != " " and s[colon + 1] != "\t":
		return {}
	return {"key": key, "rest": s.substr(colon + 1), "props": props}


## Index of the quote closing the quoted scalar that opens `s`, or -1 when it
## does not close on this line.
static func _quoted_end(s: String) -> int:
	var quote := s[0]
	var i := 1
	while i < s.length():
		var c := s[i]
		if quote == "\"" and c == "\\":
			i += 2
			continue
		if c == quote:
			if quote == "'" and i + 1 < s.length() and s[i + 1] == "'":
				i += 2
				continue
			return i
		i += 1
	return -1


## Index of the `:` ending a plain key — the first colon followed by
## whitespace or the end of the line — or -1 (also when a comment starts
## first).
static func _plain_key_colon(s: String) -> int:
	for i in range(s.length()):
		var c := s[i]
		if c == "#" and i > 0 and (s[i - 1] == " " or s[i - 1] == "\t"):
			return -1
		if c == ":" and (i + 1 == s.length() or s[i + 1] == " " or s[i + 1] == "\t"):
			return i
	return -1


# --- Our own entry: parse, render, splice ------------------------------------

## The keys this strategy parses inside our own entry and rewrites. Every
## other key is user-owned and kept as RawLines.
static func _owned_keys(client: McpClient) -> PackedStringArray:
	var keys := PackedStringArray()
	if client.command_shape == McpClient.CommandShape.NONE:
		if not client.entry_url_field.is_empty():
			keys.append(client.entry_url_field)
		return keys
	keys.append("command")
	keys.append("args")
	if not client.command_transport_key.is_empty():
		keys.append(client.command_transport_key)
	return keys


## Non-empty when our entry's span cannot be rewritten or removed safely,
## whatever its values: it is listed twice or its key carries a tag.
## (Anchors and aliases are refused file-wide by `_subset_error`.)
static func _span_error(doc: Dictionary, server_name: String) -> String:
	var duplicates: Dictionary = doc["duplicates"]
	if duplicates.has(server_name):
		return "mcp_servers lists %s more than once" % server_name
	var propertied: Dictionary = doc["propertied"]
	if propertied.has(server_name):
		return "the %s entry's key carries a tag" % server_name
	return ""


## Find and parse our entry. Returns {"found": false} when absent, the
## `_parse_own_entry` result plus {"found": true, "start", "end"} when
## present, or {"error"} when `_span_error` objects or it cannot be parsed
## safely.
static func _own_entry(doc: Dictionary, server_name: String, owned_keys: PackedStringArray) -> Dictionary:
	var span_error := _span_error(doc, server_name)
	if not span_error.is_empty():
		return {"error": span_error}
	var entries: Dictionary = doc["entries"]
	if not entries.has(server_name):
		return {"found": false}
	var span: Dictionary = entries[server_name]
	var start := int(span["start"])
	var end := int(span["end"])
	var parsed := _parse_own_entry(doc["norm"], doc["lines"], start, end, owned_keys)
	if parsed.has("error"):
		return parsed
	parsed["found"] = true
	parsed["start"] = start
	parsed["end"] = end
	return parsed


## Parse our entry (lines [start, end)) into what a rewrite needs:
##   header     — the `name:` line, kept verbatim
##   key_indent — the indent of the entry's keys (header + 2 when it has none)
##   data       — key -> parsed value for `owned_keys`, RawLines otherwise
##   leading    — key -> blank/comment lines directly above that key
##   trailing   — blank/comment lines after the last key inside the span
## or {"error"} for anything that cannot be split into keys or whose owned
## values cannot be parsed. Parsing reads `norm`; everything kept verbatim
## (header, RawLines, leading/trailing lines) comes from `raw`, so a retained
## line keeps its own line ending. Errors name lines and keys, never values:
## an entry may carry credentials.
static func _parse_own_entry(
	norm: PackedStringArray, raw: PackedStringArray, start: int, end: int, owned_keys: PackedStringArray
) -> Dictionary:
	var entry_indent := _indent_of(norm[start])
	var header_kv := _split_key(norm[start])
	if header_kv.is_empty() or not _is_blank_or_comment(String(header_kv["rest"])):
		return {"error": _line_error(start, "the entry is not a block mapping (inline values, anchors and tags are not supported)")}
	var data: Dictionary = {}
	var leading: Dictionary = {}
	var pending := PackedStringArray()
	var key_indent := -1
	var i := start + 1
	while i < end:
		var line := norm[i]
		if _is_blank_or_comment(line):
			pending.append(raw[i])
			i += 1
			continue
		var indent := _indent_of(line)
		if key_indent < 0:
			key_indent = indent
		if indent != key_indent or indent <= entry_indent:
			return {"error": _line_error(i, "it is not indented like the entry's other keys")}
		var kv := _split_key(line)
		if kv.is_empty():
			return {"error": _line_error(i, "expected a `key: value` line")}
		if bool(kv["props"]):
			return {"error": _line_error(i, "tagged, anchored or aliased keys are not supported")}
		var key := String(kv["key"])
		if key == "<<":
			return {"error": _line_error(i, "merge keys are not supported")}
		if data.has(key):
			return {"error": _line_error(i, "key `%s` appears twice" % key)}
		var key_end := mini(_node_end(norm, i, key_indent), end)
		if not pending.is_empty():
			leading[key] = pending
			pending = PackedStringArray()
		if owned_keys.has(key):
			var parsed := _parse_value(norm, i, key_end, String(kv["rest"]))
			if parsed.has("error"):
				return {"error": _line_error(i, "key `%s`: %s" % [key, parsed["error"]])}
			data[key] = parsed["value"]
		else:
			data[key] = RawLines.new(raw.slice(i, key_end))
		i = key_end
	return {
		"header": raw[start],
		"key_indent": key_indent if key_indent >= 0 else entry_indent + INDENT.length(),
		"data": data,
		"leading": leading,
		"trailing": pending,
	}


static func _line_error(idx: int, message: String) -> String:
	return "line %d: %s" % [idx + 1, message]


## The line-ending suffix for lines this strategy generates: "\r" for a CRLF
## file (lines are joined with "\n"), "" otherwise.
static func _eol(doc: Dictionary) -> String:
	return "\r" if bool(doc["crlf"]) else ""


## True when re-rendering the parsed entry reproduces its lines exactly —
## i.e. the entry is in the form Configure writes (modulo user keys, which
## are kept verbatim). A value wrapped across lines, a quoting style or an
## inline comment on an owned key makes it false.
static func _entry_round_trips(doc: Dictionary, target: Dictionary) -> bool:
	var lines: PackedStringArray = doc["lines"]
	var original := lines.slice(int(target["start"]), int(target["end"]))
	var rendered := _render_entry(
		String(target["header"]), int(target["key_indent"]), target["data"], target["leading"], target["trailing"],
		_eol(doc)
	)
	return rendered == original


## The entry with its RawLines values dropped — only parsed values feed the
## launch-ownership check.
static func _parsed_values(entry: Dictionary) -> Dictionary:
	var out: Dictionary = {}
	for key in entry:
		if not (entry[key] is RawLines):
			out[key] = entry[key]
	return out


## Replace our entry's line span with `new_entry` (or insert it at the end of
## the block, or append a new block) and return the file text. Every line
## outside our entry's span is copied verbatim; generated lines take the
## file's line ending.
static func _splice_entry(doc: Dictionary, server_name: String, target: Dictionary, new_entry: Dictionary) -> String:
	var lines: PackedStringArray = doc["lines"]
	var eol := _eol(doc)
	var rendered := PackedStringArray()
	if bool(target["found"]):
		var carried := _carry_orphan_comments(
			(target["data"] as Dictionary).keys(), new_entry, target["leading"], target["trailing"]
		)
		rendered = _render_entry(
			String(target["header"]), int(target["key_indent"]), new_entry, carried["leading"], carried["trailing"], eol
		)
	else:
		var entry_indent := int(doc["entry_indent"])
		if entry_indent <= 0:
			entry_indent = INDENT.length()
		rendered = _render_entry(
			" ".repeat(entry_indent) + "%s:" % server_name + eol, entry_indent + INDENT.length(),
			new_entry, {}, PackedStringArray(), eol
		)

	var out := PackedStringArray()
	var header_idx := int(doc["header_idx"])
	if header_idx < 0:
		# No mcp_servers block yet — append one after the existing content.
		# The existing lines stay as they are (trailing blank lines can belong
		# to a keep-chomping block scalar); only a missing final newline is
		# supplied. The file's final empty segment is where the block starts.
		out = lines.duplicate()
		if out.size() > 0 and out[out.size() - 1].is_empty():
			out.remove_at(out.size() - 1)
		out.append(SERVERS_KEY + ":" + eol)
		out.append_array(rendered)
		return "\n".join(out) + "\n"
	if bool(target["found"]):
		out = lines.slice(0, int(target["start"]))
		out.append_array(rendered)
		out.append_array(lines.slice(int(target["end"])))
		return "\n".join(out)
	var insert_idx := int(doc["insert_idx"])
	out = lines.slice(0, insert_idx)
	if bool(doc["header_inline_empty"]):
		out[header_idx] = _without_empty_token(lines[header_idx], String(doc["header_token"]))
	out.append_array(rendered)
	out.append_array(lines.slice(insert_idx))
	return "\n".join(out)


## `mcp_servers: {}  # note` (raw line, line ending included) with only the
## empty-value token removed, so the key, the comment and the ending survive.
static func _without_empty_token(raw_line: String, token: String) -> String:
	var ending := "\r" if raw_line.ends_with("\r") else ""
	var line := raw_line.trim_suffix("\r")
	var rest := String(_split_key(line)["rest"])
	var prefix := line.substr(0, line.length() - rest.length())
	var after := rest.strip_edges(true, false).substr(token.length())
	return prefix + after + ending


## Comment and blank lines that sat above a key the rebuild dropped (a legacy
## `url` scrubbed by an attach migration, say) move to the next surviving key,
## or to the end of the entry: a comment-looking line can be the tail of the
## previous key's block scalar, so dropping it could change that value.
static func _carry_orphan_comments(
	original_keys: Array, new_entry: Dictionary, leading: Dictionary, trailing: PackedStringArray
) -> Dictionary:
	var out_leading: Dictionary = {}
	var carried := PackedStringArray()
	for key in original_keys:
		var above: PackedStringArray = leading.get(key, PackedStringArray())
		if not new_entry.has(key):
			carried.append_array(above)
			continue
		var merged := carried.duplicate()
		merged.append_array(above)
		carried = PackedStringArray()
		if not merged.is_empty():
			out_leading[key] = merged
	carried.append_array(trailing)
	return {"leading": out_leading, "trailing": carried}


## Public rendering seam for the dock's manual-instruction text, so the
## pasted YAML matches what Configure would write byte-for-byte.
static func render_entry_lines(name: String, data: Dictionary) -> PackedStringArray:
	return _emit_entry(name, data)


## Emit one fresh `  name:` entry in the default 2-space layout.
static func _emit_entry(name: String, data: Dictionary) -> PackedStringArray:
	return _render_entry(INDENT + "%s:" % name, INDENT.length() * 2, data, {}, PackedStringArray())


## Render an entry: the header line, then each key — preceded by its leading
## comment lines — as its original lines (RawLines) or freshly emitted at
## `key_indent`: scalars through `emit_scalar`, arrays (the command entry's
## `args`) in flow style on one line, dictionaries as nested blocks. `eol` is
## appended to emitted lines only; the header and retained lines are used as
## given (with their own endings).
static func _render_entry(
	header: String,
	key_indent: int,
	data: Dictionary,
	leading: Dictionary,
	trailing: PackedStringArray,
	eol: String = "",
) -> PackedStringArray:
	var lines := PackedStringArray()
	lines.append(header)
	var pad := " ".repeat(key_indent)
	for key in data:
		if leading.has(key):
			lines.append_array(leading[key])
		var val: Variant = data[key]
		if val is RawLines:
			lines.append_array((val as RawLines).lines)
		else:
			for emitted in _emit_key(pad, String(key), val):
				lines.append(emitted + eol)
	lines.append_array(trailing)
	return lines


static func _emit_key(pad: String, key: String, val: Variant) -> PackedStringArray:
	var lines := PackedStringArray()
	if val is Dictionary:
		lines.append(pad + "%s:" % key)
		for sub_key in val:
			lines.append_array(_emit_key(pad + INDENT, String(sub_key), val[sub_key]))
	elif val is Array or val is PackedStringArray:
		lines.append(pad + "%s: %s" % [key, emit_flow_array(_array_copy(val))])
	else:
		lines.append(pad + "%s: %s" % [key, emit_scalar(val)])
	return lines


# --- Value parsing for the keys we own ---------------------------------------

## Parse the value of the owned key on `norm[key_line]` (`rest` is the text
## after its colon; lines up to `key_end` are its continuation). Handles
## plain and quoted scalars, quoted scalars and flow lists wrapped across
## lines (as ruamel.yaml writes them), and a block list of scalars. Returns
## {"value"} or {"error"}; anything else — block scalars, inline maps,
## nested lists, anchors, aliases, tags, multi-line plain scalars — is an
## error, so the caller fails closed instead of guessing.
static func _parse_value(norm: PackedStringArray, key_line: int, key_end: int, rest: String) -> Dictionary:
	if _is_blank_or_comment(rest):
		var first := key_line + 1
		while first < key_end and _is_blank_or_comment(norm[first]):
			first += 1
		if first >= key_end:
			return {"value": null}
		var stripped := norm[first].strip_edges()
		if stripped == "-" or stripped.begins_with("- "):
			return _parse_block_list(norm, first, key_end)
	var head := rest.strip_edges()
	if head.begins_with("|") or head.begins_with(">"):
		return {"error": "block scalars are not supported"}
	var text := rest
	for j in range(key_line + 1, key_end):
		text += "\n" + norm[j]
	return _parse_inline_value(text)


## A block list (`- item` lines) whose items are scalars or flow-free quoted
## strings, possibly wrapped onto deeper lines.
static func _parse_block_list(norm: PackedStringArray, first: int, key_end: int) -> Dictionary:
	var items: Array = []
	var list_indent := _indent_of(norm[first])
	var i := first
	while i < key_end:
		var line := norm[i]
		if _is_blank_or_comment(line):
			i += 1
			continue
		var stripped := line.strip_edges()
		if _indent_of(line) != list_indent or not (stripped == "-" or stripped.begins_with("- ")):
			return {"error": "expected a `- item` line"}
		var item_end := mini(_node_end(norm, i, list_indent, false), key_end)
		## Untrimmed on the right: a trailing escaped space (`\ `) before a
		## line fold is part of the value.
		var item_text := line.strip_edges(true, false).substr(1)
		for j in range(i + 1, item_end):
			item_text += "\n" + norm[j]
		var parsed := _parse_inline_value(item_text)
		if parsed.has("error"):
			return parsed
		if parsed["value"] is Array:
			return {"error": "nested lists are not supported"}
		items.append(parsed["value"])
		i = item_end
	return {"value": items}


## Parse one complete value from `text` (which may span lines). Only blank
## space and comments may follow it.
static func _parse_inline_value(text: String) -> Dictionary:
	var p := _skip_blank(text, 0)
	if p >= text.length():
		return {"value": null}
	var c := text[p]
	var parsed: Dictionary = {}
	if c == "\"":
		parsed = _parse_dq(text, p)
	elif c == "'":
		parsed = _parse_sq(text, p)
	elif c == "[":
		parsed = _parse_flow_list(text, p)
	elif c == "{":
		return {"error": "inline maps are not supported"}
	elif c == "|" or c == ">":
		return {"error": "block scalars are not supported"}
	else:
		parsed = _parse_plain(text, p, false)
	if parsed.has("error"):
		return parsed
	if _skip_blank(text, int(parsed["end"])) < text.length():
		return {"error": "unexpected text after the value (multi-line plain values are not supported)"}
	return {"value": parsed["value"]}


## A flow list `[...]` of scalars, possibly wrapped across lines. Nested
## collections are refused.
static func _parse_flow_list(text: String, p: int) -> Dictionary:
	var items: Array = []
	var i := _skip_blank(text, p + 1)
	if i < text.length() and text[i] == "]":
		return {"value": items, "end": i + 1}
	while i < text.length():
		var c := text[i]
		var item: Dictionary = {}
		if c == "\"":
			item = _parse_dq(text, i)
		elif c == "'":
			item = _parse_sq(text, i)
		elif c == "[" or c == "{":
			return {"error": "nested collections are not supported in a list"}
		else:
			item = _parse_plain(text, i, true)
		if item.has("error"):
			return item
		items.append(item["value"])
		i = _skip_blank(text, int(item["end"]))
		if i >= text.length():
			break
		if text[i] == "]":
			return {"value": items, "end": i + 1}
		if text[i] != ",":
			return {"error": "expected `,` or `]` in a list"}
		i = _skip_blank(text, i + 1)
		## A trailing comma before `]` is valid YAML.
		if i < text.length() and text[i] == "]":
			return {"value": items, "end": i + 1}
	return {"error": "a list is never closed"}


## A YAML double-quoted scalar starting at `text[p]`: escapes decoded, line
## breaks folded (one break is a space, n breaks are n-1 newlines), and an
## escaped line break (`\` at the end of a line) joined without a space —
## the shapes ruamel.yaml produces when it wraps a long quoted item.
static func _parse_dq(text: String, p: int) -> Dictionary:
	var out := ""
	var i := p + 1
	while i < text.length():
		var c := text[i]
		if c == "\"":
			return {"value": out, "end": i + 1}
		if c == "\\":
			if i + 1 >= text.length():
				break
			var e := text[i + 1]
			if e == "\n":
				## Escaped line break: the break itself is dropped and the next
				## line joins without a space, but each empty line after it is
				## kept as a newline (YAML 1.2 s-double-escaped).
				i += 2
				while i < text.length() and (text[i] == " " or text[i] == "\t"):
					i += 1
				while i < text.length() and text[i] == "\n":
					out += "\n"
					i += 1
					while i < text.length() and (text[i] == " " or text[i] == "\t"):
						i += 1
				continue
			var simple := _dq_escape(e)
			if not simple.is_empty():
				out += simple
				i += 2
				continue
			var width := 0
			if e == "x":
				width = 2
			elif e == "u":
				width = 4
			elif e == "U":
				width = 8
			if width == 0:
				return {"error": "unsupported escape in a double-quoted value"}
			var hex := text.substr(i + 2, width)
			if hex.length() != width or not hex.is_valid_hex_number(false):
				return {"error": "invalid escape in a double-quoted value"}
			out += String.chr(hex.hex_to_int())
			i += 2 + width
			continue
		if c == " " or c == "\t" or c == "\n":
			var fold := _fold_at(text, i)
			if not fold.is_empty():
				out += String(fold["text"])
				i = int(fold["next"])
				continue
		out += c
		i += 1
	return {"error": "a double-quoted value is never closed"}


## The decoded character for a one-character YAML escape, "" for any other.
static func _dq_escape(e: String) -> String:
	match e:
		"\"", "\\", "/", " ":
			return e
		"t", "\t":
			return "\t"
		"n":
			return "\n"
		"r":
			return "\r"
		"a":
			return String.chr(7)
		"b":
			return String.chr(8)
		"v":
			return String.chr(11)
		"f":
			return String.chr(12)
		"e":
			return String.chr(27)
		"N":
			return String.chr(0x85)
		"_":
			return String.chr(0xA0)
		"L":
			return String.chr(0x2028)
		"P":
			return String.chr(0x2029)
	return ""


## A YAML single-quoted scalar starting at `text[p]` (`''` is a quote; line
## breaks fold as in double quotes).
static func _parse_sq(text: String, p: int) -> Dictionary:
	var out := ""
	var i := p + 1
	while i < text.length():
		var c := text[i]
		if c == "'":
			if i + 1 < text.length() and text[i + 1] == "'":
				out += "'"
				i += 2
				continue
			return {"value": out, "end": i + 1}
		if c == " " or c == "\t" or c == "\n":
			var fold := _fold_at(text, i)
			if not fold.is_empty():
				out += String(fold["text"])
				i = int(fold["next"])
				continue
		out += c
		i += 1
	return {"error": "a single-quoted value is never closed"}


## A plain scalar starting at `text[p]`. In a flow list it ends at `,` `]`
## and may fold across lines; in block context it must end on its own line.
## Typed like any parsed YAML scalar (`coerce_scalar`).
static func _parse_plain(text: String, p: int, in_flow: bool) -> Dictionary:
	var first := text[p]
	if first in ["&", "*", "!", "|", ">", "%", "@", "`", "]", "}", ",", "#"]:
		return {"error": "anchors, aliases, tags and indicator characters are not supported"}
	var next_is_space := p + 1 >= text.length() or text[p + 1] in [" ", "\t", "\n"]
	if first in ["-", "?", ":"] and next_is_space:
		return {"error": "unexpected `%s` indicator" % first}
	var out := ""
	var i := p
	while i < text.length():
		var c := text[i]
		if in_flow and c in [",", "[", "]", "{", "}"]:
			break
		if c == "#" and i > p and text[i - 1] in [" ", "\t", "\n"]:
			break
		if c == ":":
			var after_colon := i + 1 >= text.length() or text[i + 1] in [" ", "\t", "\n"]
			if after_colon or (in_flow and text[i + 1] in [",", "]", "}"]):
				return {"error": "mappings are not supported here"}
		if c == "\n" and not in_flow:
			break
		if in_flow and (c == " " or c == "\t" or c == "\n"):
			var fold := _fold_at(text, i)
			if not fold.is_empty():
				i = int(fold["next"])
				## Whitespace before the item ends (or before a comment) is
				## not part of the value.
				if i < text.length() and not (text[i] in [",", "]", "}", "#"]):
					out += String(fold["text"])
				continue
		out += c
		i += 1
	var value := out.strip_edges()
	if value.is_empty():
		return {"error": "empty value"}
	return {"value": coerce_scalar(value), "end": i}


## When `text[i]` starts a whitespace run that ends a line, return the folded
## replacement and the index after the following lines' indentation: one
## line break folds to a space, n breaks to n-1 newlines. {} otherwise.
static func _fold_at(text: String, i: int) -> Dictionary:
	var j := i
	while j < text.length() and (text[j] == " " or text[j] == "\t"):
		j += 1
	if j >= text.length() or text[j] != "\n":
		return {}
	var breaks := 0
	while j < text.length() and text[j] == "\n":
		breaks += 1
		j += 1
		while j < text.length() and (text[j] == " " or text[j] == "\t"):
			j += 1
	return {"text": " " if breaks == 1 else "\n".repeat(breaks - 1), "next": j}


## Index of the first character at or after `p` that is not blank space, a
## line break or part of a comment.
static func _skip_blank(text: String, p: int) -> int:
	var i := p
	while i < text.length():
		var c := text[i]
		if c == " " or c == "\t" or c == "\n":
			i += 1
		elif c == "#" and (i == 0 or text[i - 1] in [" ", "\t", "\n"]):
			while i < text.length() and text[i] != "\n":
				i += 1
		else:
			break
	return i


## Flow-style sequence with every item double-quoted by `quote_double`, so
## the line reads back through `_parse_flow_list` (and, for the dsh strategy,
## via JSON.parse_string in `coerce_scalar`). Shared with `McpDshStrategy`
## for the DeepSeek Harness patch-list `args` lines.
static func emit_flow_array(values: Array) -> String:
	var parts: Array[String] = []
	for v in values:
		parts.append(quote_double(str(v)))
	return "[%s]" % ", ".join(parts)


## Double-quote `s` for YAML. Byte-identical to Godot's `JSON.stringify` for
## ordinary text (so entries written before keep round-tripping), but every
## character YAML treats as a line break or forbids raw — C0 controls, DEL,
## NEL, LS, PS — and the BOM is escaped too, as `\uXXXX`. Valid JSON as well,
## which the dsh strategy relies on (it reads these back with JSON).
static func quote_double(s: String) -> String:
	var out := "\""
	for i in range(s.length()):
		var code := s.unicode_at(i)
		match code:
			0x22:
				out += "\\\""
			0x5C:
				out += "\\\\"
			0x0A:
				out += "\\n"
			0x0D:
				out += "\\r"
			0x09:
				out += "\\t"
			0x08:
				out += "\\b"
			0x0C:
				out += "\\f"
			_:
				if _needs_escape(code):
					out += "\\u%04X" % code
				else:
					out += s[i]
	return out + "\""


## Characters a YAML scalar must never carry raw: C0 controls, DEL and the
## whole C1 range (NEL included), LS, PS and the BOM.
static func _needs_escape(code: int) -> bool:
	return code < 0x20 or (code >= 0x7F and code <= 0x9F) or code == 0x2028 or code == 0x2029 or code == 0xFEFF


static func emit_scalar(v: Variant) -> String:
	match typeof(v):
		TYPE_BOOL:
			return "true" if bool(v) else "false"
		TYPE_INT:
			return str(int(v))
		TYPE_FLOAT:
			return str(float(v))
		_:
			return emit_string_scalar(str(v))


## Plain YAML scalars cannot safely carry ": ", " #", quotes, flow
## indicators, or leading indicator characters — a Windows launcher path with
## spaces would silently corrupt the entry. Quote exactly when needed so
## existing plain values (urls, bools-as-strings) keep their current
## byte-shape on rewrite. Backslashes are quoted too: a Windows path parses
## either way, but quoting makes the written shape unambiguous for any
## consumer. Shared with `McpDshStrategy` for DeepSeek Harness patch entries.
static func emit_string_scalar(s: String) -> String:
	if s.is_empty():
		return "\"\""
	var needs_quote := s.begins_with(" ") or s.ends_with(" ")
	if not needs_quote:
		for needle in [": ", " #", "\"", "'", "\n", "\t", "\\", "{", "}", "[", "]", ","]:
			if s.contains(needle):
				needs_quote = true
				break
	if not needs_quote:
		for i in range(s.length()):
			if _needs_escape(s.unicode_at(i)):
				needs_quote = true
				break
	if not needs_quote:
		for prefix in ["#", "-", "?", "&", "*", "!", "|", ">", "%", "@", "`"]:
			if s.begins_with(prefix):
				needs_quote = true
				break
	return quote_double(s) if needs_quote else s


## Blank and comment-only lines carry no structure — every scan loop skips
## them the same way so a `# comment` can never be mistaken for an entry
## header or a key/value line.
static func _is_blank_or_comment(line: String) -> bool:
	var stripped := line.strip_edges()
	return stripped.is_empty() or stripped.begins_with("#")


## Returns the leading-whitespace indent width of a line (spaces + tabs
## counted as 1 each). Used to distinguish sibling entries (same indent)
## from nested keys (deeper indent) and parent-level keys (less indent).
static func _indent_of(line: String) -> int:
	var n := 0
	while n < line.length() and (line[n] == " " or line[n] == "\t"):
		n += 1
	return n


## Minimal scalar coercion for single-line YAML values. Quotes are stripped;
## bare true/false/numbers are typed; a one-line double-quoted flow sequence
## parses back into an Array. The Hermes strategy uses it only to type plain
## scalars — its own value parser (`_parse_value`) handles quoting, escapes
## and values wrapped across lines. The dsh strategy still parses its
## patch-list scalars line by line through here (#867 review): a value that
## another writer wrapped across lines does not survive that path.
## Public for that reason.
static func coerce_scalar(s: String) -> Variant:
	var t := s.strip_edges()
	if t.begins_with("[") and t.ends_with("]"):
		var parsed_array: Variant = JSON.parse_string(t)
		if parsed_array is Array:
			return parsed_array
		return t
	if t.begins_with("\"") and t.ends_with("\""):
		var parsed_string: Variant = JSON.parse_string(t)
		if parsed_string is String:
			return parsed_string
		return t.substr(1, t.length() - 2)
	if t.begins_with("'") and t.ends_with("'"):
		return t.substr(1, t.length() - 2)
	if t == "true":
		return true
	if t == "false":
		return false
	if t.is_valid_int():
		return t.to_int()
	if t.is_valid_float():
		return t.to_float()
	return t


## Returns {"ok": true, "data": String, "bom": String} when the file is absent
## or readable, and {"ok": false, "error": String} when unreadable. Callers
## must NOT fall back to an empty string on the error path — doing so blows
## away the user's other config.yaml entries on the next write.
##
## Read bytes, not `get_as_text()`: Godot's UTF-8 decoder silently drops a
## leading BOM, and a rewrite would then strip it from the user's file. `data`
## never carries the BOM (it would hide the first line's key); `bom` is the
## U+FEFF prefix writers put back in front of the spliced text, or "".
static func _read(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {"ok": true, "data": "", "bom": ""}
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		var err := FileAccess.get_open_error()
		return {"ok": false, "error": "could not open for reading (%s)" % error_string(err)}
	## Bounded before decoding or scanning, so a pathological file cannot spin
	## the worker thread — the same 1 MiB ceiling TOML repair uses.
	if f.get_length() > MAX_FILE_BYTES:
		f.close()
		return {"ok": false, "error": "it is larger than 1 MiB, which Godot AI does not edit automatically; configure the client manually"}
	var buf := f.get_buffer(f.get_length())
	f.close()
	var had_bom := buf.size() >= 3 and buf[0] == 0xEF and buf[1] == 0xBB and buf[2] == 0xBF
	var t := buf.get_string_from_utf8()
	var bom_char := String.chr(0xFEFF)
	if t.begins_with(bom_char):
		t = t.substr(1)
	## The decoder stops at a NUL and replaces invalid UTF-8 with U+FFFD; a
	## splice of such text would silently alter bytes elsewhere in the file.
	## Only text that re-encodes to exactly the original bytes is edited.
	var body := buf.slice(3) if had_bom else buf
	if t.to_utf8_buffer() != body:
		return {"ok": false, "error": "it is not plain UTF-8 text (a NUL byte or an invalid sequence); configure the client manually"}
	return {"ok": true, "data": t, "bom": bom_char if had_bom else ""}
