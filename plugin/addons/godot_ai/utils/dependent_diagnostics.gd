@tool
extends RefCounted

## Opt-in direct dependents check. Reuse the editor's indexed file tree;
## source snapshots are per write, never a stale project-wide reverse index.
## The limits bound discovery and the number of compilations, not the native
## compiler call itself (one synchronous reload cannot be interrupted).
const Capture := preload("res://addons/godot_ai/utils/diagnostics_capture.gd")
const ValidationLogger := preload("res://addons/godot_ai/runtime/validation_logger.gd")
const MAX_DEPENDENTS := 50
const MAX_INDEX_ENTRIES := 10000
const MAX_SOURCE_BYTES := 8 * 1024 * 1024
const MAX_FILE_BYTES := 1024 * 1024
const PHASE_BUDGET_MS := 500
const MAX_RESULT_ITEMS := 100
const MAX_RESULT_BYTES := 64 * 1024


static func _state(validate: Callable) -> Dictionary:
	return {
		"scan_complete": true, "scanned_files": 0,
		"scanned_bytes": 0, "index_entries": 0, "candidates": [],
		"skipped": 0, "reasons": [], "before_ms": 0,
		"result_count": 0, "result_bytes": 0, "results_omitted": 0,
		"validate": validate,
	}


static func unavailable(reason: String) -> Dictionary:
	var state := _state(Callable())
	_partial(state, reason, true)
	return state


static func prepare(path: String, old_class: String, new_class: String, validate: Callable) -> Dictionary:
	var started := Time.get_ticks_msec()
	var state := _state(validate)
	# A class-name addition/removal needs a fresh global-class registry. Do
	# not silently classify an unregistered/old name as a fresh compile.
	if old_class != new_class:
		_partial(state, "class_registration_changed", true)
		return state
	var fs := EditorInterface.get_resource_filesystem()
	if fs == null or fs.is_scanning() or fs.get_filesystem() == null:
		_partial(state, "editor_index_unavailable", true)
		return state

	var uid := ""
	if McpPathValidator.read_error(path + ".uid") != null:
		_partial(state, "read_refused", true)
	elif FileAccess.file_exists(path + ".uid"):
		var sidecar := FileAccess.open(path + ".uid", FileAccess.READ)
		if sidecar != null and sidecar.get_length() <= 256:
			uid = sidecar.get_as_text().strip_edges()
			if not uid.begins_with("uid://"):
				uid = ""
		if uid.is_empty():
			_partial(state, "uid_unavailable", true)
	var name_re: RegEx = null
	if old_class.is_valid_identifier():
		name_re = RegEx.new()
		name_re.compile("(^|[^A-Za-z0-9_])" + old_class + "([^A-Za-z0-9_]|$)")
	# The validated write path can include redundant dot segments. Match the
	# editor's canonical resource path for discovery only; the original path
	# and all existing read/write boundary checks remain unchanged.
	var target := path.simplify_path()
	_scan(fs.get_filesystem(), target, uid, old_class, name_re, state, started + PHASE_BUDGET_MS)
	for candidate: Dictionary in state.candidates:
		if Time.get_ticks_msec() >= started + PHASE_BUDGET_MS:
			_partial(state, "before_time_budget")
			break
		candidate["before"] = _compile(candidate.path, candidate.source, validate, false)
	state.before_ms = Time.get_ticks_msec() - started
	return state


static func _partial(state: Dictionary, reason: String, incomplete_scan: bool = false) -> void:
	if not state.reasons.has(reason):
		state.reasons.append(reason)
	if incomplete_scan:
		state.scan_complete = false


## The ASCII token-boundary filter stays unchanged. A valid non-ASCII class
## name cannot use that ASCII-only regex, so conservatively match its literal
## spelling as a candidate prefilter (including incidental text). The bounded
## before/after compiler comparisons, not this text match, decide what's broken.
static func _class_reference_matches(source: String, class_text: String, name_re: RegEx) -> bool:
	if class_text.is_empty() or not source.contains(class_text):
		return false
	if name_re != null:
		return name_re.search(source) != null
	return not class_text.is_valid_identifier() and class_text.is_valid_unicode_identifier()


static func _scan(dir: EditorFileSystemDirectory, target: String, uid: String, class_text: String,
		name_re: RegEx, state: Dictionary, deadline: int) -> void:
	# Use the same no-link, project-confined policy as direct source reads.
	# Refusals disclose neither candidate path nor content, and are partial.
	if dir.get_path() != "res://" and McpPathValidator.read_error(dir.get_path()) != null:
		_partial(state, "read_refused", true)
		return
	for i in dir.get_file_count():
		if not _within_scan_budget(state, deadline):
			return
		var candidate_path := dir.get_file_path(i)
		state.index_entries += 1
		if candidate_path == target or not candidate_path.ends_with(".gd"):
			continue
		if McpPathValidator.read_error(candidate_path) != null:
			_partial(state, "read_refused", true)
			continue
		var file := FileAccess.open(candidate_path, FileAccess.READ)
		if file == null:
			_partial(state, "read_failed", true)
			continue
		var size := file.get_length()
		if size > MAX_FILE_BYTES:
			_partial(state, "file_size_budget", true)
			continue
		if state.scanned_bytes + size > MAX_SOURCE_BYTES:
			_partial(state, "source_byte_budget", true)
			return
		var source := file.get_as_text()
		state.scanned_bytes += size
		state.scanned_files += 1
		if not source.contains(target) and (uid.is_empty() or not source.contains(uid)) \
				and not _class_reference_matches(source, class_text, name_re):
			continue
		_add_candidate(state, candidate_path, source)
	for i in dir.get_subdir_count():
		if not _within_scan_budget(state, deadline):
			return
		state.index_entries += 1
		_scan(dir.get_subdir(i), target, uid, class_text, name_re, state, deadline)
		# Some partial causes (unreadable/large file) permit the remaining
		# indexed files; a hard budget aborts traversal. At the candidate
		# cap we still count further matches, within the discovery budget.
		if state.reasons.has("source_byte_budget"):
			return


static func _add_candidate(state: Dictionary, path: String, source: String) -> void:
	if state.candidates.size() >= MAX_DEPENDENTS:
		state.skipped += 1
		_partial(state, "candidate_cap")
		return
	state.candidates.append({"path": path, "source": source, "before": {}})


## Budget both response arrays together by actual serialized UTF-8 bytes.
## Captured error windows are bounded individually; this also caps their
## aggregate without losing the successful write receipt.
static func _append_result(state: Dictionary, out: Array, value: Variant) -> void:
	var size := JSON.stringify(value).to_utf8_buffer().size() + 1
	if state.result_count >= MAX_RESULT_ITEMS or state.result_bytes + size > MAX_RESULT_BYTES:
		state.results_omitted += 1
		_partial(state, "diagnostic_output_budget")
		return
	out.append(value)
	state.result_count += 1
	state.result_bytes += size


static func _within_scan_budget(state: Dictionary, deadline: int) -> bool:
	if Time.get_ticks_msec() >= deadline:
		_partial(state, "scan_time_budget", true)
		return false
	if state.index_entries >= MAX_INDEX_ENTRIES:
		_partial(state, "index_entry_budget", true)
		return false
	return true


static func _compile(path: String, source: String, validate: Callable, include_errors: bool) -> Dictionary:
	var buffer := McpEditorLogBuffer.new()
	var logger := ValidationLogger.new(buffer)
	var capture := Capture.capture_this_file(buffer, path, func() -> Dictionary:
		OS.add_logger(logger)
		var result: Dictionary = validate.call(source, path)
		OS.remove_logger(logger)
		return result
	)
	var errors: Array = []
	var has_error := false
	for diag: Dictionary in capture.diagnostics:
		if diag.get("level") == "error":
			has_error = true
			if not include_errors:
				continue
			errors.append({
				"path": path, "line": diag.get("line", 0), "column": null,
				"message": str(diag.get("text", "")).left(2048),
			})
	var ok: bool = capture.action.get("ok", false)
	# A compiler error without a location belonging to this file (or a lost
	# logging window) is not reliable evidence of a newly broken dependent.
	return {"ok": ok, "known": capture.diagnostics_status == "checked" \
			and (ok or has_error), "errors": errors}


static func finish(data: Dictionary, state: Dictionary, target_ready: bool) -> void:
	if state.is_empty():
		return
	var started := Time.get_ticks_msec()
	var checked := 0
	var broken: Array = []
	var fixed: Array = []
	if not target_ready:
		_partial(state, "target_not_validated_or_reloaded")
	for candidate: Dictionary in state.candidates:
		if not target_ready:
			break
		if Time.get_ticks_msec() >= started + PHASE_BUDGET_MS:
			_partial(state, "after_time_budget")
			break
		var before: Dictionary = candidate.before
		if before.is_empty():
			continue
		if not before.known:
			_partial(state, "before_diagnostics_incomplete")
			continue
		if McpPathValidator.read_error(candidate.path) != null:
			_partial(state, "read_refused")
			continue
		var file := FileAccess.open(candidate.path, FileAccess.READ)
		if file == null or file.get_length() > MAX_FILE_BYTES or file.get_as_text() != candidate.source:
			_partial(state, "dependent_source_changed")
			continue
		var after := _compile(candidate.path, candidate.source, state.validate, before.ok)
		if not after.known:
			_partial(state, "after_diagnostics_incomplete")
			continue
		checked += 1
		if before.ok and not after.ok:
			for diagnostic: Dictionary in after.errors:
				_append_result(state, broken, diagnostic)
		elif not before.ok and after.ok:
			_append_result(state, fixed, candidate.path)
	# If discovery ended early, skipped is a lower bound, not a fictional
	# total; scan_complete explicitly identifies unknown additional files.
	data["diagnostics_scope"] = "this_file_and_dependents"
	data["dependents_status"] = "checked" if state.reasons.is_empty() else "partial"
	data["dependents_checked"] = checked
	data["dependents_skipped"] = state.skipped + state.candidates.size() - checked
	data["dependents_scan_complete"] = state.scan_complete
	data["dependents_broken"] = broken
	data["dependents_fixed"] = fixed
	data["dependents_partial_reasons"] = state.reasons
	data["dependents_results_omitted"] = state.results_omitted
	data["dependents_scanned_files"] = state.scanned_files
	data["dependents_scanned_bytes"] = state.scanned_bytes
	data["dependents_before_ms"] = state.before_ms
	data["dependents_after_ms"] = Time.get_ticks_msec() - started
