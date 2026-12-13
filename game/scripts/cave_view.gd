extends Node3D
## One cave: loads its .glb at runtime, adds lights, the fly camera, the HUD
## and the pause menu.
##   F: switch flight mode   G: global illumination on/off   H: hide/show HUD   Esc: pause menu

signal loaded
signal back_to_menu

const FlyCamera := preload("res://scripts/fly_camera.gd")
const HudScript := preload("res://scripts/hud.gd")

const MODE_HELP := {
	FlyCamera.Mode.UPRIGHT: "UPRIGHT\nMouse: look   W A S D: move   Space: up   C / Ctrl: down\nShift: faster   Wheel: speed",
	FlyCamera.Mode.STARFIGHTER: "STARFIGHTER\nMouse: pitch / yaw   Q / E: roll   W A S D: move   Space: up   C / Ctrl: down\nShift: faster   Wheel: speed",
}

var cave: Dictionary
var camera: Camera3D
var gi_enabled := false

var _env: Environment
var _hud: Control
var _status: Label
var _credit: Label
var _pause: Control
var _thread: Thread
var _loaded := false


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS   # so Esc works while paused

	# Very dark, slightly blue cave air, with a little ambient light so
	# nothing is ever pure black.
	_env = Environment.new()
	_env.background_mode = Environment.BG_COLOR
	_env.background_color = Color(0.01, 0.012, 0.015)
	_env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	_env.ambient_light_color = Color(0.55, 0.6, 0.7)
	_env.ambient_light_energy = 0.12
	_env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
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
	var lamp := SpotLight3D.new()
	lamp.spot_range = 40.0
	lamp.spot_angle = 38.0
	lamp.spot_angle_attenuation = 0.8
	lamp.spot_attenuation = 1.2
	lamp.light_energy = 3.0
	lamp.light_color = Color(1.0, 0.96, 0.88)
	lamp.position = Vector3(0.12, -0.08, 0)   # a little to the side, like a real lamp
	camera.add_child(lamp)

	var ui := CanvasLayer.new()
	add_child(ui)

	_hud = Control.new()
	_hud.set_script(HudScript)
	_hud.camera = camera
	_hud.gi_supported = gi_supported()
	_hud.visible = false
	ui.add_child(_hud)

	_credit = _make_label("%s  ·  scan: %s  ·  %s" % [cave.get("name", ""), cave.get("credit", ""), cave.get("license", "")], 18)
	ui.add_child(_credit)
	_credit.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_LEFT)
	_credit.grow_vertical = Control.GROW_DIRECTION_BEGIN
	_credit.offset_left = 16
	_credit.offset_bottom = -12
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

	# Read the file on a background thread so the "Loading" text stays responsive.
	var path: String = cave["folder"].path_join(cave.get("model", "game/cave.glb"))
	_thread = Thread.new()
	_thread.start(_read_gltf.bind(path))


## Real-time GI (SDFGI) needs the Forward+ renderer. On old GPUs Godot falls
## back to the Compatibility (OpenGL) renderer, which has no GI.
static func gi_supported() -> bool:
	return RenderingServer.get_current_rendering_method() == "forward_plus"


func set_gi(on: bool) -> void:
	if on and not gi_supported():
		_hud.flash("GI not supported on this GPU")
		return
	gi_enabled = on
	_env.sdfgi_enabled = on
	_env.ssao_enabled = on
	_env.ssil_enabled = on
	# With GI the bounced headlamp light does the filling in, so less flat ambient.
	_env.ambient_light_energy = 0.04 if on else 0.12


func _read_gltf(path: String) -> Array:
	var doc := GLTFDocument.new()
	var state := GLTFState.new()
	var err := doc.append_from_file(path, state)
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
	_setup_gi_for_size()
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
	var mat := StandardMaterial3D.new()
	mat.vertex_color_use_as_albedo = true
	mat.roughness = 1.0
	mat.metallic = 0.0
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	for mi in root.find_children("*", "MeshInstance3D", true, false):
		(mi as MeshInstance3D).material_override = mat
		(mi as MeshInstance3D).gi_mode = GeometryInstance3D.GI_MODE_STATIC   # SDFGI sees it


## SDFGI cell size: fine for a small passage, coarser for a big cave.
func _setup_gi_for_size() -> void:
	var size := _bounds_size().length()
	_env.sdfgi_min_cell_size = clampf(size / 400.0, 0.02, 0.4)
	_env.sdfgi_cascades = 4 if size < 50.0 else 6
	_env.sdfgi_use_occlusion = true
	_env.sdfgi_energy = 1.2
	_env.sdfgi_bounce_feedback = 0.6
	_env.ssao_radius = clampf(size / 60.0, 0.3, 2.0)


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


func _unhandled_input(event: InputEvent) -> void:
	if not _loaded:
		return
	if event.is_action_pressed("ui_cancel"):
		_set_paused(not get_tree().paused)
		get_viewport().set_input_as_handled()
		return
	if get_tree().paused or not (event is InputEventKey) or not event.pressed or event.echo:
		return
	match event.physical_keycode:
		KEY_F:
			camera.toggle_mode()
		KEY_G:
			set_gi(not gi_enabled)
			if gi_supported():
				_hud.flash("Global illumination: " + ("ON" if gi_enabled else "OFF"), 1.5)
		KEY_H:
			_hud.visible = not _hud.visible
			_credit.visible = _hud.visible


func _set_paused(p: bool) -> void:
	get_tree().paused = p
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
	for item in [["Resume", func(): _set_paused(false)],
			["Back to cave list", func(): back_to_menu.emit()],
			["Quit", func(): get_tree().quit()]]:
		var b := Button.new()
		b.text = item[0]
		b.custom_minimum_size = Vector2(380, 70)
		b.add_theme_font_size_override("font_size", 30)
		b.pressed.connect(item[1])
		box.add_child(b)
	return shade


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
