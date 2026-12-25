extends RefCounted
## INTERNAL — process-local background boundary, owned by the client driver.
## A refused end keeps its pause; an accepted end owes a replacement until
## that start is accepted. No lifecycle evidence survives a process restart.

var owed_start := false
var active_ms := 0
var reported_background := false
## The system paused the application: from now on it may end the process without
## another word, so what is accepted is stored at once.
var suspended := false
var _observed_id := ""
var _first_ms := -1
var _greatest_ms := -1
var _backgrounded := false
var _paused_id := ""
var _paused_unix_ms := -1
var _paused_ticks_ms := -1
var _active_since_ms := -1


func accepted(session_id: String, at_ms: int, ticks_ms: int) -> void:
	if session_id != _observed_id:
		_observed_id = session_id
		active_ms = 0
		_active_since_ms = ticks_ms
		reported_background = false
		_first_ms = at_ms
		_greatest_ms = at_ms
		owed_start = false
		_paused_id = ""
		if _backgrounded:
			pause(session_id, true, [at_ms, ticks_ms])
	else:
		_greatest_ms = maxi(_greatest_ms, at_ms)


func pause(session_id: String, active: bool, sample: Array[int]) -> void:
	_backgrounded = true
	if not active or session_id == "" or _paused_id == session_id:
		return
	if _active_since_ms >= 0:
		active_ms += maxi(0, sample[1] - _active_since_ms)
		_active_since_ms = -1
	_paused_id = session_id
	_paused_unix_ms = sample[0]
	_paused_ticks_ms = sample[1]


static func elapsed_ms(sample: Array[int], paused_unix: int, paused_ticks: int) -> int:
	# Monotonic time covers clock corrections while running; wall time also
	# covers suspension on platforms whose monotonic clock stops in sleep.
	# Neither proves suspended elapsed time across a backward wall correction.
	return maxi(sample[0] - paused_unix, sample[1] - paused_ticks)


func deadline(session_id: String, active: bool, sample: Array[int], timeout_ms: int) -> int:
	if not active or _paused_id == "" or _paused_id != session_id:
		return -1
	if elapsed_ms(sample, _paused_unix_ms, _paused_ticks_ms) < timeout_ms:
		return -1
	return maxi(_greatest_ms, mini(_paused_unix_ms + timeout_ms, sample[0]))


func is_backgrounded() -> bool:
	return _backgrounded


func foreground(clear_pause: bool = true, ticks_ms: int = -1) -> void:
	if _backgrounded:
		_active_since_ms = ticks_ms
		reported_background = false
	_backgrounded = false
	suspended = false
	if clear_pause:
		_paused_id = ""


func ended() -> void:
	_paused_id = ""
	owed_start = true


func denied() -> void:
	# Consent discards the session's era, not the application's observed mode.
	# A later accepted session still starts its own pause if no resume arrived.
	owed_start = false
	_observed_id = ""
	_first_ms = -1
	_greatest_ms = -1
	_paused_id = ""
	_paused_unix_ms = -1
	_paused_ticks_ms = -1


## The time of a gameplay or tutorial call. A pause that lasts too long has ended its
## session at the deadline, so what still comes in for that session in the background
## carries no later time.
func gameplay_call_ms(now_ms: int, timeout_ms: int) -> int:
	if not _backgrounded or _paused_id == "":
		return now_ms
	return mini(now_ms, _paused_unix_ms + timeout_ms)


## The time of a call whose event goes out later: never before its session began
## and never after now, also when the clock was set back since.
func stamp_of_call(session_id: String, at_ms: int, now_ms: int) -> int:
	return mini(maxi(at_ms, _first_ms) if session_id == _observed_id else at_ms, now_ms)


func start_stamp(now_ms: int) -> int:
	return maxi(now_ms, _greatest_ms) if owed_start else now_ms


func end_stamp(now_ms: int) -> int:
	return maxi(now_ms, _greatest_ms)
