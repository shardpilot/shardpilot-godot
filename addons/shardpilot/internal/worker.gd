extends RefCounted
## INTERNAL — not public API (SemVer excluded).
##
## Runtime worker: ONE background Thread that executes the whole
## client core — every public API call, every transport pump, every
## durable-record IO — as serialized jobs, so the core stays
## single-thread-executed by construction and the single-owner discipline
## holds for both the HTTPClient instance(s) and the durable-record
## handles (the worker claims storage ownership when it constructs the
## client). Handoff is via a Mutex/Semaphore-guarded job queue; the
## autoload's _process posts one coalesced pump tick per frame and drains
## the marshaled host callbacks (diagnostics hook, token provider) for
## main-thread delivery.
##
## Every loop slice is bounded by construction: jobs are small (API calls,
## one HTTPClient.poll per transport pump, small JSON writes), so the
## Drain request is observed within one bounded slice. The
## deadline-expiry path never transfers ownership — the caller simply
## proceeds; whatever the worker already persisted stands.
##
## Only the facade instantiates this on runtimes where the "threads"
## feature exists; single-threaded Web keeps the main-thread poll driver
## and never constructs a worker.

var _thread: Thread = null
var _mutex := Mutex.new()
var _wake := Semaphore.new()
var _jobs: Array = []
var _marshaled: Array = []
var _tick_queued := false
var _stopping := false
var _start_failed := false
var _worker_thread_id := -1
## Millisecond tick source for the bounded drain wait; injectable so the
## bound is testable with simulated time (never wall-clock-anchored tests).
var _ticks: Callable


## `starter` is a test seam: when valid it is called as
## starter.call(thread, loop) -> Error in place of Thread.start(), so the
## start-failure degradation is exercisable deterministically (the engine
## offers no portable way to make a real Thread.start fail on demand).
func _init(ticks: Callable = Callable(), starter: Callable = Callable()) -> void:
	_ticks = ticks if ticks.is_valid() else Callable(Time, "get_ticks_msec")
	_thread = Thread.new()
	var error: int
	if starter.is_valid():
		error = starter.call(_thread, _loop)
	else:
		error = _thread.start(_loop)
	if error != OK:
		# The engine could not create the OS thread — with
		# nothing ever draining _jobs, the first run_sync would block its
		# caller forever (the facade's very next call hangs init on the main
		# thread). Degrade instead of wedging: the stop flag makes every
		# entry point complete synchronously inline (the stopped-runtime
		# _enqueue arm — nothing can block on a queue nobody drains), and
		# started() lets the facade discard this instance and run the
		# single-threaded poll driver instead. No other thread exists yet,
		# so the plain writes need no lock.
		_thread = null
		_start_failed = true
		_stopping = true


## False when the constructor's Thread.start failed. The facade must not
## adopt such an instance as the runtime: its entry points only degrade to
## inline synchronous execution (and post_tick drops ticks on a stopped
## worker) — the honest execution model for that launch is the poll driver.
func started() -> bool:
	return not _start_failed


## Execute `job` on the worker thread and block until it returns; the
## job's return value is passed through. The wait is not deadline-bounded:
## every worker slice is bounded by construction, so completion is prompt —
## the deadline-bounded wait is drain()'s, where a hard bound is the
## contract. Re-entrant calls from the worker itself run inline (a host
## callback delivered ON the worker cannot deadlock the queue).
func run_sync(job: Callable) -> Variant:
	if OS.get_thread_caller_id() == _worker_thread_id or _is_stopping():
		# Inline execution: on the worker thread (re-entrancy), or after
		# stop (belt-and-braces — the facade never calls a stopped runtime).
		return job.call()
	var done := Semaphore.new()
	var box := {}
	_enqueue({"job": job, "done": done, "box": box})
	done.wait()
	return box.get("result")


## Queue a job without waiting (mint completions re-enter the core this
## way).
func post(job: Callable) -> void:
	_enqueue({"job": job, "done": null, "box": null})


## Queue the per-frame pump tick, coalesced: at most one tick waits in the
## queue no matter how far the worker falls behind the frame rate.
func post_tick(job: Callable) -> void:
	_mutex.lock()
	if _tick_queued or _stopping:
		_mutex.unlock()
		return
	_tick_queued = true
	_jobs.append({"job": job, "done": null, "box": null, "tick": true})
	_mutex.unlock()
	_wake.post()


## Queue a host callback for main-thread delivery (the client's
## host_marshal seam); the autoload's _process drains via take_marshaled().
func marshal(callback: Callable) -> void:
	_mutex.lock()
	_marshaled.append(callback)
	_mutex.unlock()


func take_marshaled() -> Array:
	_mutex.lock()
	var out := _marshaled
	_marshaled = []
	_mutex.unlock()
	return out


## Blocking bounded drain handoff: queue the persist job, wake the
## worker, and block until it posts completion — or the hard deadline
## expires. Returns true when the persist completed inside the bound. On
## expiry the caller proceeds WITHOUT seizing any worker-owned handle (the
## single-owner invariant holds on the failure path); the persist job stays
## queued and whatever the worker still makes durable stands — it is simply
## no longer a confirmed-clean persist.
func drain(persist_job: Callable, deadline_ms: int) -> bool:
	if OS.get_thread_caller_id() == _worker_thread_id:
		persist_job.call()
		return true
	var done := Semaphore.new()
	_enqueue({"job": persist_job, "done": done, "box": {}})
	var deadline := int(_ticks.call()) + deadline_ms
	var completed := done.try_wait()
	while not completed and int(_ticks.call()) < deadline:
		OS.delay_usec(500)
		completed = done.try_wait()
	return completed


## Stop the loop and join the thread. Pending jobs run before the loop
## exits, so the join is prompt (bounded slices) — and the
## caller performs any bounded-deadline drain BEFORE this and joins ONLY
## after the drain's completion signal: the join itself is never the
## deadline-bounded step. A drain that MISSED its deadline must use
## stop_abandon() + try_reap() instead — joining a wedged worker would
## block the caller on the very wedge the bounded drain protected against.
func stop_join() -> void:
	stop_abandon()
	if _thread != null and _thread.is_started():
		_thread.wait_to_finish()
	_thread = null


## Request a stop WITHOUT joining: the abandonment path for a
## worker whose drain missed its deadline. The stop flag makes the loop
## exit as soon as its blocking step returns and the queue drains —
## ownership is never seized, so whatever the worker still persists
## stands. The caller must keep this instance referenced and collect the
## thread later via try_reap() (a Thread object must never be destroyed
## while running).
func stop_abandon() -> void:
	_mutex.lock()
	_stopping = true
	_mutex.unlock()
	_wake.post()


## Join the thread iff it has already exited. Returns true once joined (or
## when nothing is left to join); false while the thread still runs.
## Never blocks — callers poll opportunistically.
func try_reap() -> bool:
	if _thread == null:
		return true
	if not _thread.is_started():
		_thread = null
		return true
	if _thread.is_alive():
		return false
	_thread.wait_to_finish()
	_thread = null
	return true


func worker_thread_id() -> int:
	return _worker_thread_id


func _is_stopping() -> bool:
	_mutex.lock()
	var stopping := _stopping
	_mutex.unlock()
	return stopping


func _enqueue(entry: Dictionary) -> void:
	_mutex.lock()
	if _stopping:
		# A stopped runtime executes nothing new; complete synchronously so
		# no caller can block on a queue nobody drains.
		_mutex.unlock()
		var result: Variant = (entry["job"] as Callable).call()
		if entry["box"] is Dictionary:
			(entry["box"] as Dictionary)["result"] = result
		if entry["done"] is Semaphore:
			(entry["done"] as Semaphore).post()
		return
	_jobs.append(entry)
	_mutex.unlock()
	_wake.post()


## Keep an already-started HTTP exchange moving after the persistence
## barrier returns. Yield to incoming work, especially resume and shutdown.
func continue_delivery(step: Callable, budget_ms: int) -> void:
	var deadline := Time.get_ticks_msec() + budget_ms
	_mutex.lock()
	if _stopping:
		_mutex.unlock()
		return
	_jobs.append({"delivery": step, "deadline": deadline})
	_mutex.unlock()
	_wake.post()


func _loop() -> void:
	# Only the worker owns the continuation. Ordinary jobs get priority
	# without resetting its deadline. A newer pause replaces the old one.
	var delivery := Callable()
	var deadline := 0
	_worker_thread_id = OS.get_thread_caller_id()
	while true:
		_wake.wait()
		while true:
			_mutex.lock()
			if _jobs.is_empty():
				var stopping := _stopping
				_mutex.unlock()
				if stopping:
					return
				if delivery.is_valid() and Time.get_ticks_msec() < deadline and delivery.call():
					OS.delay_msec(2)
					continue
				delivery = Callable()
				break
			var entry: Dictionary = _jobs.pop_front()
			if entry.has("delivery"):
				delivery = entry["delivery"]
				deadline = entry["deadline"]
				_mutex.unlock()
				continue
			if entry.get("tick", false):
				_tick_queued = false
			_mutex.unlock()
			var result: Variant = (entry["job"] as Callable).call()
			if entry["box"] is Dictionary:
				(entry["box"] as Dictionary)["result"] = result
			if entry["done"] is Semaphore:
				(entry["done"] as Semaphore).post()
