extends RefCounted
## Narrow error discriminator for destructive remote-config cache clearing.

const JsonMembers := preload("res://addons/shardpilot/internal/json_members.gd")


static func is_not_published(response: Dictionary) -> bool:
	if response.get("status") != 404 or response.get("truncated", false):
		return false
	var body: Variant = response.get("body", "")
	if not (body is String) or body.to_utf8_buffer().size() > 1048576:
		return false
	var json := JSON.new()
	if json.parse(body) != OK or not (json.data is Dictionary) or JsonMembers.ambiguous(body):
		return false
	var error: Variant = json.data.get("error")
	return (
		error is Dictionary
		and error.get("code") is String
		and error["code"] == "remote_config_not_published"
	)
