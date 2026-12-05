@tool
extends RefCounted

## Builds the GDScript wrapper source for game_eval caller code.
##
## Shared by the game-process helper (runtime/game_helper.gd) and the
## editor-side debugger plugin (debugger/mcp_debugger_plugin.gd). The editor
## compiles this exact wrapper before sending mcp:eval so caller code that
## fails to parse never reaches the game: in a debug build a parse error
## there parks the game in the engine's debugger interrupt loop
## (RemoteDebugger::debug) until a human presses Continue, whereas reload()
## in the editor process just returns a non-OK error code.
##
## No `class_name` on purpose: this runs in both processes and must not
## depend on either one's global-class cache being warm.

## Line of the generated wrapper the caller's first code line lands on. The
## engine reports parse and runtime errors with wrapper line numbers; the
## editor-side compile probe shifts them back to the caller's lines.
const CALLER_FIRST_LINE := 6


## `execute()` always returns, so it carries a return type. The inner function
## holds caller code that need not return on every path; a declared return type
## there makes Godot reject it with "Not all code paths return a value". It
## stays untyped and suppresses `untyped_declaration` on its own declaration
## instead (#1119). The annotation shares the `func` line so the line numbers
## reported for caller code do not move.
static func _build_eval_script_source(run_fn: String, code: String) -> String:
	return (
		"extends Node\n"
		+ "func execute() -> Variant:\n"
		+ "\treturn await %s()\n\n" % run_fn
		+ "@warning_ignore(\"untyped_declaration\") func %s():\n" % run_fn
		+ _indent_eval_code(code)
	)


static func _indent_eval_code(code: String) -> String:
	var lines: PackedStringArray = code.split("\n")
	var out := ""
	for line in lines:
		out += "\t" + line + "\n"
	return out
