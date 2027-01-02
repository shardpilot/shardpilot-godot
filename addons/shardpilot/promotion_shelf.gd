class_name ShardPilotPromotionShelf
extends VBoxContainer
## A More Games shelf. Call update_context when local presentation eligibility changes.

var _sdk: WeakRef
var _context := {}
var _visible_cards: Array = []
var _dismissed := false


static func _be16(bytes: PackedByteArray, at: int) -> int:
	return int(bytes[at]) * 256 + int(bytes[at + 1])


static func _source_size(bytes: PackedByteArray, mime: String) -> Vector2i:
	if (
		mime == "image/png"
		and bytes.size() >= 33
		and bytes.slice(0, 8).hex_encode() == "89504e470d0a1a0a"
		and bytes.slice(8, 16).hex_encode() == "0000000d49484452"
	):
		var w := _be16(bytes, 16) * 65536 + _be16(bytes, 18)
		var h := _be16(bytes, 20) * 65536 + _be16(bytes, 22)
		if w <= 1024 and h <= 1024:
			return Vector2i(w, h)
	elif mime == "image/jpeg" and bytes.size() >= 4 and _be16(bytes, 0) == 0xffd8:
		var at := 2
		while at + 3 < bytes.size() and bytes[at] == 0xff:
			while at < bytes.size() and bytes[at] == 0xff:
				at += 1
			if at + 2 >= bytes.size():
				break
			var marker := int(bytes[at])
			at += 1
			if marker == 0xda or marker == 0xd9:
				break
			var length := _be16(bytes, at)
			if length < 2 or at + length > bytes.size():
				break
			if (
				(
					marker
					in [
						0xc0, 0xc1, 0xc2, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf
					]
				)
				and length >= 8
			):
				return Vector2i(_be16(bytes, at + 5), _be16(bytes, at + 3))
			at += length
	return Vector2i.ZERO


static func _icon(data: Dictionary) -> Texture2D:
	var file: Dictionary = data.file
	var size := Vector2i(int(file.width_px), int(file.height_px))
	if size.x <= 0 or size.y <= 0 or size.x > 1024 or size.y > 1024:
		return null
	var handle := FileAccess.open(data.path, FileAccess.READ)
	if handle == null or handle.get_length() != int(file.bytes):
		return null
	var bytes := handle.get_buffer(int(file.bytes))
	handle.close()
	var hash := HashingContext.new()
	hash.start(HashingContext.HASH_SHA256)
	hash.update(bytes)
	if hash.finish().hex_encode() != file.sha256 or _source_size(bytes, file.content_type) != size:
		return null
	var image := Image.new()
	var result := (
		image.load_png_from_buffer(bytes)
		if file.content_type == "image/png"
		else image.load_jpg_from_buffer(bytes)
	)
	if result != OK or image.get_size() != size:
		return null
	return ImageTexture.create_from_image(image)


static func _play_style(color: Color) -> StyleBoxFlat:
	var style := StyleBoxFlat.new()
	style.bg_color = color
	style.set_corner_radius_all(4)
	style.content_margin_left = 12.0
	style.content_margin_right = 12.0
	return style


func _build_demo_row(button: Button, handle: ShardPilotPromotion, demo_fresh: bool) -> Dictionary:
	button.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	button.pressed.connect(_card_pressed.bind(handle))
	var box := HBoxContainer.new()
	box.add_child(button)
	var play := Button.new()
	play.text = "Play"
	play.custom_minimum_size.y = 64
	play.add_theme_stylebox_override("normal", _play_style(Color(0.16, 0.45, 0.88)))
	play.add_theme_stylebox_override("hover", _play_style(Color(0.22, 0.52, 0.94)))
	play.add_theme_stylebox_override("pressed", _play_style(Color(0.12, 0.38, 0.78)))
	play.add_theme_color_override("font_color", Color.WHITE)
	play.add_theme_color_override("font_hover_color", Color.WHITE)
	play.add_theme_color_override("font_pressed_color", Color.WHITE)
	play.visible = demo_fresh
	play.pressed.connect(_played.bind(handle))
	box.add_child(play)
	var open_btn := Button.new()
	open_btn.text = "Open"
	open_btn.flat = true
	open_btn.custom_minimum_size.y = 64
	open_btn.visible = demo_fresh
	open_btn.pressed.connect(_clicked.bind(handle))
	box.add_child(open_btn)
	return {"node": box, "card": handle, "play": play, "open": open_btn}


func populate(sdk: Node, store: String, placement: String, context: Dictionary, limit: int) -> bool:
	_sdk = weakref(sdk)
	_context = context.duplicate()
	if not is_visible_in_tree() or limit < 1 or limit > 20:
		return false
	for handle: ShardPilotPromotion in sdk.promotion_lineup(store, placement, context):
		if _visible_cards.size() >= limit:
			break
		var data: Dictionary = sdk._shelf_card(handle, context)
		if data.is_empty():
			continue
		var icon := _icon(data)
		if icon == null:
			continue
		var button := Button.new()
		button.text = str(data.title) + "\n" + str(data.line)
		button.icon = icon
		button.expand_icon = true
		button.custom_minimum_size.y = 64
		var entry: Dictionary
		if bool(data.get("has_demo", false)):
			entry = _build_demo_row(button, handle, bool(data.get("demo_fresh", false)))
		else:
			button.pressed.connect(_clicked.bind(handle))
			entry = {"node": button, "card": handle, "play": null, "open": null}
		add_child(entry.node)
		if is_visible_in_tree() and sdk.report_promotion_shown(handle, context):
			_visible_cards.append(entry)
		else:
			entry.node.queue_free()
	return not _visible_cards.is_empty()


func _card_pressed(card: ShardPilotPromotion) -> void:
	var sdk: Variant = _sdk.get_ref()
	if sdk == null or _dismissed or not is_visible_in_tree():
		return
	if sdk._shelf_demo_fresh(_context):
		sdk.open_promotion_demo(card, _context)
	else:
		sdk.open_promotion_store(card, _context)


func _clicked(card: ShardPilotPromotion) -> void:
	var sdk: Variant = _sdk.get_ref()
	if sdk != null and not _dismissed and is_visible_in_tree():
		sdk.open_promotion_store(card, _context)


func _played(card: ShardPilotPromotion) -> void:
	var sdk: Variant = _sdk.get_ref()
	if sdk != null and not _dismissed and is_visible_in_tree():
		sdk.open_promotion_demo(card, _context)


func update_context(context: Variant) -> bool:
	if _dismissed or _sdk == null:
		return false
	if not context is Dictionary:
		dismiss()
		return false
	var sdk: Variant = _sdk.get_ref()
	if sdk != null and context.get("child") == true:
		sdk.set_promotions_counters_consent(false, true)
	if (
		sdk == null
		or context.get("presentation_allowed") != true
		or context.get("age") != _context.get("age")
		or context.get("language") != _context.get("language")
		or context.get("child", false) != _context.get("child", false)
	):
		dismiss()
		return false
	_context = context.duplicate()
	_refresh_visible()
	return not _dismissed


func _process(_delta: float) -> void:
	if _sdk != null and not _dismissed:
		_refresh_visible()


func _refresh_visible() -> void:
	var sdk: Variant = _sdk.get_ref()
	if sdk == null or not is_visible_in_tree():
		dismiss()
		return
	var cards := _visible_cards.map(func(item: Dictionary) -> Variant: return item.card)
	var current: Array = sdk._shelf_current(cards, _context)
	var demo_fresh: bool = sdk._shelf_demo_fresh(_context)
	for i in range(_visible_cards.size() - 1, -1, -1):
		var item: Dictionary = _visible_cards[i]
		if item.card not in current:
			sdk.report_promotion_closed(item.card)
			item.node.queue_free()
			_visible_cards.remove_at(i)
		elif item.play != null:
			item.play.visible = demo_fresh
			if item.open != null:
				item.open.visible = demo_fresh
	if _visible_cards.is_empty():
		dismiss()


func _close_cards() -> void:
	if _dismissed:
		return
	_dismissed = true
	var sdk: Variant = _sdk.get_ref() if _sdk != null else null
	if sdk != null:
		for item: Dictionary in _visible_cards:
			sdk.report_promotion_closed(item.card)
	_visible_cards.clear()


func dismiss() -> void:
	_close_cards()
	hide()
	queue_free()


func _exit_tree() -> void:
	_close_cards()
