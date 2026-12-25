class_name ShardPilotProgression
extends RefCounted
## Stateful progression handle returned by [method ShardPilotGameplay.start_progression]
## and [method ShardPilotGameplay.restore_progression].
##
## Always returned as an object, never null. A refused handle reports
## [member refused] == true with its machine-readable [member error] code, and
## every follow-up method refuses with that same code without emitting events.
## An object lives as long as its client: after a shutdown it answers "shutdown".

var id: String = ""
var kind: String = ""
var name: String = ""
var ok: bool = false
var error: String = ""
var refused: bool = false
var ended: bool = false
var continues: int = 0
var elapsed_ms: int:
	get:
		return get_elapsed_ms()
## What the start was given: null when it was given none, or an empty String.
var index: Variant:
	get:
		return _state.get("index")
var attempt: Variant:
	get:
		return _state.get("attempt")
var mode: String:
	get:
		return _state.get("mode", "")
var parent_id: String:
	get:
		return _state.get("parent_id", "")
## Whether it began before the answer about consent. Its start and its end say so with
## `late: true`.
var late: bool:
	get:
		return _state.get("late", false)

var _facade: Variant = null
var _has_facade := false
var _client_ref: WeakRef = null
var _runtime_ref: WeakRef = null
var _state: Dictionary = {}


func is_refused() -> bool:
	return refused


func is_ended() -> bool:
	return ended


func get_id() -> String:
	return id


func get_elapsed_ms() -> int:
	var runtime: Variant = _owner_runtime()
	if refused or runtime == null:
		return 0
	return _dispatch(func() -> int: return runtime.read_elapsed_ms(self), 0)


func finish(result: Variant, options: Variant = {}) -> Dictionary:
	if refused:
		return {"ok": false, "error": error}
	var runtime: Variant = _owner_runtime()
	if runtime == null:
		return _closed()
	return _dispatch(func() -> Dictionary: return runtime.finish(self, result, options), _closed())


func reopen() -> Dictionary:
	if refused:
		return {"ok": false, "error": error}
	var runtime: Variant = _owner_runtime()
	if runtime == null:
		return _closed()
	return _dispatch(func() -> Dictionary: return runtime.reopen(self), _closed())


static func _closed() -> Dictionary:
	return {"ok": false, "error": "shutdown"}


func _owner_client() -> Variant:
	return _client_ref.get_ref() if _client_ref != null else null


func _owner_runtime() -> Variant:
	return _runtime_ref.get_ref() if _runtime_ref != null else null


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
