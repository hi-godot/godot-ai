@tool
extends RefCounted

## Compiles game_eval caller code in the editor process and reports why it
## failed, with the caller's own line numbers.
##
## GDScript.reload() only answers with an error code. The parse errors
## themselves go to the engine's error output: they reach the editor's Output
## panel, not the MCP caller. A Logger registered for the duration of the
## reload() sees the same output, so the EVAL_COMPILE_ERROR reply can carry it.
##
## No `class_name` on purpose, same as eval_script.gd: this must not depend on
## the global-class cache being warm.

const EvalScript := preload("res://addons/godot_ai/utils/eval_script.gd")

## GDScript::reload reports each parse error through the engine's error output
## under its own name, with the script's line as a separate argument. The
## in-memory wrapper has an engine-assigned path based on its instance ID.
const RELOAD_ERROR_CALLER := "GDScript::reload"


## Logger virtuals may be called from any thread, so the list is guarded.
class ErrorTap:
	extends Logger
	var entries: Array[Dictionary] = []
	var _lock := Mutex.new()

	func _log_error(
		function: String,
		file: String,
		line: int,
		code: String,
		rationale: String,
		_editor_notify: bool,
		_error_type: int,
		_script_backtraces: Array,
	) -> void:
		_lock.lock()
		entries.append({
			"function": function,
			"file": file,
			"line": line,
			"message": rationale if not rationale.is_empty() else code,
		})
		_lock.unlock()


## Compile `code` exactly as the game will see it. Returns `{"ok": true}` when
## it compiles, else `{"ok": false, "errors": [...]}` with one
## "<caller line>: <engine message>" per parse error. `errors` is empty only
## when the engine failed the reload without printing a reason.
## `run_fn` only names the wrapper function: parse results don't depend on it,
## and the game compiles its own per-eval wrapper anyway.
static func compile(code: String, run_fn: String) -> Dictionary:
	var probe := GDScript.new()
	probe.source_code = EvalScript._build_eval_script_source(run_fn, code)
	var tap := ErrorTap.new()
	OS.add_logger(tap)
	var result: int = probe.reload()
	OS.remove_logger(tap)
	return _report(result, tap.entries, "gdscript://%d.gd" % probe.get_instance_id())


## Keep only what the reload itself reported, once each, with line numbers
## shifted from the generated wrapper back to the caller's code.
static func _report(result: int, entries: Array[Dictionary], wrapper_path: String) -> Dictionary:
	if result == OK:
		return {"ok": true}
	var errors := PackedStringArray()
	for entry in entries:
		if entry["function"] != RELOAD_ERROR_CALLER:
			continue
		var line := int(entry["line"])
		var file := str(entry["file"])
		var prefix := ""
		if file != wrapper_path:
			prefix = file + ": "
		elif line > 0:
			line -= EvalScript.CALLER_FIRST_LINE - 1
		var text := "%sline %d: %s" % [prefix, line, entry["message"]]
		if not errors.has(text):
			errors.append(text)
	return {"ok": false, "errors": errors}
