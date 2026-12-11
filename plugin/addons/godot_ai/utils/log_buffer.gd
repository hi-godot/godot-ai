@tool
class_name McpLogBuffer
extends RefCounted

## Ring buffer for MCP log lines. Also prints to Godot console.

const MAX_LINES := 500

## When false, `log()` still records into the ring buffer but does not echo the
## line to the Godot console. The test runner flips this off for the duration
## of a run so negative-path suites (which intentionally drive a 500-line ring
## fill and malformed-result error logging) don't bury an all-green run in
## console noise. Ring *contents* — what tests assert on via `get_recent()` /
## `total_logged()` — are unaffected. Engine-level C++ errors raised by
## negative-path tests are not routed through here and still surface.
static var console_echo := true

var _lines: Array[String] = []
## Monotonic count of every line ever passed to `log()` since the last
## `clear()`. Distinct from `_lines.size()`, which is bounded at MAX_LINES.
## Consumers that need to detect "new lines arrived" (e.g. `LogViewer.tick`)
## must track this rather than the bounded size — once the ring fills, the
## size stays at MAX_LINES on every subsequent append, so a size-based
## cursor would freeze and the consumer would stop seeing new entries.
var _total_logged: int = 0
var enabled := true
## Detail lines are the bracketed ones (`[event]`, `[debug]`, `[send]`,
## `[busy]`, `[defer]`, ...). The plugin follows Developer mode here, so a
## normal user's Output panel shows only lifecycle lines ("plugin loaded",
## "started server", connection state) (#626). The ring records them all.
var detail_echo := true


## `echo=false` records the line into the ring (so the dock's log panel shows
## it) without printing to the Godot console. Used for high-frequency
## machine-driven lines like readiness flips, which spammed the console of
## every install (#626) — filesystem scans toggle readiness on each import.
func log(msg: String, echo: bool = true) -> void:
	var line := "MCP | %s" % msg
	if echoes(msg, echo):
		print(line)
	_lines.append(line)
	if _lines.size() > MAX_LINES:
		_lines = _lines.slice(-MAX_LINES)
	_total_logged += 1


## Whether `log(msg, echo)` prints to the Godot console.
func echoes(msg: String, echo: bool = true) -> bool:
	return enabled and console_echo and echo and (detail_echo or not msg.begins_with("["))


func get_recent(count: int = 50) -> Array[String]:
	var start := maxi(0, _lines.size() - count)
	var result: Array[String] = []
	result.assign(_lines.slice(start))
	return result


func clear() -> void:
	_lines.clear()
	## Reset the monotonic counter so a viewer's `seq < _last_seq` shrink
	## detection still recognizes the clear. Callers that want a cumulative
	## ever-produced count across clears can wrap their own counter.
	_total_logged = 0


func total_count() -> int:
	return _lines.size()


## Monotonic sequence — number of lines ever appended via `log()` since
## the last `clear()`. Strictly increases per append, even once the ring
## has filled and `total_count()` is pinned at MAX_LINES. See `_total_logged`
## for rationale.
func total_logged() -> int:
	return _total_logged
