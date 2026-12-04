extends RefCounted
## Per-decision provenance only. Text and registry validity belong to the host/server.

const KEYS := ["notice_version", "notice_locale", "policy_version"]
# RFC 5646 section 2.1's fixed irregular tags; regular grandfathered tags
# already match LANGTAG. This is grammar, not a language registry.
const IRREGULAR := [
	"en-gb-oed",
	"i-ami",
	"i-bnn",
	"i-default",
	"i-enochian",
	"i-hak",
	"i-klingon",
	"i-lux",
	"i-mingo",
	"i-navajo",
	"i-pwn",
	"i-tao",
	"i-tay",
	"i-tsu",
	"sgn-be-fr",
	"sgn-be-nl",
	"sgn-ch-de",
]
const LANGTAG := (
	"\\A(?:(?:[a-z]{2,3}(?:-[a-z]{3}){0,3}|[a-z]{4}|[a-z]{5,8})"
	+ "(?:-[a-z]{4})?(?:-(?:[a-z]{2}|[0-9]{3}))?"
	+ "(?:-(?:[a-z0-9]{5,8}|[0-9][a-z0-9]{3}))*"
	+ "(?:-[0-9a-wy-z](?:-[a-z0-9]{2,8})+)*"
	+ "(?:-x(?:-[a-z0-9]{1,8})+)?|x(?:-[a-z0-9]{1,8})+)\\z"
)


## Empty Dictionary means omitted; null means malformed. Accepted Strings
## are copied into a new Dictionary, never retained through the host's map.
static func parse(notice: Variant) -> Variant:
	if notice == null:
		return {}
	if not notice is Dictionary or notice.size() != KEYS.size():
		return null
	for key: Variant in notice:
		if not key is String or key not in KEYS or not notice[key] is String:
			return null
	if not _version(notice["notice_version"]) or not _version(notice["policy_version"]):
		return null
	if not _locale(notice["notice_locale"]):
		return null
	return fields(notice)


## Receipt/identity copying is bounded to the complete tuple. No mutable
## nested object is shared and no internal metadata can reach the wire.
static func fields(record: Dictionary) -> Dictionary:
	var copied := {}
	for key: String in KEYS:
		if not record.has(key):
			return {}
		copied[key] = record[key]
	return copied


static func _version(value: String) -> bool:
	return RegEx.create_from_string("\\A[A-Za-z0-9._+/-]{1,64}\\z").search(value) != null


static func _locale(value: String) -> bool:
	if value.length() < 2 or value.length() > 35 or value.to_utf8_buffer().size() != value.length():
		return false
	var lower := value.to_lower()
	if lower in IRREGULAR:
		return true
	if RegEx.create_from_string(LANGTAG).search(lower) == null:
		return false
	var variants := {}
	var singletons := {}
	var extensions := false
	var parts := lower.split("-")
	for i: int in parts.size():
		var part := parts[i]
		if part == "x":
			break
		if i == 0:
			continue
		if part.length() == 1:
			if singletons.has(part):
				return false
			singletons[part] = true
			extensions = true
		elif (
			not extensions
			and (part.length() >= 5 or part[0] in "0123456789" and part.length() == 4)
		):
			if variants.has(part):
				return false
			variants[part] = true
	return true
