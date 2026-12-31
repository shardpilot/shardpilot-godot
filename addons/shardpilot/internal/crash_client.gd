extends RefCounted
## INTERNAL — not public API (SemVer excluded).
##
## Crash-plane client (two-tier honest posture; behavioral
## reference shardpilot-defold v0.9.1 crash/client.lua):
##
## Tier 1 — script errors: drains the registered Logger sink's intake ring,
## applies the capture policy (per-site dedupe keyed file:line+code, session
## cap, deterministic sampling; emit_fatal NEVER sampled), builds reports,
## encodes ONCE at capture, persists write-ahead to the pending sidecar, and
## POSTs to {crash_url}/api/v1/crashes/ingest under the static
## crash:write key. Resends are byte-identical; the server de-duplicates on
## the embedded crash_id. Classifier: 401 AND 403 terminal (stricter than
## the events plane), 0/429/5xx and typed disabled-kind refusals retry with
## backpressure; other refusals are permanent.
##
## Tier 2 — native crashes: next-launch abnormal-termination MARKER only.
## A session sentinel is armed at init IFF the plane is enabled
## for THIS launch; clean exits clear it; PAUSED marks cleanly-suspended
## (kill-while-suspended is not abnormal); a surviving sentinel produces a
## metadata.kind "abnormal_termination" report next launch — no native stack, never
## fabricated — and only while the plane is enabled THAT launch (otherwise
## cleared silently). NO in-process native capture exists in release
## exports; the optional native sidecar is a v2 seam (the probe below is the
## entire v1 footprint).
##
## Opt-out (legitimate interest, fail-closed): default ON desktop/mobile
## with no first-run decision; persisted set_enabled(false) honored every
## later launch; unreadable/malformed settings fail CLOSED
## (settings_read_failed). Durable opt-out is marker-first:
## tombstone marker BEFORE the settings update, removed only after the
## settings durably hold the opt-out. Web exception: user:// is
## evictable, so absence never means ON — the plane starts DISABLED each Web
## launch unless the host asserts web_crash_host_assert_enabled for that launch, and
## a readable persisted opt-out still wins. The opt-out gates COLLECTION and
## EGRESS both: disabling also recalls transport-QUEUED sends (removing
## their write-ahead copies — a started send settles on its own merits) and
## a disabled client still runs the pending-sidecar TTL prune.

const Clock := preload("res://addons/shardpilot/internal/clock.gd")
const Ids := preload("res://addons/shardpilot/internal/ids.gd")
const LoggerSink := preload("res://addons/shardpilot/internal/logger_sink.gd")
const Storage := preload("res://addons/shardpilot/internal/storage.gd")
const Transport := preload("res://addons/shardpilot/internal/transport.gd")
const Version := preload("res://addons/shardpilot/version.gd")

## Native-sidecar probe seam: the single v1 interface boundary toward an
## optional (v2) native crash sidecar. Probed at init via
## Engine.has_singleton() + ClassDB.class_exists(); v1 ships no sidecar.
const SIDECAR_PROBE_NAME := "ShardPilotCrashSidecar"

## Fixed content of the crash opt-out tombstone marker file (marker-first
## durable opt-out ordering).
const TOMBSTONE_CONTENT := "optout"

## Pending-report retention TTL. The prune runs even while the crash plane
## is disabled, so an opted-out install keeps no crash bodies past the
## window (the millisecond bound lives in storage.gd; the constants test
## pins their agreement).
const PENDING_REPORT_TTL_DAYS := 7

const ROUTE_INGEST := "/api/v1/crashes/ingest"

## Report kinds (structurally distinct — an abnormal-termination report
## never fakes a script_error shape or carries a fabricated stack). SDK-local:
## they ride metadata.kind and the grouping components, never the contract's
## top-level `kind` (see _base_report).
const KIND_SCRIPT_ERROR := "script_error"
const KIND_ABNORMAL_TERMINATION := "abnormal_termination"

## Breadcrumb ring bounds (defold shape: 50 most-recent entries).
const MAX_BREADCRUMBS := 50
const MAX_BREADCRUMB_CATEGORY_CHARS := 64
const MAX_BREADCRUMB_MESSAGE_CHARS := 256

## Non-fatal volume defaults: every report is sent (no sampling), at most
## one hundred admitted reports per session. Fatal reports bypass both.
const DEFAULT_CRASH_SAMPLE_EVERY := 1
const DEFAULT_CRASH_SESSION_MAX_REPORTS := 100

## In-session fallback store for reports whose durable persist failed:
## bounded like the sidecar (defold parity), oldest non-fatal evicted first,
## a fatal entry never evicted to admit a non-fatal one. Does NOT survive a
## restart — disk is the durable path.
const MAX_IN_MEMORY_PENDING := 8
const MAX_IN_MEMORY_BODY_BYTES := 65536
const MAX_IN_MEMORY_TOTAL_BYTES := 393216

## Sentinel-carry bound: undischarged abnormal-termination
## evidence entries retained across launches, aligned with the pending
## sidecar's entry cap (each entry is a few hundred bytes of marker data).
const MAX_CARRY_EVIDENCE := 8

## Bounded tail of user://logs/godot.log attached to abnormal-termination
## reports under the crash_log_tail_enabled opt-in (default OFF — the log carries
## arbitrary game prints; PII surface).
const LOG_TAIL_MAX_BYTES := 16384
const LOG_FILE_PATH := "user://logs/godot.log"

## Host-supplied report-data bounds.
const MAX_CONTEXT_KEYS := 32
## Context keys the SDK stamps itself; the host-map shed rung keeps exactly
## these (plus "truncated") so the report never loses its own identity.
const _SDK_CONTEXT_KEYS: Array[String] = [
	"runtime",
	"runtime_version",
	"sdk_version",
	"error_function",
	"error_file",
	"error_line",
	"backtrace_available",
	"previous_launch_id",
	"session_started_at",
	"detected_at",
	"duration_upper_bound_ms",
	"confirmed_crash",
	"truncated",
]
const MAX_TEXT_CHARS := 512
## Depth bound for host-supplied container values coerced into the context
## string map — matches the events plane's snapshot depth.
const MAX_VALUE_SNAPSHOT_DEPTH := 4
## Width bound for the same coerced containers — entries
## copied per Dictionary/Array level, coherent with MAX_CONTEXT_KEYS (the
## crash plane's own map-width budget). The walk BREAKS at the cap, so a
## very large host container costs a bounded copy, never a full walk.
const MAX_VALUE_SNAPSHOT_ENTRIES := 32

## True while crash reporting is enabled for this launch; `enabled_reason`
## says why not ("" while enabled): "opt_out" | "settings_read_failed" |
## "host_assert_absent" (Web).
var enabled := false
var enabled_reason := ""

var config: Dictionary
var stats: Dictionary = {}

var _storage: Storage
var _clock: Clock
var _ids: Ids
var _transport: Transport
var _ready_transport: Transport
var _ready_factory: Callable
var _ready_epoch := 0
var _ready_value := ""
var _ready_scope := ""
var _ready_at := 0
var _ready_attempted := false
var _ready_due := false
var _scope: Dictionary
var _diagnose_hook: Variant = null
## Returns the CURRENT anonymous id (the canonical crash actor the ingest
## service hashes for diagnostics consent + erasure; never stored raw).
var _identity: Variant = null

## Platform seams (injectable for tests; engine truth by default).
var _web_runtime := false
var _release_export := false
var _call_stacks_setting := false

var _sink: LoggerSink
var _breadcrumbs: Array = []
var _native_sidecar_present := false

## Tier-1 volume state. The non-fatal cap is PER SESSION: _session_emitted
## counts against the analytics session _volume_session_id and resets when
## it rotates ("" = the pre-session launch window). Site dedupe and the
## deterministic sample counter are per launch (per client instance).
var _sample_every := DEFAULT_CRASH_SAMPLE_EVERY
var _session_cap := DEFAULT_CRASH_SESSION_MAX_REPORTS
var _sample_counter := 0
var _session_emitted := 0
var _volume_session_id := ""
var _site_seen: Dictionary = {}

## Owed opt-out re-persist: retried at every crash-plane
## dispatch point. Memory-only; the tombstone marker is the cross-launch
## fail-closed guard.
var _persist_owed := false
var _persist_owed_value := false

## Serial resend pass state (one pass at a time; strictly one report in
## flight — the shared single-flight transport enforces the wire side).
var _resend_active := false
var _resend_followup_wanted := false
var _resend_queue: Array = []
var _resend_index := 0
var _tokens_in_flight: Dictionary = {}
## Dispatches currently handed to the transport, as {request, token} rows
## matched by request identity: the opt-out recall needs
## the exact request Dictionary to cancel a still-QUEUED send —
## Transport.cancel_queued removes only never-started entries — the events
## plane's _publish_request shape, plural because live fatals dispatch
## immediately and can queue behind an active POST.
var _outstanding: Array = []
## Write-ahead tokens of RECALLED reports whose durable removal failed at
## recall time: retried at every crash-plane dispatch point and excluded
## from resend passes meanwhile, so a recalled report can never re-send
## while its removal is owed.
var _recall_removal_owed: Array = []
var _memory_pending: Array = []
var _memory_seq := 0

## Headerless-retry pacing (docs/configuration.md "Pacing and retries"):
## the crash plane's own full-jitter backoff window, armed by
## consecutive retryable failures WITHOUT a Retry-After — the shared
## Transport.backoff_delay_seconds shape with independent state, like
## the events and consent planes. In-memory only: a relaunch starts
## fresh; the server's explicit Retry-After stays the only PERSISTED
## window.
var _resend_backoff_attempt := 0
var _resend_backoff_until_ms := -1
## Monotonic ticks_ms() deadlines for in-launch Retry-After and fatal-reserve waits.
var _retry_after_until_ticks := -1
var _retry_after_disk_ms := -1
var _reserve_until_ms := -1
var _reserve_disk_ms := -1
var _rng: RandomNumberGenerator = null

## Session sentinel state. Pause posture is lifecycle state, kept
## across consent flips without collecting a snapshot while disabled.
var _launch_id := ""
# Desired snapshot and last successful write are distinct. Null desired means
# disarmed; unequal snapshots mean write owed. Purge dominates both: only an
# observed deletion discharges condemned evidence (docs/crash.md transition table).
var _sentinel_suspended := false
var _sentinel_desired: Variant = null
var _sentinel_record: Variant = null
## Disarmed is not necessarily deleted. Retry only an observed failed clear;
## successful deletion makes later pumps IO-free at this seam.
var _sentinel_clear_owed := false
## Evidence deletion, guard release and stale-stamp removal complete separately.
## A later successful arm cannot discharge either cleanup obligation.
var _guard_release_owed := false
var _stamp_clear_owed := false
## Abnormal-termination evidence consumed from the sentinel/carry but not
## yet handed to a durable report (see
## _consume_previous_sentinel). Non-empty only between consume and the
## auto-run capture_previous inside _init.
var _pending_evidence: Array = []
## Carry entries whose discharge rewrite failed — retried at every
## crash-plane dispatch point (the _recall_removal_owed shape).
var _carry_discharge_owed: Array = []
## The disabled-launch evidence discard is owed —
## some condemned sentinel/stamp/carry file still exists on disk. A tombstone
## guards the next launch. Retried at every crash-plane dispatch point and
## re-armed by every later disabled boot until the files are actually
## gone (see _purge_disabled_evidence).
var _evidence_purge_owed := false
var _crash_stamp_path := ""

var _stack_warning_emitted := false


func _init(client_config: Dictionary, deps: Dictionary) -> void:
	config = client_config
	_storage = deps["storage"]
	_clock = deps["clock"]
	_ids = deps["ids"]
	_transport = deps["transport"]
	if _transport.has_method("set_clock"):
		_transport.set_clock(_clock)
	_scope = deps["scope"]
	if deps.get("rng") is RandomNumberGenerator:
		_rng = deps["rng"]
	else:
		_rng = RandomNumberGenerator.new()
		_rng.randomize()
	if deps.get("diagnose") is Callable:
		_diagnose_hook = deps["diagnose"]
	if deps.get("identity") is Callable:
		_identity = deps["identity"]
	_web_runtime = bool(deps.get("crash_web_runtime", OS.get_name() == "Web"))
	_release_export = bool(deps.get("crash_release_export", OS.has_feature("template_release")))
	_call_stacks_setting = bool(
		deps.get(
			"crash_call_stacks_setting",
			ProjectSettings.get_setting("debug/settings/gdscript/always_track_call_stacks", false)
		)
	)
	# The hybrid seam: v1 only PROBES for the optional native sidecar and
	# records the answer; no sidecar ships and nothing else binds to it.
	_native_sidecar_present = (
		Engine.has_singleton(SIDECAR_PROBE_NAME) or ClassDB.class_exists(SIDECAR_PROBE_NAME)
	)
	_reset_stats()
	_resolve_volume_knobs()
	_launch_id = _ids.uuid_v4()
	_crash_stamp_path = Storage.crash_stamp_path(_scope)
	_resolve_enablement()
	_ready_factory = deps.get("crash_ready_transport", Callable())
	_load_readiness()
	_sink = LoggerSink.new()
	_sink.set_actor(_anonymous_id())
	_sink.set_locals_enabled(config.get("crash_locals_enabled", false) == true)
	_sink.set_collecting(enabled)
	if enabled:
		_warn_release_without_call_stacks()
	else:
		# A disabled client still honors the pending sidecar's retention TTL:
		# this maintenance read runs the read-side prune, so an opted-out (or
		# fail-closed) install keeps no crash bodies past the window. Nothing
		# is dispatched or retained; the result is discarded.
		_storage.load_pending_entries(_scope, _clock.unix_ms())
	_consume_previous_sentinel()
	if enabled:
		_arm_sentinel()
		# Auto-run of the next-launch path: reports the surviving
		# sentinel (if any) and resends the pending backlog.
		capture_previous()


func _reset_stats() -> void:
	stats = {
		"emitted": 0,
		"sampled_out": 0,
		"deduped": 0,
		"session_capped": 0,
		"accepted": 0,
		"suppressed": 0,
		"failed": 0,
		"rejected": 0,
		"dropped": 0,
		"canceled": 0,
		"persisted": 0,
		"persist_failed": 0,
		"truncated": 0,
		"sentinel_reports": 0,
		"resend_deferred_until_ms": -1,
		"last_error": "",
		"last_warning": "",
		"last_retry_after": -1,
	}


## Non-fatal reports use the validated integer N directly: 0 sends none,
## 1 keeps every report, and higher values keep each Nth report.
func _resolve_volume_knobs() -> void:
	_sample_every = int(config.get("crash_sample_every", DEFAULT_CRASH_SAMPLE_EVERY))
	var cap: Variant = config.get("crash_session_max_reports")
	if cap is int and int(cap) >= 1:
		_session_cap = int(cap)
	else:
		_session_cap = DEFAULT_CRASH_SESSION_MAX_REPORTS


# ── enablement (launch rule) ────────────────────────────────────────────────


## Resolve the plane's enablement for THIS launch. Order: tombstone marker
## (present -> disabled + consolidation re-run) -> settings record
## (unreadable/malformed -> fail closed; false -> opt_out) -> Web
## host-assert rule -> default ON (desktop/mobile fresh install).
func _resolve_enablement() -> void:
	if _storage.crash_optout_marker_present(_scope):
		# Launch rule: the marker IS the opt-out while the settings
		# write is owed. Re-run consolidation: settings first, marker removed
		# only once they durably hold the opt-out.
		enabled = false
		enabled_reason = "opt_out"
		_persist_owed = true
		_persist_owed_value = false
		return
	var decision: Variant = null
	if _storage.record_file_exists(_scope, Storage.RECORD_CRASH_SETTINGS):
		var record: Variant = _storage.read_record(_scope, Storage.RECORD_CRASH_SETTINGS)
		if record is Dictionary and (record as Dictionary).get("crash_enabled") is bool:
			decision = (record as Dictionary)["crash_enabled"]
		else:
			# The record exists but is unreadable or carries a malformed
			# decision: the player may have opted out — fail CLOSED.
			enabled = false
			enabled_reason = "settings_read_failed"
			return
	if decision == false:
		enabled = false
		enabled_reason = "opt_out"
		return
	if _web_runtime:
		# On Web absence never means ON (user:// is evictable
		# IndexedDB — eviction after an opt-out must not re-open collection).
		# The plane is host-asserted per launch; a persisted enable record
		# does not substitute for the assertion (host-asserted, NOT
		# storage-trusted), and a readable opt-out above already won.
		if config.get("web_crash_host_assert_enabled", false) == true:
			enabled = true
			enabled_reason = ""
		else:
			enabled = false
			enabled_reason = "host_assert_absent"
		return
	# Desktop/mobile: cleanly-absent record = fresh install = default ON;
	# a stored true is the same answer.
	enabled = true
	enabled_reason = ""


func is_enabled_state() -> Dictionary:
	return {"enabled": enabled, "reason": enabled_reason}


## Enable or disable crash reporting. Disabling stops COLLECTION and EGRESS:
## in-memory FIRST (collection halts, the breadcrumb ring is emptied, and
## every transport-QUEUED crash send is recalled BEFORE any IO beyond the
## recalled copies' removal), then the durable steps in the fixed
## order — (1) tombstone marker, (2) settings record, (3) sentinel clear —
## with the marker removed only after the settings durably hold the
## opt-out. A failed durable step returns crash_persist_failed with the
## in-memory decision applied and an owed re-persist retried at every
## crash-plane dispatch point.
##
## On Web the plane is host-asserted PER LAUNCH — a runtime
## enable is no more a substitute for the assertion than a stored one, so
## without web_crash_host_assert_enabled the in-memory enable is WITHHELD
## (collection stays off, the launch keeps reporting host_assert_absent)
## while the durable side still applies: clearing a persisted opt-out is
## how the player's re-enable choice reaches the next ASSERTED launch.
func set_enabled(value: Variant) -> Dictionary:
	if not (value is bool):
		return {"ok": false, "error": "invalid_enabled"}
	# Apply the NEW decision before any retry can collect evidence.
	var target: bool = value
	var withheld: bool = (
		target and _web_runtime and config.get("web_crash_host_assert_enabled", false) != true
	)
	if enabled != (target and not withheld):
		_ready_epoch += 1
		_ready_attempted = false
		_ready_due = false
	enabled = target and not withheld
	if enabled:
		enabled_reason = ""
	else:
		enabled_reason = "host_assert_absent" if withheld else "opt_out"
	if not enabled:
		_sentinel_desired = null
	elif _sentinel_desired == null:
		_sentinel_desired = _new_sentinel(_volume_session_id)
	if not target:
		# Opting out empties the ring: retained entries would otherwise
		# attach to the first report after a later re-enable, and a disabled
		# client must retain nothing new.
		_breadcrumbs = []
		_recall_queued_dispatches()
	_sink.set_collecting(enabled)
	_persist_owed_value = target
	_persist_owed = true
	if _persist_settings_chain(target):
		_persist_owed = false
		_sync_sentinel()
		if withheld:
			return {"ok": false, "error": "host_assert_absent"}
		return {"ok": true, "error": ""}
	stats["last_error"] = "crash_persist_failed"
	return {"ok": false, "error": "crash_persist_failed"}


## Decision persistence and evidence disposal are separate obligations. The purge
## entry enforces a durable guard before deleting, including on marker refusal.
## An enable must finish the OLD purge before writing true/removing its guard.
func _persist_settings_chain(target: bool) -> bool:
	if not target:
		return _purge_disabled_evidence(true)
	if _evidence_purge_owed or not enabled:
		if not _purge_disabled_evidence():
			return false
		# A failed guard withheld collection. Resume only the explicit enable
		# being persisted, honoring Web assertion and clean-exit cancellation.
		enabled = not _web_runtime or config.get("web_crash_host_assert_enabled", false) == true
		enabled_reason = "" if enabled else "host_assert_absent"
		_sink.set_collecting(enabled)
		if enabled and _sentinel_desired != null:
			_sentinel_desired = _new_sentinel(_volume_session_id)
	var saved := _storage.write_record(
		_scope, Storage.RECORD_CRASH_SETTINGS, {"crash_enabled": true}, true
	)
	if not saved:
		return false
	return _finish_settings_chain()


func _finish_settings_chain() -> bool:
	# Decision persistence is complete even if removal of its guard is refused.
	_persist_owed = false
	return _release_guard()


func _release_guard() -> bool:
	_guard_release_owed = not _storage.remove_crash_optout_marker(_scope)
	return not _guard_release_owed


## Every caller must establish the guard HERE, before any interruptible deletion.
## A refused tombstone can fall back to durable false (conservative opt-out).
## If both writes fail, retain the purge and stop collection without deleting.
func _purge_disabled_evidence(commit_optout := false) -> bool:
	_pending_evidence = []
	var marked := (
		_storage.crash_optout_marker_present(_scope)
		or _storage.write_crash_optout_marker(_scope, TOMBSTONE_CONTENT)
	)
	# A durable false setting protects the purge and commits an explicit opt-out.
	# A disabled launch with a marker needs no change to the stored preference.
	var saved := (
		(commit_optout or not marked)
		and _storage.write_record(
			_scope, Storage.RECORD_CRASH_SETTINGS, {"crash_enabled": false}, true
		)
	)
	if not marked and not saved:
		if enabled:
			enabled = false
			enabled_reason = "opt_out"
		_sink.set_collecting(false)
		return _owe_evidence_purge()
	var sentinel_deleted := _storage.remove_record(_scope, Storage.RECORD_SENTINEL)
	if sentinel_deleted:
		_sentinel_record = null
	var stamp_deleted := _clear_stamp()
	var carry_deleted := _storage.remove_record(_scope, Storage.RECORD_SENTINEL_CARRY)
	if not (sentinel_deleted and stamp_deleted and carry_deleted):
		return _owe_evidence_purge()
	_evidence_purge_owed = false
	_sentinel_clear_owed = false
	_guard_release_owed = true
	if commit_optout:
		if not saved:
			return false
		# Finish even after a marker refusal. Report that refusal to the caller
		# without retrying the completed decision and deletions on every pump.
		var released := _finish_settings_chain()
		return marked and released
	if not _persist_owed:
		_release_guard()
	return true


func _owe_evidence_purge() -> bool:
	if not _evidence_purge_owed:
		_report_issue({"scope": "crash", "status": "owed", "code": "evidence_purge_failed"})
	_evidence_purge_owed = true
	return false


func _retry_owed_persist() -> void:
	if not _recall_removal_owed.is_empty():
		var still_owed: Array = []
		for token: String in _recall_removal_owed:
			if not _remove_recalled_pending(token):
				still_owed.append(token)
		_recall_removal_owed = still_owed
	if not _carry_discharge_owed.is_empty():
		# Owed sentinel-carry discharges (a failed rewrite after a
		# report went durable/settled) retry here like every other owed
		# crash-plane write.
		var still_carried: Array = []
		for key: String in _carry_discharge_owed:
			if not _discharge_carry_write(key):
				still_carried.append(key)
		_carry_discharge_owed = still_carried
	if _persist_owed:
		_persist_settings_chain(_persist_owed_value)
	elif _evidence_purge_owed:
		_purge_disabled_evidence()
	elif _guard_release_owed:
		_release_guard()
	_sync_sentinel()


## Opt-out egress recall. The transport is a FIFO —
## after set_enabled(false) it would start a QUEUED crash POST as soon as
## the active one settles, without rechecking `enabled` (two back-to-back
## emit_fatal calls put the second exactly there), and crash data would
## leave the device AFTER the documented egress stop. Cancel every send the
## driver has NOT started; the ACTIVE request is never touched — its bytes
## may already be on the wire, and it settles on its own merits with
## unchanged retention semantics (the established started-request
## boundary). A canceled request's callback never fires, so this owner
## cleans up: the token leaves the in-flight set and the write-ahead copy
## is REMOVED — kept, it would re-send at the next re-enable, the same
## egress the opt-out just stopped, merely deferred (the
## raced-entry rule: captured-but-unsent data dies with the opt-out). A
## failed removal stays owed — retried at every dispatch point, excluded
## from resend passes meanwhile — and is bounded by the pending TTL like
## every other storage-failure corner of the opt-out chain. The serial
## resend-pass state resets with the recall: a canceled pass entry's
## settlement callback will never fire to drive it, and a disabled pass is
## dead at its next step anyway.
func _recall_queued_dispatches() -> void:
	var kept: Array = []
	for row: Dictionary in _outstanding:
		if not _transport.cancel_queued(row["request"]):
			kept.append(row)
			continue
		stats["canceled"] += 1
		var token: Variant = row["token"]
		if token is String:
			_tokens_in_flight.erase(token)
			if not _remove_recalled_pending(token):
				_recall_removal_owed.append(token)
	_outstanding = kept
	_resend_active = false
	_resend_queue = []
	_resend_index = 0
	_resend_followup_wanted = false


## Remove one RECALLED report's pending copy (memory or disk). False only
## when the durable rewrite failed — the caller keeps the token owed.
func _remove_recalled_pending(token: String) -> bool:
	if token.begins_with("mem:"):
		for i in range(_memory_pending.size()):
			if _memory_pending[i]["token"] == token:
				_memory_pending.remove_at(i)
				break
		return true
	return _storage.remove_pending_crash(_scope, token, false, _clock.unix_ms())


# ── breadcrumbs ─────────────────────────────────────────────────────────────


## Record a breadcrumb (bounded ring, cleared on opt-out, refused while
## disabled — the ring attaches to the next report, so entries recorded
## during an opt-out must never ship after a re-enable). Non-String parts
## ride the same invalid_breadcrumb refusal as empty/oversized ones
## (Variant params across the public surface).
func record_breadcrumb(category: Variant, message: Variant) -> Dictionary:
	_retry_owed_persist()
	if not enabled:
		return {"ok": false, "error": "crash_disabled"}
	if not (category is String) or not (message is String):
		return {"ok": false, "error": "invalid_breadcrumb"}
	var category_text: String = category as String
	var message_text: String = message as String
	if (
		category_text == ""
		or category_text.length() > MAX_BREADCRUMB_CATEGORY_CHARS
		or message_text == ""
		or message_text.length() > MAX_BREADCRUMB_MESSAGE_CHARS
	):
		return {"ok": false, "error": "invalid_breadcrumb"}
	# Contract shape (crash-ingest.v1): name + timestamp required; the
	# category argument is the breadcrumb's name/label.
	_breadcrumbs.append(
		{"name": category_text, "message": message_text, "timestamp": _clock.iso_utc()}
	)
	while _breadcrumbs.size() > MAX_BREADCRUMBS:
		_breadcrumbs.pop_front()
	return {"ok": true, "error": ""}


# ── session sentinel (Tier 2) ───────────────────────────────────────────────


## Arm the sentinel for THIS session — called only while the plane is
## enabled (a disabled launch arms NOTHING; the sentinel is collection).
func _arm_sentinel(session_id: String = "") -> void:
	if not enabled:
		return
	_sentinel_desired = _new_sentinel(session_id)
	_sync_sentinel()


func _new_sentinel(session_id: String) -> Dictionary:
	var actor := _anonymous_id()
	return {
		"launch_id": _launch_id,
		"session_id": session_id,
		# The crash-ACTOR snapshot: the sentinel is the only
		# state retained from a crashed launch, and the abnormal report built
		# NEXT launch must attribute to the actor the crash happened to — the
		# ingest service hashes the report's anonymous_id into the canonical
		# actor key for diagnostics consent and erasure, so building it from
		# the RELAUNCH's current id (a different subject after a host
		# override/rotation) mis-keys both. Tier-1 bodies already embed their
		# capture-time actor (encode-once, byte-identical resend); this makes
		# Tier 2's capture record consistent. Refreshed on rotation.
		"anonymous_id": actor,
		"analytics_granted": actor != "",
		"started_at_ms": _clock.unix_ms(),
		"started_at": _clock.iso_utc(),
		"suspended": _sentinel_suspended,
	}


## One writer for all live-snapshot transitions. Failure preserves desired
## state; retries coalesce to its latest value, not an obsolete arm/update.
func _sync_sentinel() -> void:
	if _evidence_purge_owed or _persist_owed or _guard_release_owed:
		return
	if _stamp_clear_owed and not _clear_stamp():
		return
	if _sentinel_desired == null:
		if _sentinel_clear_owed:
			_clear_sentinel_files()
		return
	if not _sentinel_desired["analytics_granted"]:
		_sentinel_desired["session_id"] = ""
	if not enabled or _sentinel_desired == _sentinel_record:
		return
	if _storage.write_record(_scope, Storage.RECORD_SENTINEL, _sentinel_desired, true):
		_sentinel_record = _sentinel_desired.duplicate(true)
		_sentinel_clear_owed = false
	else:
		stats["last_error"] = "sentinel_persist_failed"


## The analytics plane changed or cleared its session. Two duties: (1) the
## per-session non-fatal cap window follows the session — a rotation
## resets the emission counter (the docs pin the cap PER SESSION; a
## counter surviving rotation left every later session capped once one
## session hit the cap). The window tracks the session even while the
## plane is disabled or the sentinel is unarmed, so a later enable/arm
## inherits the CURRENT session's window. (2) Stamp the id into the armed
## sentinel durably, so an active-process kill's next-launch
## abnormal-termination report carries the session id it must correlate
## to. Not a lifecycle row — the armed/suspended state is untouched.
func on_session_opened(session_id: String) -> void:
	if session_id != _volume_session_id:
		_volume_session_id = session_id
		_session_emitted = 0
	if not enabled or _sentinel_desired == null:
		return
	if str(_sentinel_desired.get("session_id", "")) == session_id:
		return
	_sentinel_desired["session_id"] = session_id
	_sync_sentinel()


## The analytics anonymous id rotated mid-launch (set_anonymous_id): the
## armed sentinel's actor snapshot follows durably — a crash from here on
## belongs to the CURRENT actor. Same stamping shape as the session id.
func on_identity_changed() -> void:
	var anon := _anonymous_id()
	_sink.set_actor(anon)
	if not enabled or _sentinel_desired == null:
		return
	if str(_sentinel_desired.get("anonymous_id", "")) == anon:
		return
	_sentinel_desired["anonymous_id"] = anon
	_sentinel_desired["analytics_granted"] = anon != ""
	_sync_sentinel()


## Lifecycle row: PAUSED marks the session cleanly-suspended — mobile OSes
## kill suspended apps without any quit notification, and that kill must
## NOT read as abnormal termination next launch.
func mark_suspended(session_id: String = "") -> void:
	_sentinel_suspended = true
	if not enabled or _sentinel_desired == null:
		return
	_sentinel_desired["suspended"] = true
	if session_id != "":
		_sentinel_desired["session_id"] = session_id
	_sync_sentinel()


## Lifecycle row: RESUMED re-arms (iff the plane is enabled).
func on_resumed(session_id: String = "") -> void:
	_sentinel_suspended = false
	if not enabled:
		return
	if _sentinel_desired == null:
		_arm_sentinel(session_id)
		return
	_sentinel_desired["suspended"] = false
	if session_id != "":
		_sentinel_desired["session_id"] = session_id
	_sync_sentinel()


## Actual tree exit clears the sentinel so the next launch reports nothing.
## Cancellable close/back requests do not invoke this terminal effect.
func clear_sentinel() -> void:
	_clear_sentinel_files()


func _clear_sentinel_files() -> bool:
	_sentinel_desired = null
	if _evidence_purge_owed:
		return _purge_disabled_evidence()
	var cleared := _storage.remove_record(_scope, Storage.RECORD_SENTINEL)
	if cleared:
		_sentinel_record = null
	_sentinel_clear_owed = not cleared
	var stamp_cleared := _clear_stamp()
	return cleared and stamp_cleared


func _clear_stamp() -> bool:
	_stamp_clear_owed = not _remove_stamp_file()
	return not _stamp_clear_owed


func _remove_stamp_file() -> bool:
	return (
		not FileAccess.file_exists(_crash_stamp_path)
		or DirAccess.remove_absolute(_crash_stamp_path) == OK
	)


## Terminal client.shutdown(): attempt deletion once and stop collection.
## Shutdown still returns ok if this deletion is refused; it stops pumping,
## so the next launch may build one abnormal report. Only nonterminal quit
## drains that remain pumpable can retry the owed deletion.
## In-flight crash POSTs are abandoned — their bodies are
## already durable in the write-ahead sidecar and re-send next launch.
func on_clean_shutdown() -> void:
	_ready_transport = null
	_ready_epoch += 1
	_ready_due = false
	_clear_sentinel_files()
	_sink.set_collecting(false)


## NOTIFICATION_CRASH opportunistic stamp: one minimal pre-arranged write on
## the dying thread (path precomputed at init; fixed content; no
## allocation-heavy work, no network, no storage-layer involvement). The
## posture is fully correct without it — a stamped sentinel only upgrades
## the next-launch report's confidence marker.
func write_crash_stamp_raw() -> void:
	if not enabled or _sentinel_desired == null or _sentinel_record == null:
		return
	var file := FileAccess.open(_crash_stamp_path, FileAccess.WRITE)
	if file != null:
		file.store_string("crash")
		file.flush()
		file.close()


## Read the previous launch's sentinel plus the sentinel-carry record and
## resolve them into the launch's pending abnormal-termination evidence. A
## surviving, not-suspended sentinel is the abnormal signal — retained for
## capture_previous() ONLY while the plane is enabled this launch; a
## disabled launch clears EVERYTHING silently (sentinel, stamp, carry) and
## reports nothing — a later re-enable never resurrects pre-disable
## evidence, the rule the sentinel always had.
##
## The sentinel is no longer destroyed ahead of the
## report's durability. Fresh evidence moves into the durable CARRY record
## first — each entry stamped with a crash_id minted exactly once here, so
## every rebuild across launches is server-deduplicable (the defold-pinned
## stable-crash_id mechanism) — and only a successful carry write releases
## the sentinel/stamp files. Should the carry write fail, the files are
## deliberately LEFT: the arm below may overwrite the sentinel, but on a
## fully-broken disk the arm write fails too and the old sentinel survives
## for the next launch — never worse than the pre-carry behavior. Carry
## entries discharge when their report reaches the disk write-ahead or
## settles (accepted/terminal) — see capture_previous/_discharge_carry.
func _consume_previous_sentinel() -> void:
	var previous: Variant = _storage.read_record(_scope, Storage.RECORD_SENTINEL)
	var stamped := FileAccess.file_exists(_crash_stamp_path)
	# Even a failed carry rewrite must not transfer old confidence to a new arm.
	_stamp_clear_owed = stamped
	if not enabled:
		# Guard the entire disabled-boot discard, including a process loss
		# between deletions. After full disposal the original launch rule is safe.
		if _persist_owed:
			_persist_settings_chain(false)
		else:
			_purge_disabled_evidence()
		return
	var evidences := _load_carry()
	var fresh := _fresh_evidence(previous, stamped)
	if not fresh.is_empty() and not _carry_has_launch(evidences, str(fresh["launch_id"])):
		evidences.append(fresh)
	while evidences.size() > MAX_CARRY_EVIDENCE:
		# Bounded like every durable record; oldest evidence yields (all
		# carry entries are the same fatal tier).
		evidences.pop_front()
		_report_issue({"scope": "crash", "status": "dropped", "code": "carry_overflow"})
	if evidences.is_empty():
		# Nothing owed: a suspended/unreadable sentinel is a clean exit and
		# a stale or garbled carry self-cleans.
		_clear_sentinel_files()
		if _storage.record_file_exists(_scope, Storage.RECORD_SENTINEL_CARRY):
			_storage.remove_record(_scope, Storage.RECORD_SENTINEL_CARRY)
		_pending_evidence = []
		return
	if _write_carry(evidences):
		_clear_sentinel_files()
	_pending_evidence = evidences


## Normalize a surviving, not-suspended sentinel record into one carry
## evidence entry ({} when there is nothing to report). Reads are per-field
## tolerant: a missing or corrupt actor snapshot degrades to the honest
## actorless report, never a guessed actor.
func _fresh_evidence(previous: Variant, stamped: bool) -> Dictionary:
	if not (previous is Dictionary):
		return {}
	var record := previous as Dictionary
	if record.get("suspended") == true:
		# Kill-while-suspended is a clean exit, never abnormal termination.
		return {}
	return {
		"crash_id": _ids.uuid_v7(),
		"launch_id": str(record.get("launch_id", "")),
		"session_id": str(record.get("session_id", "")),
		"anonymous_id": _stored_sentinel_actor(record),
		"analytics_granted": record.get("analytics_granted"),
		"started_at": str(record.get("started_at", "")),
		"started_at_ms":
		(
			int(record["started_at_ms"])
			if record.get("started_at_ms") is float or record.get("started_at_ms") is int
			else 0
		),
		"confirmed_crash": stamped,
		"carried_at_ms": _clock.unix_ms(),
	}


## Load + sanitize the carry record: entries must carry the stable
## crash_id (the rebuild-dedupe key) and be inside the pending-report TTL;
## everything else reads per-field tolerant. Corruption degrades to the
## salvageable subset, fail-closed per entry.
func _load_carry() -> Array:
	var record: Variant = _storage.read_record(_scope, Storage.RECORD_SENTINEL_CARRY)
	var out: Array = []
	if not (record is Dictionary) or not ((record as Dictionary).get("evidence") is Array):
		return out
	var now := _clock.unix_ms()
	for entry: Variant in (record as Dictionary)["evidence"]:
		if not (entry is Dictionary):
			continue
		var dict := entry as Dictionary
		if not (dict.get("crash_id") is String) or dict["crash_id"] == "":
			continue
		var carried: Variant = dict.get("carried_at_ms")
		if not (carried is int or carried is float):
			continue
		if now - int(carried) > Storage.PENDING_CRASH_TTL_MS:
			# The same retention TTL as the pending bodies: week-old
			# evidence is a stale retry, discarded on read.
			continue
		(
			out
			. append(
				{
					"crash_id": dict["crash_id"],
					"launch_id": str(dict.get("launch_id", "")),
					"session_id": str(dict.get("session_id", "")),
					"anonymous_id": _stored_sentinel_actor(dict),
					"analytics_granted": dict.get("analytics_granted"),
					"started_at": str(dict.get("started_at", "")),
					"started_at_ms":
					(
						int(dict["started_at_ms"])
						if dict.get("started_at_ms") is float or dict.get("started_at_ms") is int
						else 0
					),
					"confirmed_crash": dict.get("confirmed_crash") == true,
					"carried_at_ms": int(carried),
				}
			)
		)
	return out


static func _carry_has_launch(evidences: Array, launch_id: String) -> bool:
	if launch_id == "":
		return false
	for entry: Dictionary in evidences:
		if str(entry.get("launch_id", "")) == launch_id:
			return true
	return false


func _write_carry(evidences: Array) -> bool:
	return _storage.write_record(
		_scope, Storage.RECORD_SENTINEL_CARRY, {"evidence": evidences}, true
	)


## Drop one discharged evidence entry from the durable carry. A failed
## rewrite stays owed and retries at every crash-plane dispatch point.
func _discharge_carry(crash_id: String) -> void:
	if not _discharge_carry_write(crash_id) and not (crash_id in _carry_discharge_owed):
		_carry_discharge_owed.append(crash_id)


func _discharge_carry_write(crash_id: String) -> bool:
	var carried := _load_carry()
	var kept: Array = []
	for entry: Dictionary in carried:
		if str(entry["crash_id"]) != crash_id:
			kept.append(entry)
	if kept.is_empty():
		return _storage.remove_record(_scope, Storage.RECORD_SENTINEL_CARRY)
	if kept.size() == carried.size():
		return true
	return _write_carry(kept)


## The sentinel's stored actor snapshot, or "" when absent or not a
## non-empty String.
static func _stored_sentinel_actor(record: Dictionary) -> String:
	var value: Variant = record.get("anonymous_id")
	if not (value is String) or value == "":
		return ""
	return value


## Next-launch abnormal-termination path (also auto-run at init): builds the
## marker-based report for each pending evidence entry (previous session
## identity, duration bound, platform/engine metadata, NO native stack —
## the report is structurally distinct via metadata.kind) and resends the pending
## backlog. Discharge rules: an evidence whose crash_id already
## sits in the durable sidecar is NEVER rebuilt (the pending body owns
## delivery — an earlier launch persisted the report but its discharge
## write failed); a rebuild that reaches the disk write-ahead discharges
## immediately; a memory-retained or store-refused rebuild keeps its carry
## entry until the send settles (accepted/terminal) — the report then
## rebuilds NEXT launch under the SAME crash_id, which is what keeps the
## rare delivered-but-unacknowledged overlap server-deduplicable.
func capture_previous() -> Dictionary:
	_retry_owed_persist()
	if not enabled:
		return {"ok": false, "error": "crash_disabled"}
	var reported := false
	if not _pending_evidence.is_empty():
		var pending := _storage.load_pending_entries(_scope, _clock.unix_ms())
		var pending_ids := {}
		for item: Dictionary in pending["items"]:
			if str(item.get("crash_id", "")) != "":
				pending_ids[item["crash_id"]] = true
		for evidence: Dictionary in _pending_evidence:
			var carry_key := str(evidence["crash_id"])
			if pending_ids.has(carry_key):
				_discharge_carry(carry_key)
				continue
			var report := _build_abnormal_report(evidence)
			stats["sentinel_reports"] += 1
			# Persist write-ahead and let the serial resend pass below
			# dispatch it IN ORDER behind any older pending backlog (defold
			# defer_dispatch parity via pass ordering).
			var entry := _persist_report(report, true, carry_key)
			var token: Variant = entry.get("token")
			if token is String and not (token as String).begins_with("mem:"):
				_discharge_carry(carry_key)
			reported = true
		_pending_evidence = []
	resend_pending()
	return {"ok": true, "error": "", "reported": reported}


# ── Tier-1 emits ────────────────────────────────────────────────────────────


## Emit a non-fatal crash report (subject to sampling/cap; a sampled-out
## report returns ok — the call succeeded, the report was volume-limited).
func emit(error_data: Variant) -> Dictionary:
	return _emit_host(error_data, false)


## Emit a FATAL crash report. NEVER sampled, deduped, or capped — a fatal
## crash is always sent.
func emit_fatal(error_data: Variant) -> Dictionary:
	return _emit_host(error_data, true)


func _emit_host(error_data: Variant, fatal: bool) -> Dictionary:
	_retry_owed_persist()
	if not enabled:
		# Opted out (or fail-closed): collect NOTHING — the report, fatal
		# included, is neither prepared nor persisted nor dispatched.
		stats["dropped"] += 1
		stats["last_error"] = "crash_disabled"
		return {"ok": false, "error": "crash_disabled"}
	if not (error_data is Dictionary):
		# defold parity (crash client.lua emit_internal): a non-Dictionary
		# error_data refuses with a distinct code. The never-reject rule
		# covers weird VALUES inside the Dictionary — a wrong-typed argument
		# as a whole has no fields to build a report from.
		return {"ok": false, "error": "invalid_event"}
	if not fatal:
		var refusal := _admit_non_fatal("")
		if refusal == "sampled_out":
			return {"ok": true, "error": ""}
		if refusal != "":
			return {"ok": false, "error": refusal}
	var report := _build_host_report(error_data, fatal)
	return _capture_and_send(report, fatal)


## Volume policy for one non-fatal report: dedupe (site-keyed captures
## only) -> deterministic sampling -> session cap. Returns "" to admit. A
## site is marked seen at CANDIDACY — before the sampling/cap decision, not
## at admission: "one report per error site per launch"
## means one sampler CANDIDATE per site. With the mark deferred to
## admission, nine sampled-out repeats of one noisy site advanced the
## counter as nine fresh candidates and the TENTH duplicate emitted, while
## quiet sites starved on the slots the repeats consumed.
func _admit_non_fatal(site_key: String) -> String:
	if site_key != "":
		if _site_seen.has(site_key):
			stats["deduped"] += 1
			return "deduped"
		_site_seen[site_key] = true
	_sample_counter += 1
	var sampled_in := false
	if _sample_every == 1:
		sampled_in = true
	elif _sample_every > 1:
		sampled_in = _sample_counter % _sample_every == 0
	if not sampled_in:
		stats["sampled_out"] += 1
		return "sampled_out"
	if _session_emitted >= _session_cap:
		stats["session_capped"] += 1
		return "session_capped"
	return ""


## Persist write-ahead + dispatch one freshly built report (live path).
func _capture_and_send(report: Dictionary, fatal: bool) -> Dictionary:
	var entry := _persist_report(report, fatal)
	if not fatal and entry.get("token") == null:
		# BOTH retention tiers refused the write-ahead
		# token (sidecar failing + the memory fallback full of fatals a
		# non-fatal newcomer may not evict). Falling through would send a
		# HANDLED error fire-and-forget — outside the write-ahead guarantee
		# AND the backpressure windows the tokenless branches skip, and on
		# an active pass even concurrently with its serial discipline. Only
		# a FATAL report pierces storage refusal (the documented asymmetry:
		# the process may be dying and this is its only chance); a handled
		# error is dropped honestly instead — counted, diagnosed, surfaced.
		stats["dropped"] += 1
		stats["last_error"] = "crash_persist_failed"
		_report_issue({"scope": "crash", "status": "dropped", "code": "crash_persist_failed"})
		return {"ok": false, "error": "crash_persist_failed"}
	if not fatal:
		_session_emitted += 1
		if _resend_active and entry.get("token") != null:
			# A pass is running: the retained report queues and a follow-up
			# pass picks it up as soon as the current one completes cleanly.
			_resend_followup_wanted = true
			return {"ok": true, "error": ""}
		if entry.get("token") != null:
			var pending := _storage.load_pending_entries(_scope, _clock.unix_ms())
			var deadline := maxi(
				_effective_defer_deadline(int(pending["retry_after_until_ms"])),
				_reserve_deadline(int(pending["reserve_until_ms"]))
			)
			if deadline > 0:
				# An in-force backpressure window (stored Retry-After or the
				# headerless backoff) defers a handled-error report outright
				# — it dispatches with the next pass.
				stats["resend_deferred_until_ms"] = deadline
				return {"ok": true, "error": ""}
			stats["resend_deferred_until_ms"] = -1
	# A FATAL report fires immediately — the process may be dying and this
	# is its only chance at the network; the write-ahead record already
	# guarantees a duplicate-safe retry either way.
	_dispatch_entry(entry, Callable())
	return {"ok": true, "error": ""}


# ── Tier-1 sink drain (pump-driven) ─────────────────────────────────────────


# Keep this check off the report transport. A stalled check must never delay a crash.
func _load_readiness() -> void:
	var url := str(config["crash_url"]).rstrip("/")
	var key := str(config["crash_key"]).sha256_text().left(8)
	_ready_scope = JSON.stringify([url, key, config.get("app_version")]).sha256_text()
	var stored: Variant = _storage.read_record(_scope, "crash-ready", 1024)
	if stored is Dictionary and stored.get("scope") == _ready_scope:
		if (
			stored.get("verdict") in ["on", "failed"]
			and typeof(stored.get("at")) in [TYPE_INT, TYPE_FLOAT]
		):
			_ready_at = int(stored.at)
			_ready_value = stored.verdict


static func stamp_reporting(props: Dictionary, crashes: RefCounted) -> void:
	var status: String = crashes._reporting_status() if crashes != null else "off"
	if status == "":
		props.erase("crash_reporting")
	else:
		props["crash_reporting"] = status


func _reporting_status() -> String:
	if not enabled:
		return "off"
	var age := _clock.unix_ms() - _ready_at
	if _ready_value != "" and (age < 0 or age >= 7 * 86400000):
		_ready_value = ""
		_ready_attempted = false
	if _ready_value == "" and not _ready_attempted:
		_ready_due = true
	return _ready_value


func _pump_readiness() -> void:
	if _ready_transport != null and _ready_transport.pending_count() > 0:
		_ready_transport.pump()
		return
	if _ready_due and enabled and _ready_value == "":
		if _ready_transport == null:
			_ready_transport = (
				_ready_factory.call() if _ready_factory.is_valid() else Transport.new()
			)
		_ready_due = false
		_ready_attempted = true
		var url := str(config["crash_url"]).rstrip("/") + "/api/v1/crashes/ready?app_key="
		var request := {
			"url": url + str(config.app_id).uri_encode(),
			"method": "GET",
			"headers":
			{
				"Authorization": "Bearer " + str(config.crash_key),
				"X-ShardPilot-SDK": Transport.SDK_IDENTITY,
			},
			"timeout_seconds": float(config.get("http_timeout_seconds", 15.0)),
			"observe_server_date": false,
		}
		_ready_transport.request(request, _observe_readiness.bind(_ready_epoch, true))


func _observe_readiness(result: Dictionary, epoch: int, probe: bool) -> void:
	if not enabled or epoch != _ready_epoch or (probe and _ready_value != ""):
		return
	var status := int(result.status)
	if status == 204 or (not probe and status >= 200 and status < 300):
		_ready_value = "on"
	elif status in [401, 403, 404] or (probe and status == 400):
		if not probe and result.get("error_code") == "kind_not_enabled":
			return
		_ready_value = "failed"
	else:
		return
	_ready_due = false
	_ready_at = _clock.unix_ms()
	_storage.write_record(
		_scope,
		"crash-ready",
		{"scope": _ready_scope, "at": _ready_at, "verdict": _ready_value},
		false
	)


## Scheduler tick: pump the crash transport, retry the owed opt-out
## re-persist, and drain the Logger sink's intake ring through the capture
## policy. No automatic resend cadence — pending reports resend at launch
## and on explicit resend_pending() (defold parity).
func pump() -> void:
	_transport.pump()
	_pump_readiness()
	_retry_owed_persist()
	_drain_sink()


func _drain_sink() -> void:
	var entries := _sink.take_entries()
	if entries.is_empty():
		return
	for entry: Dictionary in entries:
		if not enabled:
			stats["dropped"] += 1
			continue
		var site_key := "%s:%d|%s" % [entry["file"], entry["line"], entry["code"]]
		# The site-seen mark lands inside _admit_non_fatal at candidacy —
		# sampled-out occurrences count too, so repeats always dedupe.
		var refusal := _admit_non_fatal(site_key)
		if refusal != "":
			continue
		var report := _build_sink_report(entry)
		_capture_and_send(report, false)


# ── report building ─────────────────────────────────────────────────────────


## Base report, conformant to the vendored crash-ingest contract
## (developers openapi/crash-ingest.v1.yaml: required crash_id/occurred_at/
## app/platform/exception; context and metadata are STRING maps; the
## canonical actor is the hashed-at-ingest anonymous_id). The report has NO
## top-level `kind`: the contract's `kind` is the server's event-kind enum
## (crash/anr/hang, absent = the base crash lane), and an SDK-local value
## there is refused 400 — which the classifier treats as terminal, so every
## report was dropped. Both SDK report kinds (script_error,
## abnormal_termination) are base crashes on the wire; the local distinction
## rides metadata.kind (the stored string map) and fingerprint_components
## only. The runtime identity ("godot" + engine version + SDK version) rides
## the context map.
func _base_report(kind: String, actor: Variant) -> Dictionary:
	# Config-derived strings clamp to the crash plane's per-value budget at
	# report build: _fit_report_to_cap never sheds the
	# app/platform fields, so an unbounded config value (a host bug — e.g. a
	# JSON blob pasted into app_version) would keep the body over the 64 KiB
	# write-ahead cap after the FULL ladder and cost even fatal reports the
	# documented retry guarantee. Crash bodies only — the events envelope
	# sends app_version verbatim per its documented contract.
	var app := {"key": (config["app_id"] as String).left(MAX_TEXT_CHARS)}
	if config.get("app_version") is String and config["app_version"] != "":
		app["version"] = (config["app_version"] as String).left(MAX_TEXT_CHARS)
	if config.get("app_build") is String and config["app_build"] != "":
		app["build_id"] = (config["app_build"] as String).left(MAX_TEXT_CHARS)
	var os_name := OS.get_name()
	var os_info := {"name": os_name}
	var os_version := _normalize_os_version(os_name, OS.get_version(), OS.get_version_alias())
	if os_version != "":
		os_info["version"] = os_version
	var report := {
		"crash_id": _ids.uuid_v7(),
		"occurred_at": _clock.iso_utc(),
		"app": app,
		"platform": (config["platform"] as String).left(MAX_TEXT_CHARS),
		"os": os_info,
		"context":
		{
			"runtime": "godot",
			"runtime_version": _engine_version_string(),
			"sdk_version": Version.SDK_VERSION,
		},
		"metadata": {"kind": kind},
	}
	# The canonical crash actor: hashed at ingest (never stored raw), keys
	# diagnostics consent + erasure server-side.
	if actor is String:
		if actor == "":
			report["identity_withheld"] = "no_analytics_consent"
		else:
			report["anonymous_id"] = actor
	return report


func _anonymous_id() -> String:
	if _identity is Callable and (_identity as Callable).is_valid():
		var value: Variant = (_identity as Callable).call()
		if value is String:
			return value
	return ""


static func _normalize_os_version(os_name: String, raw: String, alias: String = "") -> String:
	var candidates: Array[String] = []
	var pattern := ""
	if os_name == "Android":
		candidates = [alias]
		pattern = "^(?:Android(?:\\s+OS)?\\s+)?(\\d+(?:\\.\\d+){0,2})(?:$|[\\s/(,;])"
	elif os_name == "iOS" or os_name == "macOS":
		candidates = [raw, alias]
		pattern = "^(?:(?:iOS|iPadOS|Mac OS X|macOS)\\s+)?(\\d+(?:\\.\\d+){0,2})(?:$|[\\s/(,;])"
	elif os_name == "Windows":
		candidates = [alias, raw]
		pattern = "^(?:Windows\\s+)?(\\d+(?:\\.\\d+){0,1})(?:$|[\\s/(,;])"
	else:
		return ""
	var rx := RegEx.new()
	rx.compile(pattern)
	for value: String in candidates:
		var src := value.strip_edges()
		if src == "":
			continue
		var m := rx.search(src)
		if m != null:
			return m.get_string(1)
	return ""


static func _engine_version_string() -> String:
	var info := Engine.get_version_info()
	return "%d.%d.%d.%s" % [info["major"], info["minor"], info["patch"], info["status"]]


static func _error_type_label(error_type: int) -> String:
	if error_type == Logger.ERROR_TYPE_SCRIPT:
		return "script_error"
	if error_type == Logger.ERROR_TYPE_SHADER:
		return "shader_error"
	return "error"


## Report for one Logger-sink entry (engine/script error capture). The
## error SITE (function/file/line from _log_error itself) is ALWAYS present
## (context strings + the fallback frame); engine backtraces become
## threads[] when available, and context.backtrace_available says so
## honestly (release exports without always_track_call_stacks send degraded
## reports, never fabricated ones). Thread ids are contract strings.
func _build_sink_report(entry: Dictionary) -> Dictionary:
	var report := _base_report(KIND_SCRIPT_ERROR, entry.get("actor"))
	var label := _error_type_label(int(entry["error_type"]))
	var reason := str(entry["code"])
	if str(entry["rationale"]) != "":
		reason += " — " + str(entry["rationale"])
	report["exception"] = {"type": label, "reason": reason.left(1024)}
	var threads: Array = []
	for bt: Dictionary in entry["backtraces"]:
		if (bt["frames"] as Array).is_empty():
			continue
		(
			threads
			. append(
				{
					"id": str(threads.size()),
					"name": bt["language"],
					"crashed": false,
					"frames": bt["frames"],
				}
			)
		)
	var has_frames := not threads.is_empty()
	if not has_frames:
		threads = [
			{
				"id": "0",
				"name": "error_site",
				"crashed": false,
				"frames":
				[
					{
						"function": entry["function"],
						"file": entry["file"],
						"line": entry["line"],
					}
				],
			}
		]
	report["threads"] = threads
	(
		(report["context"] as Dictionary)
		. merge(
			{
				"error_function": str(entry["function"]),
				"error_file": str(entry["file"]),
				"error_line": str(int(entry["line"])),
				"backtrace_available": "true" if has_frames else "false",
			},
			true
		)
	)
	report["fingerprint_components"] = [
		KIND_SCRIPT_ERROR,
		label,
		str(entry["code"]).left(128),
		str(entry["file"]),
		str(int(entry["line"])),
	]
	_attach_breadcrumbs(report)
	return report


## Report for a host emit()/emit_fatal() call. Accepted error_data fields:
## type (String), reason (String), context (Dictionary — flattened into the
## contract's STRING map, bounded). Unknown fields are ignored; nothing is
## rejected over a weird value (a fatal report must never be dropped over
## its metadata).
func _build_host_report(error_data: Dictionary, _fatal: bool) -> Dictionary:
	var report := _base_report(KIND_SCRIPT_ERROR, _anonymous_id())
	var type_label := "error"
	if error_data.get("type") is String and error_data["type"] != "":
		type_label = (error_data["type"] as String).left(128)
	var reason := ""
	if error_data.get("reason") is String:
		reason = (error_data["reason"] as String).left(1024)
	report["exception"] = {"type": type_label, "reason": reason}
	var context := report["context"] as Dictionary
	if error_data.get("context") is Dictionary:
		var host := _string_map_snapshot(error_data["context"])
		# Host keys never override the runtime-identity keys.
		host.merge(context, true)
		report["context"] = host
		context = host
	context["backtrace_available"] = "false"
	report["fingerprint_components"] = [KIND_SCRIPT_ERROR, type_label, reason.left(64)]
	_attach_breadcrumbs(report)
	return report


func _build_abnormal_report(previous: Dictionary) -> Dictionary:
	# Only a decision saved by the previous process can classify this report.
	var decision: Variant = previous.get("analytics_granted")
	var actor: Variant = null
	if is_same(decision, false):
		actor = ""
	elif is_same(decision, true) and _stored_sentinel_actor(previous) != "":
		actor = _stored_sentinel_actor(previous)
	var report := _base_report(KIND_ABNORMAL_TERMINATION, actor)
	if str(previous.get("crash_id", "")) != "":
		# The stable id minted when the evidence was consumed —
		# every rebuild across launches carries the SAME crash_id, the key
		# the ingest service de-duplicates on (defold parity: "the stable
		# crash_id embedded in the body lets the crash ingest service
		# de-duplicate a report that was delivered but not observed as
		# acknowledged").
		report["crash_id"] = previous["crash_id"]
	report["exception"] = {
		"type": KIND_ABNORMAL_TERMINATION,
		"reason": "previous session terminated abnormally (surviving session sentinel)",
	}
	var detected_ms := _clock.unix_ms()
	var started_ms := int(previous.get("started_at_ms", 0))
	var duration_ms := maxi(0, detected_ms - started_ms) if started_ms > 0 else 0
	# Marker-based only: NO native stack exists, none is fabricated, and no
	# threads[] ride the report. The previous-session identity and duration
	# bound ride the contract's context string map; the previous session id
	# rides the sanctioned session_id field (hashed at ingest, never stored
	# raw).
	(
		(report["context"] as Dictionary)
		. merge(
			{
				"backtrace_available": "false",
				"previous_launch_id": str(previous.get("launch_id", "")),
				"session_started_at": str(previous.get("started_at", "")),
				"detected_at": _clock.iso_utc(),
				"duration_upper_bound_ms": str(duration_ms),
				"confirmed_crash": "true" if previous.get("confirmed_crash") == true else "false",
			},
			true
		)
	)
	if report.has("anonymous_id") and str(previous.get("session_id", "")) != "":
		report["session_id"] = previous["session_id"]
	report["fingerprint_components"] = [KIND_ABNORMAL_TERMINATION, str(config["platform"])]
	# Deliberately NO breadcrumbs: the current ring belongs to THIS session;
	# attaching it would misattribute live breadcrumbs to the dead session.
	if config.get("crash_log_tail_enabled", false) == true:
		var tail := _read_log_tail()
		if tail != "":
			report["raw_text"] = tail
	return report


func _attach_breadcrumbs(report: Dictionary) -> void:
	if _breadcrumbs.is_empty():
		return
	report["breadcrumbs"] = _breadcrumbs.duplicate(true)


## Bounded tail of the rotated engine log (crash_log_tail_enabled opt-in). Honesty
## notes live in the docs: a native backtrace appears in this log only for
## editor/debug runs; release-export crashes leave none.
func _read_log_tail() -> String:
	var file := FileAccess.open(LOG_FILE_PATH, FileAccess.READ)
	if file == null:
		return ""
	var length := file.get_length()
	if length > LOG_TAIL_MAX_BYTES:
		file.seek(length - LOG_TAIL_MAX_BYTES)
	var tail := file.get_buffer(LOG_TAIL_MAX_BYTES).get_string_from_utf8()
	file.close()
	return tail


## Bounded, coercing snapshot of host-supplied report context into the
## crash-ingest contract's STRING map: string values kept (bounded),
## scalars stringified, containers coerced through a bounded JSON-safe copy
## and then encoded. Never rejects, never nests (the contract's
## context/metadata maps are flat string-to-string).
static func _string_map_snapshot(value: Dictionary) -> Dictionary:
	var out := {}
	# The cap counts VISITED input entries, never emitted
	# keys — distinct keys truncating to the same 64-char name overwrite one
	# slot, so an out.size() bound stalls below the cap and the loop walks
	# and serializes EVERY supplied value (unbounded work while preparing a
	# fatal). The break keeps the tail unwalked and a "<trimmed>" marker
	# records the remainder — the _bounded_jsonable width-cap convention at
	# the outer map.
	var visited := 0
	for key: Variant in value:
		if visited >= MAX_CONTEXT_KEYS:
			out["<trimmed>"] = str(value.size() - visited)
			break
		var entry: Variant = value[key]
		var text := ""
		if entry is String:
			text = entry
		elif entry == null or entry is bool or entry is int or entry is float:
			text = str(entry)
		else:
			text = JSON.stringify(_bounded_jsonable(entry, 0, []))
		out[str(key).left(64)] = text.left(MAX_TEXT_CHARS)
		visited += 1
	return out


## Bounded JSON-safe copy of one host-supplied container value:
## depth-capped, WIDTH-capped, cycle-refusing, with marker strings in
## place of the refused/trimmed subtrees; non-finite floats and foreign
## types stringify, and String leaves clamp to MAX_TEXT_CHARS (a longer
## leaf could never survive the encoded-value truncation anyway). The copy
## — never the raw host value — is what JSON.stringify receives: this walk
## runs during CRASH capture (emit_fatal included), BEFORE the shed
## ladder, so a cyclic, unboundedly deep, or unboundedly WIDE value must
## be cut off by US — the width loop BREAKS at the entry cap so the
## trimmed tail is never even walked, and the engine's circular-structure
## guard (an ERROR print the Tier-1 sink would capture as a fresh engine
## error mid-build) is never reached.
static func _bounded_jsonable(value: Variant, depth: int, ancestors: Array) -> Variant:
	if value == null or value is bool or value is int:
		return value
	if value is String:
		return (value as String).left(MAX_TEXT_CHARS)
	if value is float:
		return value if is_finite(value) else str(value)
	if not (value is Dictionary or value is Array):
		return str(value).left(MAX_TEXT_CHARS)
	if depth >= MAX_VALUE_SNAPSHOT_DEPTH:
		return "<max_depth>"
	for seen: Variant in ancestors:
		if is_same(seen, value):
			return "<cycle>"
	ancestors.append(value)
	var out: Variant = null
	if value is Dictionary:
		var copied := {}
		var kept := 0
		for key: Variant in value as Dictionary:
			if kept >= MAX_VALUE_SNAPSHOT_ENTRIES:
				copied["<trimmed>"] = str((value as Dictionary).size() - kept)
				break
			copied[str(key).left(64)] = _bounded_jsonable(
				(value as Dictionary)[key], depth + 1, ancestors
			)
			kept += 1
		out = copied
	else:
		var items := []
		for entry: Variant in value as Array:
			if items.size() >= MAX_VALUE_SNAPSHOT_ENTRIES:
				items.append("<trimmed:%d>" % ((value as Array).size() - items.size()))
				break
			items.append(_bounded_jsonable(entry, depth + 1, ancestors))
		out = items
	ancestors.pop_back()
	return out


## One-time local warning (no wire) when a release export lacks
## always_track_call_stacks: reports still send, degraded honestly with
## backtrace_available=false and the error site present.
func _warn_release_without_call_stacks() -> void:
	if _stack_warning_emitted or not _release_export or _call_stacks_setting:
		return
	_stack_warning_emitted = true
	_report_issue(
		{
			"scope": "crash",
			"status": "warning",
			"code": "call_stacks_disabled",
			"message":
			"Enable debug/settings/gdscript/always_track_call_stacks for release backtraces."
		}
	)


# ── write-ahead persistence + wire ──────────────────────────────────────────


## Encode ONCE at capture; persist write-ahead BEFORE the send attempt (the
## process may die during the send). The encoded body is bounded to the
## sidecar's per-entry cap FIRST (_fit_report_to_cap) so write-ahead can
## never be refused for size — the persisted and dispatched bytes are the
## same, byte-identical thereafter. Falls back to the bounded in-session
## memory store when the durable persist fails for environmental reasons.
## Returns the dispatchable entry {body, crash_id, fatal, created_at,
## token(String|null)}.
## Write-ahead one report. `carry_key` tags the entry with the
## sentinel-carry evidence it discharges at settlement: the tag survives on
## the in-memory copy (the disk record stores its canonical fields only —
## disk-token entries discharge at persist time and need no tag).
func _persist_report(report: Dictionary, fatal: bool, carry_key: String = "") -> Dictionary:
	# Counting annotations belong to capture, before encoding/write-ahead.
	# The path owns fatality; script_error includes host emit_fatal(). Rates
	# outside the receiver's range remain unknown, never clamped or defaulted.
	report["fatal"] = fatal
	report.erase("non_fatal_sample_one_in")
	if not fatal and _sample_every >= 1 and _sample_every <= 1000000:
		report["non_fatal_sample_one_in"] = _sample_every
	var entry := {
		"body": _fit_report_to_cap(report),
		"crash_id": report["crash_id"],
		"fatal": fatal,
		"created_at": _clock.unix_ms(),
	}
	if carry_key != "":
		entry["carry_crash_id"] = carry_key
	var token: Variant = _storage.save_pending_crash(_scope, entry, _clock.unix_ms())
	if token is String:
		stats["persisted"] += 1
	else:
		stats["persist_failed"] += 1
		token = _retain_memory_pending(entry)
	entry["token"] = token
	return entry


## Bound the encoded body to the pending-entry write-ahead cap: a report
## the sidecar cannot retain would dispatch fire-and-forget — a network
## failure or process death before the response would lose even a FATAL
## report, violating the documented write-ahead guarantee ("for a fatal
## report 'later' does not exist"). Weight sheds in fixed priority order —
## frame locals, the log tail, breadcrumbs, threads beyond the first, the
## frame tail (16, then 4, innermost kept), finally the host-supplied
## context/metadata values — re-encoding after each rung until the body
## fits; what was shed is recorded honestly in context.truncated. After the
## last rung only bounded SDK-stamped fields remain (error site, exception,
## ≤4 frames, fingerprint), which always fit the 64 KiB cap. Environmental
## persist failures keep their defold best-effort path — this rung only
## removes the DETERMINISTIC refusal.
func _fit_report_to_cap(report: Dictionary) -> String:
	var cap: int = Storage.MAX_PENDING_CRASH_BODY_BYTES
	var body := JSON.stringify(report)
	if body.to_utf8_buffer().size() <= cap:
		return body
	var ladder: Array = [
		["locals", func() -> bool: return _shed_locals(report)],
		["log_tail", func() -> bool: return report.erase("raw_text")],
		["breadcrumbs", func() -> bool: return report.erase("breadcrumbs")],
		["extra_threads", func() -> bool: return _shed_extra_threads(report)],
		["frame_tail", func() -> bool: return _shed_frame_tail(report, 16)],
		["frame_tail", func() -> bool: return _shed_frame_tail(report, 4)],
		["host_maps", func() -> bool: return _shed_host_maps(report)],
	]
	stats["truncated"] += 1
	var shed: Array = []
	for step: Array in ladder:
		if not (step[1] as Callable).call():
			continue
		if not (str(step[0]) in shed):
			shed.append(str(step[0]))
		var context: Dictionary = report.get("context", {})
		context["truncated"] = ",".join(PackedStringArray(shed))
		report["context"] = context
		body = JSON.stringify(report)
		if body.to_utf8_buffer().size() <= cap:
			return body
	return body


static func _shed_locals(report: Dictionary) -> bool:
	var any := false
	for thread: Dictionary in report.get("threads", []):
		for frame: Dictionary in thread.get("frames", []):
			if frame.erase("locals"):
				any = true
	return any


static func _shed_extra_threads(report: Dictionary) -> bool:
	var threads: Array = report.get("threads", [])
	if threads.size() <= 1:
		return false
	report["threads"] = [threads[0]]
	return true


static func _shed_frame_tail(report: Dictionary, keep: int) -> bool:
	var any := false
	for thread: Dictionary in report.get("threads", []):
		var frames: Array = thread.get("frames", [])
		if frames.size() > keep:
			# Frame 0 is the innermost frame — the error site stays.
			thread["frames"] = frames.slice(0, keep)
			any = true
	return any


static func _shed_host_maps(report: Dictionary) -> bool:
	var any := false
	var context: Dictionary = report.get("context", {})
	var kept := {}
	for key: String in _SDK_CONTEXT_KEYS:
		if context.has(key):
			kept[key] = context[key]
	if kept.size() != context.size():
		report["context"] = kept
		any = true
	var metadata: Dictionary = report.get("metadata", {})
	if metadata.size() > 1 and metadata.has("kind"):
		report["metadata"] = {"kind": metadata["kind"]}
		any = true
	return any


## Bounded in-session fallback for entries whose durable save failed:
## oldest non-fatal evicted first; only-fatals + a non-fatal newcomer drops
## the newcomer. Best-effort — never survives a restart.
func _retain_memory_pending(entry: Dictionary) -> Variant:
	if (entry["body"] as String).to_utf8_buffer().size() > MAX_IN_MEMORY_BODY_BYTES:
		return null
	var total := (entry["body"] as String).to_utf8_buffer().size()
	for held: Dictionary in _memory_pending:
		total += (held["body"] as String).to_utf8_buffer().size()
	while _memory_pending.size() >= MAX_IN_MEMORY_PENDING or total > MAX_IN_MEMORY_TOTAL_BYTES:
		var victim := -1
		for i in range(_memory_pending.size()):
			if _memory_pending[i]["fatal"] != true:
				victim = i
				break
		if victim < 0:
			if entry["fatal"] != true:
				return null
			if _memory_pending.is_empty():
				break
			victim = 0
		total -= (_memory_pending[victim]["body"] as String).to_utf8_buffer().size()
		_memory_pending.remove_at(victim)
	_memory_seq += 1
	var stored := entry.duplicate(true)
	stored["token"] = "mem:%d" % _memory_seq
	_memory_pending.append(stored)
	return stored["token"]


## Resend the reports persisted by an earlier launch (or retained
## in-session), STRICTLY one at a time, oldest first: the next report
## dispatches only from the previous one's settlement, so backpressure
## stops the whole pass. A stored Retry-After deadline defers the pass
## (surfaced via stats.resend_deferred_until_ms); it survives relaunches
## and self-cleans when spent. One pass at a time; no egress while
## disabled.
func resend_pending() -> Dictionary:
	_retry_owed_persist()
	if not enabled:
		return {"ok": false, "error": "crash_disabled"}
	if _resend_active:
		return {"ok": true, "error": ""}
	var loaded := _storage.load_pending_entries(_scope, _clock.unix_ms())
	var queue: Array = []
	for item: Dictionary in loaded["items"]:
		# An entry whose recalled-copy removal is still owed is a canceled
		# report, not retained work — excluded until the removal lands;
		# in-flight tokens are excluded as ever.
		if not _tokens_in_flight.has(item["token"]) and not (item["token"] in _recall_removal_owed):
			queue.append(item)
	for held: Dictionary in _memory_pending:
		if not _tokens_in_flight.has(held["token"]):
			queue.append(held.duplicate(true))
	if queue.is_empty():
		stats["resend_deferred_until_ms"] = -1
		return {"ok": true, "error": ""}
	# Merge disk + memory by ACTUAL age (a memory-retained report can be
	# OLDER than a later report whose durable save succeeded). Stable: ties
	# keep insertion order (disk before memory) via the index rank.
	for i in range(queue.size()):
		queue[i]["_rank"] = i
	queue.sort_custom(
		func(left: Dictionary, right: Dictionary) -> bool:
			if left["created_at"] != right["created_at"]:
				return left["created_at"] < right["created_at"]
			return left["_rank"] < right["_rank"]
	)
	var deadline := _effective_defer_deadline(int(loaded["retry_after_until_ms"]))
	if deadline > 0:
		# Backpressure from an earlier send is still in force — the stored
		# server Retry-After window or the in-memory headerless backoff:
		# defer the whole pass; the reports stay durable for a later pass.
		stats["resend_deferred_until_ms"] = deadline
		return {"ok": true, "error": ""}
	# Handled reports held by a fatal-reserve window stay deferred until it ends.
	var reserve_surface := _reserve_deadline(int(loaded["reserve_until_ms"]))
	stats["resend_deferred_until_ms"] = reserve_surface
	_resend_active = true
	_resend_queue = queue
	_resend_index = 0
	_resend_step()
	return {"ok": true, "error": ""}


func _resend_step() -> void:
	if _resend_index >= _resend_queue.size():
		_resend_active = false
		_resend_queue = []
		if _resend_followup_wanted:
			# Reports queued by live emits WHILE this pass ran were not in
			# its snapshot: a cleanly finished pass runs one follow-up for
			# them (a retryable stop does not — the backpressure covers
			# them too).
			_resend_followup_wanted = false
			resend_pending()
		return
	if not enabled:
		# The egress gate holds at every dispatch point, not only at pass
		# start: a disable landing mid-pass stops it before the next send.
		_resend_active = false
		_resend_queue = []
		return
	var entry: Dictionary = _resend_queue[_resend_index]
	_resend_index += 1
	if entry.get("fatal") != true and _reserve_deadline(-1) > 0:
		# A handled report waits out the fatal-reserve window; fatal ones go on.
		_resend_step()
		return
	_dispatch_entry(
		entry,
		func(stop_pass: bool) -> void:
			if stop_pass:
				_resend_active = false
				_resend_queue = []
				return
			_resend_step()
	)


## Dispatch one pending entry — the persisted wire body VERBATIM
## (byte-identical to the original attempt). `on_settled` (optional) fires
## exactly once with stop_pass=true on a retryable failure.
func _dispatch_entry(entry: Dictionary, on_settled: Callable) -> void:
	if not enabled:
		_settle(on_settled, true)
		return
	stats["emitted"] += 1
	var token: Variant = entry.get("token")
	if token is String:
		_tokens_in_flight[token] = true
	var request := {
		"url": str(config["crash_url"]).rstrip("/") + ROUTE_INGEST,
		"method": "POST",
		"headers":
		{
			"Content-Type": "application/json",
			"Authorization": "Bearer " + str(config["crash_key"]),
			"X-ShardPilot-SDK": Transport.SDK_IDENTITY,
		},
		"body": entry["body"],
		"timeout_seconds": float(config.get("http_timeout_seconds", 15.0)),
	}
	# Handle kept until settlement so an opt-out can recall this send while
	# it is still transport-queued.
	_outstanding.append(
		{
			"request": request,
			"token": token,
			"fatal": entry.get("fatal") == true,
			"on_settled": on_settled
		}
	)
	_transport.request(request, _on_ingest_result.bind(request, entry, on_settled, _ready_epoch))


func _on_ingest_result(
	result: Dictionary, request: Dictionary, entry: Dictionary, on_settled: Callable, epoch: int
) -> void:
	_forget_outstanding(request)
	_observe_readiness(result, epoch, false)
	var token: Variant = entry.get("token")
	if token is String:
		_tokens_in_flight.erase(token)
	if result["ok"]:
		if not _record_accepted_response(result):
			stats["accepted"] += 1
		# The send was accepted: the pending copy is settled and any stored
		# backpressure window is over — the endpoint just took traffic. The
		# headerless backoff resets with it (a fresh first failure arms
		# nothing again). A settled report also discharges the sentinel-carry
		# evidence it was rebuilt from.
		_remove_pending(token, true)
		_discharge_for(entry)
		_resend_backoff_attempt = 0
		_resend_backoff_until_ms = -1
		_retry_after_until_ticks = -1
		_retry_after_disk_ms = -1
		stats["resend_deferred_until_ms"] = _reserve_deadline(-1)
		_settle(on_settled, false)
		return
	stats["failed"] += 1
	stats["last_error"] = str(result["code"])
	# Crash-plane terminality: 401 AND 403 are terminal (defold
	# crash/transport.lua parity — stricter than the events plane; there is
	# no re-mintable credential here, the crash key is static).
	var unauthorized: bool = result["unauthorized"] or int(result["status"]) == 403
	var disabled_kind: bool = (
		int(result["status"]) in [400, 404] and result.get("error_code") == "kind_not_enabled"
	)
	var retryable: bool = (result["retryable"] and not unauthorized) or disabled_kind
	var retry_after: int = result["retry_after_seconds"]
	if disabled_kind:
		retry_after = Transport.parse_retry_after(
			result.get("headers", {}), float(_clock.server_unix_ms()) / 1000.0
		)
	# The reserve refuses handled reports only: open their window and go on with
	# the pass, so fatal reports still go out.
	var fatal_reserve: bool = (
		int(result["status"]) == 429
		and result.get("error_code") == "crash_monthly_quota_fatal_reserve"
		and retry_after >= 0
	)
	if fatal_reserve:
		if retry_after > 0:
			var delay_ms := mini(retry_after * 1000, Storage.PENDING_CRASH_RETRY_AFTER_CLAMP_MS)
			var now_ms := _clock.unix_ms()
			_storage.set_pending_crash_retry_after(_scope, retry_after, now_ms, true)
			_reserve_disk_ms = now_ms + delay_ms
			_reserve_until_ms = maxi(_reserve_until_ms, _clock.ticks_ms() + delay_ms)
			_defer_queued_handled()
			stats["resend_deferred_until_ms"] = maxi(
				int(stats["resend_deferred_until_ms"]), _surface_ticks_deadline(_reserve_until_ms)
			)
		stats["last_retry_after"] = retry_after
	elif retryable:
		if retry_after > 0:
			# Persist the server's window with the pending record so the
			# backpressure survives a relaunch (clamped to one day).
			var delay_ms := mini(retry_after * 1000, Storage.PENDING_CRASH_RETRY_AFTER_CLAMP_MS)
			var now_ms := _clock.unix_ms()
			_storage.set_pending_crash_retry_after(_scope, retry_after, now_ms)
			_retry_after_disk_ms = now_ms + delay_ms
			_retry_after_until_ticks = maxi(_retry_after_until_ticks, _clock.ticks_ms() + delay_ms)
			stats["last_retry_after"] = retry_after
		else:
			# No header: arm the plane's own jittered window so later
			# passes stop hammering the failing endpoint (the docs
			# promised this parity with the events/consent planes).
			_arm_resend_backoff()
	else:
		if not unauthorized:
			stats["rejected"] += 1
		# Terminal: remove the pending copy so it is not retried forever —
		# and discharge any carry evidence with it: rebuilding
		# the same body next launch would meet the same terminal answer.
		_remove_pending(token, false)
		_discharge_for(entry)
	_report_issue(
		{
			"scope": "crash",
			"status": "unauthorized" if unauthorized else "rejected",
			"code": result["code"],
			"retryable": retryable,
		}
	)
	_settle(on_settled, retryable and not fatal_reserve)


## Headerless retryable failure: pace the next pass with the shared
## full-jitter shape — the FIRST consecutive failure arms nothing (it
## retries on the next dispatch point), sustained failure always waits
## inside [base 1 s, cap 60 s]. Monotone: an armed window never shortens.
func _arm_resend_backoff() -> void:
	_resend_backoff_attempt += 1
	var seconds := Transport.backoff_delay_seconds(_resend_backoff_attempt, _rng)
	if seconds >= 0.0:
		var deadline := _clock.ticks_ms() + int(seconds * 1000.0)
		if _resend_backoff_until_ms < 0 or deadline > _resend_backoff_until_ms:
			_resend_backoff_until_ms = deadline
		stats["resend_deferred_until_ms"] = _surface_ticks_deadline(_resend_backoff_until_ms)


func _resend_backoff_deferred() -> bool:
	return _resend_backoff_until_ms >= 0 and _clock.ticks_ms() < _resend_backoff_until_ms


func _surface_ticks_deadline(ticks_deadline: int) -> int:
	if ticks_deadline < 0:
		return -1
	var remaining := ticks_deadline - _clock.ticks_ms()
	return _clock.unix_ms() + remaining if remaining > 0 else -1


func _adopt_retry_after(stored_deadline: int) -> void:
	if stored_deadline > 0 and stored_deadline != _retry_after_disk_ms:
		var remaining := stored_deadline - _clock.unix_ms()
		if remaining > 0 and remaining <= Storage.PENDING_CRASH_RETRY_AFTER_CLAMP_MS:
			_retry_after_until_ticks = maxi(_retry_after_until_ticks, _clock.ticks_ms() + remaining)
		_retry_after_disk_ms = stored_deadline


func _adopt_reserve(stored_deadline: int) -> void:
	if stored_deadline > 0 and stored_deadline != _reserve_disk_ms:
		var remaining := stored_deadline - _clock.unix_ms()
		if remaining > 0 and remaining <= Storage.PENDING_CRASH_RETRY_AFTER_CLAMP_MS:
			_reserve_until_ms = maxi(_reserve_until_ms, _clock.ticks_ms() + remaining)
		_reserve_disk_ms = stored_deadline


## The effective pass deferral: the stored server Retry-After window (adopted
## onto monotonic ticks_ms() at load) folded with the in-memory backoff window.
func _effective_defer_deadline(stored_deadline: int) -> int:
	_adopt_retry_after(stored_deadline)
	var ticks_deadline := _retry_after_until_ticks
	if _resend_backoff_deferred():
		ticks_deadline = maxi(ticks_deadline, _resend_backoff_until_ms)
	return _surface_ticks_deadline(ticks_deadline)


## Queued handled sends wait for the reserve window too: they leave the
## transport queue and their durable copies go out with a pass after it.
## Queued fatal sends keep their place; the active request is never touched.
func _defer_queued_handled() -> void:
	var kept: Array = []
	var canceled_pass_steps: Array = []
	for row: Dictionary in _outstanding:
		if row["fatal"] or not _transport.cancel_queued(row["request"]):
			kept.append(row)
			continue
		if row["token"] is String:
			_tokens_in_flight.erase(row["token"])
		canceled_pass_steps.append(row["on_settled"])
	_outstanding = kept
	# A canceled pass entry never settles on its own: advance the pass past it.
	for on_settled: Callable in canceled_pass_steps:
		_settle(on_settled, false)


## The handled-only deferral: the stored fatal-reserve deadline folded with
## the one this session learned, tracked on monotonic ticks_ms().
func _reserve_deadline(stored_deadline: int) -> int:
	_adopt_reserve(stored_deadline)
	return _surface_ticks_deadline(_reserve_until_ms)


## Surface the server's per-crash response from an accepted (2xx) send: a
## `suppressed` crash was accepted but NOT stored (the actor withheld
## consent); `warnings` are non-fatal processing notices. Returns true iff
## suppressed (kept out of the accepted total). An unparseable body is a
## normal acceptance.
func _record_accepted_response(result: Dictionary) -> bool:
	if result.get("truncated", false) == true:
		return false
	var body: Variant = result.get("body", "")
	if not (body is String) or body == "":
		return false
	var json := JSON.new()
	if json.parse(body) != OK or not (json.data is Dictionary):
		return false
	var decoded := json.data as Dictionary
	if decoded.get("warnings") is Array and not (decoded["warnings"] as Array).is_empty():
		if (decoded["warnings"] as Array)[0] is String:
			stats["last_warning"] = (decoded["warnings"] as Array)[0]
	if decoded.get("suppressed") == true:
		stats["suppressed"] += 1
		return true
	return false


func _remove_pending(token: Variant, clear_retry_after: bool) -> void:
	if not (token is String):
		if clear_retry_after:
			# A tokenless accepted send (write-ahead persist was refused
			# outright) still clears the stored window — a stale window
			# would keep deferring passes the server is ready for.
			_storage.set_pending_crash_retry_after(_scope, -1, _clock.unix_ms())
		return
	if (token as String).begins_with("mem:"):
		for i in range(_memory_pending.size()):
			if _memory_pending[i]["token"] == token:
				_memory_pending.remove_at(i)
				break
		if clear_retry_after:
			_storage.set_pending_crash_retry_after(_scope, -1, _clock.unix_ms())
		return
	_storage.remove_pending_crash(_scope, token, clear_retry_after, _clock.unix_ms())


## Discharge the carry evidence a settled report was rebuilt from (no-op
## for reports that never came from the carry).
func _discharge_for(entry: Dictionary) -> void:
	var key := str(entry.get("carry_crash_id", ""))
	if key != "":
		_discharge_carry(key)


func _forget_outstanding(request: Dictionary) -> void:
	for i in range(_outstanding.size()):
		if is_same(_outstanding[i]["request"], request):
			_outstanding.remove_at(i)
			return


func _settle(on_settled: Callable, stop_pass: bool) -> void:
	if on_settled.is_valid():
		on_settled.call(stop_pass)


func _report_issue(issue: Dictionary) -> void:
	if _diagnose_hook is Callable:
		(_diagnose_hook as Callable).call(issue)


# ── observability ───────────────────────────────────────────────────────────


func logger_sink() -> LoggerSink:
	return _sink


func snapshot_stats() -> Dictionary:
	var out := stats.duplicate(true)
	out.merge(_sink.counters())
	out["enabled"] = enabled
	out["enabled_reason"] = enabled_reason
	out["native_sidecar_present"] = _native_sidecar_present
	out["memory_pending"] = _memory_pending.size()
	return out
