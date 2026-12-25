extends RefCounted
## INTERNAL — not public API (SemVer excluded).
##
## What gameplay calls left waiting: the starts of tutorials and progressions that
## met a full queue, here, and the sums of resource calls, in the gameplay runtime.
## Each goes out for the player, in the session and with the time of its call, and
## never as something else. So it enters the queue before any of these changes, and
## for that also past its limit: the end of a session, a pause, a snapshot, a close
## and a sign-in all ask for it here first.

## In a frame it leaves these places to new calls, so that it does not keep the end
## of another round out.
const SHARED_PLACES := 100

## {handle, event_name, props, version, at_ms, next}, oldest first. `next` marks a
## call that came after its session had run out, while a full queue had no places
## for the end of that one and the start of another: it belongs to the next.
var _starts: Array[Dictionary] = []


func has_starts() -> bool:
	return not _starts.is_empty()


## Sends the start of an object, or lets it wait for room. Every other refusal is
## final: its end must not arrive without it, so the object refuses as well.
func send_start(
	c: Variant, handle: Variant, event_name: String, props: Dictionary, version: int
) -> void:
	var error: String = c.size_error(event_name, props, version)
	var ready := false
	if error == "":
		ready = c.session_ready(true)
		error = "queue_full"
		if ready and c._queue.size() < c.QUEUE_LIMIT:
			var at_ms: int = c.gameplay_call_ms()
			error = c._enqueue_event(event_name, props, null, at_ms, version)["error"]
	else:
		c.record_refusal(error)
	handle.ok = error == ""
	handle.error = error
	handle.refused = error not in ["", "queue_full"]
	if error != "queue_full":
		return
	if c._queue.size() + _starts.size() >= 2 * c.QUEUE_LIMIT:
		# As many starts wait as the queue holds events. One more would be lost.
		c.stats["dropped"] += 1
		handle.refused = true
		c._diagnose(
			{
				"scope": "queue",
				"status": "dropped",
				"code": "queue_full",
				"event_name": event_name,
				"count": 1,
				"message": "waiting starts limit reached"
			}
		)
		return
	handle._state["start_waits"] = true
	var entry := {"handle": handle, "event_name": event_name, "props": props, "version": version}
	entry.merge({"at_ms": c.gameplay_call_ms(), "next": not ready})
	_starts.append(entry)


## Whether the start of an object is out. Whatever names the object follows it, so
## it goes ahead of the older ones when there is room for it now.
func lead(c: Variant, handle: Variant) -> bool:
	if not handle._state.get("start_waits", false):
		return true
	if not c.session_ready(true) or c._queue.size() >= c.QUEUE_LIMIT:
		return false
	for i in range(_starts.size()):
		if is_same(_starts[i]["handle"], handle):
			_admit(c, i, false)
			break
	return true


## Lets starts in, oldest first, while more than `spare` places are free.
func flush_starts(c: Variant, spare: int = 0) -> void:
	while has_starts() and c._queue.size() + spare < c.QUEUE_LIMIT:
		if not _starts[0]["next"]:
			_admit(c, 0, false)
		elif c.session_ready():
			_starts[0]["next"] = false
		else:
			return


## A start whose call was refused is never sent for another player or under a new
## answer: it is lost then, and counted.
func drop_starts(c: Variant) -> void:
	c.stats["dropped"] += _starts.size()
	for entry: Dictionary in _starts:
		entry["handle"]._state["start_waits"] = false
	_starts.clear()


func session_opened(c: Variant) -> void:
	for entry: Dictionary in _starts:
		entry["next"] = false
	if c._gameplay_hooks != null:
		c._gameplay_hooks.session_opened()


## Lets in everything that belongs to the open session. True when the event that
## ends its time may follow past the limit: a place was free before, or it comes
## after what was let in.
func admit_own(c: Variant) -> bool:
	var before: int = c._queue.size()
	var i := 0
	while i < _starts.size():
		if _starts[i]["next"]:
			i += 1
		else:
			_admit(c, i, true)
	if c._gameplay_hooks != null:
		c._gameplay_hooks.admit_sums()
	return before < c.QUEUE_LIMIT or c._queue.size() > before


## Lets in everything. What came after its session had run out opens the next now.
func admit_all(c: Variant) -> bool:
	if _starts.any(_is_next) or _sums_are_next(c):
		_open_next(c)
	return admit_own(c)


## Lets in every sum of the player of now, and the starts that find room.
func admit_for_player(c: Variant) -> void:
	flush_starts(c)
	if _sums_are_next(c):
		_open_next(c)
	if c._gameplay_hooks != null:
		c._gameplay_hooks.admit_sums()


## The session that is open afterwards takes what waits, also when the old one goes
## on because the clock was corrected.
func _open_next(c: Variant) -> void:
	if c._resolve_session_boundary(true, true)["ok"]:
		session_opened(c)


## A frame. A full queue costs one comparison.
func pump(c: Variant) -> void:
	if c._queue.size() + SHARED_PLACES >= c.QUEUE_LIMIT:
		return
	flush_starts(c, SHARED_PLACES)
	if c._gameplay_hooks != null:
		c._gameplay_hooks.send_due(SHARED_PLACES)


static func _is_next(entry: Dictionary) -> bool:
	return entry["next"]


static func _sums_are_next(c: Variant) -> bool:
	return c._gameplay_hooks != null and c._gameplay_hooks._sums.any(_is_next)


func _admit(c: Variant, index: int, past_limit: bool) -> void:
	var entry: Dictionary = _starts.pop_at(index)
	var handle: Variant = entry["handle"]
	var sent: Dictionary = c._enqueue_event(
		entry["event_name"],
		entry["props"],
		null,
		c.stamp_of_call(entry["at_ms"]),
		entry["version"],
		past_limit
	)
	handle._state["start_waits"] = false
	handle.ok = sent["ok"]
	handle.error = sent["error"]
