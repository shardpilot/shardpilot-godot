extends Node
## ShardPilot SDK autoload facade — the public API surface.
##
## SemVer public API: this documented autoload surface plus the
## [ShardPilotCrash] facade reachable as [member crash]. Everything under
## addons/shardpilot/internal/ is internal even though loadable.
##
## All public calls are main-thread-only; callbacks are delivered on the main
## thread. State-changing calls return Dictionary {ok: bool, error: String}
## with error == "" on success; trivial getters return bare values.
##
## init(config) is explicit: enabling the plugin starts NO traffic and NO IO.
## Before init, state-changing calls return {ok: false,
## error: "not_initialized"} and getters return their documented
## empty/absent sentinels. feature_used(), start_tutorial() and the calls of
## [ShardPilotGameplay] answer "client_not_initialized", as the other SDKs do.
##
## Runtime execution model: where the engine reports the
## "threads" feature the client core runs on ONE background worker thread —
## calls marshal onto it; flush and shutdown yield main-loop frames until
## completion or deadline. _process posts the pump tick and delivers marshaled
## host callbacks on the main thread, and the lifecycle persists cross the
## boundary via the blocking bounded drain handoff. On
## single-threaded exports (default Web) the same pipeline runs as a
## main-thread poll driver stepped from _process; lifecycle persists are
## plain synchronous calls there.
##
## The crash plane's Logger sink is registered with OS.add_logger here (the
## facade's main-thread duty, at init — never at plugin enable) and removed
## at shutdown/teardown; the crash facade (ShardPilot.crash) routes into
## the core through _crash_call so the single-thread-execution invariant
## holds for the crash client too.

signal diagnostic(issue: Dictionary)
signal consent_changed(state: String)

const _VERSION := preload("res://addons/shardpilot/version.gd")
const _CLIENT := preload("res://addons/shardpilot/internal/client.gd")
const _PROGRESSION := preload("res://addons/shardpilot/internal/progression.gd")
const _TRANSPORT := preload("res://addons/shardpilot/internal/transport.gd")
const _PURCHASE := preload("res://addons/shardpilot/internal/purchase_reference.gd")
const _TUTORIAL := preload("res://addons/shardpilot/internal/tutorial.gd")
const _WORKER := preload("res://addons/shardpilot/internal/worker.gd")

const NOT_INITIALIZED := "not_initialized"

## Drain-handoff hard deadlines: desktop
## actual-teardown bound, and the
## APPLICATION_PAUSED bound (inside the iOS ~5 s budget).
const _DRAIN_DEADLINE_QUIT_MS := 1000
const _DRAIN_DEADLINE_PAUSED_MS := 2000

## Capabilities this build truthfully implements, queryable via supports().
const _CAPABILITIES: Array[String] = [
	"promotions_shelf",
	"consent_receipt_outbox",
	"consent_state_denied_forced_minor",
	"event_schema_version",
]

## Crash-plane facade. Part of the public surface; single autoload, no second
## global.
var crash: ShardPilotCrash = ShardPilotCrash.new()

var _client: _CLIENT = null
var _purchase := _PURCHASE.new()
## Worker runtime (null on the single-threaded poll driver).
var _runtime: _WORKER = null

## Client whose construction-time diagnostics still owe a delivery, drained on
## the next tick so no host hook runs inside init().
##
## ⚠ THIS FIELD'S LIFETIME ALREADY HAS THREE RULES; READ THEM BEFORE ADDING A
## FOURTH: when it is drained, when a superseded client invalidates it, and
## when a pre-tick shutdown must release it.
##
## THE OBVIOUS SIMPLIFICATION DOES NOT WORK, and it was checked rather than
## assumed. "Let the client hold its own queue and drain it on its own first
## pump" looks like it removes this field and every question about it. It does
## not: on the poll driver that drain runs the host hook INLINE, and a
## re-entrant init() then replaces the facade's client while the OLD pump()
## resumes underneath. And an ordinary replacement does NOT mark the outgoing
## client superseded: mark_superseded() is reached only inside the _drain_missed
## branch of _init_with_deps, where the old worker is wedged. A healthy re-init
## goes straight past it, so the outgoing client has nothing to notice with. Draining at the
## END of pump instead swaps that for a different inequivalence: the old client
## pumps before the host is told anything.
##
## So this field buys TWO properties, not the one it looks like:
##   1. init() returns before any host code runs;
##   2. the drain point is OWNED by the facade, which is the only party that
##      knows whether the client it is about to pump is still the installed one.
##
## A rework may move where the queue lives. It may not drop (2). If you are here
## because the lifetime rules feel like too many, that is the real finding --
## and the answer is that they are the cost of an invalidation the client cannot
## perform for itself, not an accident of where the queue was put.
var _pending_init_flush: _CLIENT = null
## The registered engine Logger sink (null while no crash-configured client
## is live). Registered/removed on the main thread only.
var _logger_sink: Variant = null
## quit_flush_enabled bounded network window, ms ("a few hundred ms" hard deadline
## per the design; internal, test-tunable).
var _quit_flush_deadline_ms := 500
var _quit_flush_active := false
## Drain deadlines actually applied (default to the pinned
## constants; internal, test-tunable).
var _drain_deadline_quit_ms := _DRAIN_DEADLINE_QUIT_MS
var _drain_deadline_paused_ms := _DRAIN_DEADLINE_PAUSED_MS
## True while the LAST threaded drain handoff missed its hard deadline: no
## completion signal was observed, so teardown must not join the worker
## (the drain handoff pins the join to AFTER the completion signal — joining a
## wedged worker would block main on the very wedge the bounded drain
## protects against). Cleared by any later completed drain, and by a clean
## completed lifecycle handoff. Awaited shutdown uses nonblocking reaping.
var _drain_missed := false
## Workers abandoned after a missed drain: stop-flagged, parked here so the
## Thread object stays referenced while it runs, and reaped opportunistically
## once the wedge clears. Residual risk (documented in the design's
## deadline-expiry rule): an abandoned worker lives until its blocking step
## returns — at process exit it dies with the process, exactly the
## process-kill degradation the record formats already tolerate.
var _abandoned: Array = []
var _lifecycle_platform := OS.get_name()
var _was_minimized := false
## Application mode outlives any installed client, including pre-init signals.
var _session_backgrounded := false
var _shutdown_call: Dictionary = {}


func _init() -> void:
	# Design-binding: a paused SceneTree must not stall the SDK scheduler.
	process_mode = Node.PROCESS_MODE_ALWAYS
	crash._bind_facade(self)


func supports(capability: Variant) -> bool:
	return capability is String and (capability as String) in _CAPABILITIES


## Explicit initialization. A failed validation leaves the SDK
## uninitialized (no IO, no traffic) and surfaces the distinct error code.
## Re-initializing replaces the previous client (defold sdk.init parity).
##
## Every public entry point takes Variant arguments: a
## wrong-typed value — null, a decoded JSON scalar — must reach the
## documented validation and refuse with its documented code, never raise
## an engine script error at the call boundary (a typed parameter aborts
## the CALLER's frame before validation can answer). Here the core
## validator mints `config_required` for a non-Dictionary config.
func init(config: Variant) -> Dictionary:
	return _init_with_deps(config, {})


## Internal seam: init with injected internals (tests only; not public
## API). deps.threads_available overrides the engine probe so unit tests
## pick the execution model deterministically; deps.worker_starter rides
## into _WORKER._init so tests can exercise the Thread.start-failure
## fallback.
func _init_with_deps(config: Variant, deps: Dictionary) -> Dictionary:
	var threaded: bool = deps.get("threads_available", _TRANSPORT.threads_available())
	var worker_failed := false
	var runtime: _WORKER = null
	var client: _CLIENT = null
	if threaded:
		runtime = _WORKER.new(Callable(), deps.get("worker_starter", Callable()))
		if not runtime.started():
			# The "threads" probe picked the worker model but
			# the engine could not create the thread (Thread.start error) —
			# unchecked, the run_sync below would hang init forever on a
			# queue nobody drains. The init-time model pick resolves the
			# other way instead: fall back to the single-threaded poll
			# driver — the SAME pipeline stepped from _process, with the
			# main thread as the single owner (the Web execution model; a
			# documented degradation, docs/configuration.md). Local
			# self-origin warning only — the Tier-1 sink ignores the prefix.
			worker_failed = true
			runtime = null
	if runtime != null:
		# Prepare the actual replacement on its future owner without boot IO.
		# It claims records only after the previous owner has been released.
		var wired := deps.duplicate()
		wired["host_marshal"] = runtime.marshal
		wired["core_post"] = runtime.post
		client = (
			runtime.run_sync(func() -> _CLIENT: return _CLIENT.new(config, wired, true)) as _CLIENT
		)
	else:
		client = _CLIENT.new(config, deps, true)
	if client.init_error != "":
		if runtime != null:
			runtime.stop_join()
		return {"ok": false, "error": client.init_error}
	client._observability.host_sink = _deliver_diagnostic_weak.bind(
		weakref(client), weakref(runtime) if runtime != null else null
	)
	if worker_failed:
		client._pending_init_issues.append(
			{
				"scope": "runtime",
				"status": "warning",
				"code": "worker_start_failed",
				"message": "Running the main-thread poll driver."
			}
		)
	# Only a valid replacement may drain the previous owner. Refused input
	# must neither persist its work nor abandon a temporarily blocked worker.
	# Valid replacement attempts bounded best-effort finalization.
	# Successful init does not guarantee old-end admission or persistence:
	# a full queue with a disabled/unavailable spool loses that terminal event.
	# The drain still precedes replacement boot — the new
	# crash plane must not consume a live session's sentinel as a previous
	# abnormal termination, and a crash-less re-init must not strand an armed
	# sentinel for a later launch to misreport (sentinel lifecycle: a clean exit never
	# reports abnormal).
	if _client != null:
		_lifecycle_persist(_drain_deadline_quit_ms, "quit")
		if _drain_missed:
			# The drain missed its deadline — the old worker
			# is wedged with the drain persist still queued (or mid-slice).
			# Fence the replaced client and abandon its worker BEFORE the
			# replacement boots: two same-scope clients must never write the
			# durable records concurrently, and the late drain must not
			# clear the sentinel the replacement arms. The replacement is
			# already valid; the old session's uncleared sentinel remains
			# evidence of an abnormal termination.
			_client.mark_superseded()
			_teardown_runtime()
			_remove_logger_sink()
			_release_quit_flush_takeover()
			_client = null
	# Swap only once the new one is valid, and hand back everything the old
	# client held from the host: runtime, Logger sink, quit takeover.
	_teardown_runtime()
	_remove_logger_sink()
	_release_quit_flush_takeover()
	if runtime != null:
		runtime.run_sync(client._activate)
	else:
		client._activate()
	_purchase.close()
	_purchase = _PURCHASE.new(_purchase_state, deps.get("purchase_transport"))
	_client = client
	_runtime = runtime
	_shutdown_call = {}
	_lifecycle_platform = deps.get("lifecycle_platform", OS.get_name())
	if _session_backgrounded:
		_call_core(_client.session_backgrounded)
	_apply_quit_flush_takeover()
	_install_logger_sink()
	# ⚠ ARMED, NOT RUN. Draining here would invoke a host hook INLINE on the
	# single-threaded driver, inside init(): a hook calling the supported
	# shutdown() would clear the pair and init() would still return ok, and one
	# calling init() would re-enter. Deferring to the next tick means init()
	# returns before any host code runs, and the drain then happens on the one
	# path that already rechecks the pair after every callback.
	_pending_init_flush = client
	return {"ok": true, "error": ""}


## Neither owner is held by diagnostics: clients own the helper, and retired
## workers may still hold queued callbacks after their facade stops draining them.
func _deliver_diagnostic_weak(
	issue: Dictionary, log: Callable, owner: WeakRef, worker: WeakRef
) -> void:
	var client: _CLIENT = owner.get_ref()
	var runtime: _WORKER = worker.get_ref() if worker != null else null
	if client != null:
		_deliver_diagnostic(issue, log, client, runtime)


## All diagnostic sinks run on main, with adoption checked between callbacks.
func _deliver_diagnostic(
	issue: Dictionary, log: Callable, client: _CLIENT, runtime: _WORKER
) -> void:
	if _client != client or _runtime != runtime:
		return
	if log.is_valid():
		log.call()
	if _client != client or _runtime != runtime:
		return
	var hook: Variant = client.config.get("diagnostics")
	if hook is Callable and (hook as Callable).is_valid():
		(hook as Callable).call(issue.duplicate(true))
	if _client == client and _runtime == runtime:
		diagnostic.emit(issue.duplicate(true))


## Scheduler anchor: delivers marshaled host callbacks on the main thread
## and posts the per-frame pump tick (threaded runtime), or steps the whole
## pipeline in a bounded per-frame slice (single-threaded poll driver — at
## most one HTTPClient.poll per frame; Web HTTP cannot progress more than
## once per frame).
func _process(_delta: float) -> void:
	_reap_abandoned()
	_purchase.pump()
	# ⚠ DROPPED BEFORE THE EARLY RETURN, and that placement is the fix. Three
	# separate sites clear _client -- shutdown, replacement, the exit-tree
	# path -- so clearing this beside each one is a drift waiting to happen.
	# Here it is unconditional: a pending flush whose client is gone or has been
	# replaced is a strong reference to a STOPPED client, keeping its queues,
	# transports and host Callables alive until the next init. Its queued
	# diagnostic dies with it, which is right -- the host does not have that
	# client. The reference lives at most one frame, because this autoload keeps
	# ticking after shutdown.
	if _pending_init_flush != null and _pending_init_flush != _client:
		_pending_init_flush = null
	_observe_minimization()
	if _client == null:
		return
	if _pending_init_flush != null:
		var owed := _pending_init_flush
		_pending_init_flush = null
		# Only for the client still installed: one superseded before its first
		# tick never delivers, which is right — the host does not have it.
		# ⚠ RE-CHECK ADOPTION BETWEEN CALLBACKS. A hook may call the supported
		# `init()` or `shutdown()`, which replaces or clears `_client`; draining
		# the rest of the OLD client's queue after that lets a stale callback act
		# on the replacement, including shutting it down. `flush_init_diagnostics`
		# delivers one issue and reports whether more remain, so the identity
		# test sits between every pair.
		# ⚠ THE IDENTITY TEST FOLLOWS EVERY DELIVERY, INCLUDING THE LAST. A loop
		# that checks only before the next delivery skips the check when the
		# final callback reports nothing remaining -- and that callback may have
		# called the supported `shutdown()`, which clears `_client`, after which
		# the code below reaches `_client.pump()` on a null instance.
		while owed == _client:
			var more: bool = owed.flush_init_diagnostics()
			if owed != _client:
				# ⚠ RETURN, NOT BREAK. The callback called the supported
				# `shutdown()` (or re-`init()`), so `_client` is null or is
				# someone else -- and breaking here falls through to the pump
				# below, which dereferences it. Leaving the frame is the only
				# exit that does not touch a client this method no longer owns.
				return
			if not more:
				break
			# ⚠ IDENTITY, NOT NULLNESS, and the difference is a whole execution
			# mode. On the poll driver _runtime is null in NORMAL health, so
			# testing it here read "no worker" as "we were shut down" and made
			# every successful init skip its first pump — a request started
			# between init() and that frame would wait an extra frame for its
			# first poll, and a short publish_timeout could expire in it. The
			# client is what this block touched, so the client is what it asks
			# about: cleared by shutdown(), replaced by init(), unchanged
			# otherwise.
			if _client != owed:
				return
	if _runtime != null:
		# ⚠ CAPTURE THE PAIR BEING DRAINED, and compare IDENTITY after each
		# callback -- not just null. These are host callables, and two supported
		# calls invalidate this loop in different ways: shutdown() clears both,
		# while init() REPLACES both and leaves them non-null. A null-only check
		# passes the second one, so the loop would keep delivering callbacks
		# taken from a runtime that is no longer the SDK's, and a queued
		# platform_unmapped from the superseded client could act on its
		# replacement. The list was taken from `runtime` before the host got
		# control; once the pair changes, none of it belongs to anyone.
		var runtime: _WORKER = _runtime
		var client: _CLIENT = _client
		if not _drain_host_callbacks(client, runtime):
			return
		# Queued work may outlive facade ownership during bounded teardown.
		runtime.post_tick(func() -> void: client.pump())
	else:
		_run_poll_job(_client, _client.pump)


## Pause saves before delivery. Tree teardown only saves.
func _notification(what: int) -> void:
	match what:
		NOTIFICATION_WM_CLOSE_REQUEST, NOTIFICATION_WM_GO_BACK_REQUEST:
			_handle_quit_request()
		NOTIFICATION_APPLICATION_PAUSED:
			# Persist before a best-effort upload. A suspended app may
			# receive no more frames. Mark the crash sentinel separately.
			_lifecycle_persist(_drain_deadline_paused_ms, "paused")
		NOTIFICATION_APPLICATION_RESUMED:
			# Re-arm the session sentinel (iff the crash plane is enabled).
			_session_foreground(true)
		NOTIFICATION_APPLICATION_FOCUS_OUT:
			if _lifecycle_platform in ["Android", "iOS", "Web"]:
				_lifecycle_persist(_drain_deadline_paused_ms, "background")
			# Optional opportunistic persist (config knob, default off).
			elif _client != null and _client.config.get("focus_persist_enabled", false) == true:
				_call_core(func() -> Dictionary: return _client.persist())
		NOTIFICATION_APPLICATION_FOCUS_IN:
			if _lifecycle_platform in ["Android", "iOS", "Web"]:
				_session_foreground()
		NOTIFICATION_WM_WINDOW_FOCUS_OUT:
			if _lifecycle_platform == "Web":
				_lifecycle_persist(_drain_deadline_paused_ms, "background")
		NOTIFICATION_WM_WINDOW_FOCUS_IN:
			if _lifecycle_platform == "Web":
				_session_foreground()
		NOTIFICATION_CRASH:
			# Opportunistic only (desktop editor/debug builds): a minimal
			# pre-arranged sentinel stamp on the dying thread — direct call,
			# never a worker handoff (the worker may never run again); no
			# allocation-heavy work, no network. The posture is fully
			# correct without this ever firing.
			if _client != null:
				_client.crash_stamp_opportunistic()
		NOTIFICATION_EXIT_TREE:
			_teardown_backstop()


## Desktop focus changes (including alt-tab and internal windows) are not
## background. Window mode has no autoload notification, so observe it on
## the existing always-processing scheduler. Engine mode, never user metadata.
func _observe_minimization() -> void:
	if _lifecycle_platform not in ["Windows", "macOS", "Linux", "FreeBSD", "NetBSD", "OpenBSD"]:
		return
	var minimized := _window_is_minimized()
	if minimized == _was_minimized:
		return
	_was_minimized = minimized
	if minimized:
		_lifecycle_persist(_drain_deadline_paused_ms, "background")
	else:
		_session_foreground()


func _window_is_minimized() -> bool:
	# Without a display the engine calls every window minimized, and no time would count.
	if not is_inside_tree() or DisplayServer.get_name() == "headless":
		return false
	return get_window().mode == Window.MODE_MINIMIZED


func _session_foreground(resume_crash: bool = false) -> void:
	_session_backgrounded = false
	if _client != null:
		_call_core(
			func() -> void:
				_client.session_resumed()
				if resume_crash:
					_client.crash_resumed()
		)


func identify(user_id: Variant) -> Dictionary:
	if _client == null:
		return _not_initialized()
	return _call_core(func() -> Dictionary: return _client.identify(user_id))


func set_anonymous_id(anonymous_id: Variant) -> Dictionary:
	if _client == null:
		return _not_initialized()
	return _call_core(func() -> Dictionary: return _client.set_anonymous_id(anonymous_id))


func _purchase_state() -> Dictionary:
	return _call_core(_PURCHASE.context.bind(_client))


## Requests an anonymous checkout reference. The callback receives the final result.
func fetch_purchase_reference(callback: Variant = null) -> Dictionary:
	return _purchase.fetch(callback)


## The last reference for the current installation and grant, or an empty string.
func get_purchase_reference() -> String:
	return _purchase.value()


func get_anonymous_id() -> String:
	# "" is the documented "unset" sentinel.
	if _client == null:
		return ""
	return _call_core(func() -> String: return _client.get_anonymous_id())


func get_consent_state() -> String:
	if _client == null:
		return "unknown"
	return _call_core(func() -> String: return _client.get_consent_state())


func set_consent(decision: Variant, notice: Variant = null) -> Dictionary:
	if _client == null:
		return _not_initialized()
	var client := _client
	var runtime := _runtime
	var outcome: Dictionary = _call_core(
		func() -> Dictionary:
			var before: int = client._consent_decided_seq
			var result: Dictionary = client.set_consent(decision, notice)
			return {
				"result": result,
				"changed": before != client._consent_decided_seq,
				"sequence": client._consent_decided_seq,
				"state": client.get_consent_state()
			}
	)
	if outcome["changed"] and _client == client and _runtime == runtime:
		# A poll diagnostic can apply a newer decision before this call returns.
		# Compare decision identity: a round trip can return to the same state.
		var current_sequence: int = _call_core(func() -> int: return client._consent_decided_seq)
		if current_sequence == outcome["sequence"]:
			consent_changed.emit(outcome["state"])
	return outcome["result"]


## Explicit fetch in every consent state. Unknown and both denials omit identifiers.
## Dispatch rechecks queued consent; URL, validator and cache share that selection.
func fetch_remote_config(callback: Variant = null) -> Dictionary:
	# Reports through the result callback too, so a game that only reads the
	# callback still learns why nothing was fetched (defold parity).
	if _client == null:
		if callback is Callable and (callback as Callable).is_valid():
			(
				(callback as Callable)
				. call(
					{
						"ok": false,
						"from_cache": false,
						"values": null,
						"version": null,
						"error": NOT_INITIALIZED,
					}
				)
			)
		return _not_initialized()
	return _call_core(func() -> Dictionary: return _client.fetch_remote_config(callback))


## Refresh the store lineup for the configured placements. The callback runs on the host thread.
func refresh_promotions(callback: Variant = null) -> Dictionary:
	if _client == null:
		var result := _not_initialized()
		if callback is Callable and callback.is_valid():
			callback.call(result)
		return result
	return _call_core(
		func() -> Dictionary:
			if _client.promotions == null:
				var result := {"ok": false, "error": "promotions_unavailable", "from_cache": false}
				if callback is Callable and callback.is_valid():
					_client._invoke_host(callback.bind(result))
				return result
			return _client.promotions.refresh(callback)
	)


## Ask the SDK for cards eligible under the host's current presentation decision.
func is_promotion_ready(store: Variant, placement: Variant, context: Variant) -> bool:
	return _promotion_call(
		func(d: Variant) -> bool: return d.ready(store, placement, context), false
	)


func promotion_lineup(store: Variant, placement: Variant, context: Variant) -> Array:
	return _promotion_call(func(d: Variant) -> Array: return d.cards(store, placement, context), [])


func set_promotions_counters_consent(granted: Variant, child: Variant = false) -> bool:
	if _client == null or not granted is bool or not child is bool:
		return false
	return _call_core(
		func() -> bool:
			if (
				_client.promotion_counters == null
				or (granted and not child and _client.promotions == null)
			):
				return false
			return _client.promotion_counters.consent(granted, child)
	)


func report_promotion_shown(card: Variant, context: Variant) -> bool:
	return _promotion_call(func(d: Variant) -> bool: return d.action(card, context, d.SHOWN), false)


func report_promotion_clicked(card: Variant, context: Variant) -> bool:
	return _promotion_call(
		func(d: Variant) -> bool: return d.action(card, context, d.CLICKED), false
	)


func report_promotion_closed(card: Variant) -> bool:
	return _promotion_call(func(d: Variant) -> bool: return d.action(card, null, d.CLOSED), false)


func open_promotion_store(card: Variant, context: Variant) -> bool:
	var owner := _client
	var url: String = _promotion_call(
		func(d: Variant) -> String: return d.listing_for_click(card, context), ""
	)
	return owner != null and _client == owner and url != "" and OS.shell_open(url) == OK


func has_promotion_demo(card: Variant, context: Variant) -> bool:
	return _promotion_call(func(d: Variant) -> bool: return d.has_demo(card, context), false)


func open_promotion_demo(card: Variant, context: Variant) -> bool:
	var owner := _client
	var url: String = _promotion_call(
		func(d: Variant) -> String: return d.demo_for_play(card, context), ""
	)
	return owner != null and _client == owner and url != "" and OS.shell_open(url) == OK


## Add a More Games shelf to a visible host control. Dismiss the returned shelf to close it.
func show_more_games_shelf(
	store: Variant, placement: Variant, context: Variant, parent: Variant, max_cards: Variant = 6
) -> ShardPilotPromotionShelf:
	if (
		not store is String
		or not placement is String
		or not context is Dictionary
		or typeof(parent) != TYPE_OBJECT
		or not is_instance_valid(parent)
		or not parent is Control
	):
		return null
	if (
		not (max_cards is int or max_cards is float)
		or not is_finite(max_cards)
		or max_cards != floor(max_cards)
		or max_cards < 1
		or max_cards > 20
		or not parent.is_visible_in_tree()
	):
		return null
	var shelf := ShardPilotPromotionShelf.new()
	parent.add_child(shelf)
	if not shelf.populate(self, store, placement, context, int(max_cards)):
		shelf.dismiss()
		return null
	return shelf


func _shelf_card(card: ShardPilotPromotion, context: Dictionary) -> Dictionary:
	return _promotion_call(
		func(d: Variant) -> Dictionary:
			var row: Dictionary = d.current_row(card, context, true)
			if row.get("kind") != "shelf":
				return {}
			return {
				"title": row.title,
				"line": row.line,
				"path": row.path,
				"file": row.file.duplicate(),
				"has_demo": d.row_has_demo(row),
				"demo_fresh": d.is_demo_fresh(context)
			},
		{}
	)


func _shelf_demo_fresh(context: Dictionary) -> bool:
	return _promotion_call(func(d: Variant) -> bool: return d.is_demo_fresh(context), false)


func _shelf_current(cards: Array, context: Dictionary) -> Array:
	return _promotion_call(func(d: Variant) -> Array: return d.shelf_current(cards, context), [])


func _promotion_call(op: Callable, fallback: Variant) -> Variant:
	if _client == null:
		return fallback
	return _call_core(
		func() -> Variant:
			if _client.promotions == null or not _client.promotions._alive():
				return fallback
			return op.call(_client.promotions.display)
	)


func remote_config_value(key: Variant) -> Variant:
	# null is the documented "absent" sentinel; a non-String key can match
	# nothing, so the never-fail getters answer it with their fallback.
	if not (key is String):
		return null
	return _rc_get(func(rc: Variant) -> Variant: return rc.get_value(key), null)


func remote_config_string(key: Variant, default: Variant) -> Variant:
	# Typed getters never fail: default on missing key AND type mismatch.
	# The DEFAULT param is Variant too (the Variant
	# audit's missing half): a wrong-typed default (null, a decoded JSON
	# scalar) must ride back verbatim on the miss path, never trap the
	# caller's frame with an engine script error; a stored value of the
	# getter's type always wins over whatever the default is.
	if not (key is String):
		return default
	return _rc_get(func(rc: Variant) -> Variant: return rc.get_string(key, default), default)


func remote_config_number(key: Variant, default: Variant) -> Variant:
	if not (key is String):
		return default
	return _rc_get(func(rc: Variant) -> Variant: return rc.get_number(key, default), default)


func remote_config_boolean(key: Variant, default: Variant) -> Variant:
	if not (key is String):
		return default
	return _rc_get(func(rc: Variant) -> Variant: return rc.get_boolean(key, default), default)


func remote_config_values() -> Variant:
	# null is the documented "no cache" sentinel.
	return _rc_get(func(rc: Variant) -> Variant: return rc.get_values(), null)


func remote_config_version() -> Variant:
	return _rc_get(func(rc: Variant) -> Variant: return rc.get_version(), null)


## Route one RC getter into the core (worker job on the threaded runtime).
## The fallback answers before init and while RC is not configured — the
## getters never fail (defold sdk.lua getter parity: they bypass the
## not_initialized error shape, a default is not an error).
func _rc_get(op: Callable, fallback: Variant) -> Variant:
	if _client == null:
		return fallback
	return _call_core(
		func() -> Variant:
			var rc: Variant = _client.remote_config()
			if rc == null:
				return fallback
			return op.call(rc)
	)


func session_start(props: Variant = {}) -> Dictionary:
	if _client == null:
		return _not_initialized()
	return _call_core(func() -> Dictionary: return _client.session_start(props))


func session_end(reason: Variant = "session_end") -> Dictionary:
	if _client == null:
		return _not_initialized()
	return _call_core(func() -> Dictionary: return _client.session_end(reason))


func screen_view(screen_name: Variant, props: Variant = {}) -> Dictionary:
	if _client == null:
		return _not_initialized()
	return _call_core(func() -> Dictionary: return _client.screen_view(screen_name, props))


func feature_used(feature_key: Variant, props: Variant = {}) -> Dictionary:
	if _client == null:
		return {"ok": false, "error": _TUTORIAL.NO_CLIENT}
	return _call_core(func() -> Dictionary: return _client.feature_used(feature_key, props))


func start_tutorial(tutorial_id: Variant, options: Variant = {}) -> ShardPilotTutorial:
	if _client == null:
		return _TUTORIAL.make_refused(_TUTORIAL.NO_CLIENT)
	return _call_core(
		func() -> ShardPilotTutorial: return _client.start_tutorial(self, tutorial_id, options)
	)


## Typed progression verb: emits the canonical `level_start`. level_id is a
## non-empty String and attempt an integer in 1..65535; extras in props
## ride along with the typed keys winning. The refusals are
## level_id_required and invalid_attempt, answered BEFORE the event is
## built — the consent gate, the session attach, the queue and the spool
## are track()'s, unchanged, and a refused consent still answers with
## track()'s own code.
func track_level_start(level_id: Variant, attempt: Variant, props: Variant = {}) -> Dictionary:
	if _client == null:
		return _not_initialized()
	var source_refusal := _refuse_non_client_source()
	if source_refusal != "":
		return _record_refusal(source_refusal)
	var built := _PROGRESSION.level_start(level_id, attempt, props)
	if built["error"] != "":
		return _record_refusal(built["error"])
	return _call_core(
		func() -> Dictionary: return _client.track(_PROGRESSION.LEVEL_START, built["props"])
	)


## Typed progression verb: emits the canonical `level_complete`.
## duration_ms is an integer in 0..4294967295; score is the same or null
## (absent, never sent as 0). Adds invalid_duration and invalid_score to
## the refusals above.
func track_level_complete(
	level_id: Variant,
	attempt: Variant,
	duration_ms: Variant,
	score: Variant = null,
	props: Variant = {}
) -> Dictionary:
	if _client == null:
		return _not_initialized()
	var source_refusal := _refuse_non_client_source()
	if source_refusal != "":
		return _record_refusal(source_refusal)
	var built := _PROGRESSION.level_complete(level_id, attempt, duration_ms, score, props)
	if built["error"] != "":
		return _record_refusal(built["error"])
	return _call_core(
		func() -> Dictionary: return _client.track(_PROGRESSION.LEVEL_COMPLETE, built["props"])
	)


## Typed progression verb: emits the canonical `level_fail`. fail_reason is
## an optional String (empty means absent); a non-String is refused with
## invalid_fail_reason rather than put on the wire under a key the schema
## types as a string.
func track_level_fail(
	level_id: Variant,
	attempt: Variant,
	duration_ms: Variant,
	fail_reason: Variant = "",
	props: Variant = {}
) -> Dictionary:
	if _client == null:
		return _not_initialized()
	var source_refusal := _refuse_non_client_source()
	if source_refusal != "":
		return _record_refusal(source_refusal)
	var built := _PROGRESSION.level_fail(level_id, attempt, duration_ms, fail_reason, props)
	if built["error"] != "":
		return _record_refusal(built["error"])
	return _call_core(
		func() -> Dictionary: return _client.track(_PROGRESSION.LEVEL_FAIL, built["props"])
	)


## `options` is the per-event options dictionary. Its one key, `schema_version`,
## selects the event's schema version: an integer in 1..65535, 1 when absent.
## Any other value or key answers schema_version_invalid before the event is
## queued; the version is never coerced or substituted.
func track(
	event_name: Variant, props: Variant = {}, context: Variant = {}, options: Variant = {}
) -> Dictionary:
	if _client == null:
		return _not_initialized()
	return _call_core(
		func() -> Dictionary: return _client.track(event_name, props, context, options)
	)


func flush(timeout_seconds: Variant = 10.0) -> Dictionary:
	var result: Dictionary
	if _client == null:
		result = _not_initialized()
	else:
		var duration := _timeout_ms(timeout_seconds)
		if duration < 0:
			result = {"ok": false, "error": "invalid_timeout_seconds"}
		else:
			result = await _await_flush(_client, _runtime, Time.get_ticks_msec() + duration)
	# Unstarted/interrupted calls have no core verdict. Keep the full public
	# shape without consuming history or replacing metadata from a core result.
	result.merge({"rejected": 0, "rejections": []})
	return result


## The final slice of a shutdown budget reserved for worker finalization:
## one quarter of the timeout, at most 250 ms. The flush gets the rest, so a
## 200 ms shutdown leaves the worker 50 ms and a 1 s one leaves it 250 ms.
static func _finalization_slice_ms(duration_ms: int) -> int:
	return mini(250, duration_ms / 4)


static func _timeout_ms(value: Variant) -> int:
	if not (value is int or value is float):
		return -1
	if not is_finite(float(value)) or value < 0 or value > 9007199254740:
		return -1
	return ceili(float(value) * 1000.0)


## Completion is independent of host callback delivery: replacement may discard
## old callbacks but cannot erase a finished job. Only the result cell is locked;
## waiting yields frames and never waits on a worker semaphore or joins a thread.
func _await_core(client: _CLIENT, runtime: _WORKER, job: Callable, deadline: int) -> Dictionary:
	if _client != client or _runtime != runtime:
		return {"done": false}
	if runtime == null:
		return {"done": true, "value": _run_poll_job(client, job)}
	var box: Array = []
	var completion_guard := Mutex.new()
	runtime.post(
		func() -> void:
			var value: Variant = job.call()
			completion_guard.lock()
			box.append(value)
			completion_guard.unlock()
	)
	while true:
		completion_guard.lock()
		var ready := not box.is_empty()
		var value: Variant = box[0] if ready else null
		completion_guard.unlock()
		if ready:
			# Callback reentry cannot invalidate this completed value.
			_drain_host_callbacks(client, runtime)
			return {"done": true, "value": value}
		if _client != client or _runtime != runtime or Time.get_ticks_msec() >= deadline:
			return {"done": false}
		if not is_inside_tree():
			_process(0.0)
		await _scene_tree().process_frame
	return {"done": false}


## Deliver only the current owner's host callbacks, whether a frame or an
## awaited job drives the drain. Reentry cannot continue the superseded queue.
func _drain_host_callbacks(client: _CLIENT, runtime: _WORKER) -> bool:
	if _client != client or _runtime != runtime:
		return false
	for callback: Callable in runtime.take_marshaled():
		callback.call()
		if _client != client or _runtime != runtime:
			return false
	return true


func _await_flush(
	client: _CLIENT, runtime: _WORKER, deadline: int, ending: bool = false
) -> Dictionary:
	var start := await _await_core(
		client,
		runtime,
		func() -> Dictionary:
			if ending:
				var ended: Dictionary = client._flush_lifecycle.begin_shutdown(client)
				if not ended["ok"]:
					return {"result": ended}
			return {"waiter": client._flush_lifecycle.begin_flush(client, deadline)},
		deadline
	)
	if not start["done"]:
		return {"ok": false, "error": "shutdown" if _client != client else "pending"}
	var begun: Dictionary = start["value"]
	if begun.has("result"):
		return begun["result"]
	var waiter: Dictionary = begun["waiter"]
	var pending := {"ok": false, "error": "pending"}
	while true:
		var step := await _await_core(
			client,
			runtime,
			func() -> Dictionary: return client._flush_lifecycle.poll_flush(client, waiter),
			deadline
		)
		if step["done"]:
			var state: Dictionary = step["value"]
			pending = state["result"]
			if state["done"]:
				return pending
		if _client != client or _runtime != runtime:
			return {"ok": false, "error": "shutdown"}
		if not step["done"] or Time.get_ticks_msec() >= deadline:
			return pending
		if not is_inside_tree():
			_process(0.0)
		await _scene_tree().process_frame
	return pending


func persist() -> Dictionary:
	if _client == null:
		return _not_initialized()
	return _call_core(func() -> Dictionary: return _client.persist())


## Ends once, awaits the final flush and retains the first result for repeats.
func shutdown(timeout_seconds: Variant = 10.0) -> Dictionary:
	if not _shutdown_call.is_empty():
		var existing := _shutdown_call
		while not existing["done"]:
			await _scene_tree().process_frame
		return (existing["result"] as Dictionary).duplicate(true)
	if _client == null:
		return _not_initialized()
	var duration := _timeout_ms(timeout_seconds)
	if duration < 0:
		return {"ok": false, "error": "invalid_timeout_seconds"}
	var operation := {"done": false, "result": {}}
	_shutdown_call = operation
	_purchase.close()
	# The host now owns the awaited shutdown, including when it starts inside
	# a provider called by the synchronous quit window.
	_release_quit_flush_takeover()
	var client := _client
	var runtime := _runtime
	var deadline := Time.get_ticks_msec() + duration
	# The deadline includes a bounded final durability/teardown slice.
	var flush_deadline := deadline - _finalization_slice_ms(duration)
	var flushed := await _await_flush(client, runtime, flush_deadline, true)
	var finished := await _await_core(
		client, runtime, func() -> Dictionary: return client.shutdown(flushed), deadline
	)
	var result: Dictionary = (
		finished["value"] if finished["done"] else {"ok": false, "error": "shutdown"}
	)
	if _client == client and _runtime == runtime:
		if not finished["done"]:
			result = {"ok": false, "error": "spool_persist_failed"}
			# A late finalizer cannot write after a replacement takes ownership.
			client.mark_superseded()
			var issue: Dictionary = client._observability.redact(
				{
					"level": "error",
					"scope": "runtime",
					"status": "failed",
					"code": "spool_persist_failed",
					"message": "Shutdown finalization did not complete before its deadline."
				}
			)
			_deliver_diagnostic(
				issue, client._observability.prepare_log("error", issue), client, runtime
			)
		# The failure hook may itself install a replacement.
		if _client == client and _runtime == runtime:
			_drain_missed = true
			_teardown_runtime()
			_remove_logger_sink()
			_release_quit_flush_takeover()
			_client = null
			_pending_init_flush = null
	operation["result"] = result.duplicate(true)
	operation["done"] = true
	return result.duplicate(true)


## Oldest-first diagnostic copies; reads share the core worker with publishes.
func get_rejections() -> Array:
	if _client == null:
		return []
	return _call_core(func() -> Array: return _client.get_rejections())


func snapshot() -> Dictionary:
	# Diagnostics counters copy; empty before init.
	if _client == null:
		return {}
	return _call_core(func() -> Dictionary: return _client.snapshot())


func discard_parked_consent_receipts(actor_identifier: Variant) -> int:
	if _client == null:
		return 0
	return _call_core(
		func() -> int: return _client.discard_parked_consent_receipts(actor_identifier)
	)


## The progression schemas pin `source` to the constant `client`, and the
## envelope carries the CONFIGURED source: a dedicated server initialized
## with source "server" or "backend" would emit events the canonical schema
## cannot accept, rejected per event inside an accepted batch. The verbs
## refuse instead, mirroring the Go SDK's backend pin.


## Typed ad verb: emits the canonical `ad_impression_revenue`. Required:
## impression_id, network, a non-negative integer revenue_micros (millionths
## of a currency unit) and a three-character currency, upper-cased. The four
## optional strings are omitted when empty. There is NO props parameter: that
## schema sets additionalProperties to false, so an undeclared key would make
## the ingest reject the event.
##
## Consent has two gates and this SDK owns one. The consent-first gate is
## track()'s, unchanged. The ingest additionally requires the workspace's
## `ad_revenue` consent posture and suppresses the event per
## event, inside an ACCEPTED batch, with status
## `suppressed_ad_revenue_consent` when that grant is missing — this SDK's
## consent body carries the analytics decision only, so it can neither see nor
## set that grant.
func track_ad_impression_revenue(
	impression_id: Variant,
	network: Variant,
	revenue_micros: Variant,
	currency: Variant,
	revenue_precision: Variant = "",
	ad_unit: Variant = "",
	ad_format: Variant = "",
	placement: Variant = ""
) -> Dictionary:
	if _client == null:
		return _not_initialized()
	var source_refusal := _refuse_non_client_source()
	if source_refusal != "":
		return _record_refusal(source_refusal)
	var built := _PROGRESSION.ad_impression_revenue(
		impression_id,
		network,
		revenue_micros,
		currency,
		revenue_precision,
		ad_unit,
		ad_format,
		placement
	)
	if built["error"] != "":
		return _record_refusal(built["error"])
	return _call_core(
		func() -> Dictionary: return _client.track_ad_impression_revenue(built["props"])
	)


## Mutate counters on their owning worker, exactly once before delegation.
func _record_refusal(code: String) -> Dictionary:
	return _call_core(func() -> Dictionary: return _client.record_refusal(code))


func _refuse_non_client_source() -> String:
	if _client.config.get("source", "client") != "client":
		return "source_not_client"
	return ""


func _not_initialized() -> Dictionary:
	return {"ok": false, "error": NOT_INITIALIZED}


# ── runtime execution internals ─────────────────────────────────────────────


## Run one core operation: marshaled onto the worker thread (blocking on
## its bounded completion) when the threaded runtime is active, inline on
## the single-threaded poll driver.
func _call_core(job: Callable) -> Variant:
	if _runtime != null:
		return _runtime.run_sync(job)
	# Defer diagnostics through the public mutation, while preserving inline
	# token-provider completion. Lifecycle jobs also defer other host callbacks.
	return _run_diagnostic_job(_client, job)


func _run_diagnostic_job(client: _CLIENT, job: Callable) -> Variant:
	client._observability.begin_operation()
	var value: Variant = job.call()
	client._observability.end_operation(client)
	return value


func _run_poll_job(client: _CLIENT, job: Callable) -> Variant:
	# Finish state/storage work before a host callback can replace its owner.
	var previous: Variant = client._host_marshal
	var pending: Array[Callable] = []
	client._host_marshal = func(callback: Callable) -> void: pending.append(callback)
	var value: Variant = _run_diagnostic_job(client, job)
	client._host_marshal = previous
	for callback: Callable in pending:
		if _client != client:
			break
		callback.call()
	return value


## Crash-facade router (called by ShardPilotCrash): runs `op` against the
## core crash client through _call_core. `not_configured` answers when the
## client is live but the crash plane is not configured (no
## crash_url); the caller supplies the pre-init shape itself.
func _crash_call(op: Callable, not_configured: Dictionary) -> Dictionary:
	if _client == null:
		return not_configured
	var result: Variant = _call_core(
		func() -> Variant:
			var core: Variant = _client.crash()
			if core == null:
				return null
			return op.call(core)
	)
	if result == null:
		return not_configured
	return result


## Whether an initialized client is live (crash-facade pre-init check).
func _has_client() -> bool:
	return _client != null


## Internal seam for ShardPilotGameplay and stateful handles: runs `op(client)`
## on the owning thread when initialized, or returns `fallback`.
func _gameplay_call(op: Callable, fallback: Variant) -> Variant:
	if _client == null:
		return fallback
	return _call_core(func() -> Variant: return op.call(_client))


## Internal seam for handles bound to a specific client instance: returns
## `fallback` if that client has since been shut down or replaced.
func _gameplay_call_for(owner: Variant, op: Callable, fallback: Variant) -> Variant:
	if _client == null or _client != owner:
		return fallback
	return _call_core(func() -> Variant: return op.call())


## Register the crash plane's Logger sink with the engine (main thread; at
## init, never at plugin enable). No-op when the crash plane is not
## configured.
func _install_logger_sink() -> void:
	if _client == null:
		return
	var sink: Variant = _call_core(func() -> Variant: return _client.crash_logger_sink())
	if sink is Logger:
		_logger_sink = sink
		OS.add_logger(sink)


func _remove_logger_sink() -> void:
	if _logger_sink is Logger:
		OS.remove_logger(_logger_sink)
	_logger_sink = null


## A close/back request is cancellable by the host. Terminal session and
## crash effects belong to actual tree teardown. When the SDK owns quit,
## this handler performs its bounded flush and asks the engine to quit.
func _handle_quit_request() -> void:
	if _client == null or not _quit_flush_active:
		return
	_bounded_network_flush()
	# Host callbacks in the window can release or replace quit ownership.
	if _quit_flush_active:
		_request_host_quit()


## Synchronous-persist row execution. Threaded runtime: the
## blocking bounded drain handoff — block until the worker persisted or
## the hard deadline expired; on expiry proceed WITHOUT seizing the
## worker's handles (single-owner holds on the failure path; whatever
## persisted stands, and the un-cleared session sentinel honestly reports
## the exit abnormal next launch). Single-threaded driver: the main thread
## owns the records and persists directly. The reason selects the crash
## plane's sentinel step ("quit" clears; "paused" marks suspended).
func _lifecycle_persist(deadline_ms: int, reason: String) -> void:
	if reason in ["paused", "background"]:
		_session_backgrounded = true
	if _client == null:
		return
	if _runtime != null:
		# The latest handoff outcome rules the teardown join decision: a
		# completed drain proves the worker responsive again, a missed one
		# marks it must-not-join (the drain deadline-expiry rule).
		var client := _client
		var sample := client.session_clock_sample()
		_drain_missed = not _runtime.drain(
			func() -> void: client.drain_persist(reason, sample), deadline_ms
		)
		if reason in ["paused", "background"] and not _drain_missed:
			_runtime.continue_delivery(client.advance_pause_delivery, deadline_ms)
	else:
		_run_poll_job(_client, _client.drain_persist.bind(reason))


## Actual tree teardown performs one bounded disk-only terminal drain,
## including final-frame host work, then stops or abandons the runtime.
func _teardown_backstop() -> void:
	_purchase.close()
	if _client != null:
		_lifecycle_persist(_drain_deadline_quit_ms, "quit")
	_teardown_runtime()
	_remove_logger_sink()
	# A quit_flush_enabled client leaving the tree without
	# shutdown() (plugin disabled / autoload removed) must hand quit
	# handling back — the takeover set auto_accept_quit = false, and with
	# this node gone nothing would ever answer a close request again.
	_release_quit_flush_takeover()


## Stop the runtime worker. After a COMPLETED drain (or a clean core
## shutdown) the worker is provably responsive and is joined — the join is
## never the deadline-bounded step. After a drain that MISSED
## its deadline there is no completion signal to join after: the worker is
## abandoned instead (stop-flagged so it exits on its own once its
## blocking step returns; parked so the Thread object stays referenced;
## reaped opportunistically from _process and later teardowns). Whatever
## it still persists stands — ownership is never seized.
func _teardown_runtime() -> void:
	_reap_abandoned()
	if _runtime == null:
		return
	if _drain_missed:
		_runtime.stop_abandon()
		_abandoned.append(_runtime)
	else:
		_runtime.stop_join()
	_drain_missed = false
	_runtime = null


## Collect abandoned workers whose threads have since exited. Never blocks.
func _reap_abandoned() -> void:
	if _abandoned.is_empty():
		return
	var still_running: Array = []
	for worker: _WORKER in _abandoned:
		if not worker.try_reap():
			still_running.append(worker)
	_abandoned = still_running


## The SceneTree whose quit behavior the SDK manages. The autoload is
## always inside the tree in production; the main-loop fallback keeps the
## quit_flush_enabled takeover exercisable on a standalone facade instance (tests).
func _scene_tree() -> SceneTree:
	if is_inside_tree():
		return get_tree()
	return Engine.get_main_loop() as SceneTree


## quit_flush_enabled knob (desktop-only, default off): take over quit handling so
## the close request reaches _notification with the app still alive, run
## the bounded network flush, then quit. Documented: must not be combined
## with the host's own quit interception.
func _apply_quit_flush_takeover() -> void:
	_quit_flush_active = false
	if _client == null or _client.config.get("quit_flush_enabled", false) != true:
		return
	if OS.get_name() not in ["Windows", "macOS", "Linux"]:
		return
	var tree := _scene_tree()
	if tree == null:
		return
	tree.auto_accept_quit = false
	_quit_flush_active = true


func _release_quit_flush_takeover() -> void:
	var tree := _scene_tree()
	if _quit_flush_active and tree != null:
		tree.auto_accept_quit = true
	_quit_flush_active = false


## The quit_flush_enabled window: attempt the final network flush under a hard
## deadline of a few hundred ms, pumping the pipeline while waiting. A
## flush that cannot complete inside the window degrades to the drain
## persist that follows — undelivered events ride the spool.
func _bounded_network_flush() -> void:
	var deadline := Time.get_ticks_msec() + _quit_flush_deadline_ms
	while Time.get_ticks_msec() < deadline:
		var result: Dictionary = _call_core(func() -> Dictionary: return _client.flush())
		if result["ok"]:
			return
		if _runtime != null:
			# The quit window blocks the main thread, so _process cannot run:
			# the loop does _process's marshal-drain duty itself — a Mode B
			# mint marshals the host token_provider to the MAIN thread and
			# could never complete inside the window otherwise.
			# Same identity rule as _process: a host callback may shutdown()
			# or init() from inside this window, and the tick below would then
			# touch a cleared or superseded pair.
			var qruntime: _WORKER = _runtime
			var qclient: _CLIENT = _client
			for callback: Callable in qruntime.take_marshaled():
				callback.call()
				if _runtime != qruntime or _client != qclient or not _quit_flush_active:
					return
			qruntime.post_tick(func() -> void: qclient.pump())
		else:
			_run_poll_job(_client, _client.pump)
		OS.delay_usec(1000)


## Seam for the quit_flush_enabled SceneTree.quit() call (test-overridable).
func _request_host_quit() -> void:
	var tree := _scene_tree()
	if tree != null:
		tree.quit()
