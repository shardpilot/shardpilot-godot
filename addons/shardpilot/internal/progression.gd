extends RefCounted
## INTERNAL — not public API (SemVer excluded).
##
## The typed progression verbs' validator and props builder:
## `level_start`, `level_complete` and `level_fail` (canonical schemas
## analytics.level_start.v1 / level_complete.v1 / level_fail.v1). It lives
## outside client.gd on purpose — the client is design-pinned as one file
## and validation of a family's arguments is not client state — and it
## holds no state of its own: every entry is static and takes the caller's
## Variant arguments exactly as the facade received them.
##
## Every check answers with a documented error code, never an engine
## error, because the facade's parameters are Variant (a typed parameter
## aborts the CALLER's frame before validation can answer). The
## codes are the facade's: level_id_required, invalid_attempt,
## invalid_duration, invalid_score, invalid_fail_reason.

## The canonical wire names this family emits.
const LEVEL_START := "level_start"
const LEVEL_COMPLETE := "level_complete"
const LEVEL_FAIL := "level_fail"

## The canonical ad event. It lives beside the progression names because the
## two families share this module's shape — a static validator the facade
## calls before anything is queued — not because the schemas are related.
const AD_IMPRESSION_REVENUE := "ad_impression_revenue"

## analytics.ad_impression_revenue.v1's own bounds. That schema sets
## additionalProperties to FALSE, so this family takes no extras map at all:
## any undeclared key makes the ingest reject the event.
const MAX_IMPRESSION_ID := 256
const MAX_NETWORK := 128
const CURRENCY_LENGTH := 3
const MAX_REVENUE_PRECISION := 64
const MAX_AD_UNIT := 256
const MAX_AD_FORMAT := 64
const MAX_PLACEMENT := 256

## The schema's bounds: attempt is a count from 1 that fits 16 bits;
## duration_ms and score are unsigned 32-bit integers.
const MAX_ATTEMPT := 65535
const MAX_UNSIGNED_32 := 4294967295


## level_start's props, or an error code. The caller's extras are copied
## SHALLOW (screen_view's shape) and the typed keys are written AFTER them,
## so a typed field cannot be contradicted through the map and the
## caller's own Dictionary is never mutated. The deep, bounded walk stays
## where it has always been — track()'s _copy_snapshot, after the consent
## gate — so nothing here inspects nested user data.
static func level_start(level_id: Variant, attempt: Variant, props: Variant) -> Dictionary:
	return _base(level_id, attempt, props)


## level_complete's props, or an error code: level_start's fields plus
## duration_ms (required) and score (optional; null means absent and the
## key is omitted from the wire rather than sent as 0).
static func level_complete(
	level_id: Variant, attempt: Variant, duration_ms: Variant, score: Variant, props: Variant
) -> Dictionary:
	var built := _base(level_id, attempt, props)
	if built["error"] != "":
		return built
	if not _valid_unsigned_32(duration_ms):
		return _error("invalid_duration")
	if score != null and not _valid_unsigned_32(score):
		return _error("invalid_score")
	var out: Dictionary = built["props"]
	out["duration_ms"] = duration_ms
	if score != null:
		out["score"] = score
	else:
		# An absent score means the key is ABSENT, even when the caller's
		# extras carry one: the promise is that nothing is sent, and the
		# schema types score as an integer, so an inherited "high" would be
		# rejected per event inside an accepted batch.
		out.erase("score")
	return built


## level_fail's props, or an error code: level_start's fields plus
## duration_ms (required) and fail_reason (optional; an empty String is
## absent and the key is omitted, a non-String is refused rather than put
## on the wire under a typed key the schema declares a string).
static func level_fail(
	level_id: Variant, attempt: Variant, duration_ms: Variant, fail_reason: Variant, props: Variant
) -> Dictionary:
	var built := _base(level_id, attempt, props)
	if built["error"] != "":
		return built
	if not _valid_unsigned_32(duration_ms):
		return _error("invalid_duration")
	if not (fail_reason is String):
		return _error("invalid_fail_reason")
	var out: Dictionary = built["props"]
	out["duration_ms"] = duration_ms
	if fail_reason != "":
		out["fail_reason"] = fail_reason
	else:
		# As for score: an empty reason erases an inherited extra rather than
		# letting it ride under the reserved key.
		out.erase("fail_reason")
	return built


static func _base(level_id: Variant, attempt: Variant, props: Variant) -> Dictionary:
	if not (level_id is String) or level_id == "":
		return _error("level_id_required")
	# `true` is an int-convertible bool in GDScript comparisons; the schema
	# declares an integer, so a bool is refused rather than sent as 1.
	if not _valid_int(attempt) or attempt < 1 or attempt > MAX_ATTEMPT:
		return _error("invalid_attempt")
	# A fresh UNTYPED dictionary, copied key by key: duplicate() preserves a
	# caller's typed Dictionary[String, String], and writing the canonical
	# integer attempt into one raises a GDScript runtime error in the
	# CALLER's frame instead of returning {ok, error} — the same failure the
	# Variant parameters exist to prevent.
	var out := {}
	if props is Dictionary:
		for key in props as Dictionary:
			out[key] = (props as Dictionary)[key]
	out["level_id"] = level_id
	out["attempt"] = attempt
	return {"error": "", "props": out}


static func _valid_int(value: Variant) -> bool:
	return typeof(value) == TYPE_INT


static func _valid_unsigned_32(value: Variant) -> bool:
	return _valid_int(value) and value >= 0 and value <= MAX_UNSIGNED_32


static func _error(code: String) -> Dictionary:
	return {"error": code, "props": {}}


## ad_impression_revenue's props, or an error code. Required: impression_id
## (1..256), network (1..128), revenue_micros (an integer >= 0, revenue in
## millionths of a currency unit) and currency (exactly three characters,
## upper-cased to the ISO 4217 form because the fact layer groups by the exact
## string). The four optional strings are bounded and omitted when empty.
## There is no extras parameter: the schema forbids undeclared keys.
static func ad_impression_revenue(
	impression_id: Variant,
	network: Variant,
	revenue_micros: Variant,
	currency: Variant,
	revenue_precision: Variant,
	ad_unit: Variant,
	ad_format: Variant,
	placement: Variant
) -> Dictionary:
	var impression := _bounded_string(impression_id, MAX_IMPRESSION_ID)
	if impression == "":
		return _error("invalid_impression_id")
	var ad_network := _bounded_string(network, MAX_NETWORK)
	if ad_network == "":
		return _error("invalid_network")
	if not _valid_int(revenue_micros) or revenue_micros < 0:
		return _error("invalid_revenue_micros")
	if not (currency is String):
		return _error("invalid_currency")
	# Normalise BEFORE measuring: to_upper() can EXPAND a codepoint (ß -> SS),
	# so a three-codepoint value could leave four characters on the wire and
	# the ingest would reject the impression.
	var code := (currency as String).strip_edges().to_upper()
	if code.length() != CURRENCY_LENGTH:
		return _error("invalid_currency")
	var out := {
		"impression_id": impression,
		"network": ad_network,
		"revenue_micros": revenue_micros,
		"currency": code,
	}
	for optional in [
		["revenue_precision", revenue_precision, MAX_REVENUE_PRECISION],
		["ad_unit", ad_unit, MAX_AD_UNIT],
		["ad_format", ad_format, MAX_AD_FORMAT],
		["placement", placement, MAX_PLACEMENT],
	]:
		var key: String = optional[0]
		var resolved := _optional_string(optional[1], optional[2])
		if resolved.has("error"):
			return _error("invalid_" + key)
		if resolved.has("value"):
			out[key] = resolved["value"]
	return {"error": "", "props": out}


## An OPTIONAL field's verdict: {} to omit it, {"value": String} to carry it,
## {"error": true} to refuse the call. Emptiness is judged AFTER trimming, so
## a mediation network's whitespace placeholder (" ") is an absent field
## rather than a fatal one — the raw check that preceded it refused the whole
## impression over a space.
static func _optional_string(value: Variant, max_length: int) -> Dictionary:
	if value == null or not (value is String):
		return {"error": true} if value != null else {}
	var trimmed := (value as String).strip_edges()
	if trimmed == "":
		return {}
	if trimmed.length() > max_length:
		return {"error": true}
	return {"value": trimmed}


## A trimmed String within its bound, or "" for anything else — a non-String,
## an empty one, or one the schema would refuse on length. Used for the
## REQUIRED fields, where empty is a refusal.
static func _bounded_string(value: Variant, max_length: int) -> String:
	if not (value is String):
		return ""
	var trimmed := (value as String).strip_edges()
	if trimmed == "" or trimmed.length() > max_length:
		return ""
	return trimmed
