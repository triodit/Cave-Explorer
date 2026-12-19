extends Node3D
## One cave: loads its .glb at runtime, adds lights, the fly camera, the HUD
## and the pause menu.
##   F: switch flight mode   G: flashlight / lit   H: hide/show HUD   Esc: pause menu
##   M: map   X: cross-section where you are   P: pin what you look at

signal loaded
signal back_to_menu
signal note(text: String)        ## every message shown big on screen (tests listen to this)

const FlyCamera := preload("res://scripts/fly_camera.gd")
const HudScript := preload("res://scripts/hud.gd")
const TileStreamerScript := preload("res://scripts/tile_streamer.gd")

const MODE_HELP := {
	FlyCamera.Mode.UPRIGHT: "UPRIGHT\nMouse: look   W A S D: move   Space: up   C / Ctrl: down\nShift: faster   Wheel: speed",
	FlyCamera.Mode.STARFIGHTER: "STARFIGHTER\nMouse: pitch / yaw   Q / E: roll   W A S D: move   Space: up   C / Ctrl: down\nShift: faster   Wheel: speed",
}

var cave: Dictionary
var camera: Camera3D
var streamer = null    # the tile streamer, when the cave uses the streamed tile format
var lit := true      # true = whole cave lit (default), false = flashlight only

# The hidden fun modes (scripts/fun): "", "walk", "scanner" or "explorer".
var fun := ""
var walker: CaveWalker = null
var rock: CaveCollision = null
var scanner: CaveScanner = null
var explorer: CaveExplorer = null
var _fun_hud: Control = null
var _fun_row: VBoxContainer      ## fun buttons in the pause menu

var _lamp: SpotLight3D
var _sun: DirectionalLight3D
var _fill: DirectionalLight3D

var _env: Environment
var _hud: Control
var _status: Label
var _credit: Label
var _pause: Control
var _thread: Thread
var _loaded := false


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS   # so Esc works while paused
	fun = cave.get("_fun", "")
	if fun != "":
		_use_fun_start()

	# Very dark, slightly blue cave air, with a little ambient light so
	# nothing is ever pure black.
	_env = Environment.new()
	_env.background_mode = Environment.BG_COLOR
	_env.background_color = Color(0.01, 0.012, 0.015)
	_env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	_env.ambient_light_color = Color(0.55, 0.6, 0.7)
	_env.ambient_light_energy = 0.12
	_env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	if RenderingServer.get_current_rendering_method() != "gl_compatibility":
		_env.adjustment_enabled = true
		_env.adjustment_color_correction = _look_curve()
	var world_env := WorldEnvironment.new()
	world_env.environment = _env
	add_child(world_env)

	camera = Camera3D.new()
	camera.set_script(FlyCamera)
	camera.near = 0.03
	camera.far = 2000.0
	camera.fov = 75
	camera.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(camera)
	camera.mode_changed.connect(_on_mode_changed)

	# Headlamp: a spotlight fixed to the camera.
	_lamp = SpotLight3D.new()
	_lamp.spot_range = 40.0
	_lamp.spot_angle = 38.0
	_lamp.spot_angle_attenuation = 0.8
	_lamp.spot_attenuation = 1.2
	_lamp.light_energy = 3.0
	_lamp.light_color = Color(1.0, 0.96, 0.88)
	_lamp.position = Vector3(0.12, -0.08, 0)   # a little to the side, like a real lamp
	camera.add_child(_lamp)

	# Lit mode: bright even ambient shows every wall in its true scan colour,
	# plus a soft light from just behind your eyes (it turns with the camera),
	# so bumps and ledges still read as 3D whichever way you look.
	_sun = DirectionalLight3D.new()
	_sun.rotation_degrees = Vector3(-12, 15, 0)   # angled slightly down and across the view
	_sun.light_energy = 0.55
	_sun.light_color = Color(1.0, 0.98, 0.95)
	_sun.shadow_enabled = false
	camera.add_child(_sun)
	_fill = DirectionalLight3D.new()
	_fill.rotation_degrees = Vector3(-70, 0, 0)   # gentle light from above
	_fill.light_energy = 0.15
	_fill.shadow_enabled = false
	add_child(_fill)

	var ui := CanvasLayer.new()
	add_child(ui)

	_hud = Control.new()
	_hud.set_script(HudScript)
	_hud.camera = camera
	_hud.visible = false
	ui.add_child(_hud)

	_credit = _make_label("%s  ·  scan: %s  ·  %s" % [cave.get("name", ""), cave.get("credit", ""), cave.get("license", "")], 18)
	ui.add_child(_credit)
	_credit.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_LEFT)
	_credit.grow_vertical = Control.GROW_DIRECTION_BEGIN
	_credit.offset_left = 16
	_credit.offset_bottom = -38        # above the key tips, which can reach all the way across
	_credit.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	_credit.modulate.a = 0.75

	_status = _make_label("Loading %s ..." % cave.get("name", "cave"), 40)
	ui.add_child(_status)
	_status.set_anchors_and_offsets_preset(Control.PRESET_CENTER)
	_status.grow_horizontal = Control.GROW_DIRECTION_BOTH
	_status.grow_vertical = Control.GROW_DIRECTION_BOTH

	_pause = _make_pause_menu()
	_pause.visible = false
	ui.add_child(_pause)
	_pause.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)

	# Streamed tile format (long caves): tiles load while you fly, near ones in more detail.
	if _use_tiles():
		streamer = TileStreamerScript.new()
		streamer.name = "Tiles"
		add_child(streamer)
		var ok: bool
		if cave.has("_tiles_bin"):
			ok = streamer.open_memory(cave["_tiles_index"], cave["_tiles_bin"])
			cave.erase("_tiles_bin")
			cave.erase("_tiles_index")
		else:
			ok = streamer.open(cave["folder"])
		if ok and fun == "scanner":      # the cave itself is never drawn, only made solid
			_place_camera()
			_start_fun()
			return
		if ok:
			streamer.camera = camera
			for arg in OS.get_cmdline_user_args():
				if arg.begins_with("--tile-budget="):   # MB of video memory for tiles (testing)
					streamer.budget_bytes = int(float(arg.trim_prefix("--tile-budget=")) * 1e6)
				elif arg.begins_with("--tile-fade="):   # seconds to blend between detail levels (testing)
					streamer.fade_time = float(arg.trim_prefix("--tile-fade="))
			_place_camera()
			streamer.base_ready.connect(_on_tiles_ready, CONNECT_ONE_SHOT)
			return
		streamer.queue_free()
		streamer = null
	if fun != "":
		_status.text = "This cave is in the old format.\nThe fun modes need a streamed cave. Esc: menu"
		_loaded = true
		return
	# Read the file on a background thread so the "Loading" text stays responsive.
	var path: String = cave["folder"].path_join(cave.get("model", "game/cave.glb"))
	_thread = Thread.new()
	_thread.start(_read_gltf.bind(path))


func _use_tiles() -> bool:
	if cave.has("_tiles_bin"):
		return true
	if cave.has("_model_bytes") or "--no-tiles" in OS.get_cmdline_user_args():
		return false
	return FileAccess.file_exists(String(cave.get("folder", "")).path_join("game/tiles.json"))


func _on_tiles_ready() -> void:
	if fun != "" and walker == null:
		_start_fun()                 # comes back here once the player stands on the floor
		return
	if dark():
		lit = false
	set_lit(lit)
	_status.visible = false
	_hud.visible = true
	_loaded = true
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	if walker != null:
		_show_fun_help(7.0)
	else:
		_on_mode_changed(camera.mode)
		_hud.flash(MODE_HELP[camera.mode] + "\n\nF: switch flight mode", 6.0)
	if not dark() and FileAccess.file_exists(MapNotes.path_for(cave)):     # show the pins from last time
		_need_map()
	loaded.emit()


## The Vulkan renderers show the same lighting much brighter and flatter than the OpenGL one the
## cave's look was set up with. This curve (picture brightness in -> out, measured from the same
## views in both) brings it back, so caves look alike on every PC.
const LOOK_CURVE := [[0.0, 0.008], [0.031, 0.015], [0.062, 0.034], [0.125, 0.06], [0.156, 0.085],
	[0.188, 0.105], [0.219, 0.127], [0.25, 0.147], [0.312, 0.187], [0.375, 0.236], [0.438, 0.266],
	[0.5, 0.298], [0.562, 0.324], [0.594, 0.349], [0.625, 0.382], [0.656, 0.413], [0.688, 0.44],
	[0.719, 0.468], [0.75, 0.497], [0.781, 0.531], [0.812, 0.569], [0.844, 0.611], [0.875, 0.656],
	[0.906, 0.706], [0.938, 0.756], [0.969, 0.804], [1.0, 0.865]]


func _look_curve() -> GradientTexture1D:
	var g := Gradient.new()
	var offsets := PackedFloat32Array()
	var colors := PackedColorArray()
	for p in LOOK_CURVE:
		offsets.append(p[0])
		colors.append(Color(p[1], p[1], p[1]))
	g.offsets = offsets
	g.colors = colors
	var t := GradientTexture1D.new()
	t.width = 1024
	t.use_hdr = true         # finer steps than 8 bits, so dark walls do not band
	t.gradient = g
	return t


## G switches between the two lighting modes.
##   Lit: the whole cave evenly lit in its scan colours (default).
##   Flashlight: dark cave, only your headlamp and a faint glow.
func set_lit(on: bool) -> void:
	lit = on
	_lamp.visible = not on
	_sun.visible = on
	_fill.visible = on
	_env.ambient_light_color = Color(1, 1, 1) if on else Color(0.55, 0.6, 0.7)
	_env.ambient_light_energy = 0.8 if on else 0.12
	_env.tonemap_mode = Environment.TONE_MAPPER_LINEAR if on else Environment.TONE_MAPPER_FILMIC
	if dark():
		_env.ambient_light_energy = 0.0
		_env.background_color = Color.BLACK
		if fun == "scanner":         # dots show their colours as they are
			_lamp.visible = false
			_env.adjustment_enabled = false
			_env.tonemap_mode = Environment.TONE_MAPPER_LINEAR


func _read_gltf(path: String) -> Array:
	var doc := GLTFDocument.new()
	var state := GLTFState.new()
	var err: int
	if cave.has("_model_bytes"):
		# Password-protected cave: the model was decrypted in memory and never touches the disk.
		err = doc.append_from_buffer(cave["_model_bytes"], "", state)
		cave.erase("_model_bytes")
	else:
		err = doc.append_from_file(path, state)
	call_deferred("_on_gltf_read")
	return [err, doc, state, path]


func _on_gltf_read() -> void:
	var result: Array = _thread.wait_to_finish()
	var err: int = result[0]
	if err != OK:
		_status.text = "Could not load %s\n(%s)" % [result[3], error_string(err)]
		push_error(_status.text)
		return
	var model: Node = result[1].generate_scene(result[2])
	if model == null:
		_status.text = "Could not build the cave model."
		return
	add_child(model)
	_apply_cave_material(model)
	_apply_lod_ranges(model)
	set_lit(lit)
	_place_camera()
	_status.visible = false
	_hud.visible = true
	_loaded = true
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	_on_mode_changed(camera.mode)
	_hud.flash(MODE_HELP[camera.mode] + "\n\nF: switch flight mode", 6.0)
	loaded.emit()


## Use one simple material everywhere: colour from the scan, rough rock,
## visible from both sides (in case a patch of wall faces the wrong way).
func _apply_cave_material(root: Node) -> void:
	var mat := ShaderMaterial.new()
	mat.shader = preload("res://shaders/cave_rock.gdshader")
	for mi in root.find_children("*", "MeshInstance3D", true, false):
		(mi as MeshInstance3D).material_override = mat


## Big caves come in chunks, each with 3 detail levels (nodes named c012_l0/_l1/_l2).
## Godot shows exactly one level per chunk depending on camera distance:
## full detail nearby, a quarter of the triangles further out, a sixteenth far away.
func _apply_lod_ranges(root: Node) -> void:
	var ranges: Dictionary = cave.get("lod_ranges", {})
	var count := 0
	for mi in root.find_children("*", "MeshInstance3D", true, false):
		var n := String(mi.name)
		var parts := n.split("_l")
		if parts.size() != 2 or not ranges.has(parts[0]):
			continue
		var r := _tighten(ranges[parts[0]])
		var level := int(parts[1])
		var gi := mi as GeometryInstance3D
		# No margins: with fade off, Godot uses margins as hysteresis, and a chunk could end up
		# with no level shown at all (a black hole in the cave). Levels swap instantly instead.
		var margin := 0.0
		match level:
			0:
				gi.visibility_range_begin = 0.0
				gi.visibility_range_end = r[0]
				gi.visibility_range_end_margin = margin
			1:
				gi.visibility_range_begin = r[0]
				gi.visibility_range_begin_margin = margin
				gi.visibility_range_end = r[1]
				gi.visibility_range_end_margin = margin
			_:
				gi.visibility_range_begin = r[1]
				gi.visibility_range_begin_margin = margin
				gi.visibility_range_end = 0.0
		count += 1
	if count:
		print("detail levels set on %d chunk meshes" % count)


## The pipeline's switch distances (0.75 x chunk size + 4 m) keep full detail
## a long way out, which draws 10M+ triangles in the biggest caves. Pull them in
## so full detail ends just past the far side of the chunk you are in.
const LOD_NEAR_FACTOR := 0.38
func _tighten(r: Array) -> Array:
	var chunk_diag := maxf((float(r[0]) - 4.0) / 0.75, 1.0)
	var near := chunk_diag * LOD_NEAR_FACTOR + 1.0
	return [near, near * 2.2]


func _bounds_size() -> Vector3:
	var a: Array = cave.get("bounds_min", [0, 0, 0])
	var b: Array = cave.get("bounds_max", [10, 10, 10])
	return Vector3(b[0], b[1], b[2]) - Vector3(a[0], a[1], a[2])


func _place_camera() -> void:
	var p = cave.get("start_position", null)
	var look = cave.get("start_look", [1, 0, 0])
	var pos := Vector3.ZERO
	if p is Array and p.size() == 3:
		pos = Vector3(p[0], p[1], p[2])
	else:
		var a: Array = cave.get("bounds_min", [0, 0, 0])
		pos = Vector3(a[0], a[1], a[2]) + _bounds_size() / 2.0
	var dir := Vector3(look[0], look[1], look[2]).normalized()
	camera.position = pos
	if absf(dir.dot(Vector3.UP)) > 0.98:
		dir = Vector3.FORWARD
	camera.look_at(pos + dir, Vector3.UP)
	camera.sync_angles()
	# A comfortable starting speed for the size of the cave.
	camera.speed = clampf(_bounds_size().length() / 25.0, 0.4, 6.0)


func _on_mode_changed(mode: int) -> void:
	var names := {FlyCamera.Mode.UPRIGHT: "UPRIGHT", FlyCamera.Mode.STARFIGHTER: "STARFIGHTER"}
	_hud.set_mode_text(names[mode])
	if _loaded:
		_hud.flash(MODE_HELP[mode], 3.0)


## Before the text box sees it: its own Esc would only stop the typing.
func _input(event: InputEvent) -> void:
	if _pin_box != null and event.is_action_pressed("ui_cancel"):
		_close_pin_box()
		get_viewport().set_input_as_handled()


func _unhandled_input(event: InputEvent) -> void:
	if not _loaded or _pin_box != null:
		return
	if event.is_action_pressed("ui_cancel") and map != null and map.visible:
		toggle_map()
		get_viewport().set_input_as_handled()
		return
	if event.is_action_pressed("ui_cancel"):
		_set_paused(not get_tree().paused)
		get_viewport().set_input_as_handled()
		return
	if get_tree().paused or not (event is InputEventKey) or not event.pressed or event.echo:
		return
	if dark() and not event.physical_keycode in [KEY_H, KEY_F3]:
		return                       # lights and maps would spoil it
	match event.physical_keycode:
		KEY_F when walker == null:
			camera.toggle_mode()
		KEY_G:
			set_lit(not lit)
			_hud.flash("LIT: whole cave lit" if lit else "FLASHLIGHT", 1.5)
		KEY_H:
			_hud.visible = not _hud.visible
			_credit.visible = _hud.visible
			if _fun_hud:
				_fun_hud.visible = _hud.visible
		KEY_M:
			toggle_map()
		KEY_X when map == null or not map.visible:
			cut_here()
		KEY_P when map == null or not map.visible:
			_ask_pin()
		KEY_F3:
			_toggle_perf()


var map = null           # the in-app map (map_view.gd), made the first time M is pressed


## M: open or close the map. The cave keeps running behind it.
func toggle_map() -> void:
	if not _need_map():
		return
	map.visible = not map.visible
	map._first_map()
	_steer(not map.visible)
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if map.visible else Input.MOUSE_MODE_CAPTURED


## Make the (hidden) map if there is none yet. False if this cave cannot be mapped.
func _need_map() -> bool:
	if map != null:
		return true
	if streamer == null:
		_hud.flash("Maps need a cave in the streamed format", 3.0)
		return false
	map = Control.new()
	map.set_script(preload("res://scripts/map_view.gd"))
	map.streamer = streamer
	map.camera = camera
	map.cave = cave
	map.visible = false
	_hud.get_parent().add_child(map)
	map.cut_ready.connect(func(cut, error):
		if not map.visible:
			_hud.flash("Cross-section %s added. Press M to see it." % cut if error == "" else "No cross-section: " + error, 3.0))
	map.pin_changed.connect(_show_pins)
	map.mapper.finished.connect(_on_picked)
	_show_pins()
	return true


## X: cut the passage where you are, square to where you look.
func cut_here() -> void:
	if _need_map():
		_hud.flash("Cutting ...", 1.0)
		map.cut_here(camera.global_position, -camera.global_transform.basis.z)


const PIN_WORDS := ["Pit", "Water", "Lava drips", "Formation", "Breakdown", "Too tight", "Survey station"]
var _pin_box: Control = null
var _pin_at = null               # where the new pin goes, once known
var _pin_text := ""              # typed before that was known
var _pin_marks: Node3D = null


## P: pin the rock in the middle of the view. Asks for its name meanwhile.
func _ask_pin() -> void:
	if not _need_map():
		return
	_pin_at = null
	_pin_text = ""
	map.mapper.pick("pick", camera.global_position, -camera.global_transform.basis.z)
	_steer(false)
	camera.set_process_unhandled_input(false)     # a click beside the box must not grab the mouse
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	var panel := PanelContainer.new()
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.13, 0.14, 0.16, 0.95)
	style.set_content_margin_all(16)
	style.set_corner_radius_all(8)
	panel.add_theme_stylebox_override("panel", style)
	_hud.get_parent().add_child(panel)
	var box := VBoxContainer.new()
	panel.add_child(box)
	var title := Label.new()
	title.text = "What is here?"
	title.add_theme_font_size_override("font_size", 24)
	box.add_child(title)
	var flow := HFlowContainer.new()
	flow.custom_minimum_size = Vector2(460, 0)
	box.add_child(flow)
	for w in PIN_WORDS:
		var b := Button.new()
		b.text = w
		b.focus_mode = Control.FOCUS_NONE
		b.add_theme_font_size_override("font_size", 18)
		b.pressed.connect(_put_pin.bind(w))
		flow.add_child(b)
	var edit := LineEdit.new()
	edit.placeholder_text = "or type a note and press Enter (Esc: cancel)"
	edit.max_length = 60
	edit.add_theme_font_size_override("font_size", 18)
	edit.text_submitted.connect(_put_pin)
	box.add_child(edit)
	panel.set_anchors_and_offsets_preset(Control.PRESET_CENTER_BOTTOM)
	panel.grow_horizontal = Control.GROW_DIRECTION_BOTH
	panel.grow_vertical = Control.GROW_DIRECTION_BEGIN
	panel.offset_bottom = -220
	_pin_box = panel
	edit.grab_focus.call_deferred()


func _put_pin(text: String) -> void:
	text = text.strip_edges()
	if text != "":
		_pin_text = text
		if _pin_at != null:
			_add_pin()
	_close_pin_box()


func _on_picked(tag: String, r: Dictionary) -> void:
	if tag != "pick":
		return
	_pin_at = r.get("point", camera.global_position)     # looking out of the scan: pin where you are
	if _pin_text != "":
		_add_pin()


func _add_pin() -> void:
	map.add_pin(_pin_text, _pin_at)
	_hud.flash("Pinned: " + _pin_text, 2.0)
	_pin_text = ""


func _close_pin_box() -> void:
	if _pin_box:
		_pin_box.queue_free()
		_pin_box = null
	_steer(true)
	camera.set_process_unhandled_input(walker == null)
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


## Pins float in the cave as labels.
func _show_pins() -> void:
	if _pin_marks:
		_pin_marks.queue_free()
	_pin_marks = Node3D.new()
	add_child(_pin_marks)
	for p in map.notes.pins:
		var l := Label3D.new()
		l.text = p["text"] + "\n\u25bc"
		l.position = p["pos"]
		l.vertical_alignment = VERTICAL_ALIGNMENT_BOTTOM
		l.billboard = BaseMaterial3D.BILLBOARD_ENABLED
		l.fixed_size = true
		l.no_depth_test = true
		l.pixel_size = 0.0009
		l.font_size = 40
		l.outline_size = 12
		l.modulate = Color(1.0, 0.85, 0.3)
		l.visibility_range_end = 40.0
		_pin_marks.add_child(l)


## Hide HUD, credit and help text (used for clean comparison pictures).
func hide_overlay() -> void:
	_hud.visible = false
	_credit.visible = false


func _set_paused(p: bool) -> void:
	get_tree().paused = p
	_fill_fun_row()
	_pause.visible = p
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if p else Input.MOUSE_MODE_CAPTURED


func _make_pause_menu() -> Control:
	var shade := ColorRect.new()
	shade.color = Color(0, 0, 0, 0.6)
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 18)
	shade.add_child(box)
	box.set_anchors_and_offsets_preset(Control.PRESET_CENTER)
	box.grow_horizontal = Control.GROW_DIRECTION_BOTH
	box.grow_vertical = Control.GROW_DIRECTION_BOTH
	box.add_child(_make_label("Paused", 48))
	_fun_row = VBoxContainer.new()
	_fun_row.add_theme_constant_override("separation", 10)
	for item in [["Resume", func(): _set_paused(false)],
			["Back to cave list", func(): back_to_menu.emit()],
			["Quit", func(): get_tree().quit()]]:
		var b := Button.new()
		b.text = item[0]
		b.custom_minimum_size = Vector2(380, 70)
		b.add_theme_font_size_override("font_size", 30)
		b.pressed.connect(item[1])
		box.add_child(b)
	box.add_child(_fun_row)
	return shade


# ---- fun modes ------------------------------------------------------------

## Scanner and explorer: no lights, no maps, no flying.
func dark() -> bool:
	return fun in ["scanner", "explorer"]


## Where the fun modes start: the spot set in this cave (pause menu), else the one that came
## with the cave ("fun" in cave.json), else the normal start.
func _use_fun_start() -> void:
	var made: Dictionary = cave.get("fun", {}) if cave.get("fun") is Dictionary else {}
	for k in ["start_position", "start_look"]:
		if made.has(k):
			cave[k] = made[k]
	var n := MapNotes.new()
	n.open(cave)
	if n.start != null:
		cave["start_position"] = MapNotes._l(n.start["pos"])
		cave["start_look"] = MapNotes._l(n.start["look"])


func _start_fun() -> void:
	rock = CaveCollision.new()
	rock.streamer = streamer
	rock.process_mode = Node.PROCESS_MODE_PAUSABLE
	rock.radius = {"scanner": CaveScanner.RANGE, "explorer": 14.0}.get(fun, 8.0)
	rock.with_colour = fun == "scanner"
	rock.with_floors = fun == "explorer"
	walker = CaveWalker.new()
	walker.process_mode = Node.PROCESS_MODE_PAUSABLE
	walker.camera = camera
	walker.rock = rock
	walker.start = camera.global_position
	walker.look = -camera.global_transform.basis.z
	camera.set_process(false)
	camera.set_process_unhandled_input(false)
	camera._mouse_pending = Vector2.ZERO
	camera._velocity = Vector3.ZERO
	add_child(rock)
	add_child(walker)
	walker.ready_to_walk.connect(_on_tiles_ready, CONNECT_ONE_SHOT)
	walker.no_floor.connect(func():
		_loaded = true
		_status.visible = true
		_status.text = "There is no floor to stand on near the start of this cave.\nEsc: menu"
		loaded.emit(), CONNECT_ONE_SHOT)
	_hud.instruments = not dark()
	if fun == "scanner":
		scanner = CaveScanner.new()
		scanner.full_colour = _scan_colour()
		scanner.camera = camera
		scanner.rock = rock
		scanner.process_mode = Node.PROCESS_MODE_PAUSABLE
		add_child(scanner)
		scanner.colour_changed.connect(_keep_scan_colour)
	elif fun == "explorer":
		_lamp.light_energy = 4.0
		explorer = CaveExplorer.new()
		explorer.camera = camera
		explorer.walker = walker
		explorer.rock = rock
		explorer.lamp = _lamp
		explorer.process_mode = Node.PROCESS_MODE_PAUSABLE
		add_child(explorer)
		explorer.say.connect(func(t):
			_hud.flash(t, 2.5)
			note.emit(t))
	if dark():
		_fun_hud = Control.new()
		_fun_hud.set_script(preload("res://scripts/fun/fun_hud.gd"))
		_fun_hud.scanner = scanner
		_fun_hud.explorer = explorer
		_hud.get_parent().add_child(_fun_hud)
		_hud.get_parent().move_child(_fun_hud, 0)


func _show_fun_help(seconds: float) -> void:
	var feet := "W A S D: walk   Shift: hurry   Space: jump, hold it at a wall to climb\nC: crouch   Ctrl: crawl   U: unstuck"
	var own: String = {
		"walk": "WALK\n",
		"scanner": "SCANNER\nLeft mouse: scan   Wheel: beam width   Right mouse: big sweep   T: true colour / rainbow\n",
		"explorer": "EXPLORER\nF: headlamp   R: fresh battery   Left mouse: throw a glowstick\nRight mouse: candle   E: light or put out a candle, take back a glowstick\n",
	}[fun]
	_hud.flash(own + feet, seconds)
	_hud.set_mode_text(FunModes.NAMES[fun].to_upper())
	_hud.set_tip({
		"walk": "G: flashlight / lit  |  M: map  |  X: cross-section  |  P: pin  |  U: unstuck  |  H: hide HUD  |  Esc: menu",
		"scanner": "Left: scan  |  Right: sweep  |  Wheel: beam  |  T: colours  |  U: unstuck  |  H: hide HUD  |  Esc: menu",
		"explorer": "F: lamp  |  R: battery  |  Left: glowstick  |  Right: candle  |  E: use  |  U: unstuck  |  H: hide HUD  |  Esc: menu",
	}[fun])


## Give the controls to the player, or take them away while a map or text box is open.
func _steer(on: bool) -> void:
	if walker != null:
		walker.active = on
	else:
		camera.set_process(on)


func walk_from_here() -> void:
	if streamer == null or walker != null:
		return
	fun = "walk"
	_start_fun()


func fly_from_here() -> void:
	if fun != "walk" or walker == null:
		return
	fun = ""
	walker.queue_free()
	rock.queue_free()
	walker = null
	rock = null
	camera.sync_angles()
	camera.set_process(true)
	camera.set_process_unhandled_input(true)
	_on_mode_changed(camera.mode)
	_hud.update_tip()


func set_fun_start() -> void:
	_keep(func(n):
		n.start = {"pos": camera.global_position, "look": -camera.global_transform.basis.z})
	_hud.flash("Walk, Scanner and Explorer start here from now on", 3.0)


func _scan_colour() -> bool:
	var n := MapNotes.new()
	n.open(cave)
	if n.scan_colour != null:
		return n.scan_colour
	var made = cave.get("fun")
	if made is Dictionary and made.has("scan_colour"):
		return made["scan_colour"]
	var p = cave.get("pipeline")
	return p is Dictionary and p.get("colour", "") == "rgb"     # grey scans look better as a rainbow


func _keep_scan_colour(on: bool) -> void:
	_keep(func(n): n.scan_colour = on)


## Change something in this cave's saved notes (the open map has its own copy of them).
func _keep(change: Callable) -> void:
	var n: MapNotes
	if map != null:
		n = map.notes
	else:
		n = MapNotes.new()
		n.open(cave)
	change.call(n)
	n.save()


func _fill_fun_row() -> void:
	for c in _fun_row.get_children():
		c.queue_free()
	if not _loaded or streamer == null or not (FunModes.unlocked() or fun != ""):
		return
	var items := []
	if fun == "":
		items.append(["Walk from here", walk_from_here])
	elif fun == "walk":
		items.append(["Fly", fly_from_here])
	if not dark():
		items.append(["Start fun modes here", set_fun_start])
	for item in items:
		var b := Button.new()
		b.text = item[0]
		b.custom_minimum_size = Vector2(380, 50)
		b.add_theme_font_size_override("font_size", 22)
		b.pressed.connect(func():
			_set_paused(false)
			item[1].call())
		_fun_row.add_child(b)


func _make_label(text: String, size: int) -> Label:
	var l := Label.new()
	l.text = text
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_outline_color", Color.BLACK)
	l.add_theme_constant_override("outline_size", 6)
	return l


func _exit_tree() -> void:
	if _thread and _thread.is_started():
		_thread.wait_to_finish()
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE


## F3: frame rate, frame time, video memory, game memory and tiles in use (for comparing engines).
var _perf: Label = null
var _perf_worst := 0.0
var _perf_t := 0.0


func _toggle_perf() -> void:
	if _perf == null:
		_perf = Label.new()
		_perf.add_theme_font_size_override("font_size", 18)
		_perf.add_theme_color_override("font_color", Color(0.6, 1.0, 0.6))
		_perf.add_theme_color_override("font_outline_color", Color.BLACK)
		_perf.add_theme_constant_override("outline_size", 6)
		_perf.position = Vector2(20, 60)
		_perf.mouse_filter = Control.MOUSE_FILTER_IGNORE
		var layer := CanvasLayer.new()
		layer.layer = 50
		layer.add_child(_perf)
		add_child(layer)
		_perf.visible = false
	_perf.visible = not _perf.visible


func _process(delta: float) -> void:
	if _perf == null or not _perf.visible:
		return
	_perf_worst = maxf(_perf_worst, delta * 1000.0)
	_perf_t += delta
	if _perf_t < 0.25:
		return
	_perf_t = 0.0
	var vram := Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / 1e6
	var ram := OS.get_static_memory_usage() / 1e6
	var txt := "%d fps   %.1f ms   worst (last 1/4 s) %.1f ms\nvideo memory %d MB   game memory %d MB" % [
		Engine.get_frames_per_second(), 1000.0 / maxf(Engine.get_frames_per_second(), 1.0), _perf_worst, vram, ram]
	if streamer != null:
		var c: Array = streamer.level_counts()
		txt += "\ntiles shown: full %d / medium %d / coarse %d  (of %d)   tile budget %d of %d MB" % [
			c[1], c[2], c[3], streamer._tiles.size(), streamer.used_bytes / 1000000, streamer.budget_bytes / 1000000]
	_perf.text = txt
	_perf_worst = 0.0
