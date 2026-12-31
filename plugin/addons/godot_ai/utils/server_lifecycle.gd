@tool
class_name McpServerLifecycleManager
extends RefCounted

## One serialized lifecycle episode. Late effect results carry its ID.
signal snapshot_changed(snapshot: Dictionary)
signal transport_ready(ws_port: int, ws_capability: String)
signal transport_cleared(reason: String)
signal effect_requested(episode_id: int, effect: String, payload: Dictionary)
signal startup_finished(path: String)

const Authority := preload("res://addons/godot_ai/utils/server_authority.gd")
const CliExec := preload("res://addons/godot_ai/clients/_cli_exec.gd")
const ClientConfigurator := preload("res://addons/godot_ai/client_configurator.gd")
const PortResolver := preload("res://addons/godot_ai/utils/port_resolver.gd")
const ServerEditorQuery := preload("res://addons/godot_ai/utils/server_editor_query.gd")
const ServerState := preload("res://addons/godot_ai/utils/mcp_server_state.gd")
const ServerVersionCheck := preload("res://addons/godot_ai/utils/server_version_check.gd")
const TransportCapability := preload("res://addons/godot_ai/utils/transport_capability.gd")
const UvResolution := preload("res://addons/godot_ai/utils/uv_resolution_policy.gd")

const DORMANT := "DORMANT"
const STARTING := "STARTING"
const READY := "READY"
const BLOCKED := "BLOCKED"
const RECOVERING := "RECOVERING"
## How long a server launched to replace an occupant may wait for the port.
## A Windows update took 25.262 s from the child's port-wait phase until the
## incumbent released the port. Keep time for those exact identity checks
## and termination before the child gives up. Python caps this at the same
## 60 s; the later capability proof has its own 180 s deadline.
const REPLACEMENT_WAIT_FOR_PORT_MS := 60_000
## How long the replacement gives its launched server to reach that port
## wait before it kills the occupant. The launch may be uvx installing the
## version the update just brought in; until the server reports it is at its
## bind loop, the occupant keeps serving and the port never looks free to an
## attach bridge that would spawn a backend of its own into the gap.
const REPLACEMENT_LAUNCH_READY_TIMEOUT_MS := 120_000
const STARTUP_PHASE_WAITING_FOR_PORT := "waiting_for_port"
const STOPPING := "STOPPING"

const PROBE := "PROBE"
const LAUNCH := "LAUNCH"
const PROVE := "PROVE"
const REPLACE := "REPLACE"
const STOP := "STOP"

const STATUS_PATH := "/godot-ai/status"
## Status proof (#1339); the Python side is transport/status_proof.py.
const STATUS_PROOF_SCHEME := "GodotAI-Status-Proof"
const STATUS_CHALLENGE_HEADER := "X-Godot-AI-Status-Challenge"
const STATUS_PROOF_HEADER := "x-godot-ai-status-proof"
const STATUS_PROOF_SUPPORT_HEADER := "x-godot-ai-status-proof-version"
const STATUS_REQUEST_DOMAIN := "godot-ai-status-request-v1\n"
const STATUS_RESPONSE_DOMAIN := "godot-ai-status-response-v1\n"
## Normal starts and recovery need the same settling window as post-update
## adoption. A healthy authenticated status response can take over a second.
const DEFAULT_PROBE_TIMEOUT_MS := 3000
const STALE_PRE_V4_HINT := "stale_pre_v4_server"
## Wording-only hint: a Windows MSIX-packaged AI client keeps a private copy
## of the capability record that this editor cannot see (#1279). Like the
## pre-v4 hint it is never authority; the block stays non-replaceable.
const PACKAGED_CLIENT_RECORD_HINT := "packaged_client_record"
const DEFAULT_PROVE_TIMEOUT_MS := 180_000
const LAUNCH_FINGERPRINT_TIMEOUT_MS := 15_000
## A launcher that died before the server wrote a startup report is re-run
## once with `--version` to recover what it printed (#1165). The launches it
## explains died at once (an interpreter uv refuses, a missing wheel under
## --no-build, a proxy or cache failure), so a re-check still running after
## this long is killed and quoted as nothing.
const LAUNCHER_RECHECK_TIMEOUT_MS := 10_000
## The most of the launcher's output the dock and log ever quote.
const LAUNCHER_LINE_MAX_CHARS := 300
## uv status lines that say what it did, never why it failed.
const _LAUNCHER_NOISE_PREFIXES: Array[String] = [
	"Resolved ", "Prepared ", "Installed ", "Uninstalled ", "Audited ",
	"Downloading ", "Downloaded ", "Building ", "Built ", "Updating ",
	"Updated ", "Using ", "Installing ", "Checking ", "Fetching ",
	"+ ", "- ", "~ ",
]
const REPLACEMENT_TTL_MS := 15_000
const IDENTITY_CAPTURE_STAGES := ["launch", "first_server", "final_server"]
## An authenticated endpoint that drops (a late keepalive, a server restart)
## is re-probed automatically with this backoff, each attempt re-proving the
## server exactly as a start does; after the last one the block stays until
## the dock's Restart (#962). A server that stays ready this long earns a
## fresh budget, so a flapping one cannot loop forever.
const ENDPOINT_RECOVERY_DELAYS_SECONDS: Array[float] = [1.0, 2.0, 4.0, 8.0, 16.0]
const ENDPOINT_RECOVERY_STABLE_MS := 60_000
## Block reasons a start probe can leave that may clear by themselves: an
## occupant whose identity is unproven (a godot-ai record names the port, yet
## the status probe through it did not complete), or a listener table Windows
## could not read. Only these share the endpoint re-probe budget; after the
## last attempt the block stays until the user acts. Every other block reason
## waits for the user at once.
const TRANSIENT_PROBE_REASONS: Array[String] = ["occupied", "port_occupancy_unknown"]
## Once the re-probe budget is spent, a slow read-only watch keeps checking
## whether a provable godot-ai server came back (`godot-ai attach`, a restart
## after a crash) and adopts it (#1294). It never launches, stops or replaces
## anything, so it cannot reopen the spawn storms the budget prevents.
const ADOPTION_WATCH_INTERVAL_SECONDS := 60.0

var _endpoint_recovery_attempts := 0
## When the current READY began; a loss after a stable minute earns a fresh budget.
var _ready_since_msec := 0
## The episode whose re-probe is scheduled; 0 when none is pending.
var _endpoint_recovery_pending_episode := 0
## The BLOCKED episode the adoption watch is attached to, or 0 (#1294).
var _adoption_watch_episode := 0
const MAX_STATUS_BODY_BYTES := 8 * 1024

var _episode: Dictionary = _dormant_episode(0)
var _next_episode_id := 0
var _plan: Dictionary = {}
var _transport
var _process_grant
## The server instance last proven under `_owned_instance_grant`; read only
## while that grant is still `_process_grant` (see owned_server_instance_id).
var _owned_instance_grant
var _owned_instance_id := ""
var _replacement_authorization
var _effect: Dictionary = {}

func configure(plan: Dictionary) -> void:
	## Capture caller-owned values once. Configuration is intentionally inert.
	if not _plan.is_empty():
		return
	_plan = plan.duplicate(true)
	_plan["http_port"] = int(_plan.get("http_port", ClientConfigurator.DEFAULT_HTTP_PORT))
	_plan["ws_port"] = int(_plan.get("ws_port", ClientConfigurator.DEFAULT_WS_PORT))
	_plan["expected_version"] = str(_plan.get("expected_version", ""))
	_plan["capability_path"] = str(_plan.get("capability_path", ""))
	_plan["probe_timeout_ms"] = int(_plan.get("probe_timeout_ms", DEFAULT_PROBE_TIMEOUT_MS))
	_plan["prove_timeout_ms"] = int(_plan.get("prove_timeout_ms", DEFAULT_PROVE_TIMEOUT_MS))
	_plan["keep_alive"] = bool(_plan.get("keep_alive", false))
	_plan["automatic_effects"] = bool(_plan.get("automatic_effects", true))
	_plan["defer_effects"] = bool(_plan.get("defer_effects", true))

func start_server() -> void:
	if _plan.is_empty():
		_block_without_effect("not_configured", "Server lifecycle is not configured.")
		return
	if str(_episode.get("state")) in [STARTING, RECOVERING, STOPPING]:
		return
	if _process_grant != null:
		force_restart_server()
		return
	_begin_start_episode()


## Telemetry applies without a plugin reload, so a server started later from
## this plan must not bring back the value captured before the user changed it.
func set_telemetry_enabled(enabled: bool) -> void:
	if not _plan.is_empty():
		_plan["disable_telemetry"] = not enabled


## Start again once there is a launcher that works (#1472). The plan is captured
## once and stays as it was; only the server command is replaced, and only while
## a missing or outdated uv is what blocks the start.
func start_with_found_command(server_command: Array[String]) -> bool:
	if server_command.is_empty():
		return false
	if str(_episode.get("state")) != BLOCKED or not str(_episode.get("reason")) in ["no_command", "uv_outdated"]:
		return false
	_plan["server_command"] = server_command.duplicate()
	start_server()
	return true


func _begin_start_episode(existing_id := 0, probe := true) -> void:
	_cancel_effect()
	_adoption_watch_episode = 0
	_replacement_authorization = null
	_transport = null
	var config_error := McpAllowHosts.configuration_error(str(_plan.get("allow_hosts", "")))
	if not config_error.is_empty():
		_block_without_effect("unsupported_remote_access", config_error)
		startup_finished.emit("blocked:unsupported_remote_access")
		return
	if existing_id <= 0:
		_next_episode_id += 1
		existing_id = _next_episode_id
	_episode = {
		"id": existing_id,
		"state": STARTING,
		"phase": PROBE if probe else LAUNCH,
		"reason": "",
		"message": "Probing the configured server endpoint." if probe else "Launching the managed server.",
		"ready_kind": "",
		"effect": "",
		"expected_version": str(_plan.get("expected_version", "")),
		"actual_version": "",
		"blocked_target": {},
		"launch": {},
		"after_stop": "",
		"snapshot_diagnostic": {},
		"proof_stage_attempts": {"launch": 0, "first_server": 0, "final_server": 0},
	}
	_publish()
	if not probe:
		return
	_request_effect(PROBE, {
		"http_port": int(_plan.http_port),
		"expected_version": str(_plan.expected_version),
		"expected_ws_port": int(_plan.ws_port),
		"timeout_ms": int(_plan.probe_timeout_ms),
		"grant": _process_grant,
	})


func stop_server(force_inline := false) -> void:
	## Ordinary duplicate Stop clicks coalesce. Update/exit teardown passes
	## force_inline: it must join even an existing STOP worker before scripts can
	## be replaced, then re-check the same exact grant synchronously.
	if str(_episode.get("state")) == STOPPING and not force_inline:
		return
	_adopt_cancelled_launch(_cancel_effect())
	_next_episode_id += 1
	var launch: Dictionary = _episode.get("launch", {}).duplicate(true)
	_episode = _stopping_episode(_next_episode_id, launch, "")
	_transport = null
	_replacement_authorization = null
	transport_cleared.emit("server stopping")
	_publish()
	if _process_grant == null:
		_finish_stop()
		return
	_request_effect(STOP, _stop_payload(launch), force_inline)


func force_restart_server() -> bool:
	if not has_managed_server():
		return false
	_cancel_effect()
	_next_episode_id += 1
	var launch: Dictionary = _episode.get("launch", {}).duplicate(true)
	_episode = _stopping_episode(_next_episode_id, launch, "start")
	_episode["message"] = "Restarting the managed server."
	_transport = null
	transport_cleared.emit("server restarting")
	_publish()
	_request_effect(STOP, _stop_payload(launch))
	return true


## `expected` is the server the user confirmed (instance_id, version, port).
## When given, a different server blocking now is never authorized, even if
## it is replaceable: the user did not see it.
func authorize_replacement(now_msec := -1, ttl_msec := REPLACEMENT_TTL_MS, expected := {}) -> bool:
	if str(_episode.get("state")) != BLOCKED:
		return false
	var target: Dictionary = _episode.get("blocked_target", {})
	if not bool(target.get("replaceable", false)):
		return false
	if not expected.is_empty() and not _is_same_server(target, expected):
		return false
	if now_msec < 0:
		now_msec = Time.get_ticks_msec()
	_replacement_authorization = Authority.ReplacementAuthorization.new(
		str(target.get("instance_id", "")),
		str(target.get("version", "")),
		int(target.get("port", 0)),
		now_msec + maxi(0, ttl_msec),
	)
	return _replacement_authorization.is_available(now_msec)


## With `only_if_unshared`, the worker leaves the target running unless it
## reports that no other editor is connected.
func replace_authorized(now_msec := -1, only_if_unshared := false) -> bool:
	if str(_episode.get("state")) != BLOCKED or _replacement_authorization == null:
		return false
	if now_msec < 0:
		now_msec = Time.get_ticks_msec()
	var target: Dictionary = _episode.get("blocked_target", {}).duplicate(true)
	if not _replacement_authorization.spend(
		now_msec,
		str(target.get("instance_id", "")),
		str(target.get("version", "")),
		int(target.get("port", 0)),
	):
		_replacement_authorization = null
		return false
	_replacement_authorization = null
	_episode["state"] = RECOVERING
	_episode["phase"] = ""
	_episode["message"] = "Replacing the explicitly authorized server."
	_episode["effect"] = ""
	_publish()
	## The replacement launches our server first and kills the target only
	## then, so the port never looks free to a bridge polling to spawn its
	## own backend; the launched server waits for the port to free.
	var launch_plan := _plan.duplicate(true)
	launch_plan["wait_for_port_ms"] = REPLACEMENT_WAIT_FOR_PORT_MS
	_request_effect(REPLACE, {
		"target": target,
		"timeout_ms": int(_plan.get("probe_timeout_ms", DEFAULT_PROBE_TIMEOUT_MS)),
		"launch": launch_plan,
		"only_if_unshared": only_if_unshared,
	})
	return true


func request_replacement(expected := {}, only_if_unshared := false) -> bool:
	var now := Time.get_ticks_msec()
	return (
		authorize_replacement(now, REPLACEMENT_TTL_MS, expected)
		and replace_authorized(now, only_if_unshared)
	)


static func _is_same_server(target: Dictionary, expected: Dictionary) -> bool:
	return (
		str(target.get("instance_id", "")) == str(expected.get("instance_id", ""))
		and str(target.get("version", "")) == str(expected.get("version", ""))
		and int(target.get("port", 0)) == int(expected.get("port", 0))
	)


func can_recover_incompatible_server() -> bool:
	return (
		str(_episode.get("state")) == BLOCKED
		and bool(_episode.get("blocked_target", {}).get("replaceable", false))
	)


func prepare_for_update_reload() -> Dictionary:
	stop_server(true)
	var state := str(_episode.get("state", ""))
	if state == DORMANT and _process_grant == null:
		return {"ok": true}
	return {
		"ok": false,
		"reason": str(_episode.get("reason", "stop_incomplete")),
		"message": str(_episode.get(
			"message", "The managed server did not stop before update activation."
		)),
	}


func teardown_for_editor_exit(live_snapshot: Dictionary = {}) -> void:
	## A launch effect can create the process immediately before teardown joins
	## it. Recover that exact PID+fingerprint result before deciding whether
	## there is an owned child to stop or intentionally detach.
	_adopt_cancelled_launch(_cancel_effect())
	if _process_grant == null:
		_detach_to_dormant("adopted server left running")
		return
	if bool(_plan.get("keep_alive", false)):
		_detach_to_dormant("keep_server_on_exit")
		return
	var live := live_snapshot.duplicate(true) if not live_snapshot.is_empty() else _probe_current_transport()
	if active_lease_count(live) > 0:
		_detach_to_dormant("active attach lease")
		return
	stop_server(true)


func detach_server(reason := "server left running") -> void:
	_detach_to_dormant(reason)


func _detach_to_dormant(reason: String) -> void:
	_cancel_effect()
	_process_grant = null
	_transport = null
	_replacement_authorization = null
	_next_episode_id += 1
	_episode = _dormant_episode(_next_episode_id)
	_episode["message"] = reason
	transport_cleared.emit(reason)
	_publish()


func transport_authenticated(version: String) -> void:
	if str(_episode.get("state")) != READY:
		return
	var expected := str(_episode.get("expected_version", ""))
	if _server_version_compatibility(version, expected).get("compatible", false):
		_episode["actual_version"] = version
		_publish()
		return
	var public_transport: Dictionary = _transport.public_snapshot() if _transport != null else {}
	_block(
		"incompatible",
		"Server v%s does not match plugin v%s. Choose Replace to continue."
		% [version, expected],
		{
			"instance_id": str(public_transport.get("server_instance_id", "")),
			"version": version,
			"port": int(public_transport.get("http_port", 0)),
			"replaceable": not str(public_transport.get("server_instance_id", "")).is_empty(),
		},
	)


func transport_lost(reason := "Authenticated server endpoint was lost.") -> void:
	if str(_episode.get("state")) != READY:
		return
	_transport = null
	## Stability is measured from the moment the server became READY, not
	## from when a recovery started, so a slow recovery cannot refresh its
	## own budget and a server that held for a minute does.
	if _ready_since_msec != 0 and Time.get_ticks_msec() - _ready_since_msec >= ENDPOINT_RECOVERY_STABLE_MS:
		_endpoint_recovery_attempts = 0
	_ready_since_msec = 0
	_block_and_reprobe("endpoint_lost", reason)


## Block, then re-probe on the shared backoff budget (#962). A lost endpoint
## and a start probe whose occupant is unproven spend the same attempts; after
## the last one the block stays until the user acts. The probed reason and
## target are kept, so the diagnostics name the real cause.
func _block_and_reprobe(reason: String, message: String, target: Dictionary = {}) -> void:
	var limit := ENDPOINT_RECOVERY_DELAYS_SECONDS.size()
	if _endpoint_recovery_attempts >= limit:
		_endpoint_recovery_pending_episode = 0
		## Armed before the block publishes, so its one snapshot already
		## reports the watch.
		_adoption_watch_episode = int(_episode.get("id", 0))
		_block(
			reason,
			"%s Automatic re-probing gave up after %d attempts; %s Still checking every %ds for a godot-ai server to adopt." % [
				message, limit, _gave_up_next_step(reason), int(ADOPTION_WATCH_INTERVAL_SECONDS),
			],
			target,
		)
		if bool(_plan.get("automatic_effects", true)):
			_adoption_watch_after(ADOPTION_WATCH_INTERVAL_SECONDS, _adoption_watch_episode)
		return
	_endpoint_recovery_attempts += 1
	var delay := float(ENDPOINT_RECOVERY_DELAYS_SECONDS[_endpoint_recovery_attempts - 1])
	_endpoint_recovery_pending_episode = int(_episode.get("id", 0))
	_block(
		reason,
		"%s Re-probing in %ds (attempt %d of %d)." % [
			message, int(delay), _endpoint_recovery_attempts, limit,
		],
		target,
	)
	var what := (
		"server endpoint lost (%s)" % message
		if reason == "endpoint_lost"
		else "start probe blocked (%s)" % message
	)
	print(
		"MCP | %s; re-probing in %ds (attempt %d of %d)"
		% [what, int(delay), _endpoint_recovery_attempts, limit]
	)
	if bool(_plan.get("automatic_effects", true)):
		_recover_lost_endpoint_after(delay, _endpoint_recovery_pending_episode)


## What the user does once the automatic attempts are spent. A lost endpoint
## is probed again by Restart. An unproven occupant has to clear first: the
## lifecycle never replaces a process it cannot identify.
static func _gave_up_next_step(reason: String) -> String:
	if reason == "endpoint_lost":
		return "click Restart."
	return "click Restart once the port is free or its server answers."


## Whether a blocked episode may be re-probed by `recover_lost_endpoint`:
## a lost endpoint, or a start probe whose occupant is unproven. `occupied`
## qualifies only when its probe scheduled the re-probe, which an occupant
## that answered never does.
static func _is_reprobe_reason(reason: String) -> bool:
	return reason == "endpoint_lost" or reason in TRANSIENT_PROBE_REASONS


## The scheduled re-probe. Only the episode whose re-probe is pending, and only
## while its attempt is still pending, may start it: a dock Restart or a newer
## loss in between supersedes the timer. Only a lost endpoint and a start probe
## whose occupant is unproven are re-probed; every other block waits for the
## user (#962).
func recover_lost_endpoint(episode_id: int) -> bool:
	if episode_id <= 0 or episode_id != _endpoint_recovery_pending_episode:
		return false
	if episode_id != int(_episode.get("id", -1)):
		_endpoint_recovery_pending_episode = 0
		return false
	if str(_episode.get("state")) != BLOCKED or not _is_reprobe_reason(str(_episode.get("reason"))):
		_endpoint_recovery_pending_episode = 0
		return false
	_endpoint_recovery_pending_episode = 0
	## Losing a socket does not prove that the shared backend needs restarting.
	## The probe retains ownership only after checking the exact listener again.
	_begin_start_episode()
	return str(_episode.get("state")) != BLOCKED


## One read-only check of the adoption watch (#1294). Only the watched BLOCKED
## episode, with no effect in flight, may run it; a Restart, Stop or newer
## episode supersedes it. It requests a PROBE without leaving BLOCKED, and
## `_complete_probe` adopts only a server the probe proves; anything else
## keeps the block and schedules the next check. Returns whether a probe ran.
func adoption_watch_tick(episode_id: int) -> bool:
	if episode_id <= 0 or episode_id != _adoption_watch_episode:
		return false
	if episode_id != int(_episode.get("id", -1)) or str(_episode.get("state")) != BLOCKED 			or not _is_reprobe_reason(str(_episode.get("reason"))):
		_adoption_watch_episode = 0
		return false
	if not _effect.is_empty() or not str(_episode.get("effect", "")).is_empty():
		return false
	_episode["watch_probe"] = true
	_request_effect(PROBE, {
		"http_port": int(_plan.http_port),
		"expected_version": str(_plan.expected_version),
		"expected_ws_port": int(_plan.ws_port),
		"timeout_ms": int(_plan.probe_timeout_ms),
		"grant": _process_grant,
	})
	return true


func _adoption_watch_after(delay_seconds: float, episode_id: int) -> void:
	var tree := Engine.get_main_loop()
	if tree is SceneTree:
		await (tree as SceneTree).create_timer(delay_seconds).timeout
	if not is_instance_valid(self):
		return
	adoption_watch_tick(episode_id)


## The result of a adoption watch probe. A compatible, provable server is
## adopted (or, when this editor still holds the grant for that process,
## owned again); every other outcome keeps the block exactly as it was and
## waits for the next check. Never launches.
func _complete_adoption_watch_probe(result: Dictionary) -> void:
	_retire_owned_identity_if_gone(result)
	if str(result.get("outcome", "")) == "compatible":
		var transport = result.get("transport")
		var disposition := str(result.get("owned_disposition", ""))
		if transport != null and transport.is_valid():
			if _process_grant != null and disposition == "owned":
				_adoption_watch_episode = 0
				_ready("owned", transport, str(result.get("version", "")))
				return
			if _process_grant == null or disposition in ["gone", "replaced"]:
				_process_grant = null
				_adoption_watch_episode = 0
				_ready("adopted", transport, str(result.get("version", "")))
				return
	_publish()
	if bool(_plan.get("automatic_effects", true)) and _adoption_watch_episode == int(_episode.get("id", 0)):
		_adoption_watch_after(ADOPTION_WATCH_INTERVAL_SECONDS, _adoption_watch_episode)


func _recover_lost_endpoint_after(delay_seconds: float, episode_id: int) -> void:
	var tree := Engine.get_main_loop()
	if tree is SceneTree:
		await (tree as SceneTree).create_timer(delay_seconds).timeout
	if not is_instance_valid(self):
		return
	recover_lost_endpoint(episode_id)


func complete_effect(episode_id: int, effect: String, result: Dictionary) -> bool:
	if episode_id != int(_episode.get("id", -1)):
		return false
	if effect != str(_episode.get("effect", "")):
		return false
	_episode["effect"] = ""
	match effect:
		PROBE:
			_complete_probe(result)
		LAUNCH:
			_complete_launch(result)
		PROVE:
			_complete_prove(result)
		REPLACE:
			_complete_replace(result)
		STOP:
			_complete_stop(result)
		_:
			return false
	return true


func _complete_probe(result: Dictionary) -> void:
	if bool(_episode.get("watch_probe", false)):
		_episode.erase("watch_probe")
		_complete_adoption_watch_probe(result)
		return
	match str(result.get("outcome", "blocked")):
		"compatible":
			var transport = result.get("transport")
			if transport == null or not transport.is_valid():
				_block("invalid_transport", "The server returned invalid transport authority.")
				return
			var disposition := str(result.get("owned_disposition", ""))
			if _process_grant != null and disposition == "owned":
				_ready("owned", transport, str(result.get("version", "")))
			elif _process_grant == null or disposition in ["gone", "replaced"]:
				_process_grant = null
				_ready("adopted", transport, str(result.get("version", "")))
			else:
				_block("process_authority_mismatch", "Managed process identity could not be proven during recovery. Click Restart to retry.")
		"free":
			if _process_grant != null:
				if str(result.get("owned_disposition", "")) not in ["gone", "replaced"]:
					_block("process_authority_mismatch", "The managed process is still running without a proven endpoint. Click Restart to retry.")
					return
				_process_grant = null
			_episode["phase"] = LAUNCH
			_episode["message"] = "Launching the managed server."
			_publish()
			var launch_plan := _plan.duplicate(true)
			launch_plan["baseline_instance_id"] = str(result.get("baseline_instance_id", ""))
			_request_effect(LAUNCH, launch_plan)
		_:
			_retire_owned_identity_if_gone(result)
			## A start probe whose occupant is unproven says nothing final: the
			## port may clear by itself (a peer server slow to answer, a listener
			## table Windows could not read), so it is re-probed on the endpoint
			## budget. The evidence grants nothing: an unproven occupant is
			## never replaceable, whatever the result claims.
			if bool(result.get("transient", false)):
				var target: Dictionary = result.get("target", {}).duplicate(true)
				target["replaceable"] = false
				_block_and_reprobe(
					str(result.get("reason", "occupied")),
					str(result.get("message", "The configured endpoint is unavailable.")),
					target,
				)
				return
			_block(
				str(result.get("reason", "occupied")),
				str(result.get("message", "The configured endpoint is unavailable.")),
				result.get("target", {}),
			)


func _complete_launch(result: Dictionary) -> void:
	if not bool(result.get("ok", false)):
		## The process usually died before its identity could be captured
		## because it refused to start; it says why in its startup report.
		_block(
			str(result.get("reason", "launch_failed")),
			str(result.get("message", "Server launch failed."))
			+ startup_report_summary(str(_plan.get("startup_report", ""))),
		)
		return
	var pid := int(result.get("pid", 0))
	var fingerprint := str(result.get("fingerprint", ""))
	var launch := {
		"pid": pid,
		"fingerprint": fingerprint,
		"http_capability": str(result.get("http_capability", "")),
		"ws_capability": str(result.get("ws_capability", "")),
		"baseline_instance_id": str(result.get("baseline_instance_id", "")),
	}
	_process_grant = _owned_process_grant(pid, fingerprint)
	if not _process_grant.is_valid():
		_process_grant = null
		_block("launch_unproven", "The launched process identity could not be proven.")
		return
	_episode["launch"] = launch
	_episode["phase"] = PROVE
	_episode["prove_deadline_msec"] = (
		Time.get_ticks_msec() + int(_plan.get("prove_timeout_ms", DEFAULT_PROVE_TIMEOUT_MS))
	)
	_episode["message"] = "Waiting for the managed server capability record."
	_publish()
	_request_effect(PROVE, _prove_payload())


func _complete_prove(result: Dictionary) -> void:
	_remember_snapshot_evidence(result)
	if bool(result.get("pending", false)):
		_episode["proof_pending_reason"] = str(result.get("reason", "unknown"))
		if Time.get_ticks_msec() >= int(_episode.get("prove_deadline_msec", 0)):
			_block(
				"proof_timeout",
				"The managed server proof timed out at %s."
				% str(_episode.get("proof_pending_reason", "unknown"))
				+ _snapshot_diagnostic_sentence()
				+ startup_report_summary(str(_plan.get("startup_report", ""))),
			)
			return
		_retry_effect_after(PROVE, _prove_payload(), 0.15)
		return
	if not bool(result.get("ok", false)):
		var message := str(result.get("message", "Managed server proof failed."))
		var pending_reason := str(_episode.get("proof_pending_reason", ""))
		if not pending_reason.is_empty():
			message += " Last pending proof: %s." % pending_reason
		message += _snapshot_diagnostic_sentence()
		_block(str(result.get("reason", "proof_failed")), message)
		return
	var launch: Dictionary = _episode.get("launch", {})
	var pid := int(result.get("pid", 0))
	var fingerprint := str(result.get("fingerprint", ""))
	var exact_grant = _owned_process_grant(pid, fingerprint)
	if not exact_grant.is_valid():
		_block(
			"process_proof_failed",
			"The server process identity changed before proof completed."
			+ _snapshot_diagnostic_sentence(),
		)
		return
	_process_grant = exact_grant
	launch["pid"] = pid
	launch["fingerprint"] = fingerprint
	_episode["launch"] = launch
	_ready("owned", result.get("transport"), str(result.get("version", "")))


func _complete_replace(result: Dictionary) -> void:
	if not bool(result.get("ok", false)):
		## A different server took the port after the user approved replacing
		## the one named in the dialog. Keep the refusal, then probe again so
		## the status names the server that is there now, not a crash.
		if str(result.get("reason", "")) == "replacement_target_changed":
			_begin_start_episode(int(_episode.get("id", 0)))
			return
		_block(str(result.get("reason", "replacement_failed")), str(result.get("message", "Authorized replacement failed.")), result.get("target", {}))
		return
	_process_grant = null
	_transport = null
	var launch: Dictionary = result.get("launch", {})
	if launch.is_empty():
		_begin_start_episode(int(_episode.get("id", 0)))
		return
	## Our server was launched before the target was killed and is taking
	## the port now; continue exactly as a fresh launch would, at its proof.
	_begin_start_episode(int(_episode.get("id", 0)), false)
	_complete_launch(launch)


func _complete_stop(result: Dictionary) -> void:
	if not bool(result.get("ok", false)):
		_block(str(result.get("reason", "stop_refused")), str(result.get("message", "Managed stop authority no longer matches the process.")))
		return
	_finish_stop()


func _finish_stop() -> void:
	var continue_with_start := str(_episode.get("after_stop", "")) == "start"
	var stopped_pid := get_server_pid()
	_process_grant = null
	_transport = null
	_replacement_authorization = null
	var pid_file := str(_plan.get("pid_file", ""))
	if not pid_file.is_empty() and FileAccess.file_exists(pid_file):
		DirAccess.remove_absolute(pid_file)
	var completed_id := int(_episode.get("id", 0))
	_episode = _dormant_episode(completed_id)
	_publish()
	if stopped_pid > 1:
		print("MCP | stopped server (PID %d)" % stopped_pid)
	if continue_with_start:
		_begin_start_episode()


func _ready(kind: String, transport, version: String) -> void:
	if transport == null or not transport.is_valid():
		_block("invalid_transport", "The server returned invalid transport authority.")
		return
	_transport = transport
	if has_managed_server():
		_owned_instance_grant = _process_grant
		_owned_instance_id = str(transport.server_instance_id())
	_ready_since_msec = maxi(1, Time.get_ticks_msec())
	_episode["state"] = READY
	_episode["phase"] = ""
	_episode["ready_kind"] = kind
	_episode["actual_version"] = version
	_episode["reason"] = ""
	_episode["message"] = "Server ready (%s)." % kind
	_episode["blocked_target"] = {}
	_episode["launch"] = {}
	_publish()
	if kind == "owned":
		print("MCP | started server (PID %d)" % get_server_pid())
	elif kind == "adopted":
		print("MCP | adopted external server")
	transport_ready.emit(transport.ws_port(), transport.ws_capability())
	startup_finished.emit(kind)


func _block(reason: String, message: String, target: Dictionary = {}) -> void:
	_transport = null
	_replacement_authorization = null
	_episode["state"] = BLOCKED
	_episode["phase"] = ""
	_episode["reason"] = reason
	_episode["message"] = message
	_episode["blocked_target"] = target.duplicate(true)
	_episode["effect"] = ""
	_publish()
	transport_cleared.emit(message)
	startup_finished.emit("blocked:%s" % reason)


func _block_without_effect(reason: String, message: String) -> void:
	_next_episode_id += 1
	_episode = _dormant_episode(_next_episode_id)
	_episode["state"] = BLOCKED
	_episode["reason"] = reason
	_episode["message"] = message
	_publish()


func _request_effect(kind: String, payload: Dictionary, force_inline := false) -> void:
	if not _effect.is_empty():
		_block("effect_overlap", "Lifecycle attempted overlapping effects.")
		return
	_episode["effect"] = kind
	_publish()
	var episode_id := int(_episode.id)
	var copied := payload.duplicate(true)
	if not bool(_plan.get("automatic_effects", true)):
		effect_requested.emit(episode_id, kind, copied)
		return
	if force_inline or not bool(_plan.get("defer_effects", true)) or not (Engine.get_main_loop() is SceneTree):
		complete_effect(episode_id, kind, _execute_effect(kind, copied))
		return
	var thread := Thread.new()
	if thread.start(_execute_effect.bind(kind, copied)) != OK:
		complete_effect(episode_id, kind, {"ok": false, "reason": "worker_start_failed"})
		return
	_effect = {"thread": thread, "episode_id": episode_id, "kind": kind}
	_await_effect(thread, episode_id, kind)


func _await_effect(thread: Thread, episode_id: int, kind: String) -> void:
	var tree := Engine.get_main_loop()
	while thread.is_alive() and tree is SceneTree:
		await (tree as SceneTree).process_frame
	if _effect.get("thread") != thread:
		return
	var result: Variant = thread.wait_to_finish()
	_effect.clear()
	if result is Dictionary:
		complete_effect(episode_id, kind, result)
	else:
		complete_effect(episode_id, kind, {"ok": false, "reason": "invalid_effect_result"})


func _cancel_effect() -> Dictionary:
	if _effect.is_empty():
		return {}
	var kind := str(_effect.get("kind", ""))
	var thread: Thread = _effect.get("thread")
	_effect.clear()
	if thread == null:
		return {"kind": kind, "result": {"ok": false, "reason": "missing_effect_thread"}}
	var result: Variant = thread.wait_to_finish()
	return {
		"kind": kind,
		"result": (
			result
			if result is Dictionary
			else {"ok": false, "reason": "invalid_effect_result"}
		),
	}


## Preserve process authority when cancellation joins a launch that already
## spawned. The caller may then stop by exact fingerprint; it never kills by a
## bare PID and never treats a failed/unproven launch as owned.
func _adopt_cancelled_launch(cancelled: Dictionary) -> bool:
	if str(cancelled.get("kind", "")) != LAUNCH:
		return false
	var result: Dictionary = cancelled.get("result", {})
	if not bool(result.get("ok", false)):
		return false
	var grant = _owned_process_grant(
		int(result.get("pid", 0)), str(result.get("fingerprint", ""))
	)
	if not grant.is_valid():
		return false
	_process_grant = grant
	_episode["launch"] = {
		"pid": int(result.get("pid", 0)),
		"fingerprint": str(result.get("fingerprint", "")),
		"http_capability": str(result.get("http_capability", "")),
		"ws_capability": str(result.get("ws_capability", "")),
		"baseline_instance_id": str(result.get("baseline_instance_id", "")),
	}
	return true


static func _owned_process_grant(pid: int, fingerprint: String):
	return Authority.OwnedProcessGrant.new(
		pid, fingerprint, maxi(1, Time.get_ticks_msec())
	)


func _retry_effect_after(kind: String, payload: Dictionary, delay_seconds: float) -> void:
	var episode_id := int(_episode.get("id", 0))
	var tree := Engine.get_main_loop()
	if tree is SceneTree:
		await (tree as SceneTree).create_timer(delay_seconds).timeout
	if episode_id == int(_episode.get("id", -1)) and str(_episode.get("state")) == STARTING:
		_request_effect(kind, payload)


func _execute_effect(kind: String, payload: Dictionary) -> Dictionary:
	match kind:
		PROBE:
			return _effect_probe_owned(payload)
		LAUNCH:
			return _effect_launch(payload)
		PROVE:
			return _effect_prove(payload)
		REPLACE:
			return _effect_replace(payload)
		STOP:
			return _effect_stop(payload)
	return {"ok": false, "reason": "unknown_effect"}


## The probe, plus what became of the owned process. Every outcome carries
## that disposition, so a blocked result can still retire the identity of a
## server that is gone.
func _effect_probe_owned(payload: Dictionary) -> Dictionary:
	var port := int(payload.http_port)
	var grant = payload.get("grant")
	var disposition := "gone"
	if grant != null:
		var pid := int(grant.process_id())
		var alive := PortResolver.pid_alive(pid)
		disposition = _owned_process_disposition(
			grant, alive, PortResolver.process_fingerprint(pid) if alive else "",
		)
		if disposition == "unproven":
			return _blocked_probe_result("process_authority_mismatch", port, {}, false,
				"managed process identity could not be proven; click Restart to retry")
	var result := _effect_probe(payload.merged({"owned_disposition": disposition}, true))
	if not result.has("owned_disposition"):
		result["owned_disposition"] = disposition
	## Who holds the port, for the Replace confirmation's wording only. Found
	## here on the worker so the dialog never waits on netstat.
	if str(result.get("reason", "")) in ["incompatible", "occupied"] and result.get("target") is Dictionary:
		result["target"]["pids"] = PortResolver.find_all_pids_on_port(int(payload.http_port))
	return result


## `owned_disposition` in the payload is the owned process's state as
## `_effect_probe_owned` proved it; absent, there is no owned process.
func _effect_probe(payload: Dictionary) -> Dictionary:
	var port := int(payload.http_port)
	var expected_version := str(payload.expected_version)
	var expected_ws_port := int(payload.expected_ws_port)
	var grant = payload.get("grant")
	var disposition := str(payload.get("owned_disposition", "gone"))
	var listeners := PortResolver.windows_listener_snapshot() if OS.get_name() == "Windows" else {}
	var capability := _read_capability(port)
	var live := _probe_with_capability(port, capability, int(payload.timeout_ms), listeners)
	if _authenticated_status_matches_record(live, capability):
		var version := str(live.get("version", ""))
		var ws_port := int(live.get("ws_port", 0))
		if _server_status_compatibility(version, expected_version, ws_port, expected_ws_port).get("compatible", false):
			if disposition == "owned" and (
				not PortResolver.find_all_pids_on_port(port).has(int(grant.process_id()))
				or not grant.matches(int(grant.process_id()), PortResolver.process_fingerprint(int(grant.process_id())))
			):
				return _blocked_probe_result("process_authority_mismatch", port, live, false,
					"the authenticated endpoint does not match the managed process; click Restart to retry")
			return {
				"outcome": "compatible",
				"owned_disposition": disposition,
				"version": version,
				"transport": _transport_from(port, ws_port, live, capability),
			}
		return _blocked_probe_result("incompatible", port, live, true)
	var occupied: bool
	if OS.get_name() == "Windows":
		var occupancy := PortResolver.windows_port_occupancy(port, listeners)
		if occupancy == PortResolver.PortOccupancy.UNKNOWN:
			var unknown := _blocked_probe_result("port_occupancy_unknown", port, live)
			unknown["transient"] = true
			return unknown
		occupied = occupancy == PortResolver.PortOccupancy.OCCUPIED
	else:
		occupied = PortResolver.is_port_in_use(port)
	if occupied:
		var detail := _record_probe_failure_detail(capability, live)
		var blocked := _blocked_probe_result("occupied", port, live, false, detail)
		var pre_v4 := _untrusted_pre_v4_occupant_version(port, int(payload.timeout_ms))
		if not pre_v4.is_empty():
			blocked["message"] = stale_pre_v4_message(port, pre_v4)
			blocked["target"]["hint"] = STALE_PRE_V4_HINT
		elif str(capability.get("http", "")).is_empty():
			apply_packaged_client_record_hint(blocked, port, _packaged_client_local_app_data())
		elif _occupant_identity_unproven(capability, live):
			## The record names the port but proves nothing about who holds
			## it; re-probe on the endpoint budget instead of blocking at once.
			blocked["transient"] = true
		return blocked
	## The server binds both ports before it publishes anything. A held
	## WebSocket port (a server moved off the HTTP port, or another editor)
	## would kill the launch at preflight; say so now and name the setting.
	if expected_ws_port > 0:
		var ws_occupied := (
			PortResolver.windows_port_occupancy(expected_ws_port, listeners) == PortResolver.PortOccupancy.OCCUPIED
			if OS.get_name() == "Windows" else PortResolver.is_port_in_use(expected_ws_port)
		)
		if ws_occupied:
			return ws_port_blocked_result(expected_ws_port)
	return {
		"outcome": "free",
		"owned_disposition": disposition,
		"baseline_instance_id": str(capability.get("instance_nonce", "")),
	}


## Why an existing capability record did not authenticate the occupant, so a
## "held by another process" report can be acted on. Empty when there was no
## record to try, or when the probe succeeded and the mismatch is elsewhere.
static func _record_probe_failure_detail(capability: Dictionary, live: Dictionary) -> String:
	if str(capability.get("http", "")).is_empty():
		return ""
	var error := str(live.get("error", "")).strip_edges()
	if error.is_empty():
		if str(live.get("name", "")) != "godot-ai":
			return "a godot-ai record for this port exists, but the listener did not answer as godot-ai"
		return "a godot-ai record for this port exists, but it belongs to a different server instance"
	if bool(live.get("pre_proof_server", false)) and bool(live.get("legacy_bearer", false)):
		return (
			"an older Godot AI server holds this port, but it did not accept this port's record (%s). " % error
			+ "Quit the AI client keeping it alive, or stop that server, then click Restart"
		)
	if bool(live.get("pre_proof_server", false)):
		return (
			"an older Godot AI server holds this port and cannot prove its identity, so this plugin will not send it a credential. "
			+ "Quit the AI client keeping it alive, or stop that server, then click Restart"
		)
	if error == "unproven_listener":
		return "a godot-ai record for this port exists, but the listener could not prove it holds that record's credential"
	return "a godot-ai record for this port exists, but its status probe failed: %s" % error


## `%LOCALAPPDATA%` on Windows, "" elsewhere: the root the packaged-client
## diagnostic looks under. A seam so tests can point it at a fake tree.
func _packaged_client_local_app_data() -> String:
	if OS.get_name() != "Windows":
		return ""
	return OS.get_environment("LOCALAPPDATA").strip_edges()


## Explains an "occupied" block with no readable record when a packaged
## (MSIX) client's redirected record for `port` exists under
## `local_app_data`. Only an existence check: the record is never read, so
## the occupant stays unauthenticated and `replaceable` is untouched.
static func apply_packaged_client_record_hint(
	blocked: Dictionary, port: int, local_app_data: String
) -> void:
	if local_app_data.strip_edges().is_empty():
		return
	var folder := TransportCapability.packaged_client_record_folder(port, local_app_data)
	if folder.is_empty():
		return
	blocked["message"] = "%s %s" % [
		str(blocked.get("message", "")),
		packaged_client_record_message(folder, local_app_data),
	]
	blocked["target"]["hint"] = PACKAGED_CLIENT_RECORD_HINT


## `folder` is the redirected `Packages/<package>/LocalCache/Local/godot-ai`.
static func packaged_client_record_message(folder: String, local_app_data: String) -> String:
	var package_name := folder.get_base_dir().get_base_dir().get_base_dir().get_file()
	var shared := local_app_data.strip_edges().simplify_path().path_join("godot-ai")
	return (
		"A packaged (MSIX) AI client, %s, may be holding this port: it keeps a "
		+ "private copy of a Godot AI capability record in %s, which an editor "
		+ "started outside that package cannot see. The copy is a clue, not proof; "
		+ "check which process holds the port first. If it is that client's server, "
		+ "quit the client and wait until the port is free, make sure %s exists "
		+ "(create the folder if it is missing), delete %s, then restart the client "
		+ "and click Reload Plugin."
	) % [package_name, _native_path(folder), _native_path(shared), _native_path(folder)]


static func _native_path(path: String) -> String:
	return path.replace("/", "\\") if OS.get_name() == "Windows" else path


## Whether an occupied port holds an occupant nobody has identified: a
## godot-ai record names the port, yet the status probe through it did not
## complete. It may be a peer server slow to answer or one whose listener
## died, or an unrelated process behind a stale record; nothing tells them
## apart, so this evidence never makes the occupant replaceable. The probe is
## simply repeated on the endpoint recovery budget (TRANSIENT_PROBE_REASONS).
static func _occupant_identity_unproven(capability: Dictionary, live: Dictionary) -> bool:
	return (
		not str(capability.get("http", "")).is_empty()
		and not bool(live.get("reachable", false))
	)


static func ws_port_blocked_result(ws_port: int) -> Dictionary:
	return {
		"outcome": "blocked",
		"reason": "ws_occupied",
		"message": (
			"WebSocket port %d is already in use by another process. "
			+ "Set `godot_ai/ws_port` in Editor Settings to a free port "
			+ "(the dock's port picker moves both ports), then reconfigure your AI clients."
		) % ws_port,
		"target": {"instance_id": "", "version": "", "port": ws_port, "replaceable": false},
	}


func _effect_launch(payload: Dictionary) -> Dictionary:
	var port := int(payload.http_port)
	if bool(payload.get("http_port_reserved", false)):
		return {"ok": false, "reason": "port_reserved", "message": "Port %d is reserved by Windows." % port}
	var server_command: Array = payload.get("server_command", [])
	if server_command.is_empty():
		return {"ok": false, "reason": "no_command", "message": "No godot-ai server command was found."}
	var listener_problem := PortResolver.listener_tools_problem()
	if not listener_problem.is_empty():
		return {"ok": false, "reason": "listener_tools_missing", "message": listener_problem}
	## Do not spawn into a directory the server cannot publish from (#988):
	## the failure would only surface as a proof timeout three minutes later.
	var directory_problem := TransportCapability.directory_write_problem(port)
	if not directory_problem.is_empty():
		return {"ok": false, "reason": "capability_dir_unwritable", "message": directory_problem}
	var args: Array[String] = []
	args.assign(server_command.slice(1))
	args.append_array(_server_flags(payload))
	var environment := {
		"GODOT_AI_PLUGIN_SPAWNED": "1",
	}
	if int(payload.get("wait_for_port_ms", 0)) > 0:
		environment["GODOT_AI_WAIT_FOR_PORT_MS"] = str(int(payload.get("wait_for_port_ms", 0)))
	if OS.get_name() != "Windows" and not bool(payload.get("keep_alive", false)):
		environment["GODOT_AI_OWNER_PID"] = str(OS.get_process_id())
	if bool(payload.get("keep_alive", false)):
		environment["GODOT_AI_NO_IDLE_EXIT"] = "1"
	if bool(payload.get("disable_telemetry", false)):
		environment["GODOT_AI_DISABLE_TELEMETRY"] = "true"
	environment.merge(source_environment(payload), true)
	var pid_file := str(payload.get("pid_file", ""))
	if not pid_file.is_empty() and FileAccess.file_exists(pid_file):
		DirAccess.remove_absolute(pid_file)
	var startup_report := str(payload.get("startup_report", ""))
	if not startup_report.is_empty() and FileAccess.file_exists(startup_report):
		DirAccess.remove_absolute(startup_report)
		## A report this launch could not clear would be read as this
		## launch's: a stale "waiting_for_port" phase would let a replacement
		## kill its occupant before the new server holds the port.
		if FileAccess.file_exists(startup_report):
			return {
				"ok": false,
				"reason": "stale_startup_report",
				"message": "A previous server's startup report could not be removed: %s" % startup_report,
			}
	## An old uv rejects the launch options and exits at once, which would only
	## surface as a process that could not be identified. The dock shows this
	## version anyway, so asking here costs no extra process.
	if UvResolution.is_production_command(server_command):
		var uv_version := ClientConfigurator.uvx_version_at(str(server_command[0]))
		if UvResolution.uv_version_too_old(uv_version):
			return {
				"ok": false,
				"reason": "uv_outdated",
				"message": "uv %s is too old to start the server; Godot AI needs uv %s or newer." % [
					UvResolution.parse_uv_version(uv_version), UvResolution.MIN_UV_VERSION
				],
			}
	## Names this launch in what the server reports, so a phase read from the
	## report is never another launch's.
	var launch_id := "%d-%d-%d" % [OS.get_process_id(), Time.get_ticks_usec(), randi()]
	environment["GODOT_AI_LAUNCH_ID"] = launch_id
	var spawned := spawn_capability_process(str(server_command[0]), args, environment)
	var pid := int(spawned.pid)
	if pid <= 1:
		return {"ok": false, "reason": "launch_failed", "message": "The server process could not be launched."}
	## OS.create_process can return before POSIX exec replaces the child image.
	## Capture only after the command is branded and its exact fingerprint is
	## stable across two reads; otherwise a legitimate exec looks like PID reuse.
	var capture_started := Time.get_ticks_msec()
	var attempts: Array = []
	var snapshot_diagnostics: Array = []
	var exact_grant := PortResolver.capture_process_kill_grant(pid, true, attempts, snapshot_diagnostics)
	var fingerprint_deadline := capture_started + LAUNCH_FINGERPRINT_TIMEOUT_MS
	while exact_grant.is_empty() and Time.get_ticks_msec() < fingerprint_deadline:
		OS.delay_msec(100)
		exact_grant = PortResolver.capture_process_kill_grant(pid, true, attempts, snapshot_diagnostics)
	var fingerprint := str(exact_grant.get("fingerprint", ""))
	return {
		"ok": not fingerprint.is_empty(),
		"reason": "launch_unproven" if fingerprint.is_empty() else "",
		"message": (
			_launch_unproven_message(
				pid, attempts, Time.get_ticks_msec() - capture_started, snapshot_diagnostics
			)
			+ launcher_failure_suffix(server_command, startup_report, pid, source_environment(payload))
			if fingerprint.is_empty()
			else ""
		),
		"pid": pid,
		"fingerprint": fingerprint,
		"http_capability": spawned.http,
		"ws_capability": spawned.websocket,
		"baseline_instance_id": str(payload.get("baseline_instance_id", "")),
		"launch_id": launch_id,
	}


static func _snapshot_diagnostic_summary(diagnostics: Array) -> String:
	var labels: Array[String] = []
	for item in diagnostics.slice(0, 8):
		var stage: String = item.stage if item.stage in PortResolver.SNAPSHOT_DIAGNOSTIC_STAGES else "unknown"
		var category: String = item.category if item.category in PortResolver.SNAPSHOT_DIAGNOSTIC_CATEGORIES else "unknown"
		var label := "launch_grant/%s/%s" % [stage, category]
		if int(item.depth) >= 0:
			label += " at depth %d" % clampi(int(item.depth), 0, 16)
		if int(item.count) > 1:
			label += " x%d" % clampi(int(item.count), 1, 10000)
		if int(item.elapsed_ms) >= 0:
			label += " (first query %d ms)" % clampi(int(item.elapsed_ms), 0, 600000)
		if not labels.has(label):
			labels.append(label)
	return "" if labels.is_empty() else " Snapshot diagnostics: " + "; ".join(labels) + "."


## Name which identity check failed so a Windows report can be acted on
## (#988, #1012 both surfaced as this bare sentence). Diagnostic only: the
## values are read once more after the capture budget and never grant
## authority.
func _launch_unproven_message(
	pid: int, attempts: Array, elapsed_ms: int, snapshot_diagnostics: Array = []
) -> String:
	var capture_diagnostics: Array = []
	var snapshot: Variant = _capture_process_snapshot(pid, capture_diagnostics)
	var alive := PortResolver.pid_alive(pid, snapshot)
	var creation_identity := PortResolver.process_creation_identity(pid, snapshot)
	## Summarise the per-attempt refusals as "reason×count" in first-seen order.
	var counts := {}
	var order: Array[String] = []
	for entry in attempts:
		var key := str(entry)
		if not counts.has(key):
			counts[key] = 0
			order.append(key)
		counts[key] = int(counts[key]) + 1
	var summary: Array[String] = []
	for key in order:
		summary.append("%s×%d" % [key, int(counts[key])])
	var message := (
		"The launched process identity could not be captured in %d attempts over %.1f s "
		+ "(pid %d, creation_identity=%s, now alive=%s, refusals: %s)."
	) % [
		attempts.size(),
		elapsed_ms / 1000.0,
		pid,
		"unavailable" if creation_identity.is_empty() else creation_identity,
		"unknown" if PortResolver.capture_failed(snapshot) else ("yes" if alive else "no"),
		", ".join(summary) if not summary.is_empty() else "none recorded",
	]
	return message + _snapshot_diagnostic_summary(snapshot_diagnostics + capture_diagnostics)


func _capture_process_snapshot(pid: int, diagnostics: Variant = null) -> Variant:
	return PortResolver.capture_process_snapshot(pid, diagnostics)


func _remember_snapshot_evidence(result: Dictionary) -> void:
	var diagnostic: Variant = result.get("snapshot_diagnostic")
	if diagnostic is Dictionary:
		_episode["snapshot_diagnostic"] = diagnostic.duplicate(true)
	var attempts: Variant = result.get("proof_stage_attempts")
	if attempts is Dictionary:
		_episode["proof_stage_attempts"] = attempts.duplicate(true)


func _snapshot_diagnostic_sentence() -> String:
	var diagnostic: Variant = _episode.get("snapshot_diagnostic", {})
	if not (diagnostic is Dictionary) or diagnostic.is_empty():
		return ""
	var stage := str(diagnostic.get("stage", ""))
	if stage not in IDENTITY_CAPTURE_STAGES:
		stage = "unknown"
	var category := str(diagnostic.get("category", ""))
	if category not in PortResolver.SNAPSHOT_FAILURE_CATEGORIES:
		category = "unknown"
	var identity := str(diagnostic.get("creation_identity", "")).strip_edges()
	if identity.is_empty():
		identity = "unavailable"
	identity = identity.get_slice("|", 0).replace("\n", " ").replace("\r", " ").substr(0, 128)
	## The collector's own refusal, when one was recorded: the fixed category
	## alone cannot tell a shell that exited from one that printed nothing.
	var detail := str(diagnostic.get("detail", ""))
	if not detail.is_empty():
		if detail not in PortResolver.SNAPSHOT_DIAGNOSTIC_CATEGORIES:
			detail = "unknown"
		category += " detail=%s" % detail
		var depth := int(diagnostic.get("depth", -1))
		if depth >= 0:
			category += " depth=%d" % clampi(depth, 0, 16)
	return (
		" Identity capture: stage=%s category=%s pid=%d creation_identity=%s attempt=%d elapsed_ms=%d."
	) % [
		stage,
		category,
		int(diagnostic.get("pid", -1)),
		identity,
		clampi(int(diagnostic.get("attempt", 1)), 1, 100000),
		clampi(int(diagnostic.get("elapsed_ms", 0)), 0, 600000),
	]


func _capture_identity(
	stage: String, pid: int, stage_attempts: Dictionary
) -> Dictionary:
	var attempt := int(stage_attempts.get(stage, 0)) + 1
	stage_attempts[stage] = attempt
	var diagnostics: Array = []
	var began := Time.get_ticks_msec()
	var snapshot: Variant = _capture_process_snapshot(pid, diagnostics)
	return {
		"snapshot": snapshot,
		"diagnostic": _snapshot_evidence(
			stage, pid, snapshot, diagnostics, attempt, Time.get_ticks_msec() - began
		),
	}


func _record_snapshot_capture(
	stage: String, pid: int, snapshot: Variant, stage_attempts: Dictionary, elapsed_ms: int = 0
) -> Dictionary:
	var attempt := int(stage_attempts.get(stage, 0)) + 1
	stage_attempts[stage] = attempt
	return {
		"snapshot": snapshot,
		"diagnostic": _snapshot_evidence(stage, pid, snapshot, [], attempt, elapsed_ms),
	}


static func _capture_elapsed_ms(capture: Dictionary) -> int:
	var diagnostic: Variant = capture.get("diagnostic", {})
	return int(diagnostic.get("elapsed_ms", 0)) if diagnostic is Dictionary else 0


static func _retarget_snapshot_capture(
	capture: Dictionary, stage: String, pid: int
) -> Dictionary:
	var snapshot: Variant = capture.get("snapshot")
	var old_diagnostic: Variant = capture.get("diagnostic", {})
	var attempt := int(old_diagnostic.get("attempt", 1)) if old_diagnostic is Dictionary else 1
	var elapsed_ms := int(old_diagnostic.get("elapsed_ms", 0)) if old_diagnostic is Dictionary else 0
	return {
		"snapshot": snapshot,
		"diagnostic": _snapshot_evidence(stage, pid, snapshot, [], attempt, elapsed_ms),
	}


static func _snapshot_evidence(
	stage: String,
	pid: int,
	snapshot: Variant,
	diagnostics: Array,
	attempt: int,
	elapsed_ms: int,
	category_override := "",
) -> Dictionary:
	var detail := ""
	var depth := -1
	if not diagnostics.is_empty():
		var last: Variant = diagnostics[diagnostics.size() - 1]
		if last is Dictionary:
			detail = str(last.get("category", ""))
			depth = int(last.get("depth", -1))
	var category := str(category_override)
	if category.is_empty() and not detail.is_empty():
		category = PortResolver.snapshot_failure_category(detail, depth)
	elif category.is_empty() and PortResolver.capture_failed(snapshot):
		category = "process_query"
	var creation_identity := PortResolver.process_creation_identity(pid, snapshot)
	return {
		"stage": stage if stage in IDENTITY_CAPTURE_STAGES else "unknown",
		"category": (
			category
			if category.is_empty() or category in PortResolver.SNAPSHOT_FAILURE_CATEGORIES
			else "unknown"
		),
		"detail": (
			detail
			if detail.is_empty() or detail in PortResolver.SNAPSHOT_DIAGNOSTIC_CATEGORIES
			else "unknown"
		),
		"depth": clampi(depth, -1, 16),
		"pid": pid,
		"creation_identity": "unavailable" if creation_identity.is_empty() else creation_identity,
		"attempt": clampi(attempt, 1, 100000),
		"elapsed_ms": clampi(elapsed_ms, 0, 600000),
	}


func _proof_pending(
	reason: String, stage_attempts: Dictionary, diagnostic: Dictionary = {}
) -> Dictionary:
	var result := {
		"pending": true,
		"reason": reason,
		"proof_stage_attempts": stage_attempts.duplicate(true),
	}
	if not diagnostic.is_empty():
		result["snapshot_diagnostic"] = diagnostic.duplicate(true)
	return result


func _capture_failure(
	stage_attempts: Dictionary, capture: Dictionary, category_override := ""
) -> Dictionary:
	var diagnostic: Dictionary = capture.get("diagnostic", {}).duplicate(true)
	if not category_override.is_empty():
		diagnostic["category"] = category_override
	return _proof_pending("identity_unavailable", stage_attempts, diagnostic)


func _identity_mismatch(
	reason: String, stage_attempts: Dictionary, capture: Dictionary
) -> Dictionary:
	var diagnostic: Dictionary = capture.get("diagnostic", {}).duplicate(true)
	diagnostic["category"] = "identity_mismatch"
	return _proof_pending(reason, stage_attempts, diagnostic)


func _effect_prove(payload: Dictionary) -> Dictionary:
	var launch_grant = payload.get("grant")
	var launch_pid := int(launch_grant.process_id()) if launch_grant != null else -1
	var stage_attempts: Variant = payload.get("proof_stage_attempts", {})
	if not (stage_attempts is Dictionary):
		stage_attempts = {}
	else:
		stage_attempts = stage_attempts.duplicate(true)
	for stage in IDENTITY_CAPTURE_STAGES:
		stage_attempts[stage] = maxi(0, int(stage_attempts.get(stage, 0)))
	## The pid file is an untrusted hint. Reuse its ancestor snapshot only
	## when it includes the launcher; the original PID read and all final
	## capability, listener, identity, and lineage checks still follow.
	var hinted_pid := -1
	var first_snapshot: Variant = null
	var launch_snapshot: Variant = null
	var launch_capture: Dictionary = {}
	var first_capture: Dictionary = {}
	if OS.get_name() == "Windows" and launch_pid > 1:
		hinted_pid = PortResolver.read_pid_file(str(payload.get("pid_file", "")))
		if hinted_pid > 1:
			first_capture = _capture_identity("launch", hinted_pid, stage_attempts)
			first_snapshot = first_capture.get("snapshot")
			if PortResolver.process_descends_from(hinted_pid, launch_pid, first_snapshot):
				launch_capture = _retarget_snapshot_capture(first_capture, "launch", launch_pid)
				launch_snapshot = first_snapshot
	if launch_snapshot == null:
		launch_capture = _capture_identity("launch", launch_pid, stage_attempts)
		launch_snapshot = launch_capture.get("snapshot")
		first_snapshot = null
	if PortResolver.capture_failed(launch_snapshot):
		return _capture_failure(stage_attempts, launch_capture)
	var launch_alive := PortResolver.pid_alive(launch_pid, launch_snapshot)
	var launch_fingerprint := (
		PortResolver.process_fingerprint(launch_pid, launch_snapshot)
		if launch_alive
		else ""
	)
	var launch_disposition := _owned_process_disposition(
		launch_grant,
		launch_alive,
		launch_fingerprint,
	)
	if launch_disposition != "owned":
		## A launcher that ran for a while (uv downloading) and then died
		## never wrote a startup report either; say why it failed (#1165).
		var gone_message := (
			"The launched server process exited or changed identity before publishing capabilities."
			+ startup_report_summary(str(payload.get("startup_report", "")))
			+ launcher_failure_suffix(
				payload.get("server_command", []),
				str(payload.get("startup_report", "")),
				launch_pid,
				source_environment(payload),
			)
		)
		if launch_disposition == "gone":
			return {
				"ok": false,
				"reason": "launch_gone",
				"message": gone_message,
				"proof_stage_attempts": stage_attempts.duplicate(true),
			}
		var mismatch := _identity_mismatch("launch_%s" % launch_disposition, stage_attempts, launch_capture)
		mismatch.erase("pending")
		mismatch["ok"] = false
		mismatch["message"] = gone_message
		return mismatch
	var port := int(payload.http_port)
	var capability := _read_capability(port)
	if capability.is_empty() or str(capability.get("instance_nonce", "")) == str(payload.get("baseline_instance_id", "")):
		return _proof_pending("capability_record", stage_attempts)
	if (
		str(capability.get("http", "")) != str(payload.get("http_capability", ""))
		or str(capability.get("websocket", "")) != str(payload.get("ws_capability", ""))
	):
		return _proof_pending("capability_pair", stage_attempts)
	var listeners := PortResolver.windows_listener_snapshot() if OS.get_name() == "Windows" else {}
	var live := _probe_with_capability(port, capability, int(payload.timeout_ms), listeners)
	if not _authenticated_status_matches_record(live, capability):
		return _proof_pending("authenticated_status", stage_attempts)
	var version := str(live.get("version", ""))
	var ws_port := int(live.get("ws_port", 0))
	if not _server_status_compatibility(
		version, str(payload.expected_version), ws_port, int(payload.expected_ws_port)
	).get("compatible", false):
		return {
			"ok": false,
			"reason": "incompatible",
			"message": "The launched server does not match this plugin.",
			"proof_stage_attempts": stage_attempts.duplicate(true),
		}
	var pid := PortResolver.read_pid_file(str(payload.get("pid_file", "")))
	if pid <= 1:
		return _proof_pending("pid_file", stage_attempts)
	if not PortResolver.find_all_pids_on_port(port, Callable(), listeners).has(pid):
		return _proof_pending("listener_pid", stage_attempts)
	if first_snapshot == null or pid != hinted_pid:
		if pid == launch_pid:
			first_snapshot = launch_snapshot
			first_capture = _record_snapshot_capture(
				"first_server", pid, first_snapshot, stage_attempts,
				_capture_elapsed_ms(launch_capture)
			)
		else:
			first_capture = _capture_identity("first_server", pid, stage_attempts)
			first_snapshot = first_capture.get("snapshot")
	else:
		first_capture = _record_snapshot_capture(
			"first_server", pid, first_snapshot, stage_attempts,
			_capture_elapsed_ms(first_capture)
		)
	if PortResolver.capture_failed(first_snapshot):
		return _capture_failure(stage_attempts, first_capture)
	if not PortResolver.pid_cmdline_is_godot_ai(pid, first_snapshot):
		return _identity_mismatch("process_brand", stage_attempts, first_capture)
	if not PortResolver.process_descends_from(pid, launch_pid, first_snapshot):
		return _identity_mismatch("launch_lineage", stage_attempts, first_capture)
	var fingerprint := PortResolver.process_fingerprint(pid, first_snapshot)
	if fingerprint.is_empty():
		return _identity_mismatch("process_fingerprint", stage_attempts, first_capture)
	## Close every capture window before minting process authority. The same
	## launch-lineage PID must still own the listener, the private capability
	## record must still name the authenticated instance, and the process
	## fingerprint must remain unchanged after the final probe.
	var final_capability := _read_capability(port)
	var final_live := _probe_with_capability(port, final_capability, int(payload.timeout_ms), listeners)
	var final_capture := _capture_identity("final_server", pid, stage_attempts)
	var final_snapshot: Variant = final_capture.get("snapshot")
	if PortResolver.capture_failed(final_snapshot):
		return _capture_failure(stage_attempts, final_capture)
	var final_fingerprint := PortResolver.process_fingerprint(pid, final_snapshot)
	var final_listeners := PortResolver.windows_listener_snapshot() if OS.get_name() == "Windows" else {}
	if (
		PortResolver.read_pid_file(str(payload.get("pid_file", ""))) != pid
		or not PortResolver.find_all_pids_on_port(port, Callable(), final_listeners).has(pid)
		or not PortResolver.process_descends_from(pid, launch_pid, final_snapshot)
		or not PortResolver.pid_cmdline_is_godot_ai(pid, final_snapshot)
		or final_fingerprint != fingerprint
	):
		return _identity_mismatch("final_capture_window", stage_attempts, final_capture)
	if (
		final_capability != capability
		or not _authenticated_status_matches_record(final_live, final_capability)
		or str(final_live.get("instance_id", "")) != str(live.get("instance_id", ""))
	):
		return _proof_pending("final_capture_window", stage_attempts)
	var final_version := str(final_live.get("version", ""))
	var final_ws_port := int(final_live.get("ws_port", 0))
	if not _server_status_compatibility(
		final_version,
		str(payload.expected_version),
		final_ws_port,
		int(payload.expected_ws_port),
	).get("compatible", false):
		return {
			"ok": false,
			"reason": "incompatible",
			"message": "The launched server changed compatibility before authority was granted.",
			"proof_stage_attempts": stage_attempts.duplicate(true),
		}
	return {
		"ok": true,
		"pid": pid,
		"fingerprint": fingerprint,
		"version": final_version,
		"transport": _transport_from(port, final_ws_port, final_live, final_capability),
		"proof_stage_attempts": stage_attempts.duplicate(true),
	}


func _effect_replace(payload: Dictionary) -> Dictionary:
	var target: Dictionary = payload.get("target", {})
	var port := int(target.get("port", 0))
	var capability := _read_capability(port)
	var live := _probe_with_capability(port, capability, int(payload.timeout_ms))
	if not _replacement_target_matches(target, live, capability):
		return {"ok": false, "reason": "replacement_target_changed", "message": "The authorized server changed before replacement."}
	var candidates: Array[int] = []
	for pid in PortResolver.find_all_pids_on_port(port):
		if PortResolver.pid_cmdline_is_godot_ai(pid):
			candidates.append(pid)
	if candidates.size() != 1:
		return {"ok": false, "reason": "replacement_unproven", "message": "The authorized server process could not be proven."}
	var pid := candidates[0]
	var fingerprint := PortResolver.process_fingerprint(pid)
	if fingerprint.is_empty():
		return {"ok": false, "reason": "replacement_unproven", "message": "The authorized server process could not be fingerprinted."}
	# Reprobe, then bind the kill to the captured PID + start fingerprint.
	live = _probe_with_capability(port, capability, int(payload.timeout_ms))
	if (
		not _replacement_target_matches(target, live, capability)
		or not PortResolver.find_all_pids_on_port(port).has(pid)
		or PortResolver.process_fingerprint(pid) != fingerprint
	):
		return {"ok": false, "reason": "replacement_target_changed", "message": "The authorized server changed before replacement."}
	var only_if_unshared := bool(payload.get("only_if_unshared", false))
	if only_if_unshared and _may_serve_another_editor(port, capability, int(payload.timeout_ms)):
		return _shared_target_result(target)
	## Launch our server before the kill so the port passes straight from
	## the target to it (the server waits for the port); a bridge polling
	## for a free port to spawn its own backend never sees one. The launch
	## baseline is the record the target published, which the proof must
	## see replaced.
	var launch_plan: Dictionary = payload.get("launch", {})
	var launch := {}
	if not launch_plan.is_empty():
		launch_plan = launch_plan.duplicate(true)
		launch_plan["baseline_instance_id"] = str(capability.get("instance_nonce", ""))
		launch = _effect_launch(launch_plan)
		if not bool(launch.get("ok", false)):
			return {
				"ok": false,
				"reason": str(launch.get("reason", "launch_failed")),
				"message": str(launch.get("message", "Server launch failed.")),
			}
		## Kill only once the launched server is at its bind loop; a launch
		## that spends seconds getting there (uvx installing the new version)
		## would otherwise leave the port free for a bridge to spawn into.
		var ready := _wait_for_launch_port_wait(
			str(launch_plan.get("startup_report", "")),
			str(launch.get("launch_id", "")),
			int(launch.pid),
			str(launch.fingerprint),
		)
		if not bool(ready.get("ok", false)):
			PortResolver.kill_exact_processes(
				[{"pid": int(launch.pid), "fingerprint": str(launch.fingerprint)}], true
			)
			return {"ok": false, "reason": str(ready.reason), "message": str(ready.message)}
		if (
			not PortResolver.find_all_pids_on_port(port).has(pid)
			or PortResolver.process_fingerprint(pid) != fingerprint
		):
			PortResolver.kill_exact_processes(
				[{"pid": int(launch.pid), "fingerprint": str(launch.fingerprint)}], true
			)
			return {"ok": false, "reason": "replacement_target_changed", "message": "The authorized server changed before replacement."}
		## The launch can take minutes (uvx downloading the new version), and
		## another editor may have connected meanwhile.
		if only_if_unshared:
			live = _probe_with_capability(port, capability, int(payload.timeout_ms))
			var same := _replacement_target_matches(target, live, capability)
			if not same or _may_serve_another_editor(port, capability, int(payload.timeout_ms)):
				PortResolver.kill_exact_processes(
					[{"pid": int(launch.pid), "fingerprint": str(launch.fingerprint)}], true
				)
				if same:
					return _shared_target_result(target)
				return {"ok": false, "reason": "replacement_target_changed", "message": "The authorized server changed before replacement."}
	var killed := PortResolver.kill_exact_processes(
		[{"pid": pid, "fingerprint": fingerprint}],
		true,
	)
	if not killed.has(pid):
		if not launch.is_empty():
			PortResolver.kill_exact_processes(
				[{"pid": int(launch.pid), "fingerprint": str(launch.fingerprint)}], true
			)
		return {"ok": false, "reason": "replacement_failed"}
	if launch.is_empty():
		var occupancy := PortResolver.wait_for_port_free(port, 5.0)
		return {"ok": occupancy == PortResolver.PortOccupancy.FREE, "reason": ""}
	return {"ok": true, "reason": "", "launch": launch}


## Whether an editor other than this one may be connected to the server just
## proven on `port`. True unless the server itself says otherwise: a server
## that does not answer is treated as shared.
static func _may_serve_another_editor(port: int, capability: Dictionary, timeout_ms: int) -> bool:
	var editors := ServerEditorQuery.connected_editor_pids(port, str(capability.get("http", "")), timeout_ms)
	if not bool(editors.get("ok", false)):
		return true
	return editors.pids.any(func(pid: int) -> bool: return pid != OS.get_process_id())


## The same block the probe reported, so the dock offers the same choices.
## `shared` stops the post-update rule from trying again on this block.
static func _shared_target_result(target: Dictionary) -> Dictionary:
	var kept := target.duplicate(true)
	kept["shared"] = true
	return {
		"ok": false,
		"reason": "incompatible",
		"message": "Port %d is in use by godot-ai v%s." % [int(target.get("port", 0)), str(target.get("version", ""))],
		"target": kept,
	}


## Poll the launched server's startup report until it says the port wait is
## running, the process is gone, or the budget is spent. No report path
## (a plan without one) keeps the old ordering: kill straight away.
func _wait_for_launch_port_wait(
	startup_report: String, launch_id: String, pid: int, fingerprint: String
) -> Dictionary:
	if startup_report.is_empty():
		return {"ok": true}
	var deadline := Time.get_ticks_msec() + REPLACEMENT_LAUNCH_READY_TIMEOUT_MS
	while true:
		var reached := launch_reached_port_wait(startup_report, launch_id)
		## The phase counts only from a process still there to hold the
		## port: one that exited after writing it must not cost the occupant.
		if PortResolver.process_fingerprint(pid) != fingerprint:
			return {
				"ok": false,
				"reason": "replacement_launch_exited",
				"message": (
					"The replacement server exited before it could wait for the port."
					+ startup_report_summary(startup_report)
				),
			}
		if reached:
			return {"ok": true}
		if Time.get_ticks_msec() >= deadline:
			return {
				"ok": false,
				"reason": "replacement_launch_stalled",
				"message": "The replacement server did not reach its port wait within %d s." % int(REPLACEMENT_LAUNCH_READY_TIMEOUT_MS / 1000),
			}
		OS.delay_msec(100)
	return {"ok": true}


## Whether the startup report records the server of `launch_id` at its port
## wait (the phase it writes before its first bind attempt when the plugin
## asked it to wait for the port). A failure written later replaces the
## phase; a report naming another launch, or none, is never this launch's.
static func launch_reached_port_wait(startup_report: String, launch_id: String) -> bool:
	if startup_report.is_empty() or launch_id.is_empty() or not FileAccess.file_exists(startup_report):
		return false
	var file := FileAccess.open(startup_report, FileAccess.READ)
	if file == null:
		return false
	var raw := file.get_as_text().strip_edges()
	file.close()
	if raw.is_empty() or raw.length() > 8192:
		return false
	var parsed: Variant = JSON.parse_string(raw)
	if not (parsed is Dictionary):
		return false
	return (
		str(parsed.get("phase", "")) == STARTUP_PHASE_WAITING_FOR_PORT
		and str(parsed.get("launch_id", "")) == launch_id
	)


func _effect_stop(payload: Dictionary) -> Dictionary:
	var grant = payload.get("grant")
	if grant == null:
		return {"ok": true}
	var pid := int(grant.process_id())
	var port := int(payload.get("http_port", 0))
	var alive := PortResolver.pid_alive(pid)
	var fingerprint := PortResolver.process_fingerprint(pid) if alive else ""
	var disposition := _owned_process_disposition(grant, alive, fingerprint)
	if disposition == "unproven":
		return {"ok": false, "reason": "process_authority_mismatch", "message": "Managed process identity no longer matches its stop grant."}
	var grants: Array[Dictionary] = []
	var server_grant := _launched_server_kill_grant(payload, pid)
	if not server_grant.is_empty():
		grants.append(server_grant)
	if disposition == "owned":
		grants.append({"pid": pid, "fingerprint": fingerprint})
	PortResolver.kill_exact_processes(grants, true)
	var occupancy := PortResolver.PortOccupancy.FREE
	if port > 0 and not grants.is_empty():
		occupancy = PortResolver.wait_for_port_free(port, 3.0)
	var targets_gone := true
	for exact in grants:
		if PortResolver.process_fingerprint(int(exact.pid)) == str(exact.fingerprint):
			targets_gone = false
	var port_free := port <= 0 or (occupancy != PortResolver.PortOccupancy.UNKNOWN and not PortResolver.is_port_in_use(port))
	## Killing something of ours must also free its listener. When there was
	## nothing of ours left to kill, whoever holds the port now is not ours to
	## prove stopped; the next start's probe deals with that occupant.
	var stopped := targets_gone and (grants.is_empty() or port_free)
	return {
		"ok": stopped,
		"already_gone": grants.is_empty() and port_free,
		"reason": "" if stopped else "process_stop_failed",
		"message": "" if stopped else "A launched server process or listener could not be proven stopped.",
	}


func _launched_server_kill_grant(payload: Dictionary, launch_pid: int) -> Dictionary:
	var launch: Dictionary = payload.get("launch", {})
	if launch.is_empty():
		return {}
	var server_pid := PortResolver.read_pid_file(str(payload.get("pid_file", "")))
	var port := int(payload.get("http_port", 0))
	if (
		server_pid <= 1
		or server_pid == launch_pid
		or not PortResolver.process_descends_from(server_pid, launch_pid)
		or not PortResolver.find_all_pids_on_port(port).has(server_pid)
	):
		return {}
	var capability := _read_capability(port)
	if (
		str(capability.get("http", "")) != str(launch.get("http_capability", ""))
		or str(capability.get("websocket", "")) != str(launch.get("ws_capability", ""))
	):
		return {}
	var live := _probe_with_capability(
		port, capability, int(payload.get("timeout_ms", DEFAULT_PROBE_TIMEOUT_MS))
	)
	if not _authenticated_status_matches_record(live, capability):
		return {}
	var exact := PortResolver.capture_process_kill_grant(server_pid, true)
	if exact.is_empty():
		return {}
	if (
		PortResolver.read_pid_file(str(payload.get("pid_file", ""))) != server_pid
		or not PortResolver.process_descends_from(server_pid, launch_pid)
		or not PortResolver.find_all_pids_on_port(port).has(server_pid)
		or PortResolver.process_fingerprint(server_pid) != str(exact.fingerprint)
	):
		return {}
	return exact


static func _owned_process_disposition(grant, alive: bool, fingerprint: String) -> String:
	if grant == null:
		return "gone"
	if not alive:
		return "gone"
	var pid := int(grant.process_id())
	if fingerprint.is_empty():
		return "unproven"
	if not grant.matches(pid, fingerprint):
		return "replaced"
	return "owned"


func _prove_payload() -> Dictionary:
	var launch: Dictionary = _episode.get("launch", {})
	return {
		"http_port": int(_plan.http_port),
		"expected_ws_port": int(_plan.ws_port),
		"expected_version": str(_plan.expected_version),
		"timeout_ms": int(_plan.probe_timeout_ms),
		"pid_file": str(_plan.get("pid_file", "")),
		"startup_report": str(_plan.get("startup_report", "")),
		"server_command": _plan.get("server_command", []),
		"worktree_src": str(_plan.get("worktree_src", "")),
		"ambient_pythonpath": str(_plan.get("ambient_pythonpath", "")),
		"http_capability": str(launch.get("http_capability", "")),
		"ws_capability": str(launch.get("ws_capability", "")),
		"baseline_instance_id": str(launch.get("baseline_instance_id", "")),
		"grant": _process_grant,
		"proof_stage_attempts": _episode.get(
			"proof_stage_attempts", {"launch": 0, "first_server": 0, "final_server": 0}
		),
	}


func _stop_payload(launch: Dictionary) -> Dictionary:
	return {
		"grant": _process_grant,
		"http_port": int(_plan.get("http_port", 0)),
		"pid_file": str(_plan.get("pid_file", "")),
		"timeout_ms": int(_plan.get("probe_timeout_ms", DEFAULT_PROBE_TIMEOUT_MS)),
		"launch": launch.duplicate(true),
	}


func _probe_current_transport() -> Dictionary:
	if _transport == null:
		return {}
	return _probe_with_capability(
		_transport.http_port(),
		{"http": _transport.http_capability()},
		int(_plan.get("probe_timeout_ms", DEFAULT_PROBE_TIMEOUT_MS)),
	)


func _read_capability(port: int) -> Dictionary:
	return TransportCapability.read_for_http_port(
		port, str(_plan.get("capability_path", ""))
	)


## A matching status can justify leaving a peer alone. It grants no
## authority to replace a process, even when the peer reports plugin ownership.
## A server that lists no other editor is no peer: it is the one this editor
## (or an earlier run of it) left running for an attached AI client.
static func probe_update_peer(port: int, ws_port: int, path: String, version: String) -> Dictionary:
	var record := TransportCapability.read_for_http_port(port, path)
	var live := _probe_with_capability(port, record, 500)
	if not is_update_peer(live, record, ws_port, version):
		return {}
	return live if _may_serve_another_editor(port, record, DEFAULT_PROBE_TIMEOUT_MS) else {}


static func is_update_peer(live: Dictionary, record: Dictionary, ws_port: int, version: String) -> bool:
	return (
		_authenticated_status_matches_record(live, record)
		and live.get("version") == version
		and live.get("owner_type") == "plugin"
		and live.get("ws_port") == ws_port
	)


static func probe_live_server_status(
	port: int, timeout_ms := DEFAULT_PROBE_TIMEOUT_MS, captured_path := ""
) -> Dictionary:
	var capability := TransportCapability.read_for_http_port(port, captured_path)
	return _probe_with_capability(port, capability, timeout_ms)


## `own_listener` replaces the operating-system ownership check in tests.
static func _probe_with_capability(
	port: int, capability: Dictionary, timeout_ms: int, listeners: Dictionary = {},
	own_listener: Callable = Callable(),
) -> Dictionary:
	var result := _empty_status_result()
	var http_capability := str(capability.get("http", ""))
	if http_capability.is_empty():
		result.error = "missing_capability"
		return result
	## Windows can otherwise spend the whole connect deadline on an unbound
	## loopback port. This is only an unreachable probe; callers still check
	## occupancy and prove any later listener before using it.
	if (
		OS.get_name() == "Windows" and PortResolver.can_bind_local_port(port)
		and PortResolver.windows_port_occupancy(port, listeners) == PortResolver.PortOccupancy.FREE
	):
		result.error = "port_unbound"
		return result
	var began := Time.get_ticks_msec()
	result = _status_exchange(port, http_capability, timeout_ms, false)
	var exchange_ms := Time.get_ticks_msec() - began
	if not bool(result.get("pre_proof_server", false)):
		return result
	## A server from before the status proof (4.4.2 or earlier) can only be
	## verified with the bearer. It is sent only once the operating system
	## shows the port's listener as the current user's own process, which
	## could read the capability record anyway. An update relies on this:
	## the server an attached AI client keeps alive across it is that old
	## version, and it must be authenticated to be replaced. The check and
	## the request are not atomic; a bearer sent after the listener changed
	## belongs to the instance that just left the port. Both exchanges share
	## one `timeout_ms`, so a slow listener cannot stretch the probe; the
	## ownership lookup is the editor's own work and is not counted.
	var own: bool = (
		bool(own_listener.call(port)) if own_listener.is_valid()
		else PortResolver.port_listeners_are_own(port)
	)
	var remaining_ms := timeout_ms - exchange_ms
	if not own or remaining_ms <= 0:
		return result
	var legacy := _status_exchange(port, http_capability, remaining_ms, true)
	legacy["legacy_bearer"] = true
	## A refused or failed bearer still came from an older server; keep that
	## for the block's explanation.
	if not bool(legacy.get("reachable", false)):
		legacy["pre_proof_server"] = true
	return legacy


static func _empty_status_result() -> Dictionary:
	return {"reachable": false, "name": "", "version": "", "ws_port": 0, "instance_id": "", "status_code": 0, "error": ""}


## One status request. With `legacy_bearer` false it carries the keyed proof
## and believes only a proven reply. With it true it carries the bearer, as
## 4.4.2 and earlier expect; `_probe_with_capability` alone decides that.
static func _status_exchange(
	port: int, http_capability: String, timeout_ms: int, legacy_bearer: bool
) -> Dictionary:
	var result := _empty_status_result()
	var client := HTTPClient.new()
	var error := client.connect_to_host("127.0.0.1", port)
	if error != OK:
		result.error = "connect_%d" % error
		return result
	var deadline := Time.get_ticks_msec() + maxi(1, timeout_ms)
	while client.get_status() in [HTTPClient.STATUS_RESOLVING, HTTPClient.STATUS_CONNECTING]:
		client.poll()
		if Time.get_ticks_msec() >= deadline:
			result.error = "connect_timeout"
			return result
		OS.delay_msec(10)
	if client.get_status() != HTTPClient.STATUS_CONNECTED:
		result.error = "connect_status_%d" % client.get_status()
		return result
	## The listener is not yet known to be a godot-ai server, so the request
	## carries a keyed proof over a fresh challenge instead of the bearer
	## (#1339), and only a reply carrying the server's proof over the same
	## challenge and body is believed. `legacy_bearer` is the one exception.
	var challenge := Crypto.new().generate_random_bytes(16).hex_encode()
	var request_proof := status_request_proof(http_capability, challenge)
	if request_proof.is_empty():
		result.error = "proof_unavailable"
		return result
	var headers := [
		"Accept: application/json",
		"Authorization: %s %s" % [STATUS_PROOF_SCHEME, request_proof],
		"%s: %s" % [STATUS_CHALLENGE_HEADER, challenge],
	]
	if legacy_bearer:
		headers = ["Accept: application/json", "Authorization: Bearer %s" % http_capability]
	error = client.request(HTTPClient.METHOD_GET, STATUS_PATH, headers)
	if error != OK:
		result.error = "request_%d" % error
		return result
	var body := PackedByteArray()
	var response_code := 0
	var response_headers := {}
	while true:
		var status := client.get_status()
		if status == HTTPClient.STATUS_REQUESTING:
			client.poll()
		elif status == HTTPClient.STATUS_BODY:
			if response_code == 0:
				response_code = client.get_response_code()
				response_headers = client.get_response_headers_as_dictionary()
			client.poll()
			var chunk := client.read_response_body_chunk()
			if body.size() + chunk.size() > MAX_STATUS_BODY_BYTES:
				result.error = "response_too_large"
				return result
			body.append_array(chunk)
		elif status == HTTPClient.STATUS_CONNECTED:
			break
		elif response_code != 0 and response_code != 200:
			## A refusal that closes the connection still names its code.
			break
		else:
			result.error = "response_status_%d" % status
			return result
		if Time.get_ticks_msec() >= deadline:
			result.error = "response_timeout"
			return result
		OS.delay_msec(10)
	if response_code == 0:
		response_code = client.get_response_code()
		response_headers = client.get_response_headers_as_dictionary()
	result.status_code = response_code
	if response_code != 200:
		result.error = "http_%d" % response_code
		if not legacy_bearer and is_pre_proof_refusal(response_code, response_headers, body):
			result["pre_proof_server"] = true
		return result
	if not legacy_bearer and not status_response_proves(http_capability, challenge, body, response_headers):
		result.error = "unproven_listener"
		return result
	var parsed: Variant = JSON.parse_string(body.get_string_from_utf8())
	if not (parsed is Dictionary):
		result.error = "invalid_json"
		return result
	result.merge(project_status_payload(parsed), true)
	return result


## HMAC-SHA256 over `message`, keyed by the HTTP capability; "" when the
## digest cannot be computed, which callers treat as no proof.
static func _status_hmac(capability: String, message: PackedByteArray) -> String:
	if capability.is_empty():
		return ""
	var context := HMACContext.new()
	if context.start(HashingContext.HASH_SHA256, capability.to_ascii_buffer()) != OK:
		return ""
	if context.update(message) != OK:
		return ""
	return context.finish().hex_encode()


static func status_request_proof(capability: String, challenge: String) -> String:
	return _status_hmac(capability, (STATUS_REQUEST_DOMAIN + challenge).to_ascii_buffer())


static func status_response_proof(capability: String, challenge: String, body: PackedByteArray) -> String:
	var hashing := HashingContext.new()
	if hashing.start(HashingContext.HASH_SHA256) != OK:
		return ""
	if not body.is_empty() and hashing.update(body) != OK:
		return ""
	var message := "%s%s\n%s" % [STATUS_RESPONSE_DOMAIN, challenge, hashing.finish().hex_encode()]
	return _status_hmac(capability, message.to_ascii_buffer())


## Whether the reply's proof header binds exactly this body to our challenge
## and the record's capability. Compared without an early exit.
static func status_response_proves(
	capability: String, challenge: String, body: PackedByteArray, headers: Dictionary
) -> bool:
	var supplied := _header_value(headers, STATUS_PROOF_HEADER)
	var expected := status_response_proof(capability, challenge, body)
	if expected.is_empty() or supplied.length() != expected.length():
		return false
	var difference := 0
	for index in range(expected.length()):
		difference |= supplied.unicode_at(index) ^ expected.unicode_at(index)
	return difference == 0


## Untrusted, wording only: a 401 with the server's own refusal code and no
## proof-support header looks like a godot-ai server from before the status
## proof. The reading is untrusted: it only makes `_probe_with_capability`
## ask the operating system who holds the port, and selects the block's
## explanation when that listener is not the current user's own process.
static func is_pre_proof_refusal(code: int, headers: Dictionary, body: PackedByteArray) -> bool:
	if code != 401 or not _header_value(headers, STATUS_PROOF_SUPPORT_HEADER).is_empty():
		return false
	## The body is whatever an unknown listener sent, often empty. A JSON
	## instance parses it without logging an editor error per probe.
	var json := JSON.new()
	if body.is_empty() or json.parse(body.get_string_from_utf8()) != OK:
		return false
	var parsed: Variant = json.data
	if not (parsed is Dictionary):
		return false
	var refusal: Variant = parsed.get("error")
	return refusal is Dictionary and str(refusal.get("code", "")) == "TRANSPORT_AUTH_REQUIRED"


static func _header_value(headers: Dictionary, name: String) -> String:
	for key in headers:
		if str(key).to_lower() == name:
			return str(headers[key]).strip_edges()
	return ""


static func project_status_payload(parsed: Dictionary) -> Dictionary:
	var projected := {
		"reachable": true,
		"name": str(parsed.get("name", "")),
		"version": str(parsed.get("server_version", parsed.get("version", ""))),
		"ws_port": int(parsed.get("ws_port", 0)),
		"instance_id": str(parsed.get("instance_id", "")),
		"package_path": str(parsed.get("package_path", "")),
		## Self-reported launcher ("plugin", "attach", "external"). Advisory
		## only: it may narrow what the plugin does on its own, never widen it.
		"owner_type": str(parsed.get("owner_type", "")),
	}
	var project: Variant = parsed.get("editor_project")
	if project is String and project.length() <= 80 and project.is_valid_filename():
		projected.editor_project = project
	var excluded: Variant = parsed.get("exclude_domains")
	if excluded is Array:
		var names := PackedStringArray()
		for domain in excluded:
			names.append(str(domain))
		names.sort()
		projected.excluded_domains = ",".join(names)
	var leases: Variant = parsed.get("active_lease_count")
	if leases is int or leases is float:
		var numeric := float(leases)
		if is_finite(numeric) and numeric == floor(numeric):
			projected.active_lease_count = maxi(0, int(numeric))
	var telemetry: Variant = parsed.get("telemetry_enabled")
	if telemetry is bool:
		projected.telemetry_enabled = telemetry
	return projected


static func _authenticated_status_matches_record(live: Dictionary, capability: Dictionary) -> bool:
	return (
		bool(live.get("reachable", false))
		and str(live.get("name", "")) == "godot-ai"
		and not str(capability.get("instance_nonce", "")).is_empty()
		and str(live.get("instance_id", "")) == str(capability.get("instance_nonce", ""))
	)


static func _replacement_target_matches(
	target: Dictionary, live: Dictionary, capability: Dictionary
) -> bool:
	return (
		_authenticated_status_matches_record(live, capability)
		and str(live.get("instance_id", "")) == str(target.get("instance_id", ""))
		and str(live.get("version", "")) == str(target.get("version", ""))
	)


static func _transport_from(port: int, ws_port: int, live: Dictionary, capability: Dictionary):
	return Authority.TransportAuthority.new(
		port,
		ws_port,
		str(live.get("instance_id", "")),
		str(capability.get("http", "")),
		str(capability.get("websocket", "")),
	)


static func _blocked_probe_result(
	reason: String, port: int, live: Dictionary, allow_replacement := false, detail := ""
) -> Dictionary:
	var instance_id := str(live.get("instance_id", ""))
	var version := str(live.get("version", ""))
	var replaceable := (
		allow_replacement
		and str(live.get("name", "")) == "godot-ai"
		and not instance_id.is_empty()
		and not version.is_empty()
	)
	var message := "Port %d is occupied by another process." % port
	if not detail.is_empty():
		message = "Port %d is occupied by another process (%s)." % [port, detail]
	if reason == "port_occupancy_unknown":
		message = "Windows could not query listening ports; retry when port discovery is available."
	elif replaceable:
		## States the fact only. The dock appends the action, named after the
		## button it actually shows; "choose Replace" named one that never existed.
		message = "Port %d is in use by godot-ai v%s." % [port, version]
	return {
		"outcome": "blocked",
		"reason": reason,
		"message": message,
		"target": {
			"instance_id": instance_id,
			"version": version,
			"port": port,
			"replaceable": replaceable,
			"owner_type": str(live.get("owner_type", "")),
			"editor_project": str(live.get("editor_project", "")),
			"ws_port": int(live.get("ws_port", 0)),
			## Canonical like the editor's own setting; null if not reported.
			"excluded_domains": live.get("excluded_domains"),
		},
	}


static func generate_capability_pair() -> Dictionary:
	var http := _random_hex(32)
	var websocket := _random_hex(32)
	while websocket == http:
		websocket = _random_hex(32)
	return {"http": http, "websocket": websocket}


static func spawn_capability_process(
	command: String, args: Array[String], extra_environment: Dictionary = {}
) -> Dictionary:
	var pair := generate_capability_pair()
	var environment := extra_environment.duplicate(true)
	environment["GODOT_AI_HTTP_CAPABILITY"] = pair.http
	environment["GODOT_AI_WS_TOKEN"] = pair.websocket
	return {
		"pid": _create_process_with_environment(command, args, environment),
		"http": pair.http,
		"websocket": pair.websocket,
	}


static func _random_hex(byte_count: int) -> String:
	return Crypto.new().generate_random_bytes(byte_count).hex_encode()


static func _create_process_with_environment(command: String, args: Array[String], environment: Dictionary) -> int:
	var previous := {}
	PortResolver.lock_process_spawn()
	var full_command: Array = [command]
	full_command.append_array(args)
	var saved_uv_environment := (
		UvResolution.isolate_environment()
		if UvResolution.is_production_command(full_command)
		else {}
	)
	for key in environment:
		previous[key] = {"present": OS.has_environment(key), "value": OS.get_environment(key)}
		OS.set_environment(key, str(environment[key]))
	var pid := OS.create_process(command, args)
	for key in previous:
		if bool(previous[key].present):
			OS.set_environment(key, str(previous[key].value))
		else:
			OS.unset_environment(key)
	UvResolution.restore_environment(saved_uv_environment)
	PortResolver.unlock_process_spawn()
	return pid


static func _server_flags(plan: Dictionary) -> Array[String]:
	var flags: Array[String] = [
		"--transport", "streamable-http",
		"--port", str(plan.http_port),
		"--ws-port", str(plan.ws_port),
		"--pid-file", str(plan.get("pid_file", "")),
	]
	var startup_report := str(plan.get("startup_report", ""))
	if not startup_report.is_empty():
		flags.append_array(["--startup-report", startup_report])
	var excluded := str(plan.get("excluded_domains", ""))
	if not excluded.is_empty():
		flags.append_array(["--exclude-domains", excluded])
	var allow_hosts := str(plan.get("allow_hosts", ""))
	if not allow_hosts.is_empty():
		flags.append_array(["--allow-host", allow_hosts])
	return flags


## " Server reported: <type>: <message> <hint>" from the launch's startup
## report, or "" when there is none. Bounded and single-line: the report is a
## file the spawned server wrote, so it is quoted, never interpreted.
static func startup_report_summary(path: String, max_chars := 600) -> String:
	if path.is_empty() or not FileAccess.file_exists(path):
		return ""
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return ""
	var raw := file.get_as_text().strip_edges()
	file.close()
	if raw.is_empty() or raw.length() > 8192:
		return ""
	var parsed: Variant = JSON.parse_string(raw)
	if not (parsed is Dictionary):
		return ""
	var error := str(parsed.get("error", "")).strip_edges()
	var message := str(parsed.get("message", "")).strip_edges()
	var hint := str(parsed.get("hint", "")).strip_edges()
	if error.is_empty() and message.is_empty():
		return ""
	var text := " Server reported: "
	if not error.is_empty():
		text += error + (": " if not message.is_empty() else "")
	text += message
	if not hint.is_empty():
		text += " " + hint
	text = text.replace("\n", " ").replace("\r", " ")
	if text.length() > max_chars:
		text = text.substr(0, max_chars - 1) + "…"
	return text


## " Launcher reported: <line>" for a launched command that died before the
## server could write its startup report, or "" (#1165). Such a launch is
## usually uvx refusing to start: an interpreter it will not use, a missing
## wheel under --no-build, a proxy or cache failure. Its own stderr says
## which, but the spawn deliberately keeps discarding output: piping the
## long-lived server's stdio would tie every later log write to pipes this
## editor must keep draining and that close when the editor exits, and the
## server outlives the editor (keep-alive, attach leases, adoption by the
## next editor). So the same command is re-run once with `--version`, which
## repeats uv's interpreter, resolution, and download steps and the server's
## dependency check, then exits without starting a server or touching a
## port. The re-check runs bounded and killed on timeout through McpCliExec,
## with the same uv environment isolation as the launch and no capability
## in its environment; only its first meaningful line is quoted.
## The source-selection environment a launch adds: a dev launch from a
## worktree prepends its `src` to PYTHONPATH so `python -m godot_ai` imports
## that tree. The launcher re-check needs the same, or it would import a
## different install and could exit 0 where the launch failed. Never carries
## capabilities.
static func source_environment(payload: Dictionary) -> Dictionary:
	var worktree_src := str(payload.get("worktree_src", ""))
	if worktree_src.is_empty():
		return {}
	var old_pythonpath := str(payload.get("ambient_pythonpath", ""))
	var separator := ";" if OS.get_name() == "Windows" else ":"
	return {
		"PYTHONPATH": worktree_src if old_pythonpath.is_empty() else worktree_src + separator + old_pythonpath
	}


static func launcher_failure_suffix(
	server_command: Array,
	startup_report: String,
	pid: int,
	environment: Dictionary = {},
	timeout_ms := LAUNCHER_RECHECK_TIMEOUT_MS,
) -> String:
	if server_command.is_empty() or pid <= 1 or OS.is_process_running(pid):
		return ""
	## A report means the server itself started, so the launcher worked;
	## startup_report_summary quotes whatever the server said.
	if not startup_report.is_empty() and FileAccess.file_exists(startup_report):
		return ""
	var args: Array = server_command.slice(1)
	args.append("--version")
	var result := CliExec.run(
		str(server_command[0]),
		args,
		timeout_ms,
		true,
		Callable(),
		UvResolution.is_production_command(server_command),
		environment,
	)
	if (
		bool(result.get("spawn_failed", false))
		or bool(result.get("timed_out", false))
		or int(result.get("exit_code", 0)) == 0
	):
		return ""
	var line := first_meaningful_launcher_line(str(result.get("stderr", "")))
	if line.is_empty():
		line = first_meaningful_launcher_line(str(result.get("stdout", "")))
	return "" if line.is_empty() else " Launcher reported: " + line


## The line of launcher output that says why it failed, single-line and
## bounded, or "". Prefers uv's `error:` line, then the exception line that
## ends a Python traceback, then the first line that is not uv progress, then
## a `warning:`. A line ending in ":" (uv's "No solution found when
## resolving tool dependencies:") carries the line after it, which names the
## cause. The text is quoted, never interpreted.
static func first_meaningful_launcher_line(text: String, max_chars := LAUNCHER_LINE_MAX_CHARS) -> String:
	var ansi := RegEx.new()
	ansi.compile("\\x1b\\[[0-9;?]*[ -/]*[@-~]")
	var controls := RegEx.new()
	controls.compile("[\\x00-\\x1f\\x7f]")
	## uv's report glyphs and spinner frames lead its lines; they carry no text.
	var decoration := RegEx.new()
	decoration.compile("^[\\s×│├╰─▶⠀-⣿]+")
	var lines: Array[String] = []
	for raw in ansi.sub(text, "", true).replace("\r", "\n").split("\n", false):
		var line := decoration.sub(controls.sub(raw, " ", true), "").strip_edges()
		if not line.is_empty():
			lines.append(line)
	var chosen := -1
	for index in lines.size():
		if lines[index].to_lower().begins_with("error:"):
			chosen = index
			break
	if chosen < 0 and text.contains("Traceback (most recent call last):"):
		chosen = lines.size() - 1
	if chosen < 0:
		for index in lines.size():
			if not _is_launcher_noise(lines[index]) and not lines[index].to_lower().begins_with("warning:"):
				chosen = index
				break
	if chosen < 0:
		for index in lines.size():
			if lines[index].to_lower().begins_with("warning:"):
				chosen = index
				break
	if chosen < 0:
		return ""
	var excerpt := lines[chosen]
	if excerpt.ends_with(":") and chosen + 1 < lines.size():
		excerpt += " " + lines[chosen + 1]
	if excerpt.length() > max_chars:
		excerpt = excerpt.substr(0, max_chars - 1) + "…"
	return excerpt


static func _is_launcher_noise(line: String) -> bool:
	for prefix in _LAUNCHER_NOISE_PREFIXES:
		if line.begins_with(prefix):
			return true
	return false
## Untrusted, bounded, tokenless read of `/godot-ai/status`, used ONLY to
## word the BLOCKED message when a pre-v4 godot-ai server holds the port. A
## v3 server never wrote a v4 capability record, so the authenticated probe
## cannot even name it, and the dock could only say "another process". This
## peek is not a fallback: its result never enters the probe outcome, never
## becomes a transport, and never contributes to replacement or kill
## authority; `_blocked_probe_result` keeps `replaceable` false. It answers
## one question, "is that a Godot AI 3.x server?", so the user is told to
## quit the AI client whose bridge keeps it alive instead of hunting for a
## foreign process. docs/plugin-architecture.md#server-lifecycle states the exception.
static func _untrusted_pre_v4_occupant_version(port: int, timeout_ms: int) -> String:
	var client := HTTPClient.new()
	if client.connect_to_host("127.0.0.1", port) != OK:
		return ""
	var deadline := Time.get_ticks_msec() + maxi(1, timeout_ms)
	while client.get_status() in [HTTPClient.STATUS_RESOLVING, HTTPClient.STATUS_CONNECTING]:
		client.poll()
		if Time.get_ticks_msec() >= deadline:
			return ""
		OS.delay_msec(10)
	if client.get_status() != HTTPClient.STATUS_CONNECTED:
		return ""
	if client.request(HTTPClient.METHOD_GET, STATUS_PATH, ["Accept: application/json"]) != OK:
		return ""
	var body := PackedByteArray()
	while true:
		var status := client.get_status()
		if status == HTTPClient.STATUS_REQUESTING:
			client.poll()
		elif status == HTTPClient.STATUS_BODY:
			client.poll()
			var chunk := client.read_response_body_chunk()
			if body.size() + chunk.size() > MAX_STATUS_BODY_BYTES:
				return ""
			body.append_array(chunk)
		elif status == HTTPClient.STATUS_CONNECTED:
			break
		else:
			return ""
		if Time.get_ticks_msec() >= deadline:
			return ""
		OS.delay_msec(10)
	if client.get_response_code() != 200:
		return ""
	var parsed: Variant = JSON.parse_string(body.get_string_from_utf8())
	return pre_v4_version_from_status(parsed)


## "3.2.4" for a payload that claims to be a godot-ai server below v4, else "".
## Pure and bounded so the contract is unit-testable without a socket.
static func pre_v4_version_from_status(parsed: Variant) -> String:
	if not (parsed is Dictionary):
		return ""
	if str(parsed.get("name", "")) != "godot-ai":
		return ""
	var version := str(parsed.get("server_version", "")).strip_edges()
	if version.length() > 32 or not version.begins_with("3."):
		return ""
	## Every dot-separated component must be digits and non-empty: "3.",
	## "3..2" and "3.2." are not versions and must not earn the stale-server
	## wording or the slow post-update retry.
	for part in version.split("."):
		if part.is_empty():
			return ""
		for index in range(part.length()):
			var code := part.unicode_at(index)
			if code < 48 or code > 57:
				return ""
	return version


static func stale_pre_v4_message(port: int, version: String) -> String:
	return (
		"Port %d is held by a Godot AI %s server that an AI client attached before the update "
		+ "keeps alive. Quit and relaunch that client (restarting its MCP server is not enough); "
		+ "the old server exits on its own within about three minutes, and the editor retries "
		+ "meanwhile. Otherwise click Reload Plugin afterwards."
	) % [port, version]


static func active_lease_count(live: Dictionary) -> int:
	if str(live.get("name", "")) != "godot-ai":
		return 0
	return maxi(0, int(live.get("active_lease_count", 0)))


static func _server_version_compatibility(actual_version: String, expected_version: String) -> Dictionary:
	return ServerVersionCheck.evaluate(actual_version, expected_version)


static func _server_status_compatibility(actual_version: String, expected_version: String, actual_ws_port: int, expected_ws_port: int) -> Dictionary:
	var version := _server_version_compatibility(actual_version, expected_version)
	if not bool(version.compatible):
		return version
	if actual_ws_port != expected_ws_port:
		return {"compatible": false, "reason": "ws_port_mismatch"}
	return {"compatible": true, "reason": ""}


func get_status_dict() -> Dictionary:
	var state := str(_episode.get("state", DORMANT))
	var reason := str(_episode.get("reason", ""))
	return {
		"episode_id": int(_episode.get("id", 0)),
		"episode_state": state,
		"reason": reason,
		"recovery_pending": (
			state == BLOCKED
			and _endpoint_recovery_pending_episode > 0
			and _endpoint_recovery_pending_episode == int(_episode.get("id", 0))
		),
		"episode_reason": reason,
		"phase": str(_episode.get("phase", "")),
		"ready_kind": str(_episode.get("ready_kind", "")),
		"state": _dock_state(state, reason),
		"expected_version": str(_episode.get("expected_version", _plan.get("expected_version", ""))),
		"actual_version": str(_episode.get("actual_version", "")),
		"actual_name": "godot-ai" if state == READY else "",
		"message": str(_episode.get("message", "")),
		"connection_blocked": state != READY,
		"can_recover_incompatible": can_recover_incompatible_server(),
		"conflict_port": int(_episode.get("blocked_target", {}).get("port", 0)),
		"conflict_version": str(_episode.get("blocked_target", {}).get("version", "")),
		## Identity of the blocking server, for confirmation wording and for
		## the post-update exact-instance rule. Never authority on its own.
		"conflict_instance_id": str(_episode.get("blocked_target", {}).get("instance_id", "")),
		"conflict_project": str(_episode.get("blocked_target", {}).get("editor_project", "")),
		"conflict_owner_type": str(_episode.get("blocked_target", {}).get("owner_type", "")),
		"conflict_ws_port": int(_episode.get("blocked_target", {}).get("ws_port", 0)),
		"conflict_excluded_domains": _episode.get("blocked_target", {}).get("excluded_domains"),
		## An automatic replacement was refused because another editor uses
		## this server, or because the server would not say.
		"conflict_shared": bool(_episode.get("blocked_target", {}).get("shared", false)),
		## Processes the probe saw on the port. Wording only, never authority.
		"conflict_pids": (_episode.get("blocked_target", {}).get("pids", []) as Array).duplicate(),
		## Wording-only hint from the untrusted pre-v4 peek; never authority.
		"blocked_hint": str(_episode.get("blocked_target", {}).get("hint", "")),
		"keep_alive": bool(_plan.get("keep_alive", false)),
		"recovery_attempt": _endpoint_recovery_attempts,
		"adoption_watch": (
			state == BLOCKED
			and _adoption_watch_episode > 0
			and _adoption_watch_episode == int(_episode.get("id", 0))
		),
		"recovery_limit": ENDPOINT_RECOVERY_DELAYS_SECONDS.size(),
	}


func get_server_pid() -> int:
	return int(_process_grant.process_id()) if _process_grant != null else -1


func is_connection_blocked() -> bool:
	return str(_episode.get("state")) != READY


## A probe that finds the owned process gone or replaced proves that
## whatever now holds the port is not the server this editor launched.
func _retire_owned_identity_if_gone(result: Dictionary) -> void:
	if str(result.get("owned_disposition", "")) in ["gone", "replaced"]:
		_owned_instance_grant = null
		_owned_instance_id = ""


## The owned server's identity and what proves it, for
## `owned_identity_still_proven` to check off the main thread before an
## update records it. {} when this editor owns no server.
func owned_identity_evidence() -> Dictionary:
	var instance_id := owned_server_instance_id()
	if instance_id.is_empty() or _process_grant == null:
		return {}
	return {"instance_id": instance_id, "grant": _process_grant, "port": int(_plan.get("http_port", 0))}


## Worker-safe. The owned process is alive, is still the process the grant
## names, and still listens on the port. A cached id alone (transport lost,
## a probe not yet run) proves none of that.
static func owned_identity_still_proven(evidence: Dictionary) -> bool:
	var grant = evidence.get("grant")
	if grant == null:
		return false
	var pid := int(grant.process_id())
	var alive := PortResolver.pid_alive(pid)
	var fingerprint := PortResolver.process_fingerprint(pid) if alive else ""
	if _owned_process_disposition(grant, alive, fingerprint) != "owned":
		return false
	return PortResolver.find_all_pids_on_port(int(evidence.get("port", 0))).has(pid)


## Instance id of the server this editor launched and still owns, or "" when
## it owns none (adopted, blocked, or stopped). Recorded before an update so
## the reloaded plugin can tell its own leftover server from another editor's.
##
## The id is kept with the process grant it was proven under, so a brief
## transport loss does not read as "owns nothing"; a new or dropped grant
## invalidates it.
func owned_server_instance_id() -> String:
	if not has_managed_server():
		return ""
	if _transport != null:
		return str(_transport.server_instance_id())
	if _owned_instance_grant == _process_grant:
		return _owned_instance_id
	return ""


func has_managed_server() -> bool:
	return _process_grant != null and _process_grant.is_valid()


func can_restart_managed_server() -> bool:
	return has_managed_server()


func episode_snapshot() -> Dictionary:
	var snapshot := _episode.duplicate(true)
	var launch: Dictionary = snapshot.get("launch", {})
	launch.erase("http_capability")
	launch.erase("ws_capability")
	snapshot["launch"] = launch
	return snapshot


func authority_snapshot() -> Dictionary:
	return {
		"transport": _transport.public_snapshot() if _transport != null else {},
		"owned_pid": get_server_pid(),
		"replacement_available": _replacement_authorization != null,
	}


func _publish() -> void:
	snapshot_changed.emit(get_status_dict().duplicate(true))


static func _dormant_episode(episode_id: int) -> Dictionary:
	return {
		"id": episode_id, "state": DORMANT, "phase": "", "reason": "",
		"message": "Server lifecycle is dormant.", "ready_kind": "", "effect": "",
		"expected_version": "", "actual_version": "", "blocked_target": {},
		"launch": {}, "after_stop": "", "snapshot_diagnostic": {},
		"proof_stage_attempts": {"launch": 0, "first_server": 0, "final_server": 0},
	}


static func _stopping_episode(episode_id: int, launch: Dictionary, after_stop: String) -> Dictionary:
	return {
		"id": episode_id, "state": STOPPING, "phase": "", "reason": "",
		"message": "Stopping the managed server.", "ready_kind": "", "effect": "",
		"expected_version": "", "actual_version": "", "blocked_target": {},
		"launch": launch, "after_stop": after_stop,
	}


static func _dock_state(state: String, reason: String) -> int:
	match state:
		DORMANT:
			return ServerState.STOPPED
		STARTING:
			return ServerState.SPAWNING
		READY:
			return ServerState.READY
		RECOVERING, STOPPING:
			return ServerState.STOPPING
		BLOCKED:
			match reason:
				"unsupported_remote_access": return ServerState.UNSUPPORTED_CONFIG
				"incompatible": return ServerState.INCOMPATIBLE
				"no_command", "uv_outdated": return ServerState.NO_COMMAND
				"port_reserved": return ServerState.PORT_EXCLUDED
				"occupied", "replacement_unproven", "port_occupancy_unknown": return ServerState.FOREIGN_PORT
				_: return ServerState.CRASHED
	return ServerState.UNINITIALIZED
