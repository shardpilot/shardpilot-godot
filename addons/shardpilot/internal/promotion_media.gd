extends RefCounted
## Content-addressed, byte-verified creative files, shared across lineup scopes.

const Wire := preload("res://addons/shardpilot/internal/promotion_wire.gd")
const Storage := preload("res://addons/shardpilot/internal/storage.gd")
const PREFIX := "promotion-media."
const INDEX := "promotion-media-order"
const MAX_FILES := 256
const BYTE_BUDGET := 30000000 - 131500

var _storage: Storage
var _order: Array = []


func _init(storage: Storage) -> void:
	_storage = storage
	var saved: Variant = storage.read_record({}, INDEX, 18000)
	if saved is Array and saved.size() <= MAX_FILES:
		for digest: Variant in saved:
			if Wire.digest(digest) and not _order.has(digest):
				_order.append(digest)


static func _path(digest: String) -> String:
	return Storage.BASE_DIR.path_join(PREFIX + digest + ".bin")


static func _verified(bytes: PackedByteArray, file: Dictionary) -> bool:
	if bytes.size() != int(file.bytes) or bytes.is_empty() or bytes.size() > Wire.MAX_CREATIVE:
		return false
	var hash := HashingContext.new()
	hash.start(HashingContext.HASH_SHA256)
	hash.update(bytes)
	return hash.finish().hex_encode() == file.sha256


func _touch(digest: String) -> void:
	if not _order.is_empty() and _order.back() == digest:
		return
	_order.erase(digest)
	_order.append(digest)
	if _order.size() > MAX_FILES:
		_order.pop_front()
	_storage.write_record({}, INDEX, _order, false)


## Return a local path only after checking the current bytes against the advertised rendition.
func cached(file: Dictionary) -> String:
	if not Wire.digest(file.get("sha256")):
		return ""
	var size := int(file.get("bytes", 0))
	if size <= 0 or size > Wire.MAX_CREATIVE:
		return ""
	var path := _path(file.sha256)
	var handle := FileAccess.open(path, FileAccess.READ)
	if handle == null:
		return ""
	var bytes := handle.get_buffer(size) if handle.get_length() == size else PackedByteArray()
	handle.close()
	if not _verified(bytes, file):
		_storage.remove_cache_file(path)
		return ""
	_touch(file.sha256)
	return path


func store(file: Dictionary, bytes: PackedByteArray) -> bool:
	if not Wire.digest(file.get("sha256")) or not _verified(bytes, file):
		return false
	var sizes := {}
	var total := 0
	var dir := DirAccess.open(Storage.BASE_DIR)
	if dir != null:
		for name in dir.get_files():
			if not name.begins_with(PREFIX) or not name.ends_with(".bin"):
				continue
			var digest := name.trim_prefix(PREFIX).trim_suffix(".bin")
			if not Wire.digest(digest) or digest == file.sha256:
				continue
			var handle := FileAccess.open(_path(digest), FileAccess.READ)
			if handle == null:
				return false
			sizes[digest] = handle.get_length()
			total += int(sizes[digest])
			handle.close()
	# Files missing from the last persisted access order are the oldest.
	var oldest: Array = sizes.keys().filter(func(d: String) -> bool: return not _order.has(d))
	oldest.append_array(_order)
	for digest: Variant in oldest:
		if total + bytes.size() <= BYTE_BUDGET and sizes.size() < MAX_FILES:
			break
		if sizes.has(digest):
			if not _storage.remove_cache_file(_path(digest)):
				return false
			total -= int(sizes[digest])
			sizes.erase(digest)
			_order.erase(digest)
	if not _storage.store_cache_bytes(_path(file.sha256), bytes):
		return false
	_touch(file.sha256)
	return true
