@tool
extends McpTestSuite

## Set Up for Me (#1472): only the exact pinned build may be unpacked or run.
## The real download is covered by tests/integration/test_uv_setup.py.

const Installer := preload("res://addons/godot_ai/utils/uv_installer.gd")
const UvResolution := preload("res://addons/godot_ai/utils/uv_resolution_policy.gd")
const DockScript := preload("res://addons/godot_ai/mcp_dock.gd")

var _root := ""
var _saved_env := {}


func suite_name() -> String:
	return "uv_installer"


func setup() -> void:
	_root = OS.get_cache_dir().path_join("godot-ai-uv-test-%d-%d" % [OS.get_process_id(), Time.get_ticks_usec()])
	DirAccess.make_dir_recursive_absolute(_root)
	for name in ["HOME", "LOCALAPPDATA"]:
		_saved_env[name] = OS.get_environment(name) if OS.has_environment(name) else null
		OS.set_environment(name, _root)


func teardown() -> void:
	for name: String in _saved_env:
		if _saved_env[name] == null:
			OS.unset_environment(name)
		else:
			OS.set_environment(name, _saved_env[name])
	McpPathTemplate.warm_env_snapshot()
	_delete(_root)


func _delete(path: String) -> void:
	var dir := DirAccess.open(path)
	if dir == null:
		return
	dir.include_hidden = true
	for file in dir.get_files():
		dir.remove(file)
	for child in dir.get_directories():
		_delete(path.path_join(child))
	DirAccess.remove_absolute(path)


## A staged download whose uvx is this shell script, and its matching pin.
func _staged(uvx_script: String) -> Dictionary:
	var staging := _root.path_join("staging")
	DirAccess.make_dir_recursive_absolute(staging)
	var packer := ZIPPacker.new()
	packer.open(Installer._archive_path(staging))
	for exe in ["uv", "uvx"]:
		packer.start_file("uv-%s.data/scripts/%s" % [Installer.VERSION, Installer._exe_path("", exe).get_file()])
		packer.write_file(uvx_script.to_utf8_buffer())
		packer.close_file()
	packer.close()
	var archive := Installer._archive_path(staging)
	return {
		"staging": staging,
		"build": {
			"size": FileAccess.get_file_as_bytes(archive).size(),
			"sha256": FileAccess.get_sha256(archive),
		},
	}


func _install_version(version: String, exes: Array = ["uv", "uvx"]) -> void:
	var directory := Installer.root_dir().path_join(version)
	DirAccess.make_dir_recursive_absolute(directory)
	for exe: String in exes:
		FileAccess.open(Installer._exe_path(directory, exe), FileAccess.WRITE).store_string("x")


func test_every_pinned_build_is_complete() -> void:
	assert_true(Installer._is_version(Installer.VERSION))
	assert_false(UvResolution.uv_version_too_old("uvx " + Installer.VERSION))
	assert_eq(Installer.BUILDS.size(), 6)
	for platform: String in Installer.BUILDS:
		var build: Dictionary = Installer.BUILDS[platform]
		assert_true(str(build.path).get_file().begins_with("uv-%s-py3-none-" % Installer.VERSION), platform)
		assert_eq(str(build.sha256).length(), 64, platform)
		assert_gt(int(build.size), 1000000, platform)
	assert_eq(Installer.build_for("Android", "arm64"), {})


func test_a_changed_download_is_refused_before_it_is_unpacked() -> void:
	var staged := _staged("#!/bin/sh\necho never run > %s\n" % _root.path_join("ran"))
	var target := _root.path_join("target")
	var installer := Installer.new()
	for tampered: Dictionary in [
		{"size": staged.build.size, "sha256": "0".repeat(64)},
		{"size": int(staged.build.size) + 1, "sha256": staged.build.sha256},
		{},
	]:
		var result: Dictionary = installer._unpack(staged.staging, target, tampered)
		assert_false(result.ok)
		assert_contains(result.error, "not the expected uv build")
	assert_false(DirAccess.dir_exists_absolute(str(staged.staging).path_join("unpacked")))
	assert_false(DirAccess.dir_exists_absolute(target))
	assert_false(FileAccess.file_exists(_root.path_join("ran")))
	installer.free()


func test_a_checked_build_is_tried_and_then_published_whole() -> void:
	if OS.get_name() == "Windows":
		skip("a script cannot stand in for uvx.exe")
		return
	var staged := _staged("#!/bin/sh\necho uvx %s\n" % Installer.VERSION)
	var target := _root.path_join("target")
	var installer := Installer.new()
	assert_eq(installer._unpack(staged.staging, target, staged.build), {"ok": true})
	assert_contains(FileAccess.get_file_as_string(target.path_join("uv")), Installer.VERSION)
	assert_eq(FileAccess.get_unix_permissions(target.path_join("uvx")) & 0x1FF, 0x1C0)
	installer.free()


func test_publishing_never_replaces_what_another_editor_published() -> void:
	var unpacked := _root.path_join("unpacked")
	var target := Installer.root_dir().path_join(Installer.VERSION)
	for present: Array in [["uv", "uvx"], ["uv"], ["uvx"]]:
		_delete(target)
		_install_version(Installer.VERSION, present)
		DirAccess.make_dir_recursive_absolute(unpacked)
		for exe in ["uv", "uvx"]:
			FileAccess.open(Installer._exe_path(unpacked, exe), FileAccess.WRITE).store_string("mine")
		Installer._publish_files(unpacked, target)
		assert_true(Installer._is_complete(target), str(present))
		for exe in ["uv", "uvx"]:
			assert_eq(
				FileAccess.get_file_as_string(Installer._exe_path(target, exe)),
				"x" if exe in present else "mine", "%s with %s there" % [exe, present]
			)


func test_a_build_that_does_not_run_here_is_not_published() -> void:
	if OS.get_name() == "Windows":
		skip("a script cannot stand in for uvx.exe")
		return
	var target := _root.path_join("target")
	var installer := Installer.new()
	for script in ["#!/bin/sh\nexit 1\n", "#!/bin/sh\necho uvx 0.0.1\n"]:
		var staged := _staged(script)
		var result: Dictionary = installer._unpack(staged.staging, target, staged.build)
		assert_false(result.ok)
		assert_contains(result.error, "does not run on this system")
		assert_false(DirAccess.dir_exists_absolute(target))
		installer._staging = staged.staging
		installer._discard_staging()
		assert_false(DirAccess.dir_exists_absolute(staged.staging), "nothing is left behind")
	installer.free()


func test_the_newest_complete_private_uvx_is_used() -> void:
	assert_eq(Installer.find_uvx(), "")
	_install_version("0.9.30")
	_install_version("0.14.0")
	_install_version("0.15.0", ["uvx"])
	_install_version(".staging-1-2")
	assert_eq(Installer.find_uvx(), Installer._exe_path(Installer.root_dir().path_join("0.14.0"), "uvx"))
	assert_true(McpClientConfigurator.uvx_file_present())


func test_the_private_uvx_replaces_only_one_that_is_too_old() -> void:
	## #1477: an outdated uv cannot start the server, so it must not win.
	var name := McpClientConfigurator._uvx_cli_names()[0]
	var own := _root.path_join(name)
	var had := McpCliFinder._searched.has(name)
	var cached := str(McpCliFinder._cache.get(name, ""))
	McpCliFinder._searched[name] = true
	McpCliFinder._cache[name] = own
	McpClientConfigurator._uvx_versions[own] = "uv-tool-uvx 0.5.29 (ca73c4754 2025-02-05)"
	assert_eq(McpClientConfigurator.find_uvx(), own, "there is nothing better yet")
	_install_version("0.14.0")
	assert_eq(McpClientConfigurator.find_uvx(), Installer.find_uvx())
	McpClientConfigurator._uvx_versions[own] = "uvx 0.9.25"
	assert_eq(McpClientConfigurator.find_uvx(), own, "the user's own uv wins again once updated")
	McpClientConfigurator._uvx_versions.erase(own)
	McpCliFinder.invalidate(name)
	if had:
		McpCliFinder._searched[name] = true
		McpCliFinder._cache[name] = cached


func test_cancel_stops_the_download_and_clears_the_staging_folder() -> void:
	var installer := Installer.new()
	var phases: Array[String] = []
	installer.state_changed.connect(func(state: Dictionary) -> void: phases.append(state.phase))
	installer._staging = _root.path_join("staging")
	DirAccess.make_dir_recursive_absolute(installer._staging)
	installer._request = HTTPRequest.new()
	assert_true(installer.is_running())
	installer.cancel()
	assert_false(installer.is_running())
	assert_eq(phases, [""] as Array[String])
	assert_false(DirAccess.dir_exists_absolute(_root.path_join("staging")))
	installer.cancel()
	assert_eq(phases.size(), 1, "cancelling nothing says nothing")
	installer.free()


func test_only_a_users_cancel_reports_an_install_that_had_finished() -> void:
	for row: Array in [[true, true, "done"], [false, true, ""], [true, false, ""]]:
		var installer := Installer.new()
		var phases: Array[String] = []
		installer.state_changed.connect(func(state: Dictionary) -> void: phases.append(state.phase))
		var published: bool = row[1]
		installer._thread = Thread.new()
		installer._thread.start(func() -> Dictionary: return {"ok": published})
		installer.cancel(row[0])
		assert_eq(phases, [row[2]] as Array[String], str(row))
		assert_false(installer.is_running())
		installer.free()


func test_download_failures_are_explained() -> void:
	var installer := Installer.new()
	var states: Array[Dictionary] = []
	installer.state_changed.connect(func(state: Dictionary) -> void: states.append(state))
	installer._on_download_completed(HTTPRequest.RESULT_CANT_CONNECT, 0, PackedStringArray(), PackedByteArray())
	installer._on_download_completed(HTTPRequest.RESULT_SUCCESS, 503, PackedStringArray(), PackedByteArray())
	installer._on_download_completed(HTTPRequest.RESULT_BODY_SIZE_LIMIT_EXCEEDED, 200, PackedStringArray(), PackedByteArray())
	assert_eq(states.map(func(state: Dictionary) -> String: return state.phase), ["failed", "failed", "failed"])
	assert_contains(states[0].message, "internet connection")
	assert_contains(states[1].message, "503")
	assert_contains(states[2].message, "not the expected uv build")
	installer.free()


func test_dock_shows_each_step_of_the_install() -> void:
	if Installer.build_for().is_empty():
		skip("no pinned build for this system")
		return
	var dock := DockScript.new()
	dock._setup_container = VBoxContainer.new()
	var requests: Array[bool] = []
	dock.uv_install_requested.connect(func(install: bool) -> void: requests.append(install))
	dock._add_uv_setup_rows()
	_button(dock, "Set Up for Me").pressed.emit()
	_clear(dock)
	dock._uv_install_state = {"phase": "downloading", "percent": 41}
	dock._add_uv_setup_rows()
	assert_eq(dock._uv_progress_label.text, "Downloading uv… 41%")
	dock.present_uv_install_state({"phase": "downloading", "percent": 42})
	assert_eq(dock._uv_progress_label.text, "Downloading uv… 42%")
	assert_eq(_button(dock, "Set Up for Me"), null, "one install at a time")
	_button(dock, "Cancel").pressed.emit()
	assert_eq(requests, [true, false] as Array[bool])
	_clear(dock)
	dock._uv_install_state = {"phase": "failed", "message": "why it failed"}
	dock._add_uv_setup_rows()
	var shown := dock._setup_container.find_children("*", "Label", true, false).map(
		func(label: Label) -> String: return label.text
	)
	assert_true(shown.has("why it failed"))
	assert_true(_button(dock, "Set Up for Me") != null, "it can be tried again")
	dock._setup_container.free()
	dock.free()


func _clear(dock: DockScript) -> void:
	for child in dock._setup_container.get_children():
		child.free()


func _button(dock: DockScript, text: String) -> Button:
	for button: Button in dock._setup_container.find_children("*", "Button", true, false):
		if button.text == text:
			return button
	return null
