extends Control
## On-screen instruments: compass band (top; K switches it), level gauge with pitch and roll (bottom centre; L switches it, separately per flight mode),
## flight-mode label (only when it is not the usual one), a short key tip, and a big message that flashes briefly.
## H hides/shows all of it (handled in cave_view.gd).

const BAND_WIDTH := 640.0
const BAND_HEIGHT := 46.0
const BAND_SPAN := 120.0         # degrees visible across the band
const HORIZON_RADIUS := 84.0
const DEG_PER_RADIUS := 45.0     # pitch of 45 deg moves the horizon one radius

const SKY := Color(0.24, 0.50, 0.78, 0.85)
const GROUND := Color(0.45, 0.30, 0.17, 0.85)
const INK := Color(1, 1, 1, 0.92)
const MARK := Color(1.0, 0.80, 0.25)
const PANEL := Color(0, 0, 0, 0.45)

const FlyCamera := preload("res://scripts/fly_camera.gd")
const SETTINGS := "user://settings.cfg"
const LEVEL_KEY := {FlyCamera.Mode.UPRIGHT: "level_gauge_upright", FlyCamera.Mode.STARFIGHTER: "level_gauge_starfighter"}

var camera: Camera3D
var compass := true              # the player's choices, remembered between runs
var _level := {}                 # flight mode -> level gauge on; off in Upright and on in Starfighter until changed
## The level gauge setting for the flight mode you are in.
var level: bool:
	get:
		return camera != null and bool(_level.get(camera.mode, false))

var _font: Font
var _mode_label: Label
var _tip: Label
var _flash: Label
var _flash_tween: Tween


func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	_font = get_theme_default_font()

	_mode_label = _label(24, MARK)
	_mode_label.set_anchors_and_offsets_preset(Control.PRESET_TOP_LEFT)
	_mode_label.position = Vector2(20, 16)

	_tip = _label(18, Color(1, 1, 1, 0.75))
	_tip.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_LEFT)
	_tip.grow_vertical = Control.GROW_DIRECTION_BEGIN
	_tip.offset_left = 16
	_tip.offset_bottom = -12

	_flash = _label(28, Color.WHITE)
	_flash.set_anchors_and_offsets_preset(Control.PRESET_CENTER)
	_flash.grow_horizontal = Control.GROW_DIRECTION_BOTH
	_flash.grow_vertical = Control.GROW_DIRECTION_BOTH
	_flash.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_flash.modulate.a = 0.0
	update_tip()
	var cfg := ConfigFile.new()
	cfg.load(SETTINGS)
	compass = bool(cfg.get_value("view", "compass", true))
	for m in LEVEL_KEY:
		_level[m] = bool(cfg.get_value("view", LEVEL_KEY[m], m == FlyCamera.Mode.STARFIGHTER))


func set_compass(on: bool) -> void:
	compass = on
	_remember("compass", on)


func set_level(on: bool) -> void:
	if camera == null:
		return
	_level[camera.mode] = on
	_remember(LEVEL_KEY[camera.mode], on)


func shows_horizon() -> bool:
	return level


func _remember(key: String, on: bool) -> void:
	var cfg := ConfigFile.new()
	cfg.load(SETTINGS)
	cfg.set_value("view", key, on)
	cfg.save(SETTINGS)


func update_tip() -> void:
	_tip.text = "F: flashlight   M: map   Esc: menu   F1: all controls"


func set_mode_text(text: String) -> void:
	_mode_label.text = text


## Big message in the middle of the screen that fades away.
func flash(text: String, seconds := 2.5) -> void:
	_flash.text = text
	_flash.modulate.a = 1.0
	if _flash_tween:
		_flash_tween.kill()
	_flash_tween = create_tween()
	_flash_tween.tween_interval(seconds)
	_flash_tween.tween_property(_flash, "modulate:a", 0.0, 0.8)


func _process(_delta: float) -> void:
	queue_redraw()


func _draw() -> void:
	if camera == null:
		return
	if compass:
		_draw_compass(camera.heading_degrees())
	if shows_horizon():
		_draw_horizon(camera.pitch_degrees(), camera.roll_degrees())


# ---- compass band ---------------------------------------------------------

func _draw_compass(heading: float) -> void:
	var cx := size.x / 2.0
	var top := 14.0
	var rect := Rect2(cx - BAND_WIDTH / 2.0, top, BAND_WIDTH, BAND_HEIGHT)
	draw_rect(rect, PANEL)
	var px_per_deg := BAND_WIDTH / BAND_SPAN
	var first := int(floor((heading - BAND_SPAN / 2.0) / 5.0)) * 5
	var d := first
	while d <= heading + BAND_SPAN / 2.0:
		var x := cx + (d - heading) * px_per_deg
		if x >= rect.position.x and x <= rect.end.x:
			var deg := posmod(d, 360)
			var long := deg % 15 == 0
			draw_line(Vector2(x, rect.end.y), Vector2(x, rect.end.y - (14.0 if long else 7.0)), INK, 2.0 if long else 1.0)
			if deg % 30 == 0:
				var names := {0: "N", 90: "E", 180: "S", 270: "W"}
				var text: String = names.get(deg, str(deg))
				var fs := 22 if names.has(deg) else 15
				var col := MARK if deg == 0 else INK
				var w := _font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, fs).x
				draw_string(_font, Vector2(x - w / 2.0, top + 22), text, HORIZONTAL_ALIGNMENT_LEFT, -1, fs, col)
		d += 5
	# centre pointer and readout
	draw_colored_polygon(PackedVector2Array([Vector2(cx - 8, rect.end.y + 10), Vector2(cx + 8, rect.end.y + 10), Vector2(cx, rect.end.y)]), MARK)
	var readout := "%03d°" % (int(round(heading)) % 360)
	var rw := _font.get_string_size(readout, HORIZONTAL_ALIGNMENT_LEFT, -1, 18).x
	var rp := Vector2(cx - rw / 2.0, rect.end.y + 30)
	draw_string_outline(_font, rp, readout, HORIZONTAL_ALIGNMENT_LEFT, -1, 18, 5, Color(0, 0, 0, 0.85))
	draw_string(_font, rp, readout, HORIZONTAL_ALIGNMENT_LEFT, -1, 18, INK)


# ---- artificial horizon ---------------------------------------------------

func _draw_horizon(pitch: float, roll: float) -> void:
	var c := Vector2(size.x / 2.0, size.y - 60.0 - HORIZON_RADIUS)
	var r := HORIZON_RADIUS
	var ang := deg_to_rad(-roll)       # world turns the opposite way to the craft
	var off := clampf(pitch, -89.0, 89.0) / DEG_PER_RADIUS * r   # nose up -> horizon moves down

	var circle := PackedVector2Array()
	for i in 64:
		circle.append(c + Vector2.from_angle(TAU * i / 64.0) * r)
	draw_colored_polygon(circle, GROUND)

	# Sky = the part of the dial above the (tilted, shifted) horizon line.
	var big := 4000.0
	var sky_half := PackedVector2Array([Vector2(-big, -big), Vector2(big, -big), Vector2(big, off), Vector2(-big, off)])
	var sky := PackedVector2Array()
	for p in sky_half:
		sky.append(c + p.rotated(ang))
	for poly in Geometry2D.intersect_polygons(circle, sky):
		draw_colored_polygon(poly, SKY)

	# Horizon line and pitch ladder (every 10 degrees).
	for step in range(-60, 61, 10):
		var y := off - step / DEG_PER_RADIUS * r
		if absf(y) > r * 0.92:
			continue
		var half := r * 0.95 if step == 0 else (r * 0.35 if step % 20 == 0 else r * 0.2)
		half = minf(half, sqrt(maxf(r * r - y * y, 0.0)))
		var a := c + Vector2(-half, y).rotated(ang)
		var b := c + Vector2(half, y).rotated(ang)
		draw_line(a, b, INK, 2.0 if step == 0 else 1.0, true)

	# Fixed "aircraft" marker and the dial's edge.
	draw_polyline(PackedVector2Array([c + Vector2(-34, 0), c + Vector2(-12, 0), c + Vector2(0, 9), c + Vector2(12, 0), c + Vector2(34, 0)]), MARK, 3.0, true)
	draw_circle(c, 3.0, MARK)
	draw_arc(c, r, 0, TAU, 64, Color(0, 0, 0, 0.8), 3.0, true)
	# Roll pointer at the top of the dial.
	var tip := c + Vector2(0, -r + 2).rotated(ang)
	draw_colored_polygon(PackedVector2Array([tip, tip + Vector2(-6, 11).rotated(ang), tip + Vector2(6, 11).rotated(ang)]), INK)

	var txt := "pitch %+d°   roll %+d°" % [int(round(pitch)), int(round(roll))]
	var tw := _font.get_string_size(txt, HORIZONTAL_ALIGNMENT_LEFT, -1, 15).x
	var tp := Vector2(c.x - tw / 2.0, c.y - r - 10)
	draw_string_outline(_font, tp, txt, HORIZONTAL_ALIGNMENT_LEFT, -1, 15, 5, Color(0, 0, 0, 0.85))
	draw_string(_font, tp, txt, HORIZONTAL_ALIGNMENT_LEFT, -1, 15, INK)


func _label(font_size: int, color: Color) -> Label:
	var l := Label.new()
	l.add_theme_font_size_override("font_size", font_size)
	l.add_theme_color_override("font_color", color)
	l.add_theme_color_override("font_outline_color", Color.BLACK)
	l.add_theme_constant_override("outline_size", 6)
	l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(l)
	return l
