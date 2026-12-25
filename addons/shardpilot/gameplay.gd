class_name ShardPilotGameplay
extends RefCounted
## Optional ShardPilot Gameplay Layer facade: studio-defined progressions and
## aggregated floating-point resource accounting.
##
## Core ShardPilot stays domain-neutral; games that want progressions or
## resources call this class directly with no second autoload. Every entry point
## accepts Variant arguments, never throws, and routes onto the active
## ShardPilot client's owning thread.

const _RUNTIME := preload("res://addons/shardpilot/internal/gameplay_runtime.gd")

const _NO_CLIENT := _RUNTIME.TutorialCore.NO_CLIENT

static var _facade_override: Variant = null


## Internal seam for isolated unit tests; production resolves the ShardPilot
## autoload from the active SceneTree.
static func _set_facade(facade: Variant) -> void:
	_facade_override = facade


static func _facade() -> Variant:
	if _facade_override != null:
		return _facade_override if is_instance_valid(_facade_override) else null
	var loop := Engine.get_main_loop()
	if loop is SceneTree:
		var root := (loop as SceneTree).root
		if root != null and root.has_node("ShardPilot"):
			return root.get_node("ShardPilot")
	return null


static func start_progression(
	kind: Variant, prog_name: Variant = null, options: Variant = {}
) -> ShardPilotProgression:
	var facade: Variant = _facade()
	if facade == null or not facade._has_client():
		return _RUNTIME.make_refused(_NO_CLIENT)
	return facade._gameplay_call(
		func(client: Variant) -> ShardPilotProgression:
			return _RUNTIME.ensure(client).start_progression(facade, kind, prog_name, options),
		_RUNTIME.make_refused(_NO_CLIENT)
	)


static func restore_progression(
	prog_id: Variant, kind: Variant, prog_name: Variant = null, options: Variant = {}
) -> ShardPilotProgression:
	var facade: Variant = _facade()
	if facade == null or not facade._has_client():
		return _RUNTIME.make_refused(_NO_CLIENT)
	return facade._gameplay_call(
		func(client: Variant) -> ShardPilotProgression:
			return _RUNTIME.ensure(client).restore_progression(
				facade, prog_id, kind, prog_name, options
			),
		_RUNTIME.make_refused(_NO_CLIENT)
	)


static func current_progression(kind: Variant, prog_name: Variant = null) -> ShardPilotProgression:
	var facade: Variant = _facade()
	if facade == null or not facade._has_client():
		return null
	return facade._gameplay_call(
		func(client: Variant) -> ShardPilotProgression:
			if client._gameplay_hooks == null:
				return null
			return client._gameplay_hooks.current_progression(kind, prog_name),
		null
	)


static func earn(
	resource: Variant, amount: Variant, reason: Variant, options: Variant = {}
) -> Dictionary:
	var facade: Variant = _facade()
	if facade == null or not facade._has_client():
		return {"ok": false, "error": _NO_CLIENT}
	return facade._gameplay_call(
		func(client: Variant) -> Dictionary:
			return _RUNTIME.ensure(client).record_resource(
				"source", resource, amount, reason, options
			),
		{"ok": false, "error": _NO_CLIENT}
	)


static func spend(
	resource: Variant, amount: Variant, reason: Variant, options: Variant = {}
) -> Dictionary:
	var facade: Variant = _facade()
	if facade == null or not facade._has_client():
		return {"ok": false, "error": _NO_CLIENT}
	return facade._gameplay_call(
		func(client: Variant) -> Dictionary:
			return _RUNTIME.ensure(client).record_resource(
				"sink", resource, amount, reason, options
			),
		{"ok": false, "error": _NO_CLIENT}
	)
