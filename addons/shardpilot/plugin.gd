@tool
extends EditorPlugin
## ShardPilot editor plugin: registers/unregisters the ShardPilot autoload.
##
## Enabling the plugin only registers the autoload singleton — it starts no
## traffic and no IO. The SDK does nothing until the host game calls
## ShardPilot.init(...) explicitly.

const AUTOLOAD_NAME := "ShardPilot"
const AUTOLOAD_PATH := "res://addons/shardpilot/shardpilot.gd"


func _enable_plugin() -> void:
	add_autoload_singleton(AUTOLOAD_NAME, AUTOLOAD_PATH)


func _disable_plugin() -> void:
	remove_autoload_singleton(AUTOLOAD_NAME)
