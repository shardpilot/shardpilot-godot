extends RefCounted
## Explicit checkout requests run on the host thread. The client supplies
## a synchronized snapshot at each boundary, including the final HTTP send.

const Transport := preload("transport.gd")
const Members := preload("json_members.gd")
const REQUIRED := "consent_required"
const PATH := "/v1/purchase-references"

var _read: Callable
var _transport: Transport
var _waiting := {}
var _cached := ""
var _generation := -1


func _init(read := Callable(), transport: Transport = null) -> void:
	_read = read
	_transport = transport


static func context(client: Variant) -> Dictionary:
	var config: Dictionary = client.config
	var actor: String = client.anonymous_id
	var error := ""
	if not config.purchase_reference_enabled:
		error = "disabled"
	elif config.publishable_key == "" or config.source != "client" or OS.has_feature("web"):
		error = "unavailable"
	elif client.consent_state != "granted" or client._current_receipt_actor().kind != "anon":
		error = REQUIRED
	elif not client._valid_identity(actor, true) or actor.strip_edges() != actor:
		error = "unavailable"
	else:
		for receipt: Dictionary in client._outbox:
			if receipt.has("grant_retry_at_ms") and receipt.actor_identifier == actor:
				error = REQUIRED
	var epoch: int = client.purchase_epoch + client._consent_decided_seq
	return {"epoch": epoch, "actor": actor, "config": config, "error": error}


func _check(epoch: int) -> String:
	if not _read.is_valid():
		return "not_initialized"
	var state: Dictionary = _read.call()
	return state.error if state.epoch == epoch else REQUIRED


func value() -> String:
	if _cached != "" and _check(_generation) != "":
		_cached = ""
	return _cached


func pump() -> void:
	if _transport != null and not _waiting.is_empty():
		_transport.pump()


func close() -> void:
	_cached = ""
	_read = Callable()
	for group: Array in _waiting.values():
		for cb: Callable in group:
			if cb.is_valid():
				cb.call_deferred(_result("not_initialized"))
	_waiting.clear()
	_transport = null


static func _result(error: String, reference := "") -> Dictionary:
	return {"ok": error == "", "reference": reference, "error": error}


func fetch(callback: Variant) -> Dictionary:
	var cb: Callable = callback if callback is Callable else Callable()
	var state: Dictionary = _read.call() if _read.is_valid() else {"error": "not_initialized"}
	var error: String = state.error
	if error == "":
		var epoch: int = state.epoch
		if _waiting.has(epoch):
			_waiting[epoch].append(cb)
			return _result("")
		var cfg: Dictionary = state.config
		var body := {
			"workspace_key": cfg.workspace_id,
			"app_key": cfg.app_id,
			"environment_key": cfg.environment_id,
			"actor_identifier": state.actor,
		}
		var req := Transport._base_request(cfg, cfg.publishable_key, PATH, body)
		if _transport == null:
			_transport = Transport.new()
		if req.body.to_utf8_buffer().size() <= 4096 and _transport.has_before_send_gate():
			_waiting[epoch] = [cb]
			req.before_send = _before_send.bind(epoch)
			_transport.request(req, _complete.bind(epoch), req.before_send)
			return _result("")
		error = "unavailable"
	_cached = ""
	if cb.is_valid():
		cb.call(_result(error))
	return _result(error)


func _before_send(epoch: int) -> Dictionary:
	var error := _check(epoch)
	return {} if error == "" else {"local_error": error}


func _complete(response: Dictionary, epoch: int) -> void:
	var callbacks: Array = _waiting.get(epoch, [])
	_waiting.erase(epoch)
	var refusal := _check(epoch)
	var result := _classify(response) if refusal == "" else _result(refusal)
	if refusal == "" and result.error != "offline":
		_generation = epoch
		_cached = result.reference
	for cb: Callable in callbacks:
		if cb.is_valid():
			refusal = _check(epoch)
			cb.call(result.duplicate() if refusal == "" else _result(refusal))


static func _classify(response: Dictionary) -> Dictionary:
	if response.status == 0:
		return _result("offline")
	var raw: String = response.body
	var parsed := JSON.new()
	if (
		not response.truncated
		and parsed.parse(raw) == OK
		and parsed.data is Dictionary
		and not Members.ambiguous(raw, true, 16)
	):
		var field: Variant = parsed.data.get("purchase_reference")
		var error: Variant = parsed.data.get("error")
		if response.status == 200 and field is String and field.length() == 36:
			var uuid := RegEx.create_from_string("^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$")
			if uuid.search(field) and field != "00000000-0000-0000-0000-000000000000":
				return _result("", field)
		if response.status == 403 and error is String and error == REQUIRED:
			return _result(REQUIRED)
		if response.status == 503 and error is String and error == "purchase_reference_disabled":
			return _result("disabled")
	return _result("unavailable")
