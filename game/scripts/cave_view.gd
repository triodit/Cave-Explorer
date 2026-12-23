extends Node3D
## One cave: loads its .glb at runtime, adds lights, the fly camera, the HUD
## and the pause menu.
##   F: flashlight / lit   G: switch flight mode   H: hide/show HUD   Esc: pause menu
##   M: map   X: cross-section where you are   P: pin what you look at
##   K: compass on / off   L: level gauge on / off   F1: the list of all keys
##   N: minimap size / off   Shift+N: clear the trail   B: leave a mark   Shift+B: take the nearest mark away

signal loaded
signal back_to_menu

const FlyCamera := preload("res://scripts/fly_camera.gd")
const HudScript := preload("res://scripts/hud.gd")
const TileStreamerScript := preload("res://scripts/tile_streamer.gd")

const MODE_HELP := {
	FlyCamera.Mode.UPRIGHT: "Upright flying",
	FlyCamera.Mode.STARFIGHTER: "Starfighter flying   Q / E: roll",
}
const WELCOME := "Mouse: look   W A S D: fly"
const CONTROLS := [
	["Mouse", "Look around"], ["W A S D", "Fly"], ["Space", "Up"], ["C or Ctrl", "Down"],
	["Shift", "Faster"], ["Mouse wheel", "Flying speed"], ["G", "Upright / Starfighter flying"], ["Q / E", "Roll (Starfighter)"],
	["F", "Flashlight / whole cave lit"], ["M", "Map"], ["N", "Minimap: size, off"], ["Shift + N", "Clear the trail"],
	["B", "Leave a mark"], ["Shift + B", "Take the nearest mark away"], ["P", "Pin with a note"], ["X", "Cross-section here"],
	["K", "Compass on / off"], ["L", "Level gauge on / off (each flight mode)"], ["H", "Hide the display"], ["F3", "Frame rate and memory"], ["F1", "This list"], ["Esc", "Menu"],
]

var cave: Dictionary
var camera: Camera3D
var streamer = null    # the tile streamer, when the cave uses the streamed tile format
var lit := false     # false = flashlight only (default), true = whole cave lit
var tags: Array = [] # location tags that came with the cave (cave_tags.gd)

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
	tags = CaveTags.of(cave)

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

	_credit = _make_label(_first_line(), 18)
	ui.add_child(_credit)
	_credit.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_LEFT)
	_credit.grow_vertical = Control.GROW_DIRECTION_BEGIN
	_credit.offset_left = 16
	_credit.offset_bottom = -38        # the line above the key tips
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
	_help = _make_help()
	ui.add_child(_help)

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
	_measure_colour()
	_start()


## The cave is there: hand over the controls.
func _start() -> void:
	set_lit(lit)
	_status.visible = false
	_hud.visible = true
	_loaded = true
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	_on_mode_changed(camera.mode)
	_hud.flash(WELCOME, 4.0)
	_show_tags()
	if _need_map(true):         # the minimap draws from the map; also shows pins and marks from last time
		_make_minimap()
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


## F switches between the two lighting modes.
##   Lit: the whole cave evenly lit in its scan colours.
##   Flashlight: dark cave, only your headlamp and a faint glow (default).
func set_lit(on: bool) -> void:
	lit = on
	_lamp.visible = not on
	_sun.visible = on
	_fill.visible = on
	_env.ambient_light_color = Color(1, 1, 1) if on else Color(0.55, 0.6, 0.7)
	_env.ambient_light_energy = 0.8 if on else 0.12
	_env.tonemap_mode = Environment.TONE_MAPPER_LINEAR if on else Environment.TONE_MAPPER_FILMIC


func _read_gltf(path: String) -> Array:
	var doc := GLTFDocument.new()
	var state := GLTFState.new()
	var err: int
	if cave.has("_model_bytes"):
		# Password-protected cave: the model was decrypted in memory and never touches the disk.
		err = doc.append_from_buffer(cave["_model_bytes"], "", state)
		_model_mem = cave["_model_bytes"]       # the map reads its triangles from here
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
	scan_chroma = RockTexture.chroma_of_model(model)
	_apply_rock()
	_place_camera()
	_start()


## Use one simple material everywhere: colour from the scan, rough rock,
## visible from both sides (in case a patch of wall faces the wrong way).
func _apply_cave_material(root: Node) -> void:
	var mat := ShaderMaterial.new()
	mat.shader = preload("res://shaders/cave_rock.gdshader")
	for mi in root.find_children("*", "MeshInstance3D", true, false):
		(mi as MeshInstance3D).material_override = mat


var scan_chroma := -1.0          ## how colourful the scan is (0 = grey), -1 until known


func _measure_colour() -> void:
	var s: PackedFloat32Array = streamer.chroma_samples.duplicate()
	s.sort()
	scan_chroma = s[s.size() / 2] if not s.is_empty() else -1.0
	_apply_rock()


## The generic rock texture: on for grey scans when the setting is auto (rock_texture.gd).
func _apply_rock() -> void:
	var m := RockTexture.mode()
	var grey := scan_chroma >= 0.0 and scan_chroma < RockTexture.GREY_CHROMA
	print("scan colour: %.3f (%s), rock texture %s" % [scan_chroma, "grey" if grey else "colour", m])
	RockTexture.show(m == "on" or (m == "auto" and grey))
	if _rock_button:
		_rock_button.text = _rock_text()


func _rock_text() -> String:
	var m := RockTexture.mode()
	var grey := scan_chroma >= 0.0 and scan_chroma < RockTexture.GREY_CHROMA
	match m:
		"on":
			return "Rock texture: always"
		"off":
			return "Rock texture: never"
	return "Rock texture: when grey (%s)" % ("on here" if grey else "off here")


func _next_rock_mode() -> void:
	RockTexture.set_mode(RockTexture.MODES[(RockTexture.MODES.find(RockTexture.mode()) + 1) % RockTexture.MODES.size()])
	_apply_rock()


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
	var names := {FlyCamera.Mode.UPRIGHT: "", FlyCamera.Mode.STARFIGHTER: "STARFIGHTER"}
	_hud.set_mode_text(names[mode])
	if _loaded:
		_hud.flash(MODE_HELP[mode], 2.0)


## Before the text box sees it: its own Esc would only stop the typing.
func _input(event: InputEvent) -> void:
	if _pin_box != null and event.is_action_pressed("ui_cancel"):
		_close_pin_box()
		get_viewport().set_input_as_handled()


func _unhandled_input(event: InputEvent) -> void:
	if not _loaded or _pin_box != null:
		return
	if event is InputEventKey and event.pressed and not event.echo and event.physical_keycode == KEY_F1 or \
			_help.visible and event.is_action_pressed("ui_cancel"):
		if map == null or not map.visible:       # the map screen has its own buttons
			_help.visible = not _help.visible
		get_viewport().set_input_as_handled()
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
	match event.physical_keycode:
		KEY_G:
			camera.toggle_mode()
		KEY_F:
			set_lit(not lit)
			_hud.flash("LIT: whole cave lit" if lit else "FLASHLIGHT", 1.5)
		KEY_K when map == null or not map.visible:
			_toggle_compass()
			_hud.flash("Compass on" if _hud.compass else "Compass off", 1.5)
		KEY_L when map == null or not map.visible:
			_toggle_level()
			_hud.flash("Level gauge on" if _hud.level else "Level gauge off", 1.5)
		KEY_H:
			_hud.visible = not _hud.visible
			_credit.visible = _hud.visible
		KEY_M:
			toggle_map()
		KEY_X when map == null or not map.visible:
			cut_here()
		KEY_P when map == null or not map.visible:
			_ask_pin()
		KEY_N when minimap != null:
			if event.shift_pressed:
				clear_trail()
			else:
				_hud.flash(minimap.cycle(), 1.5)
		KEY_B when map == null or not map.visible:
			if event.shift_pressed:
				remove_mark()
			else:
				leave_mark()
		KEY_F3:
			_toggle_perf()


var _model_mem := PackedByteArray()     # a password-protected whole model, kept for the map
var map = null           # the in-app map (map_view.gd), made the first time M is pressed


## M: open or close the map. The cave keeps running behind it.
func toggle_map() -> void:
	if not _need_map():
		return
	map.visible = not map.visible
	if minimap:
		minimap.visible = not map.visible and minimap.size_index >= 0
	map._first_map()
	camera.set_process(not map.visible)
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if map.visible else Input.MOUSE_MODE_CAPTURED


## Make the (hidden) map if there is none yet. False if this cave cannot be mapped.
func _need_map(quiet := false) -> bool:
	if map != null:
		return true
	var source := {}
	if streamer != null:
		source = {"index": streamer._index, "path": streamer._file.get_path_absolute() if streamer._file else "", "mem": streamer._mem}
	else:
		var path := "" if not _model_mem.is_empty() else String(cave["folder"]).path_join(cave.get("model", "game/cave.glb"))
		source = {"index": CaveMapper.model_index(path, _model_mem), "path": path, "mem": _model_mem}
	if source["index"].is_empty():
		push_warning("no map: unknown model layout")
		if not quiet:
			_hud.flash("This cave's file cannot be mapped", 3.0)
		return false
	map = Control.new()
	map.set_script(preload("res://scripts/map_view.gd"))
	map.source = source
	map.camera = camera
	map.cave = cave
	map.tags = tags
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
	camera.set_process(false)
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
	camera.set_process(true)
	camera.set_process_unhandled_input(true)
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


var minimap: Control = null


func _make_minimap() -> void:
	if map == null:
		return
	minimap = Control.new()
	minimap.set_script(preload("res://scripts/minimap.gd"))
	minimap.camera = camera
	minimap.map = map
	_hud.add_child(minimap)       # H hides it with the rest


## Shift+N, or the button in the pause menu. Marks and pins stay.
func clear_trail() -> void:
	if minimap:
		minimap.clear_trail()
		_hud.flash("Trail cleared", 1.5)


## B: leave a numbered mark where you are, like a reflector or a bit of flagging tape.
func leave_mark() -> void:
	if not _need_map():
		return
	var n: int = map.add_mark(camera.global_position - camera.global_transform.basis.y * 0.3)
	_hud.flash("Mark %d left here (Shift+B takes the nearest one away)" % n, 2.0)


## Shift+B: take away the nearest mark, if one is close.
func remove_mark() -> void:
	if not _need_map():
		return
	var n: int = map.remove_mark(camera.global_position, 6.0)
	_hud.flash("Mark %d taken away" % n if n > 0 else "No mark within 6 m", 1.5)


const MARK_COLOUR := Color(0.3, 1.0, 0.45)


## Pins float in the cave as labels; marks glow, with their number above.
func _show_pins() -> void:
	if _pin_marks:
		_pin_marks.queue_free()
	_pin_marks = Node3D.new()
	add_child(_pin_marks)
	var glow := StandardMaterial3D.new()
	glow.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	glow.albedo_color = MARK_COLOUR
	var gem := SphereMesh.new()
	gem.radius = 0.09
	gem.height = 0.26
	gem.radial_segments = 4
	gem.rings = 1
	gem.material = glow
	for m in map.notes.marks:
		var g := MeshInstance3D.new()
		g.mesh = gem
		g.position = m["pos"]
		g.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		_pin_marks.add_child(g)
		var l := Label3D.new()
		l.text = str(m["n"])
		l.position = m["pos"] + Vector3(0, 0.22, 0)
		l.vertical_alignment = VERTICAL_ALIGNMENT_BOTTOM
		l.billboard = BaseMaterial3D.BILLBOARD_ENABLED
		l.fixed_size = true
		l.no_depth_test = true       # seen through rock, so you can find your way back to it
		l.pixel_size = 0.0009
		l.font_size = 36
		l.outline_size = 12
		l.modulate = MARK_COLOUR
		l.visibility_range_end = 60.0
		_pin_marks.add_child(l)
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


var _tag_labels: Node3D = null


## The cave maker's tags float in the cave as labels.
func _show_tags() -> void:
	if _tag_labels:
		_tag_labels.queue_free()
	_tag_labels = Node3D.new()
	add_child(_tag_labels)
	for t in tags:
		_tag_labels.add_child(CaveTags.label(t))


## Hide HUD, credit and help text (used for clean comparison pictures).
func hide_overlay() -> void:
	_hud.visible = false
	_credit.visible = false


func _set_paused(p: bool) -> void:
	get_tree().paused = p
	_pause.visible = p
	if p:
		_level_button.text = _level_text()      # the setting of the flight mode you are in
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
	for item in [["Resume", func(): _set_paused(false)],
			["Controls", func(): _help.visible = true],
			["Clear trail", func():
				_set_paused(false)
				clear_trail()],
			["Back to cave list", func(): back_to_menu.emit()],
			["Quit", func(): get_tree().quit()]]:
		var b := Button.new()
		b.text = item[0]
		b.custom_minimum_size = Vector2(380, 70)
		b.add_theme_font_size_override("font_size", 30)
		b.pressed.connect(item[1])
		box.add_child(b)
	# a setting, before the ways out
	_rock_button = Button.new()
	_rock_button.text = _rock_text()
	_rock_button.tooltip_text = "Scans without colour are plain grey. This lays a made-up rock surface over them."
	_rock_button.custom_minimum_size = Vector2(380, 54)
	_rock_button.add_theme_font_size_override("font_size", 22)
	_rock_button.pressed.connect(_next_rock_mode)
	box.add_child(_rock_button)
	box.move_child(_rock_button, 4)
	_compass_button = Button.new()
	_compass_button.text = _compass_text()
	_compass_button.custom_minimum_size = Vector2(380, 54)
	_compass_button.add_theme_font_size_override("font_size", 22)
	_compass_button.pressed.connect(_toggle_compass)
	box.add_child(_compass_button)
	box.move_child(_compass_button, 5)
	_level_button = Button.new()
	_level_button.text = _level_text()
	_level_button.tooltip_text = "Pitch, roll and the horizon"
	_level_button.custom_minimum_size = Vector2(380, 54)
	_level_button.add_theme_font_size_override("font_size", 22)
	_level_button.pressed.connect(_toggle_level)
	box.add_child(_level_button)
	box.move_child(_level_button, 6)
	return shade


var _rock_button: Button = null
var _compass_button: Button = null
var _level_button: Button = null


func _compass_text() -> String:
	return "Compass: on" if _hud.compass else "Compass: off"


## K, or the button in the pause menu.
func _toggle_compass() -> void:
	_hud.set_compass(not _hud.compass)
	_compass_button.text = _compass_text()


func _level_text() -> String:
	var m := "Starfighter" if camera.mode == FlyCamera.Mode.STARFIGHTER else "Upright"
	return "Level gauge (%s): %s" % [m, "on" if _hud.level else "off"]


## L, or the button in the pause menu.
func _toggle_level() -> void:
	_hud.set_level(not _hud.level)
	_level_button.text = _level_text()


## The cave, which scan of it, and whose data it is. The full credit and licence are in the F1 list.
func _first_line() -> String:
	var who := str(cave.get("credit", ""))
	if who.ends_with(")") and who.find(" (") > 0:        # leave out the equipment
		who = who.left(who.rfind(" ("))
	return "%s  ·  %s" % [cave.get("name", ""), who] if who != "" else str(cave.get("name", ""))


var _help: Control


func _controls() -> Array:
	return CONTROLS


## F1: all keys, and the full credit of the scan.
func _make_help() -> Control:
	var middle := CenterContainer.new()
	middle.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	middle.mouse_filter = Control.MOUSE_FILTER_IGNORE
	middle.visible = false
	var panel := PanelContainer.new()
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.08, 0.09, 0.11, 0.96)
	style.set_content_margin_all(28)
	style.set_corner_radius_all(10)
	panel.add_theme_stylebox_override("panel", style)
	middle.add_child(panel)
	var col := VBoxContainer.new()
	col.add_theme_constant_override("separation", 16)
	panel.add_child(col)
	col.add_child(_make_label("Controls", 30))
	var grid := GridContainer.new()
	grid.columns = 4
	grid.add_theme_constant_override("h_separation", 22)
	grid.add_theme_constant_override("v_separation", 8)
	col.add_child(grid)
	var keys := _controls()
	var half := (keys.size() + 1) / 2
	for i in half:
		for k in [i, i + half]:
			for j in 2:
				var l := _make_label(keys[k][j] if k < keys.size() else "", 20)
				l.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
				l.custom_minimum_size.x = [110, 290][j]
				if j == 0:
					l.modulate = Color(1.0, 0.8, 0.25)
				grid.add_child(l)
	var about := _make_label("%s\nScan: %s\n%s" % [cave.get("name", ""), cave.get("credit", ""), cave.get("license", "")], 16)
	about.modulate.a = 0.75
	about.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	col.add_child(about)
	var b := Button.new()
	b.text = "Close (F1)"
	b.focus_mode = Control.FOCUS_NONE
	b.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	b.add_theme_font_size_override("font_size", 20)
	b.pressed.connect(func(): middle.visible = false)
	col.add_child(b)
	return middle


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
