@tool
extends RefCounted

## Finds the text that script_patch and shader_patch are asked to replace.

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")


## `{old_text, new_text, count}` to replace with, or an INVALID_PARAMS error
## whose `data.sub_code` says why the text cannot be placed.
static func locate(path: String, content: String, old_text: String, new_text: String, replace_all: bool) -> Dictionary:
	var count := content.count(old_text)
	# Callers send "\n" for a file saved with "\r\n", or the reverse. Match and
	# replace in the file's own line endings. Both texts are converted together:
	# an old_text that starts with "\n" also matches inside a "\r\n". A patch that
	# only changes line endings stays as sent. So does any patch to a file with both
	# kinds: converted, it could match a different copy of the same lines.
	if _has_one_line_ending(content) and (count == 0 or _unix(old_text) != _unix(new_text)):
		old_text = _with_line_endings_of(content, old_text)
		new_text = _with_line_endings_of(content, new_text)
		count = content.count(old_text)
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
	if not _has_one_line_ending(content) and _unix(old_text) in _unix(content):
		return ErrorCodes.make_invalid_params(ErrorCodes.PATCH_SUB_WHITESPACE,
			"%s, but the same lines are there with other line endings. The file mixes \"\\r\\n\" and \"\\n\". Patch one line at a time, or send the line endings it has there." % message)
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
	var wanted := _strip_lines(old_text.strip_edges())
	if wanted.is_empty():
		return 0
	# One text search, so that a file of repeated lines costs no more than old_text itself did.
	var lines := "\n%s\n" % _strip_lines(content)
	var at := lines.find("\n%s\n" % wanted)
	return lines.left(at).count("\n") + 1 if at >= 0 else 0


static func _strip_lines(text: String) -> String:
	var lines := text.split("\n")
	for i in lines.size():
		lines[i] = lines[i].strip_edges()
	return "\n".join(lines)
