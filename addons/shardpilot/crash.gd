class_name ShardPilotCrash
extends RefCounted
## Crash-plane public facade, reachable as ShardPilot.crash.
##
## Part of the SemVer public API surface. State-changing calls return
## Dictionary {ok: bool, error: String} with error == "" on success;
## is_enabled() returns {enabled: bool, reason: String} with reason "" while
## enabled ("opt_out" | "settings_read_failed" | "host_assert_absent" for a
## configured plane; "not_initialized" before ShardPilot.init;
## "crash_not_configured" when init carried no crash_url).
##
## Every call routes through the ShardPilot autoload into the core crash
## client (worker thread on threaded runtimes), so the single-owner and
## single-thread-execution invariants hold. Calls are main-thread-only like
## the rest of the public surface.

const NOT_INITIALIZED := "not_initialized"
const NOT_CONFIGURED := "crash_not_configured"

var _facade: Node = null


## Internal wiring (the ShardPilot autoload binds itself at construction).
func _bind_facade(facade: Node) -> void:
	_facade = facade


## Record a breadcrumb attached to later crash reports (bounded ring;
## refused while the plane is disabled; cleared on opt-out). Params are
## Variant like the whole public surface: non-String
## parts refuse `invalid_breadcrumb` in the core instead of raising an
## engine error at the call boundary.
func record_breadcrumb(category: Variant, message: Variant) -> Dictionary:
	return _route(
		func(core: Variant) -> Dictionary: return core.record_breadcrumb(category, message)
	)


## Enable/disable crash reporting (legitimate-interest opt-out; persisted,
## fail-closed, marker-first — may return crash_persist_failed with the
## in-memory decision applied and an owed re-persist retrying). A non-bool
## argument refuses `invalid_enabled` in the core (defold parity).
func set_enabled(enabled: Variant) -> Dictionary:
	return _route(func(core: Variant) -> Dictionary: return core.set_enabled(enabled))


func is_enabled() -> Dictionary:
	if _facade == null or not _facade._has_client():
		return {"enabled": false, "reason": NOT_INITIALIZED}
	return _facade._crash_call(
		func(core: Variant) -> Dictionary: return core.is_enabled_state(),
		{"enabled": false, "reason": NOT_CONFIGURED}
	)


## Emit a non-fatal report (sampled/deduped/capped). A non-Dictionary
## error_data refuses `invalid_event` in the core (defold parity — the
## never-reject rule covers weird VALUES inside the Dictionary, not a
## wrong-typed argument as a whole).
func emit(error_data: Variant) -> Dictionary:
	return _route(func(core: Variant) -> Dictionary: return core.emit(error_data))


## Emit a fatal report — NEVER sampled.
func emit_fatal(error_data: Variant) -> Dictionary:
	return _route(func(core: Variant) -> Dictionary: return core.emit_fatal(error_data))


## Next-launch abnormal-termination path (also auto-run at init).
func capture_previous() -> Dictionary:
	return _route(func(core: Variant) -> Dictionary: return core.capture_previous())


## Resend the pending crash backlog (serial, oldest first, backpressure-
## aware).
func resend_pending() -> Dictionary:
	return _route(func(core: Variant) -> Dictionary: return core.resend_pending())


func _route(op: Callable) -> Dictionary:
	if _facade == null or not _facade._has_client():
		return {"ok": false, "error": NOT_INITIALIZED}
	return _facade._crash_call(op, {"ok": false, "error": NOT_CONFIGURED})
