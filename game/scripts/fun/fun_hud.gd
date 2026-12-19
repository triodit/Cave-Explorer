extends Control
## Small readouts for the fun modes, bottom left: battery bar and supplies, or the scanner's state.

var explorer: CaveExplorer
var scanner: CaveScanner

var _text := Label.new()
var _bar := ProgressBar.new()
var _fill := StyleBoxFlat.new()


func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	var box := VBoxContainer.new()
	box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(box)
	box.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_LEFT)
	box.grow_vertical = Control.GROW_DIRECTION_BEGIN
	box.offset_left = 20
	box.offset_bottom = -76
	_text.add_theme_font_size_override("font_size", 20)
	_text.add_theme_color_override("font_color", Color(1, 1, 1, 0.8))
	_text.add_theme_color_override("font_outline_color", Color.BLACK)
	_text.add_theme_constant_override("outline_size", 5)
	box.add_child(_text)
	_bar.custom_minimum_size = Vector2(240, 12)
	_bar.show_percentage = false
	_bar.max_value = 1.0
	_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_fill.set_corner_radius_all(4)
	_bar.add_theme_stylebox_override("fill", _fill)
	box.add_child(_bar)
	var from = explorer if explorer else scanner
	from.changed.connect(refresh)
	refresh()


func refresh() -> void:
	if explorer:
		_text.text = "Batteries %d   Glowsticks %d   Candles %d" % [explorer.batteries, explorer.sticks, explorer.candles]
		_bar.value = explorer.charge
		_fill.bg_color = Color(0.95, 0.3, 0.2) if explorer.charge < CaveExplorer.LOW else Color(0.95, 0.85, 0.5)
		_bar.modulate.a = 0.9 if explorer.lamp_on else 0.35
	else:
		_text.text = "%s dots   beam %d\u00b0   %s" % [_thousands(scanner.dots), int(scanner.cone * 2.0),
				"true colour" if scanner.full_colour else "rainbow"]
		_bar.value = scanner.sweep_at if scanner.sweep_at >= 0.0 else 1.0
		_fill.bg_color = Color(0.4, 0.8, 1.0)


static func _thousands(n: int) -> String:
	return str(n) if n < 1000 else "%d,%03d" % [n / 1000, n % 1000] if n < 1000000 else "%.2f million" % (n / 1e6)
