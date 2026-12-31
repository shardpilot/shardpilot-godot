extends Logger
## INTERNAL — not public API (SemVer excluded).
##
## Registered engine Logger subclass (OS.add_logger at ShardPilot.init —
## never at plugin enable; removed at shutdown) feeding Tier-1 script-error
## capture through a mutex-guarded bounded intake ring.
##
## Callback discipline (design-binding, honored on all supported engines):
##   * Any thread, concurrently — every shared touch is mutex-guarded (the
##     engine Mutex is reentrant, but the serialization work runs OUTSIDE
##     the lock: the callback arguments are the callback's own data).
##   * NEVER log from inside (no print/push_error — recursion unsupported).
##     Errors inside the capture path go to an internal counter surfaced via
##     snapshot(), never printed; a same-thread re-entry (a script error
##     raised INSIDE this callback would re-run it) is detected and dropped,
##     breaking the recursion at depth one.
##   * Serialize-then-drop: PRIMITIVE frame data is extracted from
##     ScriptBacktrace via the structural getters INSIDE the callback; a
##     live ScriptBacktrace never outlives the callback and is never
##     enqueued (it can retain engine objects — and, under the locals
##     opt-in, live object references). Locals serialize to bounded
##     primitive strings inside the callback too.
##   * Overflow drops the OLDEST ring entry and counts the drop; the
##     logging thread is never blocked.
##   * Self-origin tagging: the SDK's own log lines carry the
##     "[shardpilot]" prefix and are ignored here, breaking feedback loops
##     by construction.
##
## The ring holds primitive-only Dictionaries; the crash client drains it
## from its pump (worker thread) and applies the capture policy there.

## Bounded intake ring capacity (drop-oldest on overflow).
const RING_CAPACITY := 32
## Serialization bounds: backtraces per entry, frames per backtrace, text
## field length, locals per frame, and stringified local-value length.
const MAX_BACKTRACES := 4
const MAX_FRAMES := 64
const MAX_TEXT_CHARS := 1024
const MAX_LOCALS_PER_FRAME := 16
const MAX_LOCAL_VALUE_CHARS := 128
## Log lines the SDK itself emits carry this prefix; the sink ignores them.
const SELF_ORIGIN_PREFIX := "[shardpilot]"

var _mutex := Mutex.new()
var _entries: Array = []
var _collecting := false
var _actor := ""
var _locals_enabled := false
## Threads currently inside _log_error — the same-thread re-entry guard.
var _active_threads: Dictionary = {}

## Cumulative counters (read via counters(); surfaced in snapshot()).
var _dropped := 0
var _warnings := 0
var _error_messages := 0
var _self_skipped := 0
var _capture_errors := 0


## Collection gate: the crash plane's enablement flips this (the opt-out
## gates COLLECTION — a disabled plane must retain nothing).
func set_actor(actor: String) -> void:
	_mutex.lock()
	_actor = actor
	_mutex.unlock()


func set_collecting(on: bool) -> void:
	_mutex.lock()
	_collecting = on
	if not on:
		_entries = []
	_mutex.unlock()


## Locals capture opt-in (crash_locals_enabled config knob; default OFF — cost +
## PII surface + the retention hazard, per the design).
func set_locals_enabled(on: bool) -> void:
	_mutex.lock()
	_locals_enabled = on
	_mutex.unlock()


## Swap the ring out (crash-client drain; worker thread).
func take_entries() -> Array:
	_mutex.lock()
	var out := _entries
	_entries = []
	_mutex.unlock()
	return out


func counters() -> Dictionary:
	_mutex.lock()
	var out := {
		"ring_dropped": _dropped,
		"warnings_seen": _warnings,
		"error_messages_seen": _error_messages,
		"self_skipped": _self_skipped,
		"capture_errors": _capture_errors,
	}
	_mutex.unlock()
	return out


## Engine virtual: every error/warning that flows through the logging
## pipeline (GDScript runtime errors ERROR_TYPE_SCRIPT, push_error,
## engine-internal, shader). Signature per Logger @ 4.5 (byte-identical
## through 4.7).
func _log_error(
	function: String,
	file: String,
	line: int,
	code: String,
	rationale: String,
	_editor_notify: bool,
	error_type: int,
	script_backtraces: Array[ScriptBacktrace]
) -> void:
	var thread_id := OS.get_thread_caller_id()
	_mutex.lock()
	if _active_threads.has(thread_id):
		# Re-entry on the same thread: an error inside our own capture path
		# re-ran the logger. Count and drop — never recurse further.
		_capture_errors += 1
		_mutex.unlock()
		return
	if not _collecting:
		_mutex.unlock()
		return
	if error_type == ERROR_TYPE_WARNING:
		# Warnings are counted, never reported (volume + signal quality).
		_warnings += 1
		_mutex.unlock()
		return
	if code.begins_with(SELF_ORIGIN_PREFIX) or rationale.begins_with(SELF_ORIGIN_PREFIX):
		_self_skipped += 1
		_mutex.unlock()
		return
	_active_threads[thread_id] = true
	var with_locals := _locals_enabled
	var actor := _actor
	_mutex.unlock()
	# Serialize OUTSIDE the lock (lock-light): the arguments are this
	# callback's own data, and extraction calls no logging.
	var entry := {
		"actor": actor,
		"function": function.left(MAX_TEXT_CHARS),
		"file": file.left(MAX_TEXT_CHARS),
		"line": line,
		"code": code.left(MAX_TEXT_CHARS),
		"rationale": rationale.left(MAX_TEXT_CHARS),
		"error_type": error_type,
		"backtraces": _serialize_backtraces(script_backtraces, with_locals),
		"locals_included": with_locals,
	}
	_commit_entry(thread_id, entry)


## Ring commit of one serialized entry — the callback's second critical
## section, extracted so the opt-out interleaving is deterministically
## testable (no hook exists inside the engine-driven callback).
func _commit_entry(thread_id: int, entry: Dictionary) -> void:
	_mutex.lock()
	_active_threads.erase(thread_id)
	if not _collecting:
		# set_collecting(false) raced this callback
		# between the guard above and this commit — the opt-out cleared the
		# ring while the entry serialized outside the lock. Appending past
		# that clear would retain data the opt-out already covered, and a
		# later re-enable would SEND it (the opt-out gates collection and
		# egress both). The entry dies with the ring it missed; the drop is
		# silent by design, like the disable path's own ring clear.
		_mutex.unlock()
		return
	if _entries.size() >= RING_CAPACITY:
		_entries.pop_front()
		_dropped += 1
	_entries.append(entry)
	_mutex.unlock()


## Engine virtual: the message stream. Counted only (the formatted error
## text duplicates _log_error); never enqueued.
func _log_message(message: String, error: bool) -> void:
	_mutex.lock()
	if _collecting:
		if message.begins_with(SELF_ORIGIN_PREFIX):
			_self_skipped += 1
		elif error:
			_error_messages += 1
	_mutex.unlock()


## Primitive-only serialization of the engine-provided backtraces. Under the
## locals opt-in a FRESH variable-carrying capture replaces the provided
## array — the backtraces handed to _log_error never include variables;
## capturing them requires an explicit Engine.capture_script_backtraces(true)
## call from inside the logger (engine contract). Either way every
## ScriptBacktrace is dropped before this returns.
func _serialize_backtraces(provided: Array[ScriptBacktrace], with_locals: bool) -> Array:
	var source: Array = provided
	if with_locals:
		source = Engine.capture_script_backtraces(true)
	var out: Array = []
	for bt: Variant in source:
		if out.size() >= MAX_BACKTRACES:
			break
		if not (bt is ScriptBacktrace) or (bt as ScriptBacktrace).is_empty():
			continue
		out.append(_serialize_backtrace(bt as ScriptBacktrace, with_locals))
	return out


static func _serialize_backtrace(bt: ScriptBacktrace, with_locals: bool) -> Dictionary:
	var frames: Array = []
	var count := mini(bt.get_frame_count(), MAX_FRAMES)
	for i in range(count):
		var frame := {
			"function": str(bt.get_frame_function(i)).left(MAX_TEXT_CHARS),
			"file": str(bt.get_frame_file(i)).left(MAX_TEXT_CHARS),
			"line": bt.get_frame_line(i),
		}
		if with_locals:
			frame["locals"] = _serialize_locals(bt, i)
		frames.append(frame)
	return {"language": str(bt.get_language_name()), "frames": frames}


## Bounded primitive snapshot of one frame's local variables: names to
## stringified values (str() allocates a String; the live value reference is
## never retained past this call).
static func _serialize_locals(bt: ScriptBacktrace, frame: int) -> Dictionary:
	var out := {}
	var count := mini(bt.get_local_variable_count(frame), MAX_LOCALS_PER_FRAME)
	for i in range(count):
		var name := str(bt.get_local_variable_name(frame, i)).left(MAX_TEXT_CHARS)
		out[name] = str(bt.get_local_variable_value(frame, i)).left(MAX_LOCAL_VALUE_CHARS)
	return out
