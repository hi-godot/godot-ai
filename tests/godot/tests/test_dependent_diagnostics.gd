@tool
extends McpTestSuite

const Diagnostics := preload("res://addons/godot_ai/utils/dependent_diagnostics.gd")
const ScriptHandler := preload("res://addons/godot_ai/handlers/script_handler.gd")


func suite_name() -> String:
	return "dependent_diagnostics"


func test_candidate_cap_count_is_deterministic() -> void:
	var state := Diagnostics._state(Callable())
	for i in 60:
		Diagnostics._add_candidate(state, "res://tests/caller_%d.gd" % i, "extends Node")
	assert_eq(state.candidates.size(), 50)
	assert_eq(state.skipped, 10)
	assert_true(state.reasons.has("candidate_cap"))
	assert_true(state.scan_complete, "candidate cap is distinct from incomplete scan")


func test_result_item_budget_is_shared_by_broken_and_fixed() -> void:
	var state := Diagnostics._state(Callable())
	var broken: Array = []
	var fixed: Array = []
	for i in 99:
		Diagnostics._append_result(state, broken, {"path": "res://tests/caller.gd", "line": i})
	Diagnostics._append_result(state, fixed, "res://tests/first.gd")
	Diagnostics._append_result(state, fixed, "res://tests/second.gd")
	assert_eq(broken.size(), 99)
	assert_eq(fixed.size(), 1)
	assert_eq(state.result_count, Diagnostics.MAX_RESULT_ITEMS)
	assert_eq(state.results_omitted, 1)
	assert_true(state.reasons.has("diagnostic_output_budget"))


func test_result_utf8_budget_is_deterministic() -> void:
	var state := Diagnostics._state(Callable())
	var broken: Array = []
	var row := {"path": "res://tests/caller.gd", "message": "é".repeat(2048)}
	for i in 50:
		Diagnostics._append_result(state, broken, row)
	assert_true(not broken.is_empty())
	# Independently measure retained serialized output, not the admission counter.
	var retained_bytes := 0
	for item in broken:
		retained_bytes += JSON.stringify(item).to_utf8_buffer().size() + 1
	assert_true(retained_bytes <= Diagnostics.MAX_RESULT_BYTES)
	assert_eq(state.result_bytes, retained_bytes)
	assert_true(state.results_omitted > 0)
	assert_eq(broken.size() + state.results_omitted, 50)
	assert_true(state.reasons.has("diagnostic_output_budget"))


func test_class_name_normal_whitespace_and_forms() -> void:
	assert_eq(ScriptHandler._extract_class_name("class_name Foo\n"), "Foo")
	assert_eq(ScriptHandler._extract_class_name("class_name\tFoo\n"), "Foo")
	assert_eq(ScriptHandler._extract_class_name("class_name\t  Foo extends Node\n"), "Foo")
	assert_eq(ScriptHandler._extract_class_name("class_name Foo, \"res://icon.svg\"\n"), "Foo")
	assert_eq(ScriptHandler._extract_class_name("# class_name Foo\nclass_nameX Bar\n"), "")
