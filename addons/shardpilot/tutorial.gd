class_name ShardPilotTutorial
extends RefCounted
## Stateful tutorial handle returned by [method ShardPilot.start_tutorial].
##
## Always returned as an object, never null. A refused handle reports
## [member refused] == true with its machine-readable [member error] code, and
## every follow-up method refuses with that same code without emitting events.
## An object lives as long as its client: after a shutdown it answers "shutdown".

var id: String = ""
var ok: bool = false
var error: String = ""
var refused: bool = false
var ended: bool = false
var last_step_id: String = ""
var elapsed_ms: int:
	get:
		return get_elapsed_ms()

var _facade: Variant = null
var _has_facade := false
var _client_ref: WeakRef = null
var _core: Variant = null
var _state: Dictionary = {}


func is_refused() -> bool:
	return refused


func is_ended() -> bool:
	return ended


func get_elapsed_ms() -> int:
	if refused or _core == null:
		return 0
	return _dispatch(func() -> int: return _core.read_elapsed_ms(self), 0)


func step(step_name: Variant, index: Variant, props: Variant = {}) -> Dictionary:
	if refused:
		return {"ok": false, "error": error}
	return _dispatch(
		func() -> Dictionary: return _core.step(self, step_name, index, props), _closed()
	)


func complete(props: Variant = {}) -> Dictionary:
	if refused:
		return {"ok": false, "error": error}
	return _dispatch(func() -> Dictionary: return _core.complete(self, props), _closed())


func skip(props: Variant = {}) -> Dictionary:
	if refused:
		return {"ok": false, "error": error}
	return _dispatch(func() -> Dictionary: return _core.skip(self, props), _closed())


static func _closed() -> Dictionary:
	return {"ok": false, "error": "shutdown"}


func _owner_client() -> Variant:
	return _client_ref.get_ref() if _client_ref != null else null


func _dispatch(job: Callable, fallback: Variant) -> Variant:
	var client: Variant = _owner_client()
	if client == null:
		return fallback
	if _has_facade:
		if not is_instance_valid(_facade):
			return fallback
		return _facade._gameplay_call_for(client, job, fallback)
	if not client.initialized:
		return fallback
	return job.call()
