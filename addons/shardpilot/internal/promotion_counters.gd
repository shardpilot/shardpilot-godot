extends RefCounted
## Frequency caps belong to the host app. Durable counters require their own consent.

const Storage := preload("res://addons/shardpilot/internal/storage.gd")
const Wire := preload("res://addons/shardpilot/internal/promotion_wire.gd")
const MAX_ROWS := 1024
const RECORD := "promotion-counters"
const MAX_EXACT := 9007199254740991
const EMPTY_ROW := {"day": 0, "today": 0, "total": 0, "shown": 0, "clicked": 0}

var _storage: Storage
var _scope: Dictionary
var _fingerprint: String
var _rows: Variant
var _prior := {}
var _session := {}
var _interstitials := 0
var _granted := false
var _child := false
var _returning := false
var _visited := false
var _returned_in_memory := false
var _purge_owed := false


func _init(config: Dictionary, storage: Storage) -> void:
	_storage = storage
	_scope = {"workspace_id": config.workspace_id, "app_id": config.app_id}
	var host := [config.app_url, config.workspace_id, config.app_id, config.environment_id]
	_fingerprint = JSON.stringify(host).sha256_text()


func consent(granted: bool, child: bool) -> bool:
	_child = child
	_granted = granted and not child
	if not _granted:
		_rows = null
		_returning = false
		_purge_owed = true
	return retry_purge()


func retry_purge() -> bool:
	if _purge_owed:
		_purge_owed = not _storage.remove_record(_scope, RECORD)
	return not _purge_owed


func observe_child(child: bool) -> void:
	if child and not _child:
		consent(false, true)
	else:
		retry_purge()
	_child = child


func start_session() -> void:
	_returned_in_memory = _returned_in_memory or _visited
	_visited = false
	_prior.clear()
	_session.clear()
	_interstitials = 0


func _begin() -> bool:
	if not _granted:
		return true
	if _purge_owed:
		return false
	if _rows != null:
		return true
	return _load_granted()


func _load_granted() -> bool:
	var exists := _storage.record_file_exists(_scope, RECORD)
	var saved: Variant = _storage.read_record(_scope, RECORD, 262144) if exists else null
	if (
		not exists
		or (saved is Dictionary and saved.get("scope") is String and saved.scope != _fingerprint)
	):
		if not _storage.write_record(_scope, RECORD, {"scope": _fingerprint, "rows": {}}, false):
			return false
		_rows = {}
		return true
	if (
		not saved is Dictionary
		or saved.get("scope") != _fingerprint
		or not _valid_rows(saved.get("rows"))
	):
		return false
	_rows = saved.rows
	_returning = true
	return true


static func _valid_rows(record: Variant) -> bool:
	if not record is Dictionary or record.size() > MAX_ROWS:
		return false
	for key: Variant in record:
		var row: Variant = record[key]
		if not Wire.digest(key) or not row is Dictionary or row.size() != EMPTY_ROW.size():
			return false
		for field: String in EMPTY_ROW:
			if (
				not row.has(field)
				or not (row[field] is int or row[field] is float)
				or not is_finite(row[field])
				or row[field] != floor(row[field])
				or row[field] < 0
				or row[field] > MAX_EXACT
			):
				return false
		if row.today > row.total:
			return false
	return true


static func _today(row: Dictionary, day: int) -> int:
	return int(row.today) if day <= int(row.day) else 0


func _lookup(key: String, day: int) -> Dictionary:
	var stored: Dictionary = _rows.get(key, EMPTY_ROW) if _rows != null else EMPTY_ROW
	var memory: Dictionary = _prior.get(key, EMPTY_ROW)
	return {
		"today": _today(stored, day) + _today(memory, day),
		"total": int(stored.total) + int(memory.total),
		"shown": maxi(int(stored.shown), int(memory.shown)),
		"clicked": maxi(int(stored.clicked), int(memory.clicked))
	}


static func _below(value: int, limit: Variant) -> bool:
	return limit == null or value < int(limit)


static func _elapsed(now: int, previous: int, gap: int) -> bool:
	return previous == 0 or gap == 0 or now - previous >= gap


func allows(card: Dictionary, now: int, day: int) -> bool:
	if card.kind == "shelf":
		return true
	_visited = true
	if not _begin() or (not _granted and card.kind == "interstitial" and _interstitials > 0):
		return false
	var p := _lookup(card.place_count_key, day)
	var e := _lookup(card.promo_count_key, day)
	return (
		(not card.placement_caps.skip_first_session or _returning or _returned_in_memory)
		and _below(_session.get(card.place_count_key, 0), card.placement_caps.per_session)
		and _below(p.today, card.placement_caps.per_day)
		and _below(e.today, card.caps.per_day)
		and _below(e.total, card.caps.lifetime)
		and _elapsed(now, p.shown, int(card.placement_caps.minimum_gap_minutes) * 60000)
		and _elapsed(now, e.clicked, int(card.caps.rest_after_click_days) * 86400000)
	)


func record(card: Dictionary, now: int, day: int, click: bool) -> bool:
	if card.kind == "shelf":
		return true
	if not _begin() or (not click and not allows(card, now, day)):
		return false
	var rows: Dictionary = _rows if _granted else _prior
	var keys := [card.promo_count_key] if click else [card.promo_count_key, card.place_count_key]
	var needed := rows.size()
	for key: String in keys:
		if not rows.has(key):
			needed += 1
	if needed > MAX_ROWS:
		return false
	var updated := rows.duplicate()
	for key: String in keys:
		var row: Dictionary = rows.get(key, EMPTY_ROW).duplicate()
		if click:
			row.clicked = maxi(int(row.clicked), now)
		else:
			if row.total >= MAX_EXACT:
				return false
			row.today = _today(row, day) + 1
			row.day = maxi(day, int(row.day))
			row.total = int(row.total) + 1
			row.shown = maxi(now, int(row.shown))
		updated[key] = row
	if _granted:
		if not _storage.write_record(
			_scope, RECORD, {"scope": _fingerprint, "rows": updated}, false
		):
			return false
		_rows = updated
	else:
		_prior = updated
	if not click:
		_session[card.place_count_key] = int(_session.get(card.place_count_key, 0)) + 1
		if card.kind == "interstitial":
			_interstitials += 1
	return true
