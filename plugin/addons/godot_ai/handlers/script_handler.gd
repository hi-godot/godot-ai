@tool
extends "res://addons/godot_ai/handlers/command_handler.gd"

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const TextPatch := preload("res://addons/godot_ai/utils/text_patch.gd")
const DiagnosticsCapture := preload("res://addons/godot_ai/utils/diagnostics_capture.gd")
const DependentDiagnostics := preload("res://addons/godot_ai/utils/dependent_diagnostics.gd")
const ValidationLogger := preload("res://addons/godot_ai/runtime/validation_logger.gd")

## Handles script creation, reading, attaching, detaching, and symbol inspection.
##
## Two script languages cross this surface (#908). GDScript (`.gd`) is the
## full contract: parse-validated on write, hot-reloaded when already loaded,
## outlined by `find_symbols`. C# (`.cs`) is text-only: the plugin writes the
## bytes and outlines the file, but it never compiles .NET — the caller has
## to build the project (editor Build button or `dotnet build`) to learn
## about compiler errors. Loading a `.cs` requires a .NET-enabled editor;
## resource recognition does not prove its managed class was built. Every
## `.cs` write says so
## (`diagnostics_status: "not_checked"`, `validation_hint`, `dotnet_editor`)
## instead of reporting a plain success the caller could mistake for
## validation.

const LANGUAGE_GDSCRIPT := "gdscript"
const LANGUAGE_CSHARP := "csharp"
const CSHARP_VALIDATION_HINT := (
	"C# is written as text only; Godot AI does not compile .NET. Build the "
	+ "project (editor Build button or `dotnet build`) to surface compiler "
	+ "errors, then filesystem_manage(op=\"scan\") before attaching the script."
)
const UNSUPPORTED_EXTENSION_MESSAGE := (
	"Path must end with .gd or .cs (use filesystem_manage op=\"write_text\" for other text files)"
)
## `script_editor` values on a write response; see refresh_open_script_tab.
const SCRIPT_TAB_RELOADED := "reloaded"
const SCRIPT_TAB_NOT_OPEN := "not_open"
const SCRIPT_TAB_UNSAVED_KEPT := "unsaved_changes_kept"
const SCRIPT_TAB_AUTO_RELOAD_DISABLED := "auto_reload_disabled"
const SCRIPT_TAB_UNAVAILABLE := "unavailable"
const SCRIPT_AUTO_RELOAD_SETTING := "text_editor/behavior/files/auto_reload_scripts_on_external_change"

var _undo_redo: EditorUndoRedoManager
var _connection: McpConnection

# The bounded import-settle window and the deferred completion coroutine
# live on McpResourceIO since #714 — write_file's fresh-`.gd` path shares
# them, so create_script and write_file can't drift apart again (#261).

func _init(undo_redo: EditorUndoRedoManager, connection: McpConnection = null) -> void:
	_undo_redo = undo_redo
	_connection = connection


func create_script(params: Dictionary) -> Dictionary:
	var path: String = params.get("path", "")
	var content: String = params.get("content", "")

	var path_err = McpPathValidator.path_error(path, "path", true)
	if path_err != null:
		return path_err

	var language := script_language(path)
	if language.is_empty():
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, UNSUPPORTED_EXTENSION_MESSAGE)
	var is_csharp := language == LANGUAGE_CSHARP
	var can_settle := not is_csharp or editor_has_dotnet()

	var existed_before := FileAccess.file_exists(path)
	var dependents := prepare_dependents(path, content, params)

	# Shared write path (#714): parent mkdir + write/flush + explicit error
	# check live on McpResourceIO so write_file can't drift from this again.
	var write_failure: Variant = McpResourceIO.write_text_to_disk(path, content)
	if write_failure != null:
		return write_failure

	var data := {
		"path": path,
		"size": content.length(),
		"committed": true,
		"import_settled": existed_before and can_settle,
		"import_settle": "already_known" if existed_before and can_settle else "not_waited",
		"undoable": false,
		"reason": "File system operations cannot be undone via editor undo",
		"language": language,
	}
	if is_csharp:
		_attach_csharp_not_checked(data)
	else:
		_attach_gdscript_diagnostics(data, path, content)

	# A freshly-declared `class_name` is NOT in the global class table until a
	# filesystem scan runs — update_file() below registers the file with the
	# resource pipeline but not the class registry (see the scan() comment).
	# Surface that precisely (only when the class isn't already registered) so a
	# headless caller knows to follow up with filesystem_manage(op="scan")
	# instead of hitting a confusing "Unknown type" / "Unknown resource type" on
	# the very next call. We don't scan here — a scan() per create is the exact
	# SIGABRT race documented below; the explicit op is single-flight.
	# Skip the hint when the script failed to parse: a scan won't register a
	# class from a broken script, so pointing at op="scan" would steer the caller
	# away from the real fix (the parse error already attached above).
	var declared_class := "" if is_csharp else _extract_class_name(content)
	if (
		not declared_class.is_empty()
		and not _script_has_error_diagnostics(data)
		and not _class_name_registered(declared_class)
	):
		data["class_name"] = declared_class
		data["class_registration"] = "scan_required"
		data["class_registration_hint"] = (
			"New class_name '%s' isn't in the global class table yet. " % declared_class
			+ "Call filesystem_manage(op=\"scan\") if it won't resolve on the next "
			+ "call (e.g. resource_manage op=\"create\", or used as a type in another "
			+ "script). The editor also registers it on its next filesystem scan or "
			+ "when its window regains focus."
		)

	# An overwrite can target a script that is already loaded (attached to a
	# node, preloaded, open in the script editor). Registering the bytes with
	# the editor leaves that live GDScript on the old source (#937), so the very
	# next call would run stale code after a "successful" write. Refresh it
	# BEFORE registering the file: a GUI editor loads the script inside
	# update_file() (see _refresh_loaded_gdscript for the ordering contract).
	if existed_before:
		if is_csharp:
			_mark_csharp_not_reloaded(data)
		else:
			_refresh_loaded_gdscript(data, path, content)

	_register_written_file(path)
	finish_dependents(data, dependents)
	# The loaded script is fresh; an open Script Editor tab is not (#1272).
	refresh_open_script_tab(data, path, content)

	# `.gd.uid` is the sidecar Godot generates on scan; list both so the caller
	# can rm the full set in one go. A `.cs` only gets a sidecar on a .NET
	# editor build, where the C# loader registers it as a resource.
	McpResourceIO.attach_cleanup_hint(data, existed_before, _cleanup_paths(path, is_csharp))

	# scan() is async — ResourceLoader.exists(path) returns false until Godot's
	# filesystem pipeline finishes. If we reply now, an immediate attach_script
	# races and 404s (#261). Defer the response until the resource is visible
	# (or a bounded timeout elapses). For freshly-created files we wait; on
	# overwrite the resource was already known to ResourceLoader, so reply now.
	# A `.cs` on a non-.NET editor never becomes a resource at all — waiting
	# would burn the whole settle window for nothing, so reply synchronously.
	var request_id: String = params.get("_request_id", "")
	if can_settle and not existed_before and _connection != null and not request_id.is_empty():
		McpResourceIO.finish_text_write_deferred(_connection, request_id, path, data)
		return McpDispatcher.DEFERRED_RESPONSE

	# Synchronous fallback: batch_execute (no request_id) and unit-test contexts
	# (no connection) get the immediate reply that the previous behaviour gave.
	return {"data": data}


## Which authoring contract a script path falls under: LANGUAGE_GDSCRIPT,
## LANGUAGE_CSHARP, or "" for anything the script tools refuse.
static func script_language(path: String) -> String:
	if path.ends_with(".gd"):
		return LANGUAGE_GDSCRIPT
	if path.ends_with(".cs"):
		return LANGUAGE_CSHARP
	return ""


## True on a .NET-enabled editor build. `CSharpScript` is registered with
## ClassDB only when the mono module is compiled in, which is exactly when
## ResourceLoader can load a `.cs` (and when Godot writes its `.cs.uid`).
## A string lookup, so it parses on every supported engine.
static func editor_has_dotnet() -> bool:
	return ClassDB.class_exists("CSharpScript")


## The `.cs` counterpart of `_attach_gdscript_diagnostics`: same response
## keys so a caller reads one shape, but `diagnostics_status` says the file
## was NOT validated. An empty `diagnostics` array on its own would read as
## "checked, clean", which is the trap #908 is about.
static func _attach_csharp_not_checked(data: Dictionary) -> void:
	data["diagnostics"] = []
	data["diagnostics_detail"] = "none"
	data["diagnostics_scope"] = "this_file"
	data["diagnostics_status"] = "not_checked"
	data["validation_hint"] = CSHARP_VALIDATION_HINT
	data["dotnet_editor"] = editor_has_dotnet()


## The `.cs` counterpart of `_refresh_loaded_gdscript`: C# never hot-reloads
## from source — the assembly has to be rebuilt — so "the bytes changed" is
## all a write can promise.
static func _mark_csharp_not_reloaded(data: Dictionary) -> void:
	data["reloaded"] = false
	data["reload_reason"] = "csharp_requires_build"


static func _cleanup_paths(path: String, is_csharp: bool) -> Array:
	if is_csharp and not editor_has_dotnet():
		return [path]
	return [path, path + ".uid"]


## Return the end of a backslash-newline continuation, or the unchanged
## position. GDScript accepts LF and CRLF here.
static func _header_continuation_end(content: String, pos: int) -> int:
	if content.substr(pos, 2) == "\\\n":
		return pos + 2
	if content.substr(pos, 3) == "\\\r\n":
		return pos + 3
	return pos


## Skip one single- or triple-quoted literal, including embedded newlines.
## An odd run of backslashes escapes the first quote, including in raw strings.
## Searching for delimiters avoids walking large literal bodies character by character.
static func _skip_header_literal(content: String, pos: int) -> int:
	var quote := content[pos]
	var delimiter := quote.repeat(3) if content.substr(pos, 3) == quote.repeat(3) else quote
	var start := pos + delimiter.length()
	var cursor := start
	while true:
		var close := content.find(delimiter, cursor)
		if close < 0:
			return content.length()
		var before := close - 1
		while before >= start and content[before] == "\\":
			before -= 1
		if (close - before - 1) % 2 == 0:
			return close + delimiter.length()
		cursor = close + 1
	return content.length()


## Skip header trivia, reporting whether an explicit logical-line continuation
## led to the next token. Inline mode does not consume an ordinary newline.
static func _skip_header_trivia(content: String, pos: int, inline: bool = false) -> Vector2i:
	var continued := false
	while pos < content.length():
		var ch := content[pos]
		if ch in [" ", "\t"] or ((not inline or continued) and ch in ["\r", "\n"]):
			pos += 1
		elif not inline and ch == ";":
			continued = false
			pos += 1
		elif (not inline or continued) and ch == "#":
			var newline := content.find("\n", pos)
			pos = content.length() if newline < 0 else newline + 1
		else:
			var next := _header_continuation_end(content, pos)
			if next == pos:
				break
			continued = true
			pos = next
	return Vector2i(pos, int(continued))


## Skip an extends statement or the argument list of a header annotation.
## Quotes and comments are lexical, not declaration text.
static func _skip_header_clause(content: String, pos: int, annotation: bool) -> int:
	var depth := 0
	while pos < content.length():
		var ch := content[pos]
		if ch in ["'", "\""]:
			pos = _skip_header_literal(content, pos)
			continue
		if ch == "#":
			var newline := content.find("\n", pos)
			pos = content.length() if newline < 0 else newline
			continue
		var continuation := _header_continuation_end(content, pos)
		if continuation != pos:
			pos = continuation
			continue
		if ch == "(":
			depth += 1
		elif ch == ")":
			depth -= 1
			if annotation and depth == 0:
				return pos + 1
		elif depth == 0 and ch in ["\r", "\n", ";"]:
			return pos + 1
		pos += 1
	return pos


static func _header_class_identifier(content: String, pos: int) -> String:
	# A keyword boundary is required. Only a continued logical line may
	# contain a newline or comment before the identifier.
	var start := pos
	pos = _skip_header_trivia(content, pos, true).x
	if pos == start:
		return ""
	start = pos
	# Preserve the legacy comma/icon and same-line extends forms. A comment
	# requires no preceding whitespace; it terminates the identifier too.
	while pos < content.length() and content[pos] not in [" ", "\t", "\r", "\n", "#", ",", ";", "\\"]:
		pos += 1
	if pos < content.length() and content[pos] == "\\" and _header_continuation_end(content, pos) == pos:
		return ""
	var name := content.substr(start, pos - start)
	return name if name.is_valid_unicode_identifier() else ""


## Extract the root class declaration, not text in a comment, literal or inner
## class. GDScript's root header may contain annotations, standalone strings
## and extends before class_name. Do not scan the script body: this is a small
## lexical header reader, not a second GDScript parser; diagnostics still
## determine whether the written script is valid.
static func _extract_class_name(content: String) -> String:
	var pos := 1 if content.begins_with(String.chr(0xfeff)) else 0
	var continued_annotation := false
	while pos < content.length():
		var trivia := _skip_header_trivia(content, pos)
		pos = trivia.x
		var continued := continued_annotation or trivia.y != 0
		continued_annotation = false
		if pos >= content.length():
			break
		# An indented statement is not a root header declaration. Spaces
		# after a same-line annotation or semicolon are not indentation.
		var before := pos - 1
		while before >= 0 and content[before] in [" ", "\t"]:
			before -= 1
		if not continued and before < pos - 1 \
				and (before < 0 or content[before] in ["\n", "\r", String.chr(0xfeff)]):
			break
		var ch := content[pos]
		if content.substr(pos, 10) == "class_name":
			return _header_class_identifier(content, pos + 10)
		if content.substr(pos, 7) == "extends" and pos + 7 < content.length() \
				and (content[pos + 7] in [" ", "\t", "'", "\""] \
				or _header_continuation_end(content, pos + 7) != pos + 7):
			pos = _skip_header_clause(content, pos + 7, false)
		elif ch == "@":
			pos += 1
			while pos < content.length() and content[pos] not in [" ", "\t", "\r", "\n", "(", "#", ";", "\\"]:
				pos += 1
			var annotation_trivia := _skip_header_trivia(content, pos, true)
			pos = annotation_trivia.x
			if pos < content.length() and content[pos] == "(":
				pos = _skip_header_clause(content, pos, true)
			else:
				# @tool followed by a continued class_name may legitimately
				# place the declaration on an indented physical line.
				continued_annotation = annotation_trivia.y != 0
		elif ch in ["'", "\""]:
			pos = _skip_header_literal(content, pos)
		elif ch == "r" and pos + 1 < content.length() and content[pos + 1] in ["'", "\""]:
			pos = _skip_header_literal(content, pos + 1)
		else:
			# The first non-header code starts the body.
			break
	return ""


## True if create_script's diagnostics captured a parse error for this script.
## Used to suppress the "scan_required" hint when the class can't register
## anyway — see create_script.
static func _script_has_error_diagnostics(data: Dictionary) -> bool:
	for diag in data.get("diagnostics", []):
		if diag is Dictionary and diag.get("level", "") == "error":
			return true
	return false


## True if `cn` is already usable as a type — an engine built-in (ClassDB) or an
## already-registered project global class. A brand-new class_name returns false
## until a filesystem scan registers it.
static func _class_name_registered(cn: String) -> bool:
	if ClassDB.class_exists(cn):
		return true
	for entry in ProjectSettings.get_global_class_list():
		if entry.get("class", "") == cn:
			return true
	return false


func read_script(params: Dictionary) -> Dictionary:
	var path: String = params.get("path", "")

	var path_err = McpPathValidator.read_error(path, "path")
	if path_err != null:
		return path_err

	if not FileAccess.file_exists(path):
		return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "File not found: %s" % path)

	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to open file: %s" % path)

	var content := file.get_as_text()
	file.close()

	return {
		"data": {
			"path": path,
			"content": content,
			"size": content.length(),
			"line_count": content.count("\n") + (1 if not content.is_empty() else 0),
		}
	}


## Instance (not static) despite using no instance state: tests stub
## `_capture_gdscript_load_diagnostics` via subclass override, and static
## calls bind lexically — see test_script.gd. filesystem_handler shares
## this by instantiating a bare ScriptHandler (#714).
func _attach_gdscript_diagnostics(data: Dictionary, path: String, content: String) -> void:
	var validation := _validate_gdscript_source(content, path)
	var diagnostics: Array = []
	var diagnostics_detail := "none"
	var diagnostics_status := "checked"

	if not validation.get("ok", true):
		var capture := _capture_gdscript_load_diagnostics(path)
		diagnostics = capture.get("diagnostics", [])
		diagnostics_detail = capture.get("diagnostics_detail", "none")
		diagnostics_status = capture.get("diagnostics_status", "checked")
	if not validation.get("ok", true) and diagnostics.is_empty():
		diagnostics.append(_fallback_gdscript_diagnostic(path, validation.get("error_code", FAILED), content))
		diagnostics_detail = "fallback"
	data["diagnostics"] = diagnostics
	data["diagnostics_detail"] = diagnostics_detail
	data["diagnostics_scope"] = "this_file"
	data["diagnostics_status"] = diagnostics_status


## Register just this file with the editor instead of a full recursive
## scan(). A scan() per write stacks `update_scripts_classes` /
## `update_script_paths_documentation` WorkerThreadPool tasks under concurrent
## script creation ("Task ... already exists" / "!tasks.has(p_task)"), which
## races the global-class registry and can SIGABRT in
## ScriptServer::remove_global_class_by_path (see dsarno/godot#6).
## update_file() is the single-file path the rest of the plugin already uses.
##
## Call it only after `_refresh_loaded_gdscript` has taken its decision (see
## the ordering contract there). Instance (not static) so a test can stand in
## for what a GUI editor does inside update_file() — load or reload the
## script — and lock that ordering from a headless run.
func _register_written_file(path: String) -> void:
	var efs := EditorInterface.get_resource_filesystem()
	if efs != null:
		efs.update_file(path)


## Bring an already-loaded GDScript back in step with the bytes just written.
##
## ResourceLoader caches GDScript by path, and registering the write with
## EditorFileSystem does not refresh that cache in a headless editor — so after
## a successful write, a script that a node, a preload(), or the script editor
## already holds keeps executing the previous source (#937). When the path is
## cached and the new source parsed, push the source into the live object and
## reload it in place (keep_state so existing instances survive). Reports
## `reloaded` plus a `reload_reason` when it did not, so a caller can tell
## "the file changed" from "the code changed".
##
## Ordering contract: this runs BEFORE `_register_written_file`. A GUI editor
## (not a headless one — EditorNode's cmdline mode skips the step) runs its
## script-documentation pass synchronously inside update_file(), which
## ResourceLoader.load()s the script, caching a never-loaded one, and
## reload_from_file()s a cached one that is not open in the script editor.
## Deciding after that call reports a false `already_current` for a script
## nobody held (instead of `not_loaded`) and for one this helper should have
## refreshed itself. The question is what was loaded before the write, so it
## is answered first; the editor's own pass then meets the same bytes.
##
## Skipped when validation failed: the diagnostics capture above has already
## reloaded the shared GDScriptCache entry with the broken source, so there is
## no good code to push; `reload_reason: parse_error` tells the caller the
## loaded code did NOT change to something runnable.
static func _refresh_loaded_gdscript(data: Dictionary, path: String, content: String) -> void:
	data["reloaded"] = false
	if _script_has_error_diagnostics(data):
		data["reload_reason"] = "parse_error"
		return
	if not ResourceLoader.has_cached(path):
		data["reload_reason"] = "not_loaded"
		return
	var loaded := ResourceLoader.load(path)
	if not (loaded is GDScript):
		data["reload_reason"] = "not_gdscript"
		return
	var script := loaded as GDScript
	if script.source_code == content:
		data["reloaded"] = true
		data["reload_reason"] = "already_current"
		return
	script.source_code = content
	var err := script.reload(true)
	if err != OK:
		data["reload_reason"] = "reload_failed"
		data["reload_error"] = err
		return
	data["reloaded"] = true


## Bring a Script Editor tab that already shows `path` in step with the bytes
## just written, and report what happened as `data.script_editor` (#1272).
## Shared by script_create, script_patch and filesystem write_text.
##
## Godot compares open tabs with the disk only when the editor window regains
## focus or before its own save, so a tab open during an MCP write kept the old
## text while the user stayed in the editor, and a later save could write that
## stale buffer back over the fresh file. `ScriptEditor.reload_open_files()`
## (bound since 4.7) runs that same check now: every tab whose file changed on
## disk reloads silently when it has no unsaved edits and the editor setting
## `auto_reload_scripts_on_external_change` is on; otherwise Godot opens its
## "files changed on disk" dialog. Values:
##
## - `reloaded`: the tab had no unsaved edits and now shows the written text.
## - `not_open`: no Script Editor tab shows this file.
## - `unsaved_changes_kept`: the tab has unsaved edits. Nothing is reloaded and
##   no dialog is opened here; Godot asks on its next disk check (focus-in or
##   before saving that one script). `save_all_scripts()`, which Godot also
##   runs when saving a scene, skips that check and writes the buffer back.
## - `auto_reload_disabled`: the tab is clean but the user turned automatic
##   reload off, so it is left for Godot to ask about on its next disk check.
## - `unavailable`: this editor has no Script Editor.
##
## The handler runs from the dispatcher's main-thread queue, never from a
## WebSocket callback, so the reload below happens synchronously and only
## Godot's own dialog (if any) is deferred.
static func refresh_open_script_tab(data: Dictionary, path: String, content: String) -> void:
	data["script_editor"] = _refresh_open_script_tab(
		EditorInterface.get_script_editor(), path, content, _script_auto_reload_enabled()
	)


## The decision behind refresh_open_script_tab, with the editor and the
## auto-reload preference passed in so tests can use a stand-in editor.
## `script_editor` is duck-typed: get_unsaved_files(), get_open_scripts(),
## get_open_script_editors() and reload_open_files(), as on ScriptEditor.
static func _refresh_open_script_tab(
	script_editor: Object, path: String, content: String, auto_reload: bool
) -> String:
	if not is_instance_valid(script_editor):
		return SCRIPT_TAB_UNAVAILABLE
	var target := path.simplify_path()
	var unsaved: PackedStringArray = script_editor.get_unsaved_files()
	for unsaved_path: String in unsaved:
		if unsaved_path.simplify_path() == target:
			return SCRIPT_TAB_UNSAVED_KEPT
	if _open_script_index(script_editor.get_open_scripts(), target) < 0:
		return SCRIPT_TAB_NOT_OPEN
	if not auto_reload:
		return SCRIPT_TAB_AUTO_RELOAD_DISABLED
	script_editor.reload_open_files()
	# Godot compares modification times in whole seconds, so a write in the
	# same second as the tab's last load or reload (two quick patches) looks
	# unchanged and is skipped. The tab is known clean here, so finish the job
	# the way Godot's own reload would.
	var code_edit := _open_script_code_edit(script_editor, target)
	if code_edit != null and _eol_normalized(code_edit.text) != _eol_normalized(content):
		_replace_clean_tab_text(code_edit, content)
	return SCRIPT_TAB_RELOADED


static func _script_auto_reload_enabled() -> bool:
	var settings := EditorInterface.get_editor_settings()
	if settings == null or not settings.has_setting(SCRIPT_AUTO_RELOAD_SETTING):
		return true  # Godot's default.
	return bool(settings.get_setting(SCRIPT_AUTO_RELOAD_SETTING))


static func _open_script_index(open_scripts: Array, target: String) -> int:
	for i in open_scripts.size():
		var script := open_scripts[i] as Resource
		if script != null and script.resource_path.simplify_path() == target:
			return i
	return -1


## The CodeEdit of the open Script tab for `target`, or null if it cannot be
## identified. ScriptEditor lists tabs (get_open_script_editors) and the
## scripts they edit (get_open_scripts) separately. Both walk the tabs in
## order, but get_open_scripts skips text-file tabs (TextFile, JSON), so when
## the lengths differ only the ScriptTextEditor tabs line up with it.
static func _open_script_code_edit(script_editor: Object, target: String) -> CodeEdit:
	var scripts: Array = script_editor.get_open_scripts()
	var index := _open_script_index(scripts, target)
	if index < 0:
		return null
	var tabs: Array = script_editor.get_open_script_editors()
	if tabs.size() != scripts.size():
		tabs = tabs.filter(
			func(tab: Object) -> bool: return tab != null and tab.is_class("ScriptTextEditor")
		)
	if tabs.size() != scripts.size():
		return null
	var tab: Object = tabs[index]
	if tab == null or not tab.has_method("get_base_editor"):
		return null
	return tab.call("get_base_editor") as CodeEdit


## Godot's TextEditorBase::reload_text through the public CodeEdit API: new
## text, caret and scroll kept, and the text tagged as the saved version so
## the tab stays clean. Only reached for a tab without unsaved edits.
static func _replace_clean_tab_text(code_edit: CodeEdit, content: String) -> void:
	var caret_line := code_edit.get_caret_line()
	var caret_column := code_edit.get_caret_column()
	var h_scroll := code_edit.scroll_horizontal
	var v_scroll := code_edit.scroll_vertical
	code_edit.text = content
	code_edit.set_caret_line(mini(caret_line, code_edit.get_line_count() - 1), false)
	code_edit.set_caret_column(caret_column, false)
	code_edit.scroll_horizontal = h_scroll
	code_edit.scroll_vertical = v_scroll
	code_edit.tag_saved_version()
	# set_text() emits no text_changed, so the tab's CodeTextEditor never
	# restarts its validation timer; reload_text calls _validate_script() here.
	# Its only listeners are that timer and the find bar's result count, and the
	# saved version tagged above keeps the tab clean.
	code_edit.text_changed.emit()


static func _eol_normalized(text: String) -> String:
	return text.replace("\r\n", "\n")


## Shared opt-in across all three text write routes. Default is unchanged.
static func prepare_dependents(path: String, new_content: String, params: Dictionary,
		old_content: Variant = null) -> Dictionary:
	if not path.ends_with(".gd") or params.get("check_dependents", false) != true:
		return {}
	var previous := ""
	if old_content is String:
		previous = old_content
	elif FileAccess.file_exists(path):
		if McpPathValidator.read_error(path) != null:
			return DependentDiagnostics.unavailable("read_refused")
		var file := FileAccess.open(path, FileAccess.READ)
		if file == null or file.get_length() > DependentDiagnostics.MAX_FILE_BYTES:
			return DependentDiagnostics.unavailable("target_source_unavailable")
		previous = file.get_as_text()
	var old_class := _extract_class_name(previous)
	if not old_class.is_empty() and not _class_name_registered(old_class):
		return DependentDiagnostics.unavailable("class_registration_changed")
	return DependentDiagnostics.prepare(path, old_class,
		_extract_class_name(new_content), _validate_gdscript_source)


static func finish_dependents(data: Dictionary, state: Dictionary) -> void:
	if state.is_empty():
		return
	var ready: bool = data.get("diagnostics_status") == "checked" \
			and not _script_has_error_diagnostics(data)
	# When the target had a cached dependency, a failed refresh cannot prove
	# the second compile saw the new source.
	if data.get("reload_reason") in ["reload_failed", "parse_error", "not_gdscript"]:
		ready = false
	DependentDiagnostics.finish(data, state, ready)


static func _validate_gdscript_source(content: String, path: String) -> Dictionary:
	var already_loaded := ResourceLoader.has_cached(path)
	var script := GDScript.new()
	## Give analysis its real path without taking over a live ResourceCache entry.
	script.set_path_cache(path)
	script.source_code = content
	var err := script.reload()
	if already_loaded:
		## Leave the live script's cache entry and identity untouched.
		script.set_path_cache("")
	else:
		## Unlike set_path_cache(), set_path also detaches the validation entry
		## from GDScriptCache's disk-path key. Otherwise a second cold write
		## validates new bytes while the first normal load still finds old code.
		script.resource_path = ""
	return {
		"ok": err == OK,
		"error_code": err,
	}


func _capture_gdscript_load_diagnostics(path: String) -> Dictionary:
	var buffer := McpEditorLogBuffer.new()
	var logger := ValidationLogger.new(buffer)
	var capture := DiagnosticsCapture.capture_this_file(buffer, path, func() -> Dictionary:
		OS.add_logger(logger)
		# ResourceLoader.load() reports parse failure instead of throwing, and
		# a failed GDScript parse does not execute user code; remove immediately
		# after the synchronous load to keep the private capture window tiny.
		ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE)
		OS.remove_logger(logger)
		return {}
	)
	return capture


static func _fallback_gdscript_diagnostic(path: String, error_code: int, content: String) -> Dictionary:
	var line := _fallback_gdscript_error_line(content)
	return {
		"source": "editor",
		"level": "error",
		"text": "GDScript reload failed with error code %d." % error_code,
		"path": path,
		"line": line,
		"function": "GDScript::reload",
		"details": {
			"code": "gdscript_reload_failed",
			"error_code": error_code,
			"fallback_line": true,
			"source": {
				"path": path,
				"line": line,
			},
		},
	}


static func _fallback_gdscript_error_line(content: String) -> int:
	var lines := content.split("\n")
	for i in range(lines.size() - 1, -1, -1):
		if not str(lines[i]).strip_edges().is_empty():
			return i + 1
	return 1


func patch_script(params: Dictionary) -> Dictionary:
	var path: String = params.get("path", "")
	var old_text: String = params.get("old_text", "")
	var new_text: String = params.get("new_text", "")
	var replace_all: bool = params.get("replace_all", false)

	var path_err = McpPathValidator.path_error(path, "path", true)
	if path_err != null:
		return path_err
	if not "old_text" in params:
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: old_text")
	if not "new_text" in params:
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: new_text")
	var language := script_language(path)
	if language.is_empty():
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, UNSUPPORTED_EXTENSION_MESSAGE)
	var is_csharp := language == LANGUAGE_CSHARP
	if old_text.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "old_text must not be empty")

	var read := FileAccess.open(path, FileAccess.READ)
	if read == null:
		return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "File not found or unreadable: %s" % path)
	var content := read.get_as_text()
	read.close()

	var found := TextPatch.locate(path, content, old_text, new_text, replace_all)
	if found.has("error"):
		return found
	old_text = found.old_text
	new_text = found.new_text
	var match_count: int = found.count

	var new_content: String
	var replacements: int
	if replace_all:
		new_content = content.replace(old_text, new_text)
		replacements = match_count
	else:
		var idx := content.find(old_text)
		new_content = content.substr(0, idx) + new_text + content.substr(idx + old_text.length())
		replacements = 1

	var dependents := prepare_dependents(path, new_content, params, content)

	# Shared write path (#714). No import-settle deferral here: the file
	# already exists, so ResourceLoader knows it and there is no scan to wait
	# for — same rationale as create_script's overwrite arm.
	var write_failure: Variant = McpResourceIO.write_text_to_disk(path, new_content)
	if write_failure != null:
		return write_failure

	var data := {
		"path": path,
		"replacements": replacements,
		"size": new_content.length(),
		"old_size": content.length(),
		"undoable": false,
		"reason": "File system operations cannot be undone via editor undo",
		"language": language,
	}
	if is_csharp:
		_attach_csharp_not_checked(data)
		_mark_csharp_not_reloaded(data)
	else:
		_attach_gdscript_diagnostics(data, path, new_content)
		# The file is fresh but any already-loaded GDScript for it is not (#937);
		# make "patch succeeded" mean the loaded code changed, not just the bytes.
		# Decide and refresh before registering the file with the editor — a GUI
		# editor loads the script inside update_file() (see _refresh_loaded_gdscript).
		_refresh_loaded_gdscript(data, path, new_content)
	_register_written_file(path)
	finish_dependents(data, dependents)
	refresh_open_script_tab(data, path, new_content)

	return {"data": data}


func attach_script(params: Dictionary) -> Dictionary:
	var node_path: String = params.get("path", "")
	var script_path: String = params.get("script_path", "")

	if node_path.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: path")

	if script_path.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: script_path")

	var spath_err = McpPathValidator.loadable_error(script_path, "script_path")
	if spath_err != null:
		return spath_err

	# A `.cs` is a Script only where the mono module exists. Without it the
	# generic "Script not found" below would send the caller hunting for a
	# path problem that isn't one (#908).
	var is_csharp := script_language(script_path) == LANGUAGE_CSHARP
	if is_csharp and not editor_has_dotnet():
		return ErrorCodes.make(
			ErrorCodes.VALUE_OUT_OF_RANGE,
			"script_path: %s is a C# script but this editor build has no .NET support " % script_path
			+ "(CSharpScript is unavailable). Run a .NET-enabled Godot build, or attach a .gd script.",
		)

	var _resolved := McpNodeValidator.resolve_or_error(node_path, "node_path", "", true)
	if _resolved.has("error"):
		return _resolved
	var node: Node = _resolved.node
	var _scene_root: Node = _resolved.scene_root

	if not ResourceLoader.exists(script_path):
		return ErrorCodes.make(
			ErrorCodes.RESOURCE_NOT_FOUND,
			"Script not found: %s" % script_path + _csharp_load_hint(is_csharp),
		)

	var script: Script = load(script_path)
	if script == null:
		return ErrorCodes.make(
			ErrorCodes.INTERNAL_ERROR,
			"Failed to load script: %s" % script_path + _csharp_load_hint(is_csharp),
		)

	var old_script: Script = node.get_script()

	_undo_redo.create_action("MCP: Attach script to %s" % node.name)
	_undo_redo.add_do_method(node, "set_script", script)
	_undo_redo.add_undo_method(node, "set_script", old_script)
	_undo_redo.commit_action()

	return {
		"data": {
			"path": node_path,
			"script_path": script_path,
			"had_previous_script": old_script != null,
			"undoable": true,
		}
	}


## Appended to attach_script's load failures for a `.cs`: on a .NET editor
## the usual reason is that the assembly hasn't been built since the file
## appeared, not that the path is wrong.
static func _csharp_load_hint(is_csharp: bool) -> String:
	if not is_csharp:
		return ""
	return (
		" (check the C# source path and build the project assembly using the "
		+ "editor Build button or `dotnet build`, then filesystem_manage(op=\"scan\"); "
		+ "resource recognition alone does not verify a compiled class)"
	)


func detach_script(params: Dictionary) -> Dictionary:
	var node_path: String = params.get("path", "")

	if node_path.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: path")

	var _resolved := McpNodeValidator.resolve_or_error(node_path, "node_path", "", true)
	if _resolved.has("error"):
		return _resolved
	var node: Node = _resolved.node
	var _scene_root: Node = _resolved.scene_root

	var old_script: Script = node.get_script()
	if old_script == null:
		return {"data": {"path": node_path, "had_script": false, "undoable": false, "reason": "No script attached"}}

	_undo_redo.create_action("MCP: Detach script from %s" % node.name)
	_undo_redo.add_do_method(node, "set_script", null)
	_undo_redo.add_undo_method(node, "set_script", old_script)
	_undo_redo.commit_action()

	return {
		"data": {
			"path": node_path,
			"removed_script": old_script.resource_path if old_script.resource_path else "(inline)",
			"undoable": true,
		}
	}


func find_symbols(params: Dictionary) -> Dictionary:
	var path: String = params.get("path", "")

	var path_err = McpPathValidator.read_error(path, "path")
	if path_err != null:
		return path_err

	var language := script_language(path)
	if language.is_empty():
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "Cannot outline %s: path must end with .gd or .cs (use filesystem_manage op=\"read_text\" for other text files)" % path)

	if not FileAccess.file_exists(path):
		return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "File not found: %s" % path)

	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to open file: %s" % path)

	var content := file.get_as_text()
	file.close()

	if language == LANGUAGE_CSHARP:
		return {"data": _csharp_symbols(path, content)}

	var functions: Array[Dictionary] = []
	var signals_list: Array[String] = []
	var exports: Array[Dictionary] = []
	var class_name_str := _extract_class_name(content)
	var extends_str := ""

	var lines := content.split("\n")
	for i in lines.size():
		var line := lines[i].strip_edges()

		# extends
		if line.begins_with("extends "):
			extends_str = line.substr(8).strip_edges()

		# signal
		if line.begins_with("signal "):
			var sig_text := line.substr(7).strip_edges()
			# Strip any parameters for the name
			var paren_idx := sig_text.find("(")
			if paren_idx >= 0:
				signals_list.append(sig_text.substr(0, paren_idx).strip_edges())
			else:
				signals_list.append(sig_text)

		# func (including `static func` — strip the leading `static ` first)
		var func_line := line.substr(7).strip_edges() if line.begins_with("static func ") else line
		if func_line.begins_with("func "):
			var func_text := func_line.substr(5).strip_edges()
			var paren_idx := func_text.find("(")
			if paren_idx >= 0:
				functions.append({
					"name": func_text.substr(0, paren_idx).strip_edges(),
					"line": i + 1,
				})

		# @export
		if line.begins_with("@export"):
			# Next non-empty line should have the var declaration
			# But often export and var are on the same logical flow
			# Try to find "var" on the same line or the next line
			var var_line := line
			if var_line.find("var ") == -1 and i + 1 < lines.size():
				var_line = lines[i + 1].strip_edges()
			var var_idx := var_line.find("var ")
			if var_idx >= 0:
				var rest := var_line.substr(var_idx + 4).strip_edges()
				# Extract variable name (up to : or = or end)
				var end_idx := rest.length()
				for ch_idx in rest.length():
					if rest[ch_idx] == ":" or rest[ch_idx] == "=" or rest[ch_idx] == " ":
						end_idx = ch_idx
						break
				exports.append({
					"name": rest.substr(0, end_idx),
					"line": i + 1,
				})

	return {
		"data": {
			"path": path,
			"language": LANGUAGE_GDSCRIPT,
			"class_name": class_name_str,
			"extends": extends_str,
			"functions": functions,
			"signals": signals_list,
			"exports": exports,
			"function_count": functions.size(),
			"signal_count": signals_list.size(),
			"export_count": exports.size(),
		}
	}


# ----- C# outline ------------------------------------------------------------

## Lines that start with one of these can still match the method pattern
## (`else if (`, `return Foo(`, `new Bar(`), so they're skipped by first word.
const _CSHARP_CONTROL_WORDS: PackedStringArray = [
	"if", "else", "for", "foreach", "while", "do", "switch", "case", "catch",
	"using", "return", "new", "throw", "await", "lock", "yield", "goto",
]

## Same outline shape as the GDScript branch, from a line-based scan (no
## Roslyn here). Mirrors Godot's C# conventions: the first `class` is the
## script class and its first base type is `extends`; `[Signal]` marks a
## delegate whose Godot signal name drops the `EventHandler` suffix;
## `[Export]` marks the next field or property. Attributes may sit on their
## own line or share the member's line, and may stack (`[Export] [Obsolete]`).
static func _csharp_symbols(path: String, content: String) -> Dictionary:
	var functions: Array[Dictionary] = []
	var signals_list: Array[String] = []
	var exports: Array[Dictionary] = []
	var class_name_str := ""
	var extends_str := ""

	var class_re := RegEx.create_from_string(
		"^(?:(?:public|internal|private|protected|static|partial|abstract|sealed)\\s+)*"
		+ "class\\s+([A-Za-z_][A-Za-z0-9_]*)(?:\\s*<[^>]*>)?(?:\\s*:\\s*([A-Za-z_][A-Za-z0-9_.]*))?"
	)
	var method_re := RegEx.create_from_string(
		"^(?:(?:public|private|protected|internal|static|override|virtual|abstract|async|sealed|new|partial|extern|unsafe)\\s+)*"
		+ "[A-Za-z_][A-Za-z0-9_<>\\[\\],.?]*\\s+([A-Za-z_][A-Za-z0-9_]*)\\s*(?:<[^>]*>)?\\s*\\("
	)
	var delegate_re := RegEx.create_from_string("delegate\\s+\\S+\\s+([A-Za-z_][A-Za-z0-9_]*)\\s*\\(")
	var member_re := RegEx.create_from_string(
		"^(?:(?:public|private|protected|internal|static|readonly|new|virtual|override|required)\\s+)*"
		+ "[A-Za-z_][A-Za-z0-9_<>\\[\\],.?]*\\s+([A-Za-z_][A-Za-z0-9_]*)\\s*(?:\\{|=|;|$)"
	)

	var pending_signal := false
	var pending_export := false
	var lines := content.split("\n")
	for i in lines.size():
		var line := lines[i].strip_edges()
		if line.is_empty() or line.begins_with("//") or line.begins_with("#"):
			continue

		# Peel leading attributes; what's left (if anything) is the member.
		var rest := line
		while rest.begins_with("["):
			var close := rest.find("]")
			if close < 0:
				break
			var attr := rest.substr(1, close - 1).strip_edges()
			if attr == "Signal" or attr.begins_with("Signal("):
				pending_signal = true
			if attr == "Export" or attr.begins_with("Export("):
				pending_export = true
			rest = rest.substr(close + 1).strip_edges()
		if rest.is_empty():
			continue

		if class_name_str.is_empty():
			var cm := class_re.search(rest)
			if cm != null:
				class_name_str = cm.get_string(1)
				extends_str = cm.get_string(2)
				continue

		if pending_signal:
			pending_signal = false
			var dm := delegate_re.search(rest)
			if dm != null:
				var sig := dm.get_string(1)
				if sig.ends_with("EventHandler"):
					sig = sig.substr(0, sig.length() - "EventHandler".length())
				signals_list.append(sig)
			continue

		if pending_export:
			pending_export = false
			var em := member_re.search(rest)
			if em != null:
				exports.append({"name": em.get_string(1), "line": i + 1})
			continue

		if rest.find("delegate ") >= 0:
			continue
		var first_word := rest.get_slice(" ", 0).get_slice("(", 0)
		if first_word in _CSHARP_CONTROL_WORDS:
			continue
		var mm := method_re.search(rest)
		if mm != null:
			functions.append({"name": mm.get_string(1), "line": i + 1})

	return {
		"path": path,
		"language": LANGUAGE_CSHARP,
		"class_name": class_name_str,
		"extends": extends_str,
		"functions": functions,
		"signals": signals_list,
		"exports": exports,
		"function_count": functions.size(),
		"signal_count": signals_list.size(),
		"export_count": exports.size(),
	}
