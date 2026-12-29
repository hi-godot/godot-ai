@tool
extends EditorPlugin

func _enter_tree() -> void:
    call_deferred("_probe")

func _stop(code: int, msg: Dictionary) -> void:
    var out := FileAccess.open("res://probe-result.json", FileAccess.WRITE)
    if out != null:
        out.store_string(JSON.stringify(msg, "  "))
        out.close()
    print("CLEANBASE_QA ", JSON.stringify(msg))
    get_tree().quit(code)

func _matches(base: Node, shortcut: Shortcut) -> Array:
    var out := []
    for button: MenuButton in base.find_children("*", "MenuButton", true, false):
        var menu := button.get_popup()
        for idx in menu.item_count:
            if menu.get_item_shortcut(idx) == shortcut:
                out.append({"menu": menu, "idx": idx})
    return out

func _probe() -> void:
    var deadline := Time.get_ticks_msec() + 40000
    for _i in range(8):
        await get_tree().process_frame
    while EditorInterface.get_resource_filesystem().is_scanning() and Time.get_ticks_msec() < deadline:
        await get_tree().process_frame
    var plugins: Variant = ProjectSettings.get_setting("editor_plugins/enabled", PackedStringArray())
    if not (plugins.size() == 1 and plugins[0] == "res://addons/probe/plugin.cfg") or EditorInterface.is_plugin_enabled("godot_ai"):
        _stop(2, {"error":"unexpected enabled plugins"})
        return
    var kind := str(ProjectSettings.get_setting("probe/kind", ""))
    if EditorInterface.get_edited_scene_root() == null:
        EditorInterface.open_scene_from_path("res://fixture.tscn")
    EditorInterface.set_main_screen_editor("2D")
    for _i in range(35):
        await get_tree().process_frame
    var base := EditorInterface.get_base_control()
    var shortcut := EditorInterface.get_editor_settings().get_shortcut("canvas_item_editor/preview_canvas_scale")
    var hd: Variant = load("res://addons/godot_ai/handlers/editor_handler.gd")
    if shortcut == null or base == null or hd == null or not hd.can_instantiate() or EditorInterface.get_edited_scene_root() == null:
        _stop(2, {"error":"scene, shortcut or actual handler unavailable"})
        return
    var matches := _matches(base, shortcut)
    if matches.size() != 1:
        _stop(2, {"error":"need exactly one native menu match","count":matches.size()})
        return
    var menu := matches[0].menu as PopupMenu
    var idx := int(matches[0].idx)
    var initial := menu.is_item_checked(idx)
    var h: Variant = hd.new(null)
    var result := {"variant":kind,"engine":Engine.get_version_info().string,"only_fixture_plugin_enabled":true,"initial_checked":initial,"cases":[]}
    var ok := kind in ["baseline","candidate"]
    for state: bool in [initial, not initial]:
        if menu.is_item_checked(idx) != state:
            menu.emit_signal("id_pressed", menu.get_item_id(idx))
            await get_tree().process_frame
        var observed: Variant = h._editor_previews_2d_canvas_scale()
        var snap: Dictionary = h._take_viewport_2d_screenshot("Layer/Target", 640)
        var row := {"expected_checked":state,"actual_checked":menu.is_item_checked(idx),"handler_checked":observed,"error":snap.get("error", {}),"png":false}
        var payload := str(snap.get("data",{}).get("image_base64",""))
        if not payload.is_empty():
            var im := Image.new()
            if im.load_png_from_buffer(Marshalls.base64_to_raw(payload)) == OK and not im.is_empty():
                var fn := "shot-%s.png" % ("on" if state else "off")
                row.png = im.save_png("res://" + fn) == OK
                row.width = im.get_width()
                row.height = im.get_height()
        var unit := is_equal_approx((EditorInterface.get_edited_scene_root().get_node("Layer") as CanvasLayer).follow_viewport_scale, 1.0)
        var major_minor := str(Engine.get_version_info().major) + "." + str(Engine.get_version_info().minor)
        row.unit_scale = unit
        var expected_legacy_lookup_failure := kind == "baseline" and major_minor == "4.8"
        if expected_legacy_lookup_failure:
            ok = ok and observed == null
        else:
            ok = ok and observed is bool and observed == state
        if not unit and expected_legacy_lookup_failure:
            ok = ok and "Cannot determine" in str(row.error) and not row.png
        else:
            ok = ok and row.png and str(snap.get("data",{}).get("view_target","")).ends_with("Layer/Target")
        ok = ok and menu.is_item_checked(idx) == state
        result.cases.append(row)
    if menu.is_item_checked(idx) != initial:
        menu.emit_signal("id_pressed", menu.get_item_id(idx))
        await get_tree().process_frame
    var dup := MenuButton.new()
    base.add_child(dup)
    dup.get_popup().add_check_shortcut(shortcut)
    var count := _matches(base, shortcut).size()
    var collision: Variant = h._editor_previews_2d_canvas_scale()
    base.remove_child(dup)
    dup.free()
    var restored: Variant = h._editor_previews_2d_canvas_scale()
    result.duplicate_count = count
    result.ambiguous = collision
    result.restored = restored
    ok = ok and count == 2 and (kind == "baseline" or (collision == null and restored == initial))
    result.passed = ok
    _stop(0 if ok else 1, result)
