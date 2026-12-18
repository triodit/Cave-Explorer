extends Control
## The in-app map (M key, prototype): plan of the whole cave, horizontal slice at your height,
## or a vertical section along your view. Drag to move, wheel to zoom, Save writes SVG and DXF.

const SCALES := [50, 100, 200, 250, 500, 1000, 2000, 2500, 5000, 10000, 25000, 50000]
const LINES_PER_NODE := 4000

var streamer: Node               ## the tile streamer: knows where the cave's tiles are
var camera: Camera3D
var cave: Dictionary
var mapper := CaveMapper.new()
var result := {}
var _sheet: Node2D               ## holds the lines; moved and scaled, never redrawn
var _status: Label
var _buttons: Array[Button] = []
var _section_from := Vector3.ZERO
var _section_dir := Vector3.RIGHT
var _drag := false
var _saver: Thread = null


func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	clip_contents = true
	var bin: String = streamer._file.get_path_absolute() if streamer._file else ""
	mapper.setup(streamer._index, bin, streamer._mem)
	mapper.finished.connect(_on_finished)
	_sheet = Node2D.new()
	add_child(_sheet)
	var bar := HBoxContainer.new()
	bar.position = Vector2(16, 12)
	bar.add_theme_constant_override("separation", 10)
	add_child(bar)
	for item in [["Plan", plan], ["Slice at my height", slice_here], ["Section along my view", section_here],
			["Save SVG + DXF", save_in_background]]:
		var b := Button.new()
		b.text = item[0]
		b.add_theme_font_size_override("font_size", 22)
		b.pressed.connect(item[1])
		bar.add_child(b)
		_buttons.append(b)
	_status = Label.new()
	_status.add_theme_font_size_override("font_size", 20)
	_status.add_theme_color_override("font_color", Color(0.1, 0.1, 0.1))
	_status.position = Vector2(18, 62)
	add_child(_status)


func plan() -> void:
	mapper.make_plan()


func slice_here() -> void:
	mapper.make_slice(camera.global_position.y)


func section_here() -> void:
	_section_from = camera.global_position
	_section_dir = -camera.global_transform.basis.z
	mapper.make_section(_section_from, _section_dir)


## Big maps take several seconds to write, so the button does it on another thread.
func save_in_background() -> void:
	if result.is_empty() or _saver != null:
		return
	var folder := _default_folder()
	_status.text = "Saving ..."
	_saver = Thread.new()
	_saver.start(func():
		var msg := _write(folder)[1] as String
		(func():
			_saver.wait_to_finish()
			_saver = null
			_status.text = msg).call_deferred())


func _default_folder() -> String:
	return OS.get_system_dir(OS.SYSTEM_DIR_DOCUMENTS).path_join("Cave Explorer maps")


func save(folder := "") -> String:
	if result.is_empty():
		return ""
	var r := _write(_default_folder() if folder == "" else folder)
	_status.text = r[1]
	return r[0]


## Returns [path without extension or "", message].
func _write(folder: String) -> Array:
	DirAccess.make_dir_recursive_absolute(folder)
	var box := _bounds()
	var scale := 50000
	for s in SCALES:               # the largest scale that fits an A3 sheet
		if box.size.x * 1000.0 / s <= 400.0 and box.size.y * 1000.0 / s <= 260.0:
			scale = s
			break
	var base := folder.path_join("%s_%s" % [cave.get("id", "cave"), result["kind"]])
	var title := "%s, %s. Scan: %s, %s. North is up (not verified)." % [cave.get("name", ""), result["kind"],
			cave.get("credit", "?"), cave.get("license", "?")]
	var err := CaveMapper.save_svg(base + ".svg", result, scale, title)
	if err == OK:
		err = CaveMapper.save_dxf(base + ".dxf", result)
	if err != OK:
		return ["", "Could not save: " + error_string(err)]
	return [base, "Saved to %s.svg and .dxf (1:%d)" % [base, scale]]


func _on_finished(r: Dictionary) -> void:
	if r.has("error"):
		_status.text = "No map: " + r["error"]
		return
	result = r
	for c in _sheet.get_children():
		c.queue_free()
	var lines: Array = r["lines"]
	# a few thousand lines per node, so only the parts in view are drawn when zoomed in
	for i in range(0, lines.size(), LINES_PER_NODE):
		var part := Node2D.new()
		var some := lines.slice(i, i + LINES_PER_NODE)
		part.draw.connect(func():
			for l in some:
				part.draw_polyline(l, Color(0.07, 0.07, 0.07)))
		_sheet.add_child(part)
	_status.text = "%s: %d wall lines, made in %.1f s" % [r["kind"], lines.size(), r["seconds"]]
	fit()


func _bounds() -> Rect2:
	var lo := Vector2(INF, INF)
	var hi := -lo
	for l in result.get("lines", []):
		for p in l:
			lo = lo.min(p)
			hi = hi.max(p)
	return Rect2(lo, hi - lo) if lo.x < INF else Rect2(0, 0, 1, 1)


func fit() -> void:
	var b := _bounds()
	var k := minf((size.x - 60) / b.size.x, (size.y - 160) / b.size.y)
	_sheet.scale = Vector2(k, k)
	_sheet.position = Vector2(size.x / 2, size.y / 2 + 40) - b.get_center() * k
	queue_redraw()


func _process(_d: float) -> void:
	for b in _buttons:
		b.disabled = mapper.busy() or _saver != null
	if mapper.busy():
		_status.text = "Making the map ... %d%%" % int(mapper.progress * 100)
	queue_redraw()


func _draw() -> void:
	draw_rect(Rect2(Vector2.ZERO, size), Color(0.96, 0.96, 0.94))
	if result.get("kind", "") in ["plan", "slice"]:
		var p := _sheet.transform * Vector2(camera.global_position.x, camera.global_position.z)
		var f := -camera.global_transform.basis.z
		var d := Vector2(f.x, f.z).normalized()
		draw_colored_polygon(PackedVector2Array([p + d * 16, p - d * 9 + d.orthogonal() * 8, p - d * 9 - d.orthogonal() * 8]),
				Color(0.85, 0.15, 0.1))


func _gui_input(e: InputEvent) -> void:
	if e is InputEventMouseButton:
		if e.button_index == MOUSE_BUTTON_LEFT:
			_drag = e.pressed
		elif e.pressed and e.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
			var k := 1.25 if e.button_index == MOUSE_BUTTON_WHEEL_UP else 0.8
			_sheet.position = e.position + (_sheet.position - e.position) * k
			_sheet.scale *= k
	elif e is InputEventMouseMotion and _drag:
		_sheet.position += e.relative


func _exit_tree() -> void:
	mapper.cancel()
	if _saver:
		_saver.wait_to_finish()
