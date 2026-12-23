class_name CreatorUI
extends RefCounted
## The look of Cave Level Creator, and small helpers to build its screens.

const BG := Color(0.07, 0.085, 0.095)
const CARD := Color(0.13, 0.15, 0.165)
const FIELD := Color(0.08, 0.095, 0.105)
const ACCENT := Color(0.38, 0.82, 0.78)
const DIM := Color(0.63, 0.69, 0.72)
const GOOD := Color(0.55, 0.85, 0.55)
const WARN := Color(1.0, 0.78, 0.4)
const BAD := Color(1.0, 0.56, 0.5)


static func theme() -> Theme:
	var t := Theme.new()
	t.default_font_size = 18
	for kind in ["Button", "OptionButton"]:
		t.set_stylebox("normal", kind, box(Color(0.2, 0.23, 0.25), 6, 12, 7))
		t.set_stylebox("hover", kind, box(Color(0.27, 0.31, 0.33), 6, 12, 7))
		t.set_stylebox("pressed", kind, box(Color(0.16, 0.19, 0.2), 6, 12, 7))
		t.set_stylebox("disabled", kind, box(Color(0.15, 0.17, 0.18), 6, 12, 7))
		t.set_stylebox("focus", kind, StyleBoxEmpty.new())
		t.set_color("font_disabled_color", kind, Color(1, 1, 1, 0.3))
	t.set_stylebox("normal", "LineEdit", box(FIELD, 6, 10, 7, Color(1, 1, 1, 0.14)))
	t.set_stylebox("focus", "LineEdit", box(Color(0, 0, 0, 0), 6, 10, 7, ACCENT))
	t.set_color("font_placeholder_color", "LineEdit", Color(1, 1, 1, 0.35))
	for state in ["normal", "hover", "pressed", "hover_pressed", "disabled", "focus"]:
		t.set_stylebox(state, "CheckBox", StyleBoxEmpty.new())
	t.set_color("checkbox_unchecked_color", "CheckBox", Color(0.6, 0.66, 0.69))
	t.set_color("checkbox_checked_color", "CheckBox", ACCENT)
	t.set_stylebox("background", "ProgressBar", box(FIELD, 6, 0, 0))
	t.set_stylebox("fill", "ProgressBar", box(ACCENT.darkened(0.15), 6, 0, 0))
	return t


static func box(color: Color, radius := 10, side := 18, top := 16, border := Color(0, 0, 0, 0)) -> StyleBoxFlat:
	var s := StyleBoxFlat.new()
	s.bg_color = color
	s.set_corner_radius_all(radius)
	s.content_margin_left = side
	s.content_margin_right = side
	s.content_margin_top = top
	s.content_margin_bottom = top
	if border.a > 0.0:
		s.set_border_width_all(1)
		s.border_color = border
	return s


## A full-window page with a background; returns the column to put things in.
static func page(on: Control, width := 0.0) -> VBoxContainer:
	on.theme = theme()
	on.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var bg := ColorRect.new()
	bg.color = BG
	on.add_child(bg)
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var margin := MarginContainer.new()
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 40)
	on.add_child(margin)
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var col := column(margin, 16)
	if width > 0.0:
		col.custom_minimum_size.x = width
		col.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	return col


static func column(parent: Node, gap := 10) -> VBoxContainer:
	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", gap)
	parent.add_child(v)
	return v


static func row(parent: Node, gap := 10) -> HBoxContainer:
	var h := HBoxContainer.new()
	h.add_theme_constant_override("separation", gap)
	parent.add_child(h)
	return h


static func card(parent: Node) -> VBoxContainer:
	var p := PanelContainer.new()
	p.add_theme_stylebox_override("panel", box(CARD))
	parent.add_child(p)
	return column(p, 10)


static func label(parent: Node, text: String, size := 18, color := Color.WHITE, wrap := false) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_color", color)
	if wrap:
		l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	parent.add_child(l)
	return l


static func button(parent: Node, text: String, action: Callable, main := false) -> Button:
	var b := Button.new()
	b.text = text
	b.focus_mode = Control.FOCUS_NONE       # so Space and Enter never press it by accident
	if main:
		b.add_theme_stylebox_override("normal", box(ACCENT.darkened(0.12), 6, 18, 9))
		b.add_theme_stylebox_override("hover", box(ACCENT, 6, 18, 9))
		b.add_theme_stylebox_override("pressed", box(ACCENT.darkened(0.3), 6, 18, 9))
		b.add_theme_stylebox_override("disabled", box(Color(0.17, 0.22, 0.22), 6, 18, 9))
		for c in ["font_color", "font_hover_color", "font_pressed_color"]:
			b.add_theme_color_override(c, Color(0.03, 0.09, 0.09))
	b.pressed.connect(action)
	parent.add_child(b)
	return b


static func field(parent: Node, text: String, hint := "", max_length := 200) -> LineEdit:
	var e := LineEdit.new()
	e.text = text
	e.placeholder_text = hint
	e.max_length = max_length
	e.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	parent.add_child(e)
	return e


static func spacer(parent: Node) -> void:
	var s := Control.new()
	s.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	s.size_flags_vertical = Control.SIZE_EXPAND_FILL
	parent.add_child(s)


## A box in the middle of the window over everything else. Returns [root, column]; free root to close it.
static func dialog(on: Node, title: String, width := 640.0) -> Array:
	var root := ColorRect.new()
	root.color = Color(0, 0, 0, 0.6)
	root.theme = theme()
	on.add_child(root)
	root.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var middle := CenterContainer.new()
	root.add_child(middle)
	middle.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var p := PanelContainer.new()
	p.add_theme_stylebox_override("panel", box(CARD, 12, 28, 24, Color(1, 1, 1, 0.12)))
	middle.add_child(p)
	var col := column(p, 14)
	col.custom_minimum_size.x = width
	label(col, title, 26)
	return [root, col]


## A question with a few answers: [[text, Callable], ...]. The last one is the prominent one.
static func ask(on: Node, title: String, text: String, answers: Array) -> Control:
	var d := dialog(on, title, 560)
	label(d[1], text, 18, Color(0.85, 0.88, 0.9), true)
	var r := row(d[1])
	r.alignment = BoxContainer.ALIGNMENT_END
	for i in answers.size():
		var action: Callable = answers[i][1]
		button(r, answers[i][0], func():
			d[0].queue_free()
			action.call(), i == answers.size() - 1)
	return d[0]


## Windows' own open or save window.
static func pick_file(on: Node, title: String, filters: PackedStringArray, chosen: Callable, save_as := "") -> void:
	var fd := FileDialog.new()
	fd.file_mode = FileDialog.FILE_MODE_SAVE_FILE if save_as != "" else FileDialog.FILE_MODE_OPEN_FILE
	fd.access = FileDialog.ACCESS_FILESYSTEM
	fd.filters = filters
	fd.use_native_dialog = true
	fd.title = title
	if save_as != "":
		fd.current_dir = save_as.get_base_dir()
		fd.current_file = save_as.get_file()
	on.add_child(fd)
	fd.file_selected.connect(func(path: String):
		fd.queue_free()
		chosen.call(path))
	fd.canceled.connect(fd.queue_free)
	fd.popup_centered_ratio(0.7)


static func number(n: int) -> String:
	if n >= 1_000_000:
		return "%.1f million" % (n / 1e6)
	return str(n) if n < 10_000 else "%d thousand" % roundi(n / 1000.0)


static func duration(seconds: float) -> String:
	var s := int(seconds)
	return "%d:%02d" % [s / 60, s % 60] if s < 3600 else "%d:%02d:%02d" % [s / 3600, s / 60 % 60, s % 60]
