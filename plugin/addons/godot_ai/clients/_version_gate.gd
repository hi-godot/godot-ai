@tool
class_name McpClientVersionGate
extends RefCounted

## Resolves and caches the installed version of an external MCP client CLI.
## Used only by descriptors that need to choose a config shape from a version
## gate; descriptors still carry plain data, not per-client control flow.

const PROBE_TIMEOUT_MS := 4000
const CACHE_TTL_MS := 300000

static var _cache: Dictionary = {}
static var _cache_mutex := Mutex.new()
## Incremented by `clear_cache()`. A probe captures this before spawning and
## publishes only when it is unchanged, so a result that started before a
## Refresh cannot repopulate the cache with the old CLI's version.
static var _cache_generation := 0
static var _test_version_override: String = ""
static var _test_override_set := false
static var _probe_count_for_test := 0


## `cli_names` are tried in order. The first line containing a semantic
## version wins; a missing CLI or a failed probe caches an empty result so a
## dock refresh does not spawn the same probe repeatedly.
static func version_for(
	cli_names: PackedStringArray,
	args: PackedStringArray = PackedStringArray(["--version"]),
	allow_probe: bool = true
) -> String:
	if _test_override_set:
		return _test_version_override
	if cli_names.is_empty():
		return ""
	var key := "|".join(cli_names) + "::" + "|".join(args)
	var now := Time.get_ticks_msec()
	_cache_mutex.lock()
	var generation := _cache_generation
	var cached: Variant = _cache.get(key, null)
	if cached is Dictionary:
		var cached_at := int(cached.get("at", 0))
		if now - cached_at < CACHE_TTL_MS:
			var cached_version := str(cached.get("version", ""))
			_cache_mutex.unlock()
			return cached_version
	_cache_mutex.unlock()
	if not allow_probe:
		return ""

	_probe_count_for_test += 1
	var exe_names: Array[String] = []
	for cli_name in cli_names:
		exe_names.append(String(cli_name))
	var exe := McpCliFinder.find(exe_names)
	var version := ""
	if not exe.is_empty():
		var probe := McpCliExec.run(exe, Array(args), PROBE_TIMEOUT_MS, false)
		if int(probe.get("exit_code", -1)) == 0:
			version = parse_version(str(probe.get("stdout", "")))

	_cache_mutex.lock()
	if generation == _cache_generation:
		_cache[key] = {"version": version, "at": now}
	_cache_mutex.unlock()
	return version


## Leading semantic version in CLI version output (`opencode v2.4.3`,
## `2.4.3`), or "" when the output has none.
static func parse_version(output: String) -> String:
	var regex := RegEx.create_from_string("(\\d+\\.\\d+\\.\\d+)")
	var found := regex.search(output)
	return found.get_string(1) if found != null else ""


## True when both versions parse and `candidate` is at least `minimum`.
static func at_least(candidate: String, minimum: String) -> bool:
	var candidate_tuple := McpServerVersionCheck.version_tuple(candidate)
	var minimum_tuple := McpServerVersionCheck.version_tuple(minimum)
	if candidate_tuple.is_empty() or minimum_tuple.is_empty():
		return false
	return McpServerVersionCheck.compare(candidate_tuple, minimum_tuple) >= 0


static func clear_cache() -> void:
	_cache_mutex.lock()
	_cache.clear()
	_cache_generation += 1
	_cache_mutex.unlock()


## Test seam: avoids spawning a real client CLI in headless tests.
static func set_version_for_test(version: String) -> void:
	_test_version_override = version
	_test_override_set = true


static func clear_version_for_test() -> void:
	_test_version_override = ""
	_test_override_set = false


static func get_probe_count_for_test() -> int:
	return _probe_count_for_test


static func reset_probe_count_for_test() -> void:
	_probe_count_for_test = 0
