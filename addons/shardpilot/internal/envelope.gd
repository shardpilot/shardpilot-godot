extends RefCounted
## INTERNAL — not public API (SemVer excluded).
##
## Event envelope builder for POST /v1/events:batch (defold envelope.lua
## parity). Field set is design-pinned: event_id (UUIDv4, stamped at
## track()), schema_version, event_name, source, event_ts (ISO UTC, stamped
## at track() time and re-sent verbatim thereafter — one identity across
## spool round trips), workspace_key,
## app_key, environment_key, user_id, anonymous_id, session_id,
## session_sequence, platform, app_version (VERBATIM pass-through —
## release-string normalization is server-side only; a
## non-conforming string is invisible to release detection), app_build,
## props, context. Unset optional fields are OMITTED (never null-valued) so
## the wire shape matches the reference SDK. `props` is the one
## always-emitted map and rides as the EMPTY OBJECT when unset — the
## events:batch contract types it `object`, so a null there is an
## envelope-structural violation.

## Default per-event tracking-plan version, used when track() selects none.
## Distinct from a request-level schema revision; the SDK sends no such
## declaration.
const SCHEMA_VERSION := 1
## Upper bound of a selected per-event version (the server stores UInt16).
const MAX_SCHEMA_VERSION := 65535
const MAX_EVENT_BYTES := 2048

## The platform vocabulary events:batch accepts, and the spellings it folds
## into it. Keys are lowercase; lookup lowercases first, mirroring the server.
const _PLATFORM_VOCABULARY: Dictionary = {
	"web": "web",
	"browser": "web",
	"html5": "web",
	"windows": "windows",
	"win": "windows",
	"win32": "windows",
	"win64": "windows",
	"macos": "macos",
	"macosx": "macos",
	"mac": "macos",
	"osx": "macos",
	"darwin": "macos",
	"linux": "linux",
	"steamdeck": "linux",
	"ios": "ios",
	"iphone": "ios",
	"ipad": "ios",
	"ipados": "ios",
	"android": "android",
	"tvos": "tvos",
	"ps4": "ps4",
	"ps5": "ps5",
	"xbox": "xbox",
	"switch": "switch",
	"other": "other",
}


## Report an explicit spelling absent from the vocabulary, including blank.
## The analytics fallback is itself valid, so diagnostics must inspect the
## original spelling rather than the folded value. The caller preserves
## provenance: automatic detection does not produce a host-config warning.
static func is_unmapped(value: Variant) -> bool:
	if not (value is String):
		return false
	return not _PLATFORM_VOCABULARY.has((value as String).strip_edges().to_lower())


## The corpus report for a host-set value this vocabulary cannot name, or null
## when there is nothing to report. Shape matches the Defold SDK's report verbatim
## so the two SDKs speak one dialect, and it lives beside
## the vocabulary because the vocabulary is what decides there is anything to
## say. The CALLER decides when to deliver it.
static func unmapped_platform_issue(value: Variant) -> Variant:
	if not is_unmapped(value):
		return null
	return {
		"scope": "config",
		"status": "ignored",
		"code": "platform_unmapped",
		"platform": value,
	}


## Fresh analytics and crash reports share this closed platform vocabulary.
static func normalize_platform(value: Variant) -> String:
	if not (value is String):
		return "other"
	return _PLATFORM_VOCABULARY.get((value as String).strip_edges().to_lower(), "other")


## Measure the same complete, uncompressed JSON element the batch emits.
static func admission_error(config: Dictionary, event: Dictionary) -> String:
	var bytes := JSON.stringify(build(config, event, "")).to_utf8_buffer().size()
	return "event_too_large" if bytes > MAX_EVENT_BYTES else ""


## The per-event schema version a track() options dictionary selects, or -1
## when the options are refused. The one known key is the String
## `schema_version` (exact case; a StringName or any other key is refused); an
## absent key selects the default. A present value must be an int in 1..65535:
## floats (whole ones included), bools, Strings and null are refused, never
## coerced, and an out-of-range int is never clamped.
static func selected_schema_version(options: Variant) -> int:
	if not (options is Dictionary):
		return -1
	var selected: int = SCHEMA_VERSION
	for key in (options as Dictionary).keys():
		if not (key is String) or key != "schema_version":
			return -1
		var value: Variant = (options as Dictionary)[key]
		if not (value is int) or value < 1 or value > MAX_SCHEMA_VERSION:
			return -1
		selected = value
	return selected


## Build one wire envelope from a tracked event snapshot. `iso_now` stamps
## event_ts when the event does not already carry one (a spooled envelope
## re-sent verbatim keeps its original stamp).
static func build(config: Dictionary, event: Dictionary, iso_now: String) -> Dictionary:
	var envelope := {
		"event_id": event.get("event_id", ""),
		"schema_version": event.get("schema_version", SCHEMA_VERSION),
		"event_name": event.get("event_name", ""),
		"source": config.get("source", "client"),
		"event_ts": event.get("event_ts", iso_now),
		"workspace_key": config.get("workspace_id", ""),
		"app_key": config.get("app_id", ""),
		"environment_key": config.get("environment_id", ""),
		"anonymous_id": event.get("anonymous_id", ""),
		"session_sequence": event.get("session_sequence", 0),
	}
	# Always-emitted props: {} unless a Dictionary — a stored null (the key
	# present but unset) must not ride the wire as "props": null.
	var props: Variant = event.get("props")
	envelope["props"] = props if props is Dictionary else {}
	_put_if_set(envelope, "user_id", event.get("user_id"))
	_put_if_set(envelope, "session_id", event.get("session_id"))
	_put_if_set(envelope, "platform", normalize_platform(config.get("platform")))
	_put_if_set(envelope, "app_version", config.get("app_version"))
	_put_if_set(envelope, "app_build", config.get("app_build"))
	_put_if_set(envelope, "context", event.get("context"))
	return envelope


static func _put_if_set(envelope: Dictionary, key: String, value: Variant) -> void:
	# Type-aware emptiness check: comparing a non-String (context is a
	# Dictionary) against "" is a runtime operator error in GDScript 4.
	if value == null:
		return
	if value is String and value == "":
		return
	envelope[key] = value
