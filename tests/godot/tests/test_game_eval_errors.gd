@tool
extends McpTestSuite

## #490: coverage for the fast game_eval error detection plumbing.
##
## Three layers, all exercised here without a live game subprocess:
##   1. game_logger.gd — counts ERROR_TYPE_SCRIPT (2) errors into a ring that
##      records each error's backtrace function names, and exposes
##      find_script_error_since(baseline, fn) for token correlation.
##   2. game_helper.gd — per-request in-flight tracking + token correlation:
##      _try_report_eval_runtime_error / _handle_eval_check only fail an eval
##      when an error past its baseline carries its uniquely named wrapper
##      function, so unrelated game errors and sibling overlapping evals never
##      cross-attribute.
##   3. mcp_debugger_plugin.gd — editor-side _on_eval_compiled /
##      _on_eval_runtime_error / _clear_pending for the eval flow.
##
const GameLogger := preload("res://addons/godot_ai/runtime/game_logger.gd")
const GameHelper := preload("res://addons/godot_ai/runtime/game_helper.gd")
const StubBacktrace := preload("res://tests/stub_backtrace.gd")
const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const EvalScript := preload("res://addons/godot_ai/utils/eval_script.gd")
const EvalCompileProbe := preload("res://addons/godot_ai/utils/eval_compile_probe.gd")

const _SCRIPT_ERROR := 2  ## ERROR_TYPE_SCRIPT
const _WARNING := 1       ## ERROR_TYPE_WARNING (push_warning)
const _ERROR := 0         ## ERROR_TYPE_ERROR (push_error)


func suite_name() -> String:
	return "game_eval_errors"


func _build_game_logger():
	return GameLogger.new()


## Fresh (out-of-tree) game_helper with a fresh logger attached, so _process
## never runs and the in-flight state stays exactly as the test sets it.
func _build_helper_with_logger() -> Array:
	var helper: Node = GameHelper.new()
	var logger = _build_game_logger()
	helper._logger = logger
	return [helper, logger]


## Register an in-flight eval the way _handle_eval does (node omitted — these
## unit tests don't create a real eval node).
func _register_inflight(helper: Node, request_id: String, token: String) -> void:
	helper._inflight_evals[request_id] = {
		"node": null,
		"token": token,
		"baseline": helper._logger.script_error_seq(),
	}


## Emit a script-type (runtime) error whose backtrace frame is `fn`.
func _log_script_error(logger, fn: String, msg := "kaboom") -> void:
	logger._log_error(
		fn, "res://eval.gd", 10, msg, "",
		false, _SCRIPT_ERROR, [StubBacktrace.new("res://eval.gd", 10, fn)])


# --- game_logger: script-error ring + token lookup ---

func test_script_error_increments_seq_and_stores_text() -> void:
	var logger = _build_game_logger()
	assert_eq(logger.script_error_seq(), 0, "counter starts at zero")
	logger._log_error(
		"_run", "res://eval.gd", 10,
		"Invalid call. Nonexistent function 'foo' in base 'Nil'.", "",
		false, _SCRIPT_ERROR, [],
	)
	assert_eq(logger.script_error_seq(), 1, "a script-type error bumps the counter")
	## No backtrace on this error, so find_script_error_since can't see it
	## (funcs comes from backtrace frames only) — observe the formatted
	## text through drain(), the public path game_helper actually ferries.
	var text := ""
	for entry in logger.drain():
		if String(entry[1]).contains("Nonexistent function"):
			text = String(entry[1])
	assert_contains(text, "Nonexistent function 'foo'", "stores the real error message")
	assert_contains(text, "res://eval.gd:10 @ _run", "inlines the resolved source location")


func test_script_error_text_prefers_backtrace_frame() -> void:
	var logger = _build_game_logger()
	## A real runtime error reports the engine call site in file/line but the
	## user frame in script_backtraces[0]; the user frame must win.
	logger._log_error(
		"execute", "res://wrapper.gd", 4, "boom", "",
		false, _SCRIPT_ERROR, [StubBacktrace.new("res://user.gd", 99, "_run")],
	)
	assert_eq(logger.script_error_seq(), 1)
	assert_contains(logger.find_script_error_since(0, "_run"), "res://user.gd:99 @ _run",
		"resolves to the user backtrace frame, not the engine call site")


func test_push_error_does_not_bump_script_seq() -> void:
	var logger = _build_game_logger()
	## push_error("x") arrives as type 0 with the message in `code`.
	logger._log_error("_run", "res://eval.gd", 5, "x", "", false, _ERROR, [])
	assert_eq(logger.script_error_seq(), 0,
		"push_error (type 0) must NOT bump the script-error counter (the #490 guard)")


func test_push_warning_does_not_bump_script_seq() -> void:
	var logger = _build_game_logger()
	logger._log_error("_run", "res://eval.gd", 5, "deprecated", "", false, _WARNING, [])
	assert_eq(logger.script_error_seq(), 0,
		"push_warning (type 1) must NOT bump the script-error counter")


func test_find_script_error_since_matches_function_token() -> void:
	var logger = _build_game_logger()
	_log_script_error(logger, "_mcp_run_9", "boom")
	assert_contains(logger.find_script_error_since(0, "_mcp_run_9"), "boom",
		"finds an error whose backtrace contains the queried function")
	assert_eq(logger.find_script_error_since(0, "_mcp_run_other"), "",
		"no match for a function not in any backtrace")


func test_find_script_error_since_respects_baseline() -> void:
	var logger = _build_game_logger()
	_log_script_error(logger, "_mcp_run_9", "boom")  # seq -> 1
	assert_eq(logger.find_script_error_since(1, "_mcp_run_9"), "",
		"errors at/below the baseline seq are excluded")
	assert_contains(logger.find_script_error_since(0, "_mcp_run_9"), "boom",
		"errors after the baseline are included")


# --- game_helper: per-request token-correlated reporting ---

func test_try_report_fires_after_matching_runtime_error() -> void:
	var pair := _build_helper_with_logger()
	var helper: Node = pair[0]
	var logger = pair[1]
	_register_inflight(helper, "REQ1", "7")
	assert_false(helper._try_report_eval_runtime_error("REQ1"),
		"no error yet → nothing to report")
	_log_script_error(logger, "_mcp_run_7", "Nonexistent function 'foo'")
	assert_true(helper._try_report_eval_runtime_error("REQ1"),
		"an error carrying the eval's token reports it")
	assert_false(helper._inflight_evals.has("REQ1"),
		"a reported eval is removed from in-flight")
	helper.free()


func test_try_report_ignores_unrelated_game_error() -> void:
	## P2a: a runtime error from the game's own code (different function) while
	## the eval is in flight must NOT fail the eval.
	var pair := _build_helper_with_logger()
	var helper: Node = pair[0]
	var logger = pair[1]
	_register_inflight(helper, "REQ1", "7")
	_log_script_error(logger, "_on_some_game_signal", "unrelated game bug")
	assert_false(helper._try_report_eval_runtime_error("REQ1"),
		"an unrelated error (no eval token in its backtrace) must not fail the eval")
	assert_true(helper._inflight_evals.has("REQ1"), "eval stays in flight")
	helper.free()


func test_try_report_marks_holder_abandoned() -> void:
	## The editor's eval_check probe can report this eval's error while the
	## poll loop is frozen (a debug build parks the game in the interrupt
	## loop). The holder must come back marked abandoned so the resumed loop
	## returns instead of double-replying (clean-finish success or EVAL_HUNG).
	var pair := _build_helper_with_logger()
	var helper: Node = pair[0]
	var logger = pair[1]
	var holder := {"done": false, "value": null, "abandoned": false}
	helper._inflight_evals["REQ1"] = {
		"node": null,
		"token": "7",
		"baseline": helper._logger.script_error_seq(),
		"holder": holder,
	}
	_log_script_error(logger, "_mcp_run_7")
	assert_true(helper._try_report_eval_runtime_error("REQ1"),
		"the matching error reports as before")
	assert_true(holder["abandoned"],
		"the reported eval's holder is marked abandoned")
	helper.free()


func test_try_report_isolates_overlapping_evals() -> void:
	## P2b: two evals in flight; only one raises a runtime error. The other
	## must be unaffected.
	var pair := _build_helper_with_logger()
	var helper: Node = pair[0]
	var logger = pair[1]
	_register_inflight(helper, "REQ_A", "1")
	_register_inflight(helper, "REQ_B", "2")
	_log_script_error(logger, "_mcp_run_2", "B failed")
	assert_false(helper._try_report_eval_runtime_error("REQ_A"),
		"eval A is not failed by eval B's error")
	assert_true(helper._inflight_evals.has("REQ_A"), "eval A stays in flight")
	assert_true(helper._try_report_eval_runtime_error("REQ_B"),
		"eval B is failed by its own error")
	assert_false(helper._inflight_evals.has("REQ_B"), "eval B is removed")
	helper.free()


func test_try_report_ignores_push_error_even_from_eval() -> void:
	var pair := _build_helper_with_logger()
	var helper: Node = pair[0]
	var logger = pair[1]
	_register_inflight(helper, "REQ1", "7")
	## A push_error from inside the eval carries the eval token but is type 0,
	## so it never enters the script-error ring — the eval keeps running.
	logger._log_error("_mcp_run_7", "res://eval.gd", 5, "x", "",
		false, _ERROR, [StubBacktrace.new("res://eval.gd", 5, "_mcp_run_7")])
	assert_false(helper._try_report_eval_runtime_error("REQ1"),
		"a push_error (type 0) must not fail the eval, even with the eval token")
	assert_true(helper._inflight_evals.has("REQ1"))
	helper.free()


func test_handle_eval_check_reports_matching_request() -> void:
	var pair := _build_helper_with_logger()
	var helper: Node = pair[0]
	var logger = pair[1]
	_register_inflight(helper, "REQ1", "7")
	_log_script_error(logger, "_mcp_run_7")
	helper._handle_eval_check(["REQ1"])
	assert_false(helper._inflight_evals.has("REQ1"),
		"a probe for the erroring in-flight request reports + removes it")
	helper.free()


func test_handle_eval_check_ignores_other_request() -> void:
	var pair := _build_helper_with_logger()
	var helper: Node = pair[0]
	var logger = pair[1]
	_register_inflight(helper, "REQ1", "7")
	_log_script_error(logger, "_mcp_run_7")
	helper._handle_eval_check(["DIFFERENT"])
	assert_true(helper._inflight_evals.has("REQ1"),
		"a probe naming a different request is a no-op")
	helper.free()


# --- editor side: McpDebuggerPlugin compile/runtime handlers ---

## Records send_deferred_response payloads instead of touching a real socket.
class _StubConnection:
	extends McpConnection
	var captured: Array = []

	func send_deferred_response(request_id: String, payload: Dictionary) -> void:
		captured.append({"request_id": request_id, "payload": payload})


func test_on_eval_compiled_flips_compiled_flag() -> void:
	var plugin := McpDebuggerPlugin.new()
	var rid := "rid-compiled"
	plugin._pending[rid] = {"connection": null, "compiled": false}
	plugin._on_eval_compiled([rid])
	assert_true(plugin._pending[rid]["compiled"],
		"mcp:eval_compiled flips the pending entry's compiled flag so the grace timer won't fire")
	## _on_eval_compiled arms a self-re-arming probe timer; clear it so the
	## test leaves nothing ticking.
	plugin._clear_pending(rid)


func test_on_eval_compiled_unknown_request_no_crash() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin._on_eval_compiled(["unknown-id"])
	assert_true(true, "mcp:eval_compiled for an unknown request_id is silently ignored")


func test_on_eval_runtime_error_clears_pending_and_replies_with_code() -> void:
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-runtime"
	plugin._pending[rid] = {"connection": conn, "compiled": true}
	plugin._on_eval_runtime_error(
		[rid, "Invalid call. Nonexistent function 'foo' in base 'Nil'."])
	assert_false(plugin._pending.has(rid), "a runtime error clears the pending entry")
	assert_eq(conn.captured.size(), 1, "exactly one deferred reply is sent")
	var payload: Dictionary = conn.captured[0]["payload"]
	assert_has_key(payload, "error")
	assert_eq(payload["error"]["code"], ErrorCodes.EVAL_RUNTIME_ERROR,
		"replies with the EVAL_RUNTIME_ERROR code")
	assert_contains(payload["error"]["message"], "Nonexistent function 'foo'",
		"surfaces the real runtime error text")
	conn.free()


func test_on_eval_runtime_error_unknown_request_no_crash() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin._on_eval_runtime_error(["unknown-id", "boom"])
	assert_true(true, "mcp:eval_runtime_error for an unknown request_id is silently dropped")


func test_clear_pending_disconnects_grace_and_probe_timers() -> void:
	## #490: eval pending entries carry a compile-grace timer and a runtime
	## probe timer beyond the base timeout timer; _clear_pending must release
	## all of them so a resolved request leaves nothing armed.
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null:
		skip("No SceneTree available")
		return
	var plugin := McpDebuggerPlugin.new()
	var rid := "rid-clear-eval"
	var grace_cb := func() -> void: pass
	var probe_cb := func() -> void: pass
	var grace := tree.create_timer(60.0)
	var probe := tree.create_timer(60.0)
	grace.timeout.connect(grace_cb)
	probe.timeout.connect(probe_cb)
	plugin._pending[rid] = {
		"connection": null,
		"grace_timer": grace,
		"grace_callable": grace_cb,
		"probe_timer": probe,
		"probe_callable": probe_cb,
	}
	plugin._clear_pending(rid)
	assert_false(plugin._pending.has(rid), "_clear_pending erases the request entry")
	assert_false(grace.timeout.is_connected(grace_cb),
		"_clear_pending disconnects the compile-grace timer")
	assert_false(probe.timeout.is_connected(probe_cb),
		"_clear_pending disconnects the runtime probe timer")


func test_on_eval_ack_sets_flag() -> void:
	var plugin := McpDebuggerPlugin.new()
	var rid := "rid-ack"
	plugin._pending[rid] = {"connection": null, "acked": false, "compiled": false}
	plugin._on_eval_ack([rid])
	assert_true(plugin._pending[rid]["acked"],
		"mcp:eval_ack flips the pending entry's acked flag")


func test_eval_grace_fires_compile_error_when_acked_but_not_compiled() -> void:
	## The positive compile-failure signal: the game acked (started reload) but
	## never sent mcp:eval_compiled → the source failed to parse.
	var plugin := _ResumeRecordingPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-grace-compile"
	plugin._pending[rid] = {"connection": conn, "acked": true, "compiled": false}
	plugin._on_eval_grace(rid)
	assert_false(plugin._pending.has(rid), "a confirmed compile error clears pending")
	assert_eq(conn.captured.size(), 1, "one deferred reply")
	assert_eq(conn.captured[0]["payload"]["error"]["code"], ErrorCodes.EVAL_COMPILE_ERROR,
		"replies with EVAL_COMPILE_ERROR")
	assert_eq(plugin.resumed, 1, "the compile-error break is resumed like a runtime one")
	conn.free()


func test_eval_grace_defers_when_not_acked() -> void:
	## The fix: a missing ack means the game hasn't serviced the eval yet (busy
	## main thread), NOT a parse error. Must NOT fire EVAL_COMPILE_ERROR and must
	## leave pending intact so the eventual real reply is still delivered.
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-grace-noack"
	plugin._pending[rid] = {"connection": conn, "acked": false, "compiled": false}
	plugin._on_eval_grace(rid)
	assert_true(plugin._pending.has(rid),
		"an un-acked eval is left pending (deferred to the normal timeout)")
	assert_eq(conn.captured.size(), 0, "no false EVAL_COMPILE_ERROR is sent")
	conn.free()


func test_eval_grace_noop_when_already_compiled() -> void:
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-grace-compiled"
	plugin._pending[rid] = {"connection": conn, "acked": true, "compiled": true}
	plugin._on_eval_grace(rid)
	assert_true(plugin._pending.has(rid), "a compiled eval is untouched by the grace timer")
	assert_eq(conn.captured.size(), 0, "no compile error for a compiled eval")
	conn.free()


func test_send_eval_without_active_session_replies_game_not_ready() -> void:
	## #518: with no live debugger session, _send_eval replies with the
	## caller-actionable EVAL_GAME_NOT_READY rather than the opaque INTERNAL_ERROR
	## that the telemetry bucket now reserves for a genuine ~10s eval hang. (The
	## no-session branch returns before touching `tree`, so a bare plugin is safe.)
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null:
		skip("No SceneTree available")
		return
	var plugin := McpDebuggerPlugin.new()
	## Gate BEFORE calling _send_eval: a bare plugin normally has no session, but
	## if one were present _send_eval would take its live path (arm timers, send a
	## real mcp:eval into the running game). Skip first so the test never has side
	## effects in that case rather than bailing after the fact.
	if plugin._game_session() != null:
		skip("an active debugger session is present; no-session branch not exercised")
		return
	var conn := track(_StubConnection.new()) as _StubConnection
	plugin._send_eval(tree, "return 1", "rid-no-session", conn, 10.0)
	assert_eq(conn.captured.size(), 1, "exactly one deferred reply is sent")
	assert_eq(conn.captured[0]["payload"]["error"]["code"], ErrorCodes.EVAL_GAME_NOT_READY,
		"no active debugger session replies with EVAL_GAME_NOT_READY, not INTERNAL_ERROR")
	assert_eq(conn.captured[0]["payload"]["error"]["data"]["sub_code"],
		ErrorCodes.GAME_NOT_READY_SUB_SESSION_GONE)


## Records send_message() traffic so tests can prove the editor's Continue
## equivalents ("continue" + "servers:foreground") were or weren't sent.
## EditorDebuggerSession is an abstract native class that GDScript can neither
## subclass nor instantiate, so this is a plain object with the same three
## methods — resume_breaked_session takes any such object.
class _BreakRecordingSession:
	extends RefCounted
	var sent: Array = []
	var breaked := false

	func is_active() -> bool:
		return true

	func is_breaked() -> bool:
		return breaked

	func send_message(message: String, _data: Array) -> void:
		sent.append(message)


## Counts the resumes the eval error handlers ask for.
class _ResumeRecordingPlugin:
	extends McpDebuggerPlugin
	var resumed := 0

	func _resume_game_after_eval_error(_session_id: int) -> void:
		resumed += 1


class _TwoGamePlugin:
	extends McpDebuggerPlugin
	var sessions := {}

	func _eval_session(session_id: int):
		return sessions.get(session_id)


func test_eval_resume_follows_the_request_after_rebinding() -> void:
	var plugin := _TwoGamePlugin.new()
	var original := _BreakRecordingSession.new()
	var other := _BreakRecordingSession.new()
	original.breaked = true
	other.breaked = true
	plugin.sessions = {0: original, 1: other}
	plugin._game_session_id = 1
	plugin._pending["runtime"] = {"connection": null, "session_id": 0}
	plugin._on_eval_runtime_error(["runtime", "boom"])
	assert_eq(original.sent, ["continue", "servers:foreground"])
	assert_eq(other.sent, [])
	plugin.sessions.erase(0)
	plugin._pending["compile"] = {"connection": null, "session_id": 0, "acked": true}
	plugin._on_eval_grace("compile")
	assert_eq(other.sent, [], "a missing session never falls back to the bound game")


func test_eval_probe_follows_the_request_after_rebinding() -> void:
	## A parked game reports its error only when probed, so a probe sent to the
	## newly bound game would leave the original one parked.
	var plugin := _TwoGamePlugin.new()
	var original := _BreakRecordingSession.new()
	var other := _BreakRecordingSession.new()
	plugin.sessions = {0: original, 1: other}
	plugin._game_session_id = 1
	plugin._pending["probe"] = {"connection": null, "session_id": 0}
	plugin._on_eval_probe_tick("probe")
	plugin._clear_pending("probe")
	assert_eq(original.sent, ["mcp:eval_check"])
	assert_eq(other.sent, [])


func test_send_eval_pre_compile_error_replies_immediately() -> void:
	## A parse error must be caught in the editor: reload() of the exact
	## wrapper source fails here, the request is answered with
	## EVAL_COMPILE_ERROR right away, and no timers/pending state are armed
	## (the broken source never reaches the game process).
	## The editor-side reload logs the parse error as a SCRIPT ERROR: allow its
	## copies, as test_filesystem's broken-script test does.
	for _i in 3:
		expect_script_error_containing("Expected parameter name")
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-pre-compile-error"
	plugin._send_eval(null, "func broken(:", rid, conn, 10.0)
	assert_eq(conn.captured.size(), 1, "exactly one deferred reply is sent")
	assert_eq(conn.captured[0]["payload"]["error"]["code"], ErrorCodes.EVAL_COMPILE_ERROR,
		"a parse error is rejected in the editor with EVAL_COMPILE_ERROR")
	assert_false(plugin._pending.has(rid),
		"no pending entry or timers are armed for a pre-compile failure")
	var message: String = conn.captured[0]["payload"]["error"]["message"]
	assert_true(message.contains("line 1") and message.contains("Expected parameter name"),
		"the reply carries the parser's message at the caller's line")
	conn.free()


func test_compile_reports_caller_lines() -> void:
	## A failed editor-side reload reports the engine's own parse errors, with
	## line numbers shifted back to the caller's code. The reload logs its
	## error as a SCRIPT ERROR: allow its copies.
	for _i in 3:
		expect_script_error_containing("Expected statement, found \"Indent\" instead")
	var mixed: Dictionary = EvalCompileProbe.compile("var a = 1\n\tvar b = 2\nreturn a + b", "_probe")
	assert_false(mixed["ok"], "mixed indentation does not compile")
	var mixed_errors: PackedStringArray = mixed["errors"]
	assert_eq(mixed_errors.size(), 1, "one parse error for one bad line")
	assert_true(mixed_errors[0].begins_with("line 2: Parse Error: "),
		"the parser's message, at the caller's line")
	assert_contains(mixed_errors[0], "Indent", "names the offending indentation")
	var valid: Dictionary = EvalCompileProbe.compile("return 1", "_probe")
	assert_true(valid["ok"], "code that compiles reports no errors")


func test_compile_report_keeps_only_reload_errors() -> void:
	## Errors other code prints during the reload window are not the caller's.
	var entries: Array[Dictionary] = [
		{"function": "Node::_process", "file": "core/foo.cpp", "line": 3, "message": "unrelated"},
		{"function": "GDScript::reload", "file": "built-in", "line": EvalScript.CALLER_FIRST_LINE + 1, "message": "Parse Error: second"},
		{"function": "GDScript::reload", "file": "built-in", "line": EvalScript.CALLER_FIRST_LINE + 1, "message": "Parse Error: second"},
	]
	var report: Dictionary = EvalCompileProbe._report(1, entries, "built-in")
	assert_false(report["ok"], "a failed reload is reported as failing")
	assert_eq(report["errors"], PackedStringArray(["line 2: Parse Error: second"]),
		"only the reload's own errors, once each, at the caller's line")
	assert_true(EvalCompileProbe._report(0, entries, "built-in")["ok"], "a reload that returns OK compiles, whatever else was printed")


func test_compile_preserves_dependency_locations_and_unknown_lines() -> void:
	var entries: Array[Dictionary] = [
		{"function": "GDScript::reload", "file": "res://dep.gd", "line": 17, "message": "broken"},
		{"function": "GDScript::reload", "file": "res://dep.gd", "line": -1, "message": "unknown"},
		{"function": "GDScript::reload", "file": "wrapper", "line": -1, "message": "unknown"},
	]
	var result := EvalCompileProbe._report(1, entries, "wrapper")
	assert_eq(result.errors, PackedStringArray([
		"res://dep.gd: line 17: broken", "res://dep.gd: line -1: unknown", "line -1: unknown",
	]))


func test_send_eval_pre_compile_passes_valid_code() -> void:
	## The pre-compile must not reject valid caller code: "return 1" compiles
	## in the editor, so a failure reply (if any) can only come from the later
	## no-session branch, never EVAL_COMPILE_ERROR.
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-pre-compile-ok"
	plugin._send_eval(null, "return 1", rid, conn, 10.0)
	if conn.captured.is_empty():
		assert_true(true, "no immediate failure for valid code")
	else:
		assert_ne(conn.captured[0]["payload"]["error"]["code"], ErrorCodes.EVAL_COMPILE_ERROR,
			"valid caller code is not rejected by the editor-side pre-compile")
	conn.free()


func test_resume_breaked_session_sends_continue_pair() -> void:
	## In a debug build the eval's runtime error parks the game at a debugger
	## break. Resuming sends the editor Continue button's exact message pair.
	var session := _BreakRecordingSession.new()
	session.breaked = true
	assert_true(McpDebuggerPlugin.resume_breaked_session(session), "a breaked session is resumed")
	assert_eq(session.sent, ["continue", "servers:foreground"],
		"the breaked session receives the editor Continue message pair")


func test_resume_skips_session_without_break() -> void:
	## No break, nothing to resume: a running session — or no session at all —
	## must not receive continue/foreground messages.
	var session := _BreakRecordingSession.new()
	session.breaked = false
	assert_false(McpDebuggerPlugin.resume_breaked_session(session), "a running session needs no resume")
	assert_eq(session.sent, [], "a running session is not touched")
	assert_false(McpDebuggerPlugin.resume_breaked_session(null), "no session, nothing to resume")


func test_on_eval_runtime_error_resumes_after_reply() -> void:
	## Once the error reply is attributed to this eval, the plugin resumes the
	## game that the eval's break parked.
	var plugin := _ResumeRecordingPlugin.new()
	var conn := _StubConnection.new()
	plugin._pending["rid-resume"] = {"connection": conn}
	plugin._on_eval_runtime_error(["rid-resume", "boom"])
	assert_eq(conn.captured.size(), 1, "the error reply is sent as before")
	assert_eq(conn.captured[0]["payload"]["error"]["code"], ErrorCodes.EVAL_RUNTIME_ERROR)
	assert_eq(plugin.resumed, 1, "the reported error resumes the game once")
	conn.free()


func test_eval_error_handlers_resume_without_connection() -> void:
	## The reply has nowhere to go once the MCP connection is gone, but the
	## break the eval caused still has to be undone.
	var plugin := _ResumeRecordingPlugin.new()
	plugin._pending["rid-gone-runtime"] = {"connection": null}
	plugin._on_eval_runtime_error(["rid-gone-runtime", "boom"])
	plugin._pending["rid-gone-grace"] = {"connection": null, "acked": true, "compiled": false}
	plugin._on_eval_grace("rid-gone-grace")
	assert_eq(plugin.resumed, 2, "both error handlers resume with no connection to answer")
	assert_false(plugin._pending.has("rid-gone-runtime") or plugin._pending.has("rid-gone-grace"),
		"both pending entries are cleared")


# --- #518: EVAL_HUNG / EVAL_RESULT_TOO_LARGE classification ---

func test_on_eval_error_maps_allowlisted_code() -> void:
	## The game side attaches a code as mcp:eval_error's optional third payload
	## element (its 8s deadline sends EVAL_HUNG); the editor maps it through.
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-eval-hung"
	plugin._pending[rid] = {"connection": conn}
	plugin._on_eval_error([rid, "Eval exceeded 8s and was aborted", ErrorCodes.EVAL_HUNG])
	assert_eq(conn.captured.size(), 1, "one deferred reply")
	assert_eq(conn.captured[0]["payload"]["error"]["code"], ErrorCodes.EVAL_HUNG,
		"the game-supplied EVAL_HUNG code is mapped through to the reply")
	conn.free()


func test_on_eval_error_legacy_payload_stays_internal_error() -> void:
	## A two-element payload (older game helper mid-update) keeps today's
	## INTERNAL_ERROR fallback — no crash, no behavior change.
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-eval-legacy"
	plugin._pending[rid] = {"connection": conn}
	plugin._on_eval_error([rid, "No code provided"])
	assert_eq(conn.captured[0]["payload"]["error"]["code"], ErrorCodes.INTERNAL_ERROR,
		"a code-less eval_error payload falls back to INTERNAL_ERROR")
	conn.free()


func test_on_eval_error_rejects_unknown_code() -> void:
	## The allowlist keeps a game process from minting arbitrary top-level
	## codes over the debugger channel.
	var plugin := McpDebuggerPlugin.new()
	var conn := _StubConnection.new()
	var rid := "rid-eval-badcode"
	plugin._pending[rid] = {"connection": conn}
	plugin._on_eval_error([rid, "boom", "TOTALLY_MADE_UP"])
	assert_eq(conn.captured[0]["payload"]["error"]["code"], ErrorCodes.INTERNAL_ERROR,
		"an unknown code in the eval_error payload falls back to INTERNAL_ERROR")
	conn.free()


## Flip a bare plugin's flags so get_game_status() reports "live", the state
## the backstop's EVAL_HUNG branch requires.
func _mark_game_live(plugin: McpDebuggerPlugin) -> void:
	plugin._game_run_active = true
	plugin._game_ready = true
	plugin._ready_run_token = plugin._game_run_token


func test_eval_timeout_replies_eval_hung_when_game_live() -> void:
	## #518: the 10s backstop on a live game replies EVAL_HUNG (the eval code
	## never finished), not the opaque INTERNAL_ERROR the telemetry bucket
	## used to hide behind.
	var plugin := McpDebuggerPlugin.new()
	_mark_game_live(plugin)
	var conn := _StubConnection.new()
	var rid := "rid-timeout-live"
	plugin._pending[rid] = {
		"connection": conn,
		"run_token": plugin._game_run_token,
		"acked": true,
		"compiled": true,
	}
	plugin._on_eval_timeout(rid, 10.0)
	assert_false(plugin._pending.has(rid), "the timeout clears the pending entry")
	assert_eq(conn.captured.size(), 1, "one deferred reply")
	var payload: Dictionary = conn.captured[0]["payload"]
	assert_eq(payload["error"]["code"], ErrorCodes.EVAL_HUNG,
		"a live-game eval timeout replies EVAL_HUNG")
	assert_contains(payload["error"]["message"], "never returned",
		"the acked+compiled branch says the eval started and never returned")
	conn.free()


func test_eval_timeout_unacked_names_unserviced_eval() -> void:
	## Never acked = the game's main thread never serviced the eval message —
	## a different failure than an eval that started and hung, and the message
	## says so (still EVAL_HUNG so telemetry counts one bucket).
	var plugin := McpDebuggerPlugin.new()
	_mark_game_live(plugin)
	var conn := _StubConnection.new()
	var rid := "rid-timeout-noack"
	plugin._pending[rid] = {
		"connection": conn,
		"run_token": plugin._game_run_token,
		"acked": false,
		"compiled": false,
	}
	plugin._on_eval_timeout(rid, 10.0)
	var payload: Dictionary = conn.captured[0]["payload"]
	assert_eq(payload["error"]["code"], ErrorCodes.EVAL_HUNG,
		"an unserviced eval still lands in the EVAL_HUNG bucket")
	assert_contains(payload["error"]["message"], "never picked it up",
		"the un-acked branch names the unserviced-message failure")
	conn.free()


func test_eval_timeout_replies_not_ready_when_game_in_break() -> void:
	## #518: a game parked in a debugger break freezes its idle loop, so any
	## awaiting eval rides to the backstop. The plugin already tracks the break
	## (#645); the timeout must attribute it instead of claiming the eval hung.
	var plugin := McpDebuggerPlugin.new()
	_mark_game_live(plugin)
	plugin.note_debug_break(false, "Invalid call. Nonexistent function 'foo' in base 'Nil'.")
	var conn := _StubConnection.new()
	var rid := "rid-timeout-break"
	plugin._pending[rid] = {
		"connection": conn,
		"run_token": plugin._game_run_token,
		"acked": true,
		"compiled": true,
	}
	plugin._on_eval_timeout(rid, 10.0)
	var payload: Dictionary = conn.captured[0]["payload"]
	assert_eq(payload["error"]["code"], ErrorCodes.EVAL_GAME_NOT_READY,
		"a break-parked game replies EVAL_GAME_NOT_READY, not a phantom hang")
	assert_contains(payload["error"]["message"], "debugger break",
		"the break state is named in the message")
	assert_eq(payload["error"]["data"]["sub_code"], ErrorCodes.GAME_NOT_READY_SUB_BREAK)
	conn.free()


func test_eval_timeout_from_prior_run_replies_not_ready() -> void:
	## Model the defensive fallback when replacement-run tracking advances before
	## an old timeout callback observes the cleanup normally owned by end_game_run().
	var plugin := McpDebuggerPlugin.new()
	_mark_game_live(plugin)
	var original_run_token := plugin._game_run_token
	var conn := _StubConnection.new()
	var rid := "rid-timeout-prior-run"
	plugin._pending[rid] = {
		"connection": conn,
		"run_token": original_run_token,
		"acked": true,
		"compiled": true,
	}
	plugin.begin_game_run()
	plugin._game_ready = true
	plugin._ready_run_token = plugin._game_run_token

	plugin._on_eval_timeout(rid, 10.0)

	assert_ne(plugin._game_run_token, original_run_token,
		"the replacement game must have a distinct run token")
	assert_false(plugin._pending.has(rid), "the prior-run timeout is consumed")
	assert_eq(conn.captured.size(), 1, "one deferred failure reply")
	var payload: Dictionary = conn.captured[0]["payload"]
	assert_eq(payload["error"]["code"], ErrorCodes.EVAL_GAME_NOT_READY,
		"a prior-run timeout must not be attributed as a hang in the new game")
	assert_contains(payload["error"]["message"], "game run changed")
	assert_eq(payload["error"]["data"]["sub_code"], ErrorCodes.GAME_NOT_READY_SUB_RUN_CHANGED)
	conn.free()


func test_eval_timeout_unknown_request_no_crash() -> void:
	var plugin := McpDebuggerPlugin.new()
	plugin._on_eval_timeout("unknown-id", 10.0)
	assert_true(true, "a timeout for an already-resolved request is a no-op")


func test_reply_eval_error_records_code_element() -> void:
	## Game side: _reply_eval_error appends the optional code as the third
	## payload element (recorded via the testing seam — EngineDebugger is
	## inactive in the editor test harness).
	var helper: Node = GameHelper.new()
	helper._reply_eval_error("rid-code", "Eval exceeded 8s", ErrorCodes.EVAL_HUNG)
	assert_eq(helper._last_eval_reply.get("kind"), "error")
	assert_eq(helper._last_eval_reply.get("code"), ErrorCodes.EVAL_HUNG,
		"the code rides with the eval_error reply")
	helper.free()


func test_reply_eval_response_normal_value_is_response() -> void:
	var helper: Node = GameHelper.new()
	helper._reply_eval_response("rid-normal", 42)
	assert_eq(helper._last_eval_reply.get("kind"), "response",
		"a small result replies mcp:eval_response as before")
	helper.free()


func test_reply_eval_response_oversized_sends_too_large_error() -> void:
	## #518: a result bigger than the debugger channel can carry must fail
	## fast game-side with EVAL_RESULT_TOO_LARGE — previously the debugger
	## peer dropped the reply silently and the request rode to the 10s
	## backstop as a phantom hang.
	var helper: Node = GameHelper.new()
	var oversized := "x".repeat(GameHelper.EVAL_RESULT_MAX_BYTES + 1024)
	helper._reply_eval_response("rid-huge", oversized)
	assert_eq(helper._last_eval_reply.get("kind"), "error",
		"an oversized result replies with an error, not a doomed response")
	assert_eq(helper._last_eval_reply.get("code"), ErrorCodes.EVAL_RESULT_TOO_LARGE,
		"the oversized result carries EVAL_RESULT_TOO_LARGE")
	assert_contains(str(helper._last_eval_reply.get("message")), "too large",
		"the message names the failure and the byte count")
	helper.free()
