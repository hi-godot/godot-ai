@tool
extends RefCounted

## Asks an authenticated godot-ai server which editors are connected to it.
##
## The status route cannot answer this: servers before 4.6.4 name a project
## only when exactly one editor is connected, so "none" and "several" look the
## same. Every v4 server lists its editors as the `godot://sessions` resource.
##
## Blocking; call it from a worker. The caller must already have authenticated
## the listener, because these requests carry the bearer.

const MCP_PATH := "/mcp"
const PROTOCOL_VERSION := "2025-06-18"
const SESSIONS_URI := "godot://sessions"
const MAX_BODY_BYTES := 512 * 1024


## Process ids of the connected editors as `{"ok": true, "pids": [...]}`, or
## `{"ok": false}` when the server gave no usable answer. An editor whose
## process id is missing is listed as 0.
static func connected_editor_pids(port: int, http_capability: String, timeout_ms: int) -> Dictionary:
	if http_capability.is_empty():
		return {"ok": false}
	var deadline := Time.get_ticks_msec() + maxi(1, timeout_ms)
	var opened := _post(port, http_capability, "", {
		"jsonrpc": "2.0", "id": 1, "method": "initialize",
		"params": {
			"protocolVersion": PROTOCOL_VERSION, "capabilities": {},
			"clientInfo": {"name": "godot-ai-plugin", "version": "1"},
		},
	}, 1, deadline)
	var session := str(opened.get("session", ""))
	if not opened.has("result") or session.is_empty():
		return {"ok": false}
	_post(port, http_capability, session, {
		"jsonrpc": "2.0", "method": "notifications/initialized",
	}, 0, deadline)
	var listed := _post(port, http_capability, session, {
		"jsonrpc": "2.0", "id": 2, "method": "resources/read", "params": {"uri": SESSIONS_URI},
	}, 2, deadline)
	_exchange(port, HTTPClient.METHOD_DELETE, _headers(http_capability, session), "", 0, deadline)
	return pids_from_result(listed.get("result"))


static func pids_from_result(result: Variant) -> Dictionary:
	if not result is Dictionary or not result.get("contents") is Array or result.contents.size() != 1:
		return {"ok": false}
	var content: Variant = result.contents[0]
	if not content is Dictionary or not content.get("text") is String:
		return {"ok": false}
	## An instance parse, because parse_string logs an engine error on bad text.
	var json := JSON.new()
	if json.parse(content.text) != OK or not json.data is Dictionary or not json.data.get("sessions") is Array:
		return {"ok": false}
	var pids: Array[int] = []
	for session in json.data.sessions:
		if not session is Dictionary:
			return {"ok": false}
		var pid: Variant = session.get("editor_pid")
		pids.append(int(pid) if pid is int or pid is float else 0)
	return {"ok": true, "pids": pids}


static func _headers(http_capability: String, session: String) -> PackedStringArray:
	var headers := PackedStringArray([
		"Accept: application/json, text/event-stream",
		"Content-Type: application/json",
		"Authorization: Bearer %s" % http_capability,
	])
	if not session.is_empty():
		headers.append("Mcp-Session-Id: %s" % session)
		headers.append("MCP-Protocol-Version: %s" % PROTOCOL_VERSION)
	return headers


static func _post(
	port: int, http_capability: String, session: String, message: Dictionary, id: int, deadline: int
) -> Dictionary:
	return _exchange(
		port, HTTPClient.METHOD_POST, _headers(http_capability, session),
		JSON.stringify(message), id, deadline,
	)


## One request on its own connection. With an `id`, returns as soon as that
## reply's `result` has arrived, whether framed as JSON or as an event stream.
static func _exchange(
	port: int, method: HTTPClient.Method, headers: PackedStringArray, payload: String, id: int, deadline: int
) -> Dictionary:
	var client := HTTPClient.new()
	if client.connect_to_host("127.0.0.1", port) != OK:
		return {}
	while client.get_status() in [HTTPClient.STATUS_RESOLVING, HTTPClient.STATUS_CONNECTING]:
		client.poll()
		if Time.get_ticks_msec() >= deadline:
			return {}
		OS.delay_msec(5)
	if client.get_status() != HTTPClient.STATUS_CONNECTED:
		return {}
	if client.request(method, MCP_PATH, headers, payload) != OK:
		return {}
	while client.get_status() == HTTPClient.STATUS_REQUESTING:
		client.poll()
		if Time.get_ticks_msec() >= deadline:
			return {}
		OS.delay_msec(5)
	if not client.has_response() or client.get_response_code() < 200 or client.get_response_code() > 299:
		return {}
	var reply := {}
	for header in client.get_response_headers():
		if header.to_lower().begins_with("mcp-session-id:"):
			reply["session"] = header.substr(header.find(":") + 1).strip_edges()
	if id == 0:
		return reply
	var body := PackedByteArray()
	while client.get_status() == HTTPClient.STATUS_BODY:
		client.poll()
		var chunk := client.read_response_body_chunk()
		if not chunk.is_empty():
			body.append_array(chunk)
			if body.size() > MAX_BODY_BYTES:
				return {}
			var result: Variant = result_from_body(body, id)
			if result != null:
				reply["result"] = result
				return reply
			continue
		if Time.get_ticks_msec() >= deadline:
			return {}
		OS.delay_msec(5)
	return reply


## The `result` of reply `id`, or null while the body does not hold it yet.
static func result_from_body(body: PackedByteArray, id: int) -> Variant:
	## Wait for a complete frame: a partial body can also end inside a
	## multi-byte character.
	if body.is_empty() or body[body.size() - 1] not in [0x0A, 0x0D, 0x7D]:
		return null
	for line in body.get_string_from_utf8().split("\n"):
		var text := line.strip_edges().trim_prefix("data:").strip_edges()
		if not text.begins_with("{"):
			continue
		var json := JSON.new()
		if json.parse(text) != OK or not json.data is Dictionary:
			continue
		var reply_id: Variant = json.data.get("id")
		if (reply_id is int or reply_id is float) and int(reply_id) == id and json.data.has("result"):
			return json.data.result
	return null
