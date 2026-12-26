@tool
extends RefCounted

## Finds the text that script_patch and shader_patch are asked to replace.

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")


## `{old_text, new_text, count}` to replace with, or an INVALID_PARAMS error
## whose `data.sub_code` says why the text cannot be placed.
static func locate(path: String, content: String, old_text: String, new_text: String, replace_all: bool) -> Dictionary:
	var count := content.count(old_text)
	if count == 0 and "\n" in old_text:
		# Callers send "\n" for a file saved with "\r\n", or the reverse. Match in
		# the file's own line endings and write the replacement in them too.
		var file_old_text := _with_line_endings_of(content, old_text)
		count = content.count(file_old_text)
		if count > 0:
			old_text = file_old_text
			new_text = _with_line_endings_of(content, new_text)
	elif count > 0 and _has_one_line_ending(content) and _unix(old_text) != _unix(new_text):
		# One line replaced by several must not leave mixed endings either. A
		# patch that only changes line endings is taken as written.
		new_text = _with_line_endings_of(content, new_text)
	if count == 0:
		return _not_found(path, content, old_text, new_text)
	if count > 1 and not replace_all:
		return ErrorCodes.make_invalid_params(
			ErrorCodes.PATCH_SUB_AMBIGUOUS,
			"old_text matches %d times; pass replace_all=true or provide a more specific snippet" % count,
		)
	return {"old_text": old_text, "new_text": new_text, "count": count}


static func _with_line_endings_of(content: String, text: String) -> String:
	return _unix(text).replace("\n", "\r\n") if "\r\n" in content else _unix(text)


static func _unix(text: String) -> String:
	return text.replace("\r\n", "\n")


## False for a file with no line break, or with both kinds.
static func _has_one_line_ending(content: String) -> bool:
	var windows := content.count("\r\n")
	var total := content.count("\n")
	return total > 0 and (windows == 0 or windows == total)


## Say why old_text is missing, so the caller can correct it without guessing.
static func _not_found(path: String, content: String, old_text: String, new_text: String) -> Dictionary:
	var message := "old_text not found in %s" % path
	var line := _line_matching_without_edge_spaces(content, old_text)
	if line > 0:
		var indent := "tabs" if "\n\t" in content else "spaces"
		return ErrorCodes.make_invalid_params(ErrorCodes.PATCH_SUB_WHITESPACE,
			"%s, but line %d matches apart from indentation or trailing spaces (the file indents with %s). Copy the text exactly as the file has it." % [message, line, indent])
	# Whole lines only: a short new_text would be found inside unrelated words.
	if _line_matching_without_edge_spaces(content, new_text) > 0:
		return ErrorCodes.make_invalid_params(ErrorCodes.PATCH_SUB_ALREADY_APPLIED,
			"%s, but new_text is already there. This patch may have been applied before." % message)
	return ErrorCodes.make_invalid_params(ErrorCodes.PATCH_SUB_NOT_FOUND,
		"%s. Read the file again and copy the text exactly." % message)


## First line (from 1) where old_text's lines match the file's once spaces and
## tabs at both ends of each line are ignored, or 0.
static func _line_matching_without_edge_spaces(content: String, old_text: String) -> int:
	var wanted := _stripped_lines(old_text.strip_edges())
	if wanted == [""]:
		return 0
	var lines := _stripped_lines(content)
	for start in lines.size() - wanted.size() + 1:
		if lines[start] == wanted[0] and lines.slice(start, start + wanted.size()) == wanted:
			return start + 1
	return 0


static func _stripped_lines(text: String) -> Array:
	return Array(text.split("\n")).map(func(line: String) -> String: return line.strip_edges())
