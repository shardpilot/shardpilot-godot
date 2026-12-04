extends RefCounted
## Bounded per-client diagnostic history, owned by the core's execution thread.
## Copies are retained before host diagnostics can mutate an outcome.

var capacity := 64
var _entries: Array[Dictionary] = []
var _sequence := 0
var _reported_sequence := 0
var _reported_rejected := 0
var _warning_codes: Dictionary = {}
var _warning_count := 0


func record(issue: Dictionary, has_host_hook: bool) -> bool:
	var entry := {
		"event_id": _field(issue.get("event_id")),
		"status": _field(issue.get("status")),
		"code": _field(issue.get("code")),
		"message": _field(issue.get("message")),
	}
	_sequence += 1
	_entries.append({"sequence": _sequence, "entry": entry})
	while _entries.size() > capacity:
		_entries.pop_front()
	if has_host_hook:
		return false
	var emit := _warning_count < 10
	if not _warning_codes.has(entry["code"]) and _warning_codes.size() < 64:
		_warning_codes[entry["code"]] = true
		emit = true
	if emit:
		_warning_count += 1
	return emit


func snapshot(after_sequence: int = -1) -> Array:
	var out: Array = []
	for record_entry in _entries:
		if record_entry["sequence"] > after_sequence:
			out.append(record_entry["entry"].duplicate(true))
	return out


## Pending results preview the same window until a successful flush consumes it.
## Automatic publishes do not consume it, so their delayed verdicts remain visible
## at the next explicit flush. The cumulative counter can outgrow retained entries.
func finish_flush(result: Dictionary, cumulative_rejected: int) -> Dictionary:
	var out := result.duplicate(true)
	out["rejected"] = maxi(0, cumulative_rejected - _reported_rejected)
	out["rejections"] = snapshot(_reported_sequence)
	if out.get("ok", false):
		_reported_rejected = cumulative_rejected
		_reported_sequence = _sequence
	return out


static func _field(value: Variant) -> String:
	return str(value) if value is String or value is int or value is float or value is bool else ""
