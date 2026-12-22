extends RefCounted
## Local analytics retry clocks, separate from wire envelopes and host timestamps.

const Transport := preload("res://addons/shardpilot/internal/transport.gd")
## Matches ingest's default deduplication retention; delivery is best effort.
const ANALYTICS_DEDUP_WINDOW_MS := 15 * 60 * 1000
const ANALYTICS_INTAKE_AGE_MS := 7 * 24 * 60 * 60 * 1000

var delivery: Dictionary = {}
var _reported: Dictionary = {}


func _stamp_analytics_intake(c: Variant, event: Dictionary) -> void:
	delivery[event["event_id"]] = {"intake_ms": c._clock.unix_ms(), "ambiguous_ms": 0}
	if delivery.size() > c.QUEUE_LIMIT + c._spool_record.size() + 2 * int(c.config["batch_size"]):
		_prune_analytics_delivery(c)


func _analytics_entry_expired(_c: Variant, id: String, now: int) -> bool:
	if _reported.has(id):
		return true
	var value: Variant = delivery.get(id)
	if not (value is Dictionary):
		return true
	var intake: Variant = value.get("intake_ms")
	var ambiguous: Variant = value.get("ambiguous_ms")
	if not (intake is int) or not (ambiguous is int):
		return true
	if intake <= 0 or ambiguous < 0 or (ambiguous > 0 and ambiguous < intake):
		return true
	# A backward device-clock step never deletes saved events: a stamp ahead of
	# now counts as now (re-anchored so its TTL still bounds future retries).
	var effective_intake: int = intake
	if effective_intake > now:
		effective_intake = now
		value["intake_ms"] = now
	var effective_ambiguous: int = ambiguous
	if effective_ambiguous > now:
		effective_ambiguous = now
		value["ambiguous_ms"] = now
	if now - effective_intake >= ANALYTICS_INTAKE_AGE_MS:
		return true
	return effective_ambiguous > 0 and now - effective_ambiguous >= ANALYTICS_DEDUP_WINDOW_MS


func _filter_analytics_age(c: Variant, events: Array) -> Dictionary:
	var kept: Array = []
	var expired: Array = []
	var reanchored := false
	var now: int = c._clock.unix_ms()
	for entry: Dictionary in events:
		var id: String = entry["event_id"]
		var value: Variant = delivery.get(id)
		var prev_intake: Variant = value.get("intake_ms") if value is Dictionary else null
		var prev_amb: Variant = value.get("ambiguous_ms") if value is Dictionary else null
		if _analytics_entry_expired(c, id, now):
			expired.append(entry)
		else:
			if value is Dictionary:
				var intake_moved: bool = value.get("intake_ms") != prev_intake
				var amb_moved: bool = value.get("ambiguous_ms") != prev_amb
				if intake_moved or amb_moved:
					reanchored = true
			kept.append(entry)
	return {"kept": kept, "expired": expired, "reanchored": reanchored}


func _report_analytics_expiry(c: Variant, events: Array, at_boot: bool = false) -> void:
	var notices: Array = []
	for entry: Dictionary in events:
		var id: String = entry["event_id"]
		if _reported.has(id):
			continue
		_reported[id] = true
		c.stats["spool_expired"] += 1
		c.stats["dropped"] += 1
		notices.append(
			{"scope": "event", "status": "dropped", "code": "spool_expired", "event_id": id}
		)
	# Publish diagnostics only after the entire population is marked.
	for notice: Dictionary in notices:
		if at_boot:
			c._diagnose_at_boot(notice)
		else:
			c._diagnose(notice)


func _prune_analytics_delivery(c: Variant) -> void:
	var collections: Array = [c._queue, c._spool_record]
	collections.append_array(c._spool_batches)
	if c._in_flight_batch != null:
		collections.append(c._in_flight_batch["events"])
	var live := {}
	for entries: Array in collections:
		for entry: Dictionary in entries:
			live[entry["event_id"]] = true
	for id: Variant in delivery.keys():
		if not live.has(id):
			delivery.erase(id)
			_reported.erase(id)
	for id: Variant in _reported.keys():
		if not live.has(id):
			_reported.erase(id)


func _expire_analytics_batch(c: Variant, batch: Dictionary) -> void:
	c._ensure_batch_payload(batch)
	var filtered := _filter_analytics_age(c, batch["payload"]["events"])
	var expired: Array = filtered["expired"]
	if expired.is_empty():
		return
	var retained := {}
	for entry: Dictionary in filtered["kept"]:
		retained[entry["event_id"]] = true
	var events: Array = []
	for entry: Dictionary in batch["events"]:
		if retained.has(entry["event_id"]):
			events.append(entry)
	batch["events"] = events
	batch["payload"]["events"] = filtered["kept"]
	c._clear_spooled_batch({"payload": {"events": expired}})
	_report_analytics_expiry(c, expired)


func _persist_analytics_attempt(c: Variant, batch: Dictionary, changed_ids: Variant = null) -> bool:
	var updates := {}
	for entry: Dictionary in batch["payload"]["events"]:
		var id: String = entry["event_id"]
		if (
			(changed_ids == null or changed_ids.has(id))
			and c._spool_index.has(id)
			and not c._spool_settled.has(id)
		):
			updates[id] = delivery[id]
	if updates.is_empty():
		return true
	if c._storage.persist_spool_delivery(
		c._scope, updates, c.config["spool_max_events"], c.config["spool_max_bytes"]
	):
		return true
	c.stats["spool_persist_failed"] += 1
	return false


func _rollback_analytics_attempt(c: Variant, batch: Dictionary, persist: bool = true) -> void:
	var started: Dictionary = batch.get("attempt_started", {})
	var changed := false
	for entry: Dictionary in batch["payload"]["events"]:
		var id: String = entry["event_id"]
		if started.has(id) and delivery.has(id):
			var clock: Dictionary = delivery[id]
			if clock.get("ambiguous_ms") == started[id]:
				clock["ambiguous_ms"] = 0
				changed = true
	if changed and persist:
		# A failed rollback leaves the durable clock conservatively ambiguous.
		_persist_analytics_attempt(c, batch)


func _prepare_analytics_attempt(
	c: Variant, batch: Dictionary, request: Dictionary, starting: bool
) -> Dictionary:
	# A denial already owns this cancellation, even if connection delay
	# subsequently carries the event beyond an age limit.
	if c.consent_denied_state(c.consent_state):
		return {"local_error": "consent_denied"}
	var previous := {}
	for entry: Dictionary in batch["payload"]["events"]:
		var id: String = entry["event_id"]
		previous[id] = (delivery.get(id, {}) as Dictionary).get("ambiguous_ms", 0)
	if not starting:
		# The owned driver is still before its request API. Connection time
		# cannot consume the window of a first attempt that never left it.
		# Earlier ambiguous attempts are absent from attempt_started and stay.
		_rollback_analytics_attempt(c, batch, false)
	_expire_analytics_batch(c, batch)
	# Expiry diagnostics can call back into the host and record a denial.
	if c.consent_denied_state(c.consent_state):
		return {"local_error": "consent_denied"}
	if (batch["events"] as Array).is_empty():
		return {"local_error": "analytics_retry_expired"}
	if starting:
		batch["attempt_started"] = {}
	# Do not persist a speculative connection-handoff clock when the driver
	# guarantees a later pre-send fence. A failed final write could not undo
	# that earlier disk value, expiring an event that was never submitted.
	var defer_attempt: bool = (
		starting
		and c._transport.has_method("has_before_send_gate")
		and c._transport.has_before_send_gate()
	)
	var now: int = c._clock.unix_ms()
	for entry: Dictionary in batch["payload"]["events"]:
		var id: String = entry["event_id"]
		var clock: Dictionary = delivery[id]
		if clock["ambiguous_ms"] == 0 and not defer_attempt:
			clock["ambiguous_ms"] = now
			batch["attempt_started"][id] = now
	var changed_ids: Array = []
	for entry: Dictionary in batch["payload"]["events"]:
		var id: String = entry["event_id"]
		if delivery[id]["ambiguous_ms"] != previous.get(id, 0):
			changed_ids.append(id)
	if not _persist_analytics_attempt(c, batch, changed_ids):
		_rollback_analytics_attempt(c, batch, false)
		return {"local_error": "spool_persist_failed"}
	var rebuilt := Transport.build_events_request(
		c.config,
		c._token,
		batch["payload"],
		c.config["request_compression_enabled"] and not c._compression_refused
	)
	request.clear()
	request.merge(rebuilt)
	if starting:
		request["before_send"] = _prepare_analytics_attempt.bind(c, batch, request, false)
	return {}


func start_batch(c: Variant) -> Dictionary:
	var outcome := {"dispatched": true, "completed": false, "succeeded": false}
	if (
		c._publish_in_flight
		or c._in_flight_batch == null
		or (c._in_flight_batch["events"] as Array).is_empty()
	):
		outcome["completed"] = true
		outcome["succeeded"] = true
		return outcome
	if c._publish_deferred():
		# Backpressure deferral in effect: hold the retained batch.
		outcome["dispatched"] = false
		return outcome
	var batch: Dictionary = c._in_flight_batch
	c._ensure_batch_payload(batch)
	c._publish_in_flight = true
	var state := {"completed": false, "succeeded": false}
	var request := Transport.build_events_request(
		c.config,
		c._token,
		batch["payload"],
		c.config["request_compression_enabled"] and not c._compression_refused
	)
	# Keep the handle: while the transport still QUEUES this request (an
	# in-flight consent receipt ahead of it), a denial recalls it by
	# identity.
	c._publish_request = request
	c._transport.request(
		request,
		c._on_batch_result.bind(batch, state),
		_prepare_analytics_attempt.bind(c, batch, request, true)
	)
	outcome["completed"] = state["completed"]
	outcome["succeeded"] = state["succeeded"]
	return outcome


func count_denied_batch(c: Variant) -> int:
	if c._in_flight_batch == null:
		return 0
	if not c._publish_in_flight:
		var count := 0
		for event: Dictionary in c._in_flight_batch["events"]:
			if not c._spool_index.has(event.event_id):
				count += 1
		c._in_flight_batch = null
		return count
	# A connecting batch remains owned by its callback. Remember which
	# members this purge counts so a pre-send cancellation adds only
	# unspooled survivors, including when persist() ran while connecting.
	var counted: Dictionary = c._in_flight_batch.get("denial_counted", {})
	for entry: Dictionary in c._spool_record:
		counted[entry["event_id"]] = true
	c._in_flight_batch["denial_counted"] = counted
	return 0


func handle_local_result(
	c: Variant, result: Dictionary, batch: Dictionary, state: Dictionary
) -> bool:
	var local_error: String = result.get("local_error", "")
	if local_error != "":
		if local_error in ["analytics_retry_expired", "consent_denied"]:
			state["succeeded"] = true
			if is_same(c._in_flight_batch, batch):
				if local_error == "consent_denied":
					var counted: Dictionary = batch.get("denial_counted", {})
					for entry: Dictionary in batch["events"]:
						if not counted.has(entry["event_id"]):
							c.stats["dropped"] += 1
				c._in_flight_batch = null
		else:
			c.stats["last_error"] = local_error
			c._defer_backoff()
		_prune_analytics_delivery(c)
		return true
	return false
