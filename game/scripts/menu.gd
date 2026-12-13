extends Control
## Main menu: "Cave Explorer" title and one big card per cave.

signal cave_chosen(cave: Dictionary)

const BG := Color(0.07, 0.08, 0.10)
const CARD := Color(0.14, 0.15, 0.18)
const CARD_HOVER := Color(0.22, 0.24, 0.29)
const ACCENT := Color(0.98, 0.78, 0.35)


func _ready() -> void:
	# Fill the whole window (this menu has no Control parent to stretch it).
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_fit_window()
	get_viewport().size_changed.connect(_fit_window)

	var bg := ColorRect.new()
	bg.color = BG
	add_child(bg)
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)

	var margin := MarginContainer.new()
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 48)
	add_child(margin)
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)

	var col := VBoxContainer.new()
	col.add_theme_constant_override("separation", 24)
	margin.add_child(col)

	var header := HBoxContainer.new()
	col.add_child(header)
	var title := Label.new()
	title.text = "Cave Explorer"
	title.add_theme_font_size_override("font_size", 64)
	title.add_theme_color_override("font_color", ACCENT)
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	header.add_child(title)
	var quit := Button.new()
	quit.text = "  Quit  "
	quit.add_theme_font_size_override("font_size", 28)
	quit.pressed.connect(func(): get_tree().quit())
	header.add_child(quit)

	var sub := Label.new()
	sub.text = "Pick a cave to fly through."
	sub.add_theme_font_size_override("font_size", 26)
	sub.add_theme_color_override("font_color", Color(0.75, 0.78, 0.82))
	col.add_child(sub)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	col.add_child(scroll)

	var grid := HFlowContainer.new()
	grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	grid.add_theme_constant_override("h_separation", 28)
	grid.add_theme_constant_override("v_separation", 28)
	scroll.add_child(grid)

	var caves := CaveLibrary.find_caves()
	if caves.is_empty():
		var none := Label.new()
		none.text = "No caves found.\nLooked in:\n  " + "\n  ".join(CaveLibrary.search_folders())
		none.add_theme_font_size_override("font_size", 26)
		grid.add_child(none)
	for cave in caves:
		grid.add_child(_make_card(cave))


func _fit_window() -> void:
	position = Vector2.ZERO
	size = get_viewport_rect().size


func _make_card(cave: Dictionary) -> Control:
	var card := Button.new()
	card.custom_minimum_size = Vector2(440, 450)
	card.focus_mode = Control.FOCUS_ALL
	card.add_theme_stylebox_override("normal", _box(CARD))
	card.add_theme_stylebox_override("hover", _box(CARD_HOVER))
	card.add_theme_stylebox_override("pressed", _box(CARD_HOVER))
	card.add_theme_stylebox_override("focus", _box(CARD_HOVER, ACCENT))
	card.pressed.connect(func(): cave_chosen.emit(cave))

	var inner := VBoxContainer.new()
	inner.set_anchors_preset(Control.PRESET_FULL_RECT)
	inner.offset_left = 16; inner.offset_top = 16; inner.offset_right = -16; inner.offset_bottom = -16
	inner.add_theme_constant_override("separation", 8)
	inner.mouse_filter = Control.MOUSE_FILTER_IGNORE
	card.add_child(inner)

	var pic := TextureRect.new()
	pic.custom_minimum_size = Vector2(408, 255)
	pic.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	pic.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	pic.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var thumb_path: String = cave["folder"].path_join(cave.get("thumbnail", "thumb.png"))
	var img := Image.load_from_file(thumb_path) if FileAccess.file_exists(thumb_path) else null
	if img:
		pic.texture = ImageTexture.create_from_image(img)
	inner.add_child(pic)

	var name_label := _label(cave.get("name", cave.get("id", "?")), 26, Color.WHITE)
	name_label.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	inner.add_child(name_label)

	var credit := _label("Scan: %s  ·  %s" % [cave.get("credit", "unknown"), cave.get("license", "licence unknown")],
		18, Color(0.80, 0.82, 0.86))
	credit.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	credit.max_lines_visible = 2
	inner.add_child(credit)

	var tris := int(cave.get("triangle_count", 0))
	var size_text := "%s download  ·  %dk triangles" % [CaveLibrary.human_size(int(cave.get("download_bytes", 0))), tris / 1000]
	inner.add_child(_label(size_text, 18, Color(0.62, 0.66, 0.72)))
	return card


func _label(text: String, size: int, color: Color) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_color", color)
	l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	l.custom_minimum_size.x = 408
	return l


func _box(color: Color, border := Color(0, 0, 0, 0)) -> StyleBoxFlat:
	var s := StyleBoxFlat.new()
	s.bg_color = color
	s.set_corner_radius_all(14)
	if border.a > 0:
		s.set_border_width_all(3)
		s.border_color = border
	return s
