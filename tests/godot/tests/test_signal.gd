@tool
extends McpTestSuite

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")

const SignalHandler := preload("res://addons/godot_ai/handlers/signal_handler.gd")

## Tests for SignalHandler — signal listing, connecting, and disconnecting.

var _handler: SignalHandler
var _undo_redo: EditorUndoRedoManager


func suite_name() -> String:
	return "signal"


func suite_setup(ctx: Dictionary) -> void:
	_undo_redo = ctx.get("undo_redo")
	_handler = SignalHandler.new(_undo_redo)


# ----- list_signals -----

func test_list_signals_returns_signals() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var path := "/" + scene_root.name
	var result := _handler.list_signals({"path": path})
	assert_has_key(result, "data")
	assert_has_key(result.data, "signals")
	assert_has_key(result.data, "signal_count")
	assert_gt(result.data.signal_count, 0, "Root node should have signals")


func test_list_signals_missing_path() -> void:
	var result := _handler.list_signals({})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)


func test_list_signals_unknown_node() -> void:
	var result := _handler.list_signals({"path": "/NonExistentNode"})
	assert_is_error(result)


func test_list_signals_no_scene() -> void:
	## If no scene is open this should report EDITOR_NOT_READY.
	## We can't easily test this in-editor since a scene is always open,
	## so just verify the path validation works.
	var result := _handler.list_signals({"path": "/BogusRoot/BogusChild"})
	assert_is_error(result)


func test_list_signals_hides_editor_internal_connections_by_default() -> void:
	## Bug #213: SceneTreeEditor observers connect to every scene node and
	## previously surfaced as user-authored connections. Default filter
	## drops connections whose target is outside the edited scene tree.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var path := "/" + scene_root.name
	var result := _handler.list_signals({"path": path})
	assert_has_key(result, "data")
	assert_has_key(result.data, "connections")
	assert_has_key(result.data, "editor_connection_count")
	for conn in result.data.connections:
		var target_path: String = conn.target
		assert_false(target_path.contains("SceneTreeEditor"),
			"Editor-internal SceneTreeEditor connection leaked into default list: %s" % target_path)
		assert_false(target_path.contains("DockSlot"),
			"Editor-internal dock connection leaked into default list: %s" % target_path)


func test_list_signals_include_editor_surfaces_internal_connections() -> void:
	## Opt-in flag returns the editor-side connections that the default
	## filter hides. On a real editor scene there's almost always at least
	## one — assert the include_editor count is >= the default count.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var path := "/" + scene_root.name
	var default_result := _handler.list_signals({"path": path})
	var full_result := _handler.list_signals({"path": path, "include_editor": true})
	assert_has_key(full_result, "data")
	assert_true(full_result.data.connection_count >= default_result.data.connection_count,
		"include_editor should not hide any user connections")


func test_is_editor_internal_target_keeps_autoload_targets() -> void:
	## Bug #213 review: autoload singletons live under /root/<Name>, which
	## is outside the edited scene tree, so a naive "outside scene_root"
	## filter would also hide legitimate connections to autoloads. The
	## ``autoload/<name>`` ProjectSetting whitelist must keep them visible.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return

	## Inject a fake autoload entry and a Node sitting where an autoload
	## would live (parented under a freestanding Node so we don't touch the
	## edited scene). The Node's ``name`` matches the autoload key.
	var setting_key := "autoload/_TestAutoloadFilter"
	var had_before := ProjectSettings.has_setting(setting_key)
	var before_value: Variant = ProjectSettings.get_setting(setting_key) if had_before else null
	ProjectSettings.set_setting(setting_key, "*res://tests/does_not_exist.gd")

	var fake_autoload := Node.new()
	fake_autoload.name = "_TestAutoloadFilter"
	var unrelated_target := Node.new()
	unrelated_target.name = "_NotAnAutoload"
	## Don't add to tree — the helper only needs the Node + a name + the
	## ProjectSettings entry to classify it.

	assert_false(_handler._is_editor_internal_target(fake_autoload, scene_root),
		"Autoload-named node should NOT be classified as editor-internal")
	assert_true(_handler._is_editor_internal_target(unrelated_target, scene_root),
		"Non-autoload node outside the edited scene SHOULD be editor-internal")

	fake_autoload.free()
	unrelated_target.free()
	if had_before:
		ProjectSettings.set_setting(setting_key, before_value)
	else:
		ProjectSettings.set_setting(setting_key, null)


func test_is_editor_internal_target_keeps_autoload_descendants() -> void:
	## Copilot review on #222: the previous filter only allowed autoload
	## *roots*. Connections targeting a node *under* an autoload (e.g.
	## /root/MyAutoload/Child) were misclassified as editor-internal and
	## hidden from list_signals. Exercise the detached parent-chain
	## fallback used by the helper when the fixture isn't reachable from
	## /root — the real production path (in-tree autoloads with
	## /root/<Name>/... paths) is exercised by the underlying
	## ProjectSettings + Node.get_path() machinery.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return

	var setting_key := "autoload/_TestAutoloadDescendants"
	var had_before := ProjectSettings.has_setting(setting_key)
	var before_value: Variant = ProjectSettings.get_setting(setting_key) if had_before else null
	ProjectSettings.set_setting(setting_key, "*res://tests/does_not_exist.gd")

	## Detached fixture: child whose parent name matches the autoload key.
	var fake_parent := Node.new()
	fake_parent.name = "_TestAutoloadDescendants"
	var detached_child := Node.new()
	detached_child.name = "Child"
	var detached_grandchild := Node.new()
	detached_grandchild.name = "GrandChild"
	fake_parent.add_child(detached_child)
	detached_child.add_child(detached_grandchild)

	## Sanity-check the fixture before exercising the helper, so a setup
	## regression doesn't masquerade as a logic bug.
	assert_true(ProjectSettings.has_setting(setting_key),
		"setup: autoload setting should be present after set_setting")
	assert_eq(detached_child.get_parent(), fake_parent,
		"setup: detached_child.get_parent() should be fake_parent")

	assert_false(_handler._is_editor_internal_target(detached_child, scene_root),
		"Direct autoload child should NOT be classified as editor-internal")
	assert_false(_handler._is_editor_internal_target(detached_grandchild, scene_root),
		"Deeper autoload descendant should NOT be classified as editor-internal")

	fake_parent.free()
	if had_before:
		ProjectSettings.set_setting(setting_key, before_value)
	else:
		ProjectSettings.set_setting(setting_key, null)


func test_format_target_path_uses_absolute_for_non_descendants() -> void:
	## Copilot review on #222: when list_signals surfaces a connection
	## targeting a non-descendant (e.g. an autoload subtree) the previous
	## McpScenePath.from_node() output was a scene-relative path with ``..``
	## segments like ``/Main/../../root/MyAutoload/Child`` — unparseable for
	## agents and not round-trippable through scene-path resolution. The
	## new formatter emits the canonical absolute SceneTree path for
	## non-descendants instead.
	##
	## We use the editor's own base Control as a guaranteed-in-tree node
	## that lives outside the edited scene; mutating /root from a test is
	## fragile in editor context, so we read from existing tree nodes only.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var base := EditorInterface.get_base_control()
	if base == null or not base.is_inside_tree():
		skip("Editor base control not available")
		return
	if scene_root.is_ancestor_of(base):
		skip("base control is inside edited scene — fixture invalid")
		return

	var formatted := SignalHandler._format_target_path(base, scene_root)
	assert_eq(formatted, str(base.get_path()),
		"Non-descendant in-tree target should serialize as its absolute SceneTree path, got: %s" % formatted)
	assert_true(formatted.begins_with("/root/"),
		"Absolute SceneTree path should start with /root/, got: %s" % formatted)
	assert_false(formatted.contains(".."),
		"Formatted target path must not contain '..' segments: %s" % formatted)


# ----- connect_signal -----

func test_connect_signal_missing_params() -> void:
	var result := _handler.connect_signal({})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)

	result = _handler.connect_signal({"path": "/Main"})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)

	result = _handler.connect_signal({"path": "/Main", "signal": "ready"})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)

	result = _handler.connect_signal({"path": "/Main", "signal": "ready", "target": "/Main"})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)


func test_connect_signal_unknown_source() -> void:
	var result := _handler.connect_signal({
		"path": "/NoSuchNode",
		"signal": "ready",
		"target": "/Main",
		"method": "_ready",
	})
	assert_is_error(result)


# ----- disconnect_signal -----

func test_disconnect_signal_missing_params() -> void:
	var result := _handler.disconnect_signal({})
	assert_is_error(result, ErrorCodes.MISSING_REQUIRED_PARAM)


func test_disconnect_signal_not_connected() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var path := "/" + scene_root.name
	var result := _handler.disconnect_signal({
		"path": path,
		"signal": "ready",
		"target": path,
		"method": "_nonexistent_method",
	})
	assert_is_error(result)


# ----- Friction fix: autoload resolution -----

func test_connect_signal_autoload_not_found() -> void:
	# An autoload name that doesn't exist should produce a clear error.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	var result := _handler.connect_signal({
		"path": "NonExistentAutoload",
		"signal": "ready",
		"target": "/" + scene_root.name,
		"method": "queue_free",
	})
	assert_is_error(result)
	assert_contains(result.error.message, "not found")


func test_connect_signal_declared_but_uninstantiated_autoload() -> void:
	# An autoload declared in ProjectSettings but not instantiated at editor
	# time (the common case) should produce a specific error that points the
	# user at the right workaround, not a generic "not found".
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return
	# Inject a fake autoload entry pointing to a script path that isn't loaded.
	# We don't actually register it with the editor — just set the setting so
	# our resolver's declared-but-uninstantiated branch fires.
	var setting_key := "autoload/TestGhostAutoload"
	var had_before := ProjectSettings.has_setting(setting_key)
	var before_value: Variant = ProjectSettings.get_setting(setting_key) if had_before else null
	ProjectSettings.set_setting(setting_key, "*res://tests/does_not_exist.gd")

	var result := _handler.connect_signal({
		"path": "TestGhostAutoload",
		"signal": "ready",
		"target": "/" + scene_root.name,
		"method": "queue_free",
	})
	assert_is_error(result)
	# Error should mention "autoload" and guidance (@onready or runtime).
	assert_contains(result.error.message, "autoload")
	assert_contains(result.error.message, "runtime")

	# Cleanup — restore previous setting state.
	if had_before:
		ProjectSettings.set_setting(setting_key, before_value)
	else:
		ProjectSettings.set_setting(setting_key, null)


# ----- connections persist into the packed scene (CONNECT_PERSIST) -----

func test_connect_signal_persists_in_packed_scene() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return

	# Two scene-owned nodes so the connection is eligible to serialize.
	var src := Node.new()
	src.name = "_McpTestSigSrc"
	scene_root.add_child(src)
	src.owner = scene_root
	var tgt := Node.new()
	tgt.name = "_McpTestSigTgt"
	scene_root.add_child(tgt)
	tgt.owner = scene_root

	# Baseline AFTER adding the nodes but BEFORE connecting, so a pre-existing
	# [connection] in main.tscn can't mask a missing CONNECT_PERSIST flag.
	var baseline := PackedScene.new()
	assert_eq(baseline.pack(scene_root), OK, "baseline pack should succeed")
	var before: int = baseline.get_state().get_connection_count()

	var result := _handler.connect_signal({
		"path": "/%s/_McpTestSigSrc" % scene_root.name,
		"signal": "ready",
		"target": "/%s/_McpTestSigTgt" % scene_root.name,
		"method": "queue_free",
	})
	assert_has_key(result, "data")

	# The CONNECT_PERSIST flag is what makes the connection serialize.
	var packed := PackedScene.new()
	assert_eq(packed.pack(scene_root), OK, "pack should succeed")
	assert_gt(packed.get_state().get_connection_count(), before,
		"CONNECT_PERSIST connection must serialize into the packed scene")

	# Revert the connection, then free the manually-created nodes (this suite
	# frees scene nodes directly — there is no track() helper).
	assert_true(editor_undo(_undo_redo), "undo connect should succeed")
	src.free()
	tgt.free()


func test_disconnect_undo_restores_persistent_connection() -> void:
	# Symmetry with connect: undoing an MCP disconnect re-connects via the undo
	# callable, which must also carry CONNECT_PERSIST — else the restored
	# connection is runtime-only and silently dropped on the next save.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return

	var src := Node.new()
	src.name = "_McpTestSigSrc2"
	scene_root.add_child(src)
	src.owner = scene_root
	var tgt := Node.new()
	tgt.name = "_McpTestSigTgt2"
	scene_root.add_child(tgt)
	tgt.owner = scene_root

	var baseline := PackedScene.new()
	assert_eq(baseline.pack(scene_root), OK, "baseline pack should succeed")
	var before: int = baseline.get_state().get_connection_count()

	var src_path := "/%s/_McpTestSigSrc2" % scene_root.name
	var tgt_path := "/%s/_McpTestSigTgt2" % scene_root.name
	assert_has_key(_handler.connect_signal({
		"path": src_path, "signal": "ready", "target": tgt_path, "method": "queue_free",
	}), "data")
	assert_has_key(_handler.disconnect_signal({
		"path": src_path, "signal": "ready", "target": tgt_path, "method": "queue_free",
	}), "data")

	# Undo the disconnect -> the undo callable re-connects the signal.
	assert_true(editor_undo(_undo_redo), "undo disconnect should succeed")

	# The re-established connection must serialize (CONNECT_PERSIST).
	var packed := PackedScene.new()
	assert_eq(packed.pack(scene_root), OK, "pack should succeed")
	assert_gt(packed.get_state().get_connection_count(), before,
		"connection restored by undo-of-disconnect must be CONNECT_PERSIST")

	# Cleanup: unwind the connect action too, then free the nodes.
	assert_true(editor_undo(_undo_redo), "undo connect should succeed")
	src.free()
	tgt.free()


func test_disconnect_undo_preserves_runtime_only_connection() -> void:
	# CodeRabbit #584: undo-of-disconnect must restore the connection's ORIGINAL
	# flags, not unconditionally force CONNECT_PERSIST. A runtime-only (flags == 0)
	# connection that is MCP-disconnected and then undone must come back
	# runtime-only — promoting it to persistent would make it silently serialize
	# into the scene on the next save. Paired with
	# test_disconnect_undo_restores_persistent_connection (which pins the
	# CONNECT_PERSIST case from the other side), this forces the undo to restore
	# the *actual* prior flags rather than a hardcoded constant.
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return

	var src := Node.new()
	src.name = "_McpTestSigSrc3"
	scene_root.add_child(src)
	src.owner = scene_root
	var tgt := Node.new()
	tgt.name = "_McpTestSigTgt3"
	scene_root.add_child(tgt)
	tgt.owner = scene_root

	# A runtime-only connection (flags == 0), made directly — NOT via the MCP
	# connect_signal, which would tag it CONNECT_PERSIST.
	var callable := Callable(tgt, "queue_free")
	assert_eq(src.connect("ready", callable), OK, "setup: runtime connect should succeed")

	var src_path := "/%s/_McpTestSigSrc3" % scene_root.name
	var tgt_path := "/%s/_McpTestSigTgt3" % scene_root.name
	assert_has_key(_handler.disconnect_signal({
		"path": src_path, "signal": "ready", "target": tgt_path, "method": "queue_free",
	}), "data")

	# Undo the disconnect -> the undo callable re-connects the signal.
	assert_true(editor_undo(_undo_redo), "undo disconnect should succeed")
	assert_true(src.is_connected("ready", callable),
		"undo-of-disconnect should restore the connection")

	# The restored connection must keep its ORIGINAL runtime-only flags (0),
	# not be promoted to CONNECT_PERSIST.
	var restored_flags := -1
	for conn in src.get_signal_connection_list("ready"):
		if conn.get("callable", Callable()) == callable:
			restored_flags = int(conn.get("flags", -1))
			break
	assert_eq(restored_flags, 0,
		"undo must restore original runtime-only flags, not force CONNECT_PERSIST (got %d)" % restored_flags)

	# Cleanup: drop the restored connection, free the nodes.
	if src.is_connected("ready", callable):
		src.disconnect("ready", callable)
	src.free()
	tgt.free()


func _assert_connection(event: Signal, expected: Callable, flags: int) -> void:
	# is_connected() alone also accepts a plain callable for a wrapped one.
	for conn in event.get_connections():
		var actual: Callable = conn.callable
		if actual.get_object() != expected.get_object() or actual.get_method() != expected.get_method():
			continue
		assert_eq(actual.get_bound_arguments(), expected.get_bound_arguments())
		assert_eq(actual.get_unbound_arguments_count(), expected.get_unbound_arguments_count())
		assert_eq(actual, expected)
		assert_eq(conn.flags, flags)
		return
	assert_true(false, "Missing connection to %s" % expected)


func test_find_connection_rejects_ambiguous_binds_but_prefers_exact_match() -> void:
	# Godot treats these binds as the same connection, so supply the rows directly.
	var requested := Callable(track(Label.new()), "set_text")
	var connections: Array[Dictionary] = [
		{"callable": requested.bind("first"), "flags": 0},
		{"callable": requested.bind("second"), "flags": Object.CONNECT_PERSIST},
	]
	assert_true(SignalHandler._find_connection(connections, requested).is_empty())

	var exact := {"callable": requested, "flags": Object.CONNECT_ONE_SHOT}
	connections.append(exact)
	assert_eq(SignalHandler._find_connection(connections, requested), exact)


func test_disconnect_undo_restores_bound_connection() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return

	var button := Button.new()
	var label := Label.new()
	var other := Label.new()
	var source_path := _add_control("_McpTestStart", button)
	var target_path := _add_control("_McpTestStatus", label)
	_add_control("_McpTestOther", other)

	# Put another target with the same method first to catch method-only matches.
	var unrelated := Callable(other, "set_text").bind("other")
	assert_eq(button.pressed.connect(unrelated), OK)
	_assert_connection(button.pressed, unrelated, 0)
	var baseline := PackedScene.new()
	assert_eq(baseline.pack(scene_root), OK)
	var before := baseline.get_state().get_connection_count()

	var bound := Callable(label, "set_text").bind("saved")
	assert_eq(button.pressed.connect(bound, Object.CONNECT_PERSIST), OK)
	_assert_connection(button.pressed, bound, Object.CONNECT_PERSIST)
	var result := _handler.disconnect_signal({
		"path": source_path, "signal": "pressed", "target": target_path, "method": "set_text",
	})
	assert_eq(result.get("data", {}), {
		"source": source_path, "signal": "pressed", "target": target_path,
		"method": "set_text", "undoable": true,
	})
	if not result.has("data"):
		return
	assert_false(button.pressed.is_connected(bound))
	_assert_connection(button.pressed, unrelated, 0)

	assert_true(editor_undo(_undo_redo), "undo disconnect should succeed")
	_assert_connection(button.pressed, bound, Object.CONNECT_PERSIST)
	_assert_connection(button.pressed, unrelated, 0)

	var packed := PackedScene.new()
	assert_eq(packed.pack(scene_root), OK)
	assert_eq(packed.get_state().get_connection_count(), before + 1)
	var copy := track(packed.instantiate()) as Node
	var saved_button := copy.get_node("_McpTestStart") as Button
	var saved_label := copy.get_node("_McpTestStatus") as Label
	assert_eq(saved_label.text, "")
	saved_button.pressed.emit()
	assert_eq(saved_label.text, "saved")

	assert_true(editor_redo(_undo_redo), "redo disconnect should succeed")
	assert_false(button.pressed.is_connected(bound))
	_assert_connection(button.pressed, unrelated, 0)
	assert_true(editor_undo(_undo_redo), "cleanup should undo the disconnect")


func test_disconnect_undo_restores_runtime_only_unbind() -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		skip("No scene root — is a scene open?")
		return

	var button := Button.new()
	var label := Label.new()
	var source_path := _add_control("_McpTestToggle", button)
	var target_path := _add_control("_McpTestIndicator", label)
	var unbound := Callable(label, "hide").unbind(1)
	assert_eq(button.toggled.connect(unbound), OK)
	_assert_connection(button.toggled, unbound, 0)

	var result := _handler.disconnect_signal({
		"path": source_path, "signal": "toggled", "target": target_path, "method": "hide",
	})
	assert_true(result.get("data", {}).get("undoable", false))
	if not result.has("data"):
		return
	assert_false(button.toggled.is_connected(unbound))
	assert_true(editor_undo(_undo_redo), "undo disconnect should succeed")
	_assert_connection(button.toggled, unbound, 0)
	assert_true(editor_redo(_undo_redo), "redo disconnect should succeed")
	assert_false(button.toggled.is_connected(unbound))
	assert_true(editor_undo(_undo_redo), "cleanup should undo the disconnect")


func test_list_signals_rejects_non_string_path() -> void:
	## Parity with connect/disconnect: the typed `path: String` local used
	## to hard-error on a non-string, crashing the handler mid-call.
	var result := _handler.list_signals({"path": 5})
	assert_is_error(result, ErrorCodes.WRONG_TYPE)
	assert_contains(result.error.message, "path")
	assert_contains(result.error.message, "int",
		"require_string reports the offending param's got-type")
