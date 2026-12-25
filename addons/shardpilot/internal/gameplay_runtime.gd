extends RefCounted
## INTERNAL — not public API (SemVer excluded).
##
## Per-client gameplay runtime attached lazily when ShardPilotGameplay is used:
## owns open progression handles, active-time tracking, late pre-consent starts,
## and the sums of resource calls. When what waits goes out is waiting_work.gd's.

const TutorialCore := preload("res://addons/shardpilot/internal/tutorial.gd")

const SUM_MS := 60000
const MAX_SUMS := 64
const MAX_KIND_LENGTH := 40
const SERVER_MAX_FLOAT_AMOUNT := 9223372036854775808.0
const NIL_UUID := "00000000-0000-0000-0000-000000000000"
const VALID_RESULTS: Array[String] = ["success", "failure", "draw", "abandoned", "ended"]
const SERVER_MATCH_REASONS: Array[String] = ["match_reward", "tower_upgrade"]

var _client_ref: WeakRef = null
var _start_seq := 0
var _open_progressions: Array = []
## Sums that wait, oldest first, and by key those among them that still take calls.
var _sums: Array[Dictionary] = []
var _open_sums: Dictionary = {}


func _init(client: Variant) -> void:
	_client_ref = weakref(client) if client != null else null


func _owner_client() -> Variant:
	return _client_ref.get_ref() if _client_ref != null else null


static func ensure(client: Variant) -> Variant:
	if client._gameplay_hooks == null:
		client._gameplay_hooks = new(client)
	return client._gameplay_hooks


static func make_refused(code: String) -> ShardPilotProgression:
	var handle := ShardPilotProgression.new()
	handle.ok = false
	handle.error = code
	handle.refused = true
	return handle


static func valid_kind(value: Variant) -> bool:
	if not (value is String):
		return false
	var text: String = value
	var length := text.length()
	if length < 1 or length > MAX_KIND_LENGTH:
		return false
	for i in range(length):
		var code := text.unicode_at(i)
		var lower := code >= 97 and code <= 122
		if not lower and code != 95:
			return false
	return true


static func valid_uuid(value: Variant) -> bool:
	if not (value is String):
		return false
	var text: String = value
	if text.length() != 36:
		return false
	for i in range(36):
		var code := text.unicode_at(i)
		if i in [8, 13, 18, 23]:
			if code != 45:
				return false
		else:
			var digit := code >= 48 and code <= 57
			var low_hex := code >= 97 and code <= 102
			var up_hex := code >= 65 and code <= 70
			if not (digit or low_hex or up_hex):
				return false
	return text.to_lower() != NIL_UUID


## The id of a progression that a call names. One that a denial emptied is dead by
## name as well, and an event that names one follows its start.
func resolve_progression_id(value: Variant, err_code: String) -> Dictionary:
	if value is ShardPilotProgression:
		var prog: ShardPilotProgression = value
		var client: Variant = _owner_client()
		if prog.refused or prog.id == "":
			return {"error": err_code, "id": ""}
		if TutorialCore.was_denied(client, prog):
			return {"error": "consent_denied", "id": ""}
		client._waiting.lead(client, prog)
		return {"error": "", "id": prog.id}
	if valid_uuid(value):
		return {"error": "", "id": value as String}
	return {"error": err_code, "id": ""}


func _progression_schema_version() -> int:
	var client: Variant = _owner_client()
	return 1 if client == null or client.config.get("source", "client") == "client" else 2


func _economy_schema_version() -> int:
	var client: Variant = _owner_client()
	return 3 if client == null or client.config.get("source", "client") == "client" else 2


func start_progression(
	facade: Variant, kind: Variant, prog_name: Variant = null, options: Variant = {}
) -> ShardPilotProgression:
	return _build_progression(facade, "", kind, prog_name, options, false)


func restore_progression(
	facade: Variant,
	prog_id: Variant,
	kind: Variant,
	prog_name: Variant = null,
	options: Variant = {}
) -> ShardPilotProgression:
	return _build_progression(facade, prog_id, kind, prog_name, options, true)


func current_progression(kind: Variant, prog_name: Variant = null) -> ShardPilotProgression:
	if not valid_kind(kind):
		return null
	var want_name := ""
	var filter_name := false
	if prog_name != null:
		if not (prog_name is String):
			return null
		if (prog_name as String) != "":
			want_name = TutorialCore.trim_non_empty(prog_name)
			if want_name == "":
				return null
			filter_name = true
	var best: ShardPilotProgression = null
	var best_seq := -1
	for prog: ShardPilotProgression in _open_progressions:
		if prog.ended or prog.kind != kind:
			continue
		if filter_name and prog.name != want_name:
			continue
		var seq: int = prog._state.get("start_seq", 0)
		if seq > best_seq:
			best = prog
			best_seq = seq
	return best


func _resolve_build_id(
	client: Variant, restore_id: Variant, opts: Dictionary, restored: bool
) -> Dictionary:
	if restored:
		if not valid_uuid(restore_id):
			return {"error": "invalid_uuid"}
		var target_id: String = restore_id
		for existing: ShardPilotProgression in _open_progressions:
			if not existing.ended and existing.id == target_id:
				return {"error": "", "existing": existing}
		return {"error": "", "id": target_id}
	if opts.has("uuid") and opts["uuid"] != null:
		if not valid_uuid(opts["uuid"]):
			return {"error": "invalid_uuid"}
		return {"error": "", "id": opts["uuid"] as String}
	return {"error": "", "id": client._ids.uuid_v4()}


func _build_progression(
	facade: Variant,
	restore_id: Variant,
	kind: Variant,
	prog_name: Variant,
	options: Variant,
	restored: bool
) -> ShardPilotProgression:
	var client: Variant = _owner_client()
	if client == null:
		return make_refused(TutorialCore.NO_CLIENT)
	var header_err := _validate_build_header(kind, options)
	if header_err != "":
		client.record_refusal(header_err)
		return make_refused(header_err)
	var opts: Dictionary = options if options is Dictionary else {}
	var id_info := _resolve_build_id(client, restore_id, opts, restored)
	if id_info["error"] != "":
		client.record_refusal(id_info["error"])
		return make_refused(id_info["error"])
	if id_info.has("existing"):
		return id_info["existing"]
	var parsed := _parse_common_fields(prog_name, opts, restored)
	if parsed["error"] != "":
		client.record_refusal(parsed["error"])
		return make_refused(parsed["error"])
	return _activate_progression(client, facade, id_info["id"], kind as String, parsed, restored)


static func _validate_build_header(kind: Variant, options: Variant) -> String:
	if not valid_kind(kind):
		return "invalid_kind"
	if options != null and not (options is Dictionary):
		return "invalid_options"
	return ""


func _activate_progression(
	client: Variant,
	facade: Variant,
	resolved_id: String,
	kind: String,
	parsed: Dictionary,
	restored: bool
) -> ShardPilotProgression:
	var snap: Dictionary = client._copy_snapshot(parsed["props"], "invalid_props")
	if snap["error"] != "":
		client.record_refusal(snap["error"])
		return make_refused(snap["error"])
	var snap_props: Dictionary = snap["value"]
	var now: int = client._clock.ticks_ms()
	var backgrounded: bool = client._session_lifecycle.is_backgrounded()
	var denied_now: bool = client.consent_denied_state(client.consent_state)
	_start_seq += 1
	var handle := ShardPilotProgression.new()
	handle.id = resolved_id
	handle.kind = kind
	handle.name = parsed["name"]
	handle._facade = facade
	handle._has_facade = facade != null
	handle._client_ref = weakref(client)
	handle._runtime_ref = weakref(self)
	handle._state = {
		"index": parsed["index"],
		"attempt": parsed["attempt"],
		"mode": parsed["mode"],
		"parent_id": parsed["parent_id"],
		"start_props": snap_props,
		"timer": TutorialCore.new_timer(now, parsed["elapsed_ms"], backgrounded),
		"pending_late_start": false,
		"late": false,
		"start_seq": _start_seq,
		"denial_epoch": TutorialCore.denial_epoch(client),
	}
	if restored:
		var skip_start: bool = (
			denied_now
			or client._had_prior_grant
			or client.config.get("source", "client") != "client"
		)
		if skip_start:
			if not denied_now:
				_open_progressions.append(handle)
			handle.ok = not denied_now
			handle.error = "consent_denied" if denied_now else ""
			return handle
		handle._state["late"] = true
	var gate := TutorialCore.gameplay_gate(client, "progression_start")
	if gate == "consent_pending":
		handle._state["late"] = true
		var error := _start_size_error(client, handle)
		if error != "":
			client.record_refusal(error)
			return make_refused(error)
		handle._state["pending_late_start"] = true
		_open_progressions.append(handle)
	if gate != "":
		handle.ok = false
		handle.error = gate
		return handle
	_send_start(client, handle)
	if handle.refused:
		return make_refused(handle.error)
	_open_progressions.append(handle)
	return handle


func _start_size_error(client: Variant, handle: ShardPilotProgression) -> String:
	var props := _compose_base_props(handle, handle._state["start_props"])
	return client.size_error("progression_start", props, _progression_schema_version())


func _send_start(client: Variant, handle: ShardPilotProgression) -> void:
	var props := _compose_base_props(handle, handle._state["start_props"])
	client._waiting.send_start(
		client, handle, "progression_start", props, _progression_schema_version()
	)


func _parse_identity_fields(prog_name: Variant, opts: Dictionary) -> Dictionary:
	var name_str := ""
	if prog_name != null:
		if not (prog_name is String):
			return {"error": "invalid_name"}
		if (prog_name as String) != "":
			name_str = TutorialCore.trim_non_empty(prog_name)
			if name_str == "":
				return {"error": "invalid_name"}
	var index_val: Variant = null
	if opts.has("index") and opts["index"] != null:
		if not TutorialCore.valid_unsigned_32(opts["index"]):
			return {"error": "invalid_index"}
		index_val = int(opts["index"])
	var attempt_val: Variant = null
	if opts.has("attempt") and opts["attempt"] != null:
		if not TutorialCore.valid_unsigned_32(opts["attempt"]) or int(opts["attempt"]) < 1:
			return {"error": "invalid_attempt"}
		attempt_val = int(opts["attempt"])
	return {"error": "", "name": name_str, "index": index_val, "attempt": attempt_val}


func _parse_common_fields(prog_name: Variant, opts: Dictionary, restored: bool) -> Dictionary:
	var base := _parse_identity_fields(prog_name, opts)
	if base["error"] != "":
		return base
	var mode_str := ""
	if opts.has("mode") and opts["mode"] != null:
		mode_str = TutorialCore.trim_non_empty(opts["mode"])
		if mode_str == "":
			return {"error": "invalid_mode"}
	var parent_id := ""
	if opts.has("parent") and opts["parent"] != null:
		var resolved_parent := resolve_progression_id(opts["parent"], "invalid_parent_id")
		if resolved_parent["error"] != "":
			return {"error": resolved_parent["error"]}
		parent_id = resolved_parent["id"]
	var elapsed := 0
	if restored and opts.has("elapsed_ms") and opts["elapsed_ms"] != null:
		if not TutorialCore.valid_unsigned_32(opts["elapsed_ms"]):
			return {"error": "invalid_elapsed_ms"}
		elapsed = int(opts["elapsed_ms"])
	var copied := TutorialCore.copy_props(opts.get("props", null))
	if copied["error"] != "":
		return {"error": copied["error"]}
	base["mode"] = mode_str
	base["parent_id"] = parent_id
	base["elapsed_ms"] = elapsed
	base["props"] = copied["props"]
	return base


func _compose_base_props(handle: ShardPilotProgression, extra_props: Dictionary) -> Dictionary:
	var out := {}
	for key in extra_props:
		out[key] = extra_props[key]
	out["progression_id"] = handle.id
	out["kind"] = handle.kind
	if handle.name != "":
		out["name"] = handle.name
	else:
		out.erase("name")
	var st: Dictionary = handle._state
	if st["index"] != null:
		out["index"] = st["index"]
	else:
		out.erase("index")
	if st["attempt"] != null:
		out["attempt"] = st["attempt"]
	else:
		out.erase("attempt")
	if st["mode"] != "":
		out["mode"] = st["mode"]
	else:
		out.erase("mode")
	if st["parent_id"] != "":
		out["parent_id"] = st["parent_id"]
	else:
		out.erase("parent_id")
	if st["late"]:
		out["late"] = true
	else:
		out.erase("late")
	return out


func read_elapsed_ms(handle: ShardPilotProgression) -> int:
	if handle.refused:
		return 0
	var client: Variant = _owner_client()
	if client == null:
		return TutorialCore.timer_read(
			handle._state["timer"], int(handle._state["timer"].get("started_ms", 0))
		)
	return TutorialCore.timer_read(handle._state["timer"], client._clock.ticks_ms())


static func _parse_finish_options(result: Variant, options: Variant) -> Dictionary:
	if not (result is String) or not ((result as String) in VALID_RESULTS):
		return {"error": "invalid_result"}
	if options != null and not (options is Dictionary):
		return {"error": "invalid_options"}
	var opts: Dictionary = options if options is Dictionary else {}
	var parsed := _parse_finish_values(opts)
	if parsed["error"] != "":
		return parsed
	var copied := TutorialCore.copy_props(opts.get("props", null))
	if copied["error"] != "":
		return {"error": copied["error"]}
	parsed["result"] = result as String
	parsed["props"] = copied["props"]
	return parsed


static func _parse_finish_values(opts: Dictionary) -> Dictionary:
	var has_score := false
	var score_val: Variant = null
	if opts.has("score") and opts["score"] != null:
		if not TutorialCore.valid_finite_number(opts["score"]):
			return {"error": "invalid_score"}
		has_score = true
		score_val = opts["score"]
	var reason_str := ""
	if opts.has("reason") and opts["reason"] != null:
		reason_str = TutorialCore.trim_non_empty(opts["reason"])
		if reason_str == "":
			return {"error": "invalid_reason"}
	var has_duration := false
	var duration_ms := 0
	if opts.has("duration_ms") and opts["duration_ms"] != null:
		if not TutorialCore.valid_unsigned_32(opts["duration_ms"]):
			return {"error": "invalid_duration_ms"}
		has_duration = true
		duration_ms = int(opts["duration_ms"])
	return {
		"error": "",
		"has_score": has_score,
		"score": score_val,
		"reason": reason_str,
		"has_duration": has_duration,
		"duration_ms": duration_ms,
	}


func finish(handle: ShardPilotProgression, result: Variant, options: Variant = {}) -> Dictionary:
	var client: Variant = _owner_client()
	if client == null:
		return {"ok": false, "error": "shutdown"}
	if TutorialCore.was_denied(client, handle):
		return client._result("consent_denied")
	if handle.ended:
		return client.record_refusal("already_ended")
	var parsed := _parse_finish_options(result, options)
	if parsed["error"] != "":
		return client.record_refusal(parsed["error"])
	return _finish_emit(client, handle, parsed)


func _finish_emit(client: Variant, handle: ShardPilotProgression, parsed: Dictionary) -> Dictionary:
	var now: int = client._clock.ticks_ms()
	var timer: Dictionary = handle._state["timer"]
	var duration_ms: int = (
		parsed["duration_ms"] if parsed["has_duration"] else TutorialCore.timer_read(timer, now)
	)
	var gate := TutorialCore.gameplay_gate(client, "progression_end")
	if gate != "":
		if gate == "consent_pending":
			TutorialCore.timer_freeze(timer, duration_ms)
			handle.ended = true
			_open_progressions.erase(handle)
		return client._result(gate)
	if not client._waiting.lead(client, handle):
		return client._result("queue_full")
	send_sums(handle.id)
	if _sums.any(func(sum: Dictionary) -> bool: return sum["progression_id"] == handle.id):
		return client._result("queue_full")
	var out := _compose_base_props(handle, parsed["props"])
	out["result"] = parsed["result"]
	out["duration_ms"] = duration_ms
	if parsed["has_score"]:
		out["score"] = parsed["score"]
	else:
		out.erase("score")
	if parsed["reason"] != "":
		out["reason"] = parsed["reason"]
	else:
		out.erase("reason")
	if handle.continues > 0:
		out["continues"] = handle.continues
	else:
		out.erase("continues")
	var sent: Dictionary = client._track_event(
		"progression_end", out, null, _progression_schema_version(), true
	)
	if sent["ok"]:
		TutorialCore.timer_freeze(timer, duration_ms)
		handle.ended = true
		_open_progressions.erase(handle)
	return sent


func reopen(handle: ShardPilotProgression) -> Dictionary:
	var client: Variant = _owner_client()
	if client == null:
		return {"ok": false, "error": "shutdown"}
	if not client.initialized or client._flush_lifecycle.closing:
		return client._result("shutdown")
	if TutorialCore.was_denied(client, handle):
		return client._result("consent_denied")
	if not handle.ended:
		return client.record_refusal("not_ended")
	if handle._state["pending_late_start"] and client.consent_state == client.CONSENT_GRANTED:
		handle._state["pending_late_start"] = false
		_send_start(client, handle)
		if handle.refused:
			return client._result(handle.error)
	handle.ended = false
	handle.continues += 1
	TutorialCore.timer_restart(
		handle._state["timer"],
		client._clock.ticks_ms(),
		client._session_lifecycle.is_backgrounded()
	)
	if not client.consent_denied_state(client.consent_state):
		if not (handle in _open_progressions):
			_open_progressions.append(handle)
	return {"ok": true, "error": ""}


static func _parse_resource_required(
	resource: Variant, amount: Variant, reason: Variant, options: Variant
) -> Dictionary:
	var currency := TutorialCore.trim_non_empty(resource)
	if currency == "":
		return {"error": "invalid_resource"}
	if not TutorialCore.valid_finite_number(amount) or float(amount) <= 0.0:
		return {"error": "invalid_amount"}
	var reason_str := TutorialCore.trim_non_empty(reason)
	if reason_str == "":
		return {"error": "invalid_reason"}
	if options != null and not (options is Dictionary):
		return {"error": "invalid_options"}
	return {"error": "", "currency": currency, "amount": amount, "reason": reason_str}


func _parse_resource_options(opts: Dictionary) -> Dictionary:
	var item_type := ""
	if opts.has("item_type") and opts["item_type"] != null:
		item_type = TutorialCore.trim_non_empty(opts["item_type"])
		if item_type == "":
			return {"error": "invalid_item_type"}
	var item_id := ""
	if opts.has("item_id") and opts["item_id"] != null:
		item_id = TutorialCore.trim_non_empty(opts["item_id"])
		if item_id == "":
			return {"error": "invalid_item_id"}
	var has_balance := false
	var balance_after: Variant = null
	if opts.has("balance_after") and opts["balance_after"] != null:
		if not TutorialCore.valid_finite_number(opts["balance_after"]):
			return {"error": "invalid_balance_after"}
		has_balance = true
		balance_after = opts["balance_after"]
	var prog_id := ""
	if opts.has("progression") and opts["progression"] != null:
		var resolved := resolve_progression_id(opts["progression"], "invalid_progression")
		if resolved["error"] != "":
			return {"error": resolved["error"]}
		prog_id = resolved["id"]
	var copied := TutorialCore.copy_props(opts.get("props", null))
	if copied["error"] != "":
		return {"error": copied["error"]}
	return {
		"error": "",
		"item_type": item_type,
		"item_id": item_id,
		"has_balance": has_balance,
		"balance_after": balance_after,
		"progression_id": prog_id,
		"props": copied["props"],
		"has_own": copied["has_own"],
	}


func _validate_server_resource(req: Dictionary, parsed: Dictionary) -> String:
	var amt: Variant = req["amount"]
	var whole: bool = (
		(typeof(amt) == TYPE_INT and int(amt) >= 1)
		or (
			typeof(amt) == TYPE_FLOAT
			and is_finite(float(amt))
			and float(amt) == floor(float(amt))
			and float(amt) >= 1.0
			and float(amt) < SERVER_MAX_FLOAT_AMOUNT
		)
	)
	if not whole:
		return "invalid_amount"
	req["amount"] = int(amt)
	if (req["reason"] as String) in SERVER_MATCH_REASONS and parsed["progression_id"] == "":
		return "invalid_progression"
	return ""


func _validate_resource_call(
	client: Variant, resource: Variant, amount: Variant, reason: Variant, options: Variant
) -> Dictionary:
	var req := _parse_resource_required(resource, amount, reason, options)
	if req["error"] != "":
		return {"error": req["error"]}
	var opts: Dictionary = options if options is Dictionary else {}
	var parsed := _parse_resource_options(opts)
	if parsed["error"] != "":
		return {"error": parsed["error"]}
	var is_client: bool = client.config.get("source", "client") == "client"
	if not is_client:
		var server_err := _validate_server_resource(req, parsed)
		if server_err != "":
			return {"error": server_err}
	return {"error": "", "req": req, "parsed": parsed, "is_client": is_client}


func record_resource(
	direction: String, resource: Variant, amount: Variant, reason: Variant, options: Variant = {}
) -> Dictionary:
	var client: Variant = _owner_client()
	if client == null:
		return {"ok": false, "error": TutorialCore.NO_CLIENT}
	var validated := _validate_resource_call(client, resource, amount, reason, options)
	if validated["error"] != "":
		return client.record_refusal(validated["error"])
	var gate := TutorialCore.gameplay_gate(client, "economy_tx")
	if gate != "":
		return client._result(gate)
	var req: Dictionary = validated["req"]
	var parsed: Dictionary = validated["parsed"]
	var is_client: bool = validated["is_client"]
	if parsed["has_own"] or not is_client:
		return _emit_direct_resource(client, direction, req, parsed, is_client)
	return _add_to_sum(client, direction, req, parsed)


func _emit_direct_resource(
	client: Variant, direction: String, req: Dictionary, parsed: Dictionary, is_client: bool
) -> Dictionary:
	var out: Dictionary = parsed["props"]
	out["direction"] = direction
	out["currency_type"] = req["currency"]
	out["amount"] = req["amount"]
	out["reason"] = req["reason"]
	# One call omits count; server resources also omit count.
	out.erase("count")
	if parsed["has_balance"]:
		out["balance_after"] = parsed["balance_after"]
	else:
		out.erase("balance_after")
	if parsed["item_type"] != "":
		out["item_type"] = parsed["item_type"]
	else:
		out.erase("item_type")
	if parsed["item_id"] != "":
		out["item_id"] = parsed["item_id"]
	else:
		out.erase("item_id")
	if parsed["progression_id"] != "":
		out["progression_id"] = parsed["progression_id"]
	else:
		out.erase("progression_id")
	if not is_client and (req["reason"] as String) in SERVER_MATCH_REASONS:
		out["match_id"] = parsed["progression_id"]
	else:
		out.erase("match_id")
	return client._track_event("economy_tx", out, null, _economy_schema_version(), true)


## One more call of a sum that is open, or the first of a new one. An accepted call
## will be sent, so one whose event would be too large is refused here.
func _add_to_sum(
	client: Variant, direction: String, req: Dictionary, parsed: Dictionary
) -> Dictionary:
	var ready: bool = client.session_ready(true)
	var now: int = client._clock.ticks_ms()
	var sum := {
		"key": _sum_key(direction, req, parsed),
		"direction": direction,
		"currency_type": req["currency"],
		"amount": req["amount"],
		"count": 1,
		"reason": req["reason"],
		"item_type": parsed["item_type"],
		"item_id": parsed["item_id"],
		"progression_id": parsed["progression_id"],
		"has_balance": parsed["has_balance"],
		"balance_after": parsed["balance_after"],
		"at_ms": client.gameplay_call_ms(),
		"due_ms": now + SUM_MS,
		"next": not ready,
	}
	var open := _open_sum_for(client, sum, now)
	if not open.is_empty():
		sum["amount"] = _sum_amounts(open["amount"], sum["amount"])
		sum["count"] = int(open["count"]) + 1
		sum["due_ms"] = open["due_ms"]
		if not sum["has_balance"]:
			sum["has_balance"] = open["has_balance"]
			sum["balance_after"] = open["balance_after"]
	var error: String = client.size_error("economy_tx", _sum_props(sum), _economy_schema_version())
	if error != "":
		return client.record_refusal(error)
	if not open.is_empty():
		open.merge(sum, true)
	elif _has_place_for_a_sum(client):
		_sums.append(sum)
		_open_sums[sum["key"]] = sum
	else:
		return client._result("queue_full")
	if client._session_lifecycle.suspended:
		client._waiting.admit_all(client)
	return {"ok": true, "error": ""}


## The open sum that takes this call, or {}. A sum whose minute is over goes out
## first, when there is room. Two that together pass the largest number stay two.
func _open_sum_for(client: Variant, sum: Dictionary, now: int) -> Dictionary:
	var open: Dictionary = _open_sums.get(sum["key"], {})
	if open.is_empty() or open["next"] != sum["next"]:
		return {}
	if now >= int(open["due_ms"]) and client._queue.size() < client.QUEUE_LIMIT:
		_emit_sum(client, open, false)
		return {}
	var total: Variant = _sum_amounts(open["amount"], sum["amount"])
	if typeof(total) == TYPE_FLOAT and not is_finite(total):
		open["due_ms"] = now
		return {}
	return open


## At most 64 sums wait. While the queue has room the oldest makes a place.
func _has_place_for_a_sum(client: Variant) -> bool:
	var room: bool = client._queue.size() < client.QUEUE_LIMIT
	if _sums.size() >= MAX_SUMS and room and not _sums[0]["next"]:
		_emit_sum(client, _sums[0], false)
	return _sums.size() < MAX_SUMS and client._queue.size() < 2 * client.QUEUE_LIMIT


static func _sum_key(direction: String, req: Dictionary, parsed: Dictionary) -> String:
	var parts := [direction, req["currency"], req["reason"]]
	parts.append_array([parsed["item_type"], parsed["item_id"], parsed["progression_id"]])
	return JSON.stringify(parts)


static func _sum_amounts(current: Variant, added: Variant) -> Variant:
	if typeof(current) == TYPE_INT and typeof(added) == TYPE_INT:
		var a: int = current
		var b: int = added
		# Preserve exact integer sums while well inside signed 64-bit bounds.
		if a <= 4000000000000000000 and b <= 4000000000000000000:
			return a + b
	return float(current) + float(added)


static func _sum_props(sum: Dictionary) -> Dictionary:
	var out := {
		"direction": sum["direction"],
		"currency_type": sum["currency_type"],
		"amount": sum["amount"],
		"reason": sum["reason"],
	}
	if int(sum["count"]) >= 2:
		out["count"] = sum["count"]
	if sum["has_balance"]:
		out["balance_after"] = sum["balance_after"]
	for key: String in ["item_type", "item_id", "progression_id"]:
		if sum[key] != "":
			out[key] = sum[key]
	return out


func _emit_sum(client: Variant, sum: Dictionary, past_limit: bool) -> void:
	var at := 0
	while at < _sums.size() and not is_same(_sums[at], sum):
		at += 1
	if at == _sums.size():
		# It has left already, ahead of the end of its session.
		return
	_sums.remove_at(at)
	if is_same(_open_sums.get(sum["key"]), sum):
		_open_sums.erase(sum["key"])
	client._enqueue_event(
		"economy_tx",
		_sum_props(sum),
		null,
		client.stamp_of_call(sum["at_ms"]),
		_economy_schema_version(),
		past_limit
	)


## Sends the sums of one progression, or all of them, oldest first, while there is
## room.
func send_sums(prog_id: String = "") -> void:
	var client: Variant = _owner_client()
	for sum: Dictionary in _sums.duplicate():
		if prog_id != "" and sum["progression_id"] != prog_id:
			continue
		if sum["next"] and not client.session_ready():
			return
		if client._queue.size() >= client.QUEUE_LIMIT:
			return
		_emit_sum(client, sum, false)


## Sends the sums whose minute is over while more than `spare` places are free.
func send_due(spare: int) -> void:
	var client: Variant = _owner_client()
	var now: int = client._clock.ticks_ms()
	var i := 0
	while i < _sums.size() and client._queue.size() + spare < client.QUEUE_LIMIT:
		var sum: Dictionary = _sums[i]
		if now < int(sum["due_ms"]):
			i += 1
		elif sum["next"]:
			if not client.session_ready():
				return
			sum["next"] = false
		else:
			_emit_sum(client, sum, false)


## Lets in every sum of the open session, past the limit of the queue.
func admit_sums() -> void:
	var client: Variant = _owner_client()
	for sum: Dictionary in _sums.duplicate():
		if not sum["next"]:
			_emit_sum(client, sum, true)


func session_opened() -> void:
	for sum: Dictionary in _sums:
		sum["next"] = false


func on_consent_granted() -> void:
	var client: Variant = _owner_client()
	if client == null:
		return
	for handle: ShardPilotProgression in _open_progressions.duplicate():
		if handle.ended or not handle._state["pending_late_start"]:
			continue
		handle._state["pending_late_start"] = false
		_send_start(client, handle)
		if handle.refused:
			_open_progressions.erase(handle)


func on_consent_denied() -> void:
	for handle: ShardPilotProgression in _open_progressions:
		TutorialCore.timer_freeze(handle._state["timer"], 0)
	_open_progressions.clear()
	_sums.clear()
	_open_sums.clear()


func on_background(now_ms: int) -> void:
	for handle: ShardPilotProgression in _open_progressions:
		if not handle.ended:
			TutorialCore.timer_pause(handle._state["timer"], now_ms)


func on_foreground(now_ms: int) -> void:
	for handle: ShardPilotProgression in _open_progressions:
		if not handle.ended:
			TutorialCore.timer_resume(handle._state["timer"], now_ms)
