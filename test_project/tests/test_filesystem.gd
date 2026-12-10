@tool
extends McpTestSuite

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")

const FilesystemHandler := preload("res://addons/godot_ai/handlers/filesystem_handler.gd")

## Tests for FilesystemHandler — file read/write and reimport.

var _handler: FilesystemHandler

const TEST_FILE_PATH := "res://tests/_mcp_test_file.txt"
const TEST_FILE_CONTENT := "Hello from MCP test\nLine 2\nLine 3\n"

## Real imported fixture for #778/#1147. The editor's initial filesystem scan
## imports this SVG and creates its `.import` sidecar before tests run, so the
## reimport test exercises an actual importer rather than a synthetic marker.
const IMPORTED_ASSET_PATH := "res://tests/fixtures/reimport.svg"

## Scratch script specimen for the mixed-batch reimport test. Written and
## removed by the test itself; listed in teardown as a safety net for an
## aborted run.
const SCRATCH_SCRIPT_PATH := "res://tests/_mcp_test_scratch_script.gd"


func suite_name() -> String:
	return "filesystem"


func suite_setup(_ctx: Dictionary) -> void:
	_handler = FilesystemHandler.new()
	# Create a test file for read tests
	var file := FileAccess.open(TEST_FILE_PATH, FileAccess.WRITE)
	if file:
		file.store_string(TEST_FILE_CONTENT)
		file.close()


func suite_teardown() -> void:
	# Clean up test files
	if FileAccess.file_exists(TEST_FILE_PATH):
		DirAccess.remove_absolute(TEST_FILE_PATH)
	var written_path := "res://tests/_mcp_test_written.txt"
	if FileAccess.file_exists(written_path):
		DirAccess.remove_absolute(written_path)
	if FileAccess.file_exists(SCRATCH_SCRIPT_PATH):
		DirAccess.remove_absolute(SCRATCH_SCRIPT_PATH)


# ----- read_file -----

func test_read_file_basic() -> void:
	var result := _handler.read_file({"path": TEST_FILE_PATH})
	assert_has_key(result, "data")
	assert_eq(result.data.path, TEST_FILE_PATH)
	assert_eq(result.data.content, TEST_FILE_CONTENT)
	assert_gt(result.data.size, 0, "Size should be positive")
	assert_eq(result.data.line_count, 4, "Should have 4 lines (3 + trailing newline)")


func test_read_file_missing_path() -> void:
	var result := _handler.read_file({})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)


func test_read_file_invalid_prefix() -> void:
	var result := _handler.read_file({"path": "/tmp/bad.txt"})
	assert_is_error(result)


func test_read_file_not_found() -> void:
	var result := _handler.read_file({"path": "res://nonexistent_file.txt"})
	assert_is_error(result, ErrorCodes.RESOURCE_NOT_FOUND)


func test_read_file_rejects_traversal_path() -> void:
	## Issue #347: traversal in read_file is the file-disclosure primitive.
	var result := _handler.read_file({"path": "res://../etc/passwd"})
	assert_is_error(result)
	assert_contains(result.error.message, "..")


# ----- write_file -----

func test_write_file_basic() -> void:
	var path := "res://tests/_mcp_test_written.txt"
	# Make sure no stale copy is on disk so this call is a fresh create.
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	var content := "Written by MCP\nSecond line\n"
	var result := _handler.write_file({"path": path, "content": content})
	assert_has_key(result, "data")
	assert_eq(result.data.path, path)
	assert_eq(result.data.size, content.length())
	assert_false(result.data.undoable, "File write should not be undoable")
	# Verify file was actually written
	assert_true(FileAccess.file_exists(path), "File should exist")
	var file := FileAccess.open(path, FileAccess.READ)
	assert_eq(file.get_as_text(), content)
	file.close()
	# Cleanup hint lists the freshly-written path (issue #82).
	assert_has_key(result.data, "cleanup")
	assert_eq(result.data.cleanup.rm, [path])


func test_write_file_gd_attaches_parse_diagnostics() -> void:
	## #714: a .gd written through the filesystem tool gets the same parse
	## diagnostics create_script attaches — a broken script must not
	## report plain success.
	var path := "res://tests/_mcp_test_written_broken.gd"
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	## Same allowance count as test_script's _expect_invalid_if_parse_errors:
	## the validation reload + capture load each emit the parse error, and
	## Godot 4.7 adds one more logger-visible copy.
	expect_script_error_containing("Expected parameter name")
	expect_script_error_containing("Expected parameter name")
	expect_script_error_containing("Expected parameter name")
	var result := _handler.write_file({"path": path, "content": "func broken(:\n\tpass\n"})
	assert_has_key(result, "data")
	assert_has_key(result.data, "diagnostics")
	assert_gt(result.data.diagnostics.size(), 0, "broken .gd must surface at least one diagnostic")
	assert_eq(result.data.diagnostics_scope, "this_file")
	DirAccess.remove_absolute(path)
	## Tell the editor filesystem the broken file is gone — leaving the
	## record behind makes later scans re-emit its parse error into other
	## suites' capture windows.
	var efs := EditorInterface.get_resource_filesystem()
	if efs != null:
		efs.update_file(path)


func test_write_file_gd_clean_script_reports_empty_diagnostics() -> void:
	var path := "res://tests/_mcp_test_written_clean.gd"
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	var result := _handler.write_file({"path": path, "content": "extends Node\n"})
	assert_has_key(result, "data")
	assert_has_key(result.data, "diagnostics")
	assert_eq(result.data.diagnostics.size(), 0, "clean .gd must report zero diagnostics")
	DirAccess.remove_absolute(path)


func test_write_file_non_gd_has_no_diagnostics_field() -> void:
	var path := "res://tests/_mcp_test_written_plain.txt"
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	var result := _handler.write_file({"path": path, "content": "hello"})
	assert_has_key(result, "data")
	assert_false(result.data.has("diagnostics"), "non-.gd writes should stay diagnostics-free")
	DirAccess.remove_absolute(path)


func test_write_file_fresh_gd_reports_import_settle_fields() -> void:
	## #714: fresh .gd writes share create_script's import-settle contract.
	## In this unit context (no connection) the sync fallback replies
	## immediately with the not_waited marker; production defers until
	## ResourceLoader sees the resource (see McpResourceIO).
	var path := "res://tests/_mcp_test_written_settle.gd"
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	var result := _handler.write_file({"path": path, "content": "extends Node\n"})
	assert_has_key(result, "data")
	assert_eq(result.data.committed, true)
	assert_eq(result.data.import_settled, false)
	assert_eq(result.data.import_settle, "not_waited")
	DirAccess.remove_absolute(path)


func test_write_file_overwrite_gd_reports_already_known() -> void:
	## Overwrites reply synchronously — ResourceLoader already knows the
	## resource, so there is no import to wait for (#714).
	var path := "res://tests/_mcp_test_written_settle_overwrite.gd"
	var first := _handler.write_file({"path": path, "content": "extends Node\n"})
	assert_has_key(first, "data")
	var second := _handler.write_file({"path": path, "content": "extends Node\n# v2\n"})
	assert_has_key(second, "data")
	assert_eq(second.data.import_settled, true)
	assert_eq(second.data.import_settle, "already_known")
	DirAccess.remove_absolute(path)


func test_write_file_non_gd_has_no_import_settle_fields() -> void:
	## ResourceLoader never learns plain text files — claiming settle
	## semantics for them would be a lie, and deferring would burn the full
	## settle window on every fresh .txt (#714).
	var path := "res://tests/_mcp_test_written_plain_settle.txt"
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	var result := _handler.write_file({"path": path, "content": "hello"})
	assert_has_key(result, "data")
	assert_false(result.data.has("import_settle"), "non-.gd writes carry no settle contract")
	assert_false(result.data.has("import_settled"), "non-.gd writes carry no settle contract")
	assert_false(result.data.has("committed"), "committed is part of the .gd settle contract")
	DirAccess.remove_absolute(path)


func test_write_file_overwrite_omits_cleanup_hint() -> void:
	## Second write to the same path is an overwrite; dropping a cleanup hint
	## on overwrite would invite callers to rm files they already had.
	var path := "res://tests/_mcp_test_overwrite.txt"
	var first := _handler.write_file({"path": path, "content": "v1\n"})
	assert_has_key(first, "data")
	assert_has_key(first.data, "cleanup")
	var second := _handler.write_file({"path": path, "content": "v2\n"})
	assert_has_key(second, "data")
	assert_false(second.data.has("cleanup"), "Overwrite must not emit a cleanup hint")
	DirAccess.remove_absolute(path)


func test_write_file_missing_path() -> void:
	var result := _handler.write_file({"content": "hello"})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)


func test_write_file_invalid_prefix() -> void:
	var result := _handler.write_file({"path": "/tmp/bad.txt", "content": "hello"})
	assert_is_error(result)


func test_write_file_rejects_traversal_path() -> void:
	## Issue #347: the actual arbitrary-disk-write primitive.
	## Use a synthetic target so a Unix host's pre-existing /etc/* doesn't
	## false-positive the disk-state assertion below. If a regression let
	## the write through, the file would land one dir above the project at
	## `<project_parent>/__mcp_traversal_test_target__`, which never
	## exists in a clean tree.
	var traversal_path := "res://../__mcp_traversal_test_target__.txt"
	var result := _handler.write_file({
		"path": traversal_path,
		"content": "owned\n",
	})
	assert_is_error(result)
	assert_contains(result.error.message, "..")
	assert_false(FileAccess.file_exists(traversal_path), "traversal must not write to disk")


# ----- reimport -----

func test_reimport_missing_paths() -> void:
	var result := _handler.reimport({})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)


func test_reimport_empty_paths() -> void:
	var result := _handler.reimport({"paths": []})
	assert_is_error(result)


func test_reimport_nonexistent_file() -> void:
	var result := _handler.reimport({"paths": ["res://nonexistent.png"]})
	assert_has_key(result, "data")
	assert_eq(result.data.reimported_count, 0)
	assert_eq(result.data.not_found_count, 1)
	# not_found entries now include reason suffix, so check the first entry contains the path
	assert_contains(result.data.not_found[0], "res://nonexistent.png")


func test_reimport_existing_file() -> void:
	## #778: a .txt is not an imported resource — it has no `.import` sidecar,
	## so it reports as refreshed-not-reimported rather than padding
	## `reimported` with a path no importer ever touched.
	var result := _handler.reimport({"paths": [TEST_FILE_PATH]})
	assert_has_key(result, "data")
	assert_eq(result.data.reimported_count, 0)
	assert_eq(result.data.skipped_non_imported_count, 1)
	assert_contains(result.data.skipped_non_imported, TEST_FILE_PATH)


func test_reimport_imported_asset_is_reported_as_reimported() -> void:
	## The `.import` sidecar is the signal, not the extension (#778). Imported
	## paths are now passed to reimport_files(), so an unchanged source still
	## receives a real forced-import request instead of the false-positive
	## update_file() result reported by #1147.
	assert_true(
		FileAccess.file_exists(IMPORTED_ASSET_PATH + ".import"),
		"fixture must have been imported during the editor's initial scan"
	)
	var reimporting_paths: Array[String] = []
	var efs := EditorInterface.get_resource_filesystem()
	var capture_reimport := func(paths: PackedStringArray) -> void:
		reimporting_paths.assign(paths)
	efs.resources_reimporting.connect(capture_reimport)
	var result := _handler.reimport({"paths": [IMPORTED_ASSET_PATH]})
	efs.resources_reimporting.disconnect(capture_reimport)
	assert_has_key(result, "data")
	assert_eq(result.data.reimported_count, 1)
	assert_contains(result.data.reimported, IMPORTED_ASSET_PATH)
	assert_contains(
		reimporting_paths,
		IMPORTED_ASSET_PATH,
		"a reported reimport must reach the editor's real importer"
	)
	assert_eq(result.data.skipped_non_imported_count, 0)
	assert_false(
		result.data.has("skipped_non_imported_hint"),
		"an all-imported batch must not pay for the hint"
	)


func test_reimport_mixed_batch_splits_the_report() -> void:
	## The case #778 is about: one imported asset, one script, one missing
	## path in a single call. Each lands in its own bucket, and the script
	## never counts as reimported.
	##
	## The script specimen is a scratch fixture, never a live plugin script:
	## reimport() runs `efs.update_file()` on each path, and pointing that at
	## the handler's own script hot-reloads code that is on the call stack —
	## "Bad address index" script errors in a GUI editor, then a signal-11
	## editor crash on repeated runs (the #229-class reload race; found
	## during the #838 Windows verification).
	var script_path := SCRATCH_SCRIPT_PATH
	var scratch := FileAccess.open(script_path, FileAccess.WRITE)
	assert_true(scratch != null, "scratch script fixture must be writable")
	scratch.store_string("extends RefCounted\n## reimport specimen; never loaded by anything\n")
	scratch.close()
	var result := _handler.reimport({
		"paths": [IMPORTED_ASSET_PATH, script_path, "res://nonexistent.png"],
	})
	DirAccess.remove_absolute(script_path)
	assert_has_key(result, "data")
	assert_eq(result.data.reimported, [IMPORTED_ASSET_PATH])
	assert_eq(result.data.skipped_non_imported, [script_path])
	assert_eq(result.data.reimported_count, 1)
	assert_eq(result.data.skipped_non_imported_count, 1)
	assert_eq(result.data.not_found_count, 1)
	assert_contains(result.data.not_found[0], "res://nonexistent.png")
	assert_true(
		result.data.has("skipped_non_imported_hint"),
		"a batch carrying non-imported paths must say so"
	)


func test_reimport_sidecar_path_is_not_an_imported_resource() -> void:
	## `foo.png.import` is the record, not the resource — passing it must not
	## report an import that never ran.
	var result := _handler.reimport({"paths": [IMPORTED_ASSET_PATH + ".import"]})
	assert_has_key(result, "data")
	assert_eq(result.data.reimported_count, 0)
	assert_eq(result.data.skipped_non_imported, [IMPORTED_ASSET_PATH + ".import"])


func test_reimport_invalid_prefix() -> void:
	var result := _handler.reimport({"paths": ["/tmp/bad.png"]})
	assert_has_key(result, "data")
	assert_eq(result.data.reimported_count, 0)
	assert_eq(result.data.not_found_count, 1)


func test_reimport_rejects_traversal_path() -> void:
	## Issue #347: per-path validation in the loop must catch traversal too.
	var result := _handler.reimport({"paths": ["res://../etc/passwd"]})
	assert_has_key(result, "data")
	assert_eq(result.data.reimported_count, 0)
	assert_eq(result.data.not_found_count, 1)
	assert_contains(result.data.not_found[0], "..")


# ----- scan_filesystem -----

## Duck-typed stand-in for the EditorFileSystem members scan tracking reads.
class _FakeScanFilesystem extends RefCounted:
	signal sources_changed(exist: bool)

	var scanning := false
	var importing := false
	var root := RefCounted.new()

	func is_scanning() -> bool:
		return scanning

	func is_importing() -> bool:
		return importing

	func get_filesystem() -> RefCounted:
		return root


func test_scan_tracking_observes_until_sources_changed_and_detaches() -> void:
	## Drives observe_scan() and the real signal wiring. The live editor's
	## tracker is restored before returning.
	var live := McpConnection._scan_tracker
	var efs := _FakeScanFilesystem.new()
	var conn := McpConnection.new()
	conn._start_scan_tracking(efs)
	var before := McpConnection.observe_scan(efs)
	efs.scanning = true
	var running := McpConnection.observe_scan(efs)
	efs.scanning = false
	var registering := McpConnection.observe_scan(efs)
	efs.sources_changed.emit(false)
	var settled := McpConnection.observe_scan(efs)
	conn.teardown()
	var listeners := efs.sources_changed.get_connections().size()
	var cleared := McpConnection._scan_tracker == null
	McpConnection._scan_tracker = live
	conn.free()
	assert_false(before, "an idle filesystem is not held")
	assert_true(running, "a running scan is held")
	assert_true(registering, "held after is_scanning() drops, before sources_changed")
	assert_false(settled, "sources_changed releases the hold")
	assert_eq(listeners, 0, "teardown disconnects the scan listener")
	assert_true(cleared, "teardown drops the owned tracker")


func test_scan_tracking_ignores_unregistered_tree_connections() -> void:
	## Test and stub McpConnection nodes added to the scene tree and freed
	## without teardown() must neither hijack the live tracker nor attach extra
	## sources_changed listeners to EditorFileSystem.
	var parent := EditorInterface.get_base_control()
	if parent == null:
		skip("No base control available for scene-tree connection test")
		return
	var live := McpConnection._scan_tracker
	var editor_fs := EditorInterface.get_resource_filesystem()
	var editor_listeners_before := editor_fs.sources_changed.get_connections().size()
	var efs := _FakeScanFilesystem.new()
	var owner_conn := McpConnection.new()
	owner_conn._start_scan_tracking(efs)
	var active_tracker := McpConnection._scan_tracker

	var stub_conn := McpConnection.new()
	stub_conn.connect_blocked = true
	parent.add_child(stub_conn)
	var editor_listeners_while_mounted := editor_fs.sources_changed.get_connections().size()
	var tracker_while_mounted := McpConnection._scan_tracker
	parent.remove_child(stub_conn)
	stub_conn.free()

	var tracker_after_free := McpConnection._scan_tracker
	efs.scanning = true
	var holding_scan := McpConnection.observe_scan(efs)
	efs.scanning = false
	var holding_gap := McpConnection.observe_scan(efs)
	efs.sources_changed.emit(false)
	var released := not McpConnection.observe_scan(efs)
	owner_conn.teardown()
	McpConnection._scan_tracker = live
	owner_conn.free()

	assert_eq(
		editor_listeners_while_mounted,
		editor_listeners_before,
		"adding a non-plugin connection to the tree must not attach sources_changed",
	)
	assert_eq(
		tracker_while_mounted,
		active_tracker,
		"adding a non-plugin connection to the tree must not overwrite _scan_tracker",
	)
	assert_eq(
		tracker_after_free,
		active_tracker,
		"freeing a non-plugin connection without teardown must leave _scan_tracker intact",
	)
	assert_true(holding_scan, "live tracker still observes scan start")
	assert_true(holding_gap, "live tracker still holds post-scan gap")
	assert_true(released, "live tracker still releases on sources_changed")


func test_scan_tracking_predelete_clears_owned_tracker_without_teardown() -> void:
	var live := McpConnection._scan_tracker
	var efs := _FakeScanFilesystem.new()
	var conn := McpConnection.new()
	conn._start_scan_tracking(efs)
	conn.free()
	var cleared := McpConnection._scan_tracker == null
	var listeners := efs.sources_changed.get_connections().size()
	McpConnection._scan_tracker = live
	assert_true(cleared, "freeing a tracking connection without teardown clears _scan_tracker")
	assert_eq(listeners, 0, "freeing a tracking connection disconnects its scan listener")


func test_scan_tracker_holds_scan_that_ran_between_observations() -> void:
	var tracker := McpConnection.ScanSettleTracker.new(1)
	assert_true(tracker.is_holding(false, false, 2, 0), "new root without sources_changed is held")
	tracker.note_sources_changed(false, 2)
	assert_false(tracker.is_holding(false, false, 2, 1))


func test_scan_tracker_older_completion_keeps_newer_scan_held() -> void:
	var tracker := McpConnection.ScanSettleTracker.new(1)
	tracker.note_sources_changed(true, 1)
	assert_true(tracker.is_holding(false, false, 1, 0), "newer scan still running at older completion")
	tracker.note_sources_changed(false, 1)
	tracker.note_requested()
	tracker.note_sources_changed(false, 1)
	assert_true(tracker.is_holding(false, false, 1, 1), "older completion cannot release a requested scan")
	tracker.note_request_accepted()
	assert_false(tracker.is_holding(false, false, 1, 2))


func test_scan_tracker_fails_open_only_after_continuous_idle() -> void:
	var bound := McpConnection.ScanSettleTracker.FAIL_OPEN_MSEC
	var tracker := McpConnection.ScanSettleTracker.new(1)
	tracker.note_requested()
	assert_true(tracker.is_holding(true, false, 1, 0))
	assert_true(tracker.is_holding(false, false, 1, 10))
	assert_true(tracker.is_holding(false, true, 1, 10 + bound), "importing restarts the bound")
	assert_true(tracker.is_holding(false, false, 1, 20 + bound))
	assert_true(tracker.is_holding(false, false, 1, 19 + 2 * bound))
	assert_false(tracker.is_holding(false, false, 1, 20 + 2 * bound), "bound reached")
	assert_false(tracker.is_holding(false, false, 1, 21 + 2 * bound), "stays released")


func test_scan_filesystem_sync_shape_and_coalesces_when_latch_set() -> void:
	## The test handler has no _connection, so scan_filesystem takes the
	## synchronous fallback. Pre-set the single-flight latch so the fallback
	## coalesces (was_already_scanning=true) instead of kicking a real editor
	## scan mid-suite — this also asserts the documented response shape, which
	## must match the deferred path's keys. The deferred settle path itself is
	## covered by the Python tests + live verification.
	var previous_scan = FilesystemHandler._active_scan
	FilesystemHandler._active_scan = FilesystemHandler.ScanCompletion.new()
	var result := _handler.scan_filesystem({})
	FilesystemHandler._active_scan = previous_scan
	assert_has_key(result, "data")
	assert_eq(result.data.scan_settle, "not_waited")
	assert_true(result.data.was_already_scanning, "latch set → coalesced, no new scan() kicked")
	assert_true(result.data.has("global_class_count"), "shape: global_class_count present")
	assert_true(
		result.data.has("global_classes_registered_delta"),
		"shape: delta present in both paths"
	)
	assert_false(result.data.undoable)


const Mutation := preload("res://addons/godot_ai/handlers/filesystem_mutation.gd")


func test_mutation_refuses_unregistered_batch_request() -> void:
	var result := _handler.move_file({"path": "res://unused.txt", "new_path": "res://other.txt"})
	assert_is_error(result, ErrorCodes.INVALID_PARAMS)
	assert_contains(result.error.message, "outside batch_execute")
	assert_eq(result.error.data.sub_code, ErrorCodes.MUTATION_SUB_DIRECT_CALL_REQUIRED)


func test_mutation_uid_and_path_owner_classification() -> void:
	var path := "res://" + "_fixture_owner_target.gd"
	var uid := ResourceUID.create_id()
	ResourceUID.add_id(uid, path)
	var targets := {path: {"uid": uid}}
	var job := Mutation.new()
	job._deadline = Time.get_ticks_msec() + 25000
	job._yield_at = Time.get_ticks_usec()
	## Never yield: a test that suspends at an await fails, whatever the timing.
	job._budget = 1 << 40
	var uid_source := "const Target = preload(\"%s\")" % ResourceUID.id_to_text(uid)
	assert_eq(await job._references("res://owner.gd", uid_source.to_utf8_buffer(), targets), [{"path": path, "kind": "uid"}])
	var path_source := "const Target = preload(\"%s\")" % path
	assert_eq(await job._references("res://owner.gd", path_source.to_utf8_buffer(), targets), [{"path": path, "kind": "path", "via": "script_literal"}])
	ResourceUID.remove_id(uid)


func test_mutation_scene_fallback_requires_matching_uid_header() -> void:
	var path := "res://" + "_fixture_header_target.gd"
	var uid := ResourceUID.create_id()
	ResourceUID.add_id(uid, path)
	var targets := {path: {"uid": uid}}
	var header := "[ext_resource type=\"Script\" uid=\"%s\" path=\"%s\" id=\"1\"]" % [ResourceUID.id_to_text(uid), path]
	var job := Mutation.new()
	job._deadline = Time.get_ticks_msec() + 25000
	job._yield_at = Time.get_ticks_usec()
	## Never yield: a test that suspends at an await fails, whatever the timing.
	job._budget = 1 << 40
	assert_eq(await job._references("res://owner.tscn", header.to_utf8_buffer(), targets), [{"path": path, "kind": "uid"}])
	var with_property := header + "\n[node name=\"Root\" type=\"Node\"]\npath = \"%s\"" % path
	assert_eq(await job._references("res://owner.tscn", with_property.to_utf8_buffer(), targets), [{"path": path, "kind": "path", "via": "resource_string"}])
	ResourceUID.remove_id(uid)


## #1120: a path-rewrite refusal names which kind of literal reference blocked
## the move, so telemetry can tell ext_resource headers from script literals.
func test_mutation_path_hits_name_their_reference_kind() -> void:
	var path := "res://" + "_fixture_kind_target.gd"
	var uid := ResourceUID.create_id()
	ResourceUID.add_id(uid, path)
	var targets := {path: {"uid": uid}}
	var job := Mutation.new()
	job._deadline = Time.get_ticks_msec() + 25000
	job._yield_at = Time.get_ticks_usec()
	## Never yield: a test that suspends at an await fails, whatever the timing.
	job._budget = 1 << 40
	var bare_header := "[ext_resource type=\"Script\" path=\"%s\" id=\"1\"]" % path
	assert_eq(await job._references("res://owner.tscn", bare_header.to_utf8_buffer(), targets),
		[{"path": path, "kind": "path", "via": "ext_resource"}], "a header without the preserved UID")
	var other_uid := "[ext_resource type=\"Script\" uid=\"uid://bfixtureother\" path=\"%s\" id=\"1\"]" % path
	assert_eq(await job._references("res://owner.tres", other_uid.to_utf8_buffer(), targets),
		[{"path": path, "kind": "path", "via": "ext_resource"}], "a header carrying another UID")
	var include := "shader_type spatial;\n#include \"%s\"\n" % path
	assert_eq(await job._references("res://owner.gdshader", include.to_utf8_buffer(), targets),
		[{"path": path, "kind": "path", "via": "shader_literal"}])
	var relative := "const Target = preload(\"%s\")" % path.get_file()
	assert_eq(await job._references("res://owner.gd", relative.to_utf8_buffer(), targets),
		[{"path": path, "kind": "path", "via": "relative_literal"}])
	ResourceUID.remove_id(uid)


func test_mutation_path_rewrite_sub_codes_cover_every_reference_kind() -> void:
	var expected := {
		"ext_resource": ErrorCodes.MUTATION_SUB_PATH_REWRITE_EXT_RESOURCE,
		"resource_string": ErrorCodes.MUTATION_SUB_PATH_REWRITE_RESOURCE_STRING,
		"script_literal": ErrorCodes.MUTATION_SUB_PATH_REWRITE_SCRIPT_LITERAL,
		"shader_literal": ErrorCodes.MUTATION_SUB_PATH_REWRITE_SHADER_LITERAL,
		"relative_literal": ErrorCodes.MUTATION_SUB_PATH_REWRITE_RELATIVE_LITERAL,
		"binary_resource": ErrorCodes.MUTATION_SUB_PATH_REWRITE_BINARY_RESOURCE,
		"oversized_binary": ErrorCodes.MUTATION_SUB_PATH_REWRITE_OVERSIZED_BINARY,
		"": ErrorCodes.MUTATION_SUB_PATH_REWRITE_UNCLASSIFIED,
	}
	for via: String in expected:
		assert_eq(Mutation._path_rewrite_sub_code(via), expected[via], via)


## Request refusals keep INVALID_PARAMS (comparable history) and add a sub-code.
func test_mutation_refusals_keep_invalid_params_and_name_their_sub_code() -> void:
	var source := TEST_FILE_PATH
	var cases := [
		[{"path": source, "new_name": "nested/name.txt"}, "rename", ErrorCodes.MUTATION_SUB_INVALID_NEW_NAME],
		[{"path": source, "new_name": ".."}, "rename", ErrorCodes.MUTATION_SUB_INVALID_NEW_NAME],
		[{"path": source, "new_path": source}, "move", ErrorCodes.MUTATION_SUB_SELF_OR_SUBTREE],
		[{"path": "res://tests", "new_path": "res://tests/nested_fixture"}, "move", ErrorCodes.MUTATION_SUB_SELF_OR_SUBTREE],
		[{"path": source, "new_path": "res://_missing_fixture_parent/moved.txt"}, "move", ErrorCodes.MUTATION_SUB_DESTINATION_PARENT_MISSING],
		[{"path": "res://tests/test_filesystem.gd.uid", "new_path": "res://tests/moved.gd.uid"}, "move", ErrorCodes.MUTATION_SUB_SIDECAR_PATH],
		[{"path": "res://tests", "permanent": true}, "remove", ErrorCodes.MUTATION_SUB_PERMANENT_DIRECTORY_UNSUPPORTED],
	]
	for entry: Array in cases:
		var result: Dictionary = await Mutation.new().run(entry[0], entry[1])
		assert_is_error(result, ErrorCodes.INVALID_PARAMS, str(entry))
		if result.has("error"):
			assert_eq(result.error.data.sub_code, entry[2], str(entry))
			assert_eq(result.error.data.outcome, "unchanged", str(entry))
	assert_true(FileAccess.file_exists(source), "refusals leave the source in place")


func test_mutation_busy_slot_refusal_names_its_sub_code() -> void:
	Mutation._busy = true
	var result: Dictionary = await Mutation.new().run({"path": TEST_FILE_PATH, "new_path": TEST_FILE_PATH + ".moved"}, "move")
	Mutation._busy = false
	assert_is_error(result, ErrorCodes.INVALID_PARAMS)
	assert_eq(result.error.data.sub_code, ErrorCodes.MUTATION_SUB_BUSY)


func test_mutation_helper_refusal_fault_keeps_its_sub_code() -> void:
	var job := Mutation.new()
	job._refusal_fault("Destination already exists", ErrorCodes.MUTATION_SUB_DESTINATION_EXISTS)
	var result := job._fault_result()
	assert_is_error(result, ErrorCodes.INVALID_PARAMS)
	assert_eq(result.error.data.sub_code, ErrorCodes.MUTATION_SUB_DESTINATION_EXISTS)
	assert_eq(result.error.data.outcome, "unchanged")
