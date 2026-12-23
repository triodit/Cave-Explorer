extends Control
## The minimap in the top-right corner while flying. The cave seen from above, turned so that
## where you look is up: the level you are on drawn solid, the rest of the cave faint, the way
## you came, your marks and pins. N: bigger, then hidden, then back.
## It uses the map's plans (cave_mapper.gd).

const SIZES := [[300.0, 40.0], [460.0, 120.0]]   ## [pixels across, metres across] per size
const LEVEL_UP := 3.0           ## "your level": this far above and below you
const LEVEL_DOWN := 4.0
const LEVEL_REDO := 2.5         ## a new level plan once you are this far up or down from the last
const TRAIL_STEP := 1.5         ## metres between points of the way you came

const BACK := Color(0.05, 0.06, 0.07, 0.78)
const ALL_FILL := Color(0.55, 0.58, 0.62, 0.55)
const ALL_INK := Color(1, 1, 1, 0.25)
const LEVEL_INK := Color(0.95, 0.97, 1.0, 1.0)
const TRAIL := Color(0.35, 0.75, 1.0, 0.8)
const YOU := Color(1.0, 0.3, 0.2)
const MARK := Color(0.3, 1.0, 0.45)
const PIN := Color(1.0, 0.85, 0.3)
const NORTH := Color(1.0, 0.8, 0.25)

var camera: Camera3D
var map                          ## map_view.gd: its mapper and notes
var size_index := 0              ## index into SIZES, or -1 when hidden

var trail := PackedVector2Array()
var _all := {}                   ## plan of the whole cave
var _level := {}                 ## plan of the heights around you
var _level_at := INF             ## the height _level was asked for
var _asked := false
var _sheet: Node2D               ## plans, moved and turned every frame
var _all_node: Node2D
var _level_node: Node2D
var _over: Control
var _font: Font


func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	clip_contents = true
	_font = get_theme_default_font()
	_sheet = Node2D.new()
	add_child(_sheet)
	_all_node = Node2D.new()
	_all_node.draw.connect(func(): _draw_plan(_all_node, _all, ALL_FILL, ALL_INK))
	_sheet.add_child(_all_node)
	_level_node = Node2D.new()
	_level_node.draw.connect(func(): _draw_plan(_level_node, _level, Color.TRANSPARENT, LEVEL_INK))
	_sheet.add_child(_level_node)
	_over = Control.new()
	_over.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_over.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_over.draw.connect(_draw_over)
	add_child(_over)
	map.mapper.finished.connect(_on_finished)
	if not map.plan.is_empty() and map._is_full():
		_set_all(map.plan)
	_place()


## N: next size, or hide.
func cycle() -> String:
	size_index = size_index + 1 if size_index + 1 < SIZES.size() else -1
	_place()
	return "Minimap off (N to show)" if size_index < 0 else "Minimap: %d m across" % SIZES[size_index][1]


## Shift+N or the pause menu: forget the way you came. It starts again from where you are.
func clear_trail() -> void:
	trail.clear()
	_over.queue_redraw()


func _place() -> void:
	visible = size_index >= 0
	if not visible:
		return
	var px: float = SIZES[size_index][0]
	set_anchors_preset(Control.PRESET_TOP_RIGHT)
	offset_left = -px - 16
	offset_right = -16
	offset_top = 16
	offset_bottom = 16 + px


func _on_finished(tag: String, r: Dictionary) -> void:
	if r.has("error"):
		if tag == "mini:level":
			_asked = false
		return
	if tag == "plan" and _all.is_empty() and map._is_full():
		_set_all(r)
	elif tag == "mini:level":
		_asked = false
		_level = r
		_level_node.queue_redraw()


func _set_all(r: Dictionary) -> void:
	_all = r
	_all_node.queue_redraw()


func _process(_delta: float) -> void:
	if camera == null:
		return
	var p := camera.global_position
	var flat := Vector2(p.x, p.z)
	if trail.is_empty() or trail[-1].distance_to(flat) > TRAIL_STEP:
		trail.append(flat)
		if trail.size() > 20000:
			trail = trail.slice(trail.size() - 15000)
	# a plan of the level you are on, again when you have climbed or dropped a little
	if not _asked and absf(p.y - _level_at) > LEVEL_REDO and not _all.is_empty():
		_asked = true
		_level_at = p.y
		map.mapper.plan("mini:level", Vector2(p.y - LEVEL_DOWN, p.y + LEVEL_UP))
	if not visible:
		return
	_sheet.transform = _xf()
	_over.queue_redraw()


## Plan metres -> minimap pixels: you in the middle, where you look is up.
func _xf() -> Transform2D:
	var p := camera.global_position
	var k: float = size.x / SIZES[size_index][1]
	return Transform2D(-deg_to_rad(camera.heading_degrees()), Vector2(k, k), 0.0, size / 2) * Transform2D(0, -Vector2(p.x, p.z))


func _draw() -> void:
	draw_rect(Rect2(Vector2.ZERO, size), BACK)


func _draw_plan(on: Node2D, plan: Dictionary, fill: Color, ink: Color) -> void:
	if plan.is_empty():
		return
	var lines: Array = plan["lines"]
	if fill.a > 0.0 and not plan.get("fill", []).is_empty():
		map._fill(on, lines, plan["fill"], Transform2D(), fill, Color(BACK, 0.9))
	for l in lines:
		on.draw_polyline(l, ink, -1.0)


func _draw_over() -> void:
	if size_index < 0:
		return
	var t := _xf()
	var c := size / 2
	if trail.size() > 1:
		var shown := PackedVector2Array()
		for i in range(maxi(0, trail.size() - 3000), trail.size()):
			shown.append(t * trail[i])
		shown.append(t * Vector2(camera.global_position.x, camera.global_position.z))
		_over.draw_polyline(shown, TRAIL, 2.0, true)
	var y := camera.global_position.y
	for p in map.tags + map.notes.pins:
		var s: Vector2 = t * Vector2(p["pos"].x, p["pos"].z)
		if Rect2(Vector2.ZERO, size).grow(-4).has_point(s):
			var near := absf(p["pos"].y - y) < LEVEL_DOWN + 2.0
			var dot := CaveTags.COLOUR if p in map.tags else PIN
			_over.draw_circle(s, 4.5, dot if near else Color(dot, 0.45))
	for m in map.notes.marks:
		var s: Vector2 = t * Vector2(m["pos"].x, m["pos"].z)
		var near := absf(m["pos"].y - y) < LEVEL_DOWN + 2.0
		var col := MARK if near else Color(MARK, 0.45)
		var inside := Rect2(Vector2.ZERO, size).grow(-10).has_point(s)
		if not inside:              # off the edge: an arrow on the edge pointing to it
			var d := (s - c).normalized()
			var e := c + d * minf(absf((size.x / 2 - 10) / d.x) if d.x != 0 else INF, absf((size.y / 2 - 10) / d.y) if d.y != 0 else INF)
			_over.draw_colored_polygon(PackedVector2Array([e + d * 7, e - d * 5 + d.orthogonal() * 5, e - d * 5 - d.orthogonal() * 5]), Color(col, col.a * 0.8))
			continue
		_over.draw_colored_polygon(PackedVector2Array([s + Vector2(0, -7), s + Vector2(7, 0), s + Vector2(0, 7), s + Vector2(-7, 0)]), col)
		_text(s + Vector2(9, 5), str(m["n"]), col, 14)
	# you, always pointing up
	_over.draw_colored_polygon(PackedVector2Array([c + Vector2(0, -13), c + Vector2(8, 8), c + Vector2(0, 4), c + Vector2(-8, 8)]), YOU)
	# north on the edge
	var north := (t.basis_xform(Vector2(0, -1))).normalized()
	var at := c + north * (size.x / 2 - 14)
	_text(at + Vector2(-6, 7), "N", NORTH, 18)
	# scale bar
	var m10: float = 10.0 if SIZES[size_index][1] <= 60 else 25.0
	var w: float = m10 * size.x / SIZES[size_index][1]
	var b := Vector2(10, size.y - 12)
	_over.draw_line(b, b + Vector2(w, 0), Color.WHITE, 2.0)
	for x in [0.0, w]:
		_over.draw_line(b + Vector2(x, -5), b + Vector2(x, 0), Color.WHITE, 2.0)
	_text(b + Vector2(w + 6, 4), "%d m" % m10, Color.WHITE, 14)
	if _all.is_empty():
		_text(Vector2(12, 26), "Drawing the map ...", Color(1, 1, 1, 0.8), 15)
	_over.draw_rect(Rect2(Vector2.ZERO, size), Color(1, 1, 1, 0.35), false, 2.0)


func _text(at: Vector2, text: String, color: Color, fs: int) -> void:
	_over.draw_string_outline(_font, at, text, HORIZONTAL_ALIGNMENT_LEFT, -1, fs, 5, Color(0, 0, 0, 0.9))
	_over.draw_string(_font, at, text, HORIZONTAL_ALIGNMENT_LEFT, -1, fs, color)
