@tool
extends McpTestSuite

## Recursive suite discovery (#1233) against a scratch tree under user://,
## so the completed path of _discover_suites runs without re-loading the real
## res://tests corpus (and this very script) from inside a run. See the NOTE
## in test_serviced_test_run.gd::test_handler_discovery_checkpoint_outcomes.

const TestHandlerScript := preload("res://addons/godot_ai/handlers/test_handler.gd")
const SCRATCH := "user://mcp_suite_discovery_scratch"

var _root := ""


func suite_name() -> String:
	return "suite_discovery"


func setup() -> void:
	_root = "%s_%d" % [SCRATCH, Time.get_ticks_usec()]
	DirAccess.make_dir_recursive_absolute(_root)


func teardown() -> void:
	_remove_tree(_root)


func test_collects_nested_suites_sorted_and_relative() -> void:
	_write_suite("test_top.gd", "top")
	_write_suite("feature/test_feature.gd", "feature")
	_write_suite("feature/deep/er/test_deep.gd", "deep")
	_write_file("feature/helper.gd", "extends RefCounted\n")
	_write_file("feature/test_notes.txt", "not a script\n")
	assert_eq(
		TestHandlerScript.collect_suite_paths(_root),
		PackedStringArray(["feature/deep/er/test_deep.gd", "feature/test_feature.gd", "test_top.gd"]),
		"every test_*.gd at any depth, as sorted root-relative paths",
	)


func test_skips_hidden_and_gdignored_directories() -> void:
	_write_suite("test_top.gd", "top")
	_write_suite(".hidden/test_hidden.gd", "hidden")
	_write_suite("fixtures/test_fixture_like.gd", "fixture_like")
	_write_file("fixtures/.gdignore", "")
	_write_suite("fixtures/inner/test_inner.gd", "inner")
	assert_eq(
		TestHandlerScript.collect_suite_paths(_root),
		PackedStringArray(["test_top.gd"]),
		"a .gdignore prunes its whole subtree; hidden folders are never walked",
	)


func test_does_not_follow_directory_links() -> void:
	_write_suite("feature/test_feature.gd", "feature")
	var dir := DirAccess.open(_root)
	if dir.create_link(ProjectSettings.globalize_path(_root), "feature/loop") != OK:
		skip("cannot create a directory link here (Windows needs a privilege for it)")
		return
	assert_eq(
		TestHandlerScript.collect_suite_paths(_root),
		PackedStringArray(["feature/test_feature.gd"]),
		"a link back to the root is not walked",
	)


func test_skips_a_gdignored_root_directory() -> void:
	_write_suite("test_top.gd", "top")
	_write_suite("nested/test_nested.gd", "nested")
	_write_file(".gdignore", "")
	assert_eq(TestHandlerScript.collect_suite_paths(_root), PackedStringArray(), "an ignored root has no test paths")
	var discovery := _discover()
	assert_eq(discovery["suites"].size(), 0, "an ignored root has no suites")
	assert_eq(discovery["errors"].size(), 0, "an ignored root exists and is not an error")


func test_walk_runs_the_checkpoint_per_directory() -> void:
	## No test_*.gd at all, so only the walk itself can reach a checkpoint.
	_write_file("a/b/helper.gd", "extends RefCounted\n")
	var calls := [0]
	var pause_on_third := func(_run_state: Dictionary) -> int:
		calls[0] += 1
		return McpConnection.ServiceStatus.PAUSED if calls[0] == 3 else McpConnection.ServiceStatus.SERVICED
	var handler := TestHandlerScript.new(null, null)
	var discovery: Dictionary = handler._discover_suites(pause_on_third, 0, {}, _root)
	assert_eq(discovery["outcome"], "paused", "an abort inside the walk is terminal")
	assert_eq(calls[0], 3, "one checkpoint each for the root, a and a/b")


func test_discovers_and_instantiates_nested_suites() -> void:
	_write_suite("test_top.gd", "top")
	_write_suite("auth/login/test_login.gd", "login")
	var discovery := _discover()
	assert_eq(discovery["outcome"], "", "completed")
	assert_eq(discovery["errors"].size(), 0, "no load errors: %s" % [discovery["errors"]])
	assert_eq(_names(discovery), PackedStringArray(["login", "top"]), "nested suite registered, sorted by name")


func test_load_errors_name_the_relative_path() -> void:
	_write_suite("test_top.gd", "top")
	_write_file("broken/test_broken.gd", "@tool\nextends McpTestSuite\nfunc suite_name() -> String:\n\treturn \"broken\"\nfunc test_x( -> void:\n\tpass\n")
	_write_file("plain/test_plain.gd", "@tool\nextends RefCounted\n")
	## The broken script reports its parse error twice: once on load, once on
	## the reload discovery does to name the cause.
	expect_script_error_containing("test_broken.gd")
	expect_script_error_containing("test_broken.gd")
	var discovery := _discover()
	assert_eq(_names(discovery), PackedStringArray(["top"]), "the good suite still runs")
	var errors: Array = discovery["errors"]
	assert_eq(errors.size(), 2, "one error per bad script: %s" % [errors])
	assert_true(String(errors[0]).begins_with("broken/test_broken.gd ("), "broken script named relative to root: %s" % errors[0])
	assert_eq(errors[1], "plain/test_plain.gd (not a McpTestSuite subclass)", "non-suite named relative to root")


func test_refuses_duplicate_suite_names_across_folders() -> void:
	_write_suite("test_auth.gd", "auth")
	_write_suite("feature/test_auth.gd", "auth")
	_write_suite("feature/test_other.gd", "other")
	var discovery := _discover()
	assert_eq(_names(discovery), PackedStringArray(["auth", "other"]), "a duplicate name registers once")
	var errors: Array = discovery["errors"]
	assert_eq(errors.size(), 1, "the duplicate is reported: %s" % [errors])
	assert_eq(
		errors[0],
		"test_auth.gd (duplicate suite_name() 'auth', already used by feature/test_auth.gd — rename one so suite= stays unambiguous)",
		"the first path in sorted order wins; the error names both files",
	)


func test_missing_root_is_reported() -> void:
	var discovery := _discover(_root.path_join("absent"))
	assert_eq(discovery["suites"].size(), 0, "nothing discovered")
	assert_eq(discovery["errors"].size(), 1, "one error")
	assert_contains(String(discovery["errors"][0]), "absent", "error names the missing root")


func _discover(root: String = "") -> Dictionary:
	var handler := TestHandlerScript.new(null, null)
	return handler._discover_suites(Callable(), 0, {}, _root if root.is_empty() else root)


func _names(discovery: Dictionary) -> PackedStringArray:
	var names := PackedStringArray()
	for suite: McpTestSuite in discovery["suites"]:
		names.append(suite.suite_name())
	return names


func _write_suite(rel_path: String, name: String) -> void:
	_write_file(
		rel_path,
		"@tool\nextends McpTestSuite\nfunc suite_name() -> String:\n\treturn \"%s\"\nfunc test_ok() -> void:\n\tassert_true(true)\n" % name,
	)


func _write_file(rel_path: String, text: String) -> void:
	var path := _root.path_join(rel_path)
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(text)
	f.close()


static func _remove_tree(path: String) -> void:
	var dir := DirAccess.open(path)
	if dir == null:
		return
	dir.include_hidden = true
	dir.list_dir_begin()
	var entry := dir.get_next()
	while not entry.is_empty():
		var child := path.path_join(entry)
		if dir.current_is_dir() and not dir.is_link(child):
			_remove_tree(child)
		else:
			DirAccess.remove_absolute(child)
		entry = dir.get_next()
	dir.list_dir_end()
	DirAccess.remove_absolute(path)
