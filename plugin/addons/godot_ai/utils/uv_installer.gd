@tool
extends Node

## Installs a private copy of uv when the user clicks Set Up for Me (#1472).
##
## The old Install uv button piped an unpinned remote script into a shell
## (#542). This runs no script: it downloads one exact official build from
## PyPI, the index the server itself comes from, checks its size and SHA-256
## against the table below (which ships in the signed plugin), and only then
## unpacks `uv` and `uvx`. They land in a per-user folder that every project
## shares. PATH and any other uv are left alone.
##
## Client configs name the versioned path, so an installed version is never
## deleted, and a later pin only adds a folder beside it.

signal state_changed(state: Dictionary)

const DOWNLOAD_BASE := "https://files.pythonhosted.org/packages/"
const STALL_TIMEOUT_MS := 30000
const RUN_TIMEOUT_MS := 30000
const PUBLISH_ATTEMPTS := 20
const PUBLISH_RETRY_MS := 250
const _PRIVATE_MODE := 0x1C0  # 0700

## Written by script/update-uv-pin; do not edit by hand.
const VERSION := "0.14.0"
const BUILDS := {
	"Linux.arm64": {
		"path": "c3/9c/539451da25a0501c0512317f41678d73a97601e29693ea0737a4b3967c24/uv-0.14.0-py3-none-manylinux2014_aarch64.manylinux_2_17_aarch64.musllinux_1_1_aarch64.whl",
		"size": 18352234,
		"sha256": "8e0f49f43a6b8dffa1101e53543e751f8ef2b89e2554b820dfd556bc4a4ae3c3",
	},
	"Linux.x86_64": {
		"path": "68/ba/1a01887e40acfd13ac021213936e7d120ff6c3bc938b61a1a6bec2159a3a/uv-0.14.0-py3-none-musllinux_1_1_x86_64.whl",
		"size": 19650917,
		"sha256": "f8931a38a233d76dcd5ce36056d53d5e9cd3d68b0eecbd8a4efdf059abdd731c",
	},
	"Windows.arm64": {
		"path": "e6/65/a1ecdbc0a69e69aaa5774e78c91db1574936e6a0c28de130b3e23f28ca23/uv-0.14.0-py3-none-win_arm64.whl",
		"size": 16127779,
		"sha256": "f16a8c333b11056609b5827f2ea7fe863fd73b6110cc8626bcb4ff1e848f34c5",
	},
	"Windows.x86_64": {
		"path": "bf/58/06a44d31faa6c149eb8ff52b5f8788a1a7ab49a99600d648c49c96d0f53d/uv-0.14.0-py3-none-win_amd64.whl",
		"size": 15904029,
		"sha256": "bf2aa77b0798ddc74520593c4a89f37deca603761eec08a792587a934f42ecb3",
	},
	"macOS.arm64": {
		"path": "4f/b6/53273f03693939d28b735d44d37dadd578187efefab8f91e1b3fdfb5dbfe/uv-0.14.0-py3-none-macosx_11_0_arm64.whl",
		"size": 14868923,
		"sha256": "facb765f1064d5831935155ff350e181a691aeb57671edac3df03e4fc19c43ee",
	},
	"macOS.x86_64": {
		"path": "cc/44/25800c67dc2bfc113b878c51d46efb9de2db785315106197530caa393fdf/uv-0.14.0-py3-none-macosx_10_12_x86_64.whl",
		"size": 17877333,
		"sha256": "278b26679b8213678e50c675d44fe374086ae4451c10503021fba1745af1317f",
	},
}

var _request: HTTPRequest
var _thread: Thread
var _staging := ""
var _build: Dictionary = {}
var _progress_bytes := -1
var _progress_msec := 0
var _cancel_requested := false


## The pinned build for this editor, or {} when there is none.
static func build_for(
	os_name: String = OS.get_name(), architecture: String = Engine.get_architecture_name()
) -> Dictionary:
	return BUILDS.get("%s.%s" % [os_name, architecture], {})


## env_lookup, not OS.get_data_dir: client workers resolve this too (#691).
## macOS gets uv's own convention, ~/.local/share, rather than a path with a
## space in it, because the path is written into client configs.
static func root_dir(os_name: String = OS.get_name()) -> String:
	var base := ""
	if os_name == "Windows":
		base = McpPathTemplate.env_lookup("LOCALAPPDATA")
	else:
		base = McpPathTemplate.env_lookup("HOME")
		if not base.is_empty():
			base = base.path_join(".local/share")
	return "" if not base.is_absolute_path() else base.path_join("godot-ai/uv")


## The newest private uvx, or "". File checks only.
static func find_uvx() -> String:
	var root := root_dir()
	if root.is_empty() or not DirAccess.dir_exists_absolute(root):
		return ""
	var newest := ""
	for version in DirAccess.get_directories_at(root):
		if not _is_version(version) or not _is_complete(root.path_join(version)):
			continue
		if newest.is_empty() or _is_newer(version, newest):
			newest = version
	return "" if newest.is_empty() else _exe_path(root.path_join(newest), "uvx")


func is_running() -> bool:
	return _request != null or _thread != null


func start() -> void:
	if is_running():
		return
	_cancel_requested = false
	_build = build_for()
	var root := root_dir()
	if _build.is_empty() or root.is_empty():
		_publish("failed", "There is no uv build for this system here. Install uv with the command below.")
		return
	_staging = root.path_join(".staging-%d-%d" % [OS.get_process_id(), Time.get_ticks_usec()])
	if DirAccess.make_dir_recursive_absolute(_staging) != OK or not _make_private(root):
		_fail("Could not write to %s." % root)
		return
	_request = HTTPRequest.new()
	_request.use_threads = true
	_request.accept_gzip = false
	_request.max_redirects = 0
	_request.body_size_limit = int(_build.size)
	_request.download_file = _archive_path(_staging)
	_apply_editor_proxy(_request)
	_request.request_completed.connect(_on_download_completed)
	add_child(_request)
	_progress_bytes = -1
	_progress_msec = Time.get_ticks_msec()
	if _request.request(DOWNLOAD_BASE + str(_build.path)) != OK:
		_fail(_unreachable_message())
		return
	_publish("downloading")


## Stop and leave nothing half-installed. Joins the worker, so a plugin reload
## never frees a script that is still running. A click can come just after uv
## was published: that install is reported, but a teardown never is, because
## the dock would answer it by starting the server.
func cancel(by_user := false) -> void:
	var was_running := is_running()
	_cancel_requested = true
	_drop_request()
	if _thread != null:
		var result: Dictionary = _thread.wait_to_finish()
		_thread = null
		if by_user and bool(result.get("ok", false)):
			_on_unpacked(result)
			return
	_discard_staging()
	if was_running:
		_publish("")


func _exit_tree() -> void:
	cancel()


func _process(_delta: float) -> void:
	if _thread != null:
		if not _thread.is_alive():
			var result: Dictionary = _thread.wait_to_finish()
			_thread = null
			_on_unpacked(result)
		return
	if _request == null:
		return
	var now := Time.get_ticks_msec()
	var bytes := _request.get_downloaded_bytes()
	if bytes != _progress_bytes:
		_progress_bytes = bytes
		_progress_msec = now
		_publish("downloading")
	elif now - _progress_msec > STALL_TIMEOUT_MS:
		_fail(_unreachable_message())


func _on_download_completed(
	result: int, response_code: int, _headers: PackedStringArray, _body: PackedByteArray
) -> void:
	_drop_request()
	if result == HTTPRequest.RESULT_BODY_SIZE_LIMIT_EXCEEDED:
		_fail(_mismatch_message())
	elif result == HTTPRequest.RESULT_DOWNLOAD_FILE_CANT_OPEN or result == HTTPRequest.RESULT_DOWNLOAD_FILE_WRITE_ERROR:
		_fail("Could not write to %s." % root_dir())
	elif result != HTTPRequest.RESULT_SUCCESS:
		_fail(_unreachable_message())
	elif response_code != 200:
		_fail("The download server answered with error %d. Try again later." % response_code)
	else:
		_publish("checking")
		_thread = Thread.new()
		var target := root_dir().path_join(VERSION)
		if _thread.start(_unpack.bind(_staging, target, _build)) != OK:
			_thread = null
			_fail("Could not start checking the download. Try again.")


func _on_unpacked(result: Dictionary) -> void:
	if not bool(result.get("ok", false)):
		_fail(str(result.get("error", "")))
		return
	_discard_staging()
	print("MCP | installed uv %s in %s" % [VERSION, root_dir().path_join(VERSION)])
	_publish("done")


## Worker thread. Check, unpack, try, and only then publish with one rename.
func _unpack(staging: String, target: String, build: Dictionary) -> Dictionary:
	var error := verify(_archive_path(staging), build)
	if not error.is_empty():
		return {"ok": false, "error": error}
	var unpacked := staging.path_join("unpacked")
	error = _extract(_archive_path(staging), unpacked)
	if not error.is_empty():
		return {"ok": false, "error": error}
	var tried := McpCliExec.run(
		_exe_path(unpacked, "uvx"), ["--version"], RUN_TIMEOUT_MS, true,
		func() -> bool: return _cancel_requested
	)
	if int(tried.get("exit_code", -1)) != 0 or not str(tried.get("stdout", "")).contains(VERSION):
		return {"ok": false, "error": (
			"uv was downloaded but does not run on this system. Install uv with the command below."
		)}
	for attempt in PUBLISH_ATTEMPTS:
		if _cancel_requested:
			return {"ok": false, "error": "Cancelled."}
		_publish_files(unpacked, target)
		if _is_complete(target):
			return {"ok": true}
		## A Windows virus scanner can hold a new program open for a moment.
		OS.delay_msec(PUBLISH_RETRY_MS)
	return {"ok": false, "error": "Could not write to %s." % target}


## Another editor may publish the same version at any moment, so nothing in the
## target is ever deleted. One rename makes it whole; if someone removed half of
## it, only the missing program is put back.
static func _publish_files(unpacked: String, target: String) -> void:
	if not DirAccess.dir_exists_absolute(target):
		DirAccess.rename_absolute(unpacked, target)
		return
	for exe in ["uv", "uvx"]:
		if not FileAccess.file_exists(_exe_path(target, exe)):
			DirAccess.rename_absolute(_exe_path(unpacked, exe), _exe_path(target, exe))


## "" when the file is exactly the pinned build.
static func verify(archive: String, build: Dictionary) -> String:
	var file := FileAccess.open(archive, FileAccess.READ)
	var size := -1 if file == null else file.get_length()
	file = null
	if size != int(build.get("size", 0)) or FileAccess.get_sha256(archive) != str(build.get("sha256", "")):
		return _mismatch_message()
	return ""


static func _extract(archive: String, into: String) -> String:
	var failed := "Could not write to %s." % into
	if DirAccess.make_dir_recursive_absolute(into) != OK or not _make_private(into):
		return failed
	var reader := ZIPReader.new()
	if reader.open(archive) != OK:
		return _mismatch_message()
	for exe in ["uv", "uvx"]:
		var path := _exe_path(into, exe)
		var bytes := reader.read_file("uv-%s.data/scripts/%s" % [VERSION, path.get_file()])
		var file := FileAccess.open(path, FileAccess.WRITE)
		if bytes.is_empty() or file == null or not file.store_buffer(bytes):
			reader.close()
			return failed
		file.close()
		if not _make_private(path):
			reader.close()
			return failed
	reader.close()
	return ""


func _publish(phase: String, message := "") -> void:
	var percent := 0
	if phase == "downloading" and _request != null and int(_build.get("size", 0)) > 0:
		percent = clampi(_request.get_downloaded_bytes() * 100 / int(_build.size), 0, 100)
	state_changed.emit({"phase": phase, "percent": percent, "message": message})


func _fail(message: String) -> void:
	_drop_request()
	_discard_staging()
	_publish("failed", message)


func _drop_request() -> void:
	if _request == null:
		return
	_request.cancel_request()
	_request.queue_free()
	_request = null


func _discard_staging() -> void:
	if not _staging.is_empty():
		_remove_tree(_staging)
	_staging = ""


static func _unreachable_message() -> String:
	return "Could not download uv from files.pythonhosted.org. Check the internet connection, then try again."


static func _mismatch_message() -> String:
	return "The download is not the expected uv build, so it was deleted without running it. Try again later."


## The proxy of Editor Settings > Network, which the editor's own Asset Store uses.
static func _apply_editor_proxy(request: HTTPRequest) -> void:
	var settings := EditorInterface.get_editor_settings()
	if settings == null or not settings.has_setting("network/http_proxy/host"):
		return
	var host := str(settings.get_setting("network/http_proxy/host"))
	if not host.is_empty():
		request.set_https_proxy(host, int(settings.get_setting("network/http_proxy/port")))


static func _archive_path(staging: String) -> String:
	return staging.path_join("uv.zip")


static func _exe_path(directory: String, exe: String) -> String:
	return directory.path_join(exe + ".exe" if OS.get_name() == "Windows" else exe)


static func _is_complete(directory: String) -> bool:
	return (
		FileAccess.file_exists(_exe_path(directory, "uv"))
		and FileAccess.file_exists(_exe_path(directory, "uvx"))
	)


static func _make_private(path: String) -> bool:
	return OS.get_name() == "Windows" or FileAccess.set_unix_permissions(path, _PRIVATE_MODE) == OK


## Only the two levels this file creates; never follows into anything deeper.
static func _remove_tree(directory: String) -> void:
	if not DirAccess.dir_exists_absolute(directory):
		return
	for name in ["", "unpacked"]:
		var level := directory.path_join(name) if not name.is_empty() else directory
		for file in ["uv.zip", _exe_path("", "uv").get_file(), _exe_path("", "uvx").get_file()]:
			if FileAccess.file_exists(level.path_join(file)):
				DirAccess.remove_absolute(level.path_join(file))
	if DirAccess.dir_exists_absolute(directory.path_join("unpacked")):
		DirAccess.remove_absolute(directory.path_join("unpacked"))
	DirAccess.remove_absolute(directory)


static func _is_version(text: String) -> bool:
	var parts := text.split(".")
	return parts.size() == 3 and Array(parts).all(func(part: String) -> bool: return part.is_valid_int())


static func _is_newer(version: String, than: String) -> bool:
	var left := version.split(".")
	var right := than.split(".")
	for index in 3:
		if int(left[index]) != int(right[index]):
			return int(left[index]) > int(right[index])
	return false
