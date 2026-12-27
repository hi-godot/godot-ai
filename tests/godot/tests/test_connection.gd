@tool
extends McpTestSuite

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")

## Tests for McpConnection._make_session_id / _slugify — session ID format.


func suite_name() -> String:
	return "connection"


# ----- slug format -----

func test_make_session_id_uses_project_directory_name() -> void:
	var sid := McpConnection._make_session_id("/Users/foo/My Game/")
	var parts := sid.split("@")
	assert_eq(parts.size(), 2, "SID should be '<slug>@<hex>'")
	assert_eq(parts[0], "my-game")
	assert_eq(parts[1].length(), 16, "suffix should be 16 hex chars")
	for c in parts[1]:
		assert_true(
			(c >= "0" and c <= "9") or (c >= "a" and c <= "f"),
			"suffix char %s is not hex" % c,
		)


func test_make_session_id_handles_no_trailing_slash() -> void:
	var sid := McpConnection._make_session_id("/Users/foo/My Game")
	var parts := sid.split("@")
	assert_eq(parts[0], "my-game")


func test_make_session_id_empty_path_falls_back_to_project() -> void:
	var sid := McpConnection._make_session_id("")
	var parts := sid.split("@")
	assert_eq(parts[0], "project")
	assert_eq(parts[1].length(), 16)


func test_make_session_id_only_slashes_falls_back_to_project() -> void:
	var sid := McpConnection._make_session_id("///")
	var parts := sid.split("@")
	assert_eq(parts[0], "project")


func test_make_session_id_randomizes_suffix() -> void:
	var seen := {}
	for i in range(32):
		var sid := McpConnection._make_session_id("/Users/x/game/")
		seen[sid] = true
	## Avoid a flaky two-sample comparison: collect many IDs and verify
	## the suffix is not constant across repeated calls for the same path.
	assert_true(seen.size() > 1, "suffix should vary across repeated calls")


func test_duplicate_session_retry_requires_a_proven_server() -> void:
	assert_true(
		McpConnection._should_regenerate_session_id(4001, true, false),
		"a proven duplicate rejection before final ACK must rotate the ID",
	)
	assert_false(McpConnection._should_regenerate_session_id(4001, false, false))
	assert_false(McpConnection._should_regenerate_session_id(4001, true, true))
	assert_false(McpConnection._should_regenerate_session_id(4002, true, false))


# ----- slugify -----

func test_slugify_lowercases() -> void:
	assert_eq(McpConnection._slugify("MyGame"), "mygame")


func test_slugify_collapses_punctuation_to_dashes() -> void:
	assert_eq(McpConnection._slugify("My Awesome_Game!"), "my-awesome-game")


func test_slugify_strips_leading_and_trailing_punctuation() -> void:
	assert_eq(McpConnection._slugify("  Hello World  "), "hello-world")
	assert_eq(McpConnection._slugify("!!!game!!!"), "game")


func test_slugify_preserves_alphanumeric() -> void:
	assert_eq(McpConnection._slugify("level42"), "level42")


func test_slugify_empty_returns_empty() -> void:
	assert_eq(McpConnection._slugify(""), "")
	assert_eq(McpConnection._slugify("!!!"), "")


# ----- secure v4 handshake -----

const _TEST_CAPABILITY := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
const _TEST_CLIENT_NONCE := "0101010101010101010101010101010101010101010101010101010101010101"
const _TEST_SERVER_NONCE := "0202020202020202020202020202020202020202020202020202020202020202"


func test_auth_hello_is_metadata_free_and_never_sends_capability() -> void:
	var payload := McpConnection._build_auth_hello(_TEST_CLIENT_NONCE)
	assert_eq(payload.size(), 3)
	assert_eq(payload.get("type"), "auth_hello")
	assert_eq(payload.get("protocol_version"), 2)
	assert_eq(payload.get("client_nonce"), _TEST_CLIENT_NONCE)
	assert_false(payload.has("session_id"))
	assert_false(payload.has("project_path"))
	assert_false(payload.has("auth_token"))


func test_proof_helpers_match_python_wire_vectors() -> void:
	assert_eq(
		McpConnection._server_proof(
			_TEST_CAPABILITY, _TEST_CLIENT_NONCE, _TEST_SERVER_NONCE, "4.0.0"
		),
		"8e329ffea7bb0a5d61f3ad43c948068d4f4707865df1dcb03551831e6b3de125",
	)
	assert_eq(
		McpConnection._client_proof(
			_TEST_CAPABILITY,
			_TEST_CLIENT_NONCE,
			_TEST_SERVER_NONCE,
			"4.0.0",
			"game@a3f2",
			"4.7.0",
			"/tmp/game",
			"4.0.0",
			"ready",
			123,
			"dev_venv",
		),
		"9e7fa961162b4d197d909f925c98bcb03a7ecc3d0176dceecaf47f7498daeef0",
	)


func test_client_proof_binds_every_metadata_field() -> void:
	var fields: Array = [
		_TEST_CAPABILITY, _TEST_CLIENT_NONCE, _TEST_SERVER_NONCE, "4.0.0",
		"game@a3f2", "4.7.0", "/tmp/game", "4.0.0", "ready", 123, "dev_venv",
	]
	var replacements: Array = [
		"d".repeat(64), "e".repeat(32), "f".repeat(32), "4.0.1",
		"game@other", "4.7.1", "/tmp/other", "4.0.1", "busy", 124, "uvx",
	]
	var baseline := _client_proof_from_fields(fields)
	for index in fields.size():
		var changed := fields.duplicate()
		changed[index] = replacements[index]
		assert_ne(baseline, _client_proof_from_fields(changed), "input %d must bind proof" % index)


func test_capability_and_proof_shapes_are_strict() -> void:
	assert_true(McpConnection._is_lower_hex_64(_TEST_CAPABILITY))
	assert_false(McpConnection._is_lower_hex_64(""))
	assert_false(McpConnection._is_lower_hex_64("A".repeat(64)))
	assert_false(McpConnection._is_lower_hex_64("g".repeat(64)))
	assert_true(McpConnection._constant_time_equal("abc", "abc"))
	assert_false(McpConnection._constant_time_equal("abc", "abd"))
	assert_false(McpConnection._constant_time_equal("abc", "ab"))


func test_authenticated_response_contains_metadata_but_no_raw_capability() -> void:
	var conn := McpConnection.new()
	conn.auth_token = _TEST_CAPABILITY
	conn._session_id = "game@a3f2"
	conn._client_nonce = _TEST_CLIENT_NONCE
	conn._server_nonce = _TEST_SERVER_NONCE
	conn._challenged_server_version = "4.0.0"
	conn._last_readiness = "ready"
	var payload := conn._build_auth_response()
	assert_eq(payload.get("type"), "auth_response")
	assert_eq(payload.get("protocol_version"), 2)
	assert_eq(payload.get("session_id"), "game@a3f2")
	assert_true(McpConnection._is_lower_hex_64(payload.get("client_proof")))
	assert_false(payload.has("auth_token"), "the capability must never cross the wire")
	conn.free()


func test_simple_ack_only_completes_after_verified_challenge_and_response() -> void:
	var conn := McpConnection.new()
	conn._server_verified = true
	conn._auth_response_sent = true
	conn._challenged_server_version = "4.0.0"
	conn._handle_handshake_ack({
		"type": "handshake_ack",
		"protocol_version": 2,
		"server_version": "4.0.0",
	})
	assert_true(conn._handshake_complete)
	assert_eq(conn.server_version, "4.0.0")
	conn.free()
	for state in [[false, true], [true, false]]:
		conn = McpConnection.new()
		conn._server_verified = state[0]
		conn._auth_response_sent = state[1]
		conn._challenged_server_version = "4.0.0"
		conn._handle_handshake_ack({
			"type": "handshake_ack",
			"protocol_version": 2,
			"server_version": "4.0.0",
		})
		assert_false(conn._handshake_complete)
		conn.free()


func _client_proof_from_fields(fields: Array) -> String:
	return McpConnection._client_proof(
		fields[0], fields[1], fields[2], fields[3], fields[4], fields[5],
		fields[6], fields[7], fields[8], fields[9], fields[10],
	)


func test_ack_requires_no_final_hmac_but_rejects_extra_fields() -> void:
	var conn := McpConnection.new()
	conn._server_verified = true
	conn._auth_response_sent = true
	conn._challenged_server_version = "4.0.0"
	conn._handle_handshake_ack({
		"type": "handshake_ack",
		"protocol_version": 2,
		"server_version": "4.0.0",
		"server_proof": "not-part-of-the-v4-ack",
	})
	assert_false(conn._handshake_complete)
	assert_eq(conn.server_version, "")
	conn.free()


func test_close_diagnostics_are_actionable_and_never_downgrade() -> void:
	var conn := McpConnection.new()
	conn.auth_token = _TEST_CAPABILITY
	var auth := conn._handshake_close_diagnostic(McpConnection.CLOSE_CODE_AUTH_FAILED)
	var protocol := conn._handshake_close_diagnostic(McpConnection.CLOSE_CODE_PROTOCOL_MISMATCH)
	var old_server := conn._handshake_close_diagnostic(1011, false)
	assert_eq(auth.get("reason_code"), "ws_auth_failed")
	assert_eq(protocol.get("reason_code"), "ws_protocol_mismatch")
	assert_eq(old_server.get("reason_code"), "ws_handshake_failed")
	assert_contains(str(old_server.get("reason")), "update/restart")
	assert_false(auth.has("recovery_action"))
	assert_eq(conn.auth_token, _TEST_CAPABILITY, "auth failures must never erase capability")
	conn.free()


func test_disconnect_clears_all_handshake_state() -> void:
	var conn := McpConnection.new()
	conn.server_version = "4.0.0"
	conn._client_nonce = _TEST_CLIENT_NONCE
	conn._server_nonce = _TEST_SERVER_NONCE
	conn._server_verified = true
	conn._auth_response_sent = true
	conn._handshake_complete = true
	conn._clear_on_disconnect()
	assert_eq(conn.server_version, "")
	assert_eq(conn._client_nonce, "")
	assert_eq(conn._server_nonce, "")
	assert_false(conn._server_verified)
	assert_false(conn._auth_response_sent)
	assert_false(conn._handshake_complete)
	conn.free()


func test_disconnect_clears_pending_deferred_responses() -> void:
	var conn := McpConnection.new()
	var dispatcher := McpDispatcher.new(McpLogBuffer.new())
	dispatcher.mcp_logging = false
	dispatcher.register("later", func(_p): return McpDispatcher.DEFERRED_RESPONSE)
	dispatcher.enqueue({
		"request_id": "req-old-socket",
		"command": "later",
		"params": {},
	})
	dispatcher.tick(100.0)
	assert_eq(dispatcher.pending_deferred_count(), 1, "precondition: deferred request is tracked")

	conn.dispatcher = dispatcher
	conn._clear_on_disconnect()

	assert_eq(
		dispatcher.pending_deferred_count(),
		0,
		"reconnect must not inherit pending responses from the previous socket",
	)
	conn.free()


func test_disconnect_clears_queued_commands() -> void:
	## #712: commands queued by the dead connection must not execute under
	## the next one — the requester's futures were already failed
	## server-side, so a mutation landing after reconnect is an
	## uncorrelatable surprise write.
	var conn := McpConnection.new()
	var dispatcher := McpDispatcher.new(McpLogBuffer.new())
	dispatcher.mcp_logging = false
	var executed: Array = []
	dispatcher.register("mutate", func(_p):
		executed.append(true)
		return {"data": {}})
	dispatcher.enqueue({"request_id": "req-stale", "command": "mutate", "params": {}})

	conn.dispatcher = dispatcher
	conn._clear_on_disconnect()

	var responses := dispatcher.tick(100.0)
	assert_eq(executed.size(), 0, "queued command must not run after disconnect")
	assert_eq(responses.size(), 0, "no responses should be produced for cleared commands")
	conn.free()


func test_transport_revocation_disconnects_and_prevents_queued_dispatch() -> void:
	var conn := McpConnection.new()
	var dispatcher := McpDispatcher.new(McpLogBuffer.new())
	dispatcher.mcp_logging = false
	var executed: Array = []
	dispatcher.register("mutate", func(_p):
		executed.append(true)
		return {"data": {}})
	dispatcher.enqueue({"request_id": "req-revoked", "command": "mutate", "params": {}})
	conn.dispatcher = dispatcher
	conn.auth_token = _TEST_CAPABILITY
	conn._connected = true
	conn._handshake_complete = true
	conn.set_process(true)
	var revoked_peer := conn._peer

	conn.revoke_transport("authority lost")

	assert_false(conn._connected, "revocation must synchronously disconnect the live channel")
	assert_false(conn.is_connected, "revoked transport must not remain routable")
	assert_false(conn.is_processing(), "revocation must stop socket polling before returning")
	assert_ne(conn._peer, revoked_peer, "revocation must discard the old socket peer synchronously")
	assert_eq(conn._peer.get_ready_state(), WebSocketPeer.STATE_CLOSED)
	assert_true(conn.connect_blocked)
	assert_eq(conn.auth_token, "")
	assert_eq(dispatcher.tick(100.0).size(), 0)
	assert_eq(executed.size(), 0, "a command queued by the revoked peer must never dispatch")
	conn.free()


func test_peer_inbound_buffer_is_full_size_before_connecting() -> void:
	## Regression for #1056: wslay reads `inbound_buffer_size` once,
	## when the client handshake completes, so the buffer must already be at
	## the 4 MiB command ceiling BEFORE `connect_to_url`. The old code dialed
	## at the 8 KiB pre-auth ceiling and "raised" it after the server proof —
	## a no-op — so every command frame over 8 KiB closed the socket with 1009.
	var peer := WebSocketPeer.new()
	McpConnection._configure_peer_buffers(peer)
	assert_eq(peer.inbound_buffer_size, McpConnection.OUTBOUND_BUFFER_LIMIT_BYTES,
		"inbound buffer must be the full command ceiling before connecting")
	assert_eq(peer.outbound_buffer_size, McpConnection.OUTBOUND_BUFFER_LIMIT_BYTES)
	assert_eq(peer.max_queued_packets, McpConnection.MAX_QUEUED_PACKETS)
	assert_true(peer.inbound_buffer_size > McpConnection.MAX_HANDSHAKE_FRAME_BYTES,
		"a realistic script_create payload must fit; the pre-auth ceiling is enforced in _handle_message, not by the buffer")

	## The same must hold for the fresh peer a reconnect creates.
	var conn := McpConnection.new()
	conn.log_buffer = McpLogBuffer.new()
	conn.auth_token = _TEST_CAPABILITY
	conn.ws_port = 1
	conn._attempt_reconnect()
	assert_eq(conn._peer.inbound_buffer_size, McpConnection.OUTBOUND_BUFFER_LIMIT_BYTES,
		"reconnect must configure the new peer's inbound buffer before dialing")
	conn.disconnect_from_server("test cleanup")
	conn.free()


func test_command_buffer_does_not_relax_handshake_message_limit() -> void:
	var ack := JSON.stringify({
		"type": "handshake_ack", "protocol_version": 2, "server_version": "4.0.0",
	})
	for size in [8192, 8193]:
		var conn := McpConnection.new()
		conn.log_buffer = McpLogBuffer.new()
		McpConnection._configure_peer_buffers(conn._peer)
		conn._server_verified = true
		conn._auth_response_sent = true
		conn._challenged_server_version = "4.0.0"
		var message := ack + " ".repeat(size - ack.to_utf8_buffer().size())
		assert_eq(message.to_utf8_buffer().size(), size)
		conn._handle_message(message)
		assert_eq(conn._handshake_complete, size == 8192)
		assert_eq(conn.server_version, "4.0.0" if size == 8192 else "")
		if size == 8193:
			assert_contains(str(conn.log_buffer.get_recent(1)), "handshake frame too large")
		conn.free()


func test_send_event_reports_unsent_when_disconnected() -> void:
	var conn := McpConnection.new()
	assert_false(
		conn.send_event("readiness_changed", {"readiness": "ready"}),
		"state-change callers need a false return so they can retry later",
	)
	conn.free()


# ----- reconnect backoff and logging -----


func test_reconnect_delay_caps_at_sixty_seconds() -> void:
	var expected: Array[float] = [1.0, 2.0, 4.0, 8.0, 16.0, 30.0, 60.0]
	for i in range(expected.size()):
		assert_eq(McpConnection._reconnect_delay_for_attempt(i), expected[i])
	assert_eq(McpConnection._reconnect_delay_for_attempt(7), 60.0)
	assert_eq(McpConnection._reconnect_delay_for_attempt(42), 60.0)


func test_reconnect_transition_logging_includes_initial_attempts() -> void:
	for attempt in range(1, 6):
		assert_true(
			McpConnection._should_log_reconnect_transition(attempt, 1000, 1000),
			"attempt %d should be logged for immediate diagnostics" % attempt,
		)


func test_reconnect_transition_logging_uses_time_heartbeat_after_initial_attempts() -> void:
	assert_false(
		McpConnection._should_log_reconnect_transition(6, 60_999, 1000),
		"later transition inside the one-minute heartbeat should stay quiet",
	)
	assert_true(
		McpConnection._should_log_reconnect_transition(6, 61_000, 1000),
		"later transition should log after one minute regardless of attempt number",
	)
	assert_true(McpConnection._should_log_reconnect_transition(99, 1, -1),
		"the first observed transition should always be visible")


func test_transport_snapshot_distinguishes_connecting_retrying_closing_and_open() -> void:
	var connecting := McpConnection._transport_status_snapshot(
		WebSocketPeer.STATE_CONNECTING, 12.5, 3, 9.0)
	assert_eq(connecting.get("phase"), "connecting")
	assert_eq(connecting.get("attempt"), 3)
	assert_eq(connecting.get("state_elapsed_sec"), 12.5)
	assert_false(connecting.has("retry_in_sec"),
		"an in-flight connection must not advertise a scheduled retry")

	var retrying := McpConnection._transport_status_snapshot(
		WebSocketPeer.STATE_CLOSED, 0.25, 3, 4.5)
	assert_eq(retrying.get("phase"), "retrying")
	assert_eq(retrying.get("attempt"), 3)
	assert_eq(retrying.get("state_elapsed_sec"), 0.25)
	assert_eq(retrying.get("retry_in_sec"), 4.5)

	var closing := McpConnection._transport_status_snapshot(
		WebSocketPeer.STATE_CLOSING, 1.0, 3, 4.5)
	assert_eq(closing.get("phase"), "closing")
	assert_eq(closing.get("attempt"), 3)
	assert_eq(closing.get("state_elapsed_sec"), 1.0)
	assert_false(closing.has("retry_in_sec"))

	var connected := McpConnection._transport_status_snapshot(
		WebSocketPeer.STATE_OPEN, 30.0, 0, 4.5)
	assert_eq(connected.get("phase"), "connected")
	assert_eq(connected.get("attempt"), 0)
	assert_eq(connected.get("state_elapsed_sec"), 30.0)
	assert_false(connected.has("retry_in_sec"))


func test_transport_status_wrapper_applies_generic_blocked_reason() -> void:
	var conn := McpConnection.new()
	conn.connect_blocked = true
	conn.connect_block_reason = "blocked for test"
	conn._reconnect_attempt = 7
	conn._reconnect_timer = 6.0
	conn._peer_state_entered_msec = Time.get_ticks_msec() - 1250
	var snapshot := conn.get_transport_status()
	assert_eq(snapshot.get("phase"), "blocked")
	assert_eq(snapshot.get("attempt"), 7)
	assert_gt(snapshot.get("state_elapsed_sec"), 1.0)
	assert_eq(snapshot.get("reason_code"), "connection_blocked")
	assert_eq(snapshot.get("reason"), "blocked for test")
	assert_false(snapshot.has("retry_in_sec"),
		"blocked must hide the positive retry timer from the underlying CLOSED state")
	conn.free()


func test_reconnect_diagnostics_keep_preopen_and_postopen_failures_distinct() -> void:
	var preopen := McpConnection._preopen_failure_diagnostic(
		4,
		30.0,
		8.0,
		-1,
		"",
		"ws://127.0.0.1:9500"
	)
	assert_contains(preopen, "connection attempt 4 failed before OPEN after 30.0s")
	assert_contains(preopen, "retrying in 8s")
	assert_contains(preopen, "code -1")
	assert_contains(preopen, "reason <none>")
	assert_contains(preopen, "ws://127.0.0.1:9500")

	var opened := McpConnection._postopen_close_diagnostic(
		3600.0,
		4003,
		"auth\nfailed",
		"ws://127.0.0.1:9500"
	)
	assert_contains(opened, "connection lost after being open for 3600.0s")
	assert_contains(opened, "; reconnecting")
	assert_contains(opened, "code 4003")
	assert_contains(opened, "reason auth\\nfailed")


func test_preopen_failure_clears_stale_postopen_diagnostic() -> void:
	var conn := McpConnection.new()
	var buffer := McpLogBuffer.new()
	conn.log_buffer = buffer
	conn._url = "ws://127.0.0.1:9500"
	conn._reconnect_timer = 5.0
	conn._preopen_failure_logged_for_peer = false
	conn._transient_diagnostic = {
		"reason_code": "ws_auth_failed",
		"reason": "stale post-OPEN diagnostic",
	}

	## A fresh WebSocketPeer starts CLOSED, exercising the pre-OPEN failure
	## branch without opening a real socket or advancing to another attempt.
	conn._process(0.0)

	assert_true(conn._transient_diagnostic.is_empty(),
		"the new pre-OPEN failure must clear the previous peer's diagnosis")
	var snapshot := conn.get_transport_status()
	assert_false(snapshot.has("reason_code"))
	assert_false(snapshot.has("reason"))
	conn.free()


func test_post_open_close_does_not_emit_preopen_duplicate() -> void:
	## Regression for #764 review: a peer created by `_attempt_reconnect`
	## retains a positive reconnect timer after reaching OPEN. On a later
	## drop it therefore spends multiple frames in CLOSED before redialing.
	## The first frame's post-OPEN diagnostic must consume the peer so the
	## second frame cannot mislabel the same close as a pre-OPEN failure.
	var conn := McpConnection.new()
	var buffer := McpLogBuffer.new()
	conn.log_buffer = buffer
	conn._url = "ws://127.0.0.1:9500"
	conn._connected = true
	conn._reconnect_timer = 5.0
	conn._preopen_failure_logged_for_peer = false

	## The connection owns a real WebSocketPeer, currently CLOSED. Seed only
	## the prior OPEN bookkeeping and drive the production state machine twice.
	conn._process(0.0)
	conn._process(0.0)

	var lines := buffer.get_recent(10)
	assert_eq(lines.size(), 1, "one CLOSED peer must emit exactly one diagnostic")
	assert_contains(lines[0], "connection lost after being open")
	assert_false(
		lines[0].contains("failed before OPEN"),
		"post-OPEN close must never be relabeled as a pre-OPEN failure"
	)
	conn.free()


func test_deliberate_disconnect_emits_no_close_diagnostic() -> void:
	## `disconnect_from_server` pre-clears `_connected` so deliberate closes
	## stay silent. The CLOSED tick must not reinterpret that established peer
	## as a failed pre-OPEN attempt, including server swaps where
	## `connect_blocked` remains false.
	var conn := McpConnection.new()
	var buffer := McpLogBuffer.new()
	conn.log_buffer = buffer
	conn._url = "ws://127.0.0.1:9500"
	conn._connected = true
	conn._reconnect_timer = 5.0
	conn._preopen_failure_logged_for_peer = false

	conn.disconnect_from_server()
	conn._process(0.0)
	conn._process(0.0)

	assert_eq(buffer.total_count(), 0, "deliberate post-OPEN close must stay silent")
	conn.free()


func test_blocked_connection_logs_once_and_stops_reconnect_loop() -> void:
	## Regression from the stale-server live smoke: blocked adoption logged the
	## actionable warning every reconnect tick because `_attempt_reconnect`
	## returned before resetting the timer. A blocked connection should surface
	## one clear message and then stop processing until the plugin is reloaded.
	var conn := McpConnection.new()
	var buffer := McpLogBuffer.new()
	conn.log_buffer = buffer
	conn.connect_blocked = true
	conn.connect_block_reason = "blocked for test"

	conn._attempt_reconnect()
	conn._attempt_reconnect()

	assert_eq(buffer.total_count(), 1, "blocked reconnect must log once, not every tick")
	assert_eq(buffer.get_recent(1)[0], "MCP | blocked for test")
	assert_false(conn.is_processing(), "blocked reconnect must stop Connection processing")
	conn.free()


# ----- pause depth -----


func test_nested_pause_resume_uses_depth_counter() -> void:
	var conn := McpConnection.new()
	assert_false(conn.pause_processing, "new connection should not start paused")
	assert_eq(conn.pause_depth(), 0)

	conn.pause()
	conn.pause()
	assert_true(conn.pause_processing, "connection should be paused while depth > 0")
	assert_eq(conn.pause_depth(), 2)

	conn.resume()
	assert_true(conn.pause_processing, "first resume must not clear a nested pause")
	assert_eq(conn.pause_depth(), 1)

	conn.resume()
	assert_false(conn.pause_processing, "processing resumes only when depth returns to zero")
	assert_eq(conn.pause_depth(), 0)
	conn.free()


func test_pause_processing_property_preserves_nested_pause_semantics() -> void:
	var conn := McpConnection.new()
	conn.pause_processing = true
	conn.pause_processing = true
	conn.pause_processing = false
	assert_true(conn.pause_processing, "legacy bool setter should decrement one level at a time")
	assert_eq(conn.pause_depth(), 1)
	conn.pause_processing = false
	assert_false(conn.pause_processing)
	assert_eq(conn.pause_depth(), 0)
	conn.free()


# ----- pause depth across disconnect/reconnect -----
#
# Issue #297 PR 4 checklist: "Connection lifecycle round-trip — disconnect
# -> reconnect -> handshake -> first command, with pause/resume interleaved."
# `_clear_on_disconnect` is the choke point that runs once per drop. It
# resets per-server state (server_version, pending deferred responses) but
# MUST NOT touch `_pause_depth`: pauses are owned by handlers (e.g.
# ResourceSaver mid-save in `utils/resource_io.gd`, scene save in
# `scene_handler.gd`). Clearing them on a socket drop would let the next
# `_process` tick resume polling while the editor is still in a re-entrant
# save window — the exact hazard #289 fixed.


func test_clear_on_disconnect_preserves_pause_depth() -> void:
	var conn := McpConnection.new()
	conn.pause()
	conn.pause()
	assert_eq(conn.pause_depth(), 2, "precondition: nested pause depth=2")

	conn._clear_on_disconnect()

	assert_eq(
		conn.pause_depth(), 2,
		"disconnect must leave handler-held pauses intact",
	)
	assert_true(
		conn.pause_processing,
		"_process must keep skipping the WebSocket poll while a save still owns the pause",
	)
	conn.resume()
	conn.resume()
	assert_eq(conn.pause_depth(), 0, "balanced resume drains depth to zero after a disconnect")
	conn.free()


func test_pause_resume_balances_across_repeated_reconnect_cycles() -> void:
	## Disconnect/reconnect cycles call `_clear_on_disconnect` once per
	## drop. Multiple cycles plus pause/resume calls interleaved between
	## them must still balance — depth is the source of truth and only
	## explicit resumes drain it.
	var conn := McpConnection.new()

	conn.pause()  # handler A acquires pause before any drop
	conn._clear_on_disconnect()  # cycle 1: server drops underneath A
	conn.pause()  # handler B starts mid-disconnect (e.g. queued save)
	conn._clear_on_disconnect()  # cycle 2: a second drop while B is mid-save
	assert_eq(
		conn.pause_depth(), 2,
		"both handler-held pauses must survive back-to-back drops",
	)

	conn.resume()  # handler B finishes
	assert_true(conn.pause_processing, "A's pause still gates polling")
	conn.resume()  # handler A finishes
	assert_eq(conn.pause_depth(), 0)
	assert_false(conn.pause_processing, "polling resumes only after every paired resume")
	conn.free()


# ----- outbound backpressure -----


func test_outbound_backpressure_limit_rejects_payload_that_would_overflow() -> void:
	assert_false(McpConnection._would_exceed_outbound_backpressure(0, 1024))
	assert_false(
		McpConnection._would_exceed_outbound_backpressure(
			McpConnection.OUTBOUND_BUFFER_LIMIT_BYTES - 10,
			10,
		)
	)
	assert_true(
		McpConnection._would_exceed_outbound_backpressure(
			McpConnection.OUTBOUND_BUFFER_LIMIT_BYTES - 10,
			11,
		)
	)


func test_might_exceed_uses_worst_case_four_bytes_per_code_point() -> void:
	## The cheap gate must upper-bound the encoded size (<= 4 UTF-8 bytes per
	## code point) so a "safe" verdict is never wrong.
	assert_false(McpConnection._might_exceed_outbound_backpressure(0, 1024))
	# Exact quarter of the limit; the operands are ints, so int-division is
	# intended (the limit is a power of two, so it divides evenly).
	@warning_ignore("integer_division")
	var char_budget := McpConnection.OUTBOUND_BUFFER_LIMIT_BYTES / 4
	assert_false(McpConnection._might_exceed_outbound_backpressure(0, char_budget))
	assert_true(McpConnection._might_exceed_outbound_backpressure(0, char_budget + 1))


func test_might_exceed_is_conservative_relative_to_exact_check() -> void:
	## When the cheap gate says "safe" the exact byte check must agree, because
	## actual UTF-8 bytes can never exceed char_count * 4. Guarding the exact
	## encode behind this gate must not let an overflowing payload slip through.
	var near := McpConnection.OUTBOUND_BUFFER_LIMIT_BYTES - 8
	## 1 code point -> at most 4 bytes, within the 8-byte headroom -> cleared as
	## safe, and the exact check agrees for any real 1..4 byte encoding.
	assert_false(McpConnection._might_exceed_outbound_backpressure(near, 1))
	assert_false(McpConnection._would_exceed_outbound_backpressure(near, 4))
	## 3 code points -> up to 12 bytes, over the 8-byte headroom -> the gate must
	## refuse to clear it so the exact encode still runs.
	assert_true(McpConnection._might_exceed_outbound_backpressure(near, 3))


func test_backpressure_error_is_structured_and_actionable() -> void:
	var err := McpConnection._make_backpressure_error("rid-1", 100, 200)
	assert_eq(err.request_id, "rid-1")
	assert_is_error(err, ErrorCodes.INTERNAL_ERROR)
	assert_has_key(err.error, "data")
	assert_eq(err.error.data.buffered_bytes, 100)
	assert_eq(err.error.data.message_bytes, 200)
	assert_contains(err.error.message, "max_resolution")


# ----- marked batch responses: actual outbound path -----

## Capture the real _send_json serialization with only the socket I/O replaced.
## Keep _peer's native type and _send_json's two-argument signature: other
## test suites override _send_json for their own deferred-reply fixtures.
class _RecordingOutboundConnection extends McpConnection:
	var buffered_bytes: int = 0
	var sent_texts: Array[String] = []

	func _outbound_buffered_amount() -> int:
		return buffered_bytes

	func _send_peer_text(text: String) -> int:
		sent_texts.append(text)
		return OK


const _BATCH_WIRE_MARKER := "_batch_dependents_budget"
const _BATCH_WIRE_REASON := "batch_diagnostic_output_budget"
const _BATCH_WIRE_AVAILABLE := 2500


func _recording_outbound(available: int) -> _RecordingOutboundConnection:
	var conn := _RecordingOutboundConnection.new()
	track(conn)
	# This is an in-memory test; no socket is opened or connected.
	conn._connected = true
	conn._handshake_complete = true
	conn.buffered_bytes = McpConnection.OUTBOUND_BUFFER_LIMIT_BYTES - available
	return conn


func _wire_write_result(seq: int) -> Dictionary:
	var broken: Array = []
	for i in range(6):
		broken.append({"path": "res://fixture_%d.gd" % i, "line": i + 1,
			"column": null, "message": "龍\"\\\n".repeat(80)})
	return {
		"path": "res://write_%d.gd" % seq, "receipt_id": seq, "undoable": false,
		"diagnostics_scope": "this_file_and_dependents",
		"dependents_status": "partial" if seq == 0 else "checked",
		"dependents_checked": 8, "dependents_skipped": 0, "dependents_scan_complete": true,
		"dependents_broken": broken, "dependents_fixed": ["res://fixed1.gd", "res://fixed2.gd"],
		"dependents_partial_reasons": ["diagnostic_output_budget"] if seq == 0 else [],
		"dependents_results_omitted": 2 if seq == 0 else 0,
		"dependents_scanned_files": 8, "dependents_scanned_bytes": 1000,
		"dependents_before_ms": 3, "dependents_after_ms": 4,
	}


func _marked_wire_batch() -> Dictionary:
	var failure := {"code": ErrorCodes.INVALID_PARAMS, "message": "failure \"龍\"\n"}
	return {
		"_batch_dependents_budget": true,
		"request_id": "id-龍-\"\\\n", "status": "ok", "readiness": "ready", "error_watermark": 5,
		"data": {"succeeded": 3, "stopped_at": 3, "undo": true,
			"undoable": false, "rolled_back": true, "error": failure,
			"results": [
				{"command": "_ok_pure", "status": "ok", "data": {"receipt": "untouched", "undoable": false}},
				{"command": "create_script", "status": "ok", "data": _wire_write_result(0)},
				{"command": "patch_script", "status": "ok", "data": _wire_write_result(1)},
				{"command": "_fail_pure", "status": "error", "error": failure},
			],
		},
	}


func test_send_json_batch_marked_compacts_actual_wire() -> void:
	var reply := _marked_wire_batch()
	var untouched := reply.duplicate(true)
	var expected := reply.duplicate(true)
	expected.erase(_BATCH_WIRE_MARKER)
	# Normalize JSON numeric types for comparison with the actual wire.
	var normalized: Dictionary = JSON.parse_string(JSON.stringify(expected))
	var conn := _recording_outbound(_BATCH_WIRE_AVAILABLE)
	assert_true(JSON.stringify(expected).to_utf8_buffer().size() > _BATCH_WIRE_AVAILABLE,
		"fixture must actually require compaction")
	var sent_ok := conn._send_json(reply)
	assert_eq(conn.sent_texts.size(), 1, "_send_json must use the observable outbound transport seam")
	if conn.sent_texts.size() != 1:
		return
	assert_true(sent_ok)
	var text: String = conn.sent_texts[0]
	var parsed: Variant = JSON.parse_string(text)
	assert_true(parsed is Dictionary)
	if not parsed is Dictionary:
		return
	var wire: Dictionary = parsed
	assert_false(wire.has(_BATCH_WIRE_MARKER), "internal batch marker must not escape to wire")
	assert_eq(wire.get("status"), "ok", "marked batch must be compacted rather than replaced by a backpressure error")
	if wire.get("status") != "ok":
		return
	assert_true(conn.buffered_bytes + text.to_utf8_buffer().size() <= McpConnection.OUTBOUND_BUFFER_LIMIT_BYTES)
	assert_eq(reply, untouched, "sending must not mutate the caller's response")
	for key in ["request_id", "status", "readiness", "error_watermark"]:
		assert_eq(wire.get(key), normalized.get(key), key)
	assert_true(wire.get("data") is Dictionary)
	if not wire.get("data") is Dictionary:
		return
	var body: Dictionary = wire.data
	for key in ["succeeded", "stopped_at", "undo", "undoable", "rolled_back", "error"]:
		assert_eq(body.get(key), normalized.data.get(key), key)
	assert_true(body.get("results") is Array)
	if not body.get("results") is Array:
		return
	assert_eq(body.results.size(), normalized.data.results.size())
	if body.results.size() != normalized.data.results.size():
		return
	assert_eq(body.results[0], normalized.data.results[0])
	assert_eq(body.results[3], normalized.data.results[3])
	var retained_total := 0
	var removed_total := 0
	for i in range(1, 3):
		var row: Dictionary = body.results[i]
		var original_row: Dictionary = normalized.data.results[i]
		assert_eq(row.get("command"), original_row.command)
		assert_eq(row.get("status"), original_row.status)
		assert_true(row.get("data") is Dictionary)
		if not row.get("data") is Dictionary:
			return
		var d: Dictionary = row.data
		var original: Dictionary = original_row.data
		for key in original.keys():
			if key not in ["dependents_broken", "dependents_fixed", "dependents_status",
				"dependents_partial_reasons", "dependents_results_omitted"]:
				assert_eq(d.get(key), original[key], str(key))
		var retained: int = d.dependents_broken.size() + d.dependents_fixed.size()
		var removed: int = original.dependents_broken.size() + original.dependents_fixed.size() - retained
		assert_eq(int(d.dependents_results_omitted), int(original.dependents_results_omitted) + removed)
		if removed > 0:
			assert_eq(d.dependents_status, "partial")
			assert_eq(d.dependents_partial_reasons.count(_BATCH_WIRE_REASON), 1)
			retained_total += retained
			removed_total += removed
		else:
			assert_eq(d, original)
			retained_total += retained
	assert_true(removed_total > 0, "wire must have compacted diagnostic entries")
	assert_true(retained_total > 0, "fixture should retain some optional entries")


func test_send_json_batch_small_marked_and_unmarked_unchanged() -> void:
	for marked in [true, false]:
		var reply := _marked_wire_batch()
		if not marked:
			reply.erase(_BATCH_WIRE_MARKER)
		var untouched := reply.duplicate(true)
		var expected := reply.duplicate(true)
		expected.erase(_BATCH_WIRE_MARKER)
		var conn := _recording_outbound(McpConnection.OUTBOUND_BUFFER_LIMIT_BYTES)
		var sent_ok := conn._send_json(reply)
		assert_eq(conn.sent_texts.size(), 1, "actual outbound transport seam")
		if conn.sent_texts.size() != 1:
			return
		assert_true(sent_ok)
		assert_eq(conn.sent_texts[0], JSON.stringify(expected))
		assert_eq(reply, untouched)


func _assert_batch_wire_backpressure(reply: Dictionary, available: int) -> void:
	var untouched := reply.duplicate(true)
	var conn := _recording_outbound(available)
	var sent_ok := conn._send_json(reply)
	assert_eq(conn.sent_texts.size(), 1, "only the existing compact backpressure error may be sent")
	if conn.sent_texts.size() != 1:
		return
	assert_true(sent_ok)
	var text: String = conn.sent_texts[0]
	assert_true(conn.buffered_bytes + text.to_utf8_buffer().size() <= McpConnection.OUTBOUND_BUFFER_LIMIT_BYTES)
	var parsed: Variant = JSON.parse_string(text)
	assert_true(parsed is Dictionary)
	if not parsed is Dictionary:
		return
	assert_false(parsed.has(_BATCH_WIRE_MARKER))
	assert_eq(parsed.get("request_id"), reply.request_id)
	assert_eq(parsed.get("status"), "error")
	assert_is_error(parsed, ErrorCodes.INTERNAL_ERROR)
	assert_eq(int(parsed.error.data.buffered_bytes), conn.buffered_bytes)
	assert_true(int(parsed.error.data.message_bytes) > available)
	assert_eq(reply, untouched)


func test_send_json_batch_unmarked_overflow_keeps_existing_backpressure() -> void:
	var reply := _marked_wire_batch()
	reply.erase(_BATCH_WIRE_MARKER)
	assert_true(JSON.stringify(reply).to_utf8_buffer().size() > _BATCH_WIRE_AVAILABLE)
	_assert_batch_wire_backpressure(reply, _BATCH_WIRE_AVAILABLE)


func test_send_json_batch_marked_irreducible_keeps_existing_backpressure() -> void:
	var reply := _marked_wire_batch()
	# Non-diagnostic receipt data alone exceeds headroom; compaction must not
	# erase it just to make the successful response appear deliverable.
	reply.data.results[0].data["blob"] = "x".repeat(_BATCH_WIRE_AVAILABLE + 16)
	_assert_batch_wire_backpressure(reply, _BATCH_WIRE_AVAILABLE)


# ----- inbound packet drain cap (audit-v2 #12 / issue #356) -----


## Duck-typed stand-in for `WebSocketPeer` exposing only the two methods
## `_drain_inbound_packets` calls. Lets tests queue arbitrary packet counts
## without spinning up a real WebSocket pair.
class _FakeWebSocketPeer extends RefCounted:
	var _packets: Array[PackedByteArray] = []

	func get_available_packet_count() -> int:
		return _packets.size()

	func get_packet() -> PackedByteArray:
		if _packets.is_empty():
			return PackedByteArray()
		return _packets.pop_front()

	func queue_message(s: String) -> void:
		_packets.append(s.to_utf8_buffer())


## A harmless post-auth runtime extension frame; no dispatcher side effects.
const _DRAIN_TEST_MSG := '{"type":"runtime_notice"}'


func _make_drain_test_connection() -> McpConnection:
	var conn := McpConnection.new()
	conn._handshake_complete = true
	return conn


func test_drain_caps_at_PACKET_DRAIN_CAP_PER_TICK() -> void:
	## Pre-fix, the inline `while peer.get_available_packet_count() > 0`
	## drain had no upper bound — a flooding peer or fast batch could
	## blow the documented 4ms _process budget. Now the loop hard-caps
	## at PACKET_DRAIN_CAP_PER_TICK and spills the rest to the next tick.
	var conn := _make_drain_test_connection()
	var peer := _FakeWebSocketPeer.new()
	for i in range(McpConnection.PACKET_DRAIN_CAP_PER_TICK + 5):
		peer.queue_message(_DRAIN_TEST_MSG)

	var result := conn._drain_inbound_packets(peer)

	assert_eq(
		result["drained"],
		McpConnection.PACKET_DRAIN_CAP_PER_TICK,
		"drained exactly the per-tick cap",
	)
	assert_eq(result["spilled"], 5, "spilled = queue_size - cap")
	assert_eq(peer.get_available_packet_count(), 5, "5 packets remain on the peer for next tick")
	assert_eq(conn._packet_spillover_total, 5, "spill counter incremented by spillover")
	conn.free()


func test_drain_below_cap_does_not_increment_spillover() -> void:
	## Normal traffic: a handful of packets all drain in one tick, no
	## spillover, counter stays at zero.
	var conn := _make_drain_test_connection()
	var peer := _FakeWebSocketPeer.new()
	for i in range(5):
		peer.queue_message(_DRAIN_TEST_MSG)

	var result := conn._drain_inbound_packets(peer)

	assert_eq(result["drained"], 5)
	assert_eq(result["spilled"], 0, "no spillover under the cap")
	assert_eq(peer.get_available_packet_count(), 0, "queue fully drained")
	assert_eq(conn._packet_spillover_total, 0, "counter stays at 0 when no spillover")
	conn.free()


func test_drain_at_exactly_cap_does_not_log_or_count_spillover() -> void:
	## Boundary: exactly cap packets queued, all drain in one tick. The
	## drain hit the cap but nothing remains on the peer — that's NOT a
	## flood signal and must not log or bump the counter.
	var conn := _make_drain_test_connection()
	var peer := _FakeWebSocketPeer.new()
	for i in range(McpConnection.PACKET_DRAIN_CAP_PER_TICK):
		peer.queue_message(_DRAIN_TEST_MSG)

	var result := conn._drain_inbound_packets(peer)

	assert_eq(result["drained"], McpConnection.PACKET_DRAIN_CAP_PER_TICK)
	assert_eq(result["spilled"], 0, "exactly cap == nothing left to spill")
	assert_eq(conn._packet_spillover_total, 0, "boundary case must not flag spillover")
	conn.free()


func test_drain_spillover_accumulates_across_ticks() -> void:
	## A sustained flood is multiple consecutive ticks each spilling. The
	## cumulative counter grows tick-over-tick so `logs_read` operators
	## can see the flood pattern, not just a single line.
	var conn := _make_drain_test_connection()
	var peer := _FakeWebSocketPeer.new()

	# Tick 1: cap+10 queued → drain cap, 10 spilled.
	for i in range(McpConnection.PACKET_DRAIN_CAP_PER_TICK + 10):
		peer.queue_message(_DRAIN_TEST_MSG)
	conn._drain_inbound_packets(peer)
	assert_eq(conn._packet_spillover_total, 10, "tick 1: 10 spilled")

	# Tick 2: 10 already on peer (from tick 1's spillover) + cap-9 fresh
	# queued = cap+1 total → drain cap, 1 spilled.
	for i in range(McpConnection.PACKET_DRAIN_CAP_PER_TICK - 9):
		peer.queue_message(_DRAIN_TEST_MSG)
	conn._drain_inbound_packets(peer)
	assert_eq(
		conn._packet_spillover_total,
		11,
		"tick 2: counter grows by tick-2's spillover (1), not reset",
	)
	conn.free()


func test_drain_logs_spillover_line_when_cap_hit_and_packets_remain() -> void:
	## The issue's "Fix shape" calls out observability: flood patterns
	## must surface in `logs_read`. Pin the log emission so a future
	## refactor can't silently drop it.
	var conn := _make_drain_test_connection()
	conn.log_buffer = McpLogBuffer.new()
	var peer := _FakeWebSocketPeer.new()
	for i in range(McpConnection.PACKET_DRAIN_CAP_PER_TICK + 7):
		peer.queue_message(_DRAIN_TEST_MSG)

	conn._drain_inbound_packets(peer)

	# `conn.log_buffer` is declared as untyped on McpConnection (the field's
	# initial value is null), so the inferred return type of `.get_recent`
	# is Variant. Annotate explicitly — `:=` raises a parse error otherwise.
	var lines: Array = conn.log_buffer.get_recent(50)
	var matched := false
	for line in lines:
		var s := str(line)
		if s.find("[backpressure] inbound drain capped") >= 0:
			assert_contains(s, "%d/tick" % McpConnection.PACKET_DRAIN_CAP_PER_TICK)
			assert_contains(s, "7 packets spilled")
			assert_contains(s, "cumulative 7")
			matched = true
			break
	assert_true(matched, "expected a [backpressure] log line carrying the spillover counts")
	conn.free()


func test_drain_does_not_log_when_below_cap() -> void:
	## Counterpart guard: normal traffic must NOT emit the backpressure
	## line. A noisy false-positive would train operators to ignore the
	## one signal that actually means flood.
	var conn := _make_drain_test_connection()
	conn.log_buffer = McpLogBuffer.new()
	var peer := _FakeWebSocketPeer.new()
	for i in range(5):
		peer.queue_message(_DRAIN_TEST_MSG)

	conn._drain_inbound_packets(peer)

	# Use a single boolean + outer assertion so an empty buffer still
	# fires one assertion (otherwise McpTestSuite's zero-assertion guard
	# would flag this as a skipped test).
	var lines: Array = conn.log_buffer.get_recent(50)
	var saw_backpressure := false
	for line in lines:
		if str(line).find("[backpressure]") >= 0:
			saw_backpressure = true
			break
	assert_false(
		saw_backpressure,
		"normal-traffic frame must not emit a backpressure log line",
	)
	conn.free()


func test_drain_does_not_log_at_exact_cap_with_empty_queue() -> void:
	## Boundary: drained == cap and the peer is empty. The drain *hit*
	## the cap but nothing remains to spill — this isn't a flood signal
	## and must not produce a log line.
	var conn := _make_drain_test_connection()
	conn.log_buffer = McpLogBuffer.new()
	var peer := _FakeWebSocketPeer.new()
	for i in range(McpConnection.PACKET_DRAIN_CAP_PER_TICK):
		peer.queue_message(_DRAIN_TEST_MSG)

	conn._drain_inbound_packets(peer)

	var lines: Array = conn.log_buffer.get_recent(50)
	var saw_backpressure := false
	for line in lines:
		if str(line).find("[backpressure]") >= 0:
			saw_backpressure = true
			break
	assert_false(
		saw_backpressure,
		"drain hitting cap exactly with empty queue is not a flood signal",
	)
	conn.free()


func test_clear_on_disconnect_resets_spillover_counter() -> void:
	## A new connection starts with a clean spillover history — the
	## previous connection's flood shouldn't pollute the new baseline.
	var conn := _make_drain_test_connection()
	var peer := _FakeWebSocketPeer.new()
	for i in range(McpConnection.PACKET_DRAIN_CAP_PER_TICK + 3):
		peer.queue_message(_DRAIN_TEST_MSG)
	conn._drain_inbound_packets(peer)
	assert_eq(conn._packet_spillover_total, 3, "precondition: counter populated")

	conn._clear_on_disconnect()

	assert_eq(conn._packet_spillover_total, 0, "disconnect must reset the spillover counter")
	conn.free()


# ----- inbound command-frame validation -----

func _make_conn_with_dispatcher() -> Array:
	var conn := McpConnection.new()
	conn._handshake_complete = true
	var dispatcher := McpDispatcher.new(McpLogBuffer.new())
	dispatcher.mcp_logging = false
	conn.dispatcher = dispatcher
	return [conn, dispatcher]


func test_handle_message_enqueues_well_formed_command_frame() -> void:
	var pair := _make_conn_with_dispatcher()
	var conn: McpConnection = pair[0]
	var dispatcher: McpDispatcher = pair[1]
	conn._handle_message('{"request_id": "r1", "command": "noop", "params": {}}')
	conn._handle_message('{"request_id": "r2", "command": "noop"}')
	assert_eq(dispatcher._command_queue.size(), 2,
		"well-formed frames (params optional) must be enqueued")
	conn.free()


func test_handle_message_drops_non_string_request_id() -> void:
	var pair := _make_conn_with_dispatcher()
	var conn: McpConnection = pair[0]
	var dispatcher: McpDispatcher = pair[1]
	conn._handle_message('{"request_id": 5, "command": "noop", "params": {}}')
	assert_eq(dispatcher._command_queue.size(), 0,
		"a non-String request_id would wedge the dispatcher's typed cast")
	conn.free()


func test_handle_message_drops_non_string_command() -> void:
	var pair := _make_conn_with_dispatcher()
	var conn: McpConnection = pair[0]
	var dispatcher: McpDispatcher = pair[1]
	conn._handle_message('{"request_id": "r1", "command": {"nested": true}}')
	assert_eq(dispatcher._command_queue.size(), 0,
		"a non-String command would wedge the dispatcher's typed cast")
	conn.free()


func test_handle_message_drops_non_dict_params() -> void:
	var pair := _make_conn_with_dispatcher()
	var conn: McpConnection = pair[0]
	var dispatcher: McpDispatcher = pair[1]
	conn._handle_message('{"request_id": "r1", "command": "noop", "params": [1, 2]}')
	conn._handle_message('{"request_id": "r2", "command": "noop", "params": "str"}')
	assert_eq(dispatcher._command_queue.size(), 0,
		"non-Dictionary params would wedge the dispatcher's typed cast")
	conn.free()
