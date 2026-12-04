extends RefCounted
## Per-client diagnostic delivery, level filtering and credential redaction.

const LEVELS := ["debug", "info", "warn", "error", "off"]

var host_sink := Callable()
var _config: Dictionary
var _credentials: Dictionary = {}
var _mutex := Mutex.new()
var _operation_depth := 0
var _deferred: Array[Dictionary] = []


func _init(config: Dictionary) -> void:
	_config = config
	for key: String in ["publishable_key", "service_token", "crash_key"]:
		remember(config.get(key))


func remember(value: Variant) -> void:
	if value is String and value != "":
		_mutex.lock()
		_credentials[value] = true
		_mutex.unlock()


## Retention follows current authentication and outstanding requests, not age.
func set_provider(value: String, pending: Array[String]) -> void:
	var live := {}
	for credential: Variant in (
		[value]
		+ pending
		+ [_config.get("publishable_key"), _config.get("service_token"), _config.get("crash_key")]
	):
		if credential is String and credential != "":
			live[credential] = true
	_mutex.lock()
	_credentials = live
	_mutex.unlock()


func redact(value: Variant) -> Variant:
	if value is String:
		var out: String = value
		_mutex.lock()
		var credentials := _credentials.keys()
		_mutex.unlock()
		credentials.sort_custom(func(a: String, b: String) -> bool: return a.length() > b.length())
		for credential: String in credentials:
			out = out.replace(credential, "[REDACTED]")
		return out
	if value is Dictionary:
		var out := {}
		for key: Variant in value:
			out[redact(key)] = redact(value[key])
		return out
	if value is Array:
		var out: Array = []
		for item: Variant in value:
			out.append(redact(item))
		return out
	return value


## Poll-driver operations finish their state/storage mutations before host
## diagnostics (or a platform Logger) can re-enter init or shutdown.
func begin_operation() -> void:
	_operation_depth += 1


func end_operation(client: Variant) -> void:
	_operation_depth -= 1
	if _operation_depth != 0:
		return
	var pending := _deferred
	_deferred = []
	for item: Dictionary in pending:
		_deliver(client, item["issue"], item["log"])


func emit(client: Variant, issue: Dictionary, platform_log: bool = true) -> void:
	var safe: Dictionary = redact(issue)
	var log := prepare_log(str(safe.get("level", "warn")), safe) if platform_log else Callable()
	if _operation_depth > 0:
		_deferred.append({"issue": safe, "log": log})
		return
	_deliver(client, safe, log)


func _deliver(client: Variant, safe: Dictionary, log: Callable) -> void:
	if host_sink.is_valid():
		client._invoke_host(host_sink.bind(safe, log))
	else:
		client._invoke_host(_deliver_core.bind(safe, log))


func _deliver_core(issue: Dictionary, log: Callable) -> void:
	if log.is_valid():
		log.call()
	var hook: Variant = _config.get("diagnostics")
	if hook is Callable and (hook as Callable).is_valid():
		(hook as Callable).call(issue)


## Format/redact before deferral; the callback owns safe text, never old tokens.
func prepare_log(level: String, issue: Dictionary) -> Callable:
	var rank := LEVELS.find(level)
	if rank < 0 or rank >= 4 or rank < LEVELS.find(_config["log_level"]):
		return Callable()
	var safe: Dictionary = redact(issue)
	var text := (
		"[shardpilot] %s %s code=%s message=%s"
		% [
			str(safe.get("scope", "sdk")),
			str(safe.get("status", "")),
			str(safe.get("code", "")),
			str(safe.get("message", ""))
		]
	)
	if safe.get("status") == "rejected":
		text = (
			"[shardpilot] event rejected id=%s code=%s message=%s"
			% [
				str(safe.get("event_id", "")),
				str(safe.get("code", "")),
				str(safe.get("message", ""))
			]
		)
	# Formatting may join otherwise harmless fields into a credential value.
	text = redact(text)
	return _write_log.bind(rank, text)


static func _write_log(rank: int, text: String) -> void:
	if rank == 3:
		push_error(text)
	elif rank == 2:
		push_warning(text)
	else:
		print(text)
