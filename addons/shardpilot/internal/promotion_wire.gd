extends RefCounted
## Schema and request validation for a Promotions lineup.

const JsonMembers := preload("res://addons/shardpilot/internal/json_members.gd")
const RemoteConfig := preload("res://addons/shardpilot/internal/remote_config.gd")
const Transport := preload("res://addons/shardpilot/internal/transport.gd")
const MAX_BODY := 65536
const MAX_CREATIVE := 2097152
const STORES := ["google_play", "app_store"]
const COUNTRIES := (
	"AD AE AF AG AI AL AM AO AQ AR AS AT AU AW AX AZ BA BB BD BE BF BG BH "
	+ "BI BJ BL BM BN BO BQ BR BS BT BV BW BY BZ CA CC CD CF CG CH CI CK CL "
	+ "CM CN CO CR CU CV CW CX CY CZ DE DJ DK DM DO DZ EC EE EG EH ER ES ET "
	+ "FI FJ FK FM FO FR GA GB GD GE GF GG GH GI GL GM GN GP GQ GR GS GT GU "
	+ "GW GY HK HM HN HR HT HU ID IE IL IM IN IO IQ IR IS IT JE JM JO JP KE "
	+ "KG KH KI KM KN KP KR KW KY KZ LA LB LC LI LK LR LS LT LU LV LY MA MC "
	+ "MD ME MF MG MH MK ML MM MN MO MP MQ MR MS MT MU MV MW MX MY MZ NA NC "
	+ "NE NF NG NI NL NO NP NR NU NZ OM PA PE PF PG PH PK PL PM PN PR PS PT "
	+ "PW PY QA RE RO RS RU RW SA SB SC SD SE SG SH SI SJ SK SL SM SN SO SR "
	+ "SS ST SV SX SY SZ TC TD TF TG TH TJ TK TL TM TN TO TR TT TV TW TZ UA "
	+ "UG UM US UY UZ VA VC VE VG VI VN VU WF WS YE YT ZA ZM ZW"
)

static var _language := RegEx.create_from_string("^[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8})*$")
static var _creative := RegEx.create_from_string(
	"^smver_[a-f0-9]{8}-[a-f0-9]{4}-7[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$"
)
static var _etag := RegEx.create_from_string('^"g(0|[1-9][0-9]*)-([a-f0-9]{64})"$')
static var _digest := RegEx.create_from_string("^[a-f0-9]{64}$")
static var _timestamp := RegEx.create_from_string(
	"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}$"
)
static var _bearer := RegEx.create_from_string("^sp_[!-~]+$")
static var _demo_code := RegEx.create_from_string(
	"^[23456789abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ]{16}$"
)
static var _country_list := COUNTRIES.split(" ")


static func _matches(pattern: RegEx, value: Variant) -> bool:
	if not value is String:
		return false
	var result := pattern.search(value)
	return result != null and result.get_end() == value.length()


static func valid_key(value: Variant, limit := 128) -> bool:
	if (
		not value is String
		or value.is_empty()
		or value.length() > limit
		or value.strip_edges().is_empty()
	):
		return false
	for i in value.length():
		var ch: int = value.unicode_at(i)
		if ch < 32 or (ch >= 127 and ch <= 159):
			return false
	return true


static func valid_base(value: Variant) -> bool:
	if not valid_key(value, 512) or not value.begins_with("https://") or not value.ends_with("/"):
		return false
	var rest: String = value.substr(8)
	var authority := rest.get_slice("/", 0)
	var parsed: Variant = Transport.HttpDriver._parse_url(value)
	return (
		parsed is Dictionary
		and parsed.port > 0
		and parsed.port <= 65535
		and not authority.is_empty()
		and not "@" in authority
		and not " " in rest
		and not "\\" in rest
		and not "?" in rest
		and not "#" in rest
	)


static func request_url(config: Dictionary) -> String:
	var origin: String = str(config.get("app_url", "")).trim_suffix("/")
	if not valid_base(origin + "/") or "/" in origin.substr(8):
		return ""
	var path := origin + "/promotions/v1"
	for name in ["workspace_id", "app_id", "environment_id"]:
		var key: Variant = config.get(name)
		if not valid_key(key) or key in [".", ".."]:
			return ""
		path += "/" + RemoteConfig.escape_segment(key)
	var store: Variant = config.get("promotions_store")
	var version: Variant = config.get("app_version")
	if (
		store not in STORES
		or not valid_key(version)
		or not _matches(_bearer, config.get("publishable_key"))
	):
		return ""
	var url := (
		path
		+ "/lineup?store="
		+ str(store)
		+ "&app_version="
		+ RemoteConfig.escape_segment(version)
	)
	var placements: Variant = config.get("promotions_placements", [])
	if not placements is Array or placements.size() > 20:
		return ""
	var seen := {}
	for key: Variant in placements:
		if not valid_key(key) or seen.has(key):
			return ""
		seen[key] = true
		url += "&placement=" + RemoteConfig.escape_segment(key)
	return url


static func _shape(value: Variant, keys: String) -> bool:
	return value is Dictionary and value.has_all(keys.split(" "))


static func _demo(value: Variant) -> bool:
	if not _shape(value, "url") or not value.url is String:
		return false
	var url: String = value.url
	if url.length() > 128 or not url.begins_with("https://"):
		return false
	var slash := url.find("/", 8)
	if slash <= 8:
		return false
	return valid_base(url.substr(0, slash + 1)) and _matches(_demo_code, url.substr(slash + 1))


static func _number(value: Variant, lo: int, hi: int, nullable := false) -> bool:
	if value == null:
		return nullable
	return (
		(value is int or value is float) and value >= lo and value <= hi and floor(value) == value
	)


static func _text(value: Variant, limit: int) -> bool:
	return value is String and value.length() > 0 and value.length() <= limit


static func _list(value: Variant, lo: int, hi: int) -> bool:
	return value is Array and value.size() >= lo and value.size() <= hi


static func _lang(value: Variant) -> bool:
	return value is String and value.length() <= 35 and _matches(_language, value)


static func _stamp(value: Variant, utc: bool) -> bool:
	if not value is String or (utc and not value.ends_with("Z")):
		return false
	var text: String = value.trim_suffix("Z") if utc else value
	if not _matches(_timestamp, text):
		return false
	var y := int(text.substr(0, 4))
	var m := int(text.substr(5, 2))
	var d := int(text.substr(8, 2))
	var leap := y % 4 == 0 and (y % 100 != 0 or y % 400 == 0)
	var days := [31, 29 if leap else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
	return (
		m >= 1
		and m <= 12
		and d >= 1
		and d <= days[m - 1]
		and int(text.substr(11, 2)) < 24
		and int(text.substr(14, 2)) < 60
		and int(text.substr(17, 2)) < 60
	)


static func _window(w: Variant) -> bool:
	if not _shape(w, "basis start end") or w.basis not in ["utc", "local"]:
		return false
	var utc: bool = w.basis == "utc"
	return (
		(w.start == null or _stamp(w.start, utc))
		and (w.end == null or _stamp(w.end, utc))
		and (w.start == null or w.end == null or w.start < w.end)
	)


static func digest(value: Variant) -> bool:
	return _matches(_digest, value)


static func matches_tag(body: String, tag: String) -> bool:
	if not _matches(_etag, tag):
		return false
	return tag.ends_with("-" + body.sha256_text() + '"')


static func _rendition(v: Variant) -> bool:
	return (
		_shape(v, "width_px height_px bytes content_type sha256")
		and _number(v.width_px, 1, 16384)
		and _number(v.height_px, 1, 16384)
		and _number(v.bytes, 1, MAX_CREATIVE)
		and v.content_type in ["image/png", "image/jpeg"]
		and digest(v.sha256)
	)


static func _variants(values: Variant) -> bool:
	if not _list(values, 1, 48):
		return false
	var seen := {}
	for v: Variant in values:
		if (
			not _shape(v, "creative_version_id kind language orientation renditions")
			or not _matches(_creative, v.creative_version_id)
			or not _lang(v.language)
		):
			return false
		if not (
			(v.kind == "icon" and v.orientation == "any")
			or (v.kind == "image" and v.orientation in ["portrait", "landscape"])
		):
			return false
		var key := "%s/%s/%s" % [v.kind, v.language.to_lower(), v.orientation]
		if seen.has(key) or not _list(v.renditions, 1, 8) or not v.renditions.all(_rendition):
			return false
		seen[key] = true
	return true


static func _entry(e: Variant) -> bool:
	if not _shape(
		e,
		(
			"promotion_key promoted_game_key store_id tier share_percent weight "
			+ "window caps countries minimum_age default_language texts variants"
		)
	):
		return false
	if (
		not valid_key(e.promotion_key)
		or not valid_key(e.promoted_game_key)
		or not valid_key(e.store_id, 255)
	):
		return false
	if (
		e.tier not in ["campaign", "normal", "filler"]
		or not _number(e.share_percent, 0, 100, true)
		or (e.tier == "filler" and e.share_percent != null)
		or not _number(e.weight, 1, 10)
	):
		return false
	if not _window(e.window) or not _number(e.minimum_age, 0, 18) or not _lang(e.default_language):
		return false
	if e.has("demo") and not _demo(e.demo):
		return false
	var caps: Variant = e.caps
	if (
		not _shape(caps, "per_day lifetime rest_after_click_days")
		or not _number(caps.per_day, 1, 2147483647, true)
		or not _number(caps.lifetime, 1, 2147483647, true)
		or not _number(caps.rest_after_click_days, 0, 365)
	):
		return false
	var seen := {}
	if e.countries is Array:
		if not _list(e.countries, 1, 249):
			return false
		for country: Variant in e.countries:
			if not country is String or country not in _country_list or seen.has(country):
				return false
			seen[country] = true
	elif e.countries != "*":
		return false
	seen.clear()
	if not _list(e.texts, 1, 16):
		return false
	for card: Variant in e.texts:
		if (
			not _shape(card, "language title line")
			or not _lang(card.language)
			or seen.has(card.language.to_lower())
		):
			return false
		if not _text(card.title, 128) or not _text(card.line, 256):
			return false
		seen[card.language.to_lower()] = true
	return _variants(e.variants)


static func _placement(p: Variant) -> bool:
	if (
		not _shape(p, "placement_key kind caps entries")
		or not valid_key(p.placement_key)
		or p.kind not in ["shelf", "native", "interstitial"]
	):
		return false
	var c: Variant = p.caps
	if (
		not _shape(c, "per_session per_day minimum_gap_minutes skip_first_session")
		or not _number(c.per_session, 1, 2147483647, true)
		or not _number(c.per_day, 1, 2147483647, true)
		or not _number(c.minimum_gap_minutes, 0, 1440)
		or not c.skip_first_session is bool
	):
		return false
	var seen := {}
	var shares := {}
	if not _list(p.entries, 0, 16):
		return false
	for e: Variant in p.entries:
		if (
			not _entry(e)
			or seen.has(e.promotion_key)
			or (shares.has(e.tier) and shares[e.tier] != e.share_percent)
		):
			return false
		seen[e.promotion_key] = true
		shares[e.tier] = e.share_percent
	return true


static func parse_lineup(body: String, store: String) -> Dictionary:
	if (
		body.is_empty()
		or body.to_utf8_buffer().size() > MAX_BODY
		or JsonMembers.ambiguous(body, true, 16)
	):
		return {}
	var parser := JSON.new()
	if (
		parser.parse(body) != OK
		or not _shape(
			parser.data,
			(
				"schema_version lineup_version store compiled_at max_age_seconds "
				+ "offline_limit_seconds host_minimum_age delivery_bases delivery "
				+ "resume_at placements"
			)
		)
	):
		return {}
	var d: Dictionary = parser.data
	if (
		not _number(d.schema_version, 1, 1)
		or d.store != store
		or store not in STORES
		or not _number(d.max_age_seconds, 300, 300)
	):
		return {}
	if (
		not _number(d.offline_limit_seconds, 3600, 86400)
		or int(d.offline_limit_seconds) % 3600 != 0
		or not _number(d.host_minimum_age, 0, 18)
	):
		return {}
	if d.delivery == "ready":
		if (
			not _number(d.lineup_version, 1, 9007199254740991)
			or d.resume_at != null
			or not _stamp(d.compiled_at, true)
		):
			return {}
		if not _list(d.delivery_bases, 1, 8) or not _list(d.placements, 0, 20):
			return {}
		var seen := {}
		for base: Variant in d.delivery_bases:
			if not valid_base(base) or seen.has(base):
				return {}
			seen[base] = true
		seen.clear()
		for p: Variant in d.placements:
			if not _placement(p) or seen.has(p.placement_key):
				return {}
			seen[p.placement_key] = true
	elif not (
		_number(d.lineup_version, 0, 0)
		and d.compiled_at == null
		and _list(d.delivery_bases, 0, 0)
		and _list(d.placements, 0, 0)
		and (
			(d.delivery == "off" and d.resume_at == null)
			or (d.delivery == "holdout" and _stamp(d.resume_at, true))
		)
	):
		return {}
	return d
