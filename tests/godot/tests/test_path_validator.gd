@tool
extends McpTestSuite

## Tests for McpPathValidator — the resource-path traversal guard shared by
## script_handler and filesystem_handler. Issue #347 (audit-v2 #3): paths
## like `res://../etc/passwd.gd` were passing the bare prefix check.


func suite_name() -> String:
	return "path_validator"


# ----- happy path -----

func test_valid_simple_path_returns_empty() -> void:
	assert_eq(McpPathValidator.validate_resource_path("res://main.tscn"), "")


func test_valid_nested_path_returns_empty() -> void:
	assert_eq(McpPathValidator.validate_resource_path("res://addons/godot_ai/plugin.gd"), "")


func test_valid_root_path_returns_empty() -> void:
	## "res://" itself has no traversal and resolves exactly to the project
	## root, so the validator must not reject it on the boundary check.
	assert_eq(McpPathValidator.validate_resource_path("res://"), "")


# ----- empty + prefix -----

func test_empty_path_rejected() -> void:
	var err := McpPathValidator.validate_resource_path("")
	assert_false(err.is_empty(), "empty path must report an error")
	assert_contains(err, "Missing required param")


func test_missing_prefix_rejected() -> void:
	var err := McpPathValidator.validate_resource_path("/tmp/foo.gd")
	assert_false(err.is_empty(), "absolute path without res:// must be rejected")
	assert_contains(err, "res://")


func test_user_prefix_rejected() -> void:
	## user:// is a valid Godot scheme but it's outside the project — agents
	## must not be able to write to user:// via the same handlers (they have
	## different lifecycle and permission semantics).
	var err := McpPathValidator.validate_resource_path("user://save.dat")
	assert_false(err.is_empty(), "user:// path must be rejected")
	assert_contains(err, "res://")


# ----- traversal regressions (the actual security guard) -----

func test_rejects_dotdot_at_root() -> void:
	## The exact attack shape called out in issue #347.
	var err := McpPathValidator.validate_resource_path("res://../etc/passwd.gd")
	assert_false(err.is_empty(), "res://../etc/passwd.gd must be rejected")
	assert_contains(err, "..")


func test_rejects_dotdot_nested() -> void:
	var err := McpPathValidator.validate_resource_path("res://addons/../../etc/passwd")
	assert_false(err.is_empty(), "nested traversal must be rejected")
	assert_contains(err, "..")


func test_rejects_deep_dotdot_chain() -> void:
	## Defence in depth: even if a payload chains through legitimate-looking
	## subdirectories first, the substring check fires.
	var err := McpPathValidator.validate_resource_path("res://addons/godot_ai/../../../etc/passwd.gd")
	assert_false(err.is_empty(), "deep traversal chain must be rejected")


func test_rejects_dotdot_in_filename() -> void:
	## Per the audit's fix shape: reject any path containing `..`. A filename
	## like `my..backup.json` is unusual enough that we accept the false-
	## positive cost in exchange for a simpler, shorter security boundary.
	var err := McpPathValidator.validate_resource_path("res://data/my..backup.json")
	assert_false(err.is_empty(), "literal '..' anywhere in path must be rejected")


# ----- boundary check (defence in depth past the substring guard) -----

func test_well_formed_nested_path_passes_boundary_check() -> void:
	## Sanity: a path with no `..` substring still has to clear the
	## globalize_path → simplify_path → boundary check. This pins the safe
	## path so a regression in the boundary comparison (e.g. trailing-slash
	## handling) couldn't silently reject legitimate paths.
	##
	## Direct traversal payloads can't reach the boundary check — they're
	## caught by the `..` substring rejection above — so there's no
	## non-`..` traversal payload to assert rejection on. The boundary
	## check exists as defence-in-depth for any future encoding-bypass
	## that smuggles a `..` past the substring guard.
	var safe := McpPathValidator.validate_resource_path("res://addons/godot_ai")
	assert_eq(safe, "", "well-formed nested path must validate")


# ----- null byte (truncation trap, audit GH-4) -----

func test_rejects_replacement_character() -> void:
	## A NUL can truncate a C string, so the path written could differ from the
	## one validated/reported. Godot cannot hold U+0000 in a String — it decodes
	## an attempted NUL (and any other malformed input) to U+FFFD — so U+FFFD is
	## what an embedded-null payload actually looks like by the time it reaches
	## the validator. Reject it.
	##
	## Deliberately does NOT build the payload with `String.chr(0)`: constructing
	## that string is itself what made the engine print "Unexpected NUL
	## character" on every validated path (issue #889).
	# No "..": the ONLY reason to reject this path is the bad codepoint.
	var err := McpPathValidator.validate_resource_path("res://safe\uFFFDname.gd")
	assert_false(err.is_empty(), "path with a replacement character must be rejected")
	assert_contains(err, "null")


func test_loadable_rejects_replacement_character() -> void:
	## The same guard must cover the ResourceLoader entry point.
	var err := McpPathValidator.validate_loadable_path("res://safe\uFFFDname.tscn")
	assert_false(err.is_empty(), "loadable path with a replacement character must be rejected")


func test_valid_path_survives_codepoint_scan() -> void:
	## Regression for #889: ordinary and non-ASCII paths must pass the scan
	## cleanly. Accented/CJK characters decode fine and must not be mistaken for
	## the replacement character.
	assert_eq(McpPathValidator.validate_resource_path("res://scripts/player.gd"), "",
		"plain ASCII path must validate")
	assert_eq(McpPathValidator.validate_resource_path("res://scènes/日本語.gd"), "",
		"valid non-ASCII path must validate")


# ----- write blocklist: project-critical files (audit GH-3) -----
#
# These pass every structural check (res://-rooted, no traversal, under root)
# but overwriting them corrupts the project. Blocked for writes, allowed for
# reads (inspecting config is legitimate).

func test_write_rejects_project_godot() -> void:
	var err := McpPathValidator.validate_resource_path("res://project.godot", true)
	assert_false(err.is_empty(), "writing res://project.godot must be rejected")
	assert_contains(err, "project.godot")


func test_write_rejects_godot_metadata_dir() -> void:
	var err := McpPathValidator.validate_resource_path("res://.godot/uid_cache.bin", true)
	assert_false(err.is_empty(), "writing under res://.godot/ must be rejected")
	assert_contains(err, ".godot")


func test_write_allows_import_sidecar() -> void:
	## .import sidecars are source-controlled import config; editing them then
	## reimporting is a legitimate, recoverable workflow, so writes are allowed.
	assert_eq(McpPathValidator.validate_resource_path("res://icon.svg.import", true), "")


func test_write_allows_normal_resource_path() -> void:
	## The blocklist must not catch ordinary writes.
	assert_eq(McpPathValidator.validate_resource_path("res://scenes/level.tscn", true), "")
	assert_eq(McpPathValidator.validate_resource_path("res://data/config.json", true), "")


func test_read_allows_project_critical_files() -> void:
	## for_write defaults to false — reading project config / import data is
	## legitimate and must not be blocked.
	assert_eq(McpPathValidator.validate_resource_path("res://project.godot"), "")
	assert_eq(McpPathValidator.validate_resource_path("res://.godot/uid_cache.bin"), "")
	assert_eq(McpPathValidator.validate_resource_path("res://icon.svg.import"), "")


func test_write_still_rejects_traversal() -> void:
	## The structural traversal check fires regardless of for_write.
	assert_false(McpPathValidator.validate_resource_path("res://../etc/passwd", true).is_empty())


# ----- write blocklist: separator normalization -----
#
# The segment-based clauses split on "/" only. A Windows-style separator would
# fuse the path into a single segment that matches neither, while Godot's own
# FileAccess resolves the backslash and performs the write — so the blocklist
# has to normalize before splitting.

func test_write_rejects_backslash_godot_metadata_dir() -> void:
	var err := McpPathValidator.validate_resource_path("res://.godot\\uid_cache.bin", true)
	assert_false(err.is_empty(),
		"a backslash-separated path into res://.godot/ must be refused for write "
		+ "just like the forward-slash form")
	assert_contains(err, ".godot")


func test_write_rejects_backslash_loaded_plugin_tree() -> void:
	var err := McpPathValidator.validate_resource_path("res://addons\\godot_ai\\plugin.gd", true)
	assert_false(err.is_empty(),
		"a backslash-separated path into the loaded plugin tree must be refused "
		+ "for write — overwriting a live .gd can crash the editor")
	assert_contains(err, "addons/godot_ai")


func test_write_rejects_mixed_separators_into_blocked_dirs() -> void:
	## Real callers on Windows produce mixed forms; both halves of the split
	## must survive normalization.
	assert_false(McpPathValidator.validate_resource_path(
		"res://addons/godot_ai\\utils\\path_validator.gd", true).is_empty(),
		"a mixed-separator path into the plugin tree must be refused")
	assert_false(McpPathValidator.validate_resource_path(
		"res://sub\\.godot\\x.bin", true).is_empty(),
		"a mixed-separator path into a nested .godot/ must be refused")


func test_write_rejects_dot_segments_into_loaded_plugin_tree() -> void:
	## The plugin-tree clause is ANCHORED on segments[0]/segments[1], so a `.`
	## segment shifts it out of position. `split("/", false)` only drops EMPTY
	## segments — `.` survives as a real one. The engine folds it away before
	## writing, so every form below reaches the live plugin script.
	assert_false(McpPathValidator.validate_resource_path(
		"res://./addons/godot_ai/plugin.gd", true).is_empty(),
		"a leading ./ must not shift the plugin-tree check out of position")
	assert_false(McpPathValidator.validate_resource_path(
		"res://addons/./godot_ai/plugin.gd", true).is_empty(),
		"an interior ./ must not shift the plugin-tree check out of position")
	assert_false(McpPathValidator.validate_resource_path(
		"res://.\\addons\\godot_ai\\plugin.gd", true).is_empty(),
		"the ./ and backslash bypasses must not compose into a hole")
	assert_false(McpPathValidator.validate_resource_path(
		"res://addons//godot_ai/plugin.gd", true).is_empty(),
		"a doubled separator must not shift the check either")


func test_write_rejects_backslash_before_the_project_manifest() -> void:
	## Manifest and override.cfg checks run on the normalized path, so a
	## backslash before the filename cannot hide it from get_file().
	assert_false(McpPathValidator.validate_resource_path(
		"res://sub\\project.godot", true).is_empty(),
		"normalization plus get_file() must still refuse the manifest")


func test_write_rejects_dot_suffixed_protected_files() -> void:
	## `res://project.godot/.` has get_file() == "." until simplify_path()
	## folds the trailing segment. The writer still opens project.godot.
	assert_false(McpPathValidator.validate_resource_path(
		"res://project.godot/.", true).is_empty(),
		"a trailing /. must not bypass the project.godot guard")
	assert_false(McpPathValidator.validate_resource_path(
		"res://override.cfg/.", true).is_empty(),
		"a trailing /. must not bypass the override.cfg guard")
	assert_false(McpPathValidator.validate_resource_path(
		"res://project.godot/./", true).is_empty(),
		"a trailing /./ must not bypass the project.godot guard")
	assert_false(McpPathValidator.validate_resource_path(
		"res://override.cfg\\.", true).is_empty(),
		"a trailing \\. must not bypass the override.cfg guard")


func test_write_rejects_windows_aliases_of_protected_files() -> void:
	## Windows opens one file under several spellings. Each of these reached
	## the protected file on NTFS through FileAccess while passing every check
	## that compares names: a `::$DATA` stream, an 8.3 short name, and the
	## `$INDEX_ALLOCATION` stream of a directory.
	for path in [
		"res://project.godot::$DATA",
		"res://project.godot:alt",
		"res://override.cfg::$DATA",
		"res://.godot::$INDEX_ALLOCATION/uid_cache.bin",
		"res://PROJEC~1.GOD",
		"res://projec~1.god",
		"res://OVERRI~1.CFG",
		"res://GODOT~1/uid_cache.bin",
		"res://addons/GODOT_~1/plugin.gd",
		"res://project.godot.",
		"res://project.godot ",
		"res://.godot./uid_cache.bin",
		"res://addons/godot_ai /plugin.gd",
	]:
		assert_false(McpPathValidator.validate_resource_path(path, true).is_empty(),
			"%s must be refused for write" % path)


func test_write_alias_guard_spares_ordinary_names() -> void:
	## Only alias shapes are refused: a tilde without the short-name form, or a
	## dot inside a name, is an ordinary path.
	for path in [
		"res://notes~draft.txt",
		"res://a~1b.txt",
		"res://backup~old/level.tscn",
		"res://v1.2/level.tscn",
		"res://scenes/level.tscn",
	]:
		assert_eq(McpPathValidator.validate_resource_path(path, true), "",
			"%s must stay writable" % path)
	## Reads are unaffected: the alias guard is part of the write blocklist.
	assert_eq(McpPathValidator.validate_resource_path("res://PROJEC~1.GOD"), "")


func test_write_still_allows_backslash_paths_outside_the_blocklist() -> void:
	## Normalization must not turn every backslash path into a rejection —
	## only the blocked prefixes are affected.
	assert_eq(McpPathValidator.validate_resource_path("res://scenes\\level.tscn", true), "")
	assert_eq(McpPathValidator.validate_resource_path("res://addons\\other_addon\\x.gd", true), "")


# ----- write blocklist: startup surface and the loaded plugin tree -----

func test_write_rejects_override_cfg() -> void:
	## override.cfg is applied over project.godot at startup — same takeover
	## surface as the manifest, so writes must be refused too.
	var err := McpPathValidator.validate_resource_path("res://override.cfg", true)
	assert_false(err.is_empty(), "writing res://override.cfg must be rejected")
	assert_contains(err, "override.cfg")


func test_write_blocklist_is_case_insensitive() -> void:
	## macOS/Windows default filesystems are case-insensitive, so a case-variant
	## spelling resolves to the same protected file and must be refused.
	assert_false(McpPathValidator.validate_resource_path("res://Project.godot", true).is_empty())
	assert_false(McpPathValidator.validate_resource_path("res://.GODOT/uid_cache.bin", true).is_empty())


func test_write_rejects_loaded_plugin_tree() -> void:
	## Overwriting a currently-loaded plugin script (plus the immediate
	## update_file() reimport) can SIGABRT the editor or corrupt the installed
	## plugin so the next enable fails to resolve scripts (#689).
	var err := McpPathValidator.validate_resource_path("res://addons/godot_ai/plugin.gd", true)
	assert_false(err.is_empty(), "writing under res://addons/godot_ai/ must be rejected")
	assert_contains(err, "addons/godot_ai")


func test_write_rejects_loaded_plugin_tree_nested() -> void:
	var err := McpPathValidator.validate_resource_path(
		"res://addons/godot_ai/handlers/new_handler.gd", true
	)
	assert_false(err.is_empty(), "writing anywhere under res://addons/godot_ai/ must be rejected")


func test_write_rejects_loaded_plugin_tree_case_insensitive() -> void:
	assert_false(
		McpPathValidator.validate_resource_path("res://Addons/Godot_AI/plugin.gd", true).is_empty()
	)


func test_write_allows_other_addons() -> void:
	## Only this plugin's own tree is blocked — other addons remain writable.
	assert_eq(McpPathValidator.validate_resource_path("res://addons/some_other_plugin/plugin.gd", true), "")


func test_read_allows_plugin_tree() -> void:
	## The block is write-only; reading the plugin's own source must still work.
	assert_eq(McpPathValidator.validate_resource_path("res://addons/godot_ai/plugin.gd"), "")


func test_loadable_accepts_uid() -> void:
	## uid:// is an opaque resource id ResourceLoader resolves to an in-project
	## resource — it cannot express traversal, so load handlers must accept it.
	assert_eq(McpPathValidator.validate_loadable_path("uid://b8x3k7q2vn1ya"), "")


func test_loadable_accepts_user() -> void:
	## user:// runtime assets were always loadable and must remain so.
	assert_eq(McpPathValidator.validate_loadable_path("user://recording.wav.tres"), "")


func test_loadable_rejects_user_traversal() -> void:
	## ...but a user:// path still can't escape the user data sandbox.
	assert_false(McpPathValidator.validate_loadable_path("user://../../etc/passwd").is_empty())


func test_loadable_still_rejects_res_traversal() -> void:
	assert_false(McpPathValidator.validate_loadable_path("res://../evil.gd").is_empty())


func test_loadable_rejects_unknown_scheme() -> void:
	assert_false(McpPathValidator.validate_loadable_path("/etc/passwd").is_empty())


# ----- reads and writes through links (#1305) -----

const FilesystemHandler := preload("res://addons/godot_ai/handlers/filesystem_handler.gd")
const SceneHandler := preload("res://addons/godot_ai/handlers/scene_handler.gd")
const ScriptHandler := preload("res://addons/godot_ai/handlers/script_handler.gd")
const ShaderHandler := preload("res://addons/godot_ai/handlers/shader_handler.gd")
const ResourceHandler := preload("res://addons/godot_ai/handlers/resource_handler.gd")
const VisualShaderHandler := preload("res://addons/godot_ai/handlers/visual_shader_handler.gd")
const _LINK_PATH := "res://_mcp_link_probe"
const _FILE_LINK_PATH := "res://_mcp_link_probe_scene.tscn"
## A link below `user://` (#1317). It points at the probe folder, which is
## itself inside `user://`: the guard refuses any link, wherever it resolves.
const _USER_LINK_PATH := "user://_mcp_user_link_probe"
## Links planted where the editor writes a sidecar beside a new file. A
## directory junction stands in for a file symlink on Windows: the guard only
## asks whether the path is a link.
const _SIDECAR_LINKS: Array[String] = ["res://_mcp_sidecar_probe.gd.uid", "res://_mcp_sidecar_probe.png.import"]
var _link_target := ""


func teardown() -> void:
	_remove_link(_LINK_PATH)
	_remove_link(_FILE_LINK_PATH)
	_remove_link(_USER_LINK_PATH)
	for sidecar: String in _SIDECAR_LINKS:
		_remove_link(sidecar)
	if not _link_target.is_empty():
		for file_name: String in DirAccess.get_files_at(_link_target):
			DirAccess.remove_absolute(_link_target.path_join(file_name))
		DirAccess.remove_absolute(_link_target)
		_link_target = ""


## A folder outside the project for links to point at.
func _make_outside_dir() -> String:
	_link_target = OS.get_user_data_dir().path_join("mcp_link_probe_target")
	DirAccess.make_dir_recursive_absolute(_link_target)
	return _link_target


## Create `res://_mcp_link_probe` pointing at a folder outside the project:
## a directory junction on Windows (no admin rights or Developer Mode needed),
## `ln -s` elsewhere. "Created" is decided without `is_link`, which is what the
## guard relies on, so a broken `is_link` fails these tests instead of skipping
## them.
func _make_dir_link(res_path: String = _LINK_PATH) -> bool:
	var target := _make_outside_dir()
	var link := ProjectSettings.globalize_path(res_path)
	var rc := -1
	if OS.get_name() == "Windows":
		rc = OS.execute("cmd", ["/c", "mklink", "/J", link.replace("/", "\\"), target.replace("/", "\\")])
	else:
		rc = OS.execute("ln", ["-s", target, link])
	return rc == 0 and DirAccess.dir_exists_absolute(link)


## Remove a probe link without following it. Always attempted, even when
## `is_link` cannot see the link. `rmdir` without /s and `rm -f` without -r
## cannot delete a real folder's contents.
func _remove_link(res_path: String) -> void:
	var link := ProjectSettings.globalize_path(res_path)
	if OS.get_name() == "Windows":
		if DirAccess.dir_exists_absolute(link):
			OS.execute("cmd", ["/c", "rmdir", link.replace("/", "\\")])
	else:
		OS.execute("rm", ["-f", link])


func test_write_refuses_path_through_linked_directory() -> void:
	## The #1305 reproduction: a link inside the project that points outside it
	## passed the lexical under-root check, so writes landed outside res://.
	if not _make_dir_link():
		skip("could not create a symlink or junction on this platform")
		return
	assert_true(DirAccess.open("res://").is_link(_LINK_PATH), "is_link must see the probe link")
	for path: String in [
		_LINK_PATH + "/escape.txt",
		_LINK_PATH + "/new_folder/deeper/escape.gd",
		_LINK_PATH + "\\escape.txt",
		"res://./_mcp_link_probe/escape.txt",
	]:
		var err := McpPathValidator.validate_resource_path(path, true)
		assert_contains(err, "filesystem link", "write through the link must be refused: %s" % path)
	assert_eq(McpPathValidator.linked_segment(_LINK_PATH + "/a/b.txt"), _LINK_PATH)
	var wrapped: Variant = McpPathValidator.path_error(_LINK_PATH + "/escape.txt", "path", true)
	assert_true(wrapped is Dictionary, "path_error must return an error dict for a linked write")


func test_write_text_through_link_leaves_the_outside_folder_untouched() -> void:
	## End to end: the real write handler, then look at the folder the link
	## points to.
	if not _make_dir_link():
		skip("could not create a symlink or junction on this platform")
		return
	var result := FilesystemHandler.new().write_file({"path": _LINK_PATH + "/escape.txt", "content": "escaped"})
	assert_true(result.has("error"), "write_text through a link must fail")
	assert_eq(DirAccess.get_files_at(_link_target).size(), 0, "nothing may be written outside the project")


## Put a file in the outside folder, so a read that escapes would return it.
func _plant_outside_file(file_name: String, content: String) -> void:
	var file := FileAccess.open(_link_target.path_join(file_name), FileAccess.WRITE)
	file.store_string(content)
	file.close()


func test_csg_bake_refuses_a_linked_output_directory() -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		skip("An edited scene is required for a CSG bake")
		return
	if not _make_dir_link():
		skip("Could not create a symlink or junction on this platform")
		return
	_plant_outside_file("existing.tres", "original content")
	var shape := CSGBox3D.new()
	track(shape)
	root.add_child(shape, true)
	var handler := preload("res://addons/godot_ai/handlers/csg_handler.gd").new(null)
	for filename in ["new.res", "existing.tres"]:
		var result := handler.bake_mesh({
			"path": McpScenePath.from_node(shape, root),
			"resource_path": _LINK_PATH.path_join(filename),
		})
		assert_is_error(result, McpErrorCodes.VALUE_OUT_OF_RANGE)
		assert_contains(result.get("error", {}).get("message", ""), "filesystem link")
	assert_false(FileAccess.file_exists(_link_target.path_join("new.res")))
	assert_eq(FileAccess.get_file_as_string(_link_target.path_join("existing.tres")), "original content")


func test_content_reads_refuse_path_through_linked_directory() -> void:
	## The read half of #1305: read_text returned a file outside the project.
	## Every read that hands file contents back must refuse the link.
	if not _make_dir_link():
		skip("could not create a symlink or junction on this platform")
		return
	_plant_outside_file("secret.txt", "OUTSIDE_MARKER")
	_plant_outside_file("secret.gd", "extends Node\n# OUTSIDE_MARKER\n")
	_plant_outside_file("secret.gdshader", "shader_type spatial;\n// OUTSIDE_MARKER\n")
	var results: Dictionary = {
		"read_text": FilesystemHandler.new().read_file({"path": _LINK_PATH + "/secret.txt"}),
		"import_get": FilesystemHandler.new().import_get({"path": _LINK_PATH + "/secret.txt"}),
		"script read": ScriptHandler.new(null).read_script({"path": _LINK_PATH + "/secret.gd"}),
		"script outline": ScriptHandler.new(null).find_symbols({"path": _LINK_PATH + "/secret.gd"}),
		"shader get": ShaderHandler.new().get_shader({"path": _LINK_PATH + "/secret.gdshader"}),
		"visual shader graph": VisualShaderHandler.new().get_graph({"path": _LINK_PATH + "/secret.tres"}),
	}
	for op: String in results:
		var result: Dictionary = results[op]
		assert_true(result.has("error"), "%s through a link must fail" % op)
		var error_info: Dictionary = result.get("error", {})
		assert_contains(str(error_info.get("message", "")), "filesystem link", "%s must name the link refusal" % op)
		assert_false(JSON.stringify(result).contains("OUTSIDE_MARKER"), "%s must not return the outside file" % op)
	assert_true(McpPathValidator.read_error(_LINK_PATH + "\\secret.txt") is Dictionary, "backslash spelling must be refused too")


func test_resource_load_refuses_json_through_a_link() -> void:
	## Godot loads any .json as a JSON resource whose `data` is the parsed
	## file, so resource_manage load returned outside files through a link.
	if not _make_dir_link():
		skip("could not create a symlink or junction on this platform")
		return
	_plant_outside_file("secrets.json", "{\"api_key\": \"OUTSIDE_MARKER\"}")
	var result := ResourceHandler.new(null).load_resource({"path": _LINK_PATH + "/secrets.json"})
	assert_true(result.has("error"), "loading JSON through a link must fail")
	var error_info: Dictionary = result.get("error", {})
	assert_contains(str(error_info.get("message", "")), "filesystem link", "load must name the link refusal")
	assert_false(JSON.stringify(result).contains("OUTSIDE_MARKER"), "load must not return the outside file")
	var inside := JSON.new()
	inside.resource_path = "res://tests/not_linked.json"
	assert_eq(McpPathValidator.linked_json_error(inside), null, "JSON outside any link still loads")


# ----- user:// is not a sandbox (#1317) -----

func test_resource_load_refuses_user_json_through_a_link() -> void:
	## The JSON guard used to return early for anything outside res://, so a
	## link below user:// handed back whatever file it led to.
	if McpPathValidator.user_dir_is_custom():
		skip("the test project uses a custom user dir; user:// JSON is refused outright")
		return
	if not _make_dir_link(_USER_LINK_PATH):
		skip("could not create a symlink or junction on this platform")
		return
	assert_eq(McpPathValidator.linked_segment(_USER_LINK_PATH + "/a/secrets.json"), _USER_LINK_PATH,
		"linked_segment must walk user:// paths below the user:// root")
	_plant_outside_file("secrets.json", "{\"api_key\": \"OUTSIDE_MARKER\"}")
	var result := ResourceHandler.new(null).load_resource({"path": _USER_LINK_PATH + "/secrets.json"})
	assert_true(result.has("error"), "loading user:// JSON through a link must fail")
	var error_info: Dictionary = result.get("error", {})
	assert_eq(str(error_info.get("code", "")), McpErrorCodes.VALUE_OUT_OF_RANGE)
	assert_contains(str(error_info.get("message", "")), "filesystem link", "load must name the link refusal")
	assert_false(JSON.stringify(result).contains("OUTSIDE_MARKER"), "load must not return the linked file")
	## Assigning the same path to an Object-typed resource property takes the
	## same check (#1317 review).
	var assigned: Variant = ResourceHandler._apply_resource_properties(
		StandardMaterial3D.new(), {"albedo_texture": _USER_LINK_PATH + "/secrets.json"}
	)
	assert_true(assigned is Dictionary and assigned.has("error"), "assigning user:// JSON through a link must fail")
	if assigned is Dictionary and assigned.has("error"):
		assert_contains(str(assigned.error.get("message", "")), "filesystem link")
	var direct := JSON.new()
	direct.resource_path = "user://_mcp_not_linked_probe.json"
	assert_eq(McpPathValidator.linked_json_error(direct), null, "user:// JSON outside any link still loads")


func test_user_json_is_refused_while_the_project_uses_a_custom_user_dir() -> void:
	## With use_custom_user_dir on, user:// is <OS data dir>/<custom name>,
	## and the name may contain '/', so a project can aim it at another
	## application's folder without any link. The setting is restored before
	## asserting; OS.get_user_data_dir() reads it live.
	var key := "application/config/use_custom_user_dir"
	var prior: Variant = ProjectSettings.get_setting(key, false)
	var user_json := JSON.new()
	user_json.resource_path = "user://_mcp_custom_dir_probe.json"
	var res_json := JSON.new()
	res_json.resource_path = "res://tests/_mcp_custom_dir_probe.json"
	ProjectSettings.set_setting(key, true)
	var detected := McpPathValidator.user_dir_is_custom()
	var refused: Variant = McpPathValidator.linked_json_error(user_json)
	var res_result: Variant = McpPathValidator.linked_json_error(res_json)
	ProjectSettings.set_setting(key, false)
	var default_result: Variant = McpPathValidator.linked_json_error(user_json)
	ProjectSettings.set_setting(key, prior)
	assert_true(detected, "user_dir_is_custom must follow the project setting")
	assert_true(refused is Dictionary, "user:// JSON must be refused under a custom user dir")
	if refused is Dictionary:
		assert_eq(refused.error.code, McpErrorCodes.VALUE_OUT_OF_RANGE)
		assert_contains(refused.error.message, "use_custom_user_dir")
	assert_eq(res_result, null, "res:// JSON is unaffected by the user dir setting")
	assert_eq(default_result, null, "user:// JSON loads again under the default app_userdata dir")


func test_custom_user_dir_follows_feature_overrides() -> void:
	## #1317 review: the engine reads the setting with GLOBAL_GET, which applies
	## feature overrides such as `.windows`, so the guard must too.
	var base_key := "application/config/use_custom_user_dir"
	var feature: String = OS.get_name().to_lower()
	if not OS.has_feature(feature):
		skip("no feature tag matches the OS name %s" % OS.get_name())
		return
	var override_key := "%s.%s" % [base_key, feature]
	var prior_base: Variant = ProjectSettings.get_setting(base_key, false)
	var had_override := ProjectSettings.has_setting(override_key)
	var prior_override: Variant = ProjectSettings.get_setting(override_key, null)
	ProjectSettings.set_setting(base_key, false)
	ProjectSettings.set_setting(override_key, true)
	var enabled_by_override := McpPathValidator.user_dir_is_custom()
	ProjectSettings.set_setting(base_key, true)
	ProjectSettings.set_setting(override_key, false)
	var disabled_by_override := McpPathValidator.user_dir_is_custom()
	ProjectSettings.set_setting(base_key, prior_base)
	if had_override:
		ProjectSettings.set_setting(override_key, prior_override)
	else:
		ProjectSettings.clear(override_key)
	assert_true(enabled_by_override, "a feature override that enables the custom dir counts")
	assert_false(disabled_by_override, "a feature override that disables the custom dir counts")


func test_user_json_is_read_from_disk_not_the_cache() -> void:
	## #1317 review: a cached JSON could hold data read while user:// pointed
	## elsewhere, so MCP reads of user:// JSON bypass the resource cache.
	var path := "user://_mcp_uncached_probe.json"
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string('{"value": 1}')
	file.close()
	var held := load(path) as JSON
	file = FileAccess.open(path, FileAccess.WRITE)
	file.store_string('{"value": 2}')
	file.close()
	var fresh := McpPathValidator.load_for_read(path) as JSON
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
	assert_true(held != null and fresh != null, "both loads return JSON")
	if held != null and fresh != null:
		assert_false(is_same(held, fresh), "the MCP read must not reuse the cached instance")
		assert_eq(int(fresh.data.get("value", 0)), 2, "the MCP read sees the current file")


func test_resource_loader_reads_still_follow_links() -> void:
	## Only reads that return file contents refuse links. The plain validator
	## (used before ResourceLoader loads) is unchanged, as the editor itself
	## loads linked folders: the dev layout loads the plugin through the
	## tests/godot/addons/godot_ai junction.
	if not _make_dir_link():
		skip("could not create a symlink or junction on this platform")
		return
	assert_eq(McpPathValidator.validate_resource_path(_LINK_PATH + "/escape.txt"), "")
	assert_eq(McpPathValidator.read_error("res://_mcp_link_probe_sibling/ok.txt"), null)


func test_write_beside_a_link_is_still_allowed() -> void:
	## Only paths that pass through the link are refused; a sibling whose name
	## merely starts the same way is an ordinary folder.
	if not _make_dir_link():
		skip("could not create a symlink or junction on this platform")
		return
	assert_eq(McpPathValidator.validate_resource_path("res://_mcp_link_probe_sibling/ok.gd", true), "")


func test_write_refuses_a_file_whose_sidecar_path_is_a_link() -> void:
	## The editor writes `<file>.uid` or `<file>.import` after a new file is
	## scanned, and FileAccess follows a link there, so a link planted at the
	## sidecar path would receive that write.
	for sidecar: String in _SIDECAR_LINKS:
		if not _make_dir_link(sidecar):
			skip("could not create a symlink or junction on this platform")
			return
		var file_path := sidecar.get_basename()
		var err := McpPathValidator.validate_resource_path(file_path, true)
		assert_contains(err, "filesystem link", "a linked sidecar must refuse the write: %s" % sidecar)
		assert_contains(err, sidecar)
	var result := FilesystemHandler.new().write_file({"path": "res://_mcp_sidecar_probe.gd", "content": "extends Node\n"})
	assert_true(result.has("error"), "write_text must fail when its sidecar path is a link")
	assert_false(FileAccess.file_exists("res://_mcp_sidecar_probe.gd"), "the file must not be created")
	assert_eq(DirAccess.get_files_at(_link_target).size(), 0, "nothing may be written outside the project")
	assert_eq(McpPathValidator.validate_resource_path("res://_mcp_sidecar_probe_sibling.gd", true), "", "files without linked sidecars still write")


func test_project_run_autosave_refuses_an_unsaved_scene_behind_a_link() -> void:
	## Saving before running writes each unsaved scene to its own path, which
	## would get past scene_save's link refusal.
	if not _make_dir_link():
		skip("could not create a symlink or junction on this platform")
		return
	var handler := preload("res://addons/godot_ai/handlers/project_handler.gd").new()
	var settings := EditorInterface.get_editor_settings()
	var key := "run/auto_save/save_before_running"
	var prior: Variant = settings.get_setting(key) if settings.has_setting(key) else null
	settings.set_setting(key, true)
	var linked_scene := _LINK_PATH + "/level.tscn"
	var refused: Variant = handler._autosave_link_error(PackedStringArray(["res://main.tscn", linked_scene]), "res://main.tscn")
	assert_true(refused is Dictionary, "an unsaved scene behind a link must refuse the autosave")
	if refused is Dictionary:
		assert_contains(refused.error.message, "filesystem link")
		assert_contains(refused.error.message, "autosave=false")
	## Unsaved global history makes the editor save the current scene even
	## when get_unsaved_scenes() does not list it.
	assert_true(handler._autosave_link_error(PackedStringArray(), linked_scene) is Dictionary, "the current scene behind a link must refuse the autosave")
	assert_eq(handler._autosave_link_error(PackedStringArray(["res://main.tscn", ""]), "res://main.tscn"), null, "ordinary unsaved scenes still autosave")
	assert_eq(handler._autosave_link_error(PackedStringArray(), ""), null, "a never-saved current scene is not a link")
	settings.set_setting(key, false)
	assert_eq(handler._autosave_link_error(PackedStringArray([linked_scene]), linked_scene), null, "nothing is saved when the editor does not save before running")
	if prior == null:
		settings.erase(key)
	else:
		settings.set_setting(key, prior)


func test_scene_save_refuses_an_external_resource_behind_a_link() -> void:
	## #1320: EditorNode::_save_scene also writes every modified external
	## resource (_save_external_resources), so an Animation or Material loaded
	## through a link and edited in memory would be written through it. The
	## edited flag is not visible to scripts, so a writable external resource
	## behind a link refuses scene_save and save_as.
	var root := EditorInterface.get_edited_scene_root()
	if root == null or root.scene_file_path.is_empty():
		skip("A saved edited scene is required")
		return
	if McpPathValidator.link_error(root.scene_file_path) != null:
		skip("The edited scene itself is behind a link")
		return
	if not _make_dir_link():
		skip("could not create a symlink or junction on this platform")
		return
	var material := StandardMaterial3D.new()
	assert_eq(ResourceSaver.save(material, _link_target.path_join("linked_material.tres")), OK)
	var linked_path := _LINK_PATH + "/linked_material.tres"
	var linked_material := load(linked_path) as StandardMaterial3D
	assert_true(linked_material != null, "the material loads through the link")
	if linked_material == null:
		return
	var holder := MeshInstance3D.new()
	holder.name = "_McpLinkedMaterialHolder"
	holder.material_override = linked_material
	track(holder)
	root.add_child(holder, true)

	var handler := SceneHandler.new()
	var state := {"saved": false, "saved_as": false}
	handler._save_scene_callable = func() -> int:
		state.saved = true
		return OK
	handler._save_scene_as_callable = func(_path: String) -> void:
		state.saved_as = true
	var saved := handler.save_scene({})
	var saved_as := handler.save_scene_as({"path": "res://tmp/_mcp_linked_resource_save_as.tscn"})
	var direct: Variant = SceneHandler.linked_external_resource_error(root)
	root.remove_child(holder)
	var after_removal: Variant = SceneHandler.linked_external_resource_error(root)
	## A linked resource nested in containers (node metadata) is found too.
	var meta_holder := Node.new()
	meta_holder.name = "_McpLinkedMetaHolder"
	meta_holder.set_meta("mcp_nested", {"items": [linked_material]})
	track(meta_holder)
	root.add_child(meta_holder, true)
	var nested: Variant = SceneHandler.linked_external_resource_error(root)
	root.remove_child(meta_holder)
	## A script from a linked addon folder is not refused: MCP never edits a
	## Script in memory, so the scene save cannot write one back.
	var script_file := FileAccess.open(_link_target.path_join("linked_script.gd"), FileAccess.WRITE)
	script_file.store_string("extends Node\n")
	script_file.close()
	var linked_script := load(_LINK_PATH + "/linked_script.gd") as Script
	var script_holder := Node.new()
	script_holder.name = "_McpLinkedScriptHolder"
	track(script_holder)
	var with_script: Variant = "script did not load"
	if linked_script != null:
		script_holder.set_script(linked_script)
		root.add_child(script_holder, true)
		with_script = SceneHandler.linked_external_resource_error(root)
		root.remove_child(script_holder)

	for result: Dictionary in [saved, saved_as]:
		assert_is_error(result, McpErrorCodes.VALUE_OUT_OF_RANGE)
		var message := str(result.get("error", {}).get("message", ""))
		assert_contains(message, linked_path, "the refusal must name the linked resource")
		assert_contains(message, "filesystem link")
	assert_false(state.saved, "scene_save must not reach the editor save")
	assert_false(state.saved_as, "save_as must not reach the editor save")
	assert_true(direct is Dictionary, "a material nested in a node property is found")
	assert_eq(after_removal, null, "the scene saves again once nothing behind the link is referenced")
	assert_eq(with_script, null, "a script behind a link does not refuse the save")
	assert_true(nested is Dictionary, "a linked material nested in node metadata is found")


func test_mutation_callers_can_keep_their_own_link_contract() -> void:
	## filesystem_mutation.gd refuses links itself (INVALID_PARAMS, outcome
	## unchanged), so it validates with refuse_links = false.
	if not _make_dir_link():
		skip("could not create a symlink or junction on this platform")
		return
	assert_eq(McpPathValidator.path_error(_LINK_PATH + "/escape.txt", "path", true, false), null)


func test_inherit_scene_refuses_linked_destination() -> void:
	if not _make_dir_link():
		skip("could not create a symlink or junction on this platform")
		return
	var refused := SceneHandler.new().inherit_scene({"base_path": "res://main.tscn", "path": _LINK_PATH + "/derived.tscn"})
	assert_is_error(refused, McpErrorCodes.VALUE_OUT_OF_RANGE)
	assert_contains(refused.error.message, "filesystem link")
	assert_false(FileAccess.file_exists(_link_target.path_join("derived.tscn")))


func test_scene_create_validates_the_path_it_writes() -> void:
	## create_scene used to validate `res://x` and then write `res://x.tscn`,
	## so a file link named `x.tscn` slipped past the check.
	if OS.get_name() == "Windows":
		skip("file symlinks need Developer Mode on Windows")
		return
	var target := _make_outside_dir().path_join("outside.tscn")
	var file := FileAccess.open(target, FileAccess.WRITE)
	file.store_string("outside")
	file.close()
	var link := ProjectSettings.globalize_path(_FILE_LINK_PATH)
	var rc := OS.execute("ln", ["-s", target, link])
	if rc != 0 or not FileAccess.file_exists(link):
		skip("could not create a file symlink on this platform")
		return
	var result := SceneHandler.new().create_scene({"path": _FILE_LINK_PATH.trim_suffix(".tscn"), "root_type": "Node3D"})
	assert_true(result.has("error"), "create_scene through a file link must fail")
	assert_eq(FileAccess.get_file_as_string(target), "outside", "the outside scene must be untouched")
