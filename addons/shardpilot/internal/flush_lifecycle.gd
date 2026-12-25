extends RefCounted
## Worker-owned completion fences and terminal shutdown accounting.

var closing := false
var _begin_result: Dictionary = {}
var _close_result: Variant = null
var _waiters: Array[Dictionary] = []
var _durable_receipts: Dictionary = {}


func live_ids(c: Variant) -> Dictionary:
	var ids := {}
	var groups: Array = [c._queue, c._spool_record]
	groups.append_array(c._spool_batches)
	if c._in_flight_batch != null:
		groups.append(c._in_flight_batch["events"])
	for events: Array in groups:
		for event: Dictionary in events:
			var id: String = event["event_id"]
			if not c._spool_settled.has(id):
				ids[id] = true
	return ids


func remember_receipts(c: Variant) -> void:
	if not c._storage.durable_backend_available():
		return
	_durable_receipts.clear()
	for receipt: Dictionary in c._outbox:
		_durable_receipts[receipt["idempotency_key"]] = true


func begin_flush(c: Variant, deadline: int) -> Dictionary:
	prune()
	var waiter := {"ids": live_ids(c), "error": "", "goes_on": false, "deadline": deadline}
	_waiters.append(waiter)
	return waiter


func prune() -> void:
	for index: int in range(_waiters.size() - 1, -1, -1):
		if Time.get_ticks_msec() >= _waiters[index]["deadline"]:
			_waiters.remove_at(index)


func poll_flush(c: Variant, waiter: Dictionary) -> Dictionary:
	if not c.initialized or c._is_superseded():
		return _reply(c, waiter, "shutdown", true)
	if _refused(c, waiter):
		return _reply(c, waiter, waiter["error"], true)
	var step: Dictionary = c._flush()
	if not _pending(c, waiter) or _refused(c, waiter):
		# Local consent purges and retry-age expiry complete the fence too.
		# Their counters/diagnostics carry the loss.
		return _reply(c, waiter, waiter["error"], true)
	var code := (
		"consent_receipt_pending" if step["error"] == "consent_receipt_pending" else "pending"
	)
	if not c._spool_undelivered(waiter["ids"]):
		code = "spool_persist_failed"
	return _reply(c, waiter, code, false)


## A batch that the server refuses for good answers a flush. It does not end a close
## that has more to send, unless the next launch has all of that on its disk.
func _refused(c: Variant, waiter: Dictionary) -> bool:
	if waiter["error"] == "" or waiter["goes_on"]:
		return false
	waiter["goes_on"] = closing and not c._spool_undelivered()
	return not waiter["goes_on"]


func _reply(c: Variant, waiter: Dictionary, code: String, done: bool) -> Dictionary:
	if done:
		_remove(waiter)
	return {
		"done": done, "result": c._rejections.finish_flush(c._result(code), c.stats["rejected"])
	}


func _pending(c: Variant, waiter: Dictionary) -> bool:
	var live := live_ids(c)
	for id: String in waiter["ids"].keys():
		if not live.has(id):
			waiter["ids"].erase(id)
	return not waiter["ids"].is_empty()


func _remove(waiter: Dictionary) -> void:
	for index: int in range(_waiters.size()):
		if is_same(_waiters[index], waiter):
			_waiters.remove_at(index)
			return


func terminal(events: Array, code: String) -> void:
	for waiter: Dictionary in _waiters:
		for event: Dictionary in events:
			if waiter["ids"].has(event["event_id"]) and waiter["error"] == "":
				waiter["error"] = code


func begin_shutdown(c: Variant) -> Dictionary:
	if c._is_superseded():
		return c._result("shutdown")
	if not closing:
		var follows: bool = c._waiting.admit_all(c)
		closing = true
		_begin_result = c._end_active_session("app_final", follows)
	return _begin_result.duplicate(true)


## The facade supplies its bounded flush result. Core-only callers can execute
## one final step here; neither path keeps a stopped client pumpable for retry.
func shutdown(c: Variant, flushed: Dictionary = {}) -> Dictionary:
	if _close_result != null:
		return (_close_result as Dictionary).duplicate(true)
	if not c.initialized or c._is_superseded():
		return c._result("shutdown")
	var ended := begin_shutdown(c)
	var result: Dictionary = flushed.duplicate(true)
	if result.is_empty():
		if ended["ok"]:
			var waiter := begin_flush(c, Time.get_ticks_msec())
			result = poll_flush(c, waiter)["result"]
			_remove(waiter)
		else:
			result = ended
	if ended["error"] == "queue_full":
		# The reserved terminal slot failed persistence and was rolled back.
		# Surviving IDs cannot account for it; the capacity refusal already
		# counted this one drop, so report it without charging it again.
		result = c._result("spool_persist_failed")
		c._diagnose(
			{
				"scope": "spool",
				"status": "dropped",
				"code": "spool_persist_failed",
				"count": 1,
				"message": "The terminal session event could not be persisted."
			}
		)
	c._retry_identity_persist()
	c._retry_spool_purge()
	var pending := live_ids(c)
	if not pending.is_empty():
		if c._spool_undelivered():
			if result["ok"]:
				result = c._result("pending")
		else:
			var lost := 0
			for id: String in pending:
				if not c._spool_index.has(id):
					lost += 1
			c.stats["dropped"] += lost
			result = c._result("spool_persist_failed")
			c._diagnose(
				{
					"scope": "spool",
					"status": "dropped",
					"code": "spool_persist_failed",
					"count": lost
				}
			)
	if c.consent_outbox_pending():
		if c._retry_consent_outbox_persist():
			c._retry_identity_persist()
		if c._outbox_dirty or not c._storage.durable_backend_available():
			var count := 0
			for receipt: Dictionary in c._outbox:
				if not _durable_receipts.has(receipt["idempotency_key"]):
					count += 1
			c.stats["consent_failed"] += count
			if result["error"] != "spool_persist_failed":
				result = c._result("spool_persist_failed")
			(
				c
				. _diagnose(
					{
						"scope": "consent",
						"status": "dropped",
						"code": "consent_outbox_persist_failed",
						"count": count,
					}
				)
			)
	if c._crash != null:
		c._crash.on_clean_shutdown()
	c._tutorials.clear()
	c._gameplay_hooks = null
	c.initialized = false
	_close_result = result.duplicate(true)
	return result.duplicate(true)
