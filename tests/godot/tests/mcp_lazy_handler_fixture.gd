@tool
extends RefCounted

## Fixture for McpDispatcher lazy-registration tests (#736): a minimal
## handler the dispatcher constructs via load() + callv("new", ctor_args)
## at first dispatch. `prefix` proves ctor args arrive; `calls` proves the
## instance is cached and shared across commands of one handler key.

var prefix: String
var calls := 0
var teardown_calls := 0
var on_teardown_calls := 0
var during_teardown: Callable


func _init(fixture_prefix: String = "") -> void:
	prefix = fixture_prefix


func echo(params: Dictionary) -> Dictionary:
	return {"data": {"echo": prefix + str(params.get("value", ""))}}


func count(_params: Dictionary) -> Dictionary:
	calls += 1
	return {"data": {"calls": calls}}


func malformed(_params: Dictionary) -> Dictionary:
	return {}


func quiesce_for_script_swap() -> Dictionary:
	teardown_calls += 1
	return {"ok": true}


func on_teardown() -> void:
	on_teardown_calls += 1
	if on_teardown_calls == 1 and during_teardown.is_valid():
		during_teardown.call()
