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

## When >= 0, every read serves this fixed instant (test injection).
var _fixed_unix_ms := -1
## The pinned monotonic reading, advanced in lockstep with the wall clock.
var _fixed_ticks_ms := 0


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
