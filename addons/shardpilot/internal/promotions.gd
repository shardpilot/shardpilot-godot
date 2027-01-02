extends RefCounted
## Fetch and revalidate the current store lineup, then warm its verified creative files.

const Wire := preload("res://addons/shardpilot/internal/promotion_wire.gd")
const Media := preload("res://addons/shardpilot/internal/promotion_media.gd")
const WebDriver := preload("res://addons/shardpilot/internal/promotion_web_driver.gd")
const Transport := preload("res://addons/shardpilot/internal/transport.gd")
const Storage := preload("res://addons/shardpilot/internal/storage.gd")
const Clock := preload("res://addons/shardpilot/internal/clock.gd")
const Display := preload("res://addons/shardpilot/internal/promotion_display.gd")
const Counters := preload("res://addons/shardpilot/internal/promotion_counters.gd")
const RECORD := "promotion-lineup"
const FRESH_MS := 300000
const SHELF_GRACE_MS := 60000

var display: Display
var _host: WeakRef
var _storage: Storage
var _clock: Clock
var _transport: Transport
var _media: Media
var _scope: Dictionary
var _config: Dictionary
var _url: String
var _fingerprint: String
var _document := {}
var _tag := ""
var _wire_body := ""
var _fetched := 0
var _busy := false
var _waiters: Array[Callable] = []
var _next_attempt := 0
var _cooldown := 0
var _paced_error := ""
var _pending: Array = []
var _downloading := false
var _revision := 0
var _closed_record := false


static func configure(raw: Dictionary, config: Dictionary) -> String:
	var store: Variant = raw.get(
		"promotions_store", {"ios": "app_store", "android": "google_play"}.get(config.platform, "")
	)
	if raw.has("promotions_store") and store not in Wire.STORES:
		return "invalid_promotions_store"
	var placements: Variant = raw.get("promotions_placements", [])
	if not placements is Array:
		return "invalid_promotions_placements"
	config.promotions_store = store
	config.promotions_placements = placements.duplicate()
	config.promotions_enabled = raw.get("promotions_enabled", false)
	if (
		config.promotions_enabled
		and config.source == "client"
		and store != ""
		and Wire.request_url(config).is_empty()
	):
		return "invalid_promotions_config"
	return ""


static func make_transport() -> Transport:
	return Transport.new(WebDriver.new()) if OS.has_feature("web") else Transport.new()


func _init(
	host: RefCounted,
	config: Dictionary,
	storage: Storage,
	clock: Clock,
	transport: Transport,
	counters: Counters
) -> void:
	display = Display.new(self, counters)
	_host = weakref(host)
	_config = config
	_storage = storage
	_clock = clock
	_transport = transport
	if _transport.has_method("set_clock"):
		_transport.set_clock(_clock)
	_media = Media.new(storage)
	_scope = {"workspace_id": config.workspace_id, "app_id": config.app_id}
	_url = Wire.request_url(config)
	_fingerprint = JSON.stringify([_url, config.publishable_key]).sha256_text()
	var record: Variant = storage.read_record(_scope, RECORD, 132000)
	if (
		record is Dictionary
		and record.get("scope") == _fingerprint
		and record.get("body") is String
		and record.get("etag") is String
	):
		var stamp: Variant = record.get("at")
		if (
			(stamp is float or stamp is int)
			and stamp >= 0
			and stamp <= clock.unix_ms()
			and Wire.matches_tag(record.body, record.etag)
		):
			var doc := Wire.parse_lineup(record.body, config.promotions_store)
			if not doc.is_empty():
				_wire_body = record.body
				_install(doc, record.etag, int(stamp))


func _alive() -> bool:
	var host: Variant = _host.get_ref()
	return (
		host != null
		and host.initialized
		and not host._flush_lifecycle.closing
		and not host._is_superseded()
	)


func _usable() -> bool:
	var age := _clock.unix_ms() - _fetched
	return (
		_alive()
		and not _document.is_empty()
		and age >= 0
		and age <= int(_document.offline_limit_seconds) * 1000
	)


func _fresh() -> bool:
	return (
		_usable()
		and _clock.unix_ms() - _fetched < FRESH_MS
		and (_document.resume_at == null or _clock.server_iso_utc() < str(_document.resume_at))
	)


func _shelf_fresh() -> bool:
	return (
		_usable()
		and _document.delivery == "ready"
		and _clock.unix_ms() - _fetched < FRESH_MS + SHELF_GRACE_MS
		and (_document.resume_at == null or _clock.server_iso_utc() < str(_document.resume_at))
	)


func _deliver(callbacks: Variant, result: Dictionary) -> void:
	var revision := _revision
	for callback: Variant in callbacks if callbacks is Array else [callbacks]:
		if callback is Callable and callback.is_valid() and _alive():
			_host.get_ref()._invoke_host(_notify.bind(callback, result.duplicate(), revision))


func _notify(callback: Callable, result: Dictionary, revision: int) -> void:
	if _alive() and callback.is_valid():
		if result.ok and revision != _revision:
			callback.call({"ok": false, "from_cache": false, "error": "superseded"})
		else:
			callback.call(result)


func _reply(callback: Variant, code: String, allow_cached: bool, status: int) -> Dictionary:
	var cached := allow_cached and _usable()
	var result := {"ok": cached, "from_cache": cached, "error": code, "status": status}
	if cached:
		result.delivery = _document.delivery
	_deliver(callback, result)
	return result


func refresh(callback: Variant = null) -> Dictionary:
	if callback != null and (not callback is Callable or not callback.is_valid()):
		return {"ok": false, "error": "invalid_callback"}
	if not _alive():
		return {"ok": false, "error": "shutdown"}
	if _fresh():
		return _reply(callback, "", true, 0)
	var now := _clock.ticks_ms()
	if now < _cooldown:
		return _reply(callback, _paced_error, true, 0)
	if callback is Callable:
		_waiters.append(callback)
	if _busy:
		return {"ok": true, "error": ""}
	_busy = true
	_next_attempt = now + 30000
	var headers := {
		"Authorization": "Bearer " + str(_config.publishable_key),
		"X-ShardPilot-SDK": Transport.SDK_IDENTITY
	}
	var sent := _tag
	if sent != "":
		headers["If-None-Match"] = sent
	_request(
		_url,
		headers,
		Wire.MAX_BODY,
		_alive,
		func(response: Dictionary) -> void:
			_busy = false
			var callers := _waiters
			_waiters = []
			if _alive():
				_accept(response, sent, callers)
	)
	return {"ok": true, "error": ""}


func _request(
	url: String,
	headers: Dictionary,
	limit: int,
	live: Callable,
	complete: Callable,
	observe_server_date: bool = true
) -> void:
	var gate := func() -> Dictionary: return {} if live.call() else {"local_error": "superseded"}
	var req := {
		"method": "GET",
		"url": url,
		"headers": headers,
		"body": "",
		"response_bytes": true,
		"response_limit": limit,
		"timeout_seconds": _config.http_timeout_seconds,
		"observe_server_date": observe_server_date,
		"before_send": gate
	}
	_transport.request(req, complete, gate)


func _accept(response: Dictionary, sent: String, callback: Variant) -> void:
	var status := int(response.get("status", 0))
	var bytes: PackedByteArray = response.get("body_bytes", PackedByteArray())
	var tag := ""
	for key: Variant in response.get("headers", {}):
		if str(key).to_lower() == "etag":
			tag = str(response.headers[key])
	var normalized := {"ok": true, "error": "", "status": status, "from_cache": status == 304}
	var body := ""
	var doc := {}
	if status == 200 and not response.truncated and bytes.size() <= Wire.MAX_BODY:
		body = bytes.get_string_from_utf8()
		if body.to_utf8_buffer() == bytes and Wire.matches_tag(body, tag):
			doc = Wire.parse_lineup(body, _config.promotions_store)
	elif (
		status == 304
		and not response.truncated
		and bytes.is_empty()
		and sent != ""
		and sent == _tag
		and tag == sent
	):
		doc = _document
		body = _wire_body
	if not doc.is_empty():
		var now := _clock.unix_ms()
		_wire_body = body
		_install(doc, tag, now)
		if not _storage.write_record(
			_scope, RECORD, {"scope": _fingerprint, "body": body, "etag": tag, "at": now}, false
		):
			_closed_record = not _storage.remove_record(_scope, RECORD)
		else:
			_closed_record = false
		normalized.delivery = doc.delivery
		_deliver(callback, normalized)
		return
	if status == 304:
		_reply(callback, "malformed_304", false, status)
	elif status == 200:
		_reply(callback, "malformed_response", true, status)
	elif status == 429 or status >= 500 or status == 0:
		var code := (
			"rate_limited"
			if status == 429
			else ("lineup_unavailable" if status == 503 else "transport_error")
		)
		var seconds := mini(
			int(response.get("retry_after_seconds", -1)), Transport.RETRY_AFTER_CLAMP_SECONDS
		)
		if seconds > 0:
			_cooldown = _clock.ticks_ms() + seconds * 1000
			_paced_error = code
		_reply(callback, code, true, status)
	else:
		_document = {}
		_wire_body = ""
		_tag = ""
		_revision += 1
		_pending.clear()
		_closed_record = not _storage.remove_record(_scope, RECORD)
		var codes := {
			400: "invalid_request",
			401: "invalid_credential",
			403: "invalid_credential",
			404: "scope_not_found"
		}
		_reply(callback, codes.get(status, "unexpected_status"), false, status)


func _install(doc: Dictionary, tag: String, at: int) -> void:
	var changed := _tag != tag
	_document = doc
	_tag = tag
	_fetched = at
	if changed:
		_revision += 1
	if changed or _pending.is_empty():
		_pending.clear()
		var seen := {}
		for placement: Dictionary in doc.placements:
			for entry: Dictionary in placement.entries:
				for variant: Dictionary in entry.variants:
					for file: Dictionary in variant.renditions:
						if (
							placement.kind == "shelf"
							and (
								variant.kind != "icon"
								or file.width_px > 1024
								or file.height_px > 1024
							)
						):
							continue
						if not seen.has(file.sha256):
							seen[file.sha256] = true
							_pending.append(file)


func pump(backgrounded: bool) -> void:
	_transport.pump()
	if not _alive() or backgrounded:
		return
	if _closed_record:
		_closed_record = not _storage.remove_record(_scope, RECORD)
	if not _busy and _clock.ticks_ms() >= maxi(_next_attempt, _cooldown) and not _fresh():
		refresh()
	if not _downloading and _usable() and not _pending.is_empty():
		var file: Dictionary = _pending.pop_front()
		if _media.cached(file).is_empty():
			_download(file, 0, _revision)


func _download(file: Dictionary, index: int, revision: int) -> void:
	if not _usable() or _revision != revision or index >= _document.delivery_bases.size():
		_downloading = false
		return
	_downloading = true
	var live := func() -> bool: return _usable() and _revision == revision
	var url: String = _document.delivery_bases[index] + file.sha256
	_request(
		url,
		{},
		int(file.bytes),
		live,
		func(response: Dictionary) -> void:
			_downloading = false
			if (
				live.call()
				and not (
					response.status == 200
					and not response.truncated
					and _media.store(file, response.get("body_bytes", PackedByteArray()))
				)
			):
				_download(file, index + 1, revision),
		false
	)
