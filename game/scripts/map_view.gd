extends Control
## The map screen (M key). The plan fills the window; the panel on the right has the tools:
## pick levels, drag cross-sections and side views, list cuts and pins, save one map sheet.
## Cuts and pins can also be made while flying (cave_view.gd: X and P keys).

signal pin_changed             ## pins were added, renamed or removed

const PANEL_W := 390.0
const PAPER := Color(0.96, 0.96, 0.94)
const INK := Color(0.07, 0.07, 0.07)
const FILL := Color(0.84, 0.84, 0.84)
const CUT := Color(0.76, 0.25, 0.05)
const PIN := Color(0.11, 0.31, 0.85)
const YOU := Color(0.85, 0.15, 0.1)
const MARK := Color(0.05, 0.55, 0.2)
const HEIGHTS_WAIT := 0.12     ## seconds after the last slider move before the plan is redrawn

enum Tool { MOVE, SECTION, SIDE }

var source: Dictionary         ## where the cave's triangles are: "index", "path", "mem" (see cave_mapper.gd)
var camera: Camera3D
var cave: Dictionary
var mapper := CaveMapper.new()
var notes := MapNotes.new()
var tags: Array = []           ## location tags that came with the cave (cave_tags.gd)
var plan := {}                 ## the plan on screen
var views := {}                ## cut name -> its drawn lines
var problems := {}             ## cut name -> why it could not be drawn
var band := Vector2.ZERO       ## heights shown (game y)
var selected := ""

var _tool := Tool.MOVE
var _xf := Transform2D()       ## plan metres -> screen
var _sheet: Node2D             ## the plan's lines, moved and scaled with _xf
var _over: Control             ## cut lines, pins, you; drawn over the plan
var _preview: Control          ## the selected cut
var _page_view: Control        ## the whole page, while "Preview page" is on
var _page := {}
var _status: Label
var _levels: RangeBar
var _levels_text: Label
var _cut_list: VBoxContainer
var _pin_list: VBoxContainer
var _tool_buttons: Array[Button] = []
var _save: Button
var _show_page: Button
var _saver: Thread = null
var _placer: Thread = null     ## choosing where the automatic cuts go
var _auto_row: HBoxContainer
var _dirty := {}               ## cuts whose ends should move to the walls when their result arrives
var _wait := -1.0
var _drag := ""                ## "", "pan", "new", "a" or "b" (an end of the selected cut)
var _from := Vector2.ZERO
var _to := Vector2.ZERO
var _last_folder := ""


func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	clip_contents = true
	mapper.setup(source["index"], source["path"], source["mem"])
	mapper.finished.connect(_on_finished)
	band = Vector2(mapper.lo.y, mapper.hi.y)
	notes.open(cave)
	_sheet = Node2D.new()
	add_child(_sheet)
	_over = Control.new()
	_over.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_over.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_over.draw.connect(_draw_over)
	add_child(_over)
	_page_view = Control.new()
	_page_view.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_page_view.offset_right = -PANEL_W
	_page_view.visible = false
	_page_view.draw.connect(_draw_page)
	add_child(_page_view)
	_make_panel()
	mapper.plan("plan", _full_band())
	for c in notes.cuts:
		_request(c)
	if not notes.cuts.is_empty():
		selected = notes.cuts[0]["name"]
	_fill_lists()


func _exit_tree() -> void:
	mapper.close()
	if _saver:
		_saver.wait_to_finish()
	if _placer:
		_placer.wait_to_finish()


# ---------------------------------------------------------------- panel

func _make_panel() -> void:
	var panel := PanelContainer.new()
	var box := StyleBoxFlat.new()
	box.bg_color = Color(0.13, 0.14, 0.16)
	box.set_content_margin_all(14)
	panel.add_theme_stylebox_override("panel", box)
	panel.set_anchors_and_offsets_preset(Control.PRESET_RIGHT_WIDE)
	panel.offset_left = -PANEL_W
	add_child(panel)
	var col := VBoxContainer.new()
	col.add_theme_constant_override("separation", 7)
	panel.add_child(col)

	var top := _row(col)
	var title := _label(top, "Map", 26)
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_button(top, "Whole cave", fit)
	_button(top, "Close (M)", func(): get_parent().get_parent().toggle_map())

	_auto_row = _row(col)
	_button(_auto_row, "Make the map for me", func(): auto_map()).size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_button(_auto_row, "Fewer", func(): auto_map(-1))
	_button(_auto_row, "More", func(): auto_map(1))
	for i in 2:
		_auto_row.get_child(i + 1).tooltip_text = ["Make it again with fewer cross-sections", "Make it again with more cross-sections"][i]

	var tools := _row(col)
	for t in [["Move", Tool.MOVE], ["Cross-section", Tool.SECTION], ["Side view", Tool.SIDE]]:
		var b := _button(tools, t[0], _set_tool.bind(t[1]))
		b.toggle_mode = true
		b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		_tool_buttons.append(b)
	_status = _label(col, "", 15)
	_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_status.custom_minimum_size = Vector2(0, 44)

	var head := _row(col)
	_levels_text = _label(head, "", 16)
	_levels_text.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_button(head, "Around me", func(): set_band(Vector2(camera.global_position.y - 2.0, camera.global_position.y + 2.0)))
	_button(head, "All", func(): set_band(Vector2(mapper.lo.y, mapper.hi.y)))
	_levels = RangeBar.new()
	_levels.low = mapper.lo.y
	_levels.high = mapper.hi.y
	_levels.value = band
	_levels.changed.connect(set_band)
	col.add_child(_levels)

	_preview = Control.new()
	_preview.custom_minimum_size = Vector2(0, 190)
	_preview.clip_contents = true
	_preview.draw.connect(_draw_preview)
	col.add_child(_preview)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	col.add_child(scroll)
	var lists := VBoxContainer.new()
	lists.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.add_child(lists)
	_cut_list = VBoxContainer.new()
	lists.add_child(_cut_list)
	_pin_list = VBoxContainer.new()
	lists.add_child(_pin_list)

	var page := _row(col)
	_option(page, MapSheet.PAPERS.keys(), MapSheet.PAPERS.keys().find(notes.opts["paper"]),
			func(i): _set_opt("paper", MapSheet.PAPERS.keys()[i]))
	_option(page, ["Best scale"] + MapSheet.SCALES.map(func(s): return "1:%d" % s), MapSheet.SCALES.find(notes.opts["scale"]) + 1,
			func(i): _set_opt("scale", 0 if i == 0 else MapSheet.SCALES[i - 1]))
	_option(page, ["Feet", "Metres"], 0 if notes.opts["feet"] else 1, func(i): _set_opt("feet", i == 0))
	var out := _row(col)
	_show_page = _button(out, "Preview page", _toggle_page)
	_show_page.toggle_mode = true
	_save = _button(out, "Save map", func(): save())
	_save.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_button(out, "Open folder", func(): OS.shell_open(_folder()))
	_set_tool(Tool.MOVE)
	_show_levels()


func _row(parent: Control) -> HBoxContainer:
	var r := HBoxContainer.new()
	r.add_theme_constant_override("separation", 6)
	parent.add_child(r)
	return r


func _label(parent: Control, text: String, size: int) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override("font_size", size)
	parent.add_child(l)
	return l


func _button(parent: Control, text: String, action: Callable) -> Button:
	var b := Button.new()
	b.text = text
	b.focus_mode = Control.FOCUS_NONE       # so Space and Enter never press it by accident
	b.add_theme_font_size_override("font_size", 16)
	b.pressed.connect(action)
	parent.add_child(b)
	return b


func _option(parent: Control, items: Array, at: int, action: Callable) -> void:
	var o := OptionButton.new()
	o.focus_mode = Control.FOCUS_NONE
	o.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	o.add_theme_font_size_override("font_size", 16)
	for i in items:
		o.add_item(i)
	o.select(at)
	o.item_selected.connect(action)
	parent.add_child(o)


func _set_opt(key: String, value: Variant) -> void:
	notes.opts[key] = value
	notes.save()
	_show_levels()
	_changed()


func _set_tool(t: Tool) -> void:
	_tool = t
	for i in _tool_buttons.size():
		_tool_buttons[i].set_pressed_no_signal(i == t)
	if t != Tool.MOVE and _page_view.visible:
		_show_page.set_pressed_no_signal(false)
		_toggle_page()
	_hint()


func _hint() -> void:
	_status.text = ["Drag to move, wheel to zoom. Drag the ends of the selected cut to change it.",
		"Drag a line across a passage.", "Drag a line along the cave. You see it from the side, between the dotted lines."][_tool]


func _show_levels() -> void:
	_levels_text.text = "Levels: " + _band_text()


## Heights count down from the highest point of the scan, like the map tool's.
func _band_text() -> String:
	if _is_full():
		return "all"
	var feet: bool = notes.opts["feet"]
	var f := func(y: float) -> String: return MapSheet.length_text(mapper.hi.y - y, feet)
	return "%s to %s below top" % [f.call(band.y), f.call(band.x)]


func _is_full() -> bool:
	return band.x <= mapper.lo.y + 0.01 and band.y >= mapper.hi.y - 0.01


func _full_band() -> Vector2:
	return Vector2(-INF, INF) if _is_full() else band


func _fill_lists() -> void:
	for list in [_cut_list, _pin_list]:
		for c in list.get_children():
			c.queue_free()
	_label(_cut_list, "Cuts" if not notes.cuts.is_empty() else "No cuts yet. While flying, press X to cut where you are.", 16 if not notes.cuts.is_empty() else 14).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	for c in notes.cuts:
		var r := _row(_cut_list)
		var b := _button(r, "%s  %s" % [c["name"], "side view" if c["kind"] == "side" else "cross-section"], func(): _select(c["name"]))
		b.toggle_mode = true
		b.alignment = HORIZONTAL_ALIGNMENT_LEFT
		b.set_pressed_no_signal(c["name"] == selected)
		b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		if c["kind"] == "side":
			_button(r, "-", _widen.bind(c, 1.0 / 1.5)).tooltip_text = "Narrower strip"
			_button(r, "+", _widen.bind(c, 1.5)).tooltip_text = "Wider strip"
		_button(r, "Flip", _flip.bind(c))
		_button(r, "Delete", _delete_cut.bind(c))
	_label(_pin_list, "Pins" if not notes.pins.is_empty() else "No pins yet. While flying, press P to pin what you look at.", 16 if not notes.pins.is_empty() else 14).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	for p in notes.pins:
		var r := _row(_pin_list)
		var e := LineEdit.new()
		e.text = p["text"]
		e.max_length = 60
		e.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		e.text_changed.connect(func(t):
			p["text"] = t
			notes.save()
			pin_changed.emit()
			_changed())
		e.text_submitted.connect(func(_t): e.release_focus())
		r.add_child(e)
		_button(r, "Delete", func():
			notes.pins.erase(p)
			notes.save()
			pin_changed.emit()
			_fill_lists()
			_changed())
	var mr := _row(_pin_list)
	var ml := _label(mr, "Marks: %d (B leaves one where you are)" % notes.marks.size() if not notes.marks.is_empty() else "No marks yet. While flying, press B to leave one.", 14)
	ml.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	ml.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	if not notes.marks.is_empty():
		_button(mr, "Clear marks", func():
			notes.marks.clear()
			notes.save()
			pin_changed.emit()
			_fill_lists()
			_changed())


## B while flying: leave a numbered mark. Returns its number.
func add_mark(pos: Vector3) -> int:
	var n := 1
	for m in notes.marks:
		n = maxi(n, int(m["n"]) + 1)
	notes.marks.append({"n": n, "pos": pos})
	notes.save()
	_fill_lists()
	_changed()
	pin_changed.emit()
	return n


## Shift+B: take away the nearest mark within reach. Returns its number, or 0.
func remove_mark(pos: Vector3, reach: float) -> int:
	var best = null
	for m in notes.marks:
		if m["pos"].distance_to(pos) < reach and (best == null or m["pos"].distance_to(pos) < best["pos"].distance_to(pos)):
			best = m
	if best == null:
		return 0
	notes.marks.erase(best)
	notes.save()
	_fill_lists()
	_changed()
	pin_changed.emit()
	return best["n"]


# ---------------------------------------------------------------- cuts and pins

func set_band(b: Vector2) -> void:
	band = b.clamp(Vector2(mapper.lo.y, mapper.lo.y), Vector2(mapper.hi.y, mapper.hi.y))
	if band.y - band.x < 0.1:
		band = Vector2(mapper.lo.y, mapper.hi.y)
	_levels.value = band
	_levels.queue_redraw()
	_show_levels()
	_wait = HEIGHTS_WAIT


## Cross-section of the passage at p, square to the direction you look in.
func cut_here(p: Vector3, look: Vector3) -> String:
	var right := CaveMapper._flat(look).cross(Vector3.UP)
	return add_cut("section", p - right * 40.0, p + right * 40.0, p)


func add_cut(kind: String, a: Vector3, b: Vector3, inside: Variant = null) -> String:
	var c := {"name": notes.next_name(), "kind": kind, "a": a, "b": b, "inside": inside,
			"half": clampf(CaveMapper._flat_len(b - a) * 0.15, 2.0, 30.0), "auto": false}
	notes.cuts.append(c)
	selected = c["name"]
	_dirty[c["name"]] = "new"
	_request(c)
	_fill_lists()
	return c["name"]


func add_pin(text: String, pos: Vector3) -> void:
	notes.pins.append({"text": text, "pos": pos})
	notes.save()
	_fill_lists()
	_changed()
	pin_changed.emit()


func _request(c: Dictionary) -> void:
	problems.erase(c["name"])
	if c["kind"] == "side":
		mapper.side("cut:" + c["name"], c["a"], c["b"], c["half"], _full_band())
	else:
		mapper.section("cut:" + c["name"], c["a"], c["b"], c["inside"], _full_band())


func _cut(name: String) -> Dictionary:
	for c in notes.cuts:
		if c["name"] == name:
			return c
	return {}


func _select(name: String) -> void:
	selected = name
	_fill_lists()
	_preview.queue_redraw()


func _flip(c: Dictionary) -> void:
	var a: Vector3 = c["a"]
	c["a"] = c["b"]
	c["b"] = a
	_edited(c)


func _widen(c: Dictionary, by: float) -> void:
	c["half"] = clampf(c["half"] * by, 0.5, 500.0)
	_edited(c)


func _edited(c: Dictionary) -> void:
	selected = c["name"]
	c["auto"] = false           # yours now: making the map again leaves it alone
	_dirty[c["name"]] = "edit"
	notes.save()
	_request(c)


func _delete_cut(c: Dictionary) -> void:
	mapper.forget("cut:" + c["name"])
	notes.cuts.erase(c)
	views.erase(c["name"])
	problems.erase(c["name"])
	_dirty.erase(c["name"])
	if selected == c["name"]:
		selected = notes.cuts[-1]["name"] if not notes.cuts.is_empty() else ""
	notes.save()
	_fill_lists()
	_changed()


# ---------------------------------------------------------------- the automatic map

signal auto_done


## The first time the map of a cave is opened, the game makes all of it. Not if you already cut something.
func _first_map() -> void:
	if visible and not plan.is_empty() and not notes.opts["made"] and notes.cuts.is_empty():
		auto_map()


## Place cross-sections and a side view. Replaces earlier automatic cuts; keeps those you made or changed.
## more: how many cross-sections more than last time.
func auto_map(more := 0) -> void:
	if _placer != null or plan.is_empty() or plan["lines"].is_empty():
		return
	for b in _auto_row.get_children():
		b.disabled = true
	_status.text = "Making the map ..."
	if not _is_full():
		set_band(Vector2(mapper.lo.y, mapper.hi.y))
	var count: int = clampi(notes.opts["count"] + more, 1, 20) if notes.opts["count"] > 0 else 0
	var taken := []
	for c in notes.cuts:
		if not c["auto"] and c["kind"] == "section":
			var m: Vector3 = (c["a"] + c["b"]) / 2
			taken.append(Vector2(m.x, m.z))
	var on := plan
	_placer = Thread.new()
	_placer.start(func():
		var r := AutoMap.new().place(on, count, taken)
		_auto_placed.call_deferred(r))


func _auto_placed(r: Dictionary) -> void:
	_placer.wait_to_finish()
	_placer = null
	for b in _auto_row.get_children():
		b.disabled = false
	for c in notes.cuts.filter(func(c): return c["auto"]):
		mapper.forget("cut:" + c["name"])
		views.erase(c["name"])
		problems.erase(c["name"])
		_dirty.erase(c["name"])
		notes.cuts.erase(c)
	notes.opts["made"] = true
	notes.opts["count"] = r["count"]
	for tries in r["cuts"]:
		_auto_cut("section", tries, 2.0)
	if not notes.cuts.any(func(c): return c["kind"] == "side"):
		_auto_cut("side", [[r["side"][0], r["side"][1]]], r["side"][2])
	notes.save()
	selected = notes.cuts[0]["name"] if not notes.cuts.is_empty() else ""
	_set_tool(Tool.MOVE)
	_fill_lists()
	_changed()
	_auto_finish()


func _auto_cut(kind: String, tries: Array, half: float) -> void:
	var c := {"name": notes.next_name(), "kind": kind, "a": Vector3.ZERO, "b": Vector3.ZERO, "inside": null,
			"half": half, "auto": true, "tries": tries}
	notes.cuts.append(c)
	_auto_try(c)


func _auto_try(c: Dictionary) -> void:
	var l: Array = c["tries"].pop_front()
	var y := (mapper.lo.y + mapper.hi.y) / 2
	c["a"] = Vector3(l[0].x, y, l[0].y)
	c["b"] = Vector3(l[1].x, y, l[1].y)
	_dirty[c["name"]] = "new"
	_request(c)


## A cut that does not come out well moves to the next best spot; with none left it is dropped.
func _auto_drawn(c: Dictionary, r: Dictionary) -> void:
	var name: String = c["name"]
	var good := not r.has("error")
	if good and c["kind"] == "section":
		good = r["box"].size.x < CaveMapper._flat_len(c["b"] - c["a"]) * 2.5 + 1.0
	if not good and not c["tries"].is_empty():
		_auto_try(c)
		return
	c.erase("tries")
	_dirty.erase(name)
	if r.has("error"):
		_delete_cut(c)
	else:
		views[name] = r
		if r.has("a"):
			c["a"] = Vector3(r["a"].x, c["a"].y, r["a"].z)
			c["b"] = Vector3(r["b"].x, c["b"].y, r["b"].z)
	_auto_finish()


func _auto_finish() -> void:
	if notes.cuts.any(func(c): return c.has("tries")):
		return
	notes.save()
	_fill_lists()
	_changed()
	_status.text = "Here is a first map. Drag, flip or delete what you don't like, or add your own cuts. Then save it."
	auto_done.emit()


signal cut_ready(name: String, error: String)     ## a new cut was drawn, or could not be


func _on_finished(tag: String, r: Dictionary) -> void:
	if tag == "plan":
		if r.has("error"):
			_status.text = "No map: " + r["error"]
			return
		var first := plan.is_empty()
		plan = r
		_show_plan()
		if first:
			fit()
			_first_map()
	elif tag.begins_with("cut:"):
		var name := tag.trim_prefix("cut:")
		var c := _cut(name)
		if c.is_empty():
			return
		var why: String = _dirty.get(name, "")
		_dirty.erase(name)
		if not r.has("error") and r["lines"].is_empty():
			r = {"error": "no cave there at the levels shown"}
		if c.has("tries"):
			_auto_drawn(c, r)
			return
		if r.has("error"):
			views.erase(name)
			problems[name] = r["error"]
			if why == "new":         # nothing to show: do not keep it
				_delete_cut(c)
				_status.text = "No cut made: " + r["error"] + "."
				cut_ready.emit(name, r["error"])
				return
		else:
			views[name] = r
			if why != "" and r.has("a"):
				c["a"] = Vector3(r["a"].x, c["a"].y, r["a"].z)
				c["b"] = Vector3(r["b"].x, c["b"].y, r["b"].z)
		if why != "":
			notes.save()
			if why == "new":
				cut_ready.emit(name, "")
	_changed()


## Something on the map changed: redraw what shows it.
func _changed() -> void:
	_over.queue_redraw()
	_preview.queue_redraw()
	if _page_view.visible:
		_page = _build()
		_page_view.queue_redraw()


# ---------------------------------------------------------------- page and files

func _build() -> Dictionary:
	if plan.is_empty() or plan["lines"].is_empty():
		return {}
	var shown := []
	for c in notes.cuts:
		if views.has(c["name"]):
			var v: Dictionary = views[c["name"]].duplicate()
			v["name"] = c["name"]
			v["kind"] = c["kind"]
			v["a"] = c["a"]
			v["b"] = c["b"]
			shown.append(v)
	var o: Dictionary = notes.opts.duplicate()
	o["levels"] = "all levels" if _is_full() else _band_text()
	return MapSheet.build(cave, plan, shown, (tags + notes.pins).filter(_pin_shown), o)


func _pin_shown(p: Dictionary) -> bool:
	return p["pos"].y >= band.x - 0.5 and p["pos"].y <= band.y + 0.5 and p["text"].strip_edges() != ""


func _toggle_page() -> void:
	_page_view.visible = _show_page.button_pressed
	_over.visible = not _page_view.visible
	if _page_view.visible:
		_set_tool(Tool.MOVE)
	_changed()


func _folder() -> String:
	var f := _last_folder if _last_folder != "" else OS.get_system_dir(OS.SYSTEM_DIR_DOCUMENTS).path_join("Cave Explorer maps")
	DirAccess.make_dir_recursive_absolute(f)
	return f


signal saved(base: String, message: String)


## Writes the page as SVG, PDF and DXF next to each other. Never replaces an earlier map.
func save(folder := "") -> void:
	if _saver != null:
		return
	if mapper.busy():
		_status.text = "Still drawing. Try again in a moment."
		return
	if folder != "":
		_last_folder = folder
	var page := _build()
	if page.is_empty():
		_status.text = "There is nothing to save at these levels."
		return
	var base := _folder().path_join(str(cave.get("id", "cave")).validate_filename() + "_map")
	var n := 2
	var free := base
	while ["svg", "pdf", "dxf"].any(func(e): return FileAccess.file_exists(free + "." + e)):
		free = "%s_%d" % [base, n]
		n += 1
	_status.text = "Saving ..."
	_save.disabled = true
	_saver = Thread.new()
	_saver.start(func():
		var err := MapSheet.save_svg(free + ".svg", page)
		if err == OK:
			err = MapSheet.save_pdf(free + ".pdf", page)
		if err == OK:
			err = MapSheet.save_dxf(free + ".dxf", page)
		_on_saved.call_deferred(free, err, page))


func _on_saved(base: String, err: Error, page: Dictionary) -> void:
	_saver.wait_to_finish()
	_saver = null
	_save.disabled = false
	if err != OK:
		_status.text = "Could not save the map: " + error_string(err)
	else:
		_status.text = "Saved %s as SVG, PDF and DXF at 1:%d." % [base.get_file(), page["scale"]]
		if page["grown"]:
			_status.text += " It did not fit the paper, so the page is %.0f x %.0f mm." % [page["w"], page["h"]]
	saved.emit("" if err != OK else base, _status.text)


# ---------------------------------------------------------------- drawing

func fit() -> void:
	if plan.is_empty() or plan["lines"].is_empty():
		return
	var b: Rect2 = plan["box"]
	var room := size - Vector2(PANEL_W, 0)
	var k := minf((room.x - 100) / b.size.x, (room.y - 100) / b.size.y)
	_place(Transform2D(0, Vector2(k, k), 0, room / 2 - b.get_center() * k))


func _place(t: Transform2D) -> void:
	_xf = t
	_sheet.transform = t
	_over.queue_redraw()


func _show_plan() -> void:
	for c in _sheet.get_children():
		c.queue_free()
	var lines: Array = plan["lines"]
	var fill := Node2D.new()
	fill.draw.connect(func(): _fill(fill, lines, plan["fill"], Transform2D(), FILL, PAPER))
	_sheet.add_child(fill)
	# a few thousand points per node, so only the parts in view are drawn when zoomed in
	var some := []
	var n := 0
	for i in lines.size():
		some.append(lines[i])
		n += lines[i].size()
		if n > 20000 or i == lines.size() - 1:
			var part := Node2D.new()
			var mine := some
			part.draw.connect(func():
				for l in mine:
					part.draw_polyline(l, INK))
			_sheet.add_child(part)
			some = []
			n = 0


## Filled shapes with rock pillars cut out, for the screen.
static func _fill(on: CanvasItem, lines: Array, order: Array, t: Transform2D, cave_color: Color, rock: Color) -> void:
	for o in order:
		var l: PackedVector2Array = t * (lines[o[0]] as PackedVector2Array)
		l.resize(l.size() - 1)
		var color := rock if o[1] else cave_color
		var tri := Geometry2D.triangulate_polygon(l)
		if not tri.is_empty():
			RenderingServer.canvas_item_add_triangle_array(on.get_canvas_item(), tri, l, PackedColorArray([color]))
			continue
		# An outline that touches or crosses itself cannot be filled as it is: split it there first.
		# (the box around it stays close: with far corners the result loses pieces)
		var r := CaveMapper.bounds([l]).grow(1.0)
		var big := PackedVector2Array([r.position, Vector2(r.end.x, r.position.y), r.end, Vector2(r.position.x, r.end.y)])
		var parts := Geometry2D.intersect_polygons(l, big)
		parts.sort_custom(func(p, q): return CaveMapper.area(p) > CaveMapper.area(q))     # holes after what they are in
		for part in parts:
			tri = Geometry2D.triangulate_polygon(part)
			if tri.is_empty() and CaveMapper.area(part) < r.get_area() * 1e-5:
				continue            # a sliver
			elif tri.is_empty():
				push_warning("map: could not fill an outline of %d points" % part.size())
			else:
				RenderingServer.canvas_item_add_triangle_array(on.get_canvas_item(), tri, part,
						PackedColorArray([rock if Geometry2D.is_polygon_clockwise(part) else color]))


func _process(delta: float) -> void:
	if _wait >= 0.0:
		_wait -= delta
		if _wait < 0.0:
			mapper.plan("plan", _full_band())
			for c in notes.cuts:
				_request(c)
	if visible and camera.is_processing():
		_over.queue_redraw()


func _draw() -> void:
	draw_rect(Rect2(Vector2.ZERO, size), PAPER)


func _tag(on: Control, at: Vector2, text: String, color: Color, font_size := 17) -> void:
	var font := get_theme_default_font()
	on.draw_string_outline(font, at, text, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size, 5, PAPER)
	on.draw_string(font, at, text, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size, color)


func _draw_over() -> void:
	for c in notes.cuts:
		var a := _screen(c["a"])
		var b := _screen(c["b"])
		if _dirty.get(c["name"], "") == "new":
			continue
		var on: bool = c["name"] == selected
		_draw_cut(a, b, c["half"] if c["kind"] == "side" and on else 0.0, 3.0 if on else 2.0)
		var d := (b - a).normalized() * 16.0
		_tag(_over, a - d + Vector2(-6, 6), c["name"], CUT)
		_tag(_over, b + d + Vector2(-6, 6), c["name"] + "'", CUT)
		if on:
			_over.draw_circle(a, 6, CUT)
			_over.draw_circle(b, 6, CUT)
	if _drag == "new":
		_draw_cut(_from, _to, clampf((_to - _from).length() / _xf.x.x * 0.15, 2.0, 30.0) if _tool == Tool.SIDE else 0.0, 3.0)
	for t in tags:
		if _pin_shown(t):
			_over.draw_circle(_screen(t["pos"]), 5, CaveTags.MAP_COLOUR)
			_tag(_over, _screen(t["pos"]) + Vector2(9, 6), t["text"], CaveTags.MAP_COLOUR, 15)
	for p in notes.pins:
		if _pin_shown(p):
			_over.draw_circle(_screen(p["pos"]), 5, PIN)
			_tag(_over, _screen(p["pos"]) + Vector2(9, 6), p["text"], PIN, 15)
	for m in notes.marks:
		var s := _screen(m["pos"])
		_over.draw_colored_polygon(PackedVector2Array([s + Vector2(0, -6), s + Vector2(6, 0), s + Vector2(0, 6), s + Vector2(-6, 0)]), MARK)
		_tag(_over, s + Vector2(8, 5), str(m["n"]), MARK, 13)
	var p := _screen(camera.global_position)
	var f := -camera.global_transform.basis.z
	var d := Vector2(f.x, f.z).normalized()
	_over.draw_colored_polygon(PackedVector2Array([p + d * 16, p - d * 9 + d.orthogonal() * 8, p - d * 9 - d.orthogonal() * 8]), YOU)


func _draw_cut(a: Vector2, b: Vector2, half: float, width: float) -> void:
	if a.distance_to(b) < 1.0:
		return
	_over.draw_dashed_line(a, b, CUT, width, 9.0)
	if half > 0.0:
		var s := (b - a).normalized().orthogonal() * half * _xf.x.x
		for k in [-1, 1]:
			_over.draw_dashed_line(a + s * k, b + s * k, Color(CUT, 0.6), 1.0, 3.0)


func _draw_preview() -> void:
	var r := Rect2(Vector2.ZERO, _preview.size)
	_preview.draw_rect(r, PAPER)
	if selected == "":
		_tag(_preview, Vector2(10, 24), "Your cuts show here", Color(INK, 0.6), 15)
		return
	if not views.has(selected):
		_tag(_preview, Vector2(10, 24), selected + ": " + problems.get(selected, "drawing ..."), INK, 15)
		return
	var v: Dictionary = views[selected]
	var b: Rect2 = v["box"]
	var k := minf((r.size.x - 40) / maxf(b.size.x, 0.1), (r.size.y - 60) / maxf(b.size.y, 0.1))
	var t := Transform2D(0, Vector2(k, k), 0, Vector2(r.size.x / 2, 30 + (r.size.y - 60) / 2) - b.get_center() * k)
	_fill(_preview, v["lines"], v["fill"], t, FILL, PAPER)
	for l in v["lines"]:
		_preview.draw_polyline(t * (l as PackedVector2Array), INK, 1.5, true)
	_tag(_preview, Vector2(8, 22), selected, CUT)
	_tag(_preview, Vector2(r.size.x - 24, 22), selected + "'", CUT)
	var feet: bool = notes.opts["feet"]
	_tag(_preview, Vector2(8, r.size.y - 9), "%s wide, %s high" % [MapSheet.length_text(b.size.x, feet), MapSheet.length_text(b.size.y, feet)], INK, 15)


func _draw_page() -> void:
	var r := Rect2(Vector2.ZERO, _page_view.size)
	_page_view.draw_rect(r, Color(0.35, 0.36, 0.38))
	if _page.is_empty():
		return
	var k := minf((r.size.x - 40) / _page["w"], (r.size.y - 40) / _page["h"])
	var t := Transform2D(0, Vector2(k, k), 0, (r.size - Vector2(_page["w"], _page["h"]) * k) / 2)
	_page_view.draw_rect(Rect2(t.origin, Vector2(_page["w"], _page["h"]) * k), Color.WHITE)
	var font := get_theme_default_font()
	for layer in _page["layers"]:
		for it in layer[1]:
			if it.has("text"):
				var fs := maxi(1, roundi(it["size"] * k))
				var w := font.get_string_size(it["text"], HORIZONTAL_ALIGNMENT_LEFT, -1, fs).x
				_page_view.draw_string(font, t * it["at"] - Vector2(w * it["anchor"], 0), it["text"], HORIZONTAL_ALIGNMENT_LEFT, -1, fs, Color(it["color"]))
				continue
			if it.has("fill"):
				_fill(_page_view, it["paths"], it["order"], t, Color(it["fill"]), Color.WHITE)
			if it.has("stroke"):
				for l in it["paths"]:
					if it.has("dash"):
						_page_view.draw_dashed_line(t * l[0], t * l[1], Color(it["stroke"]), maxf(1.0, it["width"] * k), it["dash"] * k)
					else:
						_page_view.draw_polyline(t * l, Color(it["stroke"]), maxf(1.0, it["width"] * k), true)


# ---------------------------------------------------------------- mouse

func _screen(p: Vector3) -> Vector2:
	return _xf * Vector2(p.x, p.z)


func _world(p: Vector2) -> Vector3:
	var q := _xf.affine_inverse() * p
	return Vector3(q.x, (band.x + band.y) / 2, q.y)


func _gui_input(e: InputEvent) -> void:
	if e is InputEventMouseButton:
		if e.pressed:
			var f := get_viewport().gui_get_focus_owner()
			if f:
				f.release_focus()
		if e.button_index == MOUSE_BUTTON_LEFT and e.pressed:
			_from = e.position
			_to = e.position
			var c := _cut(selected)
			if not c.is_empty() and e.position.distance_to(_screen(c["a"])) < 14:
				_drag = "a"
			elif not c.is_empty() and e.position.distance_to(_screen(c["b"])) < 14:
				_drag = "b"
			else:
				_drag = "pan" if _tool == Tool.MOVE else "new"
		elif e.button_index == MOUSE_BUTTON_LEFT:
			_drop()
		elif e.button_index in [MOUSE_BUTTON_RIGHT, MOUSE_BUTTON_MIDDLE]:
			_drag = "pan" if e.pressed else ""
		elif e.pressed and e.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
			var k := 1.25 if e.button_index == MOUSE_BUTTON_WHEEL_UP else 0.8
			_place(Transform2D(0, Vector2(k, k), 0, e.position * (1 - k)) * _xf)
	elif e is InputEventMouseMotion and _drag != "":
		_to = e.position
		match _drag:
			"pan":
				_place(_xf.translated(e.relative))
			"new":
				pass
			_:
				var c := _cut(selected)
				var y: float = c[_drag].y
				c[_drag] = _world(e.position)
				c[_drag].y = y
		_over.queue_redraw()


func _drop() -> void:
	var was := _drag
	_drag = ""
	if was == "new":
		if _from.distance_to(_to) < 8 or plan.is_empty():
			_over.queue_redraw()
			return
		add_cut("side" if _tool == Tool.SIDE else "section", _world(_from), _world(_to))
		_set_tool(Tool.MOVE)
	elif was in ["a", "b"] and _to != _from:
		var c := _cut(selected)
		if CaveMapper._flat_len(c["b"] - c["a"]) < 0.1:
			c["b"] = c["a"] + Vector3(1, 0, 0)
		c["inside"] = null           # the line decides now, not where you stood
		_edited(c)


## A slider with two handles.
class RangeBar extends Control:
	signal changed(value: Vector2)
	var low := 0.0
	var high := 1.0
	var value := Vector2(0, 1)
	var _hand := -1

	func _init() -> void:
		custom_minimum_size = Vector2(0, 30)

	func _x(v: float) -> float:
		return 12 + (v - low) / maxf(high - low, 0.001) * (size.x - 24)

	func _draw() -> void:
		var y := size.y / 2
		draw_line(Vector2(12, y), Vector2(size.x - 12, y), Color(1, 1, 1, 0.25), 4)
		draw_line(Vector2(_x(value.x), y), Vector2(_x(value.y), y), Color(0.45, 0.7, 1.0), 6)
		for i in 2:
			draw_circle(Vector2(_x(value[i]), y), 10, Color.WHITE)

	func _gui_input(e: InputEvent) -> void:
		if e is InputEventMouseButton and e.button_index == MOUSE_BUTTON_LEFT:
			_hand = -1
			if e.pressed:
				var d := [absf(e.position.x - _x(value.x)), absf(e.position.x - _x(value.y))]
				_hand = 0 if d[0] < d[1] or (d[0] == d[1] and e.position.x < _x(value.x)) else 1
		elif e is InputEventMouseMotion and _hand >= 0:
			var v := clampf(low + (e.position.x - 12) / maxf(size.x - 24, 1.0) * (high - low), low, high)
			var gap := minf(0.2, (high - low) * 0.2)
			if _hand == 0:
				value.x = maxf(low, minf(v, value.y - gap))
			else:
				value.y = minf(high, maxf(v, value.x + gap))
			queue_redraw()
			changed.emit(value)
