@tool
extends RefCounted

## Batch-only budget for optional dependent diagnostic entries. Keep the write
## receipts, unrelated results, error/undo data and discovery counters intact.
## The per-write cap in DependentDiagnostics is independent and unchanged.
const MAX_BATCH_ENTRY_BYTES := 1024 * 1024
const WIRE_MARKER := "_batch_dependents_budget"
const REASON := "batch_diagnostic_output_budget"
const WRITE_COMMANDS := ["create_script", "patch_script", "write_file"]
const ENTRY_KEYS := ["dependents_broken", "dependents_fixed"]


static func is_dependent_write(command: String, data: Dictionary) -> bool:
	return command in WRITE_COMMANDS \
		and data.get("diagnostics_scope") == "this_file_and_dependents" \
		and data.get("dependents_broken") is Array \
		and data.get("dependents_fixed") is Array \
		and data.get("dependents_partial_reasons") is Array \
		and data.has("dependents_results_omitted")


static func _mark_omission(data: Dictionary, omitted: int) -> void:
	if omitted <= 0:
		return
	var reasons: Array = data.dependents_partial_reasons.duplicate()
	if not reasons.has(REASON):
		reasons.append(REASON)
	data["dependents_partial_reasons"] = reasons
	data["dependents_status"] = "partial"
	data["dependents_results_omitted"] = int(data.dependents_results_omitted) + omitted
	# scan_complete, checked/skipped and timings describe the scan, not delivery.


## Account for the exact UTF-8 encoded entry and the comma between entries.
## Array brackets and fixed metadata are counted by the final envelope check.
## Retain a deterministic subsequence in command order, broken then fixed.
static func limit_result(data: Dictionary, remaining: int) -> int:
	var omitted := 0
	for key: String in ENTRY_KEYS:
		if remaining <= 0:
			omitted += data[key].size()
			data[key] = []
			continue
		var retained: Array = []
		for value: Variant in data[key]:
			var size := JSON.stringify(value).to_utf8_buffer().size()
			if not retained.is_empty():
				size += 1
			if size > remaining:
				omitted += 1
				continue
			retained.append(value)
			remaining -= size
		data[key] = retained
	_mark_omission(data, omitted)
	return remaining


## Called only for a marked batch whose actual response envelope would exceed
## the current transport budget. First measure a skeleton with all optional
## entries omitted, including the real request id, error, readiness/watermark
## and partial metadata. Refill it once in the same deterministic order.
## Each refill's count and reason overhead is no larger than the skeleton.
## Deliberately keep any surplus reserved metadata instead of a second refill
## or serialization pass. A few bytes may remain unused; the bound is
## conservative, deterministic, and never misreports omitted entries.
## If even the skeleton won't fit, the existing backpressure path still owns
## the outcome: never erase a receipt/status/error or invent a success.
static func fit_envelope(response: Dictionary, max_bytes: int) -> void:
	var body: Variant = response.get("data")
	if not body is Dictionary or not body.get("results") is Array:
		return
	var copy: Dictionary = body.duplicate()
	var results: Array = body.results.duplicate()
	var targets: Array = []
	for i in range(results.size()):
		var entry: Variant = results[i]
		if not entry is Dictionary or entry.get("status", "") != "ok":
			continue
		var original: Variant = entry.get("data")
		if not original is Dictionary or not is_dependent_write(str(entry.get("command", "")), original):
			continue
		var total: int = original.dependents_broken.size() + original.dependents_fixed.size()
		if total == 0:
			continue
		var skeleton: Dictionary = original.duplicate()
		skeleton["dependents_broken"] = []
		skeleton["dependents_fixed"] = []
		_mark_omission(skeleton, total)
		var entry_copy: Dictionary = entry.duplicate()
		entry_copy["data"] = skeleton
		results[i] = entry_copy
		targets.append({"entry": entry_copy, "original": original})
	if targets.is_empty():
		return
	copy["results"] = results
	response["data"] = copy
	var remaining := max_bytes - JSON.stringify(response).to_utf8_buffer().size()
	if remaining < 0:
		return
	for target: Dictionary in targets:
		var restored: Dictionary = target.original.duplicate()
		remaining = limit_result(restored, remaining)
		target.entry["data"] = restored
