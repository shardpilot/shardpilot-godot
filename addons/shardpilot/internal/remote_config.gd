extends RefCounted
## INTERNAL — not public API (SemVer excluded).
##
## Remote-config fetch client: GETs the published configuration for this
## (workspace, environment, client) scope and serves typed values to game
## code, with a durable ETag last-known-good cache so a restart or an offline
## launch still gets the previously fetched configuration. Explicit fetch
## only, available in every consent state. Unknown and both denials omit
## client identity; Granted carries it in a header. The two route segments
## are workspace/environment keys. Queued requests recheck consent and denial history at dispatch.
## Auth is the publishable_key ONLY; an ingest JWT cannot authenticate it.
##
## Fetch semantics (one fetch = one HTTP GET, decided by apply_response —
## behavioral reference shardpilot-defold v0.9.1 remote_config.lua):
##   * 200 with a JSON object body — fresh values served, cache overwritten
##     (body + response ETag + freshness stamp).
##   * 304 Not Modified — the cached snapshot is served (from_cache) and the
##     record's freshness stamp is renewed (subject to the install-ordering
##     rules below).
##   * transient (offline/timeout/408/429/5xx/malformed body/over-cap body) —
##     the cached snapshot is served from_cache with `error` carrying the
##     reason; with no usable cache the fetch fails.
##   * terminal 3xx/4xx (except valid 304, 408 and 429) — close this scope:
##     getters serve host defaults and retained cache cannot serve until an
##     explicit 200/304 or a new session. Ordinary durable records are kept.
##   * exact 404 remote_config_not_published — also clear the captured cache;
##     failed durable clears are diagnosed and retried at the next fetch.
##
## Two ADOPTED sanctioned deltas over the defold reference (the go/unreal
## side; do NOT back-propagate):
##   * 1 MiB response-body cap: the transport driver truncates the
##     body at read time (chunked read, aborted past the cap); a truncated
##     200 classifies as the transient malformed class (serve cache) — go
##     parity: over-cap rides `malformed_response`. Non-200 statuses classify
##     by STATUS alone, so a truncated 401 still fails closed.
##   * 429 Retry-After cooldown: delta seconds or HTTP-date, floored at
##     1 s (absent/malformed reads as the floor), clamped at 24 h, in-memory
##     only, monotone, sequence-fenced (a stale 429 settling after a newer
##     authoritative outcome cannot arm it), and scoped per identity — the
##     window paces only the scope whose fetch the server backpressured. A
##     fetch inside its scope's window does not touch the network: it
##     returns the cache-served transient_429 outcome, indistinguishable
##     from a live 429. A 429 never SETTLES a sequence; it only paces the
##     next fetch.
##
## Sequence fence: requests are numbered; only AUTHORITATIVE outcomes (fresh
## 200, 304 revalidation, unauthorized, permanent error) settle a scope's
## fence, per scope, never reset. Transients never fence. Typed getters never
## fail: default on missing key AND type mismatch; the durable cache is
## preloaded at construction so getters work before any fetch; the snapshot
## is last-served-wins (identity rotation does not clear it — the next fetch
## replaces it).

const Clock := preload("res://addons/shardpilot/internal/clock.gd")
const Storage := preload("res://addons/shardpilot/internal/storage.gd")
const Transport := preload("res://addons/shardpilot/internal/transport.gd")
const ConfigError := preload("res://addons/shardpilot/internal/remote_config_error.gd")

## Response-body cap: larger bodies classify the fetch transient
## (serve cache). Enforced during the transport driver's chunked body read
## (aborted past the cap), never after full buffering; the constant here is
## the contract value the driver's truncation implements.
const BODY_CAP_BYTES := 1048576

## 429 Retry-After cooldown bounds: delta/date parse, floored and
## clamped, in-memory only, sequence-fenced. A 429 never settles a sequence;
## it only paces the next fetch.
const RETRY_AFTER_FLOOR_SECONDS := 1
const RETRY_AFTER_CLAMP_SECONDS := 86400

## Route prefix; every scope segment is percent-escaped (RFC 3986 unreserved
## set, injective) so an identifier containing "/", "%", or spaces cannot
## smuggle extra path segments into the fetch URL.
const ROUTE_PREFIX := "/config/v1/"

## Joins escaped scope components. No escaped component can contain it (0x1F
## is outside the unreserved set and escapes to %1F), so two distinct
## (workspace, environment, client, url) tuples can never collide into one
## scope string.
const SCOPE_SEPARATOR := "\u001F"

var _config: Dictionary
var _storage: Storage
var _clock: Clock
var _transport: Transport
## Returns the CURRENT client id (the SDK-managed anonymous id). Read at
## every fetch (and cache read) rather than captured once, so a later
## set_anonymous_id naturally invalidates the cache through the scope check.
var _identity: Callable
var _consent_granted: Callable
var _denial_epoch := 0
## Host-callback delivery seam (threaded runtime marshals to main thread).
var _host_invoke: Variant = null
## Diagnostics reporter (the client core's _diagnose).
var _diagnose_hook: Variant = null

## Getter snapshot (last served values/version) — deep copies, so a callback
## that mutates its result can never corrupt what later getters read.
var _values: Variant = null
var _version: Variant = null
## In-process cache record {scope, etag, body, fetched_at_ms}. Updated even
## when the durable write fails, so a later offline fetch falls back to the
## FRESHEST served configuration rather than reviving an older on-disk
## record.
var _cache: Variant = null

## Per-scope sequence fence: requests are numbered, `_settled` maps a scope
## to the highest sequence whose AUTHORITATIVE outcome landed for it. Kept
## per scope — never reset — so rotating identities can neither leak one
## scope's fence into another nor forget a scope's history on re-entry.
var _fetch_seq := 0
var _settled: Dictionary = {}
## Closure and owed clears are process-local and belong to a fetch scope.
var _closed: Dictionary = {}
var _clear_owed: Dictionary = {}

## Cooldown deadlines (epoch ms), keyed by scope like the sequence
## fence — the window belongs to the identity whose fetch the server
## backpressured (one instance-wide deadline let a previous
## identity's 429 short-circuit a rotated identity's fetches from cache for
## up to the 24h clamp although the server never backpressured that scope;
## and a rotation BACK inside the window must still honor the original
## instruction, which clear-on-rotation would forget). Monotone per scope:
## a new 429 can only extend its scope's deadline; never persisted; expires
## only by time.
var _cooldowns: Dictionary = {}


func _init(config: Dictionary, deps: Dictionary) -> void:
	_config = config
	_storage = deps["storage"]
	_clock = deps["clock"]
	_transport = deps["transport"]
	if _transport.has_method("set_clock"):
		_transport.set_clock(_clock)
	_identity = deps["identity"]
	_consent_granted = deps["consent_granted"]
	if deps.get("host_invoke") is Callable:
		_host_invoke = deps["host_invoke"]
	if deps.get("diagnose") is Callable:
		_diagnose_hook = deps["diagnose"]
	# Serve the persisted last-known-good snapshot immediately: getters work
	# before (and without) any fetch when a cache for this exact scope exists.
	var client_id := _client_id()
	if client_id != "":
		var cache: Variant = _load_cache(client_id if _consent_granted.call() else "")
		if cache is Dictionary:
			var parsed: Variant = parse_config_body((cache as Dictionary)["body"])
			if parsed is Dictionary:
				_cache = cache
				_adopt_snapshot(parsed)


## A denial retires queued identities even if consent is granted again before dispatch.
func retire_queued_identities() -> void:
	_denial_epoch += 1


## Step the RC transport one bounded slice (driven from the client's pump).
func pump() -> void:
	_transport.pump()


# ── URL + scope building ────────────────────────────────────────────────────


## Percent-escape everything outside the RFC 3986 unreserved set, at the
## UTF-8 byte level. Injective: every escaped byte has exactly one spelling
## ("%" itself included), so two distinct raw strings can never escape to
## the same output.
static func escape_segment(value: String) -> String:
	var out := ""
	for byte in value.to_utf8_buffer():
		var unreserved := (
			(byte >= 0x41 and byte <= 0x5A)
			or (byte >= 0x61 and byte <= 0x7A)
			or (byte >= 0x30 and byte <= 0x39)
			or byte == 0x2D
			or byte == 0x2E
			or byte == 0x5F
			or byte == 0x7E
		)
		if unreserved:
			out += char(byte)
		else:
			out += "%%%02X" % byte
	return out


static func build_url(base_url: String, workspace_id: String, environment_id: String) -> String:
	return (
		base_url.rstrip("/")
		+ ROUTE_PREFIX
		+ escape_segment(workspace_id)
		+ "/"
		+ escape_segment(environment_id)
	)


## Scope string for the cache stamp: escaped components joined with a
## separator no escaped component can contain. The base URL is re-trimmed so
## equivalent spellings of the same endpoint never produce distinct scopes.
static func build_scope(
	workspace_id: String, environment_id: String, client_id: String, base_url: String
) -> String:
	return (
		escape_segment(workspace_id)
		+ SCOPE_SEPARATOR
		+ escape_segment(environment_id)
		+ SCOPE_SEPARATOR
		+ escape_segment(client_id)
		+ SCOPE_SEPARATOR
		+ base_url.rstrip("/")
	)


# ── body parsing ────────────────────────────────────────────────────────────


## Parse a configuration body end-to-end. The endpoint answers
## `{ "version": <number>, "values": { key: value } }`. A body whose `values`
## member is absent or not a keyed object (array, string, number, boolean,
## null) is MALFORMED — serving it would expose wrapper fields as
## configuration. Returns {values, version} or null.
##
## The defold reference needs a body-text scan here because its decoder
## cannot tell {} from []; Godot's JSON parser preserves exact types
## (Dictionary vs Array vs null), so the same semantics need no text scan.
## Never throws.
static func parse_config_body(body: Variant) -> Variant:
	if not (body is String) or body == "":
		return null
	var json := JSON.new()
	if json.parse(body) != OK:
		return null
	if not (json.data is Dictionary):
		return null
	var decoded := json.data as Dictionary
	if not (decoded.get("values") is Dictionary):
		return null
	# The published version is wrapper metadata, read only here.
	var version: Variant = null
	if decoded.get("version") is float or decoded.get("version") is int:
		version = decoded["version"]
	return {"values": decoded["values"], "version": version}


# ── fetch-outcome classification (pure; tests drive every branch) ───────────


## Serve the cached snapshot for a transient failure, or fail when no usable
## cache exists. A served snapshot is still ok:true — the game has usable
## configuration — with from_cache and `error` carrying why the network
## could not refresh it.
static func serve_cache_or_fail(cache: Variant, error_code: String) -> Dictionary:
	if cache is Dictionary:
		var parsed: Variant = parse_config_body((cache as Dictionary)["body"])
		if parsed is Dictionary:
			return {
				"ok": true,
				"from_cache": true,
				"values": (parsed as Dictionary)["values"],
				"version": (parsed as Dictionary)["version"],
				"error": error_code,
			}
	return {"ok": false, "from_cache": false, "values": null, "version": null, "error": error_code}


## Decide one fetch outcome from the transport response and the cached
## snapshot. Pure (no IO, no state). Returns:
##   result            — the {ok, from_cache, values, version, error} outcome
##   new_cache         — non-null means "persist this record"; exists only
##                       for a fresh 200, so no failure and no cache-served
##                       outcome ever disturbs the last-known-good record
##   authoritative     — outcomes that settle the request fence (fresh 200,
##                       304 revalidation, unauthorized, permanent error)
##   revalidated_cache — non-null exactly for a successful 304 revalidation:
##                       the cached record with its freshness stamp renewed
static func apply_response(cache: Variant, response: Dictionary, now_ms: int) -> Dictionary:
	var status := int(response.get("status", 0))
	var out := {
		"result": {},
		"new_cache": null,
		"authoritative": false,
		"revalidated_cache": null,
		"terminal": false,
		"not_published": false
	}

	if status == 200:
		# A 200 is the only outcome that needs its body: a truncated read
		# (the over-cap abort) or an unparseable body is the
		# transient malformed class. Every non-200 below classifies by
		# STATUS alone, so a truncated 401 still fails closed.
		var body := str(response.get("body", ""))
		var over_cap: bool = (
			response.get("truncated", false) == true
			or body.to_utf8_buffer().size() > BODY_CAP_BYTES
		)
		if not over_cap:
			var parsed: Variant = parse_config_body(body)
			if parsed is Dictionary:
				out["result"] = {
					"ok": true,
					"from_cache": false,
					"values": (parsed as Dictionary)["values"],
					"version": (parsed as Dictionary)["version"],
					"error": "",
				}
				out["new_cache"] = {
					"etag": _response_etag(response),
					"body": body,
					"fetched_at_ms": now_ms,
				}
				out["authoritative"] = true
				return out
		out["result"] = serve_cache_or_fail(cache, "malformed_response")
		return out

	if status == 304 and cache is Dictionary:
		var cached: Variant = parse_config_body((cache as Dictionary)["body"])
		if cached is Dictionary:
			# A successful revalidation is authoritative: the endpoint just
			# confirmed the cached ETag as CURRENT, so an older in-flight
			# response must not overwrite it afterwards. The body is
			# unchanged (a 304 carries none); only the freshness stamp is
			# renewed.
			out["result"] = {
				"ok": true,
				"from_cache": true,
				"values": (cached as Dictionary)["values"],
				"version": (cached as Dictionary)["version"],
				"error": "",
			}
			out["authoritative"] = true
			out["revalidated_cache"] = {
				"etag": (cache as Dictionary)["etag"],
				"body": (cache as Dictionary)["body"],
				"fetched_at_ms": now_ms,
			}
			return out
		# The revalidated cache turned out unreadable: nothing left to serve
		# (a 304 carries no body) — fail rather than re-serving the very
		# cache that just failed to decode.
		out["result"] = serve_cache_or_fail(null, "cache_unreadable_after_304")
		return out

	if status == 401 or status == 403:
		# Authoritative "this key may not read this configuration", not a
		# transient outage: serving the cached snapshot would keep a revoked
		# or wrong key supplied with configuration indefinitely. Fail closed;
		# the cache file is kept untouched but never served for this outcome.
		out["result"] = {
			"ok": false,
			"from_cache": false,
			"values": null,
			"version": null,
			"error": "unauthorized"
		}
		out["authoritative"] = true
		out["terminal"] = true
		return out

	# The cache fallback is reserved for failures a retry can plausibly fix.
	# Any other status — a 404 for a removed environment, an unexpected 3xx
	# (a 304 with no cache to revalidate included), other 4xx — is an
	# authoritative "this configuration is not being served here": the fetch
	# closes the served scope rather than keeping its getter snapshot available.
	var reason := ""
	if status == 0:
		reason = "http_0"
	elif status == 408:
		reason = "transient_408"
	elif status == 429:
		reason = "transient_429"
	elif status >= 500:
		reason = "transient_%d" % status
	else:
		out["result"] = {
			"ok": false,
			"from_cache": false,
			"values": null,
			"version": null,
			"error": "http_%d" % status,
		}
		out["authoritative"] = true
		out["terminal"] = status >= 300 and status < 500
		out["not_published"] = ConfigError.is_not_published(response)
		return out
	out["result"] = serve_cache_or_fail(cache, reason)
	return out


static func _response_etag(response: Dictionary) -> String:
	var headers: Dictionary = response.get("headers", {})
	for key: Variant in headers:
		if key is String and (key as String).to_lower() == "etag":
			if headers[key] is String and headers[key] != "":
				return headers[key]
	return ""


# ── fetch ───────────────────────────────────────────────────────────────────


## Fetch the configuration. `callback(result)` receives {ok, from_cache,
## values, version, error}; delivered through the host-invoke seam (main
## thread on the threaded runtime). A successful result (fresh OR cached)
## also updates the getter snapshot; a terminal result closes the served scope.
## Returns {ok:true} when the request was dispatched, or {ok:false, error}
## — with the callback already informed — when it could not be.
func fetch(callback: Variant) -> Dictionary:
	for owed_scope: String in _clear_owed.keys():
		_try_clear(owed_scope)
	var client_id := _client_id()
	if client_id == "":
		var failed := {
			"ok": false,
			"from_cache": false,
			"values": null,
			"version": null,
			"error": "client_id_unavailable",
		}
		_finish(callback, failed)
		return {"ok": false, "error": "client_id_unavailable"}
	if not _consent_granted.call():
		client_id = ""
	_fetch_seq += 1
	var seq := _fetch_seq
	# A queued fetch may lose identity after a denial; a later grant cannot add it.
	var scope_key := _scope_for(client_id)
	var cache: Variant = _load_cache(client_id)
	var cooldown_until := int(_cooldowns.get(scope_key, -1))
	if cooldown_until >= 0 and _clock.ticks_ms() < cooldown_until:
		# Inside THIS scope's 429 cooldown an explicit fetch does
		# not touch the network — the outcome is the cache-served
		# transient_429, by design indistinguishable from a live 429 (go
		# parity). Another scope's window never applies.
		var served := serve_cache_or_fail(
			null if _closed.has(scope_key) else cache, "transient_429"
		)
		_install(seq, served, null, scope_key, false, cache, null)
		_finish(callback, served)
		return {"ok": false, "error": "transient_429"}
	var headers := {
		"Authorization": "Bearer " + str(_config.get("publishable_key", "")),
		"X-ShardPilot-SDK": Transport.SDK_IDENTITY,
	}
	_apply_identity_header(headers, client_id)
	if cache is Dictionary and (cache as Dictionary)["etag"] != "":
		headers["If-None-Match"] = (cache as Dictionary)["etag"]
	var request := {
		"url":
		build_url(
			str(_config["app_url"]), str(_config["workspace_id"]), str(_config["environment_id"])
		),
		"method": "GET",
		"headers": headers,
		"body": "",
		"timeout_seconds": float(_config.get("http_timeout_seconds", 15.0)),
	}
	var context := {
		"client_id": client_id, "denial_epoch": _denial_epoch, "scope": scope_key, "cache": cache
	}
	_transport.request(
		request, _on_response.bind(seq, context, callback), _prepare_dispatch.bind(request, context)
	)
	return {"ok": true, "error": ""}


func _prepare_dispatch(request: Dictionary, context: Dictionary) -> void:
	if not _consent_granted.call() or context["denial_epoch"] != _denial_epoch:
		context["client_id"] = ""
	var client_id: String = context["client_id"]
	context["scope"] = _scope_for(client_id)
	context["cache"] = _load_cache(client_id)
	request["url"] = build_url(
		str(_config["app_url"]), str(_config["workspace_id"]), str(_config["environment_id"])
	)
	_apply_identity_header(request["headers"], client_id)
	request["headers"].erase("If-None-Match")
	var cache: Variant = context["cache"]
	if cache is Dictionary and (cache as Dictionary)["etag"] != "":
		request["headers"]["If-None-Match"] = (cache as Dictionary)["etag"]


## Validate one complete field value: edges are visible/obs-text bytes;
## interior SP is preserved. ASCII controls are never valid identity bytes.
static func valid_header_identity(value: PackedByteArray) -> bool:
	if value.is_empty():
		return false
	for index: int in range(value.size()):
		var byte: int = value[index]
		var edge := index == 0 or index == value.size() - 1
		var minimum := 0x21 if edge else 0x20
		if byte < minimum or byte == 0x7F:
			return false
	return true


static func _apply_identity_header(headers: Dictionary, client_id: String) -> void:
	headers.erase("X-ShardPilot-Anonymous-Id")
	if valid_header_identity(client_id.to_utf8_buffer()):
		headers["X-ShardPilot-Anonymous-Id"] = client_id


func _on_response(response: Dictionary, seq: int, context: Dictionary, callback: Variant) -> void:
	var scope_key: String = context["scope"]
	var cache: Variant = context["cache"]
	var outcome := apply_response(cache, response, _clock.unix_ms())
	var current_answer := _scope_is_current(scope_key) and seq > int(_settled.get(scope_key, 0))
	if (
		_closed.has(scope_key)
		and not (current_answer and outcome["authoritative"] and outcome["result"]["ok"])
	):
		var reason: String = outcome["result"]["error"]
		outcome["result"] = serve_cache_or_fail(
			null, reason if reason != "" else "remote_config_closed"
		)
	if (
		int(response.get("status", 0)) == 429
		and _scope_is_current(scope_key)
		and seq > int(_settled.get(scope_key, 0))
	):
		# The cooldown is fenced exactly like installs: by the per-scope
		# sequence — a stale 429 arriving AFTER a newer fetch settled an
		# authoritative outcome is an outdated backpressure instruction —
		# AND by the current scope: a 429 for a scope the
		# identity has rotated away from is another client id's
		# backpressure; arming it would suppress the new scope's fetches
		# for a window the server never asked of it.
		_arm_cooldown(scope_key, int(response.get("retry_after_seconds", -1)))
	_install(
		seq,
		outcome["result"],
		outcome["new_cache"],
		scope_key,
		outcome["authoritative"],
		cache,
		outcome["revalidated_cache"],
		outcome["terminal"],
		outcome["not_published"]
	)
	_finish(callback, outcome["result"])


## Arming: digits-only seconds (parsed upstream by the transport),
## absent/malformed reads as the floor, clamped at 24 h, monotone per scope
## (a shorter later value never lowers that scope's armed deadline).
## In-memory only.
func _arm_cooldown(scope_key: String, retry_after_seconds: int) -> void:
	var seconds := retry_after_seconds
	if seconds < RETRY_AFTER_FLOOR_SECONDS:
		seconds = RETRY_AFTER_FLOOR_SECONDS
	if seconds > RETRY_AFTER_CLAMP_SECONDS:
		seconds = RETRY_AFTER_CLAMP_SECONDS
	var deadline := _clock.ticks_ms() + seconds * 1000
	if deadline > int(_cooldowns.get(scope_key, -1)):
		_cooldowns[scope_key] = deadline


# ── install (fence + cache + getter snapshot) ───────────────────────────────


## Settle an authoritative fetch outcome and, when it may, install it: the
## in-process cache record, the durable copy (best-effort), and the getter
## snapshot. Gates, in order: the scope must still be current (checked
## BEFORE anything settles — a rotated identity's response is another
## client's configuration; anonymous dispatches remain valid across grants); the
## per-scope sequence fence (an outcome older than the newest settled one is
## dropped); only authoritative outcomes settle; a fresh 200 or a 304
## revalidation installs, while a cache-served outcome installs only by
## ADOPTION — when the record it served is FRESHER than what this instance
## holds (adopting an older captured record could roll back a fresher body
## installed while the response was in flight).
func _install(
	seq: int,
	result: Dictionary,
	new_cache: Variant,
	scope_key: String,
	authoritative: bool,
	served_cache: Variant,
	revalidated_cache: Variant,
	terminal: bool = false,
	not_published: bool = false
) -> void:
	if not _scope_is_current(scope_key):
		return
	if seq <= int(_settled.get(scope_key, 0)):
		return
	if authoritative:
		_settled[scope_key] = seq
	if terminal:
		_closed[scope_key] = true
		_values = null
		_version = null
		if not_published:
			if (
				_cache is Dictionary
				and _cache["scope"] == scope_key
				and (
					served_cache is Dictionary
					and _cache["fetched_at_ms"] <= served_cache["fetched_at_ms"]
				)
			):
				_cache = null
			_clear_owed[scope_key] = {"record": served_cache, "reported": false}
			_try_clear(scope_key)
		return
	if not result["ok"] or (not authoritative and _closed.has(scope_key)):
		return
	if authoritative:
		_closed.erase(scope_key)
		_clear_owed.erase(scope_key)
	var record: Variant = new_cache if new_cache != null else revalidated_cache
	var durable: Variant = _durable_record(scope_key) if record != null else null
	if (
		revalidated_cache != null
		and durable is Dictionary
		and served_cache is Dictionary
		and (durable as Dictionary)["body"] != (revalidated_cache as Dictionary)["body"]
		and (
			(durable as Dictionary)["fetched_at_ms"] > (served_cache as Dictionary)["fetched_at_ms"]
		)
	):
		# A 304 validates the captured body at SERVER handling time: a
		# DIFFERENT body persisted by another same-app writer after this
		# fetch captured its record may reflect a newer server state — the
		# two cannot be ordered from here. Renewing the stamp over it could
		# roll the durable configuration back, so the renewal is skipped
		# (the revalidated values are still served to this fetch's caller).
		record = null
	if record is Dictionary:
		_install_record(record, scope_key, served_cache, durable, new_cache != null)
	elif (
		served_cache is Dictionary
		and (
			not (_cache is Dictionary)
			or (_cache as Dictionary)["scope"] != scope_key
			or (
				(served_cache as Dictionary)["fetched_at_ms"]
				> (_cache as Dictionary)["fetched_at_ms"]
			)
			or (
				_values == null
				and served_cache["fetched_at_ms"] == _cache["fetched_at_ms"]
				and served_cache["body"] == _cache["body"]
			)
		)
	):
		# Adoption: the served record was discovered at fetch time (written
		# by an earlier launch) and is fresher than anything held, or restores
		# this open scope's identical record after another scope closed getters.
		_cache = served_cache
	elif revalidated_cache == null and new_cache == null:
		return
	# A cache-write diagnostic may reenter fetch and settle a newer answer.
	if seq < int(_settled.get(scope_key, 0)) or _closed.has(scope_key):
		return
	_adopt_snapshot({"values": result["values"], "version": result["version"]})


## Clear only the captured record, never a newer or foreign same-app writer.
## The owed operation survives a failed write until a later fetch can retry.
func _try_clear(scope_key: String) -> void:
	var debt: Dictionary = _clear_owed[scope_key]
	var captured: Variant = debt["record"]
	# Availability shadows cannot prove what a sibling currently has on disk.
	var durable: Variant = _storage.read_record(_client_scope(), Storage.RECORD_REMOTE_CONFIG)
	if (
		durable == null
		and _storage.record_file_exists(_client_scope(), Storage.RECORD_REMOTE_CONFIG)
	):
		_report_clear_failed(debt)
		return
	if (
		not (durable is Dictionary)
		or not (durable.get("scope") is String)
		or durable["scope"] != scope_key
		or not (captured is Dictionary)
		or not (durable.get("fetched_at_ms") is int or durable.get("fetched_at_ms") is float)
		or (durable["fetched_at_ms"] > captured["fetched_at_ms"])
	):
		_clear_owed.erase(scope_key)
		return
	if _storage.clear_remote_config(_client_scope()):
		_clear_owed.erase(scope_key)
	else:
		_report_clear_failed(debt)


func _report_clear_failed(debt: Dictionary) -> void:
	if not debt["reported"]:
		# Mark before invoking the host: a diagnostic-triggered fetch may retry.
		debt["reported"] = true
		_report("cache_clear_failed")


## Persist one installing record: the in-process copy is updated even when
## the durable write fails (the freshest served configuration stays the
## offline fallback for this process), and a failed durable write clears a
## STALE durable record so a restart cannot revive rolled-back values over
## the configuration just served.
func _install_record(
	record: Dictionary, scope_key: String, served_cache: Variant, durable: Variant, fresh_200: bool
) -> void:
	record["scope"] = scope_key
	# Stamped with the wall clock alone, a backward clock jump could rank
	# this record below the very records it supersedes; raise the stamp
	# above them first (only the relative order of stamps matters).
	var floor_ms := 0
	if served_cache is Dictionary:
		floor_ms = maxi(floor_ms, int((served_cache as Dictionary)["fetched_at_ms"]))
	if _cache is Dictionary and (_cache as Dictionary)["scope"] == scope_key:
		floor_ms = maxi(floor_ms, int((_cache as Dictionary)["fetched_at_ms"]))
	if durable is Dictionary:
		floor_ms = maxi(floor_ms, int((durable as Dictionary)["fetched_at_ms"]))
	if int(record["fetched_at_ms"]) <= floor_ms:
		record["fetched_at_ms"] = floor_ms + 1
	_cache = record
	if not _storage.save_remote_config(_client_scope(), record):
		# The stale durable record this fetch captured may still be on disk,
		# and a restart would revive it OVER the configuration just served.
		# Clear it (best-effort) — but only a record no fresher than the one
		# this fetch captured (a FRESHER record is another writer's newest
		# configuration), and after a revalidation a durable record carrying
		# the SAME body needs no clearing (only its stamp is stale; trading
		# the just-confirmed body for a tombstone would be worse).
		durable = _durable_record(scope_key)
		if (
			durable is Dictionary
			and served_cache is Dictionary
			and (
				(durable as Dictionary)["fetched_at_ms"]
				<= (served_cache as Dictionary)["fetched_at_ms"]
			)
			and (fresh_200 or (durable as Dictionary)["body"] != record["body"])
		):
			_storage.clear_remote_config(_client_scope())
		_report("cache_persist_failed")


## Getter-snapshot adoption: deep copies, so game code mutating a returned
## container can never corrupt what later getters read.
func _adopt_snapshot(parsed: Dictionary) -> void:
	_values = (parsed["values"] as Dictionary).duplicate(true)
	_version = parsed["version"]


# ── cache plumbing ──────────────────────────────────────────────────────────


func _client_id() -> String:
	var value: Variant = _identity.call()
	if value is String:
		return value
	return ""


func _scope_for(client_id: String) -> String:
	return build_scope(
		str(_config["workspace_id"]),
		str(_config["environment_id"]),
		client_id,
		str(_config["app_url"])
	)


## The current-scope fence shared by installs and the 429 cooldown arming:
## a response for any other scope is another client id's configuration —
## and another client id's backpressure — and settles nothing here.
func _scope_is_current(scope_key: String) -> bool:
	# An anonymous dispatch remains valid across a later grant. Identified
	# responses retain the identity-rotation fence, independent of live consent.
	var current_id := _client_id()
	return current_id != "" and (_scope_for("") == scope_key or _scope_for(current_id) == scope_key)


func _client_scope() -> Dictionary:
	return {"workspace_id": _config["workspace_id"], "app_id": _config["app_id"]}


## The usable durable record for the given scope, or null: a record written
## for any other scope is a miss (its values never served, its ETag never
## sent), and so is one whose body no longer decodes.
func _durable_record(scope_key: String) -> Variant:
	var record: Variant = _storage.load_remote_config(_client_scope())
	if not (record is Dictionary):
		return null
	if (record as Dictionary)["scope"] != scope_key:
		return null
	if parse_config_body((record as Dictionary)["body"]) == null:
		return null
	return record


## The usable cache record for THIS scope, or null — the FRESHEST of the
## in-process record (which survives a failed durable write) and the durable
## record; the in-process record wins ties, being known-good and already
## backing the getters.
func _load_cache(client_id: String) -> Variant:
	var scope_key := _scope_for(client_id)
	var held: Variant = null
	if _cache is Dictionary and (_cache as Dictionary)["scope"] == scope_key:
		held = _cache
	var durable: Variant = _durable_record(scope_key)
	if held != null:
		if (
			not (durable is Dictionary)
			or (durable as Dictionary)["fetched_at_ms"] <= (held as Dictionary)["fetched_at_ms"]
		):
			return held
	return durable


func _finish(callback: Variant, result: Dictionary) -> void:
	if callback is Callable and (callback as Callable).is_valid():
		var bound := (callback as Callable).bind(result)
		if _host_invoke is Callable:
			(_host_invoke as Callable).call(bound)
		else:
			bound.call()


func _report(status: String) -> void:
	if _diagnose_hook is Callable:
		(_diagnose_hook as Callable).call({"scope": "remote_config", "status": status})


# ── typed value getters ─────────────────────────────────────────────────────
#
# Getters read the in-memory snapshot: the last served fetch (fresh or
# cached), or the disk cache loaded at construction. They never touch the
# network, never fail, and serve the caller's default until configuration is
# available. Typed getters return the default on a missing key AND on a type
# mismatch. Explicit branches everywhere — a stored `false` must be servable.


func get_value(key: String) -> Variant:
	var value := _lookup(key)
	if value is Dictionary:
		return (value as Dictionary).duplicate(true)
	if value is Array:
		return (value as Array).duplicate(true)
	return value


## Typed getters: the stored value when it matches the getter's type, the
## caller's default VERBATIM otherwise (defold remote_config.lua parity).
## The default params are Variant: the never-fail contract
## covers the DEFAULT argument too — a null/wrong-typed default rides back
## on the miss path instead of trapping the call with an engine script
## error, and a well-typed stored value always wins over it.
func get_string(key: String, default_value: Variant) -> Variant:
	var value := _lookup(key)
	if value is String:
		return value
	return default_value


func get_number(key: String, default_value: Variant) -> Variant:
	var value := _lookup(key)
	if value is float or value is int:
		return float(value)
	return default_value


func get_boolean(key: String, default_value: Variant) -> Variant:
	var value := _lookup(key)
	if value is bool:
		return value
	return default_value


## A deep copy of the whole configuration map, or null when no configuration
## has been served yet (no fetch and no usable cache).
func get_values() -> Variant:
	if _values is Dictionary:
		return (_values as Dictionary).duplicate(true)
	return null


## The published configuration version from the last served payload, or null
## when unknown (no configuration yet, or a payload without a numeric
## version).
func get_version() -> Variant:
	return _version


func _lookup(key: String) -> Variant:
	if key == "" or not (_values is Dictionary):
		return null
	if not (_values as Dictionary).has(key):
		return null
	return (_values as Dictionary)[key]
