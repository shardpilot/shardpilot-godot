extends RefCounted
## Local eligibility, issued display handles and consent-aware promotion interactions.

const Card := preload("res://addons/shardpilot/promotion.gd")
const Counters := preload("res://addons/shardpilot/internal/promotion_counters.gd")
const SessionLifecycle := preload("res://addons/shardpilot/internal/session_lifecycle.gd")
const SHOWN := "promotion_shown"
const CLICKED := "promotion_clicked"
const CLOSED := "promotion_closed"

var counters: Counters
var _lineup: WeakRef
var _handles := {}
var _last_session := ""
var _paused_ticks_ms := -1
var _paused_unix_ms := -1


func _init(lineup: RefCounted, state: Counters) -> void:
	_lineup = weakref(lineup)
	counters = state


func session_opened(id: String) -> void:
	if id == "":
		return
	if _last_session != "" and _last_session != id:
		counters.start_session()
		_paused_ticks_ms = -1
	_last_session = id


func pause(sample: Array[int]) -> void:
	if _paused_ticks_ms < 0:
		_paused_unix_ms = sample[0]
		_paused_ticks_ms = sample[1]


func resume(sample: Array[int], timeout_ms: int) -> void:
	if _paused_ticks_ms < 0:
		return
	if SessionLifecycle.elapsed_ms(sample, _paused_unix_ms, _paused_ticks_ms) >= timeout_ms:
		counters.start_session()
		_last_session = ""
	_paused_ticks_ms = -1


static func _languages(requested: Variant, fallback: String) -> Array:
	var language: String = requested.to_lower() if requested is String else ""
	var order := []
	for item in [language, language.get_slice("-", 0), fallback.to_lower()]:
		if item != "" and not order.has(item):
			order.append(item)
	return order


static func local_stamp(now: int) -> String:
	var offset := int(Time.get_time_zone_from_system().bias)
	return Time.get_datetime_string_from_unix_time(floori(now / 1000.0) + offset * 60)


static func in_window(window: Dictionary, utc: String, local: String) -> bool:
	var stamp := utc if window.basis == "utc" else local
	return (
		(window.start == null or stamp >= str(window.start))
		and (window.end == null or stamp < str(window.end))
	)


static func _text(rows: Array, languages: Array) -> Dictionary:
	for lang: String in languages:
		for row: Dictionary in rows:
			if row.language.to_lower() == lang:
				return row
	return {}


func _creative(
	entry: Dictionary, kind: String, languages: Array, orientation: Variant
) -> Dictionary:
	var lineup: Variant = _lineup.get_ref()
	for lang: String in languages:
		for variant: Dictionary in entry.variants:
			if variant.language.to_lower() != lang:
				continue
			var icon: bool = variant.kind == "icon" and kind in ["shelf", "native"]
			var image: bool = (
				variant.kind == "image" and kind != "shelf" and variant.orientation == orientation
			)
			if not (icon or image):
				continue
			for file: Dictionary in variant.renditions:
				if kind == "shelf" and (file.width_px > 1024 or file.height_px > 1024):
					continue
				var path: String = lineup._media.cached(file)
				if path != "":
					return {
						"creative_version_id": variant.creative_version_id,
						"file": file,
						"path": path
					}
	return {}


func _candidates(
	store: Variant, key: Variant, context: Variant, apply_caps: bool, only_promotion := ""
) -> Array:
	var out := []
	var lineup: Variant = _lineup.get_ref()
	if lineup == null or not lineup._alive() or not context is Dictionary:
		return out
	var child: bool = context.get("child", false) == true
	counters.observe_child(child)
	if not context.get("child", false) is bool or not context.get("offline", false) is bool:
		return out
	if (
		context.get("presentation_allowed") != true
		or not lineup._usable()
		or (context.get("offline") != true and not lineup._fresh())
	):
		return out
	var doc: Dictionary = lineup._document
	if doc.delivery != "ready" or doc.store != store:
		return out
	var age: Variant = context.get("age")
	if age == null:
		age = doc.host_minimum_age
	if not (age is int or age is float) or not is_finite(age) or age < 0 or age != floor(age):
		return out
	if child:
		age = minf(age, 17)
	var now: int = lineup._clock.unix_ms()
	var utc: String = lineup._clock.iso_utc(now)
	var local := local_stamp(now)
	var day := int(local.left(10).replace("-", ""))
	for placement: Dictionary in doc.placements:
		if placement.placement_key != key:
			continue
		for entry: Dictionary in placement.entries:
			if only_promotion != "" and entry.promotion_key != only_promotion:
				continue
			if age < entry.minimum_age or not in_window(entry.window, utc, local):
				continue
			var languages := _languages(context.get("language"), entry.default_language)
			var text := _text(entry.texts, languages)
			if text.is_empty():
				continue
			var card := _creative(entry, placement.kind, languages, context.get("orientation"))
			if card.is_empty():
				continue
			card.merge(
				{
					"tag": lineup._tag,
					"kind": placement.kind,
					"placement_key": key,
					"store": store,
					"promotion_key": entry.promotion_key,
					"promoted_game_key": entry.promoted_game_key,
					"store_id": entry.store_id,
					"demo_url": str(entry.demo.url) if entry.has("demo") else "",
					"title": text.title,
					"line": text.line,
					"window": entry.window,
					"tier": entry.tier,
					"share": entry.share_percent,
					"weight": entry.weight,
					"placement_caps": placement.caps,
					"caps": entry.caps,
					"place_count_key": ("place/" + str(key)).sha256_text(),
					"promo_count_key": ("promo/" + str(entry.promotion_key)).sha256_text()
				}
			)
			if not apply_caps or counters.allows(card, now, day):
				out.append(card)
	return out


func ready(store: Variant, key: Variant, context: Variant) -> bool:
	var cards := _candidates(store, key, context, true)
	var only_filler := not cards.is_empty()
	for card: Dictionary in cards:
		if card.kind == "shelf":
			return true
		if card.tier != "filler":
			if card.share == null or card.share > 0:
				return true
			only_filler = false
	return only_filler


func _weighted(cards: Array) -> Array:
	var total := 0
	for card: Dictionary in cards:
		total += int(card.weight)
	var rng: RandomNumberGenerator = _lineup.get_ref()._host.get_ref()._rng
	var roll := rng.randi_range(1, total)
	for card: Dictionary in cards:
		roll -= int(card.weight)
		if roll <= 0:
			return [card]
	return []


func _select(cards: Array) -> Array:
	if cards.is_empty() or cards[0].kind == "shelf":
		return cards
	var rng: RandomNumberGenerator = _lineup.get_ref()._host.get_ref()._rng
	var roll := rng.randi_range(1, 100)
	var remaining := 100
	var ordinary := false
	for tier in ["campaign", "normal"]:
		var group := cards.filter(func(c: Dictionary) -> bool: return c.tier == tier)
		if group.is_empty():
			continue
		ordinary = true
		var share := remaining if group[0].share == null else mini(remaining, int(group[0].share))
		if roll <= share:
			return _weighted(group)
		roll -= share
		remaining -= share
	return [] if ordinary else _weighted(cards)


func cards(store: Variant, placement: Variant, context: Variant) -> Array:
	var handles := []
	for id: int in _handles.keys():
		if _handles[id].ref.get_ref() == null:
			_handles.erase(id)
	for row: Dictionary in _select(_candidates(store, placement, context, true)):
		var card := Card.new()
		card.title = row.title
		card.line = row.line
		card.local_image_path = row.path
		card.placement_key = row.placement_key
		card.promotion_key = row.promotion_key
		card.promoted_game_key = row.promoted_game_key
		card.creative_version_id = row.creative_version_id
		card.store = row.store
		_handles[card.get_instance_id()] = {"ref": weakref(card), "row": row, "shown": false}
		handles.append(card)
	return handles


func _state(card: Variant) -> Dictionary:
	var lineup: Variant = _lineup.get_ref()
	if lineup == null or not lineup._alive() or not card is Card or not is_instance_valid(card):
		return {}
	var state: Dictionary = _handles.get(card.get_instance_id(), {})
	return state if not state.is_empty() and state.ref.get_ref() == card else {}


func current_row(card: Variant, context: Variant, apply_caps: bool) -> Dictionary:
	var state := _state(card)
	if state.is_empty():
		return {}
	var held: Dictionary = state.row
	for row: Dictionary in _candidates(
		held.store, held.placement_key, context, apply_caps, held.promotion_key
	):
		if (
			row.tag == held.tag
			and row.creative_version_id == held.creative_version_id
			and row.file.sha256 == held.file.sha256
		):
			return row
	return {}


static func properties(row: Dictionary, preview := false) -> Dictionary:
	return {
		"placement_key": row.placement_key,
		"promotion_key": row.promotion_key,
		"creative_version_id": row.creative_version_id,
		"promoted_app_key": row.promoted_game_key,
		"store": row.store,
		"preview": preview
	}


func shelf_current(cards_to_check: Array, context: Dictionary) -> Array:
	var active := []
	var lineup: Variant = _lineup.get_ref()
	if (
		lineup == null
		or context.get("presentation_allowed") != true
		or not lineup._usable()
		or lineup._document.get("delivery") != "ready"
		or (context.get("offline") != true and not lineup._shelf_fresh())
	):
		return active
	var now: int = lineup._clock.unix_ms()
	var utc: String = lineup._clock.iso_utc(now)
	var local := local_stamp(now)
	for handle: Variant in cards_to_check:
		var state := _state(handle)
		if (
			not state.is_empty()
			and state.shown
			and state.row.tag == lineup._tag
			and in_window(state.row.window, utc, local)
		):
			active.append(handle)
	return active


func action(card: Variant, context: Variant, name: String, require_current := false) -> bool:
	var state := _state(card)
	if state.is_empty() or name not in [SHOWN, CLICKED, CLOSED] or state.shown != (name != SHOWN):
		return false
	var owner: Variant = _lineup.get_ref()._host.get_ref()
	var now: int = owner._clock.unix_ms()
	var day := int(local_stamp(now).left(10).replace("-", ""))
	if name == SHOWN:
		var eligible := current_row(card, context, true)
		if eligible.is_empty() or not counters.record(eligible, now, day, false):
			return false
		state.shown = true
	elif name == CLICKED:
		if not context is Dictionary:
			return false
		var eligible := current_row(card, context, false)
		if context.get("presentation_allowed") != true or (require_current and eligible.is_empty()):
			return false
		# A host can report a displayed card after the lineup needs revalidation.
		if not counters.record(state.row, now, day, true):
			return false
	else:
		_handles.erase(card.get_instance_id())
	owner.record_promotion_event(name, properties(state.row), now)
	return true


func is_demo_fresh(context: Variant) -> bool:
	var lineup: Variant = _lineup.get_ref()
	return (
		lineup != null
		and lineup._alive()
		and context is Dictionary
		and context.get("presentation_allowed") == true
		and context.get("offline") != true
		and lineup._fresh()
	)


static func _demo_url_for_row(row: Dictionary) -> String:
	if row.is_empty() or str(row.get("demo_url", "")) == "":
		return ""
	var id: String = row.store_id
	var pattern := "^[0-9]+$" if row.store == "app_store" else "^[A-Za-z0-9._]+$"
	if not RegEx.create_from_string(pattern).search(id):
		return ""
	return row.demo_url + "#" + row.store + ":" + id


func row_has_demo(row: Dictionary) -> bool:
	return _demo_url_for_row(row) != ""


func has_demo(card: Variant, context: Variant) -> bool:
	return _demo_target(card, context, false) != ""


func demo_for_play(card: Variant, context: Variant) -> String:
	return _demo_target(card, context, true)


func _demo_target(card: Variant, context: Variant, require_shown: bool) -> String:
	var state := _state(card)
	if state.is_empty() or (require_shown and not state.shown) or not is_demo_fresh(context):
		return ""
	return _demo_url_for_row(current_row(card, context, false))


func listing_for_click(card: Variant, context: Variant) -> String:
	var state := _state(card)
	if state.is_empty():
		return ""
	var row: Dictionary = state.row
	var id: String = row.store_id
	var pattern := "^[0-9]+$" if row.store == "app_store" else "^[A-Za-z0-9._]+$"
	if not RegEx.create_from_string(pattern).search(id) or not action(card, context, CLICKED, true):
		return ""
	if row.store == "app_store":
		return "https://apps.apple.com/app/id" + id
	return "https://play.google.com/store/apps/details?id=" + id
