extends RefCounted
## INTERNAL — not public API (SemVer excluded).
##
## Core helpers for screen_view, feature_used, and start_tutorial plus shared
## active-time stopwatch and property validation primitives.

const MAX_STRING := 128
const MAX_UNSIGNED_32 := 4294967295

## What the calls of this layer answer while there is no client: the word that the
## ShardPilot SDKs share. The calls that were there before keep "not_initialized".
const NO_CLIENT := "client_not_initialized"


static func valid_int(value: Variant) -> bool:
	return typeof(value) == TYPE_INT


static func valid_unsigned_32(value: Variant) -> bool:
	if typeof(value) == TYPE_INT:
		return value >= 0 and value <= MAX_UNSIGNED_32
	if typeof(value) == TYPE_FLOAT:
		var num: float = value
		return is_finite(num) and num == floor(num) and num >= 0.0 and num <= float(MAX_UNSIGNED_32)
	return false


static func valid_finite_number(value: Variant) -> bool:
	var kind := typeof(value)
	return (kind == TYPE_INT or kind == TYPE_FLOAT) and is_finite(float(value))


static func trim_non_empty(value: Variant, max_len: int = MAX_STRING) -> String:
	if not (value is String):
		return ""
	var trimmed := (value as String).strip_edges()
	if trimmed == "" or trimmed.length() > max_len:
		return ""
	return trimmed


## Shallow-copy caller props into an untyped Dictionary and reject any key
## starting with "sp_". Never walks nested values; deep cloning stays in track().
static func copy_props(props: Variant) -> Dictionary:
	if props == null:
		return {"error": "", "props": {}, "has_own": false}
	if not (props is Dictionary):
		return {"error": "invalid_props", "props": {}, "has_own": false}
	var out := {}
	var source: Dictionary = props
	for key in source:
		if (
			(key is String and (key as String).begins_with("sp_"))
			or (key is StringName and String(key).begins_with("sp_"))
		):
			return {"error": "reserved_prop_prefix", "props": {}, "has_own": false}
		out[key] = source[key]
	return {"error": "", "props": out, "has_own": not out.is_empty()}


static func new_timer(now_ms: int, initial_ms: int, backgrounded: bool) -> Dictionary:
	return {
		"accumulated_ms": maxi(0, initial_ms),
		"running_since_ms": -1 if backgrounded else now_ms,
		"paused": backgrounded,
	}


static func timer_read(timer: Dictionary, now_ms: int) -> int:
	var since: int = timer["running_since_ms"]
	if since < 0:
		return int(timer["accumulated_ms"])
	return int(timer["accumulated_ms"]) + maxi(0, now_ms - since)


static func timer_pause(timer: Dictionary, now_ms: int) -> void:
	var since: int = timer["running_since_ms"]
	if since >= 0:
		timer["accumulated_ms"] = int(timer["accumulated_ms"]) + maxi(0, now_ms - since)
		timer["running_since_ms"] = -1
		timer["paused"] = true


static func timer_resume(timer: Dictionary, now_ms: int) -> void:
	if timer["paused"]:
		timer["paused"] = false
		timer["running_since_ms"] = now_ms


static func timer_freeze(timer: Dictionary, final_ms: int) -> void:
	timer["accumulated_ms"] = maxi(0, final_ms)
	timer["running_since_ms"] = -1
	timer["paused"] = false


static func timer_restart(timer: Dictionary, now_ms: int, backgrounded: bool) -> void:
	if backgrounded:
		timer["running_since_ms"] = -1
		timer["paused"] = true
	else:
		timer["running_since_ms"] = now_ms
		timer["paused"] = false


## An object made under a denial, or held through one, is dead for good: also after
## a later yes, and also when another call names it.
static func denial_epoch(client: Variant) -> int:
	if client.consent_denied_state(client.consent_state):
		return -1
	return client._consent_denial_epoch


static func was_denied(client: Variant, handle: Variant) -> bool:
	return int(handle._state.get("denial_epoch", -1)) != int(client._consent_denial_epoch)


static func gameplay_gate(client: Variant, event_name: String) -> String:
	var gate: String = client._track_gate(event_name)
	return "consent_pending" if gate == "consent_unknown" else gate


static func screen_view(client: Variant, screen_name: Variant, props: Variant = {}) -> Dictionary:
	var trimmed := trim_non_empty(screen_name)
	if trimmed == "":
		return client.record_refusal("invalid_screen_name")
	# Gate BEFORE inspecting caller props: pre-consent calls never walk user data.
	var gate := gameplay_gate(client, "app.screen_view")
	if gate != "":
		return client._result(gate)
	var copied := copy_props(props)
	if copied["error"] != "":
		return client.record_refusal(copied["error"])
	var out: Dictionary = copied["props"]
	out["screen_name"] = trimmed
	if client._previous_screen_name != "":
		out["previous_screen_name"] = client._previous_screen_name
	else:
		out.erase("previous_screen_name")
	var result: Dictionary = client._track_own("app.screen_view", out, null)
	if result["ok"]:
		client._previous_screen_name = trimmed
	return result


static func feature_used(client: Variant, feature_key: Variant, props: Variant = {}) -> Dictionary:
	var trimmed := trim_non_empty(feature_key)
	if trimmed == "":
		return client.record_refusal("invalid_feature_key")
	var gate := gameplay_gate(client, "app.feature_used")
	if gate != "":
		return client._result(gate)
	var copied := copy_props(props)
	if copied["error"] != "":
		return client.record_refusal(copied["error"])
	var out: Dictionary = copied["props"]
	out["feature_key"] = trimmed
	return client._track_own("app.feature_used", out, null)


static func make_refused(code: String) -> ShardPilotTutorial:
	var handle := ShardPilotTutorial.new()
	handle.ok = false
	handle.error = code
	handle.refused = true
	return handle


static func _parse_start_options(tutorial_id: Variant, options: Variant) -> Dictionary:
	var trimmed_id := trim_non_empty(tutorial_id)
	if trimmed_id == "":
		return {"error": "invalid_tutorial_id"}
	if options != null and not (options is Dictionary):
		return {"error": "invalid_options"}
	var opts: Dictionary = options if options is Dictionary else {}
	var parsed := _parse_start_flags(opts)
	if parsed["error"] != "":
		return parsed
	var copied := copy_props(opts.get("props", null))
	if copied["error"] != "":
		return {"error": copied["error"]}
	parsed["id"] = trimmed_id
	parsed["props"] = copied["props"]
	return parsed


static func _parse_start_flags(opts: Dictionary) -> Dictionary:
	var resumed := false
	if opts.has("resumed"):
		if not (opts["resumed"] is bool):
			return {"error": "invalid_options"}
		resumed = opts["resumed"]
	var has_elapsed := false
	var initial_elapsed := 0
	if opts.has("elapsed_ms") and opts["elapsed_ms"] != null:
		if not valid_unsigned_32(opts["elapsed_ms"]):
			return {"error": "invalid_elapsed_ms"}
		has_elapsed = true
		initial_elapsed = int(opts["elapsed_ms"])
	var initial_step := ""
	if opts.has("last_step_id") and opts["last_step_id"] != null:
		initial_step = trim_non_empty(opts["last_step_id"])
		if initial_step == "":
			return {"error": "invalid_step_id"}
	return {
		"error": "",
		"resumed": resumed,
		"known_start": not resumed or has_elapsed,
		"elapsed_ms": initial_elapsed,
		"last_step_id": initial_step,
	}


static func start(
	client: Variant, facade: Variant, tutorial_id: Variant, options: Variant = {}
) -> ShardPilotTutorial:
	if client.config.get("source", "client") != "client":
		client.record_refusal("source_not_client")
		return make_refused("source_not_client")
	var parsed := _parse_start_options(tutorial_id, options)
	if parsed["error"] != "":
		client.record_refusal(parsed["error"])
		return make_refused(parsed["error"])
	var snap: Dictionary = client._copy_snapshot(parsed["props"], "invalid_props")
	if snap["error"] != "":
		client.record_refusal(snap["error"])
		return make_refused(snap["error"])
	return _activate_tutorial(client, facade, parsed, snap["value"])


static func _activate_tutorial(
	client: Variant, facade: Variant, parsed: Dictionary, snap_props: Dictionary
) -> ShardPilotTutorial:
	var now: int = client._clock.ticks_ms()
	var backgrounded: bool = client._session_lifecycle.is_backgrounded()
	var handle := ShardPilotTutorial.new()
	handle.id = parsed["id"]
	handle.last_step_id = parsed["last_step_id"]
	handle._facade = facade
	handle._has_facade = facade != null
	handle._client_ref = weakref(client)
	handle._core = load("res://addons/shardpilot/internal/tutorial.gd")
	handle._state = {
		"total_timer": new_timer(now, parsed["elapsed_ms"], backgrounded),
		"step_timer": new_timer(now, 0, backgrounded),
		"known_start": parsed["known_start"],
		"denial_epoch": denial_epoch(client),
		"pending_late_start": false,
		"start_props": snap_props,
	}
	var gate := gameplay_gate(client, "tutorial_start")
	if gate == "" and not parsed["resumed"]:
		_send_start(client, handle, false)
		if handle.refused:
			return make_refused(handle.error)
		client._tutorials.append(handle)
		return handle
	if gate == "consent_pending" and not parsed["resumed"]:
		var error: String = client.size_error("tutorial_start", _start_props(handle, true), 1)
		if error != "":
			client.record_refusal(error)
			return make_refused(error)
		handle._state["pending_late_start"] = true
	handle.ok = gate == ""
	handle.error = gate
	if gate != "consent_denied":
		client._tutorials.append(handle)
	return handle


static func _start_props(handle: ShardPilotTutorial, late: bool) -> Dictionary:
	var out: Dictionary = (handle._state["start_props"] as Dictionary).duplicate()
	out["tutorial_id"] = handle.id
	if late:
		out["late"] = true
	else:
		out.erase("late")
	return out


static func _send_start(client: Variant, handle: ShardPilotTutorial, late: bool) -> void:
	client._waiting.send_start(client, handle, "tutorial_start", _start_props(handle, late), 1)


static func read_elapsed_ms(handle: ShardPilotTutorial) -> int:
	var client: Variant = handle._owner_client()
	if handle.refused or client == null:
		return 0
	var timer: Dictionary = handle._state["total_timer"]
	return timer_read(timer, client._clock.ticks_ms())


static func _parse_step_args(step_name: Variant, index: Variant, props: Variant) -> Dictionary:
	var trimmed_step := trim_non_empty(step_name)
	if trimmed_step == "":
		return {"error": "invalid_step_id"}
	if not valid_unsigned_32(index):
		return {"error": "invalid_step_index"}
	var copied := copy_props(props)
	if copied["error"] != "":
		return {"error": copied["error"]}
	return {
		"error": "",
		"step_id": trimmed_step,
		"step_order": int(index),
		"props": copied["props"],
	}


static func step(
	handle: ShardPilotTutorial, step_name: Variant, index: Variant, props: Variant = {}
) -> Dictionary:
	var client: Variant = handle._owner_client()
	if client == null:
		return {"ok": false, "error": "shutdown"}
	if was_denied(client, handle):
		return client._result("consent_denied")
	if handle.ended:
		return client.record_refusal("already_ended")
	var parsed := _parse_step_args(step_name, index, props)
	if parsed["error"] != "":
		return client.record_refusal(parsed["error"])
	return _emit_step(client, handle, parsed)


static func _emit_step(
	client: Variant, handle: ShardPilotTutorial, parsed: Dictionary
) -> Dictionary:
	var now: int = client._clock.ticks_ms()
	var step_timer: Dictionary = handle._state["step_timer"]
	var duration_ms := timer_read(step_timer, now)
	var gate := gameplay_gate(client, "tutorial_step_complete")
	if gate != "":
		if gate == "consent_pending":
			handle.last_step_id = parsed["step_id"]
			handle._state["step_timer"] = new_timer(
				now, 0, client._session_lifecycle.is_backgrounded()
			)
		return client._result(gate)
	if not client._waiting.lead(client, handle):
		return client._result("queue_full")
	var out: Dictionary = parsed["props"]
	out["tutorial_id"] = handle.id
	out["step_id"] = parsed["step_id"]
	out["step_order"] = parsed["step_order"]
	out["duration_ms"] = duration_ms
	var sent: Dictionary = client._track_event("tutorial_step_complete", out, null, 1, true)
	if sent["ok"]:
		handle.last_step_id = parsed["step_id"]
		handle._state["step_timer"] = new_timer(now, 0, client._session_lifecycle.is_backgrounded())
	return sent


static func complete(handle: ShardPilotTutorial, props: Variant = {}) -> Dictionary:
	return _settle(handle, "tutorial_complete", false, props)


static func skip(handle: ShardPilotTutorial, props: Variant = {}) -> Dictionary:
	return _settle(handle, "tutorial_skip", true, props)


static func _settle(
	handle: ShardPilotTutorial, event_name: String, include_step: bool, props: Variant
) -> Dictionary:
	var client: Variant = handle._owner_client()
	if client == null:
		return {"ok": false, "error": "shutdown"}
	if was_denied(client, handle):
		return client._result("consent_denied")
	if handle.ended:
		return client.record_refusal("already_ended")
	var copied := copy_props(props)
	if copied["error"] != "":
		return client.record_refusal(copied["error"])
	return _emit_settle(client, handle, event_name, include_step, copied["props"])


static func _emit_settle(
	client: Variant,
	handle: ShardPilotTutorial,
	event_name: String,
	include_step: bool,
	extra_props: Dictionary
) -> Dictionary:
	var now: int = client._clock.ticks_ms()
	var total_timer: Dictionary = handle._state["total_timer"]
	var duration_ms := timer_read(total_timer, now)
	var gate := gameplay_gate(client, event_name)
	if gate != "":
		if gate == "consent_pending":
			timer_freeze(total_timer, duration_ms)
			timer_freeze(handle._state["step_timer"], 0)
			handle.ended = true
			client._tutorials.erase(handle)
		return client._result(gate)
	if not client._waiting.lead(client, handle):
		return client._result("queue_full")
	var out: Dictionary = extra_props
	out["tutorial_id"] = handle.id
	if handle._state.get("known_start", true):
		out["duration_ms"] = duration_ms
	else:
		out.erase("duration_ms")
	if include_step:
		if handle.last_step_id != "":
			out["step_id"] = handle.last_step_id
		else:
			out.erase("step_id")
	var sent: Dictionary = client._track_event(event_name, out, null, 1, true)
	if sent["ok"]:
		timer_freeze(total_timer, duration_ms)
		timer_freeze(handle._state["step_timer"], 0)
		handle.ended = true
		client._tutorials.erase(handle)
	return sent


static func on_background(tutorials: Array, now_ms: int) -> void:
	for handle: ShardPilotTutorial in tutorials:
		if not handle.ended:
			timer_pause(handle._state["total_timer"], now_ms)
			timer_pause(handle._state["step_timer"], now_ms)


static func on_foreground(tutorials: Array, now_ms: int) -> void:
	for handle: ShardPilotTutorial in tutorials:
		if not handle.ended:
			timer_resume(handle._state["total_timer"], now_ms)
			timer_resume(handle._state["step_timer"], now_ms)


static func on_consent_granted(client: Variant) -> void:
	for handle: ShardPilotTutorial in client._tutorials.duplicate():
		if handle.ended or not handle._state["pending_late_start"]:
			continue
		handle._state["pending_late_start"] = false
		_send_start(client, handle, true)
		if handle.refused:
			client._tutorials.erase(handle)


static func on_denied(tutorials: Array) -> void:
	for handle: ShardPilotTutorial in tutorials:
		handle.ended = true
		timer_freeze(handle._state["total_timer"], 0)
		timer_freeze(handle._state["step_timer"], 0)
	tutorials.clear()
