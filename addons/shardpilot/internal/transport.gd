extends RefCounted
## INTERNAL — not public API (SemVer excluded).
##
## Shared HTTP core for the events and consent planes: request building
## (headers, dual-mode Bearer, optional gzip compression on the
## events-batch route ONLY), a FIFO single-flight dispatch queue, the
## response classifier (defold transport.lua parity), Retry-After parsing
## (honored on BOTH 429 and 5xx), the shared full-jitter backoff shape, and
## bounded response-body handling.
##
## The wire itself sits behind a driver seam: the default driver owns a raw
## HTTPClient (poll-driven state machine — no HTTPRequest, no scene-tree
## coupling, headless-compatible) and is stepped by pump() with at most one
## HTTPClient.poll() per pump, so the same driver runs on a worker thread
## loop or as the single-threaded-Web main-thread poll driver (Web HTTP
## cannot progress more than once per frame; polling in a loop freezes).
## Unit tests inject a scripted fake driver — no network in unit tests.
## Worker-thread ownership and the bounded drain handoff are
## wired in the runtime phase; this file is thread-agnostic.

const Clock := preload("res://addons/shardpilot/internal/clock.gd")
const Compression := preload("res://addons/shardpilot/internal/compression.gd")
const HttpDate := preload("res://addons/shardpilot/internal/http_date.gd")
const JsonMembers := preload("res://addons/shardpilot/internal/json_members.gd")
const Version := preload("res://addons/shardpilot/version.gd")
const SDK_IDENTITY := "godot/" + Version.SDK_VERSION

## Retry-After deferral clamp, seconds (applies to 429 and Retry-After-
## carrying 5xx alike). Applied by the CALLER at deferral time (client.gd);
## the classifier reports the parsed header value raw.
const RETRY_AFTER_CLAMP_SECONDS := 86400

## Backoff: full jitter, shared shape between the events and consent planes
## but with independent per-plane state.
const BACKOFF_BASE_SECONDS := 1
const BACKOFF_CAP_SECONDS := 60

## Response bodies larger than this are truncated at read time (chunked
## read, aborted past the cap); a truncated body is never parsed for an
## error envelope and callers fall back to their aggregate handling.
const RESPONSE_BODY_MAX_BYTES := 1048576

const ROUTE_EVENTS_BATCH := "/v1/events:batch"
const ROUTE_CONSENT := "/v1/consent"

var _driver: RefCounted
var _clock: RefCounted = null
var _queue: Array = []
var _active: Variant = null
var _delivering: Array = []


func _init(driver: RefCounted = null, clock: RefCounted = null) -> void:
	_driver = driver if driver != null else HttpDriver.new()
	_clock = clock


## Bind the shared SDK clock so every reply updates server-time offset from Date.
func set_clock(clock: RefCounted) -> void:
	_clock = clock


## Only a driver with a final veto can defer the first attempt until submission.
func has_before_send_gate() -> bool:
	return (
		_driver.has_method("has_before_send_gate") and _driver.call("has_before_send_gate") == true
	)


## True when this export can run the background worker Thread; false picks
## the main-thread poll driver (single-threaded Web).
## Primary implementation is the "threads" feature tag (verified true
## on desktop editor builds during this build; single-threaded Web exports
## lack the tag). Encapsulated so a correction is one line.
static func threads_available() -> bool:
	return OS.has_feature("threads")


# ── request building ────────────────────────────────────────────────────────


## Events-batch request. `token` is the resolved Authorization credential
## the client already selected — a Mode B per-tenant ingest JWT or the Mode
## A non-secret publishable key; the endpoint accepts both, so the transport
## stays mode-agnostic. Requests do not declare a schema revision.
static func build_events_request(
	config: Dictionary, token: String, payload: Variant, allow_compression: bool = false
) -> Dictionary:
	var request := _base_request(config, token, ROUTE_EVENTS_BATCH, payload)
	# Compression POLICY is the client's (the config flag and the session
	# latch a refusing server sets); the threshold and the codec are applied
	# HERE, so the decision — the gzip bytes and the Content-Encoding header —
	# lands in the request Dictionary the driver receives.
	#
	# It used to live inside the driver, which put it out of reach of every
	# test: the fake driver bypasses _send_request entirely, so a mutation
	# that sent the compressed body WITHOUT the header survived the whole
	# suite. Building it into the request makes the header assertable and
	# leaves the driver the dumb pipe it is meant to be.
	request["allow_compression"] = allow_compression
	if allow_compression:
		var compressed := Compression.compress(str(request["body"]))
		if not compressed.is_empty():
			request["body_bytes"] = compressed
			request["headers"][Compression.HEADER] = Compression.CODING
	return request


## Consent-receipt request: same transport shape minus the schema-revision
## header (the consent route is outside the handshake and never sends it).
static func build_consent_request(
	config: Dictionary, token: String, payload: Variant
) -> Dictionary:
	return _base_request(config, token, ROUTE_CONSENT, payload)


static func _base_request(
	config: Dictionary, token: String, route: String, payload: Variant
) -> Dictionary:
	return {
		"url": str(config.get("ingest_url", "")).rstrip("/") + route,
		"method": "POST",
		"headers":
		{
			"Content-Type": "application/json",
			"Authorization": "Bearer " + token,
			"X-ShardPilot-SDK": SDK_IDENTITY,
		},
		"body": JSON.stringify(payload),
		"timeout_seconds": float(config.get("http_timeout_seconds", 15.0)),
	}


# ── dispatch queue (FIFO, single-flight) ────────────────────────────────────


## Enqueue a request; the callback receives one classified result
## Dictionary. FIFO with a single request in flight — receipts handed over
## before a batch therefore reach the wire before it. One advance step runs
## immediately so a synchronous test driver completes inline.
func request(req: Dictionary, callback: Callable, before_dispatch: Callable = Callable()) -> void:
	_queue.append({"request": req, "callback": callback, "before_dispatch": before_dispatch})
	pump()


## Step the transport: start the next queued request if idle, poll the
## driver at most once, deliver a completed response. Called from the
## scheduler (worker loop or main-thread _process slice).
func pump() -> void:
	if _active == null:
		if _queue.is_empty():
			return
		_start_next()
	if _active == null:
		return
	var response: Variant = _driver.call("poll")
	if response == null:
		return
	var entry: Dictionary = _active
	_active = null
	_deliver(entry, response)
	# Start (without polling) the next queued request so it goes out on the
	# next pump — at most one driver poll per pump step.
	if _active == null and not _queue.is_empty():
		_start_next()


## Apply the caller's final request selection at both queue-to-driver boundaries.
## The callback mutates only its request/context and runs before any bytes are sent.
func _start_next() -> void:
	_active = _queue.pop_front()
	var prepare: Callable = _active["before_dispatch"]
	if prepare.is_valid():
		var prepared: Variant = prepare.call()
		if prepared is Dictionary and prepared.has("local_error"):
			var entry: Dictionary = _active
			_active = null
			_deliver(entry, prepared)
			return
	_driver.call("start", _active["request"])


## Remove a QUEUED request the driver has NOT started, matched by identity
## (the exact Dictionary handed to request()). The ACTIVE request is never
## touched: once start() ran its bytes may be on the wire, and it settles
## on its own merits. Returns true when the entry was found and removed;
## the removed entry's callback never fires — the canceller owns whatever
## state the callback would have cleared.
func cancel_queued(req: Variant) -> bool:
	if req == null:
		return false
	for i in range(_queue.size()):
		if is_same((_queue[i] as Dictionary)["request"], req):
			_queue.remove_at(i)
			return true
	return false


func in_flight_request() -> Variant:
	if _active == null:
		return null
	return _active["request"]


func pending_count() -> int:
	return _queue.size() + (1 if _active != null else 0)


## Core-thread snapshot, including a callback that rotates while reading a reply.
func pending_credentials() -> Array[String]:
	var entries: Array = _queue + _delivering
	if _active != null:
		entries.append(_active)
	var credentials: Array[String] = []
	for entry: Dictionary in entries:
		var authorization := str(entry["request"].get("headers", {}).get("Authorization", ""))
		if authorization.begins_with("Bearer "):
			credentials.append(authorization.trim_prefix("Bearer "))
	return credentials


func _deliver(entry: Dictionary, response: Dictionary) -> void:
	# Break the final-send callback's request reference on every outcome,
	# including connection failures that never reached the send boundary.
	(entry["request"] as Dictionary).erase("before_send")
	var status := int(response.get("status", 0))
	var headers: Dictionary = response.get("headers", {})
	var body := str(response.get("body", ""))
	var truncated: bool = response.get("truncated", false) == true
	var now_seconds := -1.0
	if _clock != null:
		var observe_date: bool = entry["request"].get("observe_server_date", true) == true
		if observe_date and _clock.has_method("observe_server_date"):
			_clock.call("observe_server_date", headers)
		if _clock.has_method("server_unix_ms"):
			now_seconds = float(_clock.call("server_unix_ms")) / 1000.0
	var result := classify(status, headers, "" if truncated else body, now_seconds)
	result["headers"] = headers
	result["body"] = body
	if entry["request"].get("response_bytes", false):
		result["body_bytes"] = response.get("body_bytes", body.to_utf8_buffer())
	result["truncated"] = truncated
	result["compressed"] = response.get("compressed", false) == true
	result["definitely_not_delivered"] = response.get("definitely_not_delivered", false) == true
	result["local_error"] = str(response.get("local_error", ""))
	var callback: Callable = entry["callback"]
	_delivering.append(entry)
	callback.call(result)
	_delivering.pop_back()


# ── response classification ─────────────────────────────────────────────────


## Classify one HTTP outcome (Defold SDK parity):
##   401           -> "unauthorized", retryable (mode-aware terminality is
##                    the CLIENT's call: Mode B re-mints, Mode A terminal)
##   2xx           -> ok
##   status 0      -> "http_0" transient (network error / timeout)
##   404 / 421     -> "transient_<status>" without a typed error code
##   429           -> "transient_429" + parsed Retry-After seconds
##   >= 500        -> "transient_<status>" + Retry-After passed through
##                    EXACTLY like 429 (the strict-consent mode-unknown lane
##                    answers a whole-batch 503 with Retry-After and the
##                    deferral must pace on the server's hint)
##   anything else -> permanent "http_<status>" (403 kill-switch, 409, 413
##                    included; discriminate by error_code, never by bare
##                    status)
## Non-2xx bodies are parsed for the { error: { code, message, details } }
## envelope so callers can distinguish server error codes. A truncated
## body is never parsed.
static func classify(
	status: int, headers: Dictionary, body: String, now_seconds: float = -1.0
) -> Dictionary:
	var result := {
		"ok": false,
		"code": "",
		"unauthorized": false,
		"retryable": false,
		"retry_after_seconds": -1,
		"error_code": "",
		"error_message": "",
		"detail_codes": [],
		"compressed": false,
		"status": status,
	}
	if status == 401:
		result["code"] = "unauthorized"
		result["unauthorized"] = true
		result["retryable"] = true
	elif status >= 200 and status < 300:
		result["ok"] = true
		return result
	elif status == 0:
		result["code"] = "http_0"
		result["retryable"] = true
	elif status == 429:
		result["code"] = "transient_429"
		result["retryable"] = true
		result["retry_after_seconds"] = parse_retry_after(headers, now_seconds)
	elif status >= 500:
		result["code"] = "transient_%d" % status
		result["retryable"] = true
		result["retry_after_seconds"] = parse_retry_after(headers, now_seconds)
	else:
		result["code"] = "http_%d" % status
	var routing_status := status == 404 or status == 421
	var envelope := parse_error_envelope(body, routing_status)
	if routing_status and envelope["code"] == "":
		result["code"] = "transient_%d" % status
		result["retryable"] = true
	result["error_code"] = envelope["code"]
	result["error_message"] = envelope["message"]
	result["detail_codes"] = envelope["detail_codes"]
	return result


## Read delta-seconds or an HTTP-date, case-insensitively by header name.
## Dates use UTC; now_seconds is an internal deterministic clock seam.
## Returns a non-negative delay or -1 when no valid value is present.
static func parse_retry_after(headers: Dictionary, now_seconds: float = -1.0) -> int:
	var value: Variant = null
	for key: Variant in headers:
		if not (key is String):
			continue
		if (key as String).to_lower() == "retry-after" and value == null:
			value = headers[key]
			break
	if value is int:
		return value if int(value) >= 0 else -1
	if value is float:
		return int(value) if float(value) >= 0.0 else -1
	if not (value is String):
		return -1
	var text := (value as String).strip_edges()
	if text.is_valid_int():
		var seconds := text.to_int()
		return seconds if seconds >= 0 else -1
	var now := Time.get_unix_time_from_system() if now_seconds < 0.0 else now_seconds
	var server_epoch := Clock.parse_server_epoch_seconds(headers, now)
	if server_epoch >= 0:
		now = float(server_epoch)
	return HttpDate.delay_seconds(text, now)


## Parse the { error: { code, message, details: [{code, ...}] } } envelope
## from a non-2xx body. Only server-returned fields are read; never throws.
static func parse_error_envelope(body: String, typed_code_only: bool = false) -> Dictionary:
	var out := {"code": "", "message": "", "detail_codes": []}
	if body == "":
		return out
	var json := JSON.new()
	if json.parse(body) != OK or not (json.data is Dictionary):
		return out
	var error_obj: Variant = (json.data as Dictionary).get("error")
	if not (error_obj is Dictionary):
		return out
	var error_dict := error_obj as Dictionary
	var code: Variant = error_dict.get("code")
	if code is String or not typed_code_only:
		out["code"] = _diag_field(code)
	out["message"] = _diag_field(error_dict.get("message"))
	if error_dict.get("details") is Array:
		for detail: Variant in error_dict["details"]:
			if detail is Dictionary and _diag_field((detail as Dictionary).get("code")) != "":
				out["detail_codes"].append(_diag_field((detail as Dictionary).get("code")))
	return out


static func is_anonymous_grant_refusal(body: String) -> bool:
	if body == "" or body.length() > 65536:
		return false
	var json := JSON.new()
	if json.parse(body) != OK or not (json.data is Dictionary):
		return false
	if JsonMembers.ambiguous(body, false, 16) or not _valid_json_numbers(body):
		return false
	var err_val: Variant = (json.data as Dictionary).get("error")
	if not (err_val is Dictionary):
		return false
	var err := err_val as Dictionary
	if not (err.get("code") is String) or err["code"] != "forbidden":
		return false
	var details: Variant = err.get("details")
	if not (details is Array) or (details as Array).size() != 1:
		return false
	var first: Variant = (details as Array)[0]
	if not (first is Dictionary):
		return false
	var item := first as Dictionary
	return (
		item.get("field") is String
		and item["field"] == "categories"
		and item.get("code") is String
		and item["code"] == "consent_grant_requires_verified_credential"
	)


static func _valid_json_numbers(body: String) -> bool:
	var rx := RegEx.create_from_string("^-?(0|[1-9][0-9]*)(\\.[0-9]+)?([eE][+-]?[0-9]+)?$")
	var i := 0
	var n := body.length()
	while i < n:
		var ch := body[i]
		if ch == '"':
			i += 1
			while i < n and body[i] != '"':
				i += 2 if body[i] == "\\" else 1
			i += 1
			continue
		if ch in ["-", "+", "."] or (ch >= "0" and ch <= "9"):
			var start := i
			while i < n and body[i] not in [" ", "\t", "\r", "\n", ",", "}", "]"]:
				i += 1
			if rx.search(body.substr(start, i - start)) == null:
				return false
			continue
		i += 1
	return true


static func defer_anonymous_grant(
	client: Variant, result: Dictionary, receipt: Dictionary, used_publishable: bool
) -> bool:
	var eligible: bool = (
		result["status"] == 403
		and used_publishable
		and not result.get("truncated", false)
		and receipt["actor_identifier"] == client.anonymous_id
		and client.consent_state == "granted"
		and not client._consent_unreadable_imposed
		and not client._consent_outbox_unreadable
		and is_anonymous_grant_refusal(str(result.get("body", "")))
		and client._storage.durable_backend_available()
	)
	if not eligible:
		return false
	var now_ms: int = client._clock.unix_ms()
	var server_seconds := float(client._clock.server_unix_ms()) / 1000.0
	var hint := parse_retry_after(result.get("headers", {}), server_seconds)
	var emit_kind: bool = client.config["consent_kind_emission_enabled"] == true
	var deferred: Array = client._storage.defer_current_grant_entry(
		client._outbox, receipt, emit_kind, now_ms, hint, client._rng.randf()
	)
	if deferred.is_empty():
		return false
	client._outbox = deferred
	client._consent_held_grants[receipt["idempotency_key"]] = true
	client._consent_backoff_attempt = 0
	client._persist_consent_outbox()
	client.try_send_consent_outbox()
	return true


## Coerce a server-supplied diagnostic field to a safe string (a malformed
## or proxy-mangled body could carry any type). JSON parsing yields floats
## for every number; whole values render without the trailing ".0".
static func _diag_field(value: Variant) -> String:
	if value is String:
		return value
	if value is float and value == floorf(value):
		return str(int(value))
	if value is int or value is float or value is bool:
		return str(value)
	return ""


# ── backoff (shared shape; per-plane state lives in the caller) ─────────────


## Full-jitter wait for the given consecutive-failure attempt: -1.0 for the
## first failure (retry on the next dispatch cadence without an extra wait),
## then a uniform draw in [base, ceiling] with the ceiling doubling per
## attempt up to the cap — never below the base, so sustained failure always
## waits (defold client.lua backoff_delay_seconds parity).
static func backoff_delay_seconds(attempt: int, rng: RandomNumberGenerator) -> float:
	if attempt < 2:
		return -1.0
	var exp := mini(attempt - 2, 16)
	var ceiling := minf(BACKOFF_BASE_SECONDS * pow(2.0, exp), BACKOFF_CAP_SECONDS)
	return BACKOFF_BASE_SECONDS + rng.randf() * (ceiling - BACKOFF_BASE_SECONDS)


## Default wire driver: one raw HTTPClient stepped by poll(), at most one
## HTTPClient.poll() per call. Reconnects per request (no keep-alive in v1).
## Engine TLS via TLSOptions defaults; no pinned roots. Exercised by the
## opt-in e2e lane — unit tests always inject the scripted fake driver.
class HttpDriver:
	extends RefCounted

	enum State { IDLE, CONNECTING, REQUESTING, READING_BODY, DONE }

	var _state: int = State.IDLE
	var _client: HTTPClient = null
	var _request: Dictionary = {}
	var _deadline_ticks_ms := 0
	var _result: Variant = null
	var _body := PackedByteArray()
	var _truncated := false
	## Whether THIS request's body went out gzip-compressed.
	var _body_compressed := false
	var _request_started := false
	var _response_status := 0
	var _response_headers: Dictionary = {}

	func has_before_send_gate() -> bool:
		return true

	func start(request: Dictionary) -> void:
		_request = request
		_body = PackedByteArray()
		_truncated = false
		_result = null
		_body_compressed = false
		_request_started = false
		_response_status = 0
		_response_headers = {}
		var timeout := float(request.get("timeout_seconds", 15.0))
		_deadline_ticks_ms = Time.get_ticks_msec() + int(timeout * 1000.0)
		var url := _parse_url(str(request.get("url", "")))
		if url == null:
			_finish_network_error()
			return
		_client = HTTPClient.new()
		var tls: TLSOptions = TLSOptions.client() if url["scheme"] == "https" else null
		var err := _client.connect_to_host(url["host"], url["port"], tls)
		if err != OK:
			_finish_network_error()
			return
		_state = State.CONNECTING

	## One bounded step. Returns null while pending, else the response
	## Dictionary {status, headers, body, truncated} exactly once.
	func poll() -> Variant:
		if _state != State.DONE and _state != State.IDLE:
			_step()
		if _state == State.DONE:
			var result: Variant = _result
			_result = null
			_state = State.IDLE
			return result
		return null

	## Advance the state machine by one bounded slice: exactly one
	## HTTPClient.poll() per call (Web HTTP cannot progress more than once
	## per frame).
	func _step() -> void:
		if Time.get_ticks_msec() > _deadline_ticks_ms:
			_finish_network_error()
			return
		_client.poll()
		var status := _client.get_status()
		match _state:
			State.CONNECTING:
				_step_connecting(status)
			State.REQUESTING:
				_step_requesting(status)
			State.READING_BODY:
				_step_reading_body(status)

	func _step_connecting(status: int) -> void:
		if status == HTTPClient.STATUS_CONNECTED:
			_send_request()
		elif status not in [HTTPClient.STATUS_CONNECTING, HTTPClient.STATUS_RESOLVING]:
			_finish_network_error()

	func _step_requesting(status: int) -> void:
		if status == HTTPClient.STATUS_BODY or status == HTTPClient.STATUS_CONNECTED:
			_response_status = _client.get_response_code()
			_response_headers = {}
			var raw_headers := _client.get_response_headers_as_dictionary()
			for key: Variant in raw_headers:
				_response_headers[str(key).to_lower()] = raw_headers[key]
			# Decide by STATUS, never by has_response(): reading the headers
			# above CLEARS the client's stored header list and has_response()
			# keys off exactly that list, so it answers false from here on —
			# gating on it silently discards received response bodies.
			# STATUS_BODY means body bytes are pending;
			# STATUS_CONNECTED after REQUESTING means a body-less response
			# (e.g. a 304) completed.
			if status == HTTPClient.STATUS_BODY:
				# Drain in the SAME step the response appears: one poll can
				# buffer the whole body AND move the status past STATUS_BODY
				# (a server that closes after responding), so deferring the
				# first read to the next step can discard the buffered body.
				_state = State.READING_BODY
				_drain_body_chunks(status)
			else:
				_finish_response()
		elif status != HTTPClient.STATUS_REQUESTING:
			_finish_network_error()

	func _step_reading_body(status: int) -> void:
		_drain_body_chunks(status)

	## Read every chunk the client has ALREADY buffered (buffer reads, not
	## polls — the at-most-one-poll-per-pump discipline holds), then finish
	## once the status has moved past STATUS_BODY. Each read is guarded by a
	## FRESH status check: read_response_body_chunk outside STATUS_BODY is an
	## engine-level error print, and consuming the final chunk can flip the
	## status mid-drain — an unguarded second read would emit engine errors
	## from inside the SDK's own transport (which the crash plane's Logger
	## sink would then observe).
	func _drain_body_chunks(entry_status: int) -> void:
		var status := entry_status
		while status == HTTPClient.STATUS_BODY:
			var chunk := _client.read_response_body_chunk()
			if chunk.size() == 0:
				break
			# Bounded body handling: stop reading past the cap and mark the
			# body truncated (callers never parse a truncated body).
			var limit := clampi(
				int(_request.get("response_limit", RESPONSE_BODY_MAX_BYTES)), 1, 2097152
			)
			var room := limit - _body.size()
			if chunk.size() > room:
				_body.append_array(chunk.slice(0, room))
				_truncated = true
				_finish_response()
				return
			_body.append_array(chunk)
			status = _client.get_status()
		if _client.get_status() != HTTPClient.STATUS_BODY:
			_finish_response()

	func _send_request() -> void:
		var prepare: Callable = _request.get("before_send", Callable())
		_request.erase("before_send")
		if prepare.is_valid():
			var prepared: Variant = prepare.call()
			if prepared is Dictionary and prepared.has("local_error"):
				_result = prepared
				_close()
				_state = State.DONE
				return
		var url: Variant = _parse_url(str(_request.get("url", "")))
		var header_lines := PackedStringArray()
		var headers: Dictionary = _request.get("headers", {})
		for key: Variant in headers:
			header_lines.append("%s: %s" % [key, headers[key]])
		# POST is the default (events/consent/crash planes); the remote-config
		# plane fetches with GET.
		var method := HTTPClient.METHOD_POST
		if str(_request.get("method", "POST")).to_upper() == "GET":
			method = HTTPClient.METHOD_GET
		var err := OK
		# A pre-compressed body rides body_bytes (built by
		# build_events_request, which also set the Content-Encoding header
		# picked up in the header loop above). request_raw, not request: the
		# body is binary, and pushing gzip bytes through a String would
		# corrupt them the moment any byte fails to be valid UTF-8.
		var body_bytes: PackedByteArray = _request.get("body_bytes", PackedByteArray())
		_body_compressed = not body_bytes.is_empty()
		# Once the request API is invoked, a failure is ambiguous. Before
		# this point the owned driver can prove no HTTP request was submitted.
		_request_started = true
		if _body_compressed:
			err = _client.request_raw(method, url["path"], header_lines, body_bytes)
		else:
			err = _client.request(method, url["path"], header_lines, str(_request.get("body", "")))
		if err != OK:
			_finish_network_error()
			return
		_state = State.REQUESTING

	func _finish_response() -> void:
		_result = {
			"status": _response_status,
			"headers": _response_headers,
			"body": "" if _request.get("response_bytes", false) else _body.get_string_from_utf8(),
			"truncated": _truncated,
			# What the request body ACTUALLY went out as. The client must not
			# attribute an encoding refusal to a request that was never
			# compressed: the driver is free to decline (sub-threshold, or a
			# body that did not shrink), and a latch fired on an uncompressed
			# request would disable compression for a reason that did not
			# happen.
			"compressed": _body_compressed,
		}
		if _request.get("response_bytes", false):
			_result["body_bytes"] = _body
		_close()
		_state = State.DONE

	## Network-level failure (connect/resolve/timeout/protocol): status 0,
	## classified transient http_0.
	func _finish_network_error() -> void:
		_result = {
			"status": 0,
			"headers": {},
			"body": "",
			"truncated": false,
			"compressed": _body_compressed,
			"definitely_not_delivered": not _request_started
		}
		_close()
		_state = State.DONE

	func _close() -> void:
		if _client != null:
			_client.close()
			_client = null

	static func _parse_url(url: String) -> Variant:
		var scheme := ""
		var rest := ""
		if url.begins_with("https://"):
			scheme = "https"
			rest = url.substr(8)
		elif url.begins_with("http://"):
			scheme = "http"
			rest = url.substr(7)
		else:
			return null
		var path := "/"
		var slash := rest.find("/")
		var authority := rest
		if slash >= 0:
			authority = rest.substr(0, slash)
			path = rest.substr(slash)
		var host := authority
		var port := 443 if scheme == "https" else 80
		if authority.begins_with("["):
			var close := authority.find("]")
			if close < 0:
				return null
			host = authority.substr(1, close - 1)
			var port_part := authority.substr(close + 1)
			if port_part.begins_with(":") and port_part.substr(1).is_valid_int():
				port = port_part.substr(1).to_int()
			elif port_part != "":
				return null
		else:
			var colon := authority.find(":")
			if colon >= 0:
				var port_text := authority.substr(colon + 1)
				if not port_text.is_valid_int():
					return null
				host = authority.substr(0, colon)
				port = port_text.to_int()
		if host == "":
			return null
		return {"scheme": scheme, "host": host, "port": port, "path": path}
