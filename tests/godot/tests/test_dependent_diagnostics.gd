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


func test_class_name_lexical_header_matrix() -> void:
	var cases := [
		["ordinary", "class_name Foo\n", "Foo"],
		["tab", "class_name\tFoo\n", "Foo"],
		["spaces", "class_name  \t Foo\n", "Foo"],
		["inline_comment_no_space", "class_name Foo#note\n", "Foo"],
		["inline_comment_with_space", "class_name Foo \t #note\n", "Foo"],
		["extends_same_line", "class_name Foo extends Node\n", "Foo"],
		["extends_first", "extends Node\nclass_name Foo\n", "Foo"],
		["extends_then_semicolon", "extends Node; class_name Foo\n", "Foo"],
		["class_then_semicolon", "class_name Foo; extends Node\n", "Foo"],
		["legacy_icon", "class_name Foo, \"res://icon.svg\"\n", "Foo"],
		["annotation", "@tool\nclass_name Foo\n", "Foo"],
		["annotation_same_line", "@tool class_name Foo\n", "Foo"],
		["annotation_multiline", "@icon(\n \"res://#icon.svg\" # comment )\n)\nclass_name Foo\n", "Foo"],
		["annotation_escaped_quote", "@icon(\"res://escaped\\\"quote.svg\")\nclass_name Foo\n", "Foo"],
		["comment_contains_quotes", "# \"\"\" not a string\nclass_name Foo\n", "Foo"],
		["commented_out", "# class_name Ghost\nextends RefCounted\n", ""],
		["comment_with_real", "# class_name Ghost\nclass_name Foo#note\n", "Foo"],
		["doc_triple_double", "\"\"\"doc\nclass_name Ghost\n\"\"\"\nclass_name Foo\n", "Foo"],
		["doc_triple_single", "'''doc\nclass_name Ghost\n'''\nclass_name Foo\n", "Foo"],
		["doc_regular_double", "\"doc\nclass_name Ghost\n\"\nclass_name Foo\n", "Foo"],
		["doc_regular_single", "'doc\nclass_name Ghost\n'\nclass_name Foo\n", "Foo"],
		["doc_raw_triple", "r\"\"\"doc\nclass_name Ghost\n\"\"\"\nclass_name Foo\n", "Foo"],
		["doc_escaped_quote", "\"doc \\\" not the end\nclass_name Ghost\n\"\nclass_name Foo\n", "Foo"],
		["doc_escaped_triple", "\"\"\"doc \\\"\"\" not closed\nclass_name Ghost\n\"\"\"\nclass_name Foo\n", "Foo"],
		["doc_even_backslashes", "\"doc\\\\\"\nclass_name Foo\n", "Foo"],
		["doc_other_quote", "\"\"\"doc '\nclass_name Ghost\n\"\"\"\nclass_name Foo\n", "Foo"],
		["doc_hash_inside_string", "\"\"\"# text, not comment\nclass_name Ghost\n\"\"\"\nclass_name Foo\n", "Foo"],
		["body_triple", "extends RefCounted\nconst DOC = \"\"\"\nclass_name Ghost\n\"\"\"\n", ""],
		["body_raw_triple", "extends RefCounted\nconst DOC = r'''\nclass_name Ghost\n'''\n", ""],
		["body_stringname", "extends RefCounted\nconst DOC = &\"x\nclass_name Ghost\n\"\n", ""],
		["body_nodepath", "extends RefCounted\nconst DOC = ^\"x\nclass_name Ghost\n\"\n", ""],
		["nested_class", "extends Node\nclass Inner:\n\tclass_name Ghost\n", ""],
		["root_indent_tab", "\tclass_name Ghost\n", ""],
		["root_indent_spaces", "  class_name Ghost\n", ""],
		["root_real_before_body", "class_name Foo\nextends Node\nconst DOC = \"\"\"\nclass_name Ghost\n\"\"\"\n", "Foo"],
		["bom_crlf", "\ufeffclass_name Foo#note\r\nextends Node\r\n", "Foo"],
		["crlf_doc", "\"\"\"doc\r\nclass_name Ghost\r\n\"\"\"\r\nclass_name Foo\r\n", "Foo"],
		["logical_line", "class_name \\\n  Foo#note\n", "Foo"],
		["logical_line_crlf", "class_name\\\r\n\tFoo#note\r\n", "Foo"],
		["logical_line_comment", "class_name \\\n# comment\n Foo\n", "Foo"],
		["keyword_suffix", "class_nameX Bar\n", ""],
		["keyword_underscore", "class_name_ Bar\n", ""],
		["keyword_no_boundary", "class_nameFoo\n", ""],
		["keyword_no_name", "class_name #note\n", ""],
		["keyword_next_line", "class_name\nFoo\n", ""],
		["digit_identifier", "class_name 7Foo\n", ""],
		["dotted_identifier", "class_name Foo.Bar\n", ""],
		["underscore_identifier", "class_name _Foo2#note\n", "_Foo2"],
		["unicode_lexical_only", "class_name Caf\u00e9#note\n", "Caf\u00e9"],
		["unterminated_literal", "\"\"\"doc\nclass_name Ghost\n", ""],
		["plain_body", "extends Node\nvar x := 1\n", ""],
		["annotation_continued_args", "@icon \\\n(\"res://icon.svg\")\nclass_name Foo\n", "Foo"],
		["annotation_continued_header", "@tool \\\n\tclass_name Foo\n", "Foo"],
	]
	for row in cases:
		assert_eq(ScriptHandler._extract_class_name(row[1]), row[2], row[0])



func test_class_reference_prefilter_ascii_and_unicode() -> void:
	var ascii_re := RegEx.new()
	assert_eq(ascii_re.compile("(^|[^A-Za-z0-9_])Foo([^A-Za-z0-9_]|$)"), OK)
	assert_true(Diagnostics._class_reference_matches("Foo.speed()", "Foo", ascii_re))
	assert_true(Diagnostics._class_reference_matches("# Foo", "Foo", ascii_re))
	assert_false(Diagnostics._class_reference_matches("Food.speed()", "Foo", ascii_re))
	assert_false(Diagnostics._class_reference_matches("prefixFoo", "Foo", ascii_re))
	assert_false(Diagnostics._class_reference_matches("Foo_suffix", "Foo", ascii_re))
	assert_false(Diagnostics._class_reference_matches("Foo", "Foo", null))
	assert_true(Diagnostics._class_reference_matches("Café.speed()", "Café", null))
	# Unicode literal prefilter is conservative, not a claim of a reference.
	assert_true(Diagnostics._class_reference_matches("Caféteria.speed()", "Café", null))
	assert_true(Diagnostics._class_reference_matches("# Café is a comment", "Café", null))
	assert_false(Diagnostics._class_reference_matches("Cafe.speed()", "Café", null))
	assert_false(Diagnostics._class_reference_matches("café.speed()", "Café", null))
	assert_false(Diagnostics._class_reference_matches("Café!", "Café!", null))
	assert_false(Diagnostics._class_reference_matches("any source", "", null))


func test_unicode_prefilter_candidate_cap_is_preserved() -> void:
	var state := Diagnostics._state(Callable())
	for i in 60:
		var source := "# Café mention %d" % i
		if Diagnostics._class_reference_matches(source, "Café", null):
			Diagnostics._add_candidate(state, "res://tests/caller_%d.gd" % i, source)
	assert_eq(state.candidates.size(), 50)
	assert_eq(state.skipped, 10)
	assert_true(state.reasons.has("candidate_cap"))
	assert_true(state.scan_complete, "candidate cap is distinct from incomplete scan")
