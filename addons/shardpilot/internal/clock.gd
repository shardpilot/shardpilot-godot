extends RefCounted
## INTERNAL — not public API (SemVer excluded).
##
## Time source seam shared by the SDK internals (UUIDv7 timestamps, consent
## receipt decided_at stamps, Retry-After/backoff deferral deadlines). One
## injectable instance replaces direct wall-clock reads so unit tests stay
## deterministic (no wall-clock-dependent fixtures): tests pin or advance the
## instant explicitly; production code uses the system clock unchanged.
##
## An implementation addition beyond the original module layout.

const HttpDate := preload("res://addons/shardpilot/internal/http_date.gd")

## When >= 0, every read serves this fixed instant (test injection).
var _fixed_unix_ms := -1
## The pinned monotonic reading, advanced in lockstep with the wall clock.
var _fixed_ticks_ms := 0
## Server wall clock anchored to monotonic ticks_ms() from HTTP Date headers.
var _has_server_time := false
var _server_offset_ticks_ms := 0


## Current Unix epoch time in whole milliseconds (UTC).
func unix_ms() -> int:
	if _fixed_unix_ms >= 0:
		return _fixed_unix_ms
	return int(Time.get_unix_time_from_system() * 1000.0)


## ISO-8601 UTC second-precision stamp ("YYYY-MM-DDTHH:MM:SSZ") for the given
## epoch milliseconds, or for the current instant when ms is negative.
## Matches the defold reference format (clock.lua iso_utc).
func iso_utc(ms: int = -1) -> String:
	var instant := ms if ms >= 0 else unix_ms()
	@warning_ignore("integer_division")
	var seconds := instant / 1000
	return Time.get_datetime_string_from_unix_time(seconds) + "Z"


## Parse an HTTP response's current server epoch seconds from Date plus any
## positive RFC 9111 Age seconds for cached replies. Returns -1 when absent
## or unparseable.
static func parse_server_epoch_seconds(headers: Dictionary, anchor_seconds: float) -> int:
	var date_value: Variant = null
	var age_seconds := 0
	for key: Variant in headers:
		if not (key is String):
			continue
		var lower := (key as String).to_lower()
		if lower == "date" and date_value == null:
			date_value = headers[key]
		elif lower == "age" and age_seconds == 0:
			var raw_age: Variant = headers[key]
			if raw_age is int and int(raw_age) > 0:
				age_seconds = int(raw_age)
			elif raw_age is float and float(raw_age) > 0.0:
				age_seconds = int(raw_age)
			elif raw_age is String:
				var text := (raw_age as String).strip_edges()
				if text.is_valid_int() and text.to_int() > 0:
					age_seconds = text.to_int()
	if not (date_value is String):
		return -1
	var epoch := HttpDate.parse_epoch_seconds((date_value as String).strip_edges(), anchor_seconds)
	if epoch < 0:
		return -1
	return epoch + age_seconds


## Learn the server clock from an HTTP response's Date header (plus any RFC 9111
## Age seconds for cached replies), anchored to ticks_ms() so later device
## wall-clock jumps cannot disturb it.
func observe_server_date(headers: Dictionary) -> void:
	var epoch := parse_server_epoch_seconds(headers, float(server_unix_ms()) / 1000.0)
	if epoch >= 0:
		_has_server_time = true
		_server_offset_ticks_ms = epoch * 1000 - ticks_ms()


## True once at least one HTTP reply carried a valid Date header.
func has_server_time() -> bool:
	return _has_server_time


## Current server Unix time in milliseconds (falls back to device unix_ms()
## before any reply Date has been observed).
func server_unix_ms() -> int:
	if _has_server_time:
		return _server_offset_ticks_ms + ticks_ms()
	return unix_ms()


## ISO-8601 UTC stamp from the learned server clock.
func server_iso_utc(ms: int = -1) -> String:
	return iso_utc(ms if ms >= 0 else server_unix_ms())


## MONOTONIC milliseconds since engine start — never affected by a device
## clock correction, and meaningless across processes.
##
## For PROCESS-LOCAL deadlines only. A user or NTP moving the device clock
## backward while a deadline is pending would otherwise hold it far past its
## interval (and a forward correction would fire it early): wall time answers
## "when", this answers "how long since". Anything PERSISTED must keep using
## unix_ms(), because ticks do not survive the process that read them.
##
## Pinned in lockstep with the wall clock under test injection, so a fixture
## advancing one advances both and no test has to know which source a given
## deadline uses.
func ticks_ms() -> int:
	if _fixed_unix_ms >= 0:
		return _fixed_ticks_ms
	return Time.get_ticks_msec()


## Pin the clock to a fixed instant (test injection). Negative clears the pin.
func set_fixed_unix_ms(ms: int) -> void:
	_fixed_unix_ms = ms


## Advance a pinned clock by delta_ms (test injection). No-op when unpinned.
func advance_ms(delta_ms: int) -> void:
	if _fixed_unix_ms >= 0:
		_fixed_unix_ms += delta_ms
		_fixed_ticks_ms += delta_ms
