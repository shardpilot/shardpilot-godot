extends RefCounted
## INTERNAL — not public API (SemVer excluded).
##
## Core client: config validation, identity, the consent state machine,
## the durable kind-carrying consent-receipt outbox with parking and the
## verified-identity re-key ledger, the grant-gated offline-spool policy
## with the owed-wipe obligation, the in-memory event queue, and the
## events-plane publish leg.
##
## Behavioral reference: shardpilot-defold v0.9.1 client.lua; deliberate
## Godot deltas (canonical-actor receipt keying, verified-receipt parking,
## denial-preferring eviction, the re-key ledger) are marked at their sites.
##
## The events plane is complete here: 202 per-event response parsing, the
## kill-switch and schema-revision terminal paths, the strict-consent
## 503-spool-resend lane, the durable spool machinery (append-once,
## ack-based removal, chunked resend-before-fresh, persisted Retry-After
## deferral), and the pump()-driven retry cadence. Execution model: the
## core is single-thread-executed by construction — on threaded runtimes
## every call runs on the worker thread (the facade marshals), on the
## single-threaded poll driver everything runs on the main thread.

const AnalyticsRetry := preload("res://addons/shardpilot/internal/analytics_retry.gd")
const ConsentNotice := preload("res://addons/shardpilot/internal/consent_notice.gd")
const Clock := preload("res://addons/shardpilot/internal/clock.gd")
const CrashClient := preload("res://addons/shardpilot/internal/crash_client.gd")
const Envelope := preload("res://addons/shardpilot/internal/envelope.gd")
const FlushLifecycle := preload("res://addons/shardpilot/internal/flush_lifecycle.gd")
const EventNames := preload("res://addons/shardpilot/internal/event_names.gd")
const Ids := preload("res://addons/shardpilot/internal/ids.gd")
const RemoteConfig := preload("res://addons/shardpilot/internal/remote_config.gd")
const Promotions := preload("res://addons/shardpilot/internal/promotions.gd")
const Observability := preload("res://addons/shardpilot/internal/observability.gd")
const RejectionHistory := preload("res://addons/shardpilot/internal/rejection_history.gd")
const SessionLifecycle := preload("res://addons/shardpilot/internal/session_lifecycle.gd")
const Storage := preload("res://addons/shardpilot/internal/storage.gd")
const Transport := preload("res://addons/shardpilot/internal/transport.gd")
const TutorialCore := preload("res://addons/shardpilot/internal/tutorial.gd")
const WaitingWork := preload("res://addons/shardpilot/internal/waiting_work.gd")
const Compression := preload("res://addons/shardpilot/internal/compression.gd")

## Consent states. Both denial flavors are treated identically by every
## analytics gate; denied_forced_minor additionally carries
## provenance on the consent receipt (reason).
const CONSENT_UNKNOWN := "unknown"
const CONSENT_GRANTED := "granted"
const CONSENT_DENIED := "denied"
const CONSENT_DENIED_FORCED_MINOR := "denied_forced_minor"

## The actor kinds a receipt may carry. user_unverified is NEVER sent:
## a Mode-A self-asserted user_id is never the receipt actor.
const KIND_ANON := "anon"
const KIND_USER_VERIFIED := "user_verified"

## Durable consent-receipt outbox capacity (FIFO, no TTL); the eviction
## policy lives in storage.gd (denial-preferring).
const OUTBOX_CAP := Storage.MAX_CONSENT_OUTBOX_ENTRIES

## Offline event spool defaults (caller-overridable via init config) and the
## fleet-parity file budget (NOT an engine constraint — see storage.gd).
const SPOOL_MAX_EVENTS_DEFAULT := Storage.SPOOL_DEFAULT_MAX_EVENTS
const SPOOL_MAX_BYTES_DEFAULT := Storage.SPOOL_DEFAULT_MAX_BYTES
const SPOOL_FILE_BUDGET_BYTES := Storage.MAX_SPOOL_FILE_BYTES

## Identifier acceptance clamp: non-empty String up to this many bytes;
## oversized identifiers are rejected, never truncated (defold v0.9.1
## clamp, adopted from day one). Bound defined once in storage.gd.
const IDENTIFIER_MAX_BYTES := Storage.MAX_IDENTIFIER_BYTES

## In-memory event queue bound. 1000 is the cross-SDK canonical default;
## not config-exposed in v1 (the public configuration keys omit it).
const QUEUE_LIMIT := 1000

## Mode B token refresh lead, ms (defold default; not config-exposed in v1).
const TOKEN_REFRESH_LEAD_MS := 60000

## Depth bound for props/context snapshots (defold max_snapshot_depth).
const MAX_SNAPSHOT_DEPTH := 4

## All host configuration keys. Admission precedes null-value normalization,
## so misspelled and removed keys are refused even when their value is null.
const _CONFIG_KEYS: Array[String] = [
	"purchase_reference_enabled",
	"promotions_enabled",
	"promotions_store",
	"promotions_placements",
	"workspace_key",
	"app_key",
	"environment_key",
	"ingest_url",
	"app_url",
	"remote_config_enabled",
	"crash_url",
	"publishable_key",
	"token_provider",
	"crash_key",
	"diagnostics",
	"log_level",
	"platform",
	"app_version",
	"app_build",
	"anonymous_id",
	"source",
	"spool_enabled",
	"spool_max_events",
	"spool_max_bytes",
	"batch_size",
	"rejection_capacity",
	"http_timeout_seconds",
	"flush_interval_seconds",
	"session_timeout_seconds",
	"consent_kind_emission_enabled",
	"device_details_enabled",
	"request_compression_enabled",
	"quit_flush_enabled",
	"focus_persist_enabled",
	"web_crash_host_assert_enabled",
	"crash_log_tail_enabled",
	"crash_locals_enabled",
	"crash_sample_every",
	"crash_session_max_reports",
	"crash_consent_posture",
]

const _BOOL_KEYS: Array[String] = [
	"purchase_reference_enabled",
	"promotions_enabled",
	"remote_config_enabled",
	"spool_enabled",
	"quit_flush_enabled",
	"focus_persist_enabled",
	"web_crash_host_assert_enabled",
	"crash_log_tail_enabled",
	"crash_locals_enabled",
	"consent_kind_emission_enabled",
	"device_details_enabled",
	"request_compression_enabled",
]
const _OPTIONAL_STRING_KEYS: Array[String] = [
	"platform",
	"app_version",
	"app_build",
	"crash_key",
]

## Denials that this process has seen. An object made before the last one is dead
## for good, also when the client was replaced since.
static var _consent_denial_epoch := 0

## "" when construction succeeded; otherwise the init error code (the
## facade surfaces it and discards the instance). A failed construction
## performs no IO and no traffic.
var init_error := ""

## Normalized configuration (validated types, defaults applied).
var config: Dictionary = {}

var initialized := false
var consent_state := CONSENT_UNKNOWN
var user_id := ""
var anonymous_id := ""
var purchase_epoch := 0
var stats: Dictionary = {}
var promotions: Promotions
var promotion_counters: Promotions.Counters
var _rejections := RejectionHistory.new()

var _storage: Storage
var _transport: Transport
var _ids: Ids
var _clock: Clock
var _rng := RandomNumberGenerator.new()
var _scope: Dictionary = {}

## Stamp of the current persisted decision; one re-key ledger epoch per
## explicit decision instance.
var _consent_notice: Dictionary = {}
var _consent_decided_at := ""
## Monotonic decision sequence riding next to the second-precision
## decided_at stamp: strictly increases with every
## explicit decision applied on this device lineage, persisted in the
## identity record and stamped into receipts (retention-only, never on the
## wire), so the boot belt can order a denial receipt against a restored
## record when both landed in the SAME clock second.
var _consent_decided_seq := 0
var _consent_last_decided_s := -1
## Verified subjects already re-keyed for the CURRENT decision instance;
## persisted in the identity record so relaunches do not
## duplicate. Every new decision opens an epoch; a forced-denial no-op preserves it.
var _rekey_subjects: Array = []
## The subset the identity record durably holds for this epoch. While a newer
## seed waits for its receipt, a rewrite of the record keeps exactly these.
var _rekey_durable: Array = []

var _queue: Array = []
## Local clocks never enter an event's wire envelope.
var _analytics_retry := AnalyticsRetry.new()
## Idle flush cadence: the unix-ms deadline at which QUEUED events publish
## with no explicit flush(). -1 means "nothing queued, nothing armed" — an
## idle client arms no deadline and issues no requests, so this is a batching
## bound and never a heartbeat. Armed from pump() rather than track() so the
## one place that owns the cadence is the one place that spends it.
var _cadence_due_ms := -1
## When non-null: {"events": Array, "payload": Variant} — the retained
## batch; the payload is built once and re-sent verbatim on retries.
var _in_flight_batch: Variant = null
var _publish_in_flight := false
## Latched when a publish is refused for its content coding: this deployment
## cannot read gzip, so nothing else this session sends may be compressed.
var _compression_refused := false
## The exact request Dictionary the current publish handed to the transport
## (null while none): _publish_in_flight alone cannot tell a request the
## driver STARTED from one still transport-queued behind an in-flight
## consent receipt, and the denial cleanup may recall only the latter.
var _publish_request: Variant = null
var _publish_retry_after_ms := -1
var _publish_backoff_attempt := 0

## Durable consent-receipt outbox mirror (oldest first). Receipts deliver
## serially in decision order; _outbox_dirty marks an owed durable write
## retried at every consent dispatch point; the consent deferral fields pace
## retries independently of the events plane.
var _outbox: Array = []
var _outbox_dirty := false
var _had_prior_grant := false
var _consent_held_grants: Dictionary = {}
## The identity-persist chain (denial marker ->
## record -> marker removal) is owed a re-run — armed when any chain step
## fails, retried at every dispatch point (init consolidation,
## set_consent's own chain, flush, persist, shutdown, drain_persist),
## cleared by the first fully-clean chain. The crash plane's owed
## re-persist shape, transplanted.
var _identity_persist_owed := false
## Set while a fail-closed state was imposed from evidence that could not name
## what it lost (an unreadable receipt trail). _persist_identity() consults it
## so a MEMORY-ONLY refusal is never written down; the belt and an explicit
## fresh decision clear it. The restored trio is what the record said before
## the override — captured, because consent_state no longer holds it.
var _consent_unreadable_imposed := false
## The outbox's OWN read failure, separate from the shared imposition. The
## persist shadow covers BOTH arms; the outbox WRITE HOLD keys on this alone,
## or an unreadable marker holds a readable outbox hostage and wedges its write.
var _consent_outbox_unreadable := false
var _consent_restored_notice: Dictionary = {}
var _consent_restored_state := ""
var _consent_restored_decided_at := ""
var _consent_restored_decided_seq := 0
var _consent_in_flight_key := ""
var _consent_retry_after_ms := -1
var _consent_backoff_attempt := 0
## Idempotency keys the LAST successful outbox save evicted at the cap
## (reset on every successful save). Consulted by the ledger writes that
## follow an enqueue: a receipt in this list was dropped BEFORE it could
## dispatch, so no ledger entry may claim it.
var _last_save_evicted: Array = []

## Grant-gated spool state. _spool_record mirrors the
## persisted envelope list (oldest first) and _spool_index its event_ids, so
## appends de-duplicate and acknowledged batches are removed cheaply.
## _spool_batches holds the resend chunks a granted init loaded
## (resend-before-fresh). _spool_settled marks entries acknowledged (or
## terminally rejected) whose removal rewrite is still owed. The owed-wipe
## flag is memory-only; the persisted non-granted decision is what makes
## the obligation survive relaunch.
var _spool_record: Array = []
var _spool_index: Dictionary = {}

## Running cap-admission state ({live, sizes, total}) so the append path
## never re-measures the backlog. Cleared by every rewrite, which reseeds it.
var _spool_state: Dictionary = {}
var _spool_batches: Array = []
var _spool_settled: Dictionary = {}
var _spool_rewrite_pending := false
## Set when boot found a spool stamped at an epoch this build does not know.
## While it is true the spool file is READ-ONLY: see _write_spool_record.
var _spool_wire_epoch_held := false
## Ids whose tombstone append was refused. Retried on the next settlement while
## the hold stands -- a rewrite cannot discharge them, because it is refused for
## as long as any unsettled foreign envelope remains.
var _spool_tombstones_owed: Array = []
## A deadline-only write that was refused. Retried at the next dispatch point;
## a rewrite cannot discharge it while the hold stands.
var _spool_deadline_write_pending := false
var _spool_purge_pending := false
## Server-requested backpressure deadline destined for the spool record
## (epoch ms, -1 none) and the deadline the durable record currently
## carries — a still-future stored deadline restores the publish deferral
## across relaunch.
var _spool_retry_after_ms := -1
var _spool_retry_after_set_at_ms := -1
var _spool_disk_deadline_ms := -1
var _spool_disk_deadline_set_at_ms := -1

var _session_id := ""
var _session_sequence := 0
var _session_active := false
var _session_lifecycle := SessionLifecycle.new()
var _flush_lifecycle := FlushLifecycle.new()

var _token := ""
var _token_expires_at_ms := -1
## A freshly minted token with a server expiry goes on the wire at least once
## before expiry is judged, so a fast device clock cannot silence a launch.
var _token_fresh := false
var _token_request_in_flight := false
var _token_request_deadline_ms := -1
## Fences both identity changes and individual provider attempts.
var _token_epoch := 0

## Host-callback delivery seams (threaded runtime): when host_marshal is
## set, host-facing callables (diagnostics hook, token provider) queue for
## main-thread delivery instead of running inline, and the provider's
## completion re-enters the worker-owned core through core_post. Both null
## on the single-threaded driver (inline invocation, defold parity).
## Construction-time diagnostics, held until the facade adopts this client.
var _pending_init_issues: Array[Dictionary] = []

var _observability: Observability
var _host_marshal: Variant = null
var _core_post: Variant = null

## One-way supersession latch: set by the facade — from
## the MAIN thread, hence the mutex — when a re-init replaces this client
## after a MISSED drain deadline. The wedged worker still holds the queued
## drain job (or is blocked mid-slice); once it unwedges, running that late
## lifecycle work against records the REPLACEMENT client now owns would
## clobber them (worst: drain_persist clearing the successor's session
## sentinel). A latched client refuses its deferred lifecycle/pump work at
## every step boundary; the single write a blocked slice is already inside
## completes and stands (ownership is never seized).
var _superseded := false
var _supersede_mutex := Mutex.new()

## Remote-config plane (null unless remote_config_enabled is true) and the
## crash plane (null unless crash_url is configured). Both live in
## the core so every access rides the single-thread-execution invariant;
## each owns its OWN transport instance (defold parity: deliberately
## separate from the analytics transport) pumped from this client's pump().
var _remote_config: RemoteConfig = null
var _crash: CrashClient = null
## Test seams: injected plane transports/overrides (null -> real defaults).
var _rc_transport_dep: Variant = null
var _promotion_transport: Variant
var _crash_transport_dep: Variant = null
var _crash_overrides: Dictionary = {}
var _previous_screen_name := ""
var _tutorials: Array = []
var _waiting := WaitingWork.new()
## The session that the SDK's own events have opened, as when a start from before the
## answer goes out. The game's session start that follows announces it and opens no
## second one.
var _unannounced_session_id := ""
var _gameplay_hooks: Variant = null
var _device_details_provider: Callable = Callable()
var _device_details_cache: Dictionary = {}


func _init(raw_config: Variant, deps: Dictionary = {}, defer_boot: bool = false) -> void:
	_storage = deps["storage"] if deps.get("storage") != null else Storage.new()
	_clock = deps["clock"] if deps.get("clock") != null else Clock.new()
	_ids = deps["ids"] if deps.get("ids") != null else Ids.new(_clock)
	_transport = deps["transport"] if deps.get("transport") != null else Transport.new()
	if _transport.has_method("set_clock"):
		_transport.set_clock(_clock)
	if deps.get("rng") != null:
		_rng = deps["rng"]
	else:
		_rng.randomize()
	if deps.get("host_marshal") is Callable:
		_host_marshal = deps["host_marshal"]
	if deps.get("core_post") is Callable:
		_core_post = deps["core_post"]
	_rc_transport_dep = deps.get("rc_transport")
	_promotion_transport = deps.get("promotion_transport")
	_crash_transport_dep = deps.get("crash_transport")
	if deps.get("device_details_provider") is Callable:
		_device_details_provider = deps["device_details_provider"]
	_crash_overrides["crash_ready_transport"] = deps.get("crash_ready_transport", Callable())
	for key: String in ["crash_web_runtime", "crash_release_export", "crash_call_stacks_setting"]:
		if deps.get(key) != null:
			_crash_overrides[key] = deps[key]
	_reset_stats()
	init_error = _validate_and_normalize(raw_config)
	if init_error != "":
		return
	_observability = Observability.new(config)
	_scope = {"workspace_id": config["workspace_id"], "app_id": config["app_id"]}
	if not defer_boot:
		_activate()


## The facade validates a replacement before terminating the old owner,
## then activates it only after that owner has stopped or been fenced.
func _activate() -> void:
	if initialized or init_error != "":
		return
	initialized = true
	_boot()


# ── configuration validation ──────────────────────────────────────────────


func _validate_and_normalize(raw: Variant) -> String:
	if not (raw is Dictionary):
		return "config_required"
	for key: Variant in raw as Dictionary:
		if not (key is String or key is StringName) or key not in _CONFIG_KEYS:
			return "unknown_config_key"
	# A null VALUE on any known key reads as ABSENCE,
	# uniformly. JSON-derived configs carry explicit nulls ({"platform":
	# null}), and Dictionary.get(key, default) returns the stored null, not
	# the default — so nulls slipped past the null-skipping optional
	# validators AND the assembly defaults: config.platform rode null into
	# crash bodies (and vanished from event envelopes), spool_enabled: null
	# read as disabled (persist() -> spool_disabled, offline durability
	# silently off), consent_kind_emission_enabled: null stripped the wire kind. The
	# defold reference cannot even represent present-with-null (Lua nil IS
	# absence; validate_config checks `== nil`), so absence is the
	# parity-true reading — applied at this single choke point so every
	# required/default/presence rule downstream sees one shape. The caller's
	# Dictionary is never mutated.
	var source: Dictionary = {}
	for key: Variant in raw as Dictionary:
		if (raw as Dictionary)[key] != null:
			source[key] = (raw as Dictionary)[key]
	var err := _validate_required(source)
	# Check option types before auth interprets their values to decide which
	# credential combinations are allowed.
	if err == "":
		err = _validate_optional_types(source)
	if err == "":
		err = _validate_auth(source)
	if err == "":
		err = _normalize_values(source)
	return err


func _validate_required(source: Dictionary) -> String:
	for key: String in ["workspace_key", "app_key", "environment_key", "ingest_url"]:
		var err := _required_string_error(source, key)
		if err != "":
			return err
	if not _valid_base_url(source["ingest_url"]):
		return "invalid_ingest_url"
	for key: String in ["app_url", "crash_url"]:
		if source.get(key) != null and not _valid_base_url(source[key]):
			return "invalid_" + key
	if (
		source.get("remote_config_enabled") is bool
		and source["remote_config_enabled"]
		and source.get("app_url") == null
	):
		return "app_url_required"
	return ""


static func _required_string_error(source: Dictionary, key: String) -> String:
	var value: Variant = source.get(key)
	if value == null:
		return key + "_required"
	if not (value is String):
		return "invalid_" + key
	if value == "":
		return key + "_required"
	return ""


## Remote config and client Promotions require the publishable key even in
## Mode B. The token provider still authenticates analytics ingest.
func _validate_auth(source: Dictionary) -> String:
	if source.get("token_provider") != null and not (source["token_provider"] is Callable):
		return "invalid_token_provider"
	if source.get("publishable_key") != null and not (source["publishable_key"] is String):
		return "invalid_publishable_key"
	var has_provider: bool = source.get("token_provider") is Callable
	var has_key: bool = source.get("publishable_key") is String and source["publishable_key"] != ""
	var has_remote_config := is_same(source.get("remote_config_enabled"), true)
	var error := ""
	var client := is_same(source.get("source", "client"), "client")
	var needs_promotions: bool = source.get("promotions_enabled", false) and client
	var checkout := is_same(source.get("purchase_reference_enabled"), true)
	var native_checkout := checkout and client and not OS.has_feature("web")
	if has_provider and has_key and not (has_remote_config or needs_promotions or native_checkout):
		error = "auth_mode_conflict"
	elif not has_provider and not has_key:
		error = "auth_required"
	elif has_remote_config and not has_key:
		error = "remote_config_publishable_key_required"
	elif needs_promotions and not has_key:
		error = "promotions_publishable_key_required"
	elif source.get("crash_url") != null and _blank_crash_key(source):
		# The crash plane authenticates with a STATIC crash:write key — no
		# token_provider dual-mode there (defold crash/client.lua parity).
		error = "crash_key_required"
	return error


static func _blank_crash_key(source: Dictionary) -> bool:
	var crash_key: Variant = source.get("crash_key")
	return crash_key == null or (crash_key is String and crash_key == "")


func _validate_optional_types(source: Dictionary) -> String:
	if source.get("log_level", "warn") not in Observability.LEVELS:
		return "invalid_log_level"
	for key in _BOOL_KEYS:
		if source.get(key) != null and not (source[key] is bool):
			return "invalid_" + key
	for key in _OPTIONAL_STRING_KEYS:
		if source.get(key) != null and not (source[key] is String):
			return "invalid_" + key
	if source.get("diagnostics") != null and not (source["diagnostics"] is Callable):
		return "invalid_diagnostics"
	if source.get("anonymous_id") != null and not _valid_identity(source["anonymous_id"], true):
		return "invalid_anonymous_id"
	return _validate_crash_knobs(source)


## Tier-1 volume knobs: type-validated at init; the crash phase pins their
## defaults and semantics (absent stays absent here).
static func _validate_crash_knobs(source: Dictionary) -> String:
	if source.get("crash_sample_every") != null:
		var every: Variant = _config_int(source["crash_sample_every"])
		if every == null or int(every) < 0:
			return "invalid_crash_sample_every"
	if source.get("crash_session_max_reports") != null:
		var cap: Variant = _config_int(source["crash_session_max_reports"])
		if cap == null or int(cap) < 1:
			return "invalid_crash_session_max_reports"
	return ""


func _normalize_values(source: Dictionary) -> String:
	var out := {
		"workspace_id": source["workspace_key"],
		"app_id": source["app_key"],
		"environment_id": source["environment_key"],
		"ingest_url": (source["ingest_url"] as String).rstrip("/"),
		"app_url": null,
		"remote_config_enabled": source.get("remote_config_enabled", false),
		"purchase_reference_enabled": source.get("purchase_reference_enabled", false),
		"crash_url": null,
		"crash_key": source.get("crash_key"),
		"token_provider": source.get("token_provider"),
		"publishable_key": "",
		"diagnostics": source.get("diagnostics"),
		"log_level": source.get("log_level", "warn"),
		"platform": Envelope.normalize_platform(source.get("platform", _detect_platform())),
		"app_version": source.get("app_version"),
		"app_build": source.get("app_build"),
		"anonymous_id": source.get("anonymous_id"),
		"spool_enabled": source.get("spool_enabled", true),
		# Consent-receipt kind wire emission: default-ON fleet-wide (owner
		# decision 2026-07-21); the escape hatch strips the kind field from
		# the WIRE payload only — the stored receipt always keeps it (it
		# drives credential selection and parking).
		"consent_kind_emission_enabled": source.get("consent_kind_emission_enabled", true),
		"device_details_enabled": source.get("device_details_enabled", true),
		# Analytics batch bodies over Compression.MINIMUM_BYTES go out
		# gzip-compressed. Default ON: a batch body is the same envelope keys
		# repeated per event and compresses hard, the ingest body cap still
		# applies to the UNCOMPRESSED body, and a deployment that cannot read
		# the coding says so with a distinct detail code — the client then
		# stops compressing for the session and re-sends the same batch
		# uncompressed rather than dropping it.
		"request_compression_enabled": source.get("request_compression_enabled", true),
		"quit_flush_enabled": source.get("quit_flush_enabled", false),
		"focus_persist_enabled": source.get("focus_persist_enabled", false),
		"web_crash_host_assert_enabled": source.get("web_crash_host_assert_enabled", false),
		"crash_log_tail_enabled": source.get("crash_log_tail_enabled", false),
		"crash_locals_enabled": source.get("crash_locals_enabled", false),
		"crash_sample_every":
		_config_int(source.get("crash_sample_every", CrashClient.DEFAULT_CRASH_SAMPLE_EVERY)),
		"crash_session_max_reports": source.get("crash_session_max_reports"),
	}
	if out["crash_session_max_reports"] != null:
		# Validated above; store the coerced integer so the crash plane
		# never reads a float-typed cap (JSON configs).
		out["crash_session_max_reports"] = _config_int(out["crash_session_max_reports"])
	if source.get("app_url") != null:
		out["app_url"] = (source["app_url"] as String).rstrip("/")
	if source.get("crash_url") != null:
		out["crash_url"] = (source["crash_url"] as String).rstrip("/")
	if source.get("publishable_key") is String and source["publishable_key"] != "":
		out["publishable_key"] = source["publishable_key"]
	var source_kind: Variant = source.get("source", "client")
	if source_kind not in ["client", "server", "backend"]:
		return "invalid_source"
	out["source"] = source_kind
	var posture: Variant = source.get("crash_consent_posture", "legitimate_interest")
	if posture not in ["legitimate_interest", "diagnostics_category"]:
		return "invalid_crash_consent_posture"
	out["crash_consent_posture"] = posture
	var err := _normalize_int(source, out, "batch_size", 25, 1, 100)
	if err == "":
		err = _normalize_int(source, out, "rejection_capacity", 64, 1, -1)
	if err == "":
		err = _normalize_int(source, out, "spool_max_events", SPOOL_MAX_EVENTS_DEFAULT, 1, -1)
	if err == "":
		err = _normalize_int(
			source, out, "spool_max_bytes", SPOOL_MAX_BYTES_DEFAULT, 1024, SPOOL_FILE_BUDGET_BYTES
		)
	if err == "":
		err = _normalize_positive_number(source, out, "http_timeout_seconds", 15.0)
	# The idle flush cadence. Godot v1 pinned NO such knob, which made the
	# shipped default "never publish automatically" — queued events waited for
	# an explicit flush() and were DROPPED at QUEUE_LIMIT if none came. That is
	# the adversarial default this SDK had; 15 s is the fleet-wide value the
	# other four SDKs now carry. A host that wants the old manual-only
	# behaviour sets a long interval; it cannot set zero, because "off" is
	# exactly the default the idle flush cadence removes.
	if err == "":
		err = _normalize_positive_number(source, out, "flush_interval_seconds", 15.0)
	if err == "":
		err = _normalize_positive_number(source, out, "session_timeout_seconds", 30.0)
	if err != "":
		return err
	err = Promotions.configure(source, out)
	if err != "":
		return err
	config = out
	_rejections.capacity = config["rejection_capacity"]
	# Tier 3 of the platform-fold corpus. PROVENANCE decides, not the value:
	# `source` holds only the keys the caller supplied non-null, so
	# has("platform") IS "the host set one". Why the silent half carries the
	# weight: Envelope.is_unmapped. Why this is QUEUED and not emitted here:
	# shardpilot.gd, which drains it after adoption.
	if source.has("platform"):
		var issue: Variant = Envelope.unmapped_platform_issue(source["platform"])
		if issue is Dictionary:
			_pending_init_issues.append(issue)
	return ""


## One issue per return so the facade can re-check adoption between deliveries.
## Construction diagnostics do not overwrite a later boot/event latch.
func flush_init_diagnostics() -> bool:
	if _pending_init_issues.is_empty():
		return false
	_observability.emit(self, _pending_init_issues.pop_front())
	return not _pending_init_issues.is_empty()


## Positive-number knob (seconds), shared by the cadence/timeout keys so
## each one costs the caller a chained error rather than its own return.
static func _normalize_positive_number(
	source: Dictionary, out: Dictionary, key: String, default_value: float
) -> String:
	var value: Variant = source.get(key, default_value)
	if not (value is float or value is int):
		return "invalid_" + key
	# is_finite BEFORE the sign test, because `NAN <= 0.0` is FALSE: a NAN
	# would sail through the range check and only surface later as a garbage
	# int() conversion when a deadline is built from it. INF passes the sign
	# test honestly and is just as unusable.
	var seconds := float(value)
	# Upper bound as well as lower. A finite-but-enormous value (1e20) passes
	# every sign and finiteness test, then overflows int64 when it is turned
	# into a millisecond deadline — and the maxi(1, …) floor downstream turns
	# that garbage into a ONE MILLISECOND interval, so a config written to mean
	# "almost never batch automatically" flushes on every frame instead. The
	# bound is the SDK's existing 24h Retry-After clamp, which is already the
	# longest wait anything here is allowed to ask for.
	if not is_finite(seconds) or seconds <= 0.0:
		return "invalid_" + key
	if seconds > float(Transport.RETRY_AFTER_CLAMP_SECONDS):
		return "invalid_" + key
	out[key] = seconds
	return ""


static func _normalize_int(
	source: Dictionary,
	out: Dictionary,
	key: String,
	default_value: int,
	min_value: int,
	max_value: int
) -> String:
	var value: Variant = _config_int(source.get(key, default_value))
	if value == null or int(value) < min_value:
		return "invalid_" + key
	if max_value >= 0 and int(value) > max_value:
		return "invalid_" + key
	out[key] = int(value)
	return ""


## Integer-option coercion: JSON.parse has no integer
## type, so a JSON-backed init config carries every number as a float —
## the documented integer options must accept a WHOLE-number float as its
## integer (25.0 is 25), while a fractional value keeps the documented
## invalid_* refusal (never rounded) and every other type stays rejected.
## null = "not an acceptable integer".
static func _config_int(value: Variant) -> Variant:
	if value is int:
		return value
	if value is float and is_finite(value) and value == floorf(value):
		return int(value)
	return null


## Base-URL shape rule (defold valid_ingest_url parity): http(s), no query/
## fragment/userinfo, path empty or "/", plain-http only for local hosts.
static func _valid_base_url(value: Variant) -> bool:
	if not (value is String) or value == "":
		return false
	var url := value as String
	if "?" in url or "#" in url or "@" in url:
		return false
	var parsed: Variant = Transport.HttpDriver._parse_url(url)
	if parsed == null or parsed["path"] != "/":
		return false
	if parsed["scheme"] == "http":
		return parsed["host"] in ["localhost", "127.0.0.1", "::1"]
	return true


## Detect through the same twelve-value event/crash vocabulary as host values.
static func _detect_platform() -> String:
	return Envelope.normalize_platform(OS.get_name())


static func _valid_identity(value: Variant, header: bool = false) -> bool:
	return (
		value is String
		and value != ""
		and (value as String).to_utf8_buffer().size() <= IDENTIFIER_MAX_BYTES
		and (not header or RemoteConfig.valid_header_identity((value as String).to_utf8_buffer()))
	)


## Both explicit denial flavors close the analytics pipeline identically;
## the setter also preserves the forced-minor restriction.
static func consent_denied_state(state: String) -> bool:
	return state == CONSENT_DENIED or state == CONSENT_DENIED_FORCED_MINOR


# ── construction spine ──────────────────────────────────────────────────────


func _boot() -> void:
	# Single-owner IO discipline: the thread constructing this client (the
	# runtime worker on threaded exports, the main thread on the
	# single-threaded poll driver) owns every durable-record access from
	# here on; storage's debug assert seam catches violations.
	_storage.claim_owner_thread()
	# Reclaim temp files a crashed or superseded writer left behind before
	# any record loads (per-write unique temp names make
	# orphans possible; nothing of this lineage is mid-publish at init).
	_storage.sweep_temp_files()
	var stored: Variant = _storage.load_identity(_scope)
	var stored_dict: Dictionary = stored if stored is Dictionary else {}
	if not stored_dict.is_empty() and not _valid_identity(stored_dict.get("anonymous_id")):
		# Strict parse: a PARSEABLE record whose anonymous_id fails
		# the identifier rules (missing / empty / over the byte bound) is a
		# malformed record, and malformed reads fail closed PER RECORD —
		# nothing in it is trusted. Restoring the consent decision while
		# minting a REPLACEMENT anonymous id would open the pipeline for an
		# actor that never decided; the launch degrades
		# exactly like a lost record instead: consent unknown,
		# fresh identity, ledger ignored, spool purged below.
		stored_dict = {}
	var prior_seq := 0
	var raw_prior_seq: Variant = stored_dict.get("consent_decided_seq")
	if (raw_prior_seq is int or raw_prior_seq is float) and int(raw_prior_seq) > 0:
		prior_seq = int(raw_prior_seq)
	var prior_decided_at: Variant = stored_dict.get("consent_decided_at")
	if (
		_valid_identity(config.get("anonymous_id"))
		and _valid_identity(stored_dict.get("anonymous_id"))
		and config["anonymous_id"] != stored_dict["anonymous_id"]
	):
		# A CONFIGURED anonymous_id override differing
		# from the VALID persisted record is an identity change at init —
		# the decision on record belongs to the PREVIOUS actor, and a proper
		# runtime rotation can never produce this state (set_anonymous_id
		# rewrites the record atomically with the switch, so the next launch
		# matches). Restoring the old consent here would open the pipeline
		# for an actor that never decided (the same rule, at the override
		# path) — and the rewrite below would launder the old decision
		# durably under the new id. The launch reads as a fresh identity
		# instead: consent unknown, ledger ignored, spool purged below;
		# the override persists with no consent key. Mode-B
		# receipts keyed to the old actor keep their established load rules
		# against the NEW anonymous_id (anti-wedge drop in Mode-B-only
		# configs; publishable-key dispatch under the historic actor
		# otherwise; verified receipts park). defold main shares the
		# restore-across-override shape — fleet follow-up, not a decline
		# basis (the Godot consent pins are stricter).
		stored_dict = {}
	if _valid_identity(config.get("anonymous_id")):
		anonymous_id = config["anonymous_id"]
	elif _valid_identity(stored_dict.get("anonymous_id")):
		anonymous_id = stored_dict["anonymous_id"]
	else:
		anonymous_id = _ids.uuid_v7()
	var stored_state := str(stored_dict.get("consent_analytics", ""))
	if stored_state == CONSENT_GRANTED or consent_denied_state(stored_state):
		consent_state = stored_state
		_consent_notice = ConsentNotice.fields(stored_dict)
	if stored_dict.get("consent_decided_at") is String:
		_consent_decided_at = stored_dict["consent_decided_at"]
	var stored_seq: Variant = stored_dict.get("consent_decided_seq")
	if (stored_seq is int or stored_seq is float) and int(stored_seq) > 0:
		_consent_decided_seq = int(stored_seq)
	if stored_dict.get("rekey_subjects") is Array:
		for subject: Variant in stored_dict["rekey_subjects"]:
			if _valid_identity(subject):
				_rekey_subjects.append(subject)
	_rekey_durable = _rekey_subjects.duplicate()
	var marker_flavor := _storage.load_consent_denial_marker(_scope)
	if marker_flavor != "" and not stored_dict.is_empty():
		# The denial marker IS the decision while its
		# record write is owed (the crash tombstone's launch rule at the
		# analytics plane). It overrides whatever the RESTORED record says —
		# the stale-grant resurrect is exactly the bug — including a durable
		# later grant under a stuck marker (conservative, the crash plane's
		# accepted stale-marker direction; the host re-prompts and the next
		# clean decision heals it). The superseded record's decided_at stamp
		# and re-key ledger belong to the OLD decision epoch: the imposed
		# denial reads as its own fresh epoch (an over-cleared ledger risks
		# only a duplicate same-value re-key, server-converged — the
		# established safe direction). When the record did NOT survive
		# (lost/malformed/override-mismatch: stored_dict zeroed), the marker
		# imposes NOTHING — storage loss degrades safe: a fresh actor who never decided
		# launches unknown (already fail-closed: drop + purge), and the
		# marker is consumed by the consolidation below.
		consent_state = marker_flavor
		_consent_notice = {}
		_consent_decided_at = ""
		_open_rekey_epoch()
	if marker_flavor != "" or stored_dict.get("anonymous_id") != anonymous_id:
		# Consolidation: persist the resolved state (the re-run
		# shape — the chain removes the marker only once the record durably
		# holds it; a failed chain stays owed and retries at every dispatch
		# point).
		_persist_identity()
	# The outbox loads BEFORE the spool on purpose: the
	# receipt-evidence belt below may still flip a granted restore to
	# denied, and the spool gate must read the FINAL consent state.
	_boot_outbox()
	_boot_denial_receipt_guard()
	_had_prior_grant = consent_state == CONSENT_GRANTED
	# Seed the decision sequence above any retained receipt (and any pre-override
	# record) AFTER the denial-receipt guard so future decisions for a replacement
	# actor always mint strictly above retained historic receipts.
	_consent_decided_seq = maxi(_consent_decided_seq, prior_seq)
	_consent_last_decided_s = Clock.max_decided_seconds(
		_consent_last_decided_s, prior_decided_at, _outbox
	)
	for receipt: Dictionary in _outbox:
		_consent_decided_seq = maxi(_consent_decided_seq, _receipt_decided_seq(receipt))
	_boot_spool()
	try_send_consent_outbox()
	_boot_planes()


## Construct the remote-config and crash planes (each only when its base URL
## is configured). Runs at the end of _boot on the core's single execution
## thread — the crash construction is the launch-rule resolution point
## (opt-out/tombstone/Web assert), the sentinel handling point,
## and the auto capture_previous run.
func _boot_planes() -> void:
	if config.source == "client":
		promotion_counters = Promotions.Counters.new(config, _storage)
	if config.promotions_enabled and config.source == "client" and config.promotions_store != "":
		promotions = Promotions.new(
			self,
			config,
			_storage,
			_clock,
			(
				_promotion_transport
				if _promotion_transport is Transport
				else Promotions.make_transport()
			),
			promotion_counters
		)
	if config["remote_config_enabled"]:
		var rc_transport: Transport = (
			_rc_transport_dep if _rc_transport_dep is Transport else Transport.new()
		)
		var rc_deps := {
			"storage": _storage,
			"clock": _clock,
			"transport": rc_transport,
			"identity": Callable(self, "get").bind("anonymous_id"),
			"consent_granted": _has_grant,
			"host_invoke": _invoke_host,
			"diagnose": _diagnose,
		}
		_remote_config = RemoteConfig.new(config, rc_deps)
	if config["crash_url"] != null:
		var crash_transport: Transport = (
			_crash_transport_dep if _crash_transport_dep is Transport else Transport.new()
		)
		var crash_deps := {
			"storage": _storage,
			"clock": _clock,
			"ids": _ids,
			"rng": _rng,
			"transport": crash_transport,
			"scope": _scope,
			"diagnose": _diagnose_at_boot,
			"identity": _granted_anonymous_id,
		}
		crash_deps.merge(_crash_overrides)
		_crash = CrashClient.new(config, crash_deps)
		_crash._diagnose_hook = _diagnose


## What the parts of this client ask it. Methods, because a function written in place
## would hold the client that holds the part, and neither would ever be let go.
func _has_grant() -> bool:
	return consent_state == CONSENT_GRANTED


func _granted_anonymous_id() -> String:
	return anonymous_id if _has_grant() else ""


## ONLY an init that starts from a persisted GRANT loads the
## offline spool; every other init (unknown / denied / unreadable identity /
## spool disabled) purges it UNCONDITIONALLY — gating the purge on a
## successful read would let a failed/corrupt read masquerade as
## nothing-to-purge. Without an affirmative persisted grant NOW the
## envelopes are dropped rather than held: the consent-first contract is
## that a grant opens the pipeline for FUTURE events only.
func _boot_spool() -> void:
	if consent_state != CONSENT_GRANTED or not config["spool_enabled"]:
		if not _storage.clear_spool(_scope):
			# The purge itself failed. Fail closed — the record is
			# never loaded or re-sent while the purge is owed, and every later
			# dispatch point retries it until it lands.
			stats["spool_persist_failed"] += 1
			_spool_purge_pending = true
		return
	var loaded := _storage.load_spool(_scope)
	var loaded_epoch: int = int(loaded.get("epoch", 0))
	var spooled: Array = loaded["events"]
	var loaded_delivery: Variant = loaded.get("delivery", {})
	_analytics_retry.delivery = loaded_delivery if loaded_delivery is Dictionary else {}
	# ⚠ MEASURED BEFORE THE IDENTITY FILTER RUNS. The hold is a property of the
	# DOCUMENT, not of what survives filtering: where every envelope belongs to a
	# previous anonymous id, the filter empties `spooled` and a gate reading it
	# afterwards decides the foreign document is not worth holding -- so the hold
	# never arms, the mismatched ids are never queued as tombstones, and the
	# epoch then blocks the rewrite that would otherwise have cleared them. The
	# file survives, and reports the same drops on every launch, forever.
	var foreign_document := loaded_epoch > _storage.SPOOL_WIRE_NAME_EPOCH and not spooled.is_empty()
	var retry_filter := _analytics_retry._filter_analytics_age(self, spooled)
	spooled = retry_filter["kept"]
	var expired: Array = retry_filter["expired"]
	var reanchored: bool = retry_filter.get("reanchored", false) == true
	_analytics_retry._report_analytics_expiry(self, expired, true)
	var stored_deadline: int = loaded["retry_after_until_ms"]
	var stored_set_at: int = loaded.get("retry_after_set_at_ms", -1)
	# ⚠ WHAT THE FILE SAYS, NOT WHAT WE DECIDED TO DO ABOUT IT. The deferral
	# below is deliberately NOT armed when the spool loaded empty, so this
	# value must not be left at -1 in that case: it would agree with
	# _spool_retry_after_ms while the header on disk still carried a future
	# deadline, an append would keep that header, and after a relaunch the
	# loader would defer the newly appended entries under it for up to the 24h
	# clamp. The on-disk value is tracked as itself; the append path compares
	# against it and rewrites the header when they differ.
	_spool_disk_deadline_ms = stored_deadline
	_spool_disk_deadline_set_at_ms = stored_set_at
	var mismatched := 0
	var mismatched_ids: Array = []
	for entry: Dictionary in expired:
		mismatched_ids.append(entry["event_id"])
	if _mode_b() and not spooled.is_empty():
		# Mode B tokens are minted bound to the CURRENT anonymous id: spooled
		# envelopes carrying a previous one would be rejected server-side on
		# every re-send. Drop them at load — deterministic, surfaced via
		# diagnostics — instead of replaying them into a guaranteed
		# rejection. Mode A has no token binding, so historic-identity
		# envelopes re-send unchanged there (the historic actor is the
		# correct one for those events).
		var kept: Array = []
		for entry: Dictionary in spooled:
			if entry.get("anonymous_id", "") == anonymous_id:
				kept.append(entry)
			else:
				mismatched += 1
				var did: Variant = entry.get("event_id")
				if did is String:
					mismatched_ids.append(did)
		if mismatched > 0:
			spooled = kept
			_diagnose_at_boot(
				{
					"scope": "spool",
					"status": "dropped",
					"code": "identity_changed",
					"count": mismatched,
				}
			)
	# Server-requested backpressure survives a relaunch: a
	# still-future stored deadline seeds the publish deferral so the startup
	# resend waits out the remaining window (the 24h clamp bounds wall-clock
	# skew); an expired deadline is dropped by the rewrite below. Seeded only
	# AFTER the identity filter, from envelopes that actually re-send: a
	# deadline stored for work the filter just dropped in full has nothing
	# left to pace — arming it would defer the next identity's fresh events
	# for up to the 24h clamp on a stale instruction (the same rationale as
	# the deferral clear when a denial empties the pipeline).
	var max_defer_ms := Transport.RETRY_AFTER_CLAMP_SECONDS * 1000
	if not spooled.is_empty() and stored_deadline > 0:
		var now_ms := _clock.unix_ms()
		var remaining_ms := stored_deadline - now_ms
		if (
			(stored_set_at <= 0 or now_ms >= stored_set_at)
			and remaining_ms > 0
			and remaining_ms <= max_defer_ms
		):
			_defer_publish_ms(remaining_ms)
			_spool_retry_after_ms = stored_deadline
			_spool_retry_after_set_at_ms = stored_set_at
	# A FUTURE-epoch record is left exactly as it is. Rewriting it restamps its
	# envelopes down to this writer's epoch, and a later upgrade would then apply
	# the newer rules to events that were written under them -- dropping or
	# renaming customer events that were never legacy. Refusing the append is not
	# enough: this rewrite fires on nonempty records regardless.
	# An EMPTY future-epoch document carries no provenance to protect -- the
	# common state after acknowledgements -- so holding it buys nothing and
	# costs this session its durable path. It is replaced under this writer's
	# epoch by the first ordinary write, like any other empty spool.
	if foreign_document:
		_spool_wire_epoch_held = true
		# ⚠ AN IDENTITY DROP ON A HELD DOCUMENT IS STILL OWED DURABLY. The
		# rewrite that used to persist it is refused here, so a Mode B rollback
		# would re-read the same mismatched envelopes and re-emit the same
		# diagnostic on every launch -- and where every entry mismatches, the
		# foreign record never clears at all. Tombstones carry no name and no
		# epoch, so they are safe on this document exactly as a settlement's are.
		if not mismatched_ids.is_empty():
			for mid: String in mismatched_ids:
				if not _spool_tombstones_owed.has(mid):
					_spool_tombstones_owed.append(mid)
		_diagnose_at_boot(
			{
				"scope": "spool",
				"status": "held",
				"code": "future_wire_name_epoch",
				"count": spooled.size(),
			}
		)
	if (
		loaded_epoch <= _storage.SPOOL_WIRE_NAME_EPOCH
		and (not spooled.is_empty() or mismatched > 0 or not expired.is_empty() or reanchored)
	):
		# One durable rewrite: persists the identity drop, reapplies the
		# CURRENT caps (a configuration that lowered the budgets trims an
		# over-budget old record at load, oldest first, counted in
		# spool_evicted), and re-stamps or drops the stored deadline. Should
		# this write fail, the raw list rules this process and the caps apply
		# on the next successful write.
		if _write_spool_record(spooled):
			spooled = _spool_record
		else:
			# ⚠ THE FAILED BOOT RECONCILE IS OWED. The mirror below excludes
			# the identity-mismatched envelopes while the DISK still carries
			# them, so a later append that took the fast path would record
			# admission decisions from an incomplete view and leave those
			# records live on disk and outside the caps. Marking the rewrite
			# pending routes the next spool mutation through the full path,
			# which is the only one that can reconcile the two.
			_spool_rewrite_pending = true
	if spooled.is_empty():
		return
	# Chunk to batch_size for resend-before-fresh: envelopes spooled by an
	# earlier launch re-send before the fresh queue drains (flush and the
	# pump retry cadence pop these chunks).
	_spool_record = spooled
	_spool_index = {}
	for entry: Dictionary in spooled:
		_spool_index[entry["event_id"]] = true
	var index := 0
	while index < spooled.size():
		var chunk: Array = spooled.slice(index, index + int(config["batch_size"]))
		_spool_batches.append(chunk)
		index += chunk.size()


## Outbox load is deliberately UNCONDITIONAL on the consent state — the
## exact opposite of the spool: a receipt documents an explicit decision,
## and delivering it is permitted precisely when the analytics pipeline is
## closed. An empty outbox costs an undecided install nothing: delivery
## returns before any token is minted, so it stays fully dark.
func _boot_outbox() -> void:
	var loaded := _storage.load_consent_outbox(_scope)
	_outbox = loaded["receipts"] as Array
	_flush_lifecycle.remember_receipts(self)
	# TWO different facts, and only one of them is about the restored state.
	# PRESERVING THE EVIDENCE is unconditional: if this trail could not be read,
	# its damaged file must not be replaced by the salvageable subset, whatever
	# the record happens to say. A denied or unknown restore still dispatches
	# salvageable receipts, and their acknowledgment (or the Mode-B mismatch
	# cleanup) would rewrite the mirror over an entry that may be an
	# undelivered denial.
	_consent_outbox_unreadable = _consent_outbox_unreadable or loaded["unreadable"]
	# WITHHOLDING A GRANT is what stays conditional on there being one.
	if loaded["unreadable"] and consent_state == CONSENT_GRANTED:
		# FAIL CLOSED on the granted restore: this trail is an accepted denial
		# witness, so a partial read cannot mean "nothing was ever refused".
		# Salvageable receipts stay loaded — still deliverable, belt still runs.
		# MEMORY ONLY: no record rewrite, no denial marker (_persist_identity
		# shadows), so the next launch re-evaluates against a healed trail.
		_consent_restored_notice = _consent_notice
		_consent_notice = {}
		_consent_restored_state = consent_state
		_consent_restored_decided_at = _consent_decided_at
		_consent_restored_decided_seq = _consent_decided_seq
		_consent_unreadable_imposed = true
		consent_state = CONSENT_DENIED
		_consent_decided_at = ""
		_diagnose(
			{"scope": "consent", "status": "fail_closed", "code": "consent_outbox_unreadable"}
		)
	if _outbox.is_empty():
		return
	if _mode_b() and config["publishable_key"] == "":
		# Mode-B-ONLY configuration: an anon-keyed receipt whose decision-time
		# anon snapshot no longer matches the current anon could never send on
		# any credential (the minted token binds the CURRENT anon) — the
		# v0.9.1 anti-wedge drop-at-load applies unchanged.
		# Fleet rule: the same rule covers the ACTOR
		# itself — an anon-KIND receipt whose actor_identifier is NOT the
		# current anon (only a damaged or edited record carries one: the
		# writer gives an anon receipt the current anon as both actor and
		# snapshot) has no credential that could ever lawfully carry it:
		# dispatched under the token it would be terminally rejected on the
		# actor/subject mismatch or land the decision under the wrong actor,
		# and retained it would
		# hold set_anonymous_id's rotation guard in events_pending for as long
		# as it sat anon-keyed in the outbox. Drop exactly those at load (the
		# dispatch-selection terminal handling remains as the belt).
		# With a publishable key configured, anon receipts dispatch under it
		# instead ("the historic actor is the correct subject"), and
		# user_verified receipts are NEVER dropped here — they park.
		var kept: Array = []
		var mismatched := 0
		for receipt: Dictionary in _outbox:
			if (
				receipt["kind"] == KIND_ANON
				and (
					receipt.get("anonymous_id", "") != anonymous_id
					or receipt.get("actor_identifier", "") != anonymous_id
				)
			):
				mismatched += 1
			else:
				kept.append(receipt)
		if mismatched > 0:
			_outbox = kept
			_persist_consent_outbox()
			_diagnose(
				{
					"scope": "consent",
					"status": "dropped",
					"code": "identity_changed",
					"count": mismatched,
				}
			)


## The receipt-evidence belt under the marker: when the denial's
## identity-record write AND its marker write both failed but the denial
## RECEIPT's outbox append landed, the pending receipt is the only durable
## evidence of the revocation. A restore that would open the pipeline
## (granted) is checked against it: any retained receipt documenting
## analytics=false whose decided_at is STRICTLY newer than the record's
## stamp proves the granted record stale — the launch resolves to that
## denial (newest such receipt's flavor) and consolidates, exactly like the
## marker restore. Deliberately device-lineage-scoped, not actor-matched:
## every sequence that legitimately re-granted stamped the record NEWER than
## the historic denial receipts riding the outbox (and Mode B rotation
## refuses while receipts are pending), so the only newer denial evidence is
## the failed-persist route itself; the known residual is a backward
## wall-clock jump between the denial and a later grant — which errs
## CONSERVATIVE (denied), the floor's direction. Second-precision stamps
## alone made a same-second deny-after-grant invisible HERE; the monotonic
## decision seq riding the receipts breaks exactly that tie, so the belt
## holds even when the marker write failed too. Receipts are evidence only —
## never re-enqueued, never mutated: the outbox delivery they ride is
## untouched.
func _boot_denial_receipt_guard() -> void:
	# Compared against the RESTORED record: an imposition already moved
	# consent_state off GRANTED, so comparing against it skips this guard and
	# loses the salvageable half of a damaged trail. A readable, strictly newer
	# receipt beats an unknown — including by being written down.
	var base_state := consent_state
	var base_stamp := _consent_decided_at
	var base_seq := _consent_decided_seq
	if _consent_unreadable_imposed:
		base_state = _consent_restored_state
		base_stamp = _consent_restored_decided_at
		base_seq = _consent_restored_decided_seq
	if base_state != CONSENT_GRANTED:
		return
	var flavor := ""
	var newest := ""
	var newest_seq := 0
	var newest_notice := {}
	for receipt: Dictionary in _outbox:
		if (receipt["categories"] as Dictionary).get("analytics") != false:
			continue
		var stamp := str(receipt["decided_at"])
		var seq := _receipt_decided_seq(receipt)
		if not _decision_newer(stamp, seq, base_stamp, base_seq):
			continue
		if flavor != "" and not _decision_newer(stamp, seq, newest, newest_seq):
			continue
		newest = stamp
		newest_seq = seq
		newest_notice = ConsentNotice.fields(receipt)
		flavor = (
			CONSENT_DENIED_FORCED_MINOR
			if str(receipt.get("reason", "")) == CONSENT_DENIED_FORCED_MINOR
			else CONSENT_DENIED
		)
	if flavor == "":
		return
	# Concrete evidence supersedes the imposition: identity writes persist THIS
	# denial from now on, which is what should be written down.
	_consent_unreadable_imposed = false
	# _consent_outbox_unreadable is deliberately NOT cleared: the belt learned
	# only that one readable receipt outranks the record, nothing about what it
	# could not read — an unreadable entry after this denial may be a grant.
	_consent_restored_state = ""
	_consent_restored_decided_at = ""
	_consent_restored_decided_seq = 0
	consent_state = flavor
	_consent_notice = newest_notice
	_consent_decided_at = ""
	# The imposed epoch's seq base absorbs the consumed evidence so every
	# later decision mints strictly above it.
	_consent_decided_seq = maxi(_consent_decided_seq, newest_seq)
	_open_rekey_epoch()
	_diagnose({"scope": "consent", "status": "fail_closed", "code": "denial_receipt_evidence"})
	_persist_identity()


## Strictly-newer decision order: the monotonic decision sequence rules when
## both records carry one; the second-precision stamp is the fallback only for
## legacy records written without a sequence.
static func _decision_newer(stamp: String, seq: int, than_stamp: String, than_seq: int) -> bool:
	if seq > 0 and than_seq > 0:
		if seq != than_seq:
			return seq > than_seq
		return stamp > than_stamp
	if stamp != than_stamp:
		return stamp > than_stamp
	return seq > than_seq


static func _receipt_decided_seq(receipt: Dictionary) -> int:
	var value: Variant = receipt.get("decided_seq")
	if (value is int or value is float) and int(value) > 0:
		return int(value)
	return 0


func _reset_stats() -> void:
	stats = {
		"enqueued": 0,
		"dropped": 0,
		"published": 0,
		"failed_batches": 0,
		"accepted": 0,
		"rejected": 0,
		"duplicates": 0,
		"observed": 0,
		"suppressed": 0,
		"consent_recorded": 0,
		"consent_failed": 0,
		"consent_persist_failed": 0,
		"consent_outbox_evicted": 0,
		"consent_outbox_persist_failed": 0,
		"consent_parked_discarded": 0,
		"consent_rekeyed": 0,
		"spooled": 0,
		"spool_resent": 0,
		"spool_evicted": 0,
		"spool_expired": 0,
		"spool_persist_failed": 0,
		"last_consent_error": "",
		"last_error": "",
		"last_event_issue": "",
	}


# ── identity ────────────────────────────────────────────────────────────────


## Persist the identity/state record under the fail-closed
## chain — the crash plane's marker-first shape at the analytics
## denial: (1) while the CURRENT state is a denial flavor, write the tiny
## denial marker BEFORE the record write (the durable floor while the
## record write is owed — a marker-write failure does not stop the chain:
## the record landing IS the denial made durable); (2) write the record;
## (3) only after the record durably holds the current state, remove any
## marker (consolidation — a successful write of ANY state supersedes the
## marker's denial: memory always incorporates or supersedes it, grants
## included, because a grant only applies through set_consent's gates).
## Returns the RECORD write's result (rotation's all-or-nothing revert and
## set_consent's consent_persist_failed precedence key off exactly that);
## any step failure arms the owed re-run retried at every dispatch point.
## A stuck marker over a durably-written record is diagnosed once and errs
## conservative at the next launch (the marker imposes its denial — the
## crash plane's accepted stale-marker direction).
func _persist_identity() -> bool:
	# An imposed fail-closed state is MEMORY ONLY, and this is the one place
	# consent reaches disk — shadowing here covers every caller. The MARKER is
	# why it cannot be skipped: unshadowed, the write below arms a durable
	# cross-launch denial witness manufactured from an unreadable file, so the
	# refusal outlives its session and survives the healing. Worse than the
	# defect fixed — that loses a denial, this destroys a grant.
	var state := consent_state
	var stamp := _consent_decided_at
	var seq := _consent_decided_seq
	if _consent_unreadable_imposed:
		state = _consent_restored_state
		stamp = _consent_restored_decided_at
		seq = _consent_restored_decided_seq
	if consent_denied_state(state):
		_storage.write_consent_denial_marker(_scope, state)
	var record := {"anonymous_id": anonymous_id}
	if state == CONSENT_GRANTED or consent_denied_state(state):
		record["consent_analytics"] = state
		record.merge(_consent_restored_notice if _consent_unreadable_imposed else _consent_notice)
		if stamp != "":
			record["consent_decided_at"] = stamp
		if seq > 0:
			record["consent_decided_seq"] = seq
	# A retry may persist the denial while its receipt is still unwritten.
	# Keep the seed owed until the outbox is durable, including partial recovery,
	# but never drop the seeds this epoch already holds durably.
	var seeds: Array = _rekey_durable if _outbox_dirty else _rekey_subjects
	if not seeds.is_empty():
		record["rekey_subjects"] = seeds.duplicate()
	if not _storage.save_identity(_scope, record):
		_identity_persist_owed = true
		return false
	_rekey_durable = seeds.duplicate()
	if _storage.remove_consent_denial_marker(_scope):
		_identity_persist_owed = not _rekey_subjects.is_empty() and _outbox_dirty
	else:
		if not _identity_persist_owed:
			_diagnose({"scope": "consent", "status": "owed", "code": "denial_marker_stuck"})
		_identity_persist_owed = true
	return true


## A new decision instance opens a fresh re-key epoch: no seed carries over,
## in memory or durable.
func _open_rekey_epoch() -> void:
	_rekey_subjects = []
	_rekey_durable = []


func _persist_rekey_ledger() -> void:
	# A retained receipt must reach disk before its subject seed. Keep the
	# deferred ledger write owed even when the decision record already saved.
	if _outbox_dirty:
		_identity_persist_owed = true
	else:
		_persist_identity()


## Re-run an owed identity-persist chain. Cheap no-op while
## nothing is owed; invoked at flush/persist/shutdown/drain_persist next to
## the other owed-write retries (init consolidation and set_consent re-run
## the chain themselves).
func _retry_identity_persist() -> bool:
	if not _identity_persist_owed:
		return true
	return _persist_identity() and not _identity_persist_owed


func identify(new_user_id: Variant) -> Dictionary:
	if not initialized:
		return _result("shutdown")
	if not _valid_identity(new_user_id):
		# Non-String arguments ride the same refusal as empty/oversized ones
		# (Variant params across the public surface).
		return _result("invalid_user_id")
	var subject: String = new_user_id as String
	var changed := subject != user_id
	if changed:
		_waiting.admit_for_player(self)
	if _mode_b() and changed and (_user_events_pending_for_other(subject) or _waiting.has_starts()):
		# Fleet rule: a Mode B identity CHANGE is
		# REFUSED while event work snapshotted to another verified user
		# remains undrained (queued, retained/in flight, or on the loaded
		# spool) — the event-plane twin of set_anonymous_id's rotation
		# guard, same code. Accepting the switch would drop the cached
		# token that vouches for that work, and the next flush would mint
		# for the NEW subject and ship the previous user's envelopes under
		# a bearer that cannot vouch for them (the ingest verifier
		# hard-rejects payload.user_id != sub). The host flushes
		# first — delivering the old subject's work under the credential
		# that vouches for it, or terminally settling it (settled work
		# leaves the pending set either way) — then re-identifies.
		# Subjectless work never blocks (the mint binds the CURRENT anon
		# regardless of the verified subject), and Mode A is untouched
		# wholesale. Supersedes the drop arm: nothing is dropped.
		return _result("events_pending")
	if _mode_b() and changed:
		# The cached JWT — and any mint still in flight — belongs to the
		# PREVIOUS identity. The verified receipt actor IS the token subject
		# (consent-floor.md: the platform rejects an actor/subject mismatch
		# with a TERMINAL 403, which would permanently drop a re-keyed or
		# unparked receipt), so no work for the new subject may ride the
		# stale bearer: drop it and fence off in-flight completions; the
		# next dispatch point mints for the current identity. The refusal
		# above guarantees the drop runs only when no OTHER subject's event
		# work is still undrained, so it can never strand a previous user's
		# envelopes under the next session's mint.
		_invalidate_cached_token()
	purchase_epoch += int(changed)
	user_id = subject
	if changed:
		_waiting.drop_starts(self)
	if _mode_b():
		if not _consent_unreadable_imposed:
			# NEVER re-key an imposed denial: _maybe_rekey_verified_actor reads
			# consent_state as a real decision, mints a denial receipt, persists
			# it and SENDS it — turning a memory-only safety state into durable
			# AND remotely recorded evidence of a refusal nobody made.
			_maybe_rekey_verified_actor()
		# A newly presentable verified identity is a dispatch-relevant event:
		# receipts parked for this subject unpark now, so attempt
		# delivery instead of waiting for the next cadence point.
		try_send_consent_outbox()
	return _result("")


func set_anonymous_id(new_anonymous_id: Variant) -> Dictionary:
	if not initialized:
		return _result("shutdown")
	if not _valid_identity(new_anonymous_id, true):
		return _result("invalid_anonymous_id")
	var rotated_to: String = new_anonymous_id as String
	if rotated_to != anonymous_id:
		_waiting.admit_for_player(self)
	# Mode B tokens are minted bound to the CURRENT anonymous id. Rotating
	# while any work bound to the OLD anon is pending (queued/in-flight
	# events, an async mint, retained receipts, loaded spool envelopes) would
	# pair the new anon with old-anon data and be rejected — the host flushes
	# first and retries.
	var rotating := _mode_b() and rotated_to != anonymous_id
	if rotating and _consent_unreadable_imposed:
		# The unread trail may hold a denial for the CURRENT anon. Rotating
		# carries the grant onto a new one, and next launch _boot_outbox deletes
		# the old-id receipts as mismatches BEFORE the evidence belt runs, so a
		# newer denial is discarded and the stale grant reopens. The pending-work
		# guard misses this: a failed read leaves the mirror empty.
		return _result("consent_evidence_unreadable")
	if (
		rotating
		and (
			not _queue.is_empty()
			or _in_flight_batch != null
			or _token_request_in_flight
			or consent_outbox_pending()
			or _spool_pending()
			or _waiting.has_starts()
		)
	):
		return _result("events_pending")
	var previous := anonymous_id
	anonymous_id = rotated_to
	if not _persist_identity():
		# The storage shadows' own only-after-durable-write
		# rule, applied to the client's shadow: a rotation whose identity
		# write FAILED must not report success while the OLD id still rules
		# the disk record. In Mode B every event tracked or spooled under
		# the new id would be dropped by the next launch's spool identity
		# filter (which boots from the persisted id) — reported-success
		# rotation causing offline event loss. The switch is all-or-nothing:
		# revert, surface the failure, keep the still-valid old-anon token
		# (nothing rotated, so it still vouches); the host retries. Both
		# defold branches share the ignored-persist shape — a fleet
		# follow-up, not a decline basis (the Godot durability pin is
		# stricter).
		anonymous_id = previous
		stats["last_error"] = "identity_persist_failed"
		return _result("identity_persist_failed")
	if rotating:
		# A cached JWT was minted with bind_anon = the OLD anon; drop it so
		# the next publish mints one bound to the new anon.
		_invalidate_cached_token()
	if rotated_to != previous:
		_had_prior_grant = false
		purchase_epoch += 1
		_waiting.drop_starts(self)
		# The crash plane's armed sentinel snapshots the crash ACTOR; a
		# rotation moves the current launch under a new actor and the
		# snapshot follows it durably, exactly like the session-id stamp
		# (the abnormal report must attribute to the actor
		# the crash happens to, not the arm-time one).
		_notify_crash_identity_changed()
	return _result("")


## Fleet rule: true while undrained event work —
## queued, in the retained/in-flight batch, or on the loaded spool —
## carries a USER identity snapshot other than `new_user_id`. Events
## snapshot the identity in force at track() time (and spooled envelopes
## re-send verbatim), so this is exactly the work a credential minted
## after identifying as `new_user_id` could not vouch for. Anon-snapshotted
## work (no user_id) never counts — the mint binds the CURRENT anon
## regardless of the verified subject. Settled work (delivered or
## terminally rejected) never counts either: it leaves the queue and the
## batch immediately in memory, and the mirror scan skips ids marked in
## _spool_settled — an owed ack-removal rewrite after a failed storage
## write can never re-send, so owed cleanup must not masquerade as
## pending work (defold main carries the same skip).
func _user_events_pending_for_other(new_user_id: String) -> bool:
	for event: Dictionary in _queue:
		if not _subject_matches(event, new_user_id):
			return true
	if _in_flight_batch != null:
		for entry: Dictionary in (_in_flight_batch as Dictionary)["events"]:
			if not _subject_matches(entry, new_user_id):
				return true
	for entry: Dictionary in _spool_record:
		if _spool_settled.has(entry["event_id"]):
			continue
		if not _subject_matches(entry, new_user_id):
			return true
	return false


## True when the envelope/event can still ride the new subject's bearer:
## it carries that subject, or no subject at all.
static func _subject_matches(entry: Dictionary, new_user_id: String) -> bool:
	var uid := str(entry.get("user_id", ""))
	return uid == "" or uid == new_user_id


## Drop the cached Mode B token and fence off any mint still in flight: a
## completion carrying an older epoch is discarded — the token it brings was
## requested for a previous identity binding.
func _invalidate_cached_token() -> void:
	_token = ""
	_token_expires_at_ms = -1
	_token_fresh = false
	_token_request_in_flight = false
	_token_epoch += 1


func get_anonymous_id() -> String:
	return anonymous_id


func get_consent_state() -> String:
	return consent_state if initialized else CONSENT_UNKNOWN


## Fence this replaced client's deferred work (called from the facade's
## MAIN thread after a missed drain — see the latch's doc comment). The
## latch extends to the storage choke point: a worker
## blocked INSIDE some other job resumes MID-slice past the drain/pump
## boundary checks and would land further same-scope writes after the
## replacement booted; revoking this client's storage instance refuses
## every later mutating call at entry (per-client instances make that a
## scope-generation bump). The one write already inside the OS call
## completes and stands — the mid-slice tolerance; ownership is
## never seized, the successor fences its scope instead.
func mark_superseded() -> void:
	_supersede_mutex.lock()
	_superseded = true
	_supersede_mutex.unlock()
	_storage.revoke_writes()


func _is_superseded() -> bool:
	_supersede_mutex.lock()
	var superseded := _superseded
	_supersede_mutex.unlock()
	return superseded


func _mode_b() -> bool:
	return config.get("token_provider") != null


# ── consent state machine ───────────────────────────────────────────────────


## Applied decisions succeed; unfinished durability is a warning. A forced
## denial cannot be reversed here, and ordinary denial never replaces its receipt.
func set_consent(decision: Variant, notice: Variant = null) -> Dictionary:
	if not initialized:
		return _result("shutdown")
	var next_state := ""
	if decision is bool:
		next_state = CONSENT_GRANTED if decision else CONSENT_DENIED
	elif decision is String and decision == CONSENT_DENIED_FORCED_MINOR:
		next_state = CONSENT_DENIED_FORCED_MINOR
	else:
		return _result("invalid_consent")
	var granted := next_state == CONSENT_GRANTED
	var actor := _current_receipt_actor()
	var actor_valid := _valid_identity(actor["actor_identifier"])
	var refusal := _consent_refusal(granted, actor_valid)
	if refusal != "":
		return _result(refusal)
	if consent_state == CONSENT_DENIED_FORCED_MINOR and next_state == CONSENT_DENIED:
		# Retry the original decision, with the receipt durable before its seed.
		_retry_spool_purge()
		_retry_consent_outbox_persist()
		_retry_identity_persist()
		return _applied_consent_result(
			not _spool_purge_pending, not _identity_persist_owed, not _outbox_dirty, actor_valid
		)
	var copied_notice: Variant = ConsentNotice.parse(notice)
	if granted and copied_notice == null:
		return _result("consent_notice_invalid")
	if granted and consent_denied_state(consent_state) and config["source"] == "client":
		_session_lifecycle.owed_start = true
	if granted:
		# A start that waits belongs to the earlier answer: it goes now or never.
		_waiting.flush_starts(self)
		_waiting.drop_starts(self)
	consent_state = next_state
	_notify_crash_identity_changed()
	_consent_notice = copied_notice if copied_notice != null else {}
	# A new decision ends any unread-storage imposition and opens a re-key epoch.
	# Persist the epoch without its subject seed until the receipt stands durably:
	# a ledger ahead of the receipt would suppress regeneration after a crash.
	_consent_unreadable_imposed = false
	_consent_outbox_unreadable = false
	_consent_restored_state = ""
	_consent_restored_decided_at = ""
	_consent_restored_decided_seq = 0
	_consent_last_decided_s = _clock.next_decision_seconds(_consent_last_decided_s)
	_consent_decided_at = _clock.iso_utc(_consent_last_decided_s * 1000)
	_consent_decided_seq += 1
	_open_rekey_epoch()
	var purged := true
	if not granted:
		_had_prior_grant = false
		if _remote_config != null:
			_remote_config.retire_queued_identities()
		purged = _apply_denial_cleanup()
	var persisted := _persist_identity()
	if not persisted:
		stats["consent_persist_failed"] += 1
		stats["last_consent_error"] = "consent_persist_failed"
	var identity_safe := not _identity_persist_owed
	var receipt_safe := true
	if actor_valid:
		var receipt := _build_receipt(actor, _consent_decided_at)
		receipt_safe = _enqueue_receipt(receipt)
		if (
			actor["kind"] == KIND_USER_VERIFIED
			and receipt["idempotency_key"] not in _last_save_evicted
		):
			# In-process dedupe may lead durability; the durable seed must follow it.
			# Never seed an appendee the storage cap evicted on arrival.
			_rekey_subjects.append(actor["actor_identifier"])
			_persist_rekey_ledger()
			# A seed deferred behind an unwritten receipt is reported by the
			# outbox warning; a seed write that actually fails is identity debt.
			if not _outbox_dirty:
				identity_safe = not _identity_persist_owed
	if granted:
		TutorialCore.on_consent_granted(self)
		if _gameplay_hooks != null:
			_gameplay_hooks.on_consent_granted()
	return _applied_consent_result(
		purged, identity_safe, receipt_safe, actor_valid, copied_notice != null
	)


## Gates run before applying a grant, in this order. An ordinary denial
## remains available even when the current actor cannot produce a receipt.
func _consent_refusal(granted: bool, actor_valid: bool) -> String:
	if not granted:
		return ""
	if consent_state == CONSENT_DENIED_FORCED_MINOR:
		return "consent_forced_minor"
	if not actor_valid:
		return "consent_actor_invalid"
	if _spool_purge_pending and not _retry_spool_purge():
		return "spool_purge_failed"
	if _grant_append_refused(_category_snapshot_for(true)):
		stats["last_consent_error"] = "consent_outbox_full"
		return "consent_outbox_full"
	return ""


func _applied_consent_result(
	purged: bool, persisted: bool, receipt_safe: bool, actor_valid: bool, notice_valid: bool = true
) -> Dictionary:
	var warning := ""
	if not purged:
		warning = "spool_purge_failed"
	elif not persisted:
		warning = "consent_persist_failed"
	elif not receipt_safe:
		warning = "consent_outbox_persist_failed"
	elif not actor_valid:
		warning = "consent_actor_invalid"
	elif not notice_valid:
		warning = "consent_notice_invalid"
	var result := _result("")
	if warning != "":
		result["warning"] = warning
	return result


## Denial clears the in-memory queue, the non-in-flight batch,
## loaded spool chunks, and the durable spool (unconditionally, even with
## spooling disabled), and drops any stale Retry-After/backoff deferral.
## Godot v1 exposes no runtime sampling surface (no observe_* API), so the
## defold sampled-signals drop has nothing to clear by construction.
func _apply_denial_cleanup() -> bool:
	_previous_screen_name = ""
	_consent_denial_epoch += 1
	_waiting.drop_starts(self)
	TutorialCore.on_denied(_tutorials)
	if _gameplay_hooks != null:
		_gameplay_hooks.on_consent_denied()
	_forget_session_identity()
	_session_lifecycle.denied()
	# A pause snapshots the live queue. The spool count below already
	# includes those IDs, including copies waiting for a credential.
	var cleared := 0
	for event: Dictionary in _queue:
		if not _spool_index.has(event.event_id):
			cleared += 1
	_queue = []
	if (
		_in_flight_batch != null
		and _publish_in_flight
		and _transport.cancel_queued(_publish_request)
	):
		# The batch was HANDED to the transport but the
		# driver never started it — it sat queued behind an in-flight
		# consent receipt (the grant-dispatch gate releases on dispatch; the FIFO
		# holds the batch while the receipt's response is pending), so not
		# one byte of it left the device. The on-the-wire boundary — a batch
		# settles on its own merits — covers only requests
		# the driver actually STARTED; spared, this batch would SEND after
		# the receipt completes: analytics egress after denial. Recall it
		# and clear it below like any other undispatched work.
		_publish_in_flight = false
		_publish_request = null
	cleared += _analytics_retry.count_denied_batch(self)
	# Chunk batches alias _spool_record entries, so the record size alone
	# counts the cleared spool exactly once.
	cleared += _spool_record.size()
	_spool_record = []
	_spool_index = {}
	_spool_batches = []
	_spool_settled = {}
	_spool_rewrite_pending = false
	_clear_spool_deadlines()
	if cleared > 0:
		stats["dropped"] += cleared
	var purged := true
	if _storage.clear_spool(_scope):
		_spool_purge_pending = false
		# The foreign record is GONE, replaced under this writer's epoch. The
		# latch guarded that file; keeping it set would refuse every rewrite
		# for the rest of the session over a record that no longer exists.
		_spool_wire_epoch_held = false
	else:
		if not _spool_purge_pending:
			stats["spool_persist_failed"] += 1
		_spool_purge_pending = true
		purged = false
	# Any Retry-After/backoff deferral was set for the now-discarded batch;
	# a later granted batch must not inherit it.
	_publish_retry_after_ms = -1
	_publish_backoff_attempt = 0
	_analytics_retry._prune_analytics_delivery(self)
	return purged


# ── consent-receipt outbox ──────────────────────────────────────────────────


## True while any consent-receipt state is unsettled: a retained receipt
## (parked ones included — they are retained records) or an owed durable
## rewrite.
func consent_outbox_pending() -> bool:
	return Storage.outbox_has_unsettled(_outbox) or _outbox_dirty


## True while the durable outbox retains an analytics-GRANT
## receipt that has NOT yet been handed to the transport. The condition is
## DISPATCH, never acknowledgment; the in-flight head releases only itself;
## parked receipts do not gate (they are not dispatchable).
func grant_receipt_pending_dispatch() -> bool:
	for receipt: Dictionary in _outbox:
		if _receipt_parked(receipt):
			continue
		if (receipt["categories"] as Dictionary).get("analytics") != true:
			continue
		if receipt["idempotency_key"] == _consent_in_flight_key:
			continue
		return true
	return false


## A user_verified-keyed receipt parks while the current session
## cannot present that identity; it unparks when a Mode B session whose
## subject matches authenticates, or the host discards it explicitly.
func _receipt_parked(receipt: Dictionary) -> bool:
	if Storage.grant_retry_parked(receipt, anonymous_id, config["publishable_key"] != ""):
		return true
	if receipt["kind"] != KIND_USER_VERIFIED:
		return false
	return not (_mode_b() and user_id == receipt["actor_identifier"])


## Explicit host recovery for unpresentable verified-keyed receipts: never
## automatic, count returned, surfaced via diagnostics. A
## non-String identifier matches nothing (the _valid_identity gate).
func discard_parked_consent_receipts(actor_identifier: Variant) -> int:
	if not initialized or not _valid_identity(actor_identifier):
		return 0
	var kept: Array = []
	var discarded := 0
	for receipt: Dictionary in _outbox:
		if (
			receipt["kind"] == KIND_USER_VERIFIED
			and receipt["actor_identifier"] == actor_identifier
			and _receipt_parked(receipt)
		):
			discarded += 1
		else:
			kept.append(receipt)
	if discarded > 0:
		_outbox = kept
		_persist_consent_outbox()
		stats["consent_parked_discarded"] += discarded
		_diagnose(
			{
				"scope": "consent",
				"status": "dropped",
				"code": "parked_receipt_discarded",
				"count": discarded,
			}
		)
	return discarded


## Actor selection: the receipt keys to the event plane's canonical
## actor. Mode B verified session (token_provider + identify) -> the
## verified user_id, kind user_verified. Everything else -> the SDK-managed
## anonymous_id, kind anon. A Mode-A self-asserted user_id is NEVER the
## receipt actor (a deliberate narrowing of the Defold SDK's
## user-first snapshot).
func _current_receipt_actor() -> Dictionary:
	if _mode_b() and user_id != "":
		return {"actor_identifier": user_id, "kind": KIND_USER_VERIFIED}
	return {"actor_identifier": anonymous_id, "kind": KIND_ANON}


## The receipt snapshots the actor's COMPLETE known category
## state (the server stores a whole-record snapshot). Default LI posture:
## {analytics} EXACTLY — no diagnostics key ever. Diagnostics posture: the
## crash plane's persisted opt-out state joins at receipt build.
func _category_snapshot() -> Dictionary:
	return _category_snapshot_for(consent_state == CONSENT_GRANTED)


## The snapshot for a GIVEN analytics value — the grant-append refusal gate
## needs the map a grant decision WOULD carry BEFORE the state flips.
func _category_snapshot_for(analytics: bool) -> Dictionary:
	var categories := {"analytics": analytics}
	if config["crash_consent_posture"] == "diagnostics_category":
		categories["diagnostics"] = _crash_diagnostics_state()
	return categories


## A GRANT receipt is never traded for a retained denial-carrying receipt.
## With the outbox at cap and every retained receipt denial-carrying,
## admitting a pure-grant receipt could only drop the grant (the
## denial-preferring eviction would evict the appendee itself) or displace
## a denial (forbidden) — so the append REFUSES up front instead: for
## set_consent(true) with the distinct consent_outbox_full code and NO
## state flip (fail-closed — no grant without its receipt retained); for
## the identify re-key by leaving the re-key owed (no ledger entry) so a
## later identify retries. Space frees when a denial delivers or the host
## discards parked receipts. When an OLDER pure grant is retained, the
## append proceeds — the cap trades grant for grant, no denial is touched.
func _grant_append_refused(categories: Dictionary) -> bool:
	if _outbox.size() < OUTBOX_CAP:
		return false
	if not Storage.receipt_is_pure_grant({"categories": categories}):
		return false
	for receipt: Dictionary in _outbox:
		if Storage.receipt_is_pure_grant(receipt):
			return false
	return true


## The diagnostics category value at receipt build: the crash
## plane's launch-effective state. With the plane configured this is its
## LIVE enablement — the launch rule (opt-out, tombstone, settings_read_
## failed, and the Web host-assert) plus any in-memory decision
## already applied, so the receipt can never fail-open a category the
## plane keeps closed (e.g. a Web launch without the host assertion, or a
## stored enable launched unasserted). Without a configured plane, a
## platform-aware fail-closed storage read: marker present -> false;
## readable record -> its crash_enabled bool; unreadable/malformed ->
## false; cleanly ABSENT -> default ON — except on Web, where absence
## never means ON and a stored enable does not substitute for the
## per-launch host assertion.
func _crash_diagnostics_state() -> bool:
	if _crash != null:
		return _crash.enabled
	if _web_runtime() and config["web_crash_host_assert_enabled"] != true:
		return false
	if _storage.crash_optout_marker_present(_scope):
		return false
	if not _storage.record_file_exists(_scope, Storage.RECORD_CRASH_SETTINGS):
		return true
	var record: Variant = _storage.read_record(_scope, Storage.RECORD_CRASH_SETTINGS)
	if record is Dictionary and (record as Dictionary).get("crash_enabled") is bool:
		return (record as Dictionary)["crash_enabled"]
	return false


## Whether this launch runs on the Web export (the crash plane's platform
## rule family); the crash_web_runtime dep overrides for tests, matching
## the crash client's own seam.
func _web_runtime() -> bool:
	return bool(_crash_overrides.get("crash_web_runtime", OS.get_name() == "Web"))


func _build_receipt(actor: Dictionary, decided_at: String) -> Dictionary:
	var receipt := {
		"workspace_id": config["workspace_id"],
		"app_id": config["app_id"],
		"environment_id": config["environment_id"],
		"actor_identifier": actor["actor_identifier"],
		"kind": actor["kind"],
		"categories": _category_snapshot(),
		"decided_at": decided_at,
		"idempotency_key": _ids.uuid_v7(),
		# Retention-only metadata, never sent on the wire: the decision-time
		# anon snapshot (Mode-B-only identity check at load), the actor kind
		# at decision time, the park state, and the decision-instance seq
		# (the boot belt's same-second tie-break; a re-keyed receipt rides
		# ITS decision's seq, never a fresh mint).
		"anonymous_id": anonymous_id,
		"actor_kind_at_decision": actor["kind"],
		"parked": false,
		"decided_seq": _consent_decided_seq,
	}
	if consent_state == CONSENT_DENIED_FORCED_MINOR:
		# The receipt preserves the provenance of the forced denial.
		receipt["reason"] = CONSENT_DENIED_FORCED_MINOR
	receipt.merge(_consent_notice)
	return receipt


## Snapshot the decision into a receipt and enqueue it for durable, ordered
## delivery (set_consent only — receipts exist for explicit decisions,
## never for the undecided state). Returns true when the receipt needs no
## further durability guarantee.
func _send_consent_decision() -> bool:
	var receipt := _build_receipt(_current_receipt_actor(), _consent_decided_at)
	return _enqueue_receipt(receipt)


func _enqueue_receipt(receipt: Dictionary) -> bool:
	# Append via a fresh array: the mirror may alias the storage shadow's
	# list (persist adopts the saved list), and an in-place append would
	# mutate that shadow ahead of — and regardless of — the durable write.
	var appended := Storage.supersede_deferred_grants(_outbox)
	appended.append(receipt)
	_outbox = appended
	_persist_consent_outbox()
	var attempted := try_send_consent_outbox()
	if not attempted and _consent_in_flight_key == "":
		# Never dispatched: no usable token yet or an open backoff window.
		# The receipt stays durably retained and retries at the next dispatch
		# point without another set_consent call.
		stats["consent_failed"] += 1
		# An analytics validation latch does not explain an undispatched receipt.
		stats["last_consent_error"] = "token_unavailable"
	# Report on the CURRENT durability state, not the first write attempt: a
	# failure is surfaced only when the record is still owed AND this receipt
	# is still awaiting delivery.
	if not _outbox_dirty:
		return true
	for retained: Dictionary in _outbox:
		if retained["idempotency_key"] == receipt["idempotency_key"]:
			return false
	return true


## Rewrite the durable outbox from the mirror. On failure the mirror keeps
## ruling this process, the write is marked owed (retried at every consent
## dispatch point), and NOTHING is evicted. On success the
## mirror adopts what storage kept (cap eviction is denial-preferring)
## and evictions are surfaced via diagnostics.
func _persist_consent_outbox() -> bool:
	if _consent_outbox_unreadable:
		# HOLD. The mirror is the SALVAGEABLE SUBSET of a damaged trail, so
		# writing it back leaves a CLEAN file and the next launch restores the
		# grant — the evidence erased by an ordinary dispatch ack rather than by
		# anything resembling a decision. Owed; it lands once an explicit
		# decision supersedes what could not be read.
		stats["consent_outbox_persist_failed"] += 1
		_outbox_dirty = true
		return false
	var saved: Variant = _storage.save_consent_outbox(_scope, _outbox)
	if saved == null:
		stats["consent_outbox_persist_failed"] += 1
		_outbox_dirty = true
		return false
	_last_save_evicted = []
	if _outbox.size() > (saved as Array).size():
		var evicted: int = _outbox.size() - (saved as Array).size()
		stats["consent_outbox_evicted"] += evicted
		# Record WHICH receipts the denial-preferring cap dropped: the
		# ledger writes right after an enqueue consult this to tell an
		# evicted receipt apart from a delivered one.
		var kept_keys := {}
		for kept: Dictionary in saved as Array:
			kept_keys[kept["idempotency_key"]] = true
		for candidate: Dictionary in _outbox:
			if not kept_keys.has(candidate["idempotency_key"]):
				_last_save_evicted.append(candidate["idempotency_key"])
		_diagnose(
			{"scope": "consent", "status": "dropped", "code": "outbox_overflow", "count": evicted}
		)
	_outbox = saved
	_flush_lifecycle.remember_receipts(self)
	_outbox_dirty = false
	return true


func _retry_consent_outbox_persist() -> bool:
	if not _outbox_dirty:
		return true
	return _persist_consent_outbox()


## Drop one delivered (or terminally rejected) receipt and prune the durable
## record. A failed prune never blocks the trail: the mirror already
## dropped the entry and the rewrite retries at later dispatch points; if
## the app dies first, the next launch re-sends and the server de-duplicates
## on idempotency_key.
func _remove_consent_receipt(idempotency_key: String) -> void:
	var kept: Array = []
	for receipt: Dictionary in _outbox:
		if receipt["idempotency_key"] != idempotency_key:
			kept.append(receipt)
	_outbox = kept
	_persist_consent_outbox()


## When a Mode B verified identity becomes available and an
## explicit decision exists, enqueue a re-keyed receipt of the CURRENT
## decision under the verified actor — fresh idempotency key, decided_at
## stamped at re-key time; denials re-key too (the privacy-protective
## direction); the undecided state re-keys nothing. One re-key per
## (verified subject, decision INSTANCE): the ledger is scoped to the
## current decision's epoch — a new decision opens one — so relaunches
## never duplicate, while a genuinely new explicit decision of the same
## value still re-keys. The Mode B JWT in hand satisfies grant-vs-denial
## write gating at exactly this moment.
func _maybe_rekey_verified_actor() -> void:
	if consent_state != CONSENT_GRANTED and not consent_denied_state(consent_state):
		return
	if user_id in _rekey_subjects:
		return
	if consent_state == CONSENT_GRANTED and _grant_append_refused(_category_snapshot()):
		# Never enqueue a grant the cap would trade for a denial. The
		# re-key stays OWED — no receipt, no ledger entry, no count — and a
		# later identify retries once a denial delivers. (Denial re-keys
		# are never refused: over cap they evict the oldest denial, FIFO.)
		return
	var rekey_s := _clock.next_decision_seconds(_consent_last_decided_s)
	var rekey_at := _clock.iso_utc(rekey_s * 1000)
	var receipt := _build_receipt(
		{"actor_identifier": user_id, "kind": KIND_USER_VERIFIED}, rekey_at
	)
	_rekey_subjects.append(user_id)
	stats["consent_rekeyed"] += 1
	_enqueue_receipt(receipt)
	if receipt["idempotency_key"] in _last_save_evicted:
		# Belt-and-braces: the grant-append refusal gate
		# above normally forecloses accept-then-evict for the appendee, but
		# if the storage eviction policy ever catches this receipt anyway,
		# the ledger must not say "done" over a receipt that no longer
		# exists — roll the subject back so a later identify re-keys, and
		# leave the durable ledger untouched.
		_rekey_subjects.erase(user_id)
		stats["consent_rekeyed"] -= 1
		return
	_consent_last_decided_s = rekey_s
	if _consent_decided_at != "":
		_consent_decided_at = rekey_at
	_persist_rekey_ledger()


# ── consent-receipt delivery ────────────────────────────────────────────────


func _defer_consent(seconds: int) -> void:
	if seconds <= 0:
		return
	var deadline := _clock.ticks_ms() + mini(seconds, Transport.RETRY_AFTER_CLAMP_SECONDS) * 1000
	if _consent_retry_after_ms < 0 or deadline > _consent_retry_after_ms:
		_consent_retry_after_ms = deadline


func _defer_consent_backoff() -> void:
	_consent_backoff_attempt += 1
	var seconds := Transport.backoff_delay_seconds(_consent_backoff_attempt, _rng)
	if seconds >= 0.0:
		var deadline := _clock.ticks_ms() + int(seconds * 1000.0)
		if _consent_retry_after_ms < 0 or deadline > _consent_retry_after_ms:
			_consent_retry_after_ms = deadline


func _consent_send_deferred() -> bool:
	return _consent_retry_after_ms >= 0 and _clock.ticks_ms() < _consent_retry_after_ms


## Deliver serially, decision-order FIFO per actor, one in
## flight. Parked receipts are skipped (never head-blocking); deliverable
## receipts behind them deliver. Returns true when nothing is dispatchable
## or a dispatch started; false while delivery is blocked (in flight, an
## open deferral window, or no usable credential).
func try_send_consent_outbox() -> bool:
	if not initialized:
		return false
	_retry_consent_outbox_persist()
	var index := _next_dispatchable_receipt_index()
	if index < 0:
		return true
	if _consent_in_flight_key != "" or _consent_send_deferred():
		return false
	var receipt: Dictionary = _outbox[index]
	var chosen := _consent_credential_for(receipt)
	if chosen["credential"] == "":
		return false
	var wire := _receipt_wire_payload(receipt)
	_consent_in_flight_key = receipt["idempotency_key"]
	_transport.request(
		Transport.build_consent_request(config, chosen["credential"], wire),
		_on_consent_result.bind(receipt, chosen["publishable"] == true)
	)
	return true


func _next_dispatchable_receipt_index() -> int:
	var ok_grant := (
		consent_state == CONSENT_GRANTED
		and not _consent_unreadable_imposed
		and not _consent_outbox_unreadable
	)
	var now_ms := _clock.unix_ms()
	for i in range(_outbox.size()):
		var parked := _receipt_parked(_outbox[i])
		_outbox[i]["parked"] = parked
		if (
			not parked
			and not Storage.grant_retry_skipped(_outbox[i], _consent_held_grants, ok_grant, now_ms)
		):
			return i
	return -1


## Dispatch credential per receipt kind (canonical-actor keying, verified-receipt
## parking and the most-vouching credential rule): user_verified receipts go ONLY under the Mode B
## JWT (never a publishable-key fallback); anon receipts go under the
## publishable key where one is configured, else (Mode-B-only) under the
## session JWT. Returns {credential, publishable} — credential "" while
## not dispatchable; `publishable` records WHICH credential the dispatch
## rides so the result handler classifies a 401 by the credential actually
## used.
func _consent_credential_for(receipt: Dictionary) -> Dictionary:
	if receipt["kind"] == KIND_ANON and config["publishable_key"] != "":
		return {"credential": config["publishable_key"], "publishable": true}
	if not _can_publish():
		return {"credential": "", "publishable": false}
	return {"credential": _token, "publishable": false}


## Wire payload = contract fields only; retention metadata stripped.
## Mode-A (publishable-key) dispatch
## bounding: when the snapshot carries at least one
## known-false category, the wire map carries the known-false categories
## ONLY — an included true would 403 the whole receipt as a rejected grant
## and lose the denial, while an omitted known-true degrades server-side to
## absent (fail-open, same effect as true under the default posture). The
## all-true snapshot (pure grant) is sent complete and takes the documented
## 403 (defold parity — it opens the local pipeline; the 403 is surfaced
## via diagnostics). The stored entry always keeps the COMPLETE snapshot;
## bounding applies at wire-build per the dispatch credential, which
## follows the receipt's kind.
func _receipt_wire_payload(receipt: Dictionary) -> Dictionary:
	var categories: Dictionary = (receipt["categories"] as Dictionary).duplicate()
	if receipt["kind"] == KIND_ANON and config["publishable_key"] != "":
		var known_false := {}
		for key: Variant in categories:
			if categories[key] == false:
				known_false[key] = false
		if not known_false.is_empty():
			categories = known_false
	var wire := {
		"workspace_key": receipt["workspace_id"],
		"app_key": receipt["app_id"],
		"environment_key": receipt["environment_id"],
		"actor_identifier": receipt["actor_identifier"],
		"kind": receipt["kind"],
		"categories": categories,
		"decided_at": receipt["decided_at"],
		"idempotency_key": receipt["idempotency_key"],
	}
	if not Storage.receipt_emits_kind(receipt, config["consent_kind_emission_enabled"] == true):
		# Escape hatch (default-ON per the 2026-07-21 owner decision): strip
		# the kind field from the wire only — the stored receipt keeps it,
		# and kind-driven credential selection/parking are unaffected.
		wire.erase("kind")
	if receipt.get("reason") != null:
		wire["reason"] = receipt["reason"]
	wire.merge(ConsentNotice.fields(receipt))
	return wire


func _on_consent_result(result: Dictionary, receipt: Dictionary, used_publishable: bool) -> void:
	_consent_in_flight_key = ""
	if not used_publishable and int(result.get("status", 0)) > 0 and not result["unauthorized"]:
		_settle_fresh_token()
	if result["ok"]:
		stats["consent_recorded"] += 1
		_consent_retry_after_ms = -1
		_consent_backoff_attempt = 0
		_remove_consent_receipt(receipt["idempotency_key"])
		# Chain the next retained receipt immediately (bounded by the cap) so
		# one healthy dispatch point drains the whole trail.
		try_send_consent_outbox()
		return
	stats["consent_failed"] += 1
	stats["last_consent_error"] = _failure_label(result)
	if result["unauthorized"] and not used_publishable:
		# Only the credential that failed is invalidated: a minted token is
		# dropped for a fresh mint, while a publishable-key 401 must not
		# clear a cached Mode B token that was never on this request.
		_token = ""
		_token_expires_at_ms = -1
		_token_fresh = false
	if Transport.defer_anonymous_grant(self, result, receipt, used_publishable):
		purchase_epoch += 1
		return
	if _retryable_failure(result, _mode_b() and not used_publishable):
		# The receipt stays at the head for the next dispatch point. A 401 is
		# an auth problem, not backpressure — never deferred (a minted-token
		# dispatch re-mints and retries immediately); transients honor
		# Retry-After or back off.
		if not result["unauthorized"]:
			if result["retry_after_seconds"] > 0:
				_defer_consent(result["retry_after_seconds"])
			else:
				_defer_consent_backoff()
		return
	# Terminal: the server will never accept this payload (or the static
	# publishable key can never authorize it). Drop it — surfaced through
	# diagnostics — so the receipts queued behind it still deliver.
	_remove_consent_receipt(receipt["idempotency_key"])
	_diagnose({"scope": "consent", "status": "dropped", "code": _failure_label(result)})
	try_send_consent_outbox()


## An auth failure's retryability is a CREDENTIAL concern overriding the
## transport's hint: a 401 is retryable only when the failed dispatch rode
## a minted Mode B JWT — a fresh mint can change the next attempt. A
## static-key dispatch (Mode A, or an anon receipt under the publishable
## key in the dual-credential configuration) would replay the same
## unauthorized request forever — terminal, classified by the credential
## the dispatch ACTUALLY USED.
func _retryable_failure(result: Dictionary, minted_dispatch: bool) -> bool:
	if result["unauthorized"]:
		return minted_dispatch
	return result["retryable"]


static func _failure_label(result: Dictionary) -> String:
	if result["error_code"] != "":
		return str(result["code"]) + ":" + str(result["error_code"])
	return result["code"]


# ── events plane: consent gates + queue + publish leg ───────────────────────


## Typed facade validation stopped before track; delegated refusals count there.
func record_refusal(code: String) -> Dictionary:
	stats["dropped"] += 1
	stats["last_error"] = code
	return _result(code)


func track(
	event_name: Variant, props: Variant = {}, context: Variant = {}, options: Variant = {}
) -> Dictionary:
	if event_name is String:
		event_name = EventNames.normalize(event_name)
	var gate := _track_gate(event_name)
	if gate != "":
		return _result(gate)
	if EventNames.is_reserved(event_name):
		return record_refusal("reserved_event_name")
	var schema_version := Envelope.selected_schema_version(options)
	if schema_version < 0:
		return record_refusal("schema_version_invalid")
	return _track_own(event_name, props, context, schema_version)


## The typed facade validates ad properties before using this reserved producer.
func track_ad_impression_revenue(props: Dictionary) -> Dictionary:
	var gate := _track_gate("ad_impression_revenue")
	if gate != "":
		return _result(gate)
	return _track_own("ad_impression_revenue", props, {})


func record_promotion_event(name: String, props: Dictionary, at_ms: int) -> void:
	if (
		config.source != "client"
		or name not in ["promotion_shown", "promotion_clicked", "promotion_closed"]
		or _track_gate(name) != ""
	):
		return
	if _resolve_session_boundary(true).ok:
		_enqueue_event(name, props, null, at_ms, 1)


## An event that the game tracks itself. A session that it opens is replaced by the
## game's next session start.
func _track_own(
	event_name: String, props: Variant, context: Variant, schema_version: int = 1
) -> Dictionary:
	var opens := _session_id == ""
	var sent := _track_event(event_name, props, context, schema_version)
	if opens:
		_unannounced_session_id = ""
	return sent


func _track_event(
	event_name: String,
	props: Variant,
	context: Variant,
	schema_version: int = Envelope.SCHEMA_VERSION,
	gameplay_call: bool = false
) -> Dictionary:
	# Non-Dictionary inputs are absent. Props still serialize as an object,
	# while empty/absent context is omitted. Snapshot before session effects.
	var props_in: Variant = props if props is Dictionary else {}
	var context_in: Variant = context if context is Dictionary else null
	var props_copy := _copy_snapshot(props_in, "invalid_props")
	if props_copy["error"] != "":
		stats["dropped"] += 1
		return _result(props_copy["error"])
	var context_copy := _copy_snapshot(context_in, "invalid_context")
	if context_copy["error"] != "":
		stats["dropped"] += 1
		return _result(context_copy["error"])
	var context_value: Variant = context_copy["value"]
	if context_value is Dictionary and (context_value as Dictionary).is_empty():
		# An empty context is omitted from the envelope (reference-SDK wire
		# shape: absent, never an empty object).
		context_value = null
	if not (gameplay_call and _is_paused_session()):
		var boundary := _resolve_session_boundary(true)
		if not boundary["ok"]:
			return boundary
	var at_ms := gameplay_call_ms() if gameplay_call else -1
	return _enqueue_event(event_name, props_copy["value"], context_value, at_ms, schema_version)


## Already validated/snapshotted. Internal boundary events use this admission
## path without recursively resolving the boundary they are trying to close.
## `past_limit` is for what a gameplay call left waiting, and for the event that
## ends its time: both were accepted before, so a full queue takes them as well.
func _enqueue_event(
	event_name: String,
	props: Variant,
	context_value: Variant,
	at_ms: int = -1,
	schema_version: int = Envelope.SCHEMA_VERSION,
	past_limit: bool = false
) -> Dictionary:
	# The server requires session_id for non-backend sources; lazily open a
	# session so one is always present (an explicit session_start renews it).
	var opened_lazy_session := false
	if _session_id == "" and config["source"] != "backend":
		_session_id = "session-" + _ids.uuid_v4()
		_session_sequence = 0
		_session_active = true
		opened_lazy_session = true
	var stamp := _clock.unix_ms() if at_ms < 0 else at_ms
	var event := _new_event(event_name, props, context_value, stamp, schema_version)
	var refusal := Envelope.admit_with_device_details(
		config, event, _device_details_cache, _device_details_provider
	)
	if refusal == "" and _queue.size() >= QUEUE_LIMIT and not past_limit:
		refusal = "queue_full"
	if refusal != "":
		if opened_lazy_session:
			_session_id = ""
			_session_sequence = 0
			_session_active = false
		if refusal == "queue_full":
			# Capacity can be an internal probe before a reserved-slot retry.
			stats["dropped"] += 1
			return _result(refusal)
		return record_refusal(refusal)
	_queue.append(event)
	_analytics_retry._stamp_analytics_intake(self, event)
	if config.source == "client" and event.session_sequence == 1:
		# The first admission is due on the next pump. Credential and
		# backoff gates still run before any request can leave.
		_cadence_due_ms = _clock.ticks_ms()
	elif _queue.size() == 1:
		# Arm when an empty queue receives work. Flush, shutdown or denial may
		# drain it between pump ticks; a new batch must not inherit the old deadline.
		_cadence_due_ms = _clock.ticks_ms() + _cadence_interval_ms()
	_session_sequence = event["session_sequence"]
	_session_lifecycle.accepted(_session_id, stamp, _clock.ticks_ms())
	if event_name == "app.backgrounded":
		_session_lifecycle.reported_background = true
	stats["enqueued"] += 1
	if opened_lazy_session:
		_unannounced_session_id = _session_id
		_notify_crash_session_opened()
	if _session_lifecycle.suspended:
		_spool_envelopes([Envelope.build(config, event, "")])
	return _result("")


## Capture identity, event ID and timestamp once; persistence and replay keep
## this same event unchanged.
func _new_event(
	event_name: String,
	props: Variant,
	context_value: Variant,
	at_ms: int = -1,
	schema_version: int = Envelope.SCHEMA_VERSION
) -> Dictionary:
	return {
		"event_id": _ids.uuid_v4(),
		"schema_version": schema_version,
		"event_name": event_name,
		"event_ts": _clock.iso_utc(at_ms),
		"user_id": user_id,
		"anonymous_id": anonymous_id,
		"session_id": _session_id,
		"session_sequence": _session_sequence + 1,
		"props": props,
		"context": context_value,
	}


## Whether an event of this call is too large, also when it goes out later, as one
## of many in a session that is still to open. A call is refused, never its event.
func size_error(event_name: String, props: Dictionary, schema_version: int) -> String:
	var event := _new_event(event_name, props, null, -1, schema_version)
	event["session_sequence"] = 1000000000
	if event["session_id"] == "" and config["source"] != "backend":
		event["session_id"] = "session-" + event["event_id"]
	return Envelope.admission_error(config, event)


## Refusals never enter the queue. Empty/non-String names retain precedence
## over consent, which opens the pipeline only for future events.
func _track_gate(event_name: Variant, terminal: bool = false) -> String:
	if not initialized or (_flush_lifecycle.closing and not terminal):
		stats["dropped"] += 1
		return "shutdown"
	if not (event_name is String) or event_name == "":
		stats["dropped"] += 1
		stats["last_error"] = "event_name_required"
		return "event_name_required"
	if consent_denied_state(consent_state):
		stats["dropped"] += 1
		return "consent_denied"
	if consent_state != CONSENT_GRANTED:
		stats["dropped"] += 1
		return "consent_unknown"
	if not _valid_identity(user_id) and not _valid_identity(anonymous_id):
		stats["dropped"] += 1
		stats["last_error"] = "identity_required"
		return "identity_required"
	return ""


func screen_view(screen_name: Variant, props: Variant = {}) -> Dictionary:
	return TutorialCore.screen_view(self, screen_name, props)


func feature_used(feature_key: Variant, props: Variant = {}) -> Dictionary:
	return TutorialCore.feature_used(self, feature_key, props)


func start_tutorial(
	facade: Variant, tutorial_id: Variant, options: Variant = {}
) -> ShardPilotTutorial:
	return TutorialCore.start(self, facade, tutorial_id, options)


func session_start(props: Variant = {}, past_limit: bool = false) -> Dictionary:
	var gate := _track_gate("app.session_started")
	if gate != "":
		return _result(gate)
	var copied := _copy_snapshot(props if props is Dictionary else {}, "invalid_props")
	if copied["error"] != "":
		stats["dropped"] += 1
		return _result(copied["error"])
	var same_visit := (
		_session_active and _session_id == _unannounced_session_id and _session_deadline() < 0
	)
	if not same_visit:
		var boundary := _end_active_session("session_start", past_limit)
		if not boundary["ok"]:
			return boundary
	var previous_id := _session_id
	var previous_sequence := _session_sequence
	var previous_active := _session_active
	if not same_visit:
		_session_id = "session-" + _ids.uuid_v4()
		_session_sequence = 0
		_session_active = true
	CrashClient.stamp_reporting(copied["value"], _crash)
	var tracked := _enqueue_event(
		"app.session_started",
		copied["value"],
		null,
		_session_lifecycle.start_stamp(_clock.unix_ms()),
		Envelope.SCHEMA_VERSION,
		past_limit
	)
	if not tracked["ok"]:
		_session_id = previous_id
		_session_sequence = previous_sequence
		_session_active = previous_active
		return tracked
	_unannounced_session_id = ""
	if not same_visit:
		_notify_crash_session_opened()
	return tracked


func session_end(reason: Variant = "session_end") -> Dictionary:
	if not initialized or _flush_lifecycle.closing:
		return _result("shutdown")
	if not (reason is String):
		return _result("invalid_reason")
	return _end_active_session(reason)


## Read-only clock sampling is safe on the facade thread: capture BEFORE a
## bounded drain can be delayed. Session/storage mutation stays on its owner.
func session_clock_sample() -> Array[int]:
	return [_clock.unix_ms(), _clock.ticks_ms()]


func _session_deadline(sample: Array[int] = []) -> int:
	if config["source"] != "client":
		return -1
	return _session_lifecycle.deadline(
		_session_id,
		_session_active,
		session_clock_sample() if sample.is_empty() else sample,
		_session_timeout_ms()
	)


func _session_timeout_ms() -> int:
	return maxi(1, ceili(config["session_timeout_seconds"] * 1000.0))


func _resolve_session_boundary(replace: bool, past_limit: bool = false) -> Dictionary:
	if config["source"] != "client":
		return _result("")
	var deadline := _session_deadline()
	if deadline >= 0:
		var ended := _session_end("idle_timeout", deadline, past_limit)
		if not ended["ok"]:
			return ended
	if replace and _session_lifecycle.owed_start and consent_state == CONSENT_GRANTED:
		return session_start({}, past_limit)
	return _result("")


## Opens or renews the session at a call whose event may go out later. False when
## a full queue has no places for that: the call then belongs to the next session.
func session_ready(gameplay_call: bool = false) -> bool:
	if config["source"] != "client" or (gameplay_call and _is_paused_session()):
		return true
	var due := _session_deadline() >= 0 or _session_lifecycle.owed_start
	if due and _queue.size() + 2 > QUEUE_LIMIT:
		return false
	return _resolve_session_boundary(true)["ok"]


## A gameplay or tutorial call in the background belongs to the session that was
## paused, however long that lasts. It neither ends that one nor begins another:
## nobody is there to visit the game.
func _is_paused_session() -> bool:
	return _session_active and _session_lifecycle.is_backgrounded()


func gameplay_call_ms() -> int:
	return _session_lifecycle.gameplay_call_ms(_clock.unix_ms(), _session_timeout_ms())


func stamp_of_call(at_ms: int) -> int:
	return _session_lifecycle.stamp_of_call(_session_id, at_ms, _clock.unix_ms())


func session_backgrounded(sample: Array[int] = []) -> void:
	if config["source"] == "client":
		var captured := session_clock_sample() if sample.is_empty() else sample
		TutorialCore.on_background(_tutorials, captured[1])
		if _gameplay_hooks != null:
			_gameplay_hooks.on_background(captured[1])
		var follows := _waiting.admit_all(self)
		if promotions != null:
			promotions.display.pause(captured)
		var entering := not _session_lifecycle.is_backgrounded()
		_session_lifecycle.pause(_session_id, _session_active, captured)
		if (
			entering
			and _session_active
			and _session_id != ""
			and not _session_lifecycle.reported_background
			and consent_state == CONSENT_GRANTED
			and _track_gate("app.backgrounded") == ""
		):
			_enqueue_event(
				"app.backgrounded",
				{"active_seconds": floori(_session_lifecycle.active_ms / 1000.0)},
				null,
				_session_lifecycle.end_stamp(captured[0]),
				Envelope.SCHEMA_VERSION,
				follows
			)


func session_resumed() -> Dictionary:
	# The app is foreground even if queue pressure refuses the boundary.
	# Keep that old boundary for retry, but do not pause a later replacement.
	var now_ticks := _clock.ticks_ms()
	TutorialCore.on_foreground(_tutorials, now_ticks)
	if _gameplay_hooks != null:
		_gameplay_hooks.on_foreground(now_ticks)
	_session_lifecycle.foreground(false, now_ticks)
	var resolved := _resolve_session_boundary(true)
	if resolved["ok"]:
		_session_lifecycle.foreground()
		if promotions != null:
			promotions.display.resume(session_clock_sample(), _session_timeout_ms())
	return resolved


## Stamp the analytics session id into the crash plane's armed sentinel
## whenever a session opens or rotates. PAUSED/RESUMED stamping alone left
## the common desktop session-start -> kill flow uncorrelated: the sentinel
## kept its init-time (empty) session id, so the next-launch
## abnormal-termination report carried no "previous session id" (the
## documented crash<->session correlation).
func _notify_crash_session_opened() -> void:
	if _session_id != "":
		_waiting.session_opened(self)
	if promotions != null:
		promotions.display.session_opened(_session_id)
	if _crash != null:
		_crash.on_session_opened(_session_id)


func _forget_session_identity() -> void:
	_session_id = ""
	_session_sequence = 0
	_session_active = false
	_notify_crash_session_opened()


## Stamp the rotated anonymous id into the crash plane's armed sentinel:
## the sentinel's actor snapshot tracks the CURRENT launch identity the
## same way it tracks the session id.
func _notify_crash_identity_changed() -> void:
	if _crash != null:
		_crash.on_identity_changed()


## Local session teardown always completes; the wire event is suppressed
## while non-granted (zero-wire shutdown suppression) so session state never
## sticks active for a consent-blocked user.
func _session_end(reason: String, at_ms: int = -1, past_limit: bool = false) -> Dictionary:
	if consent_state != CONSENT_GRANTED:
		_session_active = false
		_session_lifecycle.ended()
		return _result("")
	var gate := _track_gate("app.session_ended", true)
	if gate != "":
		return _result(gate)
	past_limit = _waiting.admit_own(self) or past_limit
	var tracked := _enqueue_event(
		"app.session_ended", {"reason": reason}, null, at_ms, Envelope.SCHEMA_VERSION, past_limit
	)
	if not tracked["ok"]:
		return tracked
	_session_active = false
	_session_lifecycle.ended()
	return tracked


## A full queue reserves one terminal slot so activity and its end persist
## in order. Accept the end only if the durable mirror confirms it survived.
## Older activity may be evicted under the configured caps: it stays in
## memory and shutdown still refuses to claim a fully captured remnant.
## Failed end persistence rolls back the reserved slot and leaves the
## session active for retry (including disabled/held/unavailable spools).
func _session_end_to_spool(reason: String, at_ms: int = -1) -> Dictionary:
	var event := _new_event("app.session_ended", {"reason": reason}, null, at_ms)
	# One reserved terminal slot: assemble activity and end in their actual
	# order, and keep the same end in memory for repeat drains/flush retries.
	_queue.append(event)
	_analytics_retry._stamp_analytics_intake(self, event)
	_spool_undelivered()
	if not _spool_index.has(event["event_id"]):
		_queue.pop_back()
		_analytics_retry.delivery.erase(event["event_id"])
		return _result("queue_full")
	stats["enqueued"] += 1
	_session_sequence = event["session_sequence"]
	_session_active = false
	_session_lifecycle.accepted(
		_session_id, at_ms if at_ms >= 0 else _clock.unix_ms(), _clock.ticks_ms()
	)
	_session_lifecycle.ended()
	return _result("")


## Bounded-depth value snapshot (defold copy_table parity): String keys
## only, JSON-safe scalar leaves (finite numbers only — a NaN/Inf would
## break the whole batch body), Dictionaries/Arrays to depth 4. Anything
## else refuses with the caller's error code.
func _copy_snapshot(value: Variant, error_code: String) -> Dictionary:
	var copied := _copy_value(value, 0)
	if not copied["ok"]:
		return {"value": null, "error": error_code}
	return {"value": copied["value"], "error": ""}


func _copy_value(value: Variant, depth: int) -> Dictionary:
	if value == null or value is bool or value is int or value is String:
		return {"ok": true, "value": value}
	if value is float:
		return {"ok": is_finite(value), "value": value}
	if depth >= MAX_SNAPSHOT_DEPTH:
		return {"ok": false, "value": null}
	if value is Dictionary:
		return _copy_dictionary(value, depth)
	if value is Array:
		return _copy_array(value, depth)
	return {"ok": false, "value": null}


func _copy_dictionary(value: Dictionary, depth: int) -> Dictionary:
	var out := {}
	for key: Variant in value:
		if not (key is String):
			return {"ok": false, "value": null}
		var child := _copy_value(value[key], depth + 1)
		if not child["ok"]:
			return {"ok": false, "value": null}
		out[key] = child["value"]
	return {"ok": true, "value": out}


func _copy_array(value: Array, depth: int) -> Dictionary:
	var items := []
	for entry: Variant in value:
		var child := _copy_value(entry, depth + 1)
		if not child["ok"]:
			return {"ok": false, "value": null}
		items.append(child["value"])
	return {"ok": true, "value": items}


# ── publish pacing + credentials ────────────────────────────────────────────


func _defer_publish(seconds: int) -> void:
	if seconds > 0:
		_defer_publish_ms(mini(seconds, Transport.RETRY_AFTER_CLAMP_SECONDS) * 1000)


## Millisecond-precise deferral arm (the relaunch path restores a stored
## deadline's exact remainder); same 24h clamp and never-shorten rule.
func _defer_publish_ms(delay_ms: int) -> void:
	if delay_ms <= 0:
		return
	var clamped := mini(delay_ms, Transport.RETRY_AFTER_CLAMP_SECONDS * 1000)
	var deadline := _clock.ticks_ms() + clamped
	if _publish_retry_after_ms < 0 or deadline > _publish_retry_after_ms:
		_publish_retry_after_ms = deadline


func _defer_backoff() -> void:
	_publish_backoff_attempt += 1
	var seconds := Transport.backoff_delay_seconds(_publish_backoff_attempt, _rng)
	if seconds >= 0.0:
		var deadline := _clock.ticks_ms() + int(seconds * 1000.0)
		if _publish_retry_after_ms < 0 or deadline > _publish_retry_after_ms:
			_publish_retry_after_ms = deadline


func _publish_deferred() -> bool:
	return _publish_retry_after_ms >= 0 and _clock.ticks_ms() < _publish_retry_after_ms


func _expire_token_request() -> void:
	if _token_request_in_flight and _clock.ticks_ms() >= _token_request_deadline_ms:
		_token_request_in_flight = false
		_token_epoch += 1


func _refresh_token() -> bool:
	_expire_token_request()
	# Mode A: the standing Bearer is the publishable publishable_key — restored
	# synchronously (including after a 401 cleared it). In the one
	# both-credentials configuration (remote config in Mode B) the ingest
	# Bearer stays the minted JWT, never the publishable_key.
	if config["publishable_key"] != "" and not _mode_b():
		_token = config["publishable_key"]
		_token_expires_at_ms = -1
		return true
	if _token_request_in_flight:
		# A refresh is already running: answer with the SAME rule as the
		# return below — publishable while a usable bearer is in hand. A
		# later publish inside the refresh lead must keep riding the
		# still-valid token instead of stalling on token_unavailable;
		# past actual expiry it waits for the completion.
		return _token != "" and not _token_expired()
	_token_request_in_flight = true
	_token_epoch += 1
	_token_request_deadline_ms = _clock.ticks_ms() + 30000
	var provider: Callable = config["token_provider"]
	# The provider is host code: on the threaded runtime it runs on the main
	# thread (marshaled) and its completion re-enters the core as a posted
	# job; on the single-threaded driver it runs inline (defold parity).
	_invoke_host(provider.bind(_token_completion(_token_epoch)))
	# Publishable only while a USABLE bearer is in hand: a still-valid token
	# inside the refresh lead keeps publishing (refresh-ahead), and a
	# synchronously installed replacement counts — but a token past actual
	# expiry never reaches the wire. The publish waits for the completion
	# instead of collecting a guaranteed 401 (with its spool churn), which
	# on the threaded runtime — where every mint is asynchronous by
	# construction — would otherwise fire on every expiry.
	return _token != "" and not _token_expired()


func _token_expired() -> bool:
	if _token_expires_at_ms < 0 or _token_fresh:
		return false
	return _clock.server_unix_ms() >= _token_expires_at_ms


func _settle_fresh_token() -> void:
	if not _token_fresh:
		return
	var lead_deadline := _token_expires_at_ms - TOKEN_REFRESH_LEAD_MS
	if _clock.has_server_time() or _clock.unix_ms() < lead_deadline:
		_token_fresh = false


## The mint-completion callable handed to the host's token_provider, carrying
## the identity-binding epoch it was requested under. With a core_post seam
## the completion crosses back onto the worker thread so the core stays
## single-thread-executed by construction.
func _token_completion(epoch: int) -> Callable:
	if _core_post is Callable:
		var post: Callable = _core_post
		return func(new_token: Variant, expires_at_ms: Variant, mint_error: Variant) -> void:
			post.call(_on_token_minted.bind(new_token, expires_at_ms, mint_error, epoch))
	return _on_token_minted.bind(epoch)


func _on_token_minted(
	new_token: Variant, expires_at_ms: Variant, mint_error: Variant, epoch: int
) -> void:
	_expire_token_request()
	if epoch != _token_epoch or not _token_request_in_flight:
		# The identity changed while this mint was in flight: the yielded
		# token was requested for the previous binding — never install it
		# (the next dispatch point mints for the current identity).
		return
	_token_request_in_flight = false
	var valid: bool = mint_error == null and new_token is String and new_token != ""
	if valid and expires_at_ms != null and not (expires_at_ms is int or expires_at_ms is float):
		valid = false
	if not valid:
		_token = ""
		_token_expires_at_ms = -1
		_token_fresh = false
		stats["last_error"] = "token_unavailable"
		# A SETTLED-BADLY mint has to pace the work that was waiting on it, or
		# the next pump asks the host's token_provider again — and the one
		# after that, at frame rate, with no HTTP request ever leaving the
		# process. Both planes reach this one function, and each keeps its own
		# clock and its own attempt counter.
		#
		# Conditioned on there being work that was ACTUALLY waiting: arming a
		# window nothing watches is the other half of this defect, not a
		# stricter version of the fix. The consent arm therefore asks whether
		# the head receipt rides the MINTED TOKEN — an anon receipt the
		# publishable key carries was never blocked on this mint.
		#
		# Found while adding the flush cadence rather than from the plan: the
		# loop predates it and runs at frame rate on an empty queue.
		if _publish_awaiting_token():
			_defer_backoff()
		if _receipt_awaiting_token():
			_defer_consent_backoff()
		return
	_observability.set_provider(new_token, _transport.pending_credentials())
	_token = new_token
	_token_expires_at_ms = int(expires_at_ms) if expires_at_ms != null else -1
	_token_fresh = _token_expires_at_ms >= 0 and not _clock.has_server_time()


## Whether the EVENTS plane was waiting on the mint that just settled — the
## twin of _receipt_awaiting_token below, and it refuses on the same shape.
##
## A batch already ON THE WIRE got its credential before this mint existed (a
## refresh-ahead mint runs while a still-valid token carries the request), and
## a plane already inside its own window is paced already. Arming for either
## double-counts the ladder, so the batch's OWN first transport failure is
## charged as a later attempt and waits longer than it earned.
##
## The queue counts, though — that is the half a retained-only test misses:
## _can_publish() runs BEFORE _flush_batches drains, so a mint started for
## queued events settles with nothing retained at all.
func _publish_awaiting_token() -> bool:
	# The same gate list the retry leg refuses on, GRANT INCLUDED. An
	# undispatched grant receipt holds every event leg by design, so a queue
	# sitting behind one was never waiting on a token: charging it a backoff
	# attempt means each consent-only mint failure advances the EVENT ladder,
	# and the batch's first real transport failure is then paced as a later
	# attempt — toward the 60s cap after a few provider failures. The initial
	# grant is exactly when this happens: the host is granted locally and
	# starts tracking while the receipt's own mint is still failing.
	if _publish_in_flight or _publish_deferred() or grant_receipt_pending_dispatch():
		return false
	return _in_flight_batch != null or _spool_pending() or not _queue.is_empty()


## The head dispatchable receipt when — and only when — its dispatch would
## carry the MINTED TOKEN. Mirrors _consent_credential_for's choice rather than
## re-deriving it, so the arm and the dispatch cannot come to disagree about
## which receipts a failed mint actually delays.
func _receipt_awaiting_token() -> bool:
	# A receipt already ON THE WIRE got its credential before this mint was
	# started, and a plane already inside its own window is paced already —
	# neither was waiting on the mint that just failed. Arming for them
	# double-counts the ladder, so the receipt's OWN first transport failure
	# is treated as a later attempt and waits longer than it earned. Same
	# condition the dispatch path refuses on.
	if _consent_in_flight_key != "" or _consent_send_deferred():
		return false
	var index := _next_dispatchable_receipt_index()
	if index < 0:
		return false
	var receipt: Dictionary = _outbox[index]
	return not (receipt["kind"] == KIND_ANON and config["publishable_key"] != "")


func _can_publish() -> bool:
	return _publish_gate_error() == ""


## Return this attempt's gate result; last_error is diagnostic history.
func _publish_gate_error() -> String:
	if not _valid_identity(user_id) and not _valid_identity(anonymous_id):
		stats["last_error"] = "identity_required"
		return "identity_required"
	var needs_token := _token == ""
	if _token != "" and _token_expires_at_ms >= 0 and not _token_fresh:
		needs_token = _clock.server_unix_ms() >= _token_expires_at_ms - TOKEN_REFRESH_LEAD_MS
	if needs_token and not _refresh_token():
		if stats["last_error"] == "":
			stats["last_error"] = "token_unavailable"
		return "token_unavailable"
	return ""


# ── flush / persist / shutdown ──────────────────────────────────────────────


## Flush: retries owed durable work, dispatches retained receipts strictly
## BEFORE this cycle's event batch (their outcome never affects the flush
## result), applies the grant-receipt dispatch gate, then drains the queue
## through the publish leg. include_summaries is accepted for defold
## call-shape parity; Godot v1 has no runtime samplers, so it is inert.
func flush(options: Dictionary = {}) -> Dictionary:
	return _rejections.finish_flush(_flush(options), stats["rejected"])


func _flush(_options: Dictionary = {}) -> Dictionary:
	if not initialized:
		return _result("shutdown")
	# Deferred durable-record work first: a failed denied/disabled purge
	# keeps the spool fail-closed until it lands, a failed ack-removal
	# rewrite must settle as soon as storage recovers, and an owed
	# identity-persist chain (the denial marker discipline) lands
	# here like at every other dispatch point.
	_retry_identity_persist()
	_retry_spool_purge()
	_retry_spool_rewrite()
	try_send_consent_outbox()
	if _publish_in_flight:
		if _in_flight_batch != null or not _queue.is_empty() or _spool_pending():
			return _result("pending")
		return _result("")
	# Hold the event-batch leg while a GRANT receipt is retained
	# but not yet handed to the transport. Dispatch, not acknowledgment — a
	# grant in flight releases the gate with its response still pending. The
	# gate only fires when there ARE events to hold: an empty pipeline keeps
	# returning success so a durably-retained undispatched receipt alone
	# never blocks teardown.
	if (
		grant_receipt_pending_dispatch()
		and (_in_flight_batch != null or not _queue.is_empty() or _spool_pending())
	):
		return _result("consent_receipt_pending")
	return _flush_batches()


func _flush_batches() -> Dictionary:
	var error := ""
	while true:
		if _in_flight_batch == null:
			var resend_spool := _spool_pending()
			if not resend_spool and _queue.is_empty():
				break
			error = _publish_gate_error()
			if error != "":
				break
			if resend_spool:
				# Envelopes spooled by an earlier launch re-send BEFORE the
				# fresh queue drains, through the same token/consent/deferral
				# gates. The payload is the persisted envelopes verbatim —
				# never rebuilt — so event_id/event_ts survive the round trip.
				var chunk: Array = _spool_batches.pop_front()
				_in_flight_batch = {
					"events": chunk, "payload": {"events": chunk}, "spool_origin": true
				}
			else:
				_in_flight_batch = {
					"events": _drain_queue(config["batch_size"]),
					"payload": null,
					"spool_origin": false,
				}
		else:
			error = _publish_gate_error()
			if error != "":
				break
		var outcome := _analytics_retry.start_batch(self)
		if not outcome["dispatched"]:
			error = "publish_deferred"
			break
		if outcome["completed"] and not outcome["succeeded"]:
			error = _last_error_or("publish_failed")
			break
		if _publish_in_flight:
			error = "pending"
			break
	return _result(error)


func _drain_queue(count: int) -> Array:
	var take := mini(count, _queue.size())
	var batch := _queue.slice(0, take)
	_queue = _queue.slice(take)
	return batch


func _on_batch_result(result: Dictionary, batch: Dictionary, state: Dictionary) -> void:
	state["completed"] = true
	state["succeeded"] = result["ok"] == true
	_publish_in_flight = false
	_publish_request = null
	var batch_count: int = (batch["events"] as Array).size()
	if _analytics_retry.handle_local_result(self, result, batch, state):
		return
	var status: int = int(result.get("status", 0))
	if _mode_b() and status > 0 and not result["unauthorized"]:
		_settle_fresh_token()
	if result["ok"]:
		stats["published"] += batch_count
		# A successful publish clears backpressure — the server accepted a
		# batch, so any stored deferral window is over too: the next durable
		# write drops it from the record.
		_publish_retry_after_ms = -1
		_publish_backoff_attempt = 0
		_spool_retry_after_ms = -1
		_spool_retry_after_set_at_ms = -1
		# A 202 is NOT full per-event success: parse the body so observed /
		# rejected / suppressed_no_consent outcomes surface instead of being
		# silently counted accepted. Duplicates are terminal; the batch is
		# cleared here either way and never re-sent.
		_apply_batch_response(result, batch_count)
		if batch.get("spool_origin", false):
			stats["spool_resent"] += batch_count
		# Ack-based spool removal: the server owns these events now, so any
		# persisted copies (a spooled re-send, a transiently failed batch, or
		# a persist() snapshot) leave the durable record.
		_clear_spooled_batch(batch)
		if is_same(_in_flight_batch, batch):
			_in_flight_batch = null
		_analytics_retry._prune_analytics_delivery(self)
		return
	stats["failed_batches"] += 1
	stats["last_error"] = _failure_label(result)
	# Surface the server error envelope (error.code + detail codes) instead
	# of leaving only the bare transport status; the schema-revision 409
	# discrimination logs its actionable line in there.
	_apply_error_envelope(result)
	# The deployment cannot read this request's content coding. Stop
	# compressing for the rest of the session and KEEP the batch: an encoding
	# refusal arrives as an ordinary permanent 4xx — which drops the batch —
	# but the next attempt sends DIFFERENT BYTES, so it is retryable in the
	# one way that matters. Without this, pointing an upgraded SDK at a server
	# predating the coding would drop every batch permanently: a transport
	# detail turned into total data loss.
	#
	# Gated on result["compressed"] — what the driver ACTUALLY sent — because
	# a request that was never compressed cannot have been refused for its
	# coding, and matched on the DETAIL CODES rather than the bare status, or
	# an unrelated validation failure would silently switch the transport off
	# AND start retaining batches the server rejected permanently.
	var encoding_refused: bool = (
		result.get("compressed", false) == true
		and Compression.is_encoding_refusal(result.get("detail_codes", []))
	)
	if encoding_refused:
		_compression_refused = true
	# Retain for retry only when retryable AND consent was not denied while
	# in flight (a denial recorded meanwhile drops the batch instead of
	# republishing it). Events always dispatch under the MODE credential
	# (Mode B rides the minted JWT even when a publishable key is also
	# configured), so _mode_b() is the dispatch-credential truth here.
	var retain := (
		(_retryable_failure(result, _mode_b()) or encoding_refused)
		and not consent_denied_state(consent_state)
	)
	if result["unauthorized"]:
		_token = ""
		_token_expires_at_ms = -1
		_token_fresh = false
	elif retain and result["retry_after_seconds"] > 0:
		var clamped_s := mini(result["retry_after_seconds"], Transport.RETRY_AFTER_CLAMP_SECONDS)
		_defer_publish(clamped_s)
		# A server-requested delay survives a relaunch — derive the persisted
		# wall-clock deadline from the remaining monotonic wait so a backward
		# wall-clock correction cannot pin a stale pre-jump deadline on disk.
		var remaining_ms := maxi(0, _publish_retry_after_ms - _clock.ticks_ms())
		var now_ms := _clock.unix_ms()
		_spool_retry_after_ms = now_ms + remaining_ms
		_spool_retry_after_set_at_ms = now_ms
	elif retain:
		_defer_backoff()
	if retain:
		# Durably spool a transiently failed batch (appended once — the
		# event_id index de-duplicates repeats) so an app kill before the
		# in-process retry succeeds cannot lose it. Permanent rejects are
		# NEVER spooled: they would fail forever on every later launch.
		_spool_envelopes((batch["payload"] as Dictionary)["events"])
		# The append is a no-op when every envelope is already persisted (a
		# spooled re-send failing again); an extended server-requested
		# deadline must still reach the record.
		if (
			_spool_retry_after_ms > 0
			and not _spool_record.is_empty()
			and _spool_deadline_differs_on_disk()
		):
			# Deadline-only: while a future-epoch document is held this must not
			# restamp its envelopes, and it does not need to.
			_write_spool_record(_spool_record, _spool_wire_epoch_held)
	if not retain and is_same(_in_flight_batch, batch):
		_flush_lifecycle.terminal(batch["events"], _failure_label(result))
		stats["dropped"] += batch_count
		_in_flight_batch = null
		# A terminally rejected batch also leaves the spool, or it would be
		# re-sent (and re-rejected) on every later launch — the kill-switch
		# 403 ingest_paused rides exactly this removal (kill switch, no latch:
		# the next host-triggered publish classifies independently). Surfaced
		# via diagnostics so the drop of durable entries is observable.
		var removed := _clear_spooled_batch(batch)
		if removed > 0:
			_diagnose(
				{
					"scope": "spool",
					"status": "dropped",
					"code": _failure_label(result),
					"count": removed,
				}
			)
	_analytics_retry._prune_analytics_delivery(self)


## Parse a 202 batch body: keep the aggregate counters and surface every
## non-accepted per-event outcome (observed / duplicate / rejected /
## suppressed_no_consent / suppressed_ad_revenue_consent — terminal outcomes).
## An unparseable or truncated body falls back to the legacy aggregate
## assumption so counters never regress.
func _apply_batch_response(result: Dictionary, batch_count: int) -> void:
	var decoded: Variant = null
	if result.get("truncated", false) != true:
		decoded = _decode_body(result.get("body", ""))
	if not (decoded is Dictionary):
		stats["accepted"] += batch_count
		return
	var body := decoded as Dictionary
	stats["accepted"] += _to_count(body.get("accepted"))
	stats["rejected"] += _to_count(body.get("rejected"))
	stats["duplicates"] += _to_count(body.get("duplicates"))
	if not (body.get("events") is Array):
		return
	for entry: Variant in body["events"]:
		if not (entry is Dictionary):
			continue
		var status: Variant = (entry as Dictionary).get("status")
		if status == "observed":
			stats["observed"] += 1
		elif status in ["suppressed_no_consent", "suppressed_ad_revenue_consent"]:
			stats["suppressed"] += 1
		if status != null and status != "accepted":
			var issue := {
				"scope": "event",
				"event_id": (entry as Dictionary).get("event_id"),
				"status": status,
				"code": (entry as Dictionary).get("code"),
				"message": (entry as Dictionary).get("message"),
			}
			issue = _observability.redact(issue)
			var log_issue := true
			if status == "rejected":
				var hook: Variant = config.get("diagnostics")
				log_issue = _rejections.record(
					issue, hook is Callable and (hook as Callable).is_valid()
				)
			_diagnose(issue, log_issue)


## Surface the server { error: { code, message, details } } envelope through
## diagnostics (the transport already parsed it — a truncated body reads as
## no envelope). Error codes remain observable without depending on a
## request-side schema declaration or interpreting the message text.
func _apply_error_envelope(result: Dictionary) -> void:
	if result["error_code"] == "":
		return
	var detail_codes: Variant = null
	if not (result["detail_codes"] as Array).is_empty():
		detail_codes = result["detail_codes"]
	_diagnose(
		{
			"scope": "batch",
			"status": "rejected",
			"code": result["error_code"],
			"message": result["error_message"],
			"detail_codes": detail_codes,
		}
	)


## Quiet JSON body decode: the parsed Dictionary/Array or null; never
## throws, never logs (a garbled server body must not spam the game's log).
static func _decode_body(body: Variant) -> Variant:
	if not (body is String) or body == "":
		return null
	var json := JSON.new()
	if json.parse(body) != OK:
		return null
	return json.data


static func _to_count(value: Variant) -> int:
	if (value is int or value is float) and float(value) >= 0.0:
		return int(value)
	return 0


## Durable snapshot without send/teardown (focus-lost wiring analog). The
## consent-outbox owed write shares the snapshot moment and runs FIRST —
## persist is the host's "the app may die now" signal and the outbox is
## independent of event spooling.
func persist() -> Dictionary:
	if not initialized:
		return _result("shutdown")
	_waiting.admit_all(self)
	_retry_identity_persist()
	# ⚠ THE OWED SPOOL WRITES DISCHARGE HERE TOO, ON THE CALLEE'S CONDITION AND
	# NOT A RESTATEMENT OF IT. Where a future-epoch document's entries all failed
	# the identity filter no resend batch remains, so no settlement ever fires
	# and this is the ONLY path that can make the queued ids durable.
	# `_retry_spool_rewrite` discharges THREE debts -- deadline write, tombstone,
	# settled-removal rewrite -- and returns true vacuously when none is owed.
	# This site was the only caller that re-derived its precondition, and it
	# re-derived one third of it: with no tombstone owed, a failed `Retry-After`
	# deadline write was never retried here, so persist() reported the durable
	# snapshot safe while the stale deadline sat on disk and the next launch
	# resent against the server's explicit backpressure. The removal rewrite was
	# missed the same way over an empty queue -- which is why the repair is not
	# "name the missing debt": a guard that enumerates the callee's arms is wrong
	# again the next time one is added. flush(), the pump's owed-writes step and
	# drain_persist() call it unguarded; this call differs only in reading the
	# result.
	var spool_writes_safe := _retry_spool_rewrite()
	if not spool_writes_safe and _spool_rewrite_pending:
		# No room for the whole record again. One that takes the new events may drop
		# older ones for them, and settles the same debt.
		_spool_undelivered()
		spool_writes_safe = not _spool_rewrite_pending
	var receipts_safe := _retry_consent_outbox_persist()
	if receipts_safe:
		_retry_identity_persist()
	if not receipts_safe:
		# persist() is the host's "make it durable
		# before we may die" point (the focus_persist_enabled wiring analog). A
		# still-owed outbox write means the only copy of a consent receipt
		# is in memory — reporting anything but a failure here (success OR
		# the informational spool_disabled) would tell the host the durable
		# snapshot is safe while a process death loses the receipt. The
		# set_consent vocabulary's receipt-durability code is reused; the
		# write keeps retrying at every dispatch point either way.
		return _result("consent_outbox_persist_failed")
	if not spool_writes_safe or (_spool_purge_pending and not _retry_spool_purge()):
		# The owed spool write joins the owed purge: both mean the durable record
		# is not the one this call would otherwise report safe -- stale entries,
		# or a stale backpressure deadline -- and the host's question is the same
		# for all of them. The purge code is reused rather than a new one minted,
		# exactly as the tombstone arm already did: splitting the vocabulary per
		# debt would be a host-visible API change.
		# The owed boot purge outranks the
		# informational disabled note below — persist() must not report the
		# durable snapshot safe while stale granted envelopes are still on
		# disk awaiting the wipe (the disabled-spool arm of the
		# owed-wipe rule; retried here exactly like the other owed writes).
		return _result("spool_purge_failed")
	if not config["spool_enabled"]:
		return _result("spool_disabled")
	# A consent-blocked client leaves nothing spoolable (denied already
	# cleared the queue; unknown never queued anything), and an empty
	# pipeline has nothing to capture. Otherwise snapshot every undelivered
	# event into the durable spool while the client keeps running (the
	# focus-lost wiring analog): nothing is sent, the events stay queued for
	# normal delivery, and a later acknowledged publish removes its entries
	# (ack-based, keyed by event_id).
	var capture := (
		consent_state == CONSENT_GRANTED and not (_queue.is_empty() and _in_flight_batch == null)
	)
	if capture and not _spool_undelivered():
		return _result("spool_persist_failed")
	return _result("")


## Terminal core step; the public facade supplies its awaited flush result.
func shutdown(flushed: Dictionary = {}) -> Dictionary:
	return _flush_lifecycle.shutdown(self, flushed)


## Shared by explicit end/replacement, shutdown and disk-only quit drains.
## Repeated drains cannot duplicate an accepted end; refused ends stay retryable.
func _end_active_session(
	reason: String, past_limit: bool = false, sample: Array[int] = []
) -> Dictionary:
	if not _session_active:
		return _result("")
	var captured := session_clock_sample() if sample.is_empty() else sample
	var deadline := _session_deadline(captured)
	var label := "idle_timeout" if deadline >= 0 else reason
	var at_ms := deadline if deadline >= 0 else _session_lifecycle.end_stamp(captured[0])
	var ended := _session_end(label, at_ms, past_limit)
	if not ended["ok"] and ended["error"] == "queue_full":
		ended = _session_end_to_spool(label, at_ms)
	if ended["ok"]:
		_forget_session_identity()
	return ended


func get_rejections() -> Array:
	return _rejections.snapshot()


func snapshot() -> Dictionary:
	var out := stats.duplicate(true)
	if _crash != null:
		# Crash-plane counters ride the same snapshot (the capture path's
		# internal error counter is surfaced HERE, never printed).
		out["crash"] = _crash.snapshot_stats()
	return out


# ── remote-config plane surface ─────────────────────────────────────────────


## Config remains available in every consent state, without identifiers unless granted.
## Queued requests recheck consent and denial history immediately before dispatch.
func fetch_remote_config(callback: Variant = null) -> Dictionary:
	if not initialized:
		return _result("shutdown")
	if _remote_config == null:
		var failed := {
			"ok": false,
			"from_cache": false,
			"values": null,
			"version": null,
			"error": "remote_config_not_configured",
		}
		if callback is Callable and (callback as Callable).is_valid():
			_invoke_host((callback as Callable).bind(failed))
		return _result("remote_config_not_configured")
	return _remote_config.fetch(callback)


## The remote-config plane instance, or null when not configured. Typed
## getters live on it; the facade reaches them through _call_core so the
## single-thread-execution invariant holds.
func remote_config() -> RemoteConfig:
	return _remote_config


# ── crash plane surface ─────────────────────────────────────────────────────


## The crash plane instance, or null when not configured (no
## crash_url). The facade routes every ShardPilot.crash call through
## this accessor inside _call_core.
func crash() -> CrashClient:
	return _crash


## The engine Logger sink to register with OS.add_logger (null when the
## crash plane is not configured). Registration/removal is the FACADE's
## main-thread duty; the sink itself is thread-safe by construction.
func crash_logger_sink() -> Variant:
	if _crash == null:
		return null
	return _crash.logger_sink()


## Lifecycle row: NOTIFICATION_APPLICATION_RESUMED re-arms the session
## sentinel (iff the crash plane is enabled).
func crash_resumed() -> void:
	if _crash != null:
		_crash.on_resumed(_session_id)


## NOTIFICATION_CRASH opportunistic stamp (desktop editor/debug builds
## only). Called DIRECTLY from the facade's main-thread notification handler
## — the process is dying inside a native crash handler, so this must not
## queue onto the worker; it performs one minimal pre-arranged raw write and
## nothing else (no allocation-heavy work, no network). The posture is fully
## correct without it ever firing.
func crash_stamp_opportunistic() -> void:
	if _crash != null:
		_crash.write_crash_stamp_raw()


## Scheduler tick — the autoload's _process drives this every frame (as a
## worker-thread job on threaded runtimes, directly on the main thread on
## the single-threaded poll driver). Steps the transport one bounded slice
## (at most one HTTPClient.poll per pump) and advances RETRY work whose
## deferral windows have cleared: retained consent receipts, the retained
## event batch, and pending spool resend chunks (the retry-after-expiry
## resend occasion).
##
## It ALSO drains the fresh queue once flush_interval_seconds has elapsed
## (the idle flush cadence). Until that landed this SDK pinned no flush-interval knob at all, so
## queued events published only on an explicit flush()/shutdown() — and a host
## that never called one lost them at QUEUE_LIMIT. The two legs keep separate
## clocks: retry pacing answers to its own deferral windows, the cadence only
## decides when FRESH events go.
func pump() -> void:
	if not initialized or _is_superseded():
		return
	_expire_token_request()
	_flush_lifecycle.prune()
	_transport.pump()
	if promotions != null:
		promotions.pump(_session_lifecycle.is_backgrounded())
	if promotion_counters != null:
		promotion_counters.retry_purge()
	if _remote_config != null:
		_remote_config.pump()
	if _crash != null:
		_crash.pump()
	if not _outbox.is_empty() and _consent_in_flight_key == "" and not _consent_send_deferred():
		try_send_consent_outbox()
	_waiting.pump(self)
	_pump_publish_retries()
	_pump_cadence_flush()


## Service fresh events after retained and spooled batches. First admission
## and pause advance this deadline without changing any retry window.
## While a grant, in-flight request or backoff blocks delivery, leave the
## deadline due so the first eligible pump can send.
func _pump_cadence_flush() -> void:
	# An explicit flush owns the captured work. Let its poll record a
	# terminal reply before a diagnostic callback can replace the client.
	if not _flush_lifecycle._waiters.is_empty() and not _session_lifecycle.is_backgrounded():
		return
	if _queue.is_empty():
		# Nothing queued: disarm. Re-arming happens on the first pump that
		# sees work, so an idle client holds no deadline at all.
		_cadence_due_ms = -1
		return
	var now := _clock.ticks_ms()
	if _cadence_due_ms < 0:
		_cadence_due_ms = now + _cadence_interval_ms()
		return
	if now < _cadence_due_ms:
		return
	if _publish_in_flight or _publish_deferred() or grant_receipt_pending_dispatch():
		return
	# A bearer may still work during refresh. Check it before retrying
	# durable writes so a blocked pump never writes on every frame.
	if not _can_publish():
		# Wait for an outstanding mint. Re-arm after failure to avoid
		# calling a failing token provider on every frame.
		if not _token_request_in_flight:
			_cadence_due_ms = now + _cadence_interval_ms()
		return
	_retry_owed_durable_writes()
	var queued_before := _queue.size()
	_flush_batches()
	_settle_cadence_after_drain(now, queued_before)


## Async transports send one batch per pump. Keep a successful drain
## due until the tail leaves, even if a batch is still in flight.
## Only a stalled attempt needs a fresh interval.
func _settle_cadence_after_drain(now: int, queued_before: int) -> void:
	if _queue.is_empty():
		# Fully drained: the deadline is SPENT. Disarming here (rather than
		# leaving it expired for the top of the next call to clear) is what
		# makes the next event start a fresh interval instead of publishing
		# the instant it is queued.
		_cadence_due_ms = -1
		return
	# No _token_request_in_flight clause here, and that is a change: it used to
	# be needed because the gate above could not see a mint _flush_batches
	# itself started. The credential check now runs before the flush and owns
	# that case entirely — the only mint that can still be outstanding here is
	# a refresh-ahead one, which means the batch went out on the valid token
	# and the progress clause already holds the deadline expired.
	if _queue.size() < queued_before or _publish_in_flight or _publish_deferred():
		return
	_cadence_due_ms = now + _cadence_interval_ms()


func _cadence_interval_ms() -> int:
	return maxi(1, int(round(float(config["flush_interval_seconds"]) * 1000.0)))


## Retry failed identity, purge and acknowledgement writes at dispatch
## points only. A persistent storage failure must not cause a write per frame.
func _retry_owed_durable_writes() -> void:
	_retry_identity_persist()
	_retry_spool_purge()
	_retry_spool_rewrite()


func _pump_publish_retries() -> void:
	if _publish_in_flight or _publish_deferred() or grant_receipt_pending_dispatch():
		return
	if _in_flight_batch == null and not _spool_pending():
		return
	# The preflight runs AFTER credential readiness, not before the loop. A
	# retained batch needing a Mode B token passes every guard above while the
	# asynchronous provider is still outstanding, and only _can_publish()
	# discovers it — so a preflight ahead of that put the flushed-write loop
	# back, at frame rate, for the whole duration of the mint and indefinitely
	# if the provider never answers. Gating the leg on
	# _token_request_in_flight instead would be wrong: a still-valid token
	# inside its refresh lead publishes fine while a refresh-ahead mint runs.
	var preflight_done := false
	while _in_flight_batch != null or _spool_pending():
		if _in_flight_batch == null:
			if not _can_publish():
				return
			var chunk: Array = _spool_batches.pop_front()
			_in_flight_batch = {"events": chunk, "payload": {"events": chunk}, "spool_origin": true}
		elif not _can_publish():
			return
		if not preflight_done:
			_retry_owed_durable_writes()
			preflight_done = true
		var outcome := _analytics_retry.start_batch(self)
		if not outcome["dispatched"] or _publish_in_flight:
			return
		if outcome["completed"] and not outcome["succeeded"]:
			return


## Snapshot the queue, outbox and state synchronously on the owning driver.
## A clean quit clears the crash sentinel. Pause marks it suspended, while
## replacement and background preserve it. Failed writes stay owed.
## Only a new pause or background transition requests delivery afterward.
func drain_persist(reason: String = "quit", sample: Array[int] = []) -> void:
	if not initialized or _is_superseded():
		return
	if reason == "quit":
		_end_active_session("app_final", _waiting.admit_all(self), sample)
	var entering := reason in ["paused", "background"] and not _session_lifecycle.is_backgrounded()
	if reason in ["paused", "background"]:
		session_backgrounded(sample)
	_retry_identity_persist()
	if _retry_consent_outbox_persist():
		_retry_identity_persist()
	_retry_spool_purge()
	_retry_spool_rewrite()
	var capture: bool = (
		config["spool_enabled"] == true
		and consent_state == CONSENT_GRANTED
		and not _spool_purge_pending
		and not (_queue.is_empty() and _in_flight_batch == null)
	)
	# Supersession re-checked at each step boundary: a drain job that was
	# BLOCKED inside one of the retries above when the facade fenced this
	# client must not run the remaining steps against the replacement's
	# records (the sentinel step least of all).
	if _is_superseded():
		return
	if capture:
		_spool_undelivered()
	if reason == "paused":
		_session_lifecycle.suspended = true
	if _crash != null and not _is_superseded():
		if reason == "paused":
			_crash.mark_suspended(_session_id)
		elif reason == "quit":
			_crash.clear_sentinel()
	if entering and not _is_superseded() and config.source == "client":
		_cadence_due_ms = _clock.ticks_ms()
		_pump_publish_retries()
		_pump_cadence_flush()


## Only the native worker may continue the HTTP exchange without a frame.
func advance_pause_delivery() -> bool:
	if not initialized or _is_superseded() or not _session_lifecycle.is_backgrounded():
		return false
	if not _publish_in_flight:
		return false
	_transport.pump()
	_pump_publish_retries()
	_pump_cadence_flush()
	return _publish_in_flight


# ── durable event spool ─────────────────────────────────────────────────────


## Retry an owed denied/disabled purge. While the purge is owed the spool
## is fail-closed (nothing appended, loaded, or re-sent). Invoked at every
## dispatch point: init, set_consent(true), flush, persist, shutdown,
## drain_persist.
func _retry_spool_purge() -> bool:
	if not _spool_purge_pending:
		return true
	if _storage.clear_spool(_scope):
		_spool_purge_pending = false
		# Nothing can be owed beneath a completed purge -- including the
		# future-epoch hold, whose subject the purge just overwrote.
		_spool_wire_epoch_held = false
		_spool_settled = {}
		_spool_rewrite_pending = false
		_clear_spool_deadlines()
		return true
	return false


func _clear_spool_deadlines() -> void:
	_spool_retry_after_ms = -1
	_spool_retry_after_set_at_ms = -1
	_spool_disk_deadline_ms = -1
	_spool_disk_deadline_set_at_ms = -1


func _rewrite_held_spool_deadline() -> bool:
	var set_at := _spool_retry_after_set_at_ms
	if not _storage.rewrite_spool_deadline(_scope, _spool_retry_after_ms, set_at):
		return false
	_spool_disk_deadline_ms = _spool_retry_after_ms
	_spool_disk_deadline_set_at_ms = set_at
	return true


## Retry the removal rewrite for settled entries: the mirror still holds
## them (a failed write never mutates it) and _write_spool_record's settled
## filter drops them from what reaches the disk — so the record converges
## as soon as storage recovers instead of waiting for an unrelated write or
## a relaunch.
func _retry_spool_rewrite() -> bool:
	if _spool_wire_epoch_held and _spool_deadline_write_pending:
		if _rewrite_held_spool_deadline():
			_spool_deadline_write_pending = false
		else:
			return false
	if _spool_wire_epoch_held and not _spool_tombstones_owed.is_empty():
		# Held: the owed settlement is a tombstone, and the rewrite below would
		# be refused anyway.
		#
		# ⚠ AND THE LATCH IS RESTORED FIRST. A refused append clears
		# `_spool_drop_appendable` permanently -- that is what makes a torn tail
		# safe -- so retrying the same call against the cleared latch can never
		# succeed, however many dispatch points it reaches. Re-reading the
		# document re-derives appendability from the bytes on disk, and it is
		# also the only thing that distinguishes a transient write failure from
		# a torn one.
		_storage.load_spool(_scope)
		# ⚠ A FULL DOCUMENT CANNOT BE APPENDED TO, EVER. Where the foreign file
		# is already at this client's read limit -- a rollback with lower caps
		# is there immediately -- every append is rejected on size and the
		# reload above changes nothing about the bytes. Removing the settled
		# records discharges the same debt without needing capacity, and is safe
		# for the same reason a tombstone is: it rewrites no name and no epoch,
		# and copies the survivors verbatim.
		if _storage.compact_spool_dropping(_scope, _spool_tombstones_owed):
			_spool_tombstones_owed = []
			var left := 0
			for entry: Dictionary in _spool_record:
				if not _spool_settled.has(entry["event_id"]):
					left += 1
			if left == 0:
				_spool_wire_epoch_held = false
				_write_spool_record(_spool_record)
			return true
		if _storage.append_spool(
			_scope,
			[],
			_spool_tombstones_owed,
			config["spool_max_events"],
			config["spool_max_bytes"]
		):
			_spool_tombstones_owed = []
			# ⚠ AND THE HOLD LIFTS IF THAT WAS THE WHOLE BACKLOG. Where every
			# envelope failed the identity filter, boot queued their ids and left
			# no record and no batches -- so no settlement ever reaches
			# `_write_spool_record`, and the hold would stand for the rest of the
			# session over a document whose contents are now all accounted for.
			# The foreign file is logically empty; replacing it is the same move
			# the last settlement makes on the ordinary path.
			var unsettled := 0
			for entry: Dictionary in _spool_record:
				if not _spool_settled.has(entry["event_id"]):
					unsettled += 1
			if unsettled == 0:
				_spool_wire_epoch_held = false
				_write_spool_record(_spool_record)
			return true
		return false
	if not _spool_rewrite_pending:
		return true
	return _write_spool_record(_spool_record)


## True while envelopes loaded from a previous launch still await re-send.
func _spool_pending() -> bool:
	return not _spool_batches.is_empty()


## Build (once) and return the batch's wire payload. A retained batch keeps
## its payload so retries and the spool always carry the exact envelopes of
## the first attempt (event_id/event_ts survive).
func _ensure_batch_payload(batch: Dictionary) -> Dictionary:
	if batch["payload"] == null:
		var envelopes: Array = []
		for event: Dictionary in batch["events"]:
			envelopes.append(Envelope.build(config, event, _clock.iso_utc()))
		batch["payload"] = {"events": envelopes}
	return batch["payload"]


## Replace the persisted spool with `events` and refresh the mirror from
## what storage actually kept after cap eviction (counted in
## spool_evicted). Every write drops the entries marked settled
## (acknowledged/terminally rejected whose earlier removal rewrite failed),
## so any successful write doubles as the deferred removal; the record also
## carries the current backpressure deadline.
## Only a write that `adds` events may drop older ones for them. Every other one
## finds its events in the file already: a disk that refuses it, for a moment or for
## want of room, keeps the file as it is, and the write stays owed.
func _write_spool_record(events: Array, deadline_only: bool = false, adds: bool = false) -> bool:
	# ⚠ A HELD RECORD IS READ-ONLY FOR THE WHOLE SESSION, not just at boot.
	# save_spool stamps the header with THIS build's epoch, so any later
	# rewrite -- the first accepted chunk, a retry-after landing, or the
	# fallback after append_spool refuses the epoch mismatch -- would restamp
	# a newer build's envelopes down to ours. The next upgrade would then read
	# them as pre-migration and apply rules they were already written under,
	# renaming or dropping customer events that were never legacy. Refusing
	# only the boot rewrite closes one door in a corridor.
	#
	# The cost is bounded and is NOT the backlog: held envelopes still send,
	# and ingest folds a resend on event_id. What this session gives up is
	# durably spooling its OWN new events while a newer build's file is on
	# disk -- which an older build cannot do without lying about who wrote
	# them. The file is left exactly as the newer build wrote it.
	#
	# A held spool is therefore a spool with no writable durable path, and the
	# existing spool-disabled contract applies unchanged: shutdown() over a full
	# queue cannot capture its remnant, so shutdown reports a persistence
	# failure and accounts for the lost remnant before teardown.
	var target := events
	if not _spool_settled.is_empty():
		target = []
		for entry: Dictionary in events:
			if not _spool_settled.has(entry["event_id"]):
				target.append(entry)
	if _spool_wire_epoch_held and deadline_only:
		# ⚠ A DEADLINE IS METADATA, AND METADATA IS NOT PROVENANCE. A retryable
		# response carrying `Retry-After` writes only to persist the new
		# deadline; refusing it means an exit during the deferral leaves the
		# foreign document with its previous deadline -- often none -- and the
		# next launch retries immediately against the server's explicit
		# backpressure. The header is rewritten with the FOREIGN epoch preserved
		# and the records untouched, so nothing is restamped.
		if _rewrite_held_spool_deadline():
			return true
		# ⚠ A FAILED DEADLINE WRITE IS OWED LIKE ANY OTHER. Returning directly
		# skipped `_write_spool_record`'s accounting, and the caller ignores the
		# value -- so a transient failure armed nothing, counted nothing, and an
		# exit during the deferral left the OLD deadline on disk for the next
		# launch to resend against the server's explicit backpressure.
		stats["spool_persist_failed"] += 1
		_spool_deadline_write_pending = true
		return false
	if _spool_wire_epoch_held:
		# ⚠ THE HOLD LASTS AS LONG AS THERE IS SOMETHING TO PROTECT, and no
		# longer. Once every envelope loaded from the foreign document has
		# settled -- acknowledged, or terminally rejected -- no future-version
		# record remains, and holding on protects a file whose contents are all
		# accounted for while refusing this session's own events for the rest of
		# its life. The write below then lands an EMPTY current-epoch record,
		# which is the correct state: the newer build's backlog is gone because
		# it was delivered, not because it was overwritten.
		if not target.is_empty():
			return false
		_spool_wire_epoch_held = false
	var saved: Variant = _storage.save_spool(
		_scope,
		target,
		config["spool_max_events"],
		config["spool_max_bytes"],
		_spool_retry_after_ms,
		_analytics_retry.delivery,
		_spool_retry_after_set_at_ms,
		not adds
	)
	if saved == null:
		stats["spool_persist_failed"] += 1
		if not adds or not _spool_settled.is_empty():
			# What this write was to change is still on disk: settled entries, an
			# old deadline. Keep them marked and retry at the next dispatch point.
			_spool_rewrite_pending = true
		return false
	if target.size() > (saved as Array).size():
		var evicted := target.size() - (saved as Array).size()
		stats["spool_evicted"] += evicted
		# Contract-promised spool diagnostics (docs/configuration.md): cap
		# evictions are entries dropped from the offline spool, reported with
		# their count — spool_overflow, the outbox_overflow sibling. Emitted
		# at this single choke point, each write reports only its own
		# eviction delta, so the append path and the load-time rewrite can
		# never double-count one eviction.
		_diagnose(
			{"scope": "spool", "status": "dropped", "code": "spool_overflow", "count": evicted}
		)
	_spool_record = saved
	_spool_index = {}
	for entry: Dictionary in _spool_record:
		_spool_index[entry["event_id"]] = true
	_spool_settled = {}
	_spool_rewrite_pending = false
	_spool_disk_deadline_ms = _spool_retry_after_ms
	_spool_disk_deadline_set_at_ms = _spool_retry_after_set_at_ms
	_spool_state = {}
	return true


## Append envelopes to the durable spool, skipping any already persisted —
## a batch that fails transiently more than once spools exactly once, and a
## re-loaded spool chunk is never appended again. Returns true when
## everything NEW is durably recorded (vacuously true when nothing new).
## Only a granted actor's envelopes are ever written to disk: denied purges
## the record, and a consent-first unknown client never captured anything.
func _spool_envelopes(envelopes: Array, ordered_remnant: bool = false) -> bool:
	if not config["spool_enabled"] or consent_state != CONSENT_GRANTED:
		return false
	# Fail-closed while a purge of the record is owed: retry it first, and
	# never append to (or resurrect) a record that must be cleared.
	if _spool_purge_pending and not _retry_spool_purge():
		return false
	var fresh := _fresh_spoolable(envelopes)
	if fresh.is_empty():
		return true
	var reordered := _ordered_spool_remnant(envelopes) if ordered_remnant else []
	var written := (
		_write_spool_record(reordered, false, true)
		if not reordered.is_empty()
		else _spool_append_or_rewrite(fresh)
	)
	if not written:
		return false
	# Cap eviction may have discarded some of THESE envelopes: the caps
	# evict oldest-first across the whole record, and once the older entries
	# are gone the eviction reaches into the batch being appended. An
	# envelope from the CURRENT batch that did not survive into the saved
	# record was NOT captured — count only survivors and report failure so a
	# durability-dependent caller (shutdown/persist) does not claim the
	# whole remnant is safe on disk.
	var survivors := 0
	for entry: Dictionary in fresh:
		if _spool_index.has(entry["event_id"]):
			survivors += 1
	stats["spooled"] += survivors
	return survivors == fresh.size()


## A partially evicted remnant can have NEW (missing) entries before retained
## ones. Appending only that prefix would put it after its own terminal end.
## Rewrite the assembled order only for this inversion; ordinary tails append.
func _ordered_spool_remnant(envelopes: Array) -> Array:
	var ids := {}
	var ordered: Array = []
	var saw_new := false
	var inverted := false
	for entry: Dictionary in envelopes:
		var id: String = entry["event_id"]
		if ids.has(id):
			continue
		ids[id] = true
		ordered.append(entry)
		if _spool_index.has(id):
			inverted = inverted or saw_new
		else:
			saw_new = true
	if not inverted:
		return []
	var combined := _spool_record.filter(
		func(e: Dictionary) -> bool: return not ids.has(e.event_id)
	)
	combined.append_array(ordered)
	return combined


## Extend the file rather than replacing it, falling back to the rewrite
## whenever a rewrite is what the state actually needs.
##
## ⚠ THE REWRITE IS NOT A FAILURE PATH, IT IS THE OTHER HALF OF THE FORMAT.
## An append cannot settle a deadline (it lives in the header), cannot drop
## entries an earlier failed removal parked, and cannot merge a foreign
## writer's records — so those states go straight to it. The fast path
## removes only the ordinary case: spooling while nothing is owed.
## Combine the durable mirror and new entries only when a rewrite is needed.
func _spool_append_or_rewrite(fresh: Array) -> bool:
	if _spool_deadline_differs_on_disk() or not _spool_settled.is_empty() or _spool_rewrite_pending:
		return _write_spool_record(_spool_record + fresh, false, true)
	# ⚠ THE ADMISSION IS INCREMENTAL, and that is load-bearing. Re-measuring
	# the whole record to apply the caps costs O(backlog) per append — the
	# cost the format just shed — and reads as a fix because the FILE stopped
	# being rewritten. Measured: the first version of this path cut the total
	# 2.6x and left the ratio at 5.1x, UNCHANGED.
	#
	# ⚠ AND IT WORKS ON A COPY UNTIL THE BYTES LAND. state["live"] aliases
	# _spool_record once a previous append has adopted it, so admitting into
	# it directly mutates the supposedly durable mirror BEFORE either write
	# has succeeded — and when both fail, the ids stay in _spool_index, the
	# retry admits them a second time, and a capped rewrite counts the
	# duplicates against the limit and evicts further distinct envelopes to
	# make room. Shallow-copying two arrays of at most the cap is cheap; the
	# expense this change removed was the serialisation, not the pointers.
	var seed := _spool_state
	var seed_live: Variant = seed.get("live")
	if not (seed_live is Array and (seed_live as Array).size() == _spool_record.size()):
		seed = Storage.spool_state_for(_spool_record)
	var work := {
		"live": (seed["live"] as Array).duplicate(),
		"sizes": (seed["sizes"] as Array).duplicate(),
		"total": seed["total"],
	}
	var dropped := Storage.spool_admit(
		work, fresh, config["spool_max_events"], config["spool_max_bytes"]
	)
	if not _storage.append_spool(
		_scope,
		fresh,
		dropped,
		config["spool_max_events"],
		config["spool_max_bytes"],
		_analytics_retry.delivery
	):
		# Nothing was adopted, so the mirror still describes what is on disk
		# and the rewrite starts from an honest view.
		return _write_spool_record(_spool_record + fresh, false, true)
	_spool_state = work
	_spool_record = work["live"]
	# ⚠ ADD FIRST, THEN ERASE. A member of THIS batch can be evicted on
	# arrival — the caps evict oldest-first across the whole record, and once
	# the older entries are gone the eviction reaches into the batch being
	# appended. Erasing first re-admits exactly those and reports them
	# captured: the same "evicted on arrival" blind spot the file format had,
	# wearing the index as clothes. The suite caught it.
	for entry: Dictionary in fresh:
		_spool_index[entry["event_id"]] = true
	for id: Variant in dropped:
		_spool_index.erase(id)
	if not dropped.is_empty():
		stats["spool_evicted"] += dropped.size()
		_diagnose(
			{
				"scope": "spool",
				"status": "dropped",
				"code": "spool_overflow",
				"count": dropped.size(),
			}
		)
	return true


## Whether the header on disk states a different deadline from the one this
## client would write now.
##
## ⚠ COMPARING THE TWO FIELDS IS NOT THE SAME QUESTION. Boot deliberately
## does not adopt a stored deadline when the spool loaded empty, and it left
## BOTH fields at -1 — so the equality read as "the disk already says what we
## want" while the file still carried a future deadline in its header. An
## append then kept that header, and after a relaunch the loader deferred the
## newly appended entries under it, for up to the 24-hour clamp. The
## on-disk value is tracked as itself.
func _spool_deadline_differs_on_disk() -> bool:
	return (
		_spool_disk_deadline_ms != _spool_retry_after_ms
		or _spool_disk_deadline_set_at_ms != _spool_retry_after_set_at_ms
	)


## Ack-based removal: once the server acknowledged a batch (2xx) — or the
## batch was terminally rejected — its envelopes leave the persisted spool,
## keyed by their stable event_id. Returns how many entries the batch
## settled. When the rewrite fails the mirror keeps the entries marked
## settled and the removal stays pending (retried at the next dispatch
## point; any later successful write settles it via the filter); should the
## app relaunch first, the re-sent envelopes are de-duplicated by the
## ingest service on event_id — but convergence does not depend on that.
func _clear_spooled_batch(batch: Dictionary) -> int:
	if _spool_index.is_empty():
		return 0
	var payload: Variant = batch.get("payload")
	if not (payload is Dictionary) or not ((payload as Dictionary).get("events") is Array):
		return 0
	var count := 0
	var settled_now: Array = []
	for entry: Variant in (payload as Dictionary)["events"]:
		if entry is Dictionary:
			var event_id: Variant = (entry as Dictionary).get("event_id")
			if event_id is String and _spool_index.has(event_id):
				if not _spool_settled.has(event_id):
					settled_now.append(event_id)
				_spool_settled[event_id] = true
				count += 1
	if count == 0:
		return 0
	if _spool_wire_epoch_held:
		# ⚠ WHILE HELD, SETTLE BY TOMBSTONE. A rewrite is refused here (it would
		# restamp the newer build's envelopes), but the settlement still has to
		# reach the disk: a foreign spool spanning several batches otherwise
		# keeps every settled id in memory only, and an exit before the rest
		# settle re-sends an acknowledged batch and re-fails a terminally
		# rejected one on the next launch. A `drop` record carries no event and
		# no name and does not touch the header, so it is safe on a document
		# this build must not otherwise extend.
		# ⚠ ONLY WHAT SETTLED IN THIS CALL. Appending every settled id each time
		# writes a tombstone the file already carries -- the record grows without
		# recording anything, and the cap it is bounded by counts the duplicates.
		var unsettled := 0
		for entry: Dictionary in _spool_record:
			if not _spool_settled.has(entry["event_id"]):
				unsettled += 1
		var ids := settled_now.duplicate()
		for owed_id: String in _spool_tombstones_owed:
			if not ids.has(owed_id):
				ids.append(owed_id)
		_spool_tombstones_owed = []
		if not ids.is_empty():
			if not _storage.append_spool(
				_scope, [], ids, config["spool_max_events"], config["spool_max_bytes"]
			):
				# ⚠ A REFUSED TOMBSTONE IS RETRIED AS A TOMBSTONE, not as a
				# rewrite. Arming `_spool_rewrite_pending` alone does not make
				# the settlement durable: `_retry_spool_rewrite` goes through
				# `_write_spool_record`, which refuses while any unsettled
				# foreign envelope remains -- so every dispatch-point retry is
				# refused until the WHOLE backlog settles, and an exit before
				# that replays the acknowledged batch. The ids are kept and
				# re-appended instead.
				for owed_id: String in ids:
					if not _spool_tombstones_owed.has(owed_id):
						_spool_tombstones_owed.append(owed_id)
		if unsettled > 0:
			return count
		# ⚠ AND THE LAST SETTLEMENT FALLS THROUGH. With nothing unsettled left,
		# no future-version envelope remains to protect, so the write below
		# releases the hold and lands an empty current-epoch record. Returning
		# here left the hold armed for the rest of the session on the ORDINARY
		# path -- the unit test released it by calling `_write_spool_record`
		# directly, which production never does.
	_write_spool_record(_spool_record)
	return count


## The subset of `envelopes` not yet in the durable spool: well-formed
## (non-empty String event_id), not already persisted, de-duplicated within
## the batch. Shared by the append and by the shutdown remnant check.
func _fresh_spoolable(envelopes: Array) -> Array:
	var fresh: Array = []
	var seen := {}
	for entry: Variant in envelopes:
		if not (entry is Dictionary):
			continue
		var event_id: Variant = (entry as Dictionary).get("event_id")
		if not (event_id is String) or event_id == "":
			continue
		if _spool_index.has(event_id) or seen.has(event_id):
			continue
		seen[event_id] = true
		fresh.append(entry)
	return fresh


## Persist every not-yet-acknowledged envelope: the retained/in-flight
## batch and the queued events (loaded spool chunks are already persisted;
## the append de-duplicates by event_id either way). Returns true only when
## the whole undelivered remnant is DURABLY recorded — a backend that
## cannot persist right now, or a remnant partially evicted by the caps,
## does not qualify. A remnant that is ALREADY entirely durable — loaded
## spool chunks, envelopes captured by an earlier persist() — needs no new
## write, so it reports safe without probing the backend. Captured flush IDs
## restrict a partial snapshot; shutdown captures the whole remnant.
func _spool_undelivered(captured_ids: Dictionary = {}) -> bool:
	if not config["spool_enabled"] or consent_state != CONSENT_GRANTED:
		return false
	var envelopes: Array = []
	if _in_flight_batch != null:
		_ensure_batch_payload(_in_flight_batch)
		envelopes.append_array((_in_flight_batch["payload"] as Dictionary)["events"])
	for event: Dictionary in _queue:
		envelopes.append(Envelope.build(config, event, _clock.iso_utc()))
	if not captured_ids.is_empty():
		envelopes = envelopes.filter(
			func(event: Dictionary) -> bool: return captured_ids.has(event["event_id"])
		)
	if _fresh_spoolable(envelopes).is_empty():
		return true
	if not _storage.durable_backend_available():
		return false
	return _spool_envelopes(envelopes, true)


# ── diagnostics ─────────────────────────────────────────────────────────────


## Boot issues latch immediately but defer host delivery until facade adoption.
func _diagnose_at_boot(issue: Dictionary) -> void:
	var status := str(issue.get("status", ""))
	var code := str(issue.get("code", ""))
	stats["last_event_issue"] = (status + ":" + code) if code != "" else status
	_pending_init_issues.append(issue)


func _diagnose(issue: Dictionary, platform_log: bool = true) -> void:
	issue = _observability.redact(issue)
	var status := str(issue.get("status", ""))
	var code := str(issue.get("code", ""))
	stats["last_event_issue"] = (status + ":" + code) if code != "" else status
	_observability.emit(self, issue, platform_log)


## Invoke a host-facing callable: queued for main-thread delivery when the
## threaded runtime installed a marshal seam, inline otherwise.
func _invoke_host(bound: Callable) -> void:
	if _host_marshal is Callable:
		(_host_marshal as Callable).call(bound)
	else:
		bound.call()


static func _result(error: String) -> Dictionary:
	return {"ok": error == "", "error": error}


func _last_error_or(fallback: String) -> String:
	return stats["last_error"] if stats["last_error"] != "" else fallback
