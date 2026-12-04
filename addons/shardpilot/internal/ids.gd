extends RefCounted
## INTERNAL — not public API (SemVer excluded).
##
## ID generation: UUIDv4 (event ids) and UUIDv7 (consent-receipt idempotency
## keys, time-ordered). Values are always generated at runtime, never taken
## from fixtures. Randomness comes from the engine CSPRNG (Crypto); UUIDv7
## timestamps come from the injectable clock seam, so tests can assert
## time-ordering deterministically while the random tail stays random.

const Clock := preload("res://addons/shardpilot/internal/clock.gd")

## UUIDv7 carries the low 48 bits of the Unix-ms timestamp (RFC 9562);
## the defold reference applies the same mask (id.lua uuid_v7).
const _UNIX_MS_MASK_48 := 0x1000000000000

var _clock: Clock
var _crypto := Crypto.new()


func _init(clock: Clock = null) -> void:
	_clock = clock if clock != null else Clock.new()


## Random UUID, version 4, RFC 4122 variant. Lowercase 8-4-4-4-12 hex.
func uuid_v4() -> String:
	var bytes := _crypto.generate_random_bytes(16)
	bytes[6] = (bytes[6] & 0x0F) | 0x40
	bytes[8] = (bytes[8] & 0x3F) | 0x80
	return _format_uuid(bytes)


## Time-ordered UUID, version 7 (RFC 9562): 48-bit big-endian Unix-ms
## timestamp, then version and variant bits over CSPRNG random tail bits.
## Ids minted at strictly increasing clock instants sort ascending both as
## bytes and as their lowercase hex string form.
func uuid_v7() -> String:
	var unix_ms := _clock.unix_ms() % _UNIX_MS_MASK_48
	var bytes := _crypto.generate_random_bytes(16)
	for i in range(6):
		bytes[5 - i] = (unix_ms >> (i * 8)) & 0xFF
	bytes[6] = (bytes[6] & 0x0F) | 0x70
	bytes[8] = (bytes[8] & 0x3F) | 0x80
	return _format_uuid(bytes)


func _format_uuid(bytes: PackedByteArray) -> String:
	var hex := bytes.hex_encode()
	return (
		"%s-%s-%s-%s-%s"
		% [
			hex.substr(0, 8),
			hex.substr(8, 4),
			hex.substr(12, 4),
			hex.substr(16, 4),
			hex.substr(20, 12),
		]
	)
