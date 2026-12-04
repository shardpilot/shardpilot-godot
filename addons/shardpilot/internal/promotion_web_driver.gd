extends RefCounted
## Fetch with explicit browser credential and redirect policies. Stream only the allowed bytes.

var _bridge: Variant
var _controller: Variant
var _reader: Variant
var _callbacks: Array = []
var _reply: Variant
var _epoch := 0
var _limit := 0
var _until := 0
var _status := 0
var _headers := {}
var _bytes := PackedByteArray()


func _init(bridge: Variant = null) -> void:
	_bridge = bridge
	if _bridge == null and Engine.has_singleton("JavaScriptBridge"):
		_bridge = Engine.get_singleton("JavaScriptBridge")


func has_before_send_gate() -> bool:
	return true


func start(request: Dictionary) -> void:
	_epoch += 1
	var epoch := _epoch
	_reply = null
	_status = 0
	_headers = {}
	_bytes = PackedByteArray()
	_limit = request.response_limit
	_until = Time.get_ticks_msec() + int(1000 * float(request.timeout_seconds))
	var gate: Callable = request.get("before_send", Callable())
	request.erase("before_send")
	if gate.is_valid() and gate.call().has("local_error"):
		_reply = {"status": 0, "local_error": "superseded"}
		return
	var window: Variant = _bridge.get_interface("window") if _bridge != null else null
	if window == null:
		_reply = {"status": 0, "local_error": "browser_transport_unavailable"}
		return
	_controller = _bridge.create_object("AbortController")
	var options: Variant = _bridge.create_object("Object")
	options.method = "GET"
	options.credentials = "omit"
	options.redirect = "error"
	options.cache = "no-store"
	options.referrerPolicy = "no-referrer"
	options.signal = _controller.signal
	var headers: Variant = _bridge.create_object("Object")
	for name: String in request.headers:
		headers[name] = request.headers[name]
	options.headers = headers
	_callbacks = [
		_bridge.create_callback(_received.bind(epoch)),
		_bridge.create_callback(_failed.bind(epoch)),
		_bridge.create_callback(_chunk.bind(epoch)),
		_bridge.create_callback(_header.bind(epoch)),
	]
	window.fetch(request.url, options).then(_callbacks[0], _callbacks[1])


func _header(args: Array, epoch: int) -> void:
	if epoch == _epoch and str(args[1]).to_lower() in ["etag", "retry-after"]:
		_headers[str(args[1]).to_lower()] = str(args[0])


func _received(args: Array, epoch: int) -> void:
	if epoch != _epoch or _reply != null:
		return
	var response: Variant = args[0]
	_status = int(response.status)
	response.headers.forEach(_callbacks[3])
	if response.body == null:
		_finish()
		return
	_reader = response.body.getReader()
	_reader.read().then(_callbacks[2], _callbacks[1])


func _chunk(args: Array, epoch: int) -> void:
	if epoch != _epoch or _reply != null:
		return
	var chunk: Variant = args[0]
	if chunk.done:
		_finish()
	elif int(chunk.value.byteLength) > _limit - _bytes.size():
		_finish(true)
		_controller.abort()
	else:
		_bytes.append_array(_bridge.js_buffer_to_packed_byte_array(chunk.value))
		_reader.read().then(_callbacks[2], _callbacks[1])


func _finish(truncated := false) -> void:
	_reply = {"status": _status, "headers": _headers, "truncated": truncated, "body_bytes": _bytes}


func _failed(_args: Array, epoch: int) -> void:
	if epoch == _epoch and _reply == null:
		_reply = {"status": 0}


func poll() -> Variant:
	if _reply == null and Time.get_ticks_msec() >= _until:
		_reply = {"status": 0}
		if _controller != null:
			_controller.abort()
	if _reply == null:
		return null
	var result: Dictionary = _reply
	_epoch += 1
	_reply = null
	_reader = null
	_controller = null
	_callbacks.clear()
	_bytes = PackedByteArray()
	return result
